import Foundation

// Cloud speech recognition: streams audio frames collected from the voice bar to the server's recognition endpoint (/v1/asr) and returns transcribed text.
// The client only knows where to connect and who it is: provider, model, and keys live on the server, are invisible here, and are never mentioned in user-facing text.
// Connection strategy: buffer locally first and only connect/upload once speech is confirmed;
// audio buffered before speech confirmation is backfilled in order; if no speech occurs, zero bytes are uploaded.

// MARK: - Protocol (pure functions, tested in selfcheck)

enum AsrProtocol {
    /// One audio packet is 200 ms (16 kHz, 16-bit, mono: 32 bytes per millisecond).
    static let bytesPerMillis = AudioFrame.sampleRate * 2 / 1000
    static let packetBytes = 200 * bytesPerMillis
    static let endMessage = #"{"type":"end"}"#
    static let keepaliveMessage = #"{"type":"keepalive"}"#

    /// First message sent on the stream.
    static func startMessage(partials: Bool, languageHints: [String] = [], keyterms: [String] = []) -> String {
        var object: [String: Any] = [
            "type": "start",
            "audio": ["encoding": "pcm_s16le", "sample_rate": AudioFrame.sampleRate, "channels": 1] as [String: Any],
            "partials": partials,
        ]
        if !languageHints.isEmpty { object["language_hints"] = languageHints }
        if !keyterms.isEmpty { object["keyterms"] = keyterms }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    enum ServerMessage: Equatable {
        case started(id: String, partials: Bool)
        case partial(String)
        case final(text: String, audioMillis: Int)
        case error(code: String, retryable: Bool, retryAfter: Double?, param: String?)
        /// Unknown message: ignore so future server additions do not break older clients.
        case other
    }

    static func parse(_ text: String) -> ServerMessage {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let type = object["type"] as? String else { return .other }
        switch type {
        case "started":
            return .started(id: object["id"] as? String ?? "", partials: object["partials"] as? Bool ?? false)
        case "partial":
            guard let text = object["text"] as? String else { return .other }
            return .partial(text)
        case "final":
            guard let text = object["text"] as? String else { return .other }
            return .final(text: text, audioMillis: (object["audio_ms"] as? NSNumber)?.intValue ?? 0)
        case "error":
            guard let code = object["code"] as? String else { return .other }
            return .error(code: code, retryable: object["retryable"] as? Bool ?? false,
                          retryAfter: (object["retry_after_ms"] as? NSNumber).map { $0.doubleValue / 1000 }, param: object["param"] as? String)
        default:
            return .other
        }
    }

    /// Recovery verdict after an error or disconnect.
    enum Verdict: Equatable {
        /// Open a new connection and retry (resending audio from the start).
        case retry(after: Double?, VoiceRecognizeError)
        /// Token was rejected: fetch a fresh one and retry once.
        case refreshToken
        /// Unrecoverable for this round.
        case fatal(VoiceRecognizeError)
    }

    /// Handshake rejected: decide from the HTTP status code only.
    static func handshake(status: Int, retryAfter: Double?) -> Verdict {
        switch status {
        case 401: return .refreshToken
        case 403: return .fatal(.needsSetup(AsrText.notProvisioned))
        case 429: return .retry(after: retryAfter ?? 2, .unavailable(AsrText.busy))
        case 404: return .fatal(.unavailable(AsrText.notOffered))
        case 500...599: return .retry(after: retryAfter.map { min($0, 3) }, .unavailable(AsrText.unavailable))
        default: return .fatal(.failed(AsrText.failed + " (HTTP \(status))"))
        }
    }

    /// Server-sent error message.
    static func serverError(code: String, retryable: Bool, retryAfter: Double?) -> Verdict {
        let error: VoiceRecognizeError
        switch code {
        case "bad_request": error = .failed(AsrText.failed)
        case "audio_too_long": error = .failed(AsrText.tooLong)
        case "timeout": error = .failed(AsrText.timeout)
        case "rate_limited": error = .unavailable(AsrText.busy)
        case "unavailable": error = .unavailable(AsrText.unavailable)
        default: error = .failed(AsrText.failed)
        }
        return retryable ? .retry(after: retryAfter, error) : .fatal(error)
    }

    /// Connection dropped after opening before a final result arrived (when no error frame arrives, fall back to close code: 4000 + HTTP status).
    static func closed(code: Int?) -> Verdict {
        switch code {
        case 4400?: return serverError(code: "bad_request", retryable: false, retryAfter: nil)
        case 4413?: return serverError(code: "audio_too_long", retryable: false, retryAfter: nil)
        case 4408?: return serverError(code: "timeout", retryable: false, retryAfter: nil)
        case 4429?: return serverError(code: "rate_limited", retryable: true, retryAfter: nil)
        case 4503?: return serverError(code: "unavailable", retryable: true, retryAfter: nil)
        default: return .retry(after: nil, .failed(AsrText.dropped))
        }
    }

    /// Maximum wait after sending end: server guarantees 10 s + 30% of audio duration; add 3 s for network overhead.
    static func finalWait(audioSeconds: Double) -> Double { 13 + audioSeconds * 0.3 }
}

/// User-facing messages. Never mention provider, model, or keys; server-side issues simply say "temporarily unavailable".
enum AsrText {
    static var notProvisioned: String { L("cloud_asr.error.not_provisioned") }
    static var signedOut: String { L("cloud_asr.error.session_expired") }
    static var notSignedIn: String { L("cloud_asr.error.not_signed_in") }
    static var noServer: String { L("cloud_asr.error.invalid_server") }
    static var tokenServer: String { L("cloud_asr.error.requires_account_server") }
    static var notOffered: String { L("cloud_asr.error.not_supported") }
    static var busy: String { L("cloud_asr.error.busy") }
    static var unavailable: String { L("cloud_asr.error.unavailable") }
    static var failed: String { L("cloud_asr.error.failed") }
    static var tooLong: String { L("cloud_asr.error.too_long") }
    static var timeout: String { L("cloud_asr.error.timeout") }
    static var dropped: String { L("cloud_asr.error.connection_dropped") }
    static var cannotConnect: String { L("cloud_asr.error.cannot_reach_server") }

    /// Maps system network errors to user-facing messages.
    static func network(_ error: Error) -> VoiceRecognizeError {
        let e = error as NSError
        switch (e.domain, e.code) {
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet): return .failed(L("cloud_asr.error.no_network"))
        case (NSURLErrorDomain, NSURLErrorTimedOut): return .failed(L("cloud_asr.error.connect_timeout"))
        case (NSURLErrorDomain, NSURLErrorCannotFindHost), (NSURLErrorDomain, NSURLErrorDNSLookupFailed): return .failed(L("cloud_asr.error.dns_failed"))
        case (NSURLErrorDomain, NSURLErrorSecureConnectionFailed), (NSURLErrorDomain, NSURLErrorServerCertificateUntrusted):
            return .failed(L("cloud_asr.error.tls_failed"))
        default: return .failed(cannotConnect)
        }
    }

    static func text(of error: VoiceRecognizeError) -> String {
        switch error {
        case .needsSetup(let s), .unavailable(let s), .failed(let s): return s
        case .notConfigured: return L("cloud_asr.error.no_backend")
        }
    }
}

// MARK: - Access

/// Credentials needed to connect to the ASR endpoint: URL and a JWT provider (same token type used for /v1/connect).
struct AsrAccess {
    var url: URL
    /// Fetches an unexpired JWT; fresh = the current token was just rejected by the server, so obtain a brand-new one. Completion may run on any thread.
    /// JWTs stay in memory only: never logged and never written to disk.
    var token: (_ fresh: Bool, _ done: @escaping (Result<String, VoiceRecognizeError>) -> Void) -> Void
}

/// Fetches ASR JWTs for the panel: like the device client, exchanges the login session with the auth service (TokenSource in Auth.swift:
/// reuses a valid token, refreshes via refresh token near expiry, or re-authorizes via session if refresh fails; concurrent callers coalesce into one exchange).
/// JWTs and refresh tokens remain in memory only. Discarded and rebuilt when the server or account changes. Main thread only.
final class AsrTokens: @unchecked Sendable {
    private var entry: (origin: String, session: String, source: Task<TokenSource, Error>)?

    /// home: config directory containing account.json; origin: server origin (ServerConfig.origin). Completion runs on the main thread.
    func get(home: String, origin: String, fresh: Bool,
             allowInsecureHTTP: Bool = BuildMode.current.allowsInsecureDevHTTP(env: ProcessInfo.processInfo.environment),
             _ done: @escaping (Result<String, VoiceRecognizeError>) -> Void) {
        guard let saved = AccountFile.read(home: home, serverOrigin: origin) else { return done(.failure(.needsSetup(AsrText.notSignedIn))) }
        if entry == nil || entry?.origin != origin || entry?.session != saved.sessionToken {
            let session = saved.sessionToken
            entry = (origin, session, Task { TokenSource(config: try await Auth.fetchConfig(serverOrigin: origin, allowInsecureHTTP: allowInsecureHTTP), sessionToken: session) })
        }
        guard let source = entry?.source else { return }
        Task { @MainActor [weak self] in
            do {
                done(.success(try await source.value.get(fresh: fresh)))
            } catch {
                // Do not cache an entry that failed to fetch auth config; re-fetch on the next call.
                if (try? await source.value) == nil, let self, self.entry?.source == source { self.entry = nil }
                done(.failure(Self.problem(error)))
            }
        }
    }

    /// Call after changing server, signing in, or signing out so cached credentials are not reused.
    func clear() { entry = nil }

    /// Maps token-fetch errors to voice-bar errors without exposing raw auth-service text. Pure function.
    static func problem(_ error: Error) -> VoiceRecognizeError {
        switch (error as? AuthError)?.code {
        case "signed_out": return .needsSetup(AsrText.signedOut)
        case "bad_config": return .needsSetup(AsrText.tokenServer)
        case "unreachable": return .failed(AsrText.cannotConnect)
        default: return .failed(AsrText.failed)
        }
    }
}

// MARK: - Recognizer

final class CloudRecognizer: SpeechRecognizer, @unchecked Sendable {
    let name = "cloud"
    var onPartial: ((String) -> Void)?
    var onFatal: ((VoiceRecognizeError) -> Void)?
    /// Single-line log (never includes audio, recognized text, or tokens—only connection, latency, character count, and error codes).
    var log: (String) -> Void = { _ in }

    struct Timeouts {
        /// Maximum wait for token fetch plus handshake (first token fetch makes several requests to the auth service).
        var connect = 12.0
        var reconnectDelay = 0.5
        /// Keepalive interval when no audio is being sent.
        var keepalive = 5.0
    }
    var timeouts = Timeouts()
    static let maxAttempts = 3

    private enum Phase { case idle, buffering, connecting, streaming, finishing, failed, done }

    /// Queried once at the start of each round to check availability and endpoint. Called on the main thread.
    private let access: () -> Result<AsrAccess, VoiceRecognizeError>
    private let partials: Bool
    private let q = DispatchQueue(label: "com.cybopal.paulibot.voice.cloud")
    private var current: AsrAccess?
    private var phase = Phase.idle
    private var round = 0
    private var pcm = Data()
    private var sent = 0
    private var attempts = 0
    /// Incremented on each connection attempt so stale timers and late token callbacks recognize they are obsolete.
    private var connectSerial = 0
    private var notBefore = Date.distantPast
    private var wantsFinish = false
    private var endSent = false
    /// Request a fresh token on the next connection attempt (current one was rejected); refresh at most once per round.
    private var wantFreshToken = false
    private var refreshedToken = false
    private var done: ((Result<String, VoiceRecognizeError>) -> Void)?
    private var pending: Result<String, VoiceRecognizeError>?
    private var conn: VoiceSocket?
    private var lastError: VoiceRecognizeError?
    private var fatalNotified = false
    private var timers: [DispatchWorkItem] = []
    private var connectStartedAt = Date()
    private var lastSendAt = Date()
    private var firstPartialLogged = false
    /// Server-assigned stream ID from the handshake (read from any thread, so lock-protected).
    private let idLock = NSLock()
    private var startedId: String?
    var streamId: String? { idLock.withLock { startedId } }

    init(partials: Bool, access: @escaping () -> Result<AsrAccess, VoiceRecognizeError>) {
        self.partials = partials
        self.access = access
    }

    // MARK: SpeechRecognizer

    func begin(_ info: VoiceStreamInfo) throws {
        let granted: AsrAccess
        switch access() {
        case .success(let a): granted = a
        case .failure(let error): throw error
        }
        idLock.withLock { startedId = nil }
        q.sync {
            round += 1
            teardown()
            current = granted
            phase = .buffering
            pcm = Data()
            sent = 0
            attempts = 0
            notBefore = .distantPast
            wantsFinish = false
            endSent = false
            wantFreshToken = false
            refreshedToken = false
            done = nil
            pending = nil
            lastError = nil
            fatalNotified = false
            firstPartialLogged = false
        }
        // Warm up the token as soon as the user starts speaking (refreshing can take a moment); ignore the result here.
        granted.token(false) { _ in }
    }

    func feed(_ frame: AudioFrame) {
        let bytes = frame.samples.withUnsafeBufferPointer { Data(buffer: $0) }   // Native little-endian matches s16le
        let confirmed = frame.speechConfirmed
        q.async {
            switch self.phase {
            case .buffering, .connecting, .streaming, .finishing: self.pcm.append(bytes)
            default: return
            }
            if self.phase == .buffering, confirmed, Date() >= self.notBefore { self.connect() } else { self.pump() }
        }
    }

    func finish(_ done: @escaping (Result<String, VoiceRecognizeError>) -> Void) {
        q.async {
            if let result = self.pending {
                self.pending = nil
                self.phase = .done
                return done(result)
            }
            guard self.phase != .idle, self.phase != .done else { return done(.failure(.failed(L("cloud_asr.error.not_recording")))) }
            self.done = done
            self.wantsFinish = true
            if self.phase == .failed, let error = self.lastError { return self.complete(.failure(error)) }
            if self.pcm.isEmpty { return self.complete(.success("")) }
            switch self.phase {
            case .buffering: self.connect()   // Speech confirmed at the last moment, or previous connection dropped and needs reconnect
            case .streaming: self.pump()
            default: break                    // Connecting or end already sent: incoming events will continue the flow
            }
        }
    }

    func cancel() {
        q.async {
            self.round += 1
            self.done = nil
            self.pending = nil
            self.teardown()
            self.phase = .done
        }
    }

    // MARK: Connection

    private func connect() {
        guard let current else { return fail(.notConfigured) }
        guard attempts < Self.maxAttempts else {
            return complete(.failure(lastError ?? .failed(AsrText.cannotConnect)))
        }
        attempts += 1
        phase = .connecting
        sent = 0
        endSent = false
        connectStartedAt = Date()
        connectSerial += 1
        let mine = round, serial = connectSerial
        let fresh = wantFreshToken
        wantFreshToken = false
        log("ASR: connect attempt \(attempts)\(fresh ? " (fresh token)" : ""), buffered \(pcm.count / AsrProtocol.bytesPerMillis) ms audio")
        current.token(fresh) { [weak self] result in
            self?.q.async {
                guard let self, self.round == mine, self.phase == .connecting, self.connectSerial == serial else { return }
                switch result {
                case .failure(let error):
                    // Not signed in or session expired: retrying won't help; other errors (auth service unreachable) can be retried.
                    if case .needsSetup = error { self.fail(error) } else { self.connectionFailed(error, retryable: true, delay: nil) }
                case .success(let token):
                    let socket = VoiceSocket(url: current.url, headers: ["Authorization": "Bearer \(token)"], queue: self.q) { [weak self] socket, event in self?.handle(socket, event) }
                    self.conn = socket
                    socket.start()
                }
            }
        }
        schedule(timeouts.connect) { [weak self] in
            guard let self, self.round == mine, self.phase == .connecting, self.connectSerial == serial else { return }
            self.conn?.close()
            self.conn = nil
            self.connectionFailed(.failed(L("cloud_asr.error.connect_timeout")), retryable: true, delay: nil)
        }
    }

    private func handle(_ socket: VoiceSocket, _ event: VoiceSocket.Event) {
        guard conn === socket else { return }   // Stale event from a previous socket
        switch event {
        case .opened(let requestID):
            phase = .streaming
            log(String(format: "ASR: connected in %.0f ms, id %@", Date().timeIntervalSince(connectStartedAt) * 1000, requestID ?? "-"))
            socket.send(text: AsrProtocol.startMessage(partials: partials))
            lastSendAt = Date()
            pump()
            keepalive(socket)
        case .message:
            break   // Server sends text frames only
        case .text(let text):
            receive(AsrProtocol.parse(text))
        case .failed(let failure):
            conn = nil
            if let status = failure.httpStatus, !failure.wasOpen {
                log("ASR: handshake rejected, HTTP \(status), id \(failure.requestID ?? "-")")
                apply(AsrProtocol.handshake(status: status, retryAfter: failure.retryAfter))
            } else if let underlying = failure.error, !failure.wasOpen {
                log("ASR: connection failed (\((underlying as NSError).code))")
                apply(.retry(after: nil, AsrText.network(underlying)))
            } else {
                log("ASR: connection dropped (close code \(failure.closeCode.map(String.init) ?? "-"))")
                apply(AsrProtocol.closed(code: failure.closeCode))
            }
        }
    }

    private func receive(_ message: AsrProtocol.ServerMessage) {
        switch message {
        case .started(let id, let live):
            if !id.isEmpty { idLock.withLock { if startedId == nil { startedId = id } } }
            if partials, !live { log("ASR: partials disabled by server for this stream") }
        case .partial(let text):
            guard partials, phase == .streaming || phase == .finishing else { return }
            if !firstPartialLogged {
                firstPartialLogged = true
                log(String(format: "ASR: first partial received %.0f ms after connect", Date().timeIntervalSince(connectStartedAt) * 1000))
            }
            DispatchQueue.main.async { [weak self] in self?.onPartial?(text) }
        case .final(let text, let audioMillis):
            guard phase == .finishing else { return }
            let sentMillis = pcm.count / AsrProtocol.bytesPerMillis
            log("ASR: final text \(text.count) chars, server received \(audioMillis) ms audio" + (audioMillis == sentMillis ? "" : " (sent \(sentMillis) ms, mismatch)"))
            complete(.success(text))
        case .error(let code, let retryable, let retryAfter, let param):
            log("ASR: server error \(code)\(param.map { " (\($0))" } ?? "")")
            conn?.close()
            conn = nil
            apply(AsrProtocol.serverError(code: code, retryable: retryable, retryAfter: retryAfter))
        case .other:
            break
        }
    }

    private func apply(_ verdict: AsrProtocol.Verdict) {
        switch verdict {
        case .refreshToken:
            // Cached token was rejected: fetch a fresh one and retry once (does not count as a retry); a second rejection means signed out.
            guard !refreshedToken else { return fail(.needsSetup(AsrText.signedOut)) }
            refreshedToken = true
            wantFreshToken = true
            attempts -= 1
            phase = .buffering
            connect()
        case .retry(let after, let error):
            connectionFailed(error, retryable: true, delay: after)
        case .fatal(let error):
            fail(error)
        }
    }

    /// Handles a single connection failure. Retryable errors reconnect and resend audio from the start until maxAttempts; non-retryable errors fail immediately.
    private func connectionFailed(_ error: VoiceRecognizeError, retryable: Bool, delay: Double?) {
        lastError = error
        conn?.close()
        conn = nil
        if retryable, attempts < Self.maxAttempts {
            let wait = delay ?? timeouts.reconnectDelay * Double(attempts)
            phase = .buffering
            notBefore = Date().addingTimeInterval(wait)
            if wantsFinish {
                // User already finished speaking: reconnect after the backoff without waiting for another frame.
                let mine = round
                schedule(wait) { [weak self] in
                    guard let self, self.round == mine, self.phase == .buffering else { return }
                    self.connect()
                }
            }
            return
        }
        fail(error)
    }

    // MARK: Framing

    private func pump() {
        guard phase == .streaming, let socket = conn else { return }
        let packet = AsrProtocol.packetBytes
        while pcm.count - sent >= packet {
            socket.send(pcm.subdata(in: sent..<sent + packet))
            sent += packet
            lastSendAt = Date()
        }
        guard wantsFinish, !endSent else { return }
        if pcm.count > sent {
            socket.send(pcm.subdata(in: sent..<pcm.count))
            sent = pcm.count
        }
        socket.send(text: AsrProtocol.endMessage)
        endSent = true
        phase = .finishing
        let seconds = Double(pcm.count) / Double(AsrProtocol.bytesPerMillis * 1000)
        let wait = AsrProtocol.finalWait(audioSeconds: seconds)
        let mine = round
        log(String(format: "ASR: audio sent, %.1f s total, waiting up to %.0f s", seconds, wait))
        schedule(wait) { [weak self] in
            guard let self, self.round == mine, self.phase == .finishing else { return }
            self.fail(.failed(AsrText.timeout))
        }
    }

    /// Sends periodic keepalives while connected with no audio to send (silence gate closed) so the server does not drop the idle connection.
    private func keepalive(_ socket: VoiceSocket) {
        let mine = round
        schedule(timeouts.keepalive) { [weak self] in
            guard let self, self.round == mine, self.conn === socket, self.phase == .streaming else { return }
            if Date().timeIntervalSince(self.lastSendAt) >= self.timeouts.keepalive {
                socket.send(text: AsrProtocol.keepaliveMessage)
                self.lastSendAt = Date()
            }
            self.keepalive(socket)
        }
    }

    // MARK: Teardown

    /// Unrecoverable failure for this round: complete immediately if finish() was already called, otherwise record the error and tell the voice bar to stop.
    private func fail(_ error: VoiceRecognizeError) {
        lastError = error
        teardown()
        phase = .failed
        if wantsFinish { return complete(.failure(error)) }
        guard !fatalNotified else { return }
        fatalNotified = true
        DispatchQueue.main.async { [weak self] in self?.onFatal?(error) }
    }

    private func complete(_ result: Result<String, VoiceRecognizeError>) {
        teardown()
        phase = .done
        guard let callback = done else {
            pending = result   // Result arrived before finish()
            return
        }
        done = nil
        callback(result)
    }

    private func schedule(_ seconds: Double, _ work: @escaping () -> Void) {
        let item = DispatchWorkItem(block: work)
        timers.append(item)
        q.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func teardown() {
        timers.forEach { $0.cancel() }
        timers.removeAll()
        conn?.close()
        conn = nil
    }
}
