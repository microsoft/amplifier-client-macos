#if os(macOS)
import AppKit
import ClientCore
import UniformTypeIdentifiers

@MainActor public final class HostConnectionWindow: NSWindowController, NSWindowDelegate, NSOpenSavePanelDelegate {
    private let detail = NSTextField(wrappingLabelWithString: "Choose the computer where Amplifier is already running. Your chats and work stay there.")
    private let fileHelp = NSTextField(wrappingLabelWithString: "On that computer, open Amplifier’s “Connect another computer” page and choose “Download the connection file”. Send the file to this Mac, for example with AirDrop.\n\nChoose that file below. You’ll compare a code on both computers before macOS asks to allow the secure connection. The file contains no password or sign-in token.")
    private let code = NSTextField(wrappingLabelWithString: "")
    private let action = NSButton(title: "Use a connection file…", target: nil, action: nil)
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
    private(set) var selectionTask: Task<Void, Never>?
    private let connect: (String) -> Void
    private let chooseFile: (NSOpenPanel) -> URL?
    private let fetchNearby: (NearbyHostHint) async throws -> NearbyOffer
    private let connection: (Data, String?, Bool) async throws -> HostSetupRunner.Connection
    private var showingFileInstructions = false
    private var offer: Data?
    private var preview: HostSetupRunner.Connection?
    private var busy = false
    private var confirmedOrigin: String?
    private var retryTrust = false

    public convenience init(savedServices: [RegisteredService] = [],
                verifySaved: ((RegisteredService) async throws -> Void)? = nil,
                openSaved: ((RegisteredService) -> Void)? = nil,
                manual: (() -> Void)? = nil, connect: @escaping (String) -> Void) {
        self.init(savedServices: savedServices, verifySaved: verifySaved, openSaved: openSaved,
                  manual: manual, chooseFile: { panel in panel.runModal() == .OK ? panel.url : nil }, connect: connect)
    }
    init(savedServices: [RegisteredService] = [],
         verifySaved: ((RegisteredService) async throws -> Void)? = nil,
         openSaved: ((RegisteredService) -> Void)? = nil,
         manual: (() -> Void)? = nil, chooseFile: @escaping (NSOpenPanel) -> URL?,
         fetchNearby: @escaping (NearbyHostHint) async throws -> NearbyOffer = NearbyOffer.fetch,
         connection: @escaping (Data, String?, Bool) async throws -> HostSetupRunner.Connection = { data, digest, retry in
             try await Task.detached { try HostSetupRunner.connection(data, confirmedDigest: digest, retrySettled: retry) }.value
         }, connect: @escaping (String) -> Void) {
        self.connect = connect; self.chooseFile = chooseFile
        self.fetchNearby = fetchNearby; self.connection = connection
        // Only the client that owns these registrations can verify and open
        // them. Standalone setup must not offer a saved row that cannot work.
        self.savedServices = verifySaved != nil && openSaved != nil ? savedServices : []
        self.verifySaved = verifySaved; self.openSaved = openSaved
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 530, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Connect to another computer"; window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let heading = NSTextField(labelWithString: "Choose your Amplifier computer")
        heading.font = .systemFont(ofSize: 23, weight: .semibold)
        code.font = .monospacedSystemFont(ofSize: 17, weight: .medium)
        code.isSelectable = true; code.isHidden = true; code.setAccessibilityLabel("Connection comparison code")
        action.bezelStyle = .rounded; action.target = self; action.action = #selector(proceed)
        cancel.bezelStyle = .rounded; cancel.target = self; cancel.action = #selector(cancelConnection)
        progress.style = .spinning; progress.controlSize = .small; progress.isHidden = true
        picker.setAccessibilityLabel("Saved and nearby Amplifier computers")
        picker.target = self; picker.action = #selector(selectionChanged)
        choose.bezelStyle = .rounded; choose.target = self; choose.action = #selector(chooseComputer)
        discovery.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [heading, detail, picker, choose, discovery, fileHelp, code, progress, action, cancel])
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
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor), fileHelp.widthAnchor.constraint(equalTo: stack.widthAnchor),
            code.widthAnchor.constraint(equalTo: stack.widthAnchor),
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
    func updateChoices(_ hints: [NearbyHostHint], message: String?) {
        let selectedID = choices.indices.contains(picker.indexOfSelectedItem) ? choices[picker.indexOfSelectedItem].id : nil
        choices = NearbyHosts.choices(saved: savedServices, hints: hints)
        picker.removeAllItems(); picker.addItems(withTitles: choices.map(\.title))
        if let index = choices.firstIndex(where: { $0.id == selectedID }) { picker.selectItem(at: index) }
        updatePresentation()
        discovery.stringValue = message ?? (choices.isEmpty
            ? "No saved or nearby computers found yet. Keep Amplifier running on the other computer. Nearby discovery works on the same local network."
            : "Choose a nearby computer, then compare a code on both computers.")
    }
    private func updatePresentation() {
        let choosing = preview == nil && confirmedOrigin == nil
        picker.isHidden = choices.isEmpty || !choosing; choose.isHidden = picker.isHidden
        discovery.isHidden = !choosing
        picker.isEnabled = !busy && !choices.isEmpty; choose.isEnabled = picker.isEnabled
        fileHelp.isHidden = preview != nil || confirmedOrigin != nil || (!choices.isEmpty && !showingFileInstructions)
        if preview == nil && confirmedOrigin == nil {
            action.title = choices.isEmpty || showingFileInstructions ? "Choose connection file…" : "Use a connection file…"
            action.keyEquivalent = ""
        }
    }
    @objc private func selectionChanged() {
        guard !busy else { return }
        selectedHint = nil; offer = nil; preview = nil; confirmedOrigin = nil; retryTrust = false
        code.stringValue = ""; code.isHidden = true; showingFileInstructions = false
        detail.stringValue = "Choose the computer where Amplifier is already running. Your chats and work stay there."
        updatePresentation()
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
            code.isHidden = true; showingFileInstructions = false
            updatePresentation()
            detail.stringValue = "Getting connection details from “" + hint.name + "”…"
            working(true, cancellable: true)
            let fetch = fetchNearby
            selectionTask = Task { [weak self] in
                do {
                    let result = try await fetch(hint); try Task.checkCancellation()
                    guard let self else { return }
                    self.selectionTask = nil; self.working(false)
                    // Bind the original clicked row, not a later discovery result.
                    guard result.preview.origin == hint.origin else { throw NearbyOfferError.invalid }
                    self.showPreview(result.data, result.preview)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.selectionTask = nil; self.working(false)
                    self.detail.stringValue = error.localizedDescription
                }
            }
        }
    }
    private func working(_ value: Bool, cancellable: Bool = false) {
        busy = value; action.isEnabled = !value; cancel.isEnabled = !value || cancellable
        picker.isEnabled = !value && !choices.isEmpty; choose.isEnabled = picker.isEnabled
        window?.standardWindowButton(.closeButton)?.isEnabled = !value || cancellable
        progress.isHidden = !value
        if value { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }
    @objc private func cancelConnection() { guard !busy || selectionTask != nil else { return }; selectionTask?.cancel(); close() }
    @objc private func proceed() {
        guard !busy else { return }
        if let confirmedOrigin { close(); connect(confirmedOrigin); return }
        if let offer, let digest = preview?.digest {
            let retry = retryTrust; retryTrust = false
            working(true); detail.stringValue = "Allow this secure connection when macOS asks."
            let confirm = connection
            Task { [weak self] in
                do {
                    let result = try await confirm(offer, digest, retry)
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
        if !choices.isEmpty && !showingFileInstructions {
            showingFileInstructions = true
            detail.stringValue = "Use a connection file from the computer you want to connect to."
            updatePresentation(); return
        }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.title = "Choose an Amplifier connection file"; panel.prompt = "Choose connection"
        panel.message = "Select Amplifier.amplifier-connection from the other computer. Earlier files ending in .connection.json also work."
        panel.allowedContentTypes = [.json]
        if let type = UTType(filenameExtension: "amplifier-connection", conformingTo: .json) { panel.allowedContentTypes.append(type) }
        panel.allowsOtherFileTypes = false; panel.delegate = self
        guard let url = chooseFile(panel) else { return }
        do {
            try self.panel(panel, validate: url)
            let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
            let data = try input.read(upToCount: 32_769) ?? Data()
            guard data.count <= 32_768 else { throw HostSetupError.invalidPackage }
            working(true); detail.stringValue = "Checking this connection file."
            let inspect = connection
            Task { [weak self] in
                do {
                    let result = try await inspect(data, nil, false)
                    guard let self else { return }; self.working(false)
                    guard self.selectedHint == nil || self.selectedHint!.matchesConnection(origin: result.origin ?? "") else {
                        throw HostSetupError.incomplete("This file belongs to a different computer. Select that computer or choose the matching connection file.")
                    }
                    self.showPreview(data, result)
                } catch { guard let self else { return }; self.working(false); self.detail.stringValue = error.localizedDescription }
            }
        } catch { detail.stringValue = error.localizedDescription }
    }
    private func showPreview(_ data: Data, _ result: HostSetupRunner.Connection) {
        offer = data; preview = result; retryTrust = false; code.stringValue = result.comparisonCode ?? ""
        code.isHidden = false; fileHelp.isHidden = true
        let computer = selectedHint.map { "“" + $0.name + "”" } ?? "the original computer"
        detail.stringValue = "Compare this code with Connect another computer on " + computer + ". Continue only when every group matches."
        updatePresentation()
        action.title = "The codes match — connect"
        // Comparison is deliberate; Return must not accept it by accident.
        action.keyEquivalent = ""
    }
    private static func isConnectionFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".amplifier-connection") || name.hasSuffix(".connection.json")
    }
    public func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        // Keep folders navigable; the content is still validated by the host
        // owner after selection. The name filter only avoids unrelated files.
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return true }
        return Self.isConnectionFile(url)
    }
    public func panel(_ sender: Any, validate url: URL) throws {
        guard Self.isConnectionFile(url) else {
            throw HostSetupError.incomplete("Choose the Amplifier connection file downloaded from the other computer, ending in .amplifier-connection or .connection.json.")
        }
    }
}
#endif
