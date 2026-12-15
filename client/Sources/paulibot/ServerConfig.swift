import Foundation

/// Server connection configuration. The client app handles UI, screen reading, and local execution,
/// connecting to the cloud server over WebSocket.
///
/// Build modes (`BuildMode`):
/// - `officialLocked`: always connects to the official production endpoint for the current `Edition` (`intl` / `cn`) over HTTPS:443 with account login; ignores `server.json` and env overrides.
/// - `customPackaged`: allows configuring a custom host/IP, port, and TLS toggle in Settings > Server (persisted in `server.json`); ignores `PAULIBOT_SERVER_*` env overrides.
/// - `devLocalControl`: reads `server.json` and honors `PAULIBOT_SERVER_*` environment overrides (for local development and automated tests).
///
/// Config path: `<agentHome>/server.json`. Defaults to the edition's production endpoint when absent or missing `host`. Custom server example:
///   { "host": "pauli.example.com", "port": 443, "tls": true, "path": "/v1/connect", "auth": "account" }
/// - host: valid hostname, IPv4, or bracketed IPv6 literal
/// - port, tls: defaults to 443 with TLS or 80 without (non-loopback account login requires TLS)
/// - path: WebSocket endpoint path, defaults to `/v1/connect`
/// - auth: defaults to `"account"` (see `Account.swift`); `"token"` enables static token auth for local test deployments
/// - tokenFile: path to static token file, defaults to `<agentHome>/server.token` (mode 0600)
struct ServerConfig: Equatable {
    var host: String
    var port: Int
    var tls: Bool
    var path = ServerConfig.defaultPath
    var tokenFile: String
    /// Authentication mode: `"account"` (email/password login, default; see `Account.swift`)
    /// or `"token"` (static token configured in `server.json` for local test deployments).
    enum Auth: String { case account, token }
    var auth = Auth.account

    static let defaultPath = "/v1/connect"
    static func file(agentHome: String) -> String { "\(agentHome)/server.json" }
    static func defaultTokenFile(agentHome: String) -> String { "\(agentHome)/server.token" }

    init(host: String, port: Int, tls: Bool, agentHome: String) {
        self.host = host
        self.port = port
        self.tls = tls
        self.tokenFile = Self.defaultTokenFile(agentHome: agentHome)
    }

    /// Official production server for the given edition: HTTPS on port 443, default path, account auth.
    static func production(agentHome: String, edition: Edition = .current) -> ServerConfig {
        ServerConfig(host: edition.productionHost, port: 443, tls: true, agentHome: agentHome)
    }

    /// Returns whether this config matches the edition's official production server.
    func isProduction(edition: Edition = .current) -> Bool {
        host.lowercased() == edition.productionHost && port == 443 && tls && path == Self.defaultPath && auth == .account
    }

    /// Validates a bare hostname or IP literal (bracketed IPv6) with no scheme, port, or path.
    static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { return host.dropFirst().dropLast().allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." } }
        return host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    /// Matches literal addresses (IPv4 dotted quad, bracketed IPv6, or `localhost`); returns false for hostnames.
    static func isAddressLiteral(_ host: String) -> Bool {
        if host.lowercased() == "localhost" { return true }
        if host.hasPrefix("["), host.hasSuffix("]") {
            let inner = host.dropFirst().dropLast()
            return inner.contains(":") && inner.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in (1...3).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isNumber } && Int(part)! <= 255 }
    }

    /// Returns whether the host is a local loopback address (allowed without TLS for local development/testing).
    static func isLoopbackHost(_ host: String) -> Bool {
        paulibot.Auth.isLoopbackHost(host)
    }

    /// Loads the effective server configuration:
    /// - `officialLocked`: always returns the edition's official production config, ignoring `server.json` and env vars.
    /// - `customPackaged`: reads `server.json` (custom host/IP, port, TLS), ignoring `PAULIBOT_SERVER_*` env vars.
    /// - `devLocalControl`: reads `server.json` with `PAULIBOT_SERVER_*` env overrides (for testing and local dev).
    /// Returns `nil` if the configured or overridden host/port is invalid.
    static func load(agentHome: String, env: [String: String], edition: Edition = .current, mode: BuildMode = .current) -> ServerConfig? {
        guard mode.allowsCustomServer else { return production(agentHome: agentHome, edition: edition) }
        let effectiveEnv = mode.allowsEnvOverrides ? env : [:]
        var json: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: file(agentHome: agentHome)), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { json = o }
        let text = { (key: String) -> String? in effectiveEnv[key].flatMap { $0.isEmpty ? nil : $0 } }
        let savedHostRaw = (json["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedHost = savedHostRaw.flatMap { $0.isEmpty ? nil : $0 }
        var config = production(agentHome: agentHome, edition: edition)
        if let host = text("PAULIBOT_SERVER_HOST")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? savedHost {
            let tls = text("PAULIBOT_SERVER_TLS").map { $0 != "0" && $0.lowercased() != "false" } ?? (json["tls"] as? Bool ?? true)
            let port = text("PAULIBOT_SERVER_PORT").flatMap { Int($0) } ?? (json["port"] as? NSNumber)?.intValue ?? (tls ? 443 : 80)
            guard validHost(host), (1...65535).contains(port) else { return nil }
            config = ServerConfig(host: host, port: port, tls: tls, agentHome: agentHome)
        } else {
            // Production endpoint: allow port/TLS overrides only when env overrides are enabled (for testing).
            if let tls = text("PAULIBOT_SERVER_TLS").map({ $0 != "0" && $0.lowercased() != "false" }) { config.tls = tls }
            if let raw = text("PAULIBOT_SERVER_PORT") {
                guard let port = Int(raw), (1...65535).contains(port) else { return nil }
                config.port = port
            }
        }
        if let path = text("PAULIBOT_SERVER_PATH") ?? json["path"] as? String, path.hasPrefix("/"), !path.contains(where: \.isWhitespace) { config.path = path }
        if let file = text("PAULIBOT_SERVER_TOKEN_FILE") ?? json["tokenFile"] as? String, file.hasPrefix("/") { config.tokenFile = file }
        if (text("PAULIBOT_SERVER_AUTH") ?? json["auth"] as? String) == Auth.token.rawValue { config.auth = .token }
        return config
    }

    /// Device WebSocket connection URL.
    var url: String { "\(tls ? "wss" : "ws")://\(host):\(port)\(path)" }
    /// Speech recognition WebSocket endpoint (same host, fixed `/v1/asr` path).
    var asrURL: String { "\(tls ? "wss" : "ws")://\(host):\(port)/v1/asr" }
    /// Auth service origin on the same host: `https://host[:port]` (omitting default ports, lowercase host).
    /// Must match `DeviceClient`'s `serverOrigin` because `account.json` keys sessions by origin.
    var origin: String { "\(tls ? "https" : "http")://\(host.lowercased())\(port == (tls ? 443 : 80) ? "" : ":\(port)")" }

    /// Loopback address: plaintext traffic stays on this machine.
    var isLoopback: Bool { Self.isLoopbackHost(host) }

    /// Whether account login is permitted: non-loopback servers require TLS unless `allowInsecureHTTP` is explicitly enabled in `devLocalControl`.
    func allowsAccountLogin(allowInsecureHTTP: Bool) -> Bool {
        tls || isLoopback || allowInsecureHTTP
    }

    var allowsAccountLogin: Bool { allowsAccountLogin(allowInsecureHTTP: false) }

    /// In-memory confirmation fingerprint for unofficial custom servers (invalidated if URL, auth mode, or token file changes).
    var confirmationFingerprint: String { "\(url)|\(auth.rawValue)|\(tokenFile)" }

    /// Returns whether the configured token file exists and is non-empty.
    var tokenExists: Bool {
        guard let text = try? String(contentsOfFile: tokenFile, encoding: .utf8) else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Persists `server.json` and, if provided, writes the static token file with mode 0600. Returns `false` on write failure.
    /// Writes an empty JSON object for production endpoints so host updates automatically follow the app edition.
    func save(agentHome: String, token: String?, edition: Edition = .current) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: agentHome, withIntermediateDirectories: true)
        var json: [String: Any] = [:]
        if !isProduction(edition: edition) {
            json = ["host": host, "port": port, "tls": tls]
            if path != Self.defaultPath { json["path"] = path }
            if tokenFile != Self.defaultTokenFile(agentHome: agentHome) { json["tokenFile"] = tokenFile }
            if auth == .token { json["auth"] = Auth.token.rawValue }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              (try? data.write(to: URL(fileURLWithPath: Self.file(agentHome: agentHome)), options: .atomic)) != nil else { return false }
        if let token {
            try? fm.removeItem(atPath: tokenFile)
            guard fm.createFile(atPath: tokenFile, contents: Data("\(token)\n".utf8), attributes: [.posixPermissions: 0o600]) else { return false }
        }
        return true
    }
}

extension AppModel {
    /// Server diagnostics exposed in `gui_state` (`server` key) for tests and scripts; never includes tokens.
    /// `url` is the currently connected server (null if disconnected); `configuredUrl` is the saved config (may differ before reconnecting).
    var serverDebugState: [String: Any] {
        // edition: client edition (cn / intl); developer: whether custom servers are allowed; production: whether configured for official production.
        var out: [String: Any] = ["configured": false, "url": connectedServerURL ?? NSNull(), "note": serverNote, "edition": Edition.current.rawValue, "mode": BuildMode.current.rawValue, "developer": BuildMode.current.allowsCustomServer, "production": false]
        if let c = ServerConfig.load(agentHome: agentHome, env: baseEnvironment ?? ProcessInfo.processInfo.environment) {
            out.merge(["configured": true, "configuredUrl": c.url, "host": c.host, "port": c.port, "tls": c.tls, "tokenSet": c.tokenExists, "production": c.isProduction()]) { _, new in new }
            // Sign-in state and account email; never includes any tokens.
            let account = SavedAccount.load(agentHome: agentHome, origin: c.origin)
            out.merge(["auth": c.auth.rawValue, "signedIn": account != nil, "account": account?.email ?? ""]) { _, new in new }
        }
        return out
    }
}
