import AppKit
import Combine
import Metal
import MetalKit
import QuartzCore

// Neon screen-edge glow effect while the agent is operating the computer.
//   - One fullscreen transparent window per display: clicks pass through completely, excluded from Accessibility,
//     and excluded from screenshots since Capture.screenImage omits our own process.
//   - Each window hosts a Metal view running a single fragment shader (EdgeGlowShader.swift) that computes the
//     glow analytically from edge distance—no blur passes or textures.
//   - Visibility tracks task state (EdgeGlowLogic): lit while active and not waiting for the user; gently
//     breathing while thinking, brighter and faster while acting, pulsing on each action, and fading out when
//     waiting for confirmation/handoff, completed, or stopped.
//   - When off, windows are ordered out and display links are paused for zero idle overhead.
// Inspired by several MIT-licensed open-source projects (credits in EdgeGlowShader.swift); written from scratch
// with no copied code or third-party dependencies.

/// Persisted edge-glow setting (`glow.enabled` in gui.json); defaults to enabled if missing or invalid.
/// Intensity is fixed (soft): `gain` scales brightness and `spread` scales halo width.
struct EdgeGlowSettings: Equatable {
    var enabled = true
    static let gain: Float = 0.75
    static let spread: Float = 0.85

    init(json: [String: Any]?) {
        enabled = json?["enabled"] as? Bool ?? true
    }
}

/// Visual state of the edge glow: off, calm (thinking), or active (acting).
enum EdgeGlowLook: Equatable {
    case off, thinking, acting

    var name: String {
        switch self {
        case .off: return "off"
        case .thinking: return "thinking"
        case .acting: return "acting"
        }
    }
}

enum EdgeGlowLogic {
    /// Determines the active look: lit only when enabled, busy, and not waiting for user input.
    /// Returns `.off` when completed, failed, or stopped (`mode` is neither running nor thinking).
    static func look(enabled: Bool, busy: Bool, mode: String, waitingForUser: Bool) -> EdgeGlowLook {
        guard enabled, busy, !waitingForUser else { return .off }
        switch mode {
        case "running": return .acting
        case "thinking": return .thinking
        default: return .off
        }
    }
}

/// Pure time-evolution state for the edge glow (tested directly in selfcheck): fade-in/out envelope,
/// calm <-> active energy blend, action pulse, and accumulated color/breathing/comet phases.
/// Phases integrate dt incrementally so changing speed never causes visual jumps.
struct EdgeGlowTimeline {
    var target = EdgeGlowLook.off
    /// Set when macOS Reduce Motion is enabled: disables flow, breathing, and spread animation (fade only).
    var still = false
    private(set) var envelope = 0.0
    private(set) var energy = 0.0
    private(set) var pulse = 0.0
    private(set) var flow = 0.0
    private(set) var breath = 0.0
    private(set) var comet = 0.0
    private var lastTime: Double?

    static let riseSeconds = 0.8
    static let fallSeconds = 0.5
    static let energySeconds = 0.9
    static let pulseSeconds = 0.8
    /// Maximum dt per step so waking after being hidden never leaps phase forward.
    static let maxStep = 0.1

    /// Fully faded out: windows can be hidden and display links paused.
    var isIdle: Bool { target == .off && envelope <= 0.0005 }
    /// Use 60 fps during fades, pulses, or active state; 30 fps suffices during calm steady thinking.
    var wantsHighRate: Bool {
        let fading = (target != .off && envelope < 0.999) || (target == .off && envelope > 0)
        return fading || target == .acting || energy > 0.55 || pulse > 0
    }

    /// Advances timeline to timestamp `now` (seconds); deduplicates calls from secondary displays within the same frame.
    mutating func advance(to now: Double) {
        guard let last = lastTime else { lastTime = now; return }
        let dt = min(max(now - last, 0), Self.maxStep)
        guard dt >= 0.002 else { return }
        lastTime = now
        step(dt)
    }

    mutating func step(_ dt: Double) {
        if target == .off {
            envelope = max(0, envelope - dt / Self.fallSeconds)
        } else {
            envelope = min(1, envelope + dt / Self.riseSeconds)
            let goal = target == .acting ? 1.0 : 0.0
            let delta = dt / Self.energySeconds
            energy = energy < goal ? min(goal, energy + delta) : max(goal, energy - delta)
        }
        pulse = max(0, pulse - dt / Self.pulseSeconds)
        guard !still else { return }
        flow = (flow + dt * (0.030 + 0.055 * energy)).truncatingRemainder(dividingBy: 1)       // 12-33s per full cycle
        breath = (breath + dt * (1.5 + 1.5 * energy)).truncatingRemainder(dividingBy: 2 * .pi)  // 2-4s per breath
        comet = (comet + dt * (0.09 + 0.11 * energy)).truncatingRemainder(dividingBy: 1)        // 5-11s per orbit
    }

    /// Triggers a brief flash across the border when an action executes.
    mutating func fire() { pulse = 1 }

    /// Resets to initial idle state (used by selfcheck).
    mutating func reset() { self = EdgeGlowTimeline() }
}

/// Shader uniform layout; field order and sizes must match `GlowUniforms` in EdgeGlowShader.swift.
struct EdgeGlowUniforms {
    var size: SIMD2<Float>
    var envelope: Float = 0
    var energy: Float = 0
    var pulse: Float = 0
    var flow: Float = 0
    var breath: Float = 0
    var comet: Float = 0
    var gain: Float = 1
    var spread: Float = 1
    var corner: Float = 14
    var still: Float = 0

    init(size: SIMD2<Float>) { self.size = size }

    init(timeline t: EdgeGlowTimeline, size: CGSize, corner: Float = 14) {
        self.size = SIMD2(Float(size.width), Float(size.height))
        envelope = Float(t.envelope)
        energy = Float(t.energy)
        pulse = Float(t.pulse)
        flow = Float(t.flow)
        breath = Float(t.breath)
        comet = Float(t.comet)
        gain = EdgeGlowSettings.gain
        spread = EdgeGlowSettings.spread
        self.corner = corner
        still = t.still ? 1 : 0
    }
}

/// Metal rendering pipeline (device, command queue, compiled shader). Returns nil if Metal is unavailable (e.g., some VMs), disabling glow gracefully.
final class EdgeGlowPipeline {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let state: MTLRenderPipelineState
    static let pixelFormat = MTLPixelFormat.bgra8Unorm

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: edgeGlowShaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "glowVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "glowFragment")
            descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
            state = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            FileHandle.standardError.write(Data("Failed to compile edge-glow shader: \(error)\n".utf8))
            return nil
        }
        self.device = device
        self.queue = queue
    }

    func encode(_ encoder: MTLRenderCommandEncoder, _ uniforms: EdgeGlowUniforms) {
        var u = uniforms
        encoder.setRenderPipelineState(state)
        encoder.setFragmentBytes(&u, length: MemoryLayout<EdgeGlowUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    /// Renders offscreen into a premultiplied BGRA bitmap (`width * 4` bytes/row) for selfcheck and preview captures.
    func renderBitmap(width: Int, height: Int, uniforms: EdgeGlowUniforms) -> [UInt8]? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor), let buffer = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encode(encoder, uniforms)
        buffer.commit()
        buffer.waitUntilCompleted()
        guard buffer.error == nil else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes
    }
}

/// Overlay panel for the edge glow: non-key, non-main, click-through, excluded from Accessibility, covering the full screen including the menu bar.
final class EdgeGlowPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// Prevent AppKit from constraining the panel below the menu bar so the top edge glows too.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Transparent Metal view that never intercepts mouse events (hitTest always returns nil).
final class EdgeGlowMetalView: MTKView {
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Per-display edge-glow overlay: panel, Metal view, and display-synced CADisplayLink.
@MainActor
final class EdgeGlowScreen: NSObject, MTKViewDelegate {
    let displayID: CGDirectDisplayID
    let panel: EdgeGlowPanel
    let view: EdgeGlowMetalView
    private let pipeline: EdgeGlowPipeline
    private var link: CADisplayLink?
    /// Per-frame callback advancing the shared timeline and returning uniforms plus visibility.
    var frameProvider: ((CGSize, CGFloat) -> (EdgeGlowUniforms, Bool))?
    private(set) var frames = 0
    private var highRate = true

    init(screen: NSScreen, displayID: CGDirectDisplayID, pipeline: EdgeGlowPipeline) {
        self.displayID = displayID
        self.pipeline = pipeline
        panel = EdgeGlowPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        view = EdgeGlowMetalView(frame: NSRect(origin: .zero, size: screen.frame.size), device: pipeline.device)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true   // Purely decorative: clicks, scrolls, and synthetic events pass right through
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.setAccessibilityElement(false)
        // Below mascot/conversation panels (statusBar + 1/+2) and voice HUD, but above mainMenu so the top screen edge glows
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        view.colorPixelFormat = EdgeGlowPipeline.pixelFormat
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.framebufferOnly = true
        view.autoResizeDrawable = true
        view.autoresizingMask = [.width, .height]
        view.isPaused = true                  // Driven manually by CADisplayLink via view.draw()
        view.enableSetNeedsDisplay = false
        view.delegate = self
        view.layer?.isOpaque = false
        panel.contentView = view
        panel.setFrame(screen.frame, display: false)
        view.frame = NSRect(origin: .zero, size: screen.frame.size)
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func place(on screen: NSScreen) {
        if panel.frame != screen.frame { panel.setFrame(screen.frame, display: false) }
    }

    func show() {
        panel.orderFrontRegardless()
        link?.isPaused = false
    }

    func hide() {
        link?.isPaused = true
        panel.orderOut(nil)
    }

    func close() {
        link?.invalidate()
        link = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    func setHighRate(_ high: Bool) {
        guard high != highRate, let link else { return }
        highRate = high
        link.preferredFrameRateRange = high ? CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60) : CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
    }

    @objc private func tick(_ link: CADisplayLink) {
        view.draw()
    }

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { render(view) }
    }

    private func render(_ view: MTKView) {
        guard let provider = frameProvider else { return }
        let (uniforms, visible) = provider(view.bounds.size, panel.backingScaleFactor)
        guard visible, let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let buffer = pipeline.queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        pipeline.encode(encoder, uniforms)
        buffer.present(drawable)
        buffer.commit()
        frames += 1
    }
}

/// Top-level coordinator managing edge-glow overlays across all displays according to task state and settings.
@MainActor
final class EdgeGlowController {
    private let model: AppModel
    private var pipeline: EdgeGlowPipeline?
    private var pipelineTried = false
    private var screens: [CGDirectDisplayID: EdgeGlowScreen] = [:]
    private var timeline = EdgeGlowTimeline()
    private var look = EdgeGlowLook.off
    /// Automated-test override forcing a specific look regardless of task state (nil restores normal tracking).
    private var forcedLook: EdgeGlowLook?
    private var running = false
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []

    init(model: AppModel) {
        self.model = model
        let triggers: [AnyPublisher<Void, Never>] = [
            model.$busy.map { _ in () }.eraseToAnyPublisher(),
            model.$mode.map { _ in () }.eraseToAnyPublisher(),
            model.$dialog.map { _ in () }.eraseToAnyPublisher(),
            model.$edgeGlow.map { _ in () }.eraseToAnyPublisher(),
        ]
        // @Published emits before property updates; defer to next main-queue turn to read new values
        Publishers.MergeMany(triggers)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
            .store(in: &cancellables)
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncScreens() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        refresh()
    }

    /// Recomputes target look and starts overlays if needed.
    func refresh() {
        let wanted = forcedLook ?? EdgeGlowLogic.look(enabled: model.edgeGlow, busy: model.busy, mode: model.mode, waitingForUser: model.dialog != nil)
        look = wanted
        timeline.target = wanted
        timeline.still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wanted != .off { start() }
    }

    /// Triggers an action flash (ignored while the glow is off).
    func pulse() {
        guard look != .off else { return }
        timeline.fire()
    }

    /// Automated-test helper: forces `thinking`, `acting`, or `off`; pass nil to return to live task state.
    func force(_ name: String?) {
        switch name {
        case "thinking": forcedLook = .thinking
        case "acting": forcedLook = .acting
        case "off": forcedLook = .off
        default: forcedLook = nil
        }
        refresh()
    }

    private func start() {
        guard !running else { return }
        if !pipelineTried {
            pipelineTried = true
            pipeline = EdgeGlowPipeline()
        }
        guard pipeline != nil else { return }
        running = true
        syncScreens()
        for s in screens.values { s.show() }
    }

    private func stop() {
        running = false
        for s in screens.values { s.hide() }
    }

    func closeForQuit() {
        stop()
        for s in screens.values { s.close() }
        screens = [:]
        cancellables.removeAll()
    }

    /// Reconciles overlay windows with currently connected displays on plug/unplug or resolution change.
    private func syncScreens() {
        guard running, let pipeline else { return }
        var present = Set<CGDirectDisplayID>()
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let id = CGDirectDisplayID(number.uint32Value)
            present.insert(id)
            if let existing = screens[id] {
                existing.place(on: screen)
            } else {
                let glow = EdgeGlowScreen(screen: screen, displayID: id, pipeline: pipeline)
                glow.frameProvider = { [weak self] size, _ in self?.frame(size: size) ?? (EdgeGlowUniforms(size: SIMD2(1, 1)), false) }
                glow.show()
                screens[id] = glow
            }
        }
        for (id, glow) in screens where !present.contains(id) {
            glow.close()
            screens[id] = nil
        }
    }

    /// Supplies per-frame uniforms, advancing the shared timeline once per frame and hiding windows once fully faded out.
    private func frame(size: CGSize) -> (EdgeGlowUniforms, Bool) {
        timeline.advance(to: CACurrentMediaTime())
        if timeline.isIdle {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.settleIfIdle() } }
            return (EdgeGlowUniforms(size: SIMD2(1, 1)), false)
        }
        let high = timeline.wantsHighRate
        for s in screens.values { s.setHighRate(high) }
        return (EdgeGlowUniforms(timeline: timeline, size: size), true)
    }

    private func settleIfIdle() {
        if timeline.isIdle, look == .off, running { stop() }
    }

    // MARK: - Debug State (gui_state & Automated Tests)

    var debugState: [String: Any] {
        func rect(_ r: NSRect) -> [Double] { [r.minX, r.minY, r.width, r.height] }
        return [
            "enabled": model.edgeGlow, "look": look.name, "forced": forcedLook?.name ?? NSNull(),
            "metal": pipelineTried ? (pipeline != nil) : NSNull(), "running": running,
            "envelope": timeline.envelope, "energy": timeline.energy, "pulse": timeline.pulse, "still": timeline.still,
            "screens": screens.values.map { s in
                ["display": Int(s.displayID), "window": s.panel.windowNumber, "frame": rect(s.panel.frame), "visible": s.panel.isVisible,
                 "level": s.panel.level.rawValue, "ignoresMouse": s.panel.ignoresMouseEvents, "frames": s.frames,
                 "drawable": [s.view.drawableSize.width, s.view.drawableSize.height]] as [String: Any]
            },
        ]
    }
}
