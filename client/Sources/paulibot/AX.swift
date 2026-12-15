import AppKit
import ApplicationServices

/// Thin wrapper around Accessibility APIs. All reads fail safely by returning nil instead of throwing.
enum AX {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func application(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    /// Fetches multiple attributes in one call; unavailable attributes are omitted. A single IPC round-trip is much faster than individual queries.
    static func attributes(_ element: AXUIElement, _ names: [String]) -> [String: CFTypeRef] {
        var values: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(
            element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values
        )
        guard result == .success, let array = values as? [CFTypeRef], array.count == names.count else {
            var fallback: [String: CFTypeRef] = [:]
            for name in names { if let value = attribute(element, name) { fallback[name] = value } }
            return fallback
        }
        var out: [String: CFTypeRef] = [:]
        for (name, value) in zip(names, array) {
            // Unavailable attributes are returned as AXValue(kAXValueAXErrorType) and must be discarded.
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { continue }
            out[name] = value
        }
        return out
    }

    static func parameterized(_ element: AXUIElement, _ name: String, _ param: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, param, &value) == .success else { return nil }
        return value
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? { string(from: attribute(element, name)) }

    static func string(from value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if let s = value as? String { return s }
        if let a = value as? NSAttributedString { return a.string }
        return nil
    }

    static func bool(from value: CFTypeRef?) -> Bool? {
        guard let value else { return nil }
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return CFBooleanGetValue((value as! CFBoolean)) }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }

    static func bool(_ element: AXUIElement, _ name: String) -> Bool? { bool(from: attribute(element, name)) }

    static func element(from value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? { AX.element(from: attribute(element, name)) }

    static func elements(from value: CFTypeRef?) -> [AXUIElement] {
        guard let array = value as? [CFTypeRef] else { return [] }
        return array.compactMap { element(from: $0) }
    }

    static func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] { AX.elements(from: attribute(element, name)) }

    /// Converts arbitrary values (strings, numbers, booleans, dates, URLs, attributed strings) to readable text; returns nil for elements, ranges, etc.
    static func displayValue(from value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if let s = string(from: value) { return s }
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return CFBooleanGetValue((value as! CFBoolean)) ? "1" : "0" }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            return d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(format: "%.4g", d)
        }
        // Format in the local time zone (previously UTC caused an 8-hour offset for local alarm/calendar tasks in UTC+8).
        if let date = value as? Date { return localDateFormatter.string(from: date) }
        if let url = value as? URL { return url.absoluteString }
        return nil
    }

    private static let localDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func point(from value: CFTypeRef?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &p) ? p : nil
    }

    static func size(from value: CFTypeRef?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &s) ? s : nil
    }

    static func frame(position: CFTypeRef?, size: CFTypeRef?) -> Rect? {
        guard let o = AX.point(from: position), let s = AX.size(from: size) else { return nil }
        return Rect(x: Double(o.x), y: Double(o.y), w: Double(s.width), h: Double(s.height))
    }

    static func frame(_ element: AXUIElement) -> Rect? {
        let v = attributes(element, [kAXPositionAttribute, kAXSizeAttribute])
        return frame(position: v[kAXPositionAttribute], size: v[kAXSizeAttribute])
    }

    static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let list = names as? [String] else { return [] }
        return list
    }

    static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    static func pid(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    @discardableResult
    static func perform(_ element: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }

    @discardableResult
    static func set(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(element, name as CFString, value)
    }

    /// System-wide hit test: returns the topmost element at this point (skipping floating panels owned by this process).
    static func elementAt(_ point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element)
        return err == .success ? element : nil
    }
}

/// Makes AXUIElement usable as a dictionary key: the same UI element is CFEqual across screen reads, keeping its ID stable across steps.
struct ElementKey: Hashable {
    let element: AXUIElement
    static func == (a: ElementKey, b: ElementKey) -> Bool { CFEqual(a.element, b.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Collapses text onto a single line, strips control and format characters, and truncates to `limit` characters.
    func oneLine(_ limit: Int = 200) -> String {
        var out = ""
        var lastSpace = false
        for scalar in unicodeScalars {
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format {
                if scalar == "\n" || scalar == "\t" || scalar == "\r" {
                    if !lastSpace { out.append(" "); lastSpace = true }
                }
                continue
            }
            if scalar == " " || scalar == "\u{00A0}" || scalar == "\u{3000}" {
                if !lastSpace { out.append(" "); lastSpace = true }
                continue
            }
            out.unicodeScalars.append(scalar)
            lastSpace = false
        }
        out = out.trimmed
        if out.count > limit { out = String(out.prefix(limit - 1)) + "…" }
        return out
    }
}
