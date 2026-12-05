#if os(macOS)
import AppKit
import Foundation
import PackageInstallerKit
import ClientCore
import Darwin

private let installedBundle = "/Library/Application Support/Amplifier Installer/Amplifier Installer.app"
private let trustDirectory = URL(fileURLWithPath: "/Library/Application Support/Amplifier Installer/Trust")

@MainActor private func alert(_ title: String, _ message: String) {
    _ = PackageApplication.shared
    let alert = NSAlert(); alert.messageText = title; alert.informativeText = message
    alert.addButton(withTitle: "OK"); NSApp.activate(ignoringOtherApps: true)
    _ = PackageApplication.present(alert)
}

@MainActor private func userInstall(channel requested: ReleaseChannel?, repair: RepairWitness? = nil) throws {
    let account = try PackageAccount.current()
    guard try PackageAccount.current() == account, let resources = Bundle.main.resourceURL else {
        throw PackageFailure.refused("The signed-in account changed before setup began.")
    }
    if repair != nil {
        _ = try OnlineBootstrap.repairResources(bundle: Bundle.main.bundleURL)
    }
    let report = try PackageApplication.perform(account: account) { decide in
        let report = try OnlineBootstrap.install(resources: resources, channel: requested, account: account, existing: repair, decide: decide)
        if let repair {
            // Ordinary same-account repair has no privileged parent. Its
            // existing trust must remain proved; never invent a TrustReply.
            try report.validate(for: account)
            if report.cancelled == true { throw PackageFailure.cancelled }
            guard report.ok else { throw PackageFailure.refused(report.message) }
            guard report.trust == nil, report.installation == repair.installation else {
                throw OnlineBootstrap.repairUnavailable
            }
        } else {
            try PackageProcess.send(report, to: .standardOutput)
            // The privileged owner deliberately sends no trust reply on cancellation.
            if report.cancelled == true { throw PackageFailure.cancelled }
            let reply = try JSONDecoder().decode(TrustReply.self, from: PackageProcess.readLine(.standardInput, maximum: 8192))
            guard reply.ok, report.ok else { throw PackageFailure.refused(reply.message) }
        }
        guard try PackageAccount.current() == account else { throw PackageFailure.refused("The account changed. Open Amplifier normally in the intended account.") }
        if let trust = report.trust, try !MachineTrust.verifyInstalled(trust) {
            throw PackageFailure.refused("Amplifier is installed, but this account's secure connection has not been confirmed. The existing installation and trust receipt are kept.")
        }
        if let installation = report.installation {
            // The setup choice already authorizes this exact local installation.
            // The native app rechecks it and alone writes its connection registry.
            try InstalledAppHandoff(installation).save()
        }
        return report
    }
    if report.canOpen {
        let prior = try InstalledAppHandoff.pending()
        let offerComputer = report.canOfferComputerSetup && (prior == nil || prior?.installation == report.installation) &&
            prior?.computerSetup == nil
        let completion = PackageApplication.finishInstallation(ready: report.ready, stopped: report.stopped,
                                                               offerComputerSetup: offerComputer)
        if let enabled = completion.computerAccess, let installation = report.installation, let operation = report.setupOperation {
            do {
                let setup = InstalledComputerSetup(operation: operation, enabled: enabled)
                try InstalledAppHandoff(installation, computerSetup: setup).saveFreshChoice()
            } catch {
                alert("Amplifier is installed", "Browser and app access could not be saved. Open Computers in Amplifier when you want to connect this Mac. No access request was repeated.")
            }
        }
        if completion.open {
            try openInstalledApplication(account: account, resources: resources)
        }
    } else { alert("Amplifier is installed", report.message) }
}

/// Called only after an explicit Open. The transport records Start admission
/// immediately before launch; an uncertain prior request can only be observed.
@MainActor private func openInstalledApplication(account: IntendedAccount, resources: URL) throws {
    if let pending = try InstalledAppHandoff.pending(), pending.reinstalledBy != nil,
       pending.reinstallStart != .completed {
        let action: HostSetupOperation.Action = pending.reinstallStart == .pending ? .start : .observe
        let result = try PackageApplication.perform {
            try OnlineBootstrap.continueInstallation(resources: resources, handoff: pending, account: account, action: action)
        }
        guard result.ready else {
            alert("Amplifier has not confirmed its start",
                  result.message ?? "The original request is kept. Open Amplifier again to check it; Start will not be repeated.")
            return
        }
    }
    guard try PackageAccount.current() == account,
          NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Amplifier.app")) else {
        throw PackageFailure.refused("Amplifier is installed. Open it from Applications in the intended account.")
    }
}

@MainActor private func userContinueInstallation(_ witness: RemovalWitness) throws {
    let account = try PackageAccount.current()
    let resources = try OnlineBootstrap.repairResources(bundle: Bundle.main.bundleURL)
    guard let pending = try InstalledAppHandoff.pending(), pending.installation == witness.installation,
          pending.removalPlanIdentity == nil, pending.reinstalledBy != nil else { throw OnlineBootstrap.repairUnavailable }
    // Reopen never starts a service. It first observes the exact saved handle.
    let result = try PackageApplication.perform {
        try OnlineBootstrap.continueInstallation(resources: resources, handoff: pending, account: account, action: .observe)
    }
    if !result.ready && (pending.reinstallStart != .pending || result.status != "installed" || !result.ok) {
        alert("Amplifier has not confirmed its start",
              result.message ?? "The original request is kept. Start will not be repeated automatically.")
        return
    }
    let choice = PackageApplication.finishInstallation(ready: result.ready, stopped: !result.ready, offerComputerSetup: false)
    if choice.open { try openInstalledApplication(account: account, resources: resources) }
}

private func privilegedInstall(channel: ReleaseChannel?) throws {
    guard geteuid() == 0, Bundle.main.bundleURL.path == installedBundle else {
        throw PackageFailure.refused("Open the signed Amplifier package with Apple Installer.")
    }
    let fence = try AccountFence()
    let executable = installedBundle + "/Contents/MacOS/AmplifierPackageInstaller"
    let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = fence.account.command(executable: executable, channel: channel)
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    let output = Pipe(), input = Pipe()
    let ended = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in ended.signal() }
    process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
    try fence.check(); try process.run()
    try output.fileHandleForWriting.close(); try input.fileHandleForReading.close()
    defer { try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close() }
    // This is a direct child created for this Installer attempt, not a recovered
    // PID. Timeouts preserve the user owner's result; they never signal a host.
    let received = DispatchSemaphore(value: 0)
    final class ReplyBox: @unchecked Sendable { var result: Result<Data, Error>? }
    let box = ReplyBox()
    DispatchQueue.global().async {
        box.result = Result { try PackageProcess.readLine(output.fileHandleForReading) }; received.signal()
    }
    guard received.wait(timeout: .now() + 2100) == .success, let result = box.result else {
        throw PackageFailure.refused("Setup has not confirmed completion. Its existing operation is kept; inspect it before another attempt.")
    }
    var cancelled = false
    do {
        let report = try JSONDecoder().decode(UserInstallReport.self, from: result.get())
        try report.validate(for: fence.account)
        try fence.check()
        cancelled = report.cancelled == true
        if !cancelled {
            guard report.ok else { throw PackageFailure.refused(report.message) }
            if let trust = report.trust {
                guard report.ready else { throw PackageFailure.refused("Setup has not confirmed that Amplifier is ready.") }
                try MachineTrust.install(trust, account: fence.account, directory: trustDirectory)
            }
            try PackageProcess.send(TrustReply(ok: true, message: report.message), to: input.fileHandleForWriting)
        }
    } catch {
        try? PackageProcess.send(TrustReply(ok: false, message: error.localizedDescription), to: input.fileHandleForWriting)
        throw error
    }
    // Keep Installer's outcome coupled to the user's actual leaf verification.
    if process.isRunning, ended.wait(timeout: .now() + 900) != .success {
        throw PackageFailure.refused("The user has not confirmed the final result. Open Amplifier normally to inspect it.")
    }
    if cancelled {
        guard process.terminationStatus == PackageFailure.cancelledExitStatus else {
            throw PackageFailure.refused("Setup did not confirm cancellation. Check its result before trying again.")
        }
        throw PackageFailure.cancelled
    }
    guard process.terminationStatus == 0 else { throw PackageFailure.refused("Amplifier's final connection check was not confirmed.") }
}

@MainActor private func userRemoval(_ witness: RemovalWitness, observeOnly: Bool) throws {
    let account = try PackageAccount.current()
    let resources = try OnlineBootstrap.repairResources(bundle: Bundle.main.bundleURL)
    let result = try PackageApplication.performRemoval(account: account) { decide in
        try OnlineBootstrap.removeHost(resources: resources, installation: witness.installation,
            account: account, observeOnly: observeOnly, decide: decide)
    }
    guard try PackageAccount.current() == account else {
        throw PackageFailure.refused("The signed-in account changed. Check removal in the intended account.")
    }
    alert(result.removed ? "This account’s host was removed" : "Removal is not confirmed",
          result.message + "\n\nAmplifier in Applications, other computers, saved native connections, login startup and Mac certificate trust are kept. This is not removal of the shared Mac application.")
}

@MainActor private func main() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["remove-software"] {
        try SoftwareRemoval.run()
        return
    }
    if arguments.count == 2, arguments[0] == "continue-setup" {
        try userContinueInstallation(RemovalWitness(data: Data(arguments[1].utf8)))
        return
    }
    if arguments.count == 2, ["remove-host", "observe-removal"].contains(arguments[0]) {
        try userRemoval(RemovalWitness(data: Data(arguments[1].utf8)), observeOnly: arguments[0] == "observe-removal")
        return
    }
    if arguments.count == 2, arguments[0] == "repair" {
        let witness = try RepairWitness(data: Data(arguments[1].utf8))
        try userInstall(channel: nil, repair: witness)
        return
    }
    if arguments.count == 2, arguments[0] == "remove-trust" {
        guard geteuid() == 0, Bundle.main.bundleURL.path == installedBundle else {
            throw PackageFailure.refused("Administrative cleanup must use the installed signed helper.")
        }
        let fence = try AccountFence(); try fence.check()
        try MachineTrust.remove(installationID: arguments[1], account: fence.account, directory: trustDirectory)
        exit(0)
    }
    let channel: ReleaseChannel?
    if arguments.count == 3, arguments[1] == "--channel", let selected = ReleaseChannel(rawValue: arguments[2]) { channel = selected }
    else if arguments.count == 1 { channel = nil }
    else { throw PackageFailure.refused("Open the signed Amplifier package with Apple Installer.") }
    switch arguments.first {
    case "install": try privilegedInstall(channel: channel)
    case "user-install": try userInstall(channel: channel)
    default: throw PackageFailure.refused("Unknown Installer action.")
    }
}
MainActor.assumeIsolated {
    do {
        let lease = try SoftwareUse.sharedAdmissionForCurrentExecutable()
        try withExtendedLifetime(lease) { try main() }
    }
    catch PackageFailure.cancelled {
        // Apple package scripts have no cancelled result. Keep a distinct
        // non-success exit and fixed explanation; never claim host readiness or
        // turn an explicit pre-effect Cancel into a native error alert.
        fputs(PackageFailure.cancelled.localizedDescription + "\n", stderr)
        exit(PackageFailure.cancelledExitStatus)
    }
    catch {
        if let diagnostic = SoftwareRemoval.admissionDiagnostic(error) { fputs(diagnostic + "\n", stderr) }
        if getuid() != 0 { alert("Setup needs attention", error.localizedDescription) }
        // Only a bounded public explanation reaches Installer's log.
        fputs(error.localizedDescription + "\n", stderr)
        exit(1)
    }
}
#else
import Foundation
fatalError("Apple Installer requires macOS.")
#endif
