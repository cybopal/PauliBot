import AppKit

struct ActOptions: Decodable {
    /// click / double_click / right_click / press / type / key / scroll / drag / open_app / open_url / wait / focus / select_all
    var kind: String
    var id: String?
    var toId: String?
    var x: Double?
    var y: Double?
    var text: String?
    /// For `type`: `replace` (clear first) or `append` (at cursor); defaults to `replace` for single-line fields and `append` for multiline text areas.
    var mode: String?
    /// Press Return after typing.
    var submit: Bool?
    var key: String?
    /// For `scroll`: `up` / `down` / `left` / `right`.
    var direction: String?
    /// For `scroll`: number of pages (default 1).
    var amount: Double?
    var app: String?
    var url: String?
    var ms: Int?
    /// For `select`: target option label (matches by name or duration, e.g., "For 5 minutes", "5 minutes").
    var option: String?
    /// Set once the user has confirmed this step; allows `select` to press potentially risky menu items.
    var confirmed: Bool?
}

/// Matches a requested option name against available choices: exact normalized match first, then duration equivalence,
/// then substring match. Returns nil when unmatched or ambiguous (prefer reporting all choices over guessing).
enum OptionMatch {
    static func norm(_ s: String) -> String {
        var t = (s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s).lowercased()
        for (from, to) in synonyms { t = t.replacingOccurrences(of: from, with: to) }
        return t.filter { $0.isLetter || $0.isNumber }
    }

    private static let synonyms: [(String, String)] = [
        ("永不", "never"), ("从不", "never"), ("永远不", "never"), ("立即", "immediately"), ("立刻", "immediately"),
        ("马上", "immediately"),
    ]

    private static let chineseDigits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5,
                                                          "六": 6, "七": 7, "八": 8, "九": 9]

    /// Converts simple Chinese numerals (up to 99) to Arabic digits and expands half-unit phrases to `.5` / `0.5`.
    static func arabic(_ s: String) -> String {
        var out = ""
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if chineseDigits[c] != nil || c == "十" {
                var j = i
                var value = 0
                var current = 0
                while j < chars.count, chineseDigits[chars[j]] != nil || chars[j] == "十" {
                    if chars[j] == "十" { value += (current == 0 ? 1 : current) * 10; current = 0 }
                    else { current = chineseDigits[chars[j]]! }
                    j += 1
                }
                value += current
                // Pattern "<number> + half-unit marker" (e.g., 1.5 hours)
                if j + 1 < chars.count, chars[j] == "个", chars[j + 1] == "半" { out += "\(value).5"; j += 2 }
                else { out += "\(value)" }
                i = j
                continue
            }
            if c == "半", (i + 1 < chars.count && (chars[i + 1] == "小" || chars[i + 1] == "分")) { out += "0.5"; i += 1; continue }
            out.append(c)
            i += 1
        }
        return out
    }

    /// Parses a duration phrase into seconds (e.g., "For 2 hours, 30 minutes", "After 5 minutes", or Chinese equivalents); returns nil if no duration is found.
    static func seconds(_ s: String) -> Double? {
        var text = (s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s).lowercased()
        // Collapse "<digits> + half-unit" into ".5" before arabic() so the half marker is not converted separately
        text = text.replacingOccurrences(of: #"(\d+(?:\.\d+)?)个半"#, with: "$1.5", options: .regularExpression)
        text = arabic(text)
        // Trailing half marker after an hour/minute unit (e.g., "1 hour and a half")
        text = text.replacingOccurrences(of: #"(\d+(?:\.\d+)?)\s*(个小时|小时|钟头|分钟)半"#, with: "$1.5$2", options: .regularExpression)
        let units: [(String, Double)] = [
            ("seconds", 1), ("second", 1), ("secs", 1), ("sec", 1), ("秒钟", 1), ("秒", 1),
            ("minutes", 60), ("minute", 60), ("mins", 60), ("min", 60), ("分钟", 60), ("分", 60),
            ("hours", 3600), ("hour", 3600), ("hrs", 3600), ("hr", 3600), ("个小时", 3600), ("小时", 3600), ("钟头", 3600),
            ("days", 86400), ("day", 86400), ("天", 86400), ("weeks", 604800), ("week", 604800), ("周", 604800),
        ]
        let alternation = units.map { NSRegularExpression.escapedPattern(for: $0.0) }.joined(separator: "|")
        guard let re = try? NSRegularExpression(pattern: "(\\d+(?:\\.\\d+)?)\\s*(\(alternation))") else { return nil }
        var total = 0.0
        var found = false
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let nr = Range(m.range(at: 1), in: text), let ur = Range(m.range(at: 2), in: text),
                  let n = Double(text[nr]), let unit = units.first(where: { $0.0 == String(text[ur]) }) else { continue }
            total += n * unit.1
            found = true
        }
        return found ? total : nil
    }

    /// Returns true if `part` occurs in `whole` without splitting a contiguous run of digits (so "1" does not match inside "15").
    static func containsWhole(_ whole: String, _ part: String) -> Bool {
        var from = whole.startIndex
        while let r = whole.range(of: part, range: from..<whole.endIndex) {
            let before = r.lowerBound > whole.startIndex ? whole[whole.index(before: r.lowerBound)] : nil
            let after = r.upperBound < whole.endIndex ? whole[r.upperBound] : nil
            let digitEdge = (part.first?.isNumber == true && before?.isNumber == true) || (part.last?.isNumber == true && after?.isNumber == true)
            if !digitEdge { return true }
            from = whole.index(after: r.lowerBound)
        }
        return false
    }

    /// Heuristic check for menu items with external or irreversible side effects (fallback safety guard for `select`).
    static func risky(_ title: String) -> Bool {
        title.range(of: #"删除|移到废纸篓|移至废纸篓|清空|抹掉|退出登录|注销|卸载|发送|发布|付款|购买|delete|remove|trash|erase|sign out|log out|uninstall|\bsend\b|publish|purchase"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func best(_ want: String, _ options: [String]) -> Int? {
        let w = norm(want)
        guard !w.isEmpty else { return nil }
        let normed = options.map(norm)
        let exact = normed.indices.filter { normed[$0] == w }
        if exact.count == 1 { return exact[0] }
        // When matching a duration, compare strictly by seconds so "15 minutes" never falls back to "5 minutes"
        if let ws = seconds(want) {
            let same = options.indices.filter { seconds(options[$0]) == ws }
            return same.count == 1 ? same[0] : nil
        }
        let containing = normed.indices.filter { !normed[$0].isEmpty && containsWhole(normed[$0], w) }
        if containing.count == 1 { return containing[0] }
        let within = normed.indices.filter { !normed[$0].isEmpty && containsWhole(w, normed[$0]) }
        if within.count == 1 { return within[0] }
        if within.count > 1 {
            let longest = within.max { normed[$0].count < normed[$1].count }!
            if within.filter({ normed[$0].count == normed[longest].count }).count == 1 { return longest }
        }
        return nil
    }
}

enum ActError: Error, CustomStringConvertible {
    case message(String)
    var description: String { if case let .message(m) = self { return m }; return "" }
}

/// Temporarily makes the panel's floating windows pass mouse events through while posting synthetic pointer events
/// so clicks and scrolls land on the target app underneath without hiding our overlays. Configured only in panel mode.
enum MouseShield {
    static var passThrough: ((Bool) -> Void)?

    static func around<T>(_ body: () throws -> T) rethrows -> T {
        guard let passThrough else { return try body() }
        let set = { (on: Bool) in Thread.isMainThread ? passThrough(on) : DispatchQueue.main.sync { passThrough(on) } }
        set(true)
        Input.pause(30)
        defer { set(false) }
        return try body()
    }
}

/// Executes UI actions, preferring Accessibility actions (no pointer motion, immune to occlusion) before falling back to synthetic keyboard/mouse input.
final class Executor {
    let registry: Registry
    let apps: Apps
    let hud: HUD

    init(registry: Registry, apps: Apps, hud: HUD) {
        self.registry = registry
        self.apps = apps
        self.hud = hud
    }

    func perform(_ o: ActOptions) throws -> ActResult {
        switch o.kind {
        case "wait":
            Input.pause(min(o.ms ?? 1000, 15000))
            return ActResult(ok: true, method: "等待 \(o.ms ?? 1000) ms")
        case "open_app":
            guard let name = o.app ?? o.text else { throw ActError.message("open_app 需要 app") }
            let (info, note) = apps.bringToFront(name)
            return ActResult(ok: info != nil, method: "open_app", note: note, app: info)
        case "open_url":
            guard let url = o.url ?? o.text else { throw ActError.message("open_url 需要 url") }
            let (info, note) = apps.openURL(url, app: o.app)
            return ActResult(ok: info != nil, method: "open_url", note: note, app: info)
        case "key":
            guard let raw = o.key ?? o.text, let chord = Input.parse(raw) else { throw ActError.message("不认识的按键：\(o.key ?? "")") }
            // Esc, Return, and arrows navigate menus; dismiss stray open menus before other shortcuts so they are not swallowed
            if !["escape", "esc", "return", "enter", "up", "down", "left", "right", "space"].contains(raw.lowercased()) { closeStrayMenu() }
            try ensureTargetFront()
            Input.waitUserIdle()
            // Printable keys without ⌘/⌃ go through the active IME (e.g., Pinyin would compose letters); switch to ASCII layout temporarily
            if chord.printable, !chord.flags.contains(.maskCommand), !chord.flags.contains(.maskControl) {
                Input.withASCIIKeyboard { Input.press(chord) }
            } else {
                Input.press(chord)
            }
            return ActResult(ok: true, method: "按键 \(raw)")
        case "click", "double_click", "right_click", "press":
            return try click(o)
        case "select":
            return try select(o)
        case "type":
            return try type(o)
        case "scroll":
            return try scroll(o)
        case "drag":
            closeStrayMenu()
            guard let from = try? point(for: o.id, x: o.x, y: o.y), let toId = o.toId, let to = try? point(for: toId, x: nil, y: nil) else {
                throw ActError.message("drag 需要 id 和 toId")
            }
            try ensureTargetFront()
            MouseShield.around { Input.drag(from: from, to: to) }
            return ActResult(ok: true, method: "拖动")
        case "focus":
            guard let id = o.id, let el = registry.handle(id) else { throw ActError.message("找不到 \(o.id ?? "")") }
            let ok = AX.set(el, "AXFocused", kCFBooleanTrue) == .success
            return ActResult(ok: ok, method: "设焦点")
        default:
            throw ActError.message("不认识的动作：\(o.kind)")
        }
    }

    // MARK: - Target Resolution

    /// Brings the target app to the foreground before sending synthetic keyboard/mouse events.
    private func ensureTargetFront() throws {
        guard let snap = registry.last, snap.app.pid != 0 else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == snap.app.pid { return }
        guard let app = NSRunningApplication(processIdentifier: snap.app.pid) else {
            throw ActError.message("目标应用「\(snap.app.name)」已经退出")
        }
        app.activate(options: [])
        if !apps.waitFrontmost(snap.app.pid, timeout: 2) {
            AX.set(AX.application(snap.app.pid), "AXFrontmost", kCFBooleanTrue)
            if !apps.waitFrontmost(snap.app.pid, timeout: 1) {
                throw ActError.message("没能把「\(snap.app.name)」切到前台")
            }
        }
        Input.pause(120)
    }

    /// Re-verifies that the element still exists, retains its role, and is enabled, returning its live frame.
    private func liveFrame(_ id: String) throws -> (AXUIElement?, Rect, Actionable?) {
        if let o = registry.ocr(id) { return (nil, o.frame, nil) }
        guard let a = registry.actionable(id) else { throw ActError.message("编号 \(id) 不在最近一次读屏里，请用最新读屏里的编号") }
        if a.role == "AXWebRow", let f = a.frame { return (nil, f, a) }
        guard let el = registry.handle(id) else { throw ActError.message("\(id) 已经失效") }
        let v = AX.attributes(el, ["AXRole", "AXPosition", "AXSize", "AXEnabled"])
        guard let role = v["AXRole"] as? String else { throw ActError.message("「\(a.name)」已经不在界面上了") }
        if role != a.role { throw ActError.message("\(id) 的角色从 \(a.role) 变成了 \(role)，界面已经变了") }
        if AX.bool(from: v["AXEnabled"]) == false, a.kind != .row, a.kind != .cell {
            throw ActError.message("「\(a.name)」现在不可用（灰色）")
        }
        let live = AX.frame(position: v["AXPosition"], size: v["AXSize"]).map { f in a.scale.map { f.scaled($0) } ?? f }
        return (el, live ?? a.frame ?? Rect(x: 0, y: 0, w: 0, h: 0), a)
    }

    private func point(for id: String?, x: Double?, y: Double?) throws -> CGPoint {
        if let x, let y { return CGPoint(x: x, y: y) }
        guard let id else { throw ActError.message("需要 id 或坐标") }
        let (el, frame, a) = try liveFrame(id)
        if let el, let p = AX.point(from: AX.attribute(el, "AXActivationPoint")),
           let q = Self.activationPoint(p, scale: a?.scale, within: frame) {
            return q
        }
        return frame.center
    }

    /// Waits for an element's position to stabilize (two samples ~80 ms apart, up to ~0.5 s) before clicking so animations/reflows do not misclick.
    private func steadyPoint(_ id: String) throws -> CGPoint {
        var p = try point(for: id, x: nil, y: nil)
        let deadline = Date().addingTimeInterval(0.5)
        repeat {
            Input.pause(80)
            let q = try point(for: id, x: nil, y: nil)
            if Self.samePlace(p, q) { return q }
            p = q
        } while Date() < deadline
        return p
    }

    /// Ensures the click target is visible: scrolls it into view via `AXScrollToVisible` if supported, and refuses to click points outside the window/screen.
    /// Window frames are real coordinates while content uses the detected scale factor (e.g., zoomed Chromium apps); see `scrollAreaFrame`.
    private func visiblePoint(_ id: String, _ el: AXUIElement, _ p: CGPoint) throws -> CGPoint {
        guard let win = AX.element(el, "AXWindow"), let wf = AX.frame(win) else { return p }
        let scale = registry.actionable(id)?.scale
        let check = { (q: CGPoint) -> Visibility in
            let area = Self.scrollArea(of: el).flatMap { AX.frame($0) }.map { f in Self.scrollAreaFrame(raw: f, scale: scale, window: wf, point: q) }
            return Self.visibility(q, window: wf, area: area, screens: Self.displays())
        }
        var q = p
        var v = check(q)
        if v != .visible, AX.actions(el).contains("AXScrollToVisible") {
            AX.perform(el, "AXScrollToVisible")
            Input.pause(200)
            q = try steadyPoint(id)
            v = check(q)
        }
        if v == .outsideWindow {
            throw ActError.message("「\(registry.actionable(id)?.name ?? id)」不在可见范围内（在窗口或屏幕外面），没点：先滚动让它露出来再点")
        }
        return q
    }

    /// Element-level hit verification: succeeds when the topmost element at `p` is the target, a descendant, or an ancestor;
    /// delegates other hits to `judgeHit` (blocking when occluded by another control or dialog). Cross-app hits are handled by `hitOK`.
    private func hitVerdict(at p: CGPoint, target: AXUIElement?) -> Hit {
        guard let snap = registry.last, let hit = AX.elementAt(p), AX.pid(hit) == snap.app.pid else { return .unknown }
        let hitChain = Self.ancestors(hit)
        var own = hitChain
        var targetRole: String?
        var targetFrame: Rect?
        if let target {
            if hitChain.contains(where: { CFEqual($0, target) }) { return .onTarget }
            let targetChain = Self.ancestors(target)
            if targetChain.contains(where: { CFEqual($0, hit) }) { return .onTarget }
            // Stop at the target's window so shared ancestors on deep web trees are not mistaken for a separate covering window
            let targetWindow = AX.element(target, "AXWindow")
            own = Array(hitChain.prefix { h in !targetChain.contains { CFEqual($0, h) } && !(targetWindow.map { CFEqual($0, h) } ?? false) })
            targetRole = AX.string(target, "AXRole")
            targetFrame = AX.frame(target)
        }
        let nodes = own.map { el -> HitNode in
            let v = AX.attributes(el, ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXPosition", "AXSize"])
            let role = v["AXRole"] as? String ?? ""
            let subrole = v["AXSubrole"] as? String
            let name = (AX.string(from: v["AXTitle"]) ?? AX.string(from: v["AXDescription"])
                ?? (role == "AXStaticText" ? AX.displayValue(from: v["AXValue"]) : nil))?.oneLine(30)
            let frame = AX.frame(position: v["AXPosition"], size: v["AXSize"])
            let same = role == targetRole && frame.map { f in targetFrame.map { Self.samePlace(f.center, $0.center) && abs(f.w - $0.w) <= 2 && abs(f.h - $0.h) <= 2 } ?? false } ?? false
            return HitNode(role: role, subrole: subrole, kind: Reader.kind(role: role, subrole: subrole, actions: AX.actions(el), responds: nil, insideControl: false),
                           name: name?.isEmpty == false ? name : nil, id: registry.existingId(for: el), sameAsTarget: same)
        }
        return Self.judgeHit(nodes, hasTarget: target != nil)
    }

    /// App-level hit test: confirms the topmost element at `p` belongs to the target app (not covered by another app's window).
    private func hitOK(_ p: CGPoint) -> Bool {
        guard let snap = registry.last else { return true }
        guard let hit = AX.elementAt(p), let pid = AX.pid(hit) else { return true }
        return pid == snap.app.pid
    }

    // MARK: - Clicking

    private func click(_ o: ActOptions) throws -> ActResult {
        let count = o.kind == "double_click" ? 2 : 1
        let right = o.kind == "right_click"
        // Single click on an element with AXPress: invoke Accessibility directly (no cursor move, immune to occlusion).
        if o.kind == "click" || o.kind == "press", let id = o.id, registry.ocr(id) == nil {
            let (el, frame, a) = try liveFrame(id)
            // Pressing a popup/menu button while its menu is already open selects the highlighted item (e.g., Lock Screen timeout).
            // Dismiss the menu instead so the value remains unchanged.
            if let el, let a, a.kind == .popup || a.role == "AXMenuButton", let menu = Self.openMenu(of: el) {
                closeMenu(menu)
                return ActResult(ok: true, method: "关上了菜单",
                                 note: "「\(a.name)」的菜单本来开着，这次只把菜单关上，值没变；要选某一项就直接点那个菜单项，或者用 select")
            }
            if a?.region != .menu { closeStrayMenu() }
            if let el, let a {
                let prefersPress = a.actions.contains("AXPress") && ![.row, .cell, .textField, .textArea, .searchField, .comboBox].contains(a.kind)
                if prefersPress || a.region == .menubar || a.region == .menu {
                    hud.showClick(frame)
                    let err = AX.perform(el, "AXPress")
                    if err == .success || err == .cannotComplete {
                        return ActResult(ok: true, method: "AXPress", note: err == .cannotComplete ? "应用没回确认，效果看下一次读屏" : nil)
                    }
                }
                if a.kind == .row, AX.set(el, "AXSelected", kCFBooleanTrue) == .success, o.kind == "press" {
                    hud.showClick(frame)
                    return ActResult(ok: true, method: "选中行")
                }
            }
        }
        // Element-backed clicks wait for stable geometry, visibility, and element-level hit verification;
        // coordinate/OCR clicks have no target element, so proceed without blocking and report what was hit.
        let target = o.x == nil ? o.id.flatMap { id in registry.ocr(id) == nil && registry.actionable(id)?.role != "AXWebRow" ? registry.handle(id) : nil } : nil
        var p = try target != nil ? steadyPoint(o.id!) : point(for: o.id, x: o.x, y: o.y)
        if o.id.flatMap({ registry.actionable($0) })?.region != .menu, !Self.menuItemFrames(registry.last).contains(where: { $0.cg.contains(p) }) {
            closeStrayMenu()
        }
        try ensureTargetFront()
        if let target, let id = o.id { p = try visiblePoint(id, target, p) }
        let name = o.id.flatMap { registry.actionable($0)?.name }.map { "「\($0)」" } ?? "目标"
        // Apps with in-app UI zoom (e.g., Feishu) also scale Accessibility hit-testing coordinates, so skip element-level hit verification when scaled
        let checkHit = o.id.flatMap { registry.actionable($0)?.scale } == nil
        if let id = o.id, let (_, frame, _) = try? liveFrame(id) { hud.flash(frame) }
        var hit = Hit.unknown
        try MouseShield.around {
            if !hitOK(p) {
                // Occluded: retry raising the target app's window to front
                if let snap = registry.last { AX.set(AX.application(snap.app.pid), "AXFrontmost", kCFBooleanTrue) }
                Input.pause(150)
                if !hitOK(p) { throw ActError.message("目标位置被别的窗口挡住了") }
            }
            // Panel overlays pass mouse events through inside MouseShield, so hit testing sees the underlying app
            if checkHit { hit = hitVerdict(at: p, target: target) }
            if case .blocked(let what) = hit { throw ActError.message("\(name)上面被\(what)挡住了，没点：先关掉或移开挡着的，再点") }
            Input.waitUserIdle()
            hud.ripple(at: p, count: count, right: right)
            Input.click(at: p, count: count, right: right)
        }
        let label = right ? "右键点击" : (count == 2 ? "双击" : "点击")
        var note: String?
        if case .elsewhere(let what) = hit { note = target != nil ? "点在了\(what)上，不是\(name)本身" : "点在了\(what)上" }
        return ActResult(ok: true, method: "\(label)坐标 (\(Int(p.x)), \(Int(p.y)))", note: note, hit: hit.code)
    }

    // MARK: - Option Selection

    /// Selects a named item from a popup button, menu button, or combo box: opens the menu if needed, matches by name,
    /// presses via Accessibility (works for scrolled/offscreen items), and reads back the resulting value.
    /// Avoids screenshot coordinates and keyboard type-ahead (which fails when options share a prefix like "For").
    private func select(_ o: ActOptions) throws -> ActResult {
        guard let id = o.id else { throw ActError.message("select 需要 id：弹出菜单、菜单按钮或组合框的编号") }
        guard let want = (o.option ?? o.text)?.trimmed, !want.isEmpty else { throw ActError.message("select 需要 option：要选的那一项") }
        let (el, frame, a) = try liveFrame(id)
        guard let el, let a else { throw ActError.message("\(id) 不是能选择的控件") }
        if a.kind == .menuItem { throw ActError.message("\(id) 本身就是菜单项：直接点它（click）") }
        // Restrict to value-picking controls so we never accidentally toggle checkboxes or press arbitrary buttons
        guard a.kind == .popup || a.kind == .comboBox || a.role == "AXMenuButton" else {
            throw ActError.message("select 只能用在弹出菜单、菜单按钮、组合框上；「\(a.name)」是\(a.kind.rawValue)，请用 click")
        }
        if a.kind == .comboBox {
            // Combo box: match against listed items when present and verify readback; otherwise write the literal text
            let listed = Self.comboItems(el)
            var value = want
            if !listed.isEmpty {
                guard let i = OptionMatch.best(want, listed) else {
                    throw ActError.message("「\(a.name)」里没有能确定是「\(want)」的选项，值没改。可选：\(listed.prefix(40).joined(separator: "、"))")
                }
                value = listed[i]
            }
            guard AX.isSettable(el, "AXValue"), AX.set(el, "AXValue", value as CFString) == .success else {
                throw ActError.message("「\(a.name)」的值不能直接设，请点开它再点选项")
            }
            _ = AX.perform(el, "AXConfirm")
            let now = AX.displayValue(from: AX.attribute(el, "AXValue")) ?? ""
            guard OptionMatch.norm(now) == OptionMatch.norm(value) else {
                throw ActError.message("填了「\(value)」，但读回来是「\(now.oneLine(60))」")
            }
            return ActResult(ok: true, method: "设组合框的值", note: "现在的值「\(now.oneLine(60))」\(listed.isEmpty ? "（组合框没有列出选项，按原文填的）" : "")")
        }
        let before = AX.displayValue(from: AX.attribute(el, "AXValue"))
        var menu = Self.openMenu(of: el)
        if menu == nil {
            hud.showClick(frame)
            let err = AX.perform(el, a.actions.contains("AXShowMenu") && a.kind != .popup ? "AXShowMenu" : "AXPress")
            guard err == .success || err == .cannotComplete else { throw ActError.message("没能展开「\(a.name)」（\(err.rawValue)）") }
            for _ in 0..<12 {
                Input.pause(80)
                if let m = Self.openMenu(of: el) { menu = m; break }
            }
        }
        guard let menu else { throw ActError.message("展开「\(a.name)」后没读到选项菜单") }
        let items: [(AXUIElement, String)] = AX.elements(menu, "AXChildren").compactMap { item in
            let v = AX.attributes(item, ["AXRole", "AXTitle", "AXEnabled"])
            guard v["AXRole"] as? String == "AXMenuItem", AX.bool(from: v["AXEnabled"]) != false,
                  let t = AX.string(from: v["AXTitle"])?.trimmed, !t.isEmpty else { return nil }
            return (item, t)
        }
        guard let pick = OptionMatch.best(want, items.map(\.1)) else {
            closeMenu(menu)
            throw ActError.message("「\(a.name)」里没有能确定是「\(want)」的选项（菜单已关上，值没变）。可选：\(items.map(\.1).joined(separator: "、"))")
        }
        let (item, title) = items[pick]
        if OptionMatch.risky(title), o.confirmed != true {
            closeMenu(menu)
            throw ActError.message("「\(title)」看起来会对外生效或无法撤回，没按（菜单已关上）。确实要做，先请用户确认")
        }
        // Offscreen scrolled items can still be pressed via AXPress, but only draw click highlights for visible ones
        if let f = AX.frame(item), AX.frame(menu)?.cg.contains(f.center) == true { hud.showClick(f) }
        let err = AX.perform(item, "AXPress")
        guard err == .success || err == .cannotComplete else {
            closeMenu(menu)
            throw ActError.message("按不下菜单项「\(title)」（\(err.rawValue)），菜单已关上")
        }
        Input.pause(200)
        if let still = Self.openMenu(of: el) { closeMenu(still) }
        let after = AX.displayValue(from: AX.attribute(el, "AXValue"))
        let note = after.map { now in
            now == before && OptionMatch.norm(now) != OptionMatch.norm(title)
                ? "按下了，但值还是「\(now.oneLine(40))」，没变成「\(title)」"
                : "现在的值「\(now.oneLine(40))」"
        }
        return ActResult(ok: true, method: "在「\(a.name.oneLine(40))」里选了「\(title)」", note: note)
    }

    /// Extracts option labels from a combo box's child list/table/scroll area.
    static func comboItems(_ el: AXUIElement) -> [String] {
        var out: [String] = []
        for child in AX.elements(el, "AXChildren") where ["AXList", "AXTable", "AXScrollArea"].contains(AX.string(child, "AXRole") ?? "") {
            var stack = AX.elements(child, "AXChildren")
            while let n = stack.popLast(), out.count < 200 {
                let v = AX.attributes(n, ["AXRole", "AXValue", "AXTitle", "AXChildren"])
                if let t = (AX.string(from: v["AXValue"]) ?? AX.string(from: v["AXTitle"]))?.trimmed, !t.isEmpty,
                   ["AXStaticText", "AXTextField", "AXCell"].contains(v["AXRole"] as? String ?? "") { out.append(t) }
                stack.append(contentsOf: AX.elements(from: v["AXChildren"]))
            }
        }
        return out
    }

    /// Returns the element's currently expanded child AXMenu, if any.
    static func openMenu(of element: AXUIElement) -> AXUIElement? {
        AX.elements(element, "AXChildren").first { child in
            AX.string(child, "AXRole") == "AXMenu" && !(AX.frame(child)?.isEmpty ?? true)
        }
    }

    private func closeMenu(_ menu: AXUIElement) {
        if AX.perform(menu, "AXCancel") == .success { Input.pause(120); return }
        if let esc = Input.parse("escape") { Input.press(esc); Input.pause(120) }
    }

    static func menuItemFrames(_ snap: Snapshot?) -> [Rect] {
        (snap?.actionables ?? []).filter { $0.region == .menu && $0.kind == .menuItem }.compactMap(\.frame)
    }

    /// Closes any menu left open from the previous snapshot when acting outside it, preventing clicks from hitting
    /// menu items unintentionally or being wasted just dismissing the menu.
    private func closeStrayMenu() {
        guard let snap = registry.last else { return }
        var closed = Set<ElementKey>()
        for item in snap.actionables where item.region == .menu && item.kind == .menuItem {
            guard let el = registry.handle(item.id), let menu = AX.element(el, "AXParent"),
                  AX.string(menu, "AXRole") == "AXMenu", !(AX.frame(menu)?.isEmpty ?? true),
                  !closed.contains(ElementKey(element: menu)) else { continue }
            closed.insert(ElementKey(element: menu))
            closeMenu(menu)
        }
    }

    // MARK: - Typing

    private func type(_ o: ActOptions) throws -> ActResult {
        guard let text = o.text else { throw ActError.message("type 需要 text") }
        // Typing while a menu is open triggers menu type-ahead and Return confirms the highlighted item; close stray menus first
        if o.id.flatMap({ registry.actionable($0) })?.region != .menu { closeStrayMenu() }
        try ensureTargetFront()
        var method = "向当前焦点键入"
        var element: AXUIElement?
        var kind: Kind?
        if let id = o.id {
            let (el, frame, a) = try liveFrame(id)
            element = el
            kind = a?.kind
            if let a, a.secure { throw ActError.message("这是密码框，密码必须由用户本人输入") }
            // Set AXFocused first and verify; custom-drawn inputs may return success without focusing, so fall back to clicking.
            if let el {
                AX.set(el, "AXFocused", kCFBooleanTrue)
                Input.pause(80)
                if !isFocused(el) {
                    hud.showClick(frame)
                    MouseShield.around { Input.click(at: frame.center) }
                    Input.pause(150)
                }
                if !isFocused(el) { method = "点了输入框（焦点核实不了）后键入" } else { method = "聚焦「\(a?.name ?? id)」后键入" }
            }
        }
        Input.waitUserIdle()
        // Default mode: single-line inputs replace existing text, while multiline text areas (documents, notes) append at the cursor so ⌘A does not wipe the entire body.
        let mode = o.mode ?? (kind == .textArea ? "append" : "replace")
        let replace = mode == "replace" && element != nil
        if o.mode == nil, kind == .textArea { method += "（多行文本区，在光标处追加）" }
        if replace {
            Input.press(Input.parse("cmd+a")!)
            Input.pause(40)
        }
        let before = element.flatMap { AX.displayValue(from: AX.attribute($0, "AXValue")) }
        let viaPaste = !(Input.canTypeASCII(text) && text.count <= 60)
        if viaPaste {
            Input.paste(text)
        } else {
            Input.withASCIIKeyboard { Input.typeASCII(text) }
        }
        Input.pause(80)
        var note: String?
        // Direct AXValue fallback only writes to the Accessibility mirror; on custom-drawn/cross-platform UIs,
        // AXValue may read back updated while the actual visible input remains empty. Mark as unconfirmed so we
        // skip auto-Return and report the caveat back to the agent.
        var unconfirmed = false
        if let el = element {
            var after = AX.displayValue(from: AX.attribute(el, "AXValue"))
            // If paste did not update AXValue (some custom inputs ignore clipboard), pause once to rule out lag then fall back to per-character Unicode typing.
            // Skip when `before` is nil because unchanged readback is inconclusive and retrying could double-type.
            if viaPaste, before != nil, after == before, text.count <= 60 {
                Input.pause(150)
                after = AX.displayValue(from: AX.attribute(el, "AXValue"))
                if after == before {
                    Input.typeUnicode(text)
                    Input.pause(120)
                    after = AX.displayValue(from: AX.attribute(el, "AXValue"))
                    if after != before { note = "粘贴没生效（应用没收到），改成了逐字按键输入" }
                }
            }
            // Existing text remained in replace mode (app ignored synthetic ⌘A), appending new text after the old
            if let stale = Self.staleTextNote(replace: replace, before: before, after: after, text: text) {
                note = [note, stale].compactMap { $0 }.joined(separator: "；")
            }
            if after == before, AX.isSettable(el, "AXValue") {
                // Typing/paste had no effect: fall back to writing AXValue directly
                let merged = replace ? text : (before ?? "") + text
                if AX.set(el, "AXValue", merged as CFString) == .success {
                    unconfirmed = true
                    note = "键入没生效（应用没收到粘贴），改成了直接写读屏里的值：读屏里现在有这些字，但自绘界面的应用里输入框可能还是空的。"
                        + "先看画面上这个框里是不是真有字（截图或画面文字），有了再回车；还是空的就换办法，别再重复同一种输入"
                }
            } else if after == before {
                note = "回读的值没有变化，可能没输进去"
            }
        }
        if o.submit == true {
            if unconfirmed {
                method += "（没回车：字没有确认进到应用里）"
            } else {
                Input.pause(60)
                Input.press(Input.parse("return")!)
                method += "并回车"
            }
        }
        return ActResult(ok: true, method: method, note: note)
    }

    /// Detects when replace mode failed to clear prior text (`after == before + text`) and returns a hint for the agent, or nil otherwise.
    static func staleTextNote(replace: Bool, before: String?, after: String?, text: String) -> String? {
        guard replace, let before, !before.isEmpty, let after, after != text, after.hasPrefix(before),
              String(after.dropFirst(before.count)) == text else { return nil }
        return "输入框里原来的字「\(before.oneLine(30))」没有清掉（这个应用里全选没起作用），现在是「\(after.oneLine(60))」：用退格键把多出来的字删掉（act 的 key: backspace）"
    }

    private func isFocused(_ el: AXUIElement) -> Bool {
        if AX.bool(el, "AXFocused") == true { return true }
        guard let snap = registry.last, let focused = AX.element(AX.application(snap.app.pid), "AXFocusedUIElement") else { return false }
        if CFEqual(focused, el) { return true }
        // Focus on a descendant counts as focused too
        var cur: AXUIElement? = focused
        for _ in 0..<6 {
            guard let c = cur else { break }
            if CFEqual(c, el) { return true }
            cur = AX.element(c, "AXParent")
        }
        return false
    }

    // MARK: - Scrolling

    private func scroll(_ o: ActOptions) throws -> ActResult {
        // Scrolling while a menu is open scrolls the menu and shifts its highlight; close stray menus before scrolling underlying content.
        if o.id.flatMap({ registry.actionable($0) })?.region != .menu { closeStrayMenu() }
        let dir = o.direction ?? "down"
        let pages = max(0.2, min(o.amount ?? 1, 10))
        var area: Rect?
        if let id = o.id {
            let (el, frame, a) = try liveFrame(id)
            area = frame
            // Use Accessibility page-scroll actions for exact single-page scrolls on scroll areas
            if let el, let a, a.kind == .scrollArea, pages == 1 {
                let action = ["down": "AXScrollDownByPage", "up": "AXScrollUpByPage", "left": "AXScrollLeftByPage",
                              "right": "AXScrollRightByPage"][dir] ?? "AXScrollDownByPage"
                if AX.actions(el).contains(action), AX.perform(el, action) == .success {
                    return ActResult(ok: true, method: action)
                }
            }
        }
        if area == nil { area = registry.last?.window?.frame }
        guard let region = area else { throw ActError.message("不知道滚哪里") }
        try ensureTargetFront()
        let visible = region.intersection(registry.last?.window?.frame ?? region) ?? region
        let p = visible.center
        let pixels = Int32(max(60, min(visible.h, 1200) * 0.8 * pages))
        MouseShield.around {
            switch dir {
            case "up": Input.scroll(at: p, dy: pixels)
            case "left": Input.scroll(at: p, dy: 0, dx: pixels)
            case "right": Input.scroll(at: p, dy: 0, dx: -pixels)
            default: Input.scroll(at: p, dy: -pixels)
            }
        }
        return ActResult(ok: true, method: "滚轮\(dir) \(pixels)px")
    }
}
