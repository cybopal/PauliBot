import AppKit
import Carbon.HIToolbox

// Voice input shortcuts: trigger modes (hold-to-talk / click-to-toggle) and global hotkey registration.
// Handling dropped key-up events: we avoid polling physical key state (`CGEventSourceKeyState` cannot be verified across all hardware
// and a false negative would abruptly cut off hold-to-talk, which is worse than the problem it prevents). Instead we rely on real key-up events,
// a 5-minute max recording cap, and the checkmark / close / mic buttons.
// Trigger logic:
//   - Toggle mode: press once to start, press again to finish.
//   - Hold mode: press to start, release to finish.
//   - Auto mode: holding >= 300 ms acts as hold-to-talk; releasing under 300 ms switches to hands-free toggle.
//   - 5-minute maximum duration as a safety fallback if a key-up event is ever lost.
// Global hotkeys use Carbon RegisterEventHotKey, which delivers both press and release events without extra permissions.

enum VoiceTriggerMode: String, CaseIterable {
    /// Hold to speak, release to finish.
    case hold
    /// Press once to start, press again to finish.
    case toggle
    /// Hold >= 0.3 s for hold-to-talk; tap to toggle hands-free.
    case auto

    var title: String {
        switch self {
        case .hold: return L("voice.trigger.mode.hold")
        case .toggle: return L("voice.trigger.mode.toggle")
        case .auto: return L("voice.trigger.mode.hybrid")
        }
    }
}

/// Pure state machine converting key down/up events into start/finish commands. Caller supplies timestamps (seconds) for deterministic testing.
struct VoiceTriggerMachine {
    enum Command: Equatable { case start, finish }
    enum Phase: Equatable {
        case idle
        /// Key is currently held down.
        case holding(since: Double)
        /// Recording hands-free after a short tap or in toggle mode; next key press finishes.
        case handsFree
        /// Just pressed to finish; ignore the matching key-up event.
        case swallowUp
    }

    static let holdThreshold = 0.3

    var mode: VoiceTriggerMode
    private(set) var phase: Phase = .idle
    /// Whether a recording session is currently active (started via hotkey or button).
    private(set) var recording = false

    init(mode: VoiceTriggerMode) { self.mode = mode }

    var isHolding: Bool { if case .holding = phase { return true } else { return false } }

    mutating func keyDown(at t: Double) -> Command? {
        switch phase {
        case .idle:
            if recording {
                // Pressing the hotkey finishes a recording that was started via button or another path.
                phase = .swallowUp
                return .finish
            }
            phase = mode == .toggle ? .handsFree : .holding(since: t)
            return .start
        case .handsFree:
            phase = .swallowUp
            return .finish
        case .holding, .swallowUp:
            return nil   // Key repeat
        }
    }

    mutating func keyUp(at t: Double) -> Command? {
        switch phase {
        case .holding(let since):
            if mode == .auto, t - since < VoiceTriggerMachine.holdThreshold {
                phase = .handsFree
                return nil
            }
            phase = .idle
            return .finish
        case .swallowUp:
            phase = .idle
            return nil
        case .idle, .handsFree:
            return nil
        }
    }

    mutating func sessionStarted() { recording = true }

    /// Called when a recording round ends (finished, failed, cancelled, or button clicked). Any subsequent key-up while still held is ignored.
    mutating func sessionEnded() {
        recording = false
        if phase != .swallowUp { phase = .idle }
    }
}

/// Global shortcut specification: virtual key code + Carbon modifier mask (cmdKey 256, shiftKey 512, optionKey 2048, controlKey 4096).
struct ShortcutSpec: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    /// Display label for the primary key (Space, F19, V, etc.), captured from the key event so it matches the active keyboard layout.
    var label: String

    /// Default shortcut for voice input (start / steer).
    static let fallback = ShortcutSpec(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(optionKey), label: "C")
    /// Default shortcut for stopping the current task (customizable in Settings -> Shortcuts; see StopShortcut.swift).
    static let stopFallback = ShortcutSpec(keyCode: UInt32(kVK_ANSI_X), modifiers: UInt32(optionKey), label: "X")
    /// Legacy defaults used only for one-time migration of unmodified gui.json configs.
    static let legacyFallback = ShortcutSpec(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey), label: "Space")
    static let legacyStopFallback = ShortcutSpec(keyCode: UInt32(kVK_ANSI_Period), modifiers: UInt32(controlKey | optionKey | cmdKey), label: ".")

    var display: String { ShortcutSpec.symbols(modifiers) + label }

    static func symbols(_ m: UInt32) -> String {
        var s = ""
        if m & UInt32(controlKey) != 0 { s += "⌃" }
        if m & UInt32(optionKey) != 0 { s += "⌥" }
        if m & UInt32(shiftKey) != 0 { s += "⇧" }
        if m & UInt32(cmdKey) != 0 { s += "⌘" }
        return s
    }

    static func carbon(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        return m
    }

    /// Display labels for non-character keys; printable keys use the character from the key event.
    static let keyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete", kVK_Escape: "Esc", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "PageUp", kVK_PageDown: "PageDown",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    static var functionKeys: Set<Int> {
        [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
         kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
    }

    /// Constructs a shortcut from a key-down event; returns nil for modifier-only events.
    init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let code = Int(event.keyCode)
        let name = ShortcutSpec.keyNames[code] ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        guard !name.isEmpty else { return nil }
        self.init(keyCode: UInt32(code), modifiers: ShortcutSpec.carbon(event.modifierFlags), label: name)
    }

    init(keyCode: UInt32, modifiers: UInt32, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }

    init?(json: [String: Any]?) {
        guard let json, let k = (json["keyCode"] as? NSNumber)?.uint32Value, let m = (json["modifiers"] as? NSNumber)?.uint32Value,
              k < 128, m & ~UInt32(cmdKey | shiftKey | optionKey | controlKey) == 0,
              let label = json["label"] as? String, !label.isEmpty, label.count <= 12 else { return nil }
        self.init(keyCode: k, modifiers: m, label: label)
    }

    var json: [String: Any] { ["keyCode": keyCode, "modifiers": modifiers, "label": label] }

    /// System-reserved combinations that either cannot be overridden or would trap essential OS shortcuts.
    private static var reserved: [(UInt32, Int, String)] { [
        (UInt32(cmdKey), kVK_ANSI_Q, L("shortcut.reserved.cmd_q")), (UInt32(cmdKey), kVK_ANSI_W, L("shortcut.reserved.cmd_w")),
        (UInt32(cmdKey), kVK_ANSI_H, L("shortcut.reserved.cmd_h")), (UInt32(cmdKey), kVK_ANSI_M, L("shortcut.reserved.cmd_m")),
        (UInt32(cmdKey), kVK_Tab, L("shortcut.reserved.cmd_tab")), (UInt32(cmdKey), kVK_Space, L("shortcut.reserved.cmd_space")),
        (UInt32(controlKey), kVK_Space, L("shortcut.reserved.ctrl_space")), (UInt32(controlKey | optionKey), kVK_Space, L("shortcut.reserved.ctrl_opt_space")),
        (UInt32(cmdKey | optionKey), kVK_Escape, L("shortcut.reserved.opt_cmd_esc")),
    ] }

    /// Validation error explaining why this shortcut cannot be used, or nil if valid.
    var problem: String? {
        let isFunctionKey = ShortcutSpec.functionKeys.contains(Int(keyCode))
        if modifiers & UInt32(cmdKey | optionKey | controlKey) == 0 && !isFunctionKey {
            return L("shortcut.error.needs_modifier")
        }
        if let hit = ShortcutSpec.reserved.first(where: { $0.0 == modifiers && Int($0.1) == Int(keyCode) }) { return hit.2 + L("shortcut.error.choose_another_suffix") }
        if Int(keyCode) == kVK_Escape { return L("shortcut.error.esc_reserved") }
        return nil
    }

    /// Compares physical keyCode and modifiers (ignoring keyboard-layout label differences).
    func sameKeys(as other: ShortcutSpec) -> Bool { keyCode == other.keyCode && modifiers == other.modifiers }

    /// Checks whether this shortcut collides with another global shortcut (voice vs. stop); returns nil if distinct.
    func clash(with other: ShortcutSpec?, named name: String) -> String? {
        guard let other, sameKeys(as: other) else { return nil }
        return L("shortcut.error.clash", display, name)
    }
}

enum HotKeyError: Error, Equatable {
    case taken            // Already registered by another application
    case failed(Int32)

    var message: String {
        switch self {
        case .taken: return L("shortcut.error.taken")
        case .failed(let code): return L("shortcut.error.register_failed", code)
        }
    }
}

/// Shared global hotkey registry for both voice input and stop-task shortcuts.
/// Installs a single Carbon event handler dispatching by hotkey ID and returns `eventNotHandledErr` for foreign events.
@MainActor
final class GlobalHotKeys {
    static let shared = GlobalHotKeys()
    private static let signature = OSType(0x4355_564F) // "CUVO"

    private struct Entry {
        var ref: EventHotKeyRef
        var pressed: () -> Void
        var released: () -> Void
    }

    private var entries: [UInt32: Entry] = [:]
    private var nextID: UInt32 = 1
    private var handler: EventHandlerRef?

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == GlobalHotKeys.signature else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            // Carbon application events are delivered on the main thread.
            MainActor.assumeIsolated { GlobalHotKeys.shared.dispatch(id: id.id, pressed: pressed) }
            return noErr
        }, types.count, &types, nil, &handler)
    }

    private func dispatch(id: UInt32, pressed: Bool) {
        guard let entry = entries[id] else { return }
        if pressed { entry.pressed() } else { entry.released() }
    }

    func register(keyCode: UInt32, modifiers: UInt32, pressed: @escaping () -> Void, released: @escaping () -> Void = {}) -> Result<UInt32, HotKeyError> {
        installHandlerIfNeeded()
        let id = nextID
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: GlobalHotKeys.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            return .failure(status == OSStatus(eventHotKeyExistsErr) ? .taken : .failed(status))
        }
        nextID += 1
        entries[id] = Entry(ref: ref, pressed: pressed, released: released)
        return .success(id)
    }

    func unregister(_ id: UInt32) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        UnregisterEventHotKey(entry.ref)
    }

    var registeredCount: Int { entries.count }
}

/// Binds a voice shortcut and trigger mode to global hotkeys, feeding key events into VoiceTriggerMachine
/// and temporarily grabbing Esc while recording so Esc cancels capture.
@MainActor
final class VoiceHotkey {
    private(set) var machine: VoiceTriggerMachine
    private(set) var spec: ShortcutSpec?
    private(set) var registrationError: HotKeyError?
    private var hotKeyID: UInt32?
    private var escID: UInt32?

    var onStart: () -> Void = {}
    var onFinish: () -> Void = {}
    var onCancel: () -> Void = {}
    /// Fired whenever trigger state changes (press, release, session start/end) so the voice bar updates its finish hint.
    var onChange: () -> Void = {}
    /// Injectable clock for deterministic selfcheck tests.
    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// Whether to temporarily capture Esc to cancel recording (disabled in headless tests to avoid intercepting the user's Esc key).
    var escapeCancels = true

    init(mode: VoiceTriggerMode) { machine = VoiceTriggerMachine(mode: mode) }

    var mode: VoiceTriggerMode {
        get { machine.mode }
        set { machine.mode = newValue }
    }

    var isHolding: Bool { machine.isHolding }
    var isRegistered: Bool { hotKeyID != nil }

    /// Updates the global shortcut (nil unregisters). Returns nil on success or an error while keeping the previous hotkey active.
    @discardableResult
    func setShortcut(_ new: ShortcutSpec?) -> HotKeyError? {
        if new == spec, registrationError == nil, (new == nil) == (hotKeyID == nil) { return nil }
        var newID: UInt32?
        if let new {
            switch GlobalHotKeys.shared.register(keyCode: new.keyCode, modifiers: new.modifiers,
                                                 pressed: { [weak self] in self?.down() }, released: { [weak self] in self?.up() }) {
            case .success(let id): newID = id
            case .failure(let error):
                registrationError = error
                return error
            }
        }
        if let old = hotKeyID { GlobalHotKeys.shared.unregister(old) }
        hotKeyID = newID
        spec = new
        registrationError = nil
        return nil
    }

    /// Test helper: records a shortcut spec without registering it with the OS.
    func setShortcutForTest(_ spec: ShortcutSpec) { self.spec = spec }

    func tearDown() {
        releaseEscape()
        if let id = hotKeyID { GlobalHotKeys.shared.unregister(id) }
        hotKeyID = nil
    }

    // MARK: Events

    func down() {
        if let command = machine.keyDown(at: clock()) { run(command) }
        onChange()
    }

    func up() {
        if let command = machine.keyUp(at: clock()) { run(command) }
        onChange()
    }

    private func run(_ command: VoiceTriggerMachine.Command) {
        switch command {
        case .start: onStart()
        case .finish: onFinish()
        }
    }

    /// Session lifecycle notifications for starting and ending a recording round.
    func sessionStarted() {
        machine.sessionStarted()
        grabEscape()
        onChange()
    }

    func sessionEnded() {
        machine.sessionEnded()
        releaseEscape()
        onChange()
    }

    // MARK: Recording-time Escape key

    private func grabEscape() {
        guard escapeCancels, escID == nil else { return }
        if case .success(let id) = GlobalHotKeys.shared.register(keyCode: UInt32(kVK_Escape), modifiers: 0, pressed: { [weak self] in self?.onCancel() }) {
            escID = id
        }
    }

    private func releaseEscape() {
        if let id = escID { GlobalHotKeys.shared.unregister(id) }
        escID = nil
    }
}
