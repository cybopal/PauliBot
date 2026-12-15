import Foundation

// Converts Accessibility coordinates back to real screen coordinates when an app applies its own UI zoom.
//
// Chromium-based shells such as Feishu/Lark support in-app UI zoom (110%, 125%, ...): web content reports
// Accessibility frames scaled down around the global screen origin (0, 0), while windows, native views, and
// traffic-light buttons remain in real coordinates. Formula: reported * k = real screen value
// (e.g., k = 1.1 or 1.25; when zoomed out to 80%, k = 0.8).
// Measured on Feishu at 110%: window is (0, 30) 3440x1328, while the content root group reports (0, 27) 3127x1207;
// an input box ("Message ...") reports (523, 1174) while full-window OCR finds it at (575, 1295). Without
// rescaling, click targets miss by a median of 42 pt horizontally and 74 pt vertically (up to 179 pt).
//
// Scale-detection principles (web content may self-report an extra scale factor):
//   - Scale is a subtree property inferred purely from geometry—no app-name special cases; if unproven, leave unscaled.
//   - A real native child view never extends outside its host; a child that sticks out and aligns with the host once
//     scaled by k is zoomed content, not a native subview.
//   - A window's content root may start below a native title bar.
//   - Two proofs: window content root vs. window frame, and embedded web area vs. its native host view.
// When a window is flush with the screen origin (fullscreen or maximized), there is no "sticks out" evidence:
// treat it as scaled if geometry matches, deviation is >= 5%, it is near the root, and no sibling native views
// occupy the empty right/bottom gutters.
// Pure geometry checks only (no Accessibility calls); element traversal lives in Reader.visit.
enum ContentScale {
    /// Allowed scale factor range (reported * k = real).
    static let minK = 0.4
    static let maxK = 2.5
    /// Minimum deviation from 1 (measured as reported / real) when "sticks out" evidence is present.
    static let minDeviation = 0.02
    /// Minimum deviation from 1 when there is no "sticks out" evidence (window flush with screen origin).
    static let weakDeviation = 0.05
    /// Maximum vertical offset below the window top for a content root (allows for native title bar / toolbar).
    static let titleBarAllowance = 64.0
    /// Minimum overhang (pt) to count as sticking out (reported coordinates round within 1 pt).
    static let outside = 1.5
    /// Minimum overlap area (pt^2) for a sibling native view in the empty gutters to count as real content (excludes 16x16 = 256 traffic lights).
    static let minGutterOverlap = 400.0

    /// Alignment tolerance after scaling by k: accounts for rounding error amplified by k plus a term proportional
    /// to coordinate magnitude (k is derived from width, so error grows with distance from origin; ~2.4 pt at x=739).
    static func tolerance(at coordinate: Double) -> Double { 2.5 + 0.001 * abs(coordinate) }

    /// Checks whether content root `f` (reported) is a scaled view of window `w` (real); returns `k` or nil.
    /// `depth`: nesting level under the window (direct children = 1); `siblings`: frames of `f`'s siblings and direct window children (evaluated lazily only when evidence is weak).
    static func windowRoot(_ f: Rect, window w: Rect, depth: Int = 1, siblings: () -> [Rect] = { [] }) -> Double? {
        guard usable(f), usable(w), f.w >= 100, f.h >= 100, w.w >= 200, w.h >= 120 else { return nil }
        let k = w.w / f.w
        guard k >= minK, k <= maxK, abs(1 / k - 1) >= minDeviation else { return nil }
        // After scaling, left and bottom edges must match the window, and top must fall within native title bar allowance
        let mappedTop = f.y * k
        let mappedBottom = (f.y + f.h) * k
        let windowBottom = bottom(of: w)
        guard abs(f.x * k - w.x) <= tolerance(at: w.x), abs(mappedBottom - windowBottom) <= tolerance(at: windowBottom),
              mappedTop >= w.y - tolerance(at: w.y), mappedTop <= w.y + titleBarAllowance else { return nil }
        // Overhanging the window proves scaled content since real subviews stay inside
        if sticksOut(f, of: w) { return k }
        // Without overhang (window flush with screen origin: fullscreen/maximized, or small zoom), apply stricter checks
        guard abs(1 / k - 1) >= weakDeviation, depth <= 2 else { return nil }
        return gutterOccupied(candidate: f, window: w, siblings: siblings()) ? nil : k
    }

    /// Checks whether embedded web area `f` (reported) fills its native host view `h` (real); returns `k` or nil.
    /// Example: host (492, 44, 1211, 978), web area (393, 34, 970, 784) -> k ≈ 1.248.
    static func embedded(web f: Rect, host h: Rect) -> Double? {
        guard usable(f), usable(h), f.w > 0, f.h > 0, h.w >= 200, h.h >= 120 else { return nil }
        let k = h.w / f.w
        guard k >= minK, k <= maxK, abs(1 / k - 1) >= minDeviation else { return nil }
        // Host is completely filled (no title bar allowance), and the web area must overhang its host
        let mappedBottom = (f.y + f.h) * k
        let hostBottom = bottom(of: h)
        guard sticksOut(f, of: h), abs(f.x * k - h.x) <= tolerance(at: h.x), abs(f.y * k - h.y) <= tolerance(at: h.y),
              abs(mappedBottom - hostBottom) <= tolerance(at: hostBottom) else { return nil }
        return k
    }

    /// Returns true if any edge of `f` extends beyond `container`.
    static func sticksOut(_ f: Rect, of container: Rect) -> Bool {
        f.x < container.x - outside || f.y < container.y - outside
            || right(of: f) > right(of: container) + outside || bottom(of: f) > bottom(of: container) + outside
    }

    /// Checks whether sibling native views occupy the uncovered right or bottom strips of the window.
    /// If so, `f` is just one pane in the window (e.g., main column beside an inspector or bottom panel) rather than
    /// a scaled full-window content root. Ancestors enclosing `f` are ignored.
    static func gutterOccupied(candidate f: Rect, window w: Rect, siblings: [Rect]) -> Bool {
        let rightStrip = Rect(x: right(of: f), y: w.y, w: max(0, right(of: w) - right(of: f)), h: w.h)
        let bottomStrip = Rect(x: w.x, y: bottom(of: f), w: w.w, h: max(0, bottom(of: w) - bottom(of: f)))
        return siblings.contains { g in
            guard !g.isEmpty, !covers(g, f) else { return false }
            return [rightStrip, bottomStrip].contains { overlapArea(g, $0) >= minGutterOverlap }
        }
    }

    // MARK: - Helpers

    private static func right(of r: Rect) -> Double { r.x + r.w }
    private static func bottom(of r: Rect) -> Double { r.y + r.h }

    private static func usable(_ r: Rect) -> Bool { [r.x, r.y, r.w, r.h].allSatisfy(\.isFinite) && r.w > 0 && r.h > 0 }

    /// Returns true if `a` encloses `b` (within a 1 pt tolerance).
    private static func covers(_ a: Rect, _ b: Rect) -> Bool {
        a.x <= b.x + 1 && a.y <= b.y + 1 && right(of: a) >= right(of: b) - 1 && bottom(of: a) >= bottom(of: b) - 1
    }

    private static func overlapArea(_ a: Rect, _ b: Rect) -> Double {
        let w = min(right(of: a), right(of: b)) - max(a.x, b.x)
        let h = min(bottom(of: a), bottom(of: b)) - max(a.y, b.y)
        return w > 0 && h > 0 ? w * h : 0
    }
}
