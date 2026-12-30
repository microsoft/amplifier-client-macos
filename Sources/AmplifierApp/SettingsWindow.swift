#if os(macOS)
import AppKit
import WebKit
import ServiceManagement
#if !NATIVE_CHECK
import ClientCore
import WorkspaceKit
#endif

/// Local settings retain their existing owners. Their only ordinary form is the
/// shared client presentation; native sheets collect credentials at action time.
@MainActor final class SettingsContent: NSObject, WKNavigationDelegate {
    let view: WKWebView
    func setWebInspectorEnabled(_ enabled: Bool) { view.isInspectable = enabled }
    var window: NSWindow? { view.window ?? containingWindow }
    weak var containingWindow: NSWindow?
    var changed: (() -> Void)?
    private var bridge: WorkspaceSettingsBridge!
    private let rendererURL: URL?
    private let defaults: UserDefaults
    private let loginItem = LoginItemController()
    private var services: [RegisteredService] = []
    private var statuses: [String: String] = [:]
    private var preferredID: String?
    private var context: RegisteredService?
    private var catalogAvailable = true
    private var nativeOnly = true
    private var section: WorkspaceSettingsSection = .general
    private var localStatus = "Checking this Mac’s service…"
    private var serviceActions: Set<String> = []
    private var localHostAvailable = false
    private var notice = ""
    private var pendingRollbackFailure: String?
    private var operationTask: Task<Void, Never>?
    private var operationSequence: UInt64 = 0
    private var pairingConnectionID: String?
    private var revision = 0
    private var documentRevision = 0
    private var lastSnapshot: Data?
    private var lastActionState: Data?
    private let preferenceChanged: (String) -> Void
    private let connectionAction: ((ConnectionAction, String) async throws -> Void)?
    private let selectService: ((String) throws -> Void)?
    private let renameService: ((String, String) throws -> Void)?
    private let manageDevices: ((String) throws -> Void)?
    private let guidedConnection: (() -> Void)?
    private let openWorkspace: ((String, String) throws -> Void)?
    private let useThisMac: (() -> Void)?
    private let repairLocal: ((String) -> Void)?
    private let resetLocal: ((String) -> Void)?
    private let removeLocal: ((String) -> Void)?
    private let pair: ((String, @escaping (String) -> Void) async throws -> String)?
    private let localServiceAction: ((String) -> Void)?
    private let removeSoftware: (() -> Void)?
    private let checkDesktopUpdate: (() -> Void)?
    private let checkDesktopUpdateSilently: (() -> Void)?
    private let checkAmplifierUpdate: (() -> Void)?
    private let desktopUpdateState: (() -> (canCheck: Bool, canCheckSilently: Bool, available: Bool, automatic: Bool?, summary: String))?
    private let automaticDesktopUpdates: ((Bool) -> Void)?
    private let updateAmplifier: (() -> Void)?
    private let maintenanceState: (() -> (summary: String, canUpdate: Bool))?
    private let connect: (String, String, String) async throws -> Void

    init(defaults: UserDefaults, recoveryPath: String?,
         preferenceChanged: @escaping (String) -> Void, connectionAction: ((ConnectionAction, String) async throws -> Void)? = nil, selectService: ((String) throws -> Void)? = nil, renameService: ((String, String) throws -> Void)? = nil, manageDevices: ((String) throws -> Void)? = nil, guidedConnection: (() -> Void)? = nil, openWorkspace: ((String, String) throws -> Void)? = nil, useThisMac: (() -> Void)? = nil, repairLocal: ((String) -> Void)? = nil, resetLocal: ((String) -> Void)? = nil, removeLocal: ((String) -> Void)? = nil, pair: ((String, @escaping (String) -> Void) async throws -> String)? = nil, localServiceAction: ((String) -> Void)? = nil, removeSoftware: (() -> Void)? = nil, checkDesktopUpdate: (() -> Void)? = nil, checkDesktopUpdateSilently: (() -> Void)? = nil, checkAmplifierUpdate: (() -> Void)? = nil, desktopUpdateState: (() -> (canCheck: Bool, canCheckSilently: Bool, available: Bool, automatic: Bool?, summary: String))? = nil, automaticDesktopUpdates: ((Bool) -> Void)? = nil, updateAmplifier: (() -> Void)? = nil, maintenanceState: (() -> (summary: String, canUpdate: Bool))? = nil, connect: @escaping (String, String, String) async throws -> Void, rendererURL: URL? = nil, webInspectorEnabled: Bool = false) {
        self.defaults = defaults
        self.preferenceChanged = preferenceChanged; self.connectionAction = connectionAction
        self.selectService = selectService; self.renameService = renameService; self.manageDevices = manageDevices
        self.guidedConnection = guidedConnection; self.openWorkspace = openWorkspace; self.useThisMac = useThisMac
        self.repairLocal = repairLocal; self.resetLocal = resetLocal; self.removeLocal = removeLocal; self.pair = pair
        self.localServiceAction = localServiceAction; self.removeSoftware = removeSoftware
        self.checkDesktopUpdate = checkDesktopUpdate; self.checkAmplifierUpdate = checkAmplifierUpdate; self.desktopUpdateState = desktopUpdateState
        self.checkDesktopUpdateSilently = checkDesktopUpdateSilently
        self.automaticDesktopUpdates = automaticDesktopUpdates; self.updateAmplifier = updateAmplifier
        self.maintenanceState = maintenanceState; self.connect = connect
        self.rendererURL = rendererURL ?? Bundle.main.resourceURL?.appendingPathComponent("Settings/native-settings.html")
        let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.tabFocusesLinks = true
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 680), configuration: configuration)
        view.isInspectable = webInspectorEnabled
        super.init()
        view.setAccessibilityLabel("Amplifier Settings"); view.navigationDelegate = self
        if recoveryPath != nil { notice = "Saved messages need recovery. Open View → Saved messages." }
        if let url = self.rendererURL {
            bridge = WorkspaceSettingsBridge(documentURL: url, read: { [weak self] in self?.read() ?? [:] },
                perform: { [weak self] action, args in
                    guard let self else { throw SettingsError.unavailable }
                    return try self.perform(action, args: args)
                })
            bridge.isCurrent = { [weak self] in
                self?.nativeOnly == true && self?.view.window?.isVisible == true && self?.view.isHidden == false
            }
            bridge.documentRevision = { [weak self] in self?.documentRevision ?? -1 }
            bridge.webView = view; bridge.install(in: view.configuration)
            if FileManager.default.fileExists(atPath: url.path) {
                view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            } else {
                view.loadHTMLString("<p>This build is missing the shared Settings page.</p>", baseURL: nil)
            }
        }
        loginItem.refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshForPresentation),
            name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    enum SettingsError: Error, LocalizedError {
        case unavailable, changed, unsupported
        var errorDescription: String? {
            switch self {
            case .unavailable: "This action is not available for the selected computer."
            case .changed: "Settings changed. Check the current value and try again."
            case .unsupported: "This Settings action is not supported."
            }
        }
    }
    private var contextService: RegisteredService? {
        context.flatMap { captured in services.first {
            $0.id == captured.id && $0.address == captured.address && $0.workspaceProfileID == captured.workspaceProfileID
                && $0.workspaceHostIdentity == captured.workspaceHostIdentity && $0.hostIdentity == captured.hostIdentity
        } }
    }
    /// Remote workspaces never acquire this Mac's service authority by rendering
    /// Settings. Offline Settings can select the one exact managed local owner.
    private var localRecord: RegisteredService? {
        guard catalogAvailable else { return nil }
        if context != nil { return contextService?.managedLocal != nil ? contextService : nil }
        let local = services.filter { $0.managedLocal != nil }
        return local.count == 1 ? local.first : nil
    }
    private var localContext: Bool { context == nil || contextService?.managedLocal != nil }
    var hasPendingConnectionOperation: Bool { operationTask != nil }
    var readyForAppRestart: Bool { operationTask == nil && window?.attachedSheet == nil }
    func cancelPendingConnectionOperation() { operationTask?.cancel() }
    func reportCredentialRollbackFailure(_ error: Error) {
        let message = error.localizedDescription
        if operationTask == nil {
            pendingRollbackFailure = nil
            notice = message
            publish()
        } else {
            if let existing = pendingRollbackFailure, !existing.isEmpty {
                if !existing.contains(message) {
                    pendingRollbackFailure = existing + " " + message
                }
            } else {
                pendingRollbackFailure = message
            }
            NSLog("Amplifier Settings: retained credential rollback failure while another operation is active: %@", message)
        }
    }
    private func consumePendingRollbackFailure() -> String? {
        defer { pendingRollbackFailure = nil }
        return pendingRollbackFailure
    }
    var showingUpdates: Bool { window?.isVisible == true && section == .updates }
    func read(service: RegisteredService?) -> [String: Any] {
        context = service; nativeOnly = false
        return read()
    }
    private static func boundedLabel(_ text: String) -> String {
        let clean = String(text.unicodeScalars.filter { $0.value >= 32 || $0.value == 9 || $0.value == 10 })
        return clean.count <= 500 ? clean : String(clean.prefix(499)) + "…"
    }
    func read() -> [String: Any] {
        let local = localRecord, desktop = desktopUpdateState?(), maintenance = maintenanceState?()
        let automatic: Any
        if let value = desktop?.automatic { automatic = value } else { automatic = NSNull() }
        let usable = catalogAvailable && operationTask == nil
        let actions = usable && local != nil ? serviceActions : []
        let state = actions.contains("start") ? "stopped" : actions.contains("stop") ? "running" : "unknown"
        var preferences: [String: Any] = ["openAtLogin": loginItem.requested,
            "tempoEnabled": !defaults.bool(forKey: "hideTempo"), "notificationsEnabled": defaults.bool(forKey: "notifications"),
            "includeAllChats": defaults.bool(forKey: "notifyAll"), "tempoOngoingWork": defaults.bool(forKey: "workBubbles"),
            "tempoGroupByComputer": defaults.bool(forKey: "groupNoticesByService"),
            "tempoComputerHeadings": defaults.object(forKey: "showNoticeServiceHeadings") as? Bool ?? true]
        for (field, key, fallback) in [("tempoNoticeVisibility", "noticeVisibility", "visible"),
            ("tempoShape", "shape", "relay"), ("tempoPalette", "palette", "blue"), ("tempoFinish", "finish", "clear")] {
            preferences[field] = defaults.string(forKey: key) ?? fallback
        }
        let connectionRows: [[String: Any]] = services.map { record in
            let detail = statuses[record.id] ?? ""
            return ["id": record.id, "name": record.displayName,
                "isDefault": record.id == preferredID,
                "status": record.paused ? "disconnected" : (!nativeOnly && contextService?.id == record.id) ? "ready" : "saved",
                "tempoStatus": Self.boundedLabel(detail.isEmpty ? "Not enabled" : detail)]
        }
        let localService: [String: Any] = ["state": state,
            "summary": Self.boundedLabel(localContext ? localStatus : "This computer is managed from its Amplifier workspace."),
            "canStart": actions.contains("start"), "canStop": actions.contains("stop"), "canRestart": actions.contains("restart"),
            "canRepair": usable && local != nil && repairLocal != nil,
            "canReset": usable && local != nil && local?.paused == false && resetLocal != nil,
            "canRemoveHost": usable && local != nil && removeLocal != nil]
        let updates: [String: Any] = ["summary": Self.boundedLabel(local != nil ? (maintenance?.summary ?? "Checking Amplifier updates…") : (desktop?.summary ?? "Desktop app updates apply to this Mac.")),
            "canCheck": (local != nil ? checkAmplifierUpdate != nil : checkDesktopUpdateSilently != nil) && desktop?.canCheck != false,
            "canCheckSilently": checkDesktopUpdateSilently != nil && desktop?.canCheckSilently == true,
            "canUpdate": local != nil ? (updateAmplifier != nil && maintenance?.canUpdate == true)
                : (checkDesktopUpdate != nil && desktop?.available == true && desktop?.canCheck == true),
            "automatic": automatic]
        var snapshot: [String: Any] = ["version": 1, "platform": "macos",
            "deviceName": Self.boundedLabel(Host.current().localizedName ?? "This Mac"),
            "appVersion": Self.boundedLabel(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"),
            "preferences": preferences, "login": ["detail": Self.boundedLabel(loginItem.detail), "needsApproval": loginItem.needsApproval],
            "connections": connectionRows,
            "currentConnectionId": contextService?.id as Any? ?? NSNull(),
            "pairingConnectionId": pairingConnectionID as Any? ?? NSNull(),
            "localService": localService,
            "updates": updates,
            "canRemoveApp": removeSoftware != nil,
            "appearance": ["colorScheme": view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"],
            "notice": Self.boundedLabel(notice)]
        if let current = contextService {
            snapshot["connectedHost"] = ["id": current.id, "name": current.displayName,
                "isLocal": current.managedLocal != nil, "available": !nativeOnly && !current.paused]
        } else { snapshot["connectedHost"] = NSNull() }
        // Compare only actionable Settings inputs for revision. Background polls of
        // live chat counts or hidden-view appearance must not invalidate a click.
        let actionState: [String: Any] = [
            "preferences": preferences,
            "connections": connectionRows.map { row in
                ["id": row["id"]!, "name": row["name"]!, "isDefault": row["isDefault"]!, "status": row["status"]!]
            },
            "currentConnectionId": snapshot["currentConnectionId"]!,
            "pairingConnectionId": snapshot["pairingConnectionId"]!,
            "operationBusy": operationTask != nil,
            "connectedHost": snapshot["connectedHost"]!,
            "catalogAvailable": catalogAvailable,
            "localService": ["state": state, "canStart": localService["canStart"]!, "canStop": localService["canStop"]!,
                "canRestart": localService["canRestart"]!, "canRepair": localService["canRepair"]!,
                "canReset": localService["canReset"]!, "canRemoveHost": localService["canRemoveHost"]!],
            "updates": ["canCheck": updates["canCheck"]!, "canUpdate": updates["canUpdate"]!, "automatic": automatic],
            "canRemoveApp": removeSoftware != nil
        ]
        let actionData = try? JSONSerialization.data(withJSONObject: actionState, options: [.sortedKeys])
        if actionData != lastActionState { revision += 1; lastActionState = actionData }
        snapshot["revision"] = revision
        return snapshot
    }
    private func publish(forPresentation: Bool = false) {
        let snapshot = read()
        var display = snapshot
        display.removeValue(forKey: "revision")
        let data = try? JSONSerialization.data(withJSONObject: display, options: [.sortedKeys])
        let changedDisplay = data != lastSnapshot
        if changedDisplay { lastSnapshot = data }
        guard forPresentation || changedDisplay else { return }
        bridge?.publish(snapshot); changed?()
    }
    func updateServices(_ records: [RegisteredService], preferredID: String?, statuses: [String: String], catalogError: String? = nil) {
        if catalogError == nil && !catalogAvailable { notice = "" }
        catalogAvailable = catalogError == nil
        if let catalogError { notice = catalogError }
        else { services = records; self.preferredID = preferredID; self.statuses = statuses }
        publish()
    }
    func setContext(_ service: RegisteredService?) { context = service; publish() }
    func updateLocalService(_ message: String, actions: [String], hostAvailable: Bool = true) {
        localStatus = message; serviceActions = Set(actions); localHostAvailable = hostAvailable; publish()
    }
    func present(section: WorkspaceSettingsSection?, service: RegisteredService?, nativeOnly: Bool) {
        self.nativeOnly = nativeOnly; context = service
        if let section { showSection(section, persist: false) }
        loginItem.refresh(); publish(forPresentation: true)
    }
    func showSection(_ section: WorkspaceSettingsSection, persist: Bool = true) {
        self.section = section
        if nativeOnly {
            view.callAsyncJavaScript("window.dispatchEvent(new CustomEvent('amplifier-settings-navigate',{detail:{group}}))",
                arguments: ["group": section.presentationGroup], in: nil, in: .page, completionHandler: nil)
        }
    }
    func showConnection() { showSection(.computers) }
    @objc func refreshForPresentation() { loginItem.refresh(); publish() }
    func refreshDesktopUpdates() { publish() }
    func updateNoticeVisibility() { publish() }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { documentRevision += 1 }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        showSection(section, persist: false); publish(forPresentation: true)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false, let url = action.request.url,
              url.isFileURL, url.standardizedFileURL.path == rendererURL?.standardizedFileURL.path else {
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    @discardableResult func perform(_ action: String, args: [String: Any]) throws -> [String: Any] {
        guard let request = WorkspaceSettingsRequest.read(action, arguments: args) else { throw SettingsError.unsupported }
        let current = read()
        guard (request.arguments["revision"] as? NSNumber)?.intValue == current["revision"] as? Int else { throw SettingsError.changed }
        if action == "connection-tempo", args["id"] as? String == pairingConnectionID, let operationTask {
            operationTask.cancel(); notice = "Cancelling approval…"; publish(); return read()
        }
        guard window?.attachedSheet == nil else { throw SettingsError.unavailable }
        let needsCatalog = action.hasPrefix("connection-") || action.hasPrefix("service-")
            || ["manage-devices", "repair", "reset", "remove-host", "update-install"].contains(action)
        guard !needsCatalog || (catalogAvailable && operationTask == nil) else { throw SettingsError.unavailable }
        let record: RegisteredService?
        if let id = args["id"] as? String {
            guard let found = services.first(where: { $0.id == id }) else { throw SettingsError.changed }
            record = found
        } else { record = nil }
        if operationTask == nil && catalogAvailable { notice = "" }
        switch action {
        case "preference": try changePreference(args["key"] as! String, value: args["value"]!)
        case "login-settings": SMAppService.openSystemSettingsLoginItems()
        case "connection-add": if let guidedConnection { guidedConnection() } else { enterAddress() }
        case "connection-local": guard let useThisMac else { throw SettingsError.unavailable }; useThisMac()
        case "connection-edit": edit(record!)
        case "connection-default": guard let selectService else { throw SettingsError.unavailable }; try selectService(record!.id)
        case "connection-open": guard let openWorkspace else { throw SettingsError.unavailable }; try openWorkspace(record!.address, record!.name)
        case "connection-disconnect":
            guard let connectionAction else { throw SettingsError.unavailable }
            let target = record!
            let actionKind: ConnectionAction = target.paused ? .resume : .pause
            startConnectionOperation(
                for: target.id,
                pairing: false,
                pendingNotice: actionKind == .resume ? "Checking saved credential…" : "Disconnecting…",
                successNotice: "",
                cancelledNotice: actionKind == .resume
                    ? "Resume cancelled. The saved connection is unchanged."
                    : "Disconnect cancelled. The saved connection is unchanged."
            ) {
                try await connectionAction(actionKind, target.id)
            }
        case "connection-forget": forget(record!)
        case "connection-tempo": approve(record!)
        case "manage-devices": guard let contextService, let manageDevices else { throw SettingsError.unavailable }; try manageDevices(contextService.address)
        case "service-start", "service-stop", "service-restart":
            let command = String(action.dropFirst("service-".count))
            guard localRecord != nil, serviceActions.contains(command), let localServiceAction else { throw SettingsError.unavailable }
            localServiceAction(command)
        case "update-check":
            guard (current["updates"] as? [String: Any])?["canCheck"] as? Bool == true else { throw SettingsError.unavailable }
            if localRecord != nil { checkAmplifierUpdate?() } else { checkDesktopUpdateSilently?() }
        case "update-check-silent":
            guard (current["updates"] as? [String: Any])?["canCheckSilently"] as? Bool == true,
                  let checkDesktopUpdateSilently else { throw SettingsError.unavailable }
            checkDesktopUpdateSilently()
        case "update-install":
            guard (current["updates"] as? [String: Any])?["canUpdate"] as? Bool == true else { throw SettingsError.unavailable }
            if localRecord != nil { updateAmplifier?() } else { checkDesktopUpdate?() }
        case "update-automatic": guard let automaticDesktopUpdates else { throw SettingsError.unavailable }; automaticDesktopUpdates(args["value"] as! Bool)
        case "repair": guard let local = localRecord, let repairLocal else { throw SettingsError.unavailable }; repairLocal(local.id)
        case "reset": guard let local = localRecord, !local.paused, let resetLocal else { throw SettingsError.unavailable }; resetLocal(local.id)
        case "remove-host": guard let local = localRecord, let removeLocal else { throw SettingsError.unavailable }; removeLocal(local.id)
        case "remove-app": guard let removeSoftware else { throw SettingsError.unavailable }; removeSoftware()
        default: throw SettingsError.unsupported
        }
        publish(); return read()
    }
    private func changePreference(_ key: String, value: Any) throws {
        if key == "openAtLogin" { loginItem.setEnabled(value as! Bool); loginItem.refresh(); return }
        let names = ["tempoEnabled": "hideTempo", "notificationsEnabled": "notifications", "includeAllChats": "notifyAll",
            "tempoOngoingWork": "workBubbles", "tempoGroupByComputer": "groupNoticesByService",
            "tempoComputerHeadings": "showNoticeServiceHeadings", "tempoNoticeVisibility": "noticeVisibility",
            "tempoShape": "shape", "tempoPalette": "palette", "tempoFinish": "finish"]
        guard let name = names[key] else { throw SettingsError.unsupported }
        defaults.set(key == "tempoEnabled" ? !(value as! Bool) : value, forKey: name); preferenceChanged(name)
    }
    private func report(_ error: Error) { notice = error.localizedDescription; publish() }
    private func sheet(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        alert.beginSheetModal(for: window, completionHandler: completion)
    }
    func enterAddress() {
        guard operationTask == nil else { return }
        let alert = NSAlert(); alert.messageText = "Add a computer"
        alert.informativeText = "Enter the address of Amplifier on that computer. You’ll sign in in its workspace."
        alert.addButton(withTitle: "Open workspace"); alert.addButton(withTitle: "Cancel")
        let fields = NSStackView(); fields.orientation = .vertical; fields.spacing = 12
        let address = NSTextField(string: ""); address.placeholderString = "https://your-amplifier-computer"
        address.setAccessibilityLabel("Amplifier address")
        let name = NSTextField(string: ""); name.placeholderString = "Name (optional)"; name.setAccessibilityLabel("Computer name")
        fields.addArrangedSubview(address); fields.addArrangedSubview(name); fields.frame = NSRect(x: 0, y: 0, width: 380, height: 68)
        alert.accessoryView = fields
        sheet(alert) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            do { guard let openWorkspace = self.openWorkspace else { throw SettingsError.unavailable }
                try openWorkspace(address.stringValue, name.stringValue); self.notice = ""; self.publish()
            } catch { self.report(error) }
        }
    }
    private func edit(_ record: RegisteredService) {
        let alert = NSAlert(); alert.messageText = "Name this computer"; alert.informativeText = record.address
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        let name = NSTextField(string: record.name); name.frame = NSRect(x: 0, y: 0, width: 360, height: 26)
        name.setAccessibilityLabel("Computer name"); alert.accessoryView = name
        sheet(alert) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            do { guard self.services.contains(record), let rename = self.renameService else { throw SettingsError.changed }
                try rename(record.id, name.stringValue); self.publish()
            } catch { self.report(error) }
        }
    }
    private func forget(_ record: RegisteredService) {
        guard operationTask == nil else { return }
        let alert = NSAlert(); alert.messageText = "Forget this computer on this Mac?"
        alert.informativeText = "Removes this saved connection and its credential. Chats and other computers are kept."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Forget computer")
        sheet(alert) { [weak self] answer in
            guard answer == .alertSecondButtonReturn, let self else { return }
            guard self.operationTask == nil else { self.report(SettingsError.unavailable); return }
            guard self.services.contains(record), let action = self.connectionAction else { self.report(SettingsError.changed); return }
            self.startConnectionOperation(
                for: record.id,
                pairing: false,
                pendingNotice: "Forgetting computer…",
                successNotice: "Computer forgotten. Chats are kept.",
                cancelledNotice: "Forget cancelled. The saved connection is unchanged."
            ) {
                try await action(.forget, record.id)
            }
        }
    }
    func connectLocalHost(_ origin: String) {
        do {
            if !services.contains(where: { $0.address == origin }) {
                guard let openWorkspace else { throw SettingsError.unavailable }
                try openWorkspace(origin, "This Mac")
            }
            guard let record = services.first(where: { $0.address == origin }) else { throw SettingsError.changed }
            approve(record)
        } catch { report(error) }
    }
    private func approve(_ record: RegisteredService) {
        guard operationTask == nil, let pair else { return }
        let alert = NSAlert(); alert.messageText = "Connect Tempo to " + record.displayName
        alert.informativeText = "Approve this Mac in the computer’s browser, or enter an existing access token here."
        alert.addButton(withTitle: "Approve in browser"); alert.addButton(withTitle: "Use token"); alert.addButton(withTitle: "Cancel")
        let token = NSSecureTextField(string: ""); token.placeholderString = "Access token (optional)"
        token.frame = NSRect(x: 0, y: 0, width: 360, height: 26); alert.accessoryView = token
        sheet(alert) { [weak self] answer in
            let enteredToken = token.stringValue
            token.stringValue = ""
            guard let self else { return }
            guard self.services.contains(record) else {
                if answer != .alertThirdButtonReturn { self.report(SettingsError.changed) }
                return
            }
            if answer == .alertSecondButtonReturn {
                guard self.operationTask == nil else { self.report(SettingsError.unavailable); return }
                guard !enteredToken.isEmpty else { self.report(SettingsError.unavailable); return }
                self.startConnectionOperation(
                    for: record.id,
                    pairing: true,
                    pendingNotice: "Saving connection…",
                    successNotice: "Tempo connected.",
                    cancelledNotice: "Approval cancelled. The saved connection is unchanged."
                ) { [weak self] in
                    guard let self else { return }
                    try await self.connect(record.address, enteredToken, record.name)
                }
            } else if answer == .alertFirstButtonReturn {
                guard self.operationTask == nil else { self.report(SettingsError.unavailable); return }
                self.startConnectionOperation(
                    for: record.id,
                    pairing: true,
                    pendingNotice: "Opening browser approval…",
                    successNotice: "Tempo connected.",
                    cancelledNotice: "Approval cancelled. The saved connection is unchanged."
                ) { [weak self] in
                    guard let self else { return }
                    let sequence = self.operationSequence
                    let credential = try await pair(record.address) { [weak self] code in
                        guard let self, self.operationSequence == sequence else { return }
                        self.notice = "Match code \(code) in your browser, then allow the connection."
                        self.publish()
                    }
                    try Task.checkCancellation()
                    guard self.operationSequence == sequence, self.services.contains(record) else { throw SettingsError.changed }
                    self.notice = "Saving connection…"; self.publish()
                    try await self.connect(record.address, credential, record.name)
                }
            }
        }
    }
    private func startConnectionOperation(
        for connectionID: String,
        pairing: Bool,
        pendingNotice: String,
        successNotice: String?,
        cancelledNotice: String,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        operationTask?.cancel()
        operationSequence &+= 1
        let sequence = operationSequence
        notice = pendingNotice
        pairingConnectionID = pairing ? connectionID : nil
        operationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.operationSequence == sequence {
                    self.operationTask = nil
                    self.pairingConnectionID = nil
                    self.publish()
                }
            }
            do {
                try await operation()
                try Task.checkCancellation()
                if self.operationSequence == sequence {
                    if let rollbackWarning = self.consumePendingRollbackFailure() {
                        self.notice = rollbackWarning
                    } else if let successNotice {
                        self.notice = successNotice
                    }
                }
            } catch is CancellationError {
                if self.operationSequence == sequence {
                    if let rollbackWarning = self.consumePendingRollbackFailure() {
                        self.notice = rollbackWarning
                    } else {
                        self.notice = cancelledNotice
                    }
                }
            } catch {
                if self.operationSequence == sequence {
                    let operationError = error.localizedDescription
                    if let rollbackWarning = self.consumePendingRollbackFailure() {
                        self.notice = operationError.contains(rollbackWarning)
                            ? operationError
                            : operationError + " " + rollbackWarning
                    } else {
                        self.notice = operationError
                    }
                }
            }
        }
        publish()
    }
}
#endif
