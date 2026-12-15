import AppKit

// Pre-click hit verification: checks whether the topmost element at the click point is the target,
// whether the target is within visible bounds, and whether its position is stable.
// Previously only checked whether the topmost element belonged to the same app (hitOK), which missed
// dialogs, popovers, and sticky bars within the same app covering the target.
// Modeled after browser automation actionability checks (hit-testable, stable, visible), implemented here
// at the Accessibility layer. This file holds pure logic without touching AX directly (self-tests supply
// mock ancestor chains); element lookup and coordinate queries live in the click path of Executor.swift.

extension Executor {
    /// Result of hit verification. `blocked`: covered by another control or dialog (skip click); `elsewhere`: lands on something else (blank container, text, custom-drawn canvas — still click, but report it).
    enum Hit: Equatable {
        case onTarget, blocked(String), elsewhere(String), unknown

        /// Hit tag reported to the server so it can explain why the UI did not change after a click.
        var code: String? {
            switch self {
            case .onTarget: return "target"
            case .elsewhere: return "other"
            default: return nil
            }
        }
    }

    /// One element along the hit chain (walking upward from the topmost element at the click point).
    struct HitNode {
        var role: String
        var subrole: String? = nil
        var kind: Kind? = nil
        var name: String? = nil
        var id: String? = nil
        /// Same role and frame as the target: Accessibility returned another handle for the same element, so treat it as the target itself.
        var sameAsTarget = false
    }

    /// `own`: the suffix of the hit chain not shared with the target (the target itself, its descendants, and shared ancestors have already been filtered out).
    /// With a target: any dialog, popover, menu, other window, or other actionable control (excluding scroll areas) blocks the click;
    /// blank containers, text, or custom-drawn areas still allow the click while reporting what was hit (custom-drawn UIs often return mismatched hit elements).
    /// Without a target (clicking by screenshot coordinates or OCR text): never block, just note if an actionable control was hit.
    static func judgeHit(_ own: [HitNode], hasTarget: Bool) -> Hit {
        if hasTarget, own.contains(where: { $0.sameAsTarget }) { return .onTarget }
        if hasTarget, let cover = own.first(where: isCover) { return .blocked(describe(cover)) }
        if let control = own.first(where: { n in n.kind.map { $0 != .scrollArea } ?? false }) {
            return hasTarget ? .blocked(describe(control)) : .elsewhere(describe(control))
        }
        guard hasTarget, let first = own.first else { return .unknown }
        return .elsewhere(describe(first))
    }

    private static let coverRoles: Set<String> = ["AXSheet", "AXPopover", "AXMenu", "AXDrawer", "AXWindow"]
    private static let dialogSubroles: Set<String> = ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXApplicationDialog"]

    /// Overlay layer covering the target: dialog, popover, menu, drawer, or another window (the target's own window is a shared ancestor and never appears in `own`).
    static func isCover(_ n: HitNode) -> Bool {
        coverRoles.contains(n.role) || dialogSubroles.contains(n.subrole ?? "")
    }

    /// Formats an element description (e.g., button "Close" (e15)) matching the naming used in the screen outline.
    static func describe(_ n: HitNode) -> String {
        let word: String
        if n.role == "AXWindow" {
            word = n.subrole == "AXFloatingWindow" ? "浮动窗口" : dialogSubroles.contains(n.subrole ?? "") ? "对话框" : "另一个窗口"
        } else if n.role == "AXSheet" || dialogSubroles.contains(n.subrole ?? "") {
            word = "对话框"
        } else if let w = ["AXPopover": "弹出层", "AXMenu": "菜单", "AXDrawer": "抽屉面板"][n.role] {
            word = w
        } else if let k = n.kind {
            word = kindWord(k)
        } else {
            word = ["AXStaticText": "文字", "AXImage": "图片", "AXWebArea": "网页空白处", "AXScrollArea": "滚动区域"][n.role] ?? "区域"
        }
        return "\(word)\(n.name.map { "「\($0)」" } ?? "")\(n.id.map { "（\($0)）" } ?? "")"
    }

    static func kindWord(_ k: Kind) -> String {
        switch k {
        case .button: return "按钮"
        case .link: return "链接"
        case .textField: return "输入框"
        case .textArea: return "文本区"
        case .searchField: return "搜索框"
        case .checkbox: return "复选框"
        case .radio: return "单选项"
        case .tab: return "标签页"
        case .popup: return "弹出菜单"
        case .comboBox: return "组合框"
        case .menuItem: return "菜单项"
        case .menuBarItem: return "菜单"
        case .slider: return "滑块"
        case .stepper: return "步进器"
        case .row: return "行"
        case .cell: return "单元格"
        case .disclosure: return "展开按钮"
        case .scrollArea: return "滚动区域"
        case .image: return "图片"
        case .group: return "可点区域"
        case .colorWell: return "颜色"
        case .dateField: return "日期"
        case .segment: return "分段"
        case .other: return "控件"
        }
    }

    /// Whether two sampled positions count as stationary (within 2 pt on both axes).
    static func samePlace(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) <= 2 && abs(a.y - b.y) <= 2 }

    /// Converts a self-reported `AXActivationPoint` into screen coordinates before use: in coordinate-scaled apps (e.g., Lark),
    /// it is scaled down just like position and size. Comparing it unscaled against the already-scaled frame can falsely appear
    /// inside the frame near the top-left corner and click far from the center. Use it only if the converted point falls inside
    /// the frame (within 2 pt); otherwise return nil to fall back to the frame center.
    static func activationPoint(_ reported: CGPoint, scale: Double?, within frame: Rect) -> CGPoint? {
        let p = scale.map { CGPoint(x: reported.x * $0, y: reported.y * $0) } ?? reported
        return frame.cg.insetBy(dx: -2, dy: -2).contains(p) ? p : nil
    }

    /// Returns the true screen-space frame of the enclosing scroll area. In scaled apps, two kinds of scroll areas coexist:
    /// ones inside the scaled subtree (e.g., sidebar lists) report scaled-down coordinates and need multiplication, while native
    /// host views (e.g., the outer AXScrollArea wrapping a web chat view) already report true coordinates and overflow the window
    /// if multiplied again (e.g., (540,35) 2894x1316 * 1.1 -> (594,38) 3183x1447 past window bottom 1358).
    /// Prefer whichever fits inside the window; if both do, pick the one containing the click point; otherwise assume scaled.
    static func scrollAreaFrame(raw: Rect, scale: Double?, window: Rect, point: CGPoint) -> Rect {
        guard let k = scale else { return raw }
        let scaled = raw.scaled(k)
        let insideWindow = { (r: Rect) in
            r.x >= window.x - 3 && r.y >= window.y - 3 && r.x + r.w <= window.x + window.w + 3 && r.y + r.h <= window.y + window.h + 3
        }
        switch (insideWindow(raw), insideWindow(scaled)) {
        case (true, false): return raw
        case (false, true): return scaled
        default: break
        }
        let holds = { (r: Rect) in r.cg.insetBy(dx: -2, dy: -2).contains(point) }
        return holds(raw) && !holds(scaled) ? raw : scaled
    }

    enum Visibility: Equatable { case visible, outsideArea, outsideWindow }

    /// Checks whether the click point is visible: must lie on an active screen and inside the target window (`outsideWindow` aborts the click).
    /// Inside the window but outside the enclosing scroll area yields `outsideArea` (likely clipped/covered near the scroll edge, left to hit testing).
    /// Skips the display check if screen bounds are unavailable.
    static func visibility(_ p: CGPoint, window: Rect, area: Rect?, screens: [Rect]) -> Visibility {
        let inside = { (r: Rect) in r.cg.insetBy(dx: -1, dy: -1).contains(p) }
        guard inside(window), screens.isEmpty || screens.contains(where: inside) else { return .outsideWindow }
        if let area, !inside(area) { return .outsideArea }
        return .visible
    }

    /// Bounds of all active displays (global top-left origin, matching Accessibility coordinates).
    static func displays() -> [Rect] {
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        guard CGGetActiveDisplayList(n, &ids, &n) == .success else { return [] }
        return ids.prefix(Int(n)).map { Rect(CGDisplayBounds($0)) }
    }

    /// Nearest enclosing scroll area of `el`, stopping at the window boundary.
    static func scrollArea(of el: AXUIElement) -> AXUIElement? {
        var cur = AX.element(el, "AXParent")
        for _ in 0..<40 {
            guard let c = cur else { return nil }
            switch AX.string(c, "AXRole") {
            case "AXScrollArea": return c
            case "AXWindow", "AXApplication": return nil
            default: cur = AX.element(c, "AXParent")
            }
        }
        return nil
    }

    /// Returns `el` followed by its ancestor chain up to the application.
    static func ancestors(_ el: AXUIElement, max: Int = 64) -> [AXUIElement] {
        var out = [el]
        var cur = el
        while out.count < max, let p = AX.element(cur, "AXParent") {
            out.append(p)
            cur = p
        }
        return out
    }
}
