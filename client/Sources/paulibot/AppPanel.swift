import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Floating panel that accepts typing without activating the app (conversation input, settings window).
/// `.nonactivatingPanel` must be set at initialization; adding it later has no effect.
/// Clicking controls on the panel does not steal foreground focus from the target app being automated.
final class CommandPanel: NSPanel {
    /// Invoked on Cmd+, to open or focus the settings window.
    var onOpenSettings: (() -> Void)?
    /// Whether clicking panel content should make this panel key (still without activating the app), so the settings window can always be closed with Cmd+W.
    var becomesKeyOnMouseDown: ((NSView?) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !isKeyWindow, let shouldBecomeKey = becomesKeyOnMouseDown {
            let overCloseButton = standardWindowButton(.closeButton).map { $0.frame.contains(event.locationInWindow) } ?? false
            if !overCloseButton, let hit = contentView?.hitTest(event.locationInWindow), shouldBecomeKey(hit) {
                makeKey()
            }
        }
        super.sendEvent(event)
    }

    /// Standard editing/window shortcuts (Cmd+C/V/X/A/Z, Cmd+W, Cmd+,) are normally routed through the main menu,
    /// which an accessory app with non-activating panels lacks. Let subviews (e.g., shortcut recorders) handle them first,
    /// then dispatch window and text-editing actions directly.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        if let command = WindowShortcut.command(for: event) {
            switch command {
            case .close:
                guard styleMask.contains(.closable) else { return false }
                performClose(nil)
                return true
            case .openSettings:
                guard let onOpenSettings else { return false }
                onOpenSettings()
                return true
            }
        }
        guard let action = EditShortcut.action(for: event), let target = firstResponder else { return false }
        return target.tryToPerform(action, with: self)
    }
}

/// Window shortcuts handled by the panel itself: Cmd+W (close closable panels such as settings) and Cmd+, (open/focus settings). Pure function tested by `selfcheck`.
enum WindowShortcut: Equatable {
    case close
    case openSettings

    static func command(for event: NSEvent) -> WindowShortcut? {
        guard event.type == .keyDown else { return nil }
        return command(flags: event.modifierFlags, key: event.charactersIgnoringModifiers ?? "", keyCode: event.keyCode)
    }

    static func command(flags: NSEvent.ModifierFlags, key: String, keyCode: UInt16) -> WindowShortcut? {
        // Ignore Caps Lock, numpad, and function modifiers so Cmd+W still works with Caps Lock on.
        let mods = flags.intersection([.command, .shift, .option, .control])
        guard mods == .command else { return nil }
        if key == "," || key == "，" { return .openSettings }
        // Fall back to physical keyCode for non-Latin keyboard layouts (Russian, Greek, etc.); never fall back for ASCII so Dvorak is respected.
        if key.count == 1, let c = key.first, !c.isASCII, Int(keyCode) == kVK_ANSI_Comma { return .openSettings }
        if EditShortcut.letter(key: key, keyCode: keyCode, fallback: [(kVK_ANSI_W, "w")]) == "w" {
            return .close
        }
        return nil
    }
}

/// Text-editing shortcuts handled by the panel itself (Cmd+Z, Shift+Cmd+Z, Cmd+X/C/V/A). Pure function tested by `selfcheck`.
/// Cut/copy/paste/selectAll target the text view; undo/redo bubble up to the window's undo manager.
enum EditShortcut {
    static func action(for event: NSEvent) -> Selector? {
        guard event.type == .keyDown else { return nil }
        return action(flags: event.modifierFlags, key: event.charactersIgnoringModifiers ?? "", keyCode: event.keyCode)
    }

    static func action(flags: NSEvent.ModifierFlags, key: String, keyCode: UInt16) -> Selector? {
        // Ignore Caps Lock, numpad, and function modifiers so Cmd+V still works with Caps Lock on.
        let mods = flags.intersection([.command, .shift, .option, .control])
        guard mods == .command || mods == [.command, .shift] else { return nil }
        let shift = mods.contains(.shift)
        switch letter(key: key, keyCode: keyCode) {
        case "z": return shift ? Selector(("redo:")) : Selector(("undo:"))   // Not exposed as #selector in Swift; construct manually.
        case "x" where !shift: return #selector(NSText.cut(_:))
        case "c" where !shift: return #selector(NSText.copy(_:))
        case "v" where !shift: return #selector(NSText.paste(_:))
        case "a" where !shift: return #selector(NSText.selectAll(_:))
        default: return nil
        }
    }

    /// Resolves the pressed letter. Prefers the layout character first (so Dvorak follows the layout, matching menus),
    /// and falls back to physical keyCode for non-Latin letters (Russian, Greek, etc.) so Cmd shortcuts keep working.
    /// Never falls back for punctuation or digits (e.g., Cmd+. on Dvorak's V key must not trigger paste).
    static func letter(key: String, keyCode: UInt16,
                       fallback: [(Int, Character)] = [(kVK_ANSI_Z, "z"), (kVK_ANSI_X, "x"), (kVK_ANSI_C, "c"), (kVK_ANSI_V, "v"), (kVK_ANSI_A, "a")]) -> Character? {
        guard key.count == 1, let c = key.first, c.isLetter else { return nil }
        if c.isASCII { return c.lowercased().first }
        for (code, ch) in fallback where Int(keyCode) == code { return ch }
        return nil
    }
}

/// Makes first-click interactions work immediately; by default does not take keyboard focus (conversation input only becomes key when the text field is clicked).
/// The settings window overrides `becomesKeyOnClick` while idle so clicks make it key (without activating the app) for Cmd+W.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    var becomesKeyOnClick: () -> Bool = { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { becomesKeyOnClick() }
}
