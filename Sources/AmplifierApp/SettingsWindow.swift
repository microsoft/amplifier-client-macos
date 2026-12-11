#if os(macOS)
import AppKit
import ServiceManagement
#if !NATIVE_CHECK
import ClientCore
#endif

enum ConnectionAction { case pause, resume, forget }

/// Native preferences content. WorkspaceWindows owns its containing window.
@MainActor final class SettingsContent: NSObject {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 680))
    var window: NSWindow? { view.window }
    private let sectionPicker = NSPopUpButton()
    private var nativeOnly = true
    private let loginItem = LoginItemController()
    private let loginSwitch = NSSwitch()
    private let loginDetail = NSTextField(wrappingLabelWithString: "")
    private let loginSettings = NSButton(title: "Review in System Settings…", target: nil, action: nil)
    private let defaults: UserDefaults
    private let servicePicker = NSPopUpButton()
    private let defaultButton = NSButton(title: "Make Default", target: nil, action: nil)
    private let addServiceButton = NSButton(title: "Add…", target: nil, action: nil)
    private let serviceName = NSTextField(string: "")
    private let renameButton = NSButton(title: "Rename", target: nil, action: nil)
    private var services: [RegisteredService] = []
    private var statuses: [String: String] = [:]
    private var displayedPreferredID: String?
    private var editingID: String?
    private var addingService = false
    private let selectService: ((String) throws -> Void)?
    private let renameService: ((String, String) throws -> Void)?
    private let address = NSTextField(string: "")
    private let token = NSSecureTextField(string: "")
    private let connectionState = NSTextField(wrappingLabelWithString: "")
    private let result = NSTextField(wrappingLabelWithString: "")
    private let pages = NSTabView()
    private var swatches: [NSButton] = []
    private let finish = NSSegmentedControl(labels: ["Clear", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    private let noticeVisibility = NSSegmentedControl(labels: NoticeVisibility.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let sectionTitle = NSTextField(labelWithString: "")
    private let scopeLabel = NSTextField(wrappingLabelWithString: "")
    private let appearancePanes = NSSegmentedControl(labels: ["Tempo appearance", "Notifications", "Tempo activity"], trackingMode: .selectOne, target: nil, action: nil)
    private var context: RegisteredService?
    private var catalogAvailable = true
    private var localHostAvailable = false
    private let localServiceAction: ((String) -> Void)?
    private let reconnect: (() -> Void)?
    private let removeSoftware: (() -> Void)?
    private let checkDesktopUpdate: (() -> Void)?
    private let desktopUpdateState: (() -> (canCheck: Bool, automatic: Bool?))?
    private let automaticDesktopUpdates: ((Bool) -> Void)?
    private let updateAmplifier: (() -> Void)?
    private let maintenanceState: (() -> (summary: String, canUpdate: Bool))?
    private let localStatus = NSTextField(wrappingLabelWithString: "Checking this Mac’s service…")
    private var serviceButtons: [NSButton] = []
    private let desktopCheck = NSButton(title: "Check for updates", target: nil, action: nil)
    private let updateButton = NSButton(title: "Update Amplifier", target: nil, action: nil)
    private let maintenanceSummary = NSTextField(wrappingLabelWithString: "")
    private let automaticCheck = NSButton(checkboxWithTitle: "Automatically check for desktop app updates", target: nil, action: nil)
    private let showTempo = NSButton(checkboxWithTitle: "Show Tempo on this Mac", target: nil, action: nil)
    private var serviceHeadingsToggle: NSSwitch?
    private var previewCache: [String: NSImage] = [:]
    private var avatars: [NSButton] = []
    private let artwork: (String, String, String) -> NSImage?
    private let preferenceChanged: (String) -> Void
    private var pairingTask: Task<Void, Never>?
    private let pairingButton = NSButton(title: "Connect in browser…", target: nil, action: nil)
    private let manualButton = NSButton(title: "Use an access token…", target: nil, action: nil)
    private var manualControls: [NSView] = []
    private let manageDevices: ((String) throws -> Void)?
    private let guidedConnection: (() -> Void)?
    private let openWorkspace: ((String, String) throws -> Void)?
    private let useThisMac: (() -> Void)?
    private let repairLocal: ((String) -> Void)?
    private let repairButton = NSButton(title: "Repair Amplifier…", target: nil, action: nil)
    private let resetLocal: ((String) -> Void)?
    private let resetButton = NSButton(title: "Reset…", target: nil, action: nil)
    private let removeLocal: ((String) -> Void)?
    private let removeButton = NSButton(title: "Remove this account’s host…", target: nil, action: nil)
    private let pair: ((String, @escaping (String) -> Void) async throws -> String)?
    private let connect: (String, String, String) throws -> Void
    private let connectionAction: ((ConnectionAction, String) throws -> Void)?
    private let pauseButton = NSButton(title: "Disconnect", target: nil, action: nil)
    private let forgetButton = NSButton(title: "Forget…", target: nil, action: nil)

    init(defaults: UserDefaults, recoveryPath: String?, artwork: @escaping (String, String, String) -> NSImage?,
         preferenceChanged: @escaping (String) -> Void, connectionAction: ((ConnectionAction, String) throws -> Void)? = nil, selectService: ((String) throws -> Void)? = nil, renameService: ((String, String) throws -> Void)? = nil, manageDevices: ((String) throws -> Void)? = nil, guidedConnection: (() -> Void)? = nil, openWorkspace: ((String, String) throws -> Void)? = nil, useThisMac: (() -> Void)? = nil, repairLocal: ((String) -> Void)? = nil, resetLocal: ((String) -> Void)? = nil, removeLocal: ((String) -> Void)? = nil, pair: ((String, @escaping (String) -> Void) async throws -> String)? = nil, localServiceAction: ((String) -> Void)? = nil, reconnect: (() -> Void)? = nil, removeSoftware: (() -> Void)? = nil, checkDesktopUpdate: (() -> Void)? = nil, desktopUpdateState: (() -> (canCheck: Bool, automatic: Bool?))? = nil, automaticDesktopUpdates: ((Bool) -> Void)? = nil, updateAmplifier: (() -> Void)? = nil, maintenanceState: (() -> (summary: String, canUpdate: Bool))? = nil, connect: @escaping (String, String, String) throws -> Void) {
        self.defaults = defaults; self.artwork = artwork
        self.localServiceAction = localServiceAction
        self.reconnect = reconnect; self.removeSoftware = removeSoftware
        self.checkDesktopUpdate = checkDesktopUpdate; self.desktopUpdateState = desktopUpdateState
        self.automaticDesktopUpdates = automaticDesktopUpdates
        self.updateAmplifier = updateAmplifier; self.maintenanceState = maintenanceState
        self.selectService = selectService; self.renameService = renameService
        self.guidedConnection = guidedConnection
        self.openWorkspace = openWorkspace; self.useThisMac = useThisMac; self.repairLocal = repairLocal
        self.resetLocal = resetLocal
        self.removeLocal = removeLocal
        self.preferenceChanged = preferenceChanged; self.connect = connect; self.connectionAction = connectionAction; self.pair = pair; self.manageDevices = manageDevices
        super.init()
        let root = view
        sectionPicker.addItems(withTitles: WorkspaceSettingsSection.allCases.map(\.title))
        sectionPicker.frame = NSRect(x: 164, y: 630, width: 352, height: 28)
        sectionPicker.target = self; sectionPicker.action = #selector(selectSection(_:))
        sectionPicker.setAccessibilityLabel("Settings on this Mac")
        sectionPicker.setAccessibilityIdentifier("localSettingsGroups")
        root.addSubview(sectionPicker)
        sectionTitle.frame = NSRect(x: 24, y: 630, width: 492, height: 26)
        sectionTitle.font = .systemFont(ofSize: 20, weight: .semibold); root.addSubview(sectionTitle)
        scopeLabel.frame = NSRect(x: 24, y: 592, width: 492, height: 34)
        scopeLabel.textColor = .secondaryLabelColor; root.addSubview(scopeLabel)
        appearancePanes.frame = NSRect(x: 24, y: 506, width: 492, height: 28)
        appearancePanes.target = self; appearancePanes.action = #selector(selectAppearancePane)
        appearancePanes.setAccessibilityLabel("Appearance and notification preferences on this Mac")
        root.addSubview(appearancePanes)
        pages.tabViewType = .noTabsNoBorder
        pages.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(pages)
        NSLayoutConstraint.activate([
            pages.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            pages.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            pages.topAnchor.constraint(equalTo: root.topAnchor, constant: 192),
            pages.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)
        ])
        func page(_ name: String) -> NSView {
            let item = NSTabViewItem(identifier: name); item.label = name
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 492, height: 468))
            item.view = view; pages.addTabViewItem(item); return view
        }
        func label(_ text: String, x: CGFloat = 0, y: CGFloat, width: CGFloat = 492, secondary: Bool = false) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.frame = NSRect(x: x, y: y, width: width, height: secondary ? 34 : 24)
            label.font = .systemFont(ofSize: secondary ? 12 : 18, weight: secondary ? .regular : .semibold)
            label.textColor = secondary ? .secondaryLabelColor : .labelColor; return label
        }
        func group(y: CGFloat, height: CGFloat, in view: NSView) {
            let box = NSBox()
            box.boxType = .custom; box.titlePosition = .noTitle; box.cornerRadius = 10
            box.borderWidth = 0; box.fillColor = .controlBackgroundColor
            box.frame = NSRect(x: 0, y: y, width: 492, height: height)
            view.addSubview(box)
        }
        @discardableResult func toggle(_ title: String, detail: String, key: String, y: CGFloat, in view: NSView) -> NSSwitch {
            group(y: y, height: 76, in: view)
            let heading = label(title, x: 16, y: y + 42, width: 392)
            heading.font = .systemFont(ofSize: 13, weight: .medium); view.addSubview(heading)
            view.addSubview(label(detail, x: 16, y: y + 8, width: 392, secondary: true))
            let toggle = NSSwitch(frame: NSRect(x: 430, y: y + 24, width: 42, height: 28))
            toggle.identifier = NSUserInterfaceItemIdentifier(key); toggle.setAccessibilityLabel(title)
            toggle.state = defaults.bool(forKey: key) ? .on : .off
            toggle.target = self; toggle.action = #selector(changeToggle(_:)); view.addSubview(toggle)
            return toggle
        }
        let appearance = page("appearance")
        appearance.addSubview(label("Make Tempo yours", y: 436))
        appearance.addSubview(label("Choose your avatar, color and finish. Changes appear immediately.", y: 398, secondary: true))
        let finishLabel = label("Avatar finish", y: 368, width: 106); finishLabel.font = .systemFont(ofSize: 13)
        appearance.addSubview(finishLabel)
        finish.frame = NSRect(x: 112, y: 364, width: 220, height: 32)
        finish.target = self; finish.action = #selector(selectFinish(_:))
        finish.setAccessibilityLabel("Avatar finish")
        appearance.addSubview(finish)
        let colorLabel = label("Color", y: 320, width: 60); colorLabel.font = .systemFont(ofSize: 13)
        appearance.addSubview(colorLabel)
        for (index, palette) in AvatarAppearance.palettes.enumerated() {
            let button = SelectionButton(title: "", target: self, action: #selector(selectPalette(_:)))
            button.identifier = NSUserInterfaceItemIdentifier("palette:" + palette.id)
            button.frame = NSRect(x: 68 + index * 53, y: 312, width: 46, height: 38)
            button.setButtonType(.pushOnPushOff); button.isBordered = false
            button.bezelStyle = .regularSquare
            button.imagePosition = .imageOnly
            button.image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { rect in
                let path = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
                NSGradient(starting: palette.colors[0], ending: palette.colors[1])?.draw(in: path, angle: 0)
                return true
            }
            button.toolTip = palette.title; button.setAccessibilityLabel(palette.title + " color")
            appearance.addSubview(button); swatches.append(button)
        }
        for (index, name) in AvatarAppearance.shapes.enumerated() {
            let button = SelectionButton(title: name == "d20" ? "d20" : name.capitalized, target: self, action: #selector(selectAvatar(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(name)
            button.setButtonType(.pushOnPushOff); button.isBordered = false
            button.bezelStyle = .regularSquare
            button.frame = NSRect(x: CGFloat(index % 3 * 168), y: CGFloat(196 - index / 3 * 112), width: 156, height: 104)
            button.imagePosition = .imageAbove; button.imageScaling = .scaleProportionallyDown
            button.font = .systemFont(ofSize: 12, weight: .medium); button.setAccessibilityLabel((name == "d20" ? "d20" : name.capitalized) + " avatar")
            appearance.addSubview(button); avatars.append(button)
        }
        refreshAvatars()
        showTempo.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
        showTempo.target = self; showTempo.action = #selector(changeTempoVisibility)
        showTempo.state = defaults.bool(forKey: "hideTempo") ? .off : .on
        appearance.addSubview(showTempo)

        let notifications = page("notifications")
        notifications.addSubview(label("Notifications", y: 436))
        notifications.addSubview(label("Choose how Amplifier keeps you up to date.", y: 398, secondary: true))
        toggle("Desktop notifications", detail: "Replies and requests for your input.", key: "notifications", y: 308, in: notifications)
        toggle("Include all chats", detail: "Otherwise, include pinned chats and chats you use in Amplifier.", key: "notifyAll", y: 220, in: notifications)
        let connection = page("connection")
        connection.addSubview(label("Your computers", y: 436))
        if useThisMac != nil {
            let local = NSButton(title: "Use This Mac…", target: self, action: #selector(openLocalComputer))
            local.frame = NSRect(x: 340, y: 430, width: 152, height: 28); connection.addSubview(local)
        }
        connection.addSubview(label("Choose a computer to manage. Make Default chooses the starting computer.", y: 398, secondary: true))
        servicePicker.frame = NSRect(x: 0, y: 362, width: 260, height: 28)
        servicePicker.target = self; servicePicker.action = #selector(chooseService)
        servicePicker.setAccessibilityLabel("Registered service")
        connection.addSubview(servicePicker)
        defaultButton.frame = NSRect(x: 268, y: 362, width: 124, height: 28)
        defaultButton.bezelStyle = .rounded; defaultButton.target = self; defaultButton.action = #selector(makeDefault)
        defaultButton.setAccessibilityLabel("Make this computer the default")
        connection.addSubview(defaultButton)
        addServiceButton.frame = NSRect(x: 400, y: 362, width: 92, height: 28)
        addServiceButton.bezelStyle = .rounded; addServiceButton.target = self; addServiceButton.action = #selector(addService)
        connection.addSubview(addServiceButton)
        serviceName.frame = NSRect(x: 0, y: 326, width: 390, height: 26)
        serviceName.placeholderString = "Service name (optional)"; serviceName.bezelStyle = .roundedBezel
        serviceName.setAccessibilityLabel("Service name"); connection.addSubview(serviceName)
        renameButton.frame = NSRect(x: 400, y: 324, width: 92, height: 28)
        renameButton.bezelStyle = .rounded; renameButton.target = self; renameButton.action = #selector(rename)
        connection.addSubview(renameButton)
        address.frame = NSRect(x: 0, y: 288, width: 492, height: 26); address.setAccessibilityLabel("Amplifier address")
        address.placeholderString = "https://your-amplifier-host"
        address.bezelStyle = .roundedBezel; connection.addSubview(address)
        pairingButton.frame = NSRect(x: 0, y: 244, width: 210, height: 32)
        pairingButton.bezelStyle = .rounded; pairingButton.target = self; pairingButton.action = #selector(beginPairing)
        connection.addSubview(pairingButton)
        if openWorkspace != nil {
            let open = NSButton(title: "Open Workspace", target: self, action: #selector(openSelectedWorkspace))
            open.frame = NSRect(x: 0, y: 244, width: 210, height: 32); connection.addSubview(open)
            pairingButton.title = "Enable Tempo…"; pairingButton.frame.origin.x = 246
        } else if guidedConnection != nil {
            let file = NSButton(title: "Find a computer…", target: self, action: #selector(openConnectionFile))
            file.frame = NSRect(x: 232, y: 244, width: 260, height: 32); file.bezelStyle = .rounded
            connection.addSubview(file)
        }
        connection.addSubview(label(openWorkspace == nil ? "Approve this Mac in that service’s browser. Other connections stay active." : "Sign in normally in the workspace. Tempo uses separate device approval.", y: 202, width: 492, secondary: true))
        manualButton.frame = NSRect(x: 16, y: 174, width: 210, height: 28)
        manualButton.isBordered = false; manualButton.alignment = .left; manualButton.contentTintColor = .linkColor
        manualButton.target = self; manualButton.action = #selector(toggleManual)
        connection.addSubview(manualButton)
        let devices = NSButton(title: "Manage connected devices…", target: self, action: #selector(openDevices))
        devices.frame = NSRect(x: 246, y: 174, width: 230, height: 28)
        devices.isBordered = false; devices.alignment = .right; devices.contentTintColor = .linkColor
        connection.addSubview(devices)
        token.placeholderString = "Access token (blank keeps the saved token)"
        token.frame = NSRect(x: 0, y: 120, width: 370, height: 26); token.setAccessibilityLabel("Access token")
        token.bezelStyle = .roundedBezel; connection.addSubview(token)
        let button = NSButton(title: "Connect", target: self, action: #selector(commit))
        button.frame = NSRect(x: 390, y: 116, width: 102, height: 32); button.bezelStyle = .rounded; connection.addSubview(button)
        manualControls = [token, button]; manualControls.forEach { $0.isHidden = true }
        connectionState.frame = NSRect(x: 0, y: 82, width: 260, height: 30)
        connectionState.font = .systemFont(ofSize: 12); connectionState.textColor = .secondaryLabelColor; connection.addSubview(connectionState)
        pauseButton.frame = NSRect(x: 270, y: 80, width: 116, height: 28)
        pauseButton.bezelStyle = .rounded; pauseButton.target = self; pauseButton.action = #selector(toggleConnection)
        pauseButton.setAccessibilityLabel("Disconnect or resume this host")
        connection.addSubview(pauseButton)
        forgetButton.frame = NSRect(x: 394, y: 80, width: 98, height: 28)
        forgetButton.bezelStyle = .rounded; forgetButton.target = self; forgetButton.action = #selector(forgetConnection)
        forgetButton.setAccessibilityLabel("Forget this host credential")
        connection.addSubview(forgetButton)
        refreshConnectionActions()
        result.frame = NSRect(x: 0, y: 20, width: 492, height: 60); result.font = .systemFont(ofSize: 12); connection.addSubview(result)
        if let recoveryPath { result.stringValue = "Saved messages need recovery: \(recoveryPath)"; result.textColor = .systemRed }
        let tempo = page("tempo")
        tempo.addSubview(label("Tempo activity", y: 436))
        tempo.addSubview(label("Choose when notices appear and how they’re organized.", y: 398, secondary: true))
        let visibilityLabel = label("Show notices", y: 360, width: 110)
        visibilityLabel.font = .systemFont(ofSize: 13); tempo.addSubview(visibilityLabel)
        noticeVisibility.frame = NSRect(x: 112, y: 354, width: 380, height: 32)
        noticeVisibility.identifier = NSUserInterfaceItemIdentifier("noticeVisibility")
        noticeVisibility.setAccessibilityLabel("Show notices")
        noticeVisibility.target = self; noticeVisibility.action = #selector(changeNoticeVisibility(_:))
        updateNoticeVisibility(); tempo.addSubview(noticeVisibility)
        tempo.addSubview(label("On hover: point at Tempo to reveal notices. Your collapsed or expanded view is remembered.", y: 310, secondary: true))
        toggle("Include ongoing work", detail: "Include working chats alongside updates that need attention.", key: "workBubbles", y: 222, in: tempo)
        toggle("Group by service", detail: "Off: sort across services. On: sort within each service.", key: "groupNoticesByService", y: 134, in: tempo)
        serviceHeadingsToggle = toggle("Show service headings", detail: "Label and separate each group in the expanded list.", key: "showNoticeServiceHeadings", y: 46, in: tempo)
        serviceHeadingsToggle?.state = (defaults.object(forKey: "showNoticeServiceHeadings") as? Bool ?? true) ? .on : .off
        serviceHeadingsToggle?.isEnabled = defaults.bool(forKey: "groupNoticesByService")
        tempo.addSubview(label("Requests for input and errors come first, then unread updates, then ongoing work.", y: 2, secondary: true))
        let general = page("general")
        general.addSubview(label("On this Mac", y: 436))
        general.addSubview(label("Startup controls the desktop app. The local service has its own lifecycle under Updates & repair.", y: 390, secondary: true))
        let about = NSButton(title: "About Amplifier", target: NSApp, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        about.frame = NSRect(x: 0, y: 186, width: 180, height: 32); general.addSubview(about)
        group(y: 250, height: 104, in: general)
        let loginHeading = label("Open Amplifier at login", x: 16, y: 318, width: 392)
        loginHeading.font = .systemFont(ofSize: 13, weight: .medium)
        general.addSubview(loginHeading)
        loginDetail.frame = NSRect(x: 16, y: 278, width: 392, height: 36)
        loginDetail.font = .systemFont(ofSize: 12); loginDetail.textColor = .secondaryLabelColor
        general.addSubview(loginDetail)
        loginSwitch.frame = NSRect(x: 430, y: 312, width: 42, height: 28)
        loginSwitch.identifier = NSUserInterfaceItemIdentifier("openAtLogin")
        loginSwitch.setAccessibilityLabel("Open Amplifier at login")
        loginSwitch.target = self; loginSwitch.action = #selector(changeLoginItem(_:))
        general.addSubview(loginSwitch)
        loginSettings.frame = NSRect(x: 16, y: 254, width: 240, height: 24)
        loginSettings.isBordered = false; loginSettings.alignment = .left
        loginSettings.contentTintColor = .linkColor
        loginSettings.target = self; loginSettings.action = #selector(reviewLoginItem)
        general.addSubview(loginSettings)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLoginItem),
            name: NSApplication.didBecomeActiveNotification, object: nil)
        refreshLoginItem()


        let ai = page("ai")
        ai.addSubview(label("AI & tools", y: 436))
        ai.addSubview(label("AI connections and tools stay with the connected computer. This Mac has no separate AI settings.", y: 380, secondary: true))
        let updates = page("updates")
        updates.addSubview(label("On this Mac", y: 436))
        localStatus.frame = NSRect(x: 0, y: 374, width: 492, height: 52)
        localStatus.setAccessibilityIdentifier("localServiceStatus"); updates.addSubview(localStatus)
        for (index, action) in ["start", "stop", "restart"].enumerated() {
            let button = NSButton(title: action.capitalized + " Amplifier", target: self, action: #selector(changeLocalService(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(action)
            button.frame = NSRect(x: index * 164, y: 330, width: 156, height: 32)
            button.isHidden = true; updates.addSubview(button); serviceButtons.append(button)
        }
        if repairLocal != nil {
            repairButton.frame = NSRect(x: 0, y: 282, width: 220, height: 32)
            repairButton.target = self; repairButton.action = #selector(repairSelectedComputer)
            updates.addSubview(repairButton)
        }
        let reconnectButton = NSButton(title: "Reconnect", target: self, action: #selector(reconnectHost))
        reconnectButton.frame = NSRect(x: 260, y: 282, width: 160, height: 32)
        reconnectButton.isEnabled = reconnect != nil; updates.addSubview(reconnectButton)
        maintenanceSummary.frame = NSRect(x: 0, y: 158, width: 492, height: 106)
        maintenanceSummary.setAccessibilityIdentifier("localMaintenanceStatus")
        updates.addSubview(maintenanceSummary)
        desktopCheck.frame = NSRect(x: 0, y: 116, width: 230, height: 32)
        desktopCheck.target = self; desktopCheck.action = #selector(checkAppUpdate); updates.addSubview(desktopCheck)
        updateButton.frame = NSRect(x: 252, y: 116, width: 240, height: 32)
        updateButton.target = self; updateButton.action = #selector(updateThisMac); updates.addSubview(updateButton)
        automaticCheck.frame = NSRect(x: 0, y: 72, width: 492, height: 28)
        automaticCheck.target = self; automaticCheck.action = #selector(changeAutomaticUpdates)
        updates.addSubview(automaticCheck)
        let privacy = page("privacy")
        privacy.addSubview(label("On this Mac", y: 436))
        privacy.addSubview(label("Host data and access controls stay with the connected computer. The actions below affect this Mac and keep their separate confirmations.", y: 380, secondary: true))
        if resetLocal != nil {
            resetButton.frame = NSRect(x: 0, y: 310, width: 230, height: 32)
            resetButton.target = self; resetButton.action = #selector(resetSelectedComputer)
            privacy.addSubview(resetButton)
        }
        if removeLocal != nil {
            removeButton.frame = NSRect(x: 0, y: 254, width: 300, height: 32)
            removeButton.target = self; removeButton.action = #selector(removeSelectedComputer)
            privacy.addSubview(removeButton)
        }
        let removeApp = NSButton(title: "Remove Amplifier from This Mac…", target: self, action: #selector(removeApplication))
        removeApp.frame = NSRect(x: 0, y: 198, width: 330, height: 32)
        removeApp.isEnabled = removeSoftware != nil; privacy.addSubview(removeApp)
        refreshDesktopUpdates()
        selectPage(at: min(7, max(0, defaults.object(forKey: "settingsPane") == nil ? 4 : defaults.integer(forKey: "settingsPane"))), persist: false)
        if recoveryPath != nil { showSection(.computers, persist: false) }
    }
    @objc private func openLocalComputer() { useThisMac?() }
    @objc private func repairSelectedComputer() {
        guard catalogAvailable, repairButton.isEnabled, pairingTask == nil, let record = localRecord else { return }
        repairLocal?(record.id)
    }
    @objc private func resetSelectedComputer() {
        guard catalogAvailable, resetButton.isEnabled, pairingTask == nil, let record = localRecord, !record.paused else { return }
        resetLocal?(record.id)
    }
    @objc private func removeSelectedComputer() {
        guard catalogAvailable, removeButton.isEnabled, pairingTask == nil, let record = localRecord else { return }
        removeLocal?(record.id)
    }
    @objc private func openSelectedWorkspace() {
        do { try openWorkspace?(address.stringValue, serviceName.stringValue); didRegister(address.stringValue); result.stringValue = "" }
        catch { result.textColor = .systemRed; result.stringValue = error.localizedDescription }
    }
    func updateServices(_ records: [RegisteredService], preferredID: String?, statuses: [String: String], catalogError: String? = nil) {
        catalogAvailable = catalogError == nil
        if let catalogError {
            refreshContext()
            result.stringValue = catalogError; result.textColor = .systemRed
            [servicePicker, defaultButton, addServiceButton, pairingButton, manualButton, renameButton, pauseButton, forgetButton, repairButton, resetButton, removeButton].forEach { $0.isEnabled = false }
            serviceButtons.forEach { $0.isEnabled = false }
            manualControls.forEach { ($0 as? NSControl)?.isEnabled = false }
            return
        }
        // A fresh catalog read ends its earlier refusal. Keep an active
        // connection's Cancel available, while manual entry stays fenced.
        pairingButton.isEnabled = true
        manualButton.isEnabled = pairingTask == nil
        manualControls.forEach { ($0 as? NSControl)?.isEnabled = pairingTask == nil }
        let changed = records != services || preferredID != displayedPreferredID
        services = records; self.statuses = statuses; displayedPreferredID = preferredID
        if changed {
            servicePicker.removeAllItems()
            for record in records {
                let duplicate = records.filter { $0.displayName == record.displayName }.count > 1
                let title = record.displayName + (duplicate ? " (" + record.address + ")" : "")
                servicePicker.addItem(withTitle: title + (record.id == preferredID ? " · Default" : ""))
            }
        }
        if let editingID, let index = records.firstIndex(where: { $0.id == editingID }) {
            if changed { servicePicker.selectItem(at: index) }
        } else if !addingService {
            selectRecord(records.first { $0.id == preferredID } ?? records.first)
        }
        refreshConnectionActions(); refreshContext()
    }
    private var editedService: RegisteredService? { services.first { $0.id == editingID } }
    /// These fields have no saved owner until Connect/Rename completes. Do not
    /// put credentials or unfinished native forms into a restart checkpoint.
    var readyForAppRestart: Bool {
        pairingTask == nil && window?.attachedSheet == nil && token.stringValue.isEmpty
            && address.stringValue == (editedService?.address ?? "")
            && serviceName.stringValue == (editedService?.name ?? "")
    }
    var showingUpdates: Bool { window?.isVisible == true && section == .updates }
    private var localRecord: RegisteredService? {
        if let selected = editedService, selected.managedLocal != nil { return selected }
        let local = services.filter { $0.managedLocal != nil }
        return local.count == 1 ? local.first : nil
    }
    private func selectRecord(_ record: RegisteredService?) {
        editingID = record?.id; addingService = record == nil
        address.stringValue = record?.address ?? ""; serviceName.stringValue = record?.name ?? ""; token.stringValue = ""
        if let index = services.firstIndex(where: { $0.id == record?.id }) { servicePicker.selectItem(at: index) }
        else { servicePicker.select(nil) }
        refreshConnectionActions()
    }
    @objc private func chooseService() {
        guard services.indices.contains(servicePicker.indexOfSelectedItem), pairingTask == nil else { return }
        let record = services[servicePicker.indexOfSelectedItem]
        selectRecord(record); context = record; refreshContext(); result.stringValue = ""
    }
    @objc private func makeDefault() {
        guard pairingTask == nil, let record = editedService, record.id != displayedPreferredID else { return }
        do { try selectService?(record.id); result.stringValue = "" }
        catch { result.textColor = .systemRed; result.stringValue = error.localizedDescription }
    }
    @objc private func addService() {
        guard pairingTask == nil else { return }
        if let guidedConnection { guidedConnection(); return }
        enterAddress()
    }
    func enterAddress() {
        guard pairingTask == nil else { return }
        selectRecord(nil); result.stringValue = "Enter the address of another Amplifier service."
        result.textColor = .secondaryLabelColor; window?.makeFirstResponder(address)
    }
    @objc private func rename() {
        guard let editingID else { return }
        do { try renameService?(editingID, serviceName.stringValue); result.stringValue = "" }
        catch { result.textColor = .systemRed; result.stringValue = error.localizedDescription }
    }
    private func didRegister(_ target: String) {
        // The owner synchronously refreshes the catalog after saving a registration.
        var catalog = ServiceRegistry(); services.forEach { catalog.replace($0) }
        selectRecord(catalog.service(address: target) ?? services.first { $0.id == editingID })
    }
    func refreshForPresentation() {
        refreshLoginItem(); refreshDesktopUpdates()
        showTempo.state = defaults.bool(forKey: "hideTempo") ? .off : .on
    }
    @objc private func refreshLoginItem() {
        loginItem.refresh()
        loginSwitch.state = loginItem.requested ? .on : .off
        loginDetail.stringValue = loginItem.detail
        loginDetail.toolTip = loginItem.detail
        loginDetail.textColor = loginItem.error == nil ? .secondaryLabelColor : .systemRed
        loginSettings.isHidden = !loginItem.needsApproval
        loginSwitch.setAccessibilityHelp(loginItem.detail)
    }
    @objc private func changeLoginItem(_ sender: NSSwitch) {
        loginItem.setEnabled(sender.state == .on)
        refreshLoginItem()
    }
    @objc private func reviewLoginItem() { SMAppService.openSystemSettingsLoginItems() }
    func showConnection() { selectPage(at: 2) }
    @objc private func openConnectionFile() {
        guard pairingTask == nil else { return }
        guidedConnection?()
    }
    func connectLocalHost(_ origin: String) {
        guard pairingTask == nil else { return }
        showConnection(); selectRecord(nil)
        address.stringValue = origin
        serviceName.stringValue = URLComponents(string: origin)?.host == "localhost" ? "This Mac" : "Amplifier"
        beginPairing()
    }
    private var section: WorkspaceSettingsSection {
        switch pages.indexOfTabViewItem(pages.selectedTabViewItem!) {
        case 2: .computers
        case 4: .general
        case 5: .ai
        case 6: .updates
        case 7: .privacy
        default: .appearance
        }
    }
    func showSection(_ section: WorkspaceSettingsSection, persist: Bool = true) {
        let index: Int
        switch section {
        case .general: index = 4
        case .ai: index = 5
        case .computers: index = 2
        case .appearance: index = 0
        case .updates: index = 6
        case .privacy: index = 7
        }
        selectPage(at: index, persist: persist)
    }
    @objc private func selectSection(_ sender: NSPopUpButton) {
        guard nativeOnly, WorkspaceSettingsSection.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        showSection(WorkspaceSettingsSection.allCases[sender.indexOfSelectedItem])
    }
    @objc private func selectAppearancePane() {
        guard (0...2).contains(appearancePanes.selectedSegment) else { return }
        selectPage(at: [0, 1, 3][appearancePanes.selectedSegment])
    }
    private func selectPage(at index: Int, persist: Bool = true) {
        pages.selectTabViewItem(at: index)
        let current = section
        sectionTitle.stringValue = "This Mac"
        sectionTitle.frame.size.width = nativeOnly ? 128 : 492
        sectionPicker.selectItem(at: WorkspaceSettingsSection.allCases.firstIndex(of: current)!)
        appearancePanes.isHidden = current != .appearance
        appearancePanes.selectedSegment = [0, 1, 3].firstIndex(of: index) ?? 0
        if persist { defaults.set(index, forKey: "settingsPane") }
        refreshContext(); refreshDesktopUpdates()
    }
    /// Renderer presentation is not user intent to change a saved preference.
    func present(section: WorkspaceSettingsSection?, service: RegisteredService?, nativeOnly: Bool) {
        self.nativeOnly = nativeOnly
        sectionPicker.isHidden = !nativeOnly
        if context != service { setContext(service) }
        if let section { showSection(section, persist: false) }
        sectionTitle.frame.size.width = nativeOnly ? 128 : 492
        refreshForPresentation()
    }
    func setContext(_ service: RegisteredService?) {
        context = service
        let editingChanged = editedService.map {
            address.stringValue != $0.address || serviceName.stringValue != $0.name || !token.stringValue.isEmpty
        } ?? false
        if !addingService && pairingTask == nil && !editingChanged { selectRecord(service) }
        refreshContext()
    }
    private var contextService: RegisteredService? {
        context.flatMap { captured in
            services.first { $0.id == captured.id && $0.address == captured.address &&
                $0.workspaceProfileID == captured.workspaceProfileID &&
                $0.workspaceHostIdentity == captured.workspaceHostIdentity && $0.hostIdentity == captured.hostIdentity }
        }
    }
    private func refreshContext() {
        let current = contextService
        scopeLabel.stringValue = current.map { "Connected computer: " + $0.displayName + ". Preferences below stay on this Mac." }
            ?? "Desktop preferences stay on this Mac. Choose a saved computer in Computers & connections for host settings."
        if let current, current.paused {
            scopeLabel.stringValue = current.displayName + " is disconnected. Resume it in Computers & connections. Local preferences stay available."
        } else if let current, current.managedLocal != nil, !localHostAvailable {
            scopeLabel.stringValue = "Host settings on " + current.displayName + " are unavailable. Start or check its service in Updates & repair."
        }
    }
    func updateLocalService(_ message: String, actions: [String], hostAvailable: Bool = true) {
        localStatus.stringValue = message
        localHostAvailable = hostAvailable
        for button in serviceButtons {
            button.isHidden = !actions.contains(button.identifier!.rawValue)
            button.isEnabled = !button.isHidden && localServiceAction != nil
        }
        refreshContext()
    }
    @objc private func changeLocalService(_ sender: NSButton) {
        guard sender.isEnabled, !sender.isHidden, let action = sender.identifier?.rawValue,
              ["start", "stop", "restart"].contains(action) else { return }
        localServiceAction?(action)
    }
    @objc private func reconnectHost() { reconnect?() }
    @objc private func removeApplication() { removeSoftware?() }
    func refreshDesktopUpdates() {
        let state = desktopUpdateState?()
        desktopCheck.isEnabled = checkDesktopUpdate != nil && state?.canCheck != false
        let maintenance = maintenanceState?()
        maintenanceSummary.stringValue = maintenance?.summary ?? "Updates affect this Mac. Connected computers keep their own updates."
        updateButton.isEnabled = updateAmplifier != nil && maintenance?.canUpdate == true
        automaticCheck.isHidden = state?.automatic == nil
        automaticCheck.state = state?.automatic == true ? .on : .off
    }
    @objc private func updateThisMac() { updateAmplifier?(); refreshDesktopUpdates() }
    @objc private func checkAppUpdate() { checkDesktopUpdate?(); refreshDesktopUpdates() }
    @objc private func changeAutomaticUpdates() { automaticDesktopUpdates?(automaticCheck.state == .on); refreshDesktopUpdates() }
    @objc private func changeTempoVisibility() {
        defaults.set(showTempo.state != .on, forKey: "hideTempo"); preferenceChanged("hideTempo")
    }
    @objc private func changeToggle(_ sender: NSSwitch) {
        guard let key = sender.identifier?.rawValue else { return }
        defaults.set(sender.state == .on, forKey: key); preferenceChanged(key)
        serviceHeadingsToggle?.isEnabled = defaults.bool(forKey: "groupNoticesByService")
    }
    func updateNoticeVisibility() {
        let mode = NoticeVisibility(rawValue: defaults.string(forKey: "noticeVisibility") ?? "") ?? .visible
        noticeVisibility.selectedSegment = NoticeVisibility.allCases.firstIndex(of: mode)!
    }
    @objc private func changeNoticeVisibility(_ sender: NSSegmentedControl) {
        guard NoticeVisibility.allCases.indices.contains(sender.selectedSegment) else { return }
        defaults.set(NoticeVisibility.allCases[sender.selectedSegment].rawValue, forKey: "noticeVisibility")
        preferenceChanged("noticeVisibility")
    }
    @objc private func selectAvatar(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        defaults.set(name, forKey: "shape"); refreshAvatars(); preferenceChanged("shape")
    }
    @objc private func selectPalette(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        defaults.set(String(key.dropFirst("palette:".count)), forKey: "palette")
        refreshAvatars(); preferenceChanged("palette")
    }
    @objc private func selectFinish(_ sender: NSSegmentedControl) {
        defaults.set(sender.selectedSegment == 1 ? "dark" : "clear", forKey: "finish")
        refreshAvatars(); preferenceChanged("finish")
    }
    private func refreshAvatars() {
        let shape = defaults.string(forKey: "shape") ?? "relay"
        let palette = defaults.string(forKey: "palette") ?? "blue"
        let finish = defaults.string(forKey: "finish") ?? "clear"
        for button in swatches { button.state = button.identifier?.rawValue == "palette:" + palette ? .on : .off; button.needsDisplay = true }
        self.finish.selectedSegment = finish == "dark" ? 1 : 0
        for button in avatars {
            let name = button.identifier!.rawValue
            button.state = name == shape ? .on : .off
            button.needsDisplay = true
            let key = name + ":" + palette + ":" + finish
            if previewCache[key] == nil { previewCache[key] = artwork(name, palette, finish) }
            button.image = previewCache[key]; button.image?.size = NSSize(width: 70, height: 70)
            button.needsDisplay = true
        }
    }
    private func refreshConnectionActions() {
        let busy = pairingTask != nil
        let record = editedService
        repairButton.isEnabled = catalogAvailable && !busy && localRecord != nil && repairLocal != nil
        resetButton.isEnabled = catalogAvailable && !busy && localRecord != nil && localRecord?.paused == false && resetLocal != nil
        removeButton.isEnabled = catalogAvailable && !busy && localRecord != nil && removeLocal != nil
        let available = connectionAction != nil && record != nil && !busy
        pauseButton.title = record?.paused == true ? "Resume" : "Disconnect"
        pauseButton.isEnabled = available; forgetButton.isEnabled = available
        defaultButton.title = record?.id == displayedPreferredID && record != nil ? "Default" : "Make Default"
        defaultButton.isEnabled = !busy && record != nil && selectService != nil && record?.id != displayedPreferredID
        address.isEnabled = !busy && record == nil
        servicePicker.isEnabled = !busy && !services.isEmpty; addServiceButton.isEnabled = !busy
        serviceName.isEnabled = !busy; renameButton.isEnabled = !busy && record != nil && renameService != nil
        connectionState.stringValue = record.map { $0.paused ? "Disconnected" : statuses[$0.id] ?? "Not connected" } ?? "Not registered"
        connectionState.toolTip = connectionState.stringValue
    }
    @objc private func toggleConnection() {
        guard let record = editedService else { return }
        do {
            try connectionAction?(record.paused ? .resume : .pause, record.id)
            result.stringValue = ""; refreshConnectionActions()
        } catch { result.textColor = .systemRed; result.stringValue = error.localizedDescription }
    }
    @objc private func forgetConnection() {
        guard let window, let record = editedService else { return }
        let alert = NSAlert(); alert.messageText = "Forget this service on this Mac?"
        alert.informativeText = "Service: \(record.address)\n\nRemoves only this registration and its saved credential. Other services and saved messages are kept. To revoke the device on the service too, use Manage connected devices."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Forget service")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            do {
                try self.connectionAction?(.forget, record.id)
                self.token.stringValue = ""; self.result.textColor = .secondaryLabelColor
                self.result.stringValue = "Service removed. Saved messages are kept."
                self.refreshConnectionActions()
            } catch { self.result.textColor = .systemRed; self.result.stringValue = error.localizedDescription }
        }
    }
    @objc private func openDevices() {
        do { try manageDevices?(address.stringValue) }
        catch { result.textColor = .systemRed; result.stringValue = error.localizedDescription }
    }
    @objc private func toggleManual() {
        let show = token.isHidden
        manualControls.forEach { $0.isHidden = !show }
        manualButton.title = show ? "Hide access token" : "Use an access token…"
    }
    @objc private func beginPairing() {
        if let task = pairingTask { task.cancel(); return }
        guard let pair else { return }
        let target = address.stringValue, name = serviceName.stringValue
        address.isEnabled = false; manualButton.isEnabled = false
        manualControls.forEach { ($0 as? NSControl)?.isEnabled = false }
        pairingButton.title = "Cancel connection"
        pauseButton.isEnabled = false; forgetButton.isEnabled = false
        result.textColor = .secondaryLabelColor; result.stringValue = "Opening browser approval…"
        pairingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.pairingTask = nil; self.manualButton.isEnabled = true
                self.manualControls.forEach { ($0 as? NSControl)?.isEnabled = true }
                self.pairingButton.title = "Connect in browser…"
                self.refreshConnectionActions()
            }
            do {
                let credential = try await pair(target) { [weak self] code in
                    self?.result.stringValue = "Match code \(code) in your browser, then allow the connection."
                }
                try Task.checkCancellation()
                try self.connect(target, credential, name)
                self.didRegister(target)
                self.token.stringValue = ""; self.result.stringValue = "Connection approved. Amplifier is connecting…"
            } catch is CancellationError {
                self.result.stringValue = "Connection cancelled. Your existing connection is unchanged."
            } catch {
                self.result.textColor = .systemRed; self.result.stringValue = error.localizedDescription
            }
        }
        refreshConnectionActions()
    }
    @objc private func commit() {
        do {
            let target = address.stringValue
            try connect(target, token.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), serviceName.stringValue)
            didRegister(target)
            token.stringValue = ""; result.textColor = .secondaryLabelColor; result.stringValue = "Connection saved. Amplifier is connecting…"
        } catch { result.textColor = .systemRed; result.stringValue = error.localizedDescription }
    }
}

/// Ordinary content selection: quiet outline and check, not another glass layer.
@MainActor private final class SelectionButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if state == .on {
            NSColor.controlAccentColor.setStroke()
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
            outline.lineWidth = 2; outline.stroke()
            let mark = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [.white, .controlAccentColor]))
            mark?.draw(in: NSRect(x: bounds.maxX - 18, y: isFlipped ? 4 : bounds.maxY - 18, width: 14, height: 14))
        }
    }
}
#endif
