import AppKit
import Combine

/// Application lifecycle: unified quit path, menu bar icon, Cmd+Q handling, and reopening the panel on Finder double-click.
///
/// All quit entry points — panel close button, Cmd+Q, menu bar "Quit", Ctrl-C / kill / terminal close
/// (SIGINT, SIGTERM, SIGHUP), and system shutdown — go through `NSApplication.terminate` to
/// `applicationShouldTerminate`: the panel and menu bar icon disappear immediately, any running task is
/// aborted, and the device client notifies the server before disconnecting (runs on its own queue,
/// typically ~0.5 s, waited synchronously up to 0.8 s) before exiting.
/// Two fallback watchdogs (at 3 s and 4 s) guarantee process termination even if the device client or main thread stalls.
///
/// Avoids `.terminateLater`: while waiting for the reply, async work on the main queue does not execute
/// (observed to time out via the watchdog and leave stale socket files behind). Waiting synchronously
/// and returning `.terminateNow` avoids that.
@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let model: AppModel
    private let controller: CompanionController
    /// Screen-edge glow effect (EdgeGlow.swift): hidden immediately alongside the mascot on quit.
    var glow: EdgeGlowController?
    private let server: SocketServer
    private var statusItem: NSStatusItem?
    /// Temporarily activates the app while a menu is open and restores focus afterward (so menu highlight tracks the mouse; see MenuFocus.swift).
    private let menuFocus = MenuFocus()
    private var keyMonitor: Any?
    private var terminating = false
    private var cancellables = Set<AnyCancellable>()

    init(model: AppModel, controller: CompanionController, server: SocketServer) {
        self.model = model
        self.controller = controller
        self.server = server
    }

    // MARK: - Launch & Reopen

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        installQuitShortcut()
    }

    /// Re-opening the app icon in Finder while already running brings the mascot back into view (unhides or pulls it back on-screen).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller.bringToFront()
        return true
    }

    // MARK: - Quit

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateNow }
        terminating = true
        // Hide the UI right away when the user quits: save position and remove panel/status item before cleanup.
        controller.closeForQuit()
        glow?.closeForQuit()
        if let item = statusItem { NSStatusBar.system.removeStatusItem(item) }
        model.prepareToQuit()
        let backend = model.backend   // terminateNow and isRunning are safe to call from any thread.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { backend.terminateNow(); exit(0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) { _exit(0) }
        let deadline = Date().addingTimeInterval(0.8)
        while backend.isRunning, Date() < deadline { usleep(10_000) }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.backend.terminateNow()
        server.stop()
        _ = Input.releaseStuckModifiers()
    }

    // MARK: - ⌘Q

    /// Because this is an accessory app with no main menu and non-activating panels, Cmd+Q would not reach a menu bar item;
    /// handle it directly via a local event monitor (only sees key events sent to our own windows, not other apps).
    private func installQuitShortcut() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
                MainActor.assumeIsolated { NSApplication.shared.terminate(nil) }
                return nil
            }
            return event
        }
    }

    // MARK: - Menu Bar Icon

    private func statusToolTip() -> String {
        if let host = model.activeCustomServerHost {
            return "\(Launch.appDisplayName) — " + L("app.custom_server.label", host)
        }
        return Launch.appDisplayName
    }

    /// With no Dock icon and a floating panel that can be moved or covered, the menu bar icon provides an always-accessible entry point to show or quit.
    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            // Use the monochrome Pauli silhouette in the menu bar.
            button.image = PauliIcon.menuBarIcon()
            button.toolTip = statusToolTip()
        }
        item.menu = statusMenu()
        statusItem = item
        // Rebuild menu and tooltip when the UI language or active custom server changes.
        Publishers.Merge(
            model.$language.removeDuplicates().dropFirst().map { _ in () },
            model.$activeCustomServerHost.removeDuplicates().dropFirst().map { _ in () }
        )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.statusItem?.menu = self.statusMenu()
                    self.statusItem?.button?.toolTip = self.statusToolTip()
                }
            }
            .store(in: &cancellables)
    }

    private func statusMenu() -> NSMenu {
        let menu = NSMenu()
        if let host = model.activeCustomServerHost {
            let banner = NSMenuItem(title: L("app.custom_server.label", host), action: nil, keyEquivalent: "")
            banner.isEnabled = false
            menu.addItem(banner)
            menu.addItem(.separator())
        }
        func add(_ title: String, _ action: Selector, key: String = "") {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            menu.addItem(entry)
        }
        add(L("menu.show_character"), #selector(showPanel))
        add(L("common.menu.new_conversation"), #selector(newConversation))
        add(L("common.menu.settings"), #selector(openSettings), key: ",")
        menu.addItem(.separator())
        add(L("common.menu.stop_current_task"), #selector(stopTask))
        menu.addItem(.separator())
        // Build version timestamp to verify updates; omitted for unbundled binaries launched from a terminal.
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            let entry = NSMenuItem(title: L("menu.version", version), action: nil, keyEquivalent: "")
            entry.isEnabled = false
            menu.addItem(entry)
        }
        add(L("common.menu.quit"), #selector(quit), key: "q")
        return menu
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(stopTask): return model.busy
        case #selector(newConversation): return !model.busy && model.serverReachable
        default: return true
        }
    }

    @objc private func showPanel() { controller.bringToFront() }

    @objc private func newConversation() {
        controller.bringToFront()
        model.newConversation()
    }

    @objc private func openSettings() {
        controller.bringToFront()
        controller.openSettings()
    }

    @objc private func stopTask() { model.stop() }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}
