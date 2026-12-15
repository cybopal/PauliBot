import Foundation

/// Device client: the client-side component that connects to the cloud server over WebSocket while agent logic runs remotely.
/// - Panel <-> Agent RPC: line-delimited frames via `send(line:)` in and `Host.line` out <-> server
/// - Each server-initiated connection to the "panel socket" is proxied line-by-line to the local panel Unix socket
/// - Server-issued `dev_*` methods (commands, files, app scanning) execute locally in `DeviceMethods` without going through the panel
/// - Automatic reconnection and frame replay via `DeviceLink`
///
/// Runs in two modes using the same implementation:
/// - **In-process with the panel** (normal): instantiated directly by `BackendClient.swift`; inputs arrive via `Config`,
///   output lines and exit reasons return via `Host` callbacks; finishing stops the instance without exiting the process.
/// - **Standalone process** (`paulibot device`, headless for automated tests and live checks): `main()` builds `Config`
///   from environment variables, bridges stdin/stdout, and exits with the status code. Simulated outages: `kill -USR2` (3s), `kill -USR1` (15s).
///
/// Environment variables (parsed by `Config(environment:cwd:)` in both modes):
/// Requires `PAULIBOT_GATEWAY_URL` (`ws://` or `wss://`), plus one of:
///   `PAULIBOT_ACCOUNT_HOME`        Account mode: config directory containing `account.json` (see `Auth.swift`);
///                                  exchanged for a short-lived JWT before each connect and reconnect.
///   `PAULIBOT_GATEWAY_TOKEN_FILE`  Static token mode (local test deployments): path to a file containing the bearer token.
/// Exit codes: 10 = signed out or session expired; 11 = account not provisioned on server;
///             12 = server rejected sign-in; 13 = client version too old (update required);
///             1 = other error (unreachable, etc.); 2 = missing required environment variables.
/// TLS terminates at the server entry point: `wss://` verifies against system root CAs and hostname; local tests may use `ws://`.
/// Optional: `PAULIBOT_UI_LANG` (`zh` / `en`), `PAULIBOT_TEST_ENV` (test env JSON, active only when server test mode is enabled),
///           `PAULIBOT_DEVICE_LOG` (log file path), `PAULIBOT_DEVICE_PING_MS` (heartbeat interval for testing).
///
/// No model or API key configuration lives here: model selection and settings are managed solely by the server.
/// Tokens (static, JWT, session) are never logged or included in error messages.
final class DeviceClient: @unchecked Sendable {
    private enum Exit { static let signedOut: Int32 = 10, notProvisioned: Int32 = 11, loginRefused: Int32 = 12, outdated: Int32 = 13 }

    /// Device client configuration. Does not read process environment directly because the panel passes its own login-shell environment when running in-process.
    struct Config {
        var url: String
        var staticToken: String?
        var accountHome: String?
        /// Path to the local panel Unix socket; nil means headless mode (no screen reading or GUI execution).
        var panelSocket: String?
        var logFile: String
        var pingInterval: TimeInterval
        var home: String
        /// Working directory reported to the server and used for child processes and relative file paths.
        var cwd: String
        var gui: Bool
        var uiLang: String?
        var testEnv: [String: Any]?
        var allowInsecureHTTP: Bool
        /// Environment and default working directory for child processes spawned on behalf of the server; nil inherits current process (standalone mode).
        var childEnvironment: [String: String]?
        var childCwd: String?

        /// Configuration load failure with exit code (2 = missing env var, 1 = unreadable token file).
        struct Problem: Error {
            let code: Int32
            let message: String
        }

        /// Builds configuration from an environment dictionary. `inProcess`: when true, child processes use `env` and `cwd` rather than inheriting the panel's own.
        init(environment env: [String: String], cwd: String, inProcess: Bool, mode: BuildMode = .current) throws {
            let text = { (key: String) -> String? in env[key].flatMap { $0.isEmpty ? nil : $0 } }
            let tokenFile = text("PAULIBOT_GATEWAY_TOKEN_FILE")
            accountHome = text("PAULIBOT_ACCOUNT_HOME")
            guard tokenFile != nil || accountHome != nil else { throw Problem(code: 2, message: "need PAULIBOT_ACCOUNT_HOME or PAULIBOT_GATEWAY_TOKEN_FILE") }
            if let tokenFile {
                // Static token mode reads the token file once at startup
                guard let token = try? String(contentsOfFile: tokenFile, encoding: .utf8) else { throw Problem(code: 1, message: "cannot read the token file") }
                staticToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            url = env["PAULIBOT_GATEWAY_URL"] ?? ""
            panelSocket = text("PAULIBOT_PANEL_SOCKET")
            // Home directory: prefer HOME env var (tests point it to a temp directory), falling back to system home
            home = text("HOME") ?? NSHomeDirectory()
            logFile = env["PAULIBOT_DEVICE_LOG"] ?? "\(home)/\(mode.defaultHomeSuffix)/logs/device-client.log"
            pingInterval = mode.allowsEnvOverrides
                ? ((env["PAULIBOT_DEVICE_PING_MS"].flatMap { Double($0) }.map { $0 / 1000 }).flatMap { $0 > 0 ? $0 : nil } ?? 30)
                : 30
            self.cwd = cwd
            gui = env["PAULIBOT_GUI"] == "1"
            uiLang = env["PAULIBOT_UI_LANG"].flatMap { ["zh", "en"].contains($0) ? $0 : nil }
            testEnv = mode.allowsEnvOverrides
                ? env["PAULIBOT_TEST_ENV"].flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                : nil
            allowInsecureHTTP = mode.allowsInsecureDevHTTP(env: env)
            childEnvironment = inProcess ? env : nil
            childCwd = inProcess ? cwd : nil
        }
    }

    /// Outbound callbacks from the device client. Any callback may be invoked on any thread.
    struct Host {
        /// Agent -> panel: a single RPC line.
        var line: (String) -> Void
        /// Error output forwarded from the server (written to log).
        var errorOutput: (Data) -> Void
        /// Invoked at most once when the client stops: exit code (see above) and optional log message. The client performs no further work afterward.
        var ended: (Int32, String?) -> Void
        /// Link state transition: connected (`true`) or disconnected and reconnecting (`false`). Only fires on changes; stays false until first connect.
        /// Reconnection and session resume happen automatically inside DeviceClient; this only keeps the panel UI accurate.
        var linkChanged: (Bool) -> Void = { _ in }
    }

    /// A server-opened logical connection proxied to the local panel Unix socket.
    private final class PanelConnection {
        var fd: Int32 = -1
        /// Lines buffered while the local Unix socket connection is still being established.
        var queue: [String] = []
        /// Request IDs of in-flight `shot` calls whose responses need screenshot bytes attached.
        var shots = Set<String>()
        /// True once the server has closed this logical channel; close after flushing queued writes.
        var ended = false
        let writes = DispatchQueue(label: "com.cybopal.paulibot.device.panel.write")
    }

    private let config: Config
    private let host: Host
    private let queue = DispatchQueue(label: "com.cybopal.paulibot.device")
    private let methods: DeviceMethods
    private lazy var link = DeviceLink(after: { [queue] delay, work in
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }, onFrame: { [weak self] in self?.onFrame($0) })
    private var hello: [String: Any] = [:]
    private var sessionId: String?
    /// Shutting down (peer ended or local close requested): do not reconnect on disconnect.
    private var exiting = false
    /// Terminal state: ignore any late-arriving queued work. Accessed only on `queue`.
    private var ended = false
    /// Current link state reported via `Host.linkChanged`.
    private var linkUp = false
    private var outageMs = 0
    private var socket: DeviceSocket?
    private var connections: [Int: PanelConnection] = [:]
    private var devStats: [String: (n: Int, ms: Int)] = [:]
    private var tokenSource: TokenSource?
    private var signals: [DispatchSourceSignal] = []
    /// Thread-safe running state queryable from any thread.
    private let runningLock = NSLock()
    private var running = true
    var isRunning: Bool { runningLock.withLock { running } }

    /// Entry point for standalone `paulibot device` mode (never returns). Reads panel->agent RPC lines from stdin,
    /// writes agent->panel lines to stdout, sends `bye` on stdin EOF, and exits with the client's exit code.
    static func main() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let config: Config
        do {
            config = try Config(environment: ProcessInfo.processInfo.environment, cwd: FileManager.default.currentDirectoryPath, inProcess: false)
        } catch {
            let problem = error as? Config.Problem ?? Config.Problem(code: 1, message: "\(error)")
            FileHandle.standardError.write(Data("\(problem.message)\n".utf8))
            exit(problem.code)
        }
        let output = DispatchQueue(label: "com.cybopal.paulibot.device.stdout")
        let client = DeviceClient(config: config, host: Host(
            line: { line in
                let data = Data((line + "\n").utf8)
                output.async { ChildProcess.writeAll(STDOUT_FILENO, data) }
            },
            errorOutput: { FileHandle.standardError.write($0) },
            ended: { code, message in
                if let message { FileHandle.standardError.write(Data("\(message)\n".utf8)) }
                // Drain any pending stdout writes before exiting
                output.sync {}
                exit(code)
            }))
        client.watchSignals()
        client.start()
        Thread.detachNewThread {
            var splitter = LineSplitter()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(STDIN_FILENO, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                var lines: [String] = []
                splitter.feed(Data(buffer[0..<n])) { lines.append($0) }
                client.send(lines: lines)
            }
            client.shutDown(after: 1.5)
        }
        dispatchMain()
    }

    init(config: Config, host: Host) {
        self.config = config
        self.host = host
        methods = DeviceMethods(environment: config.childEnvironment, cwd: config.childCwd)
        try? FileManager.default.createDirectory(atPath: (config.logFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    }

    // MARK: - Public Interface (Thread-Safe)

    /// Begins connecting to the server.
    func start() {
        queue.async {
            self.hello = self.makeHello()
            self.log("start", ["url": self.config.url, "auth": self.config.staticToken != nil ? "token" : "account", "helper": self.config.panelSocket != nil, "browser": self.hello["browser"] ?? "",
                               "os": self.hello["os"] ?? "", "arch": self.hello["arch"] ?? "", "rosetta": self.hello["rosetta"] ?? false])
            self.connect()
        }
    }

    /// Panel -> Agent: sends each line as an RPC frame; ignored once shutting down or ended.
    func send(lines: [String]) {
        guard !lines.isEmpty else { return }
        queue.async {
            guard !self.ended, !self.exiting else { return }
            for line in lines { self.link.send(["t": "rpc", "line": line]) }
        }
    }

    /// Graceful shutdown: sends `bye` and finishes with exit code 0 after `grace` seconds without reconnecting.
    func shutDown(after grace: TimeInterval) {
        queue.async {
            guard !self.ended, !self.exiting else { return }
            self.exiting = true
            self.link.send(["t": "bye"])
            self.queue.asyncAfter(deadline: .now() + grace) { self.finish(0) }
        }
    }

    /// Immediately disconnects (e.g., on app quit).
    func terminate() {
        queue.async { self.finish(0) }
    }

    /// Reports link up/down transitions only when the state changes.
    private func setLink(_ up: Bool) {
        guard up != linkUp else { return }
        linkUp = up
        host.linkChanged(up)
    }

    // MARK: - Logging & Shutdown

    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Writes a JSON-lines log entry (timestamp, PID, event, fields). Never includes tokens.
    private func log(_ event: String, _ fields: [String: Any] = [:]) {
        var rest = ""
        if !fields.isEmpty, let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]) {
            rest = "," + String(decoding: data, as: UTF8.self).dropFirst().dropLast()
        }
        let line = "{\"t\":\"\(Self.stamp.string(from: Date()))\",\"pid\":\(ProcessInfo.processInfo.processIdentifier),\"event\":\"\(event)\"\(rest)}\n"
        let fd = Darwin.open(config.logFile, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        _ = line.withCString { write(fd, $0, strlen($0)) }
        close(fd)
    }

    /// Finalizes the client on `queue` (idempotent): drops the socket, closes proxied panel connections, kills running
    /// child commands, and notifies `host.ended`. Standalone mode exits the process; in-process mode leaves the instance inert.
    private func finish(_ code: Int32, _ message: String? = nil) {
        guard !ended else { return }
        ended = true
        exiting = true
        let old = socket
        socket = nil
        link.detach()
        old?.terminate()
        for source in signals { source.cancel() }
        signals = []
        // Shut down proxied panel sockets both ways; reader threads clean up on EOF (see openConnection)
        for entry in connections.values {
            entry.ended = true
            let fd = entry.fd
            if fd >= 0 { entry.writes.async { shutdown(fd, SHUT_RDWR) } }
        }
        connections = [:]
        methods.killAll()
        runningLock.withLock { running = false }
        host.ended(code, message)
    }

    /// macOS version formatted like `26.1` or `26.1.2` (omits trailing `.0` patch, matching About This Mac).
    static func systemVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Hardware CPU architecture (`arm64` or `x86_64`), unaffected by Rosetta translation.
    static func machineArch() -> String {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1 ? "arm64" : "x86_64"
    }

    /// Returns true if this process is running under Rosetta (e.g., an Intel build on Apple Silicon); false on native or Intel Macs.
    static func underRosetta() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
    }

    /// Builds the initial `hello` payload with local Mac settings that the cloud server cannot observe directly.
    private func makeHello() -> [String: Any] {
        var h: [String: Any] = [
            "t": "hello",
            "api": DeviceLink.apiVersion,
            "home": config.home,
            "cwd": config.cwd,
            "langs": ChildProcess.output("/usr/bin/defaults", ["read", "-g", "AppleLanguages"]),
            "browser": Self.defaultBrowser(home: config.home),
            "gui": config.gui,
            // OS version and CPU architecture: logged server-side only for platform support diagnostics
            "os": Self.systemVersion(),
            "arch": Self.machineArch(),
            // Indicates an Intel build running via Rosetta on Apple Silicon (functional but slower)
            "rosetta": Self.underRosetta(),
        ]
        if let lang = config.uiLang { h["lang"] = lang }
        if let testEnv = config.testEnv { h["testEnv"] = testEnv }
        return h
    }

    /// User's default browser app name from LaunchServices, or empty if none is explicitly configured.
    private static func defaultBrowser(home: String) -> String {
        let plist = "\(home)/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist"
        let json = ChildProcess.output("/usr/bin/plutil", ["-convert", "json", "-o", "-", plist])
        guard let root = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any], let handlers = root["LSHandlers"] as? [[String: Any]] else { return "" }
        let handler = { (scheme: String) in handlers.first { $0["LSHandlerURLScheme"] as? String == scheme }?["LSHandlerRoleAll"] as? String }
        guard let id = handler("https") ?? handler("http"), !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else { return "" }
        let found = ChildProcess.output("/usr/bin/mdfind", ["kMDItemCFBundleIdentifier == '\(id)'c"]).split(separator: "\n").first { $0.hasSuffix(".app") }
        return found.map { (String($0) as NSString).lastPathComponent }.map { String($0.dropLast(4)) } ?? ""
    }

    /// Test-only disconnect simulation: USR2 triggers a 3s outage, USR1 triggers a 15s outage. Installed only in standalone `main()`.
    private func watchSignals() {
        for (sig, ms) in [(SIGUSR2, 3000), (SIGUSR1, 15_000)] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self, !self.ended else { return }
                self.outageMs = ms
                self.log("test_outage", ["ms": ms])
                self.socket?.terminate()
            }
            source.resume()
            queue.async { self.signals.append(source) }
        }
    }

    // MARK: - Connection

    /// Account mode: authentication endpoints share the same origin as the WebSocket URL (`ws` -> `http`, `wss` -> `https`).
    private var serverOrigin: String {
        guard let c = URLComponents(string: config.url), let host = c.host else { return "" }
        let secure = c.scheme == "wss"
        let port = c.port.flatMap { $0 == (secure ? 443 : 80) ? nil : ":\($0)" } ?? ""
        return "\(secure ? "https" : "http")://\(host.lowercased())\(port)"
    }

    /// Returns the bearer token for this connection attempt. Pass `fresh: true` after a server rejection to mint a new JWT.
    private func bearerToken(fresh: Bool) async throws -> String {
        if let token = config.staticToken { return token }
        if tokenSource == nil {
            guard let account = AccountFile.read(home: config.accountHome ?? "", serverOrigin: serverOrigin) else { throw AuthError("signed_out") }
            tokenSource = TokenSource(config: try await Auth.fetchConfig(serverOrigin: serverOrigin, allowInsecureHTTP: config.allowInsecureHTTP), sessionToken: account.sessionToken)
        }
        return try await tokenSource!.get(fresh: fresh)
    }

    /// Handles connection errors: fails after 3 attempts if no session was ever established (so the panel reports it rather than spinning forever); retries indefinitely once a session exists.
    private func retryLater(_ attempt: Int, _ reason: String) {
        guard !ended else { return }
        if sessionId == nil, attempt >= 2 {
            log("unreachable", ["error": reason])
            return finish(1, "cannot reach the server at \(config.url): \(reason.isEmpty ? "connection closed" : reason)")
        }
        let wait = outageMs != 0 ? outageMs : min(10_000, 500 << attempt)
        outageMs = 0
        log("disconnected", ["reconnectInMs": wait])
        queue.asyncAfter(deadline: .now() + .milliseconds(wait)) { self.connect(min(attempt + 1, 5)) }
    }

    private func connect(_ attempt: Int = 0, fresh: Bool = false) {
        guard !ended else { return }
        Task {
            let result: Result<String, Error>
            do { result = .success(try await bearerToken(fresh: fresh)) } catch { result = .failure(error) }
            queue.async {
                guard !self.ended else { return }
                switch result {
                case .success(let token): self.openSocket(token: token, attempt: attempt, fresh: fresh)
                case .failure(let error):
                    let code = (error as? AuthError)?.code ?? "error"
                    self.log("auth_error", ["code": code])
                    if code == "signed_out" { return self.finish(Exit.signedOut, "sign-in required") }
                    // Unreachable or invalid auth-service response: treat like an unreachable server
                    self.retryLater(attempt, "sign-in service: \(code)")
                }
            }
        }
    }

    private func openSocket(token: String, attempt: Int, fresh: Bool) {
        guard let address = URL(string: config.url), ["ws", "wss"].contains(address.scheme ?? "") else {
            log("unreachable", ["error": "bad url"])
            return finish(1, "cannot reach the server at \(config.url): bad address")
        }
        let started = Date()
        let elapsed = { Int(Date().timeIntervalSince(started) * 1000) }
        var greeted = false
        let socket = DeviceSocket(url: address, token: token, queue: queue, pingInterval: config.pingInterval) { [weak self] socket, event in
            guard let self, !self.ended else { return }
            switch event {
            case .open:
                let first: [String: Any] = self.sessionId.map { ["t": "hello", "api": DeviceLink.apiVersion, "resume": $0, "recv": self.link.recvSeq] } ?? self.hello
                socket.send(DeviceLink.encode(first) ?? "{}")
            case .text(let text):
                guard greeted else {
                    // First server frame: `ready` for a new session, `resumed` for a resumed session; anything else is a rejection
                    greeted = true
                    let m = DeviceLink.decode(text) ?? [:]
                    switch m["t"] as? String {
                    case "ready":
                        self.sessionId = m["session"] as? String
                        self.link.attach(peerRecv: 0) { [weak socket] in socket?.send($0) }
                        self.log("ready", ["session": self.sessionId ?? "", "ms": elapsed()])
                        self.setLink(true)
                    case "resumed":
                        self.link.attach(peerRecv: (m["recv"] as? NSNumber)?.intValue ?? 0) { [weak socket] in socket?.send($0) }
                        self.log("resumed", ["session": self.sessionId ?? "", "ms": elapsed(), "resent": self.link.stats.resent])
                        self.setLink(true)
                    default:
                        self.log("gateway_error", m.filter { $0.key != "event" })
                        let code = m["code"] as? String ?? "unknown"
                        // Client protocol is older than the server requires: stop retrying with a dedicated exit code
                        if code == "client_outdated" { return self.finish(Exit.outdated, "this version is too old for the server") }
                        self.finish(1, "gateway refused: \(code)")
                    }
                    return
                }
                if self.socket === socket { self.link.receive(text) }
            case .closed(let status, let error):
                if self.socket === socket {
                    self.socket = nil
                    self.link.detach()
                    // Connection dropped: notify host while DeviceClient reconnects automatically
                    if !self.exiting { self.setLink(false) }
                }
                if let status { return self.refused(status, attempt: attempt, fresh: fresh) }
                if error == "heartbeat_lost" { self.log("heartbeat_lost") } else if !error.isEmpty { self.log("ws_error", ["error": error]) }
                if self.exiting { return }
                self.retryLater(attempt, error)
            }
        }
        self.socket = socket
        socket.start()
    }

    /// Handles HTTP status rejection during WebSocket upgrade.
    private func refused(_ status: Int, attempt: Int, fresh: Bool) {
        log("http_error", ["status": status])
        if config.staticToken != nil { return finish(1, "gateway refused: HTTP \(status)") }
        switch status {
        // 401: token rejected (expired, rotated signing key, etc.). Refresh once; stop if the fresh token is also rejected.
        case 401: if fresh { finish(Exit.loginRefused, "the server rejected this sign-in") } else { connect(attempt, fresh: true) }
        // 403: token valid, but the account is not provisioned on the server
        case 403: finish(Exit.notProvisioned, "this account has not been set up on the server")
        // Other statuses (e.g., 502 while a server session restarts): retry with backoff
        default: retryLater(attempt, "HTTP \(status)")
        }
    }

    // MARK: - Inbound Server Frames

    private func onFrame(_ f: DeviceLink.Frame) {
        let c = (f["c"] as? NSNumber)?.intValue ?? 0
        switch f["t"] as? String {
        case "rpc":
            // Agent -> panel: one RPC line per frame
            host.line(f["line"] as? String ?? "")
        case "err":
            host.errorOutput(Data((f["data"] as? String ?? "").utf8))
        case "exit":
            let code = (f["code"] as? NSNumber)?.int32Value
            log("agent_exit", ["code": code.map { $0 as Any } ?? NSNull(), "link": link.stats.json, "dev": devStats.mapValues { ["n": $0.n, "ms": $0.ms] }])
            finish(code ?? 0)
        case "open":
            openConnection(c)
        case "data":
            onData(c, f["line"] as? String ?? "")
        case "close":
            if let entry = connections.removeValue(forKey: c) {
                entry.ended = true
                let fd = entry.fd
                if fd >= 0 { entry.writes.async { shutdown(fd, SHUT_WR) } }
            }
        default:
            break
        }
    }

    /// Server opened a channel to the panel: dial the local panel Unix socket and forward lines both ways.
    private func openConnection(_ c: Int) {
        let entry = PanelConnection()
        connections[c] = entry
        guard let panelSocket = config.panelSocket else { return }
        Thread.detachNewThread { [self] in
            let fd = Self.connectUnix(panelSocket)
            guard fd >= 0 else {
                // Failed to connect to local panel: report channel closed
                return queue.async { if self.connections[c] === entry { self.connections[c] = nil; self.link.send(["t": "close", "c": c]) } }
            }
            queue.sync {
                entry.fd = fd
                let waiting = entry.queue
                entry.queue = []
                let ended = entry.ended
                entry.writes.async {
                    for line in waiting { ChildProcess.writeAll(fd, Data((line + "\n").utf8)) }
                    if ended { shutdown(fd, SHUT_WR) }
                }
            }
            var splitter = LineSplitter()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                var lines: [String] = []
                splitter.feed(Data(buffer[0..<n])) { lines.append($0) }
                if !lines.isEmpty { queue.async { if !self.ended { for line in lines { self.link.send(["t": "data", "c": c, "line": self.withShot(entry, line)]) } } } }
            }
            queue.async {
                if self.connections[c] === entry {
                    self.connections[c] = nil
                    self.link.send(["t": "close", "c": c])
                }
                // Wait for queued writes to finish before closing so the FD cannot be reused mid-write
                entry.writes.async { close(fd) }
            }
        }
    }

    private static func connectUnix(_ path: String) -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return -1 }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if ok != 0 { close(fd); return -1 }
        return fd
    }

    /// Type-tagged request ID key for matching responses (distinguishes integer `1` from string `"1"`).
    private static func idKey(_ id: Any?) -> String? {
        switch id {
        case let s as String: return "s:\(s)"
        case let n as NSNumber: return "n:\(n)"
        default: return nil
        }
    }

    private func onData(_ c: Int, _ line: String) {
        guard let msg = DeviceLink.decode(line) else { return }
        let id = msg["id"]
        func reply(_ body: [String: Any]) {
            var m = body
            if let id { m["id"] = id }
            // Fallback error response if JSON encoding unexpectedly fails so the server does not hang
            let text = DeviceLink.encode(m) ?? DeviceLink.encode(["id": id ?? NSNull(), "error": ["message": "device client could not encode the result"]]) ?? "{}"
            link.send(["t": "data", "c": c, "line": text])
        }
        if let method = msg["method"] as? String, method.hasPrefix("dev_") {
            let params = msg["params"] as? [String: Any] ?? [:]
            let started = Date()
            methods.handle(method, params) { result in
                self.queue.async {
                    guard !self.ended else { return }
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    var stat = self.devStats[method] ?? (0, 0)
                    stat.n += 1
                    stat.ms += ms
                    self.devStats[method] = stat
                    var ok = true
                    var body: [String: Any]
                    switch result {
                    case .success(let value): body = ["result": value]
                    case .failure(let failure):
                        ok = false
                        body = ["error": ["message": failure.message]]
                    }
                    // Log metadata only (method, op, command prefix, path); omit payloads and outputs
                    var fields: [String: Any] = ["method": method, "ms": ms, "ok": ok]
                    if let op = params["op"] as? String { fields["op"] = op }
                    if let cmd = params["cmd"] as? String { fields["cmd"] = cmd } else if let command = params["command"] as? String, !command.isEmpty { fields["cmd"] = String(command.prefix(120)) }
                    if let path = params["path"] as? String { fields["path"] = path }
                    self.log("dev", fields)
                    reply(body)
                }
            }
            return
        }
        let entry = connections[c]
        if msg["method"] as? String == "shot", let entry, let key = Self.idKey(id) { entry.shots.insert(key) }
        guard config.panelSocket != nil, let entry else { return reply(["error": ["message": "这台设备没有面板（没有读屏和执行）"]]) }
        let fd = entry.fd
        if fd >= 0 { entry.writes.async { ChildProcess.writeAll(fd, Data((line + "\n").utf8)) } } else { entry.queue.append(line) }
    }

    /// Inlines base64 screenshot bytes alongside the local file path so the server can write its own temporary copy.
    private func withShot(_ entry: PanelConnection, _ line: String) -> String {
        guard !entry.shots.isEmpty, var m = DeviceLink.decode(line), let key = Self.idKey(m["id"]), entry.shots.remove(key) != nil else { return line }
        guard var result = m["result"] as? [String: Any], let path = result["path"] as? String, let data = FileManager.default.contents(atPath: path) else { return line }
        result["b64"] = data.base64EncodedString()
        m["result"] = result
        return DeviceLink.encode(m) ?? line
    }
}

extension ChildProcess {
    /// Writes all bytes of `data` to `fd` without closing it; stops silently if the peer closes.
    static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; break }
                offset += n
            }
        }
    }
}
