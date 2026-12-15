import AppKit
import SwiftUI

// Transparent windows only accept mouse events over visible elements; clicks pass through everywhere else.
//
// Why we manage this ourselves: both the mascot window and conversation window are large, transparent,
// borderless windows (the conversation window needs room for bubbles, and the mascot window needs margin
// for animations). On macOS 27.0.1, such windows intercept mouse events across their entire frame,
// including transparent pixels and empty space—blocking underlying apps like a browser behind the
// conversation window.
//
// Approach: keep ignoresMouseEvents = true by default so clicks fall through to underlying apps.
// Switch to false only when the pointer approaches a "hot area" (bubbles, input field, mascot body,
// hover close button), and switch back when it leaves. Pointer tracking combines a global mouseMoved
// monitor (when over other apps), an in-window tracking area (when accepting events), and a slow
// fallback timer so UI never becomes permanently unclickable if an event is missed (at most 0.2s lag).

/// An interactive region inside a window (window coordinates, top-left origin, matching SwiftUI).
/// `id` identifies the owning bubble for hover tracking, or empty if not tied to a bubble.
struct HotArea: Equatable {
    var id: String
    var rect: CGRect
}

/// Pure geometry helpers for hot areas; tested directly in `selftest`.
enum HotGeometry {
    /// Distance (in points) around a hot area where mouse capture activates early, preventing fast clicks from falling through while keeping the invisible margin tight.
    static let reach: CGFloat = 8

    /// Converts window coordinates (top-left origin) to AppKit screen coordinates (bottom-left origin).
    static func screenRect(_ r: CGRect, windowFrame: NSRect) -> NSRect {
        NSRect(x: windowFrame.minX + r.minX, y: windowFrame.maxY - r.maxY, width: r.width, height: r.height)
    }

    /// Keeps only the portion visible inside the scroll viewport so scrolled-out or clipped areas do not capture mouse events. Returns areas unchanged if no viewport is measured.
    static func clipped(_ areas: [HotArea], to viewport: CGRect?) -> [HotArea] {
        guard let viewport else { return areas }
        return areas.compactMap { area in
            let r = area.rect.intersection(viewport)
            return r.isNull || r.width <= 0 || r.height <= 0 ? nil : HotArea(id: area.id, rect: r)
        }
    }

    /// Hover region covering the entire bubble stack (screen coordinates): column width plus 6 pt on each side,
    /// and 18 pt above the topmost and below the bottommost bubble (matching the stack padding).
    /// The stack close button (×) sits at the corner of the column, slightly separated from the nearest bubble;
    /// treating the path between them as hovering prevents the × button from vanishing before the pointer reaches it.
    /// Governs hover state only (pausing auto-collapse and showing ×); click-through still uses exact hot areas
    /// so empty space in the column passes clicks through. Returns nil when there are no bubbles.
    static func stackRegion(_ areas: [(id: String, rect: NSRect)], windowFrame: NSRect) -> NSRect? {
        let cards = areas.filter { !$0.id.isEmpty }
        guard let top = cards.map({ $0.rect.maxY }).max(), let bottom = cards.map({ $0.rect.minY }).min() else { return nil }
        return NSRect(x: windowFrame.minX + CompanionGeometry.inset - 6, y: bottom - 18,
                      width: CompanionGeometry.columnWidth + 12, height: top - bottom + 36)
    }

    struct Pick: Equatable {
        /// Pointer is over a hot area (including reach): the window should accept mouse events.
        var accepts = false
        /// Bubble ID of the nearest bubble-owned hot area under the pointer (currently hovered bubble).
        var id: String?
    }

    /// Picks from screen-coordinate hot areas. Ties favor earlier entries so hovering in a 4 pt gap between two bubbles does not flicker.
    static func pick(_ areas: [(id: String, rect: NSRect)], pointer: NSPoint) -> Pick {
        var pick = Pick()
        var nearest = CGFloat.greatestFiniteMagnitude
        for area in areas {
            let dx = max(area.rect.minX - pointer.x, pointer.x - area.rect.maxX, 0)
            let dy = max(area.rect.minY - pointer.y, pointer.y - area.rect.maxY, 0)
            let distance = max(dx, dy)
            guard distance <= reach else { continue }
            pick.accepts = true
            if !area.id.isEmpty, distance < nearest {
                nearest = distance
                pick.id = area.id
            }
        }
        return pick
    }
}

// MARK: - Measuring Hot Areas

/// Coordinate space used to measure hot areas in the conversation window (full content, top-left origin).
enum HotSpace { static let name = "cu.hot" }

struct HotAreasKey: PreferenceKey {
    static var defaultValue: [HotArea] = []
    static func reduce(value: inout [HotArea], nextValue: () -> [HotArea]) { value.append(contentsOf: nextValue()) }
}

/// Visible portion of the scroll viewport (in HotSpace coordinates).
struct HotViewportKey: PreferenceKey {
    static var defaultValue: CGRect?
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

private struct HotAreaIDKey: EnvironmentKey { static let defaultValue: String? = nil }

extension EnvironmentValues {
    /// When set, marks rendered content inside as mouse-interactive and associates it with a bubble ID; when nil (e.g., offscreen rendering or self-tests), skips reporting.
    var hotAreaID: String? {
        get { self[HotAreaIDKey.self] }
        set { self[HotAreaIDKey.self] = newValue }
    }
}

private struct HotAreaReporter: ViewModifier {
    @Environment(\.hotAreaID) private var id

    func body(content: Content) -> some View {
        if let id {
            content.background(GeometryReader { geometry in
                Color.clear.preference(key: HotAreasKey.self, value: [HotArea(id: id, rect: geometry.frame(in: .named(HotSpace.name)))])
            })
        } else {
            content
        }
    }
}

extension View {
    /// Marks this view as a mouse-interactive hot area so the rest of the conversation window can pass clicks through.
    /// BubbleCard already applies this; any custom bubble view not using BubbleCard must call it to remain clickable.
    func hotArea() -> some View { modifier(HotAreaReporter()) }
}

// MARK: - Pointer Tracking

/// Invisible underlay view that notifies on pointer movement while the window accepts mouse events (when passing through, the global monitor handles it). Never blocks clicks.
struct MouseMoveSensor: NSViewRepresentable {
    var onMove: () -> Void

    final class Tracker: NSView {
        var onMove: () -> Void = {}
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let a = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(a)
            area = a
        }
        override func mouseMoved(with event: NSEvent) { onMove() }
        override func mouseEntered(with event: NSEvent) { onMove() }
        override func mouseExited(with event: NSEvent) { onMove() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }   // Observe pointer only; never intercept clicks
    }

    func makeNSView(context: Context) -> Tracker {
        let v = Tracker()
        v.onMove = onMove
        return v
    }

    func updateNSView(_ nsView: Tracker, context: Context) { nsView.onMove = onMove }
}

/// Tracks pointer movement via a global monitor (over other apps), a local monitor (over our own active windows),
/// and a slow fallback timer. Callback runs on the main thread on every move and must be cheap.
final class PointerMonitor {
    private var monitors: [Any] = []
    private var timer: Timer?

    init(fallbackInterval: TimeInterval = 0.2, onChange: @escaping () -> Void) {
        // Skip drag events: mouse capture does not change mid-drag (an in-progress press belongs to the window until release); recomputing on mouseUp is sufficient and avoids waking on every drag step.
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: { _ in onChange() }) { monitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: kinds, handler: { event in onChange(); return event }) { monitors.append(token) }
        let t = Timer(timeInterval: fallbackInterval, repeats: true) { _ in onChange() }
        t.tolerance = fallbackInterval / 2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    deinit {
        monitors.forEach { NSEvent.removeMonitor($0) }
        timer?.invalidate()
    }
}
