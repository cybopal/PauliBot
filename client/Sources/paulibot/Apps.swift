import AppKit

struct TargetApp {
    let pid: pid_t
    let name: String
    let bundleId: String?
}

struct InstalledApp: Codable {
    let name: String
    let path: String
    let bundleId: String?
}

/// Application targeting, launching/switching, and installed app catalog. Also tracks the
/// "last non-excluded frontmost app": when the user types a task in a terminal, the terminal is
/// frontmost, while the real automation target is whichever app was active before it.
final class Apps {
    private let lock = NSLock()
    private var lastNonExcluded: pid_t?
    private var excluded = Set<pid_t>()
    private var catalogCache: [InstalledApp]?
    private var observer: NSObjectProtocol?

    init() {
        excluded.insert(ProcessInfo.processInfo.processIdentifier)
        if let front = NSWorkspace.shared.frontmostApplication { note(front.processIdentifier) }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.note(app.processIdentifier)
        }
    }

    func setExcluded(_ pids: [pid_t]) {
        lock.lock(); defer { lock.unlock() }
        excluded = Set(pids + [ProcessInfo.processInfo.processIdentifier])
        // The excluded host (e.g., terminal) may already be recorded as lastNonExcluded; clear it.
        if let last = lastNonExcluded, excluded.contains(last) { lastNonExcluded = nil }
    }

    private func note(_ pid: pid_t) {
        if let app = NSRunningApplication(processIdentifier: pid), Self.isSystem(app) { return }
        lock.lock(); defer { lock.unlock() }
        if !excluded.contains(pid) { lastNonExcluded = pid }
    }

    /// System processes: when no app is active, frontmost may transiently report loginwindow (which has a "Login" window that looks like a lock screen); never target them.
    static let systemBundles: Set<String> = [
        "com.apple.loginwindow", "com.apple.dock", "com.apple.systemuiserver", "com.apple.controlcenter",
        "com.apple.notificationcenterui", "com.apple.WindowManager", "com.apple.universalcontrol", "com.apple.screencaptureui",
    ]

    static func isSystem(_ app: NSRunningApplication) -> Bool {
        Self.systemBundles.contains(app.bundleIdentifier ?? "") || app.activationPolicy == .prohibited
    }

    /// Whether the screen is actually locked (screen reading and actions are pointless while locked).
    static var screenLocked: Bool {
        let d = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? ((d["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false)
    }

    /// Returns true if the requested target is this process itself (by PID or bundle ID, including another instance with the same bundle ID). Pure function.
    /// Never target our own windows: walking our own accessibility tree on a worker thread races with main-thread UI mutations and can crash
    /// (2026-11-12: passing the panel's own PID to observe caused a segfault in Reader.appendInfo), and the agent should not automate its own panel.
    static func isSelf(pid: Int32?, bundleId: String?, ownPid: Int32 = ProcessInfo.processInfo.processIdentifier,
                       ownBundleId: String? = Bundle.main.bundleIdentifier,
                       bundleOf: (Int32) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }) -> Bool {
        if let pid, pid == ownPid { return true }
        guard let own = ownBundleId, !own.isEmpty else { return false }
        if let bundleId, bundleId.caseInsensitiveCompare(own) == .orderedSame { return true }
        if let pid, let other = bundleOf(pid), other.caseInsensitiveCompare(own) == .orderedSame { return true }
        return false
    }

    func resolveTarget(pid: Int32?, bundleId: String?, exclude: [Int32]) -> TargetApp? {
        if !exclude.isEmpty {
            lock.lock()
            for p in exclude { excluded.insert(p) }
            if let last = lastNonExcluded, excluded.contains(last) { lastNonExcluded = nil }
            lock.unlock()
        }
        // Explicitly targeting this app itself: refuse as a target (caller treats it as no target rather than falling back to another app).
        if Self.isSelf(pid: pid, bundleId: bundleId) { return nil }
        if let pid, let app = NSRunningApplication(processIdentifier: pid) { return info(app) }
        if let bundleId, let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
            return info(app)
        }
        lock.lock()
        let excludedNow = excluded
        let last = lastNonExcluded
        lock.unlock()
        // Skip auxiliary processes without a Dock icon (e.g., screen-recording toolbars like "Lark Helper"):
        // they have no actionable main window, producing an empty read that forces a full-screen screenshot.
        if let front = NSWorkspace.shared.frontmostApplication, !excludedNow.contains(front.processIdentifier), !Self.isSystem(front),
           front.activationPolicy == .regular {
            return info(front)
        }
        if let last, let app = NSRunningApplication(processIdentifier: last), !app.isTerminated { return info(app) }
        // Last resort: pick the topmost regular application window from the window list.
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                guard (w[kCGWindowLayer as String] as? Int) == 0, let p = w[kCGWindowOwnerPID as String] as? pid_t,
                      !excludedNow.contains(p), let app = NSRunningApplication(processIdentifier: p),
                      app.activationPolicy == .regular else { continue }
                return info(app)
            }
        }
        return nil
    }

    func info(_ app: NSRunningApplication) -> TargetApp {
        TargetApp(pid: app.processIdentifier, name: app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)",
                  bundleId: app.bundleIdentifier)
    }

    func frontmost() -> AppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return AppInfo(name: app.localizedName ?? "", bundleId: app.bundleIdentifier, pid: app.processIdentifier)
    }

    func running() -> [AppInfo] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map {
            AppInfo(name: $0.localizedName ?? $0.bundleIdentifier ?? "", bundleId: $0.bundleIdentifier, pid: $0.processIdentifier)
        }
    }

    /// Catalog of installed apps on this Mac (display name, path, bundle ID). Cached to avoid scanning every step.
    func catalog() -> [InstalledApp] {
        if let catalogCache { return catalogCache }
        var out: [InstalledApp] = []
        var seen = Set<String>()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "\(home)/Applications",
                     "/Applications/Utilities"]
        for root in roots {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: root) else { continue }
            for item in items {
                let path = "\(root)/\(item)"
                if item.hasSuffix(".app") {
                    add(path)
                } else if (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil, !item.hasPrefix(".") {
                    for sub in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where sub.hasSuffix(".app") {
                        add("\(path)/\(sub)")
                    }
                }
            }
        }
        func add(_ path: String) {
            guard !seen.contains(path) else { return }
            seen.insert(path)
            let bundle = Bundle(path: path)
            let display = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
            out.append(InstalledApp(name: display, path: path, bundleId: bundle?.bundleIdentifier))
        }
        catalogCache = out
        return out
    }

    /// Finds an app by name (prefers running apps); matches localized name, display name, and bundle ID case-insensitively.
    func find(_ query: String) -> (running: NSRunningApplication?, installed: InstalledApp?) {
        let q = query.lowercased().trimmed
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        func score(_ name: String, _ bundle: String?) -> Int {
            let n = name.lowercased()
            if n == q || bundle?.lowercased() == q { return 3 }
            if n.hasPrefix(q) || q.hasPrefix(n) { return 2 }
            if n.contains(q) || q.contains(n) || (bundle?.lowercased().contains(q) ?? false) { return 1 }
            return 0
        }
        let rBest = running.map { ($0, score($0.localizedName ?? "", $0.bundleIdentifier)) }.filter { $0.1 > 0 }
            .max(by: { $0.1 < $1.1 })
        let iBest = catalog().map { ($0, score($0.name, $0.bundleId)) }.filter { $0.1 > 0 }.max(by: { $0.1 < $1.1 })
        var r = rBest?.0
        if let (inst, iScore) = iBest, iScore > (rBest?.1 ?? 0) {
            // Installed app name is a closer match: reuse its running instance if active, otherwise leave `r` nil so it gets launched.
            r = running.first { ($0.bundleIdentifier != nil && $0.bundleIdentifier == inst.bundleId) || $0.bundleURL?.path == inst.path }
        }
        return (r, iBest?.0)
    }

    /// Switches to a running app or launches it, waiting up to `timeout` seconds for it to become frontmost.
    func bringToFront(_ query: String, timeout: Double = 8) -> (AppInfo?, String) {
        let found = find(query)
        if let app = found.running {
            app.unhide()
            app.activate(options: [.activateAllWindows])
            var front = waitFrontmost(app.processIdentifier, timeout: 2)
            if !front {
                // Fallback: bring it to the front via Accessibility.
                AX.set(AX.application(app.processIdentifier), "AXFrontmost", kCFBooleanTrue)
                front = waitFrontmost(app.processIdentifier, timeout: 1.5)
            }
            // Running with all windows closed (common for apps like Finder or music players): reopen it like clicking the Dock icon so its main window appears.
            if !hasVisibleWindow(app.processIdentifier), let url = app.bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                let sem = DispatchSemaphore(value: 0)
                NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in sem.signal() }
                _ = sem.wait(timeout: .now() + 3)
                let deadline = Date().addingTimeInterval(3)
                while Date() < deadline, !hasVisibleWindow(app.processIdentifier) { Thread.sleep(forTimeInterval: 0.15) }
                front = waitFrontmost(app.processIdentifier, timeout: 1)
                return (appInfo(app), hasVisibleWindow(app.processIdentifier) ? "切换到运行中的应用，并重新打开了它的主窗口" : "切换到运行中的应用，但它没有打开的窗口")
            }
            return (appInfo(app), front ? "切换到运行中的应用" : "尝试切换，但它没有成为前台")
        }
        guard let installed = found.installed else { return (nil, "找不到应用「\(query)」") }
        let sem = DispatchSemaphore(value: 0)
        var launched: NSRunningApplication?
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: installed.path), configuration: config) { app, _ in
            launched = app
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
        guard let launched else { return (nil, "打开「\(installed.name)」失败") }
        _ = waitFrontmost(launched.processIdentifier, timeout: timeout)
        // Wait for the first window to appear.
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !AX.elements(AX.application(launched.processIdentifier), "AXWindows").isEmpty { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return (appInfo(launched), "打开了「\(installed.name)」")
    }

    func openURL(_ url: String, app: String?) -> (AppInfo?, String) {
        guard let u = URL(string: url) else { return (nil, "网址无效：\(url)") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let sem = DispatchSemaphore(value: 0)
        var opened: NSRunningApplication?
        var failure: String?
        if let app, let installed = find(app).installed {
            NSWorkspace.shared.open([u], withApplicationAt: URL(fileURLWithPath: installed.path), configuration: config) { a, e in
                opened = a; failure = e?.localizedDescription; sem.signal()
            }
        } else {
            NSWorkspace.shared.open(u, configuration: config) { a, e in opened = a; failure = e?.localizedDescription; sem.signal() }
        }
        _ = sem.wait(timeout: .now() + 8)
        if let opened { _ = waitFrontmost(opened.processIdentifier, timeout: 3) }
        return (opened.map(appInfo), failure.map { "打开网址失败：\($0)" } ?? "打开了网址")
    }

    func hasVisibleWindow(_ pid: pid_t) -> Bool {
        AX.elements(AX.application(pid), "AXWindows").contains { w in
            AX.bool(w, "AXMinimized") != true && AX.string(w, "AXSubrole") != "AXDesktop" && (AX.frame(w).map { !$0.isEmpty } ?? false)
        }
    }

    func waitFrontmost(_ pid: pid_t, timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    func appInfo(_ app: NSRunningApplication) -> AppInfo {
        AppInfo(name: app.localizedName ?? "", bundleId: app.bundleIdentifier, pid: app.processIdentifier)
    }

    /// Global frames of all screens (top-left origin, relative to the primary display).
    static func screenFrames() -> [Rect] {
        guard let primary = NSScreen.screens.first else { return [] }
        let h = primary.frame.height
        return NSScreen.screens.map { s in
            Rect(x: Double(s.frame.minX), y: Double(h - s.frame.maxY), w: Double(s.frame.width), h: Double(s.frame.height))
        }
    }
}
