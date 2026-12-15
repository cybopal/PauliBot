import Combine
import Foundation

// Full lifecycle of a voice input round: start capture -> ingest frames, preprocess, compute levels, update HUD -> decide too-short / no-speech / ready on finish -> hand off to recognizer -> deliver text.
// Contains no window, microphone, or real clock: time comes from VoiceClock and frames are pushed by the caller, so the state machine runs deterministically in selfcheck.
// Voice bar phases: recording -> processing -> collapse; errors and empty outcomes show a notice card.

/// Clock and timer abstraction: backed by system timers in production and manual stepping in selfcheck.
@MainActor
protocol VoiceClock: AnyObject {
    var now: Double { get }
    /// Returns a cancellation closure.
    func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void
    func every(_ seconds: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void
}

@MainActor
final class SystemVoiceClock: VoiceClock {
    var now: Double { ProcessInfo.processInfo.systemUptime }

    func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void {
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }

    func every(_ seconds: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in MainActor.assumeIsolated { work() } }
        RunLoop.main.add(timer, forMode: .common)   // Keep ticking while menus are open or windows are dragged
        return { timer.invalidate() }
    }
}

/// Notice card displayed on the voice bar (error, no speech, missing permission, etc.).
struct VoiceNotice: Equatable {
    enum Kind: Equatable { case warning, info }
    enum Target: Equatable { case microphoneSettings, voiceSettings }
    var kind: Kind = .warning
    var title: String
    var message: String = ""
    /// Third line describing the next step; rendered as a clickable link when `target` is set.
    var action: String = ""
    var target: Target?
    /// Actionable / setup notices stay visible longer and pause auto-dismiss while hovered.
    var holdable = false

    private static var cannotRecord: String { L("voice.notice.cannot_record") }
    static var microphoneDenied: VoiceNotice { VoiceNotice(title: L("voice.notice.mic_denied.title"), message: cannotRecord, action: L("voice.notice.mic_denied.action"), target: .microphoneSettings, holdable: true) }
    static var microphoneRestricted: VoiceNotice { VoiceNotice(title: L("voice.notice.mic_restricted.title"), message: cannotRecord, action: L("voice.notice.mic_restricted.action"), holdable: true) }
    static var microphoneAllowed: VoiceNotice { VoiceNotice(kind: .info, title: L("voice.notice.mic_allowed.title"), message: L("voice.notice.mic_allowed.message"), action: L("voice.notice.mic_allowed.action")) }
    static var noMicrophone: VoiceNotice { VoiceNotice(title: L("voice.notice.no_mic.title"), message: cannotRecord, action: L("voice.notice.no_mic.action"), holdable: true) }
    /// All-zero capture: device opened but produces no signal (muted, hardware off, or push-to-talk device).
    static func noSignal(device: String) -> VoiceNotice {
        VoiceNotice(title: L("voice.notice.no_signal.title"), message: device.isEmpty ? L("voice.notice.no_signal.message") : L("voice.notice.no_signal.device_message", device),
                    action: L("voice.notice.no_signal.action"), target: .voiceSettings, holdable: true)
    }
    static var selectedMicrophoneMissing: VoiceNotice { VoiceNotice(title: L("voice.notice.selected_mic_missing.title"), message: cannotRecord, action: L("voice.notice.selected_mic_missing.action"), holdable: true) }
    static var tooShort: VoiceNotice { VoiceNotice(kind: .info, title: L("voice.notice.too_short.title"), message: L("voice.notice.too_short.message"), action: L("voice.notice.too_short.action")) }
    static var noSpeech: VoiceNotice { VoiceNotice(kind: .info, title: L("voice.notice.no_speech.title"), message: L("voice.notice.no_speech.message"), action: L("voice.notice.no_speech.action")) }
    static var emptyResult: VoiceNotice { VoiceNotice(kind: .info, title: L("voice.notice.no_speech.title"), message: L("voice.notice.empty_result.message"), action: L("voice.notice.empty_result.action")) }
    static func sourceFailed(_ reason: String) -> VoiceNotice { VoiceNotice(title: L("voice.notice.source_failed.title"), message: reason, action: L("voice.notice.source_failed.action")) }
    static func unavailable(_ reason: String) -> VoiceNotice { VoiceNotice(title: L("voice.notice.unavailable.title"), message: reason, action: L("voice.notice.unavailable.action"), holdable: true) }
    static func needsSetup(_ reason: String) -> VoiceNotice {
        VoiceNotice(title: L("voice.notice.needs_setup.title"), message: reason, action: L("voice.notice.needs_setup.action"), target: .voiceSettings, holdable: true)
    }
    static func failed(_ reason: String) -> VoiceNotice { VoiceNotice(title: L("voice.notice.failed.title"), message: reason, action: L("voice.notice.failed.action")) }
    static func notConfigured(seconds: Double) -> VoiceNotice {
        VoiceNotice(kind: .info, title: L("voice.notice.not_configured.title"), message: L("voice.notice.not_configured.message", String(format: "%.1f", seconds)), action: L("voice.notice.not_configured.action"), holdable: true)
    }
}

/// Observable state rendered by the voice bar HUD. SwiftUI views read it; only VoiceSession mutates it.
@MainActor
final class VoiceHudModel: ObservableObject {
    enum Phase: Equatable { case hidden, recording, processing, notice }

    @Published var phase: Phase = .hidden
    /// Exit animation in progress (pill collapsing toward the mic).
    @Published var leaving = false
    @Published var clock = "00:00"
    /// Waveform bar heights (points), newest at the end.
    @Published var bars: [CGFloat] = []
    /// Still waiting for caption while recording: drives the mic breathing ripple.
    @Published var waiting = true
    /// Prolonged silence: right action button switches to close and caption shows the silence hint.
    @Published var silent = false
    @Published var caption = ""
    /// Final 15-second countdown.
    @Published var countdown: Int?
    /// Hover tooltip over the checkmark describing how to finish.
    @Published var finishHint = ""
    @Published var notice: VoiceNotice?
    @Published var noticeDismissing = false
    @Published var showCard = true
    /// Monotonic counter used as view identity to replay the entrance animation.
    @Published var presentation = 0
    var visibleBars = 47

    func resetForNewRound() {
        leaving = false
        clock = "00:00"
        bars = [CGFloat](repeating: 3, count: visibleBars)
        waiting = true
        silent = false
        caption = ""
        countdown = nil
        notice = nil
        noticeDismissing = false
        presentation += 1
    }
}

@MainActor
final class VoiceSession {
    enum Phase: Equatable { case idle, recording, processing, notice }

    static let tickInterval = 0.09
    static let idleHintSeconds = 2.1
    static let leaveSeconds = 0.48
    static let noticeSeconds = 3.6
    static let blockedNoticeSeconds = 7.0
    static let noticeFadeSeconds = 0.3
    static let noticeHoverSeconds = 1.2

    let hud = VoiceHudModel()
    var recognizer: SpeechRecognizer
    var enhancement: VoiceEnhancement = .standard {
        didSet { pipeline.enhancement = enhancement }
    }
    /// Maximum recording duration (seconds) and final countdown window; lowered in selfcheck.
    var limitSeconds = 300.0
    var countdownFrom = 15
    /// Optional recording output path (nil disables saving); fixed filename overwritten each round.
    var wavURL: URL?
    var captionTail = 48

    /// Stops audio capture (called on finish, cancel, or error; idempotent).
    var onStopCapture: () -> Void = {}
    /// Signals round start and full end so the hotkey state machine resets cleanly.
    var onStarted: () -> Void = {}
    var onEnded: () -> Void = {}
    /// Delivers recognized text.
    var onText: (String) -> Void = { _ in }
    /// Signals round lifecycle (`delivered` = whether text was produced). Every started round emits exactly one end event.
    var onRoundBegan: () -> Void = {}
    var onRoundEnded: (_ delivered: Bool) -> Void = { _ in }
    /// Emitted once per round with outcome metadata and recognized text (no raw audio samples).
    /// Fired before `onText` for text outcomes so the panel can inspect it before dispatching the command (VoiceContext.swift).
    var onTurn: (VoiceTurn) -> Void = { _ in }
    /// Wall clock in milliseconds; stubbed in selfcheck.
    var wallClock: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// Active microphone category (wired to the audio source in VoiceController; defaults to "other" when unavailable).
    var deviceType: () -> String? = { nil }
    private var turnOpen = false
    private var turnStartedMs: Int64 = 0
    /// Timestamp when recording stopped (nil while still recording) and microphone category captured at stop time.
    private var recordingEndedMs: Int64?
    private var turnDeviceType: String?
    /// Records the first "stop recording" timestamp for this round right when stopping is triggered, before hardware teardown
    /// (closing a mic can take tens to hundreds of ms, especially Bluetooth headsets switching profiles).
    /// VoiceController calls this before tearing down the mic on normal finish; cancel/error/timeout paths fall back via stopCapture.
    func markRecordingEnded() {
        if turnOpen, recordingEndedMs == nil { recordingEndedMs = wallClock() }
    }
    /// Stops microphone capture and snapshots the device category before releasing the source.
    private func stopCapture() {
        markRecordingEnded()
        if turnOpen, turnDeviceType == nil { turnDeviceType = deviceType() }
        onStopCapture()
    }
    private func endTurn(outcome: String, text: String = "") {
        guard turnOpen else { return }
        turnOpen = false
        // If the round ended before capture stopped (e.g. cancel cleans up first), use now as the stop timestamp.
        let now = wallClock()
        let stopped = recordingEndedMs ?? now
        let type = turnDeviceType ?? deviceType() ?? "other"
        recordingEndedMs = nil
        turnDeviceType = nil
        onTurn(VoiceTurn(id: UUID().uuidString.lowercased(), asrId: recognizer.streamId, startedMs: turnStartedMs, endedMs: now, recordingEndedMs: stopped, deviceType: type, outcome: outcome, text: text))
    }
    private var roundOpen = false
    private func endRound(delivered: Bool) {
        guard roundOpen else { return }
        roundOpen = false
        onRoundEnded(delivered)
    }
    var onLog: (String) -> Void = { _ in }
    /// Current microphone display name (included in the "no signal" notice).
    var microphoneName: () -> String = { "" }
    /// Stop early after this many consecutive all-zero milliseconds at startup (device has no signal).
    static let deadAirMillis = 2_500

    private(set) var phase: Phase = .idle
    private(set) var generation = 0
    private(set) var lastStats = RecordingStats()
    private(set) var lastSpeechConfirmed = false
    private(set) var lastWav: URL?
    private(set) var lastOutcome = "none"
    private let clock: VoiceClock
    /// Creates a frame-level voice activity detector per round. Defaults to WebRTC; tests inject a deterministic stub.
    var detectorFactory: () -> FrameVoiceDetector = { WebRtcFrameDetector() }
    private var pipeline = VoicePipeline()
    private var tape = LevelTape()
    private var samples: [Int16] = []
    private var startedAt = 0.0
    private var audible = false
    /// Frame timestamp (ms) of the last waveform level update, throttled to every 120 ms.
    private var lastLevelEmit = -1_000
    private var cancelTick: (() -> Void)?
    private var cancelHide: (() -> Void)?
    private var noticeSeconds = 0.0
    private var sessionCounter = 0

    init(clock: VoiceClock, recognizer: SpeechRecognizer = UnconfiguredRecognizer()) {
        self.clock = clock
        self.recognizer = recognizer
        hud.bars = [CGFloat](repeating: 3, count: hud.visibleBars)
    }

    var isRecording: Bool { phase == .recording }
    var isBusy: Bool { phase == .recording || phase == .processing }
    var elapsed: Double { phase == .recording ? clock.now - startedAt : lastStats.seconds }

    // MARK: Start

    /// Starts a new round. Returns false without interrupting if already busy, or shows a notice and returns false if the recognizer cannot start.
    @discardableResult
    func begin() -> Bool {
        guard !isBusy else { return false }
        cancelHide?()
        cancelHide = nil
        generation += 1
        sessionCounter += 1
        pipeline = VoicePipeline(enhancement: enhancement, detector: detectorFactory())
        tape.reset()
        samples = []
        samples.reserveCapacity(AudioFrame.sampleRate * 20)
        audible = false
        lastLevelEmit = -1_000
        lastSpeechConfirmed = false
        turnOpen = false
        hud.resetForNewRound()
        let gen = generation
        recognizer.onPartial = { [weak self] text in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen, self.phase == .recording else { return }
                self.hud.caption = VoiceSession.tail(text, self.captionTail)
                self.hud.waiting = self.hud.caption.isEmpty
            }
        }
        recognizer.onFatal = { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen, self.phase == .recording else { return }
                self.onLog("voice: recognizer hit unrecoverable error, aborting round early")
                self.fail(VoiceSession.notice(for: error, seconds: self.elapsed), outcome: "recognizer_fatal")
            }
        }
        do {
            try recognizer.begin(VoiceStreamInfo(sessionId: "voice-\(sessionCounter)"))
        } catch let error as VoiceRecognizeError {
            show(notice: VoiceSession.notice(for: error, seconds: 0), outcome: "begin_failed")
            return false
        } catch {
            show(notice: .failed("\(error)"), outcome: "begin_failed")
            return false
        }
        startedAt = clock.now
        phase = .recording
        hud.phase = .recording
        cancelTick = clock.every(VoiceSession.tickInterval) { [weak self] in self?.tick() }
        onLog("voice: recording started (round \(sessionCounter), enhancement \(enhancement.rawValue), recognizer \(recognizer.name))")
        roundOpen = true
        turnOpen = true
        turnStartedMs = wallClock()
        recordingEndedMs = nil
        turnDeviceType = nil
        onRoundBegan()
        onStarted()
        return true
    }

    // MARK: Frame ingestion

    /// Accepts raw microphone PCM samples (16 kHz mono s16, arbitrary length) while recording.
    func ingest(_ raw: [Int16]) {
        guard phase == .recording else { return }
        for frame in pipeline.push(raw) { accept(frame) }
    }

    /// Processes each preprocessed frame to update the waveform and recognition stream:
    ///   - Only frames with the silence gate open are fed to the recognizer (closed frames are sub-0.001 silence and not uploaded); until speech is confirmed, the recognizer only buffers locally.
    ///   - Waveform: flattened to 0 before speech is confirmed or while gated; otherwise emits post-gain RMS every 120 ms.
    ///   - Silence hint: once any displayable level (> 0.015) has been seen, the "no sound" hint stays suppressed.
    private func accept(_ frame: AudioFrame) {
        samples.append(contentsOf: frame.samples)
        if frame.gateOpen { recognizer.feed(frame) }
        if !(frame.speechConfirmed && frame.gateOpen) {
            tape.push(level: 0)
            lastLevelEmit = frame.tsMillis
        } else if frame.tsMillis - lastLevelEmit >= 120 {
            tape.push(level: frame.level)
            lastLevelEmit = frame.tsMillis
        }
        if frame.gateOpen, VoiceLevel.display(frame.level) > 0 {
            audible = true
            if hud.silent { hud.silent = false }
        }
    }

    // MARK: Periodic tick (~11 Hz): timer, waveform, silence hint, and final 15 s countdown

    func tick() {
        guard phase == .recording else { return }
        let t = clock.now - startedAt
        let whole = Int(t)
        let text = String(format: "%02d:%02d", whole / 60, whole % 60)
        if hud.clock != text { hud.clock = text }
        for _ in 0..<4 { tape.step() }
        tape.sample()
        hud.bars = tape.barHeights(visible: hud.visibleBars)
        if pipeline.deadAirMillis >= VoiceSession.deadAirMillis {
            onLog("voice: initial \(pipeline.deadAirMillis) ms all-zero samples (no input signal), ending round early")
            fail(.noSignal(device: microphoneName()), outcome: "no_signal")
            return
        }
        // Show the silence hint after 2.1 s with neither caption nor audible signal (non-streaming backends show no caption during recording).
        let silent = t >= VoiceSession.idleHintSeconds && hud.caption.isEmpty && !audible
        if hud.silent != silent { hud.silent = silent }
        let remaining = max(0, Int(limitSeconds) - whole)
        let counting: Int? = remaining > 0 && remaining <= countdownFrom ? remaining : nil
        if hud.countdown != counting { hud.countdown = counting }
        if remaining <= 0 {
            onLog("voice: reached \(Int(limitSeconds)) s limit, auto-finishing")
            finish()
        }
    }

    // MARK: Finish

    /// Ends recording and submits audio for recognition (on key release, toggle press, checkmark click, or time limit). No-op if not recording.
    func finish() {
        guard phase == .recording else { return }
        cancelTick?()
        cancelTick = nil
        stopCapture()
        if let tail = pipeline.flush() { accept(tail) }
        let stats = pipeline.captured   // Pre-gain, ungated full-recording stats
        lastStats = stats
        lastSpeechConfirmed = pipeline.speechConfirmed
        let seconds = stats.seconds
        onLog(String(format: "voice: recording finished %.2f s, rms %.4f, peak %d, speech confirmed %@ (%d/%d voiced frames), final gain %.1fx",
                     seconds, stats.rms, stats.peak, pipeline.speechConfirmed ? "yes" : "no", pipeline.guardian.voicedFrames, pipeline.guardian.frames, pipeline.gain))
        save()
        onEnded()
        if stats.peak == 0, seconds >= 0.5 {
            recognizer.cancel()
            show(notice: .noSignal(device: microphoneName()), outcome: "no_signal")
            return
        }
        if stats.tooShort {
            recognizer.cancel()
            show(notice: .tooShort, outcome: "too_short")
            return
        }
        // If speech was never confirmed or the recording is nearly silent, skip recognition (zero bytes uploaded to the cloud).
        if !pipeline.speechConfirmed || stats.silent {
            recognizer.cancel()
            show(notice: .noSpeech, outcome: stats.silent ? "silent" : "no_speech")
            return
        }
        phase = .processing
        hud.phase = .processing
        hud.silent = false
        hud.countdown = nil
        let gen = generation
        recognizer.finish { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen, self.phase == .processing else { return }
                    self.deliver(result, seconds: seconds)
                }
            }
        }
    }

    /// Delivers the recognizer result (also used by `voice_inject`).
    func deliver(_ result: Result<String, VoiceRecognizeError>, seconds: Double) {
        switch result {
        case .success(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { show(notice: .emptyResult, outcome: "empty"); return }
            lastOutcome = "text"
            onLog("voice: recognized \(trimmed.count) chars")
            endTurn(outcome: "text", text: trimmed)
            onText(trimmed)
            endRound(delivered: true)
            leave()
        case .failure(let error):
            show(notice: VoiceSession.notice(for: error, seconds: seconds), outcome: "recognizer_\(error)")
        }
    }

    static func notice(for error: VoiceRecognizeError, seconds: Double) -> VoiceNotice {
        switch error {
        case .notConfigured: return .notConfigured(seconds: seconds)
        case .needsSetup(let reason): return .needsSetup(reason)
        case .unavailable(let reason): return .unavailable(reason)
        case .failed(let reason): return .failed(reason)
        }
    }

    // MARK: Cancel and failure

    /// Discards the active round (Esc, close button, or app exit) from any phase; discards any in-flight recognition result.
    func cancel() {
        guard phase != .idle else { return }
        endTurn(outcome: "cancelled")
        endRound(delivered: false)
        let wasRecording = phase == .recording
        cancelTick?()
        cancelTick = nil
        stopCapture()
        recognizer.cancel()
        generation += 1
        lastOutcome = "cancelled"
        if wasRecording { onEnded() }
        hideNow()
    }

    /// Aborts the round on capture failure (device unplugged, permission revoked, etc.) and shows a notice.
    func fail(_ notice: VoiceNotice, outcome: String = "capture_failed") {
        let wasRecording = phase == .recording
        cancelTick?()
        cancelTick = nil
        stopCapture()
        recognizer.cancel()
        generation += 1
        if wasRecording { onEnded() }
        show(notice: notice, outcome: outcome)
    }

    // MARK: Notice card and dismissal

    /// Displays a notice card that auto-dismisses; holdable notices stay longer and pause while hovered.
    func show(notice: VoiceNotice, outcome: String) {
        endTurn(outcome: outcome)
        endRound(delivered: false)
        cancelHide?()
        cancelHide = nil
        lastOutcome = outcome
        phase = .notice
        hud.leaving = false
        hud.notice = notice
        hud.noticeDismissing = false
        hud.phase = .notice
        hud.presentation += 1
        noticeSeconds = notice.holdable ? VoiceSession.blockedNoticeSeconds : VoiceSession.noticeSeconds
        scheduleNoticeEnd(after: noticeSeconds)
    }

    /// Holds the notice for `seconds`, fades out over 0.3 s, then hides the HUD.
    private func scheduleNoticeEnd(after seconds: Double) {
        cancelHide?()
        cancelHide = clock.after(seconds) { [weak self] in
            guard let self, self.phase == .notice else { return }
            self.hud.noticeDismissing = true
            self.cancelHide = self.clock.after(VoiceSession.noticeFadeSeconds) { [weak self] in self?.hideNow() }
        }
    }

    /// Pauses dismissal while the pointer hovers over a holdable notice; resumes with 1.2 s remaining on exit.
    func holdNotice() {
        guard phase == .notice, hud.notice?.holdable == true, !hud.noticeDismissing else { return }
        cancelHide?()
        cancelHide = nil
    }

    func releaseNotice() {
        guard phase == .notice, hud.notice?.holdable == true, !hud.noticeDismissing else { return }
        scheduleNoticeEnd(after: VoiceSession.noticeHoverSeconds)
    }

    func dismissNotice() {
        guard phase == .notice else { return }
        hideNow()
    }

    /// After delivering text, collapses the pill toward the mic before hiding.
    private func leave() {
        cancelHide?()
        // Session is already idle while the exit animation plays, so pressing the hotkey again immediately starts a new round (begin cancels this timer).
        phase = .idle
        hud.leaving = true
        cancelHide = clock.after(VoiceSession.leaveSeconds) { [weak self] in self?.hideNow() }
    }

    private func hideNow() {
        cancelHide?()
        cancelHide = nil
        phase = .idle
        hud.phase = .hidden
        hud.leaving = false
        hud.notice = nil
        hud.noticeDismissing = false
        hud.caption = ""
        hud.countdown = nil
    }

    // MARK: Recording persistence

    private func save() {
        guard let url = wavURL, !samples.isEmpty else { return }
        let data = WAV.data(samples: samples)
        lastWav = url
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Keeps only the trailing `maxChars` characters of a caption, prefixed with an ellipsis when truncated.
    static func tail(_ text: String, _ maxChars: Int) -> String {
        let chars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let limit = max(1, maxChars)
        return chars.count <= limit ? String(chars) : "…" + String(chars.suffix(limit))
    }
}
