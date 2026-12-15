import AppKit

/// Guide the user through System Settings. AppModel verifies access independently of the drag result.
@MainActor
final class PermissionGuide {
    private(set) var pane: PrivacyPane?
    var onRecheck: (() -> Void)?
    private var panel: NSPanel?
    private var tracking: Task<Void, Never>?

    func present(_ pane: PrivacyPane) {
        dismiss()
        guard Launch.inBundle, !Launch.isTranslocated(), let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        self.pane = pane
        let card = PermissionCard(pane: pane, guide: self)
        let panel = NSPanel(contentRect: card.bounds, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = card
        panel.title = card.title.stringValue
        self.panel = panel

        // On cold start, use the current display until the System Settings window appears.
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: max(visible.minX, visible.maxX - panel.frame.width - 24),
                                     y: max(visible.minY, (visible.midY - panel.frame.height / 2).rounded())))
        panel.orderFrontRegardless()
        tracking = Task { [weak self] in
            var deadline = ContinuousClock.now + .seconds(10)
            while !Task.isCancelled, let panel = self?.panel {
                if let app = NSWorkspace.shared.frontmostApplication,
                   app.bundleIdentifier == "com.apple.systempreferences",
                   let frame = Self.settingsFrame(pid: app.processIdentifier) {
                    deadline = .now + .seconds(1)
                    self?.attach(to: frame, panel: panel)
                } else if ContinuousClock.now >= deadline {
                    self?.dismiss()
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func dismiss() {
        tracking?.cancel()
        tracking = nil
        panel?.orderOut(nil)
        panel = nil
        pane = nil
    }

    /// Read only the System Settings window geometry, without relying on Accessibility access or a window title.
    private static func settingsFrame(pid: pid_t) -> NSRect? {
        guard let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        var largest: NSRect?
        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty else { continue }
            // Ignore transient dialogs. Core Graphics uses the top left of the primary screen as its origin.
            if let largest, largest.width * largest.height >= rect.width * rect.height { continue }
            largest = NSRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        return largest
    }

    private func attach(to frame: NSRect, panel: NSPanel) {
        func area(_ screen: NSScreen) -> CGFloat {
            let overlap = screen.frame.intersection(frame)
            return overlap.width * overlap.height
        }
        guard let screen = NSScreen.screens.max(by: { area($0) < area($1) }),
              let card = panel.contentView as? PermissionCard, !card.badge.dragging else { return }
        let position = Self.placement(for: frame, in: screen.visibleFrame, panelSize: panel.frame.size)
        card.pointRight(position.pointsRight)
        if panel.frame.origin != position.origin { panel.setFrameOrigin(position.origin) }
    }

    /// AppKit screen coordinates may be negative on secondary displays.
    nonisolated static func placement(for settings: NSRect, in visible: NSRect, panelSize: NSSize)
        -> (origin: NSPoint, pointsRight: Bool) {
        let left = settings.minX - visible.minX
        let right = visible.maxX - settings.maxX
        let gap: CGFloat = 10
        let onLeft = left >= panelSize.width + gap || left >= right
        let x = onLeft ? settings.minX - panelSize.width - gap : settings.maxX + gap
        let y = settings.midY - panelSize.height / 2
        return (NSPoint(x: max(visible.minX, min(x.rounded(), visible.maxX - panelSize.width)),
                        y: max(visible.minY, min(y.rounded(), visible.maxY - panelSize.height))), onLeft)
    }
}

@MainActor
private final class PermissionCard: NSVisualEffectView {
    weak var guide: PermissionGuide?
    let title = NSTextField(labelWithString: "")
    let badge = PermissionDragSource(frame: .zero)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let content = NSView(frame: NSRect(x: 12, y: 0, width: 288, height: 230))
    private var pointsRight: Bool?

    init(pane: PrivacyPane, guide: PermissionGuide) {
        self.guide = guide
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 230))
        material = .popover
        blendingMode = .behindWindow
        state = .active
        addSubview(content)
        pointRight(false)

        let close = L("permissions.guide.close")
        let closeButton = NSButton(title: "×", target: self, action: #selector(dismiss))
        closeButton.font = .systemFont(ofSize: 17, weight: .medium)
        closeButton.frame = NSRect(x: 10, y: 192, width: 28, height: 28)
        closeButton.isBordered = false
        closeButton.setAccessibilityLabel(close)
        closeButton.toolTip = close
        content.addSubview(closeButton)

        title.stringValue = pane == .accessibility
            ? L("settings.permissions.accessibility")
            : L("settings.permissions.screen_recording")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.frame = NSRect(x: 42, y: 194, width: 234, height: 23)
        content.addSubview(title)

        badge.frame = NSRect(x: 20, y: 110, width: 248, height: 72)
        badge.onHint = { [weak self] text in self?.hint.stringValue = text }
        content.addSubview(badge)

        hint.frame = NSRect(x: 16, y: 48, width: 256, height: 54)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center
        hint.stringValue = badge.instruction
        content.addSubview(hint)

        let check = NSButton(title: PermissionText.recheck, target: self, action: #selector(recheck))
        check.frame = NSRect(x: 16, y: 12, width: 256, height: 32)
        check.bezelStyle = .rounded
        content.addSubview(check)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    @objc private func dismiss() { guide?.dismiss() }

    @objc private func recheck() {
        hint.stringValue = L("permissions.guide.verify_switch", Launch.appDisplayName)
        guide?.onRecheck?()
    }

    func pointRight(_ right: Bool) {
        guard pointsRight != right else { return }
        pointsRight = right
        content.setFrameOrigin(NSPoint(x: right ? 0 : 12, y: 0))
        let frame = content.frame
        maskImage = NSImage(size: bounds.size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: frame, xRadius: 16, yRadius: 16).fill()
            let arrow = NSBezierPath()
            let base = right ? frame.maxX - 1 : frame.minX + 1
            arrow.move(to: NSPoint(x: base, y: rect.midY - 12))
            arrow.line(to: NSPoint(x: right ? rect.maxX : rect.minX, y: rect.midY))
            arrow.line(to: NSPoint(x: base, y: rect.midY + 12))
            arrow.close()
            arrow.fill()
            return true
        }
    }
}

/// Allow dragging the entire row on the first click without taking focus from System Settings.
@MainActor
private final class PermissionDragSource: NSView, NSDraggingSource {
    private(set) var dragging = false
    var onHint: ((String) -> Void)?
    private let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    var instruction: String {
        return L("permissions.guide.drag_hint", Launch.appDisplayName)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        toolTip = Launch.appDisplayName
        setAccessibilityLabel(Launch.appDisplayName)
        setAccessibilityHelp(instruction)
        let reveal = L("settings.permissions.show_in_finder")
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: reveal) {
            Launch.revealInFinder()
            return true
        }])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: dragging ? .closedHand : .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard !dragging else { return }
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL.standardizedFileURL as NSURL)
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: point.x - 32, y: point.y - 32, width: 64, height: 64), contents: icon)
        dragging = true
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        onHint?(L("permissions.guide.drop_it_in_the_list"))
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        dragging = false
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        onHint?(operation.isEmpty ? instruction :
            L("permissions.guide.enable_switch", Launch.appDisplayName))
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.controlBackgroundColor.withAlphaComponent(dragging ? 0.45 : 0.8).setFill()
        path.fill()
        (dragging ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.stroke()
        icon.draw(in: NSRect(x: 14, y: 12, width: 48, height: 48))
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let label = NSRect(x: 74, y: 26, width: max(0, bounds.width - 120), height: 20)
        Launch.appDisplayName.draw(in: label, withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
        NSImage(systemSymbolName: "hand.draw", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.secondaryLabelColor]))?
            .draw(in: NSRect(x: bounds.width - 38, y: 25, width: 22, height: 22))
    }
}
