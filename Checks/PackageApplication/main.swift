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

    func modalEntry(waitForLaunch: Bool) {
        let alert = NSAlert()
        alert.messageText = "Amplifier installer launch check"
        alert.addButton(withTitle: "Cancel")
        let deadline = Date(timeIntervalSinceNow: waitForLaunch ? 2 : 0.05)
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if (waitForLaunch && launchNotifications != 0) || Date() >= deadline {
                    precondition(application.modalWindow === alert.window)
                    application.abortModal()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate(); alert.window.orderOut(nil) }
        precondition(alert.runModal() == .abort,
                     "The owned modal check must end through its bounded cancellation")
    }
    // Match the Installer's actual entry. A Foundation-only RunLoop does not
    // dispatch AppKit's application events like NSAlert's modal event loop.
    modalEntry(waitForLaunch: true)
    precondition(launchNotifications == 1,
                 "Package modal entry must complete AppKit launch exactly once; observed \(launchNotifications)")
    precondition(PackageApplication.shared === application)
    modalEntry(waitForLaunch: false)
    precondition(launchNotifications == 1,
                 "Another package alert must reuse the completed application launch")
    print("PASS: package modal entry completes AppKit launch once and reuses the application")
}
