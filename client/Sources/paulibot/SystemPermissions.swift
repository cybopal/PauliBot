import AppKit
import ApplicationServices
import Combine

/// Both silent checks report access for the calling process, which may cache a grant after revocation.
struct PermissionReading: Equatable {
    let accessibility: Bool
    let screen: Bool

    static var current: Self { Self(accessibility: AX.isTrusted, screen: Capture.hasPermission) }

    // The terminal owns TCC access for unbundled launches. Keep diagnostics out of the device protocol and chat.
    var terminalWarnings: [String] {
        var warnings: [String] = []
        if !accessibility { warnings.append("Grant Accessibility to your terminal in System Settings > Privacy & Security.") }
        if !screen { warnings.append("Grant Screen Recording to your terminal in System Settings > Privacy & Security.") }
        return warnings
    }

    // Encode both flags in four distinct exit codes without opening windows, capturing the screen or connecting a second device.
    var exitCode: Int32 { 64 + (accessibility ? 1 : 0) + (screen ? 2 : 0) }
    static func decode(_ code: Int32) -> Self? {
        guard (64...67).contains(code) else { return nil }
        return Self(accessibility: code & 1 != 0, screen: code & 2 != 0)
    }

    /// Launch the bundled executable off the main thread without a shell, PATH lookup or inherited login environment.
    static func probe(_ completed: @escaping (PermissionReading?) -> Void) {
        guard Launch.inBundle, let path = Bundle.main.executablePath else { completed(nil); return }
        DispatchQueue.global(qos: .utility).async {
            let result = readFromChild(path)
            DispatchQueue.main.async { completed(result) }
        }
    }

    private static func readFromChild(_ path: String) -> Self? {
        guard let child = try? ChildProcess.spawn(path, ["permission-preflight"], environment: [:],
                                                  mergeOutput: true, searchPath: false) else { return nil }
        defer { close(child.stdoutFD) }
        let deadline = ContinuousClock.now + .seconds(3)
        var status: Int32 = 0
        // Use a single waiter. Signal only an unreaped child so a delayed callback cannot kill a reused PID.
        while true {
            let result = waitpid(child.pid, &status, WNOHANG)
            if result == child.pid {
                return status & 0x7f == 0 ? decode((status >> 8) & 0xff) : nil
            }
            if result < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if ContinuousClock.now >= deadline {
                child.kill(SIGKILL)
                _ = child.wait()
                return nil
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }
}

enum AccessState: String {
    case granted, denied, restart, unknown

    init(current: Bool, fresh: Bool?, previous: AccessState?) {
        guard let fresh else {
            // A timeout cannot undo an independently confirmed grant that still needs a restart.
            if current { self = .unknown }
            else { self = previous == .restart ? .restart : .denied }
            return
        }
        self = fresh ? (current ? .granted : .restart) : .denied
    }
}

struct SystemAccess: Equatable {
    var accessibility: AccessState
    var screen: AccessState

    init(accessibility: AccessState = .granted, screen: AccessState = .granted) {
        self.accessibility = accessibility
        self.screen = screen
    }

    init(current: PermissionReading, fresh: PermissionReading?, previous: SystemAccess? = nil) {
        accessibility = AccessState(current: current.accessibility, fresh: fresh?.accessibility, previous: previous?.accessibility)
        screen = AccessState(current: current.screen, fresh: fresh?.screen, previous: previous?.screen)
    }

    var requiresRestart: Bool { accessibility == .restart || screen == .restart }
    var requiresCheck: Bool { accessibility == .unknown || screen == .unknown }

    // A failed probe cannot authorize access or establish a reason to interrupt the user.
    var allGranted: Bool { accessibility == .granted && screen == .granted }
    var requiresSetup: Bool {
        accessibility == .denied || screen == .denied || requiresRestart
    }

    subscript(_ pane: PrivacyPane) -> AccessState {
        switch pane {
        case .accessibility: return accessibility
        case .screen: return screen
        }
    }
}

/// Poll locally and recheck in a fresh process when leaving System Settings to avoid launching children on unrelated pages.
@MainActor
final class PermissionMonitor {
    private weak var model: AppModel?
    private let read: () -> PermissionReading
    private let uptime: () -> TimeInterval
    private var timer: Timer?
    private var settingsObserver: AnyCancellable?
    private var last: PermissionReading?
    private var checking = false
    private var pending = false
    private var nextCheck: TimeInterval = 0
    private var retryAt: TimeInterval?
    private var guideTicks = 0
    private var promptsInFlight = Set<PrivacyPane>()
    private var nextPrompt: [PrivacyPane: TimeInterval] = [:]

    init(model: AppModel, read: @escaping () -> PermissionReading = { .current },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.model = model
        self.read = read
        self.uptime = uptime
    }

    /// Only the Grant button can request a prompt. Check both what the user clicked and the latest reading.
    func requestGrant(_ pane: PrivacyPane, displayed: AccessState, inBundle: Bool,
                      prompt: (PrivacyPane, @escaping @MainActor () -> Void) -> Void) {
        guard inBundle, displayed == .denied, let model, model.canOpenPrivacyPane,
              model.systemAccess[pane] == .denied else { return }
        // AX can return immediately while its prompt is still appearing. Screen capture can stay blocked.
        let now = uptime()
        guard now >= nextPrompt[pane, default: 0], promptsInFlight.insert(pane).inserted else { return }
        nextPrompt[pane] = now + 2
        prompt(pane) { [weak self] in self?.promptsInFlight.remove(pane) }
    }

    /// A new visit can retry a canceled prompt, but must never duplicate a pending system request.
    func endGrantSession() {
        nextPrompt.removeAll()
    }

    func start() {
        guard timer == nil, let model else { return }
        let initial = read()
        last = initial
        model.applyPermissions(SystemAccess(current: initial, fresh: initial))
        model.voice?.refreshPermission()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        settingsObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didDeactivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .filter { $0.bundleIdentifier == "com.apple.systempreferences" }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh(afterSettings: true) }
    }

    deinit { timer?.invalidate() }

    func stop() {
        timer?.invalidate()
        timer = nil
        settingsObserver = nil
        model?.permissionGuide.dismiss()
        model = nil  // The sole waiter still reaps the child. Ignore late results after the monitor stops.
    }

    func tick() {
        guard let model else { return }
        model.voice?.refreshPermission()
        let current = read()
        // Back off after each of four automatic checks. Manual checks and activation remain available.
        guideTicks = model.permissionGuide.pane == nil ? 0 : guideTicks + 1
        if current != last || pending || [1, 3, 7, 15].contains(guideTicks) {
            request(current)
        } else if guideTicks == 0, let retryAt, uptime() >= retryAt {
            request(current, isRetry: true)
        }
    }

    func refresh(afterSettings: Bool = false) {
        model?.voice?.refreshPermission()
        request(read(), afterSettings: afterSettings)
    }

    private func request(_ current: PermissionReading, afterSettings: Bool = false, isRetry: Bool = false) {
        guard let model else { return }
        let changed = current != last
        if changed {
            var next = model.systemAccess
            if !current.accessibility, last?.accessibility != false { next.accessibility = .denied }
            if !current.screen, last?.screen != false { next.screen = .denied }
            last = current
            model.applyPermissions(next)
        }
        // Coalesce requests. Discard stale readings and probe again after access changes or leaving System Settings.
        guard !checking else {
            if changed || afterSettings { pending = true }
            return
        }
        let now = uptime()
        guard now >= nextCheck else { pending = true; return }
        pending = false
        retryAt = nil
        checking = true
        nextCheck = now + 2
        model.permissionProbe { [weak self] fresh in
            guard let self, let model = self.model else { return }
            self.checking = false
            let observed = self.read()
            if self.pending || current != observed {
                self.request(observed)
                return
            }
            let access = SystemAccess(current: current, fresh: fresh, previous: model.systemAccess)
            // Retry once after an inconclusive check. A newer request supersedes the scheduled retry.
            if access.requiresCheck && !isRetry { self.retryAt = self.uptime() + 2 }
            model.applyPermissions(access)
        }
    }
}

enum SetupPanel: String {
    case permissions  // Close automatically once required permissions are granted.
    case manage       // Manual checks include optional microphone access.
    case approval     // Require acknowledgment of the default server approval policy.
}

extension AppModel {
    /// Prompt once per denial. Polling, navigation, reactivation and reopening the window respect Later.
    func syncSetupPanel(inBundle: Bool = Launch.inBundle) {
        if systemAccess.allGranted { deferredPermissions = false }
        if dialog != nil || busy {
            if setupPanel != nil {
                permissionGuide.dismiss()
                setupPanel = nil
            }
            return
        }
        if setupPanel == .permissions, systemAccess.allGranted { setupPanel = nil }
        if setupPanel == .approval, !showAllowAllNotice { setupPanel = nil }
        guard accountSignedIn || (serverUsesToken && serverTokenSet), pendingCustomServer == nil else {
            if setupPanel == .permissions || setupPanel == .approval { dismissSetupPanel() }
            deferredPermissions = false
            return
        }
        guard setupPanel == nil else { return }
        if inBundle, systemAccess.requiresSetup, !deferredPermissions {
            setupPanel = .permissions
        } else if showAllowAllNotice {
            setupPanel = .approval
        }
        if setupPanel != nil, !showSettings { showSettings = true }
    }

    func openPermissions() {
        guard dialog == nil, !busy else { return }
        refreshPermissions()
        setupPanel = systemAccess.requiresSetup && Launch.inBundle
            && (accountSignedIn || (serverUsesToken && serverTokenSet)) && pendingCustomServer == nil ? .permissions : .manage
    }

    func dismissSetupPanel() {
        guard let current = setupPanel else { return }
        if current == .permissions || (current == .manage && systemAccess.requiresSetup) {
            deferredPermissions = true
        }
        permissionMonitor.endGrantSession()
        permissionGuide.dismiss()
        setupPanel = nil
    }

    func acknowledgeApproval(openSettings: Bool) {
        dismissAllowAllNotice()
        dismissSetupPanel()
        if openSettings { settingsScrollTarget = "approval" }
    }

    var missingAccessibility: Bool { systemAccess.accessibility != .granted }
    var missingScreen: Bool { systemAccess.screen != .granted }

    func startPermissionMonitor() {
        guard Launch.inBundle else { return }
        permissionGuide.onRecheck = { [weak self] in self?.refreshPermissions() }
        permissionMonitor.start()
    }

    func applyPermissions(_ value: SystemAccess) {
        if value != systemAccess { systemAccess = value }
        if let pane = permissionGuide.pane, value[pane] == .granted || value[pane] == .restart {
            permissionGuide.dismiss()
        }
    }

    func refreshPermissions() {
        guard Launch.inBundle else { voice?.refreshPermission(); return }
        permissionMonitor.refresh()
    }

    fileprivate var canOpenPrivacyPane: Bool {
        !busy && dialog == nil && (setupPanel == .permissions || setupPanel == .manage)
    }

    func openPrivacyPane(_ pane: PrivacyPane, displayed: AccessState) {
        guard canOpenPrivacyPane else { return }
        permissionGuide.dismiss()
        permissionMonitor.requestGrant(pane, displayed: displayed, inBundle: Launch.inBundle) { requested, finished in
            // Screen capture can wait for user input. Never block the UI or infer a grant from a request.
            DispatchQueue.global(qos: .userInitiated).async {
                switch requested {
                case .accessibility:
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                case .screen:
                    _ = CGRequestScreenCaptureAccess()
                }
                DispatchQueue.main.async { finished() }
            }
        }
        guard NSWorkspace.shared.open(pane.url) else { return }
        if Launch.inBundle, !Launch.isTranslocated(), systemAccess[pane] == .denied {
            permissionGuide.present(pane)
        }
    }
}

enum PermissionText {
    static var grant: String { L("common.grant") }
    static var recheck: String { L("permissions.check_again") }
    static var restart: String { L("common.relaunch") }
    static var restartHint: String {
        L("permissions.restart_hint", Launch.appDisplayName)
    }
    static var unavailable: String {
        L("permissions.check_failed")
    }
}

extension AccessState {
    var label: String? {
        switch self {
        case .granted: return nil
        case .denied: return L("settings.permissions.status_not_granted")
        case .restart: return L("permissions.restart_needed")
        case .unknown: return L("permissions.unverified")
        }
    }
}
