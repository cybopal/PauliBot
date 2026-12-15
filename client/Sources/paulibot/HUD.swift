import AppKit

struct HUDState: Decodable {
    var visible: Bool?
    /// Top line: current status heading / step label.
    var title: String?
    /// running / thinking / waiting_user / done / failed / idle
    var mode: String?
    /// Current sub-goal.
    var goal: String?
    /// Current step description.
    var detail: String?
    /// Shows the "Done, Continue" button when waiting for the user.
    var showContinue: Bool?
}

/// Compact floating overlay in the top-right corner: non-activating and excluded from Accessibility
/// (belongs to our own process while screen reading inspects only the target app).
/// Also manages click visual effects (target box + tap ripples) and the global stop shortcut (⌥X).
final class HUD {
    var onEvent: ((String, [String: Any]) -> Void)?
    private var panel: NSPanel?
    private var titleLabel: NSTextField!
    private var goalLabel: NSTextField!
    private var detailLabel: NSTextField!
    private var stopButton: NSButton!
    private var continueButton: NSButton!
    private var dot: NSView!
    /// Active click-effect overlay windows (removed once their animations complete).
    private var effects: [NSWindow] = []
    private var monitor: Any?
    private var enabled = true

    /// Panel-app mode: status renders in the main companion UI, so HUD only provides click effects while the panel registers the stop hotkey.
    var embedded = false

    func setUp(enabled: Bool) {
        self.enabled = enabled
        if embedded { return }
        DispatchQueue.main.async { [self] in
            installHotkey()
            if enabled { buildPanel() }
        }
    }

    // MARK: - Floating Panel

    private final class FirstMouseButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private func label(_ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.maximumNumberOfLines = 2
        l.cell?.wraps = true
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    private func buildPanel() {
        guard panel == nil, let screen = NSScreen.screens.first else { return }
        let width: CGFloat = 380, height: CGFloat = 128
        let frame = NSRect(x: screen.visibleFrame.maxX - width - 14, y: screen.visibleFrame.maxY - height - 10,
                           width: width, height: height)
        let p = Panel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isMovableByWindowBackground = true
        p.setAccessibilityElement(false)

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        p.contentView = effect

        dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = NSColor.systemGray.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        titleLabel = label(13, .semibold, .labelColor)
        titleLabel.maximumNumberOfLines = 1
        goalLabel = label(12, .regular, .secondaryLabelColor)
        detailLabel = label(12, .medium, .labelColor)
        stopButton = FirstMouseButton(title: L("common.stop"), target: self, action: #selector(stopPressed))
        stopButton.bezelStyle = .rounded
        stopButton.controlSize = .small
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        continueButton = FirstMouseButton(title: L("hud.action.done_continue"), target: self, action: #selector(continuePressed))
        continueButton.bezelStyle = .rounded
        continueButton.controlSize = .small
        continueButton.keyEquivalent = ""
        continueButton.translatesAutoresizingMaskIntoConstraints = false
        continueButton.isHidden = true
        for v in [dot!, titleLabel!, goalLabel!, detailLabel!, stopButton!, continueButton!] { effect.addSubview(v) }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            dot.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 10), dot.heightAnchor.constraint(equalToConstant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            titleLabel.topAnchor.constraint(equalTo: effect.topAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            goalLabel.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            goalLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            goalLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            detailLabel.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            detailLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            detailLabel.topAnchor.constraint(equalTo: goalLabel.bottomAnchor, constant: 3),
            stopButton.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            stopButton.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -10),
            continueButton.trailingAnchor.constraint(equalTo: stopButton.leadingAnchor, constant: -8),
            continueButton.bottomAnchor.constraint(equalTo: stopButton.bottomAnchor),
        ])
        titleLabel.stringValue = L("hud.status.ready")
        goalLabel.stringValue = L("hud.detail.terminal_hint")
        panel = p
        p.orderFrontRegardless()
    }

    /// Screen-coordinate frames (global top-left origin) of visible HUD buttons for automated real-mouse tests.
    func buttonFrames() -> [String: Rect] {
        var out: [String: Rect] = [:]
        DispatchQueue.main.sync {
            guard let panel, let primary = NSScreen.screens.first else { return }
            for (name, b) in [("stop", stopButton!), ("continue", continueButton!)] where !b.isHidden {
                let r = panel.convertToScreen(b.convert(b.bounds, to: nil))
                out[name] = Rect(x: Double(r.minX), y: Double(primary.frame.height - r.maxY), w: Double(r.width), h: Double(r.height))
            }
        }
        return out
    }

    @objc private func stopPressed() { onEvent?("stop", ["source": "hud"]) }
    @objc private func continuePressed() { onEvent?("continue", ["source": "hud"]) }

    func update(_ s: HUDState) {
        if embedded { return }
        DispatchQueue.main.async { [self] in
            guard enabled else { return }
            if panel == nil { buildPanel() }
            guard let panel else { return }
            if s.visible == false { panel.orderOut(nil); return }
            if let t = s.title { titleLabel.stringValue = t }
            if let g = s.goal { goalLabel.stringValue = g }
            if let d = s.detail { detailLabel.stringValue = d }
            if let show = s.showContinue { continueButton.isHidden = !show }
            let color: NSColor
            switch s.mode ?? "" {
            case "running": color = .systemGreen
            case "thinking": color = .systemPurple
            case "waiting_user": color = .systemBlue
            case "done": color = .systemTeal
            case "failed": color = .systemRed
            default: color = .systemGray
            }
            dot.layer?.backgroundColor = color.cgColor
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    // MARK: - Click Effects (shrinking orange target frame + expanding tap ripples)

    /// When Reduce Motion is enabled, fade only without scaling.
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Creates a one-shot transparent overlay window per effect so rapid clicks do not cancel each other.
    /// Ignores mouse events (clicks and Accessibility hit tests pass through), excluded from screenshots and screen reading,
    /// and ordered above popup menus so menu-item clicks stay visible.
    private func effectWindow(_ frame: NSRect) -> NSWindow {
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        w.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        w.setAccessibilityElement(false)
        let v = NSView(frame: NSRect(origin: .zero, size: frame.size))
        v.wantsLayer = true
        w.contentView = v
        return w
    }

    private func play(_ w: NSWindow, seconds: Double) {
        effects.append(w)
        w.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [self] in
            w.orderOut(nil)
            effects.removeAll { $0 === w }
        }
    }

    /// Holds full opacity before fading out at the end (linear fade from t=0 is nearly invisible over busy pages).
    private func holdThenFade(_ seconds: Double, fadeFrom: Double) -> CAKeyframeAnimation {
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = [1.0, 1.0, 0.0]
        a.keyTimes = [0, NSNumber(value: fadeFrom), 1]
        a.duration = seconds
        return a
    }

    /// Dark drop shadow so orange highlights stay legible on orange or bright backgrounds.
    private func outline(_ l: CALayer) {
        l.shadowColor = NSColor.black.cgColor
        l.shadowOpacity = 0.45
        l.shadowRadius = 3
        l.shadowOffset = .zero
    }

    /// Flashes a shrinking orange frame onto the target before clicking, holding for `ms` milliseconds then fading out.
    func flash(_ rect: Rect, ms: Int = 700) {
        guard enabled, rect.w > 0, rect.h > 0, let primary = NSScreen.screens.first else { return }
        DispatchQueue.main.async { [self] in
            // Convert global top-left coordinates to AppKit bottom-left origin, padded for the outer shrinking frame
            let pad: CGFloat = 28
            let target = NSRect(x: rect.x, y: primary.frame.height - rect.y - rect.h, width: rect.w, height: rect.h)
            let w = effectWindow(target.insetBy(dx: -pad, dy: -pad))
            guard let root = w.contentView?.layer else { return }
            let box = CALayer()
            box.frame = root.bounds.insetBy(dx: pad - 4, dy: pad - 4)
            box.borderColor = NSColor.systemOrange.cgColor
            box.borderWidth = 4
            box.cornerRadius = 6
            box.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.14).cgColor
            outline(box)
            box.opacity = 0
            root.addSublayer(box)
            let hold = max(Double(ms) / 1000, 0.3), total = hold + 0.25
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = [0.0, 1.0, 1.0, 0.0]
            opacity.keyTimes = [0, 0.1 / total, hold / total, 1].map { NSNumber(value: $0) }
            opacity.duration = total
            box.add(opacity, forKey: "opacity")
            if !reduceMotion {
                let shrink = CABasicAnimation(keyPath: "bounds")
                shrink.fromValue = NSValue(rect: NSRect(origin: .zero, size: root.bounds.size))
                shrink.duration = 0.25
                shrink.timingFunction = CAMediaTimingFunction(name: .easeOut)
                box.add(shrink, forKey: "bounds")
            }
            play(w, seconds: total)
        }
    }

    /// Draws expanding concentric ripples at the click point (2 rings for single click, 3 for double click; blue for right-click) with a white-bordered center dot.
    func ripple(at p: CGPoint, count: Int = 1, right: Bool = false) {
        guard enabled, let primary = NSScreen.screens.first else { return }
        DispatchQueue.main.async { [self] in
            let radius: CGFloat = 44, side = radius * 2 + 24
            let w = effectWindow(NSRect(x: p.x - side / 2, y: primary.frame.height - p.y - side / 2, width: side, height: side))
            guard let root = w.contentView?.layer else { return }
            let color = right ? NSColor.systemBlue : NSColor.systemOrange
            func circle(_ r: CGFloat) -> CAShapeLayer {
                let l = CAShapeLayer()
                l.frame = root.bounds
                l.contentsScale = w.backingScaleFactor
                l.path = CGPath(ellipseIn: CGRect(x: side / 2 - r, y: side / 2 - r, width: r * 2, height: r * 2), transform: nil)
                outline(l)
                l.opacity = 0
                root.addSublayer(l)
                return l
            }
            let duration = 0.8, gap = 0.15
            let rings = max(1, min(count, 3)) + 1
            for i in 0..<rings {
                let ring = circle(radius)
                ring.fillColor = color.withAlphaComponent(0.2).cgColor
                ring.strokeColor = color.cgColor
                ring.lineWidth = 4
                let grow = CABasicAnimation(keyPath: "transform.scale")
                grow.fromValue = 0.15
                grow.toValue = 1
                grow.duration = duration
                grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
                let group = CAAnimationGroup()
                let fade = holdThenFade(duration, fadeFrom: 0.4)
                group.animations = reduceMotion ? [fade] : [grow, fade]
                group.duration = duration
                group.beginTime = CACurrentMediaTime() + Double(i) * gap
                ring.add(group, forKey: "ripple")
            }
            let total = duration + Double(rings - 1) * gap
            let dot = circle(8)
            dot.fillColor = color.cgColor
            dot.strokeColor = NSColor.white.cgColor
            dot.lineWidth = 2.5
            let fade = holdThenFade(total, fadeFrom: 0.6)
            if reduceMotion {
                dot.add(fade, forKey: "opacity")
            } else {
                // Subtle press-in bounce: start oversized and settle to 1x
                let press = CABasicAnimation(keyPath: "transform.scale")
                press.fromValue = 1.8
                press.toValue = 1
                press.duration = 0.2
                press.timingFunction = CAMediaTimingFunction(name: .easeOut)
                let group = CAAnimationGroup()
                group.animations = [press, fade]
                group.duration = total
                dot.add(group, forKey: "press")
            }
            play(w, seconds: total)
        }
    }

    /// Shows both the target highlight box and center ripple (for Accessibility presses and centered clicks).
    func showClick(_ rect: Rect) {
        flash(rect)
        ripple(at: rect.center)
    }

    // MARK: - Global Stop Shortcut (⌥X)

    private func installHotkey() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            if UInt32(e.keyCode) == ShortcutSpec.stopFallback.keyCode, mods == [.option] { self?.onEvent?("stop", ["source": "hotkey"]) }
        }
    }
}
