#if os(macOS)
import Foundation
import Darwin
import ClientCore
import HostSetupKit

/// Native carries only the selected registration. The canonical host owner
/// discovers paths, takes the repair lock and decides whether removal is safe.
public struct RemovalWitness: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let installation: ManagedLocalInstallation
    public init(_ installation: ManagedLocalInstallation) { schemaVersion = 1; self.installation = installation }
    public init(data: Data) throws {
        let value = try BootstrapFrame.object(data)
        guard data.count <= 16_384, BootstrapFrame.schema(value),
              Set(value.keys) == ["schemaVersion", "installation"],
              let local = value["installation"] as? [String: Any], Set(local.keys) == ["root", "home", "origin"],
              let root = local["root"] as? String, let home = local["home"] as? String,
              let origin = local["origin"] as? String else { throw BootstrapFrame.invalid }
        self.init(try ManagedLocalInstallation(root: root, home: home, origin: origin))
    }
    public func argument() throws -> String {
        let bytes = try JSONEncoder().encode(self)
        _ = try Self(data: bytes)
        guard let text = String(data: bytes, encoding: .utf8) else { throw BootstrapFrame.invalid }
        return text
    }
}

extension OnlineBootstrap {
    /// Quit observes an exact pending removal outside the deleted host. A nil
    /// snapshot means the canonical owner freshly confirmed its removal, not
    /// that native code inferred absence from a missing launcher or saved plan.
    public static func observeForQuit(_ installation: ManagedLocalInstallation,
                                     pending: InstalledAppHandoff?) throws -> InstalledHostSnapshot? {
        try observeForQuit(installation, pending: pending, readPending: { try InstalledAppHandoff.pending() },
            observeInstalled: { try HostSetupRunner.observeInstalled(at: URL(fileURLWithPath: $0.root)) },
            observeRemoval: { handoff in
                let account = try PackageAccount.current()
                let result = try removeHost(resources: repairResources(), installation: handoff.installation,
                    account: account, observeOnly: true, expectedHandoff: handoff,
                    decide: { _ in throw BootstrapFrame.invalid })
                guard try PackageAccount.current() == account else { throw BootstrapFrame.invalid }
                return result
            })
    }

    static func observeForQuit(_ installation: ManagedLocalInstallation, pending: InstalledAppHandoff?,
        readPending: () throws -> InstalledAppHandoff?,
        observeInstalled: (ManagedLocalInstallation) throws -> InstalledHostSnapshot,
        observeRemoval: (InstalledAppHandoff) throws -> RemovalResult) throws -> InstalledHostSnapshot? {
        guard try readPending() == pending else { throw BootstrapFrame.invalid }
        if let pending, pending.installation == installation, pending.removalPlanIdentity != nil {
            let result = try observeRemoval(pending)
            guard try readPending() == pending, result.root == installation.root, result.removed else {
                throw PackageFailure.refused("Amplifier could not confirm removal. Check its result before quitting; nothing was repeated.")
            }
            return nil
        }
        let observed = try observeInstalled(installation)
        guard try readPending() == pending, observed.installation == installation,
              observed.ready || observed.stopped else { throw CompanionError.changedService }
        return observed
    }

    public static func removalEntry(for installation: ManagedLocalInstallation, observeOnly: Bool = false) throws -> (application: URL, arguments: [String]) {
        _ = try PackageAccount.current()
        _ = try repairResources()
        return (installedInstaller, [observeOnly ? "observe-removal" : "remove-host", try RemovalWitness(installation).argument()])
    }
    public static func continuationEntry(for installation: ManagedLocalInstallation) throws -> (application: URL, arguments: [String]) {
        _ = try PackageAccount.current(); _ = try repairResources()
        return (installedInstaller, ["continue-setup", try RemovalWitness(installation).argument()])
    }

    static func removalArguments(bootstrap: URL, result: URL, installation: ManagedLocalInstallation,
                                 request: URL? = nil) -> [String] {
        var arguments = ["-B", "-I", bootstrap.path]
        if let request { arguments += ["--remove-request", request.path, "--json"] }
        else { arguments += ["--remove", "--destination", installation.root, "--confirm-pipe"] }
        return arguments + ["--result-file", result.path]
    }

    /// A pending original selection always takes the passive external path.
    /// It works after the host launcher has been removed and never sends remove
    /// a second time. The bootstrap owns its staged runtime until it exits.
    public static func removeHost(resources: URL, installation: ManagedLocalInstallation, account: IntendedAccount, observeOnly: Bool = false,
        expectedHandoff: InstalledAppHandoff? = nil,
        decide: @escaping @Sendable (RemovalPlan) throws -> RemovalPlan.Decision) throws -> RemovalResult {
        guard try PackageAccount.current() == account else { throw BootstrapFrame.invalid }
        let pending = try InstalledAppHandoff.pending()
        if let pending {
            guard pending.installation == installation else { throw BootstrapFrame.invalid }
        }
        guard !observeOnly || pending?.removalPlanIdentity != nil else { throw BootstrapFrame.invalid }
        guard expectedHandoff == nil || (observeOnly && pending == expectedHandoff) else { throw BootstrapFrame.invalid }
        let stage = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-Removal-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        var settled = false
        defer { if settled { try? FileManager.default.removeItem(at: stage) } }
        let (interpreter, bootstrap) = try preparedInterpreter(resources: resources, stage: stage, account: account)
        if let expectedHandoff {
            guard try InstalledAppHandoff.pending() == expectedHandoff else { throw BootstrapFrame.invalid }
        }
        let resultFile = stage.appendingPathComponent("result.json")
        let requestFile: URL?
        if let pending, pending.removalPlanIdentity != nil {
            let path = stage.appendingPathComponent("observe.json")
            let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw BootstrapFrame.invalid }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            try file.write(contentsOf: pending.removalRequest()); try file.synchronize()
            requestFile = path
        } else { requestFile = nil }
        let (frame, status) = try PackageProcess.exchange(interpreter.path,
            removalArguments(bootstrap: bootstrap, result: resultFile, installation: installation, request: requestFile),
            log: stage.appendingPathComponent("removal.log"), timeout: 1800) { input, output, deadline, running in
                func checkAccount() throws {
                    guard try PackageAccount.current() == account else {
                        throw PackageFailure.refused("The signed-in account changed. Removal will not be repeated; check its original result in the intended account.")
                    }
                }
                if requestFile != nil {
                    let data = try PackageProcess.readLine(output, deadline: deadline)
                    try checkAccount()
                    return data
                }
                return try removalExchange(input: input, output: output, deadline: deadline, running: running,
                    installation: installation, checkAccount: checkAccount, decide: decide, retain: { plan in
                        _ = try (pending ?? InstalledAppHandoff(installation)).saveRemovalSelection(plan.identity)
                    })
            }
        let file = try PackageProcess.readOwned(resultFile, limit: 1_048_576)
        let value = try confirmedRemovalResult(frame: frame, file: file, status: status)
        // The exact exited child and canonical result agree. Unknown keeps its
        // original selection and private stage; success/cancel can release it.
        settled = value["status"] as? String != "unknown"
        if value["status"] as? String == "cancelled" { throw PackageFailure.cancelled }
        guard ["removed", "unknown"].contains(value["status"] as? String ?? "") else {
            throw PackageFailure.refused(value["message"] as? String ?? "Removal has no confirmed result. Check the saved operation before trying again.")
        }
        return try RemovalResult(data: file, root: installation.root)
    }

    static func removalExchange(input: FileHandle, output: FileHandle, deadline: DispatchTime,
        running: () -> Bool, installation: ManagedLocalInstallation, checkAccount: () throws -> Void,
        decide: (RemovalPlan) throws -> RemovalPlan.Decision, retain: (RemovalPlan) throws -> Void) throws -> Data {
        var choice: RemovalPlan.Decision?
        while true {
            let data = try PackageProcess.readLine(output, deadline: deadline)
            let value = try BootstrapFrame.object(data)
            guard BootstrapFrame.schema(value) else { throw BootstrapFrame.invalid }
            switch value["event"] as? String {
            case "plan":
                guard choice == nil else { throw BootstrapFrame.invalid }
                let plan = try RemovalPlan(data: data, root: installation.root, home: installation.home)
                try checkAccount()
                guard running(), DispatchTime.now() < deadline else { throw BootstrapFrame.invalid }
                let decision = try decide(plan)
                let bytes = try plan.data(for: decision)
                try checkAccount()
                guard running(), DispatchTime.now() < deadline else { throw BootstrapFrame.invalid }
                if decision != .cancel { try retain(plan) }
                try checkAccount()
                // Lost writes/replies keep the prior selection. Reopen can only
                // observe; even a failure before admission never resends it.
                try input.write(contentsOf: bytes)
                choice = decision
            case "result":
                guard Set(value.keys) == ["schemaVersion", "event", "result"],
                      let result = value["result"] as? [String: Any], BootstrapFrame.schema(result),
                      let ok = BootstrapFrame.boolean(result["ok"]), let status = result["status"] as? String,
                      let message = result["message"] as? String, BootstrapFrame.message(message) else { throw BootstrapFrame.invalid }
                if status == "cancelled" {
                    guard choice == .cancel, ok, result["operation"] is NSNull,
                          Set(result.keys) == ["schemaVersion", "ok", "status", "operation", "message"] else { throw BootstrapFrame.invalid }
                } else if status == "removed" || status == "unknown" {
                    guard choice == .keepData || choice == .deleteLocalRecords else { throw BootstrapFrame.invalid }
                    let decoded = try RemovalResult(data: JSONSerialization.data(withJSONObject: result), root: installation.root)
                    guard !decoded.dataRemoved || choice == .deleteLocalRecords else { throw BootstrapFrame.invalid }
                } else { guard !ok && status == "failed" else { throw BootstrapFrame.invalid } }
                try checkAccount()
                return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            default: throw BootstrapFrame.invalid
            }
        }
    }

    static func confirmedRemovalResult(frame: Data, file: Data, status: Int32) throws -> [String: Any] {
        let result = try BootstrapFrame.object(frame), saved = try BootstrapFrame.object(file)
        guard BootstrapFrame.schema(result), let ok = BootstrapFrame.boolean(result["ok"]),
              let state = result["status"] as? String, ["removed", "unknown", "cancelled", "failed"].contains(state),
              let message = result["message"] as? String, BootstrapFrame.message(message),
              result["resultFileError"] == nil,
              try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) ==
                  JSONSerialization.data(withJSONObject: saved, options: [.sortedKeys]),
              status == (!ok ? 1 : (state == "removed" ? 0 : 2)) else { throw BootstrapFrame.invalid }
        return result
    }

    /// Existing online operation transport, separate from removal-only mode.
    /// An explicit Open admits Start only after all transport preparation.
    public static func continueInstallation(resources: URL, handoff: InstalledAppHandoff,
        account: IntendedAccount, action: HostSetupOperation.Action) throws -> HostSetupResult {
        try continueInstallation(handoff: handoff, action: action, at: InstalledAppHandoff.file,
            checkAccount: { guard try PackageAccount.current() == account else { throw BootstrapFrame.invalid } },
            prepareInterpreter: { stage in try preparedInterpreter(resources: resources, stage: stage, account: account) })
    }

    static func continueInstallation(handoff: InstalledAppHandoff, action: HostSetupOperation.Action,
        at handoffFile: URL, checkAccount: () throws -> Void,
        prepareInterpreter: (URL) throws -> (URL, URL)) throws -> HostSetupResult {
        try checkAccount()
        guard try InstalledAppHandoff.pending(at: handoffFile) == handoff,
              handoff.removalPlanIdentity == nil, let operation = handoff.reinstalledBy else { throw BootstrapFrame.invalid }
        let requestData: Data
        if action == .start {
            guard handoff.reinstallStart == .pending else { throw BootstrapFrame.invalid }
            // Encoding a private request does not issue it. Only the callback
            // immediately before the child launch may admit this exact Start.
            requestData = try operation.request(.start)
        } else { requestData = try handoff.reinstallRequest(action) }
        let stage = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-Continue-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        var settled = false
        defer { if settled { try? FileManager.default.removeItem(at: stage) } }
        let (interpreter, bootstrap) = try prepareInterpreter(stage)
        guard try InstalledAppHandoff.pending(at: handoffFile) == handoff else { throw BootstrapFrame.invalid }
        let request = stage.appendingPathComponent("continuation-request.json")
        let descriptor = open(request.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw BootstrapFrame.invalid }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        try output.write(contentsOf: requestData); try output.synchronize()
        let file = stage.appendingPathComponent("continuation-result.json")
        var current = handoff
        let (frame, status) = try PackageProcess.exchange(interpreter.path,
            ["-B", "-I", bootstrap.path, "--operation-request", request.path, "--json", "--result-file", file.path],
            log: stage.appendingPathComponent("continuation.log"), timeout: 1800, beforeLaunch: {
                try checkAccount()
                guard try InstalledAppHandoff.pending(at: handoffFile) == handoff else { throw BootstrapFrame.invalid }
                if action == .start { current = try handoff.admitReinstallStart(at: handoffFile) }
            }) { _, input, deadline, _ in
                try PackageProcess.readLine(input, deadline: deadline)
            }
        let data = try PackageProcess.readOwned(file, limit: 1_048_576)
        _ = try confirmedResult(frame: frame, file: data, status: status)
        try checkAccount()
        let result = try HostSetupResult(data: data, destination: URL(fileURLWithPath: operation.root))
        guard result.operation == operation else { throw BootstrapFrame.invalid }
        if result.ready { try current.completeReinstallStart(result, at: handoffFile) }
        settled = result.ok && ["installed", "ready"].contains(result.status)
        return result
    }
}
#endif
