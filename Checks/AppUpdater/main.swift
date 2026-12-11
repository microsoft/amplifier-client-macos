import AppKit
import Darwin
import Foundation
import WorkspaceKit

// Exercise the real AppUpdater without starting Sparkle or opening a window.
// Each preparation is released explicitly so an old result cannot hide a race.
@MainActor private final class PreparationQueue {
    private(set) var calls = 0
    private var pending: [CheckedContinuation<WorkspaceRestartPreparation, Never>] = []

    func prepare() async -> WorkspaceRestartPreparation {
        calls += 1
        return await withCheckedContinuation { pending.append($0) }
    }

    func finish(_ result: WorkspaceRestartPreparation) {
        precondition(!pending.isEmpty, "A preparation must be active before it completes")
        pending.removeFirst().resume(returning: result)
    }
}

@MainActor private func until(_ description: String, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
        precondition(Date() < deadline, "Timed out: " + description)
        await Task.yield()
    }
}

@MainActor private func retainedContinuation() async {
    let updater = AppUpdater()
    let preparation = PreparationQueue()
    var installs = 0, channelReads = 0, shownWindows = 0
    var refusals: [WorkspaceRestartRefusal] = []
    updater.prepareRelaunch = { await preparation.prepare() }
    updater.showRelaunchRefusal = { refusals.append($0) }
    updater.readChannel = { _ in
        channelReads += 1
        throw NSError(domain: "SyntheticUpdateCheck", code: 1)
    }
    precondition(updater.updateMenuTitle == "Check for Updates…")
    precondition(!updater.resumePendingInstall(), "An empty continuation must leave normal Settings entry available")

    let blocked = WorkspaceRestartRefusal(.page(.unsavedEditor), windowTitle: "Example workspace",
                                         showWindow: { shownWindows += 1 })
    let blockedSummary = blocked.message + " Choose Amplifier → Continue Update when you’re ready."
    updater.postponeInstall { installs += 1 }
    await until("first preparation") { preparation.calls == 1 }
    precondition(updater.awaitingRelaunch && !updater.canCheck)
    precondition(updater.updateMenuTitle == "Continue Update…")
    precondition(updater.resumePendingInstall())
    updater.check()
    precondition(preparation.calls == 1, "Repeated activation must not overlap preparation")
    preparation.finish(.blocked(blocked))
    await until("first refusal") { updater.canCheck && refusals.count == 1 }
    precondition(updater.awaitingRelaunch && installs == 0 && !updater.relaunching)
    precondition(updater.relaunchRefusal?.reason == blocked.reason)
    precondition(updater.summary == blockedSummary)
    precondition(refusals[0].windowTitle == "Example workspace")
    precondition(shownWindows == 0, "Receiving a refusal must not discard or alter its workspace")
    refusals[0].showWindow?()
    precondition(shownWindows == 1, "The exact refusal must retain its existing window presentation")

    precondition(updater.resumePendingInstall(), "The visible Continue action must resume the original installer")
    await until("second preparation") { preparation.calls == 2 }
    preparation.finish(.blocked(blocked))
    await until("unchanged refusal") { updater.canCheck && refusals.count == 2 }
    precondition(updater.awaitingRelaunch && installs == 0)
    precondition(updater.relaunchRefusal?.reason == blocked.reason && updater.summary == blockedSummary)

    // Settings' existing Check action must use the same pending continuation,
    // not fall through to the Preview dialog or begin a fresh feed check.
    updater.check()
    await until("Check resumes pending preparation") { preparation.calls == 3 }
    preparation.finish(.ready)
    await until("original installer invoked") { installs == 1 && updater.relaunching }
    precondition(!updater.awaitingRelaunch && updater.relaunchRefusal == nil)
    precondition(updater.summary == "Reopening Amplifier to finish the update…")
    precondition(updater.updateMenuTitle == "Check for Updates…")
    precondition(!updater.resumePendingInstall() && installs == 1,
                 "A consumed continuation must never install twice")
    precondition(channelReads == 0 && refusals.count == 2)
}

@MainActor private func invalidatedPreparation(_ result: WorkspaceRestartPreparation) async {
    let updater = AppUpdater()
    let preparation = PreparationQueue()
    var installs = 0, refusals = 0
    updater.prepareRelaunch = { await preparation.prepare() }
    updater.showRelaunchRefusal = { _ in refusals += 1 }
    updater.postponeInstall { installs += 1 }
    await until("preparation before cycle invalidation") { preparation.calls == 1 }
    // Both Sparkle abort and non-relaunching cycle completion use this owner.
    updater.clearPendingInstall()
    precondition(!updater.awaitingRelaunch && updater.relaunchRefusal == nil)
    preparation.finish(result)
    await until("late preparation settled") { updater.canCheck }
    precondition(installs == 0 && refusals == 0 && !updater.relaunching,
                 "An old cycle must neither install nor publish a stale refusal")
    precondition(updater.updateMenuTitle == "Check for Updates…")
    precondition(!updater.resumePendingInstall())
}

@MainActor private func clearedRefusal() async {
    let updater = AppUpdater()
    let preparation = PreparationQueue()
    var installs = 0, refusals = 0
    updater.prepareRelaunch = { await preparation.prepare() }
    updater.showRelaunchRefusal = { _ in refusals += 1 }
    updater.postponeInstall { installs += 1 }
    await until("preparation before refusal cleanup") { preparation.calls == 1 }
    preparation.finish(.blocked(WorkspaceRestartRefusal(.connection)))
    await until("refusal before cycle end") { updater.canCheck && refusals == 1 }
    updater.clearPendingInstall()
    precondition(!updater.awaitingRelaunch && updater.relaunchRefusal == nil && installs == 0)
    precondition(updater.updateMenuTitle == "Check for Updates…")
    precondition(!updater.resumePendingInstall())
}

// Also bound a regression that accidentally enters a synchronous Preview alert
// instead of resuming the callback; actor polling cannot observe that return.
DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
    fputs("AppUpdater check did not finish; no updater was started.\n", stderr)
    _exit(124)
}
MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.prohibited)
    Task { @MainActor in
        await retainedContinuation()
        await invalidatedPreparation(.ready)
        await invalidatedPreparation(.blocked(WorkspaceRestartRefusal(.unavailable)))
        await clearedRefusal()
        print("PASS: real AppUpdater retains and resumes one installer, exposes Continue, preserves refusal, rejects stale completion and clears transient refusal")
        exit(0)
    }
}
NSApplication.shared.run()
