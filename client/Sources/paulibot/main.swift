import AppKit

// paulibot: PauliBot macOS client entrypoint—floating desktop panel, in-process device WebSocket client, and guarded local CLI subcommands.
// Also emits proactive events {"event","data"} (HUD buttons, global stop hotkey). Logs go to stderr; stdout is reserved for protocol traffic.

// Entrypoint dispatch (handling Finder double-click empty args and -psn_* args) plus three-tier CLI allowlist guard:
// disallowed subcommands write "unsupported command: ..." to stderr and exit with code 2.
let cliArgs = Array(CommandLine.arguments.dropFirst())
let resolvedArgs = CLICommand.resolve(args: cliArgs, inBundle: Launch.inBundle)
let command = resolvedArgs[0]
guard CLICommand.isAllowed(resolvedArgs, mode: .current) else {
    FileHandle.standardError.write("unsupported command: \(command)\n".data(using: .utf8)!)
    exit(2)
}

// Skip windows, logging, device connections and sockets. Bound the lifetime even if the parent exits.
if command == "permission-preflight" {
    alarm(3)
    exit(PermissionReading.current.exitCode)
}
if command == "selfcheck" {
    exit(SelfCheck.run(args: Array(resolvedArgs.dropFirst())))
}
if command == "ctl" {
    exit(runControl(resolvedArgs))
}

#if !PAULIBOT_RELEASE_PACKAGE || PAULIBOT_ENABLE_LOCAL_CONTROL
// Headless device and auth subcommands do not touch screen reading or UI; dispatch before constructing AX/capture objects (neither returns).
switch command {
case "device": DeviceClient.main()
case "auth": AuthCommand.main(Array(resolvedArgs.dropFirst()))
default: break
}
#endif
#if !PAULIBOT_RELEASE_PACKAGE
// Test and diagnostic subcommands excluded from release packages (which define PAULIBOT_RELEASE_PACKAGE):
// auth-probe exposes individual auth steps and prints tokens for test harnesses.
if command == "auth-probe" { AuthProbe.main() }
// Runs DeviceClient in-process via BackendClient without UI (BackendProbe.swift) to test in-process panel wiring.
if command == "backend-probe" { BackendProbe.main() }
// Prints panel-generated cloud commands (WireSamples.swift) for wire protocol schema validation.
if command == "wire-samples" { exit(MainActor.assumeIsolated { WireSamples.run() }) }
#endif

setbuf(stdout, nil)
let version = "0.1.0"

let registry = Registry()
let apps = Apps()
let capture = Capture()
let hud = HUD()
/// Primary panel model in app mode (nil in stdin serve mode and CLI subcommands).
var appModel: AppModel?
/// Companion UI controller (mascot, bubbles, settings window) and app delegate (NSApplication.delegate is weak, so keep a strong ref).
var panelController: CompanionController?
var appLifecycle: AppLifecycle?
/// Screen-edge neon glow shown while the agent operates the computer (EdgeGlow.swift); app mode only.
var edgeGlow: EdgeGlowController?
/// Single-instance lock file descriptor held open for the lifetime of the process.
var instanceLockFD: Int32 = -1
var signalSources: [DispatchSourceSignal] = []
let reader = Reader(registry: registry, apps: apps, capture: capture)
let executor = Executor(registry: registry, apps: apps, hud: hud)
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)

let outLock = NSLock()
func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
    outLock.lock()
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
    outLock.unlock()
}

func encode<T: Encodable>(_ value: T) -> Any {
    let enc = JSONEncoder()
    guard let data = try? enc.encode(value), let obj = try? JSONSerialization.jsonObject(with: data) else { return NSNull() }
    return obj
}

func decode<T: Decodable>(_ type: T.Type, _ params: Any?) throws -> T {
    let data = try JSONSerialization.data(withJSONObject: params ?? [String: Any]())
    return try JSONDecoder().decode(T.self, from: data)
}

func log(_ s: String) { FileHandle.standardError.write("[paulibot] \(s)\n".data(using: .utf8)!) }

/// Extracts full text for an element: either a large text field's value or concatenated descendant text.
func fullText(_ id: String, limit: Int) -> String? {
    guard let el = registry.handle(id) else { return nil }
    if let v = AX.displayValue(from: AX.attribute(el, "AXValue")), v.count > 20 { return String(v.prefix(limit)) }
    var out: [String] = []
    var chars = 0
    var visited = 0
    func walk(_ e: AXUIElement, _ depth: Int) {
        guard chars < limit, depth < 40, visited < 5000 else { return }
        visited += 1
        let v = AX.attributes(e, ["AXRole", "AXTitle", "AXDescription", "AXChildren"])
        let role = v["AXRole"] as? String ?? ""
        if role == "AXStaticText" || role == "AXHeading" {
            if let t = AX.displayValue(from: AX.attribute(e, "AXValue")) ?? AX.string(from: v["AXTitle"]), !t.trimmed.isEmpty {
                out.append(t.trimmed); chars += t.count
            }
        } else if role == "AXImage", let d = AX.string(from: v["AXDescription"]), !d.isEmpty {
            out.append("[图片] \(d)")
        }
        for c in AX.elements(from: v["AXChildren"]) { walk(c, depth + 1) }
    }
    walk(el, 0)
    return out.isEmpty ? nil : String(out.joined(separator: "\n").prefix(limit))
}

func handle(_ method: String, _ params: Any?) throws -> Any {
    switch method {
    case "hello":
        return [
            "version": version, "pid": ProcessInfo.processInfo.processIdentifier, "axTrusted": AX.isTrusted,
            "screenCapture": Capture.hasPermission, "frontmost": encode(apps.frontmost()),
        ] as [String: Any]
    case "configure":
        let p = params as? [String: Any] ?? [:]
        if let pids = p["excludePids"] as? [Int] { apps.setExcluded(pids.map { pid_t($0) }) }
        if let h = p["hud"] as? Bool { hud.setUp(enabled: h) }
        return ["ok": true]
    case "observe":
        return encode(reader.observe(try decode(ObserveOptions.self, params)))
    case "act":
        let o = try decode(ActOptions.self, params)
        // Pulse the screen-edge glow on active actions (excluding wait).
        if o.kind != "wait" { DispatchQueue.main.async { MainActor.assumeIsolated { edgeGlow?.pulse() } } }
        do { return encode(try executor.perform(o)) } catch let e as ActError {
            return encode(ActResult(ok: false, method: o.kind, note: e.description))
        }
    case "shot":
        let o = try decode(ShotOptions.self, params)
        guard let r = capture.shot(o, snapshot: registry.last, registry: registry) else {
            throw ActError.message(Capture.hasPermission ? "截图失败" : "没有屏幕录制权限")
        }
        return encode(r)
    case "text":
        let p = params as? [String: Any] ?? [:]
        guard let id = p["id"] as? String else { throw ActError.message("text requires id") }
        return ["id": id, "text": fullText(id, limit: p["limit"] as? Int ?? 20000) ?? NSNull()] as [String: Any]
    case "apps":
        return ["running": encode(apps.running()), "installed": apps.catalog().map { $0.name }] as [String: Any]
    case "frontmost":
        return encode(apps.frontmost())
    case "hud":
        let state = try decode(HUDState.self, params)
        if let model = appModel {
            DispatchQueue.main.async { MainActor.assumeIsolated { model.applyHUD(state) } }
        } else {
            hud.update(state)
        }
        return ["ok": true]
    case "event":
        // Server-sent activity events (action steps, strategy changes, task completion); displayed only in panel mode.
        let p = params as? [String: Any] ?? [:]
        if let model = appModel {
            let kind = p["kind"] as? String ?? "info", text = p["text"] as? String ?? "", detail = p["detail"] as? String ?? ""
            DispatchQueue.main.async { MainActor.assumeIsolated { model.applyEvent(kind: kind, text: text, detail: detail) } }
        }
        return ["ok": true]
    case "hud_buttons":
        return hud.buttonFrames().mapValues { ["x": $0.x, "y": $0.y, "w": $0.w, "h": $0.h] }
    // Automated test hooks: submit input, inspect state, and invoke panel actions without clicking the screen.
    case "gui_input":
        guard let model = appModel else { throw ActError.message("not running in panel mode") }
        let text = (params as? [String: Any])?["text"] as? String ?? ""
        DispatchQueue.main.async { MainActor.assumeIsolated { model.input = text; model.submit() } }
        return ["ok": true]
    case "gui_action":
        guard let model = appModel else { throw ActError.message("not running in panel mode") }
        let p = params as? [String: Any] ?? [:]
        let name = p["name"] as? String ?? ""
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                switch name {
                case "stop": model.stop()
                case "new": model.newConversation()
                case "quit": model.quit()
                case "answer": model.answer(p["option"] as? String ?? "")
                case "settings": model.showSettings.toggle()
                // Configure server endpoint (Settings -> Server in custom/dev builds; officialLocked builds ignore custom hosts).
                // Updates any supplied subset of production, host, port, tls, auth (account/token), and token, then saves and reconnects.
                case "server":
                    if let v = p["production"] as? Bool { model.serverProduction = v }
                    if let v = p["host"] as? String { model.serverHost = v; model.serverProduction = false }
                    if let v = p["port"] { model.serverPort = "\(v)" }
                    if let v = p["tls"] as? Bool { model.serverTLS = v }
                    if let v = p["auth"] as? String { model.serverUsesToken = v == ServerConfig.Auth.token.rawValue }
                    if let v = p["token"] as? String { model.serverTokenInput = v }
                    model.saveServer()
                case "confirm_custom_server":
                    if BuildMode.current.allowsFullLocalControl { model.confirmPendingCustomServer() }
                // Account actions (Settings -> Account): sign in with email/password against the selected server, or sign out.
                case "login":
                    model.loginEmail = p["email"] as? String ?? ""
                    model.loginPassword = p["password"] as? String ?? ""
                    model.signIn()
                case "logout": model.signOut()
                // Open Settings and jump to a section (about, approval, shortcuts, server, account, voice, browser) for automated screenshots.
                case "settings_scroll": model.showSettings = true; model.settingsScrollTarget = p["to"] as? String
                // Companion UI controls: click mascot, open/close input, dismiss bubbles, hide/show mascot (for automated tests).
                case "mascot_click": panelController?.mascotClicked()
                case "input_open": panelController?.openInput(focus: p["focus"] as? Bool ?? true)
                case "input_text": model.input = p["text"] as? String ?? ""
                // Submit the input field through the same path as pressing Enter (no-op when disconnected).
                case "submit": model.submit()
                case "input_close": panelController?.closeInput()
                case "dismiss": panelController?.dismiss()
                case "dismiss_bubble": panelController?.dismissDisplayed(at: p["index"] as? Int ?? 0)
                case "hide_ip": panelController?.setHidden(true)
                case "show_ip": panelController?.setHidden(false)
                // Simulate permission and connection state without changing system settings.
                case "debug_notice":
                    if let v = p["accessibility"] as? Bool { model.systemAccess.accessibility = v ? .denied : .granted }
                    if let v = p["screen"] as? Bool { model.systemAccess.screen = v ? .denied : .granted }
                    if let v = p["backend"] as? String { model.backendError = v.isEmpty ? nil : v }
                    // Action button on the backend notice: reconnect (default), signIn, or serverSettings.
                    if let v = p["backendFix"] as? String { model.backendFix = v == "signIn" ? .signIn : (v == "serverSettings" ? .serverSettings : .reconnect) }
                // Preview the slow-network status bubble in tests (in production, the server emits net_slow / net_ok).
                case "net_slow": model.applyEvent(kind: "net_slow", text: p["text"] as? String ?? "Network connection is slower than usual", detail: p["detail"] as? String ?? "Cloud normally responds in about 2 s; waited over 6 s without a reply")
                case "net_ok": model.applyEvent(kind: "net_ok", text: "", detail: "")
                // Scripted mascot drag (dx/dy in points, duration in seconds, hold before release).
                case "mascot_drag": panelController?.scriptedDrag(dx: p["dx"] as? Double ?? 0, dy: p["dy"] as? Double ?? 0, seconds: p["seconds"] as? Double ?? 1, hold: p["hold"] as? Double ?? 0.3)
                // Screen-edge glow test controls: enable/disable, force thinking/acting/off (nil follows task state), or pulse once.
                case "glow_set":
                    if let on = p["enabled"] as? Bool { model.edgeGlow = on }
                case "glow_force": edgeGlow?.force(p["look"] as? String)
                case "glow_pulse": edgeGlow?.pulse()
                case "allow_all": model.setAllowAll(p["on"] as? Bool ?? false)
                // Update remote browser setting via the same path as Settings.
                case "browser": if let b = p["value"] as? String { model.browser = b; model.saveBrowser() }
                // UI language: zh / en.
                case "language": if let l = (p["value"] as? String).flatMap(UILanguage.init(rawValue:)) { model.language = l }
                case "show": panelController?.bringToFront()
                // Click-through hit-testing helper: override pointer at AppKit screen (x, y); omit both to restore real mouse.
                case "pointer": panelController?.setPointerOverride(x: p["x"] as? Double, y: p["y"] as? Double)
                case "relaunch": Launch.relaunch()
                // Automated test entrypoints for voice input: optional wav file + playback speed instead of a real microphone.
                case "voice_start":
                    if let wav = p["wav"] as? String {
                        let speed = (p["speed"] as? Double) ?? 1
                        model.voice?.sourceFactory = { FileSource(url: URL(fileURLWithPath: wav), speed: speed) }
                        model.voice?.permissionProvider = { .granted }
                    }
                    model.voice?.start(viaHotkey: false)
                case "voice_stop": model.voice?.finish()
                case "voice_cancel": model.voice?.cancel()
                case "voice_toggle": model.voice?.toggleFromButton()
                case "voice_press": model.voice?.hotkey.down()
                case "voice_release": model.voice?.hotkey.up()
                case "voice_inject": model.handleVoiceText(p["text"] as? String ?? "")
                case "voice_set":
                    if let changes = p["settings"] as? [String: Any] {
                        model.voice?.update { s in
                            var merged = s.json
                            merged.merge(changes) { _, new in new }
                            s = VoiceSettings(json: merged)
                        }
                    }
                case "settings_voice":
                    // Same action as the voice notice card's settings link: open Settings scrolled to Voice.
                    model.settingsScrollTarget = "voice"
                    model.showSettings = true
                case "voice_notice":
                    // Preview a named voice notice card.
                    let named: [String: VoiceNotice] = ["denied": .microphoneDenied, "short": .tooShort, "nospeech": .noSpeech, "unconfigured": .notConfigured(seconds: 3.2),
                                                        "allowed": .microphoneAllowed, "source": .sourceFailed("Microphone disconnected"),
                                                        "setup": .needsSetup("Invalid API key (server returned: Invalid X-Api-Key)"), "nosignal": .noSignal(device: "External Mic Stream")]
                    if let n = named[p["notice"] as? String ?? ""] { model.voice?.session.show(notice: n, outcome: "debug") }
                default: break
                }
            }
        }
        return ["ok": true]
    case "gui_status":
        guard let model = appModel else { throw ActError.message("not running in panel mode") }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { () -> [String: Any] in
                [
                    "busy": model.busy,
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                ]
            }
        }
    case "gui_state":
        guard let model = appModel else { throw ActError.message("not running in panel mode") }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { () -> [String: Any] in
                var state: [String: Any] = [
                    "input": model.input, "inBundle": Launch.inBundle,
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                    // Display version shown under Settings -> About (commit date.sha or semver); `version` above is the build timestamp.
                    "appVersion": Launch.appVersion ?? "",
                    "accessibility": Launch.inBundle ? !model.missingAccessibility : AX.isTrusted,
                    "screenCapture": Launch.inBundle ? !model.missingScreen : Capture.hasPermission,
                    "accessibilityStatus": model.systemAccess.accessibility.rawValue, "screenStatus": model.systemAccess.screen.rawValue,
                    "setupPanel": model.setupPanel?.rawValue ?? NSNull(),
                    "missingAccessibility": model.missingAccessibility, "missingScreen": model.missingScreen,
                ]
                state.merge([
                    "busy": model.busy, "mode": model.mode, "title": model.statusTitle, "detail": model.statusDetail,
                    "backendReady": model.backendReady, "linkDown": model.linkDown, "backendError": model.backendError ?? NSNull(), "backendFix": "\(model.backendFix)",
                    "pendingCustomServer": model.pendingCustomServer?.url ?? NSNull(),
                    "activeCustomServerHost": model.activeCustomServerHost ?? NSNull(),
                    "footer": model.footer, "settingsNote": model.settingsNote,
                    "allowAll": model.allowAll, "browser": model.browser, "language": model.language.rawValue,
                    "remoteSettingsLoaded": model.remoteSettingsLoaded, "remoteSettingsProblem": model.remoteSettingsProblem ?? NSNull(),
                    "dialog": model.dialog.map { ["title": $0.title, "message": $0.message, "options": $0.options] } ?? NSNull(),
                    "entries": model.entries.map { ["kind": "\($0.kind)", "text": $0.text, "detail": $0.detail] },
                ] as [String: Any]) { _, new in new }
                if let voice = model.voice { state["voice"] = voice.debugState }
                if let companion = panelController { state["companion"] = companion.debugState }
                if let glow = edgeGlow { state["glow"] = glow.debugState }
                state["server"] = model.serverDebugState
                return state
            }
        }
    case "modifiers":
        return ["released": Input.releaseStuckModifiers()]
    case "quit":
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { exit(0) }
        return ["ok": true]
    default:
        throw ActError.message("unknown method \(method)")
    }
}

#if !PAULIBOT_RELEASE_PACKAGE || PAULIBOT_ENABLE_LOCAL_CONTROL
// MARK: - Stdin RPC serve mode

func serve() {
    hud.onEvent = { name, data in emit(["event": name, "data": data]) }
    capture.warmUp()   // Same as runApp: compile OCR model eagerly ahead of first use
    let work = DispatchQueue(label: "com.cybopal.paulibot.work")
    let fast = DispatchQueue(label: "com.cybopal.paulibot.fast")
    Thread.detachNewThread {
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String else { continue }
            let id = obj["id"] ?? NSNull()
            let params = obj["params"]
            // Do not queue HUD updates and quick queries behind screen observation.
            let queue = ["hud", "hello", "modifiers", "frontmost", "hud_buttons"].contains(method) ? fast : work
            queue.async {
                do {
                    let result = try handle(method, params)
                    emit(["id": id, "result": result])
                } catch {
                    emit(["id": id, "error": ["message": "\(error)"]])
                }
            }
        }
        // Stdin closed: parent process exited.
        exit(0)
    }
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
}

// MARK: - CLI helpers (local development)

func cliObserve(_ args: [String]) {
    var o = ObserveOptions()
    if let i = args.firstIndex(of: "--app"), i + 1 < args.count {
        let (running, _) = apps.find(args[i + 1])
        o.pid = running?.processIdentifier
    }
    if args.contains("--ocr") { o.ocr = "force" }
    let snap = reader.observe(o)
    if args.contains("--json") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        print(String(data: try! enc.encode(snap), encoding: .utf8)!)
        return
    }
    print("== \(snap.app.name) \"\(snap.window?.title ?? "")\" \(snap.url ?? "")")
    print("stats: \(snap.stats.method) visited=\(snap.stats.visited) actionable=\(snap.stats.actionable) texts=\(snap.stats.texts) \(snap.stats.ms)ms truncated=\(snap.stats.truncated)")
    for n in snap.notes { print("note: \(n)") }
    if args.contains("--counts") {
        var byKind: [String: Int] = [:]
        for a in snap.actionables { byKind["\(a.region.rawValue)/\(a.kind.rawValue)", default: 0] += 1 }
        for (k, v) in byKind.sorted(by: { $0.value > $1.value }) { print("  \(k): \(v)") }
        return
    }
    let items: [(Int, String)] = snap.actionables.map { a in
        (a.order, "[\(a.id)] \(a.kind.rawValue) «\(a.name)»\(a.value.map { " =\"\($0.oneLine(40))\"" } ?? "") \(a.states.joined(separator: ",")) \(a.context ?? "") \(a.region.rawValue)\(a.within.map { " ⊂\($0)" } ?? "")")
    } + snap.texts.map { t in (t.order, "    · \(t.type)\(t.group.map { "#\($0)" } ?? "") \(t.text.oneLine(100))") }
    for (_, line) in items.sorted(by: { $0.0 < $1.0 }) { print(line) }
    for o in snap.ocr { print("  [\(o.id)] ocr «\(o.text)» \(o.confidence)") }
}
#endif

// MARK: - Panel app mode: companion UI + local socket server + in-process device client

func runApp(_ args: [String]) {
    // Only devLocalControl allows CLI/env overrides of config and working directories; packaged builds stay pinned to their fixed directories.
    if BuildMode.current.allowsEnvOverrides {
        for (flag, name) in [("--home", "PAULIBOT_HOME"), ("--work", "PAULIBOT_WORK_DIR")] {
            if let i = args.firstIndex(of: flag), i + 1 < args.count { setenv(name, args[i + 1], 1) }
        }
    }
    let environment = ProcessInfo.processInfo.environment
    let agentHome = BuildMode.current.resolveAgentHome(
        userHome: FileManager.default.homeDirectoryForCurrentUser.path,
        env: environment
    )
    let socketPath = "\(agentHome)/helper-\(ProcessInfo.processInfo.processIdentifier).sock"
    try? FileManager.default.createDirectory(atPath: agentHome, withIntermediateDirectories: true)
    // Finder launches have no terminal: redirect stderr logs to logs/panel.log.
    if Launch.inBundle { Launch.redirectStderrToLog(home: agentHome) }
    // Single-instance guard: if another panel is already running, ask it to show itself and exit cleanly.
    switch SingleInstance.acquire(home: agentHome) {
    case .acquired(let fd):
        instanceLockFD = fd
    case .busy(let pid):
        log("panel is already running (pid \(pid.map { "\($0)" } ?? "?")); bringing it to front and exiting")
        if let pid { SingleInstance.askToShow(home: agentHome, pid: pid) }
        exit(0)
    }
    // Remove stale socket files left behind by dead processes.
    for f in (try? FileManager.default.contentsOfDirectory(atPath: agentHome)) ?? [] where f.hasPrefix("helper-") && f.hasSuffix(".sock") {
        if let pid = Int32(f.dropFirst(7).dropLast(5)), kill(pid, 0) != 0 { unlink("\(agentHome)/\(f)") }
    }
    hud.embedded = true
    hud.setUp(enabled: true)
    let server = SocketServer(path: socketPath, handler: handle)
    do { try server.start() } catch { log("failed to start socket server: \(error)"); exit(1) }
    capture.warmUp()   // First Vision OCR call compiles system models (11-33 s); warm up in the background at launch (Capture.swift)
    NSApplication.shared.setActivationPolicy(.accessory)
    MainActor.assumeIsolated {
        let model = AppModel()
        appModel = model
        model.server = server
        // Attach voice input (Voice*.swift) before constructing panel views so the mic button renders on first layout.
        let voice = VoiceController(settings: model.loadVoiceSettings(), wavURL: URL(fileURLWithPath: "\(model.agentHome)/voice/last.wav"),
                                    home: model.agentHome, persist: { model.saveVoiceSettings($0) })
        voice.onText = { [weak model] text in model?.handleVoiceText(text) }
        voice.onRoundBegan = { [weak model] in model?.voiceRoundBegan() }
        // Rounds that produced text resume the server inside handleVoiceText once steered; non-text rounds resume immediately here.
        voice.onRoundEnded = { [weak model] delivered in if !delivered { model?.voiceRoundEnded() } }
        // Pass voice round metadata (no raw audio samples) to the panel so outbound commands can attach `voice` (VoiceContext.swift).
        voice.onTurn = { [weak model] turn in model?.voiceTurnEnded(turn) }
        voice.onOpenSettings = { [weak model] in
            panelController?.bringToFront()
            model?.settingsScrollTarget = "voice"
            panelController?.openSettings()
        }
        voice.asrAccess = { [weak model] in model?.asrAccess() ?? .failure(.notConfigured) }
        voice.window?.anchor = { panelController?.panelFrame }
        model.voice = voice
        let controller = CompanionController(model: model)
        panelController = controller
        let glow = EdgeGlowController(model: model)
        edgeGlow = glow
        // Every quit path (close button, Cmd+Q, menu bar, signals, shutdown) funnels through terminate -> AppLifecycle.applicationShouldTerminate,
        // which stops active tasks, disconnects the device client, removes the socket, and releases stuck modifiers.
        let lifecycle = AppLifecycle(model: model, controller: controller, server: server)
        lifecycle.glow = glow
        appLifecycle = lifecycle
        NSApplication.shared.delegate = lifecycle
        model.quitApp = { NSApplication.shared.terminate(nil) }
        if Launch.inBundle {
            model.startPermissionMonitor()
        } else {
            PermissionReading.current.terminalWarnings.forEach(log)
        }
        controller.show()
        if Launch.inBundle {
            // Finder launches inherit a minimal environment (no Homebrew PATH or shell proxy vars); resolve login shell env before starting the device client.
            ShellEnvironment.resolve { login in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        model.baseEnvironment = ShellEnvironment.merged(process: environment, login: login ?? [:])
                        model.startBackend(socketPath: socketPath)
                    }
                }
            }
        } else {
            model.startBackend(socketPath: socketPath)
        }
    }
    // Route termination signals (Ctrl-C, kill, closed terminal) through the standard quit lifecycle.
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { NSApplication.shared.terminate(nil) } }
        source.resume()
        signalSources.append(source)
    }
    NSApplication.shared.run()
}

let args = cliArgs
switch command {
case "app":
    runApp(args)
#if !PAULIBOT_RELEASE_PACKAGE || PAULIBOT_ENABLE_LOCAL_CONTROL
case "serve":
    serve()
case "observe":
    cliObserve(args)
case "shot":
    var o = ObserveOptions()
    if let i = args.firstIndex(of: "--app"), i + 1 < args.count { o.pid = apps.find(args[i + 1]).running?.processIdentifier }
    let snap = reader.observe(o)
    let marks = args.contains("--marks") ? snap.actionables.filter { $0.region != .menubar }.map(\.id) : []
    let r = capture.shot(ShotOptions(scope: args.contains("--screen") ? "screen" : "window", marks: marks), snapshot: snap, registry: registry)
    print(r.map { "\($0.path) \($0.width)x\($0.height) marked=\($0.marked) \($0.ms)ms" } ?? "failed")
case "act":
    var o = ObserveOptions()
    if let i = args.firstIndex(of: "--app"), i + 1 < args.count { o.pid = apps.find(args[i + 1]).running?.processIdentifier }
    _ = reader.observe(o)
    let json = args.last ?? "{}"
    do {
        let result = try handle("act", try JSONSerialization.jsonObject(with: json.data(using: .utf8)!))
        print(result)
    } catch { print("error: \(error)") }
case "voice-analyze", "voice-record", "voice-render", "voice-asr":
    VoiceTools.run(command, Array(args.dropFirst()))
case "ocr-file":
    // Developer tool: run the production OCR pipeline (tiling, scaling, caching) on a PNG file without capturing the screen.
    // paulibot ocr-file <png> [--scale 2] [--repeat 2] [--warm] [--json]: scale = pixels per point (1 for 1x, 2 for Retina); --warm runs the startup warmup first.
    guard args.count >= 2, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        print("Usage: paulibot ocr-file <png> [--scale 2] [--repeat 2] [--warm] [--json]")
        exit(2)
    }
    func option(_ name: String) -> Double? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } }
    let scale = option("--scale") ?? 1
    let window = Rect(x: 0, y: 0, w: Double(image.width) / scale, h: Double(image.height) / scale)
    if args.contains("--warm"), let tiny = Capture.warmUpImage() {
        // Mirror panel startup warmup on a tiny image (first run compiles Vision OCR models).
        let started = Date()
        _ = Capture.recognizeText(tiny)
        print(String(format: "Warm-up: %.2f s", Date().timeIntervalSince(started)))
    }
    var last: [OCRText] = []
    for round in 1...max(1, Int(option("--repeat") ?? 1)) {
        let started = Date()
        last = capture.recognizeAreas(image: image, windowFrame: window, areas: [window])
        let stats = capture.lastOCR
        print(String(format: "Run %d: %.2f s, %d tiles (%d cached), %d lines", round, Date().timeIntervalSince(started), stats.tiles, stats.hits, last.count))
    }
    if args.contains("--json") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        print(String(data: try! enc.encode(last), encoding: .utf8)!)
    }
case "input-source":
    // Current input source; non-ASCII layouts temporarily switch to an ASCII keyboard when typing English keystrokes (Input.withASCIIKeyboard).
    if let s = Input.currentInputSource() { print("\(s.id) \(s.ascii ? "ASCII keyboard layout: type keystrokes directly" : "IME active: temporarily switch to ASCII keyboard when typing English")") } else { print("Could not read current input source") }
#endif
default:
    FileHandle.standardError.write("usage: paulibot [app|selfcheck|ctl [--home DIR] status|show|relaunch|quit]\n".data(using: .utf8)!)
    exit(2)
}
