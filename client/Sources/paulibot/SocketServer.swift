import Foundation

/// Local Unix domain socket server for panel mode: forwards screen reading, action execution, and panel status updates (newline-delimited JSON).
/// Panel buttons (such as Stop and Continue) broadcast `{"event","data"}` messages to connected clients.
final class SocketServer {
    let path: String
    private let mode: BuildMode
    private let handler: (String, Any?) throws -> Any
    private var listenFD: Int32 = -1
    private var clients = Set<Int32>()
    private let lock = NSLock()
    private let writeLock = NSLock()
    private let work = DispatchQueue(label: "com.cybopal.paulibot.socket.work")
    private let fast = DispatchQueue(label: "com.cybopal.paulibot.socket.fast", attributes: .concurrent)
    /// Fast-path methods dispatched concurrently without queueing behind screen observation (status updates, highlights, queries).
    static let fastMethods: Set<String> = ["hud", "event", "hello", "modifiers", "frontmost", "hud_buttons", "configure", "gui_input", "gui_action", "gui_state", "gui_status"]

    init(path: String, mode: BuildMode = .current, handler: @escaping (String, Any?) throws -> Any) {
        self.path = path
        self.mode = mode
        self.handler = handler
    }

    /// Queries the peer PID via macOS `LOCAL_PEERPID` to verify same-process callers; fails closed (treats peer as external) on error.
    private static func isSelfPeer(_ fd: Int32) -> Bool {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        let rc = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len)
        guard rc == 0, pid > 0 else { return false }
        return pid == getpid()
    }

    func start() throws {
        signal(SIGPIPE, SIG_IGN)
        unlink(path)
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw ActError.message("socket() failed") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw ActError.message("socket path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw ActError.message("bind() failed: \(String(cString: strerror(errno)))") }
        chmod(path, 0o600)
        guard listen(listenFD, 8) == 0 else { throw ActError.message("listen() failed") }
        Thread.detachNewThread { [self] in
            while true {
                let fd = accept(listenFD, nil, nil)
                if fd < 0 { if errno == EINTR { continue }; break }
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                let peerIsSelf = Self.isSelfPeer(fd)
                lock.lock(); clients.insert(fd); lock.unlock()
                Thread.detachNewThread { self.serve(fd, peerIsSelf: peerIsSelf) }
            }
        }
    }

    private func serve(_ fd: Int32, peerIsSelf: Bool) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                dispatch(Data(line), fd, peerIsSelf: peerIsSelf)
            }
        }
        lock.lock(); clients.remove(fd); lock.unlock()
        close(fd)
    }

    private func dispatch(_ line: Data, _ fd: Int32, peerIsSelf: Bool) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let method = obj["method"] as? String else { return }
        let id = obj["id"] ?? NSNull()
        let params = obj["params"]
        guard SocketPolicy.isAllowed(method: method, params: params, peerIsSelf: peerIsSelf, mode: mode) else {
            send(fd, ["id": id, "error": ["message": "method not allowed"]])
            return
        }
        (Self.fastMethods.contains(method) ? fast : work).async { [self] in
            do {
                send(fd, ["id": id, "result": try handler(method, params)])
            } catch {
                send(fd, ["id": id, "error": ["message": "\(error)"]])
            }
        }
    }

    private func send(_ fd: Int32, _ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        writeLock.lock(); defer { writeLock.unlock() }
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n <= 0 { break }
                offset += n
            }
        }
    }

    func broadcast(_ event: String, _ data: [String: Any] = [:]) {
        lock.lock(); let all = clients; lock.unlock()
        for fd in all { send(fd, ["event": event, "data": data]) }
    }

    var connected: Int { lock.lock(); defer { lock.unlock() }; return clients.count }

    func stop() {
        if listenFD >= 0 { close(listenFD) }
        unlink(path)
    }
}
