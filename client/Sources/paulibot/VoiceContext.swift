import Foundation

// Metadata attached to spoken commands sent to the cloud (the `voice` field in connect.commands.schema.json).
//
// When spoken input is sent to the agent, it uses the normal command (prompt, steer, abort, answer) plus a `voice` object:
// which recognition stream it came from, microphone category, when recording started, and when speech ended—the four facts the cloud cannot derive itself.
//
// Rules:
// - **Never send audio here.** Audio already reached the cloud over the ASR stream; the cloud correlates by recognition_id.
// - Utterances not delivered to the agent (too short, no speech, cancelled, recognition failed, or ignored as non-answer) send nothing.
// - Do not decorate the utterance text itself; the presence of `voice` marks it as spoken.
// - Report microphone category only (builtin / bluetooth / usb / other), never the device name, which often contains personal names.

/// Result of a single voice input round (produced by VoiceSession).
struct VoiceTurn {
    var id: String
    /// Stream ID assigned by the recognition service; nil if nothing was sent to ASR (too short, no speech, etc.).
    var asrId: String?
    var startedMs: Int64
    var endedMs: Int64
    /// Moment recording stopped (key released, limit reached, cancelled, or error). endedMs is when recognition completed, after ASR latency.
    var recordingEndedMs: Int64
    /// Microphone category for this round: builtin, bluetooth, usb, or other (fallback); never the device name.
    var deviceType: String
    /// VoiceSession outcome: text, too_short, no_speech, silent, no_signal, cancelled, empty, recognizer_..., or capture_failed.
    var outcome: String
    var text: String
}

/// Builds the wire `voice` payload attached to commands (pure functions).
enum VoiceInfo {
    /// Microphone categories recognized by the wire protocol.
    static let deviceTypes: Set<String> = ["builtin", "bluetooth", "usb", "other"]

    /// Valid protocol ID: starts with an ASCII alphanumeric, contains only ASCII alphanumerics, `_`, or `-`, up to 64 characters.
    static func isId(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, s.unicodeScalars.count <= 64 else { return false }
        let alnum = { (u: Unicode.Scalar) in u.isASCII && (CharacterSet.alphanumerics.contains(u)) }
        return alnum(first) && s.unicodeScalars.allSatisfy { alnum($0) || $0 == "_" || $0 == "-" }
    }

    /// Wire payload for this turn. Returns nil if there is no recognition ID (so the cloud has no audio to correlate), sending the command as plain text.
    static func wire(_ turn: VoiceTurn?) -> [String: Any]? {
        guard let turn, let id = turn.asrId, isId(id) else { return nil }
        let started = max(0, turn.startedMs)
        return [
            "recognition_id": id,
            "device_type": deviceTypes.contains(turn.deviceType) ? turn.deviceType : "other",
            "started_ms": started,
            // Speech end time is never earlier than start time.
            "speech_ended_ms": max(started, turn.recordingEndedMs),
        ]
    }
}

@MainActor
extension AppModel {
    /// Called when a voice round finishes (`VoiceController.onTurn`): keep turns that produced text so the resulting agent command attaches them; discard others.
    func voiceTurnEnded(_ turn: VoiceTurn) {
        pendingVoiceTurn = turn.outcome == "text" ? turn : nil
    }

    /// Consumes the pending voice turn (nil for typed input).
    func takeVoiceTurn() -> VoiceTurn? {
        defer { pendingVoiceTurn = nil }
        return pendingVoiceTurn
    }

    /// Attaches `voice` metadata to a command when `spoken` is true; returns the command unchanged otherwise.
    func withVoice(_ command: [String: Any], spoken: Bool) -> [String: Any] {
        guard spoken, let voice = VoiceInfo.wire(takeVoiceTurn()) else { return command }
        var out = command
        out["voice"] = voice
        return out
    }
}
