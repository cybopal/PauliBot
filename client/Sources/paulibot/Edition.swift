import Foundation

/// Client edition: `cn` connects to the China production environment; `intl` (default) connects to the international one.
/// Fixed at build time (`bin/build-app --edition cn|intl`, stored under `PauliBotEdition` in Info.plist) and not user-switchable.
/// Bare `swift build` binaries (CLI / automated tests) have no Info.plist and fall back to `PAULIBOT_EDITION`, defaulting to `.intl`.
/// Packaged `.app` bundles always honor Info.plist and ignore the environment variable.
enum Edition: String, CaseIterable {
    case cn, intl

    static let infoKey = "PauliBotEdition"
    static let current = resolve(info: Bundle.main.infoDictionary, env: ProcessInfo.processInfo.environment)

    static func resolve(info: [String: Any]?, env: [String: String]) -> Edition {
        if let packaged = (info?[infoKey] as? String).flatMap(Edition.init(rawValue:)) { return packaged }
        return env["PAULIBOT_EDITION"].flatMap(Edition.init(rawValue:)) ?? .intl
    }

    /// Production server host for this edition (always HTTPS on port 443; see ServerConfig.production).
    var productionHost: String {
        switch self {
        case .cn: return "pauli-bot.cybopal.net"
        case .intl: return "pauli-bot.cybopal.bot"
        }
    }

    /// Allowed authentication-origin allowlist for official cloud builds (`/v1/auth-config` issuer/kratos/accounts must match).
    var allowedAuthOrigins: Set<String> {
        ["https://\(productionHost)"]
    }

    /// Edition tag shown in Settings > About: omitted for international builds, displayed for CN builds.
    var displayName: String? {
        switch self {
        case .cn: return L("edition.cn_label")
        case .intl: return nil
        }
    }
}

/// Whether this is an internal draft build with unfinalized legal documents (written into Info.plist by the build script).
/// Release packages for external users omit this key (evaluates to false).
enum InternalDraft {
    static let infoKey = "PauliBotInternalDraft"
    static let enabled = resolve(info: Bundle.main.infoDictionary)

    static func resolve(info: [String: Any]?) -> Bool {
        (info?[infoKey] as? Bool) == true
    }
}

/// Public Privacy Policy, Terms of Service, and optional support links for the international Beta edition; hidden on CN builds and custom servers.
/// Settings currently displays only Privacy Policy and Terms (`supportEmail` remains nil); set `supportEmail` later to expose a `mailto:` link.
enum LegalLinks {
    static let supportEmail: String? = nil

    static func privacyPolicy(for edition: Edition = Edition.current, isProduction: Bool = true) -> URL? {
        guard isProduction else { return nil }
        switch edition {
        case .cn: return nil
        case .intl: return URL(string: "https://lab.cybopal.com/products/paulibot/privacy")!
        }
    }

    static func termsOfService(for edition: Edition = Edition.current, isProduction: Bool = true) -> URL? {
        guard isProduction else { return nil }
        switch edition {
        case .cn: return nil
        case .intl: return URL(string: "https://lab.cybopal.com/products/paulibot/terms")!
        }
    }

    static func supportURL(for edition: Edition = Edition.current, isProduction: Bool = true) -> URL? {
        guard isProduction, edition == .intl,
              let email = supportEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty else { return nil }
        return URL(string: "mailto:\(email)")
    }
}
