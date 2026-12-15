import AppKit

/// Temporarily activates this app while one of its menus is open, then returns activation to the previously frontmost app when the menu closes.
///
/// Why: the panel normally stays non-activating (`nonactivatingPanel`) so it does not steal focus from the target app.
/// However, macOS only delivers mouse-moved events to the active application, causing sluggish or missing menu item hover highlights in non-active panels
/// (observed on macOS 27.0: sweeping a 9-item menu yielded only 3/14 highlight updates while inactive vs. 14/14 when active, independent of `ClickThrough.swift`).
///
/// Strategy: when any menu (mascot context menu, bubble context menu, or menu bar menu) begins tracking, record the current frontmost app and activate ourselves;
/// restore it when tracking ends, unless another app has already taken focus.
final class MenuFocus {
    private var tokens: [NSObjectProtocol] = []
    /// Previously frontmost app before the menu opened (`nil` if this app was already active).
    private var previous: NSRunningApplication?
    /// App waiting for activation to be returned if the menu closed before our activation took effect.
    private var owed: NSRunningApplication?

    init() {
        let center = NotificationCenter.default
        // All three notifications fire on the main thread; observers run on the main queue.
        let on = { (name: Notification.Name, work: @escaping @MainActor (MenuFocus) -> Void) in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { work(self) } }
            }
        }
        tokens = [
            on(NSMenu.didBeginTrackingNotification) { $0.began() },
            on(NSMenu.didEndTrackingNotification) { $0.ended() },
            on(NSApplication.didBecomeActiveNotification) { $0.becameActive() },
        ]
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }

    /// Pure helper deciding whether to borrow activation from the current frontmost app (false if already active, unknown, or self).
    static func shouldBorrow(appActive: Bool, frontmostPid: pid_t?, ownPid: pid_t) -> Bool {
        guard !appActive, let frontmostPid else { return false }
        return frontmostPid != ownPid
    }

    @MainActor private func began() {
        owed = nil
        let front = NSWorkspace.shared.frontmostApplication
        guard Self.shouldBorrow(appActive: NSApp.isActive, frontmostPid: front?.processIdentifier, ownPid: ProcessInfo.processInfo.processIdentifier) else {
            previous = nil
            return
        }
        previous = front
        NSApp.activate()
    }

    @MainActor private func ended() {
        guard let app = previous else { return }
        previous = nil
        if NSApp.isActive {
            giveBack(to: app)
        } else {
            // Activation has not completed yet: defer handing it back until didBecomeActive, with a 1.5s expiration if activation is denied or preempted.
            owed = app
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                MainActor.assumeIsolated { if self?.owed === app { self?.owed = nil } }
            }
        }
    }

    @MainActor private func becameActive() {
        guard let app = owed else { return }
        owed = nil
        giveBack(to: app)
    }

    @MainActor private func giveBack(to app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }
}
