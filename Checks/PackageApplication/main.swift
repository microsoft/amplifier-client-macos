import AppKit
import Darwin

private enum ProgressCheckFailure: Error { case expected, stalled }
private final class InvocationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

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

    @MainActor func decision(defaultButton: Int, finalKey: UInt16, expected: NSApplication.ModalResponse) {
        let alert = NSAlert(); alert.messageText = "Owned installer decision check"
        alert.addButton(withTitle: "Open Amplifier"); alert.addButton(withTitle: "Done")
        var ticks = 0
        @MainActor func key(_ code: UInt16, repeated: Bool) -> NSEvent {
            let text = code == 53 ? "\u{1b}" : code == 76 ? "\u{3}" : "\r"
            return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: alert.window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code)!
        }
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                ticks += 1
                precondition(application.modalWindow === alert.window)
                if ticks == 1 {
                    // Observe AppKit's actual modal configuration before any
                    // synthetic decision; never emit titles or responder text.
                    let defaultCell = alert.window.defaultButtonCell
                    let defaultIndex = defaultCell.flatMap { cell in alert.buttons.firstIndex { $0.cell === cell } }
                    let responder = alert.window.firstResponder
                    let responderIndex = alert.buttons.firstIndex { $0 === responder }
                    let responderKind = responder == nil ? "none" : responder is NSButton ? "button"
                        : responder is NSTextView ? "text-editor" : responder is NSView ? "view" : "other"
                    let buttons = alert.buttons.enumerated().map { index, button -> [String: Any] in
                        let equivalent = button.keyEquivalent
                        return ["index": index,
                            "keyEquivalent": equivalent.isEmpty ? "none" : equivalent == "\r" ? "return"
                                : equivalent == "\u{1b}" ? "escape" : "other",
                            "modifierMask": button.keyEquivalentModifierMask.rawValue,
                            "enabled": button.isEnabled]
                    }
                    let facts: [String: Any] = ["phase": "first-modal-tick", "applicationActive": application.isActive,
                        "defaultCell": defaultIndex.map { String($0) } ?? (defaultCell == nil ? "none" : "other"),
                        "firstResponderKind": responderKind,
                        "firstResponderRelation": responderIndex.map { "button-\($0)" }
                            ?? (responder == nil ? "none" : responder === alert.window ? "window" : "other"),
                        "buttons": buttons]
                    let record = try! JSONSerialization.data(withJSONObject: facts, options: .sortedKeys)
                    FileHandle.standardError.write(Data("MODAL_CONFIGURATION: ".utf8) + record + Data("\n".utf8))
                }
                if ticks <= 2 {
                    for code in [UInt16(36), 76, 53] {
                        precondition(PackageApplication.decisionEvent(key(code, repeated: true),
                            alert: alert, cancelButton: 1) == nil, "The product handler must consume held decisions without choosing an action")
                    }
                } else if ticks == 3 {
                    let button = alert.buttons[defaultButton]
                    precondition(alert.window.defaultButtonCell != nil
                        && alert.window.defaultButtonCell === button.cell && button.isEnabled,
                        "The displayed modal alert must retain the selected enabled default cell")
                    let event = key(finalKey, repeated: false)
                    let forwarded = PackageApplication.decisionEvent(event, alert: alert, cancelButton: 1)
                    if finalKey == 53 {
                        precondition(forwarded == nil, "Fresh Escape must use the product handler's Cancel action")
                    } else {
                        precondition(forwarded === event, "Fresh Return and Enter must pass through the product handler unchanged")
                        // Default-button actions and key-equivalent lookup are
                        // distinct AppKit paths. Exercise the selected button's
                        // normal action here, not physical Return dispatch.
                        button.performClick(nil)
                    }
                } else if ticks >= 20 { application.abortModal() }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        // Match userInstall's activation request. The hosted executable can
        // remain inactive: qualify the product handler, displayed default cell
        // and native action, not WindowServer/local-monitor keyboard delivery.
        application.activate(ignoringOtherApps: true)
        let result = PackageApplication.present(alert, defaultButton: defaultButton, cancelButton: 1)
        precondition(ticks >= 3 && result == expected,
                     "The selected native default action or product Escape handler must return its normal modal result: default=\(defaultButton), key=\(finalKey), ticks=\(ticks), actual=\(result.rawValue), expected=\(expected.rawValue), active=\(application.isActive)")
        precondition(!alert.window.isVisible && application.modalWindow == nil)
    }
    decision(defaultButton: 0, finalKey: 36, expected: .alertFirstButtonReturn)
    decision(defaultButton: 0, finalKey: 76, expected: .alertFirstButtonReturn)
    decision(defaultButton: 0, finalKey: 53, expected: .alertSecondButtonReturn)
    decision(defaultButton: 1, finalKey: 36, expected: .alertSecondButtonReturn)
    decision(defaultButton: 1, finalKey: 76, expected: .alertSecondButtonReturn)
    decision(defaultButton: 1, finalKey: 53, expected: .alertSecondButtonReturn)

    var channelDecisions: [ReleaseChannel] = []
    let channels = PackageChannelChoice(selected: .preview) { channelDecisions.append($0) }
    let summary = channels.view.arrangedSubviews[0] as! NSTextField
    let change = channels.view.arrangedSubviews[1] as! NSPopUpButton
    precondition(channels.selected == .preview && summary.stringValue == "Channel: Preview")
    precondition(change.itemTitles == ["Change…", "Recommended", "Preview", "Experimental"],
                 "The plan displays its actual channel and offers only the three canonical choices")
    change.selectItem(at: 2); application.sendAction(change.action!, to: change.target, from: change)
    precondition(channelDecisions.isEmpty, "Selecting the actual channel keeps the original plan open")
    change.selectItem(at: 3); application.sendAction(change.action!, to: change.target, from: change)
    precondition(channelDecisions == [.experimental] && summary.stringValue == "Channel: Preview",
                 "A channel choice requests a new plan without claiming a different recipe is already confirmed")

    func progressIsClosed() {
        precondition(application.modalWindow == nil)
        precondition(!application.windows.contains {
            $0.identifier?.rawValue == "packageSetupProgress" && $0.isVisible
        }, "Progress must close after the original operation settles")
    }
    // Bound this isolated check if a completion cannot reach the modal loop.
    DispatchQueue.global().asyncAfter(deadline: .now() + 15) { _exit(124) }
    let began = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let invocations = InvocationCount()
    var started = false, ticks = 0, duplicateRefusals = 0
    let heartbeat = Timer(timeInterval: 0.01, repeats: true) { _ in
        MainActor.assumeIsolated {
            if !started { started = began.wait(timeout: .now()) == .success }
            guard started else { return }
            ticks += 1
            precondition(application.modalWindow?.identifier?.rawValue == "packageSetupProgress")
            precondition(application.modalWindow?.isVisible == true)
            if ticks == 1 {
                // A modal interruption must not complete or repeat setup.
                application.abortModal()
            } else if ticks == 2 {
                do {
                    _ = try PackageApplication.perform { () -> Int in
                        preconditionFailure("A second setup must never begin")
                    }
                    preconditionFailure("Reentrant setup must be refused")
                } catch { duplicateRefusals += 1 }
            } else if ticks == 3 { release.signal() }
        }
    }
    RunLoop.main.add(heartbeat, forMode: .modalPanel)
    do {
        let result = try PackageApplication.perform {
            precondition(!Thread.isMainThread, "Setup must not block the AppKit thread")
            invocations.increment(); began.signal()
            guard release.wait(timeout: .now() + 3) == .success else { throw ProgressCheckFailure.stalled }
            return 42
        }
        precondition(result == 42 && invocations.value == 1 && ticks >= 3 && duplicateRefusals == 1,
                     "The modal event loop must progress while one original operation is blocked")
    } catch { preconditionFailure("Responsive setup check failed: \(error)") }
    heartbeat.invalidate(); progressIsClosed()

    // Completion can arrive before the modal event loop starts. Success and
    // failure must both close progress and preserve the one original outcome.
    do {
        let result = try PackageApplication.perform { 17 }
        precondition(result == 17)
    } catch { preconditionFailure("Immediate completion was lost") }
    progressIsClosed()
    let failures = InvocationCount()
    do {
        _ = try PackageApplication.perform { () -> Int in
            failures.increment(); throw ProgressCheckFailure.expected
        }
        preconditionFailure("The original setup error must propagate")
    } catch ProgressCheckFailure.expected {
        precondition(failures.value == 1, "An error must not retry the operation")
    } catch { preconditionFailure("The original error was replaced") }
    progressIsClosed()
    do { _ = try PackageApplication.perform { 18 } }
    catch { preconditionFailure("Settled failure must release the presentation guard") }
    progressIsClosed()

    func plan(action: String?, channel: ReleaseChannel, version: String,
              installedVersion: String?, token: String, requiresPrivateFolder: Bool = false) -> BootstrapPlan {
        let frame: [String: Any] = ["schemaVersion": 1, "event": "plan", "token": token,
            "action": action.map { $0 as Any } ?? NSNull(), "channel": channel.rawValue,
            "version": version, "installedVersion": installedVersion.map { $0 as Any } ?? NSNull(),
            "canConfirm": action != nil, "requiresPrivateFolder": requiresPrivateFolder,
            "message": "The selected Amplifier version is ready to set up."]
        return try! BootstrapPlan(data: JSONSerialization.data(withJSONObject: frame))
    }
    @MainActor func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }
    // Drive the production completion alert without a service, credential or
    // permission effect. Admission/reopen remains in InstalledAppHandoff tests.
    for (stopped, offered, enabled, response) in [
        (false, true, true, NSApplication.ModalResponse.alertFirstButtonReturn),
        (false, true, false, .alertFirstButtonReturn),
        (true, true, true, .alertSecondButtonReturn),
        (true, true, false, .alertSecondButtonReturn),
        (false, false, false, .alertFirstButtonReturn),
        (true, false, false, .alertSecondButtonReturn),
        (false, true, true, .abort)
    ] {
        var inspected = false
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = application.modalWindow,
                      window.identifier?.rawValue == "packageSetupCompletion" else { return }
                let views = descendants(window.contentView!)
                let buttons = views.compactMap { $0 as? NSButton }
                let open = buttons.first { $0.title == "Open Amplifier" }!
                let done = buttons.first { $0.title == "Done" }!
                precondition(window.defaultButtonCell === (stopped ? done.cell : open.cell))
                let computer = buttons.first { $0.identifier?.rawValue == "packageComputerSetupChoice" }
                precondition((computer != nil) == offered)
                if let computer {
                    precondition(computer.state == .on && computer.isEnabled)
                    if !enabled { computer.performClick(nil) }
                    precondition(computer.state == (enabled ? .on : .off))
                }
                inspected = true
                if response == .abort { application.abortModal() }
                else { (response == .alertFirstButtonReturn ? open : done).performClick(nil) }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        let result = PackageApplication.finishInstallation(ready: !stopped, stopped: stopped,
                                                          offerComputerSetup: offered)
        timer.invalidate()
        precondition(inspected && application.modalWindow == nil)
        precondition(result.open == (response == .alertFirstButtonReturn))
        precondition(result.computerAccess == (offered && response != .abort ? enabled : nil),
                     "Only an actual completion choice can save computer access; repair and interruption supply none")
    }
    @MainActor func checkPlan(_ window: NSWindow, action: String, version: String,
                              installedVersion: String?, channel: ReleaseChannel,
                              requiresPrivateFolder: Bool = false) -> (NSButton, NSButton, NSPopUpButton) {
        precondition(window.identifier?.rawValue == "packageSetupPlan")
        precondition(!application.windows.contains {
            $0.identifier?.rawValue == "packageSetupProgress" && $0.isVisible
        }, "Progress must unwind before the plan alert starts")
        let views = descendants(window.contentView!)
        let buttons = views.compactMap { $0 as? NSButton }
        let forwardTitle = requiresPrivateFolder ? "Make private and continue" : action
        let forward = buttons.first { $0.title == forwardTitle }!
        let cancel = buttons.first { $0.title == "Cancel" }!
        precondition(forward.isEnabled && window.defaultButtonCell === forward.cell,
                     "The backend's actual action must be the displayed enabled default")
        let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(texts.contains("\(action) for installer-check") && texts.contains("Channel: \(channel.title)"))
        let detail = texts.first { $0.contains("Version: \(version)") }!
        precondition(detail.contains("all users of this Mac"),
                     "Account and trust scope belong to the actual-action confirmation")
        if let installedVersion { precondition(detail.contains("Installed version: \(installedVersion)")) }
        else { precondition(!detail.contains("Installed version:")) }
        let chooser = views.compactMap { $0 as? NSPopUpButton }.first!
        precondition(chooser.itemTitles == ["Change…", "Recommended", "Preview", "Experimental"])
        return (forward, cancel, chooser)
    }

    let account = try! IntendedAccount(uid: 501, gid: 20, name: "installer-check", home: "/Users/installer-check")
    let initialPlan = plan(action: "install", channel: .recommended, version: "1.2.3",
                           installedVersion: nil, token: String(repeating: "a", count: 32))
    let changedPlan = plan(action: "update", channel: .preview, version: "1.2.4",
                           installedVersion: "1.2.2", token: String(repeating: "b", count: 32))
    let planInvocations = InvocationCount(), decisions = InvocationCount()
    let confirmed = DispatchSemaphore(value: 0), finishPlan = DispatchSemaphore(value: 0)
    var firstPlanTicks = 0, changedPlanTicks = 0, confirmedProgressTicks = 0, planReentryRefusals = 0
    var hasConfirmed = false
    let planTimer = Timer(timeInterval: 0.02, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard let window = application.modalWindow else { return }
            if window.identifier?.rawValue == "packageSetupProgress" {
                if !hasConfirmed { hasConfirmed = confirmed.wait(timeout: .now()) == .success }
                if hasConfirmed {
                    confirmedProgressTicks += 1
                    if confirmedProgressTicks == 3 { finishPlan.signal() }
                }
                return
            }
            let isInitial = changedPlanTicks == 0 && firstPlanTicks < 2
            let controls = checkPlan(window, action: isInitial ? "Install Amplifier" : "Update Amplifier",
                version: isInitial ? "1.2.3" : "1.2.4", installedVersion: isInitial ? nil : "1.2.2",
                channel: isInitial ? .recommended : .preview)
            if isInitial { firstPlanTicks += 1 } else { changedPlanTicks += 1 }
            if (isInitial && firstPlanTicks == 1) || (!isInitial && changedPlanTicks == 1) {
                do {
                    _ = try PackageApplication.perform(account: account) { _ -> Int in
                        preconditionFailure("A confirmation must not admit a second setup operation")
                    }
                    preconditionFailure("The setup guard must remain held across plans")
                } catch { planReentryRefusals += 1 }
            }
            if isInitial && firstPlanTicks == 1 {
                controls.2.selectItem(at: 1)
                application.sendAction(controls.2.action!, to: controls.2.target, from: controls.2)
                precondition(application.modalWindow === window,
                             "Choosing the same channel must not consume the current plan")
            } else if isInitial && firstPlanTicks == 2 {
                controls.2.selectItem(at: 2)
                application.sendAction(controls.2.action!, to: controls.2.target, from: controls.2)
            } else if !isInitial && changedPlanTicks == 2 { controls.0.performClick(nil) }
        }
    }
    RunLoop.main.add(planTimer, forMode: .modalPanel)
    do {
        let result = try PackageApplication.perform(account: account) { decide in
            precondition(!Thread.isMainThread)
            planInvocations.increment()
            let firstDecision = try decide(initialPlan)
            precondition(firstDecision == .chooseChannel(.preview))
            decisions.increment()
            let secondDecision = try decide(changedPlan)
            precondition(secondDecision == .confirm)
            decisions.increment(); confirmed.signal()
            guard finishPlan.wait(timeout: .now() + 3) == .success else { throw ProgressCheckFailure.stalled }
            return 73
        }
        precondition(result == 73 && planInvocations.value == 1 && decisions.value == 2
            && firstPlanTicks == 2 && changedPlanTicks == 2 && confirmedProgressTicks >= 3
            && planReentryRefusals == 2,
            "Channel changes must use one responsive original operation and one response per displayed plan")
    } catch { preconditionFailure("Plan confirmation check failed: \(error)") }
    planTimer.invalidate(); progressIsClosed()

    let repairPlan = plan(action: "repair", channel: .experimental, version: "1.2.4",
                          installedVersion: "1.2.4", token: String(repeating: "c", count: 32))
    let cancelledInvocations = InvocationCount(), cancelledEffects = InvocationCount()
    var cancelTicks = 0
    let cancelTimer = Timer(timeInterval: 0.02, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard let window = application.modalWindow,
                  window.identifier?.rawValue == "packageSetupPlan" else { return }
            let controls = checkPlan(window, action: "Repair Amplifier", version: "1.2.4",
                                     installedVersion: "1.2.4", channel: .experimental)
            cancelTicks += 1
            if cancelTicks == 2 { controls.1.performClick(nil) }
        }
    }
    RunLoop.main.add(cancelTimer, forMode: .modalPanel)
    do {
        let result = try PackageApplication.perform(account: account) { decide in
            cancelledInvocations.increment()
            let decision = try decide(repairPlan)
            if decision == .confirm { cancelledEffects.increment() }
            precondition(decision == .cancel)
            return "cancelled"
        }
        precondition(result == "cancelled" && cancelledInvocations.value == 1
            && cancelledEffects.value == 0 && cancelTicks == 2,
            "Cancel must return only the original pre-effect decision, with no second setup")
    } catch { preconditionFailure("Plan cancellation check failed: \(error)") }
    cancelTimer.invalidate(); progressIsClosed()

    // The UI consumes this offered permission; it never discovers or changes
    // folder permissions itself. A new channel gets a new, unconsented plan.
    let privateFolderPlan = plan(action: "update", channel: .preview, version: "1.2.4",
        installedVersion: "1.2.2", token: String(repeating: "e", count: 32), requiresPrivateFolder: true)
    let ordinaryFolderPlan = plan(action: "update", channel: .recommended, version: "1.2.3",
        installedVersion: "1.2.2", token: String(repeating: "f", count: 32))
    for replan in [false, true] {
        let folderInvocations = InvocationCount(), folderDecisions = InvocationCount()
        var changedChannel = false
        let folderTimer = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = application.modalWindow,
                      window.identifier?.rawValue == "packageSetupPlan" else { return }
                let controls = checkPlan(window, action: "Update Amplifier",
                    version: changedChannel ? "1.2.3" : "1.2.4", installedVersion: "1.2.2",
                    channel: changedChannel ? .recommended : .preview, requiresPrivateFolder: !changedChannel)
                if replan && !changedChannel {
                    changedChannel = true
                    controls.2.selectItem(at: 1)
                    application.sendAction(controls.2.action!, to: controls.2.target, from: controls.2)
                } else { controls.0.performClick(nil) }
            }
        }
        RunLoop.main.add(folderTimer, forMode: .modalPanel)
        do {
            let result = try PackageApplication.perform(account: account) { decide in
                folderInvocations.increment()
                let first = try decide(privateFolderPlan); folderDecisions.increment()
                if replan {
                    precondition(first == .chooseChannel(.recommended))
                    let next = try decide(ordinaryFolderPlan); folderDecisions.increment()
                    precondition(next == .confirm, "A channel change must not carry earlier folder consent")
                    return next
                }
                precondition(first == .confirmPrivateFolder,
                             "Only the explicitly named folder action may return folder consent")
                return first
            }
            precondition(result == (replan ? .confirm : .confirmPrivateFolder)
                && folderInvocations.value == 1 && folderDecisions.value == (replan ? 2 : 1))
        } catch { preconditionFailure("Offered folder consent check failed: \(error)") }
        folderTimer.invalidate(); progressIsClosed()
    }

    let removal = try! RemovalPlan(data: JSONSerialization.data(withJSONObject: [
        "schemaVersion": 1, "event": "plan", "token": String(repeating: "a", count: 32),
        "ok": true, "kind": "consumer", "status": "planned", "action": "remove",
        "root": "/example/install", "home": "/example/data",
        "plan": ["schemaVersion": 1, "identity": String(repeating: "b", count: 64)],
        "canRemove": true, "deleteData": false, "canDeleteData": true,
        "softwarePaths": ["/example/install/bootstrap"], "dataPaths": ["/example/data/sessions.db"],
        "retainedPaths": ["/example/shared", "/example/workspace"], "scope": "per-user-host",
        "nativeApplicationRemoved": false, "message": "Remove only this account’s host.",
        "deleteDataMessage": "Only the listed local app database and session settings are optional. Shared history stays."
    ]), root: "/example/install", home: "/example/data")
    for scenario in ["cancel", "keep", "delete-cancel", "delete-confirm", "abort"] {
        var planShown = 0, confirmationShown = 0
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = application.modalWindow else { return }
                let buttons = descendants(window.contentView!).compactMap { $0 as? NSButton }
                if window.identifier?.rawValue == "packageRemovalPlan" {
                    planShown += 1
                    let cancel = buttons.first { $0.title == "Cancel" }!
                    let remove = buttons.first { $0.title == "Remove host" }!
                    let data = buttons.first { $0.identifier?.rawValue == "packageRemovalData" }!
                    precondition(data.state == .off && window.defaultButtonCell === cancel.cell,
                                 "Removal must keep data and default to Cancel")
                    if scenario == "abort" { application.abortModal() }
                    else if scenario == "cancel" { cancel.performClick(nil) }
                    else {
                        if scenario.hasPrefix("delete-") { data.state = .on }
                        remove.performClick(nil)
                    }
                } else if window.identifier?.rawValue == "packageRemovalDataConfirmation" {
                    confirmationShown += 1
                    let cancel = buttons.first { $0.title == "Cancel" }!
                    precondition(window.defaultButtonCell === cancel.cell)
                    if scenario == "delete-confirm" {
                        buttons.first { $0.title == "Delete listed records and remove" }!.performClick(nil)
                    } else { cancel.performClick(nil) }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        do {
            let answer = try PackageApplication.performRemoval(account: account) { decide in try decide(removal) }
            let expected: RemovalPlan.Decision = scenario == "keep" ? .keepData : scenario == "delete-confirm" ? .deleteLocalRecords : .cancel
            precondition(answer == expected && planShown == 1 && confirmationShown == (scenario.hasPrefix("delete-") ? 1 : 0),
                         "Only explicit double confirmation can authorize deleting the listed records")
        } catch { preconditionFailure("Removal presentation failed: \(error)") }
        timer.invalidate(); progressIsClosed()
    }

    // Exercise only the real app-owned confirmations. These synthetic offers
    // invoke no software removal, settings cleanup, OS approval or service.
    let softwareOffer = try! SoftwareRemovalOffer(token: String(repeating: "d", count: 32), uid: 501)
    for scenario in ["cancel", "checked-cancel", "abort", "keep", "toggle-off", "cleanup-unavailable",
                     "clear-cancel", "clear-abort", "clear-confirm"] {
        let canClearNativeSettings = scenario != "cleanup-unavailable"
        var firstShown = 0, secondShown = 0, timedOut = false
        let deadline = Date(timeIntervalSinceNow: 5)
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if Date() >= deadline { timedOut = true; application.abortModal(); return }
                guard let window = application.modalWindow else { return }
                let views = descendants(window.contentView!)
                let buttons = views.compactMap { $0 as? NSButton }
                let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
                let cancel = buttons.first { $0.title == "Cancel" }!
                precondition(window.defaultButtonCell === cancel.cell && cancel.keyEquivalent == "\r",
                             "Both shared removal choices must default to Cancel")
                if window.identifier?.rawValue == "sharedSoftwareRemoval" {
                    firstShown += 1
                    precondition(firstShown == 1 && secondShown == 0)
                    let remove = buttons.first { $0.title == "Remove for All Accounts" }!
                    let clear = buttons.first { $0.identifier?.rawValue == "sharedSoftwareRemovalSettings" }!
                    precondition(clear.state == .off && clear.isEnabled == canClearNativeSettings && remove.isEnabled
                        && remove.keyEquivalent.isEmpty,
                        "Native settings cleanup must begin unchecked; removal cannot become the default")
                    precondition(Set(buttons.filter { !$0.isHidden }.map(\.title)) == [
                        "Cancel", "Remove for All Accounts", "Also clear my native app settings and browser sign-ins"
                    ], "The displayed decision must not add an undisclosed acknowledgment control")
                    precondition(texts.contains("for every account") && texts.contains("Shared certificate trust stays")
                        && texts.contains("does not remove your host or its chats"))
                    if !canClearNativeSettings {
                        precondition(texts.contains("Pending or unconfirmed native messages")
                            && texts.contains("Native settings will stay in this account"))
                        clear.performClick(nil)
                        precondition(clear.state == .off && application.modalWindow === window,
                                     "Unavailable cleanup cannot be selected or block software-only removal")
                    }
                    if scenario.hasPrefix("clear-") || scenario == "checked-cancel" || scenario == "toggle-off" {
                        clear.performClick(nil)
                        precondition(clear.state == .on && application.modalWindow === window,
                                     "Checking the optional setting is not confirmation")
                    }
                    if scenario == "toggle-off" {
                        clear.performClick(nil)
                        precondition(clear.state == .off && application.modalWindow === window)
                    }
                    if scenario == "abort" { application.abortModal() }
                    else if scenario == "cancel" || scenario == "checked-cancel" { cancel.performClick(nil) }
                    else { remove.performClick(nil) }
                } else if window.identifier?.rawValue == "sharedSoftwareRemovalSettingsConfirmation" {
                    secondShown += 1
                    precondition(firstShown == 1 && secondShown == 1 && scenario.hasPrefix("clear-"))
                    let clear = buttons.first { $0.title == "Clear My Settings and Remove" }!
                    precondition(clear.isEnabled && clear.keyEquivalent.isEmpty)
                    precondition(Set(buttons.filter { !$0.isHidden }.map(\.title)) == ["Cancel", "Clear My Settings and Remove"])
                    precondition(texts.contains("for this account") && texts.contains("Pending or unconfirmed native messages and drafts prevent this option")
                        && texts.contains("Accepted native reply records may be cleared")
                        && texts.contains("host chats, workspaces, downloads, other browsers, remote grants and other accounts stay"))
                    if scenario == "clear-abort" { application.abortModal() }
                    else if scenario == "clear-confirm" { clear.performClick(nil) }
                    else { cancel.performClick(nil) }
                } else { preconditionFailure("Unexpected modal in the shared software removal check") }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        let answer = PackageApplication.confirmSoftwareRemoval(softwareOffer, canClearNativeSettings: canClearNativeSettings)
        timer.invalidate()
        let confirmed = ["keep", "toggle-off", "cleanup-unavailable", "clear-confirm"].contains(scenario)
        precondition(!timedOut && firstShown == 1 && secondShown == (scenario.hasPrefix("clear-") ? 1 : 0)
            && application.modalWindow == nil && answer.schemaVersion == 1 && answer.token == softwareOffer.token)
        precondition(answer.removeForAllAccounts == confirmed && answer.clearNativeSettings == (scenario == "clear-confirm"),
                     "Only both actual confirmations can authorize native settings cleanup; cancellation carries no consent")
    }

    let unavailablePlan = plan(action: nil, channel: .recommended, version: "1.2.3",
                               installedVersion: nil, token: String(repeating: "d", count: 32))
    do {
        _ = try PackageApplication.perform(account: account) { decide in try decide(unavailablePlan) }
        preconditionFailure("A nonconfirmable plan cannot become a forward action")
    } catch { }
    progressIsClosed()
    precondition(launchNotifications == 1)
    print("PASS: package launch, native default-button configuration/action and decision handler, canonical action/channel confirmation, offered folder consent, shared software removal and separate unchecked native settings confirmations, same-operation channel re-plan/cancellation and responsive progress with cleanup; physical Return/Enter delivery and foreground keyboard admission not exercised")
}
