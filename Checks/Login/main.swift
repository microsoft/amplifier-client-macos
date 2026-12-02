import Foundation
import ServiceManagement
import AppKit
import Carbon

MainActor.assumeIsolated {
    // A restored/nondefault launch is still an explicit Open. Only the OS's
    // specific login or notification reason leaves default navigation passive.
    for defaultLaunch in [nil, true, false] as [Bool?] {
        var info: [AnyHashable: Any] = [:]
        if let defaultLaunch { info[NSApplication.launchIsDefaultUserInfoKey] = defaultLaunch }
        precondition(LaunchIntent.opensWorkspace(userInfo: info, appleEvent: nil),
                     "An ordinary or restored application launch must open the workspace")
        info[NSApplication.launchUserNotificationUserInfoKey] = NSObject()
        precondition(!LaunchIntent.opensWorkspace(userInfo: info, appleEvent: nil),
                     "Notification handling must retain its exact destination without opening the default workspace")
    }
    precondition(LaunchIntent.opensWorkspace(userInfo: nil, appleEvent: nil))
    func launchEvent(eventClass: AEEventClass = AEEventClass(kCoreEventClass),
                     eventID: AEEventID = AEEventID(kAEOpenApplication),
                     reason: OSType? = nil) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: eventID,
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let reason { event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: keyAEPropData) }
        return event
    }
    precondition(LaunchIntent.opensWorkspace(userInfo: nil, appleEvent: launchEvent()))
    precondition(!LaunchIntent.opensWorkspace(userInfo: nil,
        appleEvent: launchEvent(reason: OSType(keyAELaunchedAsLogInItem))),
        "A real login-item open event must remain passive")
    precondition(LaunchIntent.opensWorkspace(userInfo: nil,
        appleEvent: launchEvent(eventID: AEEventID(kAEReopenApplication), reason: OSType(keyAELaunchedAsLogInItem))),
        "An explicit reopen must not inherit an unrelated login descriptor")
    precondition(LaunchIntent.opensWorkspace(userInfo: nil,
        appleEvent: launchEvent(eventClass: AEEventClass(0x74657374), reason: OSType(keyAELaunchedAsLogInItem))),
        "A parameter on another event class is not a login launch")

    var status: SMAppService.Status = .notRegistered
    var registrations = 0, removals = 0
    var denied = false, approval = false
    let item = LoginItemController(readStatus: { status }, register: {
        registrations += 1
        if denied { throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Registration denied"]) }
        status = approval ? .requiresApproval : .enabled
    }, unregister: { removals += 1; status = .notRegistered })
    precondition(!item.requested && registrations == 0, "Opening settings must never register automatically")
    item.setEnabled(true)
    precondition(item.status == .enabled && registrations == 1)
    item.setEnabled(true)
    precondition(registrations == 1, "Repeated enable must not re-register")
    // A change made in macOS is authoritative, even with the app still running.
    status = .notRegistered; item.refresh()
    precondition(!item.requested && registrations == 1)
    denied = true; item.setEnabled(true)
    precondition(!item.requested && item.error == "Registration denied")
    denied = false; approval = true; item.setEnabled(true)
    precondition(item.requested && item.needsApproval && item.error == nil)
    item.setEnabled(true)
    precondition(registrations == 3, "Awaiting approval must not trigger a registration loop")
    status = .enabled; item.refresh()
    precondition(!item.needsApproval && item.requested)
    item.setEnabled(false)
    precondition(!item.requested && removals == 1)
    item.setEnabled(false)
    precondition(removals == 1)
    status = .notFound; item.refresh()
    precondition(!item.requested && !item.needsApproval)
    print("PASS: explicit application opening, passive login/notification launch, login item opt-in, system state, approval, registration failure, idempotence and disable")
}
