import AppKit
import SwiftUI

// Voice bar layout and motion:
//   56 pt tall pill, 30 pt mic circle on the left, timer + waveform in the middle (2 pt bars, 4 pt gap, height 3 + level * 21), 20 pt check/close button on the right;
//   a 99 pt tall caption card tucked behind the pill extends downward while recording; while processing, the mic switches to a gradient and the center shows a gradient label;
//   a countdown chip appears above the pill during the final 15 seconds; hovering the checkmark reveals the finish hint; errors and empty results use a notice card with SF Symbols.

func hudColor(_ hex: UInt32, _ opacity: Double = 1) -> Color {
    Color(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255, opacity: opacity)
}

/// Minimal SVG path parser (M, L, H, V, C and relative variants, plus Z).
/// The mic, checkmark, and close icons are 24x24 vector paths rendered directly instead of bitmaps.
struct SVGPath: Shape {
    var d: String
    var box: CGFloat = 24

    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / box
        let dx = rect.minX + (rect.width - box * k) / 2, dy = rect.minY + (rect.height - box * k) / 2
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: dx + x * k, y: dy + y * k) }
        var path = Path()
        var tokens = SVGPath.tokens(d)[...]
        var cmd: Character = "M"
        var cur = CGPoint.zero, start = CGPoint.zero
        func number() -> CGFloat? {
            if case .number(let v)? = tokens.first { tokens = tokens.dropFirst(); return v }
            return nil
        }
        while let first = tokens.first {
            if case .command(let c) = first { cmd = c; tokens = tokens.dropFirst(); if c == "Z" || c == "z" { path.closeSubpath(); cur = start; continue } }
            let rel = cmd.isLowercase
            switch cmd {
            case "M", "m":
                guard let x = number(), let y = number() else { return path }
                cur = rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                start = cur
                path.move(to: pt(cur.x, cur.y))
                cmd = rel ? "l" : "L"   // Subsequent coordinate pairs after M are treated as L
            case "L", "l":
                guard let x = number(), let y = number() else { return path }
                cur = rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: pt(cur.x, cur.y))
            case "H", "h":
                guard let x = number() else { return path }
                cur.x = rel ? cur.x + x : x
                path.addLine(to: pt(cur.x, cur.y))
            case "V", "v":
                guard let y = number() else { return path }
                cur.y = rel ? cur.y + y : y
                path.addLine(to: pt(cur.x, cur.y))
            case "C", "c":
                guard let x1 = number(), let y1 = number(), let x2 = number(), let y2 = number(), let x = number(), let y = number() else { return path }
                let o = rel ? cur : .zero
                path.addCurve(to: pt(o.x + x, o.y + y), control1: pt(o.x + x1, o.y + y1), control2: pt(o.x + x2, o.y + y2))
                cur = CGPoint(x: o.x + x, y: o.y + y)
            default:
                return path   // Unrecognized command: stop drawing here
            }
        }
        return path
    }

    enum Token: Equatable { case command(Character), number(CGFloat) }

    static func tokens(_ d: String) -> [Token] {
        var out: [Token] = []
        let chars = Array(d)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isLetter && c != "e" && c != "E" { out.append(.command(c)); i += 1; continue }
            if c == "-" || c == "+" || c == "." || c.isNumber {
                var j = i + 1
                var seenDot = c == "."
                while j < chars.count {
                    let n = chars[j]
                    if n.isNumber { j += 1 } else if n == ".", !seenDot { seenDot = true; j += 1 } else if (n == "e" || n == "E") { j += 1; if j < chars.count, chars[j] == "-" || chars[j] == "+" { j += 1 } } else { break }
                }
                if let v = Double(String(chars[i..<j])) { out.append(.number(CGFloat(v))) }
                i = j
                continue
            }
            i += 1   // Whitespace or comma
        }
        return out
    }
}

enum HudIcon {
    static let mic = "M17 11C17 13.7614 14.7614 16 12 16C9.23858 16 7 13.7614 7 11V7C7 4.23858 9.23858 2 12 2"
    static let micStand = "M20 11C20 15.4183 16.4183 19 12 19M12 19C7.58172 19 4 15.4183 4 11M12 19V22"
    static let micSparkle = "M14.3327 4.64612C15.5394 4.49594 16.4959 3.53944 16.6461 2.33267C16.6689 2.14999 16.8159 2 17 2C17.1841 2 17.3311 2.14999 17.3539 2.33267C17.5041 3.53944 18.4606 4.49594 19.6673 4.64612C19.85 4.66885 20 4.81591 20 5C20 5.1841 19.85 5.33115 19.6673 5.35388C18.4606 5.50406 17.5041 6.46056 17.3539 7.66733C17.3311 7.85001 17.1841 8 17 8C16.8159 8 16.6689 7.85001 16.6461 7.66733C16.4959 6.46056 15.5394 5.50406 14.3327 5.35388C14.15 5.33115 14 5.1841 14 5C14 4.81591 14.15 4.66885 14.3327 4.64612Z"
    static let check = "M20 6 9 17l-5-5"
    static let cross = "M18 6 6 18M6 6l12 12"
}

/// Voice bar geometry constants (points).
enum HudMetrics {
    static let pillHeight: CGFloat = 56
    static let cardHeight: CGFloat = 99
    static let insetX: CGFloat = 44
    static let insetTop: CGFloat = 72      // Top headroom for countdown and finish-hint chips
    static let insetBottom: CGFloat = 40
    static let minWidth: CGFloat = 240
    static let maxWidth: CGFloat = 500
    static let fallbackWidth: CGFloat = 435
    static let gap: CGFloat = 8
    static let screenMargin: CGFloat = 8
    static let fallbackBottomMargin: CGFloat = 44

    static var canvasHeight: CGFloat { insetTop + cardHeight + insetBottom }
    static func canvasWidth(_ content: CGFloat) -> CGFloat { content + insetX * 2 }
    /// Waveform track width: pill width - 4 border - 26 padding - 40 mic - 20 action button - 36 clock - 31 waveform margins.
    static func waveWidth(_ content: CGFloat) -> CGFloat { content - 157 }
    /// Number of visible bars (2 pt wide, 4 pt gap), clamped to 8...64.
    static func visibleBars(_ content: CGFloat) -> Int { max(8, min(64, Int((waveWidth(content) + 4) / 6))) }
}

struct VoiceHudView: View {
    @ObservedObject var model: VoiceHudModel
    var contentWidth: CGFloat
    var onFinish: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onNoticeHold: (Bool) -> Void = { _ in }
    var onNoticeAction: (VoiceNotice.Target) -> Void = { _ in }
    /// Renders a single static frame (for snapshots and selfcheck) without entrance animations.
    var isStatic = false
    /// Forces the finish hint visible in static renders (normally shown only while hovering the checkmark).
    var showHint = false

    var body: some View {
        ZStack(alignment: .top) {
            if model.phase != .hidden {
                content.id(model.presentation)
            }
        }
        .frame(width: HudMetrics.canvasWidth(contentWidth), height: HudMetrics.canvasHeight, alignment: .top)
    }

    @ViewBuilder private var content: some View {
        ZStack(alignment: .top) {
            if model.phase == .notice, let notice = model.notice {
                NoticeCard(notice: notice, dismissing: model.noticeDismissing, isStatic: isStatic, onHold: onNoticeHold, onAction: onNoticeAction)
                    .frame(width: contentWidth, height: HudMetrics.pillHeight)   // Align notice card vertically with the pill centerline
            } else {
                PillStack(model: model, width: contentWidth, isStatic: isStatic, showHint: showHint, onFinish: onFinish, onDismiss: onDismiss)
            }
        }
        .padding(.top, HudMetrics.insetTop)
        .frame(width: contentWidth, alignment: .top)
    }
}

// MARK: - Pill, caption card, and top overlays

private struct PillStack: View {
    @ObservedObject var model: VoiceHudModel
    var width: CGFloat
    var isStatic: Bool
    var onFinish: () -> Void
    var onDismiss: () -> Void
    @State private var appeared: Bool
    @State private var hoverFinish: Bool

    init(model: VoiceHudModel, width: CGFloat, isStatic: Bool, showHint: Bool = false, onFinish: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.model = model
        self.width = width
        self.isStatic = isStatic
        self.onFinish = onFinish
        self.onDismiss = onDismiss
        _appeared = State(initialValue: isStatic)   // Static renders skip onAppear, so start in the settled state
        _hoverFinish = State(initialValue: showHint)
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var working: Bool { model.phase == .processing }
    private var cardOpen: Bool { model.showCard && model.phase == .recording && !model.leaving }
    private var showClose: Bool { working || model.silent }

    var body: some View {
        ZStack(alignment: .top) {
            card
            pill
            overlays
        }
        .frame(width: width, height: HudMetrics.cardHeight, alignment: .top)
        .onAppear {
            if isStatic || reduceMotion { appeared = true; return }
            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.5)) { appeared = true }
        }
    }

    // Card tucked behind the pill: extends 43 pt downward while recording to show listening dots, silence prompt, or live caption.
    private var card: some View {
        RoundedRectangle(cornerRadius: cardOpen ? 30 : 28, style: .continuous)
            .fill(LinearGradient(colors: [.white.opacity(0.88), .white.opacity(0.6)], startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: cardOpen ? 30 : 28, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 2))
            .overlay(alignment: .bottom) {
                CaptionLine(model: model)
                    .frame(height: HudMetrics.cardHeight - HudMetrics.pillHeight)
                    .opacity(cardOpen ? 1 : 0)
                    .animation(.easeOut(duration: 0.3).delay(cardOpen ? 0.5 : 0), value: cardOpen)
            }
            .frame(height: cardOpen ? HudMetrics.cardHeight : HudMetrics.pillHeight)
            .background(OuterShadow(shape: RoundedRectangle(cornerRadius: cardOpen ? 30 : 28, style: .continuous), color: .black.opacity(0.15), blur: 30, y: 2))
            .opacity(model.phase == .recording || model.phase == .processing ? (model.leaving ? 0 : 1) : 0)
            .animation(cardOpen ? .timingCurve(0.65, 0, 0.35, 1, duration: 0.55).delay(isStatic ? 0 : 0.28) : .timingCurve(0.65, 0, 0.35, 1, duration: 0.4), value: cardOpen)
            .animation(.easeOut(duration: 0.25).delay(0.08), value: model.leaving)
    }

    private var pill: some View {
        HStack(spacing: 0) {
            LeadingMark(working: working, waiting: model.waiting && model.phase == .recording, motion: !reduceMotion)
                .frame(width: 30, height: 30)
                .padding(.trailing, 10)
            ZStack {
                // Fade out clock and bars over 320 ms (50 ms delay), then fade in the processing label over 420 ms after 300 ms to avoid overlap.
                MiddleBar(model: model)
                    .opacity(working || model.leaving ? 0 : 1)
                    .animation(.easeIn(duration: working ? 0.32 : 0.2).delay(working ? 0.05 : 0), value: working)
                    .animation(.easeIn(duration: 0.2), value: model.leaving)
                if working {
                    WorkingLabel(text: L("voice.hud.recognizing"), motion: !reduceMotion)
                        .transition(.opacity.combined(with: .offset(y: 5)))
                }
            }
            .animation(isStatic ? nil : .timingCurve(0.22, 0.61, 0.21, 1, duration: 0.42).delay(0.3), value: working)
            .frame(maxWidth: .infinity)
            ActionSlot(showClose: showClose, hidden: model.leaving, isStatic: isStatic, onFinish: onFinish, onDismiss: onDismiss, hovering: $hoverFinish)
                .frame(width: 20, height: 20)
        }
        .padding(.leading, 12).padding(.trailing, 14)
        .frame(width: width, height: HudMetrics.pillHeight)
        .background(Capsule().fill(Color.white.opacity(0.86)))
        .background(Capsule().fill(.ultraThinMaterial))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.95), lineWidth: 2))
        .background(PillShadow())
        // Enter: expand from the mic on the left; exit: collapse toward the mic and fade out.
        .mask(alignment: .leading) {
            Capsule().frame(width: model.leaving ? 58 : width, height: HudMetrics.pillHeight + 40)
                .animation(isStatic ? nil : .timingCurve(0.65, 0, 0.35, 1, duration: 0.46), value: model.leaving)
        }
        .opacity(appeared ? (model.leaving ? 0 : 1) : 0)
        .animation(isStatic ? nil : .timingCurve(0.65, 0, 0.35, 1, duration: 0.2).delay(model.leaving ? 0.18 : 0), value: model.leaving)
        .blur(radius: appeared ? 0 : 6)
        .scaleEffect(x: appeared ? 1 : 0.62, y: 1, anchor: UnitPoint(x: 29 / max(width, 1), y: 0.5))
        .offset(y: appeared ? 0 : 8)
    }

    // Top overlay chips: final-15s countdown and hover finish hint.
    private var overlays: some View {
        ZStack(alignment: .top) {
            if let remaining = model.countdown, model.phase == .recording {
                CountdownChip(remaining: remaining)
                    .offset(y: -(54 - 12))
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
            if hoverFinish, !working, !model.leaving, !model.finishHint.isEmpty {
                HintChip(text: model.finishHint)
                    .offset(y: model.countdown != nil ? -(54 + 30 - 10) : -(30 + 10))
                    .transition(.opacity.combined(with: .offset(y: 5)))
            }
        }
        .frame(width: width, height: HudMetrics.pillHeight, alignment: .top)
        .animation(.easeOut(duration: 0.22), value: hoverFinish)
        .animation(.easeOut(duration: 0.3), value: model.countdown)
    }
}

// MARK: Pill components

/// Draws an exterior-only drop shadow like CSS box-shadow: because the shape itself is translucent white, an unmasked shadow behind it would bleed through and tint the surface gray.
/// `blur` follows CSS blur radius (sigma is half); negative `spread` contracts the shadow.
private struct OuterShadow<S: InsettableShape>: View {
    var shape: S
    var color: Color
    var blur: CGFloat
    var y: CGFloat = 0
    var spread: CGFloat = 0

    var body: some View {
        shape.inset(by: -spread)
            .fill(color)
            .blur(radius: blur / 2)
            .offset(y: y)
            .mask {
                Rectangle().fill(.black).padding(-400)
                    .overlay { shape.fill(.black).blendMode(.destinationOut) }
                    .compositingGroup()
            }
            .allowsHitTesting(false)
    }
}

/// Matches CSS `0 1px 10px rgba(0,16,48,.08), 0 10px 24px -8px rgba(0,16,48,.2)`: SwiftUI has no spread parameter, so the second layer uses an inset, offset, blurred copy.
private struct PillShadow: View {
    var body: some View {
        ZStack {
            OuterShadow(shape: Capsule(), color: hudColor(0x001030, 0.08), blur: 10, y: 1)
            OuterShadow(shape: Capsule(), color: hudColor(0x001030, 0.2), blur: 24, y: 10, spread: -8)
        }
    }
}

private struct LeadingMark: View {
    var working: Bool
    var waiting: Bool
    var motion: Bool

    var body: some View {
        ZStack {
            if waiting && !working && motion { IdlePulse() }
            Circle().fill(hudColor(0x1a1a1a)).opacity(working ? 0 : 1)
            Circle()
                .fill(LinearGradient(stops: [.init(color: hudColor(0x3975ff), location: 0), .init(color: hudColor(0xc893f1), location: 0.49), .init(color: hudColor(0xff9b4f), location: 1)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: hudColor(0xc893f1, 0.35), radius: 4)
                .opacity(working ? 1 : 0)
            ZStack {
                SVGPath(d: HudIcon.mic).stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                SVGPath(d: HudIcon.micStand).stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                SVGPath(d: HudIcon.micSparkle).stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
            .foregroundStyle(.white)
            .frame(width: 19, height: 19)
            if working && motion { Orbs() }
        }
        .animation(.easeInOut(duration: 0.3), value: working)
        .scaleEffect(working && motion ? 1.02 : 1)
    }
}

/// Ripple ring expanding around the mic while waiting for speech (1.8 s cycle: expands over first 70%, rests for 30%).
private struct IdlePulse: View {
    var body: some View {
        TimelineView(.animation) { context in
            let p = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
            let e = 1 - pow(1 - min(p / 0.7, 1), 2)
            Circle()
                .stroke(hudColor(0x1a1a1a, 0.28 * (1 - e)), lineWidth: 8 * e + 0.01)
                .frame(width: 30 + 8 * e, height: 30 + 8 * e)
        }
        .allowsHitTesting(false)
    }
}

/// Colored particles orbiting the mic while processing, approximated with piecewise interpolation.
private struct Orbs: View {
    struct Orb { var size: CGFloat; var color: UInt32; var x: CGFloat; var y: CGFloat; var x2: CGFloat; var y2: CGFloat; var kind: Int; var duration: Double; var delay: Double }
    static let all: [Orb] = [
        Orb(size: 3, color: 0x87ACEB, x: 14, y: -19, x2: 20, y2: -12, kind: 1, duration: 3.6, delay: -0.4),
        Orb(size: 2, color: 0xFFC38F, x: 22, y: 8, x2: 16, y2: 14, kind: 0, duration: 2.9, delay: -1.1),
        Orb(size: 1.5, color: 0xFFC38F, x: 17, y: 3, x2: 24, y2: -1, kind: 2, duration: 3.3, delay: -2.2),
        Orb(size: 1.5, color: 0xFFAEAE, x: 1, y: 18, x2: -6, y2: 14, kind: 1, duration: 3.1, delay: -1.7),
        Orb(size: 2, color: 0x9796C6, x: -21, y: -4, x2: -14, y2: -13, kind: 2, duration: 3.8, delay: -0.8),
        Orb(size: 1.5, color: 0xB7A6F2, x: -12, y: 13, x2: -19, y2: 6, kind: 0, duration: 2.7, delay: -2.5),
        Orb(size: 1, color: 0xFFD9B8, x: 8, y: -13, x2: 2, y2: -18, kind: 2, duration: 3, delay: -1.4),
        Orb(size: 1, color: 0x8FD0FF, x: -7, y: -16, x2: -13, y2: -9, kind: 1, duration: 3.5, delay: -2.9),
    ]

    /// Keyframes: normalized time, (x, y) offset, scale, opacity.
    static func keys(_ o: Orb) -> [(t: Double, x: CGFloat, y: CGFloat, s: CGFloat, a: Double)] {
        switch o.kind {
        case 0: return [(0, o.x * 0.28, o.y * 0.28, 0.42, 0.5), (0.38, o.x, o.y, 1, 1), (0.62, o.x2, o.y2, 0.86, 0.92), (1, o.x * 0.28, o.y * 0.28, 0.42, 0.5)]
        case 1: return [(0, o.x, o.y, 0.9, 0.85), (0.25, o.x2, o.y * -0.55, 1.12, 1), (0.5, o.x * -0.5, o.y2, 0.78, 0.7), (0.75, o.x2 * -0.65, o.y2 * -0.45, 1.02, 0.95), (1, o.x, o.y, 0.9, 0.85)]
        default: return [(0, o.x2 * 0.3, o.y2 * 0.3, 0.5, 0.45), (0.3, o.x, o.y, 1.15, 1), (0.55, o.x * 0.72, o.y2 * 1.15, 0.9, 0.85), (0.8, o.x2, o.y2, 1.05, 1), (1, o.x2 * 0.3, o.y2 * 0.3, 0.5, 0.45)]
        }
    }

    static func pose(_ o: Orb, at time: Double) -> (x: CGFloat, y: CGFloat, s: CGFloat, a: Double) {
        let k = keys(o)
        var p = (time + o.delay).truncatingRemainder(dividingBy: o.duration) / o.duration
        if p < 0 { p += 1 }
        for i in 0..<(k.count - 1) where p >= k[i].t && p <= k[i + 1].t {
            let u = (p - k[i].t) / (k[i + 1].t - k[i].t)
            let e = CGFloat(u * u * (3 - 2 * u))
            let a = k[i], b = k[i + 1]
            return (a.x + (b.x - a.x) * e, a.y + (b.y - a.y) * e, a.s + (b.s - a.s) * e, a.a + (b.a - a.a) * Double(e))
        }
        return (k[0].x, k[0].y, k[0].s, k[0].a)
    }

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(Array(Orbs.all.enumerated()), id: \.offset) { _, orb in
                    let pose = Orbs.pose(orb, at: t)
                    Circle().fill(hudColor(orb.color))
                        .frame(width: orb.size, height: orb.size)
                        .scaleEffect(pose.s)
                        .opacity(pose.a)
                        .hueRotation(.degrees((t.truncatingRemainder(dividingBy: 9) / 9) * 360))
                        .offset(x: pose.x, y: pose.y)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct MiddleBar: View {
    @ObservedObject var model: VoiceHudModel

    var body: some View {
        HStack(spacing: 0) {
            Text(model.clock)
                .font(.system(size: 12, weight: .light).monospacedDigit())
                .foregroundStyle(.black)
                .frame(width: 36)
            HStack(spacing: 4) {
                ForEach(Array(model.bars.suffix(model.visibleBars).enumerated()), id: \.offset) { _, h in
                    Capsule()
                        .fill(LinearGradient(colors: [hudColor(0x5d7f9d), hudColor(0xb3b3b3)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 2, height: h)
                }
            }
            .animation(.easeOut(duration: 0.14), value: model.bars)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .frame(height: 26)
            .clipped()
            .padding(.leading, 24).padding(.trailing, 7)
        }
        .frame(height: 26)
    }
}

/// Processing indicator centered in the pill: animated dots framing a flowing orange-to-violet gradient label.
private struct WorkingLabel: View {
    var text: String
    var motion: Bool
    static let stops: [Gradient.Stop] = [
        .init(color: hudColor(0xff6900), location: 0), .init(color: hudColor(0xffb25e), location: 0.18),
        .init(color: hudColor(0x7d76ff), location: 0.42), .init(color: hudColor(0xe48bff), location: 0.66),
        .init(color: hudColor(0xff9b4f), location: 0.84), .init(color: hudColor(0xff6900), location: 1),
    ]

    var body: some View {
        HStack(spacing: 10) {
            dots(0..<3)
            slidingGradient.mask(Text(text).font(.system(size: 21.5)).fixedSize())
                .frame(width: textWidth, height: 32)
            dots(3..<6)
        }
        .padding(.leading, 6)
    }

    // Approximate width at ~22 pt per character; the gradient layer only needs a roughly matching canvas.
    private var textWidth: CGFloat { CGFloat(text.count) * 22 + 4 }

    private func dots(_ range: Range<Int>) -> some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(Array(range), id: \.self) { i in
                    let p = motion ? ((t - Double(i) * 0.12).truncatingRemainder(dividingBy: 1.2) / 1.2 + 1).truncatingRemainder(dividingBy: 1) : 0.45
                    let bump = p < 0.45 ? sin(p / 0.45 * .pi / 2) : cos((p - 0.45) / 0.55 * .pi / 2)   // 0.3 → 1 → 0.3
                    Circle().fill(hudColor(0xff9b4f))
                        .frame(width: 3, height: 3)
                        .scaleEffect(0.5 + 0.85 * bump)
                        .opacity(0.3 + 0.7 * bump)
                }
            }
        }
    }

    /// Horizontally sliding gradient: two 3x-wide copies side by side slide over a 4 s loop with matching endpoints.
    private var slidingGradient: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let phase = motion ? t.truncatingRemainder(dividingBy: 4) / 4 : 0
            GeometryReader { g in
                let w = max(g.size.width, 1) * 3
                HStack(spacing: 0) {
                    LinearGradient(stops: WorkingLabel.stops, startPoint: .leading, endPoint: .trailing).frame(width: w)
                    LinearGradient(stops: WorkingLabel.stops, startPoint: .leading, endPoint: .trailing).frame(width: w)
                }
                .offset(x: -w + w * phase)
            }
        }
    }
}

/// Right-side 20 pt action button: checkmark (finish and recognize) during active speech, or close (discard) when silent or processing.
private struct ActionSlot: View {
    var showClose: Bool
    var hidden: Bool
    var isStatic = false
    var onFinish: () -> Void
    var onDismiss: () -> Void
    @Binding var hovering: Bool

    var body: some View {
        ZStack {
            if isStatic {
                button(icon: HudIcon.check, visible: !showClose, action: onFinish, label: L("common.done"))
            } else {
                button(icon: HudIcon.check, visible: !showClose, action: onFinish, label: L("common.done"))
                    .onHoverArea { hovering = $0 }
            }
            button(icon: HudIcon.cross, visible: showClose, action: onDismiss, label: L("voice.hud.discard_recording"))
        }
        .opacity(hidden ? 0 : 1)
        .animation(.easeIn(duration: 0.2), value: hidden)
    }

    private func button(icon: String, visible: Bool, action: @escaping () -> Void, label: String) -> some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(hudColor(0x1a1a1a), lineWidth: 1)
                SVGPath(d: icon).stroke(style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                    .frame(width: 10, height: 10)
                    .foregroundStyle(hudColor(0x2b2b2b))
            }
            .frame(width: 20, height: 20)
            .contentShape(Rectangle().inset(by: -12))
        }
        .buttonStyle(.plain)
        .opacity(visible ? 0.5 : 0)
        .scaleEffect(visible ? 1 : 0.75)
        .allowsHitTesting(visible)
        .animation(.easeInOut(duration: visible ? 0.2 : 0.3), value: visible)
        .accessibilityLabel(label)
    }
}

/// SwiftUI's onHover may not fire on non-activating panels; use an AppKit NSTrackingArea (.activeAlways) to track mouse entry and exit reliably.
private struct HoverArea: NSViewRepresentable {
    var onChange: (Bool) -> Void

    final class Tracker: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var area: NSTrackingArea?
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let a = NSTrackingArea(rect: bounds.insetBy(dx: -12, dy: -12), options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(a)
            area = a
        }
        override func mouseEntered(with event: NSEvent) { onChange(true) }
        override func mouseExited(with event: NSEvent) { onChange(false) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }   // Track hover without blocking clicks
    }

    func makeNSView(context: Context) -> Tracker {
        let v = Tracker()
        v.onChange = onChange
        return v
    }

    func updateNSView(_ nsView: Tracker, context: Context) { nsView.onChange = onChange }
}

private extension View {
    func onHoverArea(_ change: @escaping (Bool) -> Void) -> some View {
        background(HoverArea(onChange: change))
    }
}

// MARK: Caption card, countdown, and hints

/// Single-line content inside the caption card: bouncing dots while waiting, "no sound" prompt on prolonged silence, or the trailing live caption.
private struct CaptionLine: View {
    @ObservedObject var model: VoiceHudModel

    var body: some View {
        HStack(spacing: 0) {
            if !model.caption.isEmpty {
                Text(model.caption).font(.system(size: 15)).foregroundStyle(hudColor(0x1a1a1a)).lineLimit(1).truncationMode(.head)
                Caret(blinking: true)
            } else if model.silent {
                Text(L("voice.hud.no_sound")).font(.system(size: 15)).foregroundStyle(hudColor(0x6c6c6c, 0.4))
            } else {
                Listening()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.4), value: model.silent)
    }
}

private struct Caret: View {
    var blinking: Bool
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let opacity = blinking ? (t.truncatingRemainder(dividingBy: 1.05) < 0.5 ? 1.0 : 0) : 0.6 + 0.4 * cos(t / 1.5 * 2 * .pi)
            Capsule().fill(hudColor(0xff791b)).frame(width: 2, height: 14).opacity(opacity).padding(.leading, 1)
        }
    }
}

private struct Listening: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 7) {
                Caret(blinking: false)
                ForEach(0..<3, id: \.self) { i in
                    let p = ((t - Double(i) * 0.15).truncatingRemainder(dividingBy: 0.9) / 0.9 + 1).truncatingRemainder(dividingBy: 1)
                    let lift = p < 0.3 ? sin(p / 0.3 * .pi / 2) : max(0, cos((p - 0.3) / 0.7 * .pi / 2))
                    Circle().fill(hudColor(0xb9bdc3)).frame(width: 4, height: 4)
                        .offset(y: -4 * lift).opacity(0.45 + 0.55 * lift)
                }
            }
        }
    }
}

private struct CountdownChip: View {
    var remaining: Int
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text("\(remaining)s").font(.system(size: 15, weight: .semibold).monospacedDigit()).foregroundStyle(hudColor(0xff6a00))
            Text(L("voice.hud.ending_soon")).font(.system(size: 12, weight: .medium)).foregroundStyle(hudColor(0x3a3a3a))
        }
        .padding(.horizontal, 15).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.86)))
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.65), lineWidth: 1))
        .background(OuterShadow(shape: RoundedRectangle(cornerRadius: 16, style: .continuous), color: hudColor(0x14161e, 0.16), blur: 32, y: 12))
        .background(OuterShadow(shape: RoundedRectangle(cornerRadius: 16, style: .continuous), color: hudColor(0x14161e, 0.08), blur: 8, y: 2))
        .fixedSize()
    }
}

private struct HintChip: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(hudColor(0x1a1a1a)).tracking(0.12)
            .padding(.leading, 12).padding(.trailing, 12).padding(.vertical, 7)
            .background(Capsule().fill(Color.white.opacity(0.82)))
            .background(Capsule().fill(.ultraThinMaterial))
            .overlay(Capsule().strokeBorder(.white.opacity(0.65), lineWidth: 1))
            .background(OuterShadow(shape: Capsule(), color: hudColor(0x14161e, 0.14), blur: 28, y: 10))
            .background(OuterShadow(shape: Capsule(), color: hudColor(0x14161e, 0.08), blur: 8, y: 2))
            .fixedSize()
    }
}

/// Rounded notice card centered at the pill position for errors, empty results, or missing permissions.
private struct NoticeCard: View {
    var notice: VoiceNotice
    var dismissing: Bool
    var isStatic: Bool
    var onHold: (Bool) -> Void
    var onAction: (VoiceNotice.Target) -> Void
    @State private var appeared: Bool

    init(notice: VoiceNotice, dismissing: Bool, isStatic: Bool, onHold: @escaping (Bool) -> Void, onAction: @escaping (VoiceNotice.Target) -> Void) {
        self.notice = notice
        self.dismissing = dismissing
        self.isStatic = isStatic
        self.onHold = onHold
        self.onAction = onAction
        _appeared = State(initialValue: isStatic)
    }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: notice.kind == .warning ? "exclamationmark.triangle" : "info.circle")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(notice.kind == .warning ? hudColor(0xff6a00) : hudColor(0x1a1a1a, 0.75))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(hudColor(0x1a1a1a)).lineLimit(1)
                if !notice.message.isEmpty {
                    Text(notice.message).font(.system(size: 11.5)).foregroundStyle(hudColor(0x6c6c6c)).lineLimit(1)
                }
                if !notice.action.isEmpty {
                    if let target = notice.target {
                        Button { onAction(target) } label: {
                            Text(notice.action).font(.system(size: 11.5, weight: .medium)).underline().foregroundStyle(hudColor(0xff6666))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(notice.action).font(.system(size: 11.5)).foregroundStyle(hudColor(0xff6a00)).lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: 340, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.88)))
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.65), lineWidth: 1))
        .background(OuterShadow(shape: RoundedRectangle(cornerRadius: 18, style: .continuous), color: hudColor(0x14161e, 0.18), blur: 44, y: 16))
        .background(OuterShadow(shape: RoundedRectangle(cornerRadius: 18, style: .continuous), color: hudColor(0x14161e, 0.09), blur: 10, y: 3))
        .opacity(appeared && !dismissing ? 1 : 0)
        .scaleEffect(appeared && !dismissing ? 1 : (dismissing ? 0.98 : 0.95))
        .offset(y: appeared ? (dismissing ? -4 : 0) : 8)
        .onHover { onHold($0) }
        .onAppear {
            if isStatic { appeared = true; return }
            withAnimation(.timingCurve(0.22, 0.61, 0.21, 1, duration: 0.34)) { appeared = true }
        }
        .animation(.timingCurve(0.22, 0.61, 0.21, 1, duration: 0.3), value: dismissing)
    }
}
