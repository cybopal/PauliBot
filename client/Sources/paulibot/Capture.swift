import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

struct ShotOptions: Decodable {
    /// Capture scope: `window` (target window), `screen` (display containing target window), or `element` (crop around an element).
    var scope: String?
    var id: String?
    /// Require the shot to match this PID: must match the latest screen snapshot's app, otherwise refuse (see `shot`).
    var pid: Int32?
    var maxEdge: Int?
    /// Actionable element IDs to overlay as set-of-marks annotations for visual grounding.
    var marks: [String]?
    var quality: Double?
    /// Screen-space sub-region (global coordinates, pt) to crop at native resolution for close inspection or pre-click verification.
    /// Intersected with the captured window (or screen).
    var region: Rect?
    /// Minimum long-edge output dimension in pixels (upscales small crops up to 3x); applies only to `region` and `element` crops.
    var minEdge: Int?
    /// Maximum total pixel budget (width * height) so downstream vision endpoints do not silently downscale and shift coordinates.
    var maxPixels: Int?
    /// Screen-space boxes (pt) to outline in red (e.g., to verify a target box or number multiple text matches for disambiguation).
    var outlines: [OutlineBox]?
}

struct OutlineBox: Codable {
    var rect: Rect
    var label: String?
}

struct ShotResult: Codable {
    var path: String
    var width: Int
    var height: Int
    /// Global screen region covered by the screenshot (pt).
    var frame: Rect
    var marked: Int
    var ms: Int
}

/// Screen capture and OCR. Window captures target only the specified app window (unoccluded and excluding this app's floating panels).
/// ScreenCaptureKit calls can hang indefinitely when the capture daemon disconnects (e.g., during screen lock), so every call is bounded by a timeout.
final class ResultBox<T>: @unchecked Sendable { var value: T? }

final class Capture {
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }
    static let timeout: Double = 3
    private var counter = 0
    /// Screenshots live in the temporary directory; purge files older than 24 h on startup since they may contain private content.
    private let dir: URL = {
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("paulibot-shots", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        let dayAgo = Date().addingTimeInterval(-86400)
        for f in (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where f.lastPathComponent.hasPrefix("shot-") {
            if let m = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m < dayAgo {
                try? fm.removeItem(at: f)
            }
        }
        return d
    }()

    // MARK: - Screenshots

    /// Synchronously awaits an async task on a worker thread for up to `seconds`.
    private func wait<T>(_ seconds: Double, _ work: @escaping () async -> T?) -> T? {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached {
            box.value = await work()
            sem.signal()
        }
        return sem.wait(timeout: .now() + seconds) == .success ? box.value : nil
    }

    /// Checks whether a PID-scoped capture request matches the latest snapshot (same PID and has a window). Unrestricted when `pid` is nil. Pure function.
    static func matchesRequest(pid: Int32?, snapshotPid: Int32, hasWindow: Bool) -> Bool {
        guard let pid else { return true }
        return pid == snapshotPid && hasWindow
    }

    func windowImage(pid: pid_t, frame: Rect) -> CGImage? {
        wait(Self.timeout) {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
            let target = frame.cg
            let candidates = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
            guard let window = candidates.max(by: { Self.overlap($0.frame, target) < Self.overlap($1.frame, target) }),
                  Self.overlap(window.frame, target) > 0.5 else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
    }

    /// Captures the full display containing `rect` (excluding floating windows owned by this process).
    func screenImage(containing rect: Rect?) -> (CGImage, Rect)? {
        wait(Self.timeout) {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
            let screens = Apps.screenFrames()
            var index = 0
            // Pick the display with the largest intersection with `rect`.
            let overlap = { (i: Int, r: Rect) -> Double in
                guard let o = screens[i].intersection(r) else { return 0 }
                return o.w * o.h
            }
            if let rect, let best = screens.indices.max(by: { overlap($0, rect) < overlap($1, rect) }),
               screens[best].intersects(rect) { index = best }
            guard index < content.displays.count else { return nil }
            let display = content.displays.sorted { a, b in
                // Sort by global (x, y) to match NSScreen ordering.
                (a.frame.minX, a.frame.minY) < (b.frame.minX, b.frame.minY)
            }.first { d in
                let s = screens[index]
                return abs(Double(d.frame.minX) - s.x) < 2 && abs(Double(d.frame.width) - s.w) < 2
            } ?? content.displays[0]
            let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(CGFloat(display.width) * scale)
            config.height = Int(CGFloat(display.height) * scale)
            config.showsCursor = false
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
            return (image, Rect(display.frame))
        }
    }

    func shot(_ o: ShotOptions, snapshot: Snapshot?, registry: Registry) -> ShotResult? {
        let started = Date()
        guard let snap = snapshot else { return nil }
        // When a PID is requested, capture only if the latest snapshot was for that same PID with a window —
        // otherwise we could shoot another app's window or fall back to full-screen unintentionally (2026-11-12).
        if !Self.matchesRequest(pid: o.pid, snapshotPid: snap.app.pid, hasWindow: snap.window?.frame != nil) { return nil }
        var image: CGImage?
        var frame: Rect?
        let scope = o.scope ?? "window"
        // Open menus and popovers live in separate windows and would be missing from a single-window capture;
        // capture the display instead and crop to the union of the window and overlays.
        let overlays = snap.actionables.filter { $0.region == .menu || $0.region == .popover }.compactMap(\.frame)
        // Prefer the display containing the menu/popover when the window spans multiple displays.
        if scope != "screen", let wf = snap.window?.frame, !overlays.isEmpty,
           let (img, f) = screenImage(containing: Rect(overlays.reduce(overlays[0].cg) { $0.union($1.cg) })) {
            let want = overlays.reduce(wf.cg) { $0.union($1.cg) }
            if let region = Rect(want).intersection(f),
               let c = img.cropping(to: pixelRect(of: region, in: f, imageSize: CGSize(width: img.width, height: img.height))) {
                image = c; frame = region
            } else {
                image = img; frame = f
            }
        } else if scope == "screen" || snap.window?.frame == nil {
            if let (img, f) = screenImage(containing: snap.window?.frame) { image = img; frame = f }
        } else if let wf = snap.window?.frame {
            image = windowImage(pid: snap.app.pid, frame: wf)
            frame = wf
            if image == nil, let (img, f) = screenImage(containing: wf) { image = img; frame = f }
        }
        guard var img = image, var covered = frame else { return nil }
        var cropped = false
        // `element`: crop centered on the target element (at least 600x400 pt).
        if scope == "element", let id = o.id, let a = registry.actionable(id), let ef = a.frame {
            let w = max(600, ef.w + 200), h = max(400, ef.h + 200)
            let region = Rect(x: ef.center.x - w / 2, y: ef.center.y - h / 2, w: w, h: h)
            if let g = Self.cropGeometry(region: region, covered: covered, imageSize: CGSize(width: img.width, height: img.height)),
               let c = img.cropping(to: g.px) { img = c; covered = g.covered; cropped = true }
        }
        // `region`: crop to the requested screen rect; fail instead of returning the full image if disjoint.
        if let region = o.region {
            guard let g = Self.cropGeometry(region: region, covered: covered, imageSize: CGSize(width: img.width, height: img.height)),
                  let c = img.cropping(to: g.px) else { return nil }
            img = c; covered = g.covered; cropped = true
        }
        let marks = (o.marks ?? []).compactMap { id -> (String, Rect, Kind)? in
            guard let a = registry.actionable(id), let f = a.frame, f.intersects(covered) else { return nil }
            return (id, f, a.kind)
        }
        let scale = Self.outputScale(width: img.width, height: img.height, maxEdge: o.maxEdge ?? 1600,
                                     minEdge: cropped ? o.minEdge : nil, maxPixels: o.maxPixels)
        let outW = max(1, Int((CGFloat(img.width) * scale).rounded())), outH = max(1, Int((CGFloat(img.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        if !marks.isEmpty {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(outH))
            ctx.scaleBy(x: 1, y: -1)
            let gc = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            let k = CGFloat(outW) / CGFloat(covered.w)
            for (id, f, kind) in marks {
                let r = CGRect(x: (f.x - covered.x) * k, y: (f.y - covered.y) * k, width: f.w * k, height: f.h * k)
                let color: NSColor = kind == .link ? .systemBlue : (Reader.isTypable(kind) ? .systemGreen : .systemRed)
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(1.5)
                ctx.stroke(r)
                let label = NSAttributedString(string: id, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: max(10, min(14, 11 * k)), weight: .bold),
                    .foregroundColor: NSColor.white,
                ])
                let size = label.size()
                let bg = CGRect(x: r.minX, y: max(0, r.minY - size.height), width: size.width + 4, height: size.height)
                ctx.setFillColor(color.withAlphaComponent(0.85).cgColor)
                ctx.fill(bg)
                label.draw(at: CGPoint(x: bg.minX + 2, y: bg.minY))
            }
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
        }
        if let boxes = o.outlines, !boxes.isEmpty {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(outH))
            ctx.scaleBy(x: 1, y: -1)
            let gc = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            for b in boxes {
                let r = Self.outlineRect(b.rect, covered: covered, outW: outW, outH: outH)
                ctx.setStrokeColor(NSColor.systemRed.cgColor)
                ctx.setLineWidth(3)
                ctx.stroke(r)
                guard let text = b.label, !text.isEmpty else { continue }
                let label = NSAttributedString(string: text, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 16, weight: .bold), .foregroundColor: NSColor.white,
                ])
                let size = label.size()
                let bg = CGRect(x: r.minX, y: max(0, r.minY - size.height - 2), width: size.width + 6, height: size.height + 2)
                ctx.setFillColor(NSColor.systemRed.cgColor)
                ctx.fill(bg)
                label.draw(at: CGPoint(x: bg.minX + 3, y: bg.minY + 1))
            }
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
        }
        guard let out = ctx.makeImage() else { return nil }
        counter += 1
        let url = dir.appendingPathComponent("shot-\(ProcessInfo.processInfo.processIdentifier)-\(counter).jpg")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: o.quality ?? 0.75] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        // Preserve 0.01 pt precision on `frame`: on upscaled crops, rounding to 0.5 pt shifts coordinate mapping by 1-2 px.
        let exact = Rect(x: (covered.x * 100).rounded() / 100, y: (covered.y * 100).rounded() / 100,
                         w: (covered.w * 100).rounded() / 100, h: (covered.h * 100).rounded() / 100)
        return ShotResult(path: url.path, width: outW, height: outH, frame: exact, marked: marks.count,
                          ms: Int(Date().timeIntervalSince(started) * 1000))
    }

    /// Crops `region` (pt) out of a captured image covering `covered` (pt), recomputing the exact covered rect
    /// from the integer-snapped pixel rect so coordinate mapping stays pixel-accurate. Returns nil if disjoint.
    static func cropGeometry(region: Rect, covered: Rect, imageSize: CGSize) -> (px: CGRect, covered: Rect)? {
        guard covered.w > 0, covered.h > 0, let r = region.intersection(covered) else { return nil }
        let px = OCRTiles.pixelRect(of: r, in: covered, imageSize: imageSize)
        guard !px.isNull, px.width >= 1, px.height >= 1 else { return nil }
        let sx = Double(imageSize.width) / covered.w, sy = Double(imageSize.height) / covered.h
        return (px, Rect(x: covered.x + Double(px.minX) / sx, y: covered.y + Double(px.minY) / sy,
                         w: Double(px.width) / sx, h: Double(px.height) / sy))
    }

    /// Maps a screen-space box (pt) into output image pixels (top-left origin), expanding to at least 12x12 px with 3 px outer padding.
    static func outlineRect(_ rect: Rect, covered: Rect, outW: Int, outH: Int) -> CGRect {
        let kx = CGFloat(outW) / CGFloat(covered.w), ky = CGFloat(outH) / CGFloat(covered.h)
        var r = CGRect(x: CGFloat(rect.x - covered.x) * kx, y: CGFloat(rect.y - covered.y) * ky, width: CGFloat(rect.w) * kx, height: CGFloat(rect.h) * ky)
        if r.width < 12 { r = r.insetBy(dx: (r.width - 12) / 2, dy: 0) }
        if r.height < 12 { r = r.insetBy(dx: 0, dy: (r.height - 12) / 2) }
        return r.insetBy(dx: -3, dy: -3)
    }

    /// Computes output image scale: caps long edge at `maxEdge`, optionally upscales to `minEdge` (up to 3x), and respects `maxPixels`.
    static func outputScale(width: Int, height: Int, maxEdge: Int, minEdge: Int?, maxPixels: Int?) -> CGFloat {
        let long = CGFloat(max(width, height, 1))
        var s = min(1, CGFloat(maxEdge) / long)
        if let m = minEdge, CGFloat(m) > long { s = min(3, CGFloat(m) / long, CGFloat(maxEdge) / long) }
        if let p = maxPixels, p > 0 { s = min(s, sqrt(CGFloat(p) / CGFloat(max(1, width * height)))) }
        return s
    }

    // MARK: - OCR

    private var ocrCounter = 0

    /// Maximum wait time (seconds) for OCR. On the first run after rebuilding/repackaging, macOS compiles Vision
    /// models on the Neural Engine (observed 11-33 s), blocking the call. Rather than stalling a screen read,
    /// time out and omit OCR text while compilation finishes in the background so subsequent reads are fast.
    static let ocrTimeout: Double = 5
    /// Dedicated serial queue for OCR so queued requests do not pile up in parallel while a first-run compilation is underway.
    private let ocrQueue = DispatchQueue(label: "com.cybopal.paulibot.ocr", qos: .userInitiated)

    /// Captures the target window and runs OCR across `areas`, returning lines in reading order labeled `o1...`.
    /// Returns nil on timeout (`ocrTimeout`) or an empty array if the window could not be captured.
    func recognize(pid: pid_t, windowFrame: Rect, areas: [Rect]) -> [OCRText]? {
        guard let image = windowImage(pid: pid, frame: windowFrame) else { return [] }
        return Self.bounded(on: ocrQueue, seconds: Self.ocrTimeout) { [self] in
            recognizeAreas(image: image, windowFrame: windowFrame, areas: areas)
        }
    }

    /// Runs `work` on `queue` waiting at most `seconds`, returning nil on timeout. Does not cancel an already-running job
    /// (nor spawn duplicates), and skips queued jobs that have already been abandoned by a timed-out caller.
    static func bounded<T>(on queue: DispatchQueue, seconds: Double, _ work: @escaping () -> T) -> T? {
        let box = ResultBox<T>()
        let abandoned = AbandonFlag()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            if abandoned.isSet { return }
            box.value = work()
            done.signal()
        }
        if done.wait(timeout: .now() + seconds) == .success { return box.value }
        abandoned.set()
        return nil
    }

    final class AbandonFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    /// Runs a small OCR job in the background at startup so first-run Vision model compilation completes before the user's
    /// first task. Once compiled, the OS caches the model and subsequent full-window OCR takes ~90 ms.
    func warmUp() {
        ocrQueue.async {
            let started = Date()
            guard let image = Self.warmUpImage() else { return }
            _ = Self.recognizeText(image)
            FileHandle.standardError.write("[paulibot] OCR warm-up finished in \(Int(Date().timeIntervalSince(started) * 1000)) ms\n".data(using: .utf8)!)
        }
    }

    /// Generates a small white-on-black-text warm-up image containing both Chinese and English glyphs so both recognition models warm up.
    static func warmUpImage() -> CGImage? {
        let width = 300, height = 80
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 28, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "搜索 Hello", attributes: attributes))
        ctx.textPosition = CGPoint(x: 20, y: 28)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    /// Per-tile OCR cache (OCRTiles.swift): unchanged UI tiles reuse results from the previous frame.
    private var tileCache = OCRTiles.TileCache()
    /// Tile count and cache-hit stats from the most recent OCR run (for logging and self-checks).
    private(set) var lastOCR = OCRTiles.Stats()

    /// Runs tiled OCR over `areas` (tiling, upscaling, and caching live in OCRTiles.swift), returning reading-order lines labeled `o1...`.
    func recognizeAreas(image: CGImage, windowFrame: Rect, areas: [Rect], recognizer: OCRTiles.Recognizer = OCRTiles.visionRecognizer) -> [OCRText] {
        let started = Date()
        var stats = OCRTiles.Stats()
        let found = OCRTiles.recognize(image: image, windowFrame: windowFrame, areas: areas, cache: &tileCache, stats: &stats, recognizer: recognizer)
        tileCache.endFrame()
        lastOCR = stats
        Reader.trace("OCR \(stats.tiles) tiles (\(stats.hits) cached) \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        var lines: [(String, Rect, Double)] = []
        for f in found {
            // Deduplicate identical text recognized across adjacent or overlapping areas.
            if lines.contains(where: { $0.0 == f.text && abs($0.1.center.x - f.rect.center.x) < 6 && abs($0.1.center.y - f.rect.center.y) < 6 }) { continue }
            lines.append((f.text, f.rect, f.confidence))
        }
        lines.sort { abs($0.1.y - $1.1.y) < 6 ? $0.1.x < $1.1.x : $0.1.y < $1.1.y }
        return lines.prefix(200).enumerated().map { i, l in
            OCRText(id: "o\(i + 1)", text: l.0, frame: l.1.rounded, confidence: (l.2 * 100).rounded() / 100)
        }
    }

    static func recognizeText(_ image: CGImage) -> [(CGRect, String, Double)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return [] }
        return (request.results ?? []).compactMap { o in
            guard let c = o.topCandidates(1).first, c.confidence >= 0.3 else { return nil }
            let t = c.string.trimmed
            return t.isEmpty ? nil : (o.boundingBox, t, Double(c.confidence))
        }
    }

    func pixelRect(of region: Rect, in window: Rect, imageSize: CGSize) -> CGRect {
        OCRTiles.pixelRect(of: region, in: window, imageSize: imageSize)
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull, a.width > 0, b.width > 0 else { return 0 }
        let union = a.width * a.height + b.width * b.height - i.width * i.height
        return i.width * i.height / union
    }
}
