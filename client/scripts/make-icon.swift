// Generates the macOS app iconset: compiled with Sources/paulibot/PauliPet.swift via swiftc and invoked with an output .iconset directory.
// bin/build-app compiles and runs this script, then converts the iconset to .icns with iconutil. Reuses the client's Pauli artwork directly.
// On a 1024px canvas, the rounded plate spans 824px; each size is vector-rendered with transparent padding and a subtle drop shadow.
import AppKit

@main
enum MakeIcon {
    static func render(pixels px: Int) -> Data {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { fatalError("Failed to allocate bitmap context") }
        rep.size = NSSize(width: px, height: px)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context

        let s = CGFloat(px) / 1024
        let art = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
        let shape = NSBezierPath(roundedRect: art, xRadius: 185 * s, yRadius: 185 * s)

        // Draw the light-blue plate into a transparency layer before casting the shadow to avoid dark antialiased seam artifacts.
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
        shadow.shadowBlurRadius = 22 * s
        shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
        shadow.set()
        context.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)

        // Soft blue backdrop behind the white face, echoing Pauli's blue accent dot.
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        NSGradient(colors: [NSColor(srgbRed: 0.94, green: 0.97, blue: 1, alpha: 1),
                            NSColor(srgbRed: 0.74, green: 0.85, blue: 1, alpha: 1)])?
            .draw(in: art, angle: -90)
        NSGraphicsContext.restoreGraphicsState()
        context.cgContext.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()

        // Idle, open-eyed Pauli spanning 76% of the plate height; flip y for top-left drawing coordinates.
        let ctx = context.cgContext
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(px))
        ctx.scaleBy(x: 1, y: -1)
        var frame = PauliFrame()
        frame.size = CGSize(width: px, height: px)
        frame.scale = art.height * 0.76 / PauliArt.ground
        let top = art.midY - PauliArt.ground * frame.scale / 2
        frame.originX = art.midX
        frame.originY = top + PauliArt.faceCenter.y * frame.scale
        // Tilt head and blue accent dot 6 degrees counter-clockwise while keeping the body upright.
        frame.tilt = -Double.pi / 30
        frame.eyeRects = PauliArt.eyes
        frame.shadowX = art.midX
        frame.shadowY = top + PauliArt.ground * frame.scale + 7 * s
        frame.shadowWidth = PauliArt.face.width * frame.scale * 0.62
        frame.shadowAlpha = 0.13
        PauliRender.draw(frame, in: ctx)
        ctx.restoreGState()

        guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("Failed to encode PNG") }
        return png
    }

    static func main() throws {
        let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        let sizes: [(name: String, px: Int)] = [
            ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
            ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
            ("icon_512x512", 512), ("icon_512x512@2x", 1024),
        ]
        for (name, px) in sizes {
            try render(pixels: px).write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
        }
    }
}
