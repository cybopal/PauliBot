import Foundation

/// Single WebSocket connection for speech recognition. Sends frames strictly one at a time in FIFO order; all callbacks run on the supplied queue.
final class VoiceSocket: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    struct Failure {
        var error: Error?
        /// HTTP status code when the server rejects the handshake (non-101).
        var httpStatus: Int?
        /// X-Request-Id header from the handshake response for correlating server logs.
        var requestID: String?
        /// Server-suggested backoff from Retry-After (seconds) on handshake rejection.
        var retryAfter: Double?
        /// Whether the handshake succeeded before the connection closed or failed.
        var wasOpen: Bool
        var closeCode: Int?
    }

    enum Event {
        case opened(requestID: String?)
        case message(Data)
        case text(String)
        case failed(Failure)
    }

    private enum Outgoing {
        case data(Data)
        case text(String)
    }

    private let url: URL
    private let headers: [String: String]
    private let queue: DispatchQueue
    private let onEvent: (VoiceSocket, Event) -> Void
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var open = false
    private var ended = false
    private var outbox: [Outgoing] = []
    private var sending = false

    init(url: URL, headers: [String: String], queue: DispatchQueue, onEvent: @escaping (VoiceSocket, Event) -> Void) {
        self.url = url
        self.headers = headers
        self.queue = queue
        self.onEvent = onEvent
    }

    func start() {
        queue.async {
            guard !self.ended else { return }
            let operations = OperationQueue()
            operations.maxConcurrentOperationCount = 1
            operations.underlyingQueue = self.queue
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 20
            configuration.waitsForConnectivity = false
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: operations)
            var request = URLRequest(url: self.url)
            request.timeoutInterval = 20
            for (name, value) in self.headers { request.setValue(value, forHTTPHeaderField: name) }
            let task = session.webSocketTask(with: request)
            task.maximumMessageSize = 8 << 20
            self.session = session
            self.task = task
            task.resume()
        }
    }

    /// Enqueues a binary frame; buffered until the socket opens.
    func send(_ data: Data) { enqueue(.data(data)) }

    /// Enqueues a text frame.
    func send(text: String) { enqueue(.text(text)) }

    private func enqueue(_ item: Outgoing) {
        queue.async {
            guard !self.ended else { return }
            self.outbox.append(item)
            self.pumpOutbox()
        }
    }

    /// Closes the socket locally and suppresses any further callbacks.
    func close() {
        queue.async {
            guard !self.ended else { return }
            self.ended = true
            self.outbox.removeAll()
            self.task?.cancel(with: .normalClosure, reason: nil)
            self.session?.invalidateAndCancel()
            self.session = nil
            self.task = nil
        }
    }

    // MARK: Internals

    private func pumpOutbox() {
        guard open, !sending, !outbox.isEmpty, let task else { return }
        sending = true
        let message: URLSessionWebSocketTask.Message
        switch outbox.removeFirst() {
        case .data(let data): message = .data(data)
        case .text(let text): message = .string(text)
        }
        task.send(message) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.sending = false
                if let error, !self.ended {
                    self.finish(Failure(error: error, wasOpen: true))
                    return
                }
                self.pumpOutbox()
            }
        }
    }

    private func receiveNext(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.ended else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .data(let data): self.onEvent(self, .message(data))
                    case .string(let text): self.onEvent(self, .text(text))
                    @unknown default: break
                    }
                    self.receiveNext(task)
                case .failure(let error):
                    // Peer close also causes receive to fail; delay slightly so didCloseWith can deliver the close code first (finish ignores duplicates).
                    self.queue.asyncAfter(deadline: .now() + 0.2) { self.finish(Failure(error: error, wasOpen: self.open)) }
                }
            }
        }
    }

    private func finish(_ failure: Failure) {
        guard !ended else { return }
        ended = true
        outbox.removeAll()
        let session = self.session
        self.session = nil
        task = nil
        onEvent(self, .failed(failure))
        session?.invalidateAndCancel()
    }

    // MARK: URLSessionWebSocketDelegate (callbacks run on `queue`)

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard !ended else { return }
        open = true
        onEvent(self, .opened(requestID: (webSocketTask.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Request-Id")))
        receiveNext(webSocketTask)
        pumpOutbox()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        finish(Failure(wasOpen: open, closeCode: closeCode.rawValue))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let http = task.response as? HTTPURLResponse
        finish(Failure(error: error, httpStatus: http.map { $0.statusCode }, requestID: http?.value(forHTTPHeaderField: "X-Request-Id"),
                       retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init), wasOpen: open))
    }
}
