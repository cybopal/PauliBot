import Foundation

// Unified speech recognition interface; the frontend talks only to this protocol:
//   begin -> feed x N (20 ms frames, 16 kHz mono s16) -> finish to obtain final text; cancel aborts at any time.
// Supports both local recognizers and streaming cloud ASR (emitting onPartial during feed and returning final text on finish).

struct VoiceStreamInfo {
    var sessionId: String
    var sampleRate = AudioFrame.sampleRate
    var channels = 1
    /// Empty lets the backend auto-detect language.
    var locale = ""
    var hotwords: [String] = []
}

enum VoiceRecognizeError: Error, Equatable {
    /// No recognition backend configured.
    case notConfigured
    /// Requires user action in Settings (missing credentials, bad auth, account not provisioned). Message is user-facing; notice card includes a link to Settings.
    case needsSetup(String)
    /// Backend exists but is currently unavailable (offline, busy, etc.). Message is user-facing.
    case unavailable(String)
    /// Recognition failed mid-stream.
    case failed(String)
}

protocol SpeechRecognizer: AnyObject {
    var name: String { get }
    /// Invoked by streaming backends with intermediate transcripts (non-streaming backends do not call it). Main thread.
    var onPartial: ((String) -> Void)? { get set }
    /// Invoked when the backend hits an unrecoverable error during recording (e.g. auth failure) so the voice bar stops immediately. Main thread.
    var onFatal: ((VoiceRecognizeError) -> Void)? { get set }
    /// Starts a round. Throws if unavailable so the voice bar reports the reason before recording begins.
    func begin(_ info: VoiceStreamInfo) throws
    /// Feeds one processed audio frame (post-gain). Called on the main thread; must stay lightweight.
    func feed(_ frame: AudioFrame)
    /// Ends recording and requests final text. Completion may run on any thread.
    func finish(_ done: @escaping (Result<String, VoiceRecognizeError>) -> Void)
    /// Cancels the current round and discards any result.
    func cancel()
    /// Server-assigned stream ID from the handshake; nil if unconnected or unsupported. Used to correlate with server logs.
    var streamId: String? { get }
}

extension SpeechRecognizer {
    var streamId: String? { nil }
}

/// Fallback when no recognizer is configured: capture, preprocessing, and HUD still run, then inform the user recognition is not configured.
final class UnconfiguredRecognizer: SpeechRecognizer {
    let name = "unconfigured"
    var onPartial: ((String) -> Void)?
    var onFatal: ((VoiceRecognizeError) -> Void)?
    func begin(_ info: VoiceStreamInfo) throws {}
    func feed(_ frame: AudioFrame) {}
    func finish(_ done: @escaping (Result<String, VoiceRecognizeError>) -> Void) { done(.failure(.notConfigured)) }
    func cancel() {}
}

/// Used by automated tests and `voice_inject`: returns a scripted text or error with optional delay and partial transcripts.
final class ScriptedRecognizer: SpeechRecognizer {
    let name = "scripted"
    var onPartial: ((String) -> Void)?
    var onFatal: ((VoiceRecognizeError) -> Void)?
    var result: Result<String, VoiceRecognizeError>
    var beginError: VoiceRecognizeError?
    var delay: TimeInterval
    var partials: [String]
    private(set) var fed = 0
    private(set) var feedSamples = 0
    private(set) var began = 0
    private(set) var cancelled = 0
    private(set) var lastInfo: VoiceStreamInfo?

    init(result: Result<String, VoiceRecognizeError> = .success("好的"), delay: TimeInterval = 0, partials: [String] = []) {
        self.result = result
        self.delay = delay
        self.partials = partials
    }

    func begin(_ info: VoiceStreamInfo) throws {
        began += 1
        lastInfo = info
        fed = 0
        feedSamples = 0
        if let beginError { throw beginError }
    }

    func feed(_ frame: AudioFrame) {
        fed += 1
        feedSamples += frame.samples.count
        // Emit one partial every 25 frames (0.5 s) to mimic a streaming backend.
        if fed % 25 == 0, !partials.isEmpty { onPartial?(partials[min(fed / 25 - 1, partials.count - 1)]) }
    }

    func finish(_ done: @escaping (Result<String, VoiceRecognizeError>) -> Void) {
        let r = result
        if delay <= 0 { done(r) } else { DispatchQueue.global().asyncAfter(deadline: .now() + delay) { done(r) } }
    }

    func cancel() { cancelled += 1 }
}
