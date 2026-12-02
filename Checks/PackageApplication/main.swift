import AppKit

// AppKit launch is process-global. Other tests construct windows, so exercise
// this lifecycle in its own process, like the existing native editing checks.
MainActor.assumeIsolated {
    let application = NSApplication.shared
    var launchNotifications = 0
    let observer = NotificationCenter.default.addObserver(
        forName: NSApplication.didFinishLaunchingNotification,
        object: application, queue: nil
    ) { _ in launchNotifications += 1 }
    defer { NotificationCenter.default.removeObserver(observer) }

    precondition(PackageApplication.shared === application)
    precondition(application.activationPolicy() == .regular)
    precondition(PackageApplication.shared === application)

    let deadline = Date(timeIntervalSinceNow: 2)
    while launchNotifications == 0 && Date() < deadline {
        RunLoop.current.run(until: min(deadline, Date(timeIntervalSinceNow: 0.01)))
    }
    precondition(launchNotifications == 1,
                 "Package modal entry must complete AppKit launch exactly once")
    precondition(PackageApplication.shared === application)
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    precondition(launchNotifications == 1,
                 "Another package alert must reuse the completed application launch")
    print("PASS: package modal entry completes AppKit launch once and reuses the application")
}
