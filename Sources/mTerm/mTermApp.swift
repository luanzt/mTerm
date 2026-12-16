import AppKit
import Combine
import Sparkle
import SwiftUI

enum ApplicationWindowLifecycle {
    static func shouldHide(
        candidate: NSWindow,
        mainWindow: NSWindow?
    ) -> Bool {
        candidate === mainWindow
    }
}

@MainActor
final class MTermAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private static let mainWindowFrameAutosaveName = "mTerm.mainWindow"

    private let terminalHistory: TerminalHistoryStore
    private let workspace: WorkspaceStore
    private let settings = AppSettings()
    private let terminalProcesses = TerminalProcessRegistry()
    private let remoteControl = RemoteControl()
    private let pullRequests = SessionPullRequestStore()
    private lazy var dictation = DictationController(settings: settings)
    private lazy var checkpoints = TerminalCheckpointScheduler(
        history: terminalHistory,
        isEnabled: settings.persistsScrollback,
        maxLines: { [settings] in settings.scrollbackLines })
    /// Session helper connection. Created before any pane exists so its
    /// bootstrap (reattaching survivors of the last quit) precedes shells.
    private lazy var hosting = TerminalSessionHosting(
        isEnabled: settings.quitBehavior == .keepRunning)
    private var quitAndCloseAllItem: NSMenuItem?
    /// "Quit and Close All Terminals" was chosen for this termination.
    private var closesAllTerminalsOnQuit = false
    private var isTerminating = false
    private var window: NSWindow?
    private var settingsWindow: NSWindow?
    private var keyDownMonitor: Any?
    private lazy var agentNotifications = AgentNotificationCoordinator()
    private var cancellables: Set<AnyCancellable> = []
    private let updateReminders = UpdateReminderPolicy()
    /// Set by Sparkle right before it terminates mTerm to relaunch an update.
    private var isUpdateRelaunchPending = false
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: updateReminders,
        userDriverDelegate: nil)
    private lazy var updatePreferences = UpdatePreferences(updater: updaterController.updater)

    override init() {
        let history = TerminalHistoryStore()
        terminalHistory = history
        workspace = WorkspaceStore(
            snapshotStore: WorkspaceSnapshotStore(),
            history: history)
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        updateReminders.onWillRelaunch = { [weak self] in
            self?.isUpdateRelaunchPending = true
        }
        configureCheckpoints()
        configureHosting()
        agentNotifications.start()
        agentNotifications.onOpenSession = { [weak self] sessionID in
            guard let self else { return }
            NSApp.unhide(nil)
            window?.makeKeyAndOrderFront(nil)
            workspace.openInActivePane(sessionID)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
        }
        workspace.onClaudeAttention = { [weak self] session, kind in
            self?.agentNotifications.deliver(.claude(kind), from: session)
        }
        workspace.onCodexAttention = { [weak self] session in
            self?.agentNotifications.deliver(.codex, from: session)
        }
        workspace.onCloseSession = { [weak self] sessionID in
            // Runs before the store deletes the session's saved scrollback:
            // nothing may checkpoint it again before SwiftUI dismantles it.
            self?.checkpoints.unregister(sessionID)
            self?.terminalProcesses.terminate(sessionID)
            self?.hosting.terminate(sessionID)
        }
        remoteControl.attach(to: workspace)
        pullRequests.attach(to: workspace)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        SidebarFont.registerNerdFont()
        installMainMenu()
        installApplicationShortcuts()
        let content = WorkspaceView()
            .environmentObject(workspace)
            .environmentObject(settings)
            .environmentObject(terminalProcesses)
            .environmentObject(remoteControl)
            .environmentObject(pullRequests)
            .environment(\.dictationController, dictation)
            .environment(\.terminalCheckpoints, checkpoints)
            .environment(\.terminalSessionHosting, hosting)

        let window = MTermWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "mTerm"
        // Keep the title for Window menu / Mission Control, but don't draw it in
        // the titlebar — the header stays clean.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let hosting = NSHostingView(rootView: content)
        // Do NOT let SwiftUI content drive the window size. Each SwiftTerm pane
        // reports an intrinsic width (~its column count), so by default adding a
        // second pane side-by-side doubles the hosting view's minimum width and
        // AppKit grows the window to fit — an animated resize that sweeps every
        // pane's size and storms the shells with SIGWINCH. With no sizing options
        // the window stays user-controlled and a split just divides existing space.
        hosting.sizingOptions = []
        window.contentView = hosting
        window.contentMinSize = NSSize(width: 980, height: 620)
        window.delegate = self
        window.isReleasedWhenClosed = false
        installTitlebarToggle(in: window)
        let restoredFrame = window.setFrameUsingName(
            Self.mainWindowFrameAutosaveName)
        window.setFrameAutosaveName(Self.mainWindowFrameAutosaveName)
        if !restoredFrame {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        self.window = window

        // Ask for macOS notification permission in context, the first time this
        // installation actually launches Claude or Codex inside mTerm.
        workspace.$claudeSessionIDs
            .combineLatest(workspace.$codexSessionIDs)
            .filter { !$0.isEmpty || !$1.isEmpty }
            .first()
            .sink { [weak self] _, _ in
                self?.agentNotifications.prepareAuthorization()
            }
            .store(in: &cancellables)

        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        agentNotifications.applicationDidBecomeActive()
    }

    func applicationDidResignActive(_ notification: Notification) {
        // A held dictation shortcut's key-up never arrives once focus leaves.
        dictation.applicationResignedActive()
        checkpoints.checkpointDirtyPanes()
    }

    func applicationDidHide(_ notification: Notification) {
        checkpoints.checkpointDirtyPanes()
    }

    /// Saved scrollback follows the setting: only sessions restored from the
    /// snapshot are seeded, and turning persistence off deletes what was saved.
    private func configureCheckpoints() {
        checkpoints.appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        checkpoints.workingDirectory = { [weak workspace] id in
            workspace?.session(for: id)?.workingDirectory
        }
        if settings.persistsScrollback {
            checkpoints.setRestorableSessions(workspace.restoredSessionIDs)
        } else {
            terminalHistory.purgeAll()
        }
        settings.$persistsScrollback
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.checkpoints.setEnabled(enabled)
            }
            .store(in: &cancellables)
    }

    /// "Keep Terminals Running" hosts new shells in the session helper; the
    /// setting applies to shells started after it changes. Survivors of the
    /// last quit are looked up even with it off, so they are never stranded.
    private func configureHosting() {
        hosting.snapshotScrollbackLines = { [settings] in settings.scrollbackLines }
        hosting.start(
            knownSessionIDs: Set(workspace.sessions.map(\.id)),
            pruneUnknown: workspace.canPruneUnnamedSessionState)
        settings.$quitBehavior
            .removeDuplicates()
            .sink { [weak self] behavior in
                self?.hosting.isEnabled = behavior == .keepRunning
                self?.quitAndCloseAllItem?.isHidden = behavior != .keepRunning
            }
            .store(in: &cancellables)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard ApplicationWindowLifecycle.shouldHide(
            candidate: sender,
            mainWindow: window) else { return true }
        NSApp.hide(nil)
        return false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        sender.unhide(nil)
        window?.makeKeyAndOrderFront(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        let plan = TerminationPlan.make(
            quitBehavior: settings.quitBehavior,
            isUpdateRelaunch: isUpdateRelaunchPending,
            persistsScrollback: settings.persistsScrollback,
            closesAllTerminals: closesAllTerminalsOnQuit)
        // Capture final scrollback while every process is still alive and
        // every view still exists, then stop so output produced while the
        // processes are terminated cannot overwrite it.
        if plan.writesFinalCheckpoints {
            checkpoints.writeFinalCheckpoints()
        }
        checkpoints.stop()
        workspace.prepareForTermination(plan.behavior)
        dictation.cancel()
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        guard hosting.hasHelperSessions else {
            finishTermination()
            return .terminateNow
        }
        if plan.keepsHostedSessionsRunning {
            // Untrack helper-hosted shells first: even if a detach below does
            // not complete, the helper keeps them when this app's connection
            // closes, so they must not be signalled with the rest.
            for id in hosting.sessionsKeptRunningOnQuit() {
                terminalProcesses.release(id)
            }
        }
        var didReply = false
        let reply = { [weak self] in
            guard !didReply else { return }
            didReply = true
            self?.finishTermination()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor [hosting, workspace] in
            if plan.keepsHostedSessionsRunning {
                await hosting.detachAll { workspace.agentSessionTitles[$0] }
            } else {
                await hosting.terminateAll()
            }
            reply()
        }
        // Never hold the quit hostage to an unresponsive helper.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { reply() }
        return .terminateLater
    }

    /// Stops every process still tracked (in-process shells, and helper
    /// shells unless they were handed back), then releases every SwiftTerm
    /// view so its PTY descriptors and observers are dismantled before the
    /// process exits.
    private func finishTermination() {
        terminalProcesses.terminateAll(force: true)
        window?.contentView = nil
        settingsWindow?.contentView = nil
    }

    /// Quits and stops every terminal, including the ones "Keep Terminals
    /// Running" would leave running in the session helper.
    @objc private func quitAndCloseAllTerminals(_ sender: Any?) {
        closesAllTerminalsOnQuit = true
        NSApp.terminate(sender)
    }

    @objc private func toggleSidebar(_ sender: Any?) {
        workspace.toggleSidebar()
    }

    @objc private func showFindBar(_ sender: Any?) {
        workspace.showFind()
    }

    @objc private func focusPane(_ sender: NSMenuItem) {
        workspace.focusGridPane(at: sender.tag)
    }

    @objc private func toggleFocusedPaneMaximize(_ sender: Any?) {
        workspace.toggleFocusedPaneMaximize()
    }

    @objc private func hideFocusedPane(_ sender: Any?) {
        guard let session = workspace.selectedSession else { return }
        workspace.hide(session)
    }

    @objc private func openFocusedPaneInCursor(_ sender: Any?) {
        guard let directory = workspace.focusedPaneDirectory else { return }
        CursorIntegration.open(directory: directory)
    }

    @objc private func toggleDictation(_ sender: Any?) {
        guard let sessionID = workspace.selectedSessionID else { return }
        dictation.toggle(in: sessionID)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openFocusedPaneInCursor(_:)):
            return workspace.focusedPaneDirectory != nil && CursorIntegration.applicationURL != nil
        case #selector(toggleDictation(_:)):
            return dictation.isAvailable && workspace.selectedSessionID != nil
        default:
            return true
        }
    }

    /// SwiftTerm treats Option as Meta and consumes Option-letter key events
    /// before AppKit can dispatch an Option-only menu equivalent. Handle this
    /// application shortcut ahead of the focused terminal while leaving every
    /// other Option combination available to the shell. The dictation
    /// shortcut is handled here too because Hold mode needs its key-up, which
    /// a menu key equivalent never reports.
    private func installApplicationShortcuts() {
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged]
        ) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .keyDown:
                if ApplicationKeyboardShortcut.isTogglePaneMaximize(event) {
                    workspace.toggleFocusedPaneMaximize()
                    return nil
                }
                if ApplicationKeyboardShortcut.isDictation(event),
                   event.window === window,
                   dictation.shortcutKeyDown(
                       isRepeat: event.isARepeat,
                       targetSessionID: workspace.selectedSessionID) {
                    return nil
                }
            case .keyUp:
                if event.keyCode == ApplicationKeyboardShortcut.dictationKeyCode,
                   dictation.isShortcutPressed {
                    dictation.shortcutKeyUp()
                    return nil
                }
            case .flagsChanged:
                if !event.modifierFlags.contains(.command), dictation.isShortcutPressed {
                    dictation.shortcutKeyUp()
                }
            default:
                break
            }
            return event
        }
    }

    @objc private func createOpenSession(_ sender: NSMenuItem) {
        workspace.createOpenSessionFromFocusedPane(
            asNewPane: sender.keyEquivalentModifierMask.contains(.shift)
                || settings.opensNewTerminalsInSplit)
    }

    @objc private func createWorkspaceSession(_ sender: NSMenuItem) {
        workspace.createWorkspaceSessionFromFocusedPane(
            asNewPane: sender.keyEquivalentModifierMask.contains(.shift)
                || settings.opensNewTerminalsInSplit)
    }

    @objc private func showAboutPanel(_ sender: Any?) {
        let applicationVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationVersion: applicationVersion ?? "",
            // The package uses the marketing version as CFBundleVersion too.
            // Suppress that duplicate build value so AppKit renders only
            // "Version 1.1.7", not "Version 1.1.7 (1.1.7)".
            .version: "",
        ])
    }

    @objc private func showSettings(_ sender: Any?) {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            return
        }

        let content = SettingsView()
            .environmentObject(settings)
            .environmentObject(remoteControl)
            .environmentObject(updatePreferences)
            .environment(\.dictationController, dictation)
            .environment(\.terminalCheckpoints, checkpoints)
        let hosting = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = "Settings"
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        settingsWindow = window
        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }

    /// Pin the sidebar toggle to the trailing edge of the window titlebar (next
    /// to the "MTerm" title, flush against the window's right edge).
    private func installTitlebarToggle(in window: NSWindow) {
        let button = SidebarToggleButton()
            .environmentObject(workspace)
        let hosting = NSHostingView(rootView: button)
        hosting.frame = NSRect(x: 0, y: 0, width: 36, height: 28)

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = hosting
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // Application — macOS does not synthesize this menu because mTerm builds
        // its NSMenu tree manually. In particular, the standard ⌘Q shortcut only
        // exists when an item targeting NSApplication.terminate(_:) is present.
        let applicationMenu = NSMenu(title: "mTerm")
        let aboutItem = NSMenuItem(
            title: "About mTerm",
            action: #selector(showAboutPanel(_:)),
            keyEquivalent: "")
        aboutItem.target = self
        applicationMenu.addItem(aboutItem)
        let checkForUpdatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: "")
        checkForUpdatesItem.image = NSImage(
            systemSymbolName: "arrow.triangle.2.circlepath",
            accessibilityDescription: "Check for Updates")
        checkForUpdatesItem.target = updaterController
        applicationMenu.addItem(checkForUpdatesItem)
        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(showSettings(_:)),
            keyEquivalent: ",")
        settingsItem.image = NSImage(
            systemSymbolName: "gearshape",
            accessibilityDescription: "Settings")
        settingsItem.keyEquivalentModifierMask = .command
        settingsItem.target = self
        applicationMenu.addItem(settingsItem)
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(menuItem("Hide mTerm", #selector(NSApplication.hide(_:)), "h"))

        let hideOthers = menuItem(
            "Hide Others",
            #selector(NSApplication.hideOtherApplications(_:)),
            "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        applicationMenu.addItem(hideOthers)
        applicationMenu.addItem(
            NSMenuItem(title: "Show All",
                       action: #selector(NSApplication.unhideAllApplications(_:)),
                       keyEquivalent: ""))
        applicationMenu.addItem(.separator())

        let quitItem = menuItem("Quit mTerm", #selector(NSApplication.terminate(_:)), "q")
        quitItem.target = NSApp
        applicationMenu.addItem(quitItem)
        let quitAllItem = NSMenuItem(
            title: "Quit and Close All Terminals",
            action: #selector(quitAndCloseAllTerminals(_:)),
            keyEquivalent: "q")
        quitAllItem.keyEquivalentModifierMask = [.command, .option]
        quitAllItem.target = self
        quitAllItem.isHidden = settings.quitBehavior != .keepRunning
        applicationMenu.addItem(quitAllItem)
        quitAndCloseAllItem = quitAllItem
        addSubmenu(applicationMenu, to: mainMenu)

        // File — keyboard terminal creation targets the focused pane. Shift asks
        // for another pane; a full six-pane grid replaces the focused pane.
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(terminalCreationItem(
            "New Terminal",
            #selector(createOpenSession(_:)),
            "n"))
        fileMenu.addItem(terminalCreationItem(
            "New Terminal in Split Pane",
            #selector(createOpenSession(_:)),
            "n",
            modifiers: [.command, .shift]))
        fileMenu.addItem(.separator())
        fileMenu.addItem(terminalCreationItem(
            "New Workspace Terminal",
            #selector(createWorkspaceSession(_:)),
            "t"))
        fileMenu.addItem(terminalCreationItem(
            "New Workspace Terminal in Split Pane",
            #selector(createWorkspaceSession(_:)),
            "t",
            modifiers: [.command, .shift]))
        addSubmenu(fileMenu, to: mainMenu)

        // Edit — Copy / Paste route through the responder chain (nil target) to
        // the focused terminal view, which implements them.
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(menuItem("Copy", #selector(NSText.copy(_:)), "c"))
        editMenu.addItem(menuItem("Paste", #selector(NSText.paste(_:)), "v"))
        editMenu.addItem(.separator())
        let findItem = NSMenuItem(
            title: "Find…",
            action: #selector(showFindBar(_:)),
            keyEquivalent: "f")
        findItem.keyEquivalentModifierMask = .command
        findItem.target = self
        editMenu.addItem(findItem)
        addSubmenu(editMenu, to: mainMenu)

        // View — Toggle Sidebar (⌘B).
        let viewMenu = NSMenu(title: "View")
        let toggleSidebarItem = NSMenuItem(
            title: "Toggle Sidebar",
            action: #selector(toggleSidebar(_:)),
            keyEquivalent: "b")
        toggleSidebarItem.keyEquivalentModifierMask = .command
        toggleSidebarItem.target = self
        viewMenu.addItem(toggleSidebarItem)
        addSubmenu(viewMenu, to: mainMenu)

        // Panes — maximize/restore the focused pane with ⌥F, or quick-switch
        // with ⌘1…⌘6 to the Nth pane in the grid (max 6 panes).
        let panesMenu = NSMenu(title: "Panes")
        let toggleMaximizeItem = NSMenuItem(
            title: "Toggle Pane Maximize",
            action: #selector(toggleFocusedPaneMaximize(_:)),
            keyEquivalent: "f")
        toggleMaximizeItem.keyEquivalentModifierMask = .option
        toggleMaximizeItem.target = self
        panesMenu.addItem(toggleMaximizeItem)
        let hidePaneItem = NSMenuItem(
            title: "Hide Focused Pane",
            action: #selector(hideFocusedPane(_:)),
            keyEquivalent: "w")
        hidePaneItem.keyEquivalentModifierMask = .command
        hidePaneItem.target = self
        panesMenu.addItem(hidePaneItem)
        let cursorItem = NSMenuItem(
            title: "Open Repository in Cursor",
            action: #selector(openFocusedPaneInCursor(_:)),
            keyEquivalent: "r")
        cursorItem.keyEquivalentModifierMask = .command
        cursorItem.target = self
        panesMenu.addItem(cursorItem)
        if dictation.isSupported {
            let dictationItem = NSMenuItem(
                title: "Start or Finish Dictation",
                action: #selector(toggleDictation(_:)),
                keyEquivalent: "e")
            dictationItem.keyEquivalentModifierMask = .command
            dictationItem.image = NSImage(
                systemSymbolName: "mic",
                accessibilityDescription: "Dictation")
            dictationItem.target = self
            panesMenu.addItem(dictationItem)
        }
        panesMenu.addItem(.separator())
        for n in 1...6 {
            let item = NSMenuItem(title: "Pane \(n)",
                                  action: #selector(focusPane(_:)),
                                  keyEquivalent: "\(n)")
            item.keyEquivalentModifierMask = .command
            item.tag = n - 1
            item.target = self
            panesMenu.addItem(item)
        }
        addSubmenu(panesMenu, to: mainMenu)

        NSApp.mainMenu = mainMenu
    }

    /// A menu item with a ⌘-key equivalent and a `nil` target so the action
    /// dispatches down the responder chain.
    private func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = .command
        return item
    }

    private func terminalCreationItem(
        _ title: String,
        _ action: Selector,
        _ key: String,
        modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    private func addSubmenu(_ menu: NSMenu, to mainMenu: NSMenu) {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        mainMenu.addItem(item)
    }
}

enum ApplicationKeyboardShortcut {
    /// Hardware key code 3 is the ANSI F key. Matching the physical key keeps
    /// the shortcut stable when Option changes the produced character (for
    /// example, Option-F produces ƒ on the U.S. keyboard layout).
    static func isTogglePaneMaximize(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags
            .intersection([.command, .control, .option, .shift])
        return event.keyCode == 3 && modifiers == .option
    }

    /// Hardware key code 14 is the ANSI E key, matched physically like ⌥F.
    static let dictationKeyCode: UInt16 = 14

    static func isDictation(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags
            .intersection([.command, .control, .option, .shift])
        return event.keyCode == dictationKeyCode && modifiers == .command
    }
}
