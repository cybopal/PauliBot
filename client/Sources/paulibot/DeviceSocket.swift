import Foundation

/// Trusts an extra CA certificate in local test or development runs (e.g., self-signed TLS certificates).
/// When `PAULIBOT_TEST_CA_FILE` points to a PEM certificate, server validation accepts it alongside system root CAs;
/// otherwise standard system trust evaluation applies.
enum ExtraTrust {
    static func loadAnchor(env: [String: String] = ProcessInfo.processInfo.environment, mode: BuildMode = .current) -> SecCertificate? {
        guard let path = mode.resolveTestCAFile(env: env), let pem = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let body = pem.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    static let anchor: SecCertificate? = loadAnchor()

    /// Responds to URLSession server-trust challenges; uses system default handling when no extra anchor is configured.
    static func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let anchor, let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, false)
        return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }

    /// Ephemeral URLSession configuration shared by device and auth connections: no cookies, no cache, direct connection (bypasses system proxy).
    static func configuration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.connectionProxyDictionary = [:]
        c.waitsForConnectivity = false
        return c
    }
}

/// WebSocket connection from the device client to the server. Sends `Authorization: Bearer <token>` on handshake
/// and surfaces HTTP rejection status codes (e.g., 401 refresh token, 403 not provisioned; see DeviceClient).
/// All callbacks execute on the provided queue.
final class DeviceSocket: NSObject, URLSessionWebSocketDelegate {
    enum Event {
        /// Handshake succeeded.
        case open
        case text(String)
        /// Terminal event, delivered once. `status`: HTTP status on handshake rejection; `error`: disconnect reason (empty on clean close).
        case closed(status: Int?, error: String)
    }

    private let url: URL
    private let token: String
    private let queue: DispatchQueue
    private let pingInterval: TimeInterval
    private let onEvent: (DeviceSocket, Event) -> Void
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var opened = false
    private var finished = false
    private var handshakeTimer: DispatchWorkItem?
    private var pingTimer: DispatchWorkItem?
    private var pongDeadline: DispatchWorkItem?
    /// Locally triggered disconnect reason (e.g., heartbeat loss or handshake timeout), reported instead of system "cancelled".
    private var ownReason: String?

    init(url: URL, token: String, queue: DispatchQueue, pingInterval: TimeInterval, onEvent: @escaping (DeviceSocket, Event) -> Void) {
        self.url = url
        self.token = token
        self.queue = queue
        self.pingInterval = pingInterval
        self.onEvent = onEvent
    }

    /// Opens the WebSocket connection. Must be called on `queue`.
    func start() {
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        let configuration = ExtraTrust.configuration()
        // Connections may stay idle for long periods; set very long system timeouts and enforce our own handshake timeout
        configuration.timeoutIntervalForRequest = 7 * 24 * 3600
        configuration.timeoutIntervalForResource = 365 * 24 * 3600
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: operations)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        // Screenshot messages can be large; match the server's 64 MB per-frame limit
        task.maximumMessageSize = 64 * 1024 * 1024
        self.session = session
        self.task = task
        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.opened else { return }
            self.ownReason = "Opening handshake has timed out"
            self.task?.cancel()
        }
        handshakeTimer = timer
        queue.asyncAfter(deadline: .now() + 10, execute: timer)
        task.resume()
    }

    func send(_ text: String) {
        guard !finished else { return }
        task?.send(.string(text)) { _ in }
    }

    /// Immediately disconnects without waiting for the peer; `closed` still fires as normal.
    func terminate() {
        task?.cancel()
    }

    private func receiveNext() {
        task?.receive { [weak self] result in
            guard let self, !self.finished else { return }
            switch result {
            case .success(.string(let text)): self.onEvent(self, .text(text))
            case .success(.data(let data)): self.onEvent(self, .text(String(decoding: data, as: UTF8.self)))
            case .success: break
            // Error: terminal handling happens in didCompleteWithError
            case .failure: return
            }
            self.receiveNext()
        }
    }

    // Heartbeat: the server sends periodic pings (handled transparently by URLSession without notifying us).
    // To detect silent half-open disconnects, we send our own pings and cancel the socket if no pong arrives in time.
    private func schedulePing() {
        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, !self.finished else { return }
                self.ownReason = "heartbeat_lost"
                self.task?.cancel()
            }
            self.pongDeadline = deadline
            self.queue.asyncAfter(deadline: .now() + self.pingInterval * 1.5, execute: deadline)
            self.task?.sendPing { [weak self] error in
                self?.queue.async {
                    guard let self, error == nil else { return }
                    self.pongDeadline?.cancel()
                    self.schedulePing()
                }
            }
        }
        pingTimer = timer
        queue.asyncAfter(deadline: .now() + pingInterval, execute: timer)
    }

    private func finish(status: Int?, error: String) {
        guard !finished else { return }
        finished = true
        handshakeTimer?.cancel()
        pingTimer?.cancel()
        pongDeadline?.cancel()
        session?.invalidateAndCancel()
        onEvent(self, .closed(status: status, error: ownReason ?? error))
    }

    // MARK: URLSessionWebSocketDelegate (callbacks run on queue)

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        opened = true
        handshakeTimer?.cancel()
        onEvent(self, .open)
        receiveNext()
        schedulePing()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        finish(status: nil, error: "")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Handshake failed with a non-101 HTTP status (401, 403, 502, etc.)
        if !opened, let http = task.response as? HTTPURLResponse, http.statusCode != 101 {
            return finish(status: http.statusCode, error: "")
        }
        finish(status: nil, error: error.map(Self.describe) ?? "")
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = ExtraTrust.answer(challenge)
        completionHandler(disposition, credential)
    }

    /// Formats connection errors as short, locale-independent strings for stderr and logs (preferring POSIX errno names).
    static func describe(_ error: Error) -> String {
        let e = error as NSError
        var posix: Int32?
        var current: NSError? = e
        while let c = current {
            if c.domain == NSPOSIXErrorDomain { posix = Int32(c.code); break }
            if (c.userInfo["_kCFStreamErrorDomainKey"] as? NSNumber)?.intValue == 1, let code = (c.userInfo["_kCFStreamErrorCodeKey"] as? NSNumber)?.int32Value { posix = code; break }
            current = c.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        if let posix { return "connect \(Errno.name(posix))" }
        guard e.domain == NSURLErrorDomain else { return "\(e.domain) \(e.code)" }
        switch e.code {
        case NSURLErrorTimedOut: return "ETIMEDOUT"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "getaddrinfo ENOTFOUND"
        case NSURLErrorCannotConnectToHost: return "connect ECONNREFUSED"
        case NSURLErrorNetworkConnectionLost: return "ECONNRESET"
        case NSURLErrorNotConnectedToInternet: return "ENETUNREACH"
        case NSURLErrorSecureConnectionFailed: return "TLS handshake failed"
        case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
            return "TLS certificate not trusted"
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: return "plain-text connection not allowed"
        case NSURLErrorBadServerResponse: return "bad response from the server"
        case NSURLErrorCancelled: return "connection closed"
        default: return "NSURLError \(e.code)"
        }
    }
}
