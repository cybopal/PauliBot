import CFVAD
import Foundation

// Local audio preprocessing pipeline for voice input (produces 16 kHz mono 20 ms frames for speech recognition):
//   Mic (any sample rate/channels) -> 16 kHz mono s16 -> 20 ms frames -> DC high-pass -> VAD (pre-gain) -> AGC + limiter -> RMS level
// Pure functions and value types with no microphone or UI dependencies; tested directly in `selfcheck`.

/// Single 20 ms audio frame for speech recognition: 16 kHz mono s16 (320 samples; trailing frame may be shorter).
struct AudioFrame {
    static let sampleRate = 16_000
    static let samplesPerFrame = 320
    var seq: Int
    /// Milliseconds elapsed since recording started.
    var tsMillis: Int
    var samples: [Int16]
    /// Post-gain RMS amplitude in 0...1 (1 = full scale).
    var level: Float
    /// Latched flag indicating whether human speech has been confirmed in this recording (stays true once set).
    /// Cloud recognition uses this to avoid connecting or uploading audio until speech is detected.
    var speechConfirmed = false
    /// Whether the silence gate is open (opens at post-gain level >= 0.001 with a 12-frame hangover).
    /// Closed frames are excluded from recognition upload and meter animation.
    var gateOpen = true
    /// Pre-gain local samples (before AGC and silence gate), kept solely for local diagnostics and preprocessing and never uploaded as context.
    var raw: [Int16] = []
}

/// Voice enhancement preset (AGC + limiter). Defaults to standard.
enum VoiceEnhancement: String, CaseIterable {
    case off, standard, strong

    var title: String {
        switch self {
        case .off: return L("voice.enhancement.off")
        case .standard: return L("voice.enhancement.standard")
        case .strong: return L("voice.enhancement.strong")
        }
    }
}

/// Automatic gain control + peak limiter.
struct AgcLimiter {
    struct Config {
        var targetRMS: Float, noiseFloor: Float, minGain: Float, maxGain: Float, attack: Float, release: Float, peakLimit: Float
    }

    static func config(_ level: VoiceEnhancement) -> Config? {
        switch level {
        case .off: return nil
        case .standard: return Config(targetRMS: 0.07, noiseFloor: 0.0008, minGain: 1, maxGain: 6, attack: 0.45, release: 0.08, peakLimit: 0.92)
        case .strong: return Config(targetRMS: 0.10, noiseFloor: 0.0008, minGain: 1, maxGain: 10, attack: 0.55, release: 0.10, peakLimit: 0.95)
        }
    }

    private(set) var gain: Float = 1

    mutating func reset() { gain = 1 }

    /// Processes a frame in place; skips boosting frames below the noise floor to avoid amplifying background hiss.
    mutating func process(_ samples: inout [Int16], config: Config) {
        guard !samples.isEmpty else { return }
        let r = VoiceLevel.rms(samples)
        let desired: Float = r < config.noiseFloor ? 1 : min(max(config.targetRMS / r, config.minGain), config.maxGain)
        let k = desired > gain ? config.attack : config.release
        gain += (desired - gain) * min(max(k, 0), 1)
        let limit = max(config.peakLimit * Float(Int16.max), 1)
        for i in samples.indices {
            samples[i] = Int16(min(max(Float(samples[i]) * gain, -limit), limit))
        }
    }
}

/// Audio level math: RMS, dBFS, and logarithmic display curve for the voice HUD meter.
enum VoiceLevel {
    static func rms(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples {
            let v = Float(s) / Float(Int16.max)
            sum += v * v
        }
        return min(max((sum / Float(samples.count)).squareRoot(), 0), 1)
    }

    static func dBFS(_ rms: Float) -> Float { 20 * log10(max(rms, 1e-7)) }

    static func clamp(_ level: Float?) -> Float {
        guard let level, level.isFinite else { return 0 }
        return min(max(level, 0), 1)
    }

    // Keep quiet speech visible without pegging normal speech: floor <= 0.015 to silence, then apply a gentle log lift
    static let displayGain: Float = 7
    static let displayCurve: Float = 1.2
    static let displayNoiseFloor: Float = 0.015

    static func display(_ level: Float?) -> Float {
        let c = clamp(level)
        if c <= displayNoiseFloor { return 0 }
        let gated = (c - displayNoiseFloor) / (1 - displayNoiseFloor)
        let lifted = log1p(gated * displayGain) / log1p(displayGain)
        return min(1, pow(lifted, displayCurve))
    }
}

/// Rolling bar history for the voice meter: samples one smoothed level every 90 ms (keeps 64 bars, newest on the right).
/// Stores smoothed amplitude (fast attack, slow release) and applies `VoiceLevel.display` when computing bar heights.
struct LevelTape {
    static let count = 64
    static let sampleInterval = 0.09
    static let attackSnap: Float = 0.8
    static let attackSpeed: Float = 0.72
    static let releaseSpeed: Float = 0.22

    private(set) var history = [Float](repeating: 0, count: LevelTape.count)
    private(set) var smoothed: Float = 0
    private var target: Float = 0

    mutating func reset() {
        history = [Float](repeating: 0, count: LevelTape.count)
        smoothed = 0
        target = 0
    }

    /// Feeds a new frame level, snapping upward immediately so speech onset feels responsive.
    mutating func push(level: Float) {
        target = VoiceLevel.clamp(level)
        if target > smoothed { smoothed += (target - smoothed) * LevelTape.attackSnap }
    }

    /// Called once per display tick (~50 Hz) to ease toward target (fast attack, slow release).
    mutating func step() {
        let diff = target - smoothed
        if abs(diff) < 0.0005 { smoothed = target; return }
        smoothed += diff * (diff > 0 ? LevelTape.attackSpeed : LevelTape.releaseSpeed)
    }

    /// Called every 90 ms to append the current smoothed level into history.
    mutating func sample(silent: Bool = false) {
        history.removeFirst()
        history.append(silent || target <= 0 ? 0 : smoothed)
    }

    /// Heights (in points) for the most recent `visible` bars: `3 + display(level) * 21`.
    func barHeights(visible: Int) -> [CGFloat] {
        history.suffix(max(1, min(visible, LevelTape.count))).map { CGFloat(3 + VoiceLevel.display($0) * 21) }
    }
}

/// Slices arbitrary sample chunks into fixed 20 ms frames, keeping any short remainder until `flush`.
struct FrameSlicer {
    private var pending: [Int16] = []

    mutating func reset() { pending.removeAll(keepingCapacity: true) }

    mutating func push(_ samples: [Int16]) -> [[Int16]] {
        pending.append(contentsOf: samples)
        var out: [[Int16]] = []
        var start = 0
        while pending.count - start >= AudioFrame.samplesPerFrame {
            out.append(Array(pending[start..<start + AudioFrame.samplesPerFrame]))
            start += AudioFrame.samplesPerFrame
        }
        if start > 0 { pending.removeFirst(start) }
        return out
    }

    /// Ends recording: returns any trailing partial (<20 ms) frame unpadded, or nil if none remains.
    mutating func flush() -> [Int16]? {
        defer { pending.removeAll() }
        return pending.isEmpty ? nil : pending
    }
}

/// Frame-level voice activity detector interface: uses WebRTC VAD at runtime and deterministic test doubles in selfcheck.
protocol FrameVoiceDetector: AnyObject {
    /// Returns whether a 16 kHz mono 320-sample frame contains speech, or nil on detector failure.
    func isVoice(_ samples: [Int16]) -> Bool?
}

/// WebRTC voice activity detector backed by libfvad (`Sources/CFVAD`).
/// Configured at 16 kHz in Aggressive mode (2) to balance stationary-noise suppression with short-utterance recall.
final class WebRtcFrameDetector: FrameVoiceDetector, @unchecked Sendable {
    private let instance: OpaquePointer

    init() {
        guard let created = fvad_new() else { fatalError("fvad_new() returned nil (allocation failed)") }
        instance = created
        fvad_set_mode(instance, 2)
        fvad_set_sample_rate(instance, 16_000)
    }

    deinit { fvad_free(instance) }

    func isVoice(_ samples: [Int16]) -> Bool? {
        let result = samples.withUnsafeBufferPointer { fvad_process(instance, $0.baseAddress, $0.count) }
        return result < 0 ? nil : result == 1
    }
}

/// Utterance-level speech gate: checks each 20 ms frame and latches once at least 6 of the most recent 10 frames are voiced.
/// Callers still forward every frame without trimming so initial syllables prior to confirmation reach recognition intact.
/// Operates on pre-gain audio.
struct NoSpeechGuard {
    static let sampleRate = 16_000
    static let frameSamples = sampleRate / 50
    // Requiring a majority over a sliding window filters brief detector false positives at noise onset
    // while tolerating a few soft or unvoiced frames mid-utterance.
    static let decisionWindow = 10
    static let framesToCommit = 6

    private let detector: FrameVoiceDetector
    private var recent: [Bool] = []
    private(set) var confirmed = false
    private(set) var voicedFrames = 0
    private(set) var frames = 0

    init(detector: FrameVoiceDetector = WebRtcFrameDetector()) { self.detector = detector }

    /// Evaluates one frame and returns whether speech is confirmed. Partial (<20 ms) trailing frames are zero-padded in a local copy for detection only.
    @discardableResult
    mutating func observe(_ samples: [Int16]) -> Bool {
        if confirmed { return true }
        guard !samples.isEmpty, samples.count <= NoSpeechGuard.frameSamples else { return false }
        var padded = samples
        if padded.count < NoSpeechGuard.frameSamples { padded += [Int16](repeating: 0, count: NoSpeechGuard.frameSamples - padded.count) }
        let decision = detector.isVoice(padded) ?? false
        frames += 1
        if decision { voicedFrames += 1 }
        recent.append(decision)
        if recent.count > NoSpeechGuard.decisionWindow { recent.removeFirst() }
        confirmed = recent.filter { $0 }.count >= NoSpeechGuard.framesToCommit
        return confirmed
    }
}

/// Silence gate driven by post-gain RMS level: opens when loud enough and holds open for `hangoverFrames` afterward
/// so short pauses within speech are not clipped. Defaults: threshold 0.001, hangover 12 frames.
struct SilenceGate {
    var threshold: Float = 0.001
    var hangoverFrames = 12
    private var trailing = 0
    private(set) var isOpen = false

    mutating func allows(_ level: Float) -> Bool {
        if level >= threshold {
            trailing = hangoverFrames
            isOpen = true
            return true
        }
        if trailing > 0 {
            trailing -= 1
            isOpen = true
            return true
        }
        isOpen = false
        return false
    }
}

/// Whole-recording summary metrics used at stop time to detect too-short or silent takes (retains stats only, no audio).
struct RecordingStats {
    /// Recordings shorter than this threshold (seconds) are skipped without submitting for transcription.
    static let minSeconds = 0.3
    static let silenceRMS: Float = 1e-4

    private(set) var samples = 0
    private var squareSum: Double = 0
    private(set) var peak: Int16 = 0

    mutating func add(_ s: [Int16]) {
        samples += s.count
        for v in s {
            let f = Double(v) / 32768
            squareSum += f * f
            let a = v == Int16.min ? Int16.max : abs(v)
            if a > peak { peak = a }
        }
    }

    var seconds: Double { Double(samples) / Double(AudioFrame.sampleRate) }
    var rms: Float { samples == 0 ? 0 : Float((squareSum / Double(samples)).squareRoot()) }
    var tooShort: Bool { seconds < RecordingStats.minSeconds }
    var silent: Bool { rms < RecordingStats.silenceRMS }
}

/// Encodes and decodes 16 kHz mono s16 PCM as WAV (for debug captures, playback, and offline testing).
enum WAV {
    static func data(samples: [Int16], sampleRate: Int = AudioFrame.sampleRate) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        // Host targets (arm64 / x86_64) are little-endian, so sample bytes can be copied verbatim
        samples.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    /// Reads back a WAV created by `WAV.data` (44-byte header + s16 mono) for selfcheck; use AVAudioFile for arbitrary WAV files.
    static func samples(from data: Data) -> (samples: [Int16], sampleRate: Int)? {
        guard data.count >= 44, String(decoding: data[0..<4], as: UTF8.self) == "RIFF", String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        let rate = data.subdata(in: 24..<28).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        let body = data.subdata(in: 44..<data.count)
        let count = body.count / 2
        var out = [Int16](repeating: 0, count: count)
        body.withUnsafeBytes { raw in
            for i in 0..<count { out[i] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) }
        }
        return (out, rate)
    }
}

/// End-to-end local audio preprocessing pipeline (raw 16 kHz mono input -> 20 ms processed frames):
///   pre-gain frame -> speech detection (NoSpeechGuard) + whole-recording stats (`captured`, pre-gate);
///   same frame -> AGC + limiter -> RMS level -> silence gate;
/// Emits post-gain frames tagged with `gateOpen` and `speechConfirmed` so callers only stream and meter open frames.
struct VoicePipeline {
    private(set) var guardian: NoSpeechGuard
    private var slicer = FrameSlicer()
    private var agc = AgcLimiter()
    private var gate = SilenceGate()
    var enhancement: VoiceEnhancement
    /// Pre-gain, pre-gate recording stats used at stop time to detect too-short or near-silent takes.
    private(set) var captured = RecordingStats()
    /// Count of consecutive all-zero frames at recording start (stops incrementing once non-zero audio arrives; diagnoses dead inputs).
    private(set) var leadingZeroFrames = 0
    private var sawSignal = false
    private var seq = 0

    init(enhancement: VoiceEnhancement = .standard, detector: FrameVoiceDetector = WebRtcFrameDetector()) {
        self.enhancement = enhancement
        self.detector = detector
        guardian = NoSpeechGuard(detector: detector)
    }
    private let detector: FrameVoiceDetector

    /// Whether human speech has been confirmed so far in this recording.
    var speechConfirmed: Bool { guardian.confirmed }
    var gain: Float { agc.gain }
    /// Duration (ms) of leading all-zero audio if no non-zero sample has arrived yet, otherwise 0.
    var deadAirMillis: Int { sawSignal ? 0 : leadingZeroFrames * 20 }

    mutating func reset() {
        guardian = NoSpeechGuard(detector: WebRtcFrameDetector()); slicer.reset(); agc.reset(); gate = SilenceGate(); captured = RecordingStats()
        leadingZeroFrames = 0; sawSignal = false; seq = 0
    }

    mutating func push(_ samples: [Int16]) -> [AudioFrame] {
        var out: [AudioFrame] = []
        for raw in slicer.push(samples) { out.append(finish(raw)) }
        return out
    }

    /// Flushes any trailing partial (<20 ms) frame through the full pipeline when recording stops.
    mutating func flush() -> AudioFrame? {
        guard let tail = slicer.flush() else { return nil }
        return finish(tail)
    }

    private mutating func finish(_ raw: [Int16]) -> AudioFrame {
        guardian.observe(raw)
        captured.add(raw)
        if !sawSignal {
            if raw.contains(where: { $0 != 0 }) { sawSignal = true } else { leadingZeroFrames += 1 }
        }
        var s = raw
        if let c = AgcLimiter.config(enhancement) { agc.process(&s, config: c) }
        let level = VoiceLevel.rms(s)
        let open = gate.allows(level)
        defer { seq += 1 }
        return AudioFrame(seq: seq, tsMillis: seq * 20, samples: s, level: level, speechConfirmed: guardian.confirmed, gateOpen: open, raw: raw)
    }
}
