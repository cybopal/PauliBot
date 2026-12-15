import Foundation

/// Account sign-in (for multi-user deployments): signs in to the server with email and password,
/// then exchanges the long-lived session for a short-lived token before each device connection.
/// The auth protocol lives in one place (Auth.swift), and account actions (login/logout/status)
/// live in one place (AccountActions in AuthCommand.swift), called directly in-process by the panel.
/// Passwords are only passed in memory (never on the command line or written to disk). The session
/// is stored in `<config-dir>/account.json` (mode 600); the panel only reads the email for display.
/// This covers account identity only; model settings and keys remain exclusively on the server.

/// Saved account metadata. The panel only checks whether a user is signed in and who they are, without touching the session token.
struct SavedAccount: Equatable {
    var email: String

    static func file(agentHome: String) -> String { "\(agentHome)/account.json" }

    /// Returns the signed-in account for the given server origin (see ServerConfig.origin),
    /// or nil if not signed in, unreadable, or saved for a different server.
    /// Validation rules must stay in sync with AccountFile.read in Auth.swift.
    static func load(agentHome: String, origin: String) -> SavedAccount? {
        guard let data = FileManager.default.contents(atPath: file(agentHome: agentHome)) else { return nil }
        return parse(data, origin: origin)
    }

    /// Pure function.
    static func parse(_ data: Data, origin: String) -> SavedAccount? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["version"] as? NSNumber)?.intValue == 1, json["server"] as? String == origin,
              let token = json["sessionToken"] as? String, !token.isEmpty, json["id"] is String else { return nil }
        return SavedAccount(email: json["email"] as? String ?? "")
    }
}

enum AccountService {
    /// Runs an account action (login, logout, status; see AccountActions in AuthCommand.swift) in-process without spawning a subprocess.
    /// `input` carries email and password for sign-in, passed only in memory (never written to disk or logs).
    /// Delivers the result on the main thread: `{"ok": true, ...}` on success, or `{"ok": false, "error": "<code>"}` on failure.
    static func run(_ command: String, agentHome: String, origin: String, input: [String: String]? = nil,
                    allowInsecureHTTP: Bool = BuildMode.current.allowsInsecureDevHTTP(env: ProcessInfo.processInfo.environment),
                    completion: @escaping @MainActor ([String: Any]) -> Void) {
        Task.detached(priority: .userInitiated) {
            let reply = await AccountActions.result(command, home: agentHome, server: origin, input: input, allowInsecureHTTP: allowInsecureHTTP)
            // Reply contains only booleans and strings; box it to cross back to the main thread.
            let boxed = Boxed(reply)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(boxed.value) } }
        }
    }

    private final class Boxed: @unchecked Sendable {
        let value: [String: Any]
        init(_ value: [String: Any]) { self.value = value }
    }

    /// Maps a sign-in failure code (from AuthError in Auth.swift) to a user-facing message. Pure function.
    static func loginProblem(_ code: String?) -> String {
        switch code {
        case "bad_credentials": return L("account.error.wrong_credentials")
        case "unreachable": return L("account.error.cannot_reach_server")
        case "bad_config": return L("account.error.no_account_sign_in")
        case "bad_input": return L("account.error.missing_credentials")
        default: return L("account.error.sign_in_failed", code ?? "error")
        }
    }
}

/// Reason why the device client exited (mapped from DeviceClient.swift exit codes). Pure function.
enum BackendExit: Equatable {
    /// Not signed in, or the session expired; user needs to sign in again.
    case signedOut
    /// Signed in, but the server has not provisioned this account yet.
    case notProvisioned
    /// Server rejected this sign-in attempt.
    case loginRefused
    /// Client version is too old and rejected by the server; user needs to update.
    case outdated
    case other

    init(code: Int32) {
        switch code {
        case 10: self = .signedOut
        case 11: self = .notProvisioned
        case 12: self = .loginRefused
        case 13: self = .outdated
        default: self = .other
        }
    }
}
