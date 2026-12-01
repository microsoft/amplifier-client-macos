#if os(macOS)
import Foundation
import Security
import ClientCore

/// Read-only inspection of an exact CA. Every new import separately requires
/// Unified's offer validator. Native TLS verification also accepts hostname-scoped rules
/// which Chromium deliberately ignores.
enum BrowserTrust {
    static func certificate(_ pem: Data) throws -> SecCertificate {
        guard let text = String(data: pem, encoding: .ascii),
              let der = Data(base64Encoded: text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw HostSetupError.invalidPackage
        }
        return certificate
    }

    static func userSettings(_ certificate: SecCertificate) throws -> [[String: Any]]? {
        try settings(certificate, domain: .user)
    }

    static func settings(_ certificate: SecCertificate, domain: SecTrustSettingsDomain) throws -> [[String: Any]]? {
        var settings: CFArray?
        let status = SecTrustSettingsCopyTrustSettings(certificate, domain, &settings)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let rows = settings as? [[String: Any]] else {
            throw HostSetupError.trustCheckRequired("macOS could not check this connection's browser trust. Check again before trying another request.")
        }
        return rows
    }

    static func browserSettings(_ certificate: SecCertificate) throws -> [[String: Any]]? {
        // Installer can write the approved machine-wide rule. A rule in either
        // domain is only a candidate: effective leaf/hostname verification below
        // still honors a user's overriding denial or other trust restriction.
        let user = try userSettings(certificate) ?? []
        let admin = try settings(certificate, domain: .admin) ?? []
        return user + admin
    }

    static func compatibleSSLRule(_ row: [String: Any]) -> Bool {
        // These constraints can make a macOS-only success insufficient for a
        // browser. We recognize the SSL-only shape written by our importer.
        guard row[kSecTrustSettingsPolicyString as String] == nil,
              row[kSecTrustSettingsApplication as String] == nil,
              row[kSecTrustSettingsKeyUsage as String] == nil,
              row[kSecTrustSettingsAllowedError as String] == nil,
              let rawPolicy = row[kSecTrustSettingsPolicy as String],
              CFGetTypeID(rawPolicy as CFTypeRef) == SecPolicyGetTypeID() else { return false }
        let policy = unsafeBitCast(rawPolicy as CFTypeRef, to: SecPolicy.self)
        guard let properties = SecPolicyCopyProperties(policy) as? [String: Any],
              (properties[kSecPolicyOid as String] as? String) == (kSecPolicyAppleSSL as String) else { return false }
        // An omitted result means trustRoot for a self-signed root. Actual leaf
        // verification remains necessary; a rule alone never grants readiness.
        if let result = row[kSecTrustSettingsResult as String] {
            guard let number = result as? NSNumber, CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID(),
                  number.intValue == 1 else { return false } // kSecTrustSettingsResultTrustRoot
        }
        return true
    }

    static func ready(root: Data, leaf: URL, hostname: String,
                      settings: (SecCertificate) throws -> [[String: Any]]? = browserSettings,
                      verifyLeaf: (URL, String) throws -> Bool) throws -> Bool {
        let exactRoot = try certificate(root)
        guard let rows = try settings(exactRoot), rows.contains(where: compatibleSSLRule) else { return false }
        return try verifyLeaf(leaf, hostname)
    }
}
#endif
