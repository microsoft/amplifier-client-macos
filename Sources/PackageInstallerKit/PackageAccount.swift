#if os(macOS)
import Foundation
import SystemConfiguration
import Darwin

public enum PackageAccount {
    public static func console() throws -> IntendedAccount {
        var uid: uid_t = 0, gid: gid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) as String?,
              let entry = getpwuid(uid), let accountName = entry.pointee.pw_name,
              let home = entry.pointee.pw_dir, String(cString: accountName) == name,
              entry.pointee.pw_gid == gid else {
            throw PackageFailure.refused("Sign in to the intended Amplifier account and open Installer there.")
        }
        return try IntendedAccount(uid: uid, gid: gid, name: name, home: String(cString: home))
    }
    public static func current() throws -> IntendedAccount {
        guard getuid() == geteuid(), getuid() != 0 else {
            throw PackageFailure.refused("Amplifier setup must run as the intended user, not as administrator.")
        }
        let account = try console()
        guard account.uid == getuid(), account.gid == getgid(),
              FileManager.default.homeDirectoryForCurrentUser.path == account.home else {
            throw PackageFailure.refused("The signed-in account changed. Close Installer and start again in the intended account.")
        }
        return account
    }
}

/// Any observed console-session change invalidates this attempt, even if the
/// original account later returns to the foreground. It never retargets work.
public final class AccountFence {
    public let account: IntendedAccount
    private let lock = NSLock()
    private var changed = false
    private var store: SCDynamicStore?
    private let queue = DispatchQueue(label: "com.microsoft.amplifier.installer-account")
    public init() throws {
        account = try PackageAccount.console()
        var context = SCDynamicStoreContext(version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "Amplifier Installer" as CFString, { _, _, pointer in
            guard let pointer else { return }
            let owner = Unmanaged<AccountFence>.fromOpaque(pointer).takeUnretainedValue()
            owner.lock.lock(); owner.changed = true; owner.lock.unlock()
        }, &context)
        guard let store, SCDynamicStoreSetNotificationKeys(store, ["State:/Users/ConsoleUser"] as CFArray, nil),
              SCDynamicStoreSetDispatchQueue(store, queue), try PackageAccount.console() == account else { throw DER.invalid }
    }
    deinit { if let store { SCDynamicStoreSetDispatchQueue(store, nil) }; queue.sync {} }
    public func check() throws {
        queue.sync {}
        lock.lock(); let changed = self.changed; lock.unlock()
        guard !changed, try PackageAccount.console() == account else {
            throw PackageFailure.refused("The signed-in account changed. The installation result is kept; no new trust request was made.")
        }
    }
}
#endif
