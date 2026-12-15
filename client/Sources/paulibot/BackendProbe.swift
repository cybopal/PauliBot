import Foundation

#if !PAULIBOT_RELEASE_PACKAGE
/// Excluded from user-facing packages (stripped when compiled with `PAULIBOT_RELEASE_PACKAGE`).
/// `paulibot backend-probe`: **for automated tests only**. Drives BackendClient headlessly the same way the panel does:
/// creates an in-process DeviceClient, sends commands, receives responses/records, and reconnects by replacing instances.
/// Verifies the in-process DeviceClient and account path: process stays alive after DeviceClient exits, child commands
/// inherit the supplied environment and working directory (not this process's), and reconnecting swaps instances cleanly.
/// One JSON request per line on stdin:
///   {"op":"start","env":{...},"cwd":"...","log":"..."}   creates and starts a DeviceClient with the given environment
///   {"op":"send","command":{...},"tag":...}              sends a command; waits for response when `tag` is set (`{"event":"response","tag":...,"response":{...}}`)
///   {"op":"stop","grace":0.3}   {"op":"terminate"}   {"op":"running","tag":...}
///   {"op":"account","command":"login"|"logout"|"status","home":"...","server":"...","input":{"email":...,"password":...},"tag":...}
///                                                        runs AccountService in-process like the panel (without spawning `paulibot auth`)
/// One JSON event per line on stdout: `{"event":"started"|"start_failed"}`, `{"event":"record","record":{...}}`, `{"event":"exit","code":N}`,
///   `{"event":"running","tag":...,"value":true|false}`, `{"event":"account","tag":...,"result":{...}}`, `{"event":"link","up":true|false}`.
enum BackendProbe {
    static func main() -> Never {
        let backend = BackendClient()
        let output = DispatchQueue(label: "com.cybopal.paulibot.probe.stdout")
        let emit = { (object: [String: Any]) in
            guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
            data.append(0x0A)
            output.async { ChildProcess.writeAll(STDOUT_FILENO, data) }
        }
        backend.onRecord = { emit(["event": "record", "record": $0]) }
        backend.onExit = { emit(["event": "exit", "code": Int($0)]) }
        backend.onLink = { emit(["event": "link", "up": $0]) }
        let handle = { (line: String) in
            guard let m = DeviceLink.decode(line) else { return }
            switch m["op"] as? String {
            case "start":
                do {
                    try backend.start(environment: m["env"] as? [String: String] ?? [:], cwd: m["cwd"] as? String ?? "/", stderrLog: m["log"] as? String ?? "/dev/null")
                    emit(["event": "started"])
                } catch {
                    emit(["event": "start_failed", "code": Int((error as? DeviceClient.Config.Problem)?.code ?? -1)])
                }
            case "send":
                let command = m["command"] as? [String: Any] ?? [:]
                if let tag = m["tag"] { backend.send(command) { emit(["event": "response", "tag": tag, "response": $0]) } } else { backend.send(command) }
            case "stop": backend.stop(grace: (m["grace"] as? NSNumber)?.doubleValue ?? 0.3)
            case "terminate": backend.terminateNow()
            case "running": emit(["event": "running", "tag": m["tag"] ?? NSNull(), "value": backend.isRunning])
            case "account":
                let tag = m["tag"] ?? NSNull()
                AccountService.run(m["command"] as? String ?? "", agentHome: m["home"] as? String ?? "", origin: m["server"] as? String ?? "", input: m["input"] as? [String: String]) { result in
                    emit(["event": "account", "tag": tag, "result": result])
                }
            default: break
            }
        }
        Thread.detachNewThread {
            var splitter = LineSplitter()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(STDIN_FILENO, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                var lines: [String] = []
                splitter.feed(Data(buffer[0..<n])) { lines.append($0) }
                // Match the panel: drive BackendClient from the main thread.
                DispatchQueue.main.async { for line in lines { handle(line) } }
            }
            output.sync {}
            exit(0)
        }
        // Run the main RunLoop on the main thread (like NSApplication in the panel) rather than dispatchMain(),
        // which parks the main thread and runs main-queue blocks on worker threads, causing MainActor.assumeIsolated
        // in AccountService to crash on newer Swift runtimes.
        while true { RunLoop.main.run() }
    }
}
#endif
