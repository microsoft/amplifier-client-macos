#if os(macOS)
import Foundation
import CryptoKit
import Darwin
import ClientCore

/// A recovery record for one transient OS-trust operation, not a trust grant.
/// Full and standalone apps share it. A renewed offer cannot bypass an older
/// attempt for this host; only read-only verification runs during recovery.
final class TrustOperation {
    struct Record: Codable {
        var schemaVersion = 1
        let key: String
        let hostname: String
        let certificateSHA256: String
        // Retained schema name: helper exit only. OS authorization can outlive it.
        var settled = false
    }
    private let root: URL
    private let key: String
    private let hostname: String
    private let certificate: Data
    private let lock: Int32
    static var base: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Amplifier Host Setup/Trust", isDirectory: true)
    }
    init(key: String, hostname: String, certificate: Data, base: URL = base) throws {
        self.key = key; self.hostname = hostname; self.certificate = certificate
        let files = FileManager.default
        try files.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try files.attributesOfItem(atPath: base.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? UInt32 == getuid(),
              (attributes[.posixPermissions] as? Int ?? 0o777) & 0o077 == 0 else { throw HostSetupError.invalidPackage }
        let identity = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        root = base.appendingPathComponent(identity, isDirectory: true)
        lock = Darwin.open(base.appendingPathComponent(identity + ".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw HostSetupError.invalidPackage }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw HostSetupError.trustCheckRequired("This computer's connection is already being checked. Check again when that operation finishes.")
        }
    }
    deinit { flock(lock, LOCK_UN); close(lock) }
    private func write(_ record: Record) throws {
        let url = root.appendingPathComponent("operation.json")
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func existing() throws -> Record {
        let file = root.appendingPathComponent("operation.json")
        let facts = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard facts.isRegularFile == true, facts.isSymbolicLink != true, (facts.fileSize ?? 65537) <= 65536 else { throw HostSetupError.invalidPackage }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        guard record.schemaVersion == 1, record.key == key else { throw HostSetupError.invalidPackage }
        let certificate = root.appendingPathComponent("server.pem")
        let certFacts = try certificate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard certFacts.isRegularFile == true, certFacts.isSymbolicLink != true, (certFacts.fileSize ?? 32769) <= 32768,
              SHA256.hash(data: try Data(contentsOf: certificate)).map({ String(format: "%02x", $0) }).joined() == record.certificateSHA256
        else { throw HostSetupError.invalidPackage }
        return record
    }
    private func childProcessEnded() -> Bool? {
        guard let text = try? String(contentsOf: root.appendingPathComponent("active.pid"), encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return nil }
        // Observation only. Never kill a PID/group restored from a receipt.
        return !TransientHelper.groupExists(pid)
    }
    func perform(retrySettled: Bool, verify: (URL, String) throws -> Bool,
                 admitAttempt: () throws -> Void = {},
                 attempt: (URL) throws -> Void) throws {
        let files = FileManager.default
        var admitted = false
        if files.fileExists(atPath: root.path) {
            let facts = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard facts.isDirectory == true, facts.isSymbolicLink != true else { throw HostSetupError.invalidPackage }
            var record = try existing()
            // macOS can finish authorization after the requesting process exits.
            // Read actual trust even while that process is still unknown/alive.
            let trusted = try verify(root.appendingPathComponent("server.pem"), record.hostname)
            let childEnded = record.settled || childProcessEnded() == true
            if trusted {
                // A different hostname must still be verified by its own new
                // operation; this only settles the prior host's request.
                if record.hostname == hostname && record.certificateSHA256 == SHA256.hash(data: certificate).map({ String(format: "%02x", $0) }).joined() {
                    // A live helper may still reference its payload and files.
                    if childEnded { try files.removeItem(at: root) }
                    return
                }
            }
            guard childEnded else {
                throw HostSetupError.trustCheckRequired("Finish or cancel any macOS approval, then check this connection again. Its earlier request is still unresolved.")
            }
            // Do not offer a retry that this installation cannot safely make.
            try admitAttempt(); admitted = true
            record.settled = true; try write(record)
            guard retrySettled else {
                throw HostSetupError.trustRetryAvailable("This connection is not yet verified. Finish or cancel any macOS approval before trying the connection again.")
            }
            try files.removeItem(at: root)
        }
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard files.createFile(atPath: root.appendingPathComponent("server.pem").path, contents: certificate, attributes: [.posixPermissions: 0o600]) else { throw HostSetupError.invalidPackage }
        var record = Record(key: key, hostname: hostname,
                            certificateSHA256: SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined())
        record.settled = true
        try write(record)
        if try verify(root.appendingPathComponent("server.pem"), hostname) {
            try files.removeItem(at: root); return
        }
        // Validation here is read-only and precedes every new OS mutation.
        // A refusal cannot leave a fresh retry record for an unstarted import.
        do { if !admitted { try admitAttempt() } }
        catch { try files.removeItem(at: root); throw error }
        record.settled = false; try write(record)
        do {
            try attempt(root)
            record.settled = true; try write(record)
            try files.removeItem(at: root)
        } catch {
            if let unknown = error as? TransientHelper.Unconfirmed {
                record.settled = unknown.settled; try write(record)
                throw HostSetupError.trustCheckRequired("The connection is not yet confirmed. Finish or cancel any macOS approval, then check again. Amplifier will not repeat it automatically.")
            }
            // Record child lifetime only; an OS approval can remain pending
            // after a returned child or synchronous preparation/spawn failure.
            record.settled = childProcessEnded() ?? true; try write(record)
            if record.settled {
                throw HostSetupError.trustRetryAvailable("Browser access is not yet confirmed. Finish or cancel any macOS approval before trying the connection again.")
            }
            throw HostSetupError.trustCheckRequired("Finish or cancel any macOS approval, then check this connection again. Its earlier request is still unresolved.")
        }
    }
}
#endif
