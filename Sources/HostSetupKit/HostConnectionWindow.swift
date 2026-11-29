#if os(macOS)
import AppKit
import ClientCore

@MainActor public final class HostConnectionWindow: NSWindowController {
    private let detail = NSTextField(wrappingLabelWithString: "On the computer running Amplifier, open secure setup, download its connection file and send it to this Mac. No second host is needed.")
    private let code = NSTextField(wrappingLabelWithString: "")
    private let action = NSButton(title: "Choose connection file…", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let connect: (String) -> Void
    private var offer: Data?
    private var preview: HostSetupRunner.Connection?
    private var busy = false
    private var confirmedOrigin: String?

    public init(connect: @escaping (String) -> Void) {
        self.connect = connect
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 530, height: 350), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Connect to another computer"; window.isReleasedWhenClosed = false
        super.init(window: window)
        let heading = NSTextField(labelWithString: "Use Amplifier from this Mac")
        heading.font = .systemFont(ofSize: 23, weight: .semibold)
        code.font = .monospacedSystemFont(ofSize: 17, weight: .medium)
        code.isSelectable = true; code.setAccessibilityLabel("Connection comparison code")
        action.bezelStyle = .rounded; action.target = self; action.action = #selector(proceed)
        cancel.bezelStyle = .rounded; cancel.target = self; cancel.action = #selector(cancelConnection)
        progress.style = .spinning; progress.controlSize = .small; progress.isHidden = true
        let stack = NSStackView(views: [heading, detail, code, progress, action, cancel])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: window.contentView!.bottomAnchor, constant: -24),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor), code.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func working(_ value: Bool) {
        busy = value; action.isEnabled = !value; cancel.isEnabled = !value
        window?.standardWindowButton(.closeButton)?.isEnabled = !value
        progress.isHidden = !value
        if value { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }
    @objc private func cancelConnection() { guard !busy else { return }; close() }
    @objc private func proceed() {
        guard !busy else { return }
        if let confirmedOrigin { close(); connect(confirmedOrigin); return }
        if let offer, let digest = preview?.digest {
            working(true); detail.stringValue = "Allow this secure connection when macOS asks."
            Task { [weak self] in
                do {
                    let result = try await Task.detached { try HostSetupRunner.connection(offer, confirmedDigest: digest) }.value
                    guard let self else { return }; self.working(false)
                    self.confirmedOrigin = result.origin
                    self.detail.stringValue = "This Mac now recognizes the secure connection. Continue to open Amplifier and sign in."
                    self.action.title = "Continue"; self.action.keyEquivalent = "\r"
                } catch { guard let self else { return }; self.working(false); self.detail.stringValue = error.localizedDescription }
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
                    self.offer = data; self.preview = result; self.code.stringValue = result.comparisonCode ?? ""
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
