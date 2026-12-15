import AppKit
import ApplicationServices

struct ObserveOptions: Decodable {
    var pid: Int32?
    var bundleId: String?
    /// Processes excluded as observation targets (e.g., launching terminal or self); falls back to the previously frontmost app.
    var excludePids: [Int32]?
    var maxMs: Int?
    var maxNodes: Int?
    var menubar: Bool?
    /// OCR mode: `"auto"` (OCR large opaque areas), `"off"`, or `"force"` (OCR the entire window).
    var ocr: String?
    /// Wait for UI to settle after an action: returns once the fingerprint differs from `settleFrom` and stabilizes across two consecutive reads.
    var settleFrom: String?
    var settleMaxMs: Int?
}

/// Screen reader: extracts actionable elements and reference context text from the frontmost window.
/// Uses visibility-pruned DFS for native apps and `AXUIElementsForSearchPredicate` for web content (`AXWebArea` in Chrome/Safari).
final class Reader {
    let registry: Registry
    let apps: Apps
    let capture: Capture

    init(registry: Registry, apps: Apps, capture: Capture) {
        self.registry = registry
        self.apps = apps
        self.capture = capture
    }

    // MARK: - Entry Point

    func observe(_ options: ObserveOptions) -> Snapshot {
        guard let previous = options.settleFrom else { return readOnce(options) }
        // Pre-action OCR text: for apps whose content is invisible to Accessibility (e.g., canvas/chat panes), OCR detects visual changes.
        let baselineOCR = registry.last.flatMap { $0.fingerprint == previous ? $0.ocr.map(\.text) : nil }
        // Wait 120 ms after an action, then poll every 150 ms until the fingerprint changes and matches two consecutive reads.
        let deadline = Date().addingTimeInterval(Double(options.settleMaxMs ?? 2500) / 1000)
        Thread.sleep(forTimeInterval: 0.12)
        var snap = readOnce(options, ocrAllowed: false)
        var changed = snap.fingerprint != previous
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.15)
            let next = readOnce(options, ocrAllowed: false)
            if next.fingerprint != previous { changed = true }
            let stable = next.fingerprint == snap.fingerprint
            snap = next
            if changed && stable { break }
        }
        if (options.ocr ?? "auto") != "off", !snap.opaque.isEmpty || options.ocr == "force" {
            snap = readOnce(options, ocrAllowed: true)
        }
        if !changed, let baselineOCR, Self.ocrChanged(baselineOCR, snap.ocr.map(\.text)) { changed = true }
        if !changed { snap.notes.append("动作之后界面没有可见变化（等了 \(options.settleMaxMs ?? 2500) ms）。") }
        return snap
    }

    /// Returns whether OCR text changed meaningfully (a line genuinely appeared or disappeared, ignoring punctuation/whitespace and 1-2 character jitter).
    static func ocrChanged(_ before: [String], _ after: [String]) -> Bool {
        func norm(_ s: String) -> String {
            String(String.UnicodeScalarView(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
        }
        let a = before.map(norm).filter { !$0.isEmpty }, b = after.map(norm).filter { !$0.isEmpty }
        func similar(_ x: String, _ y: String) -> Bool {
            x == y || (abs(x.count - y.count) <= 2 && min(x.count, y.count) >= 2 && (x.contains(y) || y.contains(x)))
        }
        return b.contains { x in !a.contains { similar($0, x) } } || a.contains { x in !b.contains { similar($0, x) } }
    }

    // MARK: - Single Read

    private final class Container {
        let id: String
        let kind: String
        var name: String?
        let parent: Container?
        var texts: [String] = []
        init(id: String, kind: String, name: String?, parent: Container?) {
            self.id = id; self.kind = kind; self.name = name; self.parent = parent
        }

        /// Derives a container label from enclosed text: rows join the first few non-generic segments; other containers pick the longest segment.
        var label: String? {
            if let name, !name.isEmpty { return name.oneLine(40) }
            if kind == "行" {
                var picked: [String] = []
                for t in texts {
                    let x = t.oneLine(30)
                    if x.isEmpty || Reader.genericNames.contains(x) || picked.contains(x) { continue }
                    picked.append(x)
                    if picked.count >= 3 { break }
                }
                let joined = picked.joined(separator: " · ")
                return joined.isEmpty ? nil : joined.oneLine(40)
            }
            if let best = texts.max(by: { $0.count < $1.count }), best.count >= 4 { return best.oneLine(30) }
            return nil
        }

        var display: String? { label.map { "\(kind)「\($0)」" } ?? (["对话框", "菜单", "工具栏", "弹出框"].contains(kind) ? kind : nil) }
    }

    /// Collects descendant text to name clickable elements that lack an explicit accessibility label.
    private final class Collector {
        var texts: [String] = []
        var chars = 0
        func add(_ s: String) {
            guard chars < 400 else { return }
            texts.append(s)
            chars += s.count
        }
    }

    private struct Scope {
        var clip: Rect?
        var region: Region
        var container: Container?
        var collector: Collector?
        var withinId: String?
        /// Inside a button, menu item, or similar control: descendant text names the control rather than emitting standalone `InfoText`.
        var insideControl: Bool
        var insideLink: Bool
        var depth: Int
        /// Uniform coordinate scale factor for this subtree; reported frames are multiplied by this value.
        var scale: Double? = nil
    }

    private final class Walk {
        let deadline: Date
        let maxNodes: Int
        var visited = 0
        var truncated = false
        /// Count of offscreen menu items included; `menuCapped` is set if the limit was reached.
        var menuOffscreen = 0
        var menuCapped = false
        var actionables: [Actionable] = []
        var collectors: [(Int, Collector)] = []
        var containerOf: [(Int, Container)] = []
        var texts: [InfoText] = []
        var textContainers: [(Int, Container)] = []
        var opaque: [OpaqueArea] = []
        var order = 0
        var containerCounter = 0
        var screens: [Rect] = []
        var webURL: String?
        var method = "tree"
        var notes: [String] = []
        var seen = Set<ElementKey>()
        /// Rectangles covered by read elements (used to detect uncovered custom-rendered bands).
        var covered: [Rect] = []
        var windowFrame: Rect?
        /// Detected uniform coordinate scale factor reported by the app (see `contentScale`).
        var scale: Double?

        init(deadline: Date, maxNodes: Int) {
            self.deadline = deadline
            self.maxNodes = maxNodes
        }

        var outOfBudget: Bool {
            if visited >= maxNodes || Date() >= deadline { truncated = true; return true }
            return false
        }

        /// Records list lengths before reading an auxiliary window so it can be rolled back if discarded (see `isInputSourceHint`).
        struct Mark { let actionables: Int, texts: Int, opaque: Int, covered: Int, notes: Int }
        func mark() -> Mark { Mark(actionables: actionables.count, texts: texts.count, opaque: opaque.count, covered: covered.count, notes: notes.count) }
        /// Names of actionable elements and texts added since `m`.
        func names(since m: Mark) -> [String] { actionables[m.actionables...].map(\.name) + texts[m.texts...].map(\.text) }
        func rollback(to m: Mark) {
            actionables.removeSubrange(m.actionables...)
            texts.removeSubrange(m.texts...)
            opaque.removeSubrange(m.opaque...)
            covered.removeSubrange(m.covered...)
            notes.removeSubrange(m.notes...)
            collectors.removeAll { $0.0 >= m.actionables }
            containerOf.removeAll { $0.0 >= m.actionables }
            textContainers.removeAll { $0.0 >= m.texts }
        }

        func nextOrder() -> Int { order += 1; return order }
        func newContainer(_ kind: String, _ name: String?, _ parent: Container?) -> Container {
            containerCounter += 1
            return Container(id: "g\(containerCounter)", kind: kind, name: name, parent: parent)
        }
    }

    private static let baseAttributes = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXHelp", "AXPlaceholderValue", "AXIdentifier",
        "AXEnabled", "AXFocused", "AXSelected", "AXExpanded", "AXPosition", "AXSize", "AXChildren", "AXHidden",
        "AXRespondsToInteraction", "AXRoleDescription", "AXURL",
    ]

    /// Roles with meaningful `AXValue` attributes, fetched individually to avoid pulling large text buffers in batch attribute reads.
    private static let valueRoles: Set<String> = [
        "AXStaticText", "AXTextField", "AXTextArea", "AXComboBox", "AXCheckBox", "AXRadioButton", "AXSlider",
        "AXPopUpButton", "AXValueIndicator", "AXProgressIndicator", "AXLevelIndicator", "AXIncrementor",
        "AXDateField", "AXMenuButton", "AXColorWell", "AXDisclosureTriangle", "AXSearchField",
    ]

    /// Decorative or non-interactive roles skipped along with their entire subtree.
    private static let noiseRoles: Set<String> = [
        "AXScrollBar", "AXSplitter", "AXGrowArea", "AXRulerMarker", "AXRuler", "AXMatte", "AXHandle",
    ]
    private static let windowButtonSubroles: Set<String> = [
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton",
    ]
    private static let meaningfulActions: Set<String> = [
        "AXPress", "AXConfirm", "AXOpen", "AXPick", "AXIncrement", "AXDecrement", "AXShowMenu",
    ]

    /// Returns whether a URL is internal browser chrome (e.g., Chromium `*.top-chrome` popups) rather than a user webpage.
    static func isBrowserUI(_ url: String) -> Bool {
        url.range(of: #"^(?:chrome|edge|brave|vivaldi|opera|arc)://[^/?#]*\.top-chrome(?:[/?#]|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Returns whether a string looks like a macOS input source ID (reverse-DNS identifier containing `.inputmethod.` or `.keylayout.`). Pure function.
    static func isInputSourceID(_ s: String) -> Bool {
        guard s.contains(".inputmethod.") || s.contains(".keylayout.") else { return false }
        return s.range(of: #"^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+){2,}$"#, options: .regularExpression) != nil
    }

    /// Returns whether all names read from a small dialog window are input source IDs (indicating macOS's transient IME indicator rather than a real dialog).
    /// Empty windows, unnamed elements, or mixed content are still treated as dialogs. Pure function.
    static func isInputSourceHint(names: [String]) -> Bool {
        !names.isEmpty && names.count <= 3 && names.allSatisfy(isInputSourceID)
    }

    /// Returns whether a dialog-subrole window is too small to hold a message and button (<= 240x60 pt),
    /// filtering out small system attachments (e.g., call-sharing pills in titlebars). Unknown dimensions are kept as dialogs. Pure function.
    static func tooSmallForDialog(width: Double?, height: Double?) -> Bool {
        guard let width, let height, width > 0, height > 0 else { return false }
        return width <= 240 && height <= 60
    }

    func readOnce(_ options: ObserveOptions, ocrAllowed: Bool = true) -> Snapshot {
        let started = Date()
        registry.begin()
        let target = apps.resolveTarget(pid: options.pid, bundleId: options.bundleId, exclude: options.excludePids ?? [])
        Reader.trace("start")
        let walk = Walk(deadline: started.addingTimeInterval(Double(options.maxMs ?? 2000) / 1000),
                        maxNodes: options.maxNodes ?? 4000)
        walk.screens = Apps.screenFrames()
        var notes: [String] = []
        var window: WindowInfo?
        var windowFrame: Rect?
        var focusedId: String?
        var focusedText: String?

        guard let target else {
            return finish(walk: walk, app: AppInfo(name: "（无）", bundleId: nil, pid: 0), window: nil, focusedId: nil,
                          focusedText: nil,
                          notes: [Apps.isSelf(pid: options.pid, bundleId: options.bundleId) ? "这是 Agent 自己的面板：不读它，也不操作它。要操作别的应用，先切到那个应用。" : "没有可读的前台应用。"],
                          started: started, windowFrame: nil, ocr: [])
        }
        let appElement = AX.application(target.pid)
        let appInfo = AppInfo(name: target.name, bundleId: target.bundleId, pid: target.pid)
        if Apps.screenLocked { notes.append("屏幕已锁定：解锁前读不到、也操作不了任何应用。") }
        if !AX.isTrusted { notes.append("没有辅助功能权限，读不到界面（系统设置 › 隐私与安全性 › 辅助功能）。") }

        // Target window priority: focused window -> main window -> first non-minimized non-desktop window (do not restrict to AXStandardWindow, e.g. Calculator uses AXDialog).
        let windows = AX.elements(appElement, "AXWindows")
        let mainWindow = AX.element(appElement, "AXFocusedWindow") ?? AX.element(appElement, "AXMainWindow")
            ?? windows.first { AX.bool($0, "AXMinimized") != true && AX.string($0, "AXSubrole") != "AXDesktop" }

        Reader.trace("windows resolved \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        // Read foreground overlays first: open menus, modal dialogs, and sheets.
        for menu in openMenus(appElement) {
            Reader.trace("menus found \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            let scope = Scope(clip: nil, region: .menu, container: walk.newContainer("菜单", nil, nil), collector: nil,
                              withinId: nil, insideControl: false, insideLink: false, depth: 0)
            visit(menu, scope, walk)
        }
        for other in windows where mainWindow.map({ !CFEqual(other, $0) }) ?? true {
            let v = AX.attributes(other, ["AXSubrole", "AXModal", "AXMinimized", "AXTitle"])
            let subrole = v["AXSubrole"] as? String
            guard AX.bool(from: v["AXMinimized"]) != true,
                  subrole == "AXDialog" || subrole == "AXSystemDialog" || AX.bool(from: v["AXModal"]) == true
            else { continue }
            let frame = AX.frame(other)
            // Skip tiny system attachment windows (such as titlebar screen-sharing pills) that report an AXDialog subrole without blocking interaction.
            if Reader.tooSmallForDialog(width: frame?.w, height: frame?.h) { continue }
            let scope = Scope(clip: frame, region: .dialog,
                              container: walk.newContainer("对话框", AX.string(from: v["AXTitle"]), nil), collector: nil,
                              withinId: nil, insideControl: false, insideLink: false, depth: 0)
            let mark = walk.mark()
            visit(other, scope, walk)
            // macOS's transient IME indicator near the cursor is an AXDialog owned by the app containing only a button named after the input source ID.
            // It dismisses automatically and does not block input; roll it back so the server does not treat it as a modal dialog.
            if Reader.isInputSourceHint(names: walk.names(since: mark)) { walk.rollback(to: mark) }
        }

        if let mainWindow {
            let v = AX.attributes(mainWindow, ["AXTitle", "AXRole", "AXSubrole", "AXPosition", "AXSize"])
            windowFrame = AX.frame(position: v["AXPosition"], size: v["AXSize"])
            window = WindowInfo(title: AX.string(from: v["AXTitle"]), role: v["AXRole"] as? String,
                                subrole: v["AXSubrole"] as? String, frame: windowFrame?.rounded)
            for sheet in AX.elements(mainWindow, "AXChildren") where AX.string(sheet, "AXRole") == "AXSheet" {
                let scope = Scope(clip: AX.frame(sheet), region: .sheet, container: walk.newContainer("对话框", nil, nil),
                                  collector: nil, withinId: nil, insideControl: false, insideLink: false, depth: 0)
                visit(sheet, scope, walk)
            }
            let scope = Scope(clip: windowFrame, region: .window, container: nil, collector: nil, withinId: nil,
                              insideControl: false, insideLink: false, depth: 0)
            walk.windowFrame = windowFrame
            visit(mainWindow, scope, walk)
            if let k = walk.scale {
                let times = (max(k, 1 / k) * 100).rounded() / 100
                notes.append("这个应用报告的界面坐标整体\(k > 1 ? "缩小" : "放大")了 \(times) 倍（应用自己的缩放设置），已按窗口校正。")
            }
        } else {
            notes.append("这个应用现在没有打开的窗口。")
        }

        Reader.trace("window walk done \(Int(Date().timeIntervalSince(started) * 1000)) ms visited=\(walk.visited)")
        let menuItems = walk.actionables.filter { $0.region == .menu && $0.kind == .menuItem }
        if !menuItems.isEmpty {
            let owner = menuItems.compactMap(\.within).first
            let off = menuItems.filter { $0.states.contains("offscreen") }.count
            let all = !walk.menuCapped && !walk.truncated
            notes.append("有一个展开的菜单\(owner.map { "（\($0) 的选项）" } ?? "")，\(all ? "\(menuItems.count) 项全列出来了" : "列出了 \(menuItems.count) 项（菜单太长，没列全，别的用 select 按名字选）")\(off > 0 ? "（其中 \(off) 项在屏幕外，也能直接点）" : "")："
                + "直接点要选的菜单项；关掉菜单按 Esc。\(owner.map { "不要再点 \($0) 本身：会把高亮的那项选上。" } ?? "")")
        }
        if options.menubar ?? true { readMenuBar(appElement, walk) }
        Reader.trace("menubar done \(Int(Date().timeIntervalSince(started) * 1000)) ms")

        // Focused element: trust the app's report; if absent from the traversed tree (e.g., hidden input behind custom search UI), add it individually.
        if let focused = AX.element(appElement, "AXFocusedUIElement") {
            if let id = registry.existingId(for: focused), walk.actionables.contains(where: { $0.id == id }) {
                focusedId = id
            } else if AX.string(focused, "AXRole") != nil {
                let before = walk.actionables.count
                let scope = Scope(clip: nil, region: .window, container: nil, collector: nil, withinId: nil,
                                  insideControl: false, insideLink: false, depth: 0)
                visitSingle(focused, scope, walk)
                if walk.actionables.count > before { focusedId = walk.actionables.last?.id }
            }
            if let fid = focusedId, let a = walk.actionables.first(where: { $0.id == fid }), a.typable, !a.secure {
                focusedText = a.value
            }
        }

        Reader.trace("focus done \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        if walk.truncated {
            notes.append("界面太大，只读了 \(walk.visited) 个节点（\(walk.actionables.count) 个可操作元素），其余没读到。")
        }

        // Discard opaque regions that actually contain multiple readable elements (overlays or empty layout wrappers).
        walk.opaque = walk.opaque.filter { area in
            let inside = walk.actionables.filter { a in a.frame.map { area.frame.cg.contains($0.center) } ?? false }.count
                + walk.texts.filter { t in t.frame.map { area.frame.cg.contains($0.center) } ?? false }.count
            return inside < 3
        }
        // Fall back to screenshot OCR for regions unreadable via Accessibility.
        var ocr: [OCRText] = []
        let windowContentCount = walk.actionables.filter { $0.region == .window || $0.region == .web }.count
            + walk.texts.filter { $0.region == .window || $0.region == .web }.count
        if let windowFrame, windowContentCount <= 3, windowFrame.w >= 200, windowFrame.h >= 120, walk.opaque.isEmpty {
            walk.opaque.append(OpaqueArea(frame: windowFrame, ownerId: nil, role: "window"))
        }
        let ocrMode = options.ocr ?? "auto"
        // Detect horizontal bands with no AX coverage (e.g., custom-drawn top search bars or bottom playback bars).
        if let windowFrame, walk.opaque.isEmpty {
            for band in Self.uncoveredBands(window: windowFrame, covered: walk.covered) {
                walk.opaque.append(OpaqueArea(frame: band.rounded, ownerId: nil, role: "uncovered"))
            }
        }
        let opaqueArea = walk.opaque.reduce(0.0) { $0 + $1.frame.w * $1.frame.h }
        let bigEnough = (windowFrame.map { opaqueArea >= $0.w * $0.h * 0.12 } ?? false) || walk.opaque.contains { $0.role == "uncovered" }
        if !walk.opaque.isEmpty, !bigEnough || ocrMode == "off" {
            notes.append("有 \(walk.opaque.count) 块小区域辅助功能读不到内容。")
        }
        if ocrAllowed, ocrMode != "off", let windowFrame, ((bigEnough && !walk.opaque.isEmpty) || ocrMode == "force") {
            // When opaque areas cover a large share of the window or are fragmented across many blocks, OCR the whole window once
            // and drop results already read via Accessibility to avoid duplicate text.
            let wholeWindow = ocrMode == "force" || opaqueArea >= windowFrame.w * windowFrame.h * 0.4 || walk.opaque.count > 4
            let areas = wholeWindow ? [OpaqueArea(frame: windowFrame, ownerId: nil, role: "window")] : walk.opaque
            if Capture.hasPermission {
                if let recognized = capture.recognize(pid: target.pid, windowFrame: windowFrame, areas: areas.map(\.frame)) {
                    ocr = recognized
                    if wholeWindow, ocrMode != "force" { ocr = Self.dropReadByAX(ocr, walk: walk, window: windowFrame) }
                    if ocr.isEmpty { notes.append("有 \(areas.count) 块区域辅助功能读不到内容，截图也没识别出文字。") }
                } else {
                    notes.append("有 \(areas.count) 块区域辅助功能读不到内容；画面文字识别这次等了 \(Int(Capture.ocrTimeout)) 秒还没出结果（系统在准备识别模型，通常只有程序刚更新后的第一次这样），过几秒再读一次屏就有了。")
                }
            } else {
                notes.append("有 \(areas.count) 块区域辅助功能读不到内容；没有屏幕录制权限，识别不了。")
            }
        }
        notes.append(contentsOf: walk.notes)
        return finish(walk: walk, app: appInfo, window: window, focusedId: focusedId, focusedText: focusedText,
                      notes: notes, started: started, windowFrame: windowFrame, ocr: ocr)
    }

    /// Drops whole-window OCR hits falling inside small elements already read by Accessibility, then renumbers remaining hits.
    private static func dropReadByAX(_ ocr: [OCRText], walk: Walk, window: Rect) -> [OCRText] {
        let limit = window.w * window.h * 0.05
        let known = walk.actionables.filter { !$0.name.isEmpty }.compactMap(\.frame) + walk.texts.compactMap(\.frame)
        let small = known.filter { $0.w * $0.h <= limit }
        let kept = ocr.filter { o in !small.contains { $0.cg.insetBy(dx: -2, dy: -2).contains(o.frame.center) } }
        return kept.enumerated().map { i, o in
            var o = o
            o.id = "o\(i + 1)"
            return o
        }
    }

    private func finish(walk: Walk, app: AppInfo, window: WindowInfo?, focusedId: String?, focusedText: String?,
                        notes: [String], started: Date, windowFrame: Rect?, ocr: [OCRText]) -> Snapshot {
        // Populate names for unnamed clickable elements from collected descendant text.
        for (index, collector) in walk.collectors where walk.actionables[index].name.isEmpty {
            let joined = collector.texts.joined(separator: " ").oneLine(80)
            if !joined.isEmpty {
                walk.actionables[index].name = joined
                walk.actionables[index].nameFrom = "text"
            }
        }
        var actGroup: [Int: String] = [:], textGroup: [Int: String] = [:]
        for (i, c) in walk.containerOf { actGroup[i] = c.id }
        for (i, c) in walk.textContainers { textGroup[i] = c.id }
        Self.nameFromRowLabels(walk.actionables, texts: walk.texts, actGroup: actGroup, textGroup: textGroup,
                               maxGap: min(700, (windowFrame?.w ?? 1200) * 0.6)) { i, name in
            walk.actionables[i].name = name
            walk.actionables[i].nameFrom = "row"
        }
        visualRows(walk)
        var used: [String: Container] = [:]
        func use(_ c: Container) {
            var cur: Container? = c
            while let x = cur, used[x.id] == nil { used[x.id] = x; cur = x.parent }
        }
        for (index, container) in walk.containerOf {
            if let display = container.display { walk.actionables[index].context = "在 \(display) 里" }
            walk.actionables[index].group = container.id
            use(container)
        }
        for (index, container) in walk.textContainers { walk.texts[index].group = container.id; use(container) }
        webRowTargets(walk, used: &used)
        let groups = used.values.sorted { (Int($0.id.dropFirst()) ?? 0) < (Int($1.id.dropFirst()) ?? 0) }
            .map { GroupInfo(id: $0.id, kind: $0.kind, label: $0.label, parent: $0.parent?.id) }
        var snap = Snapshot(
            sid: "s\(registry.generation)", app: app, window: window, url: walk.webURL, focusedId: focusedId,
            focusedText: focusedText.map { $0.oneLine(300) }, actionables: walk.actionables, texts: walk.texts,
            groups: groups, ocr: ocr, opaque: walk.opaque, notes: notes, fingerprint: "",
            stats: SnapshotStats(visited: walk.visited, actionable: walk.actionables.count, texts: walk.texts.count,
                                 ms: Int(Date().timeIntervalSince(started) * 1000), truncated: walk.truncated,
                                 method: walk.method),
            timestamp: Date().timeIntervalSince1970
        )
        snap.fingerprint = Self.fingerprint(snap)
        registry.commit(snap)
        return snap
    }

    /// Finds up to 3 horizontal bands (height >= 28 pt, width >= 40% of window) uncovered by any AX element.
    /// Standard app windows are mostly tiled by AX elements; large uncovered bands usually indicate custom-drawn UI.
    static func uncoveredBands(window: Rect, covered: [Rect]) -> [Rect] {
        let cell = 16.0
        let cols = Int((window.w / cell).rounded(.up)), rows = Int((window.h / cell).rounded(.up))
        guard cols > 0, rows > 0, cols * rows < 40000 else { return [] }
        var grid = [Bool](repeating: false, count: cols * rows)
        let area = window.w * window.h
        for f in covered {
            // Ignore full-window layout containers (> 85% area) since they are only wrapper shells.
            if f.w * f.h > area * 0.85 { continue }
            guard let r = f.intersection(window) else { continue }
            let c0 = max(0, Int((r.x - window.x) / cell)), c1 = min(cols - 1, Int((r.x + r.w - window.x - 1) / cell))
            let r0 = max(0, Int((r.y - window.y) / cell)), r1 = min(rows - 1, Int((r.y + r.h - window.y - 1) / cell))
            if c0 > c1 || r0 > r1 { continue }
            for y in r0...r1 { for x in c0...c1 { grid[y * cols + x] = true } }
        }
        // Skip the window title bar strip (top ~28 pt).
        let skipTop = 2
        var bands: [Rect] = []
        var y = skipTop
        while y < rows {
            let uncoveredCols = (0..<cols).filter { !grid[y * cols + $0] }
            if Double(uncoveredCols.count) >= Double(cols) * 0.4 {
                var y2 = y
                while y2 + 1 < rows, Double((0..<cols).filter { !grid[(y2 + 1) * cols + $0] }.count) >= Double(cols) * 0.4 { y2 += 1 }
                let height = Double(y2 - y + 1) * cell
                if height >= 28 {
                    let xs = (y...y2).flatMap { yy in (0..<cols).filter { !grid[yy * cols + $0] } }
                    let minX = Double(xs.min() ?? 0) * cell, maxX = Double((xs.max() ?? cols - 1) + 1) * cell
                    bands.append(Rect(x: window.x + minX, y: window.y + Double(y) * cell, w: maxX - minX, h: min(height, 160)))
                }
                y = y2 + 1
            } else {
                y += 1
            }
        }
        return Array(bands.sorted { $0.w * $0.h > $1.w * $1.h }.prefix(3))
    }

    /// Synthesizes clickable row targets for web list rows whose titles are plain text (not links),
    /// allowing double-clicking the row directly without guessing hover-only play buttons.
    private func webRowTargets(_ walk: Walk, used: inout [String: Container]) {
        var byContainer: [String: (Container, [Int], [Int])] = [:]
        for (i, c) in walk.containerOf where c.kind == "行" {
            var e = byContainer[c.id] ?? (c, [], []); e.1.append(i); byContainer[c.id] = e
        }
        for (i, c) in walk.textContainers where c.kind == "行" {
            var e = byContainer[c.id] ?? (c, [], []); e.2.append(i); byContainer[c.id] = e
        }
        var n = 0
        for (_, (c, acts, texts)) in byContainer.sorted(by: { $0.key < $1.key }) {
            guard acts.count >= 2, let label = c.label else { continue }
            let actNames = Set(acts.map { walk.actionables[$0].name })
            let fields = acts.map { walk.actionables[$0] }.filter(\.typable).compactMap(\.frame)
            let candidates = texts.map { walk.texts[$0] }.filter { Self.rowTitleCandidate($0, actNames: actNames, fields: fields) }
            guard let title = candidates.min(by: { ($0.frame?.x ?? 0) < ($1.frame?.x ?? 0) }), let frame = title.frame else { continue }
            n += 1
            let a = Actionable(id: "r\(n)", kind: .row, role: "AXWebRow", name: label, nameFrom: "text", value: nil,
                               hint: "网页列表里的一行（点在「\(title.text.oneLine(20))」上）", context: nil, region: .web,
                               frame: frame, states: [], actions: [], typable: false, scrollable: false, secure: false,
                               url: nil, order: title.order, within: nil, group: c.id)
            walk.actionables.append(a)
            used[c.id] = c
        }
    }

    /// Checks whether a web text node qualifies as a row title: plain web text, not a generic action word, not already an actionable name,
    /// not a bare timestamp (e.g., "3:42"), and not inside an editable field in that row (which would otherwise create a bogus row targeting the search input).
    static func rowTitleCandidate(_ t: InfoText, actNames: Set<String>, fields: [Rect]) -> Bool {
        let short = t.text.oneLine(30)
        if t.region != .web || t.type != "text" || short.isEmpty { return false }
        if genericNames.contains(short) || actNames.contains(t.text) { return false }
        if short.range(of: "^[0-9]{1,2}(:[0-9]{2})?$", options: .regularExpression) != nil { return false }
        if let f = t.frame, fields.contains(where: { $0.cg.insetBy(dx: -1, dy: -1).contains(f.center) }) { return false }
        return true
    }

    /// Generic action labels that appear on every row and should not be used as row titles.
    static let genericNames: Set<String> = [
        "播放", "收藏", "MV", "下载", "更多", "更多操作", "添加到", "分享", "评论", "删除", "编辑", "打开", "关注", "喜欢", "|",
        "Play", "More", "Share", "Download", "Edit", "Delete", "Open", "Like", "Add to",
    ]

    /// Groups ungrouped web controls and text sharing a horizontal band into synthetic visual rows,
    /// naming each row after its leading non-generic text so identical buttons (e.g., "Play") carry distinct row context.
    private func visualRows(_ walk: Walk) {
        var assigned: [Int: Container] = [:]
        for (i, c) in walk.containerOf { assigned[i] = c }
        var textAssigned: [Int: Container] = [:]
        for (i, c) in walk.textContainers { textAssigned[i] = c }
        let semantic: Set<String> = ["行", "条目", "对话框", "菜单"]
        struct Item { let isAct: Bool; let index: Int; let frame: Rect; let order: Int }
        var items: [Item] = []
        for (i, a) in walk.actionables.enumerated() where a.region == .web && a.kind != .scrollArea {
            guard let f = a.frame, f.h <= 60, !(assigned[i].map { semantic.contains($0.kind) && $0.label != nil } ?? false) else { continue }
            items.append(Item(isAct: true, index: i, frame: f, order: a.order))
        }
        for (i, t) in walk.texts.enumerated() where t.region == .web {
            guard let f = t.frame, f.h <= 60, !(textAssigned[i].map { semantic.contains($0.kind) && $0.label != nil } ?? false) else { continue }
            items.append(Item(isAct: false, index: i, frame: f, order: t.order))
        }
        items.sort { $0.frame.y + $0.frame.h / 2 < $1.frame.y + $1.frame.h / 2 }
        var rows: [[Item]] = []
        var band: (Double, Double) = (0, 0)
        for it in items {
            let cy = it.frame.y + it.frame.h / 2
            if var last = rows.last, cy >= band.0, cy <= band.1 {
                last.append(it)
                rows[rows.count - 1] = last
                band = (min(band.0, it.frame.y), max(band.1, it.frame.y + it.frame.h))
                if band.1 - band.0 > 80 { band = (it.frame.y, it.frame.y + it.frame.h) }
            } else {
                rows.append([it])
                band = (it.frame.y, it.frame.y + it.frame.h)
            }
        }
        // Hover-only buttons slightly offset vertically from their row get merged into the nearest row within 14 pt.
        let center = { (r: [Item]) -> Double in
            let ys = r.map { $0.frame.y + $0.frame.h / 2 }
            return ys.reduce(0, +) / Double(ys.count)
        }
        var merged = rows.filter { $0.count >= 3 }
        for small in rows where small.count < 3 {
            for item in small {
                let cy = item.frame.y + item.frame.h / 2
                if let best = merged.indices.min(by: { abs(center(merged[$0]) - cy) < abs(center(merged[$1]) - cy) }),
                   abs(center(merged[best]) - cy) <= 14 {
                    merged[best].append(item)
                }
            }
        }
        rows = merged
        for row in rows where row.count >= 3 && row.contains(where: \.isAct) {
            let xs = Set(row.map { Int($0.frame.x / 20) })
            guard xs.count >= 2 else { continue }
            let ordered = row.sorted { $0.frame.x < $1.frame.x }
            var names: [String] = []
            for it in ordered {
                let s = it.isAct ? walk.actionables[it.index].name : walk.texts[it.index].text
                let t = s.oneLine(30)
                if t.isEmpty || Self.genericNames.contains(t) || names.contains(t) { continue }
                names.append(t)
                if names.count >= 3 { break }
            }
            guard !names.isEmpty else { continue }
            let parent = row.compactMap { $0.isAct ? assigned[$0.index] : textAssigned[$0.index] }.first
            let c = walk.newContainer("行", names.joined(separator: " · "), parent)
            for it in row {
                if it.isAct { walk.containerOf.append((it.index, c)) } else { walk.textContainers.append((it.index, c)) }
                c.texts.append(it.isAct ? walk.actionables[it.index].name : walk.texts[it.index].text)
            }
        }
    }

    /// Infers names for unnamed native controls (switches, checkboxes, popups, etc.) from static text to their left on the same row.
    /// SwiftUI forms (such as System Settings) often emit unnamed toggles paired with a leading label. Conditions stay strict to avoid misnaming:
    /// - Native regions only (web radio/checkbox labels are typically on the right and handled separately);
    /// - Same container group (prevents sidebar text from labeling controls in the detail pane);
    /// - Same horizontal line (vertical midpoint within half control height + 6 pt, excluding tall paragraphs);
    /// - No intervening controls between the text and the target control;
    /// - Prefers the top label when both a title and a subtitle sit to the left.
    static func nameFromRowLabels(_ actionables: [Actionable], texts: [InfoText], actGroup: [Int: String] = [:], textGroup: [Int: String] = [:],
                                  maxGap: Double = 700, assign: (Int, String) -> Void) {
        let labelled: Set<Kind> = [.checkbox, .radio, .popup, .slider, .stepper, .colorWell, .dateField, .comboBox, .segment]
        for (i, a) in actionables.enumerated() where a.name.isEmpty && labelled.contains(a.kind) && a.region != .web {
            guard let f = a.frame else { continue }
            let cy = f.y + f.h / 2
            let band = f.h / 2 + 6
            // Skip checkboxes/radios with an adjacent label to their right so leading text from another item is not borrowed.
            if a.kind == .checkbox || a.kind == .radio,
               texts.contains(where: { t in
                   guard let tf = t.frame, t.region == a.region else { return false }
                   return tf.x >= f.x + f.w - 2 && tf.x - (f.x + f.w) <= 40 && abs((tf.y + tf.h / 2) - cy) <= band
               }) { continue }
            var best: (top: Double, gap: Double, text: String)?
            for (ti, t) in texts.enumerated() where t.region == a.region && (t.type == "text" || t.type == "heading") {
                guard let tf = t.frame, tf.x + tf.w <= f.x + 8, tf.h <= max(f.h, 20) * 3 else { continue }
                guard abs((tf.y + tf.h / 2) - cy) <= band else { continue }
                guard actGroup[i] == textGroup[ti] else { continue }
                let gap = f.x - (tf.x + tf.w)
                guard gap <= maxGap else { continue }
                let blocked = actionables.enumerated().contains { j, b in
                    guard j != i, let bf = b.frame, b.region == a.region else { return false }
                    return bf.x >= tf.x + tf.w - 2 && bf.x + bf.w <= f.x + 2 && abs((bf.y + bf.h / 2) - cy) <= band
                }
                if blocked { continue }
                let name = t.text.oneLine(80)
                guard !name.isEmpty else { continue }
                if let b = best, !(tf.y < b.top - 2 || (abs(tf.y - b.top) <= 2 && gap < b.gap)) { continue }
                best = (tf.y, gap, name)
            }
            if let best { assign(i, best.text) }
        }
    }

    static func fingerprint(_ s: Snapshot) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        func mix(_ str: String) {
            for byte in str.utf8 { hash ^= UInt64(byte); hash = hash &* 0x100000001b3 }
            hash ^= 0x1f; hash = hash &* 0x100000001b3
        }
        mix("\(s.app.pid)"); mix(s.window?.title ?? ""); mix(s.focusedId ?? ""); mix(s.url ?? "")
        for a in s.actionables { mix(a.id); mix(a.name); mix(a.value ?? ""); mix(a.states.joined(separator: ",")) }
        for t in s.texts { mix(t.text) }
        return String(hash, radix: 16)
    }

    // MARK: - Traversal

    private func visit(_ element: AXUIElement, _ scope: Scope, _ walk: Walk) {
        guard !walk.outOfBudget else { return }
        let key = ElementKey(element: element)
        guard !walk.seen.contains(key) else { return }
        walk.seen.insert(key)
        walk.visited += 1
        let v = AX.attributes(element, Self.baseAttributes)
        guard let role = v["AXRole"] as? String else { return }
        if Self.noiseRoles.contains(role) { return }
        let subrole = v["AXSubrole"] as? String
        if role == "AXButton", let subrole, Self.windowButtonSubroles.contains(subrole) { return }
        if AX.bool(from: v["AXHidden"]) == true { return }
        var scope = scope
        var frame = AX.frame(position: v["AXPosition"], size: v["AXSize"])
        if let k = scope.scale {
            frame = frame?.scaled(k)
        } else if let raw = frame, let k = provenScale(element, role: role, raw: raw, scope: scope, walk: walk) {
            scope.scale = k
            walk.scale = k
            frame = raw.scaled(k)
        }

        // Open menus (popups, menu buttons, context menus) float independently and frequently extend beyond the window or offscreen.
        // Do not clip menu contents to the window or screen bounds since offscreen menu items can still be triggered via Accessibility.
        if role == "AXMenu", let frame, !frame.isEmpty, scope.region != .menu, scope.region != .web,
           walk.screens.isEmpty || walk.screens.contains(where: { $0.intersects(frame) }) {
            let owner = scope.withinId.flatMap { id in walk.actionables.last(where: { $0.id == id })?.name }
            scope.clip = nil
            scope.region = .menu
            scope.container = walk.newContainer("菜单", owner.flatMap { $0.isEmpty ? nil : $0.oneLine(40) }, scope.container)
            scope.insideControl = false
            scope.insideLink = false
            scope.collector = nil  // Do not feed menu item titles into the owning popup button's name
        }
        // Skip menu separators (disabled, untitled, childless).
        if role == "AXMenuItem", scope.region == .menu, AX.bool(from: v["AXEnabled"]) == false,
           (AX.string(from: v["AXTitle"]) ?? "").trimmed.isEmpty, AX.elements(from: v["AXChildren"]).isEmpty { return }

        // Visibility pruning: sized elements must intersect the clip rect and a screen; skip slivers < 4 pt (collapsed off-viewport rows).
        var visible = false
        if let frame, !frame.isEmpty {
            if min(frame.w, frame.h) < 4, role != "AXStaticText" { return }
            if let clip = scope.clip, !frame.intersects(clip) { return }
            if !walk.screens.isEmpty, !walk.screens.contains(where: { $0.intersects(frame) }) {
                // Include offscreen menu items (still directly pressable), capped at 100 for very long menus (e.g., font lists); remaining items can be selected by name.
                guard scope.region == .menu, role == "AXMenuItem" else { return }
                if walk.menuOffscreen >= 100 { walk.menuCapped = true; return }
                walk.menuOffscreen += 1
            }
            visible = true
        } else if role == "AXMenu" {
            return  // Unexpanded menu
        }

        scope.depth += 1
        if scope.depth > 70 { return }
        if visible, let frame, role != "AXWindow", scope.region == .window || scope.region == .web { walk.covered.append(frame) }

        // Web content: switch to the fast search-predicate path.
        if role == "AXWebArea" {
            let areaURL = (v["AXURL"] as? URL)?.absoluteString ?? AX.displayValue(from: v["AXURL"])
            // Chromium browsers also render internal chrome as web areas (e.g., omnibox popups at chrome://*.top-chrome/, tab search, sidebars).
            // Treat them as popovers rather than user webpages and ignore their URLs so typing in the address bar does not look like a page navigation.
            let browserUI = areaURL.map(Reader.isBrowserUI) ?? false
            if walk.webURL == nil, !browserUI { walk.webURL = areaURL }
            var webScope = scope
            webScope.region = browserUI ? .popover : .web
            if let frame { webScope.clip = scope.clip.flatMap { $0.intersection(frame) } ?? frame }
            if visible, let frame, !browserUI {
                appendActionable(element, v, role: role, subrole: subrole, kind: .scrollArea, frame: frame,
                                 scope: scope, walk: walk, actions: [], name: "网页", nameFrom: "role", scrollable: true)
            }
            if !readWeb(element, webScope, walk) {
                for child in AX.elements(from: v["AXChildren"]) { visit(child, webScope, walk) }
            }
            return
        }

        let actions: [String]
        // Also read actions on popups, menu buttons, and toggles so execution knows whether AXPress is available instead of falling back to coordinate clicks.
        if ["AXGroup", "AXImage", "AXCell", "AXRow", "AXUnknown", "AXLayoutItem", "AXStaticText", "AXScrollArea",
            "AXButton", "AXList", "AXOutline", "AXTable", "AXPopUpButton", "AXMenuButton", "AXCheckBox",
            "AXRadioButton", "AXDisclosureTriangle", "AXIncrementor"].contains(role), visible {
            actions = AX.actions(element)
        } else {
            actions = []
        }
        let responds = AX.bool(from: v["AXRespondsToInteraction"])
        var kind = visible ? Self.kind(role: role, subrole: subrole, actions: actions, responds: responds,
                                       insideControl: scope.insideControl || scope.insideLink) : nil
        // Custom-drawn controls (AXUnknown with no declared actions or children, only a description): treat as clickable buttons,
        // or as search fields when sufficiently wide and labeled with "search".
        if kind == nil, visible, role == "AXUnknown", !(scope.insideControl || scope.insideLink),
           AX.elements(from: v["AXChildren"]).isEmpty, let f = frame, f.w <= 600, f.h <= 90,
           let label = (AX.string(from: v["AXDescription"]) ?? AX.string(from: v["AXHelp"]) ?? AX.string(from: v["AXTitle"]))?.trimmed,
           !label.isEmpty {
            kind = (label.contains("搜索") || label.lowercased().contains("search")) && f.w >= 120 ? .searchField : .button
            // Exclude custom-drawn window traffic-light buttons (close/minimize/zoom).
            if ["关闭", "最小化", "缩放", "全屏", "close", "minimize", "zoom"].contains(label.lowercased()),
               let clip = scope.clip, f.y - clip.y < 32 { return }
        }

        // Semantic containers (used to group texts and describe control locations).
        var container = scope.container
        let title = AX.string(from: v["AXTitle"])?.oneLine(60)
        let desc = AX.string(from: v["AXDescription"])?.oneLine(60)
        switch role {
        case "AXRow": container = walk.newContainer("行", nil, container)
        case "AXToolbar": container = walk.newContainer("工具栏", title ?? desc, container)
        case "AXTabGroup": container = walk.newContainer("标签页组", title ?? desc, container)
        case "AXPopover": container = walk.newContainer("弹出框", title ?? desc, container); scope.region = .popover
        case "AXSheet": container = walk.newContainer("对话框", title ?? desc, container)
        case "AXOutline", "AXTable", "AXList":
            if let n = desc ?? title, !n.isEmpty { container = walk.newContainer(n.contains("idebar") || n.contains("侧") ? "侧栏" : "列表", n, container) }
        case "AXGroup":
            if subrole == "AXDocumentArticle" { container = walk.newContainer("条目", nil, container) }
            else if let n = title ?? desc, !n.isEmpty, kind == nil, let f = frame, let clip = scope.clip,
                    f.w * f.h < clip.w * clip.h * 0.6 {
                container = walk.newContainer("分组", n, container)
            }
        default: break
        }
        scope.container = container

        if let kind, let frame {
            let index = appendActionable(element, v, role: role, subrole: subrole, kind: kind, frame: frame, scope: scope,
                                         walk: walk, actions: actions, name: nil, nameFrom: nil,
                                         scrollable: kind == .scrollArea)
            let actionable = walk.actionables[index]
            if Self.consumesText(kind) {
                let collector = Collector()
                walk.collectors.append((index, collector))
                scope.collector = collector
                scope.insideControl = kind != .row && kind != .cell && kind != .group
                if kind == .link { scope.insideLink = true }
            }
            scope.withinId = actionable.id
        } else if visible, let frame {
            appendText(element, v, role: role, subrole: subrole, frame: frame, scope: scope, walk: walk)
            // Large opaque regions with no children and no value.
            if ["AXGroup", "AXUnknown", "AXScrollArea", "AXLayoutArea", "AXImage"].contains(role),
               frame.w >= 200, frame.h >= 120, AX.elements(from: v["AXChildren"]).isEmpty,
               AX.string(element, "AXValue")?.trimmed.isEmpty ?? true, role != "AXImage" || (desc ?? "").isEmpty {
                walk.opaque.append(OpaqueArea(frame: frame.rounded, ownerId: nil, role: role))
            }
        }

        // Clip descendants inside scrollable containers to the container bounds.
        if let frame, role == "AXScrollArea" || role == "AXList" || role == "AXOutline" || role == "AXTable" {
            scope.clip = scope.clip.flatMap { $0.intersection(frame) } ?? frame
        }

        // Traverse only visible rows/children for tables, outlines, lists, and grids when available.
        var children: [AXUIElement]
        if role == "AXTable" || role == "AXOutline" {
            let rows = AX.elements(element, "AXVisibleRows")
            if !rows.isEmpty {
                children = rows
                if let header = AX.element(element, "AXHeader") { children.insert(header, at: 0) }
            } else {
                children = AX.elements(from: v["AXChildren"])
            }
        } else if role == "AXList" || role == "AXGrid", let visibleKids = AX.attribute(element, "AXVisibleChildren") {
            children = AX.elements(from: visibleKids)
            if children.isEmpty { children = AX.elements(from: v["AXChildren"]) }
        } else {
            children = AX.elements(from: v["AXChildren"])
        }
        for child in children {
            if walk.outOfBudget { return }
            visit(child, scope, walk)
        }
    }

    /// Appends a single focused text control that was absent from the main accessibility tree.
    private func visitSingle(_ element: AXUIElement, _ scope: Scope, _ walk: Walk) {
        let v = AX.attributes(element, Self.baseAttributes)
        guard let role = v["AXRole"] as? String else { return }
        let subrole = v["AXSubrole"] as? String
        var frame = AX.frame(position: v["AXPosition"], size: v["AXSize"]) ?? Rect(x: 0, y: 0, w: 0, h: 0)
        var scope = scope
        if let k = walk.scale { frame = frame.scaled(k); scope.scale = k }
        let kind = Self.kind(role: role, subrole: subrole, actions: AX.actions(element),
                             responds: AX.bool(from: v["AXRespondsToInteraction"]), insideControl: false)
        guard let kind, kind == .textField || kind == .textArea || kind == .searchField || kind == .comboBox else { return }
        let i = appendActionable(element, v, role: role, subrole: subrole, kind: kind, frame: frame, scope: scope,
                                 walk: walk, actions: [], name: nil, nameFrom: nil, scrollable: false)
        walk.actionables[i].hint = [walk.actionables[i].hint, "界面树里找不到它，是应用报告的焦点元素"].compactMap { $0 }.joined(separator: "；")
    }

    /// Electron apps with UI zoom (e.g., 110% or 125%) report web-content coordinates scaled uniformly around the screen origin.
    /// Detection logic lives in `ContentScale.swift` (window content root and embedded web area proofs).
    /// Returns the proven scale multiplier for this subtree, or `nil` if unscaled.
    static func contentScale(_ f: Rect, window w: Rect, depth: Int = 1, siblings: () -> [Rect] = { [] }) -> Double? {
        ContentScale.windowRoot(f, window: w, depth: depth, siblings: siblings)
    }

    /// Checks whether this node proves uniform coordinate scaling for its subtree (content root vs. window, or embedded web area vs. native host view).
    /// Only queried on unproven subtrees so extra AX calls occur only on candidate nodes.
    private func provenScale(_ element: AXUIElement, role: String, raw: Rect, scope: Scope, walk: Walk) -> Double? {
        if scope.region == .window, scope.depth <= 4, role != "AXWindow", let wf = walk.windowFrame,
           let k = Self.contentScale(raw, window: wf, depth: scope.depth, siblings: { Self.siblingFrames(of: element) }) {
            return k
        }
        if role == "AXWebArea", let parent = AX.element(element, "AXParent"), let host = AX.frame(parent) {
            return ContentScale.embedded(web: raw, host: host)
        }
        return nil
    }

    /// Collects sibling frames from the parent and owning window to check whether empty margins around a candidate root contain native views.
    static func siblingFrames(of element: AXUIElement) -> [Rect] {
        var frames: [Rect] = []
        for container in [AX.element(element, "AXParent"), AX.element(element, "AXWindow")] {
            guard let container else { continue }
            for child in AX.elements(container, "AXChildren") where !CFEqual(child, element) {
                if let f = AX.frame(child) { frames.append(f) }
            }
        }
        return frames
    }

    // MARK: - Web Fast Path

    /// Uses `AXUIElementsForSearchPredicate` to fetch visible web controls, links, headings, text, and images in document order in one call.
    /// Supported by Chrome and Safari; returns `false` if unavailable so callers fall back to recursive traversal.
    private func readWeb(_ web: AXUIElement, _ scope: Scope, _ walk: Walk) -> Bool {
        let keys = ["AXControlSearchKey", "AXLinkSearchKey", "AXHeadingSearchKey", "AXStaticTextSearchKey", "AXGraphicSearchKey"]
        let params: [String: Any] = ["AXSearchKey": keys, "AXResultsLimit": 3000, "AXDirection": "AXDirectionNext",
                                     "AXVisibleOnly": true, "AXImmediateDescendantsOnly": false]
        let t0 = Date()
        guard let raw = AX.parameterized(web, "AXUIElementsForSearchPredicate", params as CFDictionary) else { return false }
        Reader.trace("search predicate \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        let results = AX.elements(from: raw)
        guard !results.isEmpty else { return false }
        walk.method = "web-search"
        var parentCache: [ElementKey: AXUIElement?] = [:]
        var containerCache: [ElementKey: Container?] = [:]
        var linkAncestorCache: [ElementKey: AXUIElement?] = [:]
        var collectorByLink: [ElementKey: Collector] = [:]
        let webKey = ElementKey(element: web)
        let webWidth = (AX.frame(web)?.w ?? 1000) * (scope.scale ?? 1)

        func parent(_ e: AXUIElement) -> AXUIElement? {
            let k = ElementKey(element: e)
            if let cached = parentCache[k] { return cached }
            let p = AX.element(e, "AXParent")
            parentCache[k] = p
            return p
        }
        // Nearest semantic container (article / row / dialog / navigation / landmark).
        func container(of e: AXUIElement, depth: Int = 0) -> Container? {
            let k = ElementKey(element: e)
            if k == webKey || depth > 12 { return scope.container }
            if let cached = containerCache[k] { return cached }
            guard let p = parent(e) else { return scope.container }
            let pk = ElementKey(element: p)
            if pk == webKey { containerCache[k] = scope.container; return scope.container }
            let pv = AX.attributes(p, ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPosition", "AXSize"])
            let prole = pv["AXRole"] as? String ?? ""
            let psub = pv["AXSubrole"] as? String ?? ""
            let pname = (AX.string(from: pv["AXTitle"]) ?? AX.string(from: pv["AXDescription"]))?.oneLine(40)
            let pframe = AX.frame(position: pv["AXPosition"], size: pv["AXSize"]).map { f in scope.scale.map { f.scaled($0) } ?? f }
            var result: Container?
            let outer = container(of: p, depth: depth + 1)
            // Row-like containers (wide, short div/li groups without an explicit AXRow role).
            let rowLike = (prole == "AXGroup" || prole == "AXCell" || prole == "AXListItem") && psub != "AXDocumentArticle"
                && pframe.map { f in f.h >= 20 && f.h <= 110 && f.w >= webWidth * 0.45 } ?? false
            if psub == "AXDocumentArticle" { result = walk.newContainer("条目", pname, outer) }
            else if prole == "AXRow" { result = walk.newContainer("行", pname, outer) }
            else if psub == "AXApplicationDialog" || prole == "AXSheet" { result = walk.newContainer("对话框", pname, outer) }
            else if psub == "AXLandmarkNavigation" { result = walk.newContainer("导航", pname, outer) }
            else if psub == "AXLandmarkBanner" { result = walk.newContainer("页头", pname, outer) }
            else if psub == "AXLandmarkComplementary" { result = walk.newContainer("侧栏", pname, outer) }
            else if psub == "AXLandmarkSearch" { result = walk.newContainer("搜索区", pname, outer) }
            else if psub == "AXTabPanel" { result = walk.newContainer("标签页", pname, outer) }
            else if prole == "AXList", let pname, !pname.isEmpty { result = walk.newContainer("列表", pname, outer) }
            else if rowLike, outer?.kind != "行" { result = walk.newContainer("行", pname, outer) }
            else { result = outer }
            containerCache[pk] = result
            containerCache[k] = result
            return result
        }
        // Nearest enclosing link or button ancestor (descendant text supplies its name).
        func controlAncestor(of e: AXUIElement, depth: Int = 0) -> AXUIElement? {
            let k = ElementKey(element: e)
            if depth > 8 || k == webKey { return nil }
            if let cached = linkAncestorCache[k] { return cached }
            guard let p = parent(e), ElementKey(element: p) != webKey else { linkAncestorCache[k] = .some(nil); return nil }
            let prole = AX.string(p, "AXRole") ?? ""
            let found: AXUIElement? = ["AXLink", "AXButton", "AXMenuItem", "AXPopUpButton", "AXRadioButton", "AXCheckBox"].contains(prole)
                ? p : controlAncestor(of: p, depth: depth + 1)
            linkAncestorCache[k] = .some(found)
            return found
        }

        for element in results {
            if walk.outOfBudget { break }
            let key = ElementKey(element: element)
            if walk.seen.contains(key) { continue }
            walk.seen.insert(key)
            walk.visited += 1
            let t1 = Date()
            let v = AX.attributes(element, Self.baseAttributes)
            let dt = Date().timeIntervalSince(t1)
            if dt > 0.05 { Reader.trace("slow attrs \(Int(dt * 1000)) ms role=\(v["AXRole"] as? String ?? "?")") }
            guard let role = v["AXRole"] as? String, AX.bool(from: v["AXHidden"]) != true else { continue }
            let subrole = v["AXSubrole"] as? String
            guard let raw = AX.frame(position: v["AXPosition"], size: v["AXSize"]), !raw.isEmpty else { continue }
            let frame = scope.scale.map { raw.scaled($0) } ?? raw
            if let clip = scope.clip, !frame.intersects(clip) { continue }
            if min(frame.w, frame.h) < 4, role != "AXStaticText" { continue }
            var elementScope = scope
            elementScope.container = container(of: element)
            let ancestor = role == "AXStaticText" || role == "AXImage" || role == "AXHeading" ? controlAncestor(of: element) : nil
            let actions = role == "AXImage" || role == "AXGroup" || role == "AXStaticText" ? AX.actions(element) : []
            let kind = Self.kind(role: role, subrole: subrole, actions: actions, responds: nil,
                                 insideControl: ancestor != nil)
            if let kind {
                let index = appendActionable(element, v, role: role, subrole: subrole, kind: kind, frame: frame,
                                             scope: elementScope, walk: walk, actions: actions, name: nil, nameFrom: nil,
                                             scrollable: false)
                if Self.consumesText(kind) {
                    let collector = Collector()
                    walk.collectors.append((index, collector))
                    collectorByLink[key] = collector
                }
                continue
            }
            // Text inside links/buttons names the ancestor; inside list/article/row/dialog containers, link text is also emitted as InfoText for reading continuity.
            if let ancestor {
                let text = Self.textContent(v, element: element, role: role)
                if let text, !text.isEmpty {
                    collectorByLink[ElementKey(element: ancestor)]?.add(text)
                    if let c = elementScope.container, ["条目", "行", "列表", "对话框"].contains(c.kind),
                       AX.string(ancestor, "AXRole") == "AXLink" {
                        appendInfo(text, type: "link", level: nil, frame: frame, scope: elementScope, walk: walk)
                    }
                }
                continue
            }
            appendText(element, v, role: role, subrole: subrole, frame: frame, scope: elementScope, walk: walk)
        }
        return true
    }

    static let tracing = ProcessInfo.processInfo.environment["PAULIBOT_TRACE"] != nil
    static func trace(_ s: String) { if tracing { FileHandle.standardError.write("[trace] \(s)\n".data(using: .utf8)!) } }

    // MARK: - Classification

    static func kind(role: String, subrole: String?, actions: [String], responds: Bool?, insideControl: Bool) -> Kind? {
        let pressable = actions.contains("AXPress") || actions.contains("AXOpen") || actions.contains("AXConfirm")
            || actions.contains("AXPick") || responds == true
        switch role {
        case "AXButton": return insideControl && !pressable ? nil : .button
        case "AXMenuButton": return .button
        case "AXPopUpButton": return .popup
        case "AXComboBox": return .comboBox
        case "AXTextField":
            return subrole == "AXSearchField" ? .searchField : .textField
        case "AXSearchField": return .searchField
        case "AXTextArea": return .textArea
        case "AXCheckBox": return .checkbox
        case "AXRadioButton": return subrole == "AXTabButton" ? .tab : .radio
        case "AXLink": return .link
        case "AXMenuItem": return .menuItem
        case "AXMenuBarItem": return .menuBarItem
        case "AXSlider": return .slider
        case "AXIncrementor": return .stepper
        case "AXDisclosureTriangle": return .disclosure
        case "AXRow": return insideControl ? nil : .row
        case "AXCell": return pressable && !insideControl ? .cell : nil
        case "AXColorWell": return .colorWell
        case "AXDateField": return .dateField
        case "AXImage": return pressable && !insideControl ? .image : nil
        case "AXGroup", "AXUnknown", "AXLayoutItem", "AXStaticText":
            return pressable && !insideControl ? .group : nil
        case "AXScrollArea":
            return actions.contains("AXScrollDownByPage") || actions.contains("AXScrollUpByPage") ? .scrollArea : nil
        default: return nil
        }
    }

    /// Controls whose display name often comes from descendant text.
    static func consumesText(_ kind: Kind) -> Bool {
        switch kind {
        case .button, .link, .menuItem, .menuBarItem, .tab, .radio, .checkbox, .popup, .row, .cell, .group, .image,
             .disclosure, .segment:
            return true
        default: return false
        }
    }

    static func isTypable(_ kind: Kind) -> Bool {
        [.textField, .textArea, .searchField, .comboBox, .dateField].contains(kind)
    }

    private static func textContent(_ v: [String: CFTypeRef], element: AXUIElement, role: String) -> String? {
        let fromValue = role == "AXStaticText" ? AX.displayValue(from: AX.attribute(element, "AXValue")) : nil
        let s = fromValue ?? AX.string(from: v["AXTitle"]) ?? AX.string(from: v["AXDescription"])
        return s?.oneLine(600)
    }

    // MARK: - Output Recording

    @discardableResult
    private func appendActionable(_ element: AXUIElement, _ v: [String: CFTypeRef], role: String, subrole: String?,
                                  kind: Kind, frame: Rect, scope: Scope, walk: Walk, actions: [String], name: String?,
                                  nameFrom: String?, scrollable: Bool) -> Int {
        let id = registry.id(for: element)
        let secure = subrole == "AXSecureTextField" || role == "AXSecureTextField"
        var typable = Self.isTypable(kind)
        var value: String?
        if Self.valueRoles.contains(role), !secure {
            value = AX.displayValue(from: AX.attribute(element, "AXValue"))?.oneLine(kind == .textArea ? 1200 : 300)
        }
        if kind == .textArea, typable, !AX.isSettable(element, "AXValue"), subrole != "AXContentEditable" {
            // Treat read-only text areas (document bodies, logs) as non-typable.
            typable = AX.bool(from: AX.attribute(element, "AXEditable")) ?? false
        }
        var resolvedName = name ?? ""
        var from = nameFrom ?? "none"
        if name == nil {
            if let t = AX.string(from: v["AXTitle"])?.oneLine(80), !t.isEmpty { resolvedName = t; from = "title" }
            else if let d = AX.string(from: v["AXDescription"])?.oneLine(80), !d.isEmpty { resolvedName = d; from = "description" }
            else if typable || [.cell, .popup, .slider, .checkbox, .radio, .stepper, .colorWell, .dateField].contains(kind),
                    let label = AX.element(element, "AXTitleUIElement"),
                    let t = (AX.string(label, "AXValue") ?? AX.string(label, "AXTitle"))?.oneLine(80), !t.isEmpty {
                resolvedName = t; from = "label"
            } else if typable, let p = AX.string(from: v["AXPlaceholderValue"])?.oneLine(80), !p.isEmpty {
                resolvedName = p; from = "placeholder"
            } else if let h = AX.string(from: v["AXHelp"])?.oneLine(80), !h.isEmpty, kind != .row {
                resolvedName = h; from = "help"
            } else if let ident = AX.string(from: v["AXIdentifier"]), Self.humanIdentifier(ident) {
                resolvedName = ident.oneLine(60); from = "identifier"
            }
        }
        var states: [String] = []
        if AX.bool(from: v["AXEnabled"]) == false { states.append("disabled") }
        if AX.bool(from: v["AXFocused"]) == true { states.append("focused") }
        if kind == .menuItem {
            // For menu items, AXSelected means hover/keyboard highlight rather than the checked state; the current selection is marked by AXMenuItemMarkChar.
            if let mark = AX.string(element, "AXMenuItemMarkChar"), !mark.trimmed.isEmpty { states.append("current") }
            if AX.bool(from: v["AXSelected"]) == true { states.append("highlighted") }
            if !walk.screens.isEmpty, !walk.screens.contains(where: { $0.intersects(frame) }) { states.append("offscreen") }
        } else if AX.bool(from: v["AXSelected"]) == true { states.append("selected") }
        if let expanded = AX.bool(from: v["AXExpanded"]),
           ["AXPopUpButton", "AXComboBox", "AXDisclosureTriangle", "AXRow", "AXMenuButton"].contains(role) || subrole == "AXOutlineRow"
            || (expanded && kind == .button) {
            states.append(expanded ? "expanded" : "collapsed")
        }
        if kind == .checkbox || kind == .radio || kind == .tab, let value {
            states.append(value == "1" ? "checked" : (value == "0" ? "unchecked" : "mixed"))
        }
        let hint = [AX.string(from: v["AXPlaceholderValue"]), AX.string(from: v["AXHelp"])]
            .compactMap { $0?.oneLine(80) }.filter { !$0.isEmpty && $0 != resolvedName }.first
        let url = kind == .link ? ((v["AXURL"] as? URL)?.absoluteString ?? AX.displayValue(from: v["AXURL"])) : nil
        let a = Actionable(
            id: id, kind: kind, role: role, name: resolvedName, nameFrom: from,
            value: kind == .checkbox || kind == .radio || kind == .tab ? nil : value,
            hint: hint, context: nil, region: scope.region, frame: frame.rounded, states: states,
            actions: actions.filter { Self.meaningfulActions.contains($0) }, typable: typable,
            scrollable: scrollable, secure: secure, url: url, order: walk.nextOrder(), within: scope.withinId, group: nil,
            scale: scope.scale
        )
        walk.actionables.append(a)
        let index = walk.actionables.count - 1
        if let container = scope.container { walk.containerOf.append((index, container)) }
        if !resolvedName.isEmpty { scope.collector?.add(resolvedName) }
        return index
    }

    private func appendText(_ element: AXUIElement, _ v: [String: CFTypeRef], role: String, subrole: String?,
                            frame: Rect, scope: Scope, walk: Walk) {
        let type: String
        var level: Int?
        switch role {
        case "AXStaticText": type = "text"
        case "AXHeading":
            type = "heading"
            level = (AX.attribute(element, "AXDisclosureLevel") as? NSNumber)?.intValue
        case "AXImage": type = "image"
        case "AXValueIndicator", "AXProgressIndicator", "AXLevelIndicator", "AXBusyIndicator": type = "status"
        case "AXTextArea", "AXTextField": type = "value"
        default: return
        }
        var text: String?
        switch type {
        case "image":
            text = (AX.string(from: v["AXDescription"]) ?? AX.string(from: v["AXTitle"]))?.oneLine(120)
            if let t = text, !t.isEmpty { text = "[图片] \(t)" }
        case "status":
            let value = AX.displayValue(from: AX.attribute(element, "AXValue"))
            let name = AX.string(from: v["AXDescription"]) ?? AX.string(from: v["AXTitle"]) ?? ""
            text = [name, value.map { "\($0)" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        default:
            text = Self.textContent(v, element: element, role: role)
        }
        guard let text, !text.isEmpty else { return }
        if scope.insideControl || scope.insideLink {
            scope.collector?.add(text)
            return
        }
        scope.collector?.add(text)
        appendInfo(text, type: type, level: level, frame: frame, scope: scope, walk: walk)
    }

    private func appendInfo(_ text: String, type: String, level: Int?, frame: Rect?, scope: Scope, walk: Walk) {
        let info = InfoText(id: "t\(walk.texts.count + 1)", text: text, type: type, level: level, region: scope.region,
                            frame: frame?.rounded, group: nil, order: walk.nextOrder())
        walk.texts.append(info)
        if let container = scope.container {
            container.texts.append(text)
            walk.textContainers.append((walk.texts.count - 1, container))
        }
    }

    static func humanIdentifier(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 40, !s.hasPrefix("_NS"), !s.contains(";"), !s.contains(":") else { return false }
        return s.contains(where: { $0.isLetter }) && !s.allSatisfy({ $0.isNumber || $0 == "-" })
    }

    // MARK: - Menus

    private func openMenus(_ app: AXUIElement) -> [AXUIElement] {
        var menus: [AXUIElement] = []
        for child in AX.elements(app, "AXChildren") where AX.string(child, "AXRole") == "AXMenu" {
            if let f = AX.frame(child), !f.isEmpty { menus.append(child) }
        }
        if let bar = AX.element(app, "AXMenuBar") {
            for item in AX.elements(bar, "AXChildren") {
                for menu in AX.elements(item, "AXChildren") where AX.string(menu, "AXRole") == "AXMenu" {
                    if let f = AX.frame(menu), !f.isEmpty { menus.append(menu) }
                }
            }
        }
        return menus
    }

    private func readMenuBar(_ app: AXUIElement, _ walk: Walk) {
        guard let bar = AX.element(app, "AXMenuBar") else { return }
        for (i, item) in AX.elements(bar, "AXChildren").enumerated() where i > 0 {
            let v = AX.attributes(item, ["AXRole", "AXTitle", "AXPosition", "AXSize", "AXEnabled"])
            guard let title = AX.string(from: v["AXTitle"])?.oneLine(40), !title.isEmpty,
                  let frame = AX.frame(position: v["AXPosition"], size: v["AXSize"]) else { continue }
            let a = Actionable(id: registry.id(for: item), kind: .menuBarItem, role: "AXMenuBarItem", name: title,
                               nameFrom: "title", value: nil, hint: nil, context: nil, region: .menubar, frame: frame.rounded,
                               states: [], actions: ["AXPress"], typable: false, scrollable: false, secure: false,
                               url: nil, order: walk.nextOrder(), within: nil, group: nil)
            walk.actionables.append(a)
        }
    }
}
