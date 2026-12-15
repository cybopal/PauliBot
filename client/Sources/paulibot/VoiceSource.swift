import AVFoundation
import AppKit
import CoreMedia
import os

// Audio sources for voice input: either a live microphone or a WAV file (used by automated tests without mic hardware).
// Microphone capture uses AVCaptureSession + AVCaptureAudioDataOutput, converting each sample buffer to 16 kHz mono s16;
// stopping removes the delegate and drains the output queue so trailing audio is not lost.

/// Microphone permission utilities.
enum MicrophonePermission {
    enum Status: Equatable { case granted, denied, restricted, notDetermined }

    static var status: Status {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    /// Shows the system microphone prompt with a timeout fallback: macOS occasionally suppresses the prompt (background launch, overlapping prompt, or stale signature),
    /// so fall back to the current status after `timeout` seconds rather than hanging indefinitely. Runs completion on the main thread.
    static func request(timeout: TimeInterval = 60, _ done: @escaping @MainActor (Status) -> Void) {
        var finished = false
        let finish: @Sendable (Status) -> Void = { status in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                MainActor.assumeIsolated { done(status) }
            }
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in finish(granted ? .granted : .denied) }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(status) }
    }

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!

    @MainActor static func openSettings() { NSWorkspace.shared.open(settingsURL) }

    /// Display name of the current system default input device (for Settings), or nil if no microphone exists.
    static var defaultDeviceName: String? { AVCaptureDevice.default(for: .audio)?.localizedName }
}

/// Selectable audio input devices. Empty UID follows the system default; an explicit UID fails if missing rather than silently falling back
/// (falling back to a Bluetooth headset mic would switch it into call profile).
enum MicrophoneDevices {
    struct Device: Equatable, Hashable { var uid: String; var name: String }

    static func all() -> [Device] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map { Device(uid: $0.uniqueID, name: $0.localizedName) }
    }

    static func resolve(_ uid: String) -> AVCaptureDevice? {
        guard !uid.isEmpty else { return AVCaptureDevice.default(for: .audio) }
        guard let device = AVCaptureDevice(uniqueID: uid), device.hasMediaType(.audio) else { return nil }
        return device
    }
}

/// Produces 16 kHz mono s16 PCM samples. Callbacks may fire on any thread.
protocol VoiceAudioSource: AnyObject, Sendable {
    /// Starts streaming samples. Throws a user-facing error on failure. May block while opening hardware; call off the main thread.
    func start(onSamples: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws
    /// Stops capture; no callbacks fire after return. Safe to call repeatedly.
    func stop()
    /// Microphone category: builtin, bluetooth, usb, or other; nil if unknown (not yet started or stub source).
    var deviceType: String? { get }
}

extension VoiceAudioSource {
    var deviceType: String? { nil }
}

struct VoiceSourceError: Error, CustomStringConvertible {
    var description: String
    /// Dedicated notice titles recognized by VoiceController.
    static var noMicrophone: String { L("voice.notice.no_mic.title") }
    static var microphoneGone: String { L("voice.notice.selected_mic_missing.title") }
}

/// Live microphone capture using the system default or selected input device. Opening a Bluetooth headset mic switches it to HFP/call mode per macOS behavior.
final class MicrophoneSource: NSObject, VoiceAudioSource, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.cybopal.paulibot.voice.mic")
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var onSamples: (([Int16]) -> Void)?
    private var onFailure: ((String) -> Void)?
    private var active = false
    private var observers: [NSObjectProtocol] = []
    private(set) var deviceName = ""
    /// Microphone category populated once start() succeeds. Only the category is reported, never the device name (which may contain personal names).
    /// Lock-protected because start() writes on the audio control queue while the main thread may read concurrently on early cancel.
    private let type = OSAllocatedUnfairLock<String?>(initialState: nil)
    var deviceType: String? { type.withLock { $0 } }

    /// Maps CoreAudio transport FourCC codes to device categories.
    static func deviceType(transport: Int32) -> String {
        switch UInt32(bitPattern: transport) {
        case 0x626C_746E: return "builtin"                  // 'bltn'
        case 0x626C_7565, 0x626C_6561: return "bluetooth"   // 'blue', 'blea'
        case 0x7573_6220: return "usb"                      // 'usb '
        default: return "other"
        }
    }
    /// Empty uses the system default input device.
    let deviceUID: String

    init(deviceUID: String = "") {
        self.deviceUID = deviceUID
        super.init()
    }

    func start(onSamples: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws {
        stop()
        guard let device = MicrophoneDevices.resolve(deviceUID) else {
            throw VoiceSourceError(description: deviceUID.isEmpty ? VoiceSourceError.noMicrophone : VoiceSourceError.microphoneGone)
        }
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: device) } catch { throw VoiceSourceError(description: L("voice.source.error.cannot_open_prefix") + error.localizedDescription) }
        let session = AVCaptureSession()
        guard session.canAddInput(input) else { throw VoiceSourceError(description: L("voice.source.error.cannot_add_input")) }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            output.setSampleBufferDelegate(nil, queue: nil)
            throw VoiceSourceError(description: L("voice.source.error.cannot_add_output"))
        }
        session.addOutput(output)
        self.onSamples = onSamples
        self.onFailure = onFailure
        self.session = session
        self.output = output
        deviceName = device.localizedName
        let kind = MicrophoneSource.deviceType(transport: device.transportType)
        type.withLock { $0 = kind }
        queue.sync { active = true }
        // Notify the session if the device disconnects or the capture session fails mid-recording.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? L("voice.source.error.session_error")
                self?.fail(L("voice.source.error.mic_error_prefix") + message)
            },
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
                self?.fail(L("voice.source.error.disconnected"))
            },
        ]
        session.startRunning()
        guard session.isRunning else {
            stop()
            throw VoiceSourceError(description: L("voice.source.error.did_not_start"))
        }
    }

    private func fail(_ message: String) {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.active = false
            self.onFailure?(message)
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let session else { return }
        queue.sync { active = false }
        session.stopRunning()
        output?.setSampleBufferDelegate(nil, queue: nil)
        queue.sync {}   // Wait for any already-queued output callbacks to finish
        self.session = nil
        output = nil
        converter = nil
        converterInput = nil
        onSamples = nil
        onFailure = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, let onSamples else { return }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let sourceFormat = AVAudioFormat(streamDescription: asbd) else { return }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        source.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames), into: source.mutableAudioBufferList) == noErr else {
            fail(L("voice.source.error.cannot_read"))
            return
        }
        if converter == nil || converterInput != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: target)
            converterInput = sourceFormat
        }
        guard let converter else { fail(L("voice.source.error.unsupported_format")); return }
        let samples = VoiceAudioFile.convert(source, with: converter, to: target)
        if !samples.isEmpty { onSamples(samples) }
    }
}

/// Reads audio files and converts them to 16 kHz mono s16 PCM for FileSource and offline analysis.
enum VoiceAudioFile {
    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to target: AVAudioFormat) -> [Int16] {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(max(1, (Double(buffer.frameLength) * ratio).rounded(.up) + 8))
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, out.frameLength > 0, let data = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }

    /// Drains any trailing samples held inside the resampler filter at end of stream.
    static func flush(_ converter: AVAudioConverter, to target: AVAudioFormat) -> [Int16] {
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else { return [] }
        var error: NSError?
        _ = converter.convert(to: out, error: &error) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        guard error == nil, out.frameLength > 0, let data = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }

    /// Loads an entire audio file as 16 kHz mono s16 PCM; throws on error.
    /// Feeds blocks incrementally like a live mic, since converting a whole file at once truncates buffered output.
    static func load(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let block: AVAudioFrameCount = 4096
        guard file.length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block) else {
            throw VoiceSourceError(description: "Audio file is empty: \(url.lastPathComponent)")
        }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw VoiceSourceError(description: "Unsupported audio format") }
        var out: [Int16] = []
        out.reserveCapacity(Int(Double(file.length) * 16_000 / format.sampleRate) + 64)
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: block)
            if buffer.frameLength == 0 { break }
            out.append(contentsOf: convert(buffer, with: converter, to: target))
        }
        out.append(contentsOf: flush(converter, to: target))
        return out
    }
}

/// Streams an audio file as if it were a microphone at real-time or accelerated speed. Used for automated tests and offline tuning without mic permission.
final class FileSource: VoiceAudioSource, @unchecked Sendable {
    private let url: URL
    private let speed: Double
    private let queue = DispatchQueue(label: "com.cybopal.paulibot.voice.file")
    private var timer: DispatchSourceTimer?
    private var generation = 0

    /// `speed` 1.0 is real-time; values > 1.0 run faster (for tests).
    init(url: URL, speed: Double = 1) {
        self.url = url
        self.speed = max(speed, 0.1)
    }

    func start(onSamples: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws {
        stop()
        let samples: [Int16]
        do { samples = try VoiceAudioFile.load(url) } catch { throw VoiceSourceError(description: "Could not read audio file: \(error)") }
        let chunk = AudioFrame.samplesPerFrame * 2   // 40 ms chunks, similar to real microphone cadence
        let interval = Double(chunk) / Double(AudioFrame.sampleRate) / speed
        queue.sync {
            generation += 1
            let mine = generation
            var position = 0
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: interval)
            t.setEventHandler { [weak self] in
                guard let self, self.generation == mine else { return }
                guard position < samples.count else { self.timer?.cancel(); self.timer = nil; return }   // Stay idle after EOF; caller decides when to finish
                let end = min(position + chunk, samples.count)
                onSamples(Array(samples[position..<end]))
                position = end
            }
            timer = t
            t.resume()
        }
    }

    func stop() {
        queue.sync {
            generation += 1
            timer?.cancel()
            timer = nil
        }
    }
}
