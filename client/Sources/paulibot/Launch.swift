import AppKit
import Foundation

/// Startup utilities used when launched as a `.app` bundle from Finder, Spotlight, or Dock (without a terminal):
/// resolves the login shell environment (`PATH`, proxy vars), redirects logs to disk, enforces single-instance locking, and handles relaunch.
/// Skipped when running the raw binary directly from a terminal.
enum Launch {
    /// Whether running inside a `.app` bundle (Finder launch) rather than as a standalone binary from a terminal.
    static var inBundle: Bool { Bundle.main.bundlePath.hasSuffix(".app") }

    /// Whether macOS App Translocation placed this bundle in a temporary read-only path (e.g., opened directly from Downloads or a DMG).
    /// Translocated paths change on every launch and cannot retain System Settings permissions. Pure function, tested directly by `selfcheck`.
    static func isTranslocated(bundlePath: String = Bundle.main.bundlePath) -> Bool {
        bundlePath.contains("/AppTranslocation/")
    }

    /// User-facing application name referenced in permission prompts across all locales.
    static var appDisplayName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "PauliBot"
    }

    /// App version from `Info.plist` (`CFBundleShortVersionString`), e.g. `20261113.2604c8b` (with `-dirty` for uncommitted changes).
    /// Returns `nil` when running an unbundled binary directly from a terminal.
    static var appVersion: String? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Redirects `stderr` to `logs/panel.log` when launched without a terminal, rotating to `.1` once it exceeds 2 MB.
    static func redirectStderrToLog(home: String) {
        let dir = home + "/logs"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/panel.log"
        if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int, size > 2_000_000 {
            try? fm.removeItem(atPath: path + ".1")
            try? fm.moveItem(atPath: path, toPath: path + ".1")
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        dup2(fd, STDERR_FILENO)
        close(fd)
        log("=== Panel launch \(Date()) pid \(ProcessInfo.processInfo.processIdentifier) ===")
    }

    /// Terminates and relaunches the app bundle (required after granting Screen Recording permission). Waits for this PID to exit before opening the new instance.
    /// Preserves launch arguments (such as `--home` for automated tests); Finder launches pass no extra arguments.
    static func relaunch() {
        guard inBundle else { return }
        let script = "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done; shift; exec /usr/bin/open -n \"$@\""
        let passed = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundlePath] + (passed.isEmpty ? [] : ["--args"] + passed)
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        NSApplication.shared.terminate(nil)
    }

    /// Reveals the running `.app` bundle in Finder so the user can drag or add it to System Settings (skipped when translocated).
    @MainActor
    static func revealInFinder() {
        guard inBundle, !isTranslocated() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

/// System Settings Privacy & Security panes.
enum PrivacyPane: String {
    case accessibility = "Privacy_Accessibility"
    case screen = "Privacy_ScreenCapture"
    var url: URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")! }
}

/// Resolves the user's login shell environment. Apps launched from Finder inherit only a minimal launchd environment
/// (missing Homebrew paths and proxy variables configured in `.zshrc`), which commands executed on the user's machine need.
/// Follows the same approach as VS Code by spawning an interactive login shell to read its environment.
enum ShellEnvironment {
    static let marker = "__PAULIBOT_ENV_MARK_7c1f__"

    /// Parses `printf MARK; env -0; printf MARK` output: NUL-delimited `KEY=VALUE` entries between markers, ignoring any shell rc noise outside them.
    static func parse(_ output: Data) -> [String: String] {
        let text = String(decoding: output, as: UTF8.self)
        let parts = text.components(separatedBy: marker + "\n")
        guard parts.count >= 3 else { return [:] }
        var out: [String: String] = [:]
        for entry in parts[1].split(separator: "\0", omittingEmptySubsequences: true) {
            guard let eq = entry.firstIndex(of: "="), eq != entry.startIndex else { continue }
            let key = String(entry[..<eq])
            guard let first = key.first, first.isLetter || first == "_", key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
            out[key] = String(entry[entry.index(after: eq)...])
        }
        return out
    }

    /// Session-scoped shell variables that should not be merged into the app environment.
    static let sessionOnly: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_"]

    /// Merges login shell variables into the process environment without overwriting launchd-provided vars (`TMPDIR`, `HOME`, etc.).
    /// Prepends login shell `PATH` entries ahead of any unique entries from the process `PATH`.
    static func merged(process: [String: String], login: [String: String]) -> [String: String] {
        var env = process
        for (k, v) in login where env[k] == nil && !sessionOnly.contains(k) { env[k] = v }
        if let loginPath = login["PATH"] {
            var seen = Set<String>()
            var parts: [String] = []
            for p in (loginPath + ":" + (process["PATH"] ?? "")).split(separator: ":") where seen.insert(String(p)).inserted { parts.append(String(p)) }
            env["PATH"] = parts.joined(separator: ":")
        }
        return env
    }

    static func userShell() -> String {
        if let pw = getpwuid(getuid()), let s = pw.pointee.pw_shell {
            let shell = String(cString: s)
            if FileManager.default.isExecutableFile(atPath: shell) { return shell }
        }
        return "/bin/zsh"
    }

    /// Spawns an interactive login shell (`-l -i`) to read environment variables, timing out after `timeout` seconds and returning `nil` on failure.
    /// Runs on a background queue and invokes `completion` on that queue.
    static func resolve(timeout: TimeInterval = 8, completion: @escaping ([String: String]?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: userShell())
            p.arguments = ["-l", "-i", "-c", "printf '%s\\n' '\(marker)'; /usr/bin/env -0; printf '%s\\n' '\(marker)'"]
            var env = ProcessInfo.processInfo.environment
            env["PAULIBOT_RESOLVING_ENV"] = "1"   // Allows shell rc files to skip heavy prompt/completion setup
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            let done = DispatchSemaphore(value: 0)
            p.terminationHandler = { _ in done.signal() }
            do { try p.run() } catch { return completion(nil) }
            // Drain stdout concurrently to prevent the shell from blocking on a full pipe buffer.
            var data = Data()
            let readDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                data = pipe.fileHandleForReading.readDataToEndOfFile()
                readDone.signal()
            }
            if done.wait(timeout: .now() + timeout) == .timedOut {
                p.terminate()
                log("Timed out reading login shell environment (\(Int(timeout))s); falling back to process environment")
                return completion(nil)
            }
            _ = readDone.wait(timeout: .now() + 2)
            let parsed = parse(data)
            completion(parsed.isEmpty ? nil : parsed)
        }
    }
}

/// Single-instance guard using `flock` on `<agentHome>/panel.lock`. Automatically released by the kernel on exit or crash.
enum SingleInstance {
    enum Result {
        case acquired(fd: Int32)
        case busy(pid: Int32?)
    }

    static func acquire(home: String) -> Result {
        // O_CLOEXEC prevents child processes spawned by this app from inheriting the lock fd and keeping the lock held after exit.
        let fd = open(home + "/panel.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .acquired(fd: -1) }   // If the lock file cannot be opened, proceed without blocking launch
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            var buffer = [UInt8](repeating: 0, count: 32)
            let n = read(fd, &buffer, 31)
            close(fd)
            let pid = n > 0 ? Int32(String(decoding: buffer[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) : nil
            return .busy(pid: pid)
        }
        ftruncate(fd, 0)
        let mine = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = mine.withCString { write(fd, $0, strlen($0)) }
        return .acquired(fd: fd)
    }

    /// Asks the already-running panel instance to bring itself forward via `gui_action` (`show`) over its local socket. Safely ignored by older versions.
    static func askToShow(home: String, pid: Int32) {
        _ = PanelControl.request(socket: "\(home)/helper-\(pid).sock", method: "gui_action", params: ["name": "show"], timeout: 1)
    }
}
