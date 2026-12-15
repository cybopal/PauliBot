import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// Global "Stop task" shortcut (default ⌥X), configurable alongside the voice input shortcut (default ⌥C) in Settings > Shortcuts (`ShortcutsSection` below).
// Persisted as `stopShortcut` in gui.json (`AppModel.stopShortcut`; voice shortcut is under `voice.shortcut`) and registered at launch by `CompanionController` (`AppModel.stopHotKey`).

/// One-time migration moving unchanged legacy defaults (⌥⇧Space / ⌃⌥⌘.) in `gui.json` to the new defaults (⌥C / ⌥X).
/// Preserves user-customized shortcuts and cleared (`null`) bindings, and avoids introducing conflicts if the user already assigned a new default on the other side.
/// Stamps `shortcutsVersion` once migrated so manually reverting to a legacy combo later is not overwritten.
enum ShortcutMigration {
    static let currentVersion = 2

    static func migrate(_ gui: [String: Any]) -> (gui: [String: Any], changed: Bool) {
        if let raw = gui["shortcutsVersion"], !(raw is Bool), let version = raw as? Int, version >= currentVersion {
            return (gui, false)
        }
        var out = gui
        let hasStopKey = gui.keys.contains("stopShortcut")
        let savedStop = (gui["stopShortcut"] as? [String: Any]).flatMap(ShortcutSpec.init(json:))
        var voiceDict = gui["voice"] as? [String: Any]
        let hasVoiceKey = voiceDict?.keys.contains("shortcut") == true
        let savedVoice = (voiceDict?["shortcut"] as? [String: Any]).flatMap(ShortcutSpec.init(json:))

        let voiceUsesNewStop = savedVoice?.sameKeys(as: .stopFallback) == true
        let stopUsesNewVoice = savedStop?.sameKeys(as: .fallback) == true

        if let savedStop, savedStop.sameKeys(as: .legacyStopFallback) {
            if !voiceUsesNewStop { out["stopShortcut"] = ShortcutSpec.stopFallback.json }
        } else if !hasStopKey, voiceUsesNewStop {
            // Stop shortcut was implicitly the legacy default ⌃⌥⌘. while the user customized voice to ⌥X; preserve the user's customization without creating a clash.
            out["stopShortcut"] = ShortcutSpec.legacyStopFallback.json
        }

        if var voice = voiceDict {
            if let savedVoice, savedVoice.sameKeys(as: .legacyFallback) {
                if !stopUsesNewVoice {
                    voice["shortcut"] = ShortcutSpec.fallback.json
                    out["voice"] = voice
                }
            } else if !hasVoiceKey, stopUsesNewVoice {
                voice["shortcut"] = ShortcutSpec.legacyFallback.json
                out["voice"] = voice
            }
            voiceDict = voice
        } else if stopUsesNewVoice {
            out["voice"] = ["shortcut": ShortcutSpec.legacyFallback.json]
        }

        out["shortcutsVersion"] = currentVersion
        return (out, true)
    }
}

/// Registers the global Carbon hotkey via `GlobalHotKeys` (requires no extra permissions), sharing an event handler with the voice shortcut.
@MainActor
final class StopHotKey {
    private var hotKeyID: UInt32?
    private(set) var spec: ShortcutSpec?
    private let action: () -> Void

    init(action: @escaping () -> Void) { self.action = action }

    var isRegistered: Bool { hotKeyID != nil }

    /// Updates the registered shortcut (`nil` unregisters). Returns `nil` on success or an error while leaving the previous hotkey intact.
    @discardableResult
    func setShortcut(_ new: ShortcutSpec?) -> HotKeyError? {
        if new == spec, (new == nil) == (hotKeyID == nil) { return nil }
        var newID: UInt32?
        if let new {
            switch GlobalHotKeys.shared.register(keyCode: new.keyCode, modifiers: new.modifiers, pressed: { [weak self] in self?.action() }) {
            case .success(let id): newID = id
            case .failure(let error): return error
            }
        }
        if let old = hotKeyID { GlobalHotKeys.shared.unregister(old) }
        hotKeyID = newID
        spec = new
        return nil
    }
}

/// Observe voice settings so changes update both shortcut conflict indicators.
struct ShortcutsSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        PreferenceGroup {
            if let voice = model.voice {
                VoiceAndStopRows(voice: voice, model: model)
            } else {
                ShortcutRow(model: model, action: .stop, shortcut: $model.stopShortcut, other: nil, registrationProblem: model.stopHotkeyProblem)
            }
        }
    }
}

private struct VoiceAndStopRows: View {
    @ObservedObject var voice: VoiceController
    @ObservedObject var model: AppModel

    var body: some View {
        if voice.settings.enabled {
            ShortcutRow(model: model, action: .speak, shortcut: Binding(
                get: { voice.settings.shortcut },
                set: { value in voice.update { $0.shortcut = value } }
            ), other: model.stopShortcut, registrationProblem: voice.hotkeyProblem)
            PreferenceDivider()
        }
        ShortcutRow(model: model, action: .stop, shortcut: $model.stopShortcut, other: voice.settings.enabled ? voice.settings.shortcut : nil,
                    registrationProblem: model.stopHotkeyProblem)
    }
}

private enum ShortcutAction {
    case speak, stop

    var title: String {
        switch self {
        case .speak: L("common.voice_input")
        case .stop: L("common.shortcut.stop_task")
        }
    }

    var other: Self { self == .speak ? .stop : .speak }
    var icon: String { self == .speak ? "waveform" : "stop.circle" }
    var standard: ShortcutSpec { self == .speak ? .fallback : .stopFallback }

    var help: String {
        let usage = L("shortcut.recording_hint")
        guard self == .stop else { return usage }
        return usage + "\n" + L("shortcut.stop_voice_hint")
    }
}

private struct ShortcutRow: View {
    @ObservedObject var model: AppModel
    let action: ShortcutAction
    @Binding var shortcut: ShortcutSpec?
    let other: ShortcutSpec?
    let registrationProblem: String?
    @State private var rejected: ShortcutSpec?

    private func problem(with spec: ShortcutSpec) -> String? {
        spec.problem ?? spec.clash(with: other, named: action.other.title)
    }

    private func record(_ spec: ShortcutSpec) {
        guard !model.busy else { return }
        guard problem(with: spec) == nil else { rejected = spec; return }
        rejected = nil
        shortcut = spec
    }

    var body: some View {
        let problem = rejected.flatMap { self.problem(with: $0) }
            ?? shortcut?.clash(with: other, named: action.other.title) ?? registrationProblem
        let title = action.title
        let key = action.standard.display
        PreferenceRow(title, icon: problem == nil ? action.icon : "exclamationmark.triangle", detail: problem) {
            HStack(spacing: 4) {
                ShortcutRecorder(model: model, title: title, help: problem.map { $0 + "\n" + action.help } ?? action.help,
                                 spec: shortcut, onRecord: record, onBegin: { rejected = nil })
                    .fixedSize()
                    .padding(.trailing, 4)
                iconButton("xmark", label: L("shortcut.clear_shortcut_for", title)) {
                    guard !model.busy else { return }
                    rejected = nil
                    shortcut = nil
                }
                .disabled(shortcut == nil)
                iconButton("arrow.counterclockwise", label: L("shortcut.restore_default", title, key)) {
                    record(action.standard)
                }
                .disabled(shortcut == action.standard)
            }
            .disabled(model.busy)
        }
        .onChange(of: other) { _, _ in rejected = nil }
    }

    private func iconButton(_ icon: String, label: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .hoverTint(radius: 7)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Tab navigation must not start recording or change the assigned shortcut.
struct ShortcutRecorder: NSViewRepresentable {
    let model: AppModel
    var title: String
    var help: String
    var spec: ShortcutSpec?
    var onRecord: (ShortcutSpec) -> Void
    var onBegin: () -> Void

    final class Field: NSView {
        var spec: ShortcutSpec? {
            didSet {
                guard oldValue != spec else { return }
                recording = false
                updateValue()
            }
        }
        var onRecord: (ShortcutSpec) -> Void = { _ in }
        var onBegin: () -> Void = {}
        private(set) var recording = false {
            didSet { if oldValue != recording { updateValue() } }
        }

        private var prompt: String {
            L("shortcut.press_keys")
        }

        private var displayValue: String {
            if recording { return prompt }
            return spec?.display ?? L("voice.settings.shortcut.not_set")
        }

        private var keyFont: NSFont { .systemFont(ofSize: 14, weight: .medium) }

        override var intrinsicContentSize: NSSize {
            let width = spec?.display.size(withAttributes: [.font: keyFont]).width ?? 0
            let promptWidth = prompt.size(withAttributes: [.font: ClientTypography.action.nsFont]).width
            return NSSize(width: max(96, ceil(max(width, promptWidth)) + 22), height: 30)
        }

        func updateValue() {
            invalidateIntrinsicContentSize()
            needsDisplay = true
            setAccessibilityValue(displayValue)
            if window != nil { NSAccessibility.post(element: self, notification: .valueChanged) }
        }

        private weak var model: AppModel?
        private var busyObservation: AnyCancellable?
        private var enabledForCapture = false

        // AppKit can request focus before the next SwiftUI update. Cancel synchronously
        // even if a short task starts and finishes within a single render pass.
        func bind(to model: AppModel) {
            guard self.model !== model else { return }
            recording = false
            self.model = model
            busyObservation = model.$busy.removeDuplicates().sink { [weak self] busy in
                guard let self else { return }
                enabledForCapture = !busy
                setAccessibilityEnabled(!busy)
                alphaValue = busy ? 0.45 : 1
                if busy {
                    recording = false
                    if let window, window.firstResponder === self { window.makeFirstResponder(nil) }
                }
            }
        }

        override var acceptsFirstResponder: Bool { enabledForCapture }
        override var needsPanelToBecomeKey: Bool { enabledForCapture }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { enabledForCapture }

        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }

        @discardableResult
        private func beginRecording() -> Bool {
            guard enabledForCapture, let window, !isHiddenOrHasHiddenAncestor else { return false }
            if !window.isKeyWindow { window.makeKey() }
            guard window.makeFirstResponder(self), enabledForCapture else { return false }
            recording = true
            onBegin()
            return true
        }

        override func mouseDown(with event: NSEvent) { beginRecording() }
        override func accessibilityPerformPress() -> Bool { beginRecording() }

        override func resignFirstResponder() -> Bool {
            recording = false
            return super.resignFirstResponder()
        }

        override func keyDown(with event: NSEvent) {
            guard enabledForCapture else { return }
            let key = Int(event.keyCode)
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if key == kVK_Tab, modifiers.isEmpty || modifiers == .shift {
                recording = false
                if modifiers == .shift { window?.selectPreviousKeyView(self) }
                else { window?.selectNextKeyView(self) }
                return
            }
            if event.isARepeat { return }
            if !recording, modifiers.isEmpty, [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter].contains(key) {
                beginRecording()
                return
            }
            guard recording else { return super.keyDown(with: event) }
            if key == kVK_Escape { recording = false; return }
            guard let s = ShortcutSpec(event: event) else { return }
            recording = false
            onRecord(s)
        }

        // Capture shortcuts such as Command-V before the panel handles them as editing commands.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard recording else { return false }
            keyDown(with: event)
            return true
        }

        override func draw(_ dirtyRect: NSRect) {
            let inset: CGFloat = recording ? 1 : 0.5
            let r = bounds.insetBy(dx: inset, dy: inset)
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            (recording ? NSColor.labelColor.withAlphaComponent(0.08) : NSColor.labelColor.withAlphaComponent(0.035)).setFill()
            path.fill()
            (recording ? NSColor.labelColor.withAlphaComponent(0.72) : NSColor.labelColor.withAlphaComponent(0.15)).setStroke()
            path.lineWidth = recording ? 1.5 : 1
            path.stroke()
            let text = displayValue
            let attrs: [NSAttributedString.Key: Any] = [
                .font: recording || spec == nil ? ClientTypography.action.nsFont : keyFont,
                .foregroundColor: !recording && spec == nil ? NSColor.secondaryLabelColor : NSColor.labelColor,
            ]
            let size = text.size(withAttributes: attrs)
            text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
        }
    }

    func makeNSView(context: Context) -> Field {
        let f = Field()
        f.focusRingType = .exterior
        f.setAccessibilityElement(true)
        f.setAccessibilityRole(.button)
        f.updateValue()
        return f
    }

    func updateNSView(_ nsView: Field, context: Context) {
        nsView.bind(to: model)
        if nsView.toolTip != help {
            nsView.toolTip = help
            nsView.setAccessibilityHelp(help)
            nsView.updateValue()
        }
        nsView.setAccessibilityLabel(title)
        nsView.spec = spec
        nsView.onRecord = onRecord
        nsView.onBegin = onBegin
    }
}
