import Darwin
import Foundation

/// CLI controller for a running panel: `paulibot ctl [--home DIR] status | state | show | relaunch | quit | action NAME [JSON]`.
/// Used by local control scripts and automated tests.
///
/// How we locate the running panel: `panel.lock` records the PID that last acquired the lock.
/// The panel is considered running only if that process is alive, its executable is named `paulibot`,
/// and its local Unix socket file exists. We avoid probing the lock file directly because touching the lock
/// during panel startup could race and make the panel exit thinking another instance is already running.
enum PanelControl {
    /// Parses a PID from the lock file; rejects empty, non-numeric, or values < 2.
    static func parsePid(_ text: String) -> Int32? {
        guard let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return nil }
        return pid
    }

    /// Resolves an executable path to its enclosing `.app` bundle; returns nil for bare binaries (e.g., `.build/release/paulibot`).
    static func bundlePath(fromExecutable exe: String?) -> String? {
        guard let exe, let r = exe.range(of: "/Contents/MacOS/") else { return nil }
        let bundle = String(exe[..<r.lowerBound])
        return bundle.hasSuffix(".app") ? bundle : nil
    }

    /// Returns the executable path recorded by the kernel at exec time (sysctl KERN_PROCARGS2: 4-byte argc followed by the path).
    /// Avoids `proc_pidpath` as primary because replacing the `.app` during an update unlinks the old binary, causing `proc_pidpath` to fail.
    static func executablePath(_ pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        if sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 {
            var buffer = [UInt8](repeating: 0, count: size)
            if sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 {
                let body = buffer[4..<min(size, buffer.count)]
                if let end = body.firstIndex(of: 0), end > body.startIndex { return String(decoding: body[body.startIndex..<end], as: UTF8.self) }
            }
        }
        var path = [CChar](repeating: 0, count: 4096)   // PROC_PIDPATHINFO_MAXSIZE
        return proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : nil
    }

    /// Returns the running panel's PID, or nil if not running.
    static func runningPid(home: String) -> Int32? {
        guard let text = try? String(contentsOfFile: home + "/panel.lock", encoding: .utf8), let pid = parsePid(text) else { return nil }
        guard kill(pid, 0) == 0 else { return nil }   // Process exited: lock file holds a stale PID
        guard let exe = executablePath(pid), (exe as NSString).lastPathComponent == "paulibot" else { return nil }   // PID was reused by a different process
        guard FileManager.default.fileExists(atPath: "\(home)/helper-\(pid).sock") else { return nil }
        return pid
    }

    /// Sends a single JSON-RPC request over the panel's Unix socket and waits for the matching response ID (skipping broadcast events). Returns nil on timeout, connect failure, or EOF.
    static func request(socket path: String, method: String, params: [String: Any] = [:], timeout: TimeInterval = 3) -> [String: Any]? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return nil }
        let id = 7001
        guard var line = try? JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params] as [String: Any]) else { return nil }
        line.append(0x0A)
        let wrote = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard wrote == line.count else { return nil }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }   // Timed out or peer closed
            buffer.append(chunk, count: n)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let text = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let object = try? JSONSerialization.jsonObject(with: Data(text)) as? [String: Any], (object["id"] as? Int) == id { return object }
            }
        }
        return nil
    }

    /// Key-value lines printed by `status` for easy scripting: running, pid, exe, bundle, busy (1 = busy / 0 = idle / unknown), and version.
    static func status(home: String) -> [(String, String)] {
        guard let pid = runningPid(home: home) else { return [("running", "0")] }
        let exe = executablePath(pid)
        var out: [(String, String)] = [("running", "1"), ("pid", "\(pid)"), ("exe", exe ?? ""), ("bundle", bundlePath(fromExecutable: exe) ?? "")]
        let state = (request(socket: "\(home)/helper-\(pid).sock", method: "gui_status", timeout: 3)?["result"] as? [String: Any])
            ?? (request(socket: "\(home)/helper-\(pid).sock", method: "gui_state", timeout: 3)?["result"] as? [String: Any])
        if let busy = state?["busy"] as? Bool { out.append(("busy", busy ? "1" : "0")) } else { out.append(("busy", "unknown")) }
        out.append(("version", state?["version"] as? String ?? ""))
        return out
    }
}

/// Entry point for `paulibot ctl ...`. Exit codes: 0 = ok, 1 = panel not running or unresponsive, 2 = invalid usage.
func runControl(_ args: [String]) -> Int32 {
    var rest = Array(args.dropFirst())   // Drop "ctl"
    var cliHome: String? = nil
    if let i = rest.firstIndex(of: "--home"), i + 1 < rest.count {
        cliHome = rest[i + 1]
        rest.removeSubrange(i...(i + 1))
    }
    let home = BuildMode.current.resolveAgentHome(
        userHome: FileManager.default.homeDirectoryForCurrentUser.path,
        env: ProcessInfo.processInfo.environment,
        cliHome: cliHome
    )
    func fail(_ message: String, _ code: Int32 = 1) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return code
    }
    let usage = "usage: paulibot ctl [--home DIR] status | state | show | relaunch | quit | action NAME [JSON]"
    guard let sub = rest.first else { return fail(usage, 2) }
    if sub == "status" {
        for (key, value) in PanelControl.status(home: home) { print("\(key)=\(value)") }
        return 0
    }
    let method: String
    var params: [String: Any] = [:]
    switch sub {
    case "state":
        method = "gui_state"
    case "show", "relaunch", "quit":
        method = "gui_action"
        params = ["name": sub]
    case "action":
        guard rest.count >= 2 else { return fail(usage, 2) }
        method = "gui_action"
        params = ["name": rest[1]]
        if rest.count >= 3 {
            guard let data = rest[2].data(using: .utf8), let extra = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return fail("Argument must be a JSON object: \(rest[2])", 2) }
            params.merge(extra) { _, new in new }
        }
    default:
        return fail(usage, 2)
    }
    guard let pid = PanelControl.runningPid(home: home) else { return fail("Panel is not running (\(home))") }
    guard let reply = PanelControl.request(socket: "\(home)/helper-\(pid).sock", method: method, params: params, timeout: 5) else {
        // On quit/relaunch the panel may exit before sending a reply; treat process exit as success
        if sub == "quit" || sub == "relaunch" {
            for _ in 0..<60 {
                if kill(pid, 0) != 0 { print("ok"); return 0 }
                usleep(50_000)
            }
        }
        return fail("Panel did not respond (pid \(pid))")
    }
    if let error = reply["error"] as? [String: Any] { return fail("\(error["message"] ?? "error")") }
    if sub == "state", let result = reply["result"], let data = try? JSONSerialization.data(withJSONObject: result, options: [.withoutEscapingSlashes]) {
        print(String(decoding: data, as: UTF8.self))
    } else {
        print("ok")
    }
    return 0
}
