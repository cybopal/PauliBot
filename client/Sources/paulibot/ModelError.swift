import Foundation

// Classifies server request errors and determines when and how to present error bubbles.
//
// Design notes:
//   - When the user clicks Stop, the server aborts the in-flight request and emits an assistant message with errorMessage "Request was aborted". Aborts are not errors and do not show an error bubble.
//   - For transient failures such as connection drops, the server retries automatically while each failed turn still carries an errorMessage. Hold the error until `agent_end`'s `willRetry` clarifies whether a retry will happen:
//     if retrying, show a transient "retrying" status bubble; otherwise show the error bubble.

enum ModelErrorKind: String, Equatable {
    /// User pressed Stop (or the request was already aborted before starting); not treated as an error.
    case aborted
    case network, auth, quota, other
}

enum ModelError {
    private static func regex(_ pattern: String) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    // Full-string abort messages only; messages with a cause (e.g., "due to timeout") are not treated as user aborts.
    private static let abortedRE = regex(#"^(?:(?:this|the) )?(?:request|operation)(?: was)? aborted\.?$|^aborted\.?$"#)
    private static let authRE = regex(#"token\b.*\bexpired|expired\b.*\btoken|authentication|unauthori[sz]ed|\b401\b|invalid[_ ]grant|oauth|refresh token|not logged in|log ?in again|(?:invalid|incorrect) api key"#)
    private static let quotaRE = regex(#"quota|usage limit|rate.?limit|too many requests|\b429\b|billing|insufficient|out of credit|balance"#)
    private static let networkRE = regex(#"fetch failed|network|connect|\becon\w*|enotfound|eai_again|etimedout|ehostunreach|enetunreach|getaddrinfo|socket|timed? ?out|timeout|websocket|terminated|other side closed|upstream|reset before headers|\bdns\b|\btls\b|\bssl\b|proxy|stream ended"#)

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// `stopReason` comes from the agent (`error` / `aborted` / `stop`, etc.); `message` is the raw error text.
    static func classify(stopReason: String?, message: String?) -> ModelErrorKind {
        if stopReason == "aborted" { return .aborted }
        let m = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(abortedRE, m) { return .aborted }
        if matches(authRE, m) { return .auth }
        if matches(quotaRE, m) { return .quota }
        if matches(networkRE, m) { return .network }
        return .other
    }

    /// User-facing error bubble copy: server internals are hidden behind a generic cloud error message.
    static func message(_ kind: ModelErrorKind, raw: String) -> String {
        L("model_error.cloud_failed")
    }

    /// Copy for the transient in-conversation retry bubble (updated in place with attempt count and dismissed on reconnect).
    /// Does not trigger a persistent error bubble.
    static func reconnectText(attempt: Int, maxAttempts: Int, raw: String) -> String {
        let count = maxAttempts > 1 ? L("model_error.retry_attempt", attempt, maxAttempts) : ""
        return L("model_error.retrying", count)
    }

    /// Reconnected status message.
    static var reconnected: String { L("model_error.reconnected") }
}

/// Buffers the most recent cloud error in a turn until `agent_end` (`willRetry`) confirms whether the server will retry.
/// Agent event sequence: `message_end` (assistant error) -> `agent_end` (`willRetry`) -> [`auto_retry_start` ...] -> `agent_settled`.
struct ModelErrorGate {
    struct Failure: Equatable {
        var kind: ModelErrorKind
        var message: String
    }

    private(set) var pending: Failure?

    /// Feed every `message_end` event: records non-aborted assistant errors and clears any buffered error once an assistant message succeeds.
    mutating func messageEnd(role: String?, stopReason: String?, errorMessage: String?) {
        guard role == "assistant" else { return }
        let error = (errorMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !error.isEmpty else {
            pending = nil
            return
        }
        let kind = ModelError.classify(stopReason: stopReason, message: error)
        pending = kind == .aborted ? nil : Failure(kind: kind, message: error)
    }

    /// On `agent_end`: discards the buffered failure if `willRetry` is true; otherwise returns it to display.
    mutating func agentEnd(willRetry: Bool) -> Failure? {
        defer { pending = nil }
        return willRetry ? nil : pending
    }

    /// On `agent_settled`: flushes any remaining buffered failure (if `agent_end` never arrived) so errors are not swallowed.
    mutating func flush() -> Failure? {
        defer { pending = nil }
        return pending
    }

    mutating func clear() { pending = nil }
}
