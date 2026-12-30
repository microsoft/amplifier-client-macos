#if os(macOS)
import AppKit
import ClientCore
import PackageInstallerKit
import WorkspaceKit
import Darwin

/// Same-user app identity is required by Keychain, SMAppService and WebKit.
@MainActor enum NativeSettingsRemoval {
    static let argument = "--software-removal-user"
    static var failure: PackageFailure {
        .refused("Native settings or another operation could not be confirmed. Remaining data is kept; inspect the original result.")
    }
    static func run() async throws -> Int32 {
        let account = try PackageAccount.current()
        guard Bundle.main.bundleIdentifier == "com.microsoft.amplifier.macos",
              Bundle.main.bundleURL == SoftwareRemoval.application else { throw failure }
        let offer = try SoftwareRemovalOffer(data: PackageProcess.readLine(.standardInput, maximum: 8192, deadline: .now() + 30))
        guard offer.uid == account.uid else { throw failure }
        // Ordinary startup takes this same lock before its first state effect.
        let store = try NativeClientStore()
        var canClear = false
        if let records = try? store.snapshot() {
            do {
                let defaults = UserDefaults.standard
                _ = try ServiceRegistry.load(data: defaults.data(forKey: ServiceRegistry.defaultsKey),
                    legacyAddress: defaults.string(forKey: "endpoint"), legacyPaused: defaults.bool(forKey: "connectionPaused"))
                try NativeSettingsCleanup.validate(journal: records.files["journal.json"],
                    dismissals: records.files["dismissals.json"], hasHandoff: InstalledAppHandoff.pending() != nil)
                canClear = true
            } catch { /* Keep native data and still allow software-only removal. */ }
        }
        let decision = PackageApplication.confirmSoftwareRemoval(offer, canClearNativeSettings: canClear)
        try PackageProcess.send(decision, to: .standardOutput)
        guard decision.removeForAllAccounts else { return PackageFailure.cancelledExitStatus }
        try decision.validatePermission(PackageProcess.readLine(.standardInput, maximum: 8192, deadline: .now() + 30))
        try store.verify()
        guard try PackageAccount.current() == account else { throw failure }
        if decision.clearNativeSettings { try await clear(store: store, account: account) }
        try store.verify()
        guard try PackageAccount.current() == account else { throw failure }
        try PackageProcess.send(SoftwareRemovalUserResult(offer: offer, settingsCleared: decision.clearNativeSettings), to: .standardOutput)
        return 0
    }
    private static func clear(store: NativeClientStore, account: IntendedAccount) async throws {
        let defaults = UserDefaults.standard
        let domain = defaults.persistentDomain(forName: "com.microsoft.amplifier.macos") ?? [:]
        _ = try ServiceRegistry.load(data: defaults.data(forKey: ServiceRegistry.defaultsKey),
            legacyAddress: defaults.string(forKey: "endpoint"), legacyPaused: defaults.bool(forKey: "connectionPaused"))
        let original = try store.snapshot()
        try NativeSettingsCleanup.validate(journal: original.files["journal.json"], dismissals: original.files["dismissals.json"],
                                          hasHandoff: InstalledAppHandoff.pending() != nil)
        let login = LoginItemController(); login.setEnabled(false)
        guard !login.requested, login.error == nil else { throw failure }
        let workspaces = WorkspaceWindows()
        try await workspaces.clearNamedBrowserProfiles()
        try store.verify(original)
        guard try PackageAccount.current() == account, try InstalledAppHandoff.pending() == nil,
              NSDictionary(dictionary: defaults.persistentDomain(forName: "com.microsoft.amplifier.macos") ?? [:]).isEqual(to: domain) else { throw failure }
        // Includes accessible orphan records from an earlier registry-save
        // failure; no secret value is read and remote grants are not revoked.
        try await CredentialWork.runOffMain { try Keychain.removeNativeCredentials() }
        try store.removeSettingsRecords(original)
        defaults.removePersistentDomain(forName: "com.microsoft.amplifier.macos")
        guard defaults.synchronize(),
              defaults.persistentDomain(forName: "com.microsoft.amplifier.macos")?.isEmpty != false else { throw failure }
    }
}
#endif
