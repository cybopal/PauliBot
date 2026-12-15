import AppKit
import Vision

// OCR tiling, upscaling, and pixel-hash tile caching.
//
// Rationale (benchmarked on synthetic UI images and real windows to improve OCR accuracy):
// 1. Uncovered bands and opaque groups do not align with text line boundaries, so tight crops can slice lines in half
//    and produce garbled text or missed lines. Expanding each core tile by a margin and filtering lines by center point
//    raised exact-match accuracy on random strips from 62-76% to 94-96%.
// 2. On 1x (non-Retina) displays where glyph height is only 10-16 px, Vision misses small text on wide windows
//    (e.g., on a 3440px window, full-image OCR found 38/68 runs and missed 27; dense 3440x1440 synthetic UI scored 1%).
//    Splitting into 600x400 tiles and upscaling 2x dropped misses on the real window to 4 and raised synthetic accuracy to 92%.
//    Upscaling the whole image directly does not help because Vision downscales large images internally.
// 3. On Retina (2x) displays (glyph height >= 20 px), skip upscaling and avoid tiling unless the area exceeds 2400x1600 px
//    (unnecessary tiling slightly hurts accuracy: 95.7% -> 93.4%, while very large 3420x2224 images benefit: 93.7% -> 95.3%).
// 4. Tiling raises a cold OCR pass to 0.7-1.6 s on 1x wide windows. Since most tiles stay unchanged between snapshots,
//    caching results by pixel content hash lets unchanged tiles reuse prior OCR in ~5 ms.
enum OCRTiles {
    // MARK: - Tiling

    struct Plan: Equatable {
        /// Maximum core tile width/height in pixels; each tile only claims text lines whose center falls inside its core rect.
        var coreW: Int
        var coreH: Int
        /// Extra margin in pixels added around each core tile during recognition so lines are not clipped at boundaries.
        var marginX: Int
        var marginY: Int
        /// Upscale multiplier applied to each cropped tile before OCR.
        var upscale: Double
        /// Split into tiles only when width > `splitW` or height > `splitH`; 0 means always split to core size.
        var splitW: Int
        var splitH: Int
    }

    /// `scale` = screenshot pixels per point. 1x non-Retina displays always tile and upscale 2x; 2x Retina displays skip upscaling and only tile very large regions.
    static func plan(scale: Double) -> Plan {
        if scale < 1.5 { return Plan(coreW: 600, coreH: 400, marginX: 100, marginY: 50, upscale: 2, splitW: 0, splitH: 0) }
        return Plan(coreW: 1000, coreH: 700, marginX: 100, marginY: 50, upscale: 1, splitW: 2400, splitH: 1600)
    }

    /// Partitions a pixel rectangle into non-overlapping core tiles covering the area, each at most `coreW` x `coreH` (single tile if below split threshold).
    static func cores(of area: CGRect, plan: Plan) -> [CGRect] {
        let w = Int(area.width), h = Int(area.height)
        guard w > 0, h > 0 else { return [] }
        let split = plan.splitW == 0 || w > plan.splitW || h > plan.splitH
        let nx = split ? max(1, (w + plan.coreW - 1) / plan.coreW) : 1
        let ny = split ? max(1, (h + plan.coreH - 1) / plan.coreH) : 1
        let cw = (w + nx - 1) / nx, ch = (h + ny - 1) / ny
        var out: [CGRect] = []
        for j in 0..<ny {
            for i in 0..<nx {
                let x = i * cw, y = j * ch
                let rw = min(cw, w - x), rh = min(ch, h - y)
                if rw > 0, rh > 0 { out.append(CGRect(x: Int(area.minX) + x, y: Int(area.minY) + y, width: rw, height: rh)) }
            }
        }
        return out
    }

    /// Expands a core tile by the plan margins, clamped to screenshot bounds.
    static func grown(_ core: CGRect, in bounds: CGRect, plan: Plan) -> CGRect {
        CGRect(x: core.minX - CGFloat(plan.marginX), y: core.minY - CGFloat(plan.marginY),
               width: core.width + 2 * CGFloat(plan.marginX), height: core.height + 2 * CGFloat(plan.marginY))
            .intersection(bounds).integral
    }

    /// Converts a window-space region (points) into screenshot pixel coordinates.
    static func pixelRect(of region: Rect, in window: Rect, imageSize: CGSize) -> CGRect {
        let sx = imageSize.width / CGFloat(window.w), sy = imageSize.height / CGFloat(window.h)
        let r = CGRect(x: CGFloat(region.x - window.x) * sx, y: CGFloat(region.y - window.y) * sy,
                       width: CGFloat(region.w) * sx, height: CGFloat(region.h) * sy)
        return r.intersection(CGRect(origin: .zero, size: imageSize)).integral
    }

    // MARK: - Pixel Hashing

    static func hashBytes(_ p: UnsafePointer<UInt8>, count: Int, seed: UInt64) -> UInt64 {
        var h = seed
        let raw = UnsafeRawPointer(p)
        let words = count / 8
        for i in 0..<words {
            h = (h ^ raw.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) &* 0x9E37_79B9_7F4A_7C15
            h ^= h >> 32
        }
        var i = words * 8
        while i < count {
            h = (h ^ UInt64(p[i])) &* 0x100_0000_01B3
            i += 1
        }
        return h
    }

    /// Computes a content hash over a pixel rectangle row by row, skipping row-padding bytes so the hash is independent of stride or image placement.
    static func hashRegion(_ base: UnsafePointer<UInt8>, bytesPerRow: Int, bytesPerPixel: Int, rect: CGRect) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        let x0 = Int(rect.minX), y0 = Int(rect.minY), w = Int(rect.width), rows = Int(rect.height)
        for row in 0..<rows {
            h = hashBytes(base + (y0 + row) * bytesPerRow + x0 * bytesPerPixel, count: w * bytesPerPixel, seed: h ^ UInt64(row))
        }
        return h
    }

    /// Zero-copy pixel view of a 32-bit screenshot for fast tile hashing. Returns `nil` for unsupported pixel formats (disabling caching for that frame).
    struct PixelSource {
        let data: CFData
        let bytesPerRow: Int
        init?(_ image: CGImage) {
            guard image.bitsPerPixel == 32, image.bitsPerComponent == 8, let data = image.dataProvider?.data,
                  CFDataGetLength(data) >= image.bytesPerRow * (image.height - 1) + image.width * 4 else { return nil }
            self.data = data
            self.bytesPerRow = image.bytesPerRow
        }
        func hash(_ rect: CGRect) -> UInt64? {
            guard let base = CFDataGetBytePtr(data) else { return nil }
            return OCRTiles.hashRegion(base, bytesPerRow: bytesPerRow, bytesPerPixel: 4, rect: rect)
        }
    }

    // MARK: - Cache

    /// Cache key combining crop pixel bounds, upscale factor, and pixel hash.
    struct TileKey: Hashable {
        var x: Int, y: Int, w: Int, h: Int
        var up: Int
        var hash: UInt64
    }

    /// A recognized text line in Vision normalized coordinates (0...1, bottom-left origin) relative to its cropped tile.
    struct CachedLine: Equatable {
        var text: String
        var box: CGRect
        var confidence: Double
    }

    /// Short-term tile OCR cache across recent snapshots. Content hashing preserves multiple states at the same location (e.g., dropdown opened and closed).
    struct TileCache {
        private struct Entry { var lines: [CachedLine]; var used: Int }
        private var entries: [TileKey: Entry] = [:]
        private(set) var frame = 0
        /// Per-snapshot hit and miss counts (for logging and selfcheck).
        private(set) var hits = 0
        private(set) var misses = 0
        static let keepFrames = 6
        static let maxEntries = 400

        mutating func lookup(_ key: TileKey) -> [CachedLine]? {
            guard var e = entries[key] else { misses += 1; return nil }
            e.used = frame
            entries[key] = e
            hits += 1
            return e.lines
        }

        mutating func store(_ key: TileKey, _ lines: [CachedLine]) { entries[key] = Entry(lines: lines, used: frame) }

        /// Advances the frame counter, evicts stale entries beyond `keepFrames` or `maxEntries`, and resets per-frame hit/miss counters.
        mutating func endFrame() {
            frame += 1
            hits = 0
            misses = 0
            entries = entries.filter { frame - $0.value.used <= Self.keepFrames }
            if entries.count > Self.maxEntries {
                let keep = entries.sorted { $0.value.used > $1.value.used }.prefix(Self.maxEntries)
                entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
        }

        var count: Int { entries.count }
    }

    // MARK: - Recognition

    /// Recognizes text in a cropped tile. Uses Vision in production; replaced with a stub in selfcheck to test tiling, claiming, and caching.
    typealias Recognizer = (_ crop: CGImage, _ upscale: Double) -> [CachedLine]

    struct Found {
        var text: String
        /// Bounding rect in global window coordinates (points).
        var rect: Rect
        var confidence: Double
    }

    struct Stats: Equatable {
        var tiles = 0
        var hits = 0
        var misses = 0
    }

    /// Runs tiled OCR across the requested point-space areas, expanding each core tile by margins and keeping lines whose center lands in the core.
    static func recognize(image: CGImage, windowFrame: Rect, areas: [Rect], cache: inout TileCache, stats: inout Stats, recognizer: Recognizer) -> [Found] {
        let size = CGSize(width: image.width, height: image.height)
        let bounds = CGRect(origin: .zero, size: size)
        let sx = size.width / CGFloat(windowFrame.w), sy = size.height / CGFloat(windowFrame.h)
        let plan = plan(scale: Double(sx))
        let pixels = PixelSource(image)
        var out: [Found] = []
        for area in areas {
            guard let region = area.intersection(windowFrame) else { continue }
            let px = pixelRect(of: region, in: windowFrame, imageSize: size)
            for core in cores(of: px, plan: plan) {
                let g = grown(core, in: bounds, plan: plan)
                guard g.width > 0, g.height > 0 else { continue }
                stats.tiles += 1
                var key: TileKey?
                if let h = pixels?.hash(g) { key = TileKey(x: Int(g.minX), y: Int(g.minY), w: Int(g.width), h: Int(g.height), up: Int(plan.upscale * 100), hash: h) }
                var lines: [CachedLine]
                if let key, let hit = cache.lookup(key) {
                    lines = hit
                    stats.hits += 1
                } else {
                    stats.misses += 1
                    guard let crop = image.cropping(to: g) else { continue }
                    lines = recognizer(crop, plan.upscale)
                    if let key { cache.store(key, lines) }
                }
                for l in lines {
                    let box = CGRect(x: g.minX + l.box.minX * g.width, y: g.minY + (1 - l.box.maxY) * g.height,
                                     width: l.box.width * g.width, height: l.box.height * g.height)
                    guard core.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
                    out.append(Found(text: l.text, rect: Rect(x: windowFrame.x + Double(box.minX / sx), y: windowFrame.y + Double(box.minY / sy),
                                                              w: Double(box.width / sx), h: Double(box.height / sy)), confidence: l.confidence))
                }
            }
        }
        return out
    }

    // MARK: - Vision

    /// Upscales a tile with CGContext high-quality interpolation (matches CoreImage Lanczos in accuracy and speed without an extra framework dependency).
    static func upscaled(_ image: CGImage, by k: Double) -> CGImage? {
        let w = Int((Double(image.width) * k).rounded()), h = Int((Double(image.height) * k).rounded())
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    static func visionRecognizer(_ crop: CGImage, _ upscale: Double) -> [CachedLine] {
        let source = upscale > 1 ? (upscaled(crop, by: upscale) ?? crop) : crop
        return Capture.recognizeText(source).map { CachedLine(text: $0.1, box: $0.0, confidence: $0.2) }
    }
}
