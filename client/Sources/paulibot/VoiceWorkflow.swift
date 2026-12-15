import Foundation

// Voice workflow: recognized speech submits immediately; pressing the same shortcut during a task steers it
// (pausing execution while speaking, enqueueing the note, then resuming); during a confirmation prompt, saying confirm/stop answers directly.
// Always enabled; not exposed as a toggle in Settings.

/// Classifies whether a spoken utterance is an unambiguous yes/no answer to a confirmation or handoff prompt.
/// Matches only when the entire normalized utterance (stripped of punctuation, whitespace, and trailing particles) is a known answer word,
/// so longer sentences are never mistaken for confirmation of a risky action.
enum VoiceAnswer {
    enum Kind: Equatable { case yes, no, other }

    private static let yes: Set<String> = [
        "确认", "确认继续", "确认继续做", "确认执行", "确定", "继续", "继续做", "好", "好的", "可以", "可以的", "可以了", "行", "行的",
        "没问题", "同意", "是", "是的", "对", "对的", "做", "去", "执行", "开始", "弄好了", "我弄好了", "好了", "我好了", "搞定了", "我搞定了",
        "ok", "okay", "yes", "yeah", "yep", "sure", "confirm", "confirmed", "continue", "goahead", "go", "proceed", "doit", "done", "imdone", "alright", "allright",
    ]
    private static let no: Set<String> = [
        "停止", "停下", "停", "停止任务", "不行", "不可以", "不要", "不", "否", "取消", "算了", "别", "别做", "不做", "别做了", "不做了", "不要做",
        "拒绝", "不同意", "不确认", "no", "nope", "stop", "stopit", "cancel", "dont", "abort", "deny", "reject",
    ]
    /// Utterances that abort an active task when no confirmation dialog is waiting (same effect as clicking Stop).
    private static let stop: Set<String> = [
        "停止", "停下", "停", "停止任务", "停下来", "别做了", "不做了", "别弄了", "算了", "取消", "取消任务", "终止", "结束任务", "不要做了", "stop",
        "stopit", "stopthetask", "stoptask", "cancel", "abort", "halt",
    ]

    static func normalize(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        var s = String(folded.unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) })
        // Strip trailing Chinese modal particles from multi-character answers.
        while s.count > 1, let last = s.last, "吧啊呀哦啦嘛呢".contains(last) { s.removeLast() }
        return s
    }

    static func interpret(_ text: String) -> Kind {
        let n = normalize(text)
        if yes.contains(n) { return .yes }
        if no.contains(n) { return .no }
        return .other
    }

    static func isStop(_ text: String) -> Bool { stop.contains(normalize(text)) }
}

@MainActor
extension AppModel {
    /// Sends an answer or control command (answer, abort, pause, resume) to the cloud; injectable sink for selfcheck.
    func sendControl(_ command: [String: Any]) {
        if let sink = controlSink { sink(command) } else { backend.send(command) }
    }

    /// Called when a voice round begins: if a task is running without a pending prompt, pause the server so it stops acting while the user speaks.
    func voiceRoundBegan() {
        guard voice?.settings.autoSubmit == true, busy, dialog == nil, !voicePaused else { return }
        voicePaused = true
        sendControl(["type": "pause"])
    }

    /// Called when a voice round ends (steered, cancelled, or failed): resumes the server if we previously paused it.
    func voiceRoundEnded() {
        guard voicePaused else { return }
        voicePaused = false
        sendControl(["type": "resume"])
    }

    /// Handles recognized speech from `VoiceController.onText`:
    ///   - Pending prompt (confirm / handoff): accept only unambiguous yes/no answers; otherwise show a hint and ignore.
    ///   - Active task: verbal stop aborts the task; anything else steers the running agent before its next step.
    ///   - Idle: starts a new task directly without touching any typed draft in the input field.
    /// Falls back to inserting text into the input field if autoSubmit is disabled.
    func handleVoiceText(_ raw: String) {
        let spoken = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { voiceRoundEnded(); return }
        guard voice?.settings.autoSubmit == true else {
            voiceRoundEnded()
            // Inserted into the input field rather than sent directly, so drop the pending voice metadata.
            pendingVoiceTurn = nil
            insertVoiceText(spoken)
            return
        }
        if let d = dialog {
            voiceRoundEnded()
            let usable = d.method != "select" && d.options.count >= 2
            switch VoiceAnswer.interpret(spoken) {
            case .yes where usable:
                entries.append(TranscriptEntry(kind: .info, text: Self.voicePrefix + d.options[0]))
                answer(d.options[0], spoken: true)
            case .no where usable:
                entries.append(TranscriptEntry(kind: .info, text: Self.voicePrefix + d.options[1]))
                // Saying "stop" during a prompt answers "no" to that prompt without sending a separate abort.
                answer(d.options[1], spoken: true)
            default:
                let hint = d.method == "select"
                    ? L("voice.workflow.waiting_select_ignored", spoken)
                    : L("voice.workflow.waiting_confirm_ignored", spoken)
                entries.append(TranscriptEntry(kind: .info, text: hint))
                // Ignored utterance is not sent to the agent: discard pending voice metadata.
                pendingVoiceTurn = nil
            }
            return
        }
        if busy {
            if VoiceAnswer.isStop(spoken) {
                entries.append(TranscriptEntry(kind: .info, text: Self.voicePrefix + L("common.stop")))
                stop(spoken: true)
                voiceRoundEnded()
                return
            }
            // Wait until the steer command is acknowledged before resuming, so the agent does not take an extra stale step first.
            sendSteer(spoken, label: "（语音插话）", voice: true) { [weak self] in self?.voiceRoundEnded() }
            return
        }
        voiceRoundEnded()
        guard serverReachable else {
            pendingVoiceTurn = nil
            insertVoiceText(spoken)
            entries.append(TranscriptEntry(kind: .info, text: L("voice.workflow.offline_to_input")))
            return
        }
        startTask(spoken, voice: true)
    }

    /// Prefix used for transcript notes recording spoken answers or stop commands.
    static var voicePrefix: String { L("voice.workflow.voice_prefix") }

    /// Starts a new task (invoked by pressing Enter in the input bar or completing a voice utterance).
    func startTask(_ text: String, voice: Bool = false) {
        entries.append(TranscriptEntry(kind: .user, text: text))
        busy = true
        mode = "running"
        // A task begins by reading the screen, so show "Reading screen" immediately instead of a generic waiting message.
        statusTitle = L("voice.workflow.reading_screen")
        statusDetail = ""
        goal = ""
        // Send raw text without decoration; spoken commands attach the `voice` metadata object.
        backend.send(withVoice(["type": "prompt", "message": text], spoken: voice)) { [weak self] r in
            guard let self else { return }
            if (r["success"] as? Bool) != true {
                self.busy = false
                self.mode = "failed"
                self.entries.append(TranscriptEntry(kind: .error, text: L("voice.workflow.task_not_started_prefix") + Self.commandError(r["error"] as? String)))
            }
        }
    }

    /// Sends a mid-task steer message into the agent's queue. `then` runs once the response returns (success or failure).
    func sendSteer(_ text: String, label: String, voice: Bool = false, then: (() -> Void)? = nil) {
        entries.append(TranscriptEntry(kind: .user, text: "\(label)\(text)"))
        backend.send(withVoice(["type": "steer", "message": text], spoken: voice)) { [weak self] r in
            if (r["success"] as? Bool) != true { self?.entries.append(TranscriptEntry(kind: .error, text: L("voice.workflow.note_not_delivered_prefix") + Self.commandError(r["error"] as? String))) }
            then?()
        }
    }
}
