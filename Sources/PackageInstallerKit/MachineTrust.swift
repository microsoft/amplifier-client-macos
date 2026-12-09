#if os(macOS)
import Foundation
import CryptoKit
import Security
import Darwin

public enum MachineTrust {
    // Security returns this key, but its symbol is not in the public Swift SDK.
    static let policyNameKey = "kSecTrustSettingsPolicyName"
    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func certificate(_ pem: String) throws -> (SecCertificate, Data) {
        let lines = pem.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        guard lines.first == "-----BEGIN CERTIFICATE-----", lines.last == "-----END CERTIFICATE-----",
              let data = Data(base64Encoded: lines.dropFirst().dropLast().joined()),
              data.count <= 32_768, let cert = SecCertificateCreateWithData(nil, data as CFData) else { throw DER.invalid }
        return (cert, data)
    }
    public static func validate(_ request: PublicTrustRequest, now: Date = Date()) throws -> SecCertificate {
        let hostname = try request.hostname()
        guard digest(Data(request.caPEM.utf8)) == request.caSHA256 else { throw DER.invalid }
        let (ca, caDER) = try certificate(request.caPEM)
        let (leaf, leafDER) = try certificate(request.leafPEM)
        let shape = try CertificateShape(caDER)
        try shape.validateRoot(stableName: request.stableName, now: now)
        try CertificateShape(leafDER).validateLeaf(now: now)
        guard let key = SecCertificateCopyKey(ca),
              let attributes = SecKeyCopyAttributes(key) as? [String: Any],
              (attributes[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue == 4096,
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                  Data(shape.tbs.encoded) as CFData, shape.signature as CFData, nil) else { throw DER.invalid }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates([leaf, ca] as CFArray,
                  SecPolicyCreateSSL(true, hostname as CFString), &trust) == errSecSuccess,
              let trust, SecTrustSetAnchorCertificates(trust, [ca] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, now as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil), SecTrustGetCertificateCount(trust) == 2 else { throw DER.invalid }
        return ca
    }
    static func settings(_ certificate: SecCertificate) throws -> [[String: Any]]? {
        var settings: CFArray?
        let status = SecTrustSettingsCopyTrustSettings(certificate, .admin, &settings)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let rows = settings as? [[String: Any]] else {
            throw PackageFailure.refused("macOS could not inspect the machine-wide trust result. No new request was made.")
        }
        return rows
    }
    static func systemSSLTrust(_ certificates: [SecCertificate], hostname: String) throws -> SecTrust {
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateSSL(true, hostname as CFString), &trust) == errSecSuccess,
              let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { throw DER.invalid }
        // No supplied anchors: this checks the user's effective OS trust, which
        // can override the admin rule. Browser sign-in is qualified separately.
        return trust
    }
    public static func verifyInstalled(_ request: PublicTrustRequest) throws -> Bool {
        let hostname = try request.hostname()
        let (leaf, _) = try certificate(request.leafPEM)
        return SecTrustEvaluateWithError(try systemSSLTrust([leaf], hostname: hostname), nil)
    }
    static func existingConnectionTrust(_ ca: Data, _ leaf: Data, _ hostname: String) throws -> Bool {
        try existingConnectionTrust(ca, leaf, hostname, evaluate: { SecTrustEvaluateWithError($0, nil) })
    }
    static func existingConnectionTrust(_ ca: Data, _ leaf: Data, _ hostname: String,
        evaluate: (SecTrust) -> Bool) throws -> Bool {
        guard let caPEM = String(data: ca, encoding: .ascii),
              let leafPEM = String(data: leaf, encoding: .ascii) else { throw DER.invalid }
        let (rootCertificate, rootDER) = try certificate(caPEM)
        let (leafCertificate, leafDER) = try certificate(leafPEM)
        // These are chain-building inputs, never trusted anchors. Effective
        // system trust must accept this exact hostname before its chain binds
        // the retained connection. A failed evaluation can also expose a chain.
        let trust = try systemSSLTrust([leafCertificate, rootCertificate], hostname: hostname)
        guard evaluate(trust), let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              chain.count > 1, let first = chain.first, let last = chain.last else { return false }
        return SecCertificateCopyData(first) as Data == leafDER && SecCertificateCopyData(last) as Data == rootDER
    }
    static func exactRule(_ rows: [[String: Any]]) -> Bool {
        guard rows.count == 1 else { return false }
        let row = rows[0]
        let required: Set<String> = [kSecTrustSettingsPolicy as String, kSecTrustSettingsResult as String]
        // Security persists the name from SecPolicy and includes it on readback.
        // It is part of the SSL-server rule, not an additional trust permission.
        guard Set(row.keys) == required || Set(row.keys) == required.union([policyNameKey]) else { return false }
        if let name = row[policyNameKey], name as? String != "sslServer" { return false }
        guard
              let result = row[kSecTrustSettingsResult as String] as? NSNumber,
              CFGetTypeID(result as CFTypeRef) != CFBooleanGetTypeID(), result.intValue == 1,
              let policy = row[kSecTrustSettingsPolicy as String],
              CFGetTypeID(policy as CFTypeRef) == SecPolicyGetTypeID() else { return false }
        let properties = SecPolicyCopyProperties(unsafeBitCast(policy as CFTypeRef, to: SecPolicy.self)) as NSDictionary?
        guard properties?[kSecPolicyOid] as? String == kSecPolicyAppleSSL as String else { return false }
        // Security omits the client flag for a server policy, including its
        // reconstructed readback. Only a true client flag changes that meaning.
        if let client = properties?[kSecPolicyClient] {
            return CFGetTypeID(client as CFTypeRef) == CFBooleanGetTypeID() && client as? Bool == false
        }
        return true
    }
    static func systemKeychain() throws -> SecKeychain {
        var keychain: SecKeychain?
        guard SecKeychainOpen("/Library/Keychains/System.keychain", &keychain) == errSecSuccess,
              let keychain else { throw PackageFailure.refused("macOS could not open its system certificate store.") }
        return keychain
    }
    static func storedCertificate(_ certificate: SecCertificate, in keychain: SecKeychain) throws -> SecCertificate? {
        // kSecUseKeychain is an ADD option. Searches must use the explicit
        // search list, then compare full DER rather than a display name.
        var result: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassCertificate,
            kSecMatchSearchList as String: [keychain], kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll]
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let certificates = result as? [SecCertificate], certificates.count <= 10_000 else {
            throw PackageFailure.refused("macOS could not inspect the exact system certificate store.")
        }
        let der = SecCertificateCopyData(certificate) as Data
        let matches = certificates.filter { SecCertificateCopyData($0) as Data == der }
        guard matches.count <= 1 else { throw DER.invalid }
        return matches.first
    }

    struct Receipt: Codable {
        let schemaVersion: Int
        let uid: UInt32
        let installationID, root, home, derSHA256, certificatePEM: String
        var phase: String
        let owned: Bool
        // Diagnostic only: neither this status nor its absence authorizes retry.
        var trustSettingsStatus: Int32? = nil
    }
    /// Installer is the authorization owner. There is no launch daemon or
    /// persistent elevation: the process exits with this installation attempt.
    public static func install(_ request: PublicTrustRequest, account: IntendedAccount,
                               directory: URL) throws {
        guard geteuid() == 0 else { throw PackageFailure.refused("Use Apple Installer to approve machine-wide certificate trust.") }
        let ca = try validate(request)
        let derHash = digest(SecCertificateCopyData(ca) as Data)
        let store = try RootReceiptStore(directory: directory)
        let filename = request.installationID + ".json"
        let saved: Receipt? = try store.read(filename)
        if let saved {
            guard saved.schemaVersion == 1, saved.uid == account.uid, saved.installationID == request.installationID,
                  saved.root == request.root, saved.home == request.home, saved.derSHA256 == derHash,
                  saved.certificatePEM == request.caPEM else {
                throw PackageFailure.refused("The saved certificate operation belongs to a different installation. Its trust was left unchanged.")
            }
        }
        if let settings = try settings(ca) {
            guard exactRule(settings) else { throw PackageFailure.refused("This certificate has different machine-wide trust settings. They were left unchanged.") }
            // An import may have completed before Installer lost its result.
            if var saved, saved.phase == "importing" { saved.phase = "installed"; try store.write(saved, name: filename) }
            return
        }
        guard saved == nil || saved?.phase == "removed" else {
            throw PackageFailure.refused("The earlier certificate operation has no confirmed result. Inspect its saved result before trying again.")
        }
        let keychain = try systemKeychain()
        // Record whether the exact certificate already exists. Removing a rule
        // must never remove an entry that Installer did not add.
        let query: [String: Any] = [kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: ca, kSecUseKeychain as String: keychain]
        let existing = try storedCertificate(ca, in: keychain)
        var receipt = Receipt(schemaVersion: 1, uid: account.uid, installationID: request.installationID,
            root: request.root, home: request.home, derSHA256: derHash, certificatePEM: request.caPEM,
            phase: "importing", owned: existing == nil)
        try store.write(receipt, name: filename) // Durable intent precedes both effects.
        if receipt.owned {
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
                throw PackageFailure.refused("The certificate import did not confirm its result. Its receipt has been kept.")
            }
        }
        let rule: [[String: Any]] = [[kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil),
                                     kSecTrustSettingsResult as String: 1]]
        let status = SecTrustSettingsSetTrustSettings(ca, .admin, rule as CFTypeRef)
        receipt.trustSettingsStatus = status; try store.write(receipt, name: filename)
        guard status == errSecSuccess,
              let actual = try settings(ca), exactRule(actual) else {
            throw PackageFailure.refused("Machine-wide trust did not confirm its result. Its receipt has been kept.")
        }
        receipt.phase = "installed"; try store.write(receipt, name: filename)
    }

    /// Explicit administrative cleanup uses the saved certificate bytes and
    /// exact identity. Never search by common name or alter another root.
    public static func remove(installationID: String, account: IntendedAccount, directory: URL) throws {
        guard geteuid() == 0, installationID.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else { throw DER.invalid }
        let store = try RootReceiptStore(directory: directory)
        let name = installationID + ".json"
        guard var saved: Receipt = try store.read(name), saved.schemaVersion == 1,
              saved.uid == account.uid, saved.installationID == installationID,
              saved.phase == "installed" || saved.phase == "removing" else { throw DER.invalid }
        let (ca, der) = try certificate(saved.certificatePEM)
        guard digest(der) == saved.derSHA256 else { throw DER.invalid }
        if let current = try settings(ca), !exactRule(current) {
            throw PackageFailure.refused("The certificate settings changed after installation. They were left unchanged.")
        }
        saved.phase = "removing"; try store.write(saved, name: name)
        let status = SecTrustSettingsRemoveTrustSettings(ca, .admin)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw DER.invalid }
        if saved.owned {
            let keychain = try systemKeychain()
            if let exact = try storedCertificate(ca, in: keychain) {
                let status = SecItemDelete([kSecClass as String: kSecClassCertificate,
                    kSecMatchItemList as String: [exact], kSecMatchSearchList as String: [keychain]] as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else { throw DER.invalid }
            }
        }
        saved.phase = "removed"; try store.write(saved, name: name)
    }
}
#endif
