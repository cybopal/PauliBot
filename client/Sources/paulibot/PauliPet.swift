import CoreGraphics
import Foundation

// Physics simulation and vector rendering for the portrait Pauli desktop mascot.
//   - Visual proportions and animation parameters follow the portrait Pauli specification: blue dot, white face, two black eyes, black triangular body.
//   - Two poses: `idle` and `typing` (eyes animate as typed lines). Dragging is a physical mode (`held` -> `air` -> `ground`), returning to the active pose on landing.
//   - Fixed-timestep simulation: dt = 1/60 s, springs integrated in 4 substeps, landing uses damped oscillation e^(-9t)*cos(3 Hz),
//     blinking every 2.6-5.6 s (25% chance of double blink), eye transitions shrink to a point then pop in with `backOut`.
//   - Desktop-specific adaptations for a floating mascot window (rather than a bounded web canvas):
//       - The canvas is the mascot's own window. During drag, the window moves with the cursor while the mascot only lifts slightly;
//         swing, dot lag, and body lag are driven by window velocity. Releasing drops straight down with landing squash/rebound (no throwing).
//       - Eyes and head track the global cursor when nearby.
//       - Respects macOS Reduce Motion by disabling idle fidgets, breathing, and cursor tracking.
//   - Pure computation and drawing: `PauliPet` outputs a deterministic `PauliFrame`, and `PauliRender` draws it into a `CGContext`.
//     Scheduling, state mapping, and window integration live in PauliView.swift.

// MARK: - Geometry

/// Portrait Pauli geometry in SVG artboard units (197x283).
enum PauliArt {
    /// Y coordinate of the body base (feet) in artboard units.
    static let ground = 251.0
    static let face = CGRect(x: 0, y: 41.7598, width: 196.463, height: 113.434)
    static let faceRadius = 10.0
    static let faceCenter = CGPoint(x: face.midX, y: face.midY)
    static let eyes = [CGRect(x: 72.6552, y: 79, width: 11, height: 21), CGRect(x: 112.484, y: 79, width: 11, height: 21)]
    static let dotCenter = CGPoint(x: 99.0789, y: 16.3719)
    static let dotRadius = 16.3719
    static let dotColor: UInt32 = 0x015EFF
    static let bodyCenterX = 98.0
    static let bodyTop = 163.807
    static let bodyBottom = 251.0
    /// Vertical gap between the face bottom and body top.
    static let bodyGap = bodyTop - face.maxY
    static let bodyHeight = bodyBottom - bodyTop

    /// Typing-eye layout spanning from the left edge of the left eye to the right edge of the right eye; stroke thickness is 0.46x eye width.
    static let typeX0 = eyes[0].minX
    static let typeWidth = eyes[1].maxX - eyes[0].minX
    static let typeCenterY = (eyes[0].midY + eyes[1].midY) / 2
    static let typeThickness = eyes[0].width * 0.46
    static let typeGap = typeThickness * 1.85

    /// Black triangular body with rounded top and bottom corners (derived from the portrait Pauli vector path).
    nonisolated(unsafe) static let bodyPath: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 90.9645, y: 167.998))
        p.addCurve(to: CGPoint(x: 105.036, y: 167.998), control1: CGPoint(x: 93.9897, y: 162.409), control2: CGPoint(x: 102.01, y: 162.409))
        p.addLine(to: CGPoint(x: 143.57, y: 239.192))
        p.addCurve(to: CGPoint(x: 136.535, y: 251), control1: CGPoint(x: 146.455, y: 244.522), control2: CGPoint(x: 142.596, y: 251))
        p.addLine(to: CGPoint(x: 59.4653, y: 251))
        p.addCurve(to: CGPoint(x: 52.4298, y: 239.192), control1: CGPoint(x: 53.4042, y: 251), control2: CGPoint(x: 49.5447, y: 244.522))
        p.addLine(to: CGPoint(x: 90.9645, y: 167.998))
        p.closeSubpath()
        return p
    }()
}

// MARK: - Frame

/// Precomputed per-frame render snapshot (canvas coordinates are window points with top-left origin; face, eye, and dot fields are in artboard units).
/// Rendering performs no physics, so identical `PauliFrame` data always renders identically (also used by selfcheck).
struct PauliFrame: Equatable {
    /// Canvas size (mascot window size in points).
    var size = CGSize.zero
    /// Points per artboard unit.
    var scale = 1.0
    /// Root transform: translate(originX, originY) -> rotate(theta) -> translate(-pivX, -pivY) -> scale(scale) -> translate(-faceCenter).
    var originX = 0.0, originY = 0.0, theta = 0.0, pivX = 0.0, pivY = 0.0
    /// Body offsets: horizontal sway, top Y, rotation angle, and vertical squash/stretch scale.
    var bodyX = 0.0, bodyTop = PauliArt.bodyTop, bodyRotation = 0.0, bodyScaleY = 1.0
    /// Face offsets: tilt angle, horizontal shift, bottom Y, and vertical squash scale (horizontal is inverted to preserve area).
    var tilt = 0.0, shiftX = 0.0, faceBottom = PauliArt.face.maxY, faceScaleY = 1.0
    /// Eyes: rectangular blocks for open/typing states, polylines for squints (in face artboard coordinates).
    var eyeRects: [CGRect] = []
    var squints: [Squint] = []
    /// Floating blue dot: center position, velocity stretch magnitude/angle, and breathing pulse scale.
    var dotX = PauliArt.dotCenter.x, dotY = PauliArt.dotCenter.y, dotStretch = 0.0, dotAngle = 0.0, dotPulse = 1.0
    /// Ground shadow in canvas points: center X/Y, width, and opacity.
    var shadowX = 0.0, shadowY = 0.0, shadowWidth = 0.0, shadowAlpha = 0.0

    /// Squinting eye chevron (`>` or `<` polyline).
    struct Squint: Equatable {
        var a: CGPoint, b: CGPoint, c: CGPoint
        var width: Double
    }
}

// MARK: - Simulation

final class PauliPet {
    enum Mode: Equatable { case ground, held, air }
    enum EyeMode: Equatable { case block, squint, type }
    enum Pose: Equatable { case idle, typing }
    /// Desired refresh cadence: `.vigorous` when held/airborne/landing (60 fps), `.steady` when animating (30 fps), `.calm` when settled until `nextEventIn` seconds.
    enum Activity: Equatable {
        case calm(nextEventIn: Double)
        case steady
        case vigorous
    }

    private struct Vec { var x = 0.0, y = 0.0 }
    private struct Spring { var x = 0.0, y = 0.0, vx = 0.0, vy = 0.0 }
    private struct Row {
        var length: Double, t0: Double, duration: Double
        var count: Int
        var steps: [Double]
        var shown = 0, slot = 0
        var pos = 0.0
        var done = false
    }
    private struct Geometry {
        var faceDy = 0.0, faceScaleY = 1.0, faceBottom = 0.0, faceTop = 0.0
        var bodyTop = 0.0, bodyBottom = 0.0, bodyScaleY = 1.0, bodyRotation = 0.0
        var topShift = 0.0, wig = 0.0, eyeScale = 1.0, blink = 1.0, dotBob = 0.0, dotPulse = 1.0
    }

    /// Tuned motion constants.
    private enum M {
        static let gravity = 2600.0                       // pt/s^2
        static let landDecay = 9.0, landHz = 3.0          // Landing oscillation
        static let landSquash = 0.2                       // Maximum landing squash fraction of body height
        static let swingHz = 1.15, swingDamp = 4.2, swingPerVel = 0.00075, swingMax = 0.5, hangMax = 0.3
        /// Hard clamp on swing angle: target angle caps at 0.5 rad, but shaking at the 1.15 Hz natural frequency can resonate near 1 rad; clamped to 0.65 rad to fit inside the window.
        static let swingLimit = 0.65
        static let dotStretchMax = 0.07, dotStretchPerVel = 4500.0
        static let breathPeriod = 3.2, breathPx = 1.4
        static let dotPulsePeriod = 2.1, dotPulse = 0.03, dotBobPeriod = 4.2, dotBobPx = 1.6
        static let blinkMin = 2.6, blinkMax = 5.6, blinkDuration = 0.2, blinkDouble = 0.25, blinkGap = 0.28, blinkDepth = 0.92
        static let rowTime = 0.78                         // Typing duration per line
        /// Vertical lift in artboard units when grabbed, visually signaling the mascot is picked up while the window follows the cursor.
        static let liftUnits = 16.0
        /// How long eyes continue tracking the pointer after it stops moving.
        static let followSeconds = 2.4
    }

    /// Fixed simulation timestep.
    static let step = 1.0 / 60

    // MARK: Configuration
    private(set) var scale = 0.357
    private(set) var size = CGSize(width: 130, height: 126)
    private(set) var floorY = 120.0
    /// Reduce Motion flag: disables idle fidgets, breathing, and cursor tracking.
    var reducedMotion = false
    /// Keeps the refresh rate elevated during active cues (listening, waiting for user input).
    var lively = false
    /// Attention cue: performs a small hop every 2.2 s.
    var attentive = false { didSet { if attentive && !oldValue { attentionNext = t } } }
    private let random: () -> Double

    // MARK: State
    private(set) var t = 0.0
    var pose = Pose.idle
    private(set) var mode = Mode.ground
    private var P = Vec(), V = Vec(), A = Vec()
    private var piv = Vec()
    private var theta = 0.0, thetaV = 0.0
    private var ptr = Vec()
    private var land = (t: -9.0, amp: 0.0, off: 0.0)
    private var emo = 0.0
    private var dot = Spring(), body = Spring()
    private var eye = (from: EyeMode.block, to: EyeMode.block, t0: -9.0)
    private var eyeHoldUntil = 0.0
    private var gaze = (x: 0.0, y: 0.0, tx: 0.0, ty: 0.0, next: 0.0)
    private var hover = (x: 0.0, y: 0.0, at: -9.0, inside: false)
    private var wigF = 0.0, shx = 0.0
    private var blink = (at: 0.0, t0: -9.0, second: false)
    private var tilt = (at: 0.0, t0: -9.0, kind: TiltKind.tilt, dir: 1.0)
    private var perk = (at: 0.0, t0: -9.0)
    private var dotHop = 0.0
    private var keyT = -9.0
    private var rows: [Row] = []
    private var typeSince = 0, typeEvery = 4
    private var attentionNext = 0.0
    private enum TiltKind { case tilt, shake }
    private var configured = false
    private var accumulator = 0.0

    // Drag state (window follows cursor)
    private var holdPoint = Vec()
    private var lift = 0.0
    /// Window velocity in pt/s (downward Y), computed by the animator from window frame deltas while dragging.
    var windowVelocity = CGVector.zero

    init(random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.random = random
        blink.at = rnd(1, 3)
        tilt.at = rnd(6, 12)
        perk.at = rnd(8, 14)
        dotHop = rnd(9, 16)
    }

    // MARK: Helpers
    private func rnd(_ a: Double, _ b: Double) -> Double { a + random() * (b - a) }
    private static func clamp(_ v: Double, _ a: Double, _ b: Double) -> Double { v < a ? a : (v > b ? b : v) }
    private static func seg(_ t: Double, _ a: Double, _ b: Double) -> Double { clamp((t - a) / (b - a), 0, 1) }
    private static func eio(_ k: Double) -> Double { k < 0.5 ? 4 * k * k * k : 1 - pow(-2 * k + 2, 3) / 2 }
    private static func backOut(_ k: Double, _ c: Double = 2.4) -> Double { 1 + (c + 1) * pow(k - 1, 3) + c * pow(k - 1, 2) }
    private static func bump(_ k: Double) -> Double { sin(.pi * clamp(k, 0, 1)) }
    private static func ease(_ rate: Double, _ dt: Double) -> Double { 1 - exp(-rate * dt) }
    private static func lerp(_ a: Double, _ b: Double, _ k: Double) -> Double { a + (b - a) * k }
    private static func deg(_ d: Double) -> Double { d * .pi / 180 }
    private static let tau = Double.pi * 2

    /// Damped 2D spring toward `(tx, ty)` with external acceleration `(ax, ay)`, integrated in 4 semi-implicit Euler substeps.
    private static func spring(_ p: inout Spring, _ tx: Double, _ ty: Double, _ k: Double, _ c: Double, _ ax: Double, _ ay: Double, _ dt: Double) {
        let h = dt / 4
        for _ in 0..<4 {
            p.vx += (-k * (p.x - tx) - c * p.vx + ax) * h
            p.vy += (-k * (p.y - ty) - c * p.vy + ay) * h
            p.x += p.vx * h
            p.y += p.vy * h
        }
    }

    private static func limit(_ p: inout Spring, _ x0: Double, _ x1: Double, _ y0: Double, _ y1: Double) {
        if p.x < x0 { p.x = x0; if p.vx < 0 { p.vx = 0 } }
        if p.x > x1 { p.x = x1; if p.vx > 0 { p.vx = 0 } }
        if p.y < y0 { p.y = y0; if p.vy < 0 { p.vy = 0 } }
        if p.y > y1 { p.y = y1; if p.vy > 0 { p.vy = 0 } }
    }

    private func rot(_ v: Vec, _ a: Double) -> Vec {
        let c = cos(a), s = sin(a)
        return Vec(x: c * v.x - s * v.y, y: s * v.x + c * v.y)
    }

    private var faceCenter: Vec { Vec(x: PauliArt.faceCenter.x, y: PauliArt.faceCenter.y) }
    /// Distance from face center to feet when standing on the ground (points).
    private var restDist: Double { (PauliArt.ground - PauliArt.faceCenter.y) * scale }
    private var restY: Double { floorY - restDist }

    // MARK: Layout

    /// Sets canvas size, scale (points per artboard unit), and ground Y coordinate. Centers the mascot horizontally; call again on resize.
    func configure(scale: Double, size: CGSize, floorY: Double) {
        self.scale = scale
        self.size = size
        self.floorY = floorY
        if mode == .ground {
            P.y = floorY - restDist
            piv = Vec(x: 0, y: restDist)
        }
        P.x = Self.clamp(size.width / 2, wallMin, wallMax)
        if !configured {
            configured = true
            if pose == .typing { resetTyping() }
        }
    }

    private var wallMin: Double { PauliArt.face.width / 2 * scale + 6 }
    private var wallMax: Double { max(wallMin, Double(size.width) - Double(PauliArt.face.width) / 2 * scale - 6) }

    // MARK: Coordinate Transforms

    private func hopPx() -> Double {
        mode != .ground ? 0 : 5 * scale * Self.bump(Self.seg(t - perk.t0, 0, 0.5))
    }

    /// Artboard coordinates -> canvas coordinates.
    private func toWorld(_ lx: Double, _ ly: Double) -> Vec {
        let v = Vec(x: (lx - faceCenter.x) * scale - piv.x, y: (ly - faceCenter.y) * scale - piv.y)
        let r = rot(v, theta)
        return Vec(x: P.x + piv.x + r.x, y: P.y + piv.y - hopPx() + r.y)
    }

    /// Canvas coordinates -> unrotated offset relative to `P`.
    private func toBody(_ x: Double, _ y: Double) -> Vec {
        let a = Vec(x: P.x + piv.x, y: P.y + piv.y - hopPx())
        let r = rot(Vec(x: x - a.x, y: y - a.y), -theta)
        return Vec(x: r.x + piv.x, y: r.y + piv.y)
    }

    /// Moves the rotation pivot without shifting the mascot's rendered position on screen.
    private func repivot(_ n: Vec) {
        let o0 = piv, r0 = rot(o0, theta), r1 = rot(n, theta)
        P.x += (o0.x - r0.x) - (n.x - r1.x)
        P.y += (o0.y - r0.y) - (n.y - r1.y)
        piv = n
    }

    /// Current face center in canvas points.
    var faceCenterOnCanvas: CGPoint {
        let w = toWorld(faceCenter.x, faceCenter.y)
        return CGPoint(x: w.x, y: w.y)
    }

    // MARK: Dragging (Window Follows Cursor)

    /// Picks up the mascot at `point` (top-left window coordinates): suspends from that pivot, squints eyes, and enables sway/lag.
    func grab(at point: CGPoint) {
        guard configured else { return }
        let b = toBody(point.x, point.y)
        repivot(b)
        holdPoint = Vec(x: point.x, y: point.y)
        ptr = holdPoint
        lift = 0
        let was = mode
        mode = .held
        if was != .held { dot.vy -= 220; V = Vec() }
    }

    /// Releases the mascot to drop in place with landing squash and rebound (zero throw velocity).
    func release() {
        guard mode == .held else { return }
        mode = .air
        repivot(Vec())
        V = Vec()
        windowVelocity = .zero
    }

    var isHeld: Bool { mode == .held }

    // MARK: Micro-Animations

    /// Triggers a quick perk hop and dot kick (used on click or positive notifications).
    func nudge(dotKick: Double = 320) {
        guard mode == .ground else { return }
        perk = (at: t + rnd(10, 18), t0: t)
        dot.vy -= dotKick
    }

    /// Updates cursor tracking (`p` in top-left window points). `near` indicates proximity; `moved` resets the 2.4 s follow timeout.
    func pointer(_ p: CGPoint?, near: Bool, moved: Bool) {
        guard let p, !reducedMotion else { hover.inside = false; return }
        if moved || near != hover.inside { hover = (x: p.x, y: p.y, at: moved ? t : hover.at, inside: near) }
    }

    private var following: Bool { hover.inside && t - hover.at < M.followSeconds }

    // MARK: Typing Eyes

    private func newRow(_ t0: Double) -> Row {
        let length = PauliArt.typeWidth * (random() < 0.25 ? rnd(0.3, 0.55) : rnd(0.7, 1))
        let duration = M.rowTime * (0.55 + 0.45 * length / PauliArt.typeWidth)
        let count = max(3, Int((length / (PauliArt.typeThickness * 1.1)).rounded()))
        var walk: [Double] = [], acc = 0.0
        for _ in 0..<count { acc += rnd(0.5, 1.6); walk.append(acc) }
        return Row(length: length, t0: t0, duration: duration, count: count, steps: walk.map { $0 / acc * duration * 0.9 })
    }

    private func resetTyping() {
        rows = [newRow(t + 0.35)]
        typeSince = 0
        typeEvery = 3 + Int(random() * 3)
    }

    private func tickTyping(_ dt: Double) {
        if rows.isEmpty { resetTyping() }
        let i = rows.count - 1
        if t >= rows[i].t0 && !rows[i].done {
            let e = t - rows[i].t0
            var s = 0
            while s < rows[i].count && rows[i].steps[s] <= e { s += 1 }
            if s > rows[i].shown { rows[i].shown = s; keyT = t }
            if e >= rows[i].duration {
                rows[i].shown = rows[i].count
                rows[i].done = true
                typeSince += 1
                var wait = rnd(0.06, 0.16)
                if typeSince >= typeEvery { wait = rnd(0.8, 1.3); typeSince = 0; typeEvery = 3 + Int(random() * 3) }
                dot.vy -= 110
                for j in rows.indices { rows[j].slot += 1 }
                rows.append(newRow(t + wait))
            }
        }
        for j in rows.indices { rows[j].pos += (Double(rows[j].slot) - rows[j].pos) * Self.ease(20, dt) }
        rows.removeAll { $0.slot >= 3 && $0.pos > 2.97 }
    }

    // MARK: Eyes

    private func eyeTarget() -> EyeMode {
        if mode != .ground || t < eyeHoldUntil { return .squint }
        return pose == .typing ? .type : .block
    }

    /// Computes the active eye mode and scale factor: shrinks the previous eye over 0.11 s, then pops in the new eye with `backOut` until 0.43 s.
    private func eyeShown() -> (mode: EyeMode, k: Double) {
        let d = t - eye.t0
        if d < 0.11 { return (eye.from, 1 - Self.eio(d / 0.11)) }
        return (eye.to, Self.backOut(Self.seg(d, 0.11, 0.43)))
    }

    private func setEyes(_ m: EyeMode) {
        if eye.to == m { return }
        let cur = eyeShown()
        eye = (from: cur.mode, to: m, t0: t)
        if m == .type { resetTyping() }
    }

    // MARK: Stepping

    /// Advances simulation by `seconds` of wall time in fixed 1/60 s steps, clamping catch-up to 0.25 s (e.g., after system sleep).
    func advance(by seconds: Double) {
        accumulator += min(max(seconds, 0), 0.25)
        while accumulator >= Self.step {
            tick(Self.step)
            accumulator -= Self.step
        }
    }

    /// Advances the physics simulation by one timestep.
    func tick(_ dt: Double) {
        guard configured else { return }
        t += dt
        let P0 = P, V0 = V

        switch mode {
        case .held:
            // The window moves with the cursor, so the mascot only lifts in place while windowVelocity drives the inertia.
            lift += (M.liftUnits * scale - lift) * Self.ease(14, dt)
            ptr = Vec(x: holdPoint.x, y: holdPoint.y - lift)
            P.x = ptr.x - piv.x
            P.y = ptr.y - piv.y
            let k = Self.ease(25, dt)
            V.x += ((P.x - P0.x) / dt + windowVelocity.dx - V.x) * k
            V.y += ((P.y - P0.y) / dt + windowVelocity.dy - V.y) * k
            let c = Vec(x: -piv.x, y: -piv.y)   // Center relative to grab point
            let hang = Self.clamp(atan2(c.x, abs(c.y) + 1) * 0.35, -M.hangMax, M.hangMax)
            let target = Self.clamp(hang + V.x * M.swingPerVel, -M.swingMax, M.swingMax)
            let w2 = pow(Self.tau * M.swingHz, 2), h = dt / 4
            for _ in 0..<4 {
                thetaV += (-w2 * (theta - target) - M.swingDamp * thetaV) * h
                theta += thetaV * h
            }
            if abs(theta) > M.swingLimit {
                theta = theta > 0 ? M.swingLimit : -M.swingLimit
                if thetaV * theta > 0 { thetaV = 0 }
            }
        case .air:
            V.y += M.gravity * dt
            P.x += V.x * dt
            P.y += V.y * dt
            walls()
            springTheta(1.3, 5, dt)
            if V.y > 0 && bottomLocal() >= floorLocal() { landNow() }
        case .ground:
            lift = 0
            V.x *= exp(-9 * dt)
            P.x += V.x * dt
            walls()
            // Keep the mascot horizontally centered in the window after landing from a sway.
            P.x += (Self.clamp(size.width / 2, wallMin, wallMax) - P.x) * Self.ease(12, dt)
            let lt = t - land.t
            P.y = restY + land.off * exp(-14 * lt) + land.amp * exp(-M.landDecay * lt) * sin(Self.tau * M.landHz * lt)
            V.y = (P.y - P0.y) / dt
            springTheta(1.6, 6, dt)
        }

        // Apparent acceleration felt by secondary parts (subtracting gravity during freefall).
        let ax = (V.x - V0.x) / dt, ay = (V.y - V0.y) / dt - (mode == .air ? M.gravity : 0)
        let ka = Self.ease(30, dt)
        A.x += (ax - A.x) * ka
        A.y += (ay - A.y) * ka
        let mag = hypot(A.x, A.y)
        if mag > 18000 { A.x *= 18000 / mag; A.y *= 18000 / mag }
        let aL = rot(Vec(x: -A.x / scale, y: -A.y / scale), -theta)

        emo += ((mode == .ground ? (pose == .typing ? 0.2 : 0) : 1) - emo) * Self.ease(6, dt)
        Self.spring(&dot, 0, 0, Self.lerp(320, 210, emo), Self.lerp(20, 13, emo), aL.x, aL.y, dt)
        Self.limit(&dot, -40, 40, -70, 8)
        Self.spring(&body, 0, mode == .held ? 10 : 0, Self.lerp(300, 170, emo), Self.lerp(18, 11, emo), aL.x * 0.9, aL.y * 0.9, dt)
        Self.limit(&body, -16, 16, -8, 30)
        if mode == .ground { Self.limit(&body, -6, 6, -8, 12) }

        // Idle micro-animations: head tilt/shake, perk hop, and occasional dot hop.
        if !reducedMotion && mode == .ground {
            if pose == .idle {
                if t > tilt.at {
                    tilt = (at: t + rnd(12, 20), t0: t, kind: random() < 0.6 ? .tilt : .shake, dir: random() < 0.5 ? -1 : 1)
                }
                if t > perk.at { perk = (at: t + rnd(10, 18), t0: t) }
            }
            if t > dotHop { dotHop = t + rnd(14, 22); dot.vy -= rnd(360, 440) }
        }
        // Attention state: periodic small hop.
        if attentive && mode == .ground && t >= attentionNext {
            attentionNext = t + 2.2
            perk = (at: perk.at, t0: t)
            dot.vy -= 300
        }
        if t > blink.at {
            blink.t0 = t
            if !blink.second && random() < M.blinkDouble { blink.at = t + M.blinkGap; blink.second = true }
            else { blink.at = t + rnd(M.blinkMin, M.blinkMax); blink.second = false }
        }

        // Eye and head gaze tracking.
        let fw = toWorld(faceCenter.x, faceCenter.y)
        var dx = 0.0
        if following {
            dx = Self.clamp((hover.x - fw.x) / 260, -1, 1)
            let dy = Self.clamp((hover.y - fw.y) / 220, -1, 1)
            gaze.tx = 8 * dx
            gaze.ty = dy > 0 ? 4.5 * dy : 4 * dy
        } else if t > gaze.next {
            let big = random() < 0.36
            gaze.tx = big ? rnd(-7, 7) : rnd(-2.5, 2.5)
            gaze.ty = big ? rnd(-3.5, 3) : rnd(-1.2, 1.2)
            gaze.next = t + rnd(0.6, 2.2)
        }
        if mode != .ground { gaze.tx = 0; gaze.ty = 2 }
        gaze.x += (gaze.tx - gaze.x) * Self.ease(38, dt)
        gaze.y += (gaze.ty - gaze.y) * Self.ease(38, dt)
        wigF += (Self.deg(2.2) * dx - wigF) * Self.ease(4.5, dt)
        shx += (2.5 * dx - shx) * Self.ease(4.5, dt)

        setEyes(eyeTarget())
        if eye.to == .type { tickTyping(dt) }
    }

    private func springTheta(_ hz: Double, _ c: Double, _ dt: Double) {
        let w2 = pow(Self.tau * hz, 2), h = dt / 4
        for _ in 0..<4 {
            thetaV += (-w2 * theta - c * thetaV) * h
            theta += thetaV * h
        }
    }

    private func walls() {
        let a = wallMin, b = wallMax
        if P.x < a { P.x = a; V.x = abs(V.x) * 0.35 }
        if P.x > b { P.x = b; V.x = -abs(V.x) * 0.35 }
    }

    /// Ground Y coordinate in artboard units (moves farther below the feet when lifted).
    private func floorLocal() -> Double { faceCenter.y + (floorY - P.y) / scale }
    private func bottomLocal() -> Double { geometry().bodyBottom }

    private func landNow() {
        repivot(Vec(x: 0, y: restDist))
        let impact = Self.clamp(V.y / 1500, 0.25, 1)
        land = (t: t, amp: impact * M.landSquash * PauliArt.bodyHeight * scale, off: P.y - restY)
        mode = .ground
        eyeHoldUntil = t + 0.35
    }

    // MARK: Per-Frame Geometry (Artboard Units)

    private func geometry() -> Geometry {
        var g = Geometry()
        let ground = mode == .ground
        let fl = floorLocal()
        let face = PauliArt.face
        let breath = reducedMotion ? 0 : M.breathPx * (0.5 * sin(Self.tau * t / M.breathPeriod) - 0.5)
        let typing = eye.to == .type && ground
        let dip = 0.9 * Self.bump(Self.seg(t - keyT, 0, 0.09))
        let fall = ground ? 0 : min(0.05, abs(V.y) / 9000)
        g.faceDy = breath + (typing ? 0.8 + dip : 0)
        let compress = ground ? max(0, (P.y - restY) / scale) : 0
        g.faceScaleY = 1 + fall - 0.22 * compress / face.height - 0.5 * max(0, dot.y) / face.height
        g.faceBottom = face.maxY + g.faceDy
        g.faceTop = g.faceBottom - face.height * g.faceScaleY
        g.bodyTop = g.faceBottom + PauliArt.bodyGap + body.y
        g.bodyBottom = ground ? fl : g.bodyTop + PauliArt.bodyHeight * (1 + fall * 1.5)
        g.bodyScaleY = Self.clamp((g.bodyBottom - g.bodyTop) / PauliArt.bodyHeight, 0.6, 1.4)
        g.bodyRotation = ground ? 0 : Self.clamp(-body.x * 0.008, -0.22, 0.22)
        g.topShift = g.faceTop - face.minY

        // Head tilt/shake + subtle cursor-follow tilt + slight lean while typing.
        let tt = t - tilt.t0
        var wig = wigF
        if tilt.kind == .tilt {
            wig += Self.deg(4) * tilt.dir * Self.eio(Self.seg(tt, 0, 0.25)) * (1 - Self.eio(Self.seg(tt, 1.15, 1.45)))
        } else if tt < 1.4 {
            wig += Self.deg(3) * sin(Self.tau * 2.2 * tt) * exp(-2.5 * tt) * Self.seg(tt, 0, 0.08)
        }
        if typing { wig += Self.deg(1.2) }
        g.wig = wig
        g.eyeScale = 1 + 0.1 * Self.bump(Self.seg(t - perk.t0, 0, 0.5)) + (ground ? 0 : 0.06)
        let bd = t - blink.t0
        g.blink = bd < M.blinkDuration ? 1 - M.blinkDepth * Self.bump(bd / M.blinkDuration) : 1
        g.dotBob = reducedMotion ? 0 : M.dotBobPx * sin(Self.tau * t / M.dotBobPeriod)
        g.dotPulse = 1 + (reducedMotion ? 0 : M.dotPulse * sin(Self.tau * t / M.dotPulsePeriod))
        return g
    }

    /// Computes the render snapshot for the current simulation state.
    func frame() -> PauliFrame {
        let g = geometry()
        var f = PauliFrame()
        f.size = size
        f.scale = scale
        f.originX = P.x + piv.x
        f.originY = P.y + piv.y - hopPx()
        f.theta = theta
        f.pivX = piv.x
        f.pivY = piv.y
        f.bodyX = body.x
        f.bodyTop = g.bodyTop
        f.bodyRotation = g.bodyRotation
        f.bodyScaleY = g.bodyScaleY
        f.tilt = g.wig
        f.shiftX = shx
        f.faceBottom = g.faceBottom
        f.faceScaleY = g.faceScaleY

        // Eyes
        let shown = eyeShown()
        let k = shown.k
        let centers = PauliArt.eyes.map { CGPoint(x: $0.midX, y: $0.midY) }
        if k > 0.001 {
            switch shown.mode {
            case .block:
                for (i, e) in PauliArt.eyes.enumerated() {
                    let w = e.width * g.eyeScale * k, h = e.height * g.eyeScale * k * g.blink
                    f.eyeRects.append(CGRect(x: centers[i].x + gaze.x - w / 2, y: centers[i].y + gaze.y - h / 2, width: w, height: h))
                }
            case .squint:
                // Squint chevrons ("> <"): left eye points right, right eye points left.
                for (i, e) in PauliArt.eyes.enumerated() {
                    let w = e.width * 1.1 * k, h = e.height * 0.92 * k
                    let x = centers[i].x + gaze.x * 0.4, y = centers[i].y + gaze.y * 0.4, s = i == 0 ? 1.0 : -1.0
                    f.squints.append(.init(a: CGPoint(x: x - s * w / 2, y: y - h / 2), b: CGPoint(x: x + s * w / 2, y: y), c: CGPoint(x: x - s * w / 2, y: y + h / 2), width: e.width * 0.62 * k))
                }
            case .type:
                // Typing animation: new rows appear at the bottom, older rows scroll up and fade thinner, with a blinking cursor at the end.
                let cx = PauliArt.typeX0 + PauliArt.typeWidth / 2, cy = PauliArt.typeCenterY
                func place(_ r: CGRect) -> CGRect {   // Scale by k around (cx, cy), then apply subtle gaze offset
                    CGRect(x: cx + gaze.x * 0.3 + (r.minX - cx) * k, y: cy + (r.minY - cy) * k, width: r.width * k, height: r.height * k)
                }
                let th = PauliArt.typeThickness, base = cy + th * 0.9
                for (i, r) in rows.enumerated() {
                    let y = base - r.pos * PauliArt.typeGap, sc = 1 - Self.seg(r.pos, 2, 3)
                    let len = Double(r.shown) / Double(r.count) * r.length
                    if len > 0 && sc > 0 { f.eyeRects.append(place(CGRect(x: PauliArt.typeX0, y: y - th * sc / 2, width: len * sc, height: th * sc))) }
                    if i == rows.count - 1 {
                        let waiting = t < r.t0 || r.done
                        if !waiting || Int(floor(t * 2.4)) % 2 == 0 {
                            let cw = th * 1.1, ch = th * 1.7
                            let x = min(PauliArt.typeX0 + len + (len > 0 ? th * 0.6 : 0), PauliArt.typeX0 + PauliArt.typeWidth - cw)
                            f.eyeRects.append(place(CGRect(x: x, y: y - ch / 2, width: cw, height: ch)))
                        }
                    }
                }
            }
        }

        // Blue dot: stretches slightly along its velocity vector when flung.
        f.dotX = PauliArt.dotCenter.x + dot.x
        f.dotY = PauliArt.dotCenter.y + dot.y + g.topShift + g.dotBob
        f.dotStretch = min(M.dotStretchMax, hypot(dot.vx, dot.vy) / M.dotStretchPerVel)
        f.dotAngle = atan2(dot.vy, dot.vx)
        f.dotPulse = g.dotPulse

        // Ground shadow: shrinks and fades as the mascot lifts off the floor.
        let foot = toWorld(faceCenter.x, PauliArt.ground)
        let up = Self.clamp((floorY - foot.y) / 260, 0, 1)
        f.shadowX = foot.x
        f.shadowY = floorY
        f.shadowWidth = PauliArt.face.width * scale * 0.62 * (1 - 0.35 * up)
        f.shadowAlpha = 0.11 * (1 - 0.6 * up)
        return f
    }

    // MARK: Refresh Cadence

    /// True when position, rotation, springs, eye transitions, blink, tilt, gaze, and follow lean have all come to rest.
    /// Thresholds are sub-pixel (~0.3 px on a 2x display, where 1 px is ~1.4 artboard units).
    private var settled: Bool {
        abs(P.y - restY) < 0.05 && abs(theta) < 0.004 && abs(thetaV) < 0.05
            && abs(dot.x) < 0.25 && abs(dot.y) < 0.25 && abs(dot.vx) < 3 && abs(dot.vy) < 3
            && abs(body.x) < 0.25 && abs(body.y) < 0.25 && abs(body.vx) < 3 && abs(body.vy) < 3
            && t - eye.t0 > 0.5 && t >= eyeHoldUntil
            && t - blink.t0 > 0.22
            && t - tilt.t0 > 1.5 && t - perk.t0 > 0.55
            && abs(gaze.x - gaze.tx) < 0.15 && abs(gaze.y - gaze.ty) < 0.15
            && abs(wigF) < 0.002 && abs(shx) < 0.05
            && !following
    }

    /// Timestamp of the next scheduled idle event (blink, gaze shift, tilt, perk, or dot hop).
    private var nextEventAt: Double {
        var next = min(blink.at, following ? .infinity : gaze.next)
        if !reducedMotion { next = min(next, tilt.at, perk.at, dotHop) }
        return next
    }

    var activity: Activity {
        if mode != .ground || t - land.t < 1.3 { return .vigorous }
        if pose == .typing || attentive || lively || !settled { return .steady }
        return .calm(nextEventIn: max(0, nextEventAt - t))
    }

    /// Diagnostic snapshot for automated tests and `gui_state`.
    var debugState: [String: Any] {
        let eyes = eyeShown()
        return ["t": t, "mode": "\(mode)", "pose": "\(pose)", "eyes": "\(eyes.mode)", "eyeK": eyes.k, "theta": theta, "lift": lift,
                "settled": settled, "following": following, "rows": rows.count, "activity": "\(activity)"]
    }
}

// MARK: - Rendering

/// Renders a `PauliFrame` into a `CGContext` with top-left origin and downward Y (matching SwiftUI Canvas `withCGContext`), in points.
/// Adds subtle contrast halos so the mascot stays legible over any desktop background:
/// a soft dark shadow around the white face (for light backgrounds) and a soft light glow around the black body (for dark backgrounds).
enum PauliRender {
    static let ink = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    static let blue: CGColor = {
        let c = PauliArt.dotColor
        return CGColor(srgbRed: CGFloat((c >> 16) & 0xff) / 255, green: CGFloat((c >> 8) & 0xff) / 255, blue: CGFloat(c & 0xff) / 255, alpha: 1)
    }()
    /// Soft light halo around the black body (white, 22% alpha, blur 5).
    static let bodyGlow = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22)
    /// Soft dark shadow around the white face.
    static let faceShade = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22)

    static func draw(_ f: PauliFrame, in ctx: CGContext) {
        guard f.scale > 0 else { return }
        drawShadow(f, ctx)
        let fc = PauliArt.faceCenter
        ctx.saveGState()
        ctx.translateBy(x: f.originX, y: f.originY)
        ctx.rotate(by: f.theta)
        ctx.translateBy(x: -f.pivX, y: -f.pivY)
        ctx.scaleBy(x: f.scale, y: f.scale)
        ctx.translateBy(x: -fc.x, y: -fc.y)

        // Body
        ctx.saveGState()
        ctx.translateBy(x: PauliArt.bodyCenterX + f.bodyX, y: f.bodyTop)
        ctx.rotate(by: f.bodyRotation)
        ctx.scaleBy(x: 1 / f.bodyScaleY, y: f.bodyScaleY)
        ctx.translateBy(x: -PauliArt.bodyCenterX, y: -PauliArt.bodyTop)
        ctx.setShadow(offset: .zero, blur: 5, color: bodyGlow)
        ctx.setFillColor(ink)
        ctx.addPath(PauliArt.bodyPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Face, eyes, and floating dot (tilt and shift together)
        ctx.saveGState()
        ctx.translateBy(x: fc.x, y: fc.y)
        ctx.rotate(by: f.tilt)
        ctx.translateBy(x: -fc.x + f.shiftX, y: -fc.y)
        drawFace(f, ctx)
        drawDot(f, ctx)
        ctx.restoreGState()

        ctx.restoreGState()
    }

    private static func drawFace(_ f: PauliFrame, _ ctx: CGContext) {
        let face = PauliArt.face, fc = PauliArt.faceCenter
        ctx.saveGState()
        ctx.translateBy(x: fc.x, y: f.faceBottom)
        ctx.scaleBy(x: 1 / f.faceScaleY, y: f.faceScaleY)
        ctx.translateBy(x: -fc.x, y: -face.maxY)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 5, color: faceShade)
        ctx.setFillColor(white)
        ctx.addPath(CGPath(roundedRect: face, cornerWidth: PauliArt.faceRadius, cornerHeight: PauliArt.faceRadius, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.setFillColor(ink)
        ctx.setStrokeColor(ink)
        for r in f.eyeRects { ctx.fill(r) }
        if !f.squints.isEmpty {
            ctx.setLineCap(.butt)
            ctx.setLineJoin(.round)
            for s in f.squints {
                ctx.setLineWidth(s.width)
                ctx.move(to: s.a)
                ctx.addLine(to: s.b)
                ctx.addLine(to: s.c)
                ctx.strokePath()
            }
        }
        ctx.restoreGState()
    }

    private static func drawDot(_ f: PauliFrame, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: f.dotX, y: f.dotY)
        ctx.rotate(by: f.dotAngle)
        ctx.scaleBy(x: 1 + f.dotStretch, y: 1 / (1 + f.dotStretch))
        ctx.rotate(by: -f.dotAngle)
        let r = PauliArt.dotRadius * f.dotPulse
        ctx.setFillColor(blue)
        ctx.fillEllipse(in: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
        ctx.restoreGState()
    }

    /// Flat radial-gradient ground shadow.
    private static func drawShadow(_ f: PauliFrame, _ ctx: CGContext) {
        guard f.shadowWidth > 0.5, f.shadowAlpha > 0.001 else { return }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let colors = [CGColor(srgbRed: 0, green: 0, blue: 0, alpha: f.shadowAlpha), CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)] as CFArray
        guard let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) else { return }
        ctx.saveGState()
        ctx.translateBy(x: f.shadowX, y: f.shadowY)
        ctx.scaleBy(x: 1, y: 0.16)
        ctx.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: f.shadowWidth / 2, options: [])
        ctx.restoreGState()
    }
}
