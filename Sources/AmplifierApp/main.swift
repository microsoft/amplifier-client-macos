#if os(macOS)
import AppKit
import Carbon
import ClientCore
import HostSetupKit
import InkOverlayKit
import PackageInstallerKit
import WorkspaceKit
import CryptoKit
import Darwin
import Security
import UserNotifications

enum Keychain {
    static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.microsoft.amplifier.macos",
         kSecAttrAccount as String: account]
    }
    static func read(_ account: String) throws -> String? {
        var q = query(account); q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return token
    }
    static func remove(for account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
    static func removeNativeCredentials() throws {
        let scope: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.microsoft.amplifier.macos"]
        let status = SecItemDelete(scope as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        var readback = scope
        readback[kSecReturnAttributes as String] = true
        readback[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(readback as CFDictionary, &result) == errSecItemNotFound else {
            throw CompanionError.uncertain
        }
    }
    static func save(_ token: String, for account: String) throws {
        let q = query(account), data = Data(token.utf8)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = q; add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

private struct SystemKeychainStore: CredentialStore {
    func read(_ account: String) throws -> String? { try Keychain.read(account) }
    func save(_ token: String, for account: String) throws { try Keychain.save(token, for: account) }
    func remove(for account: String) throws { try Keychain.remove(for: account) }
}

@MainActor final class AppController: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuDelegate, NSMenuItemValidation {
    // App-owned connection and delivery state is shared by every native surface.
    private let defaults = UserDefaults.standard
    private let updater = AppUpdater()
    private let workspaces = WorkspaceWindows()
    private lazy var credentialCoordinator = makeCredentialCoordinator()
    private var localOperation = false
    private var observingLocalService = false
    private var localSnapshot: InstalledHostSnapshot?
    private var lastLocalObservation: Date?
    private var localServiceRevision = 0
    private var localStatus = "Checking this Mac’s service…"
    private var maintenanceBusy = false
    private var maintenanceReading = false
    private var maintenanceRevision = 0
    private var maintenanceMessage = "Service updates have not been checked."
    private var explicitQuit = false
    private let savedMessagesMenu = NSMenu(title: "Saved messages")
    private let recentWindowsMenu = NSMenu(title: "Recent Windows")
    private var recentWindowsMenuDelegate: MenuOpenDelegate?
    private var reopenLastWindowsMenuItem: NSMenuItem?
    private var windowHistory = WorkspaceWindowHistory()
    /// Volatile in-memory labels for windows observed during this process only.
    /// Never persisted to Preferences; cleared on removal, Clear Recent, or exit.
    private var sessionWindowLabels: [String: String] = [:]
    private var historySaveTask: Task<Void, Never>?
    private var restoringWindows = false
    private var hasOpenedWorkspaceSinceLaunch = false
    private var startupWindow: WorkspaceStartupWindow?
    private var shutdownWindow: WorkspaceShutdownWindow?
    private var quitting = false
    private var terminating = false
    private var exitingForSoftwareRemoval = false
    private let journalURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Amplifier for Mac/journal.json")
    private var journal = Journal()
    private var dismissals = SharedDismissals()
    private var syncingDismissals = Set<String>()
    private var dismissalURL: URL { journalURL.deletingLastPathComponent().appendingPathComponent("dismissals.json") }
    private var storageReady = false
    private var clientStore: NativeClientStore?
    private var registry = ServiceRegistry()
    private var registryReady = false
    private var connections: [String: ServiceConnection] = [:]
    private var orderedConnections: [ServiceConnection] { registry.services.compactMap { connections[$0.id] } }
    private var online: [ServiceConnection] { orderedConnections.filter { $0.connected } }
    private var selected: ServiceConnection? { registry.preferredID.flatMap { connections[$0] } ?? orderedConnections.first }
    private var bubbleTargets: [String: ServiceTarget] = [:]
    private var composerTargets: [String: ServiceTarget] = [:]
    private var nextDetailService = 0
    private var sends = Set<String>()
    private var notificationWaits = Set<String>()
    private var status = "Not connected"
    private var connected: Bool { !online.isEmpty }
    private var connecting: Bool { orderedConnections.contains { $0.connecting } }
    private var notificationStatus = "Checking notification permission…"
    private var notificationError: String?
    private var item: NSStatusItem!
    private var updateMenuItem: NSMenuItem?
    private let menuAttention = AttentionDot()
    private var panel: TempoPanel!
    private var surface: TempoSurface!
    private var sprite: SpriteView!
    private let settingsContents = NSMapTable<NSWindow, SettingsContent>.weakToWeakObjects()
    private var allSettings: [SettingsContent] { settingsContents.objectEnumerator()?.allObjects as? [SettingsContent] ?? [] }
    private var settings: SettingsContent? { workspaces.settingsWindow.flatMap { settingsContents.object(forKey: $0) } }
    private var hostSetup: HostSetupWindow?
    private var hostConnection: HostConnectionWindow?
    private var composer: TempoComposer?
    private var positioning = false
    private let bubbles = TempoBubbles()
    private let noticeVisibility = TempoNoticeVisibility()
    private var noticeOptions: TempoNoticeMenu?
    private var companionViewMenuItem: NSMenuItem?
    private let editInkMenuItems = NSHashTable<NSMenuItem>.weakObjects()
    private let webInspectorMenuItems = NSHashTable<NSMenuItem>.weakObjects()
    private let webInspectorEnvironmentOverride = WebInspectorPolicy.environmentOverride()
    private var webInspectorEnabled: Bool {
        webInspectorEnvironmentOverride ?? defaults.bool(forKey: WebInspectorPolicy.defaultsKey)
    }
    private var webInspectorLocked: Bool {
        webInspectorEnvironmentOverride != nil || defaults.objectIsForced(forKey: WebInspectorPolicy.defaultsKey)
    }
    private lazy var inkOverlay = InkOverlayController()
    private lazy var voicePill = VoiceOverlayPillController()
    private var lastVoiceHUDState: WorkspaceVoiceHUDState = .hidden
    private var hostInkBridge: HostInkBridge?
    private weak var hostInkClient: HostClient?
    private var synchronizingHostInk = false
    private let hotkeys = GlobalHotkeyManager()
    private let globalInkShortcutMenuItems = NSHashTable<NSMenuItem>.weakObjects()
    private var inkShortcutFailures: [String: HotkeyRegistrationError] = [:]
    private let pttHotkeys = GlobalHotkeyManager()
    private let pushToTalkShortcutMenuItems = NSHashTable<NSMenuItem>.weakObjects()
    private var pushToTalkShortcutFailures: [String: HotkeyRegistrationError] = [:]
    private var shortcutsWindow: GlobalShortcutsWindow?
    private var shortcutRecordingSuspended = false
    private var bubblesOpen = false
    private var companionToggleTitle: String {
        defaults.bool(forKey: "hideTempo") ? "Show Desktop Companion" : "Hide Desktop Companion"
    }
    private var editInkToggleTitle: String {
        inkOverlay.store.mode == .editInk ? "Finish Editing Ink" : "Edit Ink Overlay"
    }
    func applyInkEvent(_ event: InkEvent) { inkOverlay.apply(event: event) }
    func setControlLeaseActive(_ active: Bool) { inkOverlay.setControlLeaseActive(active) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        installApplicationMenu()
        workspaces.setWebInspectorEnabled(webInspectorEnabled)
        workspaces.manageConnections = { [weak self] in self?.showServiceSettings() }
        workspaces.makeLocalSettings = { [unowned self] window in self.makeSettings(in: window) }
        workspaces.localMaintenance = { [weak self] service in
            guard let self, self.registryReady, let local = service.managedLocal,
                  !service.paused, let managed = try? self.registry.managedWorkspace() else { return false }
            return managed == service && managed.managedLocal == local
        }
        workspaces.onWindowClosed = { [weak self] closed in
            guard let self, !self.terminating else { return }
            self.historySaveTask?.cancel(); self.historySaveTask = nil
            // Revalidate against current registrations so deferred download
            // closes can never resurrect a removed or host-changed computer.
            guard let validClosed = closed.pruned(against: self.registry.services) else { return }
            let remaining = self.restoringWindows ? [] : self.workspaces.openWorkSnapshots()
            self.windowHistory.recordClosed(validClosed, remainingOpen: remaining)
            self.windowHistory.save(to: self.defaults)
        }
        workspaces.onWindowsChanged = { [weak self] in
            self?.scheduleWindowHistorySave()
        }
        workspaces.onActiveTitleChanged = { [weak self] viewID, rawTitle, serviceName in
            guard let self else { return }
            if let clean = SavedWorkspaceWindow.cleanSessionLabel(rawTitle, serviceName: serviceName) {
                self.sessionWindowLabels[viewID] = clean
            } else {
                self.sessionWindowLabels.removeValue(forKey: viewID)
            }
        }
        updater.changed = { [weak self] in
            guard let self else { return }
            self.updateMenuItem?.title = self.updater.updateMenuTitle
            self.allSettings.forEach { $0.refreshDesktopUpdates() }
        }
        updater.readChannel = { [weak self] target in
            guard let self, self.registryReady, !self.quitting, !self.explicitQuit else { throw CompanionError.changedService }
            guard let local = try self.registry.managedWorkspace()?.managedLocal else {
                guard OnlineBootstrap.bundledResources != nil else { throw CompanionError.changedService }
                return try SavedUpdateChannel.defaultChannel(target: target)
            }
            let data = try await Task.detached { try HostSetupRunner.channel(installation: local) }.value
            guard !self.quitting, !self.explicitQuit,
                  try self.registry.managedWorkspace()?.managedLocal == local else { throw CompanionError.changedService }
            return try SavedUpdateChannel(data: data, installation: local, target: target)
        }
        updater.prepareRelaunch = { [weak self] in
            await self?.prepareAppUpdateRestart() ?? .blocked(WorkspaceRestartRefusal(.unavailable))
        }
        updater.cancelRelaunch = { [weak self] in await self?.workspaces.cancelRestart() }
        updater.showRelaunchRefusal = { [weak self] in self?.showRestartRefusal($0) }
        do {
            do { clientStore = try NativeClientStore(folder: journalURL.deletingLastPathComponent()) }
            catch { NSApp.terminate(nil); return }
            ClientFirstRun.apply(defaults, existingFiles: FileManager.default.fileExists(atPath: journalURL.path))
            journal = try Journal.load(from: journalURL)
            dismissals = try SharedDismissals.load(from: dismissalURL); storageReady = true
        }
        catch { status = "Saved replies could not be read. Open Settings for details." }
        do {
            registry = try ServiceRegistry.load(data: defaults.data(forKey: ServiceRegistry.defaultsKey),
                legacyAddress: defaults.string(forKey: "endpoint"), legacyPaused: defaults.bool(forKey: "connectionPaused"))
            defaults.set(try JSONEncoder().encode(registry), forKey: ServiceRegistry.defaultsKey)
            registryReady = true
        } catch { status = "Saved services could not be read. Existing credentials and replies are kept." }
        windowHistory = WorkspaceWindowHistory.load(from: defaults)
        UNUserNotificationCenter.current().delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
            textInputButtonTitle: "Send", textInputPlaceholder: "Reply to this chat")
        let open = UNNotificationAction(identifier: "open", title: "Open chat", options: [.foreground])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: "response", actions: [reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: "attention", actions: [open], intentIdentifiers: [])])
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let url = Bundle.module.url(forResource: "MenuBarIcon@2x", withExtension: "png", subdirectory: "Resources"),
           let logo = NSImage(contentsOf: url) {
            logo.size = NSSize(width: 18, height: 18); logo.isTemplate = true
            logo.accessibilityDescription = "Amplifier"; item.button?.image = logo
        }
        if let button = item.button {
            menuAttention.translatesAutoresizingMaskIntoConstraints = false
            menuAttention.isHidden = true; menuAttention.setAccessibilityElement(false)
            button.addSubview(menuAttention)
            // Pin to the visual lower-right, independent of NSButton’s flipped coordinates.
            NSLayoutConstraint.activate([
                menuAttention.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 7),
                menuAttention.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -1),
                menuAttention.widthAnchor.constraint(equalToConstant: 10),
                menuAttention.heightAnchor.constraint(equalToConstant: 10)
            ])
        }
        panel = TempoPanel(contentRect: NSRect(origin: NSPoint(x: 80, y: 100), size: TempoSurface.size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true; panel.level = TempoWindows.avatar
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.hidesOnDeactivate = false; panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setFrameAutosaveName("TempoPosition")
        panel.setContentSize(TempoSurface.size)
        sprite = SpriteView(frame: panel.contentView!.bounds)
        sprite.open = { [weak self] in self?.openHost() }
        surface = TempoSurface(artwork: sprite)
        bubbles.artworkFrame = { [weak self] in
            guard let self, let sprite = self.sprite, let panel = self.panel else { return nil }
            return panel.convertToScreen(sprite.convert(sprite.visibleArtworkBounds, to: nil))
        }
        surface.onChat = { [weak self] in self?.showComposer() }
        surface.onActivity = { [weak self] anchor in self?.showActivity(anchor) }
        noticeVisibility.regions = { [weak self] in
            guard let self, self.panel.isVisible else { return [] }
            var regions = [self.panel.frame]
            if self.bubbles.window.isVisible { regions.append(self.bubbles.window.frame) }
            return regions
        }
        noticeVisibility.onChange = { [weak self] in
            guard let self else { return }
            self.allSettings.forEach { $0.updateNoticeVisibility() }
            self.refreshBubbles(); self.requestVisibleDetails()
        }
        surface.installContextMenu(makeOptionsMenu())
        panel.onEscape = { [weak self] in
            self?.noticeVisibility.dismiss(); self?.surface.dismissControls()
        }
        panel.contentView = surface
        // A wider control strip must remain reachable after restoring an old position.
        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: min(max(panel.frame.minX, visible.minX), visible.maxX - panel.frame.width),
                                         y: min(max(panel.frame.minY, visible.minY), visible.maxY - panel.frame.height)))
        }
        NotificationCenter.default.addObserver(self, selector: #selector(positionBubbles), name: NSWindow.didMoveNotification, object: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(positionBubbles), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        inkOverlay.onMenuStateChanged = { [weak self] in self?.rebuildMenu() }
        inkOverlay.additionalOverlayWindowIDs = { [weak self] in
            self?.voicePill.overlayWindowID.map { [$0] } ?? []
        }
        voicePill.onMicAction = { [weak self] in self?.workspaces.toggleVoicePillMic() }
        voicePill.onReplyModeAction = { [weak self] in self?.workspaces.toggleVoicePillReplyMode() }
        voicePill.onStopAction = { [weak self] in self?.workspaces.endActiveVoiceCall() }
        voicePill.onDismissAction = { [weak self] in self?.workspaces.dismissVoiceHUD() }
        voicePill.onNoticeExpired = { [weak self] in
            self?.lastVoiceHUDState = .hidden
            self?.workspaces.clearVoiceNoticeIfCurrent()
        }
        workspaces.onVoiceHUDStateChanged = { [weak self] state in
            self?.syncVoicePill(state)
        }
        configureGlobalInkShortcuts()
        configurePushToTalkShortcut()
        applyAppearance(); rebuildMenu()
        refreshNotificationSettings()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake),
            name: NSWorkspace.didWakeNotification, object: nil)
        updater.start()
        connect()
        do {
            if try workspaces.restoreRestart(defaults: defaults) {
                hasOpenedWorkspaceSinceLaunch = true
                refreshLocalService(); return // Observe only; never auto-start after an app-only restart.
            }
        } catch { showLocalError(error); return }
        refreshLocalService()
        let opensWorkspace = LaunchIntent.opensWorkspace(userInfo: notification.userInfo,
            appleEvent: NSAppleEventManager.shared().currentAppleEvent)
        if consumeInstalledComputer(open: opensWorkspace) { return }
        if registry.services.isEmpty && opensWorkspace {
            if HostSetupRunner.available {
                hostSetup = HostSetupWindow { [weak self] address in
                    guard let self else { return }
                    self.showSettings()
                    if let address { self.settings?.connectLocalHost(address) }
                    else { self.settings?.showConnection() }
                }
                hostSetup?.showWindow(nil); NSApp.activate(ignoringOtherApps: true)
            } else if let bundled = OnlineBootstrap.bundledResources {
                promptThinSetup(resources: bundled)
            } else { showLocalComputer() }
        } else if opensWorkspace {
            openHost()
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !quitting else { shutdownWindow?.show(); return false }
        if consumeInstalledComputer(open: true) { return false }
        if !flag { openHost() }
        return false
    }
    private func installApplicationMenu() {
        let root = NSMenu()
        func section(_ title: String) -> NSMenu {
            let item = root.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title); item.submenu = menu; return menu
        }
        let app = section("Amplifier")
        app.addItem(withTitle: "About Amplifier", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        updateMenuItem = app.addItem(withTitle: updater.updateMenuTitle, action: #selector(showUpdateSettings), keyEquivalent: "")
        updateMenuItem?.target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Amplifier", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Amplifier", action: #selector(quitAmplifier), keyEquivalent: "q").target = self
        let file = section("File")
        file.addItem(withTitle: "New Window", action: #selector(newWorkspace), keyEquivalent: "n").target = self
        let reopenLast = file.addItem(withTitle: "Reopen Last Windows", action: #selector(reopenLastWindows), keyEquivalent: "t")
        reopenLast.keyEquivalentModifierMask = [.command, .shift]
        reopenLast.target = self
        reopenLastWindowsMenuItem = reopenLast
        let recentDelegate = MenuOpenDelegate { [weak self] in self?.rebuildRecentWindowsMenu() }
        recentWindowsMenuDelegate = recentDelegate
        recentWindowsMenu.delegate = recentDelegate
        file.addItem(withTitle: "Recent Windows", action: nil, keyEquivalent: "").submenu = recentWindowsMenu
        file.addItem(.separator())
        file.addItem(withTitle: "New Quick Message…", action: #selector(newQuickMessage), keyEquivalent: "").target = self
        file.addItem(withTitle: "Open in Browser", action: #selector(openInBrowser), keyEquivalent: "").target = self
        file.addItem(withTitle: "Switch Computer…", action: #selector(switchWorkspaceComputer), keyEquivalent: "").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = section("Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"),
                                    ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                                    ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let view = section("View")
        for (title, action, key) in [("Reload", "reloadPage:", "r"), ("Zoom In", "zoomIn:", "+"),
                                    ("Zoom Out", "zoomOut:", "-"), ("Actual Size", "actualSize:", "0")] {
            view.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        view.addItem(withTitle: "Back", action: NSSelectorFromString("goBack"), keyEquivalent: "[")
        view.addItem(withTitle: "Forward", action: NSSelectorFromString("goForward"), keyEquivalent: "]")
        let saved = view.addItem(withTitle: "Saved messages", action: nil, keyEquivalent: "")
        saved.submenu = savedMessagesMenu
        view.addItem(.separator())
        let companionToggle = view.addItem(withTitle: companionToggleTitle, action: #selector(toggleTempo), keyEquivalent: "d")
        companionToggle.keyEquivalentModifierMask = [.option, .command]
        companionToggle.target = self
        companionViewMenuItem = companionToggle
        view.addItem(withTitle: "Customize Companion…", action: #selector(showCompanionSettings), keyEquivalent: "").target = self
        view.addItem(.separator())
        let editInk = view.addItem(withTitle: editInkToggleTitle, action: #selector(toggleEditInk), keyEquivalent: "")
        applyMenuShortcut(for: .toggleEditInk, to: editInk)
        editInk.target = self
        editInkMenuItems.add(editInk)
        let copyInk = view.addItem(withTitle: "Copy Ink", action: #selector(copyInkOverlay), keyEquivalent: "")
        copyInk.target = self
        let clearInk = view.addItem(withTitle: "Clear Ink Overlay", action: #selector(clearInkOverlay), keyEquivalent: "")
        clearInk.target = self
        addGlobalInkShortcutItem(to: view)
        let window = section("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        let help = section("Help")
        help.addItem(withTitle: "Amplifier Help", action: #selector(showHelp), keyEquivalent: "").target = self
        help.addItem(withTitle: "Send Feedback…", action: #selector(showFeedback), keyEquivalent: "").target = self
        help.addItem(.separator())
        help.addItem(withTitle: "Troubleshooting", action: nil, keyEquivalent: "").submenu = troubleshootingMenu()
        NSApp.helpMenu = help
        NSApp.windowsMenu = window; NSApp.mainMenu = root
    }
    private func troubleshootingMenu(includeServiceControls: Bool = false) -> NSMenu {
        let menu = NSMenu(title: "Troubleshooting")
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Connection Details…", action: #selector(showConnectionDetails), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Repair This Mac…", action: #selector(repairThisMac), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let inspector = menu.addItem(withTitle: "Allow Safari Web Inspector", action: #selector(toggleWebInspector), keyEquivalent: "")
        inspector.target = self
        webInspectorMenuItems.add(inspector)
        refreshWebInspectorMenuItems()
        if includeServiceControls {
            let commands = localServiceActions
            if !commands.isEmpty { menu.addItem(.separator()) }
            for command in commands {
                let row = menu.addItem(withTitle: command.capitalized + " Amplifier", action: #selector(changeLocalService(_:)), keyEquivalent: "")
                row.representedObject = command; row.target = self
            }
        }
        return menu
    }
    private func refreshWebInspectorMenuItems() {
        let enabled = webInspectorEnabled
        let locked = webInspectorLocked
        let title: String
        if webInspectorEnvironmentOverride != nil {
            title = "Allow Safari Web Inspector (via environment)"
        } else if defaults.objectIsForced(forKey: WebInspectorPolicy.defaultsKey) {
            title = "Allow Safari Web Inspector (managed)"
        } else {
            title = "Allow Safari Web Inspector"
        }
        for item in webInspectorMenuItems.allObjects {
            item.title = title
            item.state = enabled ? .on : .off
            item.isEnabled = !locked
        }
    }
    @objc private func toggleWebInspector() {
        guard !webInspectorLocked else {
            refreshWebInspectorMenuItems()
            return
        }
        let next = !webInspectorEnabled
        WebInspectorPolicy.setEnabled(next, in: defaults)
        // Always apply the effective read-back policy so managed preferences or
        // launch arguments can never leave live web views out of sync with the menu.
        let effective = webInspectorEnabled
        workspaces.setWebInspectorEnabled(effective)
        allSettings.forEach { $0.setWebInspectorEnabled(effective) }
        refreshWebInspectorMenuItems()
    }
    func applicationWillTerminate(_ notification: Notification) {
        credentialCoordinator.cancelPending()
        allSettings.forEach { $0.cancelPendingConnectionOperation() }
        pttHotkeys.unregisterAll() // A held shortcut cancels; it must never commit on quit.
        hotkeys.unregisterAll()
        hostInkBridge?.stop()
        hostInkBridge = nil
        inkOverlay.shutdown()
        workspaces.stopVoiceHUD()
        voicePill.shutdown()
        for connection in orderedConnections { connection.stop() }
        clientStore = nil
    }
    private func makeCredentialCoordinator() -> ConnectionCredentialCoordinator {
        ConnectionCredentialCoordinator(
            store: SystemKeychainStore(),
            hooks: .init(
                isReady: { [weak self] in
                    guard let self else { return (false, false, true) }
                    return (self.registryReady, self.storageReady, self.quitting)
                },
                currentRegistry: { [weak self] in self?.registry ?? ServiceRegistry() },
                hasConnection: { [weak self] id in self?.connections[id] != nil },
                requireIdle: { [weak self] address in
                    guard let self else { throw CompanionError.uncertain }
                    try self.requireIdle(address)
                },
                saveRegistry: { [weak self] next in
                    guard let self else { throw CompanionError.uncertain }
                    try self.saveRegistry(next)
                },
                applyConnected: { [weak self] record in
                    guard let self else { return }
                    let state = self.connections[record.id] ?? ServiceConnection(record)
                    self.connections[record.id] = state; state.registration = record
                    state.onSnapshot = { [weak self] state, value, client in self?.receive(value, client: client, state: state) }
                    state.onChange = { [weak self] in self?.rebuildMenu() }
                    self.start(state); self.rebuildMenu()
                },
                applyPaused: { [weak self] record in
                    guard let self, let state = self.connections[record.id] else { return }
                    state.registration = record; self.start(state); self.rebuildMenu()
                },
                applyResumed: { [weak self] record in
                    guard let self, let state = self.connections[record.id] else { return }
                    state.registration = record; self.start(state); self.rebuildMenu()
                },
                applyForgotten: { [weak self] id in
                    guard let self else { return }
                    self.connections[id]?.stop(); self.connections.removeValue(forKey: id); self.rebuildMenu()
                },
                reportRollbackFailure: { [weak self] _, error in
                    guard let self else { return }
                    self.allSettings.forEach { $0.reportCredentialRollbackFailure(error) }
                }
            )
        )
    }
    @objc private func wake() { connect(); refreshLocalService(force: true) }
    private func persist() throws {
        guard storageReady else { throw NSError(domain: "Companion", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Saved replies could not be loaded. Keep the journal file for recovery; no reply was sent."] ) }
        try journal.save(to: journalURL)
    }
    private func saveRegistry(_ next: ServiceRegistry) throws {
        guard registryReady else { throw CompanionError.uncertain }
        defaults.set(try JSONEncoder().encode(next), forKey: ServiceRegistry.defaultsKey)
        registry = next
        pruneWindowHistory()
    }
    private func serviceTitle(_ state: ServiceConnection) -> String {
        let name = state.registration.displayName
        return registry.services.filter { $0.displayName == name }.count > 1
            ? name + " (" + state.registration.address + ")" : name
    }
    private func connect() {
        guard registryReady, storageReady else { rebuildMenu(); return }
        pruneWindowHistory()
        do { try persist() } catch { status = error.localizedDescription; rebuildMenu(); return }
        for record in registry.services {
            let state = connections[record.id] ?? ServiceConnection(record)
            connections[record.id] = state; state.registration = record
            state.onSnapshot = { [weak self] state, value, client in self?.receive(value, client: client, state: state) }
            state.onChange = { [weak self] in self?.rebuildMenu() }
            start(state)
        }
        rebuildMenu()
    }
    private func start(_ state: ServiceConnection) {
        let coordinator = credentialCoordinator
        state.start(clientID: journal.clientID, token: { address in
            try await coordinator.readCredential(for: address)
        })
    }
    private func synchronizeHostInkBridge() {
        guard !synchronizingHostInk else { return }
        synchronizingHostInk = true
        defer { synchronizingHostInk = false }
        // Only the selected, attached local host owns ink on this Mac. Remote
        // computers and browser-only registrations never gain native authority.
        guard let state = selected, !state.registration.paused,
              state.registration.managedLocal != nil ||
                ["localhost", "127.0.0.1", "[::1]", "::1"].contains(state.registration.endpoint.url.host ?? ""),
              let client = state.client else {
            hostInkBridge?.stop()
            hostInkBridge = nil
            hostInkClient = nil
            return
        }
        // Keep an established bridge through transient observation failures;
        // stopping it here would incorrectly release an active host lease.
        if hostInkClient === client { return }
        hostInkBridge?.stop()
        hostInkBridge = nil
        hostInkClient = nil
        guard state.connected else { return } // Includes successful native attach + identity check.
        let bridge = HostInkBridge(configuration: .init(
            baseURL: client.endpoint.url, headers: client.authenticatedHeaders), controller: inkOverlay)
        hostInkClient = client
        hostInkBridge = bridge
        bridge.start()
    }
    private func receive(_ value: ObservationSnapshot, client: HostClient, state: ServiceConnection) {
        let receiptStates = value.items.compactMap(\.dismissal) + value.sessions.compactMap(\.dismissal)
        let value = value.visibleChats { id in
            self.journal.follows(id, endpoint: client.endpoint.url.absoluteString, hostIdentity: value.hostIdentity)
        }
        guard connections[state.registration.id] === state, state.owns(client) else { return }
        if state.registration.hostIdentity == nil {
            var next = registry
            guard let record = next.identify(state.registration.id, hostIdentity: value.hostIdentity) else { return }
            do { try saveRegistry(next); state.registration = record }
            catch { state.stop(); state.status = error.localizedDescription; rebuildMenu(); return }
        }
        state.latest = value
        var synced = dismissals
        synced.reconcile(receiptStates, service: state.registration)
        // Preserve only exact observed legacy attention intent. Local work labels
        // cannot be guessed into a canonical activity fingerprint.
        var legacy = defaults.dictionary(forKey: "dismissedTempoNotices") as? [String: String] ?? [:]
        let prefix = state.registration.address + "|" + value.hostIdentity + "|"
        do {
            for item in value.items where legacy[prefix + item.key] == item.key {
                if let descriptor = item.dismissal { _ = try synced.enqueue(descriptor, service: state.registration); legacy.removeValue(forKey: prefix + item.key) }
            }
            if synced.entries != dismissals.entries { try synced.save(to: dismissalURL); dismissals = synced }
            defaults.set(legacy, forKey: "dismissedTempoNotices")
        } catch { state.dismissalStatus = "Couldn't save dismissal synchronization" }
        syncDismissals(state)
        let keys = Set(value.items.map(\.key))
        state.previews = state.previews.filter { keys.contains($0.key) }
        state.previewAttempts.formIntersection(keys)
        let working = Set(value.sessions.filter { $0.isWorking }.map(\.id))
        state.workLabels = state.workLabels.filter { working.contains($0.key) }
        state.status = value.workingCount > 0 ? "\(value.workingCount) working" : "Ready"
        var next = journal
        let alerts = next.observe(value, endpoint: client.endpoint.url.absoluteString,
            enabled: defaults.bool(forKey: "notifications"), pinnedOnly: !defaults.bool(forKey: "notifyAll"))
        do {
            // Persist the seen ledger before any OS side effect.
            if next.seen != journal.seen { try next.save(to: journalURL) }
            journal = next
            for alert in alerts {
                Task {
                    let preview = await responsePreview(alert, client: client, snapshot: value, state: state)
                    guard state.owns(client), state.connected else { return }
                    self.deliver(alert, snapshot: value, endpoint: client.endpoint, preview: preview, serviceName: self.serviceTitle(state))
                }
            }
        } catch { status = "Could not save notification state; notifications paused." }
        rebuildMenu()
        // Only visible running work requests bounded tool labels.
        requestVisibleDetails()
    }
    private func deliver(_ alert: AttentionItem, snapshot: ObservationSnapshot, endpoint: Endpoint, preview: String?, serviceName: String) {
        let content = UNMutableNotificationContent()
        let presentation = NotificationPresentation(chatTitle: alert.title, summary: alert.summary, preview: preview,
            serviceName: serviceName, serviceCount: registry.services.count)
        content.title = presentation.title; content.subtitle = presentation.subtitle; content.body = presentation.body
        content.categoryIdentifier = alert.allowsReply ? "response" : "attention"
        content.threadIdentifier = presentation.threadIdentifier
        content.userInfo = ["endpoint": endpoint.url.absoluteString, "host": snapshot.hostIdentity,
                            "session": alert.sessionId, "replyAllowed": alert.allowsReply]
        let key = try! JSONEncoder().encode([endpoint.url.absoluteString, snapshot.hostIdentity, alert.key])
        let id = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { [weak self] error in
            Task { @MainActor in self?.recordNotificationResult(error) }
        }
    }
    private func recordNotificationResult(_ error: Error?) {
        notificationError = error?.localizedDescription
        refreshNotificationSettings()
    }
    private func refreshNotificationSettings() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            Task { @MainActor in
                guard let self else { return }
                switch settings.authorizationStatus {
                case .authorized: self.notificationStatus = settings.alertSetting == .enabled
                    ? "Desktop notifications allowed" : "Desktop banners disabled in macOS"
                case .denied: self.notificationStatus = "Desktop notifications blocked in macOS"
                case .notDetermined: self.notificationStatus = "Desktop notification permission not granted yet"
                case .provisional: self.notificationStatus = "Quiet notifications only; enable banners in macOS"
                @unknown default: self.notificationStatus = "Check macOS notification settings"
                }
                let diagnostic: [String: Any] = ["checkedAt": ISO8601DateFormatter().string(from: Date()),
                    "authorization": settings.authorizationStatus.rawValue,
                    "alerts": settings.alertSetting.rawValue,
                    "notificationCenter": settings.notificationCenterSetting.rawValue,
                    "enabledInAmplifier": self.defaults.bool(forKey: "notifications"),
                    "lastDeliveryError": self.notificationError ?? ""]
                let path = self.journalURL.deletingLastPathComponent().appendingPathComponent("notification-status.json")
                if let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.sortedKeys]) {
                    try? data.write(to: path, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                }
                self.rebuildMenu()
            }
        }
    }
    @objc private func testNotification() {
        let content = UNMutableNotificationContent()
        let presentation = NotificationPresentation(chatTitle: "Amplifier",
            summary: "Desktop notifications are working. This is a test; no chat message was sent.")
        content.title = presentation.title; content.subtitle = presentation.subtitle; content.body = presentation.body
        content.threadIdentifier = presentation.threadIdentifier
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "tempo-test-" + UUID().uuidString,
            content: content, trigger: nil)) { [weak self] error in
                Task { @MainActor in self?.recordNotificationResult(error) }
            }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            defer { completionHandler() }
            let info = response.notification.request.content.userInfo
            guard let endpoint = info["endpoint"] as? String, let hostID = info["host"] as? String,
                  let sessionID = info["session"] as? String else { return }
            if let text = response as? UNTextInputNotificationResponse, info["replyAllowed"] as? Bool == true,
               !text.userText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do {
                    try persist()
                    var next = journal
                    let (entry, isNew) = next.enqueue(notificationID: response.notification.request.identifier,
                        endpoint: endpoint, hostIdentity: hostID, sessionID: sessionID, text: text.userText)
                    try next.save(to: journalURL) // Commit before publishing the in-memory outbox.
                    journal = next
                    if isNew { deliverNotificationReply(entry) }
                } catch { status = error.localizedDescription; rebuildMenu() }
            } else if !quitting, response.actionIdentifier != UNNotificationDismissActionIdentifier {
                if let service = registry.service(address: endpoint), service.hostIdentity == hostID {
                    workspaces.open(service, chat: sessionID)
                }
            }
        }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
    private func deliverNotificationReply(_ entry: PendingReply) {
        guard !quitting else { status = "Reply saved. Use Retry when you’re ready."; rebuildMenu(); return }
        guard notificationWaits.insert(entry.id).inserted else { return }
        Task { @MainActor in
            defer { notificationWaits.remove(entry.id); rebuildMenu() }
            let deadline = Date().addingTimeInterval(30)
            while !Task.isCancelled {
                let state = orderedConnections.first { $0.registration.address == entry.endpoint }
                let decision = NotificationDelivery.decision(for: entry,
                    endpoint: state?.registration.address, hostIdentity: state?.latest?.hostIdentity,
                    connected: state?.connected == true, paused: state?.registration.paused ?? true, expired: Date() >= deadline)
                switch decision {
                case .send:
                    notificationWaits.remove(entry.id); send(entry); return
                case .keepSaved:
                    status = "Reply saved. Connect to its host, then use Retry."; return
                case .wait:
                    if status != "Connecting to deliver your reply…" {
                        status = "Connecting to deliver your reply…"; rebuildMenu()
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
    }
    private func send(_ entry: PendingReply) {
        guard !quitting,
              let state = orderedConnections.first(where: { $0.registration.address == entry.endpoint }),
              state.connected, !state.registration.paused, state.latest?.hostIdentity == entry.hostIdentity,
              let host = state.client, !sends.contains(entry.id), !notificationWaits.contains(entry.id) else { status = "Reply saved. Connect to its host, then use Retry."; rebuildMenu(); return }
        do { try persist() } catch { status = error.localizedDescription; rebuildMenu(); return }
        sends.insert(entry.id); status = "Sending reply…"; rebuildMenu()
        Task {
            do {
                try await host.send(entry)
                journal.mark(entry.id, "accepted"); try persist()
                status = "Reply accepted by the host"
            } catch {
                journal.mark(entry.id, "unconfirmed")
                do { try persist(); status = error.localizedDescription }
                catch { status = "Reply delivery is unconfirmed; its recovery record could not be updated." }
            }
            sends.remove(entry.id); rebuildMenu()
        }
    }
    private var localServiceActions: [String] {
        guard !quitting, !workspaces.restarting, !maintenanceBusy, !localOperation, registryReady,
              let saved = try? registry.managedWorkspace(), let local = saved.managedLocal,
              !saved.paused, let snapshot = localSnapshot, snapshot.installation == local, snapshot.registered else { return [] }
        if snapshot.ready { return ["stop", "restart"] }
        return snapshot.stopped ? ["start"] : []
    }
    private func updateLocalPresentation() {
        allSettings.forEach { $0.updateLocalService(localStatus, actions: localServiceActions,
            hostAvailable: localSnapshot?.ready == true && !localOperation) }
    }
    func menuWillOpen(_ menu: NSMenu) { refreshLocalService() }
    /// Read on deliberate menu/Settings entry, completed local registration and
    /// ordinary wake, never on every chat publication. No timer or inferred PID state.
    private func refreshLocalService(force: Bool = false) {
        guard !observingLocalService, !localOperation, !quitting else { return }
        let service: RegisteredService
        do {
            guard registryReady else { throw CompanionError.uncertain }
            guard let saved = try registry.managedWorkspace() else {
                localSnapshot = nil; lastLocalObservation = nil
                localStatus = "This Mac: no managed local service"; updateLocalPresentation(); rebuildMenu(); return
            }
            service = saved
        } catch {
            localSnapshot = nil; lastLocalObservation = nil
            localStatus = "This Mac: choose a local installation in Settings"; updateLocalPresentation(); rebuildMenu(); return
        }
        guard let local = service.managedLocal else { return }
        if localSnapshot?.installation != local { localSnapshot = nil; lastLocalObservation = nil }
        if !force, let lastLocalObservation, localSnapshot != nil,
           (0..<5).contains(Date().timeIntervalSince(lastLocalObservation)) { return }
        let revision = localServiceRevision
        observingLocalService = true
        // Keep the last confirmed state and its actions during a read. The
        // installed owner still revalidates every Start/Stop/Restart command.
        if localSnapshot == nil {
            localStatus = "This Mac: checking service…"
            updateLocalPresentation(); rebuildMenu()
        }
        let previousStatus = localStatus, previousActions = localServiceActions
        Task {
            defer {
                observingLocalService = false
                if localStatus != previousStatus || localServiceActions != previousActions {
                    updateLocalPresentation(); rebuildMenu()
                }
            }
            do {
                let observed = try await Task.detached { try HostSetupRunner.observeInstalled(at: URL(fileURLWithPath: local.root)) }.value
                guard revision == localServiceRevision else { return }
                guard !localOperation, registryReady, registry.services.contains(service),
                      observed.installation == local else {
                    localSnapshot = nil; lastLocalObservation = nil
                    localStatus = "This Mac: connection changed — open Settings"; return
                }
                localSnapshot = observed; lastLocalObservation = Date()
                localStatus = observed.ready ? "This Mac: running" : (observed.stopped ? "This Mac: stopped" : "This Mac: service needs attention")
                refreshMaintenance(local)
            } catch {
                guard revision == localServiceRevision else { return }
                localSnapshot = nil; lastLocalObservation = nil
                localStatus = "This Mac: service could not be confirmed — open Settings"
            }
        }
    }
    private func refreshMaintenance(_ installation: ManagedLocalInstallation) {
        guard !maintenanceReading, !maintenanceBusy, !quitting else { return }
        maintenanceReading = true
        let revision = maintenanceRevision
        Task {
            defer {
                maintenanceReading = false; allSettings.forEach { $0.refreshDesktopUpdates() }
                if revision != maintenanceRevision { refreshMaintenance(installation) }
            }
            repeat { do {
                let data = try await Task.detached { try HostSetupRunner.maintenance(installation: installation) }.value
                let value = try InstalledMaintenance(data: data)
                guard !quitting, !maintenanceBusy, revision == maintenanceRevision,
                      (try? registry.managedWorkspace())?.managedLocal == installation else { return }
                maintenanceMessage = value.title + (value.detail.isEmpty ? "" : "\n" + value.detail)
                // Reconciliation reads the owner's existing intent; it never sends it.
                _ = try InstalledMaintenanceRequest.observePending(in: defaults, installation: installation, current: value)
                allSettings.forEach { $0.refreshDesktopUpdates() }
                // Observe only while the person is viewing active maintenance.
                // This is not another update scheduler, retry or startup action.
                guard value.ready, value.working, allSettings.contains(where: \.showingUpdates),
                      !workspaces.restarting, !maintenanceBusy else { return }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                if revision == maintenanceRevision && !maintenanceBusy {
                    maintenanceMessage = "Service status is unavailable. Desktop updates remain available."
                }
                return
            } } while !quitting && !maintenanceBusy && !workspaces.restarting && allSettings.contains(where: \.showingUpdates)
        }
    }
    private func performMaintenance(check: Bool) {
        guard !maintenanceBusy, !localOperation, !quitting, !workspaces.restarting else { return }
        if updater.awaitingRelaunch { updater.check(); return }
        maintenanceBusy = true; maintenanceRevision += 1
        maintenanceMessage = check ? "Checking Amplifier updates…" : "Starting Amplifier update…"
        allSettings.forEach { $0.refreshDesktopUpdates() }
        Task {
            defer { maintenanceBusy = false; allSettings.forEach { $0.refreshDesktopUpdates() } }
            // The cached menu snapshot is presentation only. The installed
            // owner's fresh status below admits maintenance work.
            if registryReady, let saved = try? registry.managedWorkspace(), let local = saved.managedLocal,
               !saved.paused {
                do {
                    let observed = try await Task.detached { try HostSetupRunner.maintenance(installation: local) }.value
                    let current = try InstalledMaintenance(data: observed)
                    maintenanceMessage = current.title + (current.detail.isEmpty ? "" : "\n" + current.detail)
                    guard !quitting, registryReady, (try? registry.managedWorkspace()) == saved else {
                        throw CompanionError.changedService
                    }
                    let pending = try InstalledMaintenanceRequest.observePending(in: defaults, installation: local, current: current)
                    if !pending && current.ready && (check || current.canInstall) {
                        let request = check ? nil : InstalledMaintenanceRequest(installation: local)
                        if let request {
                            defaults.set(try JSONEncoder().encode(request), forKey: InstalledMaintenanceRequest.defaultsKey)
                            guard defaults.synchronize() else {
                                request.retire(in: defaults) // No command has been sent.
                                throw CompanionError.uncertain
                            }
                        }
                        let data = try await Task.detached {
                            try HostSetupRunner.maintenance(installation: local, check: check, request: request)
                        }.value
                        guard registryReady, (try? registry.managedWorkspace()) == saved else {
                            throw CompanionError.changedService
                        }
                        let result = try InstalledMaintenanceRequest.result(data, action: check ? "updates.check" : "updates.install", id: request?.id)
                        if result != "unknown" { request?.retire(in: defaults) }
                        maintenanceMessage = result == "accepted" ? "Checking the service’s current update result…"
                            : result == "rejected" ? "The service did not accept the request. Its current result is in Details."
                            : result == "unavailable" ? "The service is unavailable. No update request was sent."
                            : "The service request is unconfirmed. Checking its current status does not repeat it."
                    }
                } catch { maintenanceMessage = "The service request could not be confirmed. Check its current status; it will not be repeated automatically." }
            } else { maintenanceMessage = "The local service is stopped or unavailable. Desktop updates remain available; Start or Repair stays separate." }
            // The native app and the service have different replacement owners.
            // A component refusal is not a dependency of desktop replacement.
            maintenanceBusy = false
            guard !quitting, !explicitQuit else { return }
            if check { updater.checkSilently() } else { updater.check() }
            if let local = (try? registry.managedWorkspace())?.managedLocal { refreshMaintenance(local) }
        }
    }
    private var nativeRestartRefusal: WorkspaceRestartRefusal? {
        if quitting || localOperation || maintenanceBusy || credentialCoordinator.hasPendingOperation || !sends.isEmpty || !notificationWaits.isEmpty {
            return WorkspaceRestartRefusal(.nativeAction)
        }
        if let settings = allSettings.first(where: { !$0.readyForAppRestart }) {
            return restartRefusal(.connection, window: settings.window)
        }
        if hostConnection?.window?.isVisible == true {
            return restartRefusal(.connection, window: hostConnection?.window)
        }
        return nil
    }
    private var nativeReadyForAppRestart: Bool { nativeRestartRefusal == nil }
    private func restartRefusal(_ reason: WorkspaceRestartRefusal.Reason, window: NSWindow?) -> WorkspaceRestartRefusal {
        guard let window else { return WorkspaceRestartRefusal(reason) }
        return WorkspaceRestartRefusal(reason, windowTitle: window.title, showWindow: { [weak window] in
            guard let window else { return }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        })
    }
    private func prepareAppUpdateRestart() async -> WorkspaceRestartPreparation {
        if let refusal = nativeRestartRefusal { return .blocked(refusal) }
        if workspaces.readyToExit { return .ready }
        do { try preserveComposerDraft() }
        catch { return .blocked(restartRefusal(.draft, window: composer?.window)) }
        return await workspaces.prepareRestart(defaults: defaults)
    }
    private func showRestartRefusal(_ refusal: WorkspaceRestartRefusal) {
        let alert = NSAlert(); alert.messageText = "Update needs your attention"
        alert.informativeText = refusal.message
        if let title = refusal.windowTitle, !title.isEmpty { alert.informativeText += "\n\nWindow: " + title }
        alert.informativeText += "\n\nWhen you’re ready, choose Amplifier → Continue Update. Your work stays open."
        if refusal.showWindow != nil { alert.addButton(withTitle: "Show Window") }
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, let show = refusal.showWindow { show() }
    }
    @objc private func quitAmplifier() {
        explicitQuit = true
        // AppKit's terminateLater loop must not occupy a Swift concurrency
        // task: its asynchronous termination reply needs the main executor.
        NSApp.terminate(nil)
    }
    @objc private func changeLocalService(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? String else { return }
        performLocalService(command)
    }
    private func performLocalService(_ action: String) {
        guard localServiceActions.contains(action), let command = HostSetupRunner.ServiceCommand(rawValue: action),
              let saved = try? registry.managedWorkspace(), let local = saved.managedLocal else { return }
        let pending: InstalledAppHandoff?
        do {
            guard sends.isEmpty, notificationWaits.isEmpty else { throw CompanionError.uncertain }
            try preserveComposerDraft()
            pending = try InstalledAppHandoff.pending()
            if pending?.installation == local {
                throw HostSetupError.incomplete("Finish this Mac’s existing setup or removal before changing its service. Open Amplifier to check that operation.")
            }
        } catch { showLocalError(error); return }
        if command != .start {
            let alert = NSAlert(); alert.messageText = command == .stop ? "Stop Amplifier on this Mac?" : "Restart Amplifier on this Mac?"
            alert.informativeText = "Any work still running on this Mac will be interrupted. Your chats are kept. Other computers keep running."
            alert.addButton(withTitle: "Keep Running"); alert.addButton(withTitle: command == .stop ? "Stop Amplifier" : "Restart Amplifier")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        guard !localOperation, !quitting, registryReady, registry.services.contains(saved) else { return }
        do {
            guard sends.isEmpty, notificationWaits.isEmpty,
                  try InstalledAppHandoff.pending() == pending else { throw CompanionError.changedService }
            try preserveComposerDraft()
        } catch { showLocalError(error); return }
        localOperation = true; localSnapshot = nil; lastLocalObservation = nil; localServiceRevision += 1
        localStatus = "This Mac: " + (command == .start ? "starting…" : command == .stop ? "stopping…" : "restarting…")
        updateLocalPresentation(); rebuildMenu()
        let progress = WorkspaceStartupWindow(); startupWindow = progress
        progress.serviceAction(action); progress.show()
        Task {
            defer { localOperation = false; startupWindow = nil; progress.close(); updateLocalPresentation(); rebuildMenu() }
            do {
                let after = try await Task.detached { try HostSetupRunner.service(command, installation: local) }.value
                guard registryReady, registry.services.contains(saved), after.installation == local else { throw CompanionError.changedService }
                localSnapshot = after; lastLocalObservation = Date()
                localStatus = after.ready ? "This Mac: running" : "This Mac: stopped"
                connect()
            } catch {
                localStatus = "This Mac: service change is unconfirmed — open Settings"
                if progress.finish() { showLocalError(error) }
            }
        }
    }
    private func rebuildMenu() {
        guard item != nil else { return }
        synchronizeHostInkBridge()
        workspaces.update(registry.services)
        updateSettingsServices()
        updateLocalPresentation()
        let menu = item.menu ?? NSMenu()
        menu.removeAllItems(); menu.autoenablesItems = false; menu.delegate = self
        let attention = online.flatMap { state in
            (state.latest?.items.filter { included($0, state: state) } ?? []).map {
                $0.scoped(to: state.registration.id + ":" + (state.latest?.hostIdentity ?? ""))
            }
        }
        let unread = attention.count
        let work = online.reduce(0) { $0 + ($1.latest?.workingCount ?? 0) }
        let unavailable = orderedConnections.filter { !$0.connected && !$0.registration.paused }.count
        let bubbleCount = activityRows().count
        let workspaceOnly = registry.services.filter { $0.workspaceOnly == true && !$0.paused }.count
        let detail = connected ? "\(bubbleCount) chat\(bubbleCount == 1 ? "" : "s") · \(work) working" + (unavailable > 0 ? " · \(unavailable) unavailable" : "") : (workspaceOnly > 0 ? "\(workspaceOnly) computers · Desktop Companion not enabled" : "No services connected")
        sprite.update(connected: connected, connecting: connecting, working: work, items: attention, scope: "services")
        menu.addItem(withTitle: localStatus, action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Open Amplifier", action: #selector(openHost), keyEquivalent: "o").target = self
        let hasDraft = composer?.unsentInput?.text.isEmpty == false || journal.composerDraft != nil
        if panel.isVisible || hasDraft {
            let compose = menu.addItem(withTitle: hasDraft ? "Continue draft…" : "New Quick Message…", action: #selector(newMessage), keyEquivalent: "")
            compose.target = self; compose.isEnabled = connected || composer != nil || hasDraft
        }
        menu.addItem(withTitle: companionToggleTitle, action: #selector(toggleTempo), keyEquivalent: "").target = self
        companionViewMenuItem?.title = companionToggleTitle
        let editInkMenuItem = menu.addItem(withTitle: editInkToggleTitle, action: #selector(toggleEditInk), keyEquivalent: "")
        applyMenuShortcut(for: .toggleEditInk, to: editInkMenuItem)
        editInkMenuItem.target = self
        editInkMenuItem.isEnabled = !inkOverlay.store.controlLeaseActive
        let hasInk = !inkOverlay.store.items.isEmpty
        let copyInkMenuItem = menu.addItem(withTitle: "Copy Ink", action: #selector(copyInkOverlay), keyEquivalent: "")
        copyInkMenuItem.target = self; copyInkMenuItem.isEnabled = hasInk
        let clearInkMenuItem = menu.addItem(withTitle: "Clear Ink Overlay", action: #selector(clearInkOverlay), keyEquivalent: "")
        clearInkMenuItem.target = self; clearInkMenuItem.isEnabled = hasInk
        addGlobalInkShortcutItem(to: menu)
        refreshInkMenuItems()
        item.button?.title = ""; menuAttention.isHidden = unread == 0; item.button?.toolTip = localStatus
        savedMessagesMenu.removeAllItems(); savedMessagesMenu.autoenablesItems = false
        let pending = journal.replies.filter { $0.status != "accepted" }
        if !pending.isEmpty {
            let list = savedMessagesMenu
            list.addItem(withTitle: "Check the chat before retrying", action: nil, keyEquivalent: "").isEnabled = false
            for entry in pending.prefix(10) {
                let row = list.addItem(withTitle: (registry.services.count > 1 ? (registry.service(address: entry.endpoint)?.displayName ?? entry.endpoint) + " · " : "") + String(entry.text.prefix(40)), action: nil, keyEquivalent: "")
                let actions = NSMenu(); actions.autoenablesItems = false
                let review = actions.addItem(withTitle: "Review saved message…", action: #selector(reviewReply(_:)), keyEquivalent: "")
                review.representedObject = entry.id; review.target = self
                let view = actions.addItem(withTitle: "Open chat", action: #selector(openReplyChat(_:)), keyEquivalent: "")
                view.representedObject = entry.id; view.target = self
                let retry = actions.addItem(withTitle: "Retry message", action: #selector(retry(_:)), keyEquivalent: "")
                retry.representedObject = entry.id; retry.target = self; retry.isEnabled = !sends.contains(entry.id) && !notificationWaits.contains(entry.id) && online.contains { $0.registration.address == entry.endpoint && $0.latest?.hostIdentity == entry.hostIdentity }
                row.submenu = actions
            }
        } else {
            savedMessagesMenu.addItem(withTitle: "No saved messages need delivery", action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Troubleshooting", action: nil, keyEquivalent: "").submenu = troubleshootingMenu(includeServiceControls: true)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Amplifier", action: #selector(quitAmplifier), keyEquivalent: "q").target = self
        item.menu = menu; sprite.setAccessibilityLabel("Amplifier: " + detail)
        surface.updateStatus(connected: connected, working: work, unread: unread, visibleChats: bubbleCount,
                             error: attention.contains { $0.isError },
                             detail: detail)
        surface.setActivityAvailable(connected && bubbleCount > 0)
        refreshBubbles()
        surface.setBubblesVisible(bubblesOpen)
    }
    private func makeOptionsMenu() -> NSMenu {
        let menu = NSMenu()
        noticeOptions = TempoNoticeMenu(menu: menu, defaults: defaults) { [weak self] in
            self?.allSettings.forEach { $0.updateNoticeVisibility() }
            self?.preferenceChanged("noticeVisibility")
        }
        let editInk = menu.addItem(withTitle: editInkToggleTitle, action: #selector(toggleEditInk), keyEquivalent: "")
        applyMenuShortcut(for: .toggleEditInk, to: editInk)
        editInk.image = NSImage(systemSymbolName: "pencil.and.outline", accessibilityDescription: nil); editInk.target = self
        editInkMenuItems.add(editInk)
        let copyInk = menu.addItem(withTitle: "Copy Ink", action: #selector(copyInkOverlay), keyEquivalent: "")
        copyInk.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil); copyInk.target = self
        let clearInk = menu.addItem(withTitle: "Clear Ink Overlay", action: #selector(clearInkOverlay), keyEquivalent: "")
        clearInk.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil); clearInk.target = self
        refreshInkMenuItems()
        addGlobalInkShortcutItem(to: menu)
        menu.addItem(.separator())
        let settings = menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil); settings.target = self
        let hide = menu.addItem(withTitle: "Hide Desktop Companion", action: #selector(toggleTempo), keyEquivalent: "")
        hide.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil); hide.target = self
        return menu
    }
    private func included(_ item: AttentionItem, state: ServiceConnection) -> Bool {
        defaults.bool(forKey: "notifyAll") || item.pinned || journal.follows(item.sessionId,
            endpoint: state.registration.address, hostIdentity: state.latest?.hostIdentity ?? "")
    }
    private func showComposer() {
        guard connected || composer != nil || journal.composerDraft != nil else { showServiceSettings(); return }
        var choices: [(String, String)] = []
        let states = online.sorted { ($0.registration.id == registry.preferredID ? 0 : 1) < ($1.registration.id == registry.preferredID ? 0 : 1) }
        for state in states {
            guard let snapshot = state.latest else { continue }
            let prefix = registry.services.count > 1 ? serviceTitle(state) + " · " : ""
            let new = ServiceTarget(service: state.registration, hostIdentity: snapshot.hostIdentity, sessionID: nil)
            composerTargets[new.key] = new; choices.append((new.key, prefix + "New chat"))
            for chat in snapshot.sessions.prefix(30) {
                let target = ServiceTarget(service: state.registration, hostIdentity: snapshot.hostIdentity, sessionID: chat.id)
                composerTargets[target.key] = target; choices.append((target.key, prefix + chat.title))
            }
        }
        if let composer {
            composer.updateChoices(choices); composer.present(); surface.setComposing(true); return
        }
        let compose = TempoComposer(chats: choices, anchor: panel.frame, includesDefaultNewChat: false)
        if let draft = journal.composerDraft {
            composerTargets[draft.target.key] = draft.target
            compose.restoreDraft(text: draft.text, target: draft.target.key, title: "Previous destination")
        }
        compose.titleForTarget = { [weak self] key in
            guard let self, let target = self.composerTargets[key], let state = self.connections[target.serviceID] else { return nil }
            return self.serviceTitle(state) + " · This chat"
        }
        compose.onSend = { [weak self] key, text in
            guard let self, let key, let target = self.composerTargets[key],
                  let state = self.connections[target.serviceID], state.connected,
                  target.matches(service: state.registration, hostIdentity: state.latest?.hostIdentity),
                  let client = state.client else { throw ComposerError.unavailable("This service is unavailable or changed. Your draft is kept; reconnect or choose a destination.") }
            var next = self.journal
            let entry = next.compose(endpoint: target.address, hostIdentity: target.hostIdentity, sessionID: target.sessionID, text: text)
            do {
                guard self.storageReady else { throw CompanionError.uncertain }
                try next.save(to: self.journalURL); self.journal = next
            } catch { throw ComposerError.unavailable("Could not save this message. Your draft is kept; nothing was sent.") }
            self.sends.insert(entry.id); self.rebuildMenu()
            defer { self.sends.remove(entry.id); self.rebuildMenu() }
            do {
                try await client.send(entry)
                self.journal.mark(entry.id, "accepted"); try self.persist()
                let follow = ServiceTarget(service: state.registration, hostIdentity: target.hostIdentity, sessionID: entry.sessionID)
                self.composerTargets[follow.key] = follow
                return follow.key
            } catch {
                self.journal.mark(entry.id, "unconfirmed"); try? self.persist(); throw CompanionError.uncertain
            }
        }
        compose.shouldClose = { [weak self, weak compose] in
            do { try self?.preserveComposerDraft(); return true }
            catch { compose?.draftSaveFailed(); return false }
        }
        compose.onClose = { [weak self, weak compose] in
            self?.surface.setComposing(false)
            if compose?.canDiscardOnClose == true { self?.composer = nil; self?.composerTargets = [:] }
            self?.rebuildMenu()
        }
        compose.onResize = { [weak self] in self?.positionBubbles() }
        composer = compose; surface.setComposing(true); compose.present(); positionBubbles()
    }
    private func preserveComposerDraft() throws {
        guard let input = composer?.unsentInput else { return }
        let draft: ComposerDraft?
        if input.text.isEmpty { draft = nil }
        else {
            guard let key = input.key, let target = composerTargets[key] else {
                throw ComposerError.unavailable("Your draft's destination could not be saved. Keep Amplifier open; your text is still here.")
            }
            draft = ComposerDraft(target: target, text: input.text)
        }
        guard draft != journal.composerDraft else { composer?.draftSaved(); return }
        do {
            guard storageReady else { throw CompanionError.uncertain }
            var next = journal; next.composerDraft = draft
            try next.save(to: journalURL); journal = next
            composer?.draftSaved()
        } catch {
            throw ComposerError.unavailable("Your draft couldn't be saved. Keep Amplifier open; your text is still here.")
        }
    }
    private func responsePreview(_ alert: AttentionItem, client: HostClient, snapshot: ObservationSnapshot, state: ServiceConnection) async -> String? {
        guard alert.allowsReply else { return nil }
        if let cached = state.previews[alert.key] { return cached }
        guard state.previewAttempts.insert(alert.key).inserted else { return nil }
        guard let text = try? await client.responsePreview(sessionID: alert.sessionId),
              let check = try? await client.snapshot(), check.hostIdentity == snapshot.hostIdentity,
              check.items.contains(where: { $0.key == alert.key }), state.owns(client), state.connected else { return nil }
        // Do not mix an older completion with text from a new in-progress turn.
        guard !check.sessions.contains(where: { $0.id == alert.sessionId && $0.isWorking }) else { return nil }
        state.previews[alert.key] = text
        refreshBubbles()
        return text
    }
    @objc private func newMessage() { showComposer() }
    @objc private func newQuickMessage() {
        if defaults.bool(forKey: "hideTempo") {
            defaults.set(false, forKey: "hideTempo"); applyAppearance(); rebuildMenu()
        }
        showComposer()
    }
    @objc private func positionBubbles() {
        guard !positioning, let panel, let screen = panel.screen ?? NSScreen.main else { return }
        positioning = true
        defer { positioning = false }
        let height = composer?.window?.isVisible == true ? composer!.window!.frame.height : 0
        let frame = TempoPlacement.avatar(panel.frame, visible: screen.visibleFrame, composerHeight: height)
        if frame.origin != panel.frame.origin { panel.setFrameOrigin(frame.origin) }
        if bubblesOpen { bubbles.position(panel) }
        composer?.position(panel.frame)
    }
    private func closeBubbles() {
        bubbles.hide(); bubblesOpen = false
        surface?.setBubblesVisible(false); surface?.setPresenting(false)
    }
    private func showActivity(_ anchor: NSView) {
        guard connected else { showSettings(); return }
        noticeVisibility.toggle()
    }
    /// Build the list from visible notice and work occurrences on each service.
    private func activityRows() -> [TempoBubbles.Row] {
        var all: [TempoBubbles.Row] = []; bubbleTargets = [:]
        for state in online {
            guard let latest = state.latest else { continue }
            let prefix = state.registration.address + "|" + latest.hostIdentity + "|"
            let label = registry.services.count > 1 ? serviceTitle(state) + " · " : ""
            func route(_ id: String) -> String {
                let target = ServiceTarget(service: state.registration, hostIdentity: latest.hostIdentity, sessionID: id)
                bubbleTargets[target.key] = target; return target.key
            }
            func visible(_ descriptor: DismissalDescriptor?) -> Bool {
                descriptor.map { !dismissals.hidden($0, service: state.registration) } ?? true
            }
            let items = latest.items.filter { $0.read != true && included($0, state: state) && visible($0.dismissal) }
            let work = latest.sessions.filter { defaults.bool(forKey: "workBubbles") && $0.isWorking && visible($0.dismissal) }
            let sessions = Dictionary(uniqueKeysWithValues: latest.sessions.map { ($0.id, $0) })
            for bubble in ChatBubble.group(items: items, work: work, sessions: sessions) {
                let id = bubble.id, item = bubble.notice, session = sessions[id]
                let current = bubble.current, unread = bubble.unread, status = bubble.status
                let detail: String
                if status == .working {
                    detail = (unread ? "Unread · " : "") + (session?.display?.summary ?? state.workLabels[id]?.text ?? WorkPreview.fallback(status: session?.status ?? "working"))
                } else if let current, status != .unread {
                    detail = current.label + (unread ? " · Unread response" : "")
                } else {
                    detail = item.flatMap { state.previews[$0.key] ?? $0.summary } ?? "New response"
                }
                let descriptors = bubble.dismissals
                all.append(TempoBubbles.Row(key: prefix + id, title: item?.title ?? session?.title ?? "Chat",
                    detail: label + detail, sessionID: route(id), status: status,
                    sharedDismissal: descriptors.first, visibleStates: descriptors,
                    serviceID: state.registration.id, serviceName: serviceTitle(state),
                    priority: item == nil ? .working : (current?.kind == "paused" ? .unread : .attention(status))))
            }
        }
        return NoticeOrdering.sorted(all, grouped: defaults.bool(forKey: "groupNoticesByService"), service: { $0.serviceID }, priority: { $0.priority })
    }
    private func syncDismissals(_ state: ServiceConnection) {
        guard let client = state.client, state.connected, !syncingDismissals.contains(state.registration.id) else { return }
        let pending = dismissals.entries.filter { $0.matches(state.registration) && !$0.accepted }.prefix(20)
        guard !pending.isEmpty else { state.dismissalStatus = nil; return }
        let id = state.registration.id
        syncingDismissals.insert(id)
        Task { [weak self, weak state] in
            guard let self, let state else { return }
            defer { self.syncingDismissals.remove(id); self.rebuildMenu(); self.refreshBubbles() }
            do {
                for entry in pending {
                    guard state.owns(client), state.connected, entry.matches(state.registration) else { return }
                    try await client.dismiss(entry)
                    var next = self.dismissals; next.accepted(entry.requestID)
                    try next.save(to: self.dismissalURL); self.dismissals = next
                }
                state.dismissalStatus = nil
            } catch { if state.owns(client) { state.dismissalStatus = "Dismissals waiting to sync" } }
        }
    }
    private func refreshBubbles() {
        noticeVisibility.synchronize(enabled: connected && panel.isVisible)
        guard noticeVisibility.isVisible else { closeBubbles(); return }
        let rows = activityRows()
        if rows.isEmpty { bubbles.close(); closeBubbles(); return }
        bubblesOpen = true
        bubbles.openChat = { [weak self] key in
            guard let self, let target = self.bubbleTargets[key] else { return }
            self.open(target)
        }
        bubbles.dismiss = { [weak self] row in
            guard let self, !row.visibleStates.isEmpty,
                  let state = self.connections[row.serviceID], state.connected else { return }
            do {
                var next = self.dismissals
                for descriptor in row.visibleStates { _ = try next.enqueue(descriptor, service: state.registration) }
                try next.save(to: self.dismissalURL); self.dismissals = next
                self.rebuildMenu(); self.syncDismissals(state)
            } catch { state.dismissalStatus = "Couldn't save dismissal — try again"; self.rebuildMenu() }
        }

        // Re-sort on meaningful priority/group changes; rendering preserves the
        // reader's visible card and offset even when headers are inserted/removed.
        let headings = defaults.bool(forKey: "groupNoticesByService") &&
            (defaults.object(forKey: "showNoticeServiceHeadings") as? Bool ?? true) &&
            Set(rows.map(\.serviceID)).count > 1
        bubbles.update(rows, anchor: panel, keepExisting: false, showServiceHeadings: headings)
        surface.setBubblesVisible(true)
    }
    private func requestVisibleDetails() {
        guard panel.isVisible, !online.isEmpty else { return }
        // Rotate the starting service; one host cannot monopolize the five work reads.
        let states = online, start = nextDetailService % online.count
        nextDetailService = (start + 1) % states.count
        for offset in states.indices {
            let state = states[(start + offset) % states.count]
            guard let latest = state.latest, let client = state.client else { continue }
            for alert in latest.items.filter({ bubblesOpen && included($0, state: state) && $0.allowsReply }).prefix(10)
                where state.previews[alert.key] == nil && !state.previewAttempts.contains(alert.key) {
                if orderedConnections.reduce(0, { $0 + $1.detailRequests.filter { $0.hasPrefix("response:") }.count }) >= 10 { break }
                let key = "response:" + alert.key
                guard state.detailRequests.insert(key).inserted else { continue }
                Task {
                    _ = await responsePreview(alert, client: client, snapshot: latest, state: state)
                    if state.owns(client) { state.detailRequests.remove(key) }
                }
            }
            guard defaults.bool(forKey: "workBubbles") else { continue }
            let working = latest.sessions.filter { $0.isWorking }
            guard !working.isEmpty else { continue }
            let start = state.nextWorkDetail % working.count
            state.nextWorkDetail = (start + min(5, working.count)) % working.count
            for offset in 0..<min(5, working.count) {
                if orderedConnections.reduce(0, { $0 + $1.detailRequests.filter { $0.hasPrefix("work:") }.count }) >= 5 { break }
                let chat = working[(start + offset) % working.count], key = "work:" + working[(start + offset) % working.count].id
                guard state.detailRequests.insert(key).inserted else { continue }
                Task {
                    defer { if state.owns(client) { state.detailRequests.remove(key) } }
                    do {
                        let text = try await client.workPreview(sessionID: chat.id)
                        guard state.owns(client), state.connected,
                              state.latest?.sessions.contains(where: { $0.id == chat.id && $0.isWorking }) == true else { return }
                        state.workLabels[chat.id] = text; refreshBubbles()
                    } catch { }
                }
            }
        }
    }
    @objc private func reviewReply(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let entry = journal.replies.first(where: { $0.id == id }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "Saved message"
        alert.informativeText = "Host: \(entry.endpoint)\nSaved: \(entry.createdAt.formatted())\nDelivery: \(entry.status == "saved" ? "Not confirmed" : entry.status.capitalized). Check the chat before retrying."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.string = entry.text; text.isEditable = false; text.isSelectable = true
        text.font = .systemFont(ofSize: 13); text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true; text.setAccessibilityLabel("Saved message text")
        scroll.documentView = text; alert.accessoryView = scroll
        alert.addButton(withTitle: "Done"); alert.addButton(withTitle: "Open chat")
        if alert.runModal() == .alertSecondButtonReturn { openReplyChat(sender) }
    }
    private func requireIdle(_ address: String) throws {
        guard !workspaces.restarting else { throw CompanionError.uncertain }
        guard !journal.replies.contains(where: { $0.endpoint == address && (sends.contains($0.id) || notificationWaits.contains($0.id)) }) else {
            throw NSError(domain: "Tempo", code: 3, userInfo: [NSLocalizedDescriptionKey: "Wait for this service's current message delivery to finish."])
        }
    }
    private func changeConnection(_ action: ConnectionAction, id: String) async throws {
        try await credentialCoordinator.perform(action, id: id)
    }
    private func open(_ target: ServiceTarget) {
        guard let state = connections[target.serviceID], state.connected,
              target.matches(service: state.registration, hostIdentity: state.latest?.hostIdentity) else { return }
        workspaces.open(state.registration, chat: target.sessionID)
    }
    @objc private func retry(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let entry = journal.replies.first(where: { $0.id == id }) else { return }
        send(entry)
    }
    @objc private func openReplyChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let entry = journal.replies.first(where: { $0.id == id }),
              let service = registry.service(address: entry.endpoint), service.hostIdentity == entry.hostIdentity else { return }
        workspaces.open(service, chat: entry.sessionID)
    }
    @objc private func openHost() {
        guard !workspaces.restarting, !maintenanceBusy else { return }
        if !hasOpenedWorkspaceSinceLaunch && workspaces.openWorkSnapshots().isEmpty {
            hasOpenedWorkspaceSinceLaunch = true
            let lastOpen = windowHistory.restorableLastOpen(in: registry.services, excludingViewIDs: workspaces.activeViewIDs)
            if !lastOpen.isEmpty { restoreSavedWindows(lastOpen); return }
        }
        hasOpenedWorkspaceSinceLaunch = true
        if let selected { openWorkspace(selected.registration) }
        else { showServiceSettings() }
    }
    @objc private func newWorkspace() {
        hasOpenedWorkspaceSinceLaunch = true
        if workspaces.hasVisibleWindow { workspaces.newWindow() }
        else if let selected { openWorkspace(selected.registration, newWindow: true) }
        else { showServiceSettings() }
    }
    private func pruneWindowHistory() {
        guard registryReady else { return }
        if windowHistory.prune(against: registry.services) {
            windowHistory.save(to: defaults)
        }
        let liveEligibleIDs = workspaces.openWorkSnapshots()
            .compactMap { $0.pruned(against: registry.services) }
            .flatMap(\.viewIDs)
        let validIDs = Set(windowHistory.lastOpen.flatMap(\.viewIDs))
            .union(windowHistory.recent.flatMap(\.viewIDs))
            .union(liveEligibleIDs)
        sessionWindowLabels = sessionWindowLabels.filter { validIDs.contains($0.key) }
    }
    private func scheduleWindowHistorySave() {
        guard !terminating, !restoringWindows, !workspaces.restarting else { return }
        historySaveTask?.cancel()
        historySaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, !self.terminating, !self.restoringWindows, !self.workspaces.restarting else { return }
            let open = self.workspaces.openWorkSnapshots()
            guard !open.isEmpty else { return }
            self.windowHistory.recordOpenSnapshot(open)
            self.windowHistory.save(to: self.defaults)
        }
    }
    private func recordOpenWindowsForQuit(_ captured: [SavedWorkspaceWindow]? = nil) {
        historySaveTask?.cancel(); historySaveTask = nil
        let open = (captured?.isEmpty == false ? captured : nil) ?? workspaces.openWorkSnapshots()
        guard !open.isEmpty else { return }
        windowHistory.recordQuit(openWindows: open)
        windowHistory.save(to: defaults, synchronize: true)
    }
    private static let recentTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()
    private func currentReopenTargets() -> [SavedWorkspaceWindow] {
        windowHistory.reopenTargets(in: registry.services, excludingViewIDs: workspaces.activeViewIDs)
    }
    private func reopenMenuTitle(for targets: [SavedWorkspaceWindow]) -> String {
        targets.count == 1 ? "Reopen Last Window" : "Reopen Last Windows"
    }
    private func rebuildRecentWindowsMenu() {
        recentWindowsMenu.removeAllItems(); recentWindowsMenu.autoenablesItems = false
        let items = windowHistory.restorableRecent(in: registry.services, excludingViewIDs: workspaces.activeViewIDs)
        if items.isEmpty {
            recentWindowsMenu.addItem(withTitle: "No Recent Windows", action: nil, keyEquivalent: "").isEnabled = false
        } else {
            for entry in items {
                let label = entry.activeView.flatMap { sessionWindowLabels[$0.id] }
                let timestamp = label == nil ? Self.recentTimestampFormatter.string(from: entry.savedAt) : nil
                let row = recentWindowsMenu.addItem(
                    withTitle: entry.menuTitle(in: registry.services, sessionLabel: label, timestamp: timestamp),
                    action: #selector(reopenRecentWindow(_:)), keyEquivalent: "")
                row.representedObject = entry.id; row.target = self
            }
            recentWindowsMenu.addItem(.separator())
            recentWindowsMenu.addItem(withTitle: "Clear Recent Windows",
                action: #selector(clearRecentWindows), keyEquivalent: "").target = self
        }
        reopenLastWindowsMenuItem?.title = reopenMenuTitle(for: currentReopenTargets())
    }
    @objc private func reopenLastWindows() {
        let targets = currentReopenTargets()
        guard !targets.isEmpty else { return }
        hasOpenedWorkspaceSinceLaunch = true
        restoreSavedWindows(targets)
    }
    @objc private func reopenRecentWindow(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let entry = windowHistory.recent.first(where: { $0.id == id }) else { return }
        hasOpenedWorkspaceSinceLaunch = true
        restoreSavedWindows([entry])
    }
    @objc private func clearRecentWindows() {
        sessionWindowLabels.removeAll()
        windowHistory.clear(keepingOpen: workspaces.openWorkSnapshots())
        windowHistory.save(to: defaults)
        rebuildRecentWindowsMenu()
    }
    private func restoreSavedWindows(_ entries: [SavedWorkspaceWindow]) {
        guard !workspaces.restarting, !maintenanceBusy else { return }
        guard !quitting else { shutdownWindow?.show(); return }
        guard !restoringWindows else { if localOperation { startupWindow?.show() }; return }
        enum PlanStep { case focus(SavedWorkspaceWindow), remote(SavedWorkspaceWindow), local(SavedWorkspaceWindow) }
        var steps: [PlanStep] = []
        var plannedOrder: [String] = []
        var seen = workspaces.activeViewIDs
        var localEntries: [SavedWorkspaceWindow] = []
        var neededLocalService: RegisteredService?
        for entry in entries {
            if workspaces.containsOpenView(for: entry), let id = entry.activeView?.id {
                steps.append(.focus(entry)); plannedOrder.append(id)
                continue
            }
            guard let retained = entry.retained(in: registry.services, excludingViewIDs: seen),
                  let activeID = retained.activeView?.id else { continue }
            seen.formUnion(retained.viewIDs)
            let managedServices = retained.window.views.compactMap { view -> RegisteredService? in
                guard let destination = view.destination(in: registry.services),
                      let service = registry.services.first(where: { destination.matches($0) }),
                      service.managedLocal != nil else { return nil }
                return service
            }
            if managedServices.isEmpty {
                steps.append(.remote(retained)); plannedOrder.append(activeID)
            } else {
                steps.append(.local(retained)); plannedOrder.append(activeID)
                localEntries.append(retained)
                if neededLocalService == nil { neededLocalService = managedServices.first }
            }
        }
        guard !steps.isEmpty else { return }
        restoringWindows = true
        var restoredImmediate = false
        for step in steps {
            switch step {
            case .focus(let entry):
                if workspaces.restore(entry) { restoredImmediate = true }
            case .remote(let entry):
                if workspaces.restore(entry) { restoredImmediate = true }
            case .local:
                break
            }
        }
        guard !localEntries.isEmpty, let targetService = neededLocalService else {
            restoringWindows = false
            if restoredImmediate {
                workspaces.applyZOrder(activeViewIDs: plannedOrder)
                scheduleWindowHistorySave()
            }
            return
        }
        let started = startManagedLocalService(for: targetService, onFinish: { [weak self] in
            self?.restoringWindows = false
        }, onReady: { [weak self] in
            guard let self else { return }
            var restoredLocal = false
            for entry in localEntries {
                if self.workspaces.restore(entry) { restoredLocal = true }
            }
            self.workspaces.applyZOrder(activeViewIDs: plannedOrder)
            self.restoringWindows = false
            if restoredLocal {
                self.scheduleWindowHistorySave()
                await self.continueComputerSetup(for: targetService)
            }
        })
        if !started {
            restoringWindows = false
        }
    }
    /// Shared managed-local admission and startup path for opening or restoring
    /// workspace windows. Enforces `managedWorkspace()` uniqueness, checks
    /// `maintenanceBusy` and `localOperation`, and revalidates installation,
    /// registration and pending handoffs across every async suspension point.
    @discardableResult
    private func startManagedLocalService(for service: RegisteredService,
                                          onFinish: (() -> Void)? = nil,
                                          onReady: @escaping @MainActor () async -> Void) -> Bool {
        guard !workspaces.restarting, !maintenanceBusy else { return false }
        guard !quitting else { shutdownWindow?.show(); return false }
        let local: ManagedLocalInstallation
        let initialPending: InstalledAppHandoff?
        do {
            guard let managed = try registry.managedWorkspace(), managed == service,
                  let installation = managed.managedLocal else {
                throw CompanionError.changedService
            }
            local = installation
            initialPending = try InstalledAppHandoff.pending()
            if let pending = initialPending, pending.installation == local {
                if pending.removalPlanIdentity != nil { removeLocalInstallation(local, observeOnly: true); return false }
                if pending.reinstalledBy != nil, pending.reinstallStart != .completed {
                    openSetupContinuation(pending); return false
                }
            }
        } catch { showLocalError(error); return false }
        guard !localOperation else { startupWindow?.show(); return false }
        localOperation = true
        let progress = WorkspaceStartupWindow(); startupWindow = progress; progress.show()
        Task {
            defer { localOperation = false; startupWindow = nil; progress.close(); onFinish?() }
            do {
                @MainActor func revalidate() throws {
                    guard !quitting, !workspaces.restarting, !maintenanceBusy, registryReady,
                          try registry.managedWorkspace() == service,
                          service.managedLocal == local, !service.paused,
                          try InstalledAppHandoff.pending() == initialPending else {
                        throw CompanionError.changedService
                    }
                }
                try revalidate()
                let observed = try await Task.detached { try HostSetupRunner.observeInstalled(at: URL(fileURLWithPath: local.root)) }.value
                try revalidate()
                guard observed.installation == local else { throw CompanionError.changedService }
                if !observed.ready {
                    guard observed.stopped else { throw HostSetupError.incomplete("Amplifier is not ready yet. Check its local service before opening it again.") }
                    progress.starting()
                    _ = try await Task.detached { try HostSetupRunner.service(.start, installation: local) }.value
                    try revalidate()
                }
                if progress.finish() {
                    await onReady()
                }
            } catch { if progress.finish() { showLocalError(error) } }
        }
        return true
    }
    private func finishOpening(_ service: RegisteredService, observed: InstalledHostSnapshot,
                               progress: WorkspaceStartupWindow, newWindow: Bool = false, reset: Bool = false) async throws {
        guard let local = service.managedLocal, observed.installation == local,
              registry.services.contains(service) else { throw CompanionError.changedService }
        if !observed.ready {
            guard observed.stopped else { throw HostSetupError.incomplete("Amplifier is not ready yet. Check its local service before opening it again.") }
            progress.starting()
            _ = try await Task.detached { try HostSetupRunner.service(.start, installation: local) }.value
        }
        guard !quitting, !maintenanceBusy, registryReady, registry.services.contains(service) else { throw CompanionError.changedService }
        if progress.finish() {
            hasOpenedWorkspaceSinceLaunch = true
            if reset { workspaces.openReset(service) }
            else {
                workspaces.open(service, newWindow: newWindow)
                await continueComputerSetup(for: service)
            }
        }
    }
    @objc private func switchWorkspaceComputer() { workspaces.showComputers() }
    @objc private func openInBrowser() {
        if workspaces.hasVisibleWindow { workspaces.openBrowser() }
        else if let selected { NSWorkspace.shared.open(selected.registration.endpoint.url) }
    }
    private func openWorkspace(_ service: RegisteredService, newWindow: Bool = false, reset: Bool = false) {
        hasOpenedWorkspaceSinceLaunch = true
        guard !workspaces.restarting else { return }
        guard !quitting else { shutdownWindow?.show(); return }
        guard !service.paused else { showServiceSettings(); return }
        if reset && (try? WorkspaceDestination.resetURL(for: service)) == nil { showServiceSettings(); return }
        guard service.managedLocal != nil else { workspaces.open(service, newWindow: newWindow); return }
        startManagedLocalService(for: service) { [weak self] in
            guard let self else { return }
            if reset { self.workspaces.openReset(service) }
            else {
                self.workspaces.open(service, newWindow: newWindow)
                await self.continueComputerSetup(for: service)
            }
        }
    }
    /// Only an explicit fresh setup choice followed by opening that exact local
    /// installation can send Connect. Login/background launch only registers
    /// the handoff; subsequent opens observe an already submitted request.
    private func continueComputerSetup(for service: RegisteredService) async {
        guard registryReady, !quitting, !service.paused, let local = service.managedLocal,
              registry.services.contains(service) else { return }
        var sentConnect = false
        var newChoice = false
        do {
            guard let pending = try InstalledAppHandoff.pending(), pending.installation == local,
                  pending.canContinueComputerSetup, pending.computerSetup?.choice == .enabled else { return }
            newChoice = pending.computerSetup?.phase == .pending
            let admitted = try pending.admitComputerSetup()
            sentConnect = admitted.mode == .connect
            let result = try await Task.detached {
                try HostSetupRunner.computerSetup(admitted.handoff, mode: admitted.mode)
            }.value
            guard registryReady, !quitting, registry.services.contains(service) else { return }
            // If input cleanup cannot finish, keep it for passive observation
            // next time. That does not turn confirmed readiness into a failure.
            try? admitted.handoff.removeAfterComputerSetup(result)
            // Current readiness may be true while the original request remains
            // unknown. Keep its correlation without resurfacing an old error.
            if sentConnect && !result.ready {
                if result.status == .unknown { showUnconfirmedComputerSetup() }
                else { showComputerSetupNotice(result.message) }
            }
        } catch {
            guard newChoice, registryReady, !quitting, registry.services.contains(service) else { return }
            showUnconfirmedComputerSetup()
        }
    }
    private func showUnconfirmedComputerSetup() {
        showComputerSetupNotice("Browser and app access has no confirmed result. Open Amplifier again to check the original request. You can keep using Amplifier; the access request will not be repeated automatically.")
    }
    private func showComputerSetupNotice(_ message: String) {
        let alert = NSAlert(); alert.messageText = "Finish connecting this Mac"
        alert.informativeText = message; alert.addButton(withTitle: "OK"); alert.runModal()
    }
    /// Normal application launch/reopen is also the Installer handoff. No
    /// external URL, unverified origin or shared-preferences writer is added.
    private func consumeInstalledComputer(open: Bool) -> Bool {
        guard !localOperation else { if open { startupWindow?.show() }; return true }
        let pending: InstalledAppHandoff
        do {
            guard let value = try InstalledAppHandoff.pending() else { return false }
            pending = value
        } catch { showLocalError(error); return true }
        guard registryReady else { showLocalError(HostSetupError.incomplete("Saved computers could not be read. Your existing connections are kept.")); return true }
        if pending.removalPlanIdentity != nil {
            // Background/login entry may keep using remote computers. It never
            // starts the removed launcher or opens an unsolicited recovery UI.
            if open { removeLocalInstallation(pending.installation, observeOnly: true) }
            return open
        }
        if pending.reinstalledBy != nil, pending.reinstallStart != .completed {
            if open { openSetupContinuation(pending) }
            return open
        }
        localOperation = true
        let progress = open ? WorkspaceStartupWindow() : nil
        startupWindow = progress; progress?.show()
        Task {
            defer { localOperation = false; startupWindow = nil; progress?.close() }
            do {
                let observed = try await Task.detached {
                    try HostSetupRunner.observeInstalled(at: URL(fileURLWithPath: pending.installation.root))
                }.value
                guard observed.installation == pending.installation, observed.ready || observed.stopped else {
                    throw HostSetupError.incomplete("This Mac’s installation changed. Check it in Settings; setup will not run again automatically.")
                }
                var next = registry
                let saved = try next.adoptInstalled(pending.installation)
                try saveRegistry(next)
                guard defaults.synchronize() else { throw HostSetupError.incomplete("The computer could not be saved. Open Amplifier again to finish connecting it; setup will not run again.") }
                // Retrying only this local registration is idempotent if the
                // app exits after persistence; setup/service effects never replay.
                try pending.removeAfterRegistration()
                connect()
                if let progress {
                    if !saved.paused { try await finishOpening(saved, observed: observed, progress: progress) }
                    else if progress.finish() { showServiceSettings() }
                }
            } catch { if progress?.finish() != false { showLocalError(error) } }
        }
        return true
    }
    private func showLocalError(_ error: Error, title: String = "Amplifier needs attention") {
        let alert = NSAlert(); alert.messageText = title
        alert.informativeText = error.localizedDescription; alert.addButton(withTitle: "OK"); alert.runModal()
    }
    @objc private func repairThisMac() {
        // Help’s local action never uses a remote/default computer as a target.
        let local = registry.services.filter { $0.managedLocal != nil }
        guard local.count == 1 else { showServiceSettings(); return }
        repairLocalComputer(local[0].id)
    }
    private func resetLocalComputer(_ id: String) {
        guard registryReady, !quitting,
              let service = registry.services.first(where: { $0.id == id }),
              (try? WorkspaceDestination.resetURL(for: service)) != nil else { return }
        // The authenticated host page owns its preview, confirmations and
        // outcome. A native page load never clears credentials or grants.
        openWorkspace(service, reset: true)
    }
    private func removeLocalComputer(_ id: String) {
        guard registryReady, let service = registry.services.first(where: { $0.id == id }),
              let local = service.managedLocal else { return }
        do { try requireIdle(service.address) } catch { showLocalError(error); return }
        removeLocalInstallation(local, observeOnly: false)
    }
    private func removeLocalInstallation(_ local: ManagedLocalInstallation, observeOnly: Bool) {
        guard registryReady, !quitting, !localOperation else { return }
        localOperation = true
        Task {
            defer { localOperation = false }
            do {
                try requireAvailableInstaller()
                let entry = try await Task.detached { try OnlineBootstrap.removalEntry(for: local, observeOnly: observeOnly) }.value
                guard registryReady, !quitting else { throw CompanionError.changedService }
                if observeOnly {
                    guard let pending = try InstalledAppHandoff.pending(), pending.installation == local,
                          pending.removalPlanIdentity != nil else { throw CompanionError.changedService }
                } else {
                    guard registry.services.contains(where: { $0.managedLocal == local }) else { throw CompanionError.changedService }
                    try requireIdle(local.origin)
                }
                try await launchInstallerEntry(entry)
            } catch { showLocalError(error) }
        }
    }
    private func openSetupContinuation(_ pending: InstalledAppHandoff) {
        guard registryReady, !quitting, !localOperation else { return }
        localOperation = true
        Task {
            defer { localOperation = false }
            do {
                guard try InstalledAppHandoff.pending() == pending else { throw CompanionError.changedService }
                let entry = try OnlineBootstrap.continuationEntry(for: pending.installation)
                try await launchInstallerEntry(entry)
            } catch { showLocalError(error) }
        }
    }
    private func launchInstallerEntry(_ entry: (application: URL, arguments: [String])) async throws {
        try requireAvailableInstaller()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = entry.arguments; configuration.createsNewApplicationInstance = false
        let _: NSRunningApplication = try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(at: entry.application, configuration: configuration) { app, error in
                if let error { continuation.resume(throwing: error) }
                else if let app { continuation.resume(returning: app) }
                else { continuation.resume(throwing: OnlineBootstrap.repairUnavailable) }
            }
        }
    }
    private func repairLocalComputer(_ id: String) {
        guard !workspaces.restarting, !maintenanceBusy else { return }
        if let hostSetup, hostSetup.window?.isVisible == true { hostSetup.showWindow(nil); return }
        guard registryReady, !localOperation, !quitting,
              let service = registry.services.first(where: { $0.id == id }), let local = service.managedLocal else { return }
        localOperation = true
        Task {
            var presentedEmbeddedRepair = false
            defer {
                if !presentedEmbeddedRepair { localOperation = false; refreshLocalService(force: true) }
            }
            do {
                if HostSetupRunner.available {
                    guard registryReady, !quitting, registry.services.first(where: { $0.id == id })?.managedLocal == local else {
                        throw CompanionError.changedService
                    }
                    hostSetup = HostSetupWindow(repairing: local, completed: { [weak self] in
                            guard let self else { return }
                            self.localOperation = false; self.refreshLocalService(force: true)
                        }, closed: { [weak self] in
                            guard let self, self.localOperation else { return }
                            self.localOperation = false; self.refreshLocalService(force: true)
                        })
                    presentedEmbeddedRepair = true
                    hostSetup?.showWindow(nil); NSApp.activate(ignoringOtherApps: true)
                    return
                }
                if let bundled = OnlineBootstrap.bundledResources {
                    let witness = try? await Task.detached { try OnlineBootstrap.repairWitness(for: local) }.value
                    guard registryReady, !quitting, registry.services.first(where: { $0.id == id })?.managedLocal == local else {
                        throw CompanionError.changedService
                    }
                    if witness == nil {
                        let alert = NSAlert(); alert.messageText = "Repair Amplifier on this Mac?"
                        alert.informativeText = "Amplifier could not check the existing installation. Repair will redownload and set up Amplifier while keeping your existing chats and settings."
                        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Repair Amplifier")
                        guard alert.runModal() == .alertSecondButtonReturn else { return }
                    }
                    await performThinSetup(resources: bundled, repair: true, existing: witness)
                    return
                }
                try requireAvailableInstaller()
                let entry = try await Task.detached { try OnlineBootstrap.repairEntry(for: local) }.value
                guard registryReady, !quitting, registry.services.first(where: { $0.id == id })?.managedLocal == local else {
                    throw CompanionError.changedService
                }
                try await launchInstallerEntry(entry)
            } catch { showLocalError(error) }
        }
    }
    private func requireAvailableInstaller() throws {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.amplifier.online-installer")
            .allSatisfy({ $0.isTerminated }) else {
            throw PackageFailure.refused("Amplifier Installer is already open. Finish that operation before starting another.")
        }
    }
    private func promptThinSetup(resources: URL) {
        let root = HostSetupRunner.defaultInstallation
        if HostSetupRunner.installationExists(at: root) {
            showLocalComputer()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Welcome to Amplifier"
        alert.informativeText = "Download and set up Amplifier on this Mac, or connect to another computer. Your existing chats and settings stay in place."
        alert.addButton(withTitle: "Set Up on This Mac")
        alert.addButton(withTitle: "Connect to Another Computer…")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: runThinSetup(resources: resources)
        case .alertSecondButtonReturn: showServiceSettings(); settings?.enterAddress()
        default: break
        }
    }
    private func runThinSetup(resources: URL, repair: Bool = false) {
        guard registryReady, !workspaces.restarting, !maintenanceBusy, !localOperation, !quitting else {
            startupWindow?.show(); return
        }
        localOperation = true
        Task {
            defer { localOperation = false; refreshLocalService(force: true) }
            await performThinSetup(resources: resources, repair: repair)
        }
    }
    private func performThinSetup(resources: URL, repair: Bool, existing: RepairWitness? = nil) async {
        let progress = WorkspaceStartupWindow(status: repair
            ? "Repairing Amplifier… Downloading the latest version."
            : "Setting up Amplifier… Downloading the latest version.")
        startupWindow = progress; progress.show()
        defer { startupWindow = nil; progress.close() }
        do {
            let report = try await Task.detached {
                try OnlineBootstrap.installThin(resources: resources, existing: existing) { plan in
                    guard plan.requiresPrivateFolder else { return .confirm }
                    return DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            let alert = NSAlert(); alert.messageText = "Make Amplifier’s folder private?"
                            alert.informativeText = "To protect your chats and settings, Amplifier needs to make its existing folder accessible only to your account before continuing."
                            alert.addButton(withTitle: "Make Private and Continue"); alert.addButton(withTitle: "Cancel")
                            NSApp.activate(ignoringOtherApps: true)
                            return alert.runModal() == .alertFirstButtonReturn ? .confirmPrivateFolder : .cancel
                        }
                    }
                }
            }.value
            if report.cancelled == true { return }
            guard report.ok else { throw HostSetupError.incomplete(report.message) }
            if let trust = report.trust {
                progress.setStatus("Enabling secure local connection… macOS may ask for Touch ID or your password.")
                try await Task.detached { try OnlineBootstrap.allowUserBrowserTrust(trust) }.value
            }
            guard registryReady, !quitting else { throw CompanionError.changedService }
            if report.stopped {
                if let installed = report.installation {
                    var next = registry; try next.adoptInstalled(installed); try saveRegistry(next)
                }
                progress.close()
                let alert = NSAlert(); alert.messageText = repair ? "Amplifier is repaired" : "Amplifier is installed"
                alert.informativeText = "Amplifier stayed stopped as configured. Start it from Settings when you are ready."
                alert.addButton(withTitle: "OK"); alert.runModal()
                return
            }
            guard report.ready else { throw HostSetupError.incomplete(report.message) }
            if let installed = report.installation {
                var next = registry
                let saved = try next.adoptInstalled(installed)
                try saveRegistry(next)
                let shouldOpen = progress.finish()
                connect()
                if shouldOpen { workspaces.open(saved) }
            }
        } catch {
            progress.close()
            showLocalError(error)
        }
    }
    @objc private func showLocalComputer() {
        guard !workspaces.restarting, !maintenanceBusy else { return }
        guard !localOperation else { startupWindow?.show(); return }
        guard registryReady else { showServiceSettings(); return }
        do {
            if let saved = try registry.managedWorkspace() { openWorkspace(saved); return }
        } catch { showServiceSettings(); showLocalError(error); return }
        let root = HostSetupRunner.defaultInstallation
        guard HostSetupRunner.installationExists(at: root) else {
            let alert = NSAlert(); alert.messageText = "Use Amplifier on this Mac"
            alert.informativeText = "Set up this Mac, or connect to a computer that already runs Amplifier."
            alert.addButton(withTitle: "Set Up This Mac"); alert.addButton(withTitle: "Another Computer"); alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if let bundled = OnlineBootstrap.bundledResources {
                    runThinSetup(resources: bundled)
                } else {
                    let installer = URL(fileURLWithPath: "/Library/Application Support/Amplifier Installer/Amplifier Installer.app")
                    if FileManager.default.fileExists(atPath: installer.path) { NSWorkspace.shared.open(installer) }
                    else { NSWorkspace.shared.open(URL(string: "https://microsoft.github.io/amplifier/")!) }
                }
            case .alertSecondButtonReturn: showServiceSettings(); settings?.enterAddress()
            default: break
            }
            return
        }
        localOperation = true
        Task {
            var registeredLocal = false
            defer {
                localOperation = false
                if registeredLocal { refreshLocalService(force: true) }
            }
            do {
                let observed = try await Task.detached { try HostSetupRunner.observeInstalled(at: root) }.value
                guard observed.ready || observed.stopped else { throw HostSetupError.incomplete("This Mac's Amplifier is not ready. Open its installer to check it.") }
                let alert = NSAlert(); alert.messageText = "Use this Mac's Amplifier?"
                alert.informativeText = "Open Amplifier to start its local service. Closing a window keeps work running. Quitting Amplifier stops the service after confirmation. Your chats and settings stay in place."
                alert.addButton(withTitle: "Use This Mac"); alert.addButton(withTitle: "Another Computer"); alert.addButton(withTitle: "Cancel")
                let answer = alert.runModal()
                if answer == .alertSecondButtonReturn { showServiceSettings(); settings?.enterAddress(); return }
                guard answer == .alertFirstButtonReturn else { return }
                let local = observed.installation
                if observed.stopped { _ = try await Task.detached { try HostSetupRunner.service(.start, installation: local) }.value }
                var next = registry
                let saved = try next.registerWorkspace(address: local.origin, name: "This Mac", local: local)
                try saveRegistry(next)
                registeredLocal = true
                connect(); workspaces.open(saved)
            } catch { showLocalError(error) }
        }
    }
    @objc private func removeSharedSoftware() {
        guard !quitting, !workspaces.restarting, !maintenanceBusy, !localOperation, !credentialCoordinator.hasPendingOperation, sends.isEmpty, syncingDismissals.isEmpty,
              notificationWaits.isEmpty, storageReady, registryReady else {
            showLocalError(PackageFailure.refused("Finish the current native action before removing Amplifier. No work was stopped.")); return
        }
        do {
            try preserveComposerDraft()
            let package = try SoftwareRemoval.installedPackage()
            let alert = NSAlert(); alert.messageText = "Open Amplifier Uninstaller?"
            alert.informativeText = "Amplifier will close without stopping work on this Mac or other computers. Apple Installer will ask for administrator approval, then confirm removal of the shared app and Installer for all accounts. Chats and host services are kept."
            alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Open Uninstaller")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            guard !localOperation, !credentialCoordinator.hasPendingOperation, sends.isEmpty, syncingDismissals.isEmpty, notificationWaits.isEmpty else { throw CompanionError.uncertain }
            try preserveComposerDraft()
            // No download is cancelled and no host receives stop. The later
            // signed same-user child alone presents optional native cleanup.
            guard try workspaces.openSoftwareRemover(using: { NSWorkspace.shared.open(package) }) else {
                throw PackageFailure.refused("Apple Installer did not open. Your workspace windows and work are unchanged. You can continue using Amplifier.")
            }
            quitting = true
            exitingForSoftwareRemoval = true
            NSApp.terminate(nil)
        } catch { showLocalError(error) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if updater.relaunching && !explicitQuit {
            Task {
                let ready = await prepareAppUpdateRestart()
                var committed = false
                do {
                    try preserveComposerDraft()
                    committed = ready.isReady && nativeReadyForAppRestart && workspaces.commitRestart()
                } catch { showLocalError(error) }
                if !committed { await workspaces.cancelRestart() }
                else { recordOpenWindowsForQuit(); terminating = true; quitting = true }
                sender.reply(toApplicationShouldTerminate: committed)
            }
            return .terminateLater
        }
        explicitQuit = false
        do { try preserveComposerDraft() }
        catch { showLocalError(error); return .terminateCancel }
        if exitingForSoftwareRemoval { terminating = true; return .terminateNow }
        guard !maintenanceBusy else { return .terminateCancel }
        let installations = registry.services.compactMap(\.managedLocal)
        guard !quitting, !localOperation, !maintenanceBusy else { return .terminateCancel }
        let quitSnapshot = workspaces.openWorkSnapshots()
        quitting = true
        Task {
            var allowTermination = false
            defer {
                if allowTermination { recordOpenWindowsForQuit(quitSnapshot); terminating = true }
                shutdownWindow?.finish(); shutdownWindow = nil
                quitting = false; sender.reply(toApplicationShouldTerminate: allowTermination)
            }
            do {
                // The termination owner cancels app-only restart preparation
                // before observing or stopping services, including remote-only Quit.
                await workspaces.cancelRestart()
                if installations.isEmpty { allowTermination = true; return }
                let pending = try InstalledAppHandoff.pending()
                @MainActor
                func unchanged() throws {
                    guard registryReady, registry.services.compactMap(\.managedLocal) == installations,
                          try InstalledAppHandoff.pending() == pending else { throw CompanionError.changedService }
                }
                var running: [ManagedLocalInstallation] = []
                for installation in installations {
                    try unchanged()
                    let observed = try await Task.detached {
                        try OnlineBootstrap.observeForQuit(installation, pending: pending)
                    }.value
                    try unchanged()
                    if observed?.ready == true { running.append(installation) }
                }
                if !running.isEmpty {
                    // Companion visibility is filtered and can be stale. Until
                    // the installed owner exposes active work, never call it idle.
                    let alert = NSAlert(); alert.messageText = "Quit Amplifier and stop this Mac?"
                    alert.informativeText = "Any work still running on this Mac will be interrupted. Your chats are kept. Other computers keep running."
                    alert.addButton(withTitle: "Keep Running"); alert.addButton(withTitle: "Quit and Stop")
                    guard alert.runModal() == .alertSecondButtonReturn else { return }
                    let progress = WorkspaceShutdownWindow(); shutdownWindow = progress; progress.show()
                    try preserveComposerDraft()
                    for installation in running {
                        try unchanged()
                        try progress.waitForStop { _ = try HostSetupRunner.service(.stop, installation: installation) }
                        try unchanged()
                    }
                }
                // Observation and service shutdown awaited the installed owner.
                // Preserve any editing completed during that interval before exit.
                try preserveComposerDraft()
                try unchanged()
                allowTermination = true
            } catch {
                shutdownWindow?.finish(); shutdownWindow = nil
                do {
                    allowTermination = try WorkspaceShutdownWindow.confirmQuitAfterFailure(error,
                        preserveDraft: preserveComposerDraft)
                } catch { showLocalError(error, title: "Your draft couldn’t be saved") }
            }
        }
        return .terminateLater
    }
    @objc private func toggleEditInk() {
        _ = inkOverlay.toggleEditMode()
    }
    @objc private func copyInkOverlay() {
        _ = inkOverlay.copyInk()
    }
    @objc private func clearInkOverlay() {
        inkOverlay.clearAll()
    }
    private func refreshInkMenuItems() {
        let canEdit = !inkOverlay.store.controlLeaseActive
        for item in editInkMenuItems.allObjects {
            item.title = editInkToggleTitle
            item.isEnabled = canEdit
            applyMenuShortcut(for: .toggleEditInk, to: item)
        }
    }
    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(reopenLastWindows):
            let targets = currentReopenTargets()
            menuItem.title = reopenMenuTitle(for: targets)
            return !quitting && !maintenanceBusy && !restoringWindows && !workspaces.restarting && !targets.isEmpty
        case #selector(toggleEditInk):
            menuItem.title = editInkToggleTitle
            applyMenuShortcut(for: .toggleEditInk, to: menuItem)
            return !inkOverlay.store.controlLeaseActive
        case #selector(copyInkOverlay), #selector(clearInkOverlay):
            return !inkOverlay.store.items.isEmpty
        case #selector(toggleWebInspector):
            refreshWebInspectorMenuItems()
            return !webInspectorLocked
        default:
            return true
        }
    }
    private func applyMenuShortcut(for action: InkHotkeyAction, to item: NSMenuItem) {
        let combo = GlobalHotkeyManager.combo(for: action, in: defaults)
        if let eq = combo.menuKeyEquivalent {
            item.keyEquivalent = eq.key
            item.keyEquivalentModifierMask = eq.modifiers
        } else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
    }
    private func addGlobalInkShortcutItem(to menu: NSMenu) {
        let toggle = menu.addItem(withTitle: "", action: #selector(toggleGlobalInkShortcuts), keyEquivalent: "")
        toggle.target = self
        globalInkShortcutMenuItems.add(toggle)
        refreshGlobalInkShortcutItems()
        let ptt = menu.addItem(withTitle: "", action: #selector(togglePushToTalkShortcut), keyEquivalent: "")
        ptt.target = self
        pushToTalkShortcutMenuItems.add(ptt)
        refreshPushToTalkShortcutItems()
        let configure = menu.addItem(withTitle: "Configure Global Shortcuts…", action: #selector(showGlobalShortcuts), keyEquivalent: "")
        configure.target = self
    }
    private func refreshGlobalInkShortcutItems() {
        let enabled = GlobalHotkeyManager.inkShortcutsEnabled(in: defaults)
        let conflict = !inkShortcutFailures.isEmpty
        let quick = GlobalHotkeyManager.combo(for: .quickInvoke, in: defaults).displayString
        let edit = GlobalHotkeyManager.combo(for: .toggleEditInk, in: defaults).displayString
        let detail = conflict
            ? "Global shortcuts unavailable: " + inkShortcutFailures.sorted { $0.key < $1.key }
                .map { "\(InkHotkeyAction(rawValue: $0.key)?.displayTitle ?? $0.key): \($0.value.userDescription)" }
                .joined(separator: "; ")
            : "\(quick): Quick Message; \(edit): Edit Ink. App menu shortcuts always remain available."
        for toggle in globalInkShortcutMenuItems.allObjects {
            toggle.title = "Enable Global Ink Shortcuts (\(quick), \(edit))" + (conflict ? " — Unavailable (Conflict)" : "")
            toggle.state = enabled ? .on : .off
            toggle.toolTip = detail
        }
        refreshInkMenuItems()
    }
    private func configureGlobalInkShortcuts() {
        let enabled = !shortcutRecordingSuspended && GlobalHotkeyManager.inkShortcutsEnabled(in: defaults)
        inkShortcutFailures = hotkeys.configureInkShortcuts(
            enabled: enabled,
            quickInvoke: { [weak self] in self?.newQuickMessage() },
            toggleEditInk: { [weak self] in self?.toggleEditInk() },
            combos: GlobalHotkeyManager.resolvedCombos(in: defaults))
        refreshGlobalInkShortcutItems()
    }
    @objc private func toggleGlobalInkShortcuts() {
        defaults.set(!GlobalHotkeyManager.inkShortcutsEnabled(in: defaults), forKey: GlobalHotkeyManager.inkPreferenceKey)
        configureGlobalInkShortcuts() // Disabling unregisters immediately.
        shortcutsWindow?.refresh()
        rebuildMenu()
    }
    private func refreshPushToTalkShortcutItems() {
        let enabled = GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults)
        let conflict = !pushToTalkShortcutFailures.isEmpty
        let pttCombo = GlobalHotkeyManager.combo(for: .pushToTalk, in: defaults).displayString
        let detail = conflict
            ? "Global voice shortcut unavailable: " + pushToTalkShortcutFailures.sorted { $0.key < $1.key }
                .map { "\(InkHotkeyAction(rawValue: $0.key)?.displayTitle ?? $0.key): \($0.value.userDescription)" }
                .joined(separator: "; ")
            : "Voice: press \(pttCombo) to start or end a silent voice session in a local workspace, or hold during push-to-talk and release to send."
        for toggle in pushToTalkShortcutMenuItems.allObjects {
            toggle.title = "Enable Global Voice Shortcut (\(pttCombo))" + (conflict ? " — Unavailable (Conflict)" : "")
            toggle.state = enabled ? .on : .off
            toggle.toolTip = detail
        }
    }
    private func syncVoicePill(_ state: WorkspaceVoiceHUDState) {
        lastVoiceHUDState = state
        let hint = GlobalHotkeyManager.combo(for: .pushToTalk, in: defaults).displayString
        switch state {
        case .hidden:
            voicePill.update(.hidden)
        case .starting:
            voicePill.update(.starting)
        case .ready(let micMode, let replyMode, let muted, let talking):
            voicePill.update(.ready(shortcutHint: hint, micMode: micMode, replyMode: replyMode, muted: muted, talking: talking))
        case .notice(let message):
            voicePill.update(.notice(message))
        }
    }
    private func configurePushToTalkShortcut() {
        pttHotkeys.onTrigger = { [weak self] action in
            if action == .pushToTalk { _ = self?.workspaces.triggerVoiceShortcutPress() }
        }
        pttHotkeys.onRelease = { [weak self] action in
            if action == .pushToTalk { self?.workspaces.triggerVoiceShortcutRelease() }
        }
        pttHotkeys.onCancel = { [weak self] action in
            if action == .pushToTalk { self?.workspaces.triggerVoiceShortcutCancel() }
        }
        let enabled = !shortcutRecordingSuspended && GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults)
        pushToTalkShortcutFailures = pttHotkeys.configure(
            enabled: enabled,
            registerInkShortcuts: false, registerPushToTalk: true,
            combos: GlobalHotkeyManager.resolvedCombos(in: defaults))
        refreshPushToTalkShortcutItems()
        syncVoicePill(lastVoiceHUDState)
    }
    @objc private func togglePushToTalkShortcut() {
        defaults.set(!GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults),
                     forKey: GlobalHotkeyManager.pushToTalkPreferenceKey)
        configurePushToTalkShortcut() // Disabling while held sends cancel, not commit.
        shortcutsWindow?.refresh()
        rebuildMenu()
    }
    @objc private func showGlobalShortcuts() {
        if shortcutsWindow == nil {
            shortcutsWindow = GlobalShortcutsWindow(
                defaults: defaults,
                onChanged: { [weak self] in
                    guard let self else { return }
                    self.configureGlobalInkShortcuts()
                    self.configurePushToTalkShortcut()
                    self.rebuildMenu()
                },
                onRecordingChanged: { [weak self] suspended in
                    guard let self else { return }
                    self.shortcutRecordingSuspended = suspended
                    self.configureGlobalInkShortcuts()
                    self.configurePushToTalkShortcut()
                },
                currentFailures: { [weak self] in
                    guard let self else { return [:] }
                    return self.inkShortcutFailures.merging(self.pushToTalkShortcutFailures) { _, rhs in rhs }
                }
            )
        }
        shortcutsWindow?.present()
    }
    @objc private func toggleTempo() {
        composer?.close()
        guard composer?.window?.isVisible != true else { return }
        closeBubbles()
        defaults.set(panel.isVisible, forKey: "hideTempo"); applyAppearance(); rebuildMenu()
    }
    private func applyAppearance() {
        let shape = AvatarCatalog.canonical(defaults.string(forKey: "shape") ?? "relay")
        defaults.set(shape, forKey: "shape")
        sprite.load(shape, palette: defaults.string(forKey: "palette") ?? "blue", finish: defaults.string(forKey: "finish") ?? "clear")
        let visible = !defaults.bool(forKey: "hideTempo")
        companionViewMenuItem?.title = companionToggleTitle
        if visible { panel.orderFrontRegardless() } else {
            panel.orderOut(nil); composer?.window?.orderOut(nil); surface.setComposing(false)
        }
        surface.handle.setTheme(defaults.string(forKey: "shape") ?? "relay", palette: defaults.string(forKey: "palette") ?? "blue")
        surface.handle.animationsEnabled = visible
        sprite.animate(visible)
        if bubblesOpen { bubbles.position(panel) }
    }
    private func preferenceChanged(_ key: String) {
        if key == "shape" || key == "palette" || key == "finish" || key == "hideTempo" { applyAppearance() }
        if key == "notifications", defaults.bool(forKey: key) {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshNotificationSettings() }
            }
        }
        rebuildMenu(); requestVisibleDetails()
    }
    private func updateSettingsServices() {
        allSettings.forEach { $0.updateServices(registry.services, preferredID: registry.preferredID,
            statuses: Dictionary(uniqueKeysWithValues: orderedConnections.map { ($0.registration.id, $0.status + ($0.dismissalStatus.map { " · " + $0 } ?? "")) }),
            catalogError: registryReady ? nil : "Saved services could not be read. Existing credentials and replies are kept. Keep your settings for recovery before trying again.") }
    }
    @objc private func showServiceSettings() { openSettings(section: .computers) }
    @objc private func showCompanionSettings() { openSettings(section: .companion) }
    @objc private func showUpdateSettings() {
        if updater.awaitingRelaunch { performMaintenance(check: true); return }
        openSettings(section: .updates)
        performMaintenance(check: true)
    }
    @objc private func showHelp() {
        NSWorkspace.shared.open(URL(string: "https://github.com/microsoft/amplifier-client-macos/blob/main/SUPPORT.md")!)
    }
    @objc private func showFeedback() {
        NSWorkspace.shared.open(URL(string: "https://github.com/microsoft/amplifier-client-macos/issues/new/choose")!)
    }
    @objc private func showConnectionDetails() {
        let alert = NSAlert(); alert.messageText = "Connection details"
        alert.informativeText = [status, localStatus, notificationStatus, notificationError].compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: "Done"); alert.addButton(withTitle: "Reconnect")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { wake() }
    }
    @objc private func showSettings() { openSettings(section: nil) }
    private func openSettings(section: WorkspaceSettingsSection?) {
        guard !quitting else { shutdownWindow?.show(); return }
        let service = workspaces.focusedService ?? selected?.registration
        let available = registryReady && (service?.managedLocal == nil || (localSnapshot?.ready == true
            && localSnapshot?.installation == service?.managedLocal && !localOperation))
        workspaces.openSettings(service, section: section, hostAvailable: available)
        updateSettingsServices(); updateLocalPresentation(); refreshLocalService()
    }
    private func makeSettings(in window: NSWindow) -> WorkspaceLocalSettings {
        if let existing = settingsContents.object(forKey: window) {
            return WorkspaceLocalSettings(view: existing.view, present: { [existing] section, service, nativeOnly in
                existing.present(section: section, service: service, nativeOnly: nativeOnly)
            }, read: { [existing] in existing.read(service: $0) },
                perform: { [existing] in try existing.perform($0, args: $1) },
                observe: { [existing] in existing.changed = $0 })
        }
        weak var requestedSettings: SettingsContent?
        let content = SettingsContent(defaults: defaults, recoveryPath: storageReady ? nil : journalURL.path,
                preferenceChanged: { [weak self] key in self?.preferenceChanged(key) },
                connectionAction: { [weak self] action, id in try await self?.changeConnection(action, id: id) },
                selectService: { [weak self] id in
                    guard let self, self.registry.services.contains(where: { $0.id == id }) else { return }
                    var next = self.registry; next.preferredID = id
                    try self.saveRegistry(next); self.rebuildMenu()
                },
                renameService: { [weak self] id, name in
                    guard let self, let state = self.connections[id] else { return }
                    var record = state.registration; record.name = NoticeText.plain(name, limit: 60)
                    var next = self.registry; next.replace(record); try self.saveRegistry(next)
                    state.registration = record; self.rebuildMenu()
                },
                manageDevices: { address in
                    let endpoint = try Endpoint(address)
                    NSWorkspace.shared.open(endpoint.route("devices"))
                }, guidedConnection: HostSetupRunner.available ? { [weak self] in
                    guard let self else { return }
                    if self.hostConnection?.window?.isVisible != true {
                        self.hostConnection = HostConnectionWindow(savedServices: self.registry.services,
                            verifySaved: { [weak self] saved in
                                guard let self, self.registry.services.contains(saved), !saved.paused,
                                      let identity = saved.hostIdentity else {
                                    throw HostSetupError.incomplete("This saved connection needs attention in Connection settings.")
                                }
                                guard let token = try await self.credentialCoordinator.readCredential(for: saved.address), !token.isEmpty else {
                                    throw HostSetupError.incomplete("Connect this Mac again in Connection settings.")
                                }
                                let client = HostClient(endpoint: saved.endpoint, token: token, clientID: self.journal.clientID)
                                defer { client.cancelRequests() }
                                try await client.verifyHostIdentity(identity)
                                guard self.registry.services.contains(saved), !saved.paused else { throw CompanionError.changedService }
                            }, openSaved: { [weak self] saved in
                                // Opening a verified saved destination does not retarget a
                                // composer, registration, credential or pending reply.
                                self?.workspaces.open(saved)
                            }, manual: { requestedSettings?.enterAddress() }) { origin in
                            requestedSettings?.connectLocalHost(origin)
                        }
                    }
                    self.hostConnection?.showWindow(nil)
                    self.hostConnection?.window?.makeKeyAndOrderFront(nil)
                } : nil, openWorkspace: { [weak self] address, name in
                    guard let self else { return }
                    var next = self.registry
                    let service = try next.registerWorkspace(address: address, name: name)
                    try self.saveRegistry(next); self.connect(); self.openWorkspace(service)
                }, useThisMac: { [weak self] in self?.showLocalComputer() }, repairLocal: { [weak self] id in self?.repairLocalComputer(id) }, resetLocal: { [weak self] id in self?.resetLocalComputer(id) }, removeLocal: { [weak self] id in self?.removeLocalComputer(id) }, pair: { address, showCode in
                    let endpoint = try Endpoint(address)
                    var random = [UInt8](repeating: 0, count: 32)
                    guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw PairingError.unavailable }
                    func encoded(_ data: Data) -> String {
                        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                    }
                    let verifier = encoded(Data(random))
                    let challenge = encoded(Data(SHA256.hash(data: Data(verifier.utf8))))
                    let client = PairingClient(endpoint: endpoint)
                    let request = try await client.begin(name: "Amplifier on " + String((Host.current().localizedName ?? "this Mac").prefix(60)), challenge: challenge)
                    try Task.checkCancellation()
                    showCode(request.code)
                    guard NSWorkspace.shared.open(try request.browserURL(endpoint: endpoint)) else { throw PairingError.unavailable }
                    let deadline = Date().addingTimeInterval(TimeInterval(request.expiresIn))
                    while Date() < deadline {
                        try await Task.sleep(nanoseconds: UInt64(request.interval) * 1_000_000_000)
                        if let token = try await client.poll(id: request.id, verifier: verifier) { return token }
                    }
                    throw PairingError.expired
                }, localServiceAction: { [weak self] command in self?.performLocalService(command) },
                removeSoftware: { [weak self] in self?.removeSharedSoftware() },
                checkDesktopUpdate: { [weak self] in self?.updater.check() },
                checkDesktopUpdateSilently: { [weak self] in self?.updater.checkSilently() },
                checkAmplifierUpdate: { [weak self] in self?.performMaintenance(check: true) },
                desktopUpdateState: { [weak self] in (self?.updater.canCheck ?? false,
                    self?.updater.canCheckSilently ?? false, self?.updater.available ?? false,
                    self?.updater.automaticallyChecks, self?.updater.summary ?? "Updates unavailable") },
                automaticDesktopUpdates: { [weak self] enabled in self?.updater.setAutomaticallyChecks(enabled) },
                updateAmplifier: { [weak self] in self?.performMaintenance(check: false) },
                maintenanceState: { [weak self] in
                    guard let self else { return ("Updates unavailable", false) }
                    return (self.maintenanceMessage + "\n" + self.updater.summary,
                        !self.maintenanceBusy && !self.localOperation && !self.workspaces.restarting && !self.quitting && self.updater.canCheck)
                },
                connect: { [weak self] address, token, name in
                    guard let self else { throw CompanionError.uncertain }
                    try await self.credentialCoordinator.connect(address: address, token: token, name: name)
                }, webInspectorEnabled: webInspectorEnabled)
        requestedSettings = content; content.containingWindow = window
        settingsContents.setObject(content, forKey: window)
        updateSettingsServices(); updateLocalPresentation()
        return WorkspaceLocalSettings(view: content.view, present: { [content] section, service, nativeOnly in
            content.present(section: section, service: service, nativeOnly: nativeOnly)
        }, read: { [content] in content.read(service: $0) },
            perform: { [content] in try content.perform($0, args: $1) },
            observe: { [content] in content.changed = $0 })
    }

}

@MainActor private final class MenuOpenDelegate: NSObject, NSMenuDelegate {
    private let onOpen: () -> Void
    init(_ onOpen: @escaping () -> Void) { self.onOpen = onOpen }
    func menuNeedsUpdate(_ menu: NSMenu) { onOpen() }
}

MainActor.assumeIsolated {
    do {
        let lease = try SoftwareUse.sharedAdmissionForCurrentExecutable()
        withExtendedLifetime(lease) {
            if Array(CommandLine.arguments.dropFirst()) == [NativeSettingsRemoval.argument] {
                _ = PackageApplication.shared
                Task { @MainActor in
                    do { exit(try await NativeSettingsRemoval.run()) }
                    catch {
                        let alert = NSAlert(); alert.messageText = "Removal needs attention"
                        alert.informativeText = "Native cleanup was not confirmed. Remaining software and data are kept. Check the original Installer result before another attempt."
                        alert.addButton(withTitle: "OK"); _ = PackageApplication.present(alert)
                        exit(1)
                    }
                }
                NSApplication.shared.run()
            } else {
                let app = NSApplication.shared
                let controller = AppController()
                app.delegate = controller
                withExtendedLifetime(controller) { app.run() }
            }
        }
    } catch {
        let alert = NSAlert(); alert.messageText = "Amplifier could not open"
        alert.informativeText = "The installed app is being removed or its identity could not be confirmed. No host or saved data was changed."
        alert.addButton(withTitle: "OK"); _ = alert.runModal()
    }
}
#else
print("Amplifier for Mac requires macOS 26 or later.")
#endif
