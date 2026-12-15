import Foundation

/// `dev_*` methods: executed locally by the device client (without going through the panel) when the server
/// runs commands, reads/writes files, or scans installed apps on this Mac.
/// All new device-side methods must be prefixed with `dev_` and routed in `handle`.
/// Result and error shapes follow the protocol contract and Node-style conventions (e.g., ENOENT / execFile fields).
final class DeviceMethods {
    struct Failure: Error { let message: String }
    typealias Params = [String: Any]
    typealias Completion = (Result<Any, Failure>) -> Void

    /// File operations run serially to preserve read-after-write ordering; commands run concurrently.
    private let files = DispatchQueue(label: "com.cybopal.paulibot.device.files")
    private let lock = NSLock()
    /// Active `dev_bash` commands indexed by ID (used by `dev_kill`).
    private var running: [String: ChildProcess] = [:]
    /// Environment and default working directory for spawned processes; nil inherits the current process (standalone `paulibot device`).
    /// When running in-process inside the panel, the panel supplies the login-shell environment and task working directory.
    private let environment: [String: String]?
    private let cwd: String?

    init(environment: [String: String]? = nil, cwd: String? = nil) {
        self.environment = environment
        self.cwd = cwd
    }

    /// Called when the device client stops (reconnect or sign-out): kills all active `dev_bash` process groups so none leak into the next session.
    func killAll() {
        let children = lock.withLock { Array(running.values) }
        for child in children { child.killGroup(SIGKILL) }
    }

    func handle(_ method: String, _ p: Params, completion: @escaping Completion) {
        switch method {
        case "dev_exec": exec(p, completion)
        case "dev_bash": bash(p, completion)
        case "dev_kill":
            let child = lock.withLock { running[Self.text(p["id"])] }
            child?.killGroup(SIGKILL)
            completion(.success(["killed": child != nil]))
        case "dev_fs":
            files.async { completion(Result { try self.fs(p) }.mapError { $0 as? Failure ?? Failure(message: "\($0)") }) }
        default: completion(.failure(Failure(message: "unknown device method \(method)")))
        }
    }

    /// Coerces a JSON value to string matching JS semantics (IDs may arrive as numbers).
    private static func text(_ value: Any?) -> String {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return "undefined"
        }
    }

    private static func milliseconds(_ value: Any?, default fallback: Double) -> Double { (value as? NSNumber)?.doubleValue ?? fallback }

    // MARK: - dev_exec: spawn a binary directly (no shell) with Node execFile-compatible results

    private func exec(_ p: Params, _ completion: @escaping Completion) {
        let cmd = Self.text(p["cmd"])
        let args = (p["args"] as? [Any] ?? []).map { Self.text($0) }
        let timeout = Self.milliseconds(p["timeout"], default: 30_000)
        let maxBuffer = Int(Self.milliseconds(p["maxBuffer"], default: 4 * 1024 * 1024))
        let child: ChildProcess
        do {
            child = try ChildProcess.spawn(cmd, args, cwd: p["cwd"] as? String ?? cwd, environment: environment, input: .pipe)
        } catch {
            let name = (error as? ChildProcess.SpawnError)?.name ?? "EIO"
            return completion(.success(["code": NSNull(), "stdout": "", "stderr": "", "error": "spawn \(cmd) \(name)"]))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            final class Collected { var data = Data() }
            let state = NSLock()
            let out = Collected(), err = Collected()
            var overflow: String?
            var timedOut = false
            // Cap captured output at maxBuffer; terminate the process if exceeded
            func collect(_ fd: Int32, into buffer: Collected, name: String) {
                ChildProcess.drain(fd) { chunk in
                    state.lock()
                    defer { state.unlock() }
                    let room = maxBuffer - buffer.data.count
                    if chunk.count <= room { buffer.data.append(contentsOf: chunk); return true }
                    buffer.data.append(contentsOf: chunk.prefix(max(0, room)))
                    if overflow == nil { overflow = name; child.kill(SIGTERM) }
                    return false
                }
            }
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) { collect(child.stdoutFD, into: out, name: "stdout") }
            DispatchQueue.global().async(group: group) { collect(child.stderrFD, into: err, name: "stderr") }
            let input = (p["input"] as? String).map { Data($0.utf8) } ?? Data()
            DispatchQueue.global().async { ChildProcess.feed(child.stdinFD, input) }
            let timer = DispatchWorkItem {
                state.withLock { timedOut = true }
                child.kill(SIGTERM)
            }
            if timeout > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + timeout / 1000, execute: timer) }
            let status = child.wait()
            timer.cancel()
            group.wait()
            let stdout = String(decoding: out.data, as: UTF8.self), stderr = String(decoding: err.data, as: UTF8.self)
            var result: [String: Any] = ["stdout": stdout, "stderr": stderr]
            let failedLine = "Command failed: \(([cmd] + args).joined(separator: " "))\n\(stderr)"
            if let overflow {
                result["code"] = NSNull()
                result["error"] = "\(overflow) maxBuffer length exceeded"
            } else if timedOut {
                result["code"] = NSNull()
                result["error"] = failedLine
                result["timedOut"] = true
            } else if let code = status.code {
                result["code"] = Int(code)
            } else {
                result["code"] = NSNull()
                result["error"] = failedLine
            }
            completion(.success(result))
        }
    }

    // MARK: - dev_bash: execute a shell command

    private func bash(_ p: Params, _ completion: @escaping Completion) {
        let id = Self.text(p["id"])
        let timeout = Self.milliseconds(p["timeout"], default: 120_000)
        let child: ChildProcess
        do {
            // Dedicated session so timeouts/stops kill background descendants too; merge stdout and stderr in write order
            child = try ChildProcess.spawn("/bin/bash", ["-c", Self.text(p["command"])], cwd: p["cwd"] as? String ?? cwd, environment: environment, mergeOutput: true, newSession: true, searchPath: false)
        } catch {
            let name = (error as? ChildProcess.SpawnError)?.name ?? "EIO"
            return completion(.success(["code": NSNull(), "output": "spawn /bin/bash \(name)", "timedOut": false]))
        }
        lock.withLock { running[id] = child }
        DispatchQueue.global(qos: .userInitiated).async {
            let state = NSLock()
            var timedOut = false
            let timer = DispatchWorkItem {
                state.withLock { timedOut = true }
                child.killGroup(SIGKILL)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout / 1000, execute: timer)
            var out = Data()
            // Cap captured output at ~4 MB (drop excess bytes while letting the command finish)
            ChildProcess.drain(child.stdoutFD) { chunk in
                if out.count < 4_000_000 { out.append(contentsOf: chunk) }
                return true
            }
            let status = child.wait()
            timer.cancel()
            self.lock.withLock { if self.running[id] === child { self.running[id] = nil } }
            // Report signal termination (timeout/stop) as exit code 137, matching shell convention
            let code: Any
            if let exit = status.code { code = Int(exit) } else if status.signal != nil { code = 128 + 9 } else { code = NSNull() }
            completion(.success(["code": code, "output": String(decoding: out, as: UTF8.self), "timedOut": state.withLock { timedOut }]))
        }
    }

    // MARK: - dev_fs: filesystem operations

    private func fs(_ p: Params) throws -> Any {
        let op = Self.text(p["op"])
        var path = p["path"] as? String ?? ""
        // Resolve relative paths against the task working directory (the panel process's own CWD differs when in-process)
        if let cwd, !path.isEmpty, !path.hasPrefix("/") { path = "\(cwd)/\(path)" }
        switch op {
        case "read":
            return ["b64": try Self.readFile(path).base64EncodedString()]
        case "write":
            guard let data = Data(base64Encoded: p["b64"] as? String ?? "", options: .ignoreUnknownCharacters) else { throw Failure(message: "bad base64") }
            try Self.makeDirectories((path as NSString).deletingLastPathComponent)
            try Self.writeFile(path, data)
            return ["ok": true]
        case "mkdir":
            try Self.makeDirectories(path)
            return ["ok": true]
        case "access":
            let mode = p["mode"] as? String == "rw" ? R_OK | W_OK : R_OK
            guard access(path, mode) == 0 else { throw Self.failure(errno, "access", path) }
            return ["ok": true]
        case "mime":
            let mime = ChildProcess.output("/usr/bin/file", ["--mime-type", "-b", path]).trimmingCharacters(in: .whitespacesAndNewlines)
            return ["mime": ["image/jpeg", "image/png", "image/gif", "image/webp"].contains(mime) ? mime as Any : NSNull()]
        case "paths":
            return Self.pathFacts(real: p["real"] as? [Any] ?? [], read: p["read"] as? [Any] ?? [], maxBytes: p["maxBytes"])
        case "apps":
            return ["names": Self.scanApps((p["dirs"] as? [Any] ?? []).compactMap { $0 as? String }),
                    "bundles": Self.appBundles((p["nameDirs"] as? [Any] ?? []).compactMap { $0 as? String })]
        case "plists":
            return ["plists": Self.readPlists(paths: (p["paths"] as? [Any] ?? []).compactMap { $0 as? String }, keys: (p["keys"] as? [Any] ?? []).compactMap { $0 as? String },
                                              langs: (p["langs"] as? [Any] ?? []).compactMap { $0 as? String })]
        default:
            throw Failure(message: "unknown fs op \(op)")
        }
    }

    /// Formats errors in Node style: `ENOENT: no such file or directory, open '/x'`.
    private static func failure(_ code: Int32, _ call: String, _ path: String? = nil) -> Failure {
        Failure(message: "\(Errno.name(code)): \(Errno.text(code)), \(call)\(path.map { " '\($0)'" } ?? "")")
    }

    static func readFile(_ path: String) throws -> Data {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw failure(errno, "open", path) }
        defer { close(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; throw failure(errno, "read") }
            if n == 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }

    /// Writes in place (open, truncate, write) rather than temp-file + rename so symlinks and original permissions are preserved.
    static func writeFile(_ path: String, _ data: Data) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o666)
        guard fd >= 0 else { throw failure(errno, "open", path) }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; throw failure(errno, "write") }
                offset += n
            }
        }
    }

    /// Recursively creates directories; succeeds if the path already exists as a directory.
    static func makeDirectories(_ path: String) throws {
        if mkdir(path, 0o777) == 0 { return }
        let code = errno
        var st = stat()
        switch code {
        case EEXIST, EISDIR:
            if stat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR { return }
            throw failure(EEXIST, "mkdir", path)
        case ENOENT:
            let parent = (path as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != path else { throw failure(code, "mkdir", path) }
            try makeDirectories(parent)
            if mkdir(path, 0o777) != 0, errno != EEXIST { throw failure(errno, "mkdir", path) }
        default:
            throw failure(code, "mkdir", path)
        }
    }

    // MARK: - Path Inspection for Server Risk Checks

    /// Resolves symlink targets, reads script previews, and locates the system temp directory.
    /// Entries that cannot be resolved or read are omitted so the server treats them conservatively as risky.
    static func pathFacts(real: [Any], read: [Any], maxBytes: Any?) -> [String: Any] {
        let wanted = (maxBytes as? NSNumber)?.intValue ?? 0
        let limit = max(1, min(wanted == 0 ? 65536 : wanted, 1 << 20))
        var out: [String: Any] = [:]
        var tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp"
        if tmp.count > 1, tmp.hasSuffix("/") { tmp.removeLast() }
        if let t = realOf(tmp) { out["tmp"] = t }
        var reals: [String: String] = [:], texts: [String: String] = [:]
        var cut: [String] = []
        for case let f as String in real where f.hasPrefix("/") {
            if let r = realOf(f) { reals[f] = r }
        }
        for case let f as String in read where f.hasPrefix("/") {
            var st = stat()
            guard stat(f, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { continue }
            let fd = open(f, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var buffer = [UInt8](repeating: 0, count: min(limit, Int(st.st_size)))
            let n = buffer.isEmpty ? 0 : pread(fd, &buffer, buffer.count, 0)
            guard n >= 0 else { continue }
            texts[f] = String(decoding: buffer[0..<n], as: UTF8.self)
            if Int(st.st_size) > limit { cut.append(f) }
        }
        out["real"] = reals
        out["text"] = texts
        out["cut"] = cut
        return out
    }

    /// Lexically normalizes a path without touching the filesystem (collapses `.`, `..`, and duplicate slashes).
    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." { _ = parts.popLast(); continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Resolves symlinks to a canonical path; if the leaf does not yet exist, resolves its deepest existing ancestor.
    /// Uses `lstat` so a dangling symlink counts as existing (writing through it redirects elsewhere) and fails `realpath`, returning nil.
    static func realOf(_ absolute: String) -> String? {
        var path = normalize(absolute)
        var rest: [String] = []
        var st = stat()
        while path != "/", lstat(path, &st) != 0 {
            rest.insert((path as NSString).lastPathComponent, at: 0)
            path = (path as NSString).deletingLastPathComponent
        }
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return normalize(([String(cString: resolved)] + rest).joined(separator: "/"))
    }

    // MARK: - Installed Apps

    private static func entries(_ dir: String) -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: dir) }

    static func scanApps(_ dirs: [String]) -> [String] {
        var names = Set<String>()
        for dir in dirs {
            for e in entries(dir) ?? [] where !e.hasPrefix(".") {
                if e.hasSuffix(".app") { names.insert(String(e.dropLast(4))); continue }
                if e == "Utilities" { continue }
                for sub in entries("\(dir)/\(e)") ?? [] where sub.hasSuffix(".app") { names.insert(String(sub.dropLast(4))) }
            }
        }
        // Sort deterministically independent of system locale (Latin before CJK)
        let locale = Locale(identifier: "en_US")
        return names.sorted { $0.compare($1, locale: locale) == .orderedAscending }
    }

    static func appBundles(_ dirs: [String]) -> [[String: Any]] {
        var found: [String] = []
        for dir in dirs {
            for e in entries(dir) ?? [] where !e.hasPrefix(".") {
                if e.hasSuffix(".app") { found.append("\(dir)/\(e)") } else if e != "Utilities", !dir.hasPrefix("/System") {
                    for sub in entries("\(dir)/\(e)") ?? [] where sub.hasSuffix(".app") { found.append("\(dir)/\(e)/\(sub)") }
                }
            }
        }
        return found.compactMap { path in
            var st = stat()
            guard stat("\(path)/Contents/Info.plist", &st) == 0 else { return nil }
            return ["path": path, "mtime": Double(st.st_mtimespec.tv_sec) * 1000 + Double(st.st_mtimespec.tv_nsec) / 1_000_000]
        }
    }

    /// Reads a batch of plists concurrently via `plutil`, keeping only `keys` (and nested `keys` under each language table in `langs`).
    /// Missing or unreadable files are omitted; replaces per-app round trips when collecting localized app names.
    static func readPlists(paths: [String], keys: [String], langs: [String]) -> [String: Any] {
        let pick = { (o: [String: Any]) -> [String: Any] in o.filter { keys.contains($0.key) } }
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        var out: [String: Any] = [:]
        let lock = NSLock()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        for file in existing {
            queue.addOperation {
                let json = ChildProcess.output("/usr/bin/plutil", ["-convert", "json", "-o", "-", file], timeout: 4)
                guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
                var picked = pick(object)
                for lang in langs {
                    if let table = object[lang] as? [String: Any] { picked[lang] = pick(table) } else if object[lang] is [Any] { picked[lang] = [String: Any]() }
                }
                lock.withLock { out[file] = picked }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return out
    }
}
