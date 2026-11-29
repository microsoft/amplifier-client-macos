#if os(macOS)
import AppKit
import ClientCore

@MainActor public final class HostConnectionWindow: NSWindowController, NSWindowDelegate {
    private let detail = NSTextField(wrappingLabelWithString: "On the computer running Amplifier, open secure setup, download its connection file and send it to this Mac. No second host is needed.")
    private let code = NSTextField(wrappingLabelWithString: "")
    private let action = NSButton(title: "Choose connection file…", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let picker = NSPopUpButton()
    private let choose = NSButton(title: "Use selected computer", target: nil, action: nil)
    private let discovery = NSTextField(wrappingLabelWithString: "Looking for nearby computers…")
    private let browser = NearbyHostBrowser()
    private let savedServices: [RegisteredService]
    private let verifySaved: ((RegisteredService) async throws -> Void)?
    private let openSaved: ((RegisteredService) -> Void)?
    private var choices: [NearbyHostChoice] = []
    private var selectedHint: NearbyHostHint?
    private var selectionTask: Task<Void, Never>?
    private let connect: (String) -> Void
    private var offer: Data?
    private var preview: HostSetupRunner.Connection?
    private var busy = false
    private var confirmedOrigin: String?
    private var retryTrust = false

    public init(savedServices: [RegisteredService] = [],
                verifySaved: ((RegisteredService) async throws -> Void)? = nil,
                openSaved: ((RegisteredService) -> Void)? = nil,
                manual: (() -> Void)? = nil, connect: @escaping (String) -> Void) {
        self.connect = connect
        self.savedServices = savedServices; self.verifySaved = verifySaved; self.openSaved = openSaved
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 530, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Connect to another computer"; window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let heading = NSTextField(labelWithString: "Use Amplifier from this Mac")
        heading.font = .systemFont(ofSize: 23, weight: .semibold)
        code.font = .monospacedSystemFont(ofSize: 17, weight: .medium)
        code.isSelectable = true; code.setAccessibilityLabel("Connection comparison code")
        action.bezelStyle = .rounded; action.target = self; action.action = #selector(proceed)
        cancel.bezelStyle = .rounded; cancel.target = self; cancel.action = #selector(cancelConnection)
        progress.style = .spinning; progress.controlSize = .small; progress.isHidden = true
        picker.setAccessibilityLabel("Saved and nearby Amplifier computers")
        choose.bezelStyle = .rounded; choose.target = self; choose.action = #selector(chooseComputer)
        discovery.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [heading, picker, choose, discovery, detail, code, progress, action, cancel])
        if let manual {
            self.manual = manual
            let button = NSButton(title: "Enter an address…", target: self, action: #selector(enterAddress))
            button.isBordered = false; stack.addArrangedSubview(button)
        }
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: window.contentView!.bottomAnchor, constant: -24),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor), code.widthAnchor.constraint(equalTo: stack.widthAnchor),
            discovery.widthAnchor.constraint(equalTo: stack.widthAnchor), picker.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        browser.changed = { [weak self] hints, message in self?.updateChoices(hints, message: message) }
        updateChoices([], message: nil)
        window.center()
    }
    private var manual: (() -> Void)?
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    public override func showWindow(_ sender: Any?) { super.showWindow(sender); browser.start() }
    public func windowWillClose(_ notification: Notification) { browser.stop(); selectionTask?.cancel(); selectionTask = nil }
    @objc private func enterAddress() { guard !busy else { return }; close(); manual?() }
    private func updateChoices(_ hints: [NearbyHostHint], message: String?) {
        let selectedID = choices.indices.contains(picker.indexOfSelectedItem) ? choices[picker.indexOfSelectedItem].id : nil
        choices = NearbyHosts.choices(saved: savedServices, hints: hints)
        picker.removeAllItems(); picker.addItems(withTitles: choices.map(\.title))
        if let index = choices.firstIndex(where: { $0.id == selectedID }) { picker.selectItem(at: index) }
        picker.isEnabled = !busy && !choices.isEmpty; choose.isEnabled = picker.isEnabled
        discovery.stringValue = message ?? (hints.isEmpty ? "Looking for nearby computers. A connection file also works when discovery is unavailable." : "Nearby names are suggestions. Saved connections are verified before opening.")
    }
    @objc private func chooseComputer() {
        guard !busy, choices.indices.contains(picker.indexOfSelectedItem) else { return }
        let choice = choices[picker.indexOfSelectedItem]
        if let saved = choice.saved {
            guard !saved.paused else { detail.stringValue = "This computer is disconnected. Resume it in Connection settings when you are ready."; return }
            guard let verifySaved, let openSaved else { return }
            working(true); detail.stringValue = "Checking your saved secure connection."
            selectionTask = Task { [weak self] in
                do {
                    try await verifySaved(saved); try Task.checkCancellation()
                    guard let self else { return }; self.selectionTask = nil; self.working(false); self.close(); openSaved(saved)
                }
                catch { guard let self else { return }; self.working(false); self.detail.stringValue = error.localizedDescription }
            }
        } else if let hint = choice.hint {
            selectedHint = hint; offer = nil; preview = nil; confirmedOrigin = nil; retryTrust = false; code.stringValue = ""
            detail.stringValue = "Choose the connection file from " + hint.name + ", then compare its code on both computers."
            action.title = "Choose connection file…"; action.keyEquivalent = ""
            proceed()
        }
    }
    private func working(_ value: Bool) {
        busy = value; action.isEnabled = !value; cancel.isEnabled = !value
        picker.isEnabled = !value && !choices.isEmpty; choose.isEnabled = picker.isEnabled
        window?.standardWindowButton(.closeButton)?.isEnabled = !value
        progress.isHidden = !value
        if value { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }
    @objc private func cancelConnection() { guard !busy else { return }; close() }
    @objc private func proceed() {
        guard !busy else { return }
        if let confirmedOrigin { close(); connect(confirmedOrigin); return }
        if let offer, let digest = preview?.digest {
            let retry = retryTrust; retryTrust = false
            working(true); detail.stringValue = "Allow this secure connection when macOS asks."
            Task { [weak self] in
                do {
                    let result = try await Task.detached { try HostSetupRunner.connection(offer, confirmedDigest: digest, retrySettled: retry) }.value
                    guard let self else { return }; self.working(false)
                    self.confirmedOrigin = result.origin
                    self.detail.stringValue = "This Mac now recognizes the secure connection. Continue to open Amplifier and sign in."
                    self.action.title = "Continue"; self.action.keyEquivalent = "\r"
                } catch {
                    guard let self else { return }; self.working(false); self.detail.stringValue = error.localizedDescription
                    if case HostSetupError.trustRetryAvailable = error {
                        self.retryTrust = true; self.action.title = "Try connection again"
                    } else { self.action.title = "Check connection again" }
                    self.action.keyEquivalent = ""
                }
            }
            return
        }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = "Choose the connection file from your Amplifier computer."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
            let data = try input.read(upToCount: 32_769) ?? Data()
            guard data.count <= 32_768 else { throw HostSetupError.invalidPackage }
            working(true); detail.stringValue = "Checking this connection file."
            Task { [weak self] in
                do {
                    let result = try await Task.detached { try HostSetupRunner.connection(data) }.value
                    guard let self else { return }; self.working(false)
                    guard self.selectedHint == nil || self.selectedHint!.matchesConnection(origin: result.origin ?? "") else {
                        throw HostSetupError.incomplete("This file belongs to a different computer. Select that computer or choose the matching connection file.")
                    }
                    self.offer = data; self.preview = result; self.retryTrust = false; self.code.stringValue = result.comparisonCode ?? ""
                    self.detail.stringValue = "Compare this code with secure setup on the original computer. Continue only when every group matches."
                    self.action.title = "The codes match — connect"
                    // Comparison is deliberate; Return must not accept it by accident.
                    self.action.keyEquivalent = ""
                } catch { guard let self else { return }; self.working(false); self.detail.stringValue = error.localizedDescription }
            }
        } catch { detail.stringValue = error.localizedDescription }
    }
}
#endif
