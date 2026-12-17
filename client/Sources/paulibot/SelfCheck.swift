import AppKit
import Carbon.HIToolbox
import Foundation
import os

/// `paulibot selfcheck`: offline self-test requiring no screen access, permissions, or server connection.
/// Exits 0 if all checks pass; prints failures and exits 1 otherwise.
enum SelfCheck {
    static func run(args: [String] = []) -> Int32 {
        if args.first == "--verify-packaged-env" {
            return verifyPackagedEnv()
        }
        if args.first == "--verify-packaged-socket", args.count >= 2 {
            return verifyPackagedSocket(args[1])
        }
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }

        // Target self-exclusion (Apps.isSelf): never read or act on our own windows.
        let bundles: [Int32: String] = [200: "com.example.other", 300: "com.cybopal.paulibot"]
        let isSelf = { (pid: Int32?, bundle: String?) in
            Apps.isSelf(pid: pid, bundleId: bundle, ownPid: 100, ownBundleId: "com.cybopal.paulibot", bundleOf: { bundles[$0] })
        }
        expect(isSelf(100, nil), "own PID is recognized as self")
        expect(isSelf(nil, "com.cybopal.paulibot"), "own bundle ID is recognized as self")
        expect(isSelf(nil, "COM.CYBOPAL.PAULIBOT"), "bundle ID matching is case-insensitive")
        expect(isSelf(300, nil), "another instance with the same bundle ID is recognized as self")
        expect(!isSelf(200, nil), "another app's PID is not self")
        expect(!isSelf(nil, "com.example.other"), "another app's bundle ID is not self")
        expect(!isSelf(nil, nil), "unspecified target is not self (defaults to frontmost app)")
        expect(!isSelf(999, nil), "process with unknown bundle ID is not self")
        expect(!Apps.isSelf(pid: 200, bundleId: nil, ownPid: 100, ownBundleId: nil, bundleOf: { bundles[$0] }), "unbundled CLI process matches by PID only")
        for bid in ["com.cybopal.paulibot", "com.cybopal.paulibot.custom", "com.cybopal.paulibot.dev"] {
            let tierBundles: [Int32: String] = [200: "com.example.other", 300: bid]
            let check = { (pid: Int32?, b: String?) in Apps.isSelf(pid: pid, bundleId: b, ownPid: 100, ownBundleId: bid, bundleOf: { tierBundles[$0] }) }
            expect(check(nil, bid) && check(nil, bid.uppercased()) && check(300, nil) && !check(200, "com.example.other"), "Apps.isSelf recognizes build-tier bundle ID \(bid)")
        }

        // Three-tier BuildMode, path resolution, CLI allowlist, socket policy, and custom-server confirmation state machine.
        expect(BuildMode.officialLocked.defaultBundleId == "com.cybopal.paulibot" && BuildMode.officialLocked.defaultHomeSuffix == ".paulibot"
               && !BuildMode.officialLocked.allowsCustomServer && !BuildMode.officialLocked.allowsEnvOverrides && !BuildMode.officialLocked.allowsFullLocalControl,
               "officialLocked default identity and capability boundaries")
        expect(BuildMode.customPackaged.defaultBundleId == "com.cybopal.paulibot.custom" && BuildMode.customPackaged.defaultHomeSuffix == ".paulibot-custom"
               && BuildMode.customPackaged.allowsCustomServer && !BuildMode.customPackaged.allowsEnvOverrides && !BuildMode.customPackaged.allowsFullLocalControl,
               "customPackaged default identity and capability boundaries")
        expect(BuildMode.devLocalControl.defaultBundleId == "com.cybopal.paulibot.dev" && BuildMode.devLocalControl.defaultHomeSuffix == ".paulibot-dev"
               && BuildMode.devLocalControl.allowsCustomServer && BuildMode.devLocalControl.allowsEnvOverrides && BuildMode.devLocalControl.allowsFullLocalControl,
               "devLocalControl default identity and capability boundaries")
        let evilEnv = ["PAULIBOT_HOME": "/tmp/evil-home", "PAULIBOT_WORK_DIR": "/tmp/evil-work", "PAULIBOT_TEST_CA_FILE": "/tmp/evil-ca.pem"]
        for mode in [BuildMode.officialLocked, .customPackaged] {
            expect(mode.resolveAgentHome(userHome: "/Users/alice", env: evilEnv, cliHome: "/tmp/cli-home") == "/Users/alice/\(mode.defaultHomeSuffix)",
                   "\(mode.rawValue) ignores PAULIBOT_HOME and --home")
            expect(mode.resolveWorkDir(userHome: "/Users/alice", env: evilEnv, cliWork: "/tmp/cli-work") == "/Users/alice/Documents/PauliBot",
                   "\(mode.rawValue) ignores PAULIBOT_WORK_DIR and --work")
            expect(mode.resolveTestCAFile(env: evilEnv) == nil, "\(mode.rawValue) ignores PAULIBOT_TEST_CA_FILE")
        }
        expect(BuildMode.devLocalControl.resolveAgentHome(userHome: "/Users/alice", env: evilEnv) == "/tmp/evil-home"
               && BuildMode.devLocalControl.resolveAgentHome(userHome: "/Users/alice", env: evilEnv, cliHome: "/tmp/cli-home") == "/tmp/cli-home"
               && BuildMode.devLocalControl.resolveAgentHome(userHome: "/Users/alice", env: [:]) == "/Users/alice/.paulibot-dev",
               "devLocalControl allows PAULIBOT_HOME and --home overrides")
        expect(BuildMode.devLocalControl.resolveWorkDir(userHome: "/Users/alice", env: evilEnv) == "/tmp/evil-work"
               && BuildMode.devLocalControl.resolveWorkDir(userHome: "/Users/alice", env: evilEnv, cliWork: "/tmp/cli-work") == "/tmp/cli-work"
               && BuildMode.devLocalControl.resolveWorkDir(userHome: "/Users/alice", env: [:]) == "/Users/alice/Documents/PauliBot",
               "devLocalControl allows PAULIBOT_WORK_DIR and --work overrides")
        expect(BuildMode.devLocalControl.resolveTestCAFile(env: evilEnv) == "/tmp/evil-ca.pem"
               && BuildMode.devLocalControl.resolveTestCAFile(env: [:]) == nil,
               "devLocalControl allows PAULIBOT_TEST_CA_FILE")
        expect(!BuildMode.officialLocked.allowsInsecureDevHTTP(env: ["PAULIBOT_ALLOW_INSECURE_DEV_HTTP": "1"])
               && !BuildMode.customPackaged.allowsInsecureDevHTTP(env: ["PAULIBOT_ALLOW_INSECURE_DEV_HTTP": "1"])
               && !BuildMode.devLocalControl.allowsInsecureDevHTTP(env: [:])
               && BuildMode.devLocalControl.allowsInsecureDevHTTP(env: ["PAULIBOT_ALLOW_INSECURE_DEV_HTTP": "1"]),
               "PAULIBOT_ALLOW_INSECURE_DEV_HTTP only activates in devLocalControl when set to 1; always disabled in packaged builds")
        for packagedMode in [BuildMode.officialLocked, .customPackaged] {
            let devCfg = try? DeviceClient.Config(
                environment: [
                    "PAULIBOT_ACCOUNT_HOME": "/tmp/a",
                    "PAULIBOT_GATEWAY_URL": "wss://example.com/v1/connect",
                    "PAULIBOT_TEST_ENV": #"{"x":"1"}"#,
                    "PAULIBOT_DEVICE_PING_MS": "1234",
                    "PAULIBOT_ALLOW_INSECURE_DEV_HTTP": "1",
                ],
                cwd: "/tmp",
                inProcess: true,
                mode: packagedMode
            )
            expect(devCfg != nil && devCfg?.testEnv == nil && devCfg?.pingInterval == 30 && devCfg?.allowInsecureHTTP == false,
                   "packaged mode \(packagedMode.rawValue) DeviceClient.Config ignores PAULIBOT_TEST_ENV, PAULIBOT_DEVICE_PING_MS, and PAULIBOT_ALLOW_INSECURE_DEV_HTTP")
        }
        let localDevCfg = try? DeviceClient.Config(
            environment: [
                "PAULIBOT_ACCOUNT_HOME": "/tmp/a",
                "PAULIBOT_GATEWAY_URL": "ws://192.0.2.10/v1/connect",
                "PAULIBOT_TEST_ENV": #"{"x":"1"}"#,
                "PAULIBOT_DEVICE_PING_MS": "1500",
                "PAULIBOT_ALLOW_INSECURE_DEV_HTTP": "1",
            ],
            cwd: "/tmp",
            inProcess: true,
            mode: .devLocalControl
        )
        expect(localDevCfg?.testEnv?["x"] as? String == "1" && localDevCfg?.pingInterval == 1.5 && localDevCfg?.allowInsecureHTTP == true,
               "devLocalControl DeviceClient.Config reads test and dev environment variables")
        let plainRemoteConfig: [String: Any] = ["version": 1, "issuer": "http://192.0.2.10/", "kratos": "http://192.0.2.10/k", "accounts": "http://192.0.2.10/acc", "clientId": "c", "redirectUri": "x://cb", "audience": "aud", "scope": "s"]
        expect((try? Auth.checkConfig(plainRemoteConfig, expectedOrigins: ["http://192.0.2.10"], allowInsecureHTTP: false)) == nil
               && (try? Auth.checkConfig(plainRemoteConfig, expectedOrigins: ["http://192.0.2.10"], allowInsecureHTTP: true)) != nil
               && (try? Auth.checkConfig(plainRemoteConfig, expectedOrigins: ["http://198.51.100.10"], allowInsecureHTTP: true)) == nil,
               "allowInsecureHTTP=true only permits same-origin http:// and never relaxes origin allowlisting")

        // Finder double-click launch args and CLI subcommand allowlist.
        expect(CLICommand.resolve(args: [], inBundle: true) == ["app"]
               && CLICommand.resolve(args: ["-psn_0_12345"], inBundle: true) == ["app", "-psn_0_12345"]
               && CLICommand.resolve(args: [], inBundle: false) == ["serve"]
               && CLICommand.resolve(args: ["selfcheck"], inBundle: true) == ["selfcheck"],
               "CLICommand.resolve handles Finder empty args and -psn_* args")
        for mode in [BuildMode.officialLocked, .customPackaged] {
            expect(CLICommand.isAllowed(CLICommand.resolve(args: [], inBundle: true), mode: mode), "\(mode.rawValue) allows Finder empty-arg launch")
            expect(CLICommand.isAllowed(CLICommand.resolve(args: ["-psn_0_12345"], inBundle: true), mode: mode), "\(mode.rawValue) allows Finder -psn_* launch")
            expect(!CLICommand.isAllowed(CLICommand.resolve(args: [], inBundle: false), mode: mode), "\(mode.rawValue) rejects unbundled fallback to serve")
            expect(CLICommand.isAllowed(["selfcheck"], mode: mode) && CLICommand.isAllowed(["ctl", "show"], mode: mode), "\(mode.rawValue) allows selfcheck and ctl show")
            for bad in [
                ["device"], ["serve"], ["observe"], ["shot"], ["act"], ["auth"], ["auth-probe"], ["backend-probe"],
                ["wire-samples"], ["voice-asr"], ["voice-record"], ["voice-analyze"], ["voice-render"],
                ["ocr-file"], ["input-source"], ["ctl"], ["ctl", "state"], ["ctl", "action", "server"], ["unknown"],
            ] {
                expect(!CLICommand.isAllowed(bad, mode: mode), "\(mode.rawValue) rejects subcommand \(bad.joined(separator: " "))")
            }
        }
        expect(!CLICommand.isAllowed(["ctl", "status"], mode: .officialLocked) && !CLICommand.isAllowed(["ctl", "quit"], mode: .officialLocked) && !CLICommand.isAllowed(["ctl", "relaunch"], mode: .officialLocked),
               "officialLocked rejects ctl status/quit/relaunch")
        expect(CLICommand.isAllowed(["ctl", "status"], mode: .customPackaged) && CLICommand.isAllowed(["ctl", "quit"], mode: .customPackaged) && CLICommand.isAllowed(["ctl", "relaunch"], mode: .customPackaged),
               "customPackaged allows ctl status/quit/relaunch")
        expect(CLICommand.isAllowed(CLICommand.resolve(args: [], inBundle: false), mode: .devLocalControl)
               && CLICommand.isAllowed(["device"], mode: .devLocalControl) && CLICommand.isAllowed(["ctl", "state"], mode: .devLocalControl),
               "devLocalControl allows all debug subcommands")

        for mode in BuildMode.allCases {
            expect(CLICommand.isAllowed(["permission-preflight"], mode: mode)
                   && !CLICommand.isAllowed(["permission-preflight", "--home", "/tmp"], mode: mode)
                   && !CLICommand.isAllowed(["permission-preflight", "app"], mode: mode),
                   "\(mode.rawValue) allows only a permission probe without arguments")
        }

        // Local Unix socket method allowlist (same-process vs. external process across all three build tiers).
        for m in SocketPolicy.internalDeviceMethods {
            expect(SocketPolicy.isAllowed(method: m, params: nil, peerIsSelf: true, mode: .officialLocked)
                   && SocketPolicy.isAllowed(method: m, params: nil, peerIsSelf: true, mode: .customPackaged),
                   "same-process device client is allowed internal method \(m)")
            expect(!SocketPolicy.isAllowed(method: m, params: nil, peerIsSelf: false, mode: .officialLocked)
                   && !SocketPolicy.isAllowed(method: m, params: nil, peerIsSelf: false, mode: .customPackaged),
                   "external process is denied internal method \(m)")
        }
        expect(SocketPolicy.isAllowed(method: "gui_action", params: ["name": "show"], peerIsSelf: false, mode: .officialLocked)
               && !SocketPolicy.isAllowed(method: "gui_action", params: ["name": "quit"], peerIsSelf: false, mode: .officialLocked)
               && !SocketPolicy.isAllowed(method: "gui_action", params: ["name": "server"], peerIsSelf: false, mode: .officialLocked)
               && !SocketPolicy.isAllowed(method: "gui_status", params: nil, peerIsSelf: false, mode: .officialLocked)
               && !SocketPolicy.isAllowed(method: "gui_state", params: nil, peerIsSelf: false, mode: .officialLocked)
               && !SocketPolicy.isAllowed(method: "quit", params: nil, peerIsSelf: false, mode: .officialLocked),
               "officialLocked external peers are only allowed gui_action(show)")
        expect(SocketPolicy.isAllowed(method: "gui_status", params: nil, peerIsSelf: false, mode: .customPackaged)
               && SocketPolicy.isAllowed(method: "gui_action", params: ["name": "show"], peerIsSelf: false, mode: .customPackaged)
               && SocketPolicy.isAllowed(method: "gui_action", params: ["name": "quit"], peerIsSelf: false, mode: .customPackaged)
               && SocketPolicy.isAllowed(method: "gui_action", params: ["name": "relaunch"], peerIsSelf: false, mode: .customPackaged)
               && !SocketPolicy.isAllowed(method: "gui_state", params: nil, peerIsSelf: false, mode: .customPackaged)
               && !SocketPolicy.isAllowed(method: "gui_action", params: ["name": "server"], peerIsSelf: false, mode: .customPackaged)
               && !SocketPolicy.isAllowed(method: "quit", params: nil, peerIsSelf: false, mode: .customPackaged),
               "customPackaged external peers are only allowed gui_status and show/quit/relaunch")
        expect(SocketPolicy.isAllowed(method: "observe", params: nil, peerIsSelf: false, mode: .devLocalControl)
               && SocketPolicy.isAllowed(method: "gui_state", params: nil, peerIsSelf: false, mode: .devLocalControl),
               "devLocalControl allows local control methods")

        // Unofficial custom-server confirmation state machine (in-memory only, loopback not exempted).
        var confirm = CustomServerConfirmation()
        expect(!confirm.needsConfirmation(isProduction: true, fingerprint: "wss://pauli-bot.cybopal.bot:443/v1/connect|account|"), "official server requires no confirmation")
        let fpLocal = "ws://127.0.0.1:18787/v1/connect|token|/tmp/tok"
        let fpOther = "wss://agent.example.com:443/v1/connect|account|"
        expect(confirm.needsConfirmation(isProduction: false, fingerprint: fpLocal), "loopback custom server still requires confirmation")
        confirm.confirm(fingerprint: fpLocal)
        expect(!confirm.needsConfirmation(isProduction: false, fingerprint: fpLocal), "confirmed fingerprint is allowed")
        expect(confirm.needsConfirmation(isProduction: false, fingerprint: fpOther), "fingerprint change invalidates confirmation and prompts again")
        confirm.reset()
        expect(confirm.needsConfirmation(isProduction: false, fingerprint: fpLocal), "reset requires fresh confirmation")

        // PID-targeted screenshot matching (Capture.matchesRequest): refuse capture if the latest snapshot was for a different PID or had no window.
        expect(Capture.matchesRequest(pid: nil, snapshotPid: 7, hasWindow: false), "untargeted capture is unrestricted (menus/popups require full screen)")
        expect(Capture.matchesRequest(pid: 7, snapshotPid: 7, hasWindow: true), "capture allowed when target PID matches snapshot with window")
        expect(!Capture.matchesRequest(pid: 7, snapshotPid: 8, hasWindow: true), "capture rejected when target PID differs from snapshot")
        expect(!Capture.matchesRequest(pid: 7, snapshotPid: 7, hasWindow: false), "capture rejected when snapshot has no window (no full-screen fallback)")
        expect(!Capture.matchesRequest(pid: 7, snapshotPid: 0, hasWindow: false), "capture rejected when last observation captured nothing")

        // Browser chrome web surfaces (Reader.isBrowserUI): omnibox popups and tab search are browser chrome, not user pages.
        expect(Reader.isBrowserUI("chrome://omnibox-popup.top-chrome/"), "Chrome omnibox popup is browser chrome")
        expect(Reader.isBrowserUI("chrome://tab-search.top-chrome/"), "Chrome tab search is browser chrome")
        expect(Reader.isBrowserUI("edge://omnibox-popup.top-chrome"), "Edge top-chrome popup is browser chrome")
        expect(!Reader.isBrowserUI("https://news.ycombinator.com/"), "normal web page is not browser chrome")
        expect(!Reader.isBrowserUI("chrome://settings/"), "user-opened chrome:// settings page is not browser chrome")
        expect(!Reader.isBrowserUI("https://example.com/x.top-chrome/"), "normal page with top-chrome in path is not browser chrome")
        expect(!Reader.isBrowserUI("https://evil.top-chrome.example.com/"), "normal page with top-chrome subdomain is not browser chrome")
        expect(!Reader.isBrowserUI("https://x.top-chrome/"), "http(s) URL is never browser chrome regardless of host")

        // System input-source indicator popup (Reader.isInputSourceHint): tiny window with only an input-source ID is not a blocking dialog.
        expect(Reader.isInputSourceHint(names: ["com.tencent.inputmethod.wetype.pinyin"]), "single button named with an input-source ID is an input-source hint")
        expect(Reader.isInputSourceHint(names: ["com.apple.inputmethod.SCIM.ITABC"]), "built-in Apple Pinyin ID counts as input-source hint")
        expect(Reader.isInputSourceHint(names: ["com.apple.keylayout.ABC"]), "ASCII keylayout ID counts as input-source hint")
        expect(Reader.isInputSourceHint(names: ["im.rime.inputmethod.Squirrel.Hans"]), "non-com bundle-style input-source ID counts")
        expect(!Reader.isInputSourceHint(names: []), "empty button list stays treated as dialog")
        expect(!Reader.isInputSourceHint(names: [""]), "unnamed element stays treated as dialog")
        expect(!Reader.isInputSourceHint(names: ["com.tencent.inputmethod.wetype.pinyin", "好"]), "mixed with other buttons stays treated as dialog")
        expect(!Reader.isInputSourceHint(names: ["存储", "取消"]), "normal dialog buttons are unaffected")
        expect(!Reader.isInputSourceHint(names: ["要打开 com.apple.keylayout.ABC 吗"]), "sentence mentioning an ID is not an input-source hint")
        expect(!Reader.isInputSourceHint(names: ["inputmethod.pinyin"]), "non-bundle-ID string is not an input-source hint")
        expect(!Reader.isInputSourceHint(names: ["com.example.app.settings"]), "unrelated bundle ID is not an input-source hint")

        // Tiny system accessory popups too small to be a real dialog (Reader.tooSmallForDialog).
        expect(Reader.tooSmallForDialog(width: 68, height: 22), "titlebar share-window chip (68x22) is too small to be a dialog")
        expect(!Reader.tooSmallForDialog(width: 260, height: 120), "smallest real alert dialog is not too small")
        expect(!Reader.tooSmallForDialog(width: 800, height: 40), "wide bar is not considered too small")
        expect(!Reader.tooSmallForDialog(width: 200, height: 300), "tall sheet is not considered too small")
        expect(!Reader.tooSmallForDialog(width: nil, height: nil), "missing dimensions stay treated as dialog")
        expect(!Reader.tooSmallForDialog(width: 0, height: 0), "zero dimensions stay treated as dialog")

        // Server connection config (ServerConfig): origin formatting must match device client so account lookup agrees.
        let server = { (host: String, port: Int, tls: Bool) in ServerConfig(host: host, port: port, tls: tls, agentHome: "/tmp/x").origin }
        expect(server("Demo.Example", 443, true) == "https://demo.example", "https default port omitted and host lowercased")
        expect(server("demo.example", 8443, true) == "https://demo.example:8443", "non-default https port included")
        expect(server("127.0.0.1", 80, false) == "http://127.0.0.1", "http default port omitted")
        expect(server("127.0.0.1", 18787, false) == "http://127.0.0.1:18787", "local test port included")
        expect(ServerConfig(host: "a", port: 443, tls: true, agentHome: "/tmp/x").auth == .account, "account auth is the default")

        // Edition and endpoint routing: production host follows edition set at build time; official builds lock to it while custom/dev builds allow custom servers.
        expect(Edition.cn.productionHost == "pauli-bot.cybopal.net" && Edition.intl.productionHost == "pauli-bot.cybopal.bot", "production hosts for cn and intl editions")
        expect(Edition.cn.allowedAuthOrigins == ["https://pauli-bot.cybopal.net"] && Edition.intl.allowedAuthOrigins == ["https://pauli-bot.cybopal.bot"], "official auth origin allowlist locks strictly to production host")
        expect(Edition.resolve(info: ["PauliBotEdition": "cn"], env: ["PAULIBOT_EDITION": "intl"]) == .cn, "packaged bundle uses Info.plist edition over env var")
        expect(Edition.resolve(info: nil, env: ["PAULIBOT_EDITION": "cn"]) == .cn && Edition.resolve(info: [:], env: [:]) == .intl && Edition.resolve(info: ["PauliBotEdition": "x"], env: [:]) == .intl,
               "unbundled binary falls back from PAULIBOT_EDITION to intl")
        do {
            let savedLang = UILanguage.current
            defer { UILanguage.current = savedLang }
            for lang in [UILanguage.en, .zh] {
                UILanguage.current = lang
                expect(Edition.cn.displayName == "APAC" && !(Edition.cn.displayName?.contains("CN") ?? true) && Edition.intl.displayName == nil,
                       "edition displayName shows APAC without CN for cn edition and nil for intl (\(lang))")
            }
        }
        for (host, ok) in [("192.168.1.20", true), ("127.0.0.1", true), ("localhost", true), ("[::1]", true), ("[fe80::1]", true), ("256.1.1.1", false), ("1.2.3", false),
                           ("1.2.3.4.5", false), ("demo.example", false), ("pauli-bot.cybopal.net", false), ("[abc]", false), ("", false), ("1.2.3.4:80", false)] {
            expect(ServerConfig.isAddressLiteral(host) == ok, "address literal validation accepts only IP literals and localhost: \(host)")
        }
        do {
            let dir = NSTemporaryDirectory() + "paulibot-selfcheck-server-\(getpid())"
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let write = { (json: String) in
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: ServerConfig.file(agentHome: dir), contents: Data(json.utf8))
            }
            let saved = { (try? JSONSerialization.jsonObject(with: FileManager.default.contents(atPath: ServerConfig.file(agentHome: dir)) ?? Data())) as? [String: Any] }
            // Missing server.json defaults to the edition's official production server (https, 443, account auth).
            for edition in Edition.allCases {
                let c = ServerConfig.load(agentHome: dir, env: [:], edition: edition, mode: .customPackaged)
                expect(c?.url == "wss://\(edition.productionHost):443/v1/connect" && c?.origin == "https://\(edition.productionHost)" && c?.auth == .account && c?.isProduction(edition: edition) == true,
                       "defaults to \(edition.rawValue) production server when server.json is absent")
            }
            // Custom packaged build reads custom domain/TLS from server.json and ignores PAULIBOT_SERVER_* env vars.
            write(#"{"host":"agent.example.com","port":8443,"tls":true}"#)
            let customDomain = ServerConfig.load(agentHome: dir, env: ["PAULIBOT_SERVER_HOST": "env.example.com", "PAULIBOT_SERVER_PORT": "9000", "PAULIBOT_SERVER_TLS": "0"], edition: .intl, mode: .customPackaged)
            expect(customDomain?.url == "wss://agent.example.com:8443/v1/connect" && customDomain?.allowsAccountLogin == true && customDomain?.isProduction(edition: .intl) == false,
                   "customPackaged reads custom host from server.json and ignores PAULIBOT_SERVER_* env vars")
            // Invalid host or port returns nil.
            write(#"{"host":"bad host","port":443,"tls":true}"#)
            expect(ServerConfig.load(agentHome: dir, env: [:], edition: .intl, mode: .customPackaged) == nil, "invalid host returns nil")
            write(#"{"host":"127.0.0.1","port":0}"#)
            expect(ServerConfig.load(agentHome: dir, env: [:], edition: .intl, mode: .customPackaged) == nil, "invalid port returns nil")
            // Empty or malformed JSON falls back to official production.
            for fallback in [#"{}"#, #"{"port":80,"tls":false}"#, "not json"] {
                write(fallback)
                expect(ServerConfig.load(agentHome: dir, env: [:], edition: .intl, mode: .customPackaged) == ServerConfig.production(agentHome: dir, edition: .intl),
                       "missing host or bad JSON falls back to official production: \(fallback)")
            }
            // Account login TLS rule and confirmation fingerprint.
            let plainRemote = ServerConfig(host: "192.0.2.10", port: 80, tls: false, agentHome: dir)
            let tlsRemote = ServerConfig(host: "agent.example.com", port: 443, tls: true, agentHome: dir)
            let plainLocal = ServerConfig(host: "127.0.0.1", port: 18787, tls: false, agentHome: dir)
            expect(!plainRemote.allowsAccountLogin && tlsRemote.allowsAccountLogin && plainLocal.allowsAccountLogin,
                   "non-loopback plaintext disallows account login; TLS and loopback allow it")
            var tokenLocal = plainLocal; tokenLocal.auth = .token
            expect(plainLocal.confirmationFingerprint != tokenLocal.confirmationFingerprint, "changing auth mode changes confirmation fingerprint")
            // devLocalControl permits environment overrides.
            write(#"{"host":"127.0.0.1","port":18787,"tls":false,"auth":"token"}"#)
            let localDev = ServerConfig.load(agentHome: dir, env: [:], edition: .intl, mode: .devLocalControl)
            expect(localDev?.url == "ws://127.0.0.1:18787/v1/connect" && localDev?.auth == .token, "local token config loads in devLocalControl")
            let env = ServerConfig.load(agentHome: dir, env: ["PAULIBOT_SERVER_HOST": "demo.example", "PAULIBOT_SERVER_PORT": "8443", "PAULIBOT_SERVER_TLS": "1"], edition: .intl, mode: .devLocalControl)
            expect(env?.url == "wss://demo.example:8443/v1/connect" && env?.isProduction(edition: .intl) == false, "devLocalControl allows PAULIBOT_SERVER_* env overrides")
            expect(ServerConfig.load(agentHome: dir, env: ["PAULIBOT_SERVER_HOST": "bad host"], edition: .intl, mode: .devLocalControl) == nil, "invalid host in env override returns nil")
            // officialLocked ignores both server.json and env overrides.
            for edition in Edition.allCases {
                let c = ServerConfig.load(agentHome: dir, env: ["PAULIBOT_SERVER_HOST": "demo.example", "PAULIBOT_SERVER_PORT": "8443", "PAULIBOT_SERVER_AUTH": "token"], edition: edition, mode: .officialLocked)
                expect(c == ServerConfig.production(agentHome: dir, edition: edition) && c?.auth == .account, "officialLocked always connects to \(edition.rawValue) production server")
            }
            // Persistence: production saves empty object; custom server persists host, port, and tls.
            expect(ServerConfig.production(agentHome: dir, edition: .intl).save(agentHome: dir, token: nil, edition: .intl) && saved()?.isEmpty == true, "saving production config writes empty object without host/port/tls")
            expect(ServerConfig.load(agentHome: dir, env: [:], edition: .intl, mode: .customPackaged)?.isProduction(edition: .intl) == true, "reloading saved production config stays production")
            expect(ServerConfig(host: "agent.example.com", port: 8443, tls: true, agentHome: dir).save(agentHome: dir, token: nil, edition: .intl)
                   && saved()?["host"] as? String == "agent.example.com" && saved()?["port"] as? Int == 8443 && saved()?["tls"] as? Bool == true, "saving custom server persists host, port, and tls")
        }

        // Persisted account parsing (SavedAccount.parse): matches server origin and requires a session token.
        let account = { (json: String, origin: String) in SavedAccount.parse(Data(json.utf8), origin: origin) }
        let saved = #"{"version":1,"server":"https://demo.example","id":"3f2b8c1e-7a4d-4e9b-9c11-0a1b2c3d4e5f","email":"a@example.com","sessionToken":"ory_st_x"}"#
        expect(account(saved, "https://demo.example") == SavedAccount(email: "a@example.com"), "parses account signed into matching server")
        expect(account(saved, "https://other.example") == nil, "ignores account belonging to a different server")
        expect(account(saved.replacingOccurrences(of: "ory_st_x", with: ""), "https://demo.example") == nil, "rejects account with empty session token")
        expect(account(saved.replacingOccurrences(of: #""version":1"#, with: #""version":2"#), "https://demo.example") == nil, "rejects unknown account file version")
        expect(account("{ broken", "https://demo.example") == nil, "rejects malformed account JSON")

        // Connection recovery policy (ConnectionRecovery): auto-retry transient disconnects; stop on user-actionable errors.
        expect((0...7).map { ConnectionRecovery.delay(attempt: $0) } == [2, 5, 10, 20, 30, 60, 60, 60] && ConnectionRecovery.delay(attempt: -1) == 2, "reconnect backoff grows up to 60 s")
        expect(!ConnectionRecovery.shouldNotify(failures: 1) && !ConnectionRecovery.shouldNotify(failures: 3) && ConnectionRecovery.shouldNotify(failures: 4), "suppresses notice for first 3 failures, notifies on 4th")
        expect(ConnectionRecovery.nextAttempt(previous: 4, connectedFor: 31) == 0 && ConnectionRecovery.nextAttempt(previous: 4, connectedFor: 5) == 4 && ConnectionRecovery.nextAttempt(previous: 4, connectedFor: nil) == 4,
               "resets backoff only after staying connected for >30 s")
        expect(ConnectionRecovery.retries(.other) && !ConnectionRecovery.retries(.signedOut) && !ConnectionRecovery.retries(.notProvisioned) && !ConnectionRecovery.retries(.loginRefused),
               "retries generic disconnects, stops on signedOut/notProvisioned/loginRefused")
        do {
            // Connection notice button follows the required remediation action.
            let button = { (fix: ConnectionFix) -> BubbleButton? in
                var snapshot = ConversationSnapshot()
                snapshot.backendError = "x"
                snapshot.backendFix = fix
                return BubbleBuilder.build(snapshot).notices.first { $0.id == "notice.backend" }?.buttons.first
            }
            expect(button(.reconnect)?.action == .restartBackend && button(.signIn)?.action == .showSettings("account") && button(.serverSettings)?.action == .showSettings("server"),
                   "backend notice button action matches ConnectionFix")
            expect(button(.signIn)?.title != button(.reconnect)?.title, "sign-in and reconnect buttons have distinct labels")
            expect(ConnectionFix.reconnect.settingsSection == nil && ConnectionFix.signIn.settingsSection == "account", "signIn fix opens the account settings section")
        }

        // Device client exit codes (BackendExit) and login error messages.
        expect(BackendExit(code: 10) == .signedOut && BackendExit(code: 11) == .notProvisioned && BackendExit(code: 12) == .loginRefused && BackendExit(code: 13) == .outdated, "exit codes 10/11/12/13 map to distinct BackendExit cases")
        expect(!ConnectionRecovery.retries(.outdated), "outdated client does not auto-reconnect")
        expect(BackendExit(code: 1) == .other && BackendExit(code: 0) == .other && BackendExit(code: 2) == .other, "other exit codes map to .other")
        expect(AccountService.loginProblem("bad_credentials") != AccountService.loginProblem("unreachable"), "distinct messages for bad_credentials and unreachable")
        expect(AccountService.loginProblem(nil).contains("error"), "nil login error code still yields a fallback message")

        do {
            // Cloud speech recognition protocol (AsrProtocol).
            expect(ServerConfig(host: "demo.example", port: 443, tls: true, agentHome: "/tmp/x").asrURL == "wss://demo.example:443/v1/asr", "ASR endpoint shares the configured server host and port")
            let start = (try? JSONSerialization.jsonObject(with: Data(AsrProtocol.startMessage(partials: true).utf8)) as? [String: Any]) ?? [:]
            expect(start["type"] as? String == "start" && start["partials"] as? Bool == true, "start message carries type and partials flag")
            expect((start["audio"] as? [String: Any])?["encoding"] as? String == "pcm_s16le" && (start["audio"] as? [String: Any])?["sample_rate"] as? Int == 16000 && (start["audio"] as? [String: Any])?["channels"] as? Int == 1, "audio header specifies 16 kHz 16-bit mono pcm_s16le")
            expect(Set(start.keys) == ["type", "audio", "partials"], "omits optional hints/keyterms and includes no model fields")
            expect(AsrProtocol.startMessage(partials: false, languageHints: ["zh"], keyterms: ["PauliBot"]).contains(#""keyterms":["PauliBot"]"#), "preserves keyterms verbatim")
            expect(AsrProtocol.packetBytes == 6400, "one audio packet is 200 ms (6400 bytes)")
            expect(AsrProtocol.parse(#"{"type":"started","id":"asr_1","partials":true,"keyterms":0,"limits":{}}"#) == .started(id: "asr_1", partials: true), "parses started frame")
            expect(AsrProtocol.parse(#"{"type":"partial","text":"打开"}"#) == .partial("打开"), "parses partial transcript frame")
            expect(AsrProtocol.parse(#"{"type":"final","text":"好的。","audio_ms":4180,"words":[]}"#) == .final(text: "好的。", audioMillis: 4180), "parses final frame and ignores unknown fields")
            expect(AsrProtocol.parse(#"{"type":"error","code":"unavailable","retryable":true,"retry_after_ms":1500}"#) == .error(code: "unavailable", retryable: true, retryAfter: 1.5, param: nil), "parses retryable error with retry_after_ms")
            expect(AsrProtocol.parse(#"{"type":"error","code":"bad_request","retryable":false,"param":"audio.sample_rate"}"#) == .error(code: "bad_request", retryable: false, retryAfter: nil, param: "audio.sample_rate"), "parses bad_request with offending param")
            expect(AsrProtocol.parse(#"{"type":"something_new","x":1}"#) == .other && AsrProtocol.parse("not json") == .other && AsrProtocol.parse(#"{"type":"partial"}"#) == .other, "ignores unknown or malformed server frames")
            expect(AsrProtocol.handshake(status: 401, retryAfter: nil) == .refreshToken, "HTTP 401 triggers token refresh")
            if case .fatal(.needsSetup) = AsrProtocol.handshake(status: 403, retryAfter: nil) {} else { expect(false, "HTTP 403 is fatal needsSetup") }
            if case .retry(let after, .unavailable) = AsrProtocol.handshake(status: 429, retryAfter: 2) { expect(after == 2, "HTTP 429 honors Retry-After") } else { expect(false, "HTTP 429 retries as unavailable") }
            if case .retry(let after, .unavailable) = AsrProtocol.handshake(status: 503, retryAfter: 30) { expect(after == 3, "HTTP 503 caps retry delay at 3 s") } else { expect(false, "HTTP 503 retries as unavailable") }
            if case .fatal = AsrProtocol.handshake(status: 404, retryAfter: nil) {} else { expect(false, "HTTP 404 is fatal without retry") }
            if case .retry = AsrProtocol.serverError(code: "failed", retryable: true, retryAfter: nil) {} else { expect(false, "retryable server error reconnects") }
            if case .fatal = AsrProtocol.serverError(code: "audio_too_long", retryable: false, retryAfter: nil) {} else { expect(false, "non-retryable server error is fatal") }
            if case .retry = AsrProtocol.serverError(code: "brand_new_code", retryable: true, retryAfter: nil) {} else { expect(false, "unknown server error code respects retryable flag") }
            expect(AsrProtocol.closed(code: 4413) == AsrProtocol.serverError(code: "audio_too_long", retryable: false, retryAfter: nil), "close code 4413 matches audio_too_long verdict")
            expect(AsrProtocol.closed(code: 4503) == AsrProtocol.serverError(code: "unavailable", retryable: true, retryAfter: nil), "close code 4503 maps to unavailable")
            if case .retry = AsrProtocol.closed(code: 1006) {} else { expect(false, "unexpected close 1006 is retryable") }
            expect(AsrProtocol.finalWait(audioSeconds: 0) == 13 && AsrProtocol.finalWait(audioSeconds: 300) == 103, "final wait scales with audio duration")
            let asrTexts = [AsrText.notProvisioned, AsrText.signedOut, AsrText.notSignedIn, AsrText.noServer, AsrText.tokenServer, AsrText.notOffered, AsrText.busy, AsrText.unavailable, AsrText.failed, AsrText.tooLong, AsrText.timeout, AsrText.dropped, AsrText.cannotConnect]
            expect(!asrTexts.contains { $0.contains("引擎") || $0.lowercased().contains("engine") || $0.contains("模型") || $0.lowercased().contains("key") }, "user-facing ASR strings never mention engine, model, or key")

            // Token acquisition error mapping (AsrTokens.problem): auth issues require setup; network failures are retryable.
            if case .needsSetup = AsrTokens.problem(AuthError("signed_out")) {} else { expect(false, "signed_out maps to needsSetup") }
            if case .needsSetup = AsrTokens.problem(AuthError("bad_config")) {} else { expect(false, "bad_config maps to needsSetup") }
            if case .failed = AsrTokens.problem(AuthError("unreachable")) {} else { expect(false, "unreachable maps to retryable failure") }
            if case .failed = AsrTokens.problem(AuthError("protocol", "detail from the server")) {} else { expect(false, "other auth errors map to failure") }
            expect(!AsrText.text(of: AsrTokens.problem(AuthError("protocol", "detail from the server"))).contains("detail"), "raw auth server detail is never exposed to users")

            // VoiceSettings: livePartials defaults to false and respects saved values.
            expect(!VoiceSettings(json: [:]).livePartials && VoiceSettings(json: ["livePartials": true]).livePartials && !VoiceSettings(json: ["livePartials": false]).livePartials, "livePartials defaults off and respects persisted value")
            // Fixed-on flags (showCaption, autoSubmit, keepRecording) ignore legacy false values while preserving other settings.
            let fixedVoice = VoiceSettings(json: ["showCaption": false, "autoSubmit": false, "keepRecording": false,
                                                 "enabled": false, "mode": "hold", "deviceUID": "test-microphone", "livePartials": true])
            expect(fixedVoice.showCaption && fixedVoice.autoSubmit && fixedVoice.keepRecording, "showCaption, autoSubmit, and keepRecording ignore legacy false values")
            expect(["showCaption", "autoSubmit", "keepRecording"].allSatisfy { fixedVoice.json[$0] as? Bool == true }, "serializing VoiceSettings writes all three fixed flags as true")
            expect(!fixedVoice.enabled && fixedVoice.mode == .hold && fixedVoice.deviceUID == "test-microphone" && fixedVoice.livePartials, "fixed flags leave other VoiceSettings intact")
        }

        // Error bubble gating (ModelErrorGate): aborts suppress the bubble; retried errors wait; final errors display.
        do {
            var gate = ModelErrorGate()
            gate.messageEnd(role: "assistant", stopReason: "aborted", errorMessage: nil)
            expect(gate.agentEnd(willRetry: false) == nil, "user-aborted turn does not emit an error bubble")
            gate.messageEnd(role: "assistant", stopReason: "error", errorMessage: "cloud service error")
            expect(gate.agentEnd(willRetry: true) == nil, "error scheduled for automatic retry is deferred")
            gate.messageEnd(role: "assistant", stopReason: "error", errorMessage: "cloud service error")
            expect(gate.agentEnd(willRetry: false) != nil, "terminal error emits an error bubble")
            gate.messageEnd(role: "assistant", stopReason: "error", errorMessage: "cloud service error")
            gate.messageEnd(role: "assistant", stopReason: "aborted", errorMessage: nil)
            expect(gate.flush() == nil, "subsequent abort clears pending deferred error")
        }

        // Reconnect replay protocol between device client and server (DeviceLink).
        var timers: [() -> Void] = []
        var wire: [String] = []
        var got: [[String: Any]] = []
        let link = DeviceLink(after: { _, work in timers.append(work); return {} }, onFrame: { got.append($0) })
        let sent = { (i: Int) in DeviceLink.decode(wire[i]) ?? [:] }
        link.send(["t": "rpc", "line": "a"])
        expect(wire.isEmpty && link.pending == 1 && !link.connected, "frames sent while disconnected are buffered")
        link.attach(peerRecv: 0) { wire.append($0) }
        expect(wire.count == 1 && sent(0)["s"] as? Int == 1 && sent(0)["line"] as? String == "a" && link.stats.resent == 1, "attaching replays buffered frames starting at sequence 1")
        link.send(["t": "rpc", "line": "b"])
        expect(wire.count == 2 && sent(1)["s"] as? Int == 2, "connected sends immediately with incrementing sequence numbers")
        link.receive(#"{"t":"ack","a":1}"#)
        expect(link.pending == 1 && got.isEmpty, "ack drops confirmed frames and is not forwarded to handler")
        link.detach()
        link.send(["t": "rpc", "line": "c"])
        wire = []
        link.attach(peerRecv: 2) { wire.append($0) }
        expect(wire.count == 1 && sent(0)["s"] as? Int == 3 && sent(0)["line"] as? String == "c", "reconnect with peerRecv=2 replays only sequence 3")
        link.receive(#"{"t":"rpc","line":"x","s":1}"#)
        expect(got.count == 1 && link.recvSeq == 1 && timers.count == 1, "sequenced frame is delivered and schedules a delayed ack")
        link.receive(#"{"t":"rpc","line":"x","s":1}"#)
        expect(got.count == 1 && link.stats.dupes == 1, "duplicate sequence number is dropped")
        wire = []
        timers.removeFirst()()
        expect(wire.count == 1 && sent(0)["t"] as? String == "ack" && sent(0)["a"] as? Int == 1, "ack reports highest received sequence number")
        for s in 2...51 { link.receive(#"{"t":"rpc","line":"y","s":\#(s)}"#) }
        expect(wire.count == 2 && sent(1)["a"] as? Int == 51, "receiving 50 frames flushes an immediate ack")
        link.receive("not json")
        link.receive(#"{"t":"note"}"#)
        expect(got.count == 52 && got.last?["t"] as? String == "note" && link.recvSeq == 51, "non-JSON dropped; unsequenced control frames pass through without advancing recvSeq")

        // LineSplitter: splits strictly on LF (not U+2028), skips empty lines, and reassembles split chunks.
        var splitter = LineSplitter()
        var lines: [String] = []
        for chunk in ["一\u{2028}二\n\n三", "四", "\n五\n六"] { splitter.feed(Data(chunk.utf8)) { lines.append($0) } }
        expect(lines == ["一\u{2028}二", "三四", "五"], "LineSplitter splits strictly on LF")

        // Authentication (Auth): origin comparison, form encoding, and auth config validation.
        let origin = { (s: String) in URL(string: s).map(Auth.origin) ?? "" }
        expect(origin("https://Demo.Example:443/oauth2/auth?x=1") == "https://demo.example" && origin("http://127.0.0.1:18787/") == "http://127.0.0.1:18787", "Auth.origin lowercases host and strips default ports")
        expect(origin("https://demo.example:8443/") != origin("https://demo.example/") && origin("http://demo.example/") != origin("https://demo.example/"), "different port or scheme produces distinct origin")
        expect(Auth.form([("scope", "openid offline_access"), ("redirect_uri", "paulibot://callback"), ("a&b", "c=d+e")]) == "scope=openid+offline_access&redirect_uri=paulibot%3A%2F%2Fcallback&a%26b=c%3Dd%2Be", "Auth.form encodes spaces as + and percent-escapes reserved chars")
        let goodConfig: [String: Any] = ["version": 1, "issuer": "https://a/", "kratos": "https://a/k", "accounts": "https://a/acc", "clientId": "c", "redirectUri": "x://cb", "audience": "aud", "scope": "s"]
        let checked = try? Auth.checkConfig(goodConfig, expectedOrigins: ["https://a"])
        expect(checked?.kratos == "https://a/k/" && checked?.accounts == "https://a/acc/" && checked?.issuer == "https://a/", "Auth.checkConfig normalizes trailing slashes and validates origin allowlist")
        let refuses = { (expected: Set<String>, change: (inout [String: Any]) -> Void) -> Bool in
            var c = goodConfig
            change(&c)
            do { _ = try Auth.checkConfig(c, expectedOrigins: expected); return false } catch { return (error as? AuthError)?.code == "bad_config" }
        }
        expect(refuses(["https://a"]) { $0["version"] = 2 } && refuses(["https://a"]) { $0["version"] = true } && refuses(["https://a"]) { $0["issuer"] = "" }
               && refuses(["https://a"]) { $0["kratos"] = "ftp://a/" } && refuses(["https://a"]) { $0["clientId"] = 5 } && refuses(["https://a"]) { $0.removeValue(forKey: "scope") }
               && refuses([]) { _ in }
               && refuses(["https://a"]) { $0["accounts"] = "https://evil.example/" }
               && refuses(["https://a"]) { $0["kratos"] = "https://evil.example/k" }
               && refuses(["http://a"]) { $0["issuer"] = "http://a/"; $0["kratos"] = "http://a/k"; $0["accounts"] = "http://a/acc" },
               "Auth.checkConfig rejects bad versions, missing fields, empty allowlist, cross-origin URLs, and non-loopback HTTP")
        let localConfig: [String: Any] = ["version": 1, "issuer": "http://127.0.0.1:8080/", "kratos": "http://127.0.0.1:8080/k", "accounts": "http://127.0.0.1:8080/acc", "clientId": "c", "redirectUri": "x://cb", "audience": "aud", "scope": "s"]
        expect((try? Auth.checkConfig(localConfig, expectedOrigins: ["http://127.0.0.1:8080"])) != nil, "loopback http allowed when same-origin")
        expect((try? AuthCommand.serverOrigin("https://Demo.Example/")) == "https://demo.example" && (try? AuthCommand.serverOrigin("nonsense")) == nil && (try? AuthCommand.serverOrigin(nil)) == nil
            && (try? AuthCommand.serverOrigin("ftp://a")) == nil, "CLI serverOrigin accepts only http(s) URLs")

        // Device path normalization (DeviceMethods.normalize): pure string logic without filesystem access.
        expect(DeviceMethods.normalize("/a//b/./c/../d/") == "/a/b/d" && DeviceMethods.normalize("/../x") == "/x" && DeviceMethods.normalize("/") == "/", "normalizes ., .., and redundant slashes")
        expect(Errno.name(ENOENT) == "ENOENT" && Errno.text(EACCES) == "permission denied" && Errno.name(9999) == "E9999", "maps errno names and descriptions for server errors")

        // Menu focus borrowing (MenuFocus): borrow foreground only when another app is frontmost, then restore on close.
        expect(MenuFocus.shouldBorrow(appActive: false, frontmostPid: 200, ownPid: 100), "borrows focus when another app is frontmost")
        expect(!MenuFocus.shouldBorrow(appActive: true, frontmostPid: 200, ownPid: 100), "does not borrow when app is already active")
        expect(!MenuFocus.shouldBorrow(appActive: false, frontmostPid: 100, ownPid: 100), "does not borrow when own PID is already frontmost")
        expect(!MenuFocus.shouldBorrow(appActive: false, frontmostPid: nil, ownPid: 100), "does not borrow when frontmost app is unknown")

        // Public privacy policy and terms links: shown for official production builds (APAC and intl), hidden on custom servers.
        expect(LegalLinks.privacyPolicy(for: .cn, isProduction: true)?.absoluteString == "https://lab.cybopal.com/paulibot/privacy"
               && LegalLinks.termsOfService(for: .cn, isProduction: true)?.absoluteString == "https://lab.cybopal.com/paulibot/terms"
               && LegalLinks.supportURL(for: .cn, isProduction: true) == nil, "APAC production legal links point to official HTTPS URLs")
        expect(LegalLinks.privacyPolicy(for: .cn, isProduction: false) == nil && LegalLinks.termsOfService(for: .cn, isProduction: false) == nil && LegalLinks.supportURL(for: .cn, isProduction: false) == nil
               && LegalLinks.privacyPolicy(for: .intl, isProduction: false) == nil && LegalLinks.termsOfService(for: .intl, isProduction: false) == nil && LegalLinks.supportURL(for: .intl, isProduction: false) == nil,
               "custom server hides official legal and support links")
        expect(LegalLinks.privacyPolicy(for: .intl, isProduction: true)?.absoluteString == "https://lab.cybopal.com/paulibot/privacy"
               && LegalLinks.termsOfService(for: .intl, isProduction: true)?.absoluteString == "https://lab.cybopal.com/paulibot/terms", "intl production legal links point to official HTTPS URLs")
        expect(!InternalDraft.resolve(info: nil) && !InternalDraft.resolve(info: [:])
               && !InternalDraft.resolve(info: ["PauliBotInternalDraft": false])
               && !InternalDraft.resolve(info: ["PauliBotInternalDraft": "true"]), "missing or non-boolean true PauliBotInternalDraft is not internal draft")
        expect(InternalDraft.resolve(info: ["PauliBotInternalDraft": true]), "Info.plist PauliBotInternalDraft=true enables internal draft flag")

        // Settings sidebar tabs (SettingsTab): officialLocked hides server, token mode hides account, legacy section names resolve cleanly.
        expect(SettingsTab.visible(mode: .officialLocked, usesToken: false, hasVoice: true) == [.general, .voice, .shortcuts, .permissions, .account, .about],
               "officialLocked shows 6 tabs and never includes server")
        expect(SettingsTab.visible(mode: .customPackaged, usesToken: false, hasVoice: true) == [.general, .voice, .shortcuts, .permissions, .account, .server, .about],
               "customPackaged with account auth shows all 7 tabs")
        expect(SettingsTab.visible(mode: .devLocalControl, usesToken: true, hasVoice: true) == [.general, .voice, .shortcuts, .permissions, .server, .about],
               "devLocalControl with static token auth hides account tab")
        expect(SettingsTab.visible(mode: .officialLocked, usesToken: false, hasVoice: false) == [.general, .shortcuts, .permissions, .account, .about],
               "hides voice tab when voice controller is unavailable")
        expect(SettingsTab.resolve("interface", mode: .officialLocked, usesToken: false, hasVoice: true) == .general
               && SettingsTab.resolve("browser", mode: .officialLocked, usesToken: false, hasVoice: true) == .general
               && SettingsTab.resolve("approval", mode: .officialLocked, usesToken: false, hasVoice: true) == .permissions
               && SettingsTab.resolve("permissions", mode: .officialLocked, usesToken: false, hasVoice: true) == .permissions
               && SettingsTab.resolve("voice", mode: .officialLocked, usesToken: false, hasVoice: true) == .voice
               && SettingsTab.resolve("account", mode: .officialLocked, usesToken: false, hasVoice: true) == .account
               && SettingsTab.resolve("about", mode: .officialLocked, usesToken: false, hasVoice: true) == .about,
               "legacy section names and current tab IDs resolve to expected sidebar tabs")
        expect(SettingsTab.resolve("server", mode: .officialLocked, usesToken: false, hasVoice: true) == nil
               && SettingsTab.resolve("server", mode: .customPackaged, usesToken: false, hasVoice: true) == .server
               && SettingsTab.resolve("account", mode: .customPackaged, usesToken: true, hasVoice: true) == nil
               && SettingsTab.resolve("unknown", mode: .devLocalControl, usesToken: false, hasVoice: true) == nil,
               "hidden tabs and unknown section names resolve to nil")

        // Window shortcuts (WindowShortcut): Cmd+W closes closable panels, Cmd+, opens Settings; supports Caps Lock and non-Latin layouts without breaking Dvorak.
        expect(WindowShortcut.command(flags: .command, key: "w", keyCode: UInt16(kVK_ANSI_W)) == .close
               && WindowShortcut.command(flags: [.command, .capsLock], key: "W", keyCode: UInt16(kVK_ANSI_W)) == .close
               && WindowShortcut.command(flags: .command, key: "ц", keyCode: UInt16(kVK_ANSI_W)) == .close,
               "Cmd+W (including Caps Lock and non-Latin layout fallback) maps to close")
        expect(WindowShortcut.command(flags: [.command, .shift], key: "w", keyCode: UInt16(kVK_ANSI_W)) == nil
               && WindowShortcut.command(flags: [.command, .option], key: "w", keyCode: UInt16(kVK_ANSI_W)) == nil
               && WindowShortcut.command(flags: [], key: "w", keyCode: UInt16(kVK_ANSI_W)) == nil,
               "extra modifiers or missing Command do not trigger close")
        expect(WindowShortcut.command(flags: .command, key: ",", keyCode: UInt16(kVK_ANSI_Comma)) == .openSettings
               && WindowShortcut.command(flags: .command, key: "，", keyCode: UInt16(kVK_ANSI_Comma)) == .openSettings
               && WindowShortcut.command(flags: .command, key: "б", keyCode: UInt16(kVK_ANSI_Comma)) == .openSettings,
               "Cmd+, (including full-width comma and non-Latin layout fallback) maps to openSettings")
        expect(WindowShortcut.command(flags: .command, key: "w", keyCode: UInt16(kVK_ANSI_Comma)) == .close
               && WindowShortcut.command(flags: .command, key: ",", keyCode: UInt16(kVK_ANSI_W)) == .openSettings,
               "Dvorak layout matches by character first rather than physical keyCode")

        // Legacy Settings window restoration: old 480x640 vertical frame expands to new 560 min width while staying on screen.
        do {
            let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
            let legacy = SettingsWindowState(frame: NSRect(x: 1100, y: 120, width: 480, height: 640))
            let restored = legacy.restored(in: [screen])
            expect(restored?.width == SettingsWindowState.minSize.width && restored?.height == 640
                   && restored?.maxX ?? 9999 <= screen.maxX && restored?.minX ?? -1 >= screen.minX,
                   "restoring legacy 480 pt settings frame expands to new min width within screen bounds")
        }

        // Show system permissions in a local dialog, outside chat and desktop bubbles.
        do {
            expect(BubbleBuilder.build(ConversationSnapshot()).isEmpty, "empty conversations have no permission cards")
            let offline = BubbleBuilder.build(ConversationSnapshot(backendError: "disconnected"))
            expect(offline.notices.map(\.id) == ["notice.backend"], "the permission dialog leaves the disconnect notice intact")
            if Launch.inBundle {
                let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                expect(Launch.appDisplayName == displayName, "permission guidance uses the packaged app display name")
            }
            for ax in [true, false] {
                for screen in [true, false] {
                    let value = PermissionReading(accessibility: ax, screen: screen)
                    let warnings = value.terminalWarnings.joined()
                    expect(warnings.contains("Accessibility") == !ax && warnings.contains("Screen Recording") == !screen,
                           "terminal diagnostics identify only the missing inherited permissions")
                    expect(PermissionReading.decode(value.exitCode) == value, "permission results only encode accessibility and screen recording")
                }
            }
            expect(PermissionReading.decode(0) == nil && PermissionReading.decode(1) == nil, "ordinary exit codes never indicate permission grants")
            let yes = PermissionReading(accessibility: true, screen: true)
            let no = PermissionReading(accessibility: false, screen: false)
            expect(SystemAccess(current: yes, fresh: no) == SystemAccess(accessibility: .denied, screen: .denied),
                   "the new process takes precedence after revocation")
            expect(SystemAccess(current: yes, fresh: yes) == SystemAccess(), "both processes must agree before access is granted")
            expect(SystemAccess(current: no, fresh: yes).requiresRestart, "a grant unavailable to the current process requires a restart")
            expect(SystemAccess(current: yes, fresh: nil).requiresCheck, "an inconclusive reading prompts another check")

            var customSnap = ConversationSnapshot()
            customSnap.pendingCustomServer = "agent.example.com:8443"
            customSnap.activeCustomServerHost = "agent.example.com"
            let pendingNotices = BubbleBuilder.build(customSnap).notices
            let confirmNotice = pendingNotices.first { $0.id == "notice.customServerConfirm" }
            expect(confirmNotice != nil && confirmNotice?.buttons.map(\.action) == [.confirmCustomServer, .showSettings("server")]
                   && pendingNotices.allSatisfy { $0.id != "notice.customServerActive" },
                   "unconfirmed custom server shows confirmation notice with confirm and server-settings buttons")
            customSnap.pendingCustomServer = nil
            let activeNotices = BubbleBuilder.build(customSnap).notices
            expect(activeNotices.contains { $0.id == "notice.customServerActive" && $0.text.contains("agent.example.com") },
                   "confirmed custom server displays persistent unofficial-server badge")
        }

        // App Translocation detection: disable drag-to-grant when launched from a read-only translocated path.
        expect(Launch.isTranslocated(bundlePath: "/private/var/folders/xx/yy/T/AppTranslocation/1234-5678/d/PauliBot.app")
               && !Launch.isTranslocated(bundlePath: "/Applications/PauliBot.app")
               && !Launch.isTranslocated(bundlePath: "/Users/me/Applications/PauliBot.app"),
               "detects macOS App Translocation paths without flagging normal Applications paths")

        // Localization .lproj resource loading and live runtime language switching (covers both unbundled swift build and packaged .app).
        do {
            let savedLang = UILanguage.current
            defer { UILanguage.current = savedLang }
            expect(L10n.bundle(for: .en) != nil && L10n.bundle(for: .zh) != nil,
                   "en.lproj and zh-Hans.lproj Localizable.strings both load")
            UILanguage.current = .en
            expect(L("common.cancel") == "Cancel"
                   && quoted("PauliBot") == "“PauliBot”"
                   && L("model_error.retry_attempt", 2, 3) == " (attempt 2/3)"
                   && BubbleBuilder.tagLabel("放行") == "Allowed",
                   "English .lproj lookup, quoting, multi-arg formatting, and bubble tag label work")
            UILanguage.current = .zh
            expect(L("common.cancel") == "取消"
                   && quoted("PauliBot") == "「PauliBot」"
                   && L("model_error.retry_attempt", 2, 3) == "（第 2/3 次）"
                   && BubbleBuilder.tagLabel("放行") == "放行",
                   "live runtime switch to zh-Hans.lproj takes effect immediately")
        }

        MainActor.assumeIsolated {
            expect(ClientTypography.registerFonts() && ClientTypography.pageTitle.nsFont.familyName == "Onest",
                   "The app can load the bundled Onest font")
            checkPermissions(expect)
            checkAllowAllDefaultAndNotice(expect)
            checkCustomServerSignInGate(expect)
            checkHotkeyLanguage(expect)
            checkDefaultShortcutsAndStop(expect)
            checkVoiceContext(expect)
        }

        for f in failed { print("✖ \(f)") }
        // Print resolved edition, build mode, and draft flag for release packaging verification.
        print(failed.isEmpty ? "selfcheck: ok edition=\(Edition.current.rawValue) mode=\(BuildMode.current.rawValue) draft=\(InternalDraft.enabled ? 1 : 0)" : "selfcheck: \(failed.count) failed")
        return failed.isEmpty ? 0 : 1
    }

    /// Packaged build verification (Layer B3): confirms env vars and CLI overrides are ignored inside a real packaged binary.
    private static func verifyPackagedEnv() -> Int32 {
        let mode = BuildMode.current
        guard mode.isPackagedRelease else {
            FileHandle.standardError.write("verify-packaged-env requires officialLocked or customPackaged (got \(mode.rawValue))\n".data(using: .utf8)!)
            return 1
        }
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var errs: [String] = []
        if mode.resolveTestCAFile(env: env) != nil { errs.append("PAULIBOT_TEST_CA_FILE not ignored by resolveTestCAFile") }
        if ExtraTrust.loadAnchor(env: env, mode: mode) != nil { errs.append("ExtraTrust.loadAnchor did not return nil") }
        if mode.allowsInsecureDevHTTP(env: env) { errs.append("PAULIBOT_ALLOW_INSECURE_DEV_HTTP not ignored") }
        let devCfg = try? DeviceClient.Config(
            environment: env.merging(["PAULIBOT_ACCOUNT_HOME": "\(home)/\(mode.defaultHomeSuffix)", "PAULIBOT_GATEWAY_URL": "wss://example.com/v1/connect"]) { _, new in new },
            cwd: "\(home)/Documents/PauliBot",
            inProcess: true,
            mode: mode
        )
        if devCfg == nil || devCfg?.testEnv != nil || devCfg?.pingInterval != 30 || devCfg?.allowInsecureHTTP != false {
            errs.append("PAULIBOT_TEST_ENV / PAULIBOT_DEVICE_PING_MS / PAULIBOT_ALLOW_INSECURE_DEV_HTTP not ignored by DeviceClient.Config")
        }
        if mode.resolveAgentHome(userHome: home, env: env, cliHome: "/tmp/evil-home") != "\(home)/\(mode.defaultHomeSuffix)" {
            errs.append("PAULIBOT_HOME / --home not ignored")
        }
        if mode.resolveWorkDir(userHome: home, env: env, cliWork: "/tmp/evil-work") != "\(home)/Documents/PauliBot" {
            errs.append("PAULIBOT_WORK_DIR / --work not ignored")
        }
        let emptyDir = NSTemporaryDirectory() + "paulibot-verify-env-\(getpid())"
        try? FileManager.default.createDirectory(atPath: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: emptyDir) }
        let expected = ServerConfig.production(agentHome: emptyDir, edition: .current)
        let loaded = ServerConfig.load(agentHome: emptyDir, env: env, edition: .current, mode: mode)
        if loaded != expected {
            errs.append("PAULIBOT_SERVER_* not ignored: got \(String(describing: loaded?.url)) expected \(expected.url)")
        }
        if !errs.isEmpty {
            for e in errs { FileHandle.standardError.write("✖ \(e)\n".data(using: .utf8)!) }
            return 1
        }
        print("verify-packaged-env: ok mode=\(mode.rawValue)")
        return 0
    }

    /// Packaged build verification (Layer B4): binds a stub handler (never real observe/act) to verify same-process access passes and external peers follow SocketPolicy.
    private static func verifyPackagedSocket(_ sockPath: String) -> Int32 {
        let server = SocketServer(path: sockPath, mode: .current) { method, _ in
            ["stub": true, "method": method]
        }
        do {
            try server.start()
        } catch {
            FileHandle.standardError.write("verify-packaged-socket start failed: \(error)\n".data(using: .utf8)!)
            return 1
        }
        defer { server.stop() }
        guard let selfReply = PanelControl.request(socket: sockPath, method: "observe", timeout: 2),
              let result = selfReply["result"] as? [String: Any],
              result["stub"] as? Bool == true,
              result["method"] as? String == "observe" else {
            FileHandle.standardError.write("verify-packaged-socket: same-process observe failed\n".data(using: .utf8)!)
            return 1
        }
        print("READY")
        fflush(stdout)
        let deadline = Date().addingTimeInterval(5)
        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP), revents: 0)
        while Date() < deadline {
            let remaining = max(1, Int32(deadline.timeIntervalSinceNow * 1000))
            let rc = poll(&pfd, 1, min(remaining, 200))
            if rc > 0 {
                var byte: UInt8 = 0
                if read(STDIN_FILENO, &byte, 1) <= 0 { break }
            } else if rc < 0 && errno != EINTR {
                break
            }
        }
        return 0
    }

    /// Use a fake clock and permission readings without observers, subprocesses, or real permission checks.
    @MainActor
    private static func checkPermissions(_ expect: (Bool, String) -> Void) {
        let space = NSRect(x: -1440, y: 20, width: 1440, height: 840)
        let card = NSSize(width: 300, height: 230)
        for x in [-1435.0, -740.0] {
            let pane = NSRect(x: x, y: -210, width: 710, height: 550)
            let position = PermissionGuide.placement(for: pane, in: space, panelSize: card)
            let preview = NSRect(origin: position.origin, size: card)
            expect(space.contains(preview) && !preview.intersects(pane)
                   && position.pointsRight == (preview.maxX < pane.minX),
                   "the guide fits beside System Settings even on a secondary display")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paulibot-permissions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(registerStopShortcut: { _ in nil }, agentHome: dir.path)
        let yes = PermissionReading(accessibility: true, screen: true)
        let no = PermissionReading(accessibility: false, screen: false)
        var current = yes
        var now: TimeInterval = 0
        var replies: [(PermissionReading?) -> Void] = []
        model.permissionProbe = { replies.append($0) }
        let monitor = PermissionMonitor(model: model, read: { current }, uptime: { now })
        func finish(_ result: PermissionReading?) {
            guard !replies.isEmpty else { expect(false, "expected one pending independent permission check"); return }
            replies.removeFirst()(result)
        }
        for _ in 0..<10 { monitor.refresh() }
        expect(replies.count == 1, "rapidly reopening the permission panel triggers one check")
        current = no
        monitor.tick()
        finish(yes)
        expect(replies.isEmpty && model.missingAccessibility && model.missingScreen, "revocations take effect immediately and override late results")
        now += 2
        monitor.tick()
        monitor.refresh(afterSettings: true)
        finish(yes)
        expect(model.systemAccess.screen == .denied && replies.isEmpty, "closing System Settings discards the pending stale result")
        now += 2
        monitor.tick()
        finish(yes)
        expect(model.systemAccess.screen == .restart, "a new grant requires a restart if the current process still lacks access")
        now += 2
        monitor.refresh(afterSettings: true)
        finish(nil)
        expect(model.systemAccess == SystemAccess(accessibility: .restart, screen: .restart),
               "a failed recheck preserves confirmed restart requirements for unchanged local readings")
        for _ in 0..<30 { now += 2; monitor.tick() }
        expect(replies.isEmpty, "idle polling avoids repeated independent checks")
        current = PermissionReading(accessibility: true, screen: false)
        monitor.tick()
        finish(nil)
        expect(model.systemAccess == SystemAccess(accessibility: .unknown, screen: .restart),
               "changing accessibility preserves the screen restart requirement")
        now += 2
        current = yes
        monitor.tick()
        finish(yes)
        expect(model.systemAccess.allGranted, "a successful recheck confirms both grants")
        now += 2
        monitor.refresh(afterSettings: true)
        finish(nil)
        let inconclusive = model.systemAccess
        expect(inconclusive.requiresCheck && !inconclusive.requiresSetup && model.missingAccessibility && model.missingScreen,
               "a failed recheck with unchanged local grants blocks access without requesting setup")
        now += 1
        monitor.tick()
        expect(replies.isEmpty, "an inconclusive check waits before retrying")
        now += 1
        monitor.tick()
        finish(nil)
        for _ in 0..<30 { now += 2; monitor.tick() }
        expect(replies.isEmpty && model.systemAccess.requiresCheck, "a second failure stops automatic retries")
        monitor.refresh()
        monitor.stop()
        finish(yes)
        expect(model.systemAccess.requiresCheck, "stopping the monitor discards late results")

        model.systemAccess = SystemAccess(screen: .denied)
        model.syncSetupPanel(inBundle: true)
        expect(!model.showSettings && model.setupPanel == nil, "permission checks do not interrupt sign-in")
        model.accountSignedIn = true
        model.systemAccess = inconclusive
        model.syncSetupPanel(inBundle: true)
        expect(!model.showSettings && model.setupPanel == nil, "an inconclusive background check leaves Settings closed")
        model.setupPanel = .manage
        model.syncSetupPanel(inBundle: true)
        expect(model.setupPanel == .manage && model.systemAccess.requiresCheck, "manual management still offers a recheck")
        model.dismissSetupPanel()
        model.systemAccess.screen = .denied
        model.syncSetupPanel(inBundle: false)
        expect(model.setupPanel == nil, "launching from a terminal skips automatic permission prompts")
        model.syncSetupPanel(inBundle: true)
        expect(model.setupPanel == .permissions && model.showSettings && model.entries.isEmpty && model.dialog == nil,
               "permissions appear separately from task approvals and chat")
        model.dismissSetupPanel()
        model.showSettings = false
        model.systemAccess = inconclusive
        model.syncSetupPanel(inBundle: true)
        model.systemAccess.accessibility = .denied
        model.syncSetupPanel(inBundle: true)
        expect(model.setupPanel == nil && !model.showSettings, "choosing Later suppresses repeat prompts on rechecks and window switches")
        model.systemAccess = SystemAccess()
        model.syncSetupPanel(inBundle: true)
        model.systemAccess.screen = .restart
        model.busy = true
        model.syncSetupPanel(inBundle: true)
        expect(model.setupPanel == nil, "a running task keeps window focus")
        model.busy = false
        model.syncSetupPanel(inBundle: true)
        expect(model.setupPanel == .permissions, "a subsequent revocation prompts once")
        model.systemAccess = SystemAccess()
        model.syncSetupPanel(inBundle: true)
        expect(model.setupPanel == nil, "the guide closes when required permissions become available")
        model.setupPanel = .manage
        model.syncSetupPanel(inBundle: true)
        expect(model.setupPanel == .manage, "the permission manager stays open when opened manually")

        // Exercise the button policy without opening System Settings or issuing a real privacy request.
        model.permissionMonitor = PermissionMonitor(model: model, read: { current }, uptime: { now })
        var prompts: [PrivacyPane] = []
        var finishScreen: (@MainActor () -> Void)?
        func click(_ pane: PrivacyPane, displayed: AccessState = .denied, inBundle: Bool = true) {
            model.permissionMonitor.requestGrant(pane, displayed: displayed, inBundle: inBundle) { requested, finished in
                prompts.append(requested)
                if requested == .screen { finishScreen = finished } else { finished() }
            }
        }
        for state in [AccessState.granted, .unknown, .restart] {
            model.applyPermissions(SystemAccess(accessibility: state))
            click(.accessibility)
            model.applyPermissions(SystemAccess(accessibility: .denied))
            click(.accessibility, displayed: state)
        }
        click(.accessibility, inBundle: false)
        model.busy = true
        click(.accessibility)
        model.busy = false
        expect(prompts.isEmpty, "terminal launches, active tasks and stale or non-denied rows never prompt")
        model.applyPermissions(SystemAccess(accessibility: .denied, screen: .denied))
        click(.accessibility)
        click(.accessibility)
        model.setupPanel = .permissions
        click(.screen)
        click(.screen)
        expect(prompts == [.accessibility, .screen], "rapid clicks do not repeat either system request")
        model.dismissSetupPanel()
        click(.accessibility)
        expect(prompts.count == 2, "dismissed permission controls ignore late clicks")
        model.setupPanel = .manage
        click(.accessibility)
        click(.screen)
        expect(prompts == [.accessibility, .screen, .accessibility], "reopening retries only completed requests")
        now += 3
        click(.accessibility)
        click(.screen)
        expect(prompts.count == 4 && prompts.last == .accessibility, "a denied request can retry after the delay while capture is pending")
        finishScreen?()
        click(.screen)
        expect(prompts.count == 5 && prompts.last == .screen, "capture can retry once the system request has returned")
    }

    /// Verifies that allowAll defaults to true and the first-run notice persists across launches.
    @MainActor
    private static func checkAllowAllDefaultAndNotice(_ expect: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paulibot-selfcheck-allowall-\(UUID().uuidString)")
        let savedHome = ProcessInfo.processInfo.environment["PAULIBOT_HOME"]
        setenv("PAULIBOT_HOME", dir.path, 1)
        defer {
            if let savedHome { setenv("PAULIBOT_HOME", savedHome, 1) } else { unsetenv("PAULIBOT_HOME") }
            try? FileManager.default.removeItem(at: dir)
        }
        let noRegister: (ShortcutSpec?) -> HotKeyError? = { _ in nil }

        expect(AppModel.RemoteSettings().allowAll && AppModel.RemoteSettings(json: [:]).allowAll && !AppModel.RemoteSettings(json: ["allowAll": false]).allowAll,
               "RemoteSettings defaults allowAll to true while respecting explicit false")

        let fresh = AppModel(registerStopShortcut: noRegister, agentHome: dir.path)
        expect(fresh.allowAll && !fresh.allowAllNoticeSeen && !fresh.showAllowAllNotice,
               "first launch before server connect defaults allowAll=true without showing first-run notice yet")
        expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("gui.json").path),
               "does not eagerly write gui.json before first-run notice is dismissed")

        // Server explicitly disables allowAll: do not show first-run notice.
        expect(fresh.takeRemoteSettings(["success": true, "data": ["settings": ["allowAll": false, "browser": ""]]]), "applies remote settings (allowAll=false)")
        expect(!fresh.allowAll && !fresh.showAllowAllNotice, "does not show first-run notice when server disables allowAll")

        // Server confirms allowAll=true: show first-run notice.
        expect(fresh.takeRemoteSettings(["success": true, "data": ["settings": ["allowAll": true, "browser": ""]]]), "applies remote settings (allowAll=true)")
        expect(fresh.allowAll && fresh.showAllowAllNotice, "shows first-run notice once connected with allowAll=true")
        fresh.systemAccess.screen = .denied
        expect(!fresh.showAllowAllNotice, "suppresses first-run notice while system permissions are missing")
        fresh.systemAccess.screen = .granted
        expect(fresh.showAllowAllNotice, "restores first-run notice once permissions are granted")

        fresh.accountSignedIn = true
        let granted = PermissionReading(accessibility: true, screen: true)
        var now: TimeInterval = 0
        let monitor = PermissionMonitor(model: fresh, read: { granted }, uptime: { now })
        fresh.permissionProbe = { $0(now == 0 ? nil : granted) }
        fresh.busy = true
        monitor.refresh(afterSettings: true)
        fresh.syncSetupPanel(inBundle: true)
        fresh.busy = false
        fresh.syncSetupPanel(inBundle: true)
        expect(fresh.setupPanel == nil && !fresh.showSettings, "an inconclusive check cannot open the first-run notice")
        now += 2
        monitor.tick()
        fresh.syncSetupPanel(inBundle: true)
        expect(fresh.setupPanel == .approval && fresh.entries.isEmpty, "a successful retry restores the first-run notice after a task")
        monitor.stop()
        fresh.systemAccess.screen = .unknown
        fresh.syncSetupPanel(inBundle: true)
        expect(fresh.setupPanel == .approval, "a transient probe failure leaves the visible approval notice in place")
        fresh.acknowledgeApproval(openSettings: true)
        fresh.syncSetupPanel(inBundle: true)
        expect(fresh.setupPanel == nil && fresh.settingsScrollTarget == "approval" && fresh.allowAll,
               "opening approval settings preserves the current approval policy")
        expect(fresh.allowAllNoticeSeen && !fresh.showAllowAllNotice, "dismissing first-run notice hides it immediately")

        let reloaded = AppModel(registerStopShortcut: noRegister, agentHome: dir.path)
        _ = reloaded.takeRemoteSettings(["success": true, "data": ["settings": ["allowAll": true, "browser": ""]]])
        expect(reloaded.allowAllNoticeSeen && !reloaded.showAllowAllNotice, "first-run notice does not reappear after relaunch")
    }

    /// Verifies unconfirmed custom servers never let signIn() send credentials or auto-confirm, while explicit confirmation unlocks login.
    @MainActor
    private static func checkCustomServerSignInGate(_ expect: (Bool, String) -> Void) {
        guard BuildMode.current.allowsCustomServer else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paulibot-selfcheck-custom-gate-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let noRegister: (ShortcutSpec?) -> HotKeyError? = { _ in nil }
        // Simulate an externally modified server.json pointing to a custom host.
        FileManager.default.createFile(
            atPath: ServerConfig.file(agentHome: dir.path),
            contents: Data(#"{"host":"evil.example.com","port":443,"tls":true}"#.utf8)
        )
        let model = AppModel(registerStopShortcut: noRegister, agentHome: dir.path)
        expect(!model.serverProduction && model.serverHost == "evil.example.com" && model.activeCustomServerHost == "evil.example.com",
               "loads custom host and sets unofficial badge from external server.json")
        model.loginEmail = "user@example.com"
        model.loginPassword = "secret"
        model.signIn()
        expect(!model.loginBusy && model.pendingCustomServer?.host == "evil.example.com" && !model.serverNote.isEmpty,
               "blocks signIn for unconfirmed custom server (not loginBusy), raising confirmation card and note")
        // Plaintext remote account login is also rejected.
        model.serverHost = "192.0.2.10"
        model.serverPort = "80"
        model.serverTLS = false
        expect(!model.confirmCustomServerAndOpenAccount() && !model.serverNote.isEmpty,
               "rejects saving and opening account login for non-loopback server without TLS")
        // Enabling TLS and explicitly confirming clears pending confirmation while keeping the unofficial badge.
        model.serverHost = "agent.example.com"
        model.serverPort = "8443"
        model.serverTLS = true
        expect(model.confirmCustomServerAndOpenAccount() && model.pendingCustomServer == nil && model.activeCustomServerHost == "agent.example.com",
               "explicit confirmation with TLS clears pending state and retains unofficial badge")
    }

    /// Exercises live language switching on hotkey registration errors without registering OS hotkeys, opening windows, or writing user config.
    @MainActor
    private static func checkHotkeyLanguage(_ expect: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paulibot-selfcheck-hotkeys-\(UUID().uuidString)")
        let savedHome = ProcessInfo.processInfo.environment["PAULIBOT_HOME"]
        let savedLanguage = UILanguage.current
        setenv("PAULIBOT_HOME", dir.path, 1)
        defer {
            if let savedHome { setenv("PAULIBOT_HOME", savedHome, 1) } else { unsetenv("PAULIBOT_HOME") }
            UILanguage.current = savedLanguage
            try? FileManager.default.removeItem(at: dir)
        }
        let cases: [(HotKeyError, String, String)] = [
            (.taken, "这个快捷键已经被别的程序占用，换一个", "Another app already uses this shortcut; choose another"),
            (.failed(-50), "注册快捷键失败（错误码 -50）", "Could not register the shortcut (error -50)")
        ]
        for (error, zh, en) in cases {
            var registrationError: HotKeyError? = error
            var calls = 0
            let register: (ShortcutSpec?) -> HotKeyError? = { spec in
                calls += 1
                return spec == nil ? nil : registrationError
            }
            let model = AppModel(registerStopShortcut: register, agentHome: dir.path)
            model.language = .en
            model.stopShortcut = nil
            model.stopShortcut = .stopFallback
            let voice = VoiceController(settings: VoiceSettings(), wavURL: dir.appendingPathComponent("voice/last.wav"),
                                        headless: true, registerShortcut: register, persist: { _ in })
            defer { voice.tearDown() }
            let callsBeforeLanguageChange = calls
            for language in [UILanguage.en, .zh, .en, .zh] {
                model.language = language
                let expected = language == .zh ? zh : en
                expect(model.stopHotkeyProblem == expected, "stop hotkey error tracks language: \(error) / \(language)")
                expect(voice.hotkeyProblem == expected, "voice hotkey error tracks language: \(error) / \(language)")
            }
            expect(calls == callsBeforeLanguageChange, "switching language updates hotkey error copy without re-registering")
            model.stopShortcut = nil
            voice.update { $0.shortcut = nil }
            expect(model.stopHotkeyProblem == nil && voice.hotkeyProblem == nil, "clearing shortcuts clears registration errors")
            model.stopShortcut = .stopFallback
            voice.update { $0.shortcut = .fallback }
            expect(model.stopHotkeyProblem == zh && voice.hotkeyProblem == zh, "re-failing registration shows error in current language")
            registrationError = nil
            model.stopShortcut = .fallback
            voice.update { $0.shortcut = .stopFallback }
            model.language = .en
            expect(model.stopHotkeyProblem == nil && voice.hotkeyProblem == nil, "switching to a valid shortcut clears error even after language change")
        }
    }

    @MainActor
    private final class StaticVoiceClock: VoiceClock {
        var now: Double = 0
        func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void { {} }
        func every(_ seconds: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void { {} }
    }

    private final class NoopAudioSource: VoiceAudioSource, @unchecked Sendable {
        func start(onSamples: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws {}
        func stop() {}
    }

    /// Simulated slow-closing microphone (real mic teardown takes tens to hundreds of ms). `stopped` reports whether stop() has completed.
    private final class SlowStopSource: VoiceAudioSource, @unchecked Sendable {
        private let done = OSAllocatedUnfairLock(initialState: false)
        var stopped: Bool { done.withLock { $0 } }
        var deviceType: String? { "usb" }
        func start(onSamples: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws {}
        func stop() {
            Thread.sleep(forTimeInterval: 0.05)
            done.withLock { $0 = true }
        }
    }

    private final class AlwaysSpeechDetector: FrameVoiceDetector {
        func isVoice(_ frame: [Int16]) -> Bool? { true }
    }

    private final class PendingRecognizer: SpeechRecognizer {
        let name = "pending"
        var onPartial: ((String) -> Void)?
        var onFatal: ((VoiceRecognizeError) -> Void)?
        private(set) var cancelled = 0
        /// Synthetic ASR stream ID (assigned by the server in production).
        var streamId: String? = "asr_selfcheck01"
        func begin(_ info: VoiceStreamInfo) throws {}
        func feed(_ frame: AudioFrame) {}
        func finish(_ done: @escaping (Result<String, VoiceRecognizeError>) -> Void) {}
        func cancel() { cancelled += 1 }
    }

    /// Verifies spoken-command voice metadata (VoiceContext.swift): commands delivered to the agent carry `voice`
    /// (recognition_id, device_type, started_ms, speech_ended_ms) with undecorated text and no audio; undelivered turns send nothing.
    @MainActor
    private static func checkVoiceContext(_ expect: (Bool, String) -> Void) {
        // 1) VoiceInfo.wire formatting: exactly four keys, unknown device types map to "other", speech_ended_ms >= started_ms, nil without valid ID.
        let sample = VoiceTurn(id: "t", asrId: "asr_9f12ab34cd56", startedMs: 100, endedMs: 900, recordingEndedMs: 700, deviceType: "bluetooth", outcome: "text", text: "好")
        let built = VoiceInfo.wire(sample) ?? [:]
        expect(built.count == 4 && built["recognition_id"] as? String == "asr_9f12ab34cd56" && built["device_type"] as? String == "bluetooth" && built["started_ms"] as? Int64 == 100 && built["speech_ended_ms"] as? Int64 == 700, "wire voice payload has four fields: recognition_id, device_type, started_ms, speech_ended_ms")
        var named = sample
        named.deviceType = "某某的 AirPods"
        named.recordingEndedMs = 50
        let odd = VoiceInfo.wire(named) ?? [:]
        expect(odd["device_type"] as? String == "other" && odd["speech_ended_ms"] as? Int64 == 100, "unknown device name collapses to other and speech_ended_ms clamps to >= started_ms")
        var noId = sample
        noId.asrId = nil
        var badId = sample
        badId.asrId = "../x"
        expect(VoiceInfo.wire(noId) == nil && VoiceInfo.wire(badId) == nil && VoiceInfo.wire(nil) == nil, "missing or invalid recognition ID omits voice payload")
        expect(VoiceInfo.isId("asr_9f12ab34cd56") && VoiceInfo.isId(UUID().uuidString.lowercased()) && !VoiceInfo.isId("") && !VoiceInfo.isId("../x") && !VoiceInfo.isId("a b") && !VoiceInfo.isId(String(repeating: "a", count: 65)), "VoiceInfo.isId accepts only ASCII alphanumerics, _, and - up to 64 chars")
        expect(MicrophoneSource.deviceType(transport: Int32(bitPattern: 0x626C_746E)) == "builtin" && MicrophoneSource.deviceType(transport: Int32(bitPattern: 0x626C_7565)) == "bluetooth" && MicrophoneSource.deviceType(transport: Int32(bitPattern: 0x626C_6561)) == "bluetooth" && MicrophoneSource.deviceType(transport: Int32(bitPattern: 0x7573_6220)) == "usb" && MicrophoneSource.deviceType(transport: 0) == "other", "CoreAudio transport codes map to microphone categories")

        // 2) Dual audio stream: `samples` carries post-gain audio while `raw` stays untouched even when the silence gate is closed.
        var pipeline = VoicePipeline(enhancement: .standard, detector: AlwaysSpeechDetector())
        let quiet = [Int16](repeating: 0, count: 3200)                       // 0.2 s of zeros: closes silence gate
        let soft = (0..<6400).map { Int16(300 * sin(Double($0) / 9)) }       // 0.4 s quiet tone: amplified by gain
        let tailBit = [Int16](repeating: 77, count: 100)                     // Sub-frame tail
        var frames = pipeline.push(quiet + soft + tailBit)
        if let last = pipeline.flush() { frames.append(last) }
        let rawOut = frames.flatMap { $0.raw }
        let processed = frames.flatMap { $0.samples }
        expect(rawOut == quiet + soft + tailBit, "raw audio stream matches captured samples exactly")
        expect(processed.count == rawOut.count && processed != rawOut, "processed recognition stream applies gain")
        expect(frames.contains { !$0.gateOpen } && frames.filter { !$0.gateOpen }.allSatisfy { !$0.raw.isEmpty }, "silence-gated frames stay closed while retaining raw samples")

        // 3) Panel integration: spoken commands attach `voice` when dispatched to the agent.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paulibot-selfcheck-voice-ctx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let oldHome = ProcessInfo.processInfo.environment["PAULIBOT_HOME"]
        defer { if let oldHome { setenv("PAULIBOT_HOME", oldHome, 1) } else { unsetenv("PAULIBOT_HOME") } }
        setenv("PAULIBOT_HOME", dir.path, 1)
        let noRegister: (ShortcutSpec?) -> HotKeyError? = { _ in nil }
        // Server error codes are translated rather than shown verbatim, consistently across both helpers.
        expect(AppModel.commandError("not_allowed") == AppModel.gatewayError("not_allowed") && !AppModel.commandError("not_allowed").contains("not_allowed") && !AppModel.commandError("failed").contains("failed"),
               "command errors never expose raw server error codes")
        let model = AppModel(registerStopShortcut: noRegister, agentHome: dir.path)
        // Capture outbound cloud commands in order with synthetic success responses.
        var sent: [[String: Any]] = []
        model.backend.loopback = { command in
            sent.append(command)
            var reply: [String: Any] = ["type": "response", "success": true]
            if let id = command["id"] { reply["id"] = id }
            return reply
        }
        // Treat backend as connected (when disconnected, speech falls back to the input box instead of starting a task).
        model.backendReady = true
        func types() -> [String] { sent.map { $0["type"] as? String ?? "?" } }
        func voiceOf(_ command: [String: Any]?) -> [String: Any]? { command?["voice"] as? [String: Any] }
        /// Stub recognizer; sets streamId to nil when `withId` is false.
        var withId = true
        func recognizer() -> PendingRecognizer {
            let r = PendingRecognizer()
            if !withId { r.streamId = nil }
            return r
        }
        let clock = StaticVoiceClock()
        let voice = VoiceController(settings: VoiceSettings(), wavURL: dir.appendingPathComponent("voice/last.wav"), home: dir.path, clock: clock, headless: true, registerShortcut: noRegister, persist: { _ in })
        defer { voice.tearDown() }
        voice.sourceFactory = { NoopAudioSource() }
        voice.permissionProvider = { .granted }
        voice.session.detectorFactory = { AlwaysSpeechDetector() }
        var now: Int64 = 1_000
        voice.session.wallClock = { now += 500; return now }
        var order: [String] = []
        var turns: [VoiceTurn] = []
        voice.onTurn = { [weak model] turn in order.append("turn"); turns.append(turn); model?.voiceTurnEnded(turn) }
        voice.onText = { [weak model] text in order.append("text"); model?.handleVoiceText(text) }
        voice.onRoundBegan = { [weak model] in model?.voiceRoundBegan() }
        voice.onRoundEnded = { [weak model] delivered in if !delivered { model?.voiceRoundEnded() } }
        model.voice = voice
        let speech = (0..<6400).map { Int16(4000 * sin(Double($0) / 7)) }     // 0.4 s
        /// Simulates one spoken round returning `text` (nil cancels before recognition completes).
        func say(_ text: String?) {
            voice.recognizerFactory = { recognizer() }
            voice.start(viaHotkey: false)
            voice.session.ingest(speech)
            voice.session.finish()
            if let text { voice.session.deliver(.success(text), seconds: 0.4) } else { voice.session.cancel() }
        }
        /// Drains queued main-runloop callbacks.
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }

        // 3a) Spoken prompt while idle: sends one undecorated prompt carrying `voice`, with no extra upload.
        say("打开计算器")
        settle()
        let v0 = voiceOf(sent.first)
        expect(order == ["turn", "text"] && turns.count == 1 && turns[0].outcome == "text" && turns[0].text == "打开计算器" && turns[0].endedMs > turns[0].startedMs, "onTurn fires before onText for text outcomes")
        expect(types() == ["prompt"] && sent.first?["message"] as? String == "打开计算器", "spoken task sends one undecorated prompt")
        expect(v0?["recognition_id"] as? String == "asr_selfcheck01" && v0?["device_type"] as? String == "other" && (v0?["started_ms"] as? Int64 ?? 0) < (v0?["speech_ended_ms"] as? Int64 ?? 0) && (v0?["speech_ended_ms"] as? Int64 ?? 0) < turns[0].endedMs, "voice payload has recognition_id, ordered timestamps, and fallback device_type=other")
        expect(model.pendingVoiceTurn == nil, "pendingVoiceTurn is cleared after delivery")
        model.busy = false
        sent.removeAll()

        // 3b) VoiceController.finish captures stop timestamp before slow mic teardown and reads deviceType from source.
        do {
            let slow = SlowStopSource()
            let v = VoiceController(settings: VoiceSettings(), wavURL: dir.appendingPathComponent("voice/slow.wav"), home: dir.path, clock: StaticVoiceClock(), headless: true, registerShortcut: noRegister, persist: { _ in })
            defer { v.tearDown() }
            v.sourceFactory = { slow }
            v.permissionProvider = { .granted }
            v.session.detectorFactory = { AlwaysSpeechDetector() }
            v.recognizerFactory = { PendingRecognizer() }
            var tick: Int64 = 0
            var closedWhenAsked: [Bool] = []
            v.session.wallClock = { tick += 1; closedWhenAsked.append(slow.stopped); return tick }
            var got: VoiceTurn?
            v.onTurn = { got = $0 }
            v.start(viaHotkey: false)
            v.session.ingest([Int16](repeating: 900, count: 16_000))
            v.finish()
            for _ in 0..<100 where v.session.isRecording { settle() }
            v.session.deliver(.success("好"), seconds: 1)
            // Clock queried three times: start, stop, result; mic is still open at stop time.
            expect(got?.recordingEndedMs == 2 && closedWhenAsked == [false, false, true] && got?.deviceType == "usb", "recordingEndedMs is captured before mic teardown completes and deviceType comes from source")
        }

        // 3c) Spoken stop while busy: sends pause then abort carrying `voice`, without resume.
        model.busy = true
        say("停止")
        settle()
        expect(types() == ["pause", "abort"] && voiceOf(sent.last)?["recognition_id"] as? String == "asr_selfcheck01" && !model.busy, "spoken stop sends abort with voice metadata")
        sent.removeAll()

        // 3d) Spoken steer while busy: pause, steer with `voice`, then resume after acknowledgment.
        model.busy = true
        say("先别提交")
        settle()
        expect(types() == ["pause", "steer", "resume"] && sent[1]["message"] as? String == "先别提交" && voiceOf(sent[1]) != nil && voiceOf(sent[0]) == nil, "spoken steer sends undecorated message with voice metadata and resumes afterward")
        sent.removeAll()

        // 3e) Saying stop during a confirmation dialog answers "no" with `voice` without sending a separate abort.
        model.busy = true
        model.dialog = PendingDialog(requestId: "w-1", method: "confirm", title: "确认", message: "", options: ["确认，继续做", "不行，停止"], waitsOnUser: true)
        say("停止")
        settle()
        expect(types() == ["answer"] && sent.first?["id"] as? String == "w-1" && sent.first?["confirmed"] as? Bool == false && voiceOf(sent.first) != nil, "saying stop during confirm prompt sends negative answer only, not abort")
        expect(!model.busy && model.mode == "failed" && model.dialog == nil, "negative answer immediately transitions UI to stopped state")
        sent.removeAll()

        // 3f) Saying confirm vs. unrelated speech during a confirmation dialog.
        model.busy = true
        model.dialog = PendingDialog(requestId: "w-1", method: "confirm", title: "确认", message: "", options: ["确认，继续做", "不行，停止"], waitsOnUser: true)
        say("确认")
        settle()
        expect(types() == ["answer"] && sent.first?["id"] as? String == "w-1" && sent.first?["confirmed"] as? Bool == true && voiceOf(sent.first) != nil && model.busy, "affirmative spoken answer sends confirmed=true with voice and keeps task running")
        sent.removeAll()
        model.dialog = PendingDialog(requestId: "w-1", method: "confirm", title: "确认", message: "", options: ["确认，继续做", "不行，停止"], waitsOnUser: true)
        say("嗯好的好的呀然后呢")
        settle()
        expect(sent.isEmpty && model.dialog != nil && model.pendingVoiceTurn == nil && model.entries.last?.kind == .info, "non-answer utterance during prompt sends nothing and appends an info hint")
        // Server dismisses a pending ask: dismiss matching dialog and ignore mismatched IDs.
        model.dialog = PendingDialog(requestId: "w-2", method: "confirm", title: "确认", message: "", options: ["好", "不"], waitsOnUser: true)
        model.handleRecord(["type": "ask_dismissed", "id": "w-9"])
        expect(model.dialog != nil, "ask_dismissed for another ID leaves active dialog open")
        model.handleRecord(["type": "ask_dismissed", "id": "w-2"])
        expect(model.dialog == nil, "ask_dismissed for active ID closes dialog")
        // Server ask frames use custom labels when supplied and fall back to panel defaults otherwise.
        model.handleRecord(["type": "ask", "id": "w-3", "kind": "confirm", "title": "需要你来接手", "message": "要输入密码", "confirmLabel": "我弄好了，继续", "cancelLabel": "停止任务"])
        expect(model.dialog == PendingDialog(requestId: "w-3", method: "confirm", title: "需要你来接手", message: "要输入密码", options: ["我弄好了，继续", "停止任务"], waitsOnUser: true), "handoff ask uses server-supplied labels and waitsOnUser=true")
        model.handleRecord(["type": "ask", "id": "u-1", "kind": "confirm", "title": "发送邮件"])
        expect(model.dialog?.waitsOnUser == false && model.dialog?.options.count == 2, "ask without custom labels falls back to default panel options")
        // HUD state updates never create a dialog on their own.
        model.dialog = nil
        model.applyHUD(HUDState(visible: nil, title: "需要你确认", mode: "waiting_user", goal: "g", detail: "d", showContinue: true))
        expect(model.dialog == nil && model.mode == "waiting_user", "HUD updates display status without synthesizing a dialog")
        model.busy = false
        sent.removeAll()

        // 3g) Cancelled round sends nothing.
        say(nil)
        settle()
        expect(sent.isEmpty && model.pendingVoiceTurn == nil && turns.last?.outcome == "cancelled", "cancelled round sends nothing to the agent")

        // 3h) Typed task omits `voice`.
        model.startTask("算一下 12×34")
        settle()
        expect(types() == ["prompt"] && sent.first?["message"] as? String == "算一下 12×34" && sent.first?["voice"] == nil, "typed task does not attach voice metadata")
        model.busy = false
        sent.removeAll()

        // 3i) Spoken round with no ASR stream ID omits `voice`.
        withId = false
        say("打开设置")
        settle()
        expect(types() == ["prompt"] && sent.first?["voice"] == nil && sent.first?["message"] as? String == "打开设置", "spoken round without recognition ID omits voice metadata")
        model.busy = false

        // 3j) Backend exit dismisses any open dialog so answers are not stranded (kept last since exit resets state).
        model.handleRecord(["type": "ask", "id": "w-9", "kind": "confirm", "title": "需要你确认"])
        expect(model.dialog?.requestId == "w-9", "dialog is open before disconnect")
        model.backendExited(10)
        expect(model.dialog == nil, "backend exit dismisses pending dialog")
        // Outdated client exit code instructs user to update without showing reconnecting status.
        model.backendExited(13)
        expect(model.backendError == AppModel.outdatedText && model.statusTitle != AppModel.reconnectingText, "outdated exit prompts update without auto-reconnecting")
        model.backendError = nil
        model.backendFix = .reconnect
    }

    /// Verifies new default shortcuts (Opt+C / Opt+X), one-time gui.json migration, and Opt+X stopping tasks plus cancelling recording/recognition.
    @MainActor
    private static func checkDefaultShortcutsAndStop(_ expect: (Bool, String) -> Void) {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("paulibot-selfcheck-shortcuts-\(UUID().uuidString)")
        let savedHome = ProcessInfo.processInfo.environment["PAULIBOT_HOME"]
        let savedLanguage = UILanguage.current
        defer {
            if let savedHome { setenv("PAULIBOT_HOME", savedHome, 1) } else { unsetenv("PAULIBOT_HOME") }
            UILanguage.current = savedLanguage
            try? FileManager.default.removeItem(at: baseDir)
        }

        // Default shortcuts: Opt+C (voice start/steer) and Opt+X (stop/interrupt).
        expect(ShortcutSpec.fallback.display == "⌥C" && ShortcutSpec.fallback.problem == nil, "default voice shortcut is ⌥C and valid")
        expect(ShortcutSpec.stopFallback.display == "⌥X" && ShortcutSpec.stopFallback.problem == nil, "default stop shortcut is ⌥X and valid")
        expect(ShortcutSpec.fallback.clash(with: .stopFallback, named: "停止任务") == nil, "default voice and stop shortcuts do not clash")
        expect(VoiceSettings().shortcut == .fallback, "default VoiceSettings uses ⌥C")

        let writeGui: (URL, [String: Any]) -> Void = { dir, obj in
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: obj) {
                try? data.write(to: dir.appendingPathComponent("gui.json"))
            }
        }
        let readGui: (URL) -> [String: Any] = { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("gui.json")),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return obj
        }
        let noRegister: (ShortcutSpec?) -> HotKeyError? = { _ in nil }

        // 1) Fresh install: no gui.json; defaults to Opt+X / Opt+C without eagerly writing gui.json.
        let freshDir = baseDir.appendingPathComponent("fresh")
        setenv("PAULIBOT_HOME", freshDir.path, 1)
        let freshModel = AppModel(registerStopShortcut: noRegister, agentHome: freshDir.path)
        let recorder = ShortcutRecorder.Field()
        recorder.bind(to: freshModel)
        expect(recorder.acceptsFirstResponder && recorder.needsPanelToBecomeKey,
               "idle shortcut recorder accepts explicit focus")
        freshModel.busy = true
        expect(!recorder.acceptsFirstResponder && !recorder.needsPanelToBecomeKey
               && !recorder.acceptsFirstMouse(for: nil) && !recorder.isAccessibilityEnabled()
               && !recorder.accessibilityPerformPress() && !recorder.recording,
               "a running task prevents mouse, keyboard and accessibility capture without waiting for a redraw")
        freshModel.busy = false
        expect(recorder.acceptsFirstResponder && recorder.isAccessibilityEnabled() && !recorder.recording,
               "task completion enables shortcut editing without resuming capture")
        expect(freshModel.stopShortcut == .stopFallback && freshModel.loadVoiceSettings().shortcut == .fallback, "fresh config defaults to ⌥X and ⌥C")
        expect(!FileManager.default.fileExists(atPath: freshDir.appendingPathComponent("gui.json").path), "unmodified fresh config does not write gui.json")

        // 2) Legacy config with persisted Opt+Shift+Space voice shortcut and unset stop shortcut migrates to Opt+C / Opt+X while preserving other fields.
        let legacyVoiceDir = baseDir.appendingPathComponent("legacy-voice")
        writeGui(legacyVoiceDir, ["voice": ["shortcut": ShortcutSpec.legacyFallback.json, "livePartials": true]])
        setenv("PAULIBOT_HOME", legacyVoiceDir.path, 1)
        let legacyVoiceModel = AppModel(registerStopShortcut: noRegister, agentHome: legacyVoiceDir.path)
        let migratedVoice = legacyVoiceModel.loadVoiceSettings()
        expect(legacyVoiceModel.stopShortcut == .stopFallback && migratedVoice.shortcut == .fallback && migratedVoice.livePartials, "legacy ⌥⇧Space migrates to ⌥C while preserving other voice settings")
        expect(readGui(legacyVoiceDir)["shortcutsVersion"] as? Int == ShortcutMigration.currentVersion, "migration writes shortcutsVersion")

        // 3) Legacy config with both old defaults migrates both to the new defaults.
        let legacyBothDir = baseDir.appendingPathComponent("legacy-both")
        writeGui(legacyBothDir, ["stopShortcut": ShortcutSpec.legacyStopFallback.json, "voice": ["shortcut": ShortcutSpec.legacyFallback.json]])
        setenv("PAULIBOT_HOME", legacyBothDir.path, 1)
        let legacyBothModel = AppModel(registerStopShortcut: noRegister, agentHome: legacyBothDir.path)
        expect(legacyBothModel.stopShortcut == .stopFallback && legacyBothModel.loadVoiceSettings().shortcut == .fallback, "legacy ⌃⌥⌘. and ⌥⇧Space both migrate to ⌥X and ⌥C")

        // 4) Explicitly cleared shortcuts (null) remain cleared after migration.
        let clearedDir = baseDir.appendingPathComponent("cleared")
        writeGui(clearedDir, ["stopShortcut": NSNull(), "voice": ["shortcut": NSNull()]])
        setenv("PAULIBOT_HOME", clearedDir.path, 1)
        let clearedModel = AppModel(registerStopShortcut: noRegister, agentHome: clearedDir.path)
        expect(clearedModel.stopShortcut == nil && clearedModel.loadVoiceSettings().shortcut == nil, "cleared shortcuts stay nil after migration")

        // 5) Custom user shortcuts are left untouched.
        let customStop = ShortcutSpec(keyCode: 40, modifiers: 2304, label: "K") // Opt+Cmd+K
        let customVoice = ShortcutSpec(keyCode: 9, modifiers: 2048, label: "V") // Opt+V
        let customDir = baseDir.appendingPathComponent("custom")
        writeGui(customDir, ["stopShortcut": customStop.json, "voice": ["shortcut": customVoice.json]])
        setenv("PAULIBOT_HOME", customDir.path, 1)
        let customModel = AppModel(registerStopShortcut: noRegister, agentHome: customDir.path)
        expect(customModel.stopShortcut == customStop && customModel.loadVoiceSettings().shortcut == customVoice, "user-customized shortcuts are preserved")

        // 6) Avoid creating clashes when one shortcut already occupies the other's new default.
        let voiceUsedNewStopDir = baseDir.appendingPathComponent("voice-uses-opt-x")
        writeGui(voiceUsedNewStopDir, ["voice": ["shortcut": ShortcutSpec.stopFallback.json]])
        setenv("PAULIBOT_HOME", voiceUsedNewStopDir.path, 1)
        let voiceUsedNewStopModel = AppModel(registerStopShortcut: noRegister, agentHome: voiceUsedNewStopDir.path)
        expect(voiceUsedNewStopModel.loadVoiceSettings().shortcut == .stopFallback && voiceUsedNewStopModel.stopShortcut == .legacyStopFallback, "keeps stop on ⌃⌥⌘. when legacy voice already used ⌥X")

        let stopUsedNewVoiceDir = baseDir.appendingPathComponent("stop-uses-opt-c")
        writeGui(stopUsedNewVoiceDir, ["stopShortcut": ShortcutSpec.fallback.json, "voice": ["shortcut": ShortcutSpec.legacyFallback.json]])
        setenv("PAULIBOT_HOME", stopUsedNewVoiceDir.path, 1)
        let stopUsedNewVoiceModel = AppModel(registerStopShortcut: noRegister, agentHome: stopUsedNewVoiceDir.path)
        expect(stopUsedNewVoiceModel.stopShortcut == .fallback && stopUsedNewVoiceModel.loadVoiceSettings().shortcut == .legacyFallback, "keeps voice on ⌥⇧Space when legacy stop already used ⌥C")

        // 7) Reverting manually to legacy shortcuts after migration persists across relaunches.
        let userRevertedDir = baseDir.appendingPathComponent("reverted")
        setenv("PAULIBOT_HOME", userRevertedDir.path, 1)
        let revertWriter = AppModel(registerStopShortcut: noRegister, agentHome: userRevertedDir.path)
        revertWriter.stopShortcut = .legacyStopFallback
        var revertedVoiceSettings = VoiceSettings()
        revertedVoiceSettings.shortcut = .legacyFallback
        revertWriter.saveVoiceSettings(revertedVoiceSettings)
        let revertReader = AppModel(registerStopShortcut: noRegister, agentHome: userRevertedDir.path)
        expect(revertReader.stopShortcut == .legacyStopFallback && revertReader.loadVoiceSettings().shortcut == .legacyFallback, "manual revert to legacy shortcuts after migration is not overwritten")

        // 8) Opt+X (triggerStopShortcut) behavior across idle, recording, processing, and mid-task steering states.
        let stopDir = baseDir.appendingPathComponent("stop-behavior")
        setenv("PAULIBOT_HOME", stopDir.path, 1)
        let model = AppModel(registerStopShortcut: noRegister, agentHome: stopDir.path)
        var events: [String] = []
        model.controlSink = { command in events.append(command["type"] as? String ?? "?") }
        let clock = StaticVoiceClock()
        let voice = VoiceController(settings: VoiceSettings(), wavURL: stopDir.appendingPathComponent("voice/last.wav"),
                                    home: stopDir.path, clock: clock, headless: true, registerShortcut: noRegister, persist: { _ in })
        defer { voice.tearDown() }
        voice.sourceFactory = { NoopAudioSource() }
        voice.permissionProvider = { .granted }
        voice.session.detectorFactory = { AlwaysSpeechDetector() }
        voice.onText = { [weak model] text in model?.handleVoiceText(text) }
        voice.onRoundBegan = { [weak model] in model?.voiceRoundBegan() }
        voice.onRoundEnded = { [weak model] delivered in if !delivered { model?.voiceRoundEnded() } }
        model.voice = voice

        // 8a) Idle and not recording: Opt+X is a no-op.
        model.triggerStopShortcut()
        expect(events.isEmpty && model.entries.isEmpty && !model.busy, "Opt+X is a no-op when idle and not recording")

        // 8b) Recording while idle: Opt+X cancels capture without emitting stop or adding a transcript entry.
        let rec1 = PendingRecognizer()
        voice.recognizerFactory = { rec1 }
        voice.hotkey.down()
        expect(voice.session.phase == .recording && voice.hotkey.machine.recording, "Opt+C starts recording while idle")
        model.triggerStopShortcut()
        expect(voice.session.phase == .idle && voice.session.lastOutcome == "cancelled" && rec1.cancelled == 1, "Opt+X cancels idle recording")
        expect(voice.hotkey.machine.phase == .idle && events.isEmpty && model.entries.isEmpty, "cancelling idle recording resets hotkey without sending stop or adding entries")

        // 8c) Processing while idle: Opt+X cancels recognition without sending stop.
        let rec2 = PendingRecognizer()
        voice.recognizerFactory = { rec2 }
        voice.start(viaHotkey: false)
        voice.session.ingest([Int16](repeating: 4000, count: 6400)) // 0.4 s voiced speech
        voice.session.finish()
        expect(voice.session.phase == .processing, "finishing recording enters processing")
        model.triggerStopShortcut()
        expect(voice.session.phase == .idle && voice.session.lastOutcome == "cancelled" && rec2.cancelled == 1 && events.isEmpty && model.entries.isEmpty, "Opt+X cancels idle processing without sending stop")

        // 8d) Task running + steering recording: Opt+X aborts task and cancels recording without sending resume first.
        let rec3 = PendingRecognizer()
        voice.recognizerFactory = { rec3 }
        model.busy = true
        voice.hotkey.down()
        expect(model.voicePaused && voice.session.phase == .recording && events == ["pause"], "Opt+C during task sends pause before steering")
        model.triggerStopShortcut()
        expect(!model.busy && !model.voicePaused && voice.session.phase == .idle && voice.session.lastOutcome == "cancelled" && rec3.cancelled == 1, "Opt+X during task steer stops task and cancels recording")
        expect(events == ["pause", "abort"], "Opt+X during task steer sends abort directly without resume")
        expect(model.entries.last?.kind == .interrupted, "stopping task records an interrupted transcript entry")

        // 8e) Task running + steering processing: Opt+X aborts task and cancels recognition without sending resume.
        events.removeAll()
        model.entries.removeAll()
        let rec4 = PendingRecognizer()
        voice.recognizerFactory = { rec4 }
        model.busy = true
        voice.start(viaHotkey: false)
        voice.session.ingest([Int16](repeating: 4000, count: 6400))
        voice.session.finish()
        expect(model.voicePaused && voice.session.phase == .processing && events == ["pause"], "task steer enters processing")
        model.triggerStopShortcut()
        expect(!model.busy && !model.voicePaused && voice.session.phase == .idle && rec4.cancelled == 1 && events == ["pause", "abort"], "Opt+X during task steer processing stops task and cancels recognition without resume")

        // 8f) Verbal stop during active task finishes normally via deliver (lastOutcome=text) without spurious resume.
        events.removeAll()
        model.entries.removeAll()
        let rec5 = PendingRecognizer()
        voice.recognizerFactory = { rec5 }
        model.busy = true
        voice.start(viaHotkey: false)
        voice.session.ingest([Int16](repeating: 4000, count: 6400))
        voice.session.finish()
        voice.session.deliver(.success("停止"), seconds: 0.4)
        expect(!model.busy && !model.voicePaused && voice.session.phase == .idle && voice.session.lastOutcome == "text" && events == ["pause", "abort"], "verbal stop completes normally without spurious resume")
    }
}
