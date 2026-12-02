#if os(macOS)
import AppKit
import Carbon

/// Only a specific OS launch reason suppresses the default workspace.
/// AppKit's nondefault-launch flag also covers restored state and explicit opens.
@MainActor enum LaunchIntent {
    static func opensWorkspace(userInfo: [AnyHashable: Any]?, appleEvent: NSAppleEventDescriptor?) -> Bool {
        // The notification delegate owns its exact chat or reply, not the default computer.
        if userInfo?[NSApplication.launchUserNotificationUserInfoKey] != nil { return false }
        guard let event = appleEvent, event.eventClass == kCoreEventClass,
              event.eventID == kAEOpenApplication else { return true }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue != keyAELaunchedAsLogInItem
    }
}
#endif
