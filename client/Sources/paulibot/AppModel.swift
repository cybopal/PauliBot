import AppKit
import Foundation

/// A single transcript record shown in the panel.
struct TranscriptEntry: Identifiable, Equatable {
    /// `interrupted`: task stopped mid-run (user stop or backend exit), recording where it stopped.
    /// User-stopped (`byUser`) bubbles auto-close after 5 s like completions; backend-disconnect interruptions stay pinned like errors.
    enum Kind: Equatable { case user, step, adjust, reply, tool, result, info, error, allowed, interrupted }
    let id = UUID()
    /// Timestamp when this entry was recorded (shown on completed and pinned bubbles).
    let at = Date()
    var kind: Kind
    var text: String
    var detail: String = ""
    var toolCallId: String?
    /// Step tag shown in the Steps disclosure; defaults by entry kind if omitted.
    var tag: String?
    /// True when `interrupted` was initiated by the user (stop button, shortcut, menu, or voice stop) rather than a backend disconnect.
    var byUser = false
}

/// Prompt sent by the cloud agent (`ask`) waiting on the user for confirmation, handoff, or selection.
struct PendingDialog: Equatable {
    /// Request identifier echoed back in the `answer` payload.
    var requestId: String
    /// `select`: choose one option; `confirm`: yes/no (first item in `options` is affirmative).
    var method: String
    var title: String
    var message: String
    var options: [String]
    /// True when the cloud supplied custom button labels (blocking approval or handoff prompt).
    /// Answering negatively stops the task, so the UI transitions to the stopped state immediately.
    var waitsOnUser = false
}

/// Panel state and actions. The agent runs on the server; the in-process DeviceClient (via BackendClient),
/// screen reader, and executor all run inside this process, with the server invoking screen reads and actions
/// through DeviceClient over the local Unix socket. "Backend" in this codebase refers to that server connection.
@MainActor
final class AppModel: ObservableObject {
    @Published var input = ""
    @Published var busy = false
    @Published var mode = "idle"
    @Published var statusTitle = L("common.status.connecting_server")
    @Published var statusDetail = ""
    @Published var goal = ""
    @Published var entries: [TranscriptEntry] = []
    @Published var dialog: PendingDialog?
    /// Slow-network warning pushed by the server (`net_slow` / `net_ok`): rendered on the status bubble and cleared on task end, stop, disconnect, or new conversation.
    @Published var netNote: NetNote?
    /// Target section to open when the settings window appears (from notice buttons); cleared after navigating.
    @Published var settingsScrollTarget: String?
    @Published var showSettings = false
    /// UI language (Settings -> General): Chinese or English. Defaults to the system language when unset; persisted in `gui.json` under `language`.
    /// Because the server uses the UI language supplied at connect time for replies, changing it triggers a reconnect once idle.
    @Published var language = UILanguage.system() {
        didSet {
            guard oldValue != language else { return }
            updateGuiSettings(["language": language.rawValue])
            applyLanguage()
            reconnectWhenIdle()
        }
    }
    /// Screen-edge neon glow while automating (Settings -> General); persisted in `gui.json` under `glow` (EdgeGlow.swift).
    @Published var edgeGlow = true {
        didSet { if oldValue != edgeGlow { updateGlow(["enabled": edgeGlow]) } }
    }
    /// Global shortcut to stop the current task (Settings -> Shortcuts); persisted in `gui.json` under `stopShortcut` (nil disables it).
    @Published var stopShortcut: ShortcutSpec? = .stopFallback {
        didSet {
            if oldValue != stopShortcut {
                updateGuiSettings(["stopShortcut": stopShortcut?.json ?? NSNull(), "shortcutsVersion": ShortcutMigration.currentVersion])
                applyStopShortcut()
            }
        }
    }
    /// Stores the raw error enum so the displayed message updates dynamically when the UI language changes without re-registering the hotkey.
    @Published private var stopHotkeyError: HotKeyError?
    var stopHotkeyProblem: String? { stopHotkeyError?.message }
    /// Live system hotkey registrar installed by CompanionController at startup; nil during self-checks so settings save without claiming a hotkey.
    var stopHotKey: StopHotKey? {
        didSet { applyStopShortcut() }
    }
    /// Injectable shortcut registrar for self-checks (avoids grabbing a real global hotkey).
    private let registerStopShortcut: ((ShortcutSpec?) -> HotKeyError?)?
    @Published var backendReady = false
    /// User-actionable connection error (signed out, session expired, prolonged disconnect) shown as a pinned notice; transient reconnects stay out of this banner.
    @Published var backendError: String?
    /// Primary recovery button action for `backendError` (sign in, server settings, or reconnect).
    @Published var backendFix = ConnectionFix.reconnect
    /// True when an established server link dropped and DeviceClient is automatically reconnecting to resume the session.
    /// The UI shows a reconnecting notice and blocks new submissions until the link recovers.
    @Published private(set) var linkDown = false
    /// Whether messages can currently be sent to the server (connected and link healthy).
    var serverReachable: Bool { backendReady && !linkDown }
    @Published var footer = ""
    /// Local setup is independent of server approvals. Dismissing it creates no transcript entry or reply.
    @Published var setupPanel: SetupPanel?
    var deferredPermissions = false
    /// PermissionMonitor updates bundled apps. CLI launches only display inherited access.
    @Published var systemAccess = SystemAccess()
    var permissionProbe: (@escaping (PermissionReading?) -> Void) -> Void = PermissionReading.probe
    lazy var permissionMonitor = PermissionMonitor(model: self)
    let permissionGuide = PermissionGuide()
    /// Base environment passed to DeviceClient (and commands it launches for the server). Populated with login-shell env when launched from Finder (see ShellEnvironment); nil when launched from a terminal.
    var baseEnvironment: [String: String]?

    // Settings
    // The next two settings are persisted per user on the server (`get_settings` / `set_settings`; see Remote Settings below), not stored locally.
    /// Allow all actions without confirmation: enabled by default on the server and read on each approval check.
    @Published var allowAll = true
    /// Persist acknowledgment of the first-run notice in gui.json under allowAllNoticeSeen.
    @Published var allowAllNoticeSeen = false
    /// A failed permission probe must neither open a new notice nor dismiss one already on screen.
    var showAllowAllNotice: Bool {
        guard remoteSettingsLoaded, allowAll, !allowAllNoticeSeen else { return false }
        return setupPanel == .approval ? !systemAccess.requiresSetup : systemAccess.allGranted
    }
    /// Browser app name used to open URLs on this Mac (empty means the system default browser). Takes effect on the next task.
    @Published var browser = ""
    /// True once remote settings have been fetched for this connection; editing stays disabled beforehand.
    @Published private(set) var remoteSettingsLoaded = false
    /// Reason remote settings could not be fetched (e.g., older server or save failure); nil when healthy.
    @Published private(set) var remoteSettingsProblem: String?
    /// Last confirmed server values vs. desired in-flight values; only send updates when they differ, and revert on failure.
    private var remoteSettings = RemoteSettings()
    private var wantedSettings = RemoteSettings()
    /// Count of in-flight `set_settings` requests; UI syncs back to `remoteSettings` only once all finish (prevents flicker on rapid toggles).
    private var pendingSettingWrites = 0
    @Published var settingsNote = ""

    // Server target (ServerConfig.swift). Official locked builds always use the edition's official cloud;
    // custom and dev builds expose a Server settings tab to choose official cloud or a custom host.
    @Published var serverProduction = true
    /// Whether the currently saved server is official cloud; differing from `serverProduction` means the user switched to custom but hasn't saved yet, so existing sign-in state belongs to the old server.
    @Published private(set) var serverSavedProduction = true
    var serverChoicePending: Bool { serverProduction != serverSavedProduction }
    /// Custom server host (domain or IP), port, and TLS switch (empty host/port and `tls == true` when using official cloud).
    @Published var serverHost = ""
    @Published var serverPort = ""
    @Published var serverTLS = true
    /// Unsaved static token input; cleared immediately on save and never echoed back.
    @Published var serverTokenInput = ""
    @Published var serverTokenSet = false
    @Published var serverNote = ""
    /// True when authenticating with a static token; false uses email/password account sign-in (Account.swift).
    @Published var serverUsesToken = false
    /// Unofficial custom server waiting for in-memory user confirmation before connecting (never persisted, loopback not exempt).
    @Published var pendingCustomServer: ServerConfig?
    /// Hostname of the active unofficial custom server (shown in the menu bar and persistent bubble badge).
    @Published var activeCustomServerHost: String?
    private var customConfirm = CustomServerConfirmation()
    /// Account mode: whether signed in to the current server and the signed-in email.
    @Published var accountSignedIn = false
    @Published var accountEmail = ""
    /// Sign-in form inputs; password is cleared on success and never written to disk.
    @Published var loginEmail = ""
    @Published var loginPassword = ""
    @Published var loginBusy = false
    /// Two-step confirmation state for Sign Out.
    @Published var confirmingSignOut = false
    /// Server URL that the active backend connection was started with (saved config may have changed since); nil when disconnected.
    var connectedServerURL: String?

    let home = FileManager.default.homeDirectoryForCurrentUser.path
    private let testAgentHome: String?
    /// Config directory; only `devLocalControl` allows `PAULIBOT_HOME` overrides, while packaged builds stay pinned to their dedicated directories.
    var agentHome: String {
        testAgentHome ?? BuildMode.current.resolveAgentHome(userHome: home, env: ProcessInfo.processInfo.environment)
    }
    let backend = BackendClient()
    var server: SocketServer?
    var releaseKeyboard: (() -> Void)?
    var quitApp: (() -> Void)?
    private var streamingEntry: UUID?
    /// Buffers server model errors until `agent_end` reports whether automatic retry will happen (ModelError.swift).
    private var errorGate = ModelErrorGate()
    /// Single reusable `.info` bubble updated in place across automatic retry attempts.
    private var reconnectEntry: UUID?
    private var toolEntries: [String: UUID] = [:]
    private var intentionalQuit = false
    /// Scheduled reconnect or post-restart connect work item; cancelled if superseded by another action.
    private var pendingStart: DispatchWorkItem?
    /// Consecutive failed connection attempts (drives backoff and notice timing via ConnectionRecovery).
    private var reconnectFailures = 0
    /// Timestamp when the current connection became ready; nil while disconnected.
    private var connectedAt: Date?
    /// Monotonic connection generation so late `get_state` responses from earlier connections are ignored.
    private var connectGeneration = 0
    /// Delayed timers on link drop: brief grace period before showing "Reconnecting", longer delay before raising a persistent notice.
    private var linkDownWork: DispatchWorkItem?
    private var linkNotifyWork: DispatchWorkItem?
    /// True if the currently displayed `backendError` came from a prolonged link drop (cleared automatically on link recovery).
    private var linkNoticeShown = false
    /// Defers a reconnect triggered by settings changes (e.g., language or server) until the running task finishes.
    private var reconnectPending = false

    init(registerStopShortcut: ((ShortcutSpec?) -> HotKeyError?)? = nil, agentHome: String? = nil) {
        self.testAgentHome = agentHome
        self.registerStopShortcut = registerStopShortcut
        loadSettings()
    }

    // MARK: - Settings Files

    private var guiSettingsPath: String { "\(agentHome)/gui.json" }
    private var agentSettingsPath: String { "\(agentHome)/settings.json" }

    private func readJSON(_ path: String) -> [String: Any] {
        guard let d = FileManager.default.contents(atPath: path), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    /// Writes the file atomically (temp file + rename) so concurrent readers never observe a half-written JSON file.
    private func writeJSON(_ path: String, _ obj: [String: Any]) {
        try? FileManager.default.createDirectory(atPath: agentHome, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .withoutEscapingSlashes]) {
            try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    func loadSettings() {
        var g = readJSON(guiSettingsPath)
        if !g.isEmpty {
            let migrated = ShortcutMigration.migrate(g)
            if migrated.changed {
                writeJSON(guiSettingsPath, migrated.gui)
                g = migrated.gui
            }
        }
        // Legacy "system" or unrecognized language values fall back to the system language default.
        language = (g["language"] as? String).flatMap(UILanguage.init(rawValue:)) ?? language
        applyLanguage()
        edgeGlow = EdgeGlowSettings(json: g["glow"] as? [String: Any]).enabled
        if let stop = g["stopShortcut"] as? [String: Any] {
            stopShortcut = ShortcutSpec(json: stop) ?? .stopFallback
        } else if g.keys.contains("stopShortcut") {
            stopShortcut = nil
        }
        allowAllNoticeSeen = g["allowAllNoticeSeen"] as? Bool ?? false
        loadServerSettings()
    }

    /// Merges only the specified keys into `gui.json`, preserving all other stored UI settings.
    private func updateGuiSettings(_ changes: [String: Any]) {
        writeJSON(guiSettingsPath, readJSON(guiSettingsPath).merging(changes) { _, new in new })
    }

    /// Persists the mascot's window origin under `mascot` in `gui.json` so it restores on next launch.
    private func updateMascot(_ changes: [String: Any]) {
        var mascot = readJSON(guiSettingsPath)["mascot"] as? [String: Any] ?? [:]
        mascot.merge(changes) { _, new in new }
        updateGuiSettings(["mascot": mascot])
    }

    /// Persists edge-glow preferences under `glow` in `gui.json`.
    private func updateGlow(_ changes: [String: Any]) {
        var glow = readJSON(guiSettingsPath)["glow"] as? [String: Any] ?? [:]
        glow.merge(changes) { _, new in new }
        updateGuiSettings(["glow": glow])
    }

    func loadMascotOrigin() -> NSPoint? {
        let m = readJSON(guiSettingsPath)["mascot"] as? [String: Any] ?? [:]
        guard let x = (m["x"] as? NSNumber)?.doubleValue, let y = (m["y"] as? NSNumber)?.doubleValue, x.isFinite, y.isFinite else { return nil }
        return NSPoint(x: x, y: y)
    }

    func saveMascotOrigin(_ origin: NSPoint) { updateMascot(["x": origin.x, "y": origin.y]) }

    /// Applies the selected UI language and syncs `language` (`zh` / `en`) to `settings.json` for server replies.
    /// Existing bubbles are left untouched; the idle status title updates to the new language immediately.
    func applyLanguage() {
        let lang = language
        let changed = lang != UILanguage.current
        UILanguage.current = lang
        if readJSON(agentSettingsPath)["language"] as? String != lang.rawValue { updateAgentSettings(["language": lang.rawValue]) }
        guard changed else { return }
        if !busy, backendReady, backendError == nil { statusTitle = L("app.status.ready") }
        objectWillChange.send()
    }

    /// Registers the configured stop shortcut with the system (no-op when `stopHotKey` is absent, e.g., in self-checks) and records any registration error.
    private func applyStopShortcut() {
        let error: HotKeyError?
        if let registerStopShortcut { error = registerStopShortcut(stopShortcut) }
        else { error = stopHotKey?.setShortcut(stopShortcut) }
        stopHotkeyError = error
    }

    /// Marks the first-run "Allow all actions" notice as acknowledged so it does not appear again.
    func dismissAllowAllNotice() {
        guard !allowAllNoticeSeen else { return }
        allowAllNoticeSeen = true
        updateGuiSettings(["allowAllNoticeSeen": true])
    }

    /// Loads saved settings-window frame for restoration across opens.
    func loadSettingsWindow() -> SettingsWindowState? { SettingsWindowState(json: readJSON(guiSettingsPath)["settingsWindow"] as? [String: Any] ?? [:]) }

    func saveSettingsWindow(_ state: SettingsWindowState) { updateGuiSettings(["settingsWindow": state.json]) }

    /// Voice input controller (Voice*.swift); settings live under `voice` in `gui.json`, and the controller is attached by `main.swift` at startup.
    var voice: VoiceController?
    /// True during voice workflow when the user triggered voice input mid-task and we paused the server without sending `resume` yet (VoiceWorkflow.swift).
    var voicePaused = false
    /// Sink for cloud control messages (`answer`, `abort`, `pause`, `resume`); defaults to the backend connection, overridden in self-checks.
    var controlSink: (([String: Any]) -> Void)?
    /// Newly transcribed voice turn awaiting dispatch to the agent (VoiceContext.swift).
    var pendingVoiceTurn: VoiceTurn?
    func loadVoiceSettings() -> VoiceSettings { VoiceSettings(json: readJSON(guiSettingsPath)["voice"] as? [String: Any]) }
    func saveVoiceSettings(_ settings: VoiceSettings) { updateGuiSettings(["voice": settings.json, "shortcutsVersion": ShortcutMigration.currentVersion]) }

    /// Appends recognized speech into the input field as a fallback when no voice workflow controller is attached (normal flow goes through `handleVoiceText` in VoiceWorkflow.swift).
    func insertVoiceText(_ text: String) {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return }
        input = VoiceText.joined(input, spoken)
    }

    /// Merges only the specified keys into `settings.json`, preserving all other entries.
    private func updateAgentSettings(_ changes: [String: Any]) {
        writeJSON(agentSettingsPath, readJSON(agentSettingsPath).merging(changes) { _, new in new })
    }

    // MARK: - Remote Settings (Allow All Actions, Default Browser)

    /// User preferences stored on the server (read/written via an allowlisted subset of keys; other server settings are hidden from the panel).
    struct RemoteSettings: Equatable {
        var allowAll = true
        var browser = ""

        init() {}

        /// Parses the `settings` object from a server response (ignoring any keys the panel does not manage).
        init(json s: [String: Any]) {
            allowAll = s["allowAll"] as? Bool ?? true
            browser = s["browser"] as? String ?? ""
        }
    }

    /// Maps a remote-settings error code to a user-facing string (the cloud returns fixed codes; details stay in server logs).
    static func gatewayError(_ code: String?) -> String {
        let code = code ?? ""
        switch code {
        case "bad_value", "bad_request", "unknown_setting":
            return L("app.settings.error.bad_value")
        case "failed": return L("app.settings.error.save_failed")
        // Server does not recognize this command (older than this client).
        case "not_allowed": return L("app.settings.error.unsupported_server")
        case "": return unknownReason
        default:
            // Even older servers returned an English error string.
            if code.contains("not allowed") { return L("app.settings.error.unsupported_server") }
            // Local transport failure (backend not running or disconnected) reported by BackendClient.
            return code
        }
    }

    /// Marks server-backed settings read-only while disconnected, keeping the last fetched values visible.
    private func serverSettingsUnavailable() {
        remoteSettingsLoaded = false
    }

    /// Fetches remote settings upon connecting or opening the Settings window.
    func fetchRemoteSettings() {
        guard backendReady else { return }
        backend.send(["type": "get_settings"]) { [weak self] r in self?.takeRemoteSettings(r) }
    }

    /// Applies fetched/saved remote settings to the UI, reverting to the last server value on failure. Returns whether the request succeeded.
    @discardableResult
    func takeRemoteSettings(_ r: [String: Any]) -> Bool {
        let ok = (r["success"] as? Bool) == true
        if ok, let s = (r["data"] as? [String: Any])?["settings"] as? [String: Any] {
            remoteSettings = RemoteSettings(json: s)
            remoteSettingsLoaded = true
            remoteSettingsProblem = nil
        } else if !remoteSettingsLoaded {
            remoteSettingsProblem = Self.gatewayError(r["error"] as? String)
        }
        guard pendingSettingWrites == 0 else { return ok }
        wantedSettings = remoteSettings
        if allowAll != remoteSettings.allowAll { allowAll = remoteSettings.allowAll }
        if browser != remoteSettings.browser { browser = remoteSettings.browser }
        return ok
    }

    /// Sends setting updates to the server and reports any failure reason (or nil on success) to `done`.
    private func saveRemoteSettings(_ changes: [String: Any], done: ((String?) -> Void)? = nil) {
        pendingSettingWrites += 1
        backend.send(["type": "set_settings", "settings": changes]) { [weak self] r in
            guard let self else { return }
            self.pendingSettingWrites -= 1
            let why = self.takeRemoteSettings(r) ? nil : Self.gatewayError(r["error"] as? String)
            self.settingsNote = why.map { L("app.settings.not_changed_prefix") + $0 } ?? ""
            done?(why)
        }
    }

    func setAllowAll(_ on: Bool) {
        guard on != allowAll else { return }
        guard remoteSettingsLoaded else {
            entries.append(TranscriptEntry(kind: .info, text: L("app.allow_all.not_changed_prefix")
                + (remoteSettingsProblem ?? L("app.error.not_connected"))))
            return
        }
        allowAll = on
        wantedSettings.allowAll = on
        dismissAllowAllNotice()
        saveRemoteSettings(["allowAll": on]) { [weak self] why in
            guard let self else { return }
            if let why {
                self.entries.append(TranscriptEntry(kind: .error, text: L("app.allow_all.not_changed_still", self.allowAll ? L("common.state.on") : L("common.state.off"), why)))
                return
            }
            self.entries.append(TranscriptEntry(kind: .info, text: on
                ? L("app.allow_all.enabled_notice")
                : L("app.allow_all.disabled_notice")))
        }
    }

    /// Saves the selected web browser from Settings.
    func saveBrowser() {
        guard remoteSettingsLoaded, browser != wantedSettings.browser else { return }
        wantedSettings.browser = browser
        saveRemoteSettings(["browser": browser])
    }

    /// Returns installed apps on this Mac capable of opening HTTP(S) URLs (by bundle filename, matching `open -a`) along with the system default.
    nonisolated static func installedBrowsers() -> (all: [String], systemDefault: String?) {
        guard let probe = URL(string: "https://example.com/") else { return ([], nil) }
        let name = { (u: URL) in u.deletingPathExtension().lastPathComponent }
        var seen = Set<String>()
        let all = NSWorkspace.shared.urlsForApplications(toOpen: probe).map(name).filter { seen.insert($0).inserted }
        return (all.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, NSWorkspace.shared.urlForApplication(toOpen: probe).map(name))
    }

    // MARK: - Backend Connection

    /// Starts connecting to the server. When `automatic` is true (auto-reconnect after disconnect), keep any existing unreachable notice until connected.
    func startBackend(socketPath: String, automatic: Bool = false) {
        guard !intentionalQuit else { return }   // Already quitting (e.g., user quit before shell env finished loading): do not start.
        pendingStart?.cancel()
        pendingStart = nil
        connectGeneration += 1
        let generation = connectGeneration
        connectedAt = nil
        clearLinkState()
        dropOpenQuestion()
        if !automatic {
            backendError = nil
            reconnectFailures = 0
        }
        backendReady = false
        serverSettingsUnavailable()
        remoteSettingsProblem = nil
        statusTitle = L("common.status.connecting_server")
        // Resolve server target: edition's official cloud; custom/dev builds also honor server.json and (in dev) PAULIBOT_SERVER_*.
        var env = baseEnvironment ?? ProcessInfo.processInfo.environment
        guard let server = ServerConfig.load(agentHome: agentHome, env: env) else {
            // Official cloud needs no config; reaching here means custom server host/port is invalid.
            backendError = L("app.server.invalid_address")
            backendFix = .serverSettings
            statusTitle = Self.backendNotStarted
            settingsScrollTarget = "server"
            showSettings = true
            return
        }
        if server.auth == .account && !server.allowsAccountLogin(allowInsecureHTTP: allowInsecureDevHTTP) {
            backendError = L("app.server.tls_required_banner")
            backendFix = .serverSettings
            statusTitle = Self.backendNotStarted
            settingsScrollTarget = "server"
            showSettings = true
            return
        }
        if customConfirm.needsConfirmation(isProduction: server.isProduction(), fingerprint: server.confirmationFingerprint) {
            pendingCustomServer = server
            activeCustomServerHost = server.host
            pendingStart?.cancel()
            pendingStart = nil
            reconnectFailures = 0
            backendError = nil
            statusTitle = L("app.server.confirm_before_connecting")
            return
        }
        pendingCustomServer = nil
        activeCustomServerHost = server.isProduction() ? nil : server.host
        // Account auth requires a saved session; static-token auth (local test deployments) requires a token file.
        let ready = server.auth == .token ? server.tokenExists : SavedAccount.load(agentHome: agentHome, origin: server.origin) != nil
        guard ready else {
            backendError = server.auth == .token
                ? L("app.server.no_token")
                : Self.notSignedIn
            backendFix = server.auth == .token ? .serverSettings : .signIn
            statusTitle = Self.backendNotStarted
            settingsScrollTarget = server.auth == .token ? "server" : "account"
            showSettings = true
            return
        }
        // Only devLocalControl allows PAULIBOT_WORK_DIR override; packaged builds always use ~/Documents/PauliBot.
        let work = BuildMode.current.resolveWorkDir(userHome: home, env: ProcessInfo.processInfo.environment)
        try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: "\(agentHome)/logs", withIntermediateDirectories: true)
        env["PAULIBOT_GATEWAY_URL"] = server.url
        connectedServerURL = nil
        // DeviceClient selects its auth mode based on which of these two variables is set; supply exactly one.
        env["PAULIBOT_GATEWAY_TOKEN_FILE"] = server.auth == .token ? server.tokenFile : nil
        env["PAULIBOT_ACCOUNT_HOME"] = server.auth == .token ? nil : agentHome
        env["PAULIBOT_DEVICE_LOG"] = "\(agentHome)/logs/device-client.log"
        env["PAULIBOT_GUI"] = "1"
        env["PAULIBOT_PANEL_SOCKET"] = socketPath
        // Strip dev-only environment variables in packaged builds so they cannot leak in via the login shell.
        if !BuildMode.current.allowsEnvOverrides {
            env["PAULIBOT_TEST_ENV"] = nil
            env["PAULIBOT_DEVICE_PING_MS"] = nil
            env["PAULIBOT_ALLOW_INSECURE_DEV_HTTP"] = nil
        } else if allowInsecureDevHTTP {
            env["PAULIBOT_ALLOW_INSECURE_DEV_HTTP"] = "1"
        }
        // Pass the UI language to the server so prompts and replies match the user's chosen language.
        env["PAULIBOT_UI_LANG"] = UILanguage.current.rawValue
        // Ensure Homebrew binaries are discoverable in PATH when DeviceClient runs commands on behalf of the server.
        let path = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(path)"
        self.backend.onRecord = { [weak self] r in self?.handleRecord(r) }
        self.backend.onExit = { [weak self] code in self?.backendExited(code) }
        self.backend.onLink = { [weak self] up in self?.linkChanged(up) }
        do {
            // Only the device client runs on this Mac (in-process via DeviceClient.swift); the agent runs in the cloud.
            // `env` configures DeviceClient and is passed to child commands it runs; `work` is their default working directory.
            try self.backend.start(environment: env, cwd: work, stderrLog: "\(agentHome)/logs/device-stderr.log")
            connectedServerURL = server.url
        } catch {
            // Can only fail here when the static token file is unreadable (account sign-in was already checked above).
            backendError = L("app.server.token_unreadable", agentHome)
            backendFix = .serverSettings
            statusTitle = Self.backendNotStarted
            return
        }
        self.backend.send(["type": "get_state"]) { [weak self] r in
            // Ignore late responses from an earlier connection attempt.
            guard let self, generation == self.connectGeneration else { return }
            self.backendReady = (r["success"] as? Bool) == true
            if self.backendReady {
                // Connected: clear transient settings/connection notices.
                self.serverNote = ""
                self.backendError = nil
                self.connectedAt = Date()
                // Fetch server-backed preferences ("Allow all actions" and browser).
                self.fetchRemoteSettings()
                if self.mode == "idle" || self.statusTitle.hasPrefix("正在") || self.statusTitle.hasPrefix("Connecting") || self.statusTitle.hasPrefix("Reconnecting") {
                    self.statusTitle = L("app.status.ready")
                }
            } else if self.backend.isRunning {
                // Connected but initial handshake failed: stop and schedule automatic retry (if it already exited, `backendExited` handles it).
                self.backend.stop(grace: 0.5)
                self.dropOpenQuestion()
                self.reconnectLater(code: nil)
            }
        }
    }

    /// Schedules an automatic reconnect with exponential backoff (ConnectionRecovery) after an unexpected disconnect or handshake failure.
    /// Early attempts update only the status line; repeated failures surface a notice with a Reconnect button. `code` is shown only in custom/dev builds.
    private func reconnectLater(code: Int32?) {
        guard !intentionalQuit, pendingCustomServer == nil, let path = server?.path else { return }
        reconnectFailures = ConnectionRecovery.nextAttempt(previous: reconnectFailures, connectedFor: connectedAt.map { Date().timeIntervalSince($0) })
        connectedAt = nil
        let wait = ConnectionRecovery.delay(attempt: reconnectFailures)
        reconnectFailures += 1
        backendReady = false
        statusTitle = Self.reconnectingText
        if ConnectionRecovery.shouldNotify(failures: reconnectFailures) {
            backendError = Self.stillUnreachable + developerDetail(code)
            backendFix = .reconnect
        }
        pendingStart?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startBackend(socketPath: path, automatic: true) }
        pendingStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    static var stillUnreachable: String {
        L("app.connection.retrying_notice")
    }

    /// Handles link-state transitions reported by DeviceClient while it automatically reconnects to resume the session:
    /// shows "Reconnecting" and disables submissions after a brief grace period, raises a persistent notice on prolonged outages, and clears both once up.
    private func linkChanged(_ up: Bool) {
        linkDownWork?.cancel()
        linkNotifyWork?.cancel()
        linkDownWork = nil
        linkNotifyWork = nil
        if up {
            let wasDown = linkDown
            linkDown = false
            if linkNoticeShown {
                linkNoticeShown = false
                backendError = nil
            }
            if wasDown, !busy, backendReady, backendError == nil { statusTitle = L("app.status.ready") }
            return
        }
        guard backendReady else { return }
        let shown = DispatchWorkItem { [weak self] in
            guard let self, self.backendReady else { return }
            self.linkDown = true
            // While busy, the task owns `statusTitle`; CompanionController's snapshot surfaces the warning in the status bubble instead.
            if !self.busy { self.statusTitle = Self.reconnectingText }
        }
        linkDownWork = shown
        DispatchQueue.main.asyncAfter(deadline: .now() + ConnectionRecovery.linkGraceSeconds, execute: shown)
        let notify = DispatchWorkItem { [weak self] in
            guard let self, self.linkDown, self.backendError == nil else { return }
            self.backendError = Self.stillUnreachable
            self.backendFix = .reconnect
            self.linkNoticeShown = true
        }
        linkNotifyWork = notify
        DispatchQueue.main.asyncAfter(deadline: .now() + ConnectionRecovery.linkNotifySeconds, execute: notify)
    }

    /// Resets transient link-drop timers/flags when a connection ends, restarts, or signs out; leaves any displayed error banner to the next flow.
    private func clearLinkState() {
        linkDownWork?.cancel()
        linkNotifyWork?.cancel()
        linkDownWork = nil
        linkNotifyWork = nil
        linkDown = false
        // Discard any unsent voice turn tied to the previous connection.
        pendingVoiceTurn = nil
        linkNoticeShown = false
    }

    /// Diagnostic suffix with exit code and log path, appended only in builds that allow custom servers.
    private func developerDetail(_ code: Int32?) -> String {
        guard BuildMode.current.allowsCustomServer else { return "" }
        let codeText = code.map { L("app.dev_detail.exit_code", $0) } ?? ""
        return L("app.dev_detail.log_path", codeText, agentHome)
    }

    static var reconnectingText: String { L("app.connection.reconnecting_notice") }

    // MARK: - Server Configuration

    /// Loads persisted server and account state into the settings form fields.
    func loadServerSettings() {
        let c = ServerConfig.load(agentHome: agentHome, env: [:])
        // If saved custom server config is malformed, display official cloud so the user can reconfigure.
        serverProduction = c?.isProduction() ?? true
        serverSavedProduction = serverProduction
        serverHost = serverProduction ? "" : c?.host ?? ""
        serverPort = serverProduction ? "" : c.map { String($0.port) } ?? ""
        serverTLS = serverProduction ? true : (c?.tls ?? true)
        serverTokenSet = (c ?? ServerConfig.production(agentHome: agentHome)).tokenExists
        serverUsesToken = !serverProduction && c?.auth == .token
        activeCustomServerHost = serverProduction ? nil : c?.host
        let account = c.flatMap { SavedAccount.load(agentHome: agentHome, origin: $0.origin) }
        accountSignedIn = account != nil
        accountEmail = account?.email ?? ""
        // Server or account may have changed: invalidate any cached speech-recognition token.
        asrTokens.clear()
    }

    /// Handles the Official Cloud vs. Custom Server picker: Official Cloud saves and reconnects immediately,
    /// whereas Custom Server reveals the host/port inputs until the user clicks Save.
    func chooseServer(production: Bool) {
        guard BuildMode.current.allowsCustomServer, production != serverProduction else { return }
        serverProduction = production
        serverNote = ""
        guard production else { return }
        // Already saved as official cloud (user only peeked at Custom Server): reload without reconnecting.
        if ServerConfig.load(agentHome: agentHome, env: [:])?.isProduction() == true { loadServerSettings() } else { saveServer() }
    }

    /// Validates form inputs and builds a candidate ServerConfig without saving or altering confirmation state.
    private func buildServerConfig(forAccountSignIn: Bool = false) -> ServerConfig? {
        var config = ServerConfig.production(agentHome: agentHome)
        if !BuildMode.current.allowsCustomServer { serverProduction = true }
        if serverProduction {
            if !forAccountSignIn { serverUsesToken = false }
            return config
        }
        let host = serverHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ServerConfig.validHost(host) else {
            serverNote = L("app.server.invalid_host")
            return nil
        }
        let typed = serverPort.trimmingCharacters(in: .whitespaces)
        let port = typed.isEmpty ? (serverTLS ? 443 : 80) : (Int(typed) ?? 0)
        guard (1...65535).contains(port) else {
            serverNote = L("app.server.invalid_port")
            return nil
        }
        if let saved = ServerConfig.load(agentHome: agentHome, env: [:]), !saved.isProduction() { config = saved }
        config.host = host
        config.port = port
        config.tls = serverTLS
        let usesToken = forAccountSignIn ? false : serverUsesToken
        config.auth = usesToken ? .token : .account
        if config.auth == .account && !config.allowsAccountLogin(allowInsecureHTTP: allowInsecureDevHTTP) {
            serverNote = L("app.server.tls_required")
            return nil
        }
        return config
    }

    /// Persists the selected server config to `server.json` without marking a custom server confirmed (prevents `signIn` from bypassing the confirmation gate).
    private func storeServer() -> ServerConfig? {
        guard let config = buildServerConfig() else { return nil }
        let token = serverUsesToken ? serverTokenInput.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard config.save(agentHome: agentHome, token: token.isEmpty ? nil : token) else {
            serverNote = L("app.server.write_failed", agentHome)
            return nil
        }
        serverTokenInput = ""
        loadServerSettings()
        return config
    }

    /// Reconnects to `config` immediately when idle, or defers until the active task finishes.
    private func reconnect(to config: ServerConfig) {
        if busy {
            serverNote = L("app.server.saved_reconnect_after_task")
            reconnectPending = true
        } else {
            // Only show the server URL in builds that allow custom servers; official builds omit endpoint URLs from UI.
            serverNote = BuildMode.current.allowsCustomServer ? L("app.server.saved_connecting", config.url) : L("common.status.connecting")
            if backend.isRunning { restartBackend() } else if let path = server?.path { startBackend(socketPath: path) }
        }
    }

    /// Reconnects when idle after a setting that requires reconnecting (such as UI language) changes; no-op when disconnected.
    private func reconnectWhenIdle() {
        guard backend.isRunning else { return }
        if busy { reconnectPending = true } else { restartBackend() }
    }

    /// Executes a deferred reconnect once the current task finishes.
    private func reconnectIfPending() {
        guard reconnectPending, !busy else { return }
        reconnectPending = false
        if backend.isRunning { restartBackend() }
    }

    /// True only in `devLocalControl` when `PAULIBOT_ALLOW_INSECURE_DEV_HTTP=1` is explicitly set; always false in packaged builds.
    var allowInsecureDevHTTP: Bool {
        BuildMode.current.allowsInsecureDevHTTP(env: ProcessInfo.processInfo.environment)
            || BuildMode.current.allowsInsecureDevHTTP(env: baseEnvironment ?? [:])
    }

    /// Runs an account operation (login or logout) in-process via AccountService (Account.swift).
    private func accountCommand(_ command: String, origin: String, input: [String: String]? = nil, completion: @escaping @MainActor ([String: Any]) -> Void) {
        AccountService.run(command, agentHome: agentHome, origin: origin, input: input, allowInsecureHTTP: allowInsecureDevHTTP, completion: completion)
    }

    // MARK: - Cloud Speech Recognition (/v1/asr, see CloudRecognizer.swift)

    private let asrTokens = AsrTokens()

    /// Resolves the speech-recognition endpoint and token provider (reusing the same server and account as the backend), or returns why it is unavailable.
    func asrAccess() -> Result<AsrAccess, VoiceRecognizeError> {
        guard let config = ServerConfig.load(agentHome: agentHome, env: baseEnvironment ?? ProcessInfo.processInfo.environment) else { return .failure(.needsSetup(AsrText.noServer)) }
        guard config.auth == .account else { return .failure(.needsSetup(AsrText.tokenServer)) }
        guard SavedAccount.load(agentHome: agentHome, origin: config.origin) != nil else { return .failure(.needsSetup(AsrText.notSignedIn)) }
        guard let url = URL(string: config.asrURL) else { return .failure(.needsSetup(AsrText.noServer)) }
        let origin = config.origin, home = agentHome, tokens = asrTokens, insecure = allowInsecureDevHTTP
        return .success(AsrAccess(url: url, token: { fresh, done in
            // JWT stays in memory only (AsrTokens) and is refreshed only when nearing expiry.
            DispatchQueue.main.async { tokens.get(home: home, origin: origin, fresh: fresh, allowInsecureHTTP: insecure, done) }
        }))
    }

    /// Signs in from Settings: requires explicit confirmation for unofficial custom servers before sending credentials, preventing tampered `server.json` phishing.
    func signIn() {
        let email = loginEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = loginPassword
        guard !loginBusy else { return }
        guard !email.isEmpty, !password.isEmpty else { serverNote = AccountService.loginProblem("bad_input"); return }
        if let pending = pendingCustomServer {
            serverNote = L("app.account.confirm_pending_custom_server", pending.host)
            return
        }
        guard let candidate = buildServerConfig(forAccountSignIn: true) else { return }
        if !candidate.isProduction() && customConfirm.needsConfirmation(isProduction: false, fingerprint: candidate.confirmationFingerprint) {
            pendingCustomServer = candidate
            activeCustomServerHost = candidate.host
            serverNote = L("app.account.unconfirmed_custom_server", candidate.host)
            return
        }
        serverUsesToken = false
        guard let config = storeServer() else { return }
        loginBusy = true
        serverNote = L("common.status.signing_in")
        accountCommand("login", origin: config.origin, input: ["email": email, "password": password]) { [weak self] result in
            guard let self else { return }
            self.loginBusy = false
            guard result["ok"] as? Bool == true else {
                self.serverNote = AccountService.loginProblem(result["error"] as? String)
                return
            }
            self.loginPassword = ""
            self.loadServerSettings()
            self.reconnect(to: config)
        }
    }

    /// Signs out from Settings: stops the backend so it will not reconnect, revokes the server session, and deletes the local session file.
    func signOut() {
        confirmingSignOut = false
        guard !busy else { serverNote = L("app.account.sign_out_busy"); return }
        guard let config = ServerConfig.load(agentHome: agentHome, env: [:]) else { return }
        // Cancel any pending reconnect; stopping intentionally suppresses `onExit` error reporting (BackendClient.stop).
        pendingStart?.cancel()
        pendingStart = nil
        clearLinkState()
        dropOpenQuestion()
        backend.stop(grace: 0.5)
        backendReady = false
        serverSettingsUnavailable()
        connectedServerURL = nil
        statusTitle = Self.backendNotStarted
        loginBusy = true
        accountCommand("logout", origin: config.origin) { [weak self] _ in
            guard let self else { return }
            self.loginBusy = false
            // Always clear the local session file regardless of remote revocation result.
            try? FileManager.default.removeItem(atPath: SavedAccount.file(agentHome: self.agentHome))
            self.loadServerSettings()
            self.serverNote = L("app.account.signed_out")
            self.backendError = Self.notSignedIn
            self.backendFix = .signIn
        }
    }

    /// Two-click Sign Out guard: first click asks for confirmation and resets automatically after 5 seconds.
    func requestSignOut() {
        if confirmingSignOut { signOut(); return }
        confirmingSignOut = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.confirmingSignOut = false }
    }

    /// Saves server settings (and token if entered), confirms the custom server fingerprint, and reconnects (also used when switching back to Official Cloud).
    func saveServer() {
        guard let config = storeServer() else { return }
        if config.isProduction() {
            customConfirm.reset()
        } else {
            customConfirm.confirm(fingerprint: config.confirmationFingerprint)
        }
        pendingCustomServer = nil
        activeCustomServerHost = config.isProduction() ? nil : config.host
        if serverUsesToken {
            guard serverTokenSet else { serverNote = L("app.server.saved_need_token"); return }
        } else {
            // Switching server addresses invalidates the prior server's sign-in status.
            guard accountSignedIn else { serverNote = L("app.server.saved_need_sign_in"); return }
        }
        reconnect(to: config)
    }

    /// "Save & Go to Account" in Settings -> Server: persists and confirms the custom server before switching to the Account tab.
    @discardableResult
    func confirmCustomServerAndOpenAccount() -> Bool {
        serverUsesToken = false
        guard let config = storeServer() else { return false }
        if config.isProduction() {
            customConfirm.reset()
        } else {
            customConfirm.confirm(fingerprint: config.confirmationFingerprint)
        }
        pendingCustomServer = nil
        activeCustomServerHost = config.isProduction() ? nil : config.host
        serverNote = ""
        return true
    }

    /// Confirms the pending unofficial custom server and starts connecting.
    func confirmPendingCustomServer() {
        guard let pending = pendingCustomServer else { return }
        customConfirm.confirm(fingerprint: pending.confirmationFingerprint)
        pendingCustomServer = nil
        activeCustomServerHost = pending.isProduction() ? nil : pending.host
        if let path = server?.path { startBackend(socketPath: path) }
    }


    static var backendNotStarted: String { L("app.error.not_connected_title") }
    static var notSignedIn: String { L("app.account.not_signed_in") }

    static var unknownReason: String { L("common.unknown_reason") }

    /// Notice shown when this client version is rejected by the server as outdated (the user must update before reconnecting).
    static var outdatedText: String {
        L("app.connection.client_outdated")
    }

    /// Maps a failed command error code (start task, steer, new session) to a user-facing string; passes through local transport errors verbatim.
    static func commandError(_ error: String?) -> String {
        switch error ?? "" {
        case "": return unknownReason
        case "failed", "bad_request": return L("app.error.cloud_rejected")
        // Server does not recognize this command (older than this client): reuse the localized compatibility message.
        case "not_allowed": return gatewayError(error)
        default: return error ?? unknownReason
        }
    }

    /// Discards any open dialog once its server session ends (answering on a fresh session would have no listener).
    /// Brief link drops that resume the same session keep the dialog open.
    private func dropOpenQuestion() { dialog = nil }

    func backendExited(_ code: Int32) {
        // Reached only when the connection ended on its own (server closed, session expired, unreachable); intentional stops never fire `onExit`.
        if intentionalQuit { return }
        backendReady = false
        clearLinkState()
        dropOpenQuestion()
        serverSettingsUnavailable()
        netNote = nil
        errorGate.clear()
        reconnectEntry = nil
        if busy {
            entries.append(TranscriptEntry(kind: .interrupted, text: L("app.task.interrupted_disconnected"),
                                           detail: [statusTitle, statusDetail].filter { !$0.isEmpty }.joined(separator: " · ")))
        }
        busy = false
        let reason = BackendExit(code: code)
        mode = "failed"
        // Auto-retry transient failures silently; only stop and prompt the user when manual intervention is required.
        guard !ConnectionRecovery.retries(reason) else { return reconnectLater(code: code) }
        pendingStart?.cancel()
        pendingStart = nil
        connectedAt = nil
        switch reason {
        case .signedOut:
            backendError = L("app.account.session_expired")
            backendFix = .signIn
            // Remove the stale local session so Settings returns directly to the sign-in form.
            try? FileManager.default.removeItem(atPath: SavedAccount.file(agentHome: agentHome))
            loadServerSettings()
            serverNote = ""
            settingsScrollTarget = "account"
            showSettings = true
        case .notProvisioned:
            backendError = L("app.account.not_provisioned")
            backendFix = .reconnect
        case .loginRefused:
            backendError = L("app.account.sign_in_rejected") + developerDetail(code)
            backendFix = .reconnect
        case .outdated:
            backendError = Self.outdatedText
            backendFix = .reconnect
        case .other:
            break
        }
        statusTitle = Self.backendNotStarted
    }

    func restartBackend() {
        guard let path = server?.path else { return }
        reconnectPending = false
        backendReady = false
        serverSettingsUnavailable()
        dropOpenQuestion()
        statusTitle = L("app.status.reconnecting")
        backend.stop(grace: 0.5)
        // Allow a short window for the previous connection to send its goodbye frame; cancelled if superseded.
        pendingStart?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startBackend(socketPath: path) }
        pendingStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    // MARK: - Actions

    /// Handles Return in the input bubble: starts a new task when idle, or sends a steer message while busy.
    func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Refuse submission while offline so the user's text stays in the input field until reconnected.
        guard !text.isEmpty, serverReachable else { return }
        input = ""
        releaseKeyboard?()
        if busy {
            sendSteer(text, label: "（补充）")
            return
        }
        startTask(text)
    }

    /// Handles the global Stop Task shortcut:
    ///   - While a task is running (or a dialog is open): stops immediately; if voice steer is active, clears `voicePaused` before cancelling voice so `resume` is not sent beforehand.
    ///   - While idle during voice recording/recognition: cancels voice cleanly without adding a "Stopped" entry.
    func triggerStopShortcut() {
        let voiceBusy = voice?.session.isBusy == true
        if busy || dialog != nil {
            voicePaused = false
            stop()
            if voiceBusy { voice?.cancel() }
        } else if voiceBusy {
            voice?.cancel()
        }
    }

    /// User-initiated stop: sends a single `abort` control message (the cloud handles downstream cancellation and dialog dismissal).
    /// `spoken` attaches voice metadata when triggered by a spoken stop command.
    func stop(spoken: Bool = false) {
        let wasBusy = busy
        voicePaused = false
        // Capture current activity before overwriting `statusTitle` with "Stopped".
        let doing = [statusTitle, statusDetail.isEmpty ? goal : statusDetail].filter { !$0.isEmpty }.joined(separator: " · ")
        dialog = nil
        netNote = nil
        sendControl(withVoice(["type": "abort"], spoken: spoken))
        showStopped(wasBusy: wasBusy, doing: doing)
    }

    /// Updates UI state to Stopped (invoked on user stop or declining a blocking agent confirmation).
    private func showStopped(wasBusy: Bool, doing: String) {
        if wasBusy {
            entries.append(TranscriptEntry(kind: .interrupted, text: Self.stoppedText, detail: doing.isEmpty ? "" : L("app.status.stopped_at", doing), byUser: true))
        } else {
            entries.append(TranscriptEntry(kind: .info, text: Self.stoppedText))
        }
        statusTitle = Self.stoppedText
        statusDetail = ""
        mode = "failed"
        busy = false
    }

    static var stoppedText: String { L("app.status.stopped") }

    /// Answers an open agent prompt (echoing its request ID) without sending a separate `abort`.
    /// `spoken` attaches voice metadata when answered by voice.
    func answer(_ option: String, spoken: Bool = false) {
        guard let d = dialog else { return }
        dialog = nil
        guard d.method == "confirm" else { return respond(d.requestId, ["value": option], spoken: spoken) }
        let yes = option == d.options.first
        let wasBusy = busy
        let doing = [statusTitle, statusDetail.isEmpty ? goal : statusDetail].filter { !$0.isEmpty }.joined(separator: " · ")
        respond(d.requestId, ["confirmed": yes], spoken: spoken)
        guard d.waitsOnUser else { return }
        // For blocking agent prompts: record an affirmative choice, or show Stopped immediately on decline without waiting for the cloud.
        if yes {
            entries.append(TranscriptEntry(kind: .info, text: option))
        } else {
            voicePaused = false
            netNote = nil
            showStopped(wasBusy: wasBusy, doing: doing)
        }
    }

    private func respond(_ id: String, _ payload: [String: Any], spoken: Bool = false) {
        var msg = payload
        msg["type"] = "answer"
        msg["id"] = id
        sendControl(withVoice(msg, spoken: spoken))
    }

    func newConversation() {
        guard !busy, serverReachable else { return }
        // Clear any pending voice turn from the previous conversation.
        pendingVoiceTurn = nil
        backend.send(["type": "new_session"]) { [weak self] r in
            guard (r["success"] as? Bool) != false else {
                self?.entries.append(TranscriptEntry(kind: .error, text: L("app.new_session.failed_prefix") + Self.commandError(r["error"] as? String)))
                return
            }
            self?.entries.removeAll()
            self?.netNote = nil
            self?.errorGate.clear()
            self?.reconnectEntry = nil
            self?.statusTitle = L("app.status.new_conversation")
            self?.goal = ""
            self?.statusDetail = ""
            self?.mode = "idle"
        }
    }

    /// Graceful shutdown hook before app termination: aborts any active task and asks the backend to disconnect. Idempotent across multiple quit triggers.
    func prepareToQuit() {
        guard !intentionalQuit else { return }
        intentionalQuit = true
        if Launch.inBundle { permissionMonitor.stop() }
        pendingStart?.cancel()
        pendingStart = nil
        if busy { sendControl(["type": "abort"]) }
        // Must flush before `AppLifecycle.applicationShouldTerminate`'s 0.8 s wait expires.
        backend.stop(grace: 0.5)
    }

    /// Routes all quit actions through the unified application termination path (AppLifecycle.applicationShouldTerminate calls `prepareToQuit`).
    func quit() { quitApp?() }

    // MARK: - Panel HUD & Events from Server (via Local Socket)

    func applyHUD(_ s: HUDState) {
        if s.visible == false { return }
        if let t = s.title { statusTitle = t }
        if let g = s.goal { goal = g }
        if let d = s.detail { statusDetail = d }
        if let m = s.mode { mode = m }
        // Interactive confirmation/handoff dialogs arrive via numbered `ask` events (handleShown), not HUD updates.
    }

    func applyEvent(kind: String, text: String, detail: String) {
        switch kind {
        // Automated UI step executed from a planned sequence.
        case "follow_step": entries.append(TranscriptEntry(kind: .step, text: text, tag: "照做"))
        // Strategy adjustment mid-task.
        case "adjust": entries.append(TranscriptEntry(kind: .adjust, text: text))
        case "allowed": entries.append(TranscriptEntry(kind: .allowed, text: text))
        case "net_slow": netNote = NetNote(text: text, detail: detail)
        case "net_ok": netNote = nil
        case "task_end":
            netNote = nil
            if !text.isEmpty { entries.append(TranscriptEntry(kind: .result, text: text, detail: detail)) }
            busy = false
            if mode != "failed" { mode = "done" }
        case "error": entries.append(TranscriptEntry(kind: .error, text: text))
        default: entries.append(TranscriptEntry(kind: .info, text: text))
        }
    }

    // MARK: - Agent Events

    func handleRecord(_ r: [String: Any]) {
        switch r["type"] as? String ?? "" {
        case "agent_start":
            busy = true
            if mode != "running" { mode = "thinking" }
        case "message_update":
            guard let ev = r["assistantMessageEvent"] as? [String: Any] else { return }
            switch ev["type"] as? String ?? "" {
            case "text_delta":
                let delta = ev["delta"] as? String ?? ""
                if let id = streamingEntry, let i = entries.firstIndex(where: { $0.id == id }) {
                    entries[i].text += delta
                } else {
                    let e = TranscriptEntry(kind: .reply, text: delta)
                    entries.append(e)
                    streamingEntry = e.id
                }
            case "thinking_start":
                statusTitle = L("app.status.thinking")
                mode = "thinking"
            default: break
            }
        case "message_end":
            streamingEntry = nil
            guard let m = r["message"] as? [String: Any] else { return }
            if m["role"] as? String == "custom" {
                let custom = m["customType"] as? String ?? ""
                let details = m["details"] as? [String: Any] ?? [:]
                if custom == "cu-adjust" {
                    let summary = details["summary"] as? String ?? L("app.status.adjusting")
                    let entry = TranscriptEntry(kind: .adjust, text: summary, detail: (details["steps"] as? [String] ?? []).joined(separator: "\n"))
                    // Replace an immediately preceding short adjust event for the same adjustment with the detailed version.
                    if let last = entries.last, last.kind == .adjust, summary.hasSuffix(last.text) {
                        entries[entries.count - 1] = entry
                    } else {
                        entries.append(entry)
                    }
                } else if custom == "cu-report", let content = m["content"] as? String {
                    entries.append(TranscriptEntry(kind: .result, text: content))
                }
            } else {
                // Buffer assistant errors (dropping user-aborted errors) until `agent_end` indicates whether auto-retry will run.
                errorGate.messageEnd(role: m["role"] as? String, stopReason: m["stopReason"] as? String, errorMessage: m["errorMessage"] as? String)
            }
        case "agent_end":
            if let failure = errorGate.agentEnd(willRetry: r["willRetry"] as? Bool ?? false) { showModelError(failure) }
        case "tool_execution_start":
            // Display server-formatted label and description directly; the panel stays agnostic to server-side tool names.
            let line = [r["label"] as? String ?? "", r["text"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            let e = TranscriptEntry(kind: .tool, text: line, toolCallId: r["toolCallId"] as? String)
            entries.append(e)
            if let id = e.toolCallId { toolEntries[id] = e.id }
        case "tool_execution_end":
            guard let id = r["toolCallId"] as? String, let eid = toolEntries.removeValue(forKey: id),
                  let i = entries.firstIndex(where: { $0.id == eid }) else { return }
            entries[i].detail = r["summary"] as? String ?? ""
            if r["isError"] as? Bool == true { entries[i].detail = L("app.error.prefix") + entries[i].detail }
        case "agent_settled":
            if let failure = errorGate.flush() { showModelError(failure) }
            reconnectEntry = nil
            netNote = nil
            busy = false
            streamingEntry = nil
            if mode != "failed", dialog == nil {
                mode = "done"
                statusTitle = L("app.status.done_next_task")
                statusDetail = ""
            }
            reconnectIfPending()
        case "auto_retry_start":
            setReconnectNote(ModelError.reconnectText(attempt: r["attempt"] as? Int ?? 1, maxAttempts: r["maxAttempts"] as? Int ?? 1, raw: ""))
        case "auto_retry_end":
            // On success update the transient bubble to "Reconnected"; on failure remove it so the actual error bubble takes over.
            if r["success"] as? Bool == true { setReconnectNote(ModelError.reconnected) } else { removeReconnectNote() }
            reconnectEntry = nil
        case "status", "notice", "ask":
            handleShown(r["type"] as? String ?? "", r)
        case "ask_dismissed":
            // Close the dialog if the cloud timed out or aborted the prompt.
            if let id = r["id"] as? String, dialog?.requestId == id { dialog = nil }
        default:
            break
        }
    }

    private func setReconnectNote(_ text: String) {
        if let id = reconnectEntry, let i = entries.firstIndex(where: { $0.id == id }) {
            entries[i].text = text
            return
        }
        let e = TranscriptEntry(kind: .info, text: text)
        entries.append(e)
        reconnectEntry = e.id
    }

    private func removeReconnectNote() {
        guard let id = reconnectEntry else { return }
        entries.removeAll { $0.id == id }
        reconnectEntry = nil
    }

    private func showModelError(_ failure: ModelErrorGate.Failure) {
        entries.append(TranscriptEntry(kind: .error, text: ModelError.message(failure.kind, raw: failure.message)))
    }

    /// Three UI payloads pushed by the cloud (connect events protocol): footer status text, notice, and interactive agent prompt.
    private func handleShown(_ type: String, _ r: [String: Any]) {
        switch type {
        case "status":
            footer = r["text"] as? String ?? ""
        case "notice":
            let msg = r["message"] as? String ?? ""
            let level = r["level"] as? String ?? "info"
            if !msg.isEmpty { entries.append(TranscriptEntry(kind: level == "error" ? .error : .info, text: msg)) }
        case "ask":
            // Echo back the request ID in `answer`; `method` tracks whether the prompt is a selection or yes/no confirmation.
            guard let rid = r["id"] as? String, !rid.isEmpty else { return }
            switch r["kind"] as? String ?? "" {
            case "select":
                dialog = PendingDialog(requestId: rid, method: "select", title: r["title"] as? String ?? L("app.dialog.please_choose"), message: "",
                                       options: r["options"] as? [String] ?? [])
            case "confirm":
                // Use cloud-provided button labels when present (blocking user confirmation/handoff); otherwise fall back to defaults.
                let labels = [r["confirmLabel"] as? String, r["cancelLabel"] as? String]
                dialog = PendingDialog(requestId: rid, method: "confirm", title: r["title"] as? String ?? L("app.dialog.please_confirm"),
                                       message: r["message"] as? String ?? "", options: [labels[0] ?? L("common.confirm"), labels[1] ?? L("common.cancel")],
                                       waitsOnUser: labels[0] != nil)
                // Play a subtle alert sound to get the user's attention (muted in self-checks and loopback tests).
                if labels[0] != nil, controlSink == nil, backend.loopback == nil { NSSound.beep() }
            default:
                break
            }
        default:
            break
        }
    }
}
