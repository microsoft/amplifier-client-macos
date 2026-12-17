#if os(macOS)
import AppKit
import Carbon
import Foundation

public struct HotkeyCombo: Codable, Equatable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public static let supportedModifierMask: UInt32 = UInt32(controlKey | optionKey | shiftKey | cmdKey)
    public static let requiredModifierMask: UInt32 = UInt32(controlKey | optionKey | cmdKey)

    private static let modifierOnlyKeyCodes: Set<UInt32> = [
        UInt32(kVK_Command), UInt32(kVK_RightCommand),
        UInt32(kVK_Shift), UInt32(kVK_RightShift),
        UInt32(kVK_CapsLock),
        UInt32(kVK_Option), UInt32(kVK_RightOption),
        UInt32(kVK_Control), UInt32(kVK_RightControl),
        UInt32(kVK_Function)
    ]

    private static let functionKeyCodes: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]

    /// Standard macOS / Amplifier main-menu chords that must never be hijacked globally.
    private static let reservedCombos: Set<HotkeyCombo> = {
        let cmd = UInt32(cmdKey)
        let cmdShift = UInt32(cmdKey | shiftKey)
        let optCmd = UInt32(optionKey | cmdKey)
        let cmdKeys: [Int] = [
            kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_F, kVK_ANSI_H, kVK_ANSI_M,
            kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
            kVK_ANSI_S, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Z,
            kVK_ANSI_Comma, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket,
            kVK_ANSI_Equal, kVK_ANSI_Minus, kVK_ANSI_0,
            kVK_Space, kVK_Tab
        ]
        var set = Set(cmdKeys.map { HotkeyCombo(keyCode: UInt32($0), modifiers: cmd) })
        set.insert(HotkeyCombo(keyCode: UInt32(kVK_ANSI_Z), modifiers: cmdShift))
        set.insert(HotkeyCombo(keyCode: UInt32(kVK_ANSI_D), modifiers: optCmd))
        return set
    }()

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Control+Option+Shift+A for Quick Message (avoids common desktop assistant defaults).
    public static let quickInvoke = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_A),
        modifiers: UInt32(controlKey | optionKey | shiftKey)
    )

    /// Control+Option+Shift+I to toggle Edit Ink mode (avoids common assistant defaults).
    public static let toggleEditInk = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_I),
        modifiers: UInt32(controlKey | optionKey | shiftKey)
    )

    /// Control+Option+Shift+T for Push-to-Talk (avoids common assistant defaults).
    public static let pushToTalk = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_T),
        modifiers: UInt32(controlKey | optionKey | shiftKey)
    )

    /// Requires at least one of Control, Option, or Command, rejects bare Option+character
    /// (used for macOS accented typing), and rejects reserved macOS/app-menu chords.
    public var isValidUserShortcut: Bool {
        guard keyCode <= 0x7E,
              !Self.modifierOnlyKeyCodes.contains(keyCode),
              (modifiers & Self.requiredModifierMask) != 0,
              (modifiers & ~Self.supportedModifierMask) == 0,
              !Self.reservedCombos.contains(self) else {
            return false
        }
        // Reject single-Option with printable keys so macOS diacritic/symbol typing stays intact.
        if modifiers == UInt32(optionKey) && !Self.functionKeyCodes.contains(Int(keyCode)) && Int(keyCode) != kVK_Space {
            return false
        }
        return true
    }

    public static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        let relevant = flags.intersection([.control, .option, .shift, .command])
        var result: UInt32 = 0
        if relevant.contains(.control) { result |= UInt32(controlKey) }
        if relevant.contains(.option) { result |= UInt32(optionKey) }
        if relevant.contains(.shift) { result |= UInt32(shiftKey) }
        if relevant.contains(.command) { result |= UInt32(cmdKey) }
        return result
    }

    public var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (modifiers & UInt32(controlKey)) != 0 { flags.insert(.control) }
        if (modifiers & UInt32(optionKey)) != 0 { flags.insert(.option) }
        if (modifiers & UInt32(shiftKey)) != 0 { flags.insert(.shift) }
        if (modifiers & UInt32(cmdKey)) != 0 { flags.insert(.command) }
        return flags
    }

    public static func from(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> HotkeyCombo? {
        let combo = HotkeyCombo(keyCode: UInt32(keyCode), modifiers: carbonModifiers(from: modifierFlags))
        return combo.isValidUserShortcut ? combo : nil
    }

    /// Standard Apple HIG modifier order (⌃⌥⇧⌘) + key label.
    public var displayString: String {
        var prefix = ""
        if (modifiers & UInt32(controlKey)) != 0 { prefix += "⌃" }
        if (modifiers & UInt32(optionKey)) != 0 { prefix += "⌥" }
        if (modifiers & UInt32(shiftKey)) != 0 { prefix += "⇧" }
        if (modifiers & UInt32(cmdKey)) != 0 { prefix += "⌘" }
        return prefix + Self.keyLabel(for: keyCode)
    }

    /// AppKit menu keyEquivalent + modifier mask for valid ASCII / Space / Return / Tab keys.
    /// Returns nil for arrow, function, delete, and escape keys so AppKit never displays
    /// non-firing Unicode glyphs as menu shortcuts.
    public var menuKeyEquivalent: (key: String, modifiers: NSEvent.ModifierFlags)? {
        guard let key = Self.menuKeyString(for: keyCode) else { return nil }
        return (key: key, modifiers: modifierFlags)
    }

    private static let keyLabels: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",",
        kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ANSI_Grave: "`",
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_DownArrow: "↓", kVK_UpArrow: "↑",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
        kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16",
        kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"
    ]

    public static func keyLabel(for keyCode: UInt32) -> String {
        keyLabels[Int(keyCode)] ?? "Key\(keyCode)"
    }

    private static func menuKeyString(for keyCode: UInt32) -> String? {
        let code = Int(keyCode)
        if code == kVK_Space { return " " }
        if code == kVK_Return { return "\r" }
        if code == kVK_Tab { return "\t" }
        guard let label = keyLabels[code], label.count == 1,
              let scalar = label.unicodeScalars.first, scalar.isASCII else { return nil }
        return label.lowercased()
    }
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

    public var displayTitle: String {
        switch self {
        case .quickInvoke: return "Quick Message"
        case .toggleEditInk: return "Edit Ink Overlay"
        case .pushToTalk: return "Voice"
        }
    }
}

/// The action-based API shares the existing manager and Carbon lifetime owner.
public typealias InkGlobalHotkeyManager = GlobalHotkeyManager

public enum HotkeyRegistrationError: Error, Equatable, Sendable {
    case duplicateIdentifier(String)
    case systemRegistrationFailed(OSStatus)

    public var userDescription: String {
        switch self {
        case .duplicateIdentifier:
            return "already registered"
        case .systemRegistrationFailed:
            return "already in use by macOS or another app"
        }
    }
}

public enum HotkeySaveResult: Equatable, Sendable {
    case saved(HotkeyCombo)
    case invalidShortcut
    case conflictsWith(InkHotkeyAction)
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

    public static func comboPreferenceKey(for action: InkHotkeyAction) -> String {
        "InkHotkeyCombo.\(action.rawValue)"
    }

    public static func combo(for action: InkHotkeyAction, in defaults: UserDefaults = .standard) -> HotkeyCombo {
        if let data = defaults.data(forKey: comboPreferenceKey(for: action)),
           let decoded = try? JSONDecoder().decode(HotkeyCombo.self, from: data),
           decoded.isValidUserShortcut {
            return decoded
        }
        return action.combo
    }

    public static func resolvedCombos(in defaults: UserDefaults = .standard) -> [InkHotkeyAction: HotkeyCombo] {
        var result: [InkHotkeyAction: HotkeyCombo] = [:]
        for action in InkHotkeyAction.allCases {
            result[action] = combo(for: action, in: defaults)
        }
        return result
    }

    @discardableResult
    public static func setCombo(
        _ newCombo: HotkeyCombo?,
        for action: InkHotkeyAction,
        in defaults: UserDefaults = .standard
    ) -> HotkeySaveResult {
        guard let newCombo else {
            let fallback = action.combo
            for other in InkHotkeyAction.allCases where other != action {
                if combo(for: other, in: defaults) == fallback {
                    return .conflictsWith(other)
                }
            }
            defaults.removeObject(forKey: comboPreferenceKey(for: action))
            return .saved(fallback)
        }
        guard newCombo.isValidUserShortcut else {
            return .invalidShortcut
        }
        for other in InkHotkeyAction.allCases where other != action {
            if combo(for: other, in: defaults) == newCombo {
                return .conflictsWith(other)
            }
        }
        if let encoded = try? JSONEncoder().encode(newCombo) {
            defaults.set(encoded, forKey: comboPreferenceKey(for: action))
        }
        return .saved(newCombo)
    }

    public static func resetCombos(in defaults: UserDefaults = .standard) {
        for action in InkHotkeyAction.allCases {
            defaults.removeObject(forKey: comboPreferenceKey(for: action))
        }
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
                                      registerPushToTalk: Bool = false,
                                      combos: [InkHotkeyAction: HotkeyCombo] = [:]) -> [String: HotkeyRegistrationError] {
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
            let resolved = combos[action] ?? action.combo
            if case .failure(let error) = register(
                id: action.rawValue, combo: resolved,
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
                          registerPushToTalk: Bool = false,
                          combos: [InkHotkeyAction: HotkeyCombo] = [:]) -> [String: HotkeyRegistrationError] {
        configureInkShortcuts(enabled: enabled, quickInvoke: {}, toggleEditInk: {},
                              registerInkShortcuts: registerInkShortcuts,
                              registerPushToTalk: registerPushToTalk,
                              combos: combos)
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
            // Ignore keyboard autorepeat presses while this action is already held.
            if let action, !activePressedActions.insert(action).inserted {
                return noErr
            }
            registration.handler()
            if let action { onTrigger?(action) }
        }
        return noErr
    }
}
#endif
