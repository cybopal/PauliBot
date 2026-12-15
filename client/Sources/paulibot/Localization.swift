import AppKit
import CL10nFallback
import Foundation
import SwiftUI

// UI language: Chinese or English, selectable in Settings > Interface (`language` in gui.json).
// Defaults to Chinese if the system's preferred language is Chinese (Simplified or Traditional), otherwise English.
// The panel syncs the active language to the server so prompts and replies match.

enum UILanguage: String, CaseIterable, Identifiable {
    case zh, en
    var id: String { rawValue }

    /// Native display name for each language option so users can recognize it regardless of the active UI language.
    var label: String { self == .zh ? "中文" : "English" }

    /// Candidate `.lproj` directory names inside resource bundles (SwiftPM lowercases `zh-Hans.lproj` to `zh-hans.lproj`; both are checked).
    var lprojCandidates: [String] { self == .zh ? ["zh-Hans", "zh-hans"] : ["en"] }

    var locale: Locale { Locale(identifier: self == .zh ? "zh_Hans" : "en") }

    /// Derives the default language from the primary system preferred language (`zh*` -> `.zh`, otherwise `.en`). `PAULIBOT_LANG=zh|en` overrides for automated tests.
    static func system(preferred: [String] = Locale.preferredLanguages, env: [String: String] = ProcessInfo.processInfo.environment) -> UILanguage {
        if let forced = env["PAULIBOT_LANG"].flatMap(UILanguage.init(rawValue:)) { return forced }
        return (preferred.first ?? "").lowercased().hasPrefix("zh") ? .zh : .en
    }

    /// Active UI language; initialized from settings at startup (`AppModel.applyLanguage`) and updated immediately on change.
    static var current: UILanguage = system()
}

/// Dynamically loads the `.lproj` bundle for the active `UILanguage` to support live language switching without restarting.
/// Supports both packaged `.app` bundles (`Contents/Resources/<lang>.lproj`) and unbundled builds (`PauliBot_paulibot.bundle`).
/// Never calls SwiftPM's `Bundle.module` (which fatal-errors if missing); falls back silently to embedded English strings when no resource bundle is found.
enum L10n {
    private static let lock = NSLock()
    private static var cache: [UILanguage: Bundle?] = [:]
    private static let missingSentinel = "\u{0000}__PAULIBOT_L10N_MISSING__"

    /// Compile-time embedded `en.lproj/Localizable.strings` (via `CL10nFallback`), lazily parsed only when on-disk bundles are unavailable.
    private static let embeddedEnglish: [String: String] = {
        var length: Int = 0
        guard let ptr = paulibot_l10n_en_bytes(&length), length > 0 else { return [:] }
        let data = Data(bytes: ptr, count: length)
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String]) ?? [:]
    }()

    static func bundle(for lang: UILanguage) -> Bundle? {
        lock.lock()
        if let idx = cache.index(forKey: lang) {
            let cached = cache[idx].value
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = resolveBundle(for: lang)
        lock.lock()
        cache[lang] = resolved
        lock.unlock()
        return resolved
    }

    private static func resolveBundle(for lang: UILanguage) -> Bundle? {
        func findLproj(in container: Bundle) -> Bundle? {
            for name in lang.lprojCandidates {
                if let url = container.url(forResource: name, withExtension: "lproj"),
                   let bundle = Bundle(url: url),
                   bundle.url(forResource: "Localizable", withExtension: "strings") != nil {
                    return bundle
                }
            }
            return nil
        }
        // 1. Packaged .app bundle: load directly from Contents/Resources/<lang>.lproj
        if let bundle = findLproj(in: .main) {
            return bundle
        }
        // 2. Unbundled binary: search next to Bundle.main, executable directory, and symlink-resolved directory for PauliBot_paulibot.bundle
        var searchDirs: [URL] = [Bundle.main.bundleURL]
        if let execURL = Bundle.main.executableURL {
            let execDir = execURL.deletingLastPathComponent()
            if !searchDirs.contains(execDir) { searchDirs.append(execDir) }
            let realDir = execURL.resolvingSymlinksInPath().deletingLastPathComponent()
            if !searchDirs.contains(realDir) { searchDirs.append(realDir) }
        }
        for dir in searchDirs {
            let candidate = dir.appendingPathComponent("PauliBot_paulibot.bundle")
            if let resBundle = Bundle(url: candidate), let bundle = findLproj(in: resBundle) {
                return bundle
            }
        }
        return nil
    }

    static func string(forKey key: String, language: UILanguage = UILanguage.current) -> String {
        if let b = bundle(for: language) {
            let value = b.localizedString(forKey: key, value: missingSentinel, table: "Localizable")
            if value != missingSentinel { return value }
        }
        if language != .en, let fallback = bundle(for: .en) {
            let value = fallback.localizedString(forKey: key, value: missingSentinel, table: "Localizable")
            if value != missingSentinel { return value }
        }
        return embeddedEnglish[key] ?? key
    }
}

/// Looks up a localized UI string for the current `UILanguage`, falling back to embedded English if bundles are missing.
func L(_ key: String) -> String {
    L10n.string(forKey: key, language: UILanguage.current)
}

/// Looks up and formats a localized UI string, converting all arguments to `String` for `%@` / `%n$@` placeholders to avoid vararg type mismatches.
func L(_ key: String, _ args: CustomStringConvertible...) -> String {
    let format = L10n.string(forKey: key, language: UILanguage.current)
    guard !args.isEmpty else { return format }
    let cArgs: [CVarArg] = args.map { String(describing: $0) }
    return String(format: format, locale: UILanguage.current.locale, arguments: cArgs)
}

/// Wraps a string in locale-appropriate quotation marks.
func quoted(_ s: String) -> String { L("common.quoted", s) }
