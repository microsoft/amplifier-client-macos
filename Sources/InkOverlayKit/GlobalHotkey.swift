#if os(macOS)
import Carbon
import Foundation

public struct HotkeyCombo: Equatable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Option+Space for Quick Invoke.
    public static let quickInvoke = HotkeyCombo(
        keyCode: UInt32(kVK_Space),
        modifiers: UInt32(optionKey)
    )

    /// Control+Option+I to toggle Edit Ink mode.
    public static let toggleEditInk = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_I),
        modifiers: UInt32(controlKey | optionKey)
    )

    /// Option+Shift+Space, separately opted in by a push-to-talk consumer.
    public static let pushToTalk = HotkeyCombo(
        keyCode: UInt32(kVK_Space),
        modifiers: UInt32(optionKey | shiftKey)
    )
}

public enum InkHotkeyAction: String, CaseIterable, Sendable {
    case quickInvoke = "quick-invoke"
    case toggleEditInk = "toggle-edit-ink"
    case pushToTalk = "push-to-talk"

    public var combo: HotkeyCombo {
        switch self {
        case .quickInvoke: return .quickInvoke
        case .toggleEditInk: return .toggleEditInk
        case .pushToTalk: return .pushToTalk
        }
    }
}

/// The action-based API shares the existing manager and Carbon lifetime owner.
public typealias InkGlobalHotkeyManager = GlobalHotkeyManager

public enum HotkeyRegistrationError: Error, Equatable, Sendable {
    case duplicateIdentifier(String)
    case systemRegistrationFailed(OSStatus)
}

/// Clean Carbon `RegisterEventHotKey` wrapper that unregisters deterministically
/// and surfaces registration conflicts without crashing.
@MainActor
public final class GlobalHotkeyManager {
    private nonisolated static let signature: OSType = 0x414D5049 // 'AMPI'
    public static let inkPreferenceKey = "InkGlobalHotkeysEnabled"
    public static let pushToTalkPreferenceKey = "VoicePushToTalkHotkeyEnabled"

    public var onTrigger: (@MainActor (InkHotkeyAction) -> Void)?
    public var onRelease: (@MainActor (InkHotkeyAction) -> Void)?
    public var onCancel: (@MainActor (InkHotkeyAction) -> Void)?

    /// An absent preference is deliberately false; launch must not claim other apps' shortcuts.
    public static func inkShortcutsEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: inkPreferenceKey)
    }

    public static func pushToTalkShortcutEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: pushToTalkPreferenceKey)
    }

    private struct Registration {
        let numericID: UInt32
        let combo: HotkeyCombo
        let handler: @MainActor () -> Void
        let releaseHandler: (@MainActor () -> Void)?
    }

    /// Holds Carbon opaque handles for deterministic cleanup in `deinit`.
    private final class CarbonStorage {
        var eventHandlerRef: EventHandlerRef?
        var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]

        func teardown() {
            for (_, ref) in hotKeyRefs {
                UnregisterEventHotKey(ref)
            }
            hotKeyRefs.removeAll()
            if let handler = eventHandlerRef {
                RemoveEventHandler(handler)
                eventHandlerRef = nil
            }
        }

        deinit {
            teardown()
        }
    }

    private let storage = CarbonStorage()
    private var registrationsByID: [String: Registration] = [:]
    private var idByNumeric: [UInt32: String] = [:]
    private static var nextNumericID: UInt32 = 1
    private var activePressedActions: Set<InkHotkeyAction> = []

    public init() {}

    public var registeredIDs: Set<String> {
        Set(registrationsByID.keys)
    }

    /// Called only for the saved, explicit user preference. Roll back a partial set
    /// on conflict so the menu can accurately report that the shortcuts are unavailable.
    /// Existing callers never register PTT; it needs a separate opt-in and all three callbacks.
    public func configureInkShortcuts(enabled: Bool, quickInvoke: @escaping @MainActor () -> Void,
                                      toggleEditInk: @escaping @MainActor () -> Void,
                                      registerInkShortcuts: Bool = true,
                                      registerPushToTalk: Bool = false) -> [String: HotkeyRegistrationError] {
        unregisterAll()
        guard enabled else { return [:] }
        var failures: [String: HotkeyRegistrationError] = [:]
        var shortcuts: [(InkHotkeyAction, @MainActor () -> Void)] = registerInkShortcuts ? [
            (.quickInvoke, quickInvoke),
            (.toggleEditInk, toggleEditInk)
        ] : []
        if registerPushToTalk, onTrigger != nil, onRelease != nil, onCancel != nil {
            shortcuts.append((.pushToTalk, {}))
        }
        for (action, handler) in shortcuts {
            if case .failure(let error) = register(
                id: action.rawValue, combo: action.combo,
                handler: handler
            ) {
                failures[action.rawValue] = error
            }
        }
        if !failures.isEmpty { unregisterAll() }
        return failures
    }

    /// Action-only consumers can opt into PTT without claiming either ink shortcut.
    @discardableResult
    public func configure(enabled: Bool, registerInkShortcuts: Bool = true,
                          registerPushToTalk: Bool = false) -> [String: HotkeyRegistrationError] {
        configureInkShortcuts(enabled: enabled, quickInvoke: {}, toggleEditInk: {},
                              registerInkShortcuts: registerInkShortcuts, registerPushToTalk: registerPushToTalk)
    }

    @discardableResult
    public func register(
        id: String,
        combo: HotkeyCombo,
        onRelease: (@MainActor () -> Void)? = nil,
        handler: @escaping @MainActor () -> Void
    ) -> Result<Void, HotkeyRegistrationError> {
        guard registrationsByID[id] == nil else {
            return .failure(.duplicateIdentifier(id))
        }
        if let installError = ensureEventHandlerInstalled() {
            return .failure(.systemRegistrationFailed(installError))
        }

        let numericID = Self.nextNumericID
        Self.nextNumericID += 1
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: numericID)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else {
            return .failure(.systemRegistrationFailed(status))
        }

        storage.hotKeyRefs[numericID] = hotKeyRef
        registrationsByID[id] = Registration(numericID: numericID, combo: combo, handler: handler,
                                              releaseHandler: onRelease)
        idByNumeric[numericID] = id
        return .success(())
    }

    public func unregister(id: String) {
        if let action = InkHotkeyAction(rawValue: id), activePressedActions.remove(action) != nil {
            onCancel?(action)
        }
        guard let registration = registrationsByID.removeValue(forKey: id) else { return }
        idByNumeric.removeValue(forKey: registration.numericID)
        if let ref = storage.hotKeyRefs.removeValue(forKey: registration.numericID) {
            UnregisterEventHotKey(ref)
        }
    }

    public func unregisterAll() {
        let heldActions = activePressedActions
        activePressedActions.removeAll()
        for action in heldActions { onCancel?(action) }
        registrationsByID.removeAll()
        idByNumeric.removeAll()
        storage.teardown()
    }

    private func ensureEventHandlerInstalled() -> OSStatus? {
        guard storage.eventHandlerRef == nil else { return nil }
        var eventSpecs = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard paramStatus == noErr, hotKeyID.signature == GlobalHotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let id = hotKeyID.id
                let released = GetEventKind(event) == UInt32(kEventHotKeyReleased)
                // Application-target Carbon events run on the main event loop.
                // Dispatch synchronously so a quick down/up cannot be reordered.
                return MainActor.assumeIsolated {
                    manager.dispatch(numericID: id, released: released)
                }
            },
            eventSpecs.count,
            &eventSpecs,
            selfPointer,
            &handlerRef
        )
        guard status == noErr, let handlerRef else { return status }
        storage.eventHandlerRef = handlerRef
        return nil
    }

    // Internal access also lets regression tests address real Carbon registrations
    // without assuming a process-global numeric ID.
    func numericID(for id: String) -> UInt32? { registrationsByID[id]?.numericID }

    func dispatch(numericID: UInt32, released: Bool) -> OSStatus {
        guard let id = idByNumeric[numericID], let registration = registrationsByID[id] else {
            return OSStatus(eventNotHandledErr)
        }
        let action = InkHotkeyAction(rawValue: id)
        if released {
            if let action { activePressedActions.remove(action) }
            registration.releaseHandler?()
            if let action { onRelease?(action) }
        } else {
            if let action { activePressedActions.insert(action) }
            registration.handler()
            if let action { onTrigger?(action) }
        }
        return noErr
    }
}
#endif
