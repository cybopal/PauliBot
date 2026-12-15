import AppKit
import Combine
import SwiftUI

// Main UI: an onscreen mascot (Pauli, a small blue-and-white robot).
//   - Click the mascot: opens the input box beside it to submit a task; voice input uses the voice HUD (shortcut or mic button).
//   - Agent and client updates appear as chat bubbles (BubbleViews), with a live-updating status bubble during tasks.
//   - Right-click the mascot: Settings, New Conversation, Stop, Allow All, Hide, Quit; Settings opens in its own window (SettingsPane).
// Three panels: mascot (MascotPanel), conversation (bubbles and input anchored beside the mascot), and Settings.
// The voice HUD (VoiceHudWindow) also anchors beside the mascot. All panels are non-activating so clicking them
// never switches the frontmost app away from the app being automated.

/// Mascot window: never takes keyboard focus, only accepts mouse events.
final class MascotPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Saved settings window frame (`settingsWindow` in gui.json): persisted on move/resize and restored on next open.
struct SettingsWindowState: Equatable {
    static let defaultSize = NSSize(width: 660, height: 480)
    static let minSize = NSSize(width: 560, height: 380)

    var frame: NSRect

    init(frame: NSRect) { self.frame = frame }

    /// Returns nil if fields are missing or out of valid bounds (e.g., corrupted JSON).
    init?(json: [String: Any]) {
        func number(_ key: String) -> Double? { (json[key] as? NSNumber)?.doubleValue }
        guard let x = number("x"), let y = number("y"), let w = number("width"), let h = number("height"),
              [x, y, w, h].allSatisfy({ $0.isFinite }), (320...4000).contains(w), (240...4000).contains(h) else { return nil }
        frame = NSRect(x: x, y: y, width: w, height: h)
    }

    var json: [String: Any] { ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height] }

    /// Restores the saved frame if its title bar overlaps any screen; otherwise returns nil for default placement. Enforces current minimum size for narrow legacy frames.
    func restored(in screens: [NSRect], minSize: NSSize = SettingsWindowState.minSize) -> NSRect? {
        let strip = NSRect(x: frame.minX, y: frame.maxY - 30, width: frame.width, height: 30)
        guard let screen = screens.max(by: { overlap($0, strip) < overlap($1, strip) }), overlap(screen, strip) > 0 else { return nil }
        var r = frame
        r.size.width = min(max(r.width, minSize.width), screen.width)
        r.size.height = min(max(r.height, minSize.height), screen.height)
        r.origin.x = min(max(r.minX, screen.minX), screen.maxX - r.width)
        r.origin.y = min(max(r.minY, screen.minY), screen.maxY - r.height)
        return r
    }

    private func overlap(_ a: NSRect, _ b: NSRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }
}

/// Closure wrapper for NSMenuItem target/selector dispatch.
private final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

@MainActor
final class CompanionController {
    let model: AppModel
    let ui = CompanionModel()
    let pauli: PauliAnimator
    private let mascotPanel: MascotPanel
    private let mascotHosting: PanelHostingView<MascotRoot>
    private let conversationPanel: CommandPanel
    private let conversationHosting: PanelHostingView<ConversationView>
    private var settings: SettingsWindowController?
    /// Whether the next Settings open was user-initiated (menu, ⌘,, bubble button). Only user-initiated opens
    /// take keyboard focus while idle; automatic opens (expired sign-in, missing config) never steal focus.
    private var pendingSettingsFocus = false
    private var hotKey: StopHotKey?
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    private var menuActions: [MenuAction] = []

    /// Whether the user hid the mascot (can be shown again from the menu bar icon). Not persisted so launch always shows it.
    private(set) var hidden = false
    private var yielding = false
    private var latestResult = BubbleBuilder.Result()
    private var lastSignature = ""
    /// Deadline until which transient bubbles (user input, intermediate agent messages) remain visible before
    /// collapsing to pinned ones; `.distantFuture` while hovered. Completed results hold for `BubbleBuilder.doneHoldSeconds`
    /// and collapse along with the rest of the turn.
    private var activeUntil = Date.distantPast
    private var settleWork: DispatchWorkItem?
    private var saveWork: DispatchWorkItem?
    private var fadeToken = 0
    /// IDs of bubbles dismissed via their × button so they stay hidden.
    private var dismissed = Set<String>()
    private var wasBusy = false
    private var doneUntil: Date?
    private var refreshPending = false
    private var lastRefresh = Date.distantPast
    private var dragging = false
    /// True while the executor is sending synthetic mouse events (MouseShield); both windows pass clicks through.
    private var shielded = false
    /// Automated-test override for pointer location (screen coordinates) without moving the real cursor.
    private var pointerOverride: NSPoint?
    private var pointerMonitor: PointerMonitor?
    private var clickThroughPending = false

    init(model: AppModel) {
        self.model = model
        let size = PauliMetrics.windowSize(ui.cell)
        pauli = PauliAnimator(cell: ui.cell)

        mascotPanel = MascotPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        conversationPanel = CommandPanel(contentRect: NSRect(x: 0, y: 0, width: CompanionGeometry.windowWidth, height: 400),
                                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let handlersBox = HandlersBox()
        mascotHosting = PanelHostingView(rootView: MascotRoot(ui: ui, pauli: pauli, handlers: { handlersBox.configure?($0) }))
        conversationHosting = PanelHostingView(rootView: ConversationView(ui: ui, app: model))

        for (panel, level) in [(mascotPanel as NSPanel, 2), (conversationPanel as NSPanel, 1)] {
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false   // Views draw their own shadows
            panel.ignoresMouseEvents = true   // Pass clicks through by default; capture only over bubbles or the mascot (ClickThrough.swift)
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.animationBehavior = .none
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + level)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        }
        conversationPanel.becomesKeyOnlyIfNeeded = true
        conversationPanel.onOpenSettings = { [weak self] in self?.openSettings() }
        mascotHosting.sizingOptions = []
        mascotHosting.frame = NSRect(origin: .zero, size: size)
        mascotHosting.autoresizingMask = [.width, .height]
        mascotPanel.contentView = mascotHosting
        conversationHosting.sizingOptions = []
        conversationHosting.frame = NSRect(origin: .zero, size: conversationPanel.frame.size)
        conversationHosting.autoresizingMask = [.width, .height]
        conversationPanel.contentView = conversationHosting

        handlersBox.configure = { [weak self] h in
            h.click = { MainActor.assumeIsolated { self?.mascotClicked() } }
            h.rightClick = { event, view in MainActor.assumeIsolated { self?.showMenu(event: event, in: view) } }
            h.dragBegan = { MainActor.assumeIsolated { self?.dragBegan() } }
            h.dragMoved = { MainActor.assumeIsolated { self?.dragMoved() } }
            h.dragEnded = { MainActor.assumeIsolated { self?.dragEnded() } }
        }

        ui.perform = { [weak self] in self?.perform($0) }
        ui.dismiss = { [weak self] in self?.dismiss() }
        ui.dismissBubble = { [weak self] in self?.dismissBubble($0) }
        ui.closeInput = { [weak self] in self?.closeInput() }
        ui.copy = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        model.releaseKeyboard = { [weak self] in self?.afterSubmit() }
        MouseShield.passThrough = { [weak self] on in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.shielded = on
                self.updateClickThrough()   // Pass through mascot & conversation panels while shielded, then restore pointer-based capture
                self.settings?.panel.ignoresMouseEvents = on
            }
        }
        hotKey = StopHotKey { [weak self] in
            MainActor.assumeIsolated { self?.model.triggerStopShortcut() }
        }
        model.stopHotKey = hotKey   // Register the configured stop shortcut globally (default ⌥X; editable/clearable in Settings)
        ui.hotChanged = { [weak self] in self?.scheduleClickThroughUpdate() }
        ui.pointerMoved = { [weak self] in self?.updateClickThrough() }
        // Pauli's eyes and head track the global pointer (or test override)
        pauli.pointerSource = { [weak self] in
            guard let self, self.mascotPanel.isVisible else { return nil }
            return (self.pointerOverride ?? NSEvent.mouseLocation, self.mascotPanel.frame)
        }
        bind()
        pointerMonitor = PointerMonitor { [weak self] in MainActor.assumeIsolated { self?.updateClickThrough() } }
    }

    // MARK: - Presentation

    func show() {
        let size = windowSizeNow
        let art = artRectNow
        let screens = NSScreen.screens.map(\.visibleFrame)
        var origin: NSPoint?
        if let saved = model.loadMascotOrigin() {
            origin = CompanionGeometry.restoredOrigin(saved: saved, windowSize: size, artRectInWindow: art, screens: screens)
        }
        if origin == nil, let screen = screens.first {
            origin = CompanionGeometry.defaultOrigin(windowSize: size, artRectInWindow: art, screen: screen)
        }
        if let origin { mascotPanel.setFrame(NSRect(origin: origin, size: size), display: false) }
        observeWindows()
        refresh()
        mascotPanel.orderFrontRegardless()
        placeConversation()
        syncCharacterRunning()
    }

    /// Mascot window size and visible mascot artwork bounds inside the window.
    private var windowSizeNow: CGSize { PauliMetrics.windowSize(ui.cell) }
    private var artRectNow: CGRect { PauliMetrics.artRect(ui.cell) }

    /// Run mascot animation only while visible; pause frame timers when hidden.
    private func syncCharacterRunning() {
        pauli.setRunning(!hidden && mascotPanel.isVisible)
    }

    /// Visible mascot bounds in AppKit screen coordinates (bottom-left origin), or nil when hidden. Used to anchor the voice HUD.
    var panelFrame: NSRect? { mascotPanel.isVisible ? artOnScreen : nil }

    private var artOnScreen: NSRect {
        let f = mascotPanel.frame
        let a = artRectNow
        return NSRect(x: f.minX + a.minX, y: f.maxY - a.maxY, width: a.width, height: a.height)
    }

    /// Brings the mascot forward (menu bar Show, app icon reopen, or second-instance launch), unhiding and clamping it onscreen.
    func bringToFront() {
        hidden = false
        keepOnScreen()
        mascotPanel.orderFrontRegardless()
        placeConversation()
        applyDisplay()
        syncCharacterRunning()
    }

    func setHidden(_ hide: Bool) {
        hidden = hide
        if hide {
            closeInput()
            hideConversation(animated: false)
            mascotPanel.orderOut(nil)
            syncCharacterRunning()
        } else {
            bringToFront()
        }
    }

    /// On quit: flush saved window frames and immediately hide all windows.
    func closeForQuit() {
        pauli.setRunning(false)
        saveNow()
        settings?.saveNow()
        conversationPanel.orderOut(nil)
        mascotPanel.orderOut(nil)
        settings?.panel.orderOut(nil)
    }

    // MARK: - Observation

    private func bind() {
        // Clear the editor and shortcut recorder before showing the dialog so keystrokes cannot reach them.
        model.$setupPanel
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] panel in
                guard panel != nil, self?.model.setupPanel == panel else { return }
                self?.settings?.panel.makeFirstResponder(nil)
            }
            .store(in: &cancellables)

        let triggers: [AnyPublisher<Void, Never>] = [
            model.$entries.map { _ in () }.eraseToAnyPublisher(),
            model.$busy.map { _ in () }.eraseToAnyPublisher(),
            model.$mode.map { _ in () }.eraseToAnyPublisher(),
            model.$dialog.map { _ in () }.eraseToAnyPublisher(),
            model.$statusTitle.map { _ in () }.eraseToAnyPublisher(),
            model.$statusDetail.map { _ in () }.eraseToAnyPublisher(),
            model.$goal.map { _ in () }.eraseToAnyPublisher(),
            model.$backendError.map { _ in () }.eraseToAnyPublisher(),
            model.$backendFix.map { _ in () }.eraseToAnyPublisher(),
            model.$systemAccess.map { _ in () }.eraseToAnyPublisher(),
            model.$accountSignedIn.map { _ in () }.eraseToAnyPublisher(),
            model.$serverUsesToken.map { _ in () }.eraseToAnyPublisher(),
            model.$serverTokenSet.map { _ in () }.eraseToAnyPublisher(),
            model.$allowAll.map { _ in () }.eraseToAnyPublisher(),
            model.$remoteSettingsLoaded.map { _ in () }.eraseToAnyPublisher(),
            model.$allowAllNoticeSeen.map { _ in () }.eraseToAnyPublisher(),
            model.$language.map { _ in () }.eraseToAnyPublisher(),
            model.$backendReady.map { _ in () }.eraseToAnyPublisher(),
            model.$linkDown.map { _ in () }.eraseToAnyPublisher(),
            model.$netNote.map { _ in () }.eraseToAnyPublisher(),
            model.$pendingCustomServer.map { _ in () }.eraseToAnyPublisher(),
            model.$activeCustomServerHost.map { _ in () }.eraseToAnyPublisher(),
        ]
        // @Published emits before the property mutates; defer to the next main-queue turn so we read updated values
        Publishers.MergeMany(triggers)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } }
            .store(in: &cancellables)

        // If text arrives in the input box (e.g., from voice transcription) while closed, open it for review
        model.$input
            .removeDuplicates()   // Closing or blurring re-writes the same text; ignore duplicates
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    // Read current value instead of emitted value, since submit sets then immediately clears it
                    guard let self, !self.model.input.isEmpty, !self.ui.inputOpen, !self.hidden else { return }
                    self.openInput(focus: !self.model.busy)
                }
            }
            .store(in: &cancellables)

        model.$showSettings
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] open in MainActor.assumeIsolated { self?.settingsVisibility(open) } }
            .store(in: &cancellables)

        // Yield Settings keyboard focus back to the target app when a task starts so synthetic keystrokes do not hit Settings
        model.$busy
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] busy in
                MainActor.assumeIsolated {
                    if busy { self?.settings?.relinquishKey() }
                }
            }
            .store(in: &cancellables)

        // Pause transient bubble auto-collapse while hovered; restart the hold timer when the pointer leaves
        ui.$hovering
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hovering in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if hovering {
                        if Date() < self.activeUntil { self.activeUntil = .distantFuture }
                    } else if self.activeUntil == .distantFuture {
                        self.extendActive()
                    }
                    self.scheduleSettle()
                }
            }
            .store(in: &cancellables)

        // While the voice HUD is recording or transcribing, yield the conversation window (they share the space beside the mascot) and update mascot state
        if let voice = model.voice {
            voice.session.hud.$phase
                .map { $0 != .hidden }
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] showing in MainActor.assumeIsolated { self?.setYielding(showing) } }
                .store(in: &cancellables)
            Publishers.CombineLatest(voice.$recording, voice.$busy)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleRefresh() } }
                .store(in: &cancellables)
        }
    }

    private func observeWindows() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keepOnScreen(); self?.placeConversation() }
            },
            nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveNow() }
            },
            // Collapse the input field when focus leaves if it is empty; keep it open if the user has typed text
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: conversationPanel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.ui.inputOpen, self.model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    self.closeInput()
                }
            },
        ]
    }

    // MARK: - Bubble & Mascot State

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        // Coalesce high-frequency streaming updates to at most once every 25 ms
        let wait = max(0, 0.025 - Date().timeIntervalSince(lastRefresh))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshPending = false
                self.refresh()
            }
        }
    }

    private func snapshot() -> ConversationSnapshot {
        // Clear dismissed bubbles and expanded step sections when a new conversation resets entries
        if model.entries.isEmpty {
            if !dismissed.isEmpty { dismissed = [] }
            if !ui.expanded.isEmpty { ui.expanded = [] }
        }
        return ConversationSnapshot(entries: model.entries, busy: model.busy, statusTitle: model.statusTitle, statusDetail: model.statusDetail,
                                    goal: model.goal, dialog: model.dialog, backendError: model.backendError, backendFix: model.backendFix,
                                    // Show reconnecting warning in the status bubble while disconnected mid-task (takes priority over slow-network notes)
                                    netNote: model.linkDown ? NetNote(text: AppModel.reconnectingText, detail: "") : model.netNote,
                                    pendingCustomServer: model.pendingCustomServer.map { "\($0.host):\($0.port)" },
                                    activeCustomServerHost: model.activeCustomServerHost)
    }

    /// Change signature for detecting new conversation content (message IDs, last message length, dialog, notices, busy transitions).
    /// Excludes per-step status text changes so collapsed transient bubbles do not pop back open on every step.
    private func signature(_ r: BubbleBuilder.Result) -> String {
        let messages = r.messages.map(\.id).joined(separator: ",") + ":\(r.messages.last?.text.count ?? 0)"
        return [messages, r.dialog.map { $0.id + $0.text } ?? "", r.notices.map(\.id).joined(separator: ","), r.status == nil ? "" : "busy"].joined(separator: "|")
    }

    func refresh() {
        model.syncSetupPanel()
        lastRefresh = Date()
        let result = BubbleBuilder.build(snapshot())
        latestResult = result
        // Unhide the mascot if a user-response dialog (confirmation, handoff, choice) arrives while hidden so the task does not stall invisibly
        if hidden, model.dialog != nil {
            hidden = false
            mascotPanel.orderFrontRegardless()
            syncCharacterRunning()
        }
        let sig = signature(result)
        if sig != lastSignature {
            lastSignature = sig
            if !result.isEmpty { extendActive() }
        }
        updateMascot(result)
        applyDisplay()
    }

    /// Extends the transient bubble hold timer to give the user time to read new updates.
    private func extendActive() {
        activeUntil = ui.hovering ? .distantFuture : Date().addingTimeInterval(BubbleBuilder.holdSeconds(latestResult))
    }

    /// Whether transient bubbles should currently be shown (busy, input open, or still within the hold window).
    private var active: Bool {
        model.busy || ui.inputOpen || Date() < activeUntil
    }

    /// Filters the latest turn's bubbles for display (applying visibility and dismissed state) alongside status, dialog, and notices.
    private func displayed() -> BubbleBuilder.Result {
        var r = latestResult
        r.messages = BubbleVisibility.visible(latestResult.messages, active: active, dismissed: dismissed)
        return r
    }

    /// Reconciles conversation window visibility with current content: show/update if non-empty or input is open, otherwise hide.
    private func applyDisplay() {
        settleWork?.cancel()
        guard !hidden, !yielding else { return }
        let target = displayed()
        if !target.isEmpty || ui.inputOpen {
            if conversationPanel.isVisible {
                cancelFade()
                applyResult(target, animated: true)
            } else {
                presentConversation()
            }
        } else if conversationPanel.isVisible {
            hideConversation(animated: true)
        }
        scheduleSettle()
    }

    /// Schedules collapsing transient bubbles once the hold window expires (hiding the conversation window and completion badge after a finished turn settles).
    private func scheduleSettle() {
        settleWork?.cancel()
        guard !model.busy, !ui.inputOpen, activeUntil != .distantFuture else { return }
        let remaining = activeUntil.timeIntervalSinceNow
        guard remaining > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyDisplay()
                self.updateMascot(self.latestResult)
            }
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.05, execute: work)
    }

    /// Publishes built bubbles to SwiftUI, springing in newly appearing items while updating streaming text without re-animating.
    private func applyResult(_ r: BubbleBuilder.Result, animated: Bool) {
        let appearing = r.messages.map(\.id) != ui.result.messages.map(\.id) || r.status?.id != ui.result.status?.id
            || r.dialog?.id != ui.result.dialog?.id || r.notices.map(\.id) != ui.result.notices.map(\.id)
        if animated, appearing {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.74)) { ui.result = r }
        } else if r != ui.result {
            ui.result = r
        }
    }

    private func updateMascot(_ result: BubbleBuilder.Result) {
        let busy = model.busy
        if wasBusy, !busy, model.mode == "done" {
            doneUntil = Date().addingTimeInterval(8)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.1) { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } }
        }
        if busy { doneUntil = nil }
        wasBusy = busy
        let celebrating = doneUntil.map { $0 > Date() } ?? false
        // Keep the mascot badge lit while an interrupted, error, waiting-for-reply, or completed bubble remains visible (clears once dismissed or auto-collapsed)
        let latest = BubbleVisibility.visible(result.messages, active: active, dismissed: dismissed)
        let interrupted = latest.contains { $0.kind == .interrupted }
        let problem = interrupted || latest.contains { $0.kind == .error }
        let asking = latest.contains { $0.tag == "等你回复" }
        let completed = latest.contains { $0.tag == "完成" }
        let state: MascotState
        if let voice = model.voice, voice.recording {
            state = .listening
        } else if let voice = model.voice, voice.busy {
            state = .thinking
        } else if model.dialog != nil {
            state = .attention
        } else if busy {
            state = model.mode == "running" ? .working : .thinking
        } else if celebrating, completed {
            state = .done
        } else if problem {
            state = .failed
        } else {
            state = .idle
        }
        pauli.set(state)
        let badge: MascotBadge?
        let hasAttentionNotice = result.notices.contains { $0.id != "notice.customServerActive" }
        if model.dialog != nil || hasAttentionNotice || asking {
            badge = .attention
        } else if interrupted {
            badge = .interrupted
        } else if problem {
            badge = .failed
        } else if completed {
            badge = .done
        } else {
            badge = nil
        }
        if ui.badge != badge { ui.badge = badge }
    }

    // MARK: - Conversation Window Show / Hide

    /// Presents the conversation window starting empty so each bubble springs in as the window appears.
    private func presentConversation() {
        guard !hidden, !yielding else { return }
        placeConversation()
        fadeToken += 1   // Invalidate any in-flight fade-out
        conversationPanel.alphaValue = 1
        ui.result = BubbleBuilder.Result()
        conversationPanel.orderFrontRegardless()
        mascotPanel.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.hidden, !self.yielding else { return }
                self.applyResult(self.displayed(), animated: true)
            }
        }
    }

    /// Cancels any in-flight fade-out and restores full window opacity.
    private func cancelFade() {
        fadeToken += 1
        if conversationPanel.alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                conversationPanel.animator().alphaValue = 1
            }
        }
    }

    private func hideConversation(animated: Bool) {
        settleWork?.cancel()
        fadeToken += 1
        let token = fadeToken
        guard conversationPanel.isVisible else { return }
        let finish: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, token == self.fadeToken else { return }
                self.conversationPanel.orderOut(nil)
                self.conversationPanel.alphaValue = 1
                self.ui.hovering = false   // Hidden windows stop receiving mouse exit events; clear hover so it cannot stick
                self.scheduleClickThroughUpdate()
            }
        }
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                conversationPanel.animator().alphaValue = 0
            }, completionHandler: finish)
        } else {
            finish()
        }
    }

    /// Temporarily hides the conversation window while the voice HUD is active, then restores it.
    private func setYielding(_ on: Bool) {
        guard on != yielding else { return }
        yielding = on
        if on {
            guard conversationPanel.isVisible else { return }
            fadeToken += 1
            let token = fadeToken
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                conversationPanel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, token == self.fadeToken, self.yielding else { return }
                    self.conversationPanel.orderOut(nil)
                    self.conversationPanel.alphaValue = 1
                }
            })
        } else {
            applyDisplay()
        }
    }

    /// Stack close button (×) on hover: dismisses current turn's bubbles (active status, dialogs, and system notices remain).
    func dismiss() {
        dismissed.formUnion(latestResult.messages.map(\.id))
        ui.expanded = []
        activeUntil = .distantPast
        applyDisplay()
        updateMascot(latestResult)
    }

    /// Automated-test helper: dismisses the nth currently displayed bubble (same as clicking its ×).
    func dismissDisplayed(at index: Int) {
        let shown = displayed().messages
        guard shown.indices.contains(index) else { return }
        dismissBubble(shown[index].id)
    }

    /// Dismisses an individual dismissible bubble (result, interrupted, error, closing message) via its × button.
    func dismissBubble(_ id: String) {
        dismissed.insert(id)
        applyDisplay()
        updateMascot(latestResult)
    }

    // MARK: - Positioning

    /// Positions the conversation window beside the mascot: above if it fits, otherwise below, expanding inward.
    func placeConversation() {
        let art = artOnScreen
        guard let screen = CompanionGeometry.screen(for: art, in: NSScreen.screens.map(\.visibleFrame)) else { return }
        let p = CompanionGeometry.place(art: art, screen: screen)
        if conversationPanel.frame != p.frame { conversationPanel.setFrame(p.frame, display: false) }
        if ui.above != p.above { ui.above = p.above }
        if ui.trailing != p.trailing { ui.trailing = p.trailing }
        if abs(ui.tailX - p.tailX) > 0.5 { ui.tailX = p.tailX }
        if abs(ui.contentHeight - p.contentHeight) > 0.5 { ui.contentHeight = p.contentHeight }
        scheduleClickThroughUpdate()   // Window moved, so hot-area screen coordinates changed
    }

    /// Clamps the mascot back onto an available display (or primary bottom-right) after display or resolution changes.
    private func keepOnScreen() {
        let screens = NSScreen.screens.map(\.visibleFrame)
        let size = mascotPanel.frame.size
        let art = artRectNow
        if let fixed = CompanionGeometry.restoredOrigin(saved: mascotPanel.frame.origin, windowSize: size, artRectInWindow: art, screens: screens) {
            if fixed != mascotPanel.frame.origin { mascotPanel.setFrameOrigin(fixed); scheduleSave() }
        } else if let screen = screens.first {
            mascotPanel.setFrameOrigin(CompanionGeometry.defaultOrigin(windowSize: size, artRectInWindow: art, screen: screen))
            scheduleSave()
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func saveNow() {
        saveWork?.cancel()
        saveWork = nil
        guard mascotPanel.isVisible else { return }
        model.saveMascotOrigin(mascotPanel.frame.origin)
    }

    // MARK: - Click & Drag

    func mascotClicked() {
        pauli.hop()
        if ui.inputOpen { closeInput() } else { openInput(focus: true) }
    }

    private func dragBegan() {
        dragging = true
        // Grab point in window coordinates (top-left origin): Pauli hangs from this point and swings with window velocity
        let mouse = pointerOverride ?? NSEvent.mouseLocation, frame = mascotPanel.frame
        pauli.beginHold(at: CGPoint(x: mouse.x - frame.minX, y: frame.maxY - mouse.y), windowOrigin: frame.origin)
    }

    private func dragMoved() {
        placeConversation()
        pauli.holdMoved(windowOrigin: mascotPanel.frame.origin)
    }

    /// Automated-test helper: simulates dragging the mascot by (dx, dy) in AppKit screen coordinates over `seconds`,
    /// holding for `hold` seconds before releasing. Calls the same dragBegan / dragMoved / dragEnded path as a real drag,
    /// bypassing only MascotMouseSurface event delivery.
    func scriptedDrag(dx: Double, dy: Double, seconds: Double, hold: Double) {
        guard !hidden, !dragging, mascotPanel.isVisible else { return }
        let start = mascotPanel.frame.origin
        let art = artOnScreen
        pointerOverride = NSPoint(x: art.midX, y: art.midY)
        dragBegan()
        let steps = max(Int(seconds * 60), 1)
        for i in 1...steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * Double(i) / Double(steps)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.dragging else { return }
                    let u = Double(i) / Double(steps), e = u * u * (3 - 2 * u)
                    self.mascotPanel.setFrameOrigin(NSPoint(x: start.x + dx * e, y: start.y + dy * e))
                    self.dragMoved()
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + hold) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dragging else { return }
                self.dragEnded()
                self.pointerOverride = nil
                self.updateClickThrough()
            }
        }
    }

    private func dragEnded() {
        dragging = false
        pauli.endHold()
        keepOnScreen()
        placeConversation()
        scheduleSave()
    }

    // MARK: - Input

    /// Opens the input field in the conversation window; skips taking keyboard focus when `focus` is false (e.g., voice dictation during a task).
    func openInput(focus: Bool) {
        guard !hidden else { return }
        if !ui.inputOpen { withAnimation(.spring(response: 0.45, dampingFraction: 0.76)) { ui.inputOpen = true } }
        applyDisplay()
        guard focus else { return }
        conversationPanel.makeKey()
        // Wait a tick for the panel to become key before requesting text field focus
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in MainActor.assumeIsolated { self?.ui.focusToken += 1 } }
    }

    func closeInput() {
        guard ui.inputOpen else { return }
        withAnimation(.easeOut(duration: 0.18)) { ui.inputOpen = false }
        relinquishKey()
        extendActive()
        applyDisplay()
    }

    /// Called by AppModel.submit: closes the input field and returns keyboard focus to the frontmost app so synthetic keystrokes do not hit our input box.
    private func afterSubmit() {
        if ui.inputOpen { ui.inputOpen = false }
        relinquishKey()
    }

    /// Returns keyboard focus to the frontmost app by briefly ordering the panel out and back in without activating our app.
    private func relinquishKey() {
        guard conversationPanel.isKeyWindow else { return }
        conversationPanel.makeFirstResponder(nil)
        conversationPanel.orderOut(nil)
        if !hidden, !yielding, conversationPanel.contentView != nil { conversationPanel.orderFrontRegardless() }
    }

    // MARK: - Bubble Actions

    private func perform(_ action: BubbleAction) {
        switch action {
        case .answer(let option): model.answer(option)
        case .stop: model.stop()
        case .restartBackend: model.restartBackend()
        case .confirmCustomServer: model.confirmPendingCustomServer()
        case .openSettings: openSettings()
        case .showSettings(let section):
            model.settingsScrollTarget = section
            openSettings()
        }
    }

    // MARK: - Settings Window

    func openSettings() {
        if model.showSettings {
            settings?.show(focus: true)
        } else {
            pendingSettingsFocus = true
            model.showSettings = true
        }
    }

    private func settingsVisibility(_ open: Bool) {
        if open {
            let focus = pendingSettingsFocus
            pendingSettingsFocus = false
            if settings == nil { settings = SettingsWindowController(model: model, near: { [weak self] in self?.artOnScreen }) }
            settings?.show(focus: focus)
        } else {
            pendingSettingsFocus = false
            settings?.hide()
        }
    }

    // MARK: - Context Menu

    private func showMenu(event: NSEvent, in view: NSView) {
        menuActions.removeAll()
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, checked: Bool = false, enabled: Bool = true, _ run: @escaping () -> Void) {
            let action = MenuAction(run)
            menuActions.append(action)
            let item = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
            item.target = action
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add(L("common.menu.settings")) { [weak self] in self?.openSettings() }
        add(L("common.menu.new_conversation"), enabled: !model.busy && model.serverReachable) { [weak self] in
            self?.model.newConversation()
        }
        let stopKey = model.stopShortcut.map { L("common.parenthesized", $0.display) } ?? ""
        add(L("common.menu.stop_current_task") + stopKey, enabled: model.busy) { [weak self] in self?.model.stop() }
        menu.addItem(.separator())
        // Stored on the server (updated via AppModel.setAllowAll); disabled until remote settings load
        add(L("companion.menu.allow_all"), checked: model.allowAll, enabled: model.remoteSettingsLoaded) { [weak self] in
            guard let self else { return }
            self.model.setAllowAll(!self.model.allowAll)
        }
        if let voice = model.voice, voice.settings.enabled {
            let key = voice.settings.shortcut.map { L("common.parenthesized", $0.display) } ?? ""
            add(L("common.voice_input") + key) { voice.toggleFromButton() }
        }
        menu.addItem(.separator())
        add(L("companion.menu.hide_character")) { [weak self] in self?.setHidden(true) }
        add(L("common.menu.quit")) { [weak self] in self?.model.quit() }
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    // MARK: - Click-Through

    /// Updates mouse capture for the mascot and conversation panels and hover state based on pointer position (see ClickThrough.swift).
    /// Kept cheap since it runs on pointer moves, window moves, bubble changes, and the fallback timer.
    func updateClickThrough() {
        let pointer = pointerOverride ?? NSEvent.mouseLocation
        // Fast path: pointer is far from both already pass-through panels; runs on every mouse move in other apps
        let near = HotGeometry.reach
        if pointerOverride == nil, mascotPanel.ignoresMouseEvents, conversationPanel.ignoresMouseEvents, !ui.hovering, ui.hoveredID == nil,
           !mascotPanel.frame.insetBy(dx: -near, dy: -near).contains(pointer), !conversationPanel.frame.insetBy(dx: -near, dy: -near).contains(pointer) { return }
        // Never revoke mouse capture while a mouse button is held so drags and text selections complete cleanly
        let held = pointerOverride == nil && NSEvent.pressedMouseButtons != 0

        let areas = conversationPanel.isVisible ? conversationAreas() : []
        let conversation = HotGeometry.pick(areas, pointer: pointer)
        // Hover spans the full bubble stack, while mouse capture uses exact hot areas (see HotGeometry.stackRegion)
        let hovering = conversation.accepts || HotGeometry.stackRegion(areas, windowFrame: conversationPanel.frame)?.contains(pointer) == true
        if ui.hoveredID != conversation.id { ui.hoveredID = conversation.id }
        if ui.hovering != hovering { ui.hovering = hovering }
        setAccepting(conversationPanel, conversation.accepts, held: held)

        let ip = mascotPanel.isVisible && HotGeometry.pick([("", artOnScreen)], pointer: pointer).accepts
        setAccepting(mascotPanel, ip, held: held)
    }

    /// Defers click-through recomputation to the next main-queue turn (avoids mutating view state mid-SwiftUI layout) and coalesces per turn.
    private func scheduleClickThroughUpdate() {
        guard !clickThroughPending else { return }
        clickThroughPending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.clickThroughPending = false
                self?.updateClickThrough()
            }
        }
    }

    /// Interactive hot areas in the conversation window (screen coordinates): bubbles, input field, hover × button.
    private func conversationAreas() -> [(id: String, rect: NSRect)] {
        let frame = conversationPanel.frame
        // Before SwiftUI reports geometry on first show, treat the whole window as interactive so buttons remain clickable
        if ui.hotAreas.isEmpty { return ui.result.isEmpty && !ui.inputOpen ? [] : [("", frame)] }
        return HotGeometry.clipped(ui.hotAreas, to: ui.hotViewport).map { ($0.id, HotGeometry.screenRect($0.rect, windowFrame: frame)) }
    }

    private func setAccepting(_ panel: NSPanel, _ accepts: Bool, held: Bool) {
        let ignore = shielded || !(accepts || (held && !panel.ignoresMouseEvents))
        if panel.ignoresMouseEvents != ignore { panel.ignoresMouseEvents = ignore }
    }

    /// Automated-test helper: overrides the pointer position in AppKit screen coordinates (bottom-left origin); pass nil to restore real pointer tracking.
    func setPointerOverride(x: Double?, y: Double?) {
        if let x, let y { pointerOverride = NSPoint(x: x, y: y) } else { pointerOverride = nil }
        updateClickThrough()
    }

    // MARK: - Debug State (gui_state & Automated Tests)

    var debugState: [String: Any] {
        func rect(_ r: NSRect) -> [Double] { [r.minX, r.minY, r.width, r.height] }
        return [
            "hidden": hidden, "active": active, "yielding": yielding, "inputOpen": ui.inputOpen,
            "mascotVisible": mascotPanel.isVisible, "mascotWindow": mascotPanel.windowNumber, "mascotFrame": rect(mascotPanel.frame),
            "art": rect(artOnScreen), "state": "\(pauli.state)", "badge": ui.badge.map { "\($0)" } ?? NSNull(),
            "pauli": pauli.debugState, "cell": ui.cell,
            "stopShortcut": model.stopShortcut?.display ?? NSNull(), "stopHotkeyRegistered": hotKey?.isRegistered ?? false,
            "stopHotkeyProblem": model.stopHotkeyProblem ?? NSNull(),
            "conversationVisible": conversationPanel.isVisible, "conversationWindow": conversationPanel.windowNumber,
            "conversationFrame": rect(conversationPanel.frame), "conversationAlpha": conversationPanel.alphaValue,
            "key": conversationPanel.isKeyWindow, "above": ui.above, "trailing": ui.trailing,
            "bubbles": displayed().messages.map { ["kind": "\($0.kind)", "text": $0.text, "detail": $0.detail, "tag": $0.tag, "pinned": $0.pinned, "autoCloses": $0.autoCloses, "turn": $0.turn, "context": $0.context, "steps": $0.steps.count] as [String: Any] },
            "allBubbles": latestResult.messages.count,
            "status": latestResult.status.map { ["title": $0.text, "detail": $0.detail, "warning": $0.warning, "warningDetail": $0.warningDetail, "steps": $0.steps.count] as [String: Any] } ?? NSNull(),
            "dialog": latestResult.dialog.map { ["title": $0.text, "message": $0.detail, "options": $0.buttons.map(\.title)] as [String: Any] } ?? NSNull(),
            "notices": latestResult.notices.map(\.text), "noticeButtons": latestResult.notices.map { $0.buttons.map(\.title) },
            "settingsVisible": settings?.panel.isVisible ?? false, "settingsWindow": settings?.panel.windowNumber ?? 0,
            "settingsFrame": settings.map { rect($0.panel.frame) } ?? [],
            "clickThrough": [
                "shielded": shielded, "override": pointerOverride != nil, "pointer": [NSEvent.mouseLocation.x, NSEvent.mouseLocation.y],
                "mascotIgnores": mascotPanel.ignoresMouseEvents, "conversationIgnores": conversationPanel.ignoresMouseEvents,
                "hovering": ui.hovering, "hoveredID": ui.hoveredID ?? NSNull(), "reported": !ui.hotAreas.isEmpty,
                "areas": conversationAreas().map { ["id": $0.id, "rect": rect($0.rect)] as [String: Any] },
            ] as [String: Any],
        ]
    }
}

/// Indirection box so MascotRoot can receive mouse handlers configured after the window is created.
private final class HandlersBox {
    var configure: ((MascotMouseSurface.Handlers) -> Void)?
}

/// Content of the mascot window: Pauli artwork plus the interactive mouse surface overlaid on it.
struct MascotRoot: View {
    @ObservedObject var ui: CompanionModel
    @ObservedObject var pauli: PauliAnimator
    var handlers: (MascotMouseSurface.Handlers) -> Void

    var body: some View {
        let size = PauliMetrics.windowSize(ui.cell)
        let art = PauliMetrics.artRect(ui.cell)
        ZStack(alignment: .topLeading) {
            PauliView(animator: pauli, cell: ui.cell, badge: ui.badge)
            MascotMouseSurface(handlers: handlers)
                .frame(width: art.width, height: art.height)
                .offset(x: art.minX, y: art.minY)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

// MARK: - Settings Window

/// Dedicated floating Settings window (right-click mascot -> Settings...). Non-activating so opening it during a task does not push the target app behind.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let panel: CommandPanel
    private let model: AppModel
    private let near: () -> NSRect?
    private var saveWork: DispatchWorkItem?

    init(model: AppModel, near: @escaping () -> NSRect?) {
        self.model = model
        self.near = near
        panel = CommandPanel(contentRect: NSRect(origin: .zero, size: SettingsWindowState.defaultSize),
                             styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        panel.title = L("companion.settings.window_title")
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        // Keep keyboard focus in the target app while a task runs.
        panel.becomesKeyOnlyIfNeeded = true
        panel.minSize = SettingsWindowState.minSize
        panel.delegate = self
        panel.onOpenSettings = { [weak self] in
            guard let self else { return }
            if self.model.setupPanel == .approval {
                self.model.acknowledgeApproval(openSettings: true)
            } else {
                self.model.dismissSetupPanel()
            }
            self.show(focus: true)
        }
        panel.becomesKeyOnMouseDown = { [weak model] _ in !(model?.busy ?? false) }
        let hosting = PanelHostingView(rootView: SettingsWindowRoot(model: model))
        hosting.becomesKeyOnClick = { [weak model] in !(model?.busy ?? false) }
        hosting.sizingOptions = []
        panel.contentView = hosting
    }

    /// Shows or brings forward the Settings window. Pass `focus: true` only for user-initiated opens (menu, ⌘,, bubble button);
    /// pass `false` for automatic opens (expired sign-in, missing config) so we do not steal keyboard focus.
    func show(focus: Bool = false) {
        panel.title = L("companion.settings.window_title")   // Refresh title in case UI language changed
        if !panel.isVisible {
            model.refreshPermissions()
            let screens = NSScreen.screens.map(\.visibleFrame)
            if let saved = model.loadSettingsWindow()?.restored(in: screens) {
                panel.setFrame(saved, display: false)
            } else if let anchor = near(), let screen = CompanionGeometry.screen(for: anchor, in: screens) {
                // First open: vertically centered, offset from screen center away from the mascot
                let size = panel.frame.size
                let x = anchor.midX > screen.midX ? screen.midX - size.width - 40 : screen.midX + 40
                panel.setFrame(NSRect(x: min(max(x, screen.minX + 8), screen.maxX - size.width - 8), y: screen.midY - size.height / 2, width: size.width, height: size.height), display: false)
            }
        }
        panel.orderFrontRegardless()
        // When idle and user-initiated, make Settings the key window (still non-activating) so ⌘W closes it; never steal focus while busy or auto-opened
        if focus, !model.busy { panel.makeKey() }
    }

    func hide() {
        if model.setupPanel != .approval { model.dismissSetupPanel() }
        saveNow()
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
    }

    /// Returns keyboard focus to the frontmost app while keeping Settings visible (called when a task begins).
    func relinquishKey() {
        guard panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        if model.showSettings { panel.orderFrontRegardless() }
    }

    /// Title bar close button: routes through the same state toggle as Done.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        model.showSettings = false
        return false
    }

    func windowDidMove(_ notification: Notification) { scheduleSave() }
    func windowDidEndLiveResize(_ notification: Notification) { scheduleSave() }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func saveNow() {
        saveWork?.cancel()
        saveWork = nil
        guard panel.isVisible else { return }
        model.saveSettingsWindow(SettingsWindowState(frame: panel.frame))
    }
}

/// Settings window content: transparent title bar with sidebar background extending to the top edge.
struct SettingsWindowRoot: View {
    @ObservedObject var model: AppModel

    var body: some View {
        SettingsPane(model: model)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}
