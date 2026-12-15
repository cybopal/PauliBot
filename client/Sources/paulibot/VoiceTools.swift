import AppKit
import AVFoundation
import SwiftUI

/// Developer CLI tools for voice input:
///   voice-analyze FILE [--out WAV] [--enhancement off|standard|strong]   Run preprocessing on an audio file, print stats, and optionally save processed WAV.
///   voice-record SECONDS OUT.wav [--device UID]                          Record from microphone (--device list prints devices), preprocess, and save raw + processed WAVs.
///   voice-render OUTDIR                                                  Render all voice HUD states to PNGs headlessly.
///   voice-asr FILE.wav                                                   Run preprocessing + cloud ASR on an audio file and print timing, partials, and final text.
/// Used to verify and tune capture, preprocessing, HUD rendering, and ASR streaming.
enum VoiceTools {
    static func run(_ command: String, _ args: [String]) {
        switch command {
        case "voice-analyze": analyze(args)
        case "voice-record": record(args)
        case "voice-render": MainActor.assumeIsolated { render(args) }
        case "voice-asr": asr(args)
        default: break
        }
    }

    private static func dB(_ rms: Float) -> String { String(format: "%.1f dBFS", VoiceLevel.dBFS(rms)) }
    private static func dBLevel(_ samples: [Int16]) -> String { String(format: "%.0f", VoiceLevel.dBFS(VoiceLevel.rms(samples))) }

    // MARK: voice-analyze

    private static func analyze(_ args: [String]) {
        if args.first == "--batch", args.count >= 2 { return batch(args[1]) }
        guard let path = args.first else { print("Usage: voice-analyze FILE [--out WAV] [--enhancement off|standard|strong]   or   voice-analyze --batch DIR"); exit(2) }
        let level = args.firstIndex(of: "--enhancement").flatMap { $0 + 1 < args.count ? VoiceEnhancement(rawValue: args[$0 + 1]) : nil } ?? .standard
        let out = args.firstIndex(of: "--out").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let samples: [Int16]
        do { samples = try VoiceAudioFile.load(URL(fileURLWithPath: path)) } catch { print("Failed to read audio: \(error)"); exit(1) }
        report(samples, enhancement: level, out: out, label: path)
    }

    /// Runs speech detection on every .wav in a directory, one line per file (filename -> confirmed status & timestamp).
    /// Files prefixed POS_ are expected to confirm speech; NEG_ files should not.
    private static func batch(_ dir: String) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
        var falseNegatives = 0, falsePositives = 0, positives = 0, negatives = 0
        for name in names {
            guard let samples = try? VoiceAudioFile.load(URL(fileURLWithPath: dir + "/" + name)) else { print("\(name)\tunreadable"); continue }
            var pipeline = VoicePipeline(enhancement: .off)
            _ = pipeline.push(samples)
            _ = pipeline.flush()
            var at: Int?
            var replay = VoicePipeline(enhancement: .off)
            for start in stride(from: 0, to: samples.count - AudioFrame.samplesPerFrame + 1, by: AudioFrame.samplesPerFrame) {
                _ = replay.push(Array(samples[start..<start + AudioFrame.samplesPerFrame]))
                if replay.speechConfirmed, at == nil { at = replay.guardian.frames * 20 }
            }
            let confirmed = pipeline.speechConfirmed
            let expected: Bool? = name.hasPrefix("POS_") ? true : (name.hasPrefix("NEG_") ? false : nil)
            var mark = " "
            if let expected {
                if expected { positives += 1 } else { negatives += 1 }
                if expected != confirmed { mark = "✗"; if expected { falseNegatives += 1 } else { falsePositives += 1 } }
            }
            print("\(mark) \(name.padding(toLength: 46, withPad: " ", startingAt: 0)) \(confirmed ? "confirmed @\(at ?? 0) ms" : "not confirmed")\tvoiced \(pipeline.guardian.voicedFrames)/\(pipeline.guardian.frames) frames")
        }
        print("Summary: \(positives) positive (\(falseNegatives) missed); \(negatives) negative (\(falsePositives) false positive)")
    }

    /// Runs preprocessing and prints summary stats, speech confirmation timing, per-second levels, and a 100 ms VAD timeline (# = strongly voiced).
    private static func report(_ samples: [Int16], enhancement: VoiceEnhancement, out: String?, label: String, extra: [String] = []) {
        var raw = RecordingStats()
        raw.add(samples)
        var pipeline = VoicePipeline(enhancement: enhancement)
        var frames: [AudioFrame] = pipeline.push(samples)
        // Use a separate detector instance for the raw per-frame timeline (WebRTC VAD is stateful) while recording guard confirmation time.
        let timelineDetector = WebRtcFrameDetector()
        var replayGuard = NoSpeechGuard()
        var voicedPerBucket: [Int] = []
        var confirmedAtMs: Int?
        for (index, start) in stride(from: 0, to: samples.count - AudioFrame.samplesPerFrame + 1, by: AudioFrame.samplesPerFrame).enumerated() {
            let frame = Array(samples[start..<start + AudioFrame.samplesPerFrame])
            while voicedPerBucket.count <= index / 5 { voicedPerBucket.append(0) }
            if timelineDetector.isVoice(frame) == true { voicedPerBucket[index / 5] += 1 }
            if replayGuard.observe(frame), confirmedAtMs == nil { confirmedAtMs = (index + 1) * 20 }
        }
        if let tail = pipeline.flush() { frames.append(tail) }
        var processed = RecordingStats()
        processed.add(frames.flatMap(\.samples))
        print("File: \(label)")
        print(String(format: "Duration: %.2f s (%d samples, 16 kHz mono)", raw.seconds, samples.count))
        print("Raw: rms \(dB(raw.rms)), peak \(raw.peak) (\(String(format: "%.1f", 20 * log10(max(Float(raw.peak), 1) / 32768))) dBFS)")
        print("Processed (enhancement \(enhancement.rawValue)): rms \(dB(processed.rms)), peak \(processed.peak), final gain \(String(format: "%.2f", pipeline.gain))x")
        print("Speech detection (WebRTC VAD): \(pipeline.speechConfirmed ? "speech confirmed at \(confirmedAtMs ?? 0) ms" : "no speech confirmed"), voiced \(pipeline.guardian.voicedFrames)/\(pipeline.guardian.frames) frames")
        print("Verdict: \(raw.peak == 0 ? "all-zero samples, no input signal" : (raw.tooShort ? "too short (< 0.3 s), skipped" : (!pipeline.speechConfirmed ? "no speech confirmed, skipped" : (raw.silent ? "nearly silent, skipped" : "ready for recognition"))))")
        print("Silence gate: \(frames.filter(\.gateOpen).count)/\(frames.count) frames open (threshold 0.001, holdover 12 frames; closed frames not uploaded)")
        for line in extra { print(line) }
        let head = stride(from: 0, to: min(samples.count - 640, 640 * 15), by: 640).map { dBLevel(Array(samples[$0..<$0 + 640])) }
        print("Opening levels every 40 ms (raw, dBFS): " + head.joined(separator: " "))
        print("Speech timeline per 100 ms (. none  : 1-2 frames  # 3+ frames):")
        let timeline = voicedPerBucket.map { $0 == 0 ? "." : ($0 < 3 ? ":" : "#") }
        for row in stride(from: 0, to: timeline.count, by: 50) {
            print(String(format: "%5.1fs ", Double(row) / 10) + timeline[row..<min(row + 50, timeline.count)].joined())
        }
        print("Per-second levels (raw -> processed, dBFS):")
        let perSecond = AudioFrame.sampleRate
        let flat = frames.flatMap(\.samples)
        for second in 0..<Int((Double(samples.count) / Double(perSecond)).rounded(.up)) {
            let a = Array(samples[min(second * perSecond, samples.count)..<min((second + 1) * perSecond, samples.count)])
            let b = Array(flat[min(second * perSecond, flat.count)..<min((second + 1) * perSecond, flat.count)])
            print("\(second)s  \(dB(VoiceLevel.rms(a))) -> \(dB(VoiceLevel.rms(b)))")
        }
        if let out {
            try? WAV.data(samples: flat).write(to: URL(fileURLWithPath: out))
            print("Saved processed audio: \(out)")
        }
    }

    // MARK: voice-record

    private static func record(_ args: [String]) {
        guard args.count >= 2, let seconds = Double(args[0]), seconds > 0 else { print("Usage: voice-record SECONDS OUT.wav [--device UID] (--device list shows devices)"); exit(2) }
        let outPath = args[1]
        let deviceUID = args.firstIndex(of: "--device").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? ""
        if deviceUID == "list" {
            for d in MicrophoneDevices.all() { print("\(d.uid)\t\(d.name)") }
            return
        }
        var status = MicrophonePermission.status
        if status == .notDetermined {
            print("First microphone use: please approve the system permission dialog...")
            var answered: MicrophonePermission.Status?
            MainActor.assumeIsolated { MicrophonePermission.request(timeout: 60) { answered = $0 } }
            let deadline = Date().addingTimeInterval(65)
            while answered == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            status = answered ?? .denied
        }
        guard status == .granted else {
            print("Microphone permission not granted: \(status). Enable it for your host app (Terminal or IDE) in System Settings > Privacy & Security > Microphone and retry.")
            exit(1)
        }
        let source = MicrophoneSource(deviceUID: deviceUID)
        let lock = NSLock()
        var all: [Int16] = []
        var failure: String?
        var firstChunkAt: Date?
        let requestedAt = Date()
        do {
            try source.start(onSamples: { chunk in
                lock.lock()
                if firstChunkAt == nil { firstChunkAt = Date() }
                all.append(contentsOf: chunk)
                lock.unlock()
            }, onFailure: { lock.lock(); failure = $0; lock.unlock() })
        } catch { print("Failed to open microphone: \(error)"); exit(1) }
        let startedAfter = Date().timeIntervalSince(requestedAt)
        print("Recording from \(source.deviceName) for \(seconds) s...")
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        source.stop()
        lock.lock()
        let samples = all
        let problem = failure
        lock.unlock()
        if let problem { print("Capture error: \(problem)") }
        guard !samples.isEmpty else { print("No audio recorded"); exit(1) }
        let base = outPath.hasSuffix(".wav") ? String(outPath.dropLast(4)) : outPath
        try? WAV.data(samples: samples).write(to: URL(fileURLWithPath: base + "-raw.wav"))
        print("Saved raw recording: \(base)-raw.wav")
        lock.lock()
        let firstAfter = firstChunkAt.map { $0.timeIntervalSince(requestedAt) }
        lock.unlock()
        var extra = [String(format: "Startup: start() returned in %.0f ms, ", startedAfter * 1000) + (firstAfter.map { String(format: "first chunk arrived after %.0f ms", $0 * 1000) } ?? "no audio chunks received")]
        if let problem { extra.append("Capture error: \(problem)") }
        report(samples, enhancement: .standard, out: outPath, label: "Microphone \(source.deviceName)", extra: extra)
    }

    // MARK: voice-asr

    /// `paulibot voice-asr FILE.wav [--partials] [--realtime] [--no-gate] [--levels] [--home DIR] [--url ws://host:port/v1/asr --token-file FILE]`
    /// Feeds an audio file through the same preprocessing and cloud recognizer as the panel, printing per-step timings, partials, and final text for latency profiling and diagnostics.
    /// Defaults to the configured server and signed-in account token. Pass `--url` and `--token-file` to target a custom endpoint with a JWT file (used by tests; token stays off the command line).
    private static func asr(_ args: [String]) {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let environment = ProcessInfo.processInfo.environment
        let home = BuildMode.current.resolveAgentHome(
            userHome: FileManager.default.homeDirectoryForCurrentUser.path,
            env: environment,
            cliHome: value("--home")
        )
        let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: home + "/gui.json"))) as? [String: Any])?["voice"] as? [String: Any]
        let settings = VoiceSettings(json: saved)
        let partials = args.contains("--partials") || (!args.contains("--no-partials") && settings.livePartials)
        let log: (String) -> Void = { print("  · \($0)") }
        let access: Result<AsrAccess, VoiceRecognizeError>
        let tokens = AsrTokens()
        if let text = value("--url"), let url = URL(string: text), let file = value("--token-file") {
            access = .success(AsrAccess(url: url, token: { _, done in
                let token = (try? String(contentsOfFile: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                done(token.isEmpty ? .failure(.needsSetup("token file is empty")) : .success(token))
            }))
        } else if let config = ServerConfig.load(agentHome: home, env: environment), config.auth == .account, let url = URL(string: config.asrURL) {
            guard SavedAccount.load(agentHome: home, origin: config.origin) != nil else { print("Not signed in: sign in under Settings > Account first"); exit(1) }
            access = .success(AsrAccess(url: url, token: { fresh, done in
                DispatchQueue.main.async { tokens.get(home: home, origin: config.origin, fresh: fresh, done) }
            }))
        } else {
            print("No server configured: sign in under Settings > Account, or pass --url and --token-file")
            exit(2)
        }
        if case .success(let a) = access { print("URL: \(a.url.absoluteString); partials: \(partials ? "on" : "off")") }
        guard let path = args.first(where: { !$0.hasPrefix("--") && ($0.hasSuffix(".wav") || FileManager.default.fileExists(atPath: $0)) }) else {
            print("Usage: voice-asr FILE.wav [--partials] [--realtime] [--no-gate] [--levels] [--home DIR] [--url ws://host:port/v1/asr --token-file FILE]")
            exit(2)
        }
        let samples: [Int16]
        do { samples = try VoiceAudioFile.load(URL(fileURLWithPath: path)) } catch { print("Failed to read audio: \(error)"); exit(1) }
        var pipeline = VoicePipeline()
        var frames = pipeline.push(samples)
        if let tail = pipeline.flush() { frames.append(tail) }
        let confirmedAt = frames.firstIndex { $0.speechConfirmed }.map { $0 * 20 }
        print(String(format: "Audio: %.2f s, %d frames; preprocessing %@", Double(samples.count) / 16_000, frames.count, confirmedAt.map { "confirmed speech at \($0) ms" } ?? "did not confirm speech"))
        if confirmedAt == nil { print("(The panel would skip recognition for this round; sending anyway to inspect the server response.)") }
        let recognizer = CloudRecognizer(partials: partials, access: { access })
        recognizer.log = log
        let start = Date()
        func stamp() -> String { String(format: "%6.0f ms", Date().timeIntervalSince(start) * 1000) }
        recognizer.onPartial = { print("\(stamp())  partial: \($0)") }
        recognizer.onFatal = { print("\(stamp())  recognizer fatal (while recording): \(AsrText.text(of: $0))") }
        do { try recognizer.begin(VoiceStreamInfo(sessionId: "cli")) } catch { print("Failed before start: \(AsrText.text(of: error as? VoiceRecognizeError ?? .failed("\(error)")))"); exit(1) }
        var outcome: Result<String, VoiceRecognizeError>?
        // Match panel behavior: only send frames where the silence gate is open (threshold 0.001, holdover 12 frames).
        let admitted = args.contains("--no-gate") ? frames : frames.filter(\.gateOpen)
        print("Silence gate admitted \(admitted.count)/\(frames.count) frames (\(String(format: "%.2f", Double(admitted.count) * 0.02)) s to upload)\(args.contains("--no-gate") ? " [--no-gate: uploading all frames]" : "")")
        if args.contains("--levels") {
            // Per-second pre-gain and post-gain RMS (dBFS), plus open silence-gate frame count.
            for second in 0..<Int((Double(frames.count) / 50).rounded(.up)) {
                let chunk = Array(frames[min(second * 50, frames.count)..<min((second + 1) * 50, frames.count)])
                let raw = VoiceLevel.rms(Array(samples[min(second * 16_000, samples.count)..<min((second + 1) * 16_000, samples.count)]))
                let after = VoiceLevel.rms(chunk.flatMap(\.samples))
                print("  \(second)s: raw \(dB(raw)), post-gain \(dB(after)), gate open \(chunk.filter(\.gateOpen).count)/\(chunk.count)")
            }
        }
        for frame in admitted {
            recognizer.feed(frame)
            if args.contains("--realtime") { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        let fed = Date()
        recognizer.finish { r in DispatchQueue.main.async { outcome = r } }
        let deadline = Date().addingTimeInterval(60)
        while outcome == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        switch outcome {
        case .success(let text)?:
            print(String(format: "%@  final (%.0f ms after finish): %@", stamp(), Date().timeIntervalSince(fed) * 1000, text.isEmpty ? "(empty: server recognized no text)" : text))
            exit(0)
        case .failure(let error)?:
            print("\(stamp())  failed: \(AsrText.text(of: error))")
            exit(1)
        case nil:
            print("Timed out after 60 s waiting for result")
            exit(1)
        }
    }

    // MARK: voice-render

    @MainActor
    private static func render(_ args: [String]) {
        guard let dir = args.first else { print("Usage: voice-render OUTDIR"); exit(2) }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func speaking() -> [CGFloat] {
            var tape = LevelTape()
            let levels: [Float] = [0.02, 0.05, 0.12, 0.2, 0.08, 0.03, 0.15, 0.3, 0.22, 0.1, 0.04, 0.0, 0.18, 0.26, 0.35, 0.2, 0.12]
            for i in 0..<64 {
                tape.push(level: levels[i % levels.count] * (0.6 + 0.4 * Float(abs(sin(Double(i) * 0.4)))))
                for _ in 0..<4 { tape.step() }
                tape.sample()
            }
            return tape.barHeights(visible: 47)
        }
        let states: [(String, (VoiceHudModel) -> Void)] = [
            ("1-recording-waiting", { m in m.phase = .recording; m.waiting = true }),
            ("2-recording-speaking", { m in m.phase = .recording; m.clock = "00:07"; m.bars = speaking(); m.waiting = false }),
            ("3-recording-caption", { m in m.phase = .recording; m.clock = "00:09"; m.bars = speaking(); m.caption = "Open Calculator and compute 468 times 29"; m.waiting = false }),
            ("4-recording-silent", { m in m.phase = .recording; m.clock = "00:03"; m.silent = true }),
            ("5-countdown", { m in m.phase = .recording; m.clock = "04:48"; m.bars = speaking(); m.countdown = 12; m.waiting = false; m.finishHint = "Press ⌥C again to finish" }),
            ("5b-hint", { m in m.phase = .recording; m.clock = "00:05"; m.bars = speaking(); m.waiting = false; m.finishHint = "Release ⌥C to finish" }),
            ("6-processing", { m in m.phase = .processing; m.clock = "00:07" }),
            ("7-notice-denied", { m in m.phase = .notice; m.notice = .microphoneDenied }),
            ("8-notice-nospeech", { m in m.phase = .notice; m.notice = .noSpeech }),
            ("9-notice-unconfigured", { m in m.phase = .notice; m.notice = .notConfigured(seconds: 3.2) }),
        ]
        for (name, setup) in states {
            let model = VoiceHudModel()
            model.bars = [CGFloat](repeating: 3, count: 47)
            setup(model)
            for (background, color) in [("light", Color(white: 0.93)), ("dark", Color(white: 0.16))] {
                for hint in (name == "5-countdown" ? [false, true] : (name == "5b-hint" ? [true] : [false])) {
                    let view = ZStack {
                        color
                        VoiceHudView(model: model, contentWidth: 435, isStatic: true, showHint: hint)
                    }.frame(width: 523, height: 211)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 2
                    if let image = renderer.nsImage, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        let file = "\(dir)/\(name)\(hint ? "-hint" : "")-\(background).png"
                        try? png.write(to: URL(fileURLWithPath: file))
                        print(file)
                    }
                }
            }
        }
    }
}
