import Foundation

#if !PAULIBOT_RELEASE_PACKAGE
/// Excluded from release packages (which define PAULIBOT_RELEASE_PACKAGE at build time).
/// `paulibot wire-samples`: **for protocol schema tests only**.
/// Runs headlessly without connecting to a server, exercising the real panel flows (prompt, steer, answer, stop, new conversation, remote settings)
/// and printing each outbound command as one JSON line on stdout:
///   {"kind":"command","line":{...}}   command framed with a request ID by BackendClient.send
/// Schema tests validate every line emitted here against the wire protocol schemas so client and schema stay in sync.
/// Always invoke real panel actions here rather than hand-constructing wire payloads.
enum WireSamples {
    @MainActor
    static func run() -> Int32 {
        // Use a temporary config directory so the user's real settings are never touched.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paulibot-wire-samples-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        setenv("PAULIBOT_HOME", dir.path, 1)

        var out: [[String: Any]] = []
        let model = AppModel(registerStopShortcut: { _ in nil })
        // Bypass DeviceClient: record every command and return a synthetic success reply so the panel proceeds as if connected.
        model.backend.loopback = { command in
            out.append(["kind": "command", "line": command])
            let type = command["type"] as? String ?? ""
            var reply: [String: Any] = ["type": "response", "command": type, "success": true]
            if let id = command["id"] { reply["id"] = id }
            if type == "get_settings" || type == "set_settings" {
                var settings: [String: Any] = ["allowAll": true, "maxTurns": 200, "browser": ""]
                for (k, v) in command["settings"] as? [String: Any] ?? [:] { settings[k] = v }
                reply["data"] = ["settings": settings]
            }
            return reply
        }
        model.backendReady = true
        /// Drain queued main-runloop callbacks (command responses).
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }

        // Typed task prompt followed by a mid-task steer.
        model.startTask("打开计算器，算 23 乘 17")
        settle()
        model.sendSteer("用深色的", label: "")
        settle()

        // Agent prompts: confirm "yes", and choose the second option in a select prompt.
        model.handleRecord(["type": "ask", "id": "ui-1", "kind": "confirm", "title": "发送邮件", "message": "收件人：a@example.com"])
        if let d = model.dialog { model.answer(d.options[0]) }
        model.handleRecord(["type": "ask", "id": "ui-2", "kind": "select", "title": "用哪个浏览器？", "options": ["Chrome", "Safari"]])
        if let d = model.dialog { model.answer(d.options[1]) }
        // Server-labeled waiting prompts (handoff / confirm): answer yes once and no once.
        model.handleRecord(["type": "ask", "id": "w-1", "kind": "confirm", "title": "需要你来接手", "message": "要输入银行卡密码", "confirmLabel": "我弄好了，继续", "cancelLabel": "停止任务"])
        if let d = model.dialog { model.answer(d.options[0]) }
        model.handleRecord(["type": "ask", "id": "w-2", "kind": "confirm", "title": "需要你确认", "message": "要发送邮件", "confirmLabel": "确认，继续做", "cancelLabel": "不行，停止"])
        if let d = model.dialog { model.answer(d.options[1]) }
        settle()

        // Stopping while a prompt is open sends only an abort command (server dismisses the pending ask).
        model.handleRecord(["type": "ask", "id": "ui-3", "kind": "confirm", "title": "删除文件", "message": "3 个文件"])
        model.stop()
        settle()

        // Spoken flows: prompt, steer, answer, and stop with real `voice` metadata construction.
        var spoken = 0
        func said(_ text: String) {
            spoken += 1
            model.voiceTurnEnded(VoiceTurn(id: UUID().uuidString.lowercased(), asrId: "asr_00000000000\(spoken)", startedMs: 1_765_350_000_000 + Int64(spoken) * 10_000,
                                           endedMs: 1_765_350_002_600 + Int64(spoken) * 10_000, recordingEndedMs: 1_765_350_002_100 + Int64(spoken) * 10_000,
                                           deviceType: spoken == 1 ? "builtin" : "某某的 AirPods", outcome: "text", text: text))
        }
        said("打开计算器")
        model.startTask("打开计算器", voice: true)
        settle()
        said("用深色的")
        model.sendSteer("用深色的", label: "", voice: true)
        settle()
        model.handleRecord(["type": "ask", "id": "w-3", "kind": "confirm", "title": "需要你确认", "message": "要发送邮件", "confirmLabel": "确认，继续做", "cancelLabel": "不行，停止"])
        said("确认")
        if let d = model.dialog { model.answer(d.options[0], spoken: true) }
        settle()
        said("停止")
        model.stop(spoken: true)
        settle()

        // New conversation; fetch and update two remote settings.
        model.newConversation()
        settle()
        model.fetchRemoteSettings()
        settle()
        model.setAllowAll(false)
        settle()
        model.browser = "Safari"
        model.saveBrowser()
        settle()

        for item in out {
            guard let data = try? JSONSerialization.data(withJSONObject: item, options: [.withoutEscapingSlashes, .sortedKeys]) else { return 1 }
            print(String(decoding: data, as: UTF8.self))
        }
        return 0
    }
}
#endif
