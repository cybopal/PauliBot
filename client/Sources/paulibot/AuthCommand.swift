import Foundation

/// Account operations: login, logout, and status. The auth protocol lives in Auth.swift; this layer combines
/// the protocol with config-directory persistence and is the single implementation shared by both the panel
/// in-process (AccountService in Account.swift) and the `paulibot auth` CLI (`AuthCommand` below).
/// Returns a dictionary `{"ok": true, "signedIn": ..., "email": ...}` or throws `AuthError`
/// (`bad_credentials`, `signed_out`, `unreachable`, `bad_config`, `protocol`, `bad_input`).
/// Passwords are never persisted or logged; the session token is written only to `<config-dir>/account.json` (mode 600) and omitted from results.
enum AccountActions {
    /// Normalizes a server URL to its origin (`https://host[:port]`); rejects non-http(s) URLs.
    static func serverOrigin(_ text: String?) throws -> String {
        guard let text, let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", !(url.host ?? "").isEmpty else {
            throw AuthError("bad_input", "server")
        }
        return Auth.origin(url)
    }

    /// Performs an account action. `command`: `login` (`input` requires `email` and `password`), `logout`, or `status` (`check`: verify session liveness with the server).
    /// `home` is the config directory (absolute path); `server` is the server URL.
    static func perform(_ command: String, home: String?, server: String?, input: [String: Any]? = nil, check: Bool = false,
                        allowInsecureHTTP: Bool = BuildMode.current.allowsInsecureDevHTTP(env: ProcessInfo.processInfo.environment)) async throws -> [String: Any] {
        let server = try serverOrigin(server)
        guard let home, home.hasPrefix("/") else { throw AuthError("bad_input", "home") }
        switch command {
        case "login":
            guard let input else { throw AuthError("bad_input", "stdin") }
            let email = (input["email"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !email.isEmpty, let password = input["password"] as? String, !password.isEmpty else { throw AuthError("bad_input", "credentials") }
            let account = try await Auth.login(try await Auth.fetchConfig(serverOrigin: server, allowInsecureHTTP: allowInsecureHTTP), email: email, password: password)
            try AccountFile.write(home: home, serverOrigin: server, account: account)
            return ["ok": true, "signedIn": true, "email": account.email]
        case "logout":
            let account = AccountFile.read(home: home, serverOrigin: server)
            // Remove local file first so the user is signed out locally even if the server is unreachable.
            AccountFile.remove(home: home)
            var revoked = false
            if let account, let config = try? await Auth.fetchConfig(serverOrigin: server, allowInsecureHTTP: allowInsecureHTTP) { revoked = await Auth.logout(config, sessionToken: account.sessionToken) }
            return ["ok": true, "signedIn": false, "revoked": revoked]
        case "status":
            guard let account = AccountFile.read(home: home, serverOrigin: server) else { return ["ok": true, "signedIn": false] }
            if check {
                do {
                    _ = try await Auth.whoami(try await Auth.fetchConfig(serverOrigin: server, allowInsecureHTTP: allowInsecureHTTP), sessionToken: account.sessionToken)
                } catch let error as AuthError where error.code == "signed_out" {
                    return ["ok": true, "signedIn": false, "email": account.email, "expired": true]
                }
            }
            return ["ok": true, "signedIn": true, "email": account.email]
        default:
            throw AuthError("bad_input", "command")
        }
    }

    /// Same as `perform`, but catches errors and returns `{"ok": false, "error": "<code>"}`.
    static func result(_ command: String, home: String?, server: String?, input: [String: Any]? = nil, check: Bool = false,
                       allowInsecureHTTP: Bool = BuildMode.current.allowsInsecureDevHTTP(env: ProcessInfo.processInfo.environment)) async -> [String: Any] {
        do {
            return try await perform(command, home: home, server: server, input: input, check: check, allowInsecureHTTP: allowInsecureHTTP)
        } catch {
            return ["ok": false, "error": (error as? AuthError)?.code ?? "error"]
        }
    }
}

/// Headless account CLI (for automated tests, integration checks, and remote deployments; the panel calls AccountActions directly instead of spawning this):
///   paulibot auth login  --home <config-dir> --server <https://host[:port]>   reads email & password JSON line from stdin: {"email":...,"password":...}
///   paulibot auth logout --home <config-dir> --server <...>
///   paulibot auth status --home <config-dir> --server <...> [--check]         --check verifies session liveness with the server
/// Prints one JSON line to stdout (see AccountActions), or `{"ok": false, "error": "<code>"}` with exit code 1.
/// Passwords never appear in argv, disk, or output; session tokens are never printed.
enum AuthCommand {
    /// Entry point for `paulibot auth ...`; does not return.
    static func main(_ args: [String]) -> Never {
        Task {
            let command = args.first ?? ""
            let rest = Array(args.dropFirst())
            let flag = { (name: String) -> String? in rest.firstIndex(of: "--\(name)").flatMap { $0 + 1 < rest.count ? rest[$0 + 1] : nil } }
            // Only login reads credentials from stdin.
            let input = command == "login" ? (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())) as? [String: Any] : nil
            let reply = await AccountActions.result(command, home: flag("home"), server: flag("server"), input: input, check: rest.contains("--check"))
            print(DeviceLink.encode(reply) ?? #"{"ok":false,"error":"error"}"#)
            exit(reply["ok"] as? Bool == true ? 0 : 1)
        }
        dispatchMain()
    }

    /// Normalizes a CLI server URL to its origin (see AccountActions.serverOrigin).
    static func serverOrigin(_ text: String?) throws -> String { try AccountActions.serverOrigin(text) }
}

#if !PAULIBOT_RELEASE_PACKAGE
/// Excluded from user-facing packages (stripped when compiled with `PAULIBOT_RELEASE_PACKAGE`).
/// `paulibot auth-probe`: **for automated tests and integration checks only**. Exposes each step of Auth.swift
/// so tests can verify requests, headers, and accepted tokens against a mock or test auth service.
/// Unused by the panel and device client. Reads one JSON request per line on stdin (`{"id", "op", ...}`)
/// and writes one JSON reply per line on stdout (`{"id", "ok": true, "result"}` or `{"id", "ok": false, "error": "<code>"}`).
/// Credentials pass only over stdin/stdout with the test process (never argv, logs, or disk except `account-write`).
enum AuthProbe {
    /// Controllable clock for testing TokenSource expiry and renewal.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date().timeIntervalSince1970 * 1000
        func set(_ v: Double) { lock.withLock { value = v } }
        func get() -> Double { lock.withLock { value } }
    }

    private actor Sources {
        private var all: [Int: (TokenSource, Clock)] = [:]
        func add(_ source: TokenSource, _ clock: Clock) -> Int {
            all[all.count + 1] = (source, clock)
            return all.count
        }
        func get(_ n: Int) -> (TokenSource, Clock)? { all[n] }
    }

    static func main() -> Never {
        let sources = Sources()
        let out = NSLock()
        let emit = { (object: [String: Any]) in
            out.withLock { FileHandle.standardOutput.write(Data(((DeviceLink.encode(object) ?? "{}") + "\n").utf8)) }
        }
        Thread.detachNewThread {
            var splitter = LineSplitter()
            let pending = DispatchGroup()
            while true {
                let chunk = FileHandle.standardInput.availableData
                if chunk.isEmpty { break }
                splitter.feed(chunk) { line in
                    guard let request = DeviceLink.decode(line) else { return }
                    pending.enter()
                    Task {
                        var reply: [String: Any] = ["id": request["id"] ?? NSNull()]
                        do {
                            reply["ok"] = true
                            reply["result"] = try await perform(request, sources)
                        } catch {
                            reply["ok"] = false
                            reply["error"] = (error as? AuthError)?.code ?? "error"
                        }
                        emit(reply)
                        pending.leave()
                    }
                }
            }
            pending.wait()
            exit(0)
        }
        dispatchMain()
    }

    private static func tokens(_ t: AuthTokens) -> [String: Any] { ["accessToken": t.accessToken, "refreshToken": t.refreshToken, "expiresAt": t.expiresAt] }

    private static func perform(_ r: [String: Any], _ sources: Sources) async throws -> Any {
        let text = { (key: String) in r[key] as? String ?? "" }
        // Validate config using the same schema as public `/v1/auth-config` responses.
        let originsFor = { (raw: Any?) -> Set<String> in
            if let explicit = r["expectedOrigins"] as? [String] { return Set(explicit) }
            if let server = r["server"] as? String, let u = URL(string: server) { return [Auth.origin(u)] }
            if let dict = raw as? [String: Any], let issuer = dict["issuer"] as? String, let u = URL(string: issuer), !(u.host ?? "").isEmpty {
                return [Auth.origin(u)]
            }
            return []
        }
        let allowInsecureHTTP = (r["allowInsecureHTTP"] as? Bool) ?? BuildMode.current.allowsInsecureDevHTTP(env: ProcessInfo.processInfo.environment)
        let config = { () -> AuthConfig in
            let merged = (r["config"] as? [String: Any]).map { $0.merging(["version": 1]) { old, _ in old } }
            return try Auth.checkConfig(merged, expectedOrigins: originsFor(merged), allowInsecureHTTP: allowInsecureHTTP)
        }
        switch text("op") {
        case "config":
            return try await Auth.fetchConfig(serverOrigin: text("server"), allowInsecureHTTP: allowInsecureHTTP).json
        case "check-config":
            return try Auth.checkConfig(r["config"], expectedOrigins: originsFor(r["config"]), allowInsecureHTTP: allowInsecureHTTP).json
        case "login":
            let a = try await Auth.login(try config(), email: text("email"), password: text("password"))
            return ["id": a.id, "email": a.email, "sessionToken": a.sessionToken]
        case "whoami":
            let w = try await Auth.whoami(try config(), sessionToken: text("sessionToken"))
            return ["id": w.id, "email": w.email]
        case "authorize":
            return tokens(try await Auth.authorize(try config(), sessionToken: text("sessionToken")))
        case "refresh":
            return tokens(try await Auth.refresh(try config(), refreshToken: text("refreshToken")))
        case "logout":
            return await Auth.logout(try config(), sessionToken: text("sessionToken"), refreshToken: text("refreshToken"))
        case "account-read":
            guard let a = AccountFile.read(home: text("home"), serverOrigin: text("server")) else { return NSNull() }
            return ["server": a.server, "id": a.id, "email": a.email, "sessionToken": a.sessionToken]
        case "account-write":
            try AccountFile.write(home: text("home"), serverOrigin: text("server"), account: AuthAccount(id: text("accountId"), email: text("email"), sessionToken: text("sessionToken")))
            return true
        case "account-remove":
            AccountFile.remove(home: text("home"))
            return true
        case "source-new":
            let clock = Clock()
            return await sources.add(TokenSource(config: try config(), sessionToken: text("sessionToken"), now: { clock.get() }), clock)
        case "source-get":
            guard let (source, clock) = await sources.get((r["source"] as? NSNumber)?.intValue ?? 0) else { throw AuthError("bad_input", "source") }
            if let now = (r["now"] as? NSNumber)?.doubleValue { clock.set(now) }
            return try await source.get(fresh: r["fresh"] as? Bool ?? false)
        default:
            throw AuthError("bad_input", "op")
        }
    }
}
#endif
