import AppKit
import WaypointCore

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let model = AppModel()
    let backgroundServices = BackgroundServices()
    private var libraryWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var menuBarItem: MenuBarItem?
    private var isTerminating = false

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        // Also makes `swift run` builds, which have no bundle, a regular app.
        let menuOnly = UserDefaults.standard.bool(forKey: BackgroundPreferences.hideDockKey) &&
            UserDefaults.standard.bool(forKey: MenuBarItem.defaultsKey)
        app.setActivationPolicy(menuOnly ? .accessory : .regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        backgroundServices.prepare()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppAppearance.apply()
        NSApp.mainMenu = MainMenu.make(for: self)
        menuBarItem = MenuBarItem(model: model)
        backgroundServices.openLibrary = { [weak self] in self?.showLibrary(nil) }
        backgroundServices.start(model: model)
        // Opened by hand, Waypoint shows its window even with the Dock icon
        // hidden; started at login, it waits in the background.
        if !Self.launchedAtLogin { showLibrary(nil) }
        // How long the launch took, to compare versions and Macs by the logs.
        Log.info(.app, "interface_ready", nil, ["launch_ms": ProcessStart.millisecondsAgo ?? -1, "games": model.games.count])
    }

    /// Best effort: if macOS doesn't mark a login launch, the window opens,
    /// which is harmless.
    private static var launchedAtLogin: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.hasActiveDownloads || isTerminating else { return .terminateNow }
        if !isTerminating {
            isTerminating = true
            Task {
                let ready = await model.prepareToQuit()
                isTerminating = ready
                sender.reply(toApplicationShouldTerminate: ready)
            }
        }
        return .terminateLater
    }

    /// Closing the window doesn't quit, so game downloads keep going.
    /// Reopening Waypoint (Dock click,
    /// Spotlight, Raycast, `open`) brings the library back.
    /// Goes by the library, not by any window: with only Settings open,
    /// reopening still brings the games back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard let window = libraryWindow, window.isVisible, !window.isMiniaturized else {
            showLibrary(nil)
            return false
        }
        return true
    }

    /// Right-clicking the Dock icon: the games, as the menu bar item lists
    /// them, then updates, above the Dock's own items. The window is a click
    /// on the icon, and Settings and Quit are in the menus.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        GameMenuItems.add(to: menu, model: model)
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let check = NSMenuItem(title: "Check for Game Updates", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        check.target = self
        menu.addItem(check)
        return menu
    }

    // MARK: Library window

    @objc func toggleLibrary(_ sender: Any?) {
        if let window = libraryWindow, window.isVisible, !window.isMiniaturized, !NSApp.isHidden {
            window.performClose(sender)
        } else {
            showLibrary(sender)
        }
    }

    @objc func showLibrary(_ sender: Any?) {
        let window = libraryWindow ?? makeLibraryWindow()
        libraryWindow = window
        backgroundServices.setLibraryOpen(true)
        NSApp.bringToFront()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func makeLibraryWindow() -> NSWindow {
        let library = LibraryViewController(model: model)
        // The toolbar and the frame come first and the content last. Each of
        // them lays the window out; with the content already in, that was
        // three passes over the list, building its rows, instead of one.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
                              // The list scrolls under the toolbar.
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.title = "Waypoint"
        window.toolbar = library.toolbar
        window.toolbarStyle = .unified
        window.contentMinSize = NSSize(width: 380, height: 260)
        window.setContentSize(NSSize(width: 460, height: 360))
        window.isReleasedWhenClosed = false
        // Window ▸ Waypoint reopens it; no second entry for the open window.
        window.isExcludedFromWindowsMenu = true
        window.delegate = self
        if !window.setFrameUsingName("Library") { window.center() }
        // A window takes the size of the view its controller brings: bring
        // one that already has the window's.
        let frame = window.frame
        library.view.setFrameSize(window.contentRect(forFrameRect: frame).size)
        window.contentViewController = library
        if window.frame != frame { window.setFrame(frame, display: false) }
        window.setFrameAutosaveName("Library")
        return window
    }

    @objc func showSettings(_ sender: Any?) {
        let window = settingsWindow ?? NSWindow(contentViewController: SettingsViewController(model: model, backgroundServices: backgroundServices))
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        if settingsWindow == nil { window.center() }
        settingsWindow = window
        window.delegate = self
        backgroundServices.setSettingsOpen(true)
        NSApp.bringToFront()
        window.makeKeyAndOrderFront(nil)
    }

    /// A closed library is let go, views and all; reopening builds a new one.
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === libraryWindow {
            libraryWindow = nil
            backgroundServices.setLibraryOpen(false)
        } else if notification.object as? NSWindow === settingsWindow {
            backgroundServices.setSettingsOpen(false)
        }
    }

    // MARK: Commands

    /// Check installed games through Blizzard’s version service.
    @objc func checkForUpdates(_ sender: Any?) {
        Task { await model.checkForUpdates(force: true) }
    }

    @objc func updateAllGames(_ sender: Any?) {
        Task { await model.updateAllGames() }
    }

    /// Asks in a sheet on the library window, which comes forward for it.
    @objc func locateInstalledGames(_ sender: Any?) {
        showLibrary(nil)
        guard let window = libraryWindow else { return }
        Task { await model.locateInstalledGames(in: window) }
    }

    @objc func rescan(_ sender: Any?) {
        model.reload()
    }

    @objc func addAccount(_ sender: Any?) {
        Task { await model.addAccount() }
    }

    @objc func signInAgain(_ sender: Any?) {
        Task { await model.signInAgain() }
    }

    @objc func signOut(_ sender: Any?) {
        Task { await model.signOut() }
    }

    /// Saves a diagnostics snapshot plus the last week of logs as one JSONL
    /// file, for bug reports.
    @objc func exportDiagnostics(_ sender: Any?) {
        let panel = NSSavePanel()
        let stamp = Diagnostics.timestampString(Date()).prefix(19).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "Waypoint-Diagnostics-\(stamp).jsonl"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try DiagnosticsReport.export(to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            Log.error(.app, "diagnostics_export_failed", nil, ["error": error])
            NSAlert(error: error).runModal()
        }
    }

    @objc func showLogs(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting([Diagnostics.shared.directory])
    }

    /// Names the account that Sign In Again and Sign Out apply to.
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items {
            switch item.action {
            case #selector(addAccount(_:)):
                item.title = model.accounts.isEmpty ? "Sign In to Battle.net…" : "Add Battle.net Account…"
            case #selector(signInAgain(_:)):
                item.isHidden = model.activeAccount == nil
                item.title = "Sign In to \(model.activeAccount?.displayName ?? "Battle.net") Again…"
            case #selector(signOut(_:)):
                item.isHidden = model.activeAccount == nil
                item.title = "Sign Out of \(model.activeAccount?.displayName ?? "Battle.net")"
            default:
                break
            }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(checkForUpdates(_:)): true
        case #selector(updateAllGames(_:)): model.canUpdateAllGames
        case #selector(addAccount(_:)), #selector(signInAgain(_:)), #selector(signOut(_:)): !model.isSigningIn
        case #selector(locateInstalledGames(_:)): !model.isLocatingGames
        default: true
        }
    }
}

extension NSApplication {
    /// Brings Waypoint in front of the active app. `activate()` only asks,
    /// and macOS refuses when the request comes from the menu bar item's menu
    /// with no Dock icon, or right after hiding the Dock icon: the window
    /// would open behind. The deprecated form is still honored; checked on
    /// macOS 27.
    func bringToFront() { activate(ignoringOtherApps: true) }
}

extension NSAlert {
    /// An app-modal alert with Waypoint brought forward first. Commands from
    /// the Dock menu and the menu bar item run while another app is active:
    /// a plain `runModal()` would open the alert behind it.
    @discardableResult
    func runModalInFront() -> NSApplication.ModalResponse {
        NSApp.bringToFront()
        return runModal()
    }
}
