#if os(macOS)
import AppKit
import ClientCore

/// Native presentation of Unified's setup owner. Reopening observes its durable
/// operation; this window never supplies a second lifecycle or chat authority.
@MainActor public final class HostSetupWindow: NSWindowController, NSWindowDelegate {
    private let heading = NSTextField(labelWithString: "Welcome to Amplifier")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "Set up on this Mac", target: nil, action: nil)
    private let repair = NSButton(title: "Repair or update Amplifier", target: nil, action: nil)
    private let other = NSButton(title: "Connect to another computer…", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let connect: (String?) -> Void
    private let browserOnly: Bool
    private let repairing: ManagedLocalInstallation?
    private let repairFinished: (() -> Void)?
    private let didClose: (() -> Void)?
    private var repairCompleted = false
    private let discoverer: @Sendable () throws -> HostSetupDiscovery
    private let preparer: @Sendable (HostSetupDiscovery) throws -> HostSetupResult
    private let activator: @Sendable (HostSetupOperation) throws -> HostSetupResult
    private let observer: @Sendable (HostSetupOperation) throws -> HostSetupResult
    private let starter: @Sendable (HostSetupOperation) throws -> HostSetupResult
    private let browserTrust: @Sendable (HostSetupResult, Bool) throws -> Void
    private let recovery: (@Sendable () throws -> HostSetupRunner.RecoveryOutcome)?
    private let pollNanoseconds: UInt64
    private var poll: Task<Void, Never>?
    private var generation = 0
    private var closed = false
    private var recoveryFinished = false
    private var discovery: HostSetupDiscovery?
    private var operation: HostSetupOperation?
    private var canActivate = false
    private var canStart = false
    private var attemptedPreparation = false
    private var result: HostSetupResult?
    private var busy = false
    private var readyToOpen = false
    private var retryTrust = false
    private var remoteConnection: HostConnectionWindow?

    public convenience init(browserOnly: Bool = false, recoveryOnly: Bool = false, connect: @escaping (String?) -> Void) {
        let session = HostSetupRunner.SetupSession()
        let repair: (@Sendable () throws -> HostSetupRunner.RecoveryOutcome)?
        if recoveryOnly { repair = { try HostSetupRunner.recover() } }
        else { repair = nil }
        self.init(browserOnly: browserOnly, discoverer: { try session.discover() },
                  preparer: { try session.prepare($0) }, activator: { try session.activate($0) },
                  observer: { try session.observe($0) }, starter: { try session.start($0) }, recovery: repair, connect: connect)
    }
    public convenience init(repairing installation: ManagedLocalInstallation,
                            verify: @escaping @Sendable () throws -> Void,
                            completed: @escaping () -> Void, closed: @escaping () -> Void) {
        let session = HostSetupRunner.SetupSession(repairing: installation, verify: verify)
        self.init(browserOnly: false, repairing: installation,
                  discoverer: { try session.discover() }, preparer: { try session.prepare($0) },
                  activator: { try session.activate($0) }, observer: { try session.observe($0) },
                  starter: { try session.start($0) }, repairFinished: completed, didClose: closed, connect: { _ in })
    }
    init(browserOnly: Bool,
         repairing: ManagedLocalInstallation? = nil,
         discoverer: @escaping @Sendable () throws -> HostSetupDiscovery = { throw HostSetupError.unavailable },
         preparer: @escaping @Sendable (HostSetupDiscovery) throws -> HostSetupResult = { _ in throw HostSetupError.unavailable },
         activator: @escaping @Sendable (HostSetupOperation) throws -> HostSetupResult = { _ in throw HostSetupError.unavailable },
         observer: @escaping @Sendable (HostSetupOperation) throws -> HostSetupResult = { _ in throw HostSetupError.unavailable },
         starter: @escaping @Sendable (HostSetupOperation) throws -> HostSetupResult = { _ in throw HostSetupError.unavailable },
         browserTrust: @escaping @Sendable (HostSetupResult, Bool) throws -> Void = { try HostSetupRunner.allowLocalBrowser($0, retrySettled: $1) },
         recovery: (@Sendable () throws -> HostSetupRunner.RecoveryOutcome)? = nil,
         pollNanoseconds: UInt64 = 3_000_000_000,
         repairFinished: (() -> Void)? = nil, didClose: (() -> Void)? = nil,
         connect: @escaping (String?) -> Void) {
        self.connect = connect; self.browserOnly = browserOnly
        self.repairing = repairing; self.repairFinished = repairFinished; self.didClose = didClose
        self.discoverer = discoverer; self.preparer = preparer
        self.activator = activator; self.observer = observer
        self.starter = starter
        self.browserTrust = browserTrust; self.recovery = recovery; self.pollNanoseconds = pollNanoseconds
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Set up Amplifier"; window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let stack = NSStackView(views: [heading, detail, progress, primary, repair, other])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        heading.font = .systemFont(ofSize: 24, weight: .semibold)
        detail.font = .systemFont(ofSize: 13); detail.maximumNumberOfLines = 0
        primary.bezelStyle = .rounded; primary.target = self; primary.action = #selector(continueSetup)
        // An incidental Return must not approve setup, migration or activation.
        primary.keyEquivalent = ""
        repair.bezelStyle = .rounded; repair.target = self; repair.action = #selector(repairInstallation)
        repair.keyEquivalent = ""; repair.isHidden = true
        repair.toolTip = "Use the included version. Your chats and settings stay in place."
        other.bezelStyle = .rounded; other.target = self; other.action = #selector(connectElsewhere)
        progress.style = .spinning; progress.controlSize = .small; progress.isHidden = true
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 26),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: window.contentView!.bottomAnchor, constant: -24),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        window.center()
        if repairing != nil { window.title = "Repair Amplifier"; other.isHidden = true }
        if recovery != nil {
            window.title = "Repair Amplifier"
            heading.stringValue = "Repair your existing Amplifier"
            detail.stringValue = "Repair a known update problem by removing only verified generated cache files. Your chats, settings and running work stay in place. Then continue the normal update in Amplifier. This download does not install a new copy."
            primary.title = "Repair Amplifier"; other.isHidden = true
        } else { discover() }
    }
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    public func windowWillClose(_ notification: Notification) {
        closed = true; generation += 1; poll?.cancel(); poll = nil
        if !repairCompleted { didClose?() }
        // Closing presentation never cancels the host's operation.
    }
    private func working(_ text: String, canClose: Bool = false) {
        poll?.cancel(); poll = nil
        busy = true; primary.isEnabled = false; repair.isEnabled = false; other.isEnabled = false
        window?.standardWindowButton(.closeButton)?.isEnabled = canClose
        detail.stringValue = text; progress.isHidden = false; progress.startAnimation(nil)
    }
    private func settled() {
        busy = false; primary.isEnabled = true; repair.isEnabled = true; other.isEnabled = true
        window?.standardWindowButton(.closeButton)?.isEnabled = true
        progress.stopAnimation(nil); progress.isHidden = true
    }
    private func current(_ captured: Int) -> Bool { !closed && generation == captured }
    private func discover() {
        guard !busy, !closed else { return }
        working("Checking for Amplifier on this Mac. Your existing chats stay in place.", canClose: true)
        let read = discoverer, captured = generation
        Task { [weak self] in
            do {
                let value = try await Task.detached { try read() }.value
                guard let self, self.current(captured) else { return }
                self.settled(); self.discovery = value
                self.repair.isHidden = true
                if let repairing = self.repairing {
                    guard value.kind == .consumer, value.root == repairing.root else {
                        self.uncertain("The selected installation could not be confirmed. Its files were kept.")
                        return
                    }
                    if let operation = value.operation {
                        self.operation = operation
                        self.presentProgress(status: value.status, message: value.message,
                                             canActivate: value.canActivate, canStart: value.canStart)
                    } else if value.canRepair, !self.attemptedPreparation {
                        self.heading.stringValue = "Repair Amplifier on this Mac"
                        self.detail.stringValue = "Use the included version to repair Amplifier. Your chats, settings and connection stay in place. A stopped service stays stopped."
                        self.primary.title = "Repair Amplifier"
                    } else {
                        self.uncertain("The earlier repair has no confirmed result. Check progress before starting anything else.")
                    }
                    return
                }
                if let installed = value.installed {
                    self.presentReady(installed)
                    self.repair.isHidden = !value.canRepair || self.attemptedPreparation
                    return
                }
                if let operation = value.operation {
                    self.operation = operation
                    self.presentProgress(status: value.status, message: value.message, canActivate: value.canActivate, canStart: value.canStart)
                    return
                }
                self.canActivate = false; self.canStart = false
                if self.attemptedPreparation {
                    self.uncertain("The earlier update has not confirmed its result. Check progress before starting anything else.")
                } else {
                    switch value.kind {
                    case .fresh:
                        self.heading.stringValue = "Set up Amplifier on this Mac"
                        self.detail.stringValue = "Everything you need is included. Amplifier runs in the background, including after you sign in. You can also connect to another computer."
                        self.primary.title = "Set up on this Mac"
                    case .script:
                        self.heading.stringValue = "Update Amplifier on this Mac"
                        self.detail.stringValue = "Your chats and settings stay in place. Amplifier will check your existing work before switching to the included version."
                        self.primary.title = "Update Amplifier"
                    case .consumer:
                        self.heading.stringValue = "Amplifier is already installed"
                        if value.canRepair {
                            self.detail.stringValue = "Use the included version to repair or update Amplifier. Your chats, settings and connection stay in place."
                            self.primary.title = "Repair or update Amplifier"
                        } else {
                            self.detail.stringValue = value.message ?? "Open your existing Amplifier as usual. It keeps its own updates, chats and settings."
                            self.primary.title = "Check progress"
                        }
                    case .blocked:
                        self.heading.stringValue = "Setup needs attention"
                        self.detail.stringValue = value.message ?? "This installation could not be recognized. Its chats and settings are kept."
                        self.primary.isHidden = true
                    }
                }
            } catch {
                guard let self, self.current(captured) else { return }
                self.settled(); self.uncertain(error.localizedDescription)
            }
        }
    }
    private func presentReady(_ value: HostSetupResult) {
        poll?.cancel(); poll = nil; operation = nil; canActivate = false; canStart = false
        result = value
        if value.network?.retainsLoopbackHTTP == true {
            presentConnectionReady()
            return
        }
        heading.stringValue = "Connect securely"
        detail.stringValue = "Allow this Mac to recognize its Amplifier connection. macOS may ask you to confirm. This lets the app and your browser open Amplifier securely."
        primary.isHidden = false; primary.title = "Enable secure connection"
    }
    private func present(_ value: HostSetupResult) {
        if repairing != nil, value.ok, value.ready || value.status == "installed" && value.canStart == true {
            poll?.cancel(); poll = nil; canActivate = false; canStart = false
            heading.stringValue = "Repair complete"
            detail.stringValue = value.ready
                ? "Amplifier is running. Your chats, settings and connection are kept."
                : "Amplifier stays stopped. Start it from Settings when you are ready. Your chats, settings and connection are kept."
            primary.isHidden = false; primary.title = "Done"; repair.isHidden = true
            if !repairCompleted { repairCompleted = true; repairFinished?() }
        } else if value.ready { presentReady(value) }
        else { presentProgress(status: value.status, message: value.message, canActivate: value.canActivate == true, canStart: value.canStart == true) }
    }
    private func presentConnectionReady() {
        readyToOpen = true; heading.stringValue = "Amplifier is ready"
        detail.stringValue = browserOnly
            ? "Open Amplifier in your browser. Your chats and settings are ready."
            : "Continue to connect this app. Your browser will ask you to approve the connection."
        primary.isHidden = false; primary.title = browserOnly ? "Open Amplifier" : "Continue"
    }
    private func uncertain(_ message: String) {
        canActivate = false; canStart = false
        repair.isHidden = true
        heading.stringValue = "Check update progress"
        detail.stringValue = message
        primary.isHidden = false; primary.title = "Check progress"
    }
    private func presentProgress(status: String, message: String?, canActivate: Bool, canStart: Bool) {
        self.canActivate = canActivate; self.canStart = canStart
        repair.isHidden = true
        primary.isHidden = false
        primary.title = canStart ? "Start Amplifier" : (canActivate ? "Continue update" : "Check progress")
        heading.stringValue = status == "waiting" ? "Waiting for Amplifier" : "Updating Amplifier"
        if status == "unknown" { heading.stringValue = "Check update progress" }
        if status == "failed" { heading.stringValue = "Update needs attention" }
        if status == "installed" { heading.stringValue = "Amplifier is installed" }
        if status == "rolled-back" { heading.stringValue = "Previous installation restored" }
        detail.stringValue = message ?? (canActivate
            ? "Your chats are kept. Continue when the existing Amplifier is ready to switch."
            : "Your chats and settings stay in place. Checking the original update does not start it again.")
        if ["prepared", "waiting", "unknown"].contains(status) { scheduleObservation() }
    }
    private func scheduleObservation() {
        poll?.cancel()
        let delay = pollNanoseconds
        poll = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !self.closed, !self.busy, self.operation != nil else { return }
            self.checkProgress()
        }
    }
    private func checkProgress() {
        guard let operation else { discover(); return }
        perform(operation: operation, action: .observe)
    }
    private func perform(operation: HostSetupOperation, action: HostSetupOperation.Action) {
        let execute: @Sendable (HostSetupOperation) throws -> HostSetupResult
        let text: String
        switch action {
        case .observe: execute = observer; text = "Checking update progress…"
        case .activate: execute = activator; text = "Updating Amplifier. Your chats and settings stay in place."
        case .start: execute = starter; text = "Starting Amplifier. Your chats and settings stay in place."
        case .rollback: return // Recovery remains with the host's explicit owner.
        }
        let captured = generation
        // A lost response must not retain an earlier permission to mutate.
        canActivate = false; canStart = false
        working(text, canClose: true)
        Task { [weak self] in
            do {
                let value = try await Task.detached { try execute(operation) }.value
                guard let self, self.current(captured) else { return }
                self.settled()
                self.present(value)
            } catch {
                guard let self, self.current(captured) else { return }
                self.settled(); self.uncertain(error.localizedDescription)
            }
        }
    }
    private func begin(_ selected: HostSetupDiscovery) {
        attemptedPreparation = true
        result = nil; readyToOpen = false; retryTrust = false; repair.isHidden = true
        let prepare = preparer, activate = activator, captured = generation
        working("Preparing Amplifier. Your chats and settings stay in place.", canClose: true)
        Task { [weak self] in
            do {
                let value = try await Task.detached {
                    let prepared = try prepare(selected)
                    if prepared.status == "prepared", prepared.canActivate == true, let operation = prepared.operation {
                        return try activate(operation)
                    }
                    return prepared
                }.value
                guard let self, self.current(captured) else { return }
                self.settled(); self.operation = value.operation
                self.present(value)
            } catch {
                guard let self, self.current(captured) else { return }
                self.settled(); self.uncertain(error.localizedDescription)
                // The owner will rediscover any durable operation. Never issue
                // prepare again merely because its response was lost.
            }
        }
    }
    @objc private func repairInstallation() {
        guard !busy, !closed, !repair.isHidden, !attemptedPreparation,
              operation == nil, let discovery, discovery.canRepair else { return }
        begin(discovery)
    }
    @objc private func connectElsewhere() {
        guard !busy, repairing == nil else { return }
        remoteConnection = HostConnectionWindow { [weak self] origin in
            guard let self else { return }
            if self.browserOnly {
                guard let url = URL(string: origin), NSWorkspace.shared.open(url) else { return }
            }
            self.close(); self.connect(origin)
        }
        remoteConnection?.showWindow(nil)
    }
    @objc private func continueSetup() {
        guard !busy, !closed, !primary.isHidden else { return }
        if repairCompleted { close(); return }
        if let recovery {
            if recoveryFinished { close(); connect(nil); return }
            working("Checking and repairing the existing installation. Your running work stays in place.")
            let captured = generation
            Task { [weak self] in
                do {
                    let outcome = try await Task.detached { try recovery() }.value
                    guard let self, self.current(captured) else { return }; self.settled(); self.recoveryFinished = true
                    self.heading.stringValue = outcome.result.status == "repaired" ? "Repair complete" : "No repair needed"
                    self.detail.stringValue = outcome.observed
                        ? "Open your existing Amplifier and continue its normal update. Your chats and settings are kept."
                        : "The installation files passed recovery, but the existing app’s status could not be confirmed. Open your existing Amplifier to check it and continue the normal update."
                    self.primary.title = "Done"
                } catch {
                    guard let self, self.current(captured) else { return }; self.settled(); self.recoveryFinished = true
                    self.heading.stringValue = "Recovery needs attention"; self.detail.stringValue = error.localizedDescription
                    self.primary.title = "Close"
                }
            }
            return
        }
        if let result, readyToOpen {
            if browserOnly {
                do { try HostSetupRunner.open(result); close(); connect(result.network?.origin) }
                catch { detail.stringValue = error.localizedDescription }
            } else { close(); connect(result.network?.origin) }
            return
        }
        if let result {
            let retry = retryTrust; retryTrust = false
            let allowBrowser = browserTrust, captured = generation
            working("Enabling this Mac’s secure connection. macOS may ask you to confirm with your password.")
            Task { [weak self] in
                do {
                    try await Task.detached { try allowBrowser(result, retry) }.value
                    guard let self, self.current(captured) else { return }
                    self.settled(); self.presentConnectionReady()
                } catch {
                    guard let self, self.current(captured) else { return }; self.settled()
                    self.detail.stringValue = error.localizedDescription
                    if case HostSetupError.existingBrowserSetup = error {
                        self.heading.stringValue = "Amplifier is already running"; self.primary.isHidden = true
                    } else if case HostSetupError.trustRetryAvailable = error {
                        self.retryTrust = true; self.primary.title = "Try connection again"
                    } else { self.primary.title = "Check connection again" }
                }
            }
            return
        }
        if let operation {
            perform(operation: operation, action: canStart ? .start : (canActivate ? .activate : .observe))
        } else if let discovery, ([.fresh, .script].contains(discovery.kind) || discovery.canRepair), !attemptedPreparation {
            begin(discovery)
        } else { discover() }
    }
}
#endif
