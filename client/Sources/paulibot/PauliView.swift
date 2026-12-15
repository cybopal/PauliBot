import AppKit
import SwiftUI

// On-screen presentation of Pauli: layout metrics, scheduling, state mapping, and SwiftUI view. Physics live in PauliPet.swift; shared state/badge/mouse surface live in MascotView.swift.

// MARK: - Metrics

/// Sizing and layout geometry for Pauli's window, derived from a fixed grid unit (`cell`, non-configurable).
/// One artboard unit = `cell / 14` points (~70 pt face width, ~90 pt full height).
/// Window padding around the mascot accommodates max drag swing (0.65 rad cap swings the face ~73 pt laterally; rapid vertical drags stretch the body ~17 pt downward),
/// dot hops, listening rings, and status badges.
/// The window is transparent with click-through outside the mascot body (see ClickThrough.swift); margins are verified by selfcheck to prevent clipping at max swing.
enum PauliMetrics {
    /// Points per grid unit.
    static let cell: CGFloat = 5
    static func scale(_ cell: CGFloat) -> CGFloat { cell / 14 }
    static func faceWidth(_ cell: CGFloat) -> CGFloat { CGFloat(PauliArt.face.width) * scale(cell) }
    static func padX(_ cell: CGFloat) -> CGFloat { 9 * cell }
    static func padTop(_ cell: CGFloat) -> CGFloat { 7 * cell }
    static func padBottom(_ cell: CGFloat) -> CGFloat { 4 * cell }
    /// Visible Pauli bounds (dot top to feet, face left to right).
    static func artSize(_ cell: CGFloat) -> CGSize {
        CGSize(width: faceWidth(cell), height: CGFloat(PauliArt.ground) * scale(cell))
    }
    static func windowSize(_ cell: CGFloat) -> CGSize {
        let art = artSize(cell)
        return CGSize(width: art.width + 2 * padX(cell), height: padTop(cell) + art.height + padBottom(cell))
    }
    /// Visible Pauli rect inside the window (used for hit testing, dragging, and anchoring the voice bar and bubbles).
    static func artRect(_ cell: CGFloat) -> CGRect {
        CGRect(origin: CGPoint(x: padX(cell), y: padTop(cell)), size: artSize(cell))
    }
    /// Foot baseline Y coordinate inside the window.
    static func floorY(_ cell: CGFloat) -> CGFloat { padTop(cell) + artSize(cell).height }
    /// Resting face rect inside the window.
    static func faceRect(_ cell: CGFloat) -> CGRect {
        let s = scale(cell), f = PauliArt.face
        return CGRect(x: padX(cell), y: padTop(cell) + CGFloat(f.minY) * s, width: faceWidth(cell), height: CGFloat(f.height) * s)
    }
    /// Status badge center at the top-right corner of the face.
    static func badgeCenter(_ cell: CGFloat) -> CGPoint {
        let f = faceRect(cell)
        return CGPoint(x: f.maxX - 3, y: f.minY + 2)
    }
}

// MARK: - Animator

/// Drives Pauli by translating `MascotState`, clicks, and drags into `PauliPet` actions on an adaptive timer.
/// Uses a custom timer rather than `TimelineView`: 0.25 s heartbeat when idle (waking early for scheduled events),
/// 30 fps during steady animations, 60 fps while held or landing, and paused completely when hidden.
@MainActor
final class PauliAnimator: ObservableObject {
    @Published private(set) var frame = PauliFrame()
    @Published private(set) var state = MascotState.idle
    /// Simulation clock (seconds) driving the listening ring. Not `@Published` to avoid idle redraws; `frame` republishes every tick while listening.
    private(set) var clock = 0.0
    let pet: PauliPet
    private(set) var cell: CGFloat
    private var timer: Timer?
    private var running = false
    private var lastTick: Double?
    /// Supplies global cursor and mascot window frames (AppKit bottom-left screen coordinates), or `nil` when hidden.
    var pointerSource: () -> (pointer: CGPoint, window: CGRect)? = { nil }
    private var lastPointer = CGPoint(x: -1e6, y: -1e6)
    /// Cursor proximity radius (points) within which Pauli's eyes and head track the pointer.
    static let followRadius: CGFloat = 280
    // Drag tracking: converts window frame deltas into velocity.
    private var holdOrigin: CGPoint?
    private var stepOrigin: CGPoint?

    init(cell: CGFloat, random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.cell = cell
        pet = PauliPet(random: random)
        configure(cell: cell)
    }

    isolated deinit { timer?.invalidate() }

    /// Configures window metrics, scale, and ground baseline for the given grid unit.
    func configure(cell: CGFloat) {
        self.cell = cell
        pet.configure(scale: Double(PauliMetrics.scale(cell)), size: PauliMetrics.windowSize(cell), floorY: Double(PauliMetrics.floorY(cell)))
        publish()
    }

    // MARK: State

    /// Maps `MascotState` to Pauli poses: `.thinking`/`.working` -> `.typing`, all others -> `.idle`.
    /// Listening shows a pulsing ring, attention hops periodically, completion kicks the dot, and badges render as usual (`MascotBadge`).
    func set(_ new: MascotState) {
        guard new != state else { return }
        let old = state
        state = new
        pet.pose = new == .thinking || new == .working ? .typing : .idle
        pet.attentive = new == .attention
        pet.lively = new == .listening
        if new == .done && old != .done { pet.nudge(dotKick: 440) }
        wake()
    }

    /// Triggers a hop when the user clicks the mascot.
    func hop() {
        pet.nudge()
        wake()
    }

    // MARK: Dragging

    /// Starts a drag at `point` (top-left window coordinates) with current `windowOrigin` (screen coordinates).
    func beginHold(at point: CGPoint, windowOrigin: CGPoint) {
        holdOrigin = windowOrigin
        stepOrigin = windowOrigin
        pet.grab(at: point)
        wake()
    }

    func holdMoved(windowOrigin: CGPoint) {
        guard holdOrigin != nil else { return }
        holdOrigin = windowOrigin
    }

    func endHold() {
        holdOrigin = nil
        stepOrigin = nil
        pet.windowVelocity = .zero
        pet.release()
        wake()
    }

    // MARK: Lifecycle & Scheduling

    /// Enables or disables animation updates (runs only while visible).
    func setRunning(_ on: Bool) {
        guard on != running else { return }
        running = on
        if on {
            lastTick = nil
            step()
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    /// Steps immediately on state changes and reschedules at the new cadence.
    private func wake() {
        guard running else { return }
        step()
    }

    private func step() {
        let now = CACurrentMediaTime()
        let dt = lastTick.map { now - $0 } ?? Self.frameSeconds
        lastTick = now
        pet.reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        feedPointer()
        feedWindowVelocity(dt)
        pet.advance(by: dt)
        publish()
        schedule()
    }

    private static let frameSeconds = 1.0 / 60

    private func schedule() {
        timer?.invalidate()
        guard running else { return }
        let wait: Double
        switch pet.activity {
        case .vigorous: wait = 1.0 / 60
        case .steady: wait = 1.0 / 30
        case .calm(let next): wait = min(max(next, 1.0 / 30), 0.25)
        }
        let next = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        next.tolerance = wait * 0.1
        RunLoop.main.add(next, forMode: .common)   // Keep animating while context menus are open
        timer = next
    }

    private func publish() {
        let f = pet.frame()
        clock = pet.t
        // Skip UI redraws when the frame is unchanged (idle breathing is sub-pixel); always redraw while listening for the ring.
        if f != frame || state == .listening { frame = f }
    }

    private func feedPointer() {
        guard let source = pointerSource(), !pet.reducedMotion else {
            pet.pointer(nil, near: false, moved: false)
            return
        }
        let local = CGPoint(x: source.pointer.x - source.window.minX, y: source.window.maxY - source.pointer.y)
        let face = pet.faceCenterOnCanvas
        let near = hypot(local.x - face.x, local.y - face.y) <= Self.followRadius
        let moved = hypot(local.x - lastPointer.x, local.y - lastPointer.y) > 0.5
        lastPointer = local
        pet.pointer(local, near: near, moved: moved)
    }

    /// Converts window displacement into simulation velocity (AppKit Y is upward, artboard Y is downward).
    private func feedWindowVelocity(_ dt: Double) {
        guard let origin = holdOrigin, let previous = stepOrigin, dt > 0.0005 else { return }
        pet.windowVelocity = CGVector(dx: (origin.x - previous.x) / dt, dy: -(origin.y - previous.y) / dt)
        stepOrigin = origin
    }

    /// Advances simulation manually without timers (used for selfcheck and sample rendering).
    func advance(by seconds: Double) {
        pet.advance(by: seconds)
        publish()
    }

    var debugState: [String: Any] {
        var d = pet.debugState
        d["running"] = running
        d["state"] = "\(state)"
        return d
    }
}

// MARK: - View

struct PauliView: View {
    @ObservedObject var animator: PauliAnimator
    var cell: CGFloat
    var badge: MascotBadge?
    var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    var body: some View {
        let size = PauliMetrics.windowSize(cell)
        let frame = animator.frame
        ZStack(alignment: .topLeading) {
            if animator.state == .listening { PauliListeningRing(clock: animator.clock, cell: cell, still: reduceMotion) }
            Canvas { context, _ in
                context.withCGContext { PauliRender.draw(frame, in: $0) }
            }
            .frame(width: size.width, height: size.height)
            .allowsHitTesting(false)
            if let badge { BadgeView(badge: badge, still: false).position(PauliMetrics.badgeCenter(cell)) }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

/// Expanding blue ring around the face while waiting for speech (1.8 s cycle: expands over first 70%, pauses for 30%).
private struct PauliListeningRing: View {
    var clock: Double
    var cell: CGFloat
    var still: Bool

    var body: some View {
        let p = clock.truncatingRemainder(dividingBy: 1.8) / 1.8
        let e = still ? 0.5 : 1 - pow(1 - min(p / 0.7, 1), 2)
        let face = PauliMetrics.faceRect(cell)
        let grow = (0.5 + 2.8 * e) * cell
        RoundedRectangle(cornerRadius: CGFloat(PauliArt.faceRadius) * PauliMetrics.scale(cell) + grow, style: .continuous)
            .stroke(hudColor(PauliArt.dotColor, 0.35 * (1 - e)), lineWidth: 0.6 * cell * e + 0.01)
            .frame(width: face.width + 2 * grow, height: face.height + 2 * grow)
            .position(x: face.midX, y: face.midY)
            .allowsHitTesting(false)
    }
}

// MARK: - Menu Bar Icon

enum PauliIcon {
    /// Monochrome template menu bar icon (dot, face with cut-out eyes, triangular body), 16 pt tall and centered.
    static func menuBarIcon() -> NSImage {
        let side: CGFloat = 18
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = 16 / CGFloat(PauliArt.ground)
            ctx.translateBy(x: (rect.width - CGFloat(PauliArt.face.width) * s) / 2, y: (rect.height - 16) / 2)
            ctx.scaleBy(x: s, y: s)
            ctx.setFillColor(PauliRender.ink)
            ctx.addPath(PauliArt.bodyPath)
            ctx.fillPath()
            ctx.addPath(CGPath(roundedRect: PauliArt.face, cornerWidth: PauliArt.faceRadius, cornerHeight: PauliArt.faceRadius, transform: nil))
            ctx.fillPath()
            let r = PauliArt.dotRadius
            ctx.fillEllipse(in: CGRect(x: PauliArt.dotCenter.x - r, y: PauliArt.dotCenter.y - r, width: 2 * r, height: 2 * r))
            // Punch out eyes as transparent holes so the menu bar background shows through; slightly enlarged for clarity at 16 pt.
            ctx.setBlendMode(.clear)
            for e in PauliArt.eyes {
                ctx.fill(e.insetBy(dx: -3, dy: -5))
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
