import Foundation

/// Global screen coordinates (top-left origin, in points), matching the Accessibility API.
struct Rect: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }

    init(_ r: CGRect) {
        self.init(x: Double(r.origin.x), y: Double(r.origin.y), w: Double(r.width), h: Double(r.height))
    }

    var cg: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    var center: CGPoint { CGPoint(x: x + w / 2, y: y + h / 2) }
    var isEmpty: Bool { w <= 0 || h <= 0 }

    func intersects(_ other: Rect) -> Bool { cg.intersects(other.cg) }
    func intersection(_ other: Rect) -> Rect? {
        let r = cg.intersection(other.cg)
        return r.isNull || r.isEmpty ? nil : Rect(r)
    }

    /// Scales the rectangle around the screen origin by `k` (compensates for apps reporting uniformly scaled coordinates).
    func scaled(_ k: Double) -> Rect { Rect(x: x * k, y: y * k, w: w * k, h: h * k) }

    /// Rounds coordinates to 0.5 pt increments for more compact JSON.
    var rounded: Rect {
        func r(_ v: Double) -> Double { (v * 2).rounded() / 2 }
        return Rect(x: r(x), y: r(y), w: r(w), h: r(h))
    }
}

/// UI region containing an element. Determines rendering order: foreground overlays (dialogs, menus) come first.
enum Region: String, Codable {
    case dialog, sheet, menu, window, web, toolbar, menubar, popover
}

/// Kind of actionable element eligible as a target for subsequent actions.
enum Kind: String, Codable {
    case button, link, textField, textArea, searchField, checkbox, radio, tab, popup, comboBox, menuItem, menuBarItem
    case slider, stepper, row, cell, disclosure, scrollArea, image, group, colorWell, dateField, segment, other
}

struct AppInfo: Codable {
    var name: String
    var bundleId: String?
    var pid: Int32
}

struct WindowInfo: Codable {
    var title: String?
    var role: String?
    var subrole: String?
    var frame: Rect?
}

/// An interactive element with a stable ID that can be targeted by actions.
struct Actionable: Codable {
    var id: String
    var kind: Kind
    var role: String
    var name: String
    /// Source of `name`: title/description/label/text/help/placeholder/identifier/none.
    var nameFrom: String
    var value: String?
    var hint: String?
    /// Human-readable location description (e.g., inside a specific row or dialog).
    var context: String?
    var region: Region
    var frame: Rect?
    var states: [String]
    /// Supported accessibility actions (filtered to meaningful ones: AXPress/AXConfirm/AXOpen/AXPick/AXIncrement/AXDecrement/AXShowMenu).
    var actions: [String]
    var typable: Bool
    var scrollable: Bool
    var secure: Bool
    /// Link URL (for web content).
    var url: String?
    /// Reading order shared with `InfoText` to correlate controls with surrounding text.
    var order: Int
    /// Enclosing actionable element ID (e.g., a button inside a row, or an image inside a link).
    var within: String?
    /// Enclosing group ID (row, article, dialog, etc.); see `Snapshot.groups`.
    var group: String?
    /// Coordinate scale factor for apps that report coordinates scaled around the screen origin (e.g., an Electron app zoomed to 110% reports 1/1.1 of actual coordinates): actual = reported * scale (< 1 when zoomed out).
    /// `frame` is already corrected; re-read bounds and click points during execution must also multiply by this factor (see ContentScale.swift).
    var scale: Double? = nil
}

struct GroupInfo: Codable {
    var id: String
    /// Container kind (row, article, dialog, menu, toolbar, navigation, sidebar, list, group, tab group, popover, header, search, tab).
    var kind: String
    var label: String?
    var parent: String?
}

/// Non-interactive context text (unnumbered for actions, referenced with `t` IDs when cited).
struct InfoText: Codable {
    var id: String
    var text: String
    /// Text category: heading/text/value/image/title/status/ocr.
    var type: String
    var level: Int?
    var region: Region
    var frame: Rect?
    /// Texts belonging to the same group (e.g., same row or post) share a `group` ID so they can be joined on one line.
    var group: String?
    var order: Int
}

/// Text recognized from a screenshot via OCR. Clickable at its center; numbered `o1`, `o2`, ...
struct OCRText: Codable {
    var id: String
    var text: String
    var frame: Rect
    var confidence: Double
}

struct OpaqueArea: Codable {
    var frame: Rect
    var ownerId: String?
    var role: String
}

struct SnapshotStats: Codable {
    var visited: Int
    var actionable: Int
    var texts: Int
    var ms: Int
    var truncated: Bool
    var method: String
}

struct Snapshot: Codable {
    var sid: String
    var app: AppInfo
    var window: WindowInfo?
    var url: String?
    var focusedId: String?
    var focusedText: String?
    var actionables: [Actionable]
    var texts: [InfoText]
    var groups: [GroupInfo]
    var ocr: [OCRText]
    var opaque: [OpaqueArea]
    var notes: [String]
    var fingerprint: String
    var stats: SnapshotStats
    var timestamp: Double
}

struct ActResult: Codable {
    var ok: Bool
    var method: String
    var note: String?
    var app: AppInfo?
    /// Hit-test outcome for coordinate clicks: `"target"` if the click landed on the intended element, `"other"` if on something else (see ClickCheck.swift); informs the server when the UI does not change.
    var hit: String?
}
