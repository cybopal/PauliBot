import AppKit
import Combine
import SwiftUI

/// Voice bar placement rules:
///   With an anchor (the panel): left-aligned to the anchor, separated by an 8 pt gap, matching anchor width clamped to 240...500;
///   placed below by default, flipped above if it does not fit, or pinned to the screen's bottom margin if neither fits.
///   Without an anchor: centered horizontally near the bottom of the screen at 435 pt width, 44 pt above the visible bottom edge.
/// The window is padded around the pill (44 pt left/right for shadow, 72 pt top for countdown/hints, 40 pt bottom for shadow) so the pill stays fixed in place
/// and showing/hiding top chips never moves the window. Pure AppKit coordinates (bottom-left origin), tested directly in selfcheck.
enum VoiceHudPlacement {
    struct Result: Equatable {
        var frame: NSRect
        var contentWidth: CGFloat
        var placedAbove: Bool
    }

    static func place(anchor: NSRect?, screens: [NSRect], pointer: NSPoint? = nil) -> Result {
        let usable = anchor.flatMap { a in a.width.isFinite && a.height.isFinite && a.width >= 2 && a.height >= 2 && a.origin.x.isFinite && a.origin.y.isFinite ? a : nil }
        if let a = usable, let screen = screens.max(by: { overlap($0, a) < overlap($1, a) }), overlap(screen, a) > 0 {
            let width = min(max(a.width, HudMetrics.minWidth), HudMetrics.maxWidth)
            let lowest = screen.minX + HudMetrics.screenMargin
            let highest = max(screen.maxX - width - HudMetrics.screenMargin, lowest)
            let left = min(max(a.minX, lowest), highest)
            let belowTop = a.minY - HudMetrics.gap                       // Pill top Y when placed below the anchor
            var top = belowTop
            var above = false
            if belowTop - HudMetrics.cardHeight < screen.minY + HudMetrics.screenMargin {
                let aboveTop = a.maxY + HudMetrics.gap + HudMetrics.cardHeight
                if aboveTop <= screen.maxY - HudMetrics.screenMargin {
                    top = aboveTop
                    above = true
                } else {
                    top = screen.minY + HudMetrics.screenMargin + HudMetrics.cardHeight   // Neither fits: pin to bottom margin
                }
            }
            return Result(frame: frame(left: left, contentTop: top, width: width), contentWidth: width, placedAbove: above)
        }
        let screen = screens.first(where: { s in pointer.map { s.contains($0) } ?? false }) ?? screens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = HudMetrics.fallbackWidth
        let canvasW = HudMetrics.canvasWidth(width)
        let x = canvasW >= screen.width ? screen.minX : screen.midX - canvasW / 2
        let y = screen.minY + HudMetrics.fallbackBottomMargin
        return Result(frame: NSRect(x: x, y: y, width: canvasW, height: HudMetrics.canvasHeight), contentWidth: width, placedAbove: false)
    }

    private static func frame(left: CGFloat, contentTop: CGFloat, width: CGFloat) -> NSRect {
        let maxY = contentTop + HudMetrics.insetTop
        return NSRect(x: left - HudMetrics.insetX, y: maxY - HudMetrics.canvasHeight, width: HudMetrics.canvasWidth(width), height: HudMetrics.canvasHeight)
    }

    private static func overlap(_ a: NSRect, _ b: NSRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }
}

/// Voice bar window: non-activating, never steals keyboard focus, excluded from screen reading, and ordered one level above the panel.
@MainActor
final class VoiceHudWindow {
    private final class HudPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class HostingView: NSHostingView<VoiceHudView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private let panel: HudPanel
    private let hosting: HostingView
    private let model: VoiceHudModel
    private var sub: AnyCancellable?
    private var handlers: (finish: () -> Void, dismiss: () -> Void, hold: (Bool) -> Void, action: (VoiceNotice.Target) -> Void)
    private(set) var contentWidth = HudMetrics.fallbackWidth

    /// Anchor (panel frame) and visible screen frames; injectable for tests.
    var anchor: () -> NSRect? = { nil }
    var screens: () -> [NSRect] = { NSScreen.screens.map(\.visibleFrame) }
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }

    var windowNumber: Int { panel.windowNumber }
    var frame: NSRect { panel.frame }
    var isVisible: Bool { panel.isVisible }

    init(model: VoiceHudModel, finish: @escaping () -> Void, dismiss: @escaping () -> Void,
         noticeHold: @escaping (Bool) -> Void, noticeAction: @escaping (VoiceNotice.Target) -> Void) {
        self.model = model
        handlers = (finish, dismiss, noticeHold, noticeAction)
        panel = HudPanel(contentRect: NSRect(x: 0, y: 0, width: HudMetrics.canvasWidth(HudMetrics.fallbackWidth), height: HudMetrics.canvasHeight),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false   // View draws its own outer shadow
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)   // Panel sits at +2
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.setAccessibilityElement(false)   // Excluded from screen reading
        hosting = HostingView(rootView: VoiceHudView(model: model, contentWidth: HudMetrics.fallbackWidth))
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: panel.frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        sub = model.$phase.removeDuplicates().sink { [weak self] phase in
            MainActor.assumeIsolated { self?.phaseChanged(phase) }
        }
    }

    private func phaseChanged(_ phase: VoiceHudModel.Phase) {
        if phase == .hidden {
            panel.orderOut(nil)
        } else if !panel.isVisible {
            present()
        }
    }

    /// Computes position from the current anchor and shows the HUD. Position stays fixed for the rest of the round.
    func present() {
        let placed = VoiceHudPlacement.place(anchor: anchor(), screens: screens(), pointer: pointer())
        contentWidth = placed.contentWidth
        model.visibleBars = HudMetrics.visibleBars(placed.contentWidth)
        hosting.rootView = VoiceHudView(model: model, contentWidth: placed.contentWidth,
                                        onFinish: handlers.finish, onDismiss: handlers.dismiss,
                                        onNoticeHold: handlers.hold, onNoticeAction: handlers.action)
        panel.setFrame(placed.frame, display: false)
        panel.orderFrontRegardless()
    }

    func tearDown() {
        sub?.cancel()
        panel.orderOut(nil)
    }
}
