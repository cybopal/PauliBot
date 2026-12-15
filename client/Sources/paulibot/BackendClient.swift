import Foundation

/// Panel-side handle to the server connection: sends line-delimited JSON commands, matches responses by ID,
/// and forwards incoming records to the panel.
/// The connection itself is driven by DeviceClient (DeviceClient.swift) running in-process: we instantiate it
/// and wire its callbacks directly rather than spawning a child process (preserving the same JSON-line protocol).
/// Reconnecting shuts down the current DeviceClient and constructs a fresh one (each instance connects once).
///
/// Shutdown and replacement **never wait on the old DeviceClient to cooperate**: as soon as `stop` or `start`
/// is called, the old instance is released, its pending commands immediately fail, and any late exit or messages
/// from it are ignored so a stalled old client can neither block the panel nor masquerade as the new connection failing.
/// Consequently, `onExit` fires only when the *current* DeviceClient terminates on its own (server closed, session expired, unreachable, etc.).
final class BackendClient: @unchecked Sendable {
    var onRecord: (([String: Any]) -> Void)?
    /// For testing only (`paulibot wire-samples`): when set, bypasses DeviceClient and passes each ID-tagged
    /// command directly to this hook, treating a non-nil return value as the response. Always nil in production.
    var loopback: (([String: Any]) -> [String: Any]?)?
    /// Reports whether the current DeviceClient's server link is up (`true`) or temporarily down and reconnecting (`false`), for UI status display.
    var onLink: ((Bool) -> Void)?
    /// Called when the current DeviceClient exits on its own (not stopped by the panel), with its exit code (documented in DeviceClient.swift; decoded by BackendExit in Account.swift).
    var onExit: ((Int32) -> Void)?
    /// Active DeviceClient instance, or nil when stopped/unstarted. Protected by `lock` because quit-time `terminateNow`/`isRunning` are called across threads.
    private var device: DeviceClient?
    /// Identity token for the current DeviceClient (see `Made`).
    private var made: Made?
    /// Set once `stop` is requested so subsequent sends fail immediately.
    private var stopping = false
    private var pending: [String: ([String: Any]) -> Void] = [:]
    private var counter = 0
    private let lock = NSLock()

    /// Whether the DeviceClient is still active. Safe from any thread (used while the main thread blocks briefly during app quit).
    var isRunning: Bool { lock.withLock { device }?.isRunning ?? false }

    /// Creates a DeviceClient and starts connecting. `environment` supplies its configuration variables as well as the
    /// environment inherited by commands it runs on behalf of the server; `cwd` is the task working directory.
    /// Throws if configuration is invalid (missing variables or unreadable token file).
    func start(environment: [String: String], cwd: String, stderrLog: String) throws {
        // Return errors when writing to a closed socket instead of terminating the process via SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        let config = try DeviceClient.Config(environment: environment, cwd: cwd, inProcess: true)
        let log = Self.appendingLog(stderrLog)
        // If a previous instance is still around (reconnecting before graceful exit or stalled), release and terminate it immediately.
        release()?.terminate()
        // Tag callbacks with `made` so late events from a previous client cannot affect the new one; `Made` does not retain `client` (avoids retain cycles).
        let made = Made()
        let client = DeviceClient(config: config, host: DeviceClient.Host(
            line: { [weak self] line in self?.consume(line, from: made) },
            errorOutput: { data in try? log?.write(contentsOf: data) },
            ended: { [weak self] code, message in
                if let message { try? log?.write(contentsOf: Data("\(message)\n".utf8)) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Already released (stopped or replaced by the panel): ignore its exit and do not touch the new client's pending requests.
                    let current = self.lock.withLock { () -> Bool in
                        guard self.made === made, !made.released else { return false }
                        self.device = nil
                        self.made = nil
                        return true
                    }
                    guard current else { return }
                    self.failPending(L("backend.error.connection_ended"))
                    self.onExit?(code)
                }
            },
            linkChanged: { [weak self] up in
                DispatchQueue.main.async {
                    guard let self, self.lock.withLock({ self.made === made && !made.released }) else { return }
                    self.onLink?(up)
                }
            }))
        lock.withLock {
            device = client
            self.made = made
            stopping = false
        }
        client.start()
    }

    /// Identity token for a single DeviceClient instance so callbacks can tell whether it is still current or already released.
    private final class Made: @unchecked Sendable {
        /// Marked true once the panel releases this instance (read/written under BackendClient's lock).
        var released = false
    }

    /// Releases the current DeviceClient and drains its pending completions, returning the client (if any) for the caller to shut down or terminate.
    private func release() -> DeviceClient? {
        let (client, waiting) = lock.withLock {
            made?.released = true
            stopping = true
            let all = pending
            pending.removeAll()
            return (device, all)
        }
        // Fail only the released client's pending callbacks asynchronously so the caller finishes first without touching a new client's pending map.
        if !waiting.isEmpty {
            DispatchQueue.main.async {
                for (_, cb) in waiting { cb(["type": "response", "success": false, "error": L("backend.error.connection_ended")]) }
            }
        }
        return client
    }

    /// Handles one JSON line from the DeviceClient: routes responses by ID and forwards other records to `onRecord`.
    private func consume(_ line: String, from made: Made) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        DispatchQueue.main.async { [weak self] in
            // Re-check ownership on the main queue: the connection may have been stopped or replaced while this dispatch was queued.
            guard let self, self.lock.withLock({ self.made === made && !made.released }) else { return }
            if obj["type"] as? String == "response", let id = obj["id"] as? String {
                let cb = self.lock.withLock { self.pending.removeValue(forKey: id) }
                cb?(obj)
            } else {
                self.onRecord?(obj)
            }
        }
    }

    /// Sends a command and matches its response by ID when `completion` is provided. Delivers `{"success": false}` if disconnected or stopping; never throws.
    func send(_ command: [String: Any], completion: (([String: Any]) -> Void)? = nil) {
        var cmd = command
        var id: String?
        if let completion {
            lock.lock()
            counter += 1
            id = "gui-\(counter)"
            pending[id!] = completion
            lock.unlock()
            cmd["id"] = id
        }
        if let loopback {
            let reply = loopback(cmd)
            if let id, let reply {
                let cb = lock.withLock { pending.removeValue(forKey: id) }
                if let cb { DispatchQueue.main.async { cb(reply) } }
            }
            return
        }
        let fail = { (why: String) in
            guard let id else { return }
            let cb = self.lock.withLock { self.pending.removeValue(forKey: id) }
            if let cb { DispatchQueue.main.async { cb(["type": "response", "success": false, "error": why]) } }
        }
        let target = lock.withLock { stopping ? nil : device }
        guard let target, target.isRunning else { return fail(L("backend.error.not_connected")) }
        guard let data = try? JSONSerialization.data(withJSONObject: cmd, options: [.withoutEscapingSlashes]) else { return fail(L("backend.error.encode_failed")) }
        target.send(lines: [String(decoding: data, as: UTF8.self)])
    }

    /// Fails all pending commands when the DeviceClient exits so the UI never waits indefinitely.
    private func failPending(_ why: String) {
        let all = lock.withLock { () -> [String: ([String: Any]) -> Void] in
            let all = pending
            pending.removeAll()
            return all
        }
        for (_, cb) in all { cb(["type": "response", "success": false, "error": why]) }
    }

    /// Opens a log file for appending (preserving output across reconnects), rotating to `.1` once it exceeds 2 MB.
    static func appendingLog(_ path: String) -> FileHandle? {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int, size > 2_000_000 {
            try? fm.removeItem(atPath: path + ".1")
            try? fm.moveItem(atPath: path, toPath: path + ".1")
        }
        if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
        guard let h = FileHandle(forWritingAtPath: path) else { return nil }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data("\n=== Connecting \(Date()) ===\n".utf8))
        return h
    }

    /// Immediately disconnects the active DeviceClient (called during app quit; safe from any thread).
    func terminateNow() {
        lock.withLock { device }?.terminate()
    }

    /// Gracefully shuts down the connection: notifies the server and closes after `grace` seconds.
    /// The panel releases it immediately so subsequent and pending commands fail, `onExit` will not fire,
    /// and a stalled shutdown cannot block starting a new connection.
    func stop(grace: Double = 3) {
        guard let target = release() else { return }
        target.shutDown(after: grace)
    }
}
