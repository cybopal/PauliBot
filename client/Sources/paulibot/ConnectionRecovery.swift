import Foundation

/// Reconnection policy after losing the server connection (used by AppModel). Pure logic tested in `paulibot selfcheck`.
///
/// Users should not have to intervene for transient disconnects: recover automatically whenever possible,
/// and only pause when user or admin action is required.
/// - Requires action (no auto-reconnect): signed out or session expired (sign in), account not provisioned
///   or sign-in refused by server (contact admin), client version too old (update).
/// - Everything else (unreachable, server closed session, connection refused, etc.): auto-reconnect with
///   increasing backoff. Stay quiet for the first few attempts (only show "Reconnecting" in status),
///   then surface a notice whose "Reconnect" button retries immediately.
enum ConnectionRecovery {
    /// Backoff delays (seconds) before each retry: 2, 5, 10, 20, 30, then every 60 seconds indefinitely.
    static let delays: [Double] = [2, 5, 10, 20, 30, 60]
    static func delay(attempt: Int) -> Double { delays[min(max(attempt, 0), delays.count - 1)] }

    /// Number of consecutive failures before surfacing a user-facing notice.
    static let quietAttempts = 3
    static func shouldNotify(failures: Int) -> Bool { failures > quietAttempts }

    /// Minimum stable connection duration (seconds) before treating the connection as recovered and resetting the backoff.
    /// Prevents an endless 2-second reconnect loop if the server immediately ends the session after connect.
    static let steadySeconds: Double = 30
    static func nextAttempt(previous: Int, connectedFor: Double?) -> Int {
        if let connectedFor, connectedFor >= steadySeconds { return 0 }
        return previous
    }

    /// Mid-session disconnect: the device client keeps reconnecting and resuming the session in the background;
    /// the panel only reflects link state. Blips shorter than this grace period (seconds) are hidden to avoid UI flicker.
    static let linkGraceSeconds: Double = 1.5
    /// Show the persistent disconnect notice if the link stays down for this many seconds.
    static let linkNotifySeconds: Double = 20

    /// Whether the client should automatically reconnect for a given exit reason.
    static func retries(_ exit: BackendExit) -> Bool {
        switch exit {
        case .signedOut, .notProvisioned, .loginRefused, .outdated: return false
        case .other: return true
        }
    }
}

/// Action for the button on connection error notices, tailored to what the user needs to do rather than always "Reconnect".
enum ConnectionFix: Equatable {
    /// Trigger an immediate reconnect attempt (fallback on top of automatic retries).
    case reconnect
    /// Open the Account section in Settings to sign in.
    case signIn
    /// Open the Server section in Settings (non-locked builds only: bad host or missing token).
    case serverSettings

    /// Settings section to open for this fix, or nil if it triggers a reconnect directly.
    var settingsSection: String? {
        switch self {
        case .reconnect: return nil
        case .signIn: return "account"
        case .serverSettings: return "server"
        }
    }
}
