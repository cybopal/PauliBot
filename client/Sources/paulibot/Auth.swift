import CryptoKit
import Foundation

// Account sign-in: authenticates with Kratos using email and password to obtain a long-lived session token,
// then exchanges it with Hydra for a short-lived JWT (used when connecting to the server).
// - Sign-in uses Kratos's native API flow (/self-service/login/api) without opening a browser.
// - JWT exchange uses Authorization Code + PKCE (S256) as a public client with no client secret. Login and consent
//   steps are completed automatically by the server's auth service using the Kratos session in `X-Session-Token`.
//   Redirects are followed manually hop-by-hop and Hydra cookies are managed explicitly.
// - The JWT lasts only a few minutes and the refresh token one hour; both stay in memory only. Only the session
//   token is persisted to disk (`<config-dir>/account.json`, mode 600).
//
// **Single implementation of the auth protocol**: used directly by DeviceClient, called in-process by the panel
// via AccountActions (AuthCommand.swift), and exercised in tests and diagnostics via `paulibot auth-probe`.
// Do not reimplement elsewhere.
// Credentials (passwords, session tokens, JWTs, refresh tokens, auth codes) must never be logged or included in errors;
// failures expose only fixed error codes.

/// Error codes surfaced to the panel and logs (without raw server messages):
///   bad_credentials  incorrect email or password
///   signed_out       not signed in, or session expired (re-authentication required)
///   unreachable      cannot reach the auth service
///   bad_config       invalid auth configuration returned by the server
///   protocol         unexpected response from the auth service
///   bad_input        invalid arguments or input (AccountActions: server URL, config dir, email/password)
struct AuthError: Error {
    let code: String
    /// Step name and HTTP status code; never includes credentials.
    let detail: String

    init(_ code: String, _ detail: String = "") {
        self.code = code
        self.detail = detail
    }
}

/// Public auth configuration fetched from `GET <server-origin>/v1/auth-config` (contains no secrets):
///   { version: 1, issuer, kratos, accounts, clientId, redirectUri, audience, scope }
/// `issuer`: public Hydra URL (matches JWT `iss`); `kratos`: public Kratos URL; `accounts`: public auth-bridge URL. All three end with `/`.
struct AuthConfig {
    var issuer: String
    var kratos: String
    var accounts: String
    var clientId: String
    var redirectUri: String
    var audience: String
    var scope: String

    var json: [String: Any] { ["issuer": issuer, "kratos": kratos, "accounts": accounts, "clientId": clientId, "redirectUri": redirectUri, "audience": audience, "scope": scope] }
}

struct AuthAccount {
    var id: String
    var email: String
    var sessionToken: String
}

struct AuthTokens {
    var accessToken: String
    var refreshToken: String
    /// Expiration timestamp in milliseconds since epoch.
    var expiresAt: Double
}

enum Auth {
    private static let timeout: TimeInterval = 10

    // MARK: - HTTP: no automatic redirects or cookie storage; credentials are only sent in headers/bodies we set explicitly

    private final class Delegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)   // Follow redirects manually in authorize() so every hop's destination and headers are validated.
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let (disposition, credential) = ExtraTrust.answer(challenge)
            completionHandler(disposition, credential)
        }
    }

    private static let session: URLSession = {
        let configuration = ExtraTrust.configuration()
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration, delegate: Delegate(), delegateQueue: nil)
    }()

    private struct Response {
        let status: Int
        let http: HTTPURLResponse
        let body: Data
        let url: URL

        func json() throws -> [String: Any] {
            guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { throw AuthError("protocol", "HTTP \(status)") }
            return object
        }
    }

    private static func http(_ address: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) async throws -> Response {
        guard let url = URL(string: address) else { throw AuthError("protocol", "bad url") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.httpShouldHandleCookies = false
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AuthError("protocol", "not http") }
            return Response(status: http.statusCode, http: http, body: data, url: url)
        } catch let error as AuthError {
            throw error
        } catch {
            // Error description never includes credentials (credentials live only in request headers/body).
            throw AuthError("unreachable", DeviceSocket.describe(error))
        }
    }

    /// Maps unexpected HTTP status codes: 5xx means the server is temporarily unavailable; others are protocol errors.
    private static func unexpected(_ status: Int, _ step: String) -> AuthError { AuthError(status >= 500 ? "unreachable" : "protocol", "\(step) HTTP \(status)") }

    // MARK: - Helpers

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// Encodes `application/x-www-form-urlencoded` pairs: spaces become `+`, and characters outside alphanumerics and `*-._` are percent-encoded.
    static func form(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._")
        let encode = { (s: String) in (s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "").replacingOccurrences(of: "%20", with: "+") }
        return pairs.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }

    /// Extracts the origin of a URL: scheme, lowercase host, and non-default port. Used to verify which service each step talks to.
    static func origin(_ url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        var host = (url.host ?? "").lowercased()
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        let standard = ["http": 80, "https": 443, "ws": 80, "wss": 443][scheme]
        let port = url.port.flatMap { $0 == standard ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    private static func directory(_ url: String) -> String { url.hasSuffix("/") ? url : url + "/" }

    // MARK: - Auth Configuration

    static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "[::1]"
    }

    static func checkConfig(_ value: Any?, expectedOrigins: Set<String>, allowInsecureHTTP: Bool = false) throws -> AuthConfig {
        guard !expectedOrigins.isEmpty else { throw AuthError("bad_config", "no allowed origins") }
        guard let c = value as? [String: Any], let version = c["version"] as? NSNumber, !(version === kCFBooleanTrue || version === kCFBooleanFalse), version.doubleValue == 1 else { throw AuthError("bad_config") }
        var text: [String: String] = [:]
        for key in ["issuer", "kratos", "accounts", "clientId", "redirectUri", "audience", "scope"] {
            guard let v = c[key] as? String, !v.isEmpty else { throw AuthError("bad_config") }
            text[key] = v
        }
        for key in ["issuer", "kratos", "accounts"] {
            guard let u = URL(string: text[key]!), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", let host = u.host, !host.isEmpty else {
                throw AuthError("bad_config", key)
            }
            if scheme != "https" && !isLoopbackHost(host) && !allowInsecureHTTP {
                throw AuthError("bad_config", "\(key) requires https")
            }
            guard expectedOrigins.contains(origin(u)) else {
                throw AuthError("bad_config", "\(key) origin mismatch")
            }
        }
        return AuthConfig(issuer: directory(text["issuer"]!), kratos: directory(text["kratos"]!), accounts: directory(text["accounts"]!), clientId: text["clientId"]!,
                          redirectUri: text["redirectUri"]!, audience: text["audience"]!, scope: text["scope"]!)
    }

    static func fetchConfig(serverOrigin: String, edition: Edition = .current, allowInsecureHTTP: Bool = BuildMode.current.allowsInsecureDevHTTP(env: ProcessInfo.processInfo.environment)) async throws -> AuthConfig {
        guard let u = URL(string: serverOrigin), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", let host = u.host, !host.isEmpty else {
            throw AuthError("bad_config", "server origin")
        }
        if scheme != "https" && !isLoopbackHost(host) && !allowInsecureHTTP { throw AuthError("bad_config", "https required") }
        let res = try await http("\(serverOrigin)/v1/auth-config")
        guard res.status == 200 else { throw AuthError(res.status >= 500 ? "unreachable" : "bad_config", "HTTP \(res.status)") }
        let normalized = origin(u)
        let allowed: Set<String> = normalized == "https://\(edition.productionHost)" ? edition.allowedAuthOrigins : [normalized]
        return try checkConfig(try res.json(), expectedOrigins: allowed, allowInsecureHTTP: allowInsecureHTTP)
    }

    // MARK: - Sign-in & Session Check

    /// Signs in with email + password to obtain a Kratos session. `id` is the user's UUID (later the JWT `sub`).
    static func login(_ config: AuthConfig, email: String, password: String) async throws -> AuthAccount {
        let flowRes = try await http("\(config.kratos)self-service/login/api", headers: ["Accept": "application/json"])
        guard flowRes.status == 200 else { throw unexpected(flowRes.status, "login flow") }
        guard let flow = try flowRes.json()["id"] as? String else { throw AuthError("protocol", "login flow") }
        let body = try JSONSerialization.data(withJSONObject: ["method": "password", "identifier": email, "password": password])
        let res = try await http("\(config.kratos)self-service/login?\(form([("flow", flow)]))", method: "POST",
                                 headers: ["Content-Type": "application/json", "Accept": "application/json"], body: body)
        if res.status == 400 || res.status == 401 { throw AuthError("bad_credentials") }
        guard res.status == 200 else { throw unexpected(res.status, "login") }
        let result = try res.json()
        let identity = (result["session"] as? [String: Any])?["identity"] as? [String: Any]
        guard let token = result["session_token"] as? String, let id = identity?["id"] as? String else { throw AuthError("protocol", "login result") }
        return AuthAccount(id: id, email: (identity?["traits"] as? [String: Any])?["email"] as? String ?? email, sessionToken: token)
    }

    /// Checks whether a session token is still active; returns id and email, or throws `signed_out`.
    static func whoami(_ config: AuthConfig, sessionToken: String) async throws -> (id: String, email: String) {
        let res = try await http("\(config.kratos)sessions/whoami", headers: ["X-Session-Token": sessionToken, "Accept": "application/json"])
        if res.status == 401 || res.status == 403 { throw AuthError("signed_out") }
        guard res.status == 200 else { throw unexpected(res.status, "whoami") }
        let body = try res.json()
        let identity = body["identity"] as? [String: Any]
        guard body["active"] as? Bool == true, let id = identity?["id"] as? String else { throw AuthError("signed_out") }
        return (id, (identity?["traits"] as? [String: Any])?["email"] as? String ?? "")
    }

    // MARK: - JWT Exchange

    /// `refused`: error code when Hydra rejects (400/401). A rejected refresh token means `signed_out`; a rejected fresh auth code is a protocol error.
    private static func tokenRequest(_ config: AuthConfig, _ params: [(String, String)], now: Double, refused: String) async throws -> AuthTokens {
        let res = try await http("\(config.issuer)oauth2/token", method: "POST",
                                 headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
                                 body: Data(form([("client_id", config.clientId)] + params).utf8))
        if res.status == 400 || res.status == 401 { throw AuthError(refused, "token refused") }
        guard res.status == 200 else { throw unexpected(res.status, "token") }
        let body = try res.json()
        guard let access = body["access_token"] as? String, !access.isEmpty else { throw AuthError("protocol", "token result") }
        let ttl = (body["expires_in"] as? NSNumber)?.doubleValue ?? (body["expires_in"] as? String).flatMap(Double.init) ?? 0
        return AuthTokens(accessToken: access, refreshToken: body["refresh_token"] as? String ?? "", expiresAt: now + (ttl.isFinite && ttl > 0 ? ttl : 60) * 1000)
    }

    /// Exchanges a Kratos session token for a JWT via Authorization Code + PKCE without a browser.
    /// Only contacts Hydra (`issuer`), the auth service (`accounts`), and the final callback URL (never fetched — only parsed for the auth code).
    /// The session token is sent only to `accounts`; Hydra cookies are sent only back to Hydra. Any other redirect target is rejected.
    static func authorize(_ config: AuthConfig, sessionToken: String, now: Double = Date().timeIntervalSince1970 * 1000) async throws -> AuthTokens {
        let verifier = base64url(random(32))
        let state = base64url(random(16))
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        guard let issuer = URL(string: config.issuer), let bridge = URL(string: config.accounts) else { throw AuthError("bad_config") }
        let hydra = origin(issuer), accounts = origin(bridge)
        var cookies: [(name: String, value: String)] = []
        var address = "\(config.issuer)oauth2/auth?" + form([
            ("response_type", "code"), ("client_id", config.clientId), ("redirect_uri", config.redirectUri), ("scope", config.scope), ("audience", config.audience),
            ("state", state), ("code_challenge", challenge), ("code_challenge_method", "S256"),
        ])
        var code = ""
        for hop in 0..<12 {
            guard let url = URL(string: address) else { throw AuthError("protocol", "bad redirect") }
            let at = origin(url)
            var headers: [String: String] = [:]
            if at == hydra, !cookies.isEmpty { headers["Cookie"] = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }
            // When accounts and Hydra share the same origin, only `/oauth/` paths belong to the auth service.
            if at == accounts, accounts != hydra || url.path.hasPrefix("/oauth/") { headers["X-Session-Token"] = sessionToken }
            let res = try await http(address, headers: headers)
            if at == hydra {
                let fields = res.http.allHeaderFields.reduce(into: [String: String]()) { if let k = $1.key as? String, let v = $1.value as? String { $0[k] = v } }
                for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
                    cookies.removeAll { $0.name == cookie.name }
                    cookies.append((cookie.name, cookie.value))
                }
            }
            guard (300..<400).contains(res.status), let location = res.http.value(forHTTPHeaderField: "Location"), !location.isEmpty else {
                // The auth service renders its sign-in page (HTTP 200) when the session is unrecognized: treat as signed_out.
                throw AuthError(at == accounts && res.status == 200 ? "signed_out" : res.status >= 500 ? "unreachable" : "protocol", "authorize hop \(hop) HTTP \(res.status)")
            }
            guard let next = URL(string: location, relativeTo: url)?.absoluteURL else { throw AuthError("protocol", "bad redirect") }
            let query = { (name: String) in URLComponents(url: next, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
            if next.absoluteString.hasPrefix(config.redirectUri) {
                if let error = query("error"), !error.isEmpty { throw AuthError(error == "access_denied" ? "signed_out" : "protocol", "authorize: \(error)") }
                guard query("state") == state else { throw AuthError("protocol", "state") }
                code = query("code") ?? ""
                guard !code.isEmpty else { throw AuthError("protocol", "no code") }
                break
            }
            let to = origin(next)
            guard to == hydra || to == accounts else { throw AuthError("protocol", "unexpected redirect") }
            // The auth service rejected the session and redirected to its sign-in page (`/oauth/sign-in`).
            if to == accounts, next.path.hasSuffix("/oauth/sign-in") { throw AuthError("signed_out") }
            if to == hydra, next.path.contains("/fallbacks/error") { throw AuthError("protocol", "authorize: \(query("error") ?? "error")") }
            address = next.absoluteString
        }
        guard !code.isEmpty else { throw AuthError("protocol", "too many redirects") }
        return try await tokenRequest(config, [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", config.redirectUri), ("code_verifier", verifier)], now: now, refused: "protocol")
    }

    /// Exchanges a refresh token for a new JWT (and rotated refresh token).
    static func refresh(_ config: AuthConfig, refreshToken: String, now: Double = Date().timeIntervalSince1970 * 1000) async throws -> AuthTokens {
        try await tokenRequest(config, [("grant_type", "refresh_token"), ("refresh_token", refreshToken)], now: now, refused: "signed_out")
    }

    /// Signs out: invalidates the session and revokes the refresh token. Never throws if the server is unreachable (local credentials are still removed); returns true if both succeed.
    static func logout(_ config: AuthConfig, sessionToken: String, refreshToken: String = "") async -> Bool {
        async let session = { () async -> Bool in
            guard let body = try? JSONSerialization.data(withJSONObject: ["session_token": sessionToken]),
                  let res = try? await http("\(config.kratos)self-service/logout/api", method: "DELETE", headers: ["Content-Type": "application/json"], body: body) else { return false }
            return res.status < 400
        }()
        async let revoked = { () async -> Bool in
            guard !refreshToken.isEmpty else { return true }
            guard let res = try? await http("\(config.issuer)oauth2/revoke", method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"],
                                            body: Data(form([("client_id", config.clientId), ("token", refreshToken)]).utf8)) else { return false }
            return res.status < 400
        }()
        let done = await (session, revoked)
        return done.0 && done.1
    }
}

/// Supplies JWTs for server connections. Called before each connection and reconnection:
/// reuses the cached JWT while more than `skewMs` remains; otherwise refreshes via refresh token,
/// or falls back to re-authorizing with the session token if the refresh token expired/was revoked.
/// Throws `signed_out` if the session is also invalid. Concurrent callers coalesce into one request.
actor TokenSource {
    private let config: AuthConfig
    private let sessionToken: String
    private let skewMs: Double
    private let now: @Sendable () -> Double
    private var current: AuthTokens?
    private var pending: Task<String, Error>?

    init(config: AuthConfig, sessionToken: String, skewMs: Double = 60_000, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.config = config
        self.sessionToken = sessionToken
        self.skewMs = skewMs
        self.now = now
    }

    /// `fresh`: bypasses the cached token and fetches a new one (used when the server just rejected the current JWT).
    func get(fresh: Bool = false) async throws -> String {
        if !fresh, let current, current.expiresAt - now() > skewMs { return current.accessToken }
        if let pending { return try await pending.value }
        let task = Task { try await self.renew(fresh: fresh) }
        pending = task
        defer { pending = nil }
        return try await task.value
    }

    private func renew(fresh: Bool) async throws -> String {
        let old = current
        current = nil
        if let old, !old.refreshToken.isEmpty, !fresh {
            do {
                current = try await Auth.refresh(config, refreshToken: old.refreshToken, now: now())
            } catch let error as AuthError where error.code == "signed_out" {
                // Refresh token expired or was revoked: fall through to re-authorize with the session token; propagate reachability errors.
            }
        }
        if current == nil { current = try await Auth.authorize(config, sessionToken: sessionToken, now: now()) }
        return current!.accessToken
    }

    var refreshToken: String { current?.refreshToken ?? "" }
}

/// Persisted account file: `<config-dir>/account.json` (mode 600). Contains the session token; never commit or print.
enum AccountFile {
    struct Saved {
        var server: String
        var id: String
        var email: String
        var sessionToken: String
    }

    static func path(home: String) -> String { "\(home)/account.json" }

    /// Reads the saved account; returns nil if absent, unreadable, or bound to a different server origin (sessions are per-server).
    static func read(home: String, serverOrigin: String) -> Saved? {
        guard let data = FileManager.default.contents(atPath: path(home: home)), let a = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (a["version"] as? NSNumber)?.intValue == 1, a["server"] as? String == serverOrigin, let token = a["sessionToken"] as? String, !token.isEmpty,
              let id = a["id"] as? String else { return nil }
        return Saved(server: serverOrigin, id: id, email: a["email"] as? String ?? "", sessionToken: token)
    }

    /// Atomically writes via a sibling temp file (mode 600) and renames so no partial account file is left behind.
    static func write(home: String, serverOrigin: String, account: AuthAccount) throws {
        let quoted = { (s: String) in String(decoding: (try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("\"\"".utf8), as: UTF8.self) }
        let text = "{\n  \"version\": 1,\n  \"server\": \(quoted(serverOrigin)),\n  \"id\": \(quoted(account.id)),\n  \"email\": \(quoted(account.email)),\n  \"sessionToken\": \(quoted(account.sessionToken))\n}\n"
        let file = path(home: home)
        try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let tmp = "\(file).\(ProcessInfo.processInfo.processIdentifier).tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw AuthError("error", "account file") }
        fchmod(fd, 0o600)
        ChildProcess.writeAll(fd, Data(text.utf8))
        close(fd)
        guard rename(tmp, file) == 0 else { unlink(tmp); throw AuthError("error", "account file") }
    }

    static func remove(home: String) {
        unlink(path(home: home))
    }
}
