import Foundation

/// Spawns child processes on this Mac for the server (`dev_exec`, `dev_bash`, and system helpers like `file`/`plutil`).
/// Uses `posix_spawn` instead of `Foundation.Process` for PATH lookup, isolated process groups (so timeouts/stops kill
/// background descendants), and exact `errno` reporting (e.g., ENOENT).
final class ChildProcess {
    let pid: pid_t
    /// Parent-side pipe descriptors for child stdin, stdout, and stderr (-1 if not piped).
    let stdinFD: Int32
    let stdoutFD: Int32
    let stderrFD: Int32

    private init(pid: pid_t, stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32) {
        self.pid = pid
        self.stdinFD = stdinFD
        self.stdoutFD = stdoutFD
        self.stderrFD = stderrFD
    }

    struct SpawnError: Error {
        let code: Int32
        /// POSIX errno name (e.g., ENOENT, EACCES).
        var name: String { Errno.name(code) }
    }

    enum Input {
        /// Redirects child stdin to /dev/null.
        case null
        /// Connects child stdin to a writable parent pipe.
        case pipe
    }

    /// Spawns a child process.
    /// - searchPath: searches `PATH` when `program` contains no `/`.
    /// - mergeOutput: combines stdout and stderr onto a single pipe in write order (`stderrFD` is -1).
    /// - newSession: places the child in its own session and process group so `kill(-pid)` terminates descendants too.
    /// - environment: child environment (nil inherits current process). Required in-process in the panel because
    ///   Finder-launched apps lack login-shell `PATH` (e.g., Homebrew binaries).
    static func spawn(_ program: String, _ arguments: [String], cwd: String? = nil, environment: [String: String]? = nil, input: Input = .null, mergeOutput: Bool = false,
                      newSession: Bool = false, searchPath: Bool = true) throws -> ChildProcess {
        var fds: [Int32] = []   // Tracked for cleanup on failure
        func makePipe() throws -> (read: Int32, write: Int32) {
            var p: [Int32] = [-1, -1]
            guard pipe(&p) == 0 else { throw SpawnError(code: errno) }
            fds += p
            return (p[0], p[1])
        }
        do {
            let inPipe = input == .pipe ? try makePipe() : nil
            let outPipe = try makePipe()
            let errPipe = mergeOutput ? nil : try makePipe()

            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            if let inPipe { posix_spawn_file_actions_adddup2(&actions, inPipe.read, 0) } else { posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) }
            posix_spawn_file_actions_adddup2(&actions, outPipe.write, 1)
            posix_spawn_file_actions_adddup2(&actions, errPipe?.write ?? outPipe.write, 2)
            if let cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd) }

            var attr: posix_spawnattr_t?
            posix_spawnattr_init(&attr)
            defer { posix_spawnattr_destroy(&attr) }
            // CLOEXEC_DEFAULT: inherit only FDs 0, 1, 2 so concurrent children cannot hold open each other's pipes and block EOF
            var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
            if newSession { flags |= POSIX_SPAWN_SETSID }
            posix_spawnattr_setflags(&attr, Int16(flags))
            // Reset signals to default (device client ignores SIGPIPE, but child pipelines like `yes | head` depend on it)
            var all = sigset_t(), none = sigset_t()
            sigfillset(&all)
            sigemptyset(&none)
            posix_spawnattr_setsigdefault(&attr, &all)
            posix_spawnattr_setsigmask(&attr, &none)

            var argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) }
            argv.append(nil)
            defer { for p in argv { free(p) } }
            var pid: pid_t = 0
            // Child environment: use provided env (panel includes login-shell PATH) or inherit current process.
            // Because posix_spawnp searches the parent's PATH rather than envp, resolve PATH manually when custom env is given.
            var envp: [UnsafeMutablePointer<CChar>?] = (environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") }
            envp.append(nil)
            defer { for p in envp { free(p) } }
            var executable = program, search = searchPath
            if searchPath, let environment, !program.contains("/") {
                switch lookup(program, path: environment["PATH"] ?? "/usr/bin:/bin") {
                case .success(let found): executable = found
                case .failure(let error): throw error
                }
                search = false
            }
            let rc = search ? posix_spawnp(&pid, executable, &actions, &attr, argv, envp) : posix_spawn(&pid, executable, &actions, &attr, argv, envp)
            guard rc == 0 else { throw SpawnError(code: rc) }
            // Close child-side pipe ends in the parent
            if let inPipe { close(inPipe.read) }
            close(outPipe.write)
            if let errPipe { close(errPipe.write) }
            return ChildProcess(pid: pid, stdinFD: inPipe?.write ?? -1, stdoutFD: outPipe.read, stderrFD: errPipe?.read ?? -1)
        } catch {
            for fd in fds { close(fd) }
            throw error
        }
    }

    /// Searches `path` for the first executable regular file matching `program` (matching `posix_spawnp` behavior).
    /// Returns ENOENT if absent, or EACCES if matching files exist but none are executable.
    static func lookup(_ program: String, path: String) -> Result<String, SpawnError> {
        guard !program.isEmpty else { return .failure(SpawnError(code: ENOENT)) }
        var denied = false
        for dir in path.split(separator: ":", omittingEmptySubsequences: false) {
            // Empty PATH entry means current directory (matching shell behavior)
            let candidate = dir.isEmpty ? "./\(program)" : "\(dir)/\(program)"
            var st = stat()
            guard stat(candidate, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { continue }
            if access(candidate, X_OK) == 0 { return .success(candidate) }
            denied = true
        }
        return .failure(SpawnError(code: denied ? EACCES : ENOENT))
    }

    /// Waits for exit; returns exit code, or nil with the terminating signal.
    func wait() -> (code: Int32?, signal: Int32?) {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 { if errno != EINTR { return (nil, nil) } }
        let sig = status & 0x7f
        return sig == 0 ? ((status >> 8) & 0xff, nil) : (nil, sig)
    }

    func kill(_ signal: Int32 = SIGTERM) { Darwin.kill(pid, signal) }
    /// Signals the entire process group (requires `newSession: true`).
    func killGroup(_ signal: Int32 = SIGKILL) { Darwin.kill(-pid, signal) }

    /// Reads `fd` until EOF, passing chunks to `onChunk` (returning false discards further data) and closing `fd`.
    static func drain(_ fd: Int32, onChunk: (UnsafeRawBufferPointer) -> Bool) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var wanted = true
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; break }
            if n == 0 { break }
            if wanted { wanted = buffer.withUnsafeBytes { onChunk(UnsafeRawBufferPointer(rebasing: $0[0..<n])) } }
        }
        close(fd)
    }

    /// Writes all bytes of `data` to `fd` and closes it (ignoring broken pipe if the reader stops).
    static func feed(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; break }
                offset += n
            }
        }
        close(fd)
    }

    /// Runs a short-lived utility and returns stdout, or an empty string on spawn failure, timeout, or non-zero exit.
    /// Used for local system queries (`defaults`, `plutil`, `mdfind`, `file`).
    static func output(_ program: String, _ arguments: [String], timeout: TimeInterval = 2) -> String {
        guard let child = try? spawn(program, arguments) else { return "" }
        var out = Data()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { drain(child.stdoutFD) { out.append(contentsOf: $0); return true } }
        DispatchQueue.global().async(group: group) { drain(child.stderrFD) { _ in true } }
        var timedOut = false
        let timer = DispatchWorkItem { timedOut = true; child.kill(SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let status = child.wait()
        timer.cancel()
        group.wait()
        return !timedOut && status.code == 0 ? String(decoding: out, as: UTF8.self) : ""
    }
}

/// POSIX errno names and descriptions matching Node (libuv) conventions so server-facing error strings remain consistent.
enum Errno {
    private static let table: [Int32: (String, String)] = [
        EPERM: ("EPERM", "operation not permitted"), ENOENT: ("ENOENT", "no such file or directory"), EIO: ("EIO", "i/o error"),
        E2BIG: ("E2BIG", "argument list too long"), EBADF: ("EBADF", "bad file descriptor"), EAGAIN: ("EAGAIN", "resource temporarily unavailable"),
        ENOMEM: ("ENOMEM", "not enough memory"), EACCES: ("EACCES", "permission denied"), EBUSY: ("EBUSY", "resource busy or locked"),
        EEXIST: ("EEXIST", "file already exists"), EXDEV: ("EXDEV", "cross-device link not permitted"), ENOTDIR: ("ENOTDIR", "not a directory"),
        EISDIR: ("EISDIR", "illegal operation on a directory"), EINVAL: ("EINVAL", "invalid argument"), ENFILE: ("ENFILE", "file table overflow"),
        EMFILE: ("EMFILE", "too many open files"), ETXTBSY: ("ETXTBSY", "text file is busy"), EFBIG: ("EFBIG", "file too large"),
        ENOSPC: ("ENOSPC", "no space left on device"), EROFS: ("EROFS", "read-only file system"), EMLINK: ("EMLINK", "too many links"),
        EPIPE: ("EPIPE", "broken pipe"), ENAMETOOLONG: ("ENAMETOOLONG", "name too long"), ENOTEMPTY: ("ENOTEMPTY", "directory not empty"),
        ELOOP: ("ELOOP", "too many symbolic links encountered"), EDQUOT: ("EDQUOT", "disk quota exceeded"), ENOTSUP: ("ENOTSUP", "operation not supported on socket"),
        ENOEXEC: ("ENOEXEC", "exec format error"), ECONNREFUSED: ("ECONNREFUSED", "connection refused"), ECONNRESET: ("ECONNRESET", "connection reset by peer"),
        ETIMEDOUT: ("ETIMEDOUT", "connection timed out"), EHOSTUNREACH: ("EHOSTUNREACH", "host is unreachable"), ENETUNREACH: ("ENETUNREACH", "network is unreachable"),
        ENETDOWN: ("ENETDOWN", "network is down"), EADDRNOTAVAIL: ("EADDRNOTAVAIL", "address not available"), ECONNABORTED: ("ECONNABORTED", "software caused connection abort"),
    ]

    static func name(_ code: Int32) -> String { table[code]?.0 ?? "E\(code)" }
    static func text(_ code: Int32) -> String { table[code]?.1 ?? String(cString: strerror(code)).lowercased() }
}
