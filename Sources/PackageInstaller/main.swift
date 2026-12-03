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

@MainActor private func userInstall(channel requested: ReleaseChannel?) throws {
    let account = try PackageAccount.current()
    let application = PackageApplication.shared
    let confirmation = NSAlert()
    confirmation.messageText = "Set up Amplifier for \(account.name)"
    confirmation.informativeText = "Set up Amplifier for this signed-in account. Your chats, settings and update preferences stay in place. If needed, Installer will allow this installation’s secure local connection for all users of this Mac."
    confirmation.addButton(withTitle: "Continue setup"); confirmation.addButton(withTitle: "Cancel")
    let channels = PackageChannelChoice(selected: requested)
    confirmation.accessoryView = channels.view; application.activate(ignoringOtherApps: true)
    guard PackageApplication.present(confirmation, cancelButton: 1) == .alertFirstButtonReturn else {
        guard try PackageAccount.current() == account else {
            throw PackageFailure.refused("The signed-in account changed before setup began.")
        }
        try PackageProcess.send(UserInstallReport.cancellation(account: account), to: .standardOutput)
        throw PackageFailure.cancelled
    }
    let channel = channels.selected
    guard try PackageAccount.current() == account, let resources = Bundle.main.resourceURL else {
        throw PackageFailure.refused("The signed-in account changed before setup began.")
    }
    let report = try PackageApplication.perform {
        let report = try OnlineBootstrap.install(resources: resources, channel: channel, account: account)
        try PackageProcess.send(report, to: .standardOutput)
        let reply = try JSONDecoder().decode(TrustReply.self, from: PackageProcess.readLine(.standardInput, maximum: 8192))
        guard reply.ok, report.ok else { throw PackageFailure.refused(reply.message) }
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
        let finish = NSAlert(); finish.messageText = report.ready ? "Amplifier is ready" : "Amplifier is installed"
        finish.informativeText = report.ready
            ? "Amplifier is in Applications. Closing a window keeps work running; Quit stops this Mac’s service after confirmation."
            : "Open Amplifier to start this Mac’s service. Choose Done to leave it stopped."
        finish.addButton(withTitle: "Open Amplifier"); finish.addButton(withTitle: "Done")
        // A stopped installation stays stopped on Return or Escape. Starting it
        // remains the explicit Open choice, never a trailing setup keystroke.
        if PackageApplication.present(finish, defaultButton: report.stopped ? 1 : 0,
                                      cancelButton: 1) == .alertFirstButtonReturn {
            guard NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Amplifier.app")) else {
                throw PackageFailure.refused("Amplifier is installed. Open it from Applications when you are ready.")
            }
        }
    } else { alert("Amplifier is installed", report.message) }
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

@MainActor private func main() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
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
    do { try main() }
    catch PackageFailure.cancelled {
        // Apple package scripts have no cancelled result. Keep a distinct
        // non-success exit and fixed explanation; never claim host readiness or
        // turn an explicit pre-effect Cancel into a native error alert.
        fputs(PackageFailure.cancelled.localizedDescription + "\n", stderr)
        exit(PackageFailure.cancelledExitStatus)
    }
    catch {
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
