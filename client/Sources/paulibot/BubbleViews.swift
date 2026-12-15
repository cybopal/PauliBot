import AppKit
import Combine
import SwiftUI

// Visual styling for conversation bubbles: solid white cards, generous corner radius, soft shadows,
// dark pill buttons, light spring entrance; user messages are dark (#1A1A1A, matching primary buttons),
// and the accent color is the mascot's orange (#FF791B).

/// Observable UI state for the conversation window. Updated by CompanionController (Companion.swift); read-only to views.
@MainActor
final class CompanionModel: ObservableObject {
    @Published var result = BubbleBuilder.Result()
    @Published var inputOpen = false
    /// Whether bubbles appear above the mascot (newest at bottom, closest to mascot) or below (newest at top).
    @Published var above = true
    /// When the mascot is on the right half of the screen, agent bubbles align trailing and user bubbles leading.
    @Published var trailing = true
    /// X coordinate of the mascot's head center in window coordinates (from the left edge).
    @Published var tailX: CGFloat = CompanionGeometry.windowWidth - 70
    /// Maximum content height available inside the conversation window.
    @Published var contentHeight: CGFloat = 600
    /// Bubble IDs whose Steps disclosure is currently expanded.
    @Published var expanded: Set<String> = []
    /// Whether the pointer is hovering over a bubble (pauses auto-close and reveals dismiss buttons).
    /// Computed by the controller from global pointer coordinates (ClickThrough.swift) since pass-through windows miss hover events.
    @Published var hovering = false
    /// ID of the bubble currently under the pointer (controls its corner dismiss button).
    @Published var hoveredID: String?
    /// Interactive hot areas and visible scroll viewport measured in window coordinates; changes trigger click-through recalculation.
    var hotAreas: [HotArea] = []
    var hotViewport: CGRect?
    var hotChanged: () -> Void = {}
    /// Invoked when the pointer moves inside the window while it is accepting mouse events.
    var pointerMoved: () -> Void = {}
    /// Incremented whenever the input field should reclaim keyboard focus.
    @Published var focusToken = 0
    /// Mascot pixel scale (points per cell, fixed) and optional badge read by the mascot window.
    let cell = PauliMetrics.cell
    @Published var badge: MascotBadge?

    var perform: (BubbleAction) -> Void = { _ in }
    var dismiss: () -> Void = {}
    var dismissBubble: (String) -> Void = { _ in }
    var closeInput: () -> Void = {}
    var copy: (String) -> Void = { _ in }
    var reply: () -> Void = {}

    func toggleSteps(_ id: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        }
    }
}

enum BubbleStyle {
    static let ink = Color.black.opacity(0.85)
    static let secondary = Color.black.opacity(0.5)
    static let userFill = hudColor(0x1A1A1A)
    static let accent = hudColor(0xFF791B)
    static let card = Color.white
    static let corner: CGFloat = 18
    static let bubbleMax: CGFloat = 288
}

/// Speech bubble silhouette: rounded rectangle with an optional tail on the top or bottom edge pointing toward the mascot.
struct BubbleShape: Shape {
    var corner: CGFloat = BubbleStyle.corner
    var tailEdge: VerticalEdge?
    /// X coordinate of the tail tip measured from the shape's left edge.
    var tailX: CGFloat = 0
    static let tailWidth: CGFloat = 14
    static let tailHeight: CGFloat = 8

    /// Draws the entire outline in a single continuous subpath so stroking leaves no seam between the bubble and its tail.
    func path(in rect: CGRect) -> Path {
        var body = rect
        if tailEdge == .bottom { body.size.height -= Self.tailHeight }
        if tailEdge == .top { body.origin.y += Self.tailHeight; body.size.height -= Self.tailHeight }
        let r = min(corner, body.height / 2, body.width / 2)
        let w = Self.tailWidth, h = Self.tailHeight
        let cx = min(max(tailX, r + w / 2), rect.width - r - w / 2)
        var p = Path()
        // Top edge (left to right).
        p.move(to: CGPoint(x: body.minX + r, y: body.minY))
        if tailEdge == .top {
            p.addLine(to: CGPoint(x: cx - w / 2, y: body.minY))
            p.addQuadCurve(to: CGPoint(x: cx + 1.5, y: rect.minY), control: CGPoint(x: cx - 1, y: body.minY - h * 0.2))
            p.addQuadCurve(to: CGPoint(x: cx + w / 2, y: body.minY), control: CGPoint(x: cx + 3, y: body.minY - h * 0.5))
        }
        p.addLine(to: CGPoint(x: body.maxX - r, y: body.minY))
        p.addArc(tangent1End: CGPoint(x: body.maxX, y: body.minY), tangent2End: CGPoint(x: body.maxX, y: body.minY + r), radius: r)
        p.addLine(to: CGPoint(x: body.maxX, y: body.maxY - r))
        p.addArc(tangent1End: CGPoint(x: body.maxX, y: body.maxY), tangent2End: CGPoint(x: body.maxX - r, y: body.maxY), radius: r)
        // Bottom edge (right to left).
        if tailEdge == .bottom {
            p.addLine(to: CGPoint(x: cx + w / 2, y: body.maxY))
            p.addQuadCurve(to: CGPoint(x: cx + 1.5, y: rect.maxY), control: CGPoint(x: cx + 3, y: body.maxY + h * 0.5))
            p.addQuadCurve(to: CGPoint(x: cx - w / 2, y: body.maxY), control: CGPoint(x: cx - 1, y: body.maxY + h * 0.2))
        }
        p.addLine(to: CGPoint(x: body.minX + r, y: body.maxY))
        p.addArc(tangent1End: CGPoint(x: body.minX, y: body.maxY), tangent2End: CGPoint(x: body.minX, y: body.maxY - r), radius: r)
        p.addLine(to: CGPoint(x: body.minX, y: body.minY + r))
        p.addArc(tangent1End: CGPoint(x: body.minX, y: body.minY), tangent2End: CGPoint(x: body.minX + r, y: body.minY), radius: r)
        p.closeSubpath()
        return p
    }
}

/// Card container: content + fill + drop shadow + optional speech tail (extra padding reserves room for the tail outside content).
private struct BubbleCard<Content: View>: View {
    var fill: Color = BubbleStyle.card
    var stroke: Color? = nil
    var tail: (edge: VerticalEdge, x: CGFloat)? = nil
    var padding = EdgeInsets(top: 9, leading: 13, bottom: 10, trailing: 13)
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .padding(.bottom, tail?.edge == .bottom ? BubbleShape.tailHeight : 0)
            .padding(.top, tail?.edge == .top ? BubbleShape.tailHeight : 0)
            .background(
                BubbleShape(tailEdge: tail?.edge, tailX: tail?.x ?? 0)
                    .fill(fill)
                    .shadow(color: .black.opacity(0.16), radius: 9, x: 0, y: 4)
                    .shadow(color: .black.opacity(0.07), radius: 1.5, x: 0, y: 0.5)
            )
            .overlay {
                if let stroke { BubbleShape(tailEdge: tail?.edge, tailX: tail?.x ?? 0).stroke(stroke, lineWidth: 1) }
            }
            .hotArea()
    }
}

/// Renders inline Markdown (`**bold**`, `` `code` ``, links) while preserving newlines and whitespace; falls back to plain text on parse error.
func bubbleText(_ s: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
    if let attributed = try? AttributedString(markdown: s, options: options) { return Text(attributed) }
    return Text(s)
}

// MARK: - Conversation Window

struct ConversationView: View {
    @ObservedObject var ui: CompanionModel
    @ObservedObject var app: AppModel
    @State private var scrollHeight: CGFloat = 0
    @FocusState private var inputFocused: Bool

    private var inset: CGFloat { CompanionGeometry.inset }

    /// Element closest to the mascot receives the speech tail (never drawn on user bubbles).
    private enum Element: Identifiable, Equatable {
        case bubble(Bubble)
        case input
        var id: String {
            switch self {
            case .bubble(let b): return b.id
            case .input: return "input"
            }
        }
    }

    /// Ordered from farthest to closest relative to the mascot.
    private var elements: [Element] {
        var list: [Element] = ui.result.messages.map { .bubble($0) }
        list += ui.result.notices.map { .bubble($0) }
        if let s = ui.result.status { list.append(.bubble(s)) }
        if let d = ui.result.dialog { list.append(.bubble(d)) }
        if ui.inputOpen { list.append(.input) }
        return list
    }

    var body: some View {
        let list = elements
        let tailID: String? = {
            guard let last = list.last else { return nil }
            if case .bubble(let b) = last, b.fromUser { return nil }
            return last.id
        }()
        // When placed below the mascot, reverse the list so the newest item sits at the top.
        let ordered = ui.above ? list : Array(list.reversed())
        let edge: VerticalEdge = ui.above ? .bottom : .top
        let tailInColumn = ui.tailX - inset

        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 9) {
                    ForEach(ordered) { element in
                        row(for: element, tail: element.id == tailID ? (edge, tailInColumn) : nil)
                            .environment(\.hotAreaID, element.id)
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.86, anchor: anchor(for: element)).combined(with: .opacity).combined(with: .offset(y: ui.above ? 14 : -14)),
                                removal: .opacity.combined(with: .scale(scale: 0.94, anchor: anchor(for: element)))))
                    }
                    Color.clear.frame(height: 0).id(ui.above ? "end" : "start")
                }
                .padding(.horizontal, inset)
                .padding(.vertical, 18)
                .frame(width: CompanionGeometry.windowWidth)
                .background(GeometryReader { g in Color.clear.preference(key: ContentHeightKey.self, value: g.size.height) })
            }
            // Anchor scrolling to the end nearest the mascot so newly inserted bubbles/input are never pushed out of view.
            .defaultScrollAnchor(ui.above ? .bottom : .top)
            .frame(width: CompanionGeometry.windowWidth, height: min(scrollHeight, ui.contentHeight + 36))
            .background(GeometryReader { g in Color.clear.preference(key: HotViewportKey.self, value: g.frame(in: .named(HotSpace.name))) })
            .mask(fadeMask)
            .onPreferenceChange(ContentHeightKey.self) { scrollHeight = $0 }
            .onChange(of: list.map(\.id)) { _, _ in scrollToNewest(proxy) }
            .onChange(of: ui.contentHeight) { _, _ in scrollToNewest(proxy) }
            .onChange(of: ui.result.messages.last?.text) { _, _ in scrollToNewest(proxy) }
            .onChange(of: ui.result.status?.steps.count) { _, _ in scrollToNewest(proxy) }
            .onAppear { scrollToNewest(proxy) }
            .overlay(alignment: ui.trailing ? .topTrailing : .topLeading) { closeButton }
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.74), value: list.map(\.id))
        .frame(width: CompanionGeometry.windowWidth, alignment: .top)
        .frame(maxHeight: .infinity, alignment: ui.above ? .bottom : .top)
        .onChange(of: ui.focusToken) { _, _ in inputFocused = true }
        .onChange(of: ui.inputOpen) { _, open in if open { DispatchQueue.main.async { inputFocused = true } } }
        // Report interactive hot areas (bubbles, input, dismiss buttons) and visible scroll viewport so the rest of the window stays click-through (ClickThrough.swift).
        .onPreferenceChange(HotAreasKey.self) { ui.hotAreas = $0; ui.hotChanged() }
        .onPreferenceChange(HotViewportKey.self) { ui.hotViewport = $0; ui.hotChanged() }
        .coordinateSpace(name: HotSpace.name)
        .background(MouseMoveSensor { ui.pointerMoved() })
    }

    private func anchor(for element: Element) -> UnitPoint {
        // Emerge from the mascot's side.
        let y: CGFloat = ui.above ? 1 : 0
        if case .bubble(let b) = element, b.fromUser { return UnitPoint(x: ui.trailing ? 0.1 : 0.9, y: y) }
        return UnitPoint(x: ui.trailing ? 0.9 : 0.1, y: y)
    }

    /// Scrolls to the edge closest to the mascot. Because insertions run a 0.5 s spring animation, scrolling once
    /// can stop short when content overflows; scroll again after the animation settles.
    private func scrollToNewest(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async { proxy.scrollTo(ui.above ? "end" : "start", anchor: ui.above ? .bottom : .top) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { proxy.scrollTo(ui.above ? "end" : "start", anchor: ui.above ? .bottom : .top) }
    }

    /// Fades out the far edge when content exceeds the window height to hint that more bubbles can be scrolled.
    private var fadeMask: some View {
        LinearGradient(stops: ui.above
                       ? [.init(color: .clear, location: 0), .init(color: .black, location: 0.06), .init(color: .black, location: 1)]
                       : [.init(color: .black, location: 0), .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .opacity(scrollHeight > ui.contentHeight + 36 ? 1 : 0)
            .overlay(Color.black.opacity(scrollHeight > ui.contentHeight + 36 ? 0 : 1))
    }

    /// Hover-revealed white circular button at the top corner to dismiss all bubbles in this turn.
    @ViewBuilder private var closeButton: some View {
        if ui.hovering, ui.result.messages.count > 1 {
            DismissButton { ui.dismiss() }
                .environment(\.hotAreaID, "")
                .help(L("bubble.help.hide_all"))
                .padding(.top, ui.above ? 8 : 4)
                .padding(.horizontal, inset - 8)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
        }
    }

    @ViewBuilder private func row(for element: Element, tail: (edge: VerticalEdge, x: CGFloat)?) -> some View {
        switch element {
        case .input:
            InputBubble(ui: ui, app: app, focused: $inputFocused, tail: tail)
        case .bubble(let b):
            switch b.kind {
            case .user:
                aligned(fromUser: true) { UserBubble(bubble: b) }
            case .assistant, .result, .error, .interrupted:
                aligned(fromUser: false) { MessageBubble(bubble: b, ui: ui, tail: tail) }
            case .note:
                NoteBubble(bubble: b, ui: ui)
            case .status:
                StatusBubble(bubble: b, ui: ui, tail: tail)
            case .dialog:
                DialogBubble(bubble: b, ui: ui, tail: tail)
            case .notice:
                NoticeBubble(bubble: b, ui: ui, tail: tail)
            }
        }
    }

    /// Aligns agent bubbles toward the mascot side and user bubbles toward the opposite side.
    private func aligned<V: View>(fromUser: Bool, @ViewBuilder _ content: () -> V) -> some View {
        BubbleRow(toTrailing: fromUser ? !ui.trailing : ui.trailing, content: content)
    }
}

/// Single bubble row spanning `columnWidth`, capping bubble width at `bubbleMax` and aligning leading or trailing.
struct BubbleRow<Content: View>: View {
    var toTrailing: Bool
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) {
            if toTrailing { Spacer(minLength: 0) }
            content.frame(maxWidth: BubbleStyle.bubbleMax, alignment: toTrailing ? .trailing : .leading)
            if !toTrailing { Spacer(minLength: 0) }
        }
        .frame(width: CompanionGeometry.columnWidth)
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Bubble Views

struct UserBubble: View {
    var bubble: Bubble

    private var card: some View {
        BubbleCard(fill: BubbleStyle.userFill) {
            bubbleText(bubble.text)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if !bubble.tag.isEmpty {
                Text(bubble.tag).font(.system(size: 10, weight: .medium)).foregroundStyle(BubbleStyle.secondary)
            }
            // Shrink-wrap to a compact pill when text fits on one line; otherwise wrap at `bubbleMax`.
            // Using fixedSize(horizontal: true) alone would overflow the conversation window on long text.
            ViewThatFits(in: .horizontal) {
                card.fixedSize(horizontal: true, vertical: false)
                card
            }
        }
    }
}

/// Agent reply, task result, error, or interrupted bubble. Dismissible bubbles reveal a corner x on hover;
/// pinned and completed bubbles display a timestamp and task context line in their header.
private struct MessageBubble: View {
    var bubble: Bubble
    @ObservedObject var ui: CompanionModel
    var tail: (edge: VerticalEdge, x: CGFloat)?
    /// True while the pointer is within `HotGeometry.reach` of this bubble (including the overhanging corner x button).
    private var hover: Bool { ui.hoveredID == bubble.id }

    private struct Look {
        var fill: Color
        var stroke: Color?
        var text: Color
        var label: Color
        var dot: Color
    }

    private var look: Look {
        switch bubble.kind {
        case .error:
            return Look(fill: hudColor(0xFFF3F1), stroke: hudColor(0xF04438, 0.3), text: hudColor(0xB42318), label: hudColor(0xD92D20), dot: hudColor(0xF04438))
        case .interrupted:
            return Look(fill: hudColor(0xFFF8EB), stroke: hudColor(0xF79009, 0.38), text: hudColor(0x7A4100), label: hudColor(0xB54708), dot: hudColor(0xF79009))
        default:
            switch bubble.tag {
            case "被打断": return Look(fill: BubbleStyle.card, stroke: hudColor(0xF79009, 0.38), text: BubbleStyle.ink, label: hudColor(0xB54708), dot: hudColor(0xF79009))
            case "等你回复": return Look(fill: BubbleStyle.card, stroke: hudColor(0xFF791B, 0.4), text: BubbleStyle.ink, label: hudColor(0xC2570A), dot: BubbleStyle.accent)
            default: return Look(fill: BubbleStyle.card, stroke: nil, text: BubbleStyle.ink, label: hudColor(0x12A12A), dot: hudColor(0x19C332))
            }
        }
    }

    private var labelText: String {
        switch bubble.kind {
        case .error: return BubbleBuilder.tagLabel("出错")
        default: return BubbleBuilder.tagLabel(bubble.tag)
        }
    }

    /// Omit task name/timestamp on a truncated assistant reply (the adjacent interrupted bubble already shows them).
    private var showMeta: Bool { !(bubble.kind == .assistant && bubble.tag == "被打断") }
    /// Pinned and auto-closing outcome bubbles show task context and timestamp.
    private var stamped: Bool { bubble.pinned || bubble.autoCloses }

    var body: some View {
        let look = look
        BubbleCard(fill: look.fill, stroke: look.stroke, tail: tail) {
            VStack(alignment: .leading, spacing: 4) {
                if !labelText.isEmpty || (showMeta && bubble.time != nil) {
                    HStack(spacing: 5) {
                        if !labelText.isEmpty {
                            Circle().fill(look.dot).frame(width: 6, height: 6)
                            Text(labelText).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(look.label)
                        }
                        Spacer(minLength: 6)
                        if showMeta, stamped, let time = bubble.time {
                            Text(BubbleClock.format(time)).font(.system(size: 10)).foregroundStyle(Color.black.opacity(0.35)).monospacedDigit()
                        }
                    }
                }
                if showMeta, stamped, !bubble.context.isEmpty {
                    Text(quoted(bubble.context)).font(.system(size: 10.5)).foregroundStyle(Color.black.opacity(0.42)).lineLimit(1)
                }
                bubbleText(bubble.text)
                    .font(.system(size: 13, weight: bubble.kind == .interrupted ? .semibold : .regular))
                    .foregroundStyle(look.text)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !bubble.detail.isEmpty {
                    Text(bubble.detail).font(.system(size: 11.5)).foregroundStyle(BubbleStyle.secondary).lineSpacing(1.5)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if !bubble.steps.isEmpty { StepsDisclosure(id: bubble.id, steps: bubble.steps, ui: ui) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay(alignment: .topTrailing) {
            if hover, bubble.dismissible {
                DismissButton { ui.dismissBubble(bubble.id) }
                    .offset(x: 8, y: -8)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.15), value: hover)
        .contextMenu {
            Button(L("bubble.action.copy_text")) { ui.copy(bubble.text) }
            if bubble.dismissible { Button(L("bubble.action.hide_this")) { ui.dismissBubble(bubble.id) } }
        }
    }
}

/// Formats HH:mm timestamps for pinned and completed bubbles.
enum BubbleClock {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    static func format(_ date: Date) -> String { formatter.string(from: date) }
}

/// Circular white dismiss button rendered on the corner of a bubble.
struct DismissButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(.white).shadow(color: .black.opacity(0.2), radius: 4, y: 1.5)
                SVGPath(d: HudIcon.cross).stroke(Color.black.opacity(0.6), style: StrokeStyle(lineWidth: 2, lineCap: .round)).frame(width: 8, height: 8)
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L("bubble.action.hide_this"))
        .hotArea()
    }
}

/// Subtle capsule note (e.g., stopped, setting changed).
private struct NoteBubble: View {
    var bubble: Bubble
    @ObservedObject var ui: CompanionModel

    var body: some View {
        VStack(spacing: 5) {
            Text(bubble.text)
                .font(.system(size: 11))
                .foregroundStyle(Color.black.opacity(0.55))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 11).padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.92)).shadow(color: .black.opacity(0.1), radius: 4, y: 1.5))
                .hotArea()
            if !bubble.steps.isEmpty { StepsDisclosure(id: bubble.id, steps: bubble.steps, ui: ui).hotArea() }
        }
        .frame(width: CompanionGeometry.columnWidth)
    }
}

/// Live task status bubble updated continuously while a task is running.
private struct StatusBubble: View {
    var bubble: Bubble
    @ObservedObject var ui: CompanionModel
    var tail: (edge: VerticalEdge, x: CGFloat)?

    var body: some View {
        BubbleCard(tail: tail) {
            VStack(alignment: .leading, spacing: 6) {
                // Slow-network warning banner at the top of the status bubble (pushed by the server on high latency).
                if !bubble.warning.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Image(systemName: "wifi.exclamationmark").font(.system(size: 11, weight: .semibold))
                            Text(bubble.warning).font(.system(size: 12, weight: .semibold))
                        }
                        if !bubble.warningDetail.isEmpty {
                            Text(bubble.warningDetail).font(.system(size: 11)).lineLimit(2)
                        }
                    }
                    .foregroundStyle(hudColor(0x8A3B00))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hudColor(0xFF791B, 0.13)))
                }
                HStack(alignment: .top, spacing: 10) {
                    TypingDots().padding(.top, 6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bubble.text).font(.system(size: 13, weight: .semibold)).foregroundStyle(BubbleStyle.ink).lineLimit(2)
                        if !bubble.detail.isEmpty {
                            Text(bubble.detail).font(.system(size: 11.5)).foregroundStyle(BubbleStyle.secondary).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(bubble.buttons) { b in
                        PillButton(title: b.title, style: .stop) { ui.perform(b.action) }
                    }
                }
                if !bubble.steps.isEmpty { StepsDisclosure(id: bubble.id, steps: bubble.steps, ui: ui) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Dialog bubble waiting for user response (confirmation, handoff, or choice).
private struct DialogBubble: View {
    var bubble: Bubble
    @ObservedObject var ui: CompanionModel
    var tail: (edge: VerticalEdge, x: CGFloat)?

    var body: some View {
        BubbleCard(stroke: hudColor(0xFF791B, 0.35), tail: tail) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill").font(.system(size: 11)).foregroundStyle(BubbleStyle.accent)
                    Text(bubble.text).font(.system(size: 13, weight: .semibold)).foregroundStyle(BubbleStyle.ink).fixedSize(horizontal: false, vertical: true)
                }
                if !bubble.detail.isEmpty {
                    Text(bubble.detail).font(.system(size: 12)).foregroundStyle(Color.black.opacity(0.62)).lineSpacing(1.5)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                // Lay out up to two options side by side; stack vertically when there are more.
                if bubble.buttons.count <= 2 {
                    HStack(spacing: 6) {
                        ForEach(bubble.buttons) { b in PillButton(title: b.title, style: b.prominent ? .primary : .secondary) { ui.perform(b.action) } }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(bubble.buttons) { b in PillButton(title: b.title, style: b.prominent ? .primary : .secondary) { ui.perform(b.action) } }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Server connection and custom server notices.
private struct NoticeBubble: View {
    var bubble: Bubble
    @ObservedObject var ui: CompanionModel
    var tail: (edge: VerticalEdge, x: CGFloat)?

    var body: some View {
        BubbleCard(fill: hudColor(0xFFF8EF), stroke: hudColor(0xFF791B, 0.3), tail: tail) {
            VStack(alignment: .leading, spacing: 7) {
                Text(bubble.text).font(.system(size: 12)).foregroundStyle(hudColor(0x8A3B00)).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                if !bubble.buttons.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(bubble.buttons) { b in PillButton(title: b.title, style: b.prominent ? .primary : .secondary) { ui.perform(b.action) } }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Components

/// 26 pt pill button (dark fill for primary, subtle gray for secondary, red tint for stop).
struct PillButton: View {
    enum Style { case primary, secondary, stop }
    var title: String
    var style: Style
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(background))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var foreground: Color {
        switch style {
        case .primary: return .white
        case .secondary: return Color.black.opacity(0.7)
        case .stop: return hudColor(0xD92D20)
        }
    }

    private var background: Color {
        switch style {
        case .primary: return hover ? .black : hudColor(0x1A1A1A)
        case .secondary: return Color.black.opacity(hover ? 0.1 : 0.06)
        case .stop: return hudColor(0xF04438, hover ? 0.18 : 0.1)
        }
    }
}

/// Animated three-dot activity indicator.
private struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3.5) {
                ForEach(0..<3, id: \.self) { i in
                    let p = ((t - Double(i) * 0.16).truncatingRemainder(dividingBy: 1.1) / 1.1 + 1).truncatingRemainder(dividingBy: 1)
                    let lift = p < 0.3 ? sin(p / 0.3 * .pi / 2) : max(0, cos((p - 0.3) / 0.7 * .pi / 2))
                    Circle().fill(BubbleStyle.accent).frame(width: 5, height: 5)
                        .offset(y: -3.5 * lift).opacity(0.45 + 0.55 * lift)
                }
            }
            .frame(width: 25, height: 12)
        }
    }
}

/// Expandable "Steps" disclosure listing UI actions, adjustments, tool calls, and their outcomes.
private struct StepsDisclosure: View {
    var id: String
    var steps: [BubbleStep]
    @ObservedObject var ui: CompanionModel

    var body: some View {
        let open = ui.expanded.contains(id)
        VStack(alignment: .leading, spacing: 5) {
            Button { ui.toggleSteps(id) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0))
                    Text(L("bubble.steps_header", steps.count)).font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(Color.black.opacity(0.42))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(steps.suffix(80)) { StepRow(step: $0) }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 190)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.045)))
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
    }
}

private struct StepRow: View {
    var step: BubbleStep

    private var color: Color {
        switch step.tone {
        case .step: return hudColor(0x12A12A)
        case .adjust: return hudColor(0xE07A00)
        case .tool: return Color.black.opacity(0.5)
        case .allowed: return hudColor(0xE07A00)
        case .other: return Color.black.opacity(0.5)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(BubbleBuilder.tagLabel(step.tag)).font(.system(size: 9, weight: .bold)).foregroundStyle(color)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.14)))
                .frame(minWidth: 56, alignment: .leading)   // Wide enough for the longest tag (~53 pt) so step text stays aligned.
            VStack(alignment: .leading, spacing: 1) {
                Text(step.text).font(.system(size: 11)).foregroundStyle(Color.black.opacity(0.75)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !step.detail.isEmpty {
                    Text(step.detail).font(.system(size: 10)).foregroundStyle(Color.black.opacity(0.45)).lineLimit(3).textSelection(.enabled)
                }
            }
        }
    }
}

// MARK: - Input

/// White capsule input bubble opened by clicking the mascot; Return submits a new task or steers the running task.
private struct InputBubble: View {
    @ObservedObject var ui: CompanionModel
    @ObservedObject var app: AppModel
    var focused: FocusState<Bool>.Binding
    var tail: (edge: VerticalEdge, x: CGFloat)?

    private var placeholder: String {
        if !app.backendReady { return L("common.status.connecting_server") }
        // Previously connected but currently offline: keep the input editable while blocking submission.
        if app.linkDown { return AppModel.reconnectingText }
        return app.busy ? L("bubble.input.placeholder_steer") : L("bubble.input.placeholder_prompt")
    }

    var body: some View {
        BubbleCard(tail: tail, padding: EdgeInsets(top: 7, leading: 15, bottom: 7, trailing: 8)) {
            HStack(spacing: 8) {
                TextField(placeholder, text: $app.input)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused(focused)
                    .onSubmit { app.submit() }
                    .onExitCommand { ui.closeInput() }
                    .disabled(!app.backendReady)
                if let voice = app.voice { InputMicButton(voice: voice) }
                SendButton(enabled: !app.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && app.serverReachable, busy: app.busy) { app.submit() }
            }
            .frame(height: 30)
        }
        .overlay(alignment: .topLeading) { EmptyView() }
    }
}

private struct SendButton: View {
    var enabled: Bool
    var busy: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(enabled ? hudColor(0x1A1A1A) : Color.black.opacity(0.1))
                Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(busy ? L("bubble.input.help_steer") : L("bubble.input.help_prompt"))
    }
}

/// Microphone toggle button inside the input bubble (click to start/stop recording; hidden when voice input is disabled).
private struct InputMicButton: View {
    @ObservedObject var voice: VoiceController

    var body: some View {
        if voice.settings.enabled {
            Button { voice.toggleFromButton() } label: {
                Image(systemName: voice.recording ? "mic.fill" : (voice.busy ? "waveform" : "mic"))
                    .font(.system(size: 14))
                    .foregroundStyle(voice.recording ? hudColor(0xF04438) : Color.black.opacity(0.5))
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText)
        }
    }

    private var helpText: String {
        let key = voice.settings.shortcut.map { L("voice.button.shortcut_suffix", $0.display) } ?? ""
        if voice.recording { return L("voice.button.help_recording") }
        if voice.busy { return L("voice.button.help_recognizing") }
        return L("voice.button.help_idle") + key
    }
}
