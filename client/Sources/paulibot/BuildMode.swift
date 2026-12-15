import Foundation

#if PAULIBOT_LOCKED_OFFICIAL_CLOUD && !PAULIBOT_RELEASE_PACKAGE
#error("PAULIBOT_LOCKED_OFFICIAL_CLOUD requires PAULIBOT_RELEASE_PACKAGE")
#endif
#if PAULIBOT_LOCKED_OFFICIAL_CLOUD && PAULIBOT_ENABLE_LOCAL_CONTROL
#error("PAULIBOT_LOCKED_OFFICIAL_CLOUD and PAULIBOT_ENABLE_LOCAL_CONTROL are mutually exclusive")
#endif

/// Client build flavor (fixed at compile time; policy helpers accept an explicit `mode` parameter so unit tests cover all three flavors).
enum BuildMode: String, CaseIterable, Equatable {
    case officialLocked
    case customPackaged
    case devLocalControl

    static let infoKey = "PauliBotBuildMode"

    #if PAULIBOT_LOCKED_OFFICIAL_CLOUD
    static let current: BuildMode = .officialLocked
    #elseif PAULIBOT_RELEASE_PACKAGE && !PAULIBOT_ENABLE_LOCAL_CONTROL
    static let current: BuildMode = .customPackaged
    #else
    static let current: BuildMode = .devLocalControl
    #endif

    var isPackagedRelease: Bool { self != .devLocalControl }
    var allowsCustomServer: Bool { self != .officialLocked }
    var allowsEnvOverrides: Bool { self == .devLocalControl }
    var allowsFullLocalControl: Bool { self == .devLocalControl }

    var defaultBundleId: String {
        switch self {
        case .officialLocked: return "com.cybopal.paulibot"
        case .customPackaged: return "com.cybopal.paulibot.custom"
        case .devLocalControl: return "com.cybopal.paulibot.dev"
        }
    }

    var defaultHomeSuffix: String {
        switch self {
        case .officialLocked: return ".paulibot"
        case .customPackaged: return ".paulibot-custom"
        case .devLocalControl: return ".paulibot-dev"
        }
    }

    /// Single source of truth for resolving the config directory (shared by AppModel, Control, VoiceTools, and main).
    func resolveAgentHome(userHome: String, env: [String: String], cliHome: String? = nil) -> String {
        if allowsEnvOverrides {
            if let cliHome, !cliHome.isEmpty { return cliHome }
            if let fromEnv = env["PAULIBOT_HOME"], !fromEnv.isEmpty { return fromEnv }
        }
        return "\(userHome)/\(defaultHomeSuffix)"
    }

    /// Single source of truth for resolving the working directory (shared by AppModel and main).
    func resolveWorkDir(userHome: String, env: [String: String], cliWork: String? = nil) -> String {
        if allowsEnvOverrides {
            if let cliWork, !cliWork.isEmpty { return cliWork }
            if let fromEnv = env["PAULIBOT_WORK_DIR"], !fromEnv.isEmpty { return fromEnv }
        }
        return "\(userHome)/Documents/PauliBot"
    }

    /// Single source of truth for resolving an extra test CA certificate path (used by DeviceSocket.ExtraTrust).
    func resolveTestCAFile(env: [String: String]) -> String? {
        guard allowsEnvOverrides, let path = env["PAULIBOT_TEST_CA_FILE"], !path.isEmpty else { return nil }
        return path
    }

    /// Allows cleartext HTTP account sign-in to non-loopback hosts only in devLocalControl when
    /// PAULIBOT_ALLOW_INSECURE_DEV_HTTP=1 is explicitly set (for local dev or non-TLS test servers);
    /// always returns false in officialLocked and customPackaged.
    func allowsInsecureDevHTTP(env: [String: String]) -> Bool {
        guard allowsEnvOverrides else { return false }
        return env["PAULIBOT_ALLOW_INSECURE_DEV_HTTP"] == "1"
    }
}

/// CLI subcommand resolver and explicit allowlist (handles Finder double-click with no args or `-psn_*` args).
enum CLICommand {
    static func resolve(args: [String], inBundle: Bool) -> [String] {
        if inBundle, args.first?.hasPrefix("-") ?? true {
            return ["app"] + args
        }
        return args.isEmpty ? ["serve"] : args
    }

    static func isAllowed(_ resolvedArgs: [String], mode: BuildMode = .current) -> Bool {
        guard let cmd = resolvedArgs.first else { return false }
        // Accept only the exact preflight command, even in development builds.
        if cmd == "permission-preflight" { return resolvedArgs.count == 1 }
        switch mode {
        case .devLocalControl:
            return true
        case .officialLocked:
            switch cmd {
            case "app", "selfcheck": return true
            case "ctl": return ctlSubcommand(Array(resolvedArgs.dropFirst())) == "show"
            default: return false
            }
        case .customPackaged:
            switch cmd {
            case "app", "selfcheck": return true
            case "ctl":
                guard let sub = ctlSubcommand(Array(resolvedArgs.dropFirst())) else { return false }
                return ["status", "show", "quit", "relaunch"].contains(sub)
            default: return false
            }
        }
    }

    static func ctlSubcommand(_ rest: [String]) -> String? {
        var i = 0
        while i < rest.count {
            if rest[i] == "--home" { i += 2; continue }
            return rest[i]
        }
        return nil
    }
}

/// Explicit method allowlist for the local Unix socket (helper-<pid>.sock).
enum SocketPolicy {
    static let internalDeviceMethods: Set<String> = [
        "hello", "configure", "observe", "act", "shot", "text", "apps", "frontmost",
        "hud", "event", "hud_buttons", "modifiers",
    ]

    static func isAllowed(method: String, params: Any?, peerIsSelf: Bool, mode: BuildMode = .current) -> Bool {
        if mode == .devLocalControl { return true }
        if peerIsSelf { return internalDeviceMethods.contains(method) }
        switch mode {
        case .officialLocked:
            guard method == "gui_action", let name = (params as? [String: Any])?["name"] as? String else { return false }
            return name == "show"
        case .customPackaged:
            if method == "gui_status" { return true }
            guard method == "gui_action", let name = (params as? [String: Any])?["name"] as? String else { return false }
            return ["show", "quit", "relaunch"].contains(name)
        case .devLocalControl:
            return true
        }
    }
}

/// In-memory confirmation state machine for unofficial custom servers (never persisted to disk; does not exempt loopback hosts).
struct CustomServerConfirmation: Equatable {
    private(set) var confirmedFingerprint: String? = nil

    func needsConfirmation(isProduction: Bool, fingerprint: String) -> Bool {
        guard !isProduction else { return false }
        return confirmedFingerprint != fingerprint
    }

    mutating func confirm(fingerprint: String) {
        confirmedFingerprint = fingerprint
    }

    mutating func reset() {
        confirmedFingerprint = nil
    }
}
