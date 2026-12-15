import AppKit
import CoreText
import SwiftUI

/// Sign-in and settings share point sizes and line heights. Icons use SF Symbols.
struct ClientTypography {
    static let pageTitle = Self(24, 31, .medium)
    static let sectionTitle = Self(18, 23, .medium)
    static let navigation = Self(16, 24, .medium)
    static let navigationSelected = Self(16, 24, .semibold)
    static let rowTitle = Self(15, 18, .medium)
    static let body = Self(14, 20)
    static let button = Self(14, 20, .medium)
    static let permission = Self(13, 19, .medium)
    static let caption = Self(12, 18)
    static let action = Self(13, 19, .medium)
    static let error = Self(13, 19)
    static let dialogTitle = Self(20, 28, .semibold)
    static let dialogBody = Self(13, 20)

    private enum Weight: Int {
        case regular = 400, medium = 500, semibold = 600

        var chinese: String {
            switch self {
            case .regular: "PingFangSC-Regular"
            case .medium: "PingFangSC-Medium"
            case .semibold: "PingFangSC-Semibold"
            }
        }
    }

    let lineHeight: CGFloat
    let nsFont: NSFont

    private init(_ size: CGFloat, _ lineHeight: CGFloat, _ weight: Weight = .regular) {
        self.lineHeight = lineHeight
        Self.registerFonts()
        nsFont = Self.face(size, weight)
    }

    /// Use signed app resources or the same source font in a local build. Register only for this process.
    static let fontURL: URL = {
        #if PAULIBOT_RELEASE_PACKAGE
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Fonts/Onest-latin.ttf")
        #else
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packaging/Fonts/Onest-latin.ttf")
        #endif
    }()

    private static let registered: Bool = {
        var error: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, &error) { return true }
        guard let reason = error?.takeRetainedValue() else { return false }
        return CFErrorGetCode(reason) == CTFontManagerError.alreadyRegistered.rawValue
    }()

    @discardableResult
    static func registerFonts() -> Bool { registered }

    /// Use Onest for Latin text and PingFang at the matching weight for Chinese.
    private static func face(_ size: CGFloat, _ weight: Weight) -> NSFont {
        let chinese = CTFontDescriptorCreateWithNameAndSize(weight.chinese as CFString, size)
        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: "Onest",
            kCTFontVariationAttribute: [0x77676874: weight.rawValue], // OpenType weight axis
            kCTFontCascadeListAttribute: [chinese],
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
    }

    var font: Font { Font(nsFont as CTFont) }
}

extension View {
    func clientText(_ style: ClientTypography) -> some View {
        let face = style.nsFont
        // SwiftUI adds lineSpacing to the natural line height. Preserve room for tall glyphs and accents.
        let naturalHeight = ceil(face.ascender - face.descender + face.leading)
        return font(Font(face as CTFont)).lineSpacing(max(0, style.lineHeight - naturalHeight))
    }
}
