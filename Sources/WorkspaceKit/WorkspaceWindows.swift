#if os(macOS)
import AppKit
import WebKit
import CryptoKit
import ClientCore

public enum WorkspaceVoicePTTAction: String, Sendable {
    case begin, commit, cancel
}

public enum WorkspaceVoiceHUDState: Equatable, Sendable {
    case hidden
    case starting
    case ready(micMode: String, replyMode: String, muted: Bool, talking: Bool)
    case notice(String)
}

/// One shared Settings renderer, with existing native owners behind a closed interface.
@MainActor public struct WorkspaceLocalSettings {
    public let view: NSView
    public let present: (WorkspaceSettingsSection?, RegisteredService?, Bool) -> Void
    public let read: (RegisteredService?) -> [String: Any]
    public let perform: (String, [String: Any]) throws -> [String: Any]
    public let observe: (@escaping () -> Void) -> Void
    public init(view: NSView, present: @escaping (WorkspaceSettingsSection?, RegisteredService?, Bool) -> Void,
                read: @escaping (RegisteredService?) -> [String: Any] = { _ in [:] },
                perform: @escaping (String, [String: Any]) throws -> [String: Any] = { _, _ in [:] },
                observe: @escaping (@escaping () -> Void) -> Void = { _ in }) {
        self.view = view; self.present = present; self.read = read; self.perform = perform; self.observe = observe
    }
}

/// Presentation over the existing app-owned registry, never another catalog.
@MainActor public final class WorkspaceWindows {
    private var windows: [WorkspaceWindow] = []
    private var activeVoicePTTOwner: WorkspaceWindow?
    private var voicePTTHoldGeneration: UInt64 = 0
    private var voicePTTProbeTask: Task<Void, Never>?
    private weak var voicePTTProbeWindow: WorkspaceWindow?
    private weak var voiceHUDWindow: WorkspaceWindow?
    private var voiceHUDState: WorkspaceVoiceHUDState = .hidden
    private var voiceHUDGeneration: UInt64 = 0
    private var voiceHUDTask: Task<Void, Never>?
    private var voiceShortcutHeld = false
    private var voiceShortcutPTTTalking = false
    public var onVoiceHUDStateChanged: ((WorkspaceVoiceHUDState) -> Void)?
    public var onWindowClosed: ((SavedWorkspaceWindow) -> Void)?
    public var onWindowsChanged: (() -> Void)?
    public var onActiveTitleChanged: ((String, String?, String) -> Void)?
    private var services: [RegisteredService] = []
    private var removingSoftware = false
    private var clearingProfiles = false
    private var restartRequest: String?
    private var restartPages: [WorkspacePage] = []
    private var restartWindows: [WorkspaceWindow] = []
    private var restartDefaults: UserDefaults?
    private var restartCommitted = false
    private var cancellingRestart = false
    public var restarting: Bool { restartRequest != nil || cancellingRestart }
    public private(set) var webInspectorEnabled = false
    public func setWebInspectorEnabled(_ enabled: Bool) {
        webInspectorEnabled = enabled
        windows.forEach { $0.setWebInspectorEnabled(enabled) }
    }
    /// Availability is supplied by the native owner, never a page or URL.
    public var localMaintenance: ((RegisteredService) -> Bool)?
    let fetchProfileIdentifiers: @MainActor () async -> [UUID]
    private let removeProfile: @MainActor (UUID) async throws -> Void
    static let maximumProfilesForRemoval = 1024

    public enum RemovalError: Error, LocalizedError, Equatable {
        case downloadsInProgress, removalInProgress, tooManyProfiles, profilesRemain
        public var errorDescription: String? {
            switch self {
            case .downloadsInProgress: "Finish the workspace downloads before removing Amplifier."
            case .removalInProgress: "Browser profile removal is already in progress."
            case .tooManyProfiles: "There are too many browser profiles to confirm their removal."
            case .profilesRemain: "Some named browser profiles remain. Their removal is not complete."
            }
        }
    }
    public var manageConnections: (() -> Void)?
    public var makeLocalSettings: ((NSWindow) -> WorkspaceLocalSettings)?
    // A native-only workspace has no synthetic destination or browser store.
    // Its exact NSWindow is adopted when the person chooses a real computer.
    private var emptyWindow: SettingsWindowController?
    private var emptySettings: WorkspaceLocalSettings?
    public var settingsWindow: NSWindow? { front?.window ?? emptyWindow?.window }
    public convenience init() {
        self.init(fetchProfileIdentifiers: {
            // Cold enumeration uses a public, memory-only WebKit context. Keep
            // it alive through completion without creating a page or a named
            // or default persistent profile. This is compatibility context,
            // not a documented caller initialization requirement.
            let context = WKWebsiteDataStore.nonPersistent()
            defer { withExtendedLifetime(context) {} }
            return await WKWebsiteDataStore.allDataStoreIdentifiers
        },
                  removeProfile: { try await WKWebsiteDataStore.remove(forIdentifier: $0) })
    }
    init(fetchProfileIdentifiers: @escaping @MainActor () async -> [UUID],
         removeProfile: @escaping @MainActor (UUID) async throws -> Void) {
        self.fetchProfileIdentifiers = fetchProfileIdentifiers; self.removeProfile = removeProfile
    }
    public var hasVisibleWindow: Bool { windows.contains { $0.window?.isVisible == true } || emptyWindow?.window?.isVisible == true }
    public func update(_ services: [RegisteredService]) {
        guard !removingSoftware else { return }
        self.services = services; windows.forEach { $0.update(services) }
    }
    public func open(_ service: RegisteredService, chat: String? = nil, newWindow: Bool = false) {
        guard !removingSoftware, !restarting else { return }
        guard let destination = try? WorkspaceDestination(service: service) else { manageConnections?(); return }
        let url = chat.map { destination.chat($0) } ?? destination.url
        if !newWindow {
            if chat != nil {
                // A chat link changes the frontmost page already displaying
                // this computer. A cached page in another computer's window is
                // not that destination, nor is a separate Reset page.
                let matches = { (window: WorkspaceWindow) in
                    !window.closed && window.purpose == .work && !window.retired
                        && window.destination.profileKey == destination.profileKey
                        && window.destination.matches(service)
                }
                let ordered = NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
                if let existing = ordered.first(where: { candidate in windows.contains { $0 === candidate } && matches(candidate) })
                    ?? windows.last(where: matches) {
                    existing.show(); existing.openChat(url); return
                }
            } else if let existing = windows.last(where: { $0.purpose == .work && $0.contains(destination, url: nil) }) {
                existing.select(service); existing.show(); return
            }
        }
        let controller = make(destination, reuseEmpty: !newWindow)
        controller.webView.load(URLRequest(url: url)); controller.show()
        onWindowsChanged?()
    }
    /// Enter Settings through the current document's ordinary launch consumer.
    /// Offline entry uses native controls in that same window, without a page load.
    public func openSettings(_ service: RegisteredService? = nil, section: WorkspaceSettingsSection? = nil, hostAvailable: Bool = true) {
        guard !removingSoftware, !restarting else { return }
        let focused = front.flatMap { current in services.first { current.destination.matches($0) } }
        let selected = service ?? focused
        if hostAvailable, let selected, let destination = try? WorkspaceDestination(service: selected), services.contains(selected) {
            let matches = { (candidate: WorkspaceWindow) in
                !candidate.closed && candidate.purpose == .work && !candidate.retired
                    && candidate.destination.profileKey == destination.profileKey
                    && candidate.destination.matches(selected)
            }
            let ordered = NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
            let controller = ordered.first(where: { candidate in windows.contains { $0 === candidate } && matches(candidate) })
                ?? windows.last(where: matches) ?? make(destination, reuseEmpty: true)
            controller.show(); controller.openSettings(section)
            return
        }
        if let front, front.purpose == .work {
            front.show(); front.showNativeSettings(section); return
        }
        guard let makeLocalSettings else { return }
        if emptyWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Amplifier — Settings"; window.minSize = NSSize(width: 620, height: 440)
            window.center(); window.isReleasedWhenClosed = false
            emptyWindow = SettingsWindowController(window: window)
            let settings = makeLocalSettings(window); emptySettings = settings
            settings.view.frame = window.contentView!.bounds
            settings.view.autoresizingMask = [.width, .height]; window.contentView = settings.view
        }
        emptyWindow?.showWindow(nil); emptyWindow?.window?.makeKeyAndOrderFront(nil)
        emptySettings?.present(section, selected, true)
        NSApp.activate(ignoringOtherApps: true)
    }
    public var focusedService: RegisteredService? {
        guard let focused = front else { return nil }
        return services.first { focused.destination.matches($0) }
    }
    /// Keep existing pages/drafts in place. Reuse only the exact Reset page;
    /// otherwise open a separate window in this registration's normal profile.
    public func openReset(_ service: RegisteredService) {
        guard !removingSoftware, !restarting else { return }
        guard let url = try? WorkspaceDestination.resetURL(for: service),
              let destination = try? WorkspaceDestination(service: service) else { manageConnections?(); return }
        if let existing = windows.last(where: { $0.purpose == .reset && $0.contains(destination, url: url) }) {
            existing.select(service); existing.show(); return
        }
        let controller = make(destination)
        controller.purpose = .reset
        controller.webView.load(URLRequest(url: url)); controller.show()
    }
    private var front: WorkspaceWindow? {
        windows.first { $0.window?.isKeyWindow == true } ?? windows.last { $0.window?.isVisible == true }
    }
    nonisolated static let voicePTTStateJavaScript = "window.__amplifierVoicePTT?.state?.()"
    public nonisolated static func voicePTTJavaScript(for action: WorkspaceVoicePTTAction) -> String {
        switch action {
        case .begin: return "window.__amplifierVoicePTT?.begin?.()"
        case .commit: return "window.__amplifierVoicePTT?.commit?.()"
        case .cancel: return "window.__amplifierVoicePTT?.cancel?.()"
        }
    }
    private static func isLocalService(_ service: RegisteredService) -> Bool {
        service.managedLocal != nil
            || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(service.endpoint.url.host?.lowercased() ?? "")
    }
    static func isLocalVoicePTTEligible(_ controller: WorkspaceWindow, services: [RegisteredService]) -> Bool {
        !controller.closed && controller.purpose == .work && !controller.retired
            && services.contains { isLocalService($0) && controller.destination.matches($0) }
            && controller.webView.url.map(controller.destination.contains) == true
    }
    private func cancelVoicePTT(for controller: WorkspaceWindow) {
        if activeVoicePTTOwner === controller || voicePTTProbeWindow === controller {
            dispatchVoicePTT(.cancel)
        }
        if voiceHUDWindow === controller {
            stopVoiceHUD()
        }
    }

    nonisolated static let voiceHUDStateJavaScript = """
    (() => {
      const ptt = window.__amplifierVoicePTT?.state?.() || {};
      const muteBtn = document.querySelector('button[data-action="call.mute"]');
      const muted = typeof ptt.muted === 'boolean'
        ? ptt.muted
        : (muteBtn ? (muteBtn.getAttribute('aria-label') || '').toLowerCase().includes('unmute') : false);
      const replyMode = (ptt.replyMode === 'silent' || ptt.replyMode === 'spoken') ? ptt.replyMode : 'spoken';
      return {
        status: typeof ptt.status === 'string' ? ptt.status : 'idle',
        starting: Boolean(ptt.starting),
        micMode: typeof ptt.micMode === 'string' ? ptt.micMode : 'open_mic',
        replyMode: replyMode,
        pttTalking: Boolean(ptt.pttTalking),
        muted: muted
      };
    })()
    """

    private static func normalizedVoiceHUDStatus(from dict: [String: Any]) -> String {
        let status = dict["status"] as? String ?? "idle"
        let starting = dict["starting"] as? Bool ?? false
        if starting && (status == "idle" || status == "ended" || status == "error") {
            return "starting"
        }
        return status
    }

    nonisolated static let voiceStartJavaScript = """
    (() => {
      if (typeof window.__amplifierVoicePTT?.state !== 'function'
          || typeof window.__amplifierVoicePTT?.start !== 'function') {
        return 'unsupported_host';
      }
      const result = window.__amplifierVoicePTT.start({ replyMode: 'silent' });
      return typeof result === 'string' && result.length > 0 ? result : 'started';
    })()
    """

    nonisolated static func voiceSetReplyModeJavaScript(mode: String) -> String {
        let normalized = (mode == "silent") ? "silent" : "spoken"
        return """
        (() => {
          if (typeof window.__amplifierVoicePTT?.setReplyMode === 'function') {
            return window.__amplifierVoicePTT.setReplyMode('\(normalized)') === true;
          }
          return false;
        })()
        """
    }

    nonisolated static let voiceEndJavaScript = """
    (() => {
      if (typeof window.__amplifierVoicePTT?.end === 'function') {
        window.__amplifierVoicePTT.end();
        return true;
      }
      const endBtn = document.querySelector('button[data-action="call.end"]:not(:disabled)');
      if (endBtn) { endBtn.click(); return true; }
      return false;
    })()
    """

    nonisolated static let voiceToggleMuteJavaScript = """
    (() => {
      if (typeof window.__amplifierVoicePTT?.toggleMute === 'function') {
        window.__amplifierVoicePTT.toggleMute();
        return true;
      }
      const muteBtn = document.querySelector('button[data-action="call.mute"]:not(:disabled)');
      if (muteBtn) { muteBtn.click(); return true; }
      return false;
    })()
    """

    private func setVoiceHUDState(_ next: WorkspaceVoiceHUDState) {
        guard voiceHUDState != next else { return }
        voiceHUDState = next
        onVoiceHUDStateChanged?(next)
    }

    public func clearVoiceNoticeIfCurrent() {
        if case .notice = voiceHUDState {
            setVoiceHUDState(.hidden)
        }
    }

    private func orderedEligibleLocalWindows() -> [WorkspaceWindow] {
        let eligible = windows.filter { Self.isLocalVoicePTTEligible($0, services: services) }
        let ordered = NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
            .filter { candidate in eligible.contains { $0 === candidate } }
        return ordered + eligible.filter { candidate in !ordered.contains { $0 === candidate } }
    }

    public func stopVoiceHUD() {
        voiceHUDGeneration += 1
        voiceHUDTask?.cancel()
        voiceHUDTask = nil
        voiceHUDWindow = nil
        voiceShortcutHeld = false
        voiceShortcutPTTTalking = false
        setVoiceHUDState(.hidden)
    }

    /// Global Voice shortcut press: if a local voice call is connecting or active in open-mic mode
    /// with the pill shown, ends/cancels the call; in push-to-talk mode, begins a PTT turn;
    /// if no call is active, initiates voice in silent mode and drives the floating top-center Voice HUD pill.
    @discardableResult
    public func triggerVoiceShortcutPress() -> Bool {
        guard !removingSoftware, !clearingProfiles, !restarting else { return false }
        let targets = orderedEligibleLocalWindows()
        guard !targets.isEmpty else {
            setVoiceHUDState(.notice("Open a local Amplifier window to start voice"))
            return false
        }
        if case .starting = voiceHUDState,
           let owner = voiceHUDWindow, !owner.closed, !owner.retired,
           Self.isLocalVoicePTTEligible(owner, services: services) {
            endActiveVoiceCall()
            return true
        }
        // Cancel any previously stuck PTT turn before starting a fresh press.
        if voiceShortcutPTTTalking {
            triggerVoiceShortcutCancel()
        }
        voiceShortcutHeld = true
        voiceHUDGeneration += 1
        let gen = voiceHUDGeneration
        voiceHUDTask?.cancel()
        voiceHUDTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var firstIdle: (window: WorkspaceWindow, view: WKWebView)?
            for candidate in targets {
                guard !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
                guard Self.isLocalVoicePTTEligible(candidate, services: self.services) else { continue }
                let view = candidate.webView
                let raw = try? await view.evaluateJavaScript(Self.voiceHUDStateJavaScript)
                guard !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
                // Revalidate exact webView identity and local eligibility after the async hop.
                guard candidate.webView === view, !candidate.closed, !candidate.retired,
                      Self.isLocalVoicePTTEligible(candidate, services: self.services) else { continue }
                let dict = raw as? [String: Any] ?? [:]
                let status = Self.normalizedVoiceHUDStatus(from: dict)
                if status == "connected" {
                    let micMode = dict["micMode"] as? String ?? "open_mic"
                    let replyMode = dict["replyMode"] as? String ?? "spoken"
                    let muted = dict["muted"] as? Bool ?? false
                    self.voiceHUDWindow = candidate
                    if micMode == "push_to_talk" {
                        // Fence against quick-tap release/cancel that arrived during the async probe.
                        guard self.voiceShortcutHeld else {
                            self.setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: false, talking: false))
                            self.startVoiceHUDPolling(for: candidate, expectedView: view,
                                                      generation: gen, startupDeadline: nil)
                            return
                        }
                        self.activeVoicePTTOwner = candidate
                        self.voiceShortcutPTTTalking = true
                        _ = try? await view.evaluateJavaScript(Self.voicePTTJavaScript(for: .begin))
                        guard !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
                        if !self.voiceShortcutHeld && self.voiceShortcutPTTTalking {
                            self.triggerVoiceShortcutRelease()
                        } else {
                            self.setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: false, talking: true))
                        }
                    } else {
                        if case .ready = self.voiceHUDState {
                            self.endActiveVoiceCall()
                            return
                        } else {
                            self.setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: muted, talking: !muted))
                        }
                    }
                    self.startVoiceHUDPolling(for: candidate, expectedView: view,
                                              generation: gen, startupDeadline: nil)
                    return
                }
                if status == "connecting" || status == "starting" {
                    self.voiceHUDWindow = candidate
                    self.endActiveVoiceCall()
                    return
                }
                if firstIdle == nil {
                    firstIdle = (window: candidate, view: view)
                }
            }

            // No active voice call in any local window: initiate voice on the frontmost eligible window.
            guard let primary = firstIdle,
                  primary.window.webView === primary.view,
                  !primary.window.closed, !primary.window.retired,
                  Self.isLocalVoicePTTEligible(primary.window, services: self.services) else {
                self.voiceShortcutHeld = false
                self.setVoiceHUDState(.notice("Open a local Amplifier window to start voice"))
                return
            }
            self.voiceHUDWindow = primary.window
            self.setVoiceHUDState(.starting)
            let outcome = (try? await primary.view.evaluateJavaScript(Self.voiceStartJavaScript)) as? String
            guard !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
            guard primary.window.webView === primary.view, !primary.window.closed, !primary.window.retired,
                  Self.isLocalVoicePTTEligible(primary.window, services: self.services) else {
                self.stopVoiceHUD()
                return
            }
            switch outcome {
            case "started", "clicked":
                self.startVoiceHUDPolling(for: primary.window, expectedView: primary.view,
                                          generation: gen, startupDeadline: Date().addingTimeInterval(20))
            case "draft_present":
                self.voiceShortcutHeld = false
                self.voiceHUDWindow = nil
                self.setVoiceHUDState(.notice("Send or clear your draft first to start voice"))
            case "busy":
                self.voiceShortcutHeld = false
                self.voiceHUDWindow = nil
                self.setVoiceHUDState(.notice("Wait for the current reply to finish before starting voice"))
            case "not_configured":
                self.voiceShortcutHeld = false
                self.voiceHUDWindow = nil
                self.setVoiceHUDState(.notice("Set up Voice in Amplifier Settings first"))
            case "unsupported_host":
                self.voiceShortcutHeld = false
                self.voiceHUDWindow = nil
                self.setVoiceHUDState(.notice("Update Amplifier to use the voice shortcut"))
            default:
                self.voiceShortcutHeld = false
                self.voiceHUDWindow = nil
                self.setVoiceHUDState(.notice("Voice unavailable — check Voice in Settings"))
            }
        }
        return true
    }

    public func triggerVoiceShortcutRelease() {
        voiceShortcutHeld = false
        guard voiceShortcutPTTTalking else { return }
        voiceShortcutPTTTalking = false
        guard let owner = activeVoicePTTOwner else { return }
        activeVoicePTTOwner = nil
        guard !owner.closed else { return }
        owner.webView.evaluateJavaScript(Self.voicePTTJavaScript(for: .commit), completionHandler: nil)
        if case .ready(let micMode, let replyMode, let muted, _) = voiceHUDState {
            setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: muted, talking: false))
        }
    }

    public func triggerVoiceShortcutCancel() {
        voiceShortcutHeld = false
        guard voiceShortcutPTTTalking else { return }
        voiceShortcutPTTTalking = false
        guard let owner = activeVoicePTTOwner else { return }
        activeVoicePTTOwner = nil
        guard !owner.closed else { return }
        owner.webView.evaluateJavaScript(Self.voicePTTJavaScript(for: .cancel), completionHandler: nil)
        if case .ready(let micMode, let replyMode, let muted, _) = voiceHUDState {
            setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: muted, talking: false))
        }
    }

    public func toggleVoicePillMic() {
        guard let owner = voiceHUDWindow, !owner.closed, !owner.retired,
              Self.isLocalVoicePTTEligible(owner, services: services) else { return }
        guard case .ready(let micMode, let replyMode, let muted, let talking) = voiceHUDState else { return }
        if micMode == "push_to_talk" {
            if talking {
                voiceShortcutPTTTalking = false
                activeVoicePTTOwner = nil
                owner.webView.evaluateJavaScript(Self.voicePTTJavaScript(for: .commit), completionHandler: nil)
                setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: false, talking: false))
            } else {
                activeVoicePTTOwner = owner
                voiceShortcutPTTTalking = true
                owner.webView.evaluateJavaScript(Self.voicePTTJavaScript(for: .begin), completionHandler: nil)
                setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: false, talking: true))
            }
        } else {
            owner.webView.evaluateJavaScript(Self.voiceToggleMuteJavaScript, completionHandler: nil)
            setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: !muted, talking: muted))
        }
    }

    public func toggleVoicePillReplyMode() {
        guard !removingSoftware, !clearingProfiles, !restarting else { return }
        guard let owner = voiceHUDWindow, !owner.closed, !owner.retired,
              Self.isLocalVoicePTTEligible(owner, services: services) else { return }
        guard case .ready(let micMode, let replyMode, let muted, let talking) = voiceHUDState else { return }
        let view = owner.webView
        let nextMode = (replyMode == "silent") ? "spoken" : "silent"
        voiceHUDGeneration += 1
        let gen = voiceHUDGeneration
        voiceHUDTask?.cancel()
        if nextMode == "silent" {
            // Immediate local HUD update matches immediate Web sink mute.
            setVoiceHUDState(.ready(micMode: micMode, replyMode: "silent", muted: muted, talking: talking))
        }
        voiceHUDTask = Task { @MainActor [weak self, weak owner, weak view] in
            guard let self, !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
            guard let owner, let view, owner.webView === view, !owner.closed, !owner.retired,
                  Self.isLocalVoicePTTEligible(owner, services: self.services) else {
                self.stopVoiceHUD()
                return
            }
            let applied = (try? await view.evaluateJavaScript(Self.voiceSetReplyModeJavaScript(mode: nextMode))) as? Bool ?? false
            guard !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
            guard owner.webView === view, !owner.closed, !owner.retired,
                  Self.isLocalVoicePTTEligible(owner, services: self.services) else {
                self.stopVoiceHUD()
                return
            }
            if case .ready(let curMic, let curReply, let curMuted, let curTalking) = self.voiceHUDState {
                if nextMode == "spoken" {
                    if applied && curReply != "spoken" {
                        self.setVoiceHUDState(.ready(micMode: curMic, replyMode: "spoken", muted: curMuted, talking: curTalking))
                    }
                } else if !applied && curReply == "silent" {
                    self.setVoiceHUDState(.ready(micMode: curMic, replyMode: replyMode, muted: curMuted, talking: curTalking))
                }
            }
            self.startVoiceHUDPolling(for: owner, expectedView: view, generation: gen, startupDeadline: nil)
        }
    }

    public func endActiveVoiceCall() {
        if voiceShortcutPTTTalking, let owner = activeVoicePTTOwner, !owner.closed {
            owner.webView.evaluateJavaScript(Self.voicePTTJavaScript(for: .cancel), completionHandler: nil)
        }
        activeVoicePTTOwner = nil
        voiceShortcutPTTTalking = false
        voiceShortcutHeld = false
        guard let owner = voiceHUDWindow, !owner.closed, !owner.retired,
              Self.isLocalVoicePTTEligible(owner, services: services) else {
            stopVoiceHUD()
            return
        }
        let view = owner.webView
        voiceHUDGeneration += 1
        let gen = voiceHUDGeneration
        voiceHUDTask?.cancel()
        voiceHUDTask = Task { @MainActor [weak self, weak owner, weak view] in
            guard let self, !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
            guard let owner, let view, owner.webView === view, !owner.closed, !owner.retired,
                  Self.isLocalVoicePTTEligible(owner, services: self.services) else {
                self.stopVoiceHUD()
                return
            }
            let ended = (try? await view.evaluateJavaScript(Self.voiceEndJavaScript)) as? Bool ?? false
            guard !Task.isCancelled, self.voiceHUDGeneration == gen else { return }
            if ended {
                self.stopVoiceHUD()
            } else {
                self.setVoiceHUDState(.notice("Could not end call — use End call in Amplifier"))
            }
        }
    }

    public func dismissVoiceHUD() {
        if case .starting = voiceHUDState {
            endActiveVoiceCall()
        } else {
            stopVoiceHUD()
        }
    }

    private func startVoiceHUDPolling(for window: WorkspaceWindow, expectedView: WKWebView,
                                      generation: UInt64, startupDeadline: Date?) {
        voiceHUDTask = Task { @MainActor [weak self, weak window, weak expectedView] in
            var deadline = startupDeadline
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(deadline != nil ? 250 : 500))
                // Superseded or canceled poll must exit silently without tearing down its replacement.
                guard let self, !Task.isCancelled, self.voiceHUDGeneration == generation else { return }
                guard let window, let expectedView,
                      window.webView === expectedView, !window.closed, !window.retired,
                      Self.isLocalVoicePTTEligible(window, services: self.services) else {
                    self.stopVoiceHUD()
                    return
                }
                let raw = try? await expectedView.evaluateJavaScript(Self.voiceHUDStateJavaScript)
                guard !Task.isCancelled, self.voiceHUDGeneration == generation else { return }
                guard window.webView === expectedView, !window.closed, !window.retired,
                      Self.isLocalVoicePTTEligible(window, services: self.services) else {
                    self.stopVoiceHUD()
                    return
                }
                let dict = raw as? [String: Any] ?? [:]
                let status = Self.normalizedVoiceHUDStatus(from: dict)
                let micMode = dict["micMode"] as? String ?? "open_mic"
                let replyMode = dict["replyMode"] as? String ?? "spoken"
                let pttTalking = dict["pttTalking"] as? Bool ?? false
                let muted = dict["muted"] as? Bool ?? false

                if status == "connected" {
                    let justConnected = (deadline != nil)
                    deadline = nil
                    if justConnected && self.voiceShortcutHeld && micMode == "push_to_talk" && !self.voiceShortcutPTTTalking {
                        self.activeVoicePTTOwner = window
                        self.voiceShortcutPTTTalking = true
                        _ = try? await expectedView.evaluateJavaScript(Self.voicePTTJavaScript(for: .begin))
                        guard !Task.isCancelled, self.voiceHUDGeneration == generation else { return }
                        if !self.voiceShortcutHeld && self.voiceShortcutPTTTalking {
                            self.triggerVoiceShortcutRelease()
                        } else {
                            self.setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: false, talking: true))
                        }
                    } else {
                        let talking = (micMode == "push_to_talk") ? (self.voiceShortcutPTTTalking || pttTalking) : !muted
                        self.setVoiceHUDState(.ready(micMode: micMode, replyMode: replyMode, muted: muted, talking: talking))
                    }
                } else if status == "connecting" || status == "starting" {
                    if let d = deadline, Date() > d {
                        self.voiceShortcutHeld = false
                        self.voiceHUDWindow = nil
                        self.setVoiceHUDState(.notice("Voice connection timed out"))
                        return
                    }
                    self.setVoiceHUDState(.starting)
                } else {
                    if let d = deadline {
                        if status == "error" {
                            self.voiceShortcutHeld = false
                            self.voiceHUDWindow = nil
                            self.setVoiceHUDState(.notice("Could not start voice — check Voice in Settings"))
                            return
                        }
                        if Date() > d {
                            self.voiceShortcutHeld = false
                            self.voiceHUDWindow = nil
                            self.setVoiceHUDState(.notice("Voice did not connect"))
                            return
                        }
                        continue
                    }
                    self.stopVoiceHUD()
                    return
                }
            }
        }
    }
    /// Probe registered local work pages frontmost-first and begin on just the first
    /// connected PTT call. Release fences pending probes and stays with that exact
    /// owner, even after focus/Settings/lifecycle admission changes. No focus is taken.
    @discardableResult
    public func dispatchVoicePTT(_ action: WorkspaceVoicePTTAction) -> Bool {
        switch action {
        case .begin:
            guard !removingSoftware, !clearingProfiles, !restarting else { return false }
            if activeVoicePTTOwner != nil || voicePTTProbeTask != nil { dispatchVoicePTT(.cancel) }
            let eligible = windows.filter { Self.isLocalVoicePTTEligible($0, services: services) }
            let ordered = NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
                .filter { candidate in eligible.contains { $0 === candidate } }
            let targets = ordered + eligible.filter { candidate in !ordered.contains { $0 === candidate } }
            guard !targets.isEmpty else { return false }
            voicePTTHoldGeneration += 1
            let gen = voicePTTHoldGeneration
            voicePTTProbeTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.voicePTTHoldGeneration == gen {
                        self.voicePTTProbeTask = nil; self.voicePTTProbeWindow = nil
                    }
                }
                for candidate in targets {
                    guard !Task.isCancelled, self.voicePTTHoldGeneration == gen else { return }
                    guard Self.isLocalVoicePTTEligible(candidate, services: self.services) else { continue }
                    let view = candidate.webView
                    self.voicePTTProbeWindow = candidate
                    let state = try? await view.evaluateJavaScript(Self.voicePTTStateJavaScript)
                    guard !Task.isCancelled, self.voicePTTHoldGeneration == gen else { return }
                    self.voicePTTProbeWindow = nil
                    guard candidate.webView === view,
                          Self.isLocalVoicePTTEligible(candidate, services: self.services),
                          let state = state as? [String: Any],
                          state["status"] as? String == "connected",
                          state["micMode"] as? String == "push_to_talk" else { continue }
                    self.activeVoicePTTOwner = candidate
                    view.evaluateJavaScript(Self.voicePTTJavaScript(for: .begin), completionHandler: nil)
                    return
                }
            }
            return true
        case .commit, .cancel:
            voicePTTHoldGeneration += 1
            voicePTTProbeTask?.cancel(); voicePTTProbeTask = nil; voicePTTProbeWindow = nil
            guard let owner = activeVoicePTTOwner else { return false }
            activeVoicePTTOwner = nil
            guard !owner.closed else { return false }
            owner.webView.evaluateJavaScript(Self.voicePTTJavaScript(for: action), completionHandler: nil)
            return true
        }
    }
    public func openBrowser() { front?.openBrowser(nil) }
    public func showComputers() {
        guard !removingSoftware, !restarting else { return }
        guard let front else { manageConnections?(); return }
        front.showComputers(anchor: WorkspaceChromeRect(x: 12, y: 0, width: 1, height: 1))
    }
    public func newWindow() {
        guard !removingSoftware, !restarting else { return }
        guard let front, let service = services.first(where: { front.destination.matches($0) }) else {
            manageConnections?(); return
        }
        open(service, newWindow: true)
    }
    /// Hand off to ordinary Installer before closing any workspace. A proven
    /// false open restores this same owner and its pages, not a new empty owner.
    /// No host lifecycle or profile deletion is part of this handoff.
    public func openSoftwareRemover(using open: () -> Bool) throws -> Bool {
        guard !removingSoftware, !clearingProfiles, !restarting else { throw RemovalError.removalInProgress }
        guard !windows.contains(where: \.hasActiveDownloads) else { throw RemovalError.downloadsInProgress }
        removingSoftware = true
        let accepted = open()
        removingSoftware = false
        guard accepted else { return false }
        // A native callback could have delivered an already pending download
        // while Launch Services ran. Keep the app alive in that case; its live
        // admission blocks removal, and the accepted open is never replayed.
        try closeForSoftwareRemoval()
        return true
    }
    /// The caller owns confirmation and unsent-draft preservation. This only
    /// closes this app's browser windows; it never stops a host or a download.
    /// Once admitted, no workspace can reopen on this owner, even after an error.
    public func closeForSoftwareRemoval() throws {
        guard !windows.contains(where: \.hasActiveDownloads) else { throw RemovalError.downloadsInProgress }
        guard !removingSoftware else { return }
        removingSoftware = true
        let closing = windows
        windows.removeAll(); services.removeAll()
        closing.forEach { $0.closeForSoftwareRemoval() }
        emptyWindow?.close(); emptyWindow?.window?.contentView = nil
        emptyWindow = nil; emptySettings = nil
    }
    /// Deletes named WebKit profiles for this app and account, including
    /// forgotten registrations. Default stores, external browsers, downloaded
    /// files and host data are outside this operation. Run inside the app's
    /// original bundle/account namespace, with other app instances excluded.
    public func clearNamedBrowserProfiles() async throws {
        guard !clearingProfiles else { throw RemovalError.removalInProgress }
        try Task.checkCancellation()
        try closeForSoftwareRemoval()
        clearingProfiles = true
        defer { clearingProfiles = false }
        let identifiers = await fetchProfileIdentifiers()
        guard identifiers.count <= Self.maximumProfilesForRemoval else { throw RemovalError.tooManyProfiles }
        for identifier in Set(identifiers).sorted(by: { $0.uuidString < $1.uuidString }) {
            try Task.checkCancellation()
            try await removeProfile(identifier)
        }
        try Task.checkCancellation()
        let remaining = await fetchProfileIdentifiers()
        try Task.checkCancellation()
        guard remaining.isEmpty else { throw RemovalError.profilesRemain }
    }
    /// A single finite preparation. Browser content stays in its existing owner.
    public func prepareRestart(defaults: UserDefaults) async -> WorkspaceRestartPreparation {
        guard !restarting, !removingSoftware, !clearingProfiles else {
            return .blocked(WorkspaceRestartRefusal(.nativeAction))
        }
        if let window = windows.first(where: \.hasActiveDownloads) {
            return restartRefusal(.downloads, window: window)
        }
        let request = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        restartRequest = request; restartDefaults = defaults; restartCommitted = false
        restartWindows = windows; restartPages = windows.flatMap(\.retainedPages)
        for window in restartWindows { window.freezeForRestart(true) }
        emptyWindow?.freeze(true)
        for page in restartPages {
            page.cancelChatLaunch()
            guard restartCurrent(request) else {
                await cancelRestart(); return .blocked(WorkspaceRestartRefusal(.changed))
            }
            let readiness = await page.restart.prepare(request, page: page)
            guard readiness == .ready else {
                let reason: WorkspaceRestartRefusal.Reason
                if case let .blocked(value)? = readiness { reason = .page(value) }
                else { reason = .unavailable }
                let result = restartRefusal(reason, page: page)
                await cancelRestart(); return result
            }
        }
        guard restartCurrent(request), restartPages.allSatisfy({ $0.restart.isReady(request) }) else {
            await cancelRestart(); return .blocked(WorkspaceRestartRefusal(.changed))
        }
        var states = restartWindows.map { $0.restartState() }
        if let window = emptyWindow?.window {
            let frame = window.frame
            states.append(WorkspaceWindowState(views: [], activeViewID: nil,
                x: frame.minX, y: frame.minY, width: frame.width, height: frame.height, settings: "computers"))
        }
        let state = WorkspaceRestartState(requestID: request, windows: states)
        do {
            guard state.matches(services) else { throw CompanionError.changedService }
            defaults.set(try JSONEncoder().encode(state), forKey: WorkspaceRestartState.defaultsKey)
            guard defaults.synchronize() else { throw CompanionError.uncertain }
            if readyToExit { return .ready }
            await cancelRestart(); return .blocked(WorkspaceRestartRefusal(.changed))
        } catch { await cancelRestart(); return .blocked(WorkspaceRestartRefusal(.unavailable)) }
    }
    private func restartRefusal(_ reason: WorkspaceRestartRefusal.Reason,
                                page: WorkspacePage? = nil, window: WorkspaceWindow? = nil) -> WorkspaceRestartPreparation {
        let owner = window ?? windows.first { candidate in candidate.retainedPages.contains { $0 === page } }
        guard let owner else { return .blocked(WorkspaceRestartRefusal(reason)) }
        let identifiesPage = page != nil
        let title = page.map { page in
            "Amplifier — " + (services.first { page.destination.matches($0) }?.displayName ?? page.destination.title)
        } ?? owner.window?.title
        return .blocked(WorkspaceRestartRefusal(reason, windowTitle: title, showWindow: { [weak self, weak owner, weak page] in
            guard let self, let owner, !self.restarting, self.windows.contains(where: { $0 === owner }) else { return }
            if identifiesPage {
                guard let page, !page.retired, owner.retainedPages.contains(where: { $0 === page }),
                      let service = self.services.first(where: { page.destination.matches($0) }) else { return }
                // Select the retained page through the ordinary window owner;
                // do not reload it, close its editor or change its registration.
                owner.select(service)
            }
            owner.show()
        }))
    }
    private func restartCurrent(_ request: String) -> Bool {
        !cancellingRestart && restartRequest == request && windows.map(ObjectIdentifier.init) == restartWindows.map(ObjectIdentifier.init)
            && !windows.contains(where: \.hasActiveDownloads)
            && windows.flatMap(\.retainedPages).map(ObjectIdentifier.init) == restartPages.map(ObjectIdentifier.init)
            && restartPages.allSatisfy { page in !page.retired && services.contains { page.destination.matches($0) } }
    }
    public var readyToExit: Bool {
        guard let request = restartRequest, restartCurrent(request),
              restartPages.allSatisfy({ $0.restart.isReady(request) }),
              let data = restartDefaults?.data(forKey: WorkspaceRestartState.defaultsKey),
              let state = try? JSONDecoder().decode(WorkspaceRestartState.self, from: data) else { return false }
        return state.requestID == request && state.matches(services)
    }
    public func commitRestart() -> Bool {
        guard readyToExit else { return false }
        restartCommitted = true; return true
    }
    public func cancelRestart() async {
        guard !restartCommitted, !cancellingRestart, let request = restartRequest else { return }
        // Invalidate admission before awaiting any renderer cancellation.
        cancellingRestart = true
        let pages = restartPages, captured = restartWindows
        restartPages = []; restartWindows = []
        for page in pages { await page.restart.cancel(page: page) }
        if let defaults = restartDefaults,
           let data = defaults.data(forKey: WorkspaceRestartState.defaultsKey),
           let state = try? JSONDecoder().decode(WorkspaceRestartState.self, from: data), state.requestID == request {
            defaults.removeObject(forKey: WorkspaceRestartState.defaultsKey)
        }
        restartDefaults = nil
        for window in captured { window.freezeForRestart(false) }
        emptyWindow?.freeze(false)
        restartRequest = nil; cancellingRestart = false
    }
    /// All view IDs currently owned by any work controller — including retired
    /// pages, `retiredDownloadPages`, and closed controllers still retained for
    /// an active download — so a second live document can never be created with
    /// an already-live view ID (e.g. after pause -> resume or mid-download close).
    public var activeViewIDs: Set<String> {
        Set(windows.filter { $0.purpose == .work }
            .flatMap(\.allOwnedViewIDs))
    }
    static func orderedBackToFront<T>(_ items: [T], frontToBackIndex: (T) -> Int?) -> [T] {
        items.enumerated().sorted { lhs, rhs in
            let li = frontToBackIndex(lhs.element) ?? Int.max
            let ri = frontToBackIndex(rhs.element) ?? Int.max
            return li != ri ? li > ri : lhs.offset < rhs.offset
        }.map(\.element)
    }
    /// Snapshots of open work windows in back-to-front z-order so restoring
    /// preserves the previously frontmost window on top. Windows absent from
    /// `NSApp.orderedWindows` (e.g. minimized or on another Space) are placed
    /// at the back rather than promoted to frontmost.
    public func openWorkSnapshots() -> [SavedWorkspaceWindow] {
        let open = windows.filter { !$0.closed && $0.purpose == .work }
        guard !open.isEmpty else { return [] }
        let orderedNSWindows = NSApp.orderedWindows
        let ordered = Self.orderedBackToFront(open) { candidate in
            candidate.window.flatMap { orderedNSWindows.firstIndex(of: $0) }
        }
        return ordered.compactMap { $0.historySnapshot() }
    }
    public func containsOpenView(for saved: SavedWorkspaceWindow) -> Bool {
        guard let targetID = saved.activeView?.id else { return false }
        return windows.contains { !$0.closed && $0.purpose == .work && $0.retainedPages.contains { !$0.retired && $0.restart.id == targetID } }
    }
    /// Reapplies a back-to-front stacking order across open work windows whose
    /// active view IDs match `activeViewIDs`, preserving relative z-order across
    /// asynchronous mixed local/remote restores.
    public func applyZOrder(activeViewIDs: [String]) {
        let matched: [WorkspaceWindow] = activeViewIDs.compactMap { targetID in
            windows.first { !$0.closed && $0.purpose == .work && $0.activeViewID == targetID }
        }
        guard !matched.isEmpty else { return }
        for controller in matched.dropLast() {
            controller.window?.orderFront(nil)
        }
        matched.last?.show()
    }
    /// Rehydrates a saved workspace window with its original view IDs and frame,
    /// focuses the existing live window if that view is already open, or refuses
    /// to duplicate a view still retained by a closed download controller.
    @discardableResult public func restore(_ saved: SavedWorkspaceWindow) -> Bool {
        guard !removingSoftware, !restarting else { return false }
        if let targetID = saved.activeView?.id,
           let existing = windows.first(where: { !$0.closed && $0.purpose == .work && $0.retainedPages.contains { !$0.retired && $0.restart.id == targetID } }) {
            if let page = existing.retainedPages.first(where: { $0.restart.id == targetID }),
               let service = services.first(where: { page.destination.matches($0) }) {
                existing.select(service)
            }
            existing.show()
            return true
        }
        guard let retained = saved.retained(in: services, excludingViewIDs: activeViewIDs),
              let first = retained.window.views.first,
              let destination = first.destination(in: services) else { return false }
        let controller = make(destination, reuseEmpty: windows.isEmpty, viewID: first.id)
        controller.restoreRestart(retained.window, services: services)
        controller.show()
        onWindowsChanged?()
        return true
    }
    /// App-only reopen never starts a host. Invalid registrations are omitted,
    /// and no retained view is retargeted to the currently preferred computer.
    public func restoreRestart(defaults: UserDefaults) throws -> Bool {
        guard let data = defaults.data(forKey: WorkspaceRestartState.defaultsKey) else { return false }
        defaults.removeObject(forKey: WorkspaceRestartState.defaultsKey)
        guard defaults.synchronize() else { throw CompanionError.uncertain }
        guard let state = try? JSONDecoder().decode(WorkspaceRestartState.self, from: data), state.valid else {
            openSettings(hostAvailable: false); return true
        }
        let retained = state.retained(in: services)
        // Restore the native-only window first so it cannot reuse a host window.
        for saved in retained.sorted(by: { $0.views.isEmpty && !$1.views.isEmpty }) {
            guard let first = saved.views.first, let destination = first.destination(in: services) else {
                openSettings(section: saved.settings.flatMap(WorkspaceSettingsSection.init(rawValue:)), hostAvailable: false)
                continue
            }
            let controller = make(destination, viewID: first.id)
            controller.restoreRestart(saved, services: services)
            controller.show()
        }
        if !state.windows.isEmpty && retained.isEmpty { openSettings(hostAvailable: false) }
        onWindowsChanged?()
        return true
    }
    private func make(_ destination: WorkspaceDestination, configuration: WKWebViewConfiguration? = nil, reuseEmpty: Bool = false, viewID: String? = nil) -> WorkspaceWindow {
        let reusable = reuseEmpty ? emptyWindow?.window : nil
        if reuseEmpty { emptyWindow?.window = nil; emptyWindow = nil; emptySettings = nil }
        let controller = WorkspaceWindow(destination: destination, configuration: configuration,
                                         window: reusable, makeLocalSettings: makeLocalSettings, viewID: viewID,
                                         webInspectorEnabled: webInspectorEnabled)
        controller.localMaintenance = { [weak self] service in self?.localMaintenance?(service) == true }
        controller.canClose = { [weak self] in self?.restarting != true || self?.restartCommitted == true }
        controller.onVoicePTTInvalidation = { [weak self, weak controller] in
            if let controller { self?.cancelVoicePTT(for: controller) }
        }
        controller.onStateChanged = { [weak self] in
            guard let self, !self.removingSoftware, !self.restarting else { return }
            self.onWindowsChanged?()
        }
        controller.onTitleChanged = { [weak self] viewID, rawTitle, serviceName in
            guard let self, !self.removingSoftware, !self.restarting else { return }
            self.onActiveTitleChanged?(viewID, rawTitle, serviceName)
        }
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let snapshot = (!self.removingSoftware && !self.restartCommitted) ? controller.historySnapshot() : nil
            if controller.hasActiveDownloads {
                controller.pendingClosedSnapshot = snapshot
                if !self.removingSoftware, !self.restartCommitted {
                    self.onWindowsChanged?()
                }
            } else {
                self.windows.removeAll { $0 === controller }
                if let snapshot {
                    self.onWindowClosed?(snapshot)
                } else if !self.removingSoftware, !self.restartCommitted {
                    self.onWindowsChanged?()
                }
            }
        }
        controller.onDownloadsChanged = { [weak self, weak controller] in
            guard let self, let controller, controller.closed, !controller.hasActiveDownloads else { return }
            self.windows.removeAll { $0 === controller }
            let pending = controller.pendingClosedSnapshot
            controller.pendingClosedSnapshot = nil
            if !self.removingSoftware, !self.restartCommitted,
               let pending,
               let validated = pending.pruned(against: self.services) {
                self.onWindowClosed?(validated)
            }
        }
        controller.onManage = { [weak self] in self?.manageConnections?() }
        controller.onPopup = { [weak self] target, configuration, url in
            guard let self, !self.removingSoftware, !self.restarting, self.services.contains(where: { target.matches($0) }), target.contains(url) else { return nil }
            let next = self.make(target, configuration: configuration); next.show(); self.onWindowsChanged?(); return next.webView
        }
        windows.append(controller); controller.update(services); return controller
    }
}

/// Each window retains its own pages while switching computers. A page's
/// destination and delegates never change, including callbacks after a switch.
@MainActor final class WorkspaceWindow: NSWindowController, NSWindowDelegate {
    enum Purpose: Equatable { case work, reset }
    private var pages: [String: WorkspacePage] = [:]
    private var retiredDownloadPages: [WorkspacePage] = []
    private var active: WorkspacePage
    private var webInspectorEnabled: Bool
    private(set) var closed = false
    var purpose = Purpose.work
    var destination: WorkspaceDestination { active.destination }
    var webView: WKWebView { active.webView }
    var retired: Bool { active.retired }
    var displayTitle: String { registrations.first(where: { destination.matches($0) })?.displayName ?? destination.title }
    let computerMenu = NSMenu(title: "Computers")
    private let dragView = WorkspaceDragView()
    let focusLoop = WorkspaceFocusLoopView(frame: .zero)
    private(set) var chromeIntegrated = false
    private let notice = NSTextField(wrappingLabelWithString: "")
    private var registrations: [RegisteredService] = []
    private var hasRegistrations = false
    private var webConstraints: [NSLayoutConstraint] = []
    private var webTop: NSLayoutConstraint?
    private let makeLocalSettings: ((NSWindow) -> WorkspaceLocalSettings)?
    private var localSettings: WorkspaceLocalSettings?
    private var settingsView: NSView?
    private var settingsConstraints: [NSLayoutConstraint] = []
    private(set) var settingsPresentation = WorkspaceSettingsPresentation.hidden
    private(set) var nativeSettingsVisible = false
    private var settingsRequested = false
    private var localSection: WorkspaceSettingsSection?
    private var lastSettingsLayout: String?
    var onClose: (() -> Void)?
    var onStateChanged: (() -> Void)?
    var onTitleChanged: ((String, String?, String) -> Void)?
    var onVoicePTTInvalidation: (() -> Void)?
    var onDownloadsChanged: (() -> Void)?
    var onManage: (() -> Void)?
    var onPopup: ((WorkspaceDestination, WKWebViewConfiguration, URL) -> WKWebView?)?
    var localMaintenance: ((RegisteredService) -> Bool)?
    var canClose: (() -> Bool)?
    private var titleObservation: NSKeyValueObservation?
    var pendingClosedSnapshot: SavedWorkspaceWindow?
    private var restartShield: RestartInputShield?
    private weak var previousResponder: NSResponder?
    var activeViewID: String { active.restart.id }
    var retainedPages: [WorkspacePage] { pages.values.sorted { $0.restart.id < $1.restart.id } }
    var allOwnedViewIDs: [String] {
        (Array(pages.values) + retiredDownloadPages).map(\.restart.id)
    }
    var hasLocalMaintenance: Bool {
        guard let service = registrations.first(where: { destination.matches($0) }) else { return false }
        return localMaintenance?(service) == true
    }
    func freezeForRestart(_ frozen: Bool) {
        if frozen, let window, let content = window.contentView, restartShield == nil {
            previousResponder = window.firstResponder
            let shield = RestartInputShield(frame: content.bounds); shield.autoresizingMask = [.width, .height]
            content.addSubview(shield, positioned: .above, relativeTo: nil)
            restartShield = shield; window.makeFirstResponder(shield)
        } else if !frozen {
            restartShield?.removeFromSuperview(); restartShield = nil
            if let previousResponder { window?.makeFirstResponder(previousResponder) }
            previousResponder = nil
        }
    }
    func restartState() -> WorkspaceWindowState {
        let frame = window?.frame ?? NSRect(x: 0, y: 0, width: 1160, height: 800)
        return WorkspaceWindowState(views: retainedPages.map { WorkspaceViewState(id: $0.restart.id, destination: $0.destination) },
            activeViewID: active.restart.id, x: frame.minX, y: frame.minY, width: frame.width, height: frame.height,
            reset: purpose == .reset, settings: nativeSettingsVisible ? localSection?.rawValue : nil)
    }
    func historySnapshot() -> SavedWorkspaceWindow? {
        guard purpose == .work, !active.retired else { return nil }
        let livePages = retainedPages.filter { !$0.retired }
        guard !livePages.isEmpty else { return nil }
        let frame = window?.frame ?? NSRect(x: 0, y: 0, width: 1160, height: 800)
        let state = WorkspaceWindowState(
            views: livePages.map { WorkspaceViewState(id: $0.restart.id, destination: $0.destination) },
            activeViewID: active.restart.id,
            x: frame.minX, y: frame.minY, width: frame.width, height: frame.height,
            reset: false, settings: nil
        )
        let saved = SavedWorkspaceWindow(window: state)
        return saved.valid ? saved : nil
    }
    static func clampedFrame(_ desired: NSRect, screens: [NSRect], fallback: NSRect?) -> NSRect? {
        let bestScreen = screens.compactMap { rect -> (NSRect, CGFloat)? in
            let overlap = rect.intersection(desired)
            guard !overlap.isNull, !overlap.isEmpty else { return nil }
            return (rect, overlap.width * overlap.height)
        }.max(by: { $0.1 < $1.1 })?.0 ?? fallback ?? screens.first
        guard let visible = bestScreen else { return nil }
        let width = min(desired.width, visible.width)
        let height = min(desired.height, visible.height)
        return NSRect(
            x: min(max(desired.minX, visible.minX), visible.maxX - width),
            y: min(max(desired.minY, visible.minY), visible.maxY - height),
            width: width,
            height: height
        )
    }
    func restoreRestart(_ state: WorkspaceWindowState, services: [RegisteredService]) {
        onVoicePTTInvalidation?()
        purpose = state.reset ? .reset : .work
        for saved in state.views where !pages.values.contains(where: { $0.restart.id == saved.id }) {
            guard let destination = saved.destination(in: services) else { continue }
            let page = WorkspacePage(destination: destination, settingsSupported: makeLocalSettings != nil, viewID: saved.id,
                                     webInspectorEnabled: webInspectorEnabled)
            page.owner = self; pages[destination.profileKey] = page
        }
        let old = active
        if let current = pages.values.first(where: { $0.restart.id == state.activeViewID }) { active = current }
        if old !== active { NSLayoutConstraint.deactivate(webConstraints); webTop?.isActive = false; old.webView.removeFromSuperview(); attachPage(); refresh() }
        for page in retainedPages {
            var url = page.destination.url
            if state.reset { var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!; parts.query = "settings=reset"; url = parts.url! }
            page.webView.load(URLRequest(url: url))
        }
        if let section = state.settings.flatMap(WorkspaceSettingsSection.init(rawValue:)) { showNativeSettings(section) }
        else if state.activeViewID == nil { showNativeSettings(.computers) }
        let desired = NSRect(x: state.x, y: state.y, width: state.width, height: state.height)
        if let clamped = Self.clampedFrame(
            desired,
            screens: NSScreen.screens.map(\.visibleFrame),
            fallback: window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        ) {
            window?.setFrame(clamped, display: true)
        }
    }

    static func profileIdentifier(_ destination: WorkspaceDestination) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(destination.profileKey.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50; bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
    init(destination: WorkspaceDestination, configuration: WKWebViewConfiguration? = nil,
         window suppliedWindow: NSWindow? = nil, makeLocalSettings: ((NSWindow) -> WorkspaceLocalSettings)? = nil, viewID: String? = nil,
         webInspectorEnabled: Bool = false) {
        self.makeLocalSettings = makeLocalSettings
        self.webInspectorEnabled = webInspectorEnabled
        active = WorkspacePage(destination: destination, configuration: configuration, settingsSupported: makeLocalSettings != nil, viewID: viewID,
                               webInspectorEnabled: webInspectorEnabled)
        let window = suppliedWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window); active.owner = self; pages[destination.profileKey] = active
        window.title = "Amplifier — " + destination.title; window.minSize = NSSize(width: 620, height: 440)
        window.isReleasedWhenClosed = false; window.delegate = self; window.center(); window.tabbingMode = .disallowed
        computerMenu.autoenablesItems = false
        notice.textColor = .labelColor; notice.isHidden = true; notice.setAccessibilityIdentifier("workspaceNotice")
        let content = NSView(); window.contentView = content
        notice.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(notice)
        NSLayoutConstraint.activate([
            notice.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            notice.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            notice.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12)
        ])
        attachPage()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func setWebInspectorEnabled(_ enabled: Bool) {
        webInspectorEnabled = enabled
        pages.values.forEach { $0.webView.isInspectable = enabled }
        retiredDownloadPages.forEach { $0.webView.isInspectable = enabled }
    }
    var hasActiveDownloads: Bool {
        pages.values.contains(where: \.hasActiveDownloads) || retiredDownloadPages.contains(where: \.hasActiveDownloads)
    }
    func downloadsChanged() {
        retiredDownloadPages.removeAll { !$0.hasActiveDownloads }
        onDownloadsChanged?()
    }
    func closeForSoftwareRemoval() {
        onVoicePTTInvalidation?()
        titleObservation = nil
        pendingClosedSnapshot = nil
        onClose = nil; onStateChanged = nil; onTitleChanged = nil; onDownloadsChanged = nil; onManage = nil; onPopup = nil
        pages.values.forEach { $0.closeForSoftwareRemoval() }
        retiredDownloadPages.forEach { $0.closeForSoftwareRemoval() }
        localSettings = nil; settingsView = nil
        close(); window?.delegate = nil; window?.contentView = nil; window = nil
        pages.removeAll(); retiredDownloadPages.removeAll()
    }
    func show() {
        closed = false
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func openChat(_ url: URL) {
        guard purpose == .work else { return }
        if nativeSettingsVisible { clearSettingsPresentation(); active.chrome.activate() }
        active.openChat(url)
    }
    func openSettings(_ section: WorkspaceSettingsSection?) {
        guard purpose == .work else { return }
        settingsRequested = true
        _ = prepareSettings()
        if active.retired || !active.status.isEmpty { showNativeSettings(section); return }
        // An injected script is not a client layout. Keep local Settings usable
        // until this document has actually supplied its native presentation.
        if !chromeIntegrated {
            showNativeSettings(section)
            active.chrome.activate()
        }
        let target = destination.settings(section)
        if webView.url == nil { webView.load(URLRequest(url: target)) }
        else { active.openChat(target) }
    }
    private func prepareSettings() -> Bool {
        guard let window, let makeLocalSettings else { return false }
        if localSettings == nil {
            let content = makeLocalSettings(window); localSettings = content
            let view = content.view; view.isHidden = true; view.translatesAutoresizingMaskIntoConstraints = false
            window.contentView?.addSubview(view); settingsView = view
            content.observe { [weak self] in
                guard let self, !self.nativeSettingsVisible, self.accepts(self.active), let settings = self.localSettings else { return }
                self.active.settingsBridge?.publish(settings.read(self.registrations.first { self.destination.matches($0) }))
            }
        }
        return true
    }
    func readSettings(for page: WorkspacePage) throws -> [String: Any] {
        guard accepts(page), purpose == .work, !nativeSettingsVisible, page.status.isEmpty,
              let service = registrations.first(where: { page.destination.matches($0) }),
              prepareSettings(), let localSettings else { throw SettingsAccess.unavailable }
        return localSettings.read(service)
    }
    func performSettings(for page: WorkspacePage, action: String, arguments: [String: Any]) throws -> [String: Any] {
        guard case .group = settingsPresentation else { throw SettingsAccess.unavailable }
        _ = try readSettings(for: page)
        guard let localSettings else { throw SettingsAccess.unavailable }
        return try localSettings.perform(action, arguments)
    }
    private enum SettingsAccess: Error, LocalizedError {
        case unavailable
        var errorDescription: String? { "Open Settings for this computer to continue." }
    }
    func showNativeSettings(_ section: WorkspaceSettingsSection? = nil) {
        guard prepareSettings() else { return }
        // Retain the document and drafts, but suspend its presentation while
        // native Settings owns the window. An old layout cannot reveal it.
        active.chrome.deactivate(); fallbackChrome()
        settingsRequested = true; nativeSettingsVisible = true
        if let section { localSection = section }
        layoutSettings()
        localSettings?.present(localSection, registrations.first { destination.matches($0) }, true)
    }
    func presentSettings(_ presentation: WorkspaceSettingsPresentation) {
        guard purpose == .work, !active.retired, active.status.isEmpty else { return }
        guard settingsPresentation != presentation || nativeSettingsVisible else { return }
        settingsPresentation = presentation; nativeSettingsVisible = false
        switch presentation {
        case .hidden: settingsRequested = false
        case .index: settingsRequested = true
        case .group(let section):
            settingsRequested = true; localSection = section
            guard prepareSettings() else { return }
            localSettings?.present(section, registrations.first { destination.matches($0) }, false)
        }
        layoutSettings()
    }
    func clearSettingsPresentation() {
        settingsPresentation = .hidden; nativeSettingsVisible = false
        layoutSettings()
    }
    private func layoutSettings() {
        guard let content = window?.contentView else { return }
        let visible = localSettings != nil && nativeSettingsVisible
        settingsView?.isHidden = !visible
        webView.isHidden = active.retired || visible
        let key = "\(visible)"
        guard lastSettingsLayout != key else { return }
        lastSettingsLayout = key
        NSLayoutConstraint.deactivate(webConstraints + settingsConstraints)
        webConstraints = [webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor)]
        settingsConstraints = []
        if let settingsView {
            settingsConstraints = [settingsView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                settingsView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                settingsView.topAnchor.constraint(equalTo: content.topAnchor),
                settingsView.bottomAnchor.constraint(equalTo: content.bottomAnchor)]
        }
        NSLayoutConstraint.activate(webConstraints + settingsConstraints)
        content.layoutSubtreeIfNeeded(); active.chrome.updateGeometry()
    }
    func contains(_ target: WorkspaceDestination, url: URL?) -> Bool {
        guard !closed, let page = pages[target.profileKey], !page.retired else { return false }
        return url == nil || page.webView.url == url
    }
    func update(_ services: [RegisteredService]) {
        guard !hasRegistrations || registrations != services else { return }
        let previousTitle = displayTitle
        registrations = services; hasRegistrations = true
        for page in pages.values { page.validate(services.first { $0.id == page.destination.serviceID }) }
        computerMenu.removeAllItems()
        let names = Dictionary(grouping: services, by: \.displayName)
        for service in services {
            let title = names[service.displayName]!.count > 1
                ? service.displayName + " — " + service.address : service.displayName
            let item = NSMenuItem(title: title, action: #selector(selectComputer(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = service.id; item.isEnabled = !service.paused
            // Labels never stand in for registration identity.
            computerMenu.addItem(item)
        }
        computerMenu.addItem(.separator())
        let manage = NSMenuItem(title: "Manage Computers…", action: #selector(manageComputers(_:)), keyEquivalent: "")
        manage.target = self; computerMenu.addItem(manage)
        refresh()
        if previousTitle != displayTitle { active.chrome.updateGeometry(force: true) }
    }
    func select(_ service: RegisteredService) {
        guard restartShield == nil, registrations.contains(service), let target = try? WorkspaceDestination(service: service) else { return }
        if target.profileKey == destination.profileKey {
            if nativeSettingsVisible { clearSettingsPresentation(); active.chrome.activate() }
            refresh(); return
        }
        let previous = active
        onVoicePTTInvalidation?()
        previous.cancelChatLaunch()
        settingsRequested = false; clearSettingsPresentation()
        previous.chrome.deactivate(); fallbackChrome()
        if let saved = pages[target.profileKey], !saved.retired { active = saved }
        else {
            if let replaced = pages[target.profileKey], replaced.hasActiveDownloads {
                retiredDownloadPages.append(replaced)
            }
            active = WorkspacePage(destination: target, settingsSupported: makeLocalSettings != nil,
                                   webInspectorEnabled: webInspectorEnabled); active.owner = self
            pages[target.profileKey] = active; active.webView.load(URLRequest(url: target.url))
        }
        NSLayoutConstraint.deactivate(webConstraints); webTop?.isActive = false; previous.webView.removeFromSuperview()
        lastSettingsLayout = nil
        attachPage(); refresh(); active.chrome.activate(); window?.makeFirstResponder(webView)
        onStateChanged?()
    }
    private func attachPage() {
        guard let content = window?.contentView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(webView, positioned: .below, relativeTo: notice)
        attachFocusLoop(to: content)
        webConstraints = [webView.leadingAnchor.constraint(equalTo: content.leadingAnchor), webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor)]
        NSLayoutConstraint.activate(webConstraints)
        layoutNotice(); layoutSettings()
        dragView.removeFromSuperview(); dragView.frame = content.bounds
        dragView.autoresizingMask = [.width, .height]; content.addSubview(dragView)
        content.layoutSubtreeIfNeeded()
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.closed, self.purpose == .work, !self.active.retired else { return }
                self.onTitleChanged?(self.active.restart.id, self.active.webView.title, self.displayTitle)
            }
        }
    }
    /// Tab past either end of a page gives focus to the window. Without another
    /// key view, WebKit gets it back without choosing an element, so the page
    /// sits on its body until a second Tab. One shared view sends it around.
    private func attachFocusLoop(to content: NSView) {
        if let previous = focusLoop.page, previous !== webView { previous.nextKeyView = nil }
        if focusLoop.superview !== content { content.addSubview(focusLoop) }
        focusLoop.page = webView
        webView.nextKeyView = focusLoop; focusLoop.nextKeyView = webView
    }
    func accepts(_ page: WorkspacePage) -> Bool { !closed && page === active && !page.retired }
    func invalidateVoicePTT(for page: WorkspacePage) {
        if page === active { onVoicePTTInvalidation?() }
    }
    func refresh() {
        window?.title = "Amplifier — " + displayTitle
        for item in computerMenu.items { item.state = item.representedObject as? String == destination.serviceID ? .on : .off }
        webView.isHidden = active.retired || nativeSettingsVisible
        let hadNotice = !notice.isHidden
        notice.stringValue = active.status; notice.isHidden = active.status.isEmpty
        if active.retired || !active.status.isEmpty { active.chrome.deactivate(); fallbackChrome() }
        layoutNotice()
        if settingsRequested && (active.retired || !active.status.isEmpty) { showNativeSettings() }
        if hadNotice && notice.isHidden && !nativeSettingsVisible { active.chrome.activate() }
    }
    private func layoutNotice() {
        guard let content = window?.contentView else { return }
        webTop?.isActive = false
        webTop = active.status.isEmpty
            ? webView.topAnchor.constraint(equalTo: content.topAnchor)
            : webView.topAnchor.constraint(equalTo: notice.bottomAnchor, constant: 12)
        webTop?.isActive = true
        content.layoutSubtreeIfNeeded()
    }
    @objc private func selectComputer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let service = registrations.first(where: { $0.id == id }) else { return }
        select(service)
    }
    @objc func manageComputers(_ sender: Any?) { onManage?() }
    func showComputers(anchor: WorkspaceChromeRect) {
        guard let window, window.isKeyWindow, !active.retired else { return }
        computerMenu.popUp(positioning: nil, at: computerMenuPoint(anchor: anchor), in: webView)
    }
    func computerMenuPoint(anchor: WorkspaceChromeRect) -> NSPoint {
        let scale = webView.pageZoom
        let bottom = (anchor.y + anchor.height) * scale
        let bounds = webView.bounds
        // CSS anchors start at the viewport's top. NSMenu expects this view's
        // coordinates; WebKit is flipped, so subtracting again mirrors the menu.
        return NSPoint(x: bounds.minX + anchor.x * scale,
                       y: webView.isFlipped ? bounds.minY + bottom : bounds.maxY - bottom)
    }
    func chromeGeometry() -> WorkspaceChromeGeometry? {
        guard let window, webView.bounds.width > 0, webView.bounds.height > 0 else { return nil }
        let scale = webView.pageZoom
        let viewport = WorkspaceChromeRect(x: 0, y: 0, width: floor(webView.bounds.width / scale), height: floor(webView.bounds.height / scale))
        var title: WorkspaceChromeRect?
        if !window.styleMask.contains(.fullScreen) {
            let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
            let end = buttons.map { webView.convert($0.bounds, from: $0).maxX }.max() ?? 68
            let left = max(80, end + 12) / scale
            let frames = buttons.map { window.convertToScreen($0.convert($0.bounds, to: nil)) }
            if let top = frames.map(\.maxY).max(), let bottom = frames.map(\.minY).min() {
                // The window top stays stable before and after extending WebKit
                // under the titlebar. Its initial viewport starts below the buttons.
                let height = 2 * (window.frame.maxY - (top + bottom) / 2) / scale
                if left < viewport.width, height.isFinite, height > 0 {
                    title = WorkspaceChromeRect(x: left, y: 0, width: viewport.width - left,
                                                height: min(height, viewport.height))
                }
            }
        }
        return WorkspaceChromeGeometry(viewport: viewport, title: title, scale: scale)
    }
    func clearDragRegions() { dragView.regions = [] }
    func fallbackChrome() {
        clearSettingsPresentation(); clearDragRegions()
        guard let window else { return }
        let wasIntegrated = chromeIntegrated; chromeIntegrated = false
        window.styleMask.remove(.fullSizeContentView)
        window.titleVisibility = .visible; window.titlebarAppearsTransparent = false
        window.appearance = nil; window.backgroundColor = .windowBackgroundColor
        window.contentView?.layoutSubtreeIfNeeded()
        if wasIntegrated { active.chrome.updateGeometry(force: true) }
    }
    func integrateChrome(regions: [WorkspaceChromeRect], background: String?) {
        // A layout reply already in flight must not put the native notice back
        // beneath transparent window controls. Keep its own readable content row.
        guard let window, !active.retired, active.status.isEmpty else { return }
        if !chromeIntegrated {
            chromeIntegrated = true; window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
            window.contentView?.layoutSubtreeIfNeeded()
            // Extending beneath the titlebar changes the viewport. Ask the
            // document for new rectangles before intercepting any input there.
            active.chrome.updateGeometry(force: true)
            return
        }
        if let background, let rgb = UInt32(background.dropFirst(), radix: 16) {
            let r = Double((rgb >> 16) & 255) / 255, g = Double((rgb >> 8) & 255) / 255, b = Double(rgb & 255) / 255
            window.backgroundColor = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
            window.appearance = NSAppearance(named: (0.2126 * r + 0.7152 * g + 0.0722 * b) < 0.45 ? .darkAqua : .aqua)
        } else { window.appearance = nil; window.backgroundColor = .windowBackgroundColor }
        let scale = webView.pageZoom
        dragView.regions = regions.map { NSRect(x: $0.x * scale, y: $0.y * scale, width: $0.width * scale, height: $0.height * scale) }
    }
    @objc func openBrowser(_ sender: Any?) {
        guard !active.retired else { return }
        NSWorkspace.shared.open(webView.url.flatMap { destination.contains($0) ? $0 : nil } ?? destination.url)
    }
    @objc func goBack() { if !active.retired { webView.goBack() } }
    @objc func goForward() { if !active.retired { webView.goForward() } }
    @objc func reloadPage(_ sender: Any?) {
        if !active.retired { onVoicePTTInvalidation?(); webView.reload() }
    }
    @objc func zoomIn(_ sender: Any?) { webView.pageZoom = min(3, webView.pageZoom + 0.1); active.chrome.updateGeometry() }
    @objc func zoomOut(_ sender: Any?) { webView.pageZoom = max(0.5, webView.pageZoom - 0.1); active.chrome.updateGeometry() }
    @objc func actualSize(_ sender: Any?) { webView.pageZoom = 1; active.chrome.updateGeometry() }
    func windowDidResize(_ notification: Notification) { layoutSettings(); active.chrome.updateGeometry() }
    func windowDidMove(_ notification: Notification) { onStateChanged?() }
    func windowDidEndLiveResize(_ notification: Notification) { onStateChanged?() }
    func windowDidEnterFullScreen(_ notification: Notification) { active.chrome.updateGeometry() }
    func windowDidExitFullScreen(_ notification: Notification) { active.chrome.updateGeometry() }
    func windowWillClose(_ notification: Notification) {
        onVoicePTTInvalidation?()
        if purpose == .work, !active.retired {
            onTitleChanged?(active.restart.id, active.webView.title, displayTitle)
        }
        titleObservation = nil
        closed = true; clearSettingsPresentation(); active.cancelChatLaunch(); active.chrome.deactivate(); onClose?()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { canClose?() ?? true }
}

@MainActor private final class RestartInputShield: NSView {
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func keyDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// Invisible key view that immediately passes keyboard focus on, in the same
/// direction, so WebKit selects the first or last element of the page.
@MainActor final class WorkspaceFocusLoopView: NSView {
    weak var page: NSView?
    private var looping = false
    override init(frame: NSRect) { super.init(frame: frame); setAccessibilityElement(false) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    // Stay out of the way while native Settings or a retired page hides WebKit.
    override var acceptsFirstResponder: Bool { page?.isHiddenOrHasHiddenAncestor == false }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool {
        guard !looping, let window else { return true }
        looping = true; defer { looping = false }
        if window.keyViewSelectionDirection == .selectingPrevious { window.selectKeyView(preceding: self) }
        else { window.selectKeyView(following: self) }
        return true
    }
}

@MainActor private final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private var shield: RestartInputShield?
    private weak var responder: NSResponder?
    override init(window: NSWindow?) { super.init(window: window); window?.delegate = self }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    func windowShouldClose(_ sender: NSWindow) -> Bool { shield == nil }
    func freeze(_ frozen: Bool) {
        if frozen, shield == nil, let window, let content = window.contentView {
            responder = window.firstResponder
            let view = RestartInputShield(frame: content.bounds); view.autoresizingMask = [.width, .height]
            content.addSubview(view, positioned: .above, relativeTo: nil); shield = view
            window.makeFirstResponder(view)
        } else if !frozen {
            shield?.removeFromSuperview(); shield = nil
            if let responder { window?.makeFirstResponder(responder) }
            responder = nil
        }
    }
}

@MainActor final class WorkspacePage: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let destination: WorkspaceDestination
    let webView: WKWebView
    let chrome: WorkspaceChrome
    let restart: WorkspaceViewRestart
    private(set) var settingsBridge: WorkspaceSettingsBridge?
    weak var owner: WorkspaceWindow?
    private(set) var retired = false
    private(set) var status = ""
    private var downloads: [WKDownload] = []
    private var pendingDownloads = 0
    // This holds only an explicit native URL until the document's LaunchQueue
    // consumer receives it. The shared client owns navigation and its result.
    private var chatLaunch: (revision: Int, url: URL, offered: Bool)?
    private var chatRevision = 0
    private var chatDocument: String?
    private var documentRevision = 0
    private var committedURL: URL?
    private static let chatLaunchFailure = "Couldn't open that page. Try the link or Settings command again."
    // A retry may replace its preceding download error, never a later page or
    // download outcome. These witnesses live only with the current WebKit page.
    private var downloadFailure: UUID?
    private var replacedDownloadFailures: [ObjectIdentifier: UUID] = [:]
    var activeWindow: NSWindow? { owner?.accepts(self) == true ? owner?.window : nil }
    var hasActiveDownloads: Bool { !downloads.isEmpty || pendingDownloads != 0 }
    func expectDownload() { pendingDownloads += 1 }
    func closeForSoftwareRemoval() {
        // The owner checks every page before closing any of them. Do not cancel
        // downloads here: an admitted transition without its callback is busy.
        owner?.invalidateVoicePTT(for: self)
        cancelChatLaunch(); retired = true; owner = nil; chrome.page = nil
        webView.stopLoading(); webView.navigationDelegate = nil; webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
        replacedDownloadFailures.removeAll(); downloadFailure = nil
    }
    init(destination: WorkspaceDestination, configuration supplied: WKWebViewConfiguration? = nil, settingsSupported: Bool = false, viewID: String? = nil, webInspectorEnabled: Bool = false) {
        self.destination = destination
        restart = viewID.map(WorkspaceViewRestart.init(id:)) ?? WorkspaceViewRestart()
        chrome = WorkspaceChrome(origin: destination.url, settingsSupported: settingsSupported)
        let configuration = supplied ?? WKWebViewConfiguration()
        configuration.preferences.tabFocusesLinks = true
        if supplied == nil { configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: WorkspaceWindow.profileIdentifier(destination)) }
        chrome.install(in: configuration)
        configuration.userContentController.addUserScript(WorkspaceLaunch.script(origin: destination.url))
        restart.install(in: configuration, destination: destination)
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isInspectable = webInspectorEnabled
        super.init(); chrome.page = self; webView.navigationDelegate = self; webView.uiDelegate = self
        if settingsSupported {
            let bridge = WorkspaceSettingsBridge(documentURL: destination.url,
                read: { [weak self] in
                    guard let self, let owner = self.owner else { throw NSError(domain: "Settings", code: 1) }
                    return try owner.readSettings(for: self)
                }, perform: { [weak self] action, arguments in
                    guard let self, let owner = self.owner else { throw NSError(domain: "Settings", code: 1) }
                    return try owner.performSettings(for: self, action: action, arguments: arguments)
                })
            bridge.webView = webView
            bridge.documentRevision = { [weak self] in self?.documentRevision ?? -1 }
            bridge.isCurrent = { [weak self] in
                guard let self else { return false }
                return self.owner?.accepts(self) == true && self.owner?.nativeSettingsVisible == false
            }
            bridge.install(in: webView.configuration); settingsBridge = bridge
        }
        webView.allowsBackForwardNavigationGestures = true
        webView.setAccessibilityLabel("Amplifier workspace on " + destination.title)
    }
    func validate(_ service: RegisteredService?) {
        guard !retired, !destination.matches(service) else { return }
        owner?.invalidateVoicePTT(for: self)
        cancelChatLaunch(); restart.invalidate()
        chrome.invalidate(); retired = true; webView.stopLoading()
        message("This connection changed. Open Computers in Settings to reconnect. Your other pages are unchanged.")
    }
    func message(_ text: String) {
        status = text; downloadFailure = nil
        if owner?.accepts(self) == true || retired { owner?.refresh() }
    }
    func openChat(_ url: URL) {
        guard activeWindow != nil, destination.contains(url) else { return }
        if status == Self.chatLaunchFailure { message("") }
        chatRevision += 1; chatLaunch = (chatRevision, url, false)
        if chatDocument != nil { deliverChatLaunch() }
        else if !webView.isLoading { bindChatDocument() }
    }
    func cancelChatLaunch() {
        chatRevision += 1; chatLaunch = nil
        guard let document = chatDocument else { return }
        webView.callAsyncJavaScript("window.__amplifierWorkspaceLaunch?.cancel(documentID, revision)",
            arguments: ["documentID": document, "revision": chatRevision], in: nil, in: .page,
            completionHandler: nil)
    }
    private func bindChatDocument() {
        // Sign-in has no app consumer. Keep a never-offered link for the normal
        // /login → / transition rather than losing it in that old document.
        guard let url = webView.url, destination.contains(url), ["", "/"].contains(url.path) else { return }
        let expected = documentRevision
        webView.evaluateJavaScript("window.__amplifierWorkspaceLaunch?.documentID", in: nil, in: .page) { [weak self] result in
            guard let self, !self.retired, self.documentRevision == expected else { return }
            guard case .success(let raw) = result, let document = raw as? String, !document.isEmpty else {
                if self.chatLaunch != nil { self.chatLaunchFailed() }
                return
            }
            self.chatDocument = document; self.deliverChatLaunch()
        }
    }
    private func deliverChatLaunch() {
        guard let launch = chatLaunch, !launch.offered, let document = chatDocument, activeWindow != nil,
              let url = webView.url, destination.contains(url), ["", "/"].contains(url.path) else { return }
        // Retain the request until consumer acceptance, but never offer it twice
        // through another commit/activation callback or across a new document.
        chatLaunch?.offered = true
        webView.callAsyncJavaScript("return await window.__amplifierWorkspaceLaunch?.offer(documentID, revision, targetURL)",
            arguments: ["documentID": document, "revision": launch.revision, "targetURL": launch.url.absoluteString],
            in: nil, in: .page) { [weak self] result in
                guard let self, self.chatRevision == launch.revision, self.chatDocument == document,
                      self.activeWindow != nil else { return }
                guard case .success(let accepted) = result, accepted as? Bool == true else {
                    self.chatLaunchFailed(); return
                }
                // Acceptance is only delivery to the consumer, not a server
                // result. Never retry the shared client's navigation here.
                self.chatLaunch = nil
            }
    }
    private func chatLaunchFailed() {
        chatLaunch = nil
        message(Self.chatLaunchFailure)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !retired, let url = action.request.url else { decisionHandler(.cancel); return }
        // Subframes cannot retarget the workspace's top-level connection.
        if action.targetFrame?.isMainFrame == false && !action.shouldPerformDownload { decisionHandler(.allow); return }
        if action.shouldPerformDownload {
            let origin = action.sourceFrame.securityOrigin
            guard activeWindow != nil, let committed = webView.url, destination.contains(committed),
                  origin.protocol == destination.url.scheme,
                  origin.host.lowercased() == destination.url.host?.lowercased(),
                  (origin.port == 0 ? (origin.protocol == "https" ? 443 : 80) : origin.port)
                    == (destination.url.port ?? (destination.url.scheme == "https" ? 443 : 80))
            else { decisionHandler(.cancel); return }
        }
        switch WorkspaceNavigation.decide(url, destination: destination, userInitiated: action.navigationType == .linkActivated,
                                          download: action.shouldPerformDownload, source: action.sourceFrame.request.url) {
        case .workspace:
            owner?.invalidateVoicePTT(for: self)
            decisionHandler(.allow)
        case .download: expectDownload(); decisionHandler(.download)
        case .browser:
            if activeWindow != nil { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        case .refuse:
            message("This page needs a browser. Choose Open in Browser to continue."); decisionHandler(.cancel)
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard !retired else { decisionHandler(.cancel); return }
        if response.canShowMIMEType { decisionHandler(.allow); return }
        guard activeWindow != nil, let url = response.response.url, destination.contains(url) else {
            decisionHandler(.cancel); return
        }
        expectDownload(); decisionHandler(.download)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        owner?.invalidateVoicePTT(for: self)
        restart.invalidate()
        // A first load may have received a newer native link while starting.
        // A replacement document cancels old offers rather than replaying them.
        let waitingForSignIn = chatLaunch?.offered == false && committedURL?.path == "/login"
            && committedURL.map(destination.contains) == true
        if committedURL != nil && !waitingForSignIn { cancelChatLaunch() }
        documentRevision += 1; chatDocument = nil; committedURL = nil
        chrome.invalidate()
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !retired else { return }
        documentRevision += 1; committedURL = webView.url
        if let url = committedURL, !destination.contains(url) || !["", "/", "/login"].contains(url.path) { cancelChatLaunch() }
        chrome.didCommit(); bindChatDocument()
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !retired else { return }
        message("")
        chrome.didFinish()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        cancelChatLaunch(); documentRevision += 1; chatDocument = nil
        chrome.invalidate()
        message("Couldn't open this computer. Check its connection, or open it in your browser.")
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        cancelChatLaunch(); documentRevision += 1; chatDocument = nil
        chrome.invalidate(); message("Couldn't open this computer. Check its connection, or open it in your browser.")
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        owner?.invalidateVoicePTT(for: self)
        cancelChatLaunch(); documentRevision += 1; chatDocument = nil
        chrome.invalidate()
        message("This window stopped responding. Reload when you're ready; check your chat before sending again.")
    }
    // TLS and host sign-in use WebKit's normal system behavior. There is no
    // challenge override, injected token or cookie copy. The isolated presentation
    // seam can only supply title geometry and open the saved-computer menu.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !retired, let url = action.request.url else { return nil }
        if activeWindow != nil, destination.contains(url) { return owner?.onPopup?(destination, configuration, url) }
        if activeWindow != nil, WorkspaceNavigation.decide(url, destination: destination, userInitiated: action.navigationType == .linkActivated) == .browser {
            NSWorkspace.shared.open(url)
        } else { message("Open this workspace in your browser to continue.") }
        return nil
    }
    func webViewDidClose(_ webView: WKWebView) { if activeWindow != nil { owner?.close() } }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard let window = activeWindow else { completionHandler(nil); return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories; panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { [weak self] in
            completionHandler($0 == .OK && self?.activeWindow != nil ? panel.urls : nil)
        }
    }
    private func dialog(_ text: String, buttons: [String], completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard let window = activeWindow else { completion(.cancel); return }
        let alert = NSAlert(); alert.messageText = destination.title; alert.informativeText = text
        for title in buttons { alert.addButton(withTitle: title) }
        alert.beginSheetModal(for: window) { [weak self] in completion(self?.activeWindow == nil ? .cancel : $0) }
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        dialog(message, buttons: ["OK"]) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        dialog(message, buttons: ["OK", "Cancel"]) { completionHandler($0 == .alertFirstButtonReturn) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard let window = activeWindow else { completionHandler(nil); return }
        let alert = NSAlert(); alert.messageText = destination.title; alert.informativeText = prompt
        alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: defaultText ?? ""); field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { [weak self] in
            completionHandler($0 == .alertFirstButtonReturn && self?.activeWindow != nil ? field.stringValue : nil)
        }
    }
    private func receive(_ download: WKDownload) {
        if pendingDownloads > 0 { pendingDownloads -= 1 }
        downloads.append(download); download.delegate = self
        guard activeWindow != nil else {
            download.cancel { [weak self, weak download] _ in
                guard let self, let download else { return }
                self.downloadDidFinish(download)
            }
            return
        }
        if let downloadFailure { replacedDownloadFailures[ObjectIdentifier(download)] = downloadFailure }
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { receive(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { receive(download) }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard downloads.contains(where: { $0 === download }), let window = activeWindow else { completionHandler(nil); return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        panel.beginSheetModal(for: window) { [weak self] in
            completionHandler($0 == .OK && self?.activeWindow != nil ? panel.url : nil)
        }
    }
    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        decisionHandler(!retired && request.url.map(destination.contains) == true ? .allow : .cancel)
    }
    func downloadDidFinish(_ download: WKDownload) {
        guard downloads.contains(where: { $0 === download }) else { return }
        downloads.removeAll { $0 === download }
        if let prior = replacedDownloadFailures.removeValue(forKey: ObjectIdentifier(download)),
           !retired, prior == downloadFailure { message("") }
        owner?.downloadsChanged()
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard downloads.contains(where: { $0 === download }) else { return }
        downloads.removeAll { $0 === download }
        replacedDownloadFailures.removeValue(forKey: ObjectIdentifier(download))
        owner?.downloadsChanged()
        guard !retired, (error as NSError).code != NSURLErrorCancelled else { return }
        message("The download didn't finish. Try again from the page when you're ready.")
        downloadFailure = UUID()
    }
}
#endif
