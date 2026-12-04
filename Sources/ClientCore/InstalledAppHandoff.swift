#if os(macOS)
import Foundation
import Darwin

/// An explicit fresh-setup choice. Its request survives a lost reply; reopening
/// can observe it, but cannot turn an uncertain request into another Connect.
public struct InstalledComputerSetup: Codable, Equatable, Sendable {
    public enum Choice: String, Codable, Sendable { case enabled, declined }
    public enum Phase: String, Codable, Sendable { case pending, submitted }
    public enum Mode: String, Sendable { case connect, observe }
    public let operation: HostSetupOperation
    public let requestId: String
    public let choice: Choice
    public let phase: Phase

    public init(operation: HostSetupOperation, enabled: Bool, requestId: String = UUID().uuidString.lowercased()) {
        self.operation = operation; self.requestId = requestId
        choice = enabled ? .enabled : .declined; phase = .pending
    }
    private init(operation: HostSetupOperation, requestId: String, choice: Choice, phase: Phase) {
        self.operation = operation; self.requestId = requestId; self.choice = choice; self.phase = phase
    }
    func valid(for installation: ManagedLocalInstallation) -> Bool {
        operation.valid && operation.id.utf8.count == 32 && operation.root == installation.root &&
            UUID(uuidString: requestId)?.uuidString.lowercased() == requestId &&
            (choice == .enabled || phase == .pending)
    }
    func submitted() -> Self {
        Self(operation: operation, requestId: requestId, choice: choice, phase: .submitted)
    }
    public func request(installation: ManagedLocalInstallation, mode: Mode) throws -> Data {
        guard valid(for: installation), choice == .enabled, phase == .submitted else {
            throw HostSetupError.invalidPackage
        }
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "action": "local-computer", "requestId": requestId,
            "operation": ["id": operation.id, "root": operation.root],
            "home": installation.home, "origin": installation.origin, "mode": mode.rawValue
        ], options: [.sortedKeys])
    }
}

public struct InstalledComputerSetupResult: Decodable, Sendable {
    public enum Status: String, Decodable, Sendable { case running, completed, unknown, unavailable }
    public let schemaVersion: Int
    public let action, requestId: String
    public let installation: ManagedLocalInstallation
    public let status: Status
    public let ready: Bool
    public let message: String

    public init(data: Data, installation: ManagedLocalInstallation, requestId: String) throws {
        guard data.count <= 32_768,
              let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys) == ["schemaVersion", "action", "requestId", "installation", "status", "ready", "message"],
              let target = fields["installation"] as? [String: Any],
              Set(target.keys) == ["root", "home", "origin"],
              target["root"] as? String == installation.root,
              target["home"] as? String == installation.home,
              target["origin"] as? String == installation.origin,
              let result = try? JSONDecoder().decode(Self.self, from: data),
              result.schemaVersion == 1, result.action == "local-computer",
              result.installation == installation, result.requestId == requestId,
              !result.message.isEmpty, result.message.utf8.count <= 4096,
              result.status != .unavailable || !result.ready else { throw HostSetupError.invalidPackage }
        self = result
    }
}

/// One transient setup input, not another connection catalog. Only the app
/// writes its registry; Installer leaves this input until that write succeeds.
public struct InstalledAppHandoff: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let installation: ManagedLocalInstallation
    public let computerSetup: InstalledComputerSetup?
    /// An original removal selection, not a second lifecycle journal. Only the
    /// canonical owner can observe or finish it. Native reopening never repeats.
    public let removalPlanIdentity: String?
    /// A deliberate, independently observed replacement install. Older access
    /// choices stay recorded but cannot issue Connect for this new operation.
    public let reinstalledBy: HostSetupOperation?
    public enum StartPhase: String, Codable, Sendable { case pending, submitted, completed }
    public let reinstallStart: StartPhase?
    public init(_ installation: ManagedLocalInstallation) {
        schemaVersion = 1; self.installation = installation; computerSetup = nil; removalPlanIdentity = nil; reinstalledBy = nil; reinstallStart = nil
    }
    public init(_ installation: ManagedLocalInstallation, computerSetup: InstalledComputerSetup) throws {
        guard computerSetup.valid(for: installation) else { throw Self.unavailable }
        schemaVersion = 1; self.installation = installation; self.computerSetup = computerSetup; removalPlanIdentity = nil; reinstalledBy = nil; reinstallStart = nil
    }
    private init(_ installation: ManagedLocalInstallation, computerSetup: InstalledComputerSetup?, removalPlanIdentity: String?,
                 reinstalledBy: HostSetupOperation? = nil, reinstallStart: StartPhase? = nil) {
        schemaVersion = 1; self.installation = installation; self.computerSetup = computerSetup
        self.removalPlanIdentity = removalPlanIdentity
        self.reinstalledBy = reinstalledBy
        self.reinstallStart = reinstallStart
    }
    public var canContinueComputerSetup: Bool {
        removalPlanIdentity == nil && (reinstalledBy == nil || reinstalledBy == computerSetup?.operation)
    }
    public func removalRequest() throws -> Data {
        guard let identity = removalPlanIdentity,
              identity.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil else { throw Self.unavailable }
        return try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "action": "remove-observe",
            "root": installation.root, "plan": ["schemaVersion": 1, "identity": identity]], options: [.sortedKeys])
    }
    public static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Amplifier for Mac/installed-computer.json")
    }
    private static var unavailable: HostSetupError {
        .incomplete("Amplifier could not confirm its saved setup information. Your installation is kept; open Settings to check this Mac.")
    }
    private static func directory(_ file: URL, create: Bool) throws -> Int32 {
        let parent = file.deletingLastPathComponent()
        if create {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if descriptor < 0, !create, errno == ENOENT { return -1 }
        guard descriptor >= 0 else { throw Self.unavailable }
        var value = stat()
        guard fstat(descriptor, &value) == 0, value.st_uid == getuid(), value.st_mode & 0o077 == 0 else {
            close(descriptor); throw Self.unavailable
        }
        return descriptor
    }
    private static func decode(_ handle: FileHandle) throws -> Self {
        var value = stat()
        guard fstat(handle.fileDescriptor, &value) == 0, value.st_uid == getuid(), value.st_nlink == 1,
              value.st_mode & S_IFMT == S_IFREG, value.st_mode & 0o077 == 0,
              value.st_size > 0, value.st_size <= 16_384,
              let data = try handle.read(upToCount: 16_385), data.count <= 16_384 else {
            throw Self.unavailable
        }
        guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys).isSubset(of: ["schemaVersion", "installation", "computerSetup", "removalPlanIdentity", "reinstalledBy", "reinstallStart"]),
              let target = fields["installation"] as? [String: Any],
              Set(target.keys) == ["root", "home", "origin"] else { throw Self.unavailable }
        if let setup = fields["computerSetup"] as? [String: Any] {
            guard Set(setup.keys) == ["operation", "requestId", "choice", "phase"],
                  let operation = setup["operation"] as? [String: Any],
                  Set(operation.keys) == ["id", "root"] else { throw Self.unavailable }
        }
        let result = try JSONDecoder().decode(Self.self, from: data)
        guard result.schemaVersion == 1,
              result.computerSetup?.valid(for: result.installation) != false else { throw Self.unavailable }
        if result.removalPlanIdentity != nil { _ = try result.removalRequest() }
        if let reinstalled = result.reinstalledBy {
            guard reinstalled.valid, reinstalled.root == result.installation.root, result.reinstallStart != nil,
                  let fields = fields["reinstalledBy"] as? [String: Any], Set(fields.keys) == ["id", "root"] else { throw Self.unavailable }
        } else { guard result.reinstallStart == nil else { throw Self.unavailable } }
        return result
    }
    private static func read(_ file: URL, directory: Int32) throws -> Self? {
        let descriptor = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw Self.unavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        return try decode(handle)
    }
    private static func withLockedCurrent<Value>(_ file: URL, directory: Int32,
        _ body: (Self, () throws -> Void) throws -> Value) throws -> Value {
        let descriptor = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Self.unavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Self.unavailable }
        func unchanged() throws {
            var held = stat(), named = stat()
            guard fstat(descriptor, &held) == 0,
                  fstatat(directory, file.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino,
                  held.st_nlink == 1, named.st_mode & S_IFMT == S_IFREG else { throw Self.unavailable }
        }
        try unchanged()
        let current = try decode(handle)
        return try body(current, unchanged)
    }
    public static func pending(at file: URL = Self.file) throws -> Self? {
        let parent = try directory(file, create: false)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        return try read(file, directory: parent)
    }
    public func save(to file: URL = Self.file) throws {
        let parent = try Self.directory(file, create: true)
        defer { close(parent) }
        if let pending = try Self.read(file, directory: parent) {
            // Repair and registration reopening cannot overwrite a prior
            // fresh-setup choice or an uncertain connection request.
            guard pending == self || (computerSetup == nil && pending.installation == installation) else {
                throw Self.unavailable
            }
            return
        }
        try write(to: file, directory: parent, replacing: false)
    }
    private func write(to file: URL, directory parent: Int32, replacing: Bool) throws {
        let temporary = ".installation-" + UUID().uuidString + ".json"
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.unavailable }
        defer { _ = unlinkat(parent, temporary, 0) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        try output.write(contentsOf: JSONEncoder().encode(self))
        try output.synchronize()
        guard renameatx_np(parent, temporary, parent, file.lastPathComponent, replacing ? 0 : UInt32(RENAME_EXCL)) == 0,
              fsync(parent) == 0 else { throw Self.unavailable }
    }
    public func removeAfterRegistration(at file: URL = Self.file) throws {
        // A successful registry write does not finish computer access setup.
        guard computerSetup?.choice != .enabled, removalPlanIdentity == nil,
              reinstallStart == nil || reinstallStart == .completed else { return }
        let parent = try Self.directory(file, create: false)
        guard parent >= 0 else { return }
        defer { close(parent) }
        guard try Self.read(file, directory: parent) != nil else { return }
        try Self.withLockedCurrent(file, directory: parent) { pending, unchanged in
            guard pending == self else { throw Self.unavailable }
            try unchanged()
            guard unlinkat(parent, file.lastPathComponent, 0) == 0, fsync(parent) == 0 else {
                throw Self.unavailable
            }
        }
    }
    /// Called only after the fresh completion alert returns the person's
    /// choice. A previously registered plain handoff may gain that choice once;
    /// Repair or another setup can never replace an existing decision.
    public func saveFreshChoice(at file: URL = Self.file) throws {
        guard let setup = computerSetup, setup.phase == .pending else { throw Self.unavailable }
        let parent = try Self.directory(file, create: true)
        defer { close(parent) }
        guard try Self.read(file, directory: parent) != nil else {
            try write(to: file, directory: parent, replacing: false)
            return
        }
        try Self.withLockedCurrent(file, directory: parent) { current, unchanged in
            if current == self { return }
            guard current.installation == installation, current.computerSetup == nil,
                  current.removalPlanIdentity == nil else { throw Self.unavailable }
            try unchanged()
            try write(to: file, directory: parent, replacing: true)
        }
    }
    public func admitComputerSetup(at file: URL = Self.file) throws -> (handoff: Self, mode: InstalledComputerSetup.Mode) {
        let parent = try Self.directory(file, create: false)
        guard parent >= 0 else { throw Self.unavailable }
        defer { close(parent) }
        return try Self.withLockedCurrent(file, directory: parent) { current, unchanged in
            guard current.installation == installation, current.canContinueComputerSetup, let intended = computerSetup,
                  let setup = current.computerSetup, setup.choice == .enabled,
                  setup.operation == intended.operation, setup.requestId == intended.requestId else { throw Self.unavailable }
            if setup.phase == .submitted { return (current, .observe) }
            guard current == self else { throw Self.unavailable }
            let admitted = try Self(installation, computerSetup: setup.submitted())
            try unchanged()
            try admitted.write(to: file, directory: parent, replacing: true)
            return (admitted, .connect)
        }
    }
    public func removeAfterComputerSetup(_ result: InstalledComputerSetupResult, at file: URL = Self.file) throws {
        guard canContinueComputerSetup, let setup = computerSetup, setup.phase == .submitted,
              result.installation == installation, result.requestId == setup.requestId,
              result.status == .completed, result.ready else { return }
        let parent = try Self.directory(file, create: false)
        guard parent >= 0 else { throw Self.unavailable }
        defer { close(parent) }
        guard try Self.read(file, directory: parent) != nil else { return }
        try Self.withLockedCurrent(file, directory: parent) { pending, unchanged in
            guard pending == self else { throw Self.unavailable }
            try unchanged()
            guard unlinkat(parent, file.lastPathComponent, 0) == 0, fsync(parent) == 0 else { throw Self.unavailable }
        }
    }
    /// Retain only the exact observed plan before sending its confirmation.
    /// Other fresh-setup choices are preserved; they acquire no permission to run.
    public func saveRemovalSelection(_ identity: String, at file: URL = Self.file) throws -> Self {
        let next = Self(installation, computerSetup: computerSetup, removalPlanIdentity: identity,
                        reinstalledBy: reinstalledBy, reinstallStart: reinstallStart)
        _ = try next.removalRequest()
        let parent = try Self.directory(file, create: true)
        defer { close(parent) }
        guard try Self.read(file, directory: parent) != nil else {
            try next.write(to: file, directory: parent, replacing: false)
            return next
        }
        return try Self.withLockedCurrent(file, directory: parent) { current, unchanged in
            guard current.installation == installation,
                  current.removalPlanIdentity == nil || current.removalPlanIdentity == identity else { throw Self.unavailable }
            if current.removalPlanIdentity == identity { return current }
            let saved = Self(installation, computerSetup: current.computerSetup, removalPlanIdentity: identity,
                             reinstalledBy: current.reinstalledBy, reinstallStart: current.reinstallStart)
            try unchanged(); try saved.write(to: file, directory: parent, replacing: true)
            return saved
        }
    }
    /// Only the explicit Installer flow supplies a completed new operation from
    /// matching frame/file/exit evidence. Health or a missing launcher is not proof.
    public func retireRemoval(after operation: HostSetupOperation, completed: HostSetupResult,
                              at file: URL = Self.file) throws {
        guard removalPlanIdentity != nil, operation.valid, operation.root == installation.root,
              completed.operation == operation, completed.kind == .consumer, completed.ok,
              completed.root == installation.root, completed.home == installation.home,
              completed.network?.origin == installation.origin, completed.canActivate != true,
              (completed.status == "ready" && completed.service?.ready == true && completed.service?.registered == true) ||
                (completed.status == "installed" && completed.service?.requested == false && completed.service?.ready == false &&
                 completed.service?.registered != nil) else {
            throw Self.unavailable
        }
        let parent = try Self.directory(file, create: false)
        guard parent >= 0 else { throw Self.unavailable }
        defer { close(parent) }
        try Self.withLockedCurrent(file, directory: parent) { current, unchanged in
            guard current == self, current.computerSetup?.operation != operation else { throw Self.unavailable }
            let next = Self(installation, computerSetup: current.computerSetup, removalPlanIdentity: nil,
                            reinstalledBy: operation, reinstallStart: completed.ready ? .completed : .pending)
            try unchanged(); try next.write(to: file, directory: parent, replacing: true)
        }
    }
    public func reinstallRequest(_ action: HostSetupOperation.Action) throws -> Data {
        guard removalPlanIdentity == nil, let operation = reinstalledBy, operation.valid,
              action == .observe || (action == .start && reinstallStart == .submitted) else { throw Self.unavailable }
        return try operation.request(action)
    }
    public func admitReinstallStart(at file: URL = Self.file) throws -> Self {
        let parent = try Self.directory(file, create: false)
        guard parent >= 0 else { throw Self.unavailable }
        defer { close(parent) }
        return try Self.withLockedCurrent(file, directory: parent) { current, unchanged in
            guard current == self, current.removalPlanIdentity == nil, current.reinstalledBy?.valid == true,
                  current.reinstallStart == .pending else { throw Self.unavailable }
            let admitted = Self(installation, computerSetup: computerSetup, removalPlanIdentity: nil,
                                reinstalledBy: reinstalledBy, reinstallStart: .submitted)
            try unchanged(); try admitted.write(to: file, directory: parent, replacing: true)
            return admitted
        }
    }
    public func completeReinstallStart(_ result: HostSetupResult, at file: URL = Self.file) throws {
        guard removalPlanIdentity == nil, reinstalledBy != nil, result.operation == reinstalledBy,
              result.ok, result.ready, result.status == "ready", result.root == installation.root,
              result.home == installation.home, result.network?.origin == installation.origin,
              result.service?.registered == true else { throw Self.unavailable }
        let parent = try Self.directory(file, create: false)
        guard parent >= 0 else { throw Self.unavailable }
        defer { close(parent) }
        try Self.withLockedCurrent(file, directory: parent) { current, unchanged in
            guard current == self else { throw Self.unavailable }
            let completed = Self(installation, computerSetup: computerSetup, removalPlanIdentity: nil,
                                 reinstalledBy: reinstalledBy, reinstallStart: .completed)
            try unchanged(); try completed.write(to: file, directory: parent, replacing: true)
        }
    }
}
#endif
