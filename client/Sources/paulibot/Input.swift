import AppKit
import Carbon

struct KeyChord {
    var keyCode: CGKeyCode
    var flags: CGEventFlags
    var text: String
    /// Primary key produces a character (letter, digit, punctuation), which an active IME may intercept for composition.
    var printable = false

    /// Whether this chord includes the Command modifier.
    var hasCommand: Bool { flags.contains(.maskCommand) }
}

/// Synthesizes keyboard and mouse events posted to the HID layer (same path as physical input; target app must be frontmost).
enum Input {
    static func pause(_ ms: Int) { Thread.sleep(forTimeInterval: Double(ms) / 1000) }

    /// Waits briefly while the user is holding modifier keys or the left mouse button to avoid colliding with physical input.
    static func waitUserIdle(maxMs: Int = 1500) {
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        let deadline = Date().addingTimeInterval(Double(maxMs) / 1000)
        while Date() < deadline {
            let flags = CGEventSource.flagsState(.combinedSessionState)
            let busy = !flags.intersection(modifiers).isEmpty || CGEventSource.buttonState(.combinedSessionState, button: .left)
            if !busy { return }
            pause(50)
        }
    }

    // MARK: - Key Chord Parsing (cmd+shift+g, return, pagedown, ⌘L, ctrl+a, ...)

    static let named: [String: CGKeyCode] = [
        "return": 0x24, "enter": 0x24, "tab": 0x30, "space": 0x31, "delete": 0x33, "backspace": 0x33,
        "escape": 0x35, "esc": 0x35, "forwarddelete": 0x75, "home": 0x73, "end": 0x77, "pageup": 0x74,
        "pagedown": 0x79, "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64,
        "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F, "keypadenter": 0x4C,
    ]

    static func parse(_ raw: String) -> KeyChord? {
        var s = raw.lowercased().trimmed
        for (glyph, word) in [("⌘", "cmd+"), ("⇧", "shift+"), ("⌥", "alt+"), ("⌃", "ctrl+"), ("↩", "return"), ("⎋", "escape")] {
            s = s.replacingOccurrences(of: glyph, with: word)
        }
        var parts = s.split(separator: "+", omittingEmptySubsequences: true).map { String($0).trimmed }.filter { !$0.isEmpty }
        if s.hasSuffix("++") || s == "+" { parts.append("+") }
        // Support hyphenated chords like "shift-tab" or "cmd-l" when all leading segments are modifiers.
        let modifiers: Set<String> = ["cmd", "command", "meta", "super", "shift", "alt", "option", "opt", "ctrl", "control", "fn"]
        if parts.count == 1, s.count > 1 {
            let dash = s.split(separator: "-", omittingEmptySubsequences: false).map { String($0).trimmed }
            if dash.count > 1, let last = dash.last, !last.isEmpty, dash.dropLast().allSatisfy({ modifiers.contains($0) }) { parts = dash }
        }
        guard var keyName = parts.last else { return nil }
        keyName = ["minus": "-", "plus": "+", "comma": ",", "period": ".", "slash": "/", "enter": "return"][keyName] ?? keyName
        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return nil
            }
        }
        if let code = named[keyName] { return KeyChord(keyCode: code, flags: flags, text: raw) }
        if keyName.count == 1, let (code, shift) = usKeys[Character(keyName)] {
            if shift { flags.insert(.maskShift) }
            return KeyChord(keyCode: code, flags: flags, text: raw, printable: true)
        }
        return nil
    }

    // MARK: - Input Sources

    /// Temporarily switches to an ASCII-capable keyboard layout while running `body` if the current input source is an IME (e.g., Pinyin or Japanese), then restores the original source.
    /// Synthetic key-code events pass through the active IME (e.g., Pinyin composes "jd.com" and turns "." into a full-width period); clipboard paste bypasses the IME and is unaffected.
    static func withASCIIKeyboard<T>(_ body: () throws -> T) rethrows -> T {
        let original: TISInputSource? = onMain {
            guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), !isASCIIKeyboard(current),
                  let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
                  TISSelectInputSource(ascii) == noErr else { return nil }
            return current
        }
        guard let original else { return try body() }
        pause(80)
        defer {
            // Wait for the target app to process the trailing keystrokes before restoring.
            pause(60)
            _ = onMain { TISSelectInputSource(original) }
        }
        return try body()
    }

    /// Returns whether the input source is an ASCII-capable keyboard layout (e.g. ABC, U.S.) rather than an IME.
    static func isASCIIKeyboard(_ source: TISInputSource) -> Bool {
        func prop(_ key: CFString) -> AnyObject? {
            guard let p = TISGetInputSourceProperty(source, key) else { return nil }
            return Unmanaged<AnyObject>.fromOpaque(p).takeUnretainedValue()
        }
        let type = prop(kTISPropertyInputSourceType) as? String
        let ascii = (prop(kTISPropertyInputSourceIsASCIICapable) as? NSNumber)?.boolValue ?? false
        return type == (kTISTypeKeyboardLayout as String) && ascii
    }

    /// Returns the current input source ID and whether it is an ASCII-capable keyboard layout (used by `paulibot input-source`).
    static func currentInputSource() -> (id: String, ascii: Bool)? {
        onMain {
            guard let s = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
                  let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return nil }
            return (Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String, isASCIIKeyboard(s))
        }
    }

    /// TIS APIs assert main-thread execution; runs immediately if already on the main thread.
    private static func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync { body() }
    }

    // MARK: - Keyboard

    private static let modifierKeys: [(flag: CGEventFlags, code: CGKeyCode)] = [
        (.maskCommand, 0x37), (.maskShift, 0x38), (.maskAlternate, 0x3A), (.maskControl, 0x3B),
    ]

    /// Presses a key chord like a physical keyboard: press modifiers down, tap the primary key, then release modifiers in reverse order.
    /// Setting modifier flags on the primary key without separate modifier key-down/up events can leave ⌘ stuck down system-wide.
    static func press(_ chord: KeyChord, character: Character? = nil) {
        let source = CGEventSource(stateID: .hidSystemState)
        let mods = modifierKeys.filter { chord.flags.contains($0.flag) }
        var held: CGEventFlags = chord.flags.contains(.maskSecondaryFn) ? [.maskSecondaryFn] : []
        for m in mods {
            held.insert(m.flag)
            postKey(m.code, down: true, flags: held, source: source)
            pause(8)
        }
        let down = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false)
        down?.flags = held
        up?.flags = held
        if let character {
            let units = Array(String(character).utf16)
            down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        down?.post(tap: .cghidEventTap)
        pause(12)
        up?.post(tap: .cghidEventTap)
        pause(8)
        for m in mods.reversed() {
            held.remove(m.flag)
            postKey(m.code, down: false, flags: held, source: source)
            pause(8)
        }
        releaseStuckModifiers()
    }

    private static func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, source: CGEventSource?) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
    }

    /// Safety fallback: posts key-up for any modifier still reported as held in HID state. Returns the count released.
    @discardableResult
    static func releaseStuckModifiers() -> Int {
        let state = CGEventSource.flagsState(.hidSystemState)
        var n = 0
        for m in modifierKeys where state.contains(m.flag) {
            postKey(m.code, down: false, flags: [], source: CGEventSource(stateID: .hidSystemState))
            n += 1
        }
        return n
    }

    static func canTypeASCII(_ text: String) -> Bool { !text.isEmpty && text.count <= 200 && text.allSatisfy { usKeys[$0] != nil } }

    static func typeASCII(_ text: String) {
        for ch in text {
            guard let (code, shift) = usKeys[ch] else { continue }
            press(KeyChord(keyCode: code, flags: shift ? .maskShift : [], text: String(ch)), character: ch)
        }
    }

    /// Posts per-character Unicode key events without touching the clipboard, for custom-rendered fields where paste does not work.
    /// Only used as a fallback by `Executor.type` when pasting leaves the field unchanged; temporarily switches to an ASCII layout so IMEs do not swallow events.
    static func typeUnicode(_ text: String) {
        withASCIIKeyboard {
            let source = CGEventSource(stateID: .hidSystemState)
            for ch in text {
                let units = Array(String(ch).utf16)
                let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
                let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                up?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                down?.post(tap: .cghidEventTap)
                pause(12)
                up?.post(tap: .cghidEventTap)
                pause(12)
            }
        }
    }

    /// Pastes text via the general pasteboard and restores its previous contents afterward. Bypasses IMEs and handles Unicode and long text reliably.
    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = (pb.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        press(parse("cmd+v")!)
        // Wait for the target app's run loop to read the pasteboard before restoring it.
        pause(400)
        pb.clearContents()
        if !saved.isEmpty { pb.writeObjects(saved) }
    }

    // MARK: - Mouse

    static func move(to p: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    /// Single click, multi-click, or right-click. Sets `mouseEventClickState` so the target app recognizes double-clicks.
    static func click(at p: CGPoint, count: Int = 1, right: Bool = false) {
        let source = CGEventSource(stateID: .hidSystemState)
        move(to: p)
        pause(40)
        let downType: CGEventType = right ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = right ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = right ? .right : .left
        for n in 1...max(1, count) {
            let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: p, mouseButton: button)
            let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: p, mouseButton: button)
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            down?.post(tap: .cghidEventTap)
            pause(30)
            up?.post(tap: .cghidEventTap)
            if n < count { pause(60) }
        }
    }

    static func drag(from a: CGPoint, to b: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        move(to: a)
        pause(60)
        CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left)?.post(tap: .cghidEventTap)
        pause(80)
        let steps = 12
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            pause(16)
        }
        CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    /// Scrolls at a screen point in pixels (positive scrolls up/left) for smooth scrolling independent of line-scroll settings.
    static func scroll(at p: CGPoint, dy: Int32, dx: Int32 = 0) {
        let source = CGEventSource(stateID: .hidSystemState)
        move(to: p)
        pause(40)
        let steps = 8
        for _ in 0..<steps {
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: dy / Int32(steps), wheel2: dx / Int32(steps), wheel3: 0)
            e?.location = p
            e?.post(tap: .cghidEventTap)
            pause(12)
        }
    }

    /// Virtual key code and Shift requirement for each ASCII character on a US keyboard layout.
    static let usKeys: [Character: (CGKeyCode, Bool)] = {
        var map: [Character: (CGKeyCode, Bool)] = [:]
        let letters: [(Character, CGKeyCode)] = [
            ("a", 0x00), ("s", 0x01), ("d", 0x02), ("f", 0x03), ("h", 0x04), ("g", 0x05), ("z", 0x06), ("x", 0x07),
            ("c", 0x08), ("v", 0x09), ("b", 0x0B), ("q", 0x0C), ("w", 0x0D), ("e", 0x0E), ("r", 0x0F), ("y", 0x10),
            ("t", 0x11), ("o", 0x1F), ("u", 0x20), ("i", 0x22), ("p", 0x23), ("l", 0x25), ("j", 0x26), ("k", 0x28),
            ("n", 0x2D), ("m", 0x2E),
        ]
        for (l, c) in letters { map[l] = (c, false); map[Character(l.uppercased())] = (c, true) }
        let plain: [(Character, CGKeyCode)] = [
            ("1", 0x12), ("2", 0x13), ("3", 0x14), ("4", 0x15), ("6", 0x16), ("5", 0x17), ("=", 0x18), ("9", 0x19),
            ("7", 0x1A), ("-", 0x1B), ("8", 0x1C), ("0", 0x1D), ("]", 0x1E), ("[", 0x21), ("'", 0x27), (";", 0x29),
            ("\\", 0x2A), (",", 0x2B), ("/", 0x2C), (".", 0x2F), ("`", 0x32), (" ", 0x31), ("\n", 0x24), ("\t", 0x30),
        ]
        for (ch, c) in plain { map[ch] = (c, false) }
        let shifted: [(Character, CGKeyCode)] = [
            ("!", 0x12), ("@", 0x13), ("#", 0x14), ("$", 0x15), ("^", 0x16), ("%", 0x17), ("+", 0x18), ("(", 0x19),
            ("&", 0x1A), ("_", 0x1B), ("*", 0x1C), (")", 0x1D), ("}", 0x1E), ("{", 0x21), ("\"", 0x27), (":", 0x29),
            ("|", 0x2A), ("<", 0x2B), ("?", 0x2C), (">", 0x2F), ("~", 0x32),
        ]
        for (ch, c) in shifted { map[ch] = (c, true) }
        return map
    }()
}
