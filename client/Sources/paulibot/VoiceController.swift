import AppKit
import Combine
import Foundation

/// Voice input settings persisted under the `voice` key in gui.json. Changes save immediately and restore on next launch.
struct VoiceSettings: Equatable {
    var enabled = true
    /// Global shortcut; nil disables the hotkey so only the panel mic button is used.
    var shortcut: ShortcutSpec? = .fallback
    var mode: VoiceTriggerMode = .auto
    /// Always keeps the latest recording at voice/last.wav (overwritten each round), ignoring legacy disabled values.
    let keepRecording = true
    /// Always shows the caption card below the voice pill.
    let showCaption = true
    /// Always enables voice workflow: submit after speaking, steer while running, and answer prompts with verbal yes/no.
    let autoSubmit = true
    /// Input device UID; empty follows the system default.
    var deviceUID = ""
    /// Stream partial captions while speaking. When off, text arrives shortly after finishing so the server can run higher-accuracy recognition.
    var livePartials = false

    init() {}

    /// Falls back to defaults for any missing or invalid field so a single bad field never discards the whole block.
    init(json: [String: Any]?) {
        guard let json else { return }
        enabled = json["enabled"] as? Bool ?? enabled
        if let dict = json["shortcut"] as? [String: Any] {
            shortcut = ShortcutSpec(json: dict) ?? .fallback
        } else if json.keys.contains("shortcut") {
            shortcut = nil
        }
        mode = (json["mode"] as? String).flatMap(VoiceTriggerMode.init(rawValue:)) ?? mode
        deviceUID = json["deviceUID"] as? String ?? deviceUID
        livePartials = json["livePartials"] as? Bool ?? livePartials
    }

    var json: [String: Any] {
        ["enabled": enabled, "shortcut": shortcut?.json ?? NSNull(), "mode": mode.rawValue,
         "keepRecording": keepRecording, "showCaption": showCaption, "autoSubmit": autoSubmit, "deviceUID": deviceUID,
         "livePartials": livePartials]
    }
}

/// Connects global hotkeys, microphone capture, audio preprocessing, voice HUD, and speech recognition. The panel interacts only with this controller.
@MainActor
final class VoiceController: ObservableObject {
    @Published private(set) var settings: VoiceSettings
    /// Retains the error enum and translates on read so switching languages does not re-register the hotkey.
    @Published private var hotkeyError: HotKeyError?
    var hotkeyProblem: String? { hotkeyError?.message }
    @Published private(set) var permission: MicrophonePermission.Status
    @Published private(set) var recording = false
    @Published private(set) var busy = false

    let session: VoiceSession
    let hotkey: VoiceHotkey
    /// Voice HUD window; nil in headless test mode.
    private(set) var window: VoiceHudWindow?
    /// Destination path for saved recordings.
    let wavURL: URL
    /// Audio input source factory. Defaults to the configured microphone (or system default); tests substitute a file source.
    var sourceFactory: () -> VoiceAudioSource = { MicrophoneSource() }
    /// Microphone permission status provider; tests inject a stub.
    var permissionProvider: () -> MicrophonePermission.Status = { MicrophonePermission.status }
    /// Creates a recognizer before each round. Defaults to cloud ASR; tests substitute a scripted recognizer.
    var recognizerFactory: () -> SpeechRecognizer = { UnconfiguredRecognizer() }
    /// Config directory path.
    let home: String
    /// Supplies cloud ASR availability and endpoint from panel server/account state, or an error explaining why it is unavailable.
    var asrAccess: () -> Result<AsrAccess, VoiceRecognizeError> = { .failure(.notConfigured) }
    /// Called when the notice card's settings link is clicked (panel opens Settings and scrolls to Voice).
    var onOpenSettings: () -> Void = {}
    /// Delivers recognized text (wired to panel `handleVoiceText`: start task, steer, or insert into input).
    var onText: (String) -> Void = { _ in }
    /// Called when a voice round begins or ends (`delivered` = whether text was produced) so the panel can pause/resume active tasks.
    var onRoundBegan: () -> Void = {}
    var onRoundEnded: (_ delivered: Bool) -> Void = { _ in }
    /// Called with round metadata and recognized text (no raw audio; see VoiceContext.swift).
    var onTurn: (VoiceTurn) -> Void = { _ in }
    private let persist: (VoiceSettings) -> Void
    /// Injectable shortcut registrar so selfcheck does not claim system hotkeys.
    private let registerShortcut: (ShortcutSpec?) -> HotKeyError?
    private var source: VoiceAudioSource?
    private var sourceSerial = 0
    private let sourceQueue = DispatchQueue(label: "com.cybopal.paulibot.voice.control")
    private var cancellables = Set<AnyCancellable>()

    init(settings: VoiceSettings, wavURL: URL, home: String? = nil, clock: VoiceClock? = nil, headless: Bool = false,
         registerShortcut: ((ShortcutSpec?) -> HotKeyError?)? = nil, persist: @escaping (VoiceSettings) -> Void) {
        self.settings = settings
        self.wavURL = wavURL
        self.home = home ?? wavURL.deletingLastPathComponent().deletingLastPathComponent().path
        self.persist = persist
        permission = MicrophonePermission.status
        session = VoiceSession(clock: clock ?? SystemVoiceClock())
        let hotkey = VoiceHotkey(mode: settings.mode)
        self.hotkey = hotkey
        self.registerShortcut = registerShortcut ?? { hotkey.setShortcut($0) }
        session.onStarted = { [weak self] in self?.sessionStarted() }
        session.onEnded = { [weak self] in self?.hotkey.sessionEnded() }
        session.onStopCapture = { [weak self] in self?.stopSource() }
        session.deviceType = { [weak self] in self?.source?.deviceType }
        session.onText = { [weak self] text in self?.onText(text) }
        session.onRoundBegan = { [weak self] in self?.onRoundBegan() }
        session.onRoundEnded = { [weak self] delivered in self?.onRoundEnded(delivered) }
        session.onTurn = { [weak self] turn in self?.onTurn(turn) }
        session.onLog = { log($0) }
        session.microphoneName = { [weak self] in MicrophoneDevices.resolve(self?.settings.deviceUID ?? "")?.localizedName ?? "" }
        hotkey.onStart = { [weak self] in self?.start(viaHotkey: true) }
        hotkey.onFinish = { [weak self] in self?.finish() }
        hotkey.onCancel = { [weak self] in self?.cancel() }
        hotkey.onChange = { [weak self] in self?.refreshHint() }
        hotkey.escapeCancels = !headless
        if !headless {
            window = VoiceHudWindow(model: session.hud,
                                    finish: { [weak self] in self?.finish() },
                                    dismiss: { [weak self] in self?.cancel() },
                                    noticeHold: { [weak self] hovering in hovering ? self?.session.holdNotice() : self?.session.releaseNotice() },
                                    noticeAction: { [weak self] target in
                                        switch target {
                                        case .microphoneSettings: MicrophonePermission.openSettings()
                                        case .voiceSettings: self?.onOpenSettings()
                                        }
                                    })
        }
        session.hud.$phase.removeDuplicates().sink { [weak self] phase in
            MainActor.assumeIsolated {
                self?.recording = phase == .recording
                self?.busy = phase == .recording || phase == .processing
            }
        }.store(in: &cancellables)
        sourceFactory = { [weak self] in MicrophoneSource(deviceUID: self?.settings.deviceUID ?? "") }
        recognizerFactory = { [weak self] in self?.makeRecognizer() ?? UnconfiguredRecognizer() }
        apply(settings)
    }

    // MARK: Settings

    /// Updates a setting, applying and persisting it immediately.
    func update(_ change: (inout VoiceSettings) -> Void) {
        var s = settings
        change(&s)
        guard s != settings else { return }
        apply(s)
        persist(s)
    }

    private func apply(_ s: VoiceSettings) {
        settings = s
        session.hud.showCard = s.showCaption
        session.wavURL = s.keepRecording ? wavURL : nil
        hotkey.mode = s.mode
        hotkeyError = registerShortcut(s.enabled ? s.shortcut : nil)
        refreshHint()
    }

    func refreshPermission() {
        let next = permissionProvider()
        guard permission != next else { return }
        permission = next
        if next != .granted, session.isRecording { cancel() }
    }

    /// Settings "Grant" action: prompts when undetermined, otherwise opens System Settings.
    func requestPermission() {
        refreshPermission()
        switch permission {
        case .notDetermined:
            MicrophonePermission.request { [weak self] status in self?.permission = status }
        default:
            MicrophonePermission.openSettings()
        }
    }

    // MARK: Recognition backend

    func makeRecognizer() -> SpeechRecognizer {
        let recognizer = CloudRecognizer(partials: settings.livePartials, access: asrAccess)
        recognizer.log = { log($0) }
        return recognizer
    }

    /// Status line in Settings: nil when ASR is ready, or the reason it is unavailable.
    var asrProblem: String? {
        if case .failure(let error) = asrAccess() { return AsrText.text(of: error) }
        return nil
    }

    // MARK: Start, finish, cancel

    /// Panel mic button: start if idle, finish if recording, cancel if processing.
    func toggleFromButton() {
        if session.isRecording { finish() } else if session.phase == .processing { cancel() } else { start(viaHotkey: false) }
    }

    func start(viaHotkey: Bool) {
        func refuse() { if viaHotkey { hotkey.sessionEnded() } }
        guard settings.enabled else { return refuse() }
        guard !session.isBusy else { return refuse() }
        refreshPermission()
        switch permission {
        case .granted:
            session.recognizer = recognizerFactory()
            guard session.begin() else { return refuse() }
            launchSource()
        case .notDetermined:
            // First time: show the system permission prompt. Do not auto-start after granting (the user may have released the key); prompt them to press again.
            refuse()
            MicrophonePermission.request { [weak self] status in
                guard let self else { return }
                self.permission = status
                self.session.show(notice: status == .granted ? .microphoneAllowed : (status == .restricted ? .microphoneRestricted : .microphoneDenied),
                                  outcome: status == .granted ? "permission_granted" : "permission_denied")
            }
        case .denied:
            refuse()
            session.show(notice: .microphoneDenied, outcome: "permission_denied")
        case .restricted:
            refuse()
            session.show(notice: .microphoneRestricted, outcome: "permission_restricted")
        }
    }

    /// Stops recording and begins recognition. Drains the microphone queue first so trailing audio right before release is not lost.
    func finish() {
        guard session.isRecording else { return }
        // Record the stop timestamp when the user finishes (key release / checkmark click), not after hardware teardown completes.
        session.markRecordingEnded()
        let gen = session.generation
        let src = source
        sourceQueue.async { [weak self] in
            src?.stop()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.session.generation == gen else { return }
                    self.session.finish()
                }
            }
        }
    }

    func cancel() { session.cancel() }

    private func sessionStarted() {
        hotkey.sessionStarted()
        refreshHint()
    }

    // MARK: Capture

    private func launchSource() {
        sourceSerial += 1
        let serial = sourceSerial
        let src = sourceFactory()
        source = src
        sourceQueue.async { [weak self] in
            // Opening an audio device can take hundreds of milliseconds; keep it off the main thread.
            do {
                try src.start(onSamples: { chunk in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.sourceSerial == serial else { return }
                            self.session.ingest(chunk)
                        }
                    }
                }, onFailure: { message in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.sourceSerial == serial, self.session.isRecording else { return }
                            self.session.fail(.sourceFailed(message))
                        }
                    }
                })
            } catch {
                let text = (error as? VoiceSourceError)?.description ?? "\(error)"
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.sourceSerial == serial, self.session.isRecording else { return }
                        self.session.fail(text == VoiceSourceError.noMicrophone ? .noMicrophone : (text == VoiceSourceError.microphoneGone ? .selectedMicrophoneMissing : .sourceFailed(text)))
                    }
                }
            }
        }
    }

    private func stopSource() {
        let src = source
        source = nil
        sourceSerial += 1   // Drop any trailing callbacks arriving after stop
        sourceQueue.async { src?.stop() }
    }

    // MARK: Finish hint on voice bar

    func refreshHint() {
        var text = ""
        if let spec = settings.shortcut {
            switch hotkey.machine.phase {
            case .holding: text = L("voice.hud.release_to_finish", spec.display)
            case .handsFree, .swallowUp: text = L("voice.hud.press_again_to_finish", spec.display)
            case .idle: text = session.isRecording ? L("voice.hud.click_to_finish") : ""
            }
        } else if session.isRecording {
            text = L("voice.hud.click_to_finish")
        }
        if session.hud.finishHint != text { session.hud.finishHint = text }
    }

    func tearDown() {
        hotkey.tearDown()
        session.cancel()
        window?.tearDown()
    }

    // MARK: Debug state for gui_state and automated tests

    var debugState: [String: Any] {
        [
            "enabled": settings.enabled, "shortcut": settings.shortcut?.display ?? NSNull(), "mode": settings.mode.rawValue,
            "hotkeyRegistered": hotkey.isRegistered, "hotkeyProblem": hotkeyProblem ?? NSNull(),
            "permission": "\(permission)", "phase": "\(session.phase)", "hud": "\(session.hud.phase)",
            "recording": recording, "clock": session.hud.clock, "silent": session.hud.silent, "countdown": session.hud.countdown ?? NSNull(),
            "notice": session.hud.notice?.title ?? NSNull(), "noticeMessage": session.hud.notice?.message ?? NSNull(),
            "lastOutcome": session.lastOutcome, "lastSeconds": session.lastStats.seconds, "lastRMS": session.lastStats.rms,
            "lastSpeech": session.lastSpeechConfirmed, "lastWav": session.lastWav?.path ?? NSNull(),
            "hudVisible": window?.isVisible ?? false, "hudWindow": window?.windowNumber ?? 0,
            "hudFrame": window.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] } ?? [],
            "machine": "\(hotkey.machine.phase)", "finishHint": session.hud.finishHint, "bars": session.hud.bars.count,
            "deviceUID": settings.deviceUID, "hotkeysRegistered": GlobalHotKeys.shared.registeredCount,
            "asr": ["partials": settings.livePartials, "problem": asrProblem ?? NSNull()] as [String: Any],
        ]
    }
}

enum VoiceText {
    /// Appends recognized text to existing input text. Omits the space when either boundary character is CJK or full-width so wide scripts do not gain spurious spaces.
    static func joined(_ existing: String, _ addition: String) -> String {
        guard let last = existing.last else { return addition }
        if last.isWhitespace { return existing + addition }
        guard let first = addition.first else { return existing }
        return existing + (isWide(last) || isWide(first) ? "" : " ") + addition
    }

    static func isWide(_ c: Character) -> Bool {
        c.unicodeScalars.contains { s in
            switch s.value {
            case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x3000...0x303F: return true
            default: return false
            }
        }
    }
}
