import Foundation
import Security
import Darwin

// This check changes trust only in its explicitly disposable hosted Mac. It
// never uses an account password, changes authorization policy or exports stores.
let environment = ProcessInfo.processInfo.environment
guard environment["GITHUB_ACTIONS"] == "true", environment["RUNNER_ENVIRONMENT"] == "github-hosted",
      environment["AMPLIFIER_MACHINE_TRUST_CHECK"] == "1", geteuid() == 0,
      let runner = getpwnam("runner"), runner.pointee.pw_uid == 501,
      String(cString: runner.pointee.pw_dir) == "/Users/runner", CommandLine.arguments.count == 3 else {
    fputs("Use the explicit disposable hosted Mac trust check.\n", stderr); exit(2)
}
var console = stat()
guard stat("/dev/console", &console) == 0, console.st_uid == 501 else { exit(2) }
let fixtures = URL(fileURLWithPath: CommandLine.arguments[1])
let resultURL = URL(fileURLWithPath: CommandLine.arguments[2])
var result: [String: Any] = ["schemaVersion": 1, "ok": false, "phase": "preflight",
                           "administratorPasswordUITested": false, "modelCalled": false]
func save() throws {
    let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: resultURL, options: .atomic)
}
func require(_ value: Bool) throws { if !value { throw DER.invalid } }

func observe(_ certificate: SecCertificate) -> [String: Any] {
    var raw: CFArray?
    let status = SecTrustSettingsCopyTrustSettings(certificate, .admin, &raw)
    var view: [String: Any] = ["copyStatus": status]
    guard status == errSecSuccess, let rows = raw as? [[String: Any]] else { return view }
    view["rowCount"] = rows.count
    view["exactRule"] = MachineTrust.exactRule(rows)
    let allowed: Set<String> = [kSecTrustSettingsPolicy as String, kSecTrustSettingsPolicyName as String,
        kSecTrustSettingsResult as String, kSecTrustSettingsPolicyString as String,
        kSecTrustSettingsApplication as String, kSecTrustSettingsAllowedError as String,
        kSecTrustSettingsKeyUsage as String]
    view["rows"] = rows.prefix(8).map { row -> [String: Any] in
        var item: [String: Any] = ["knownKeys": row.keys.filter { allowed.contains($0) }.sorted(),
                                 "unknownKeyCount": row.keys.filter { !allowed.contains($0) }.count]
        if let number = row[kSecTrustSettingsResult as String] as? NSNumber {
            item["result"] = number.intValue
            item["resultIsBoolean"] = CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID()
        }
        if let name = row[kSecTrustSettingsPolicyName as String] {
            item["policyName"] = name as? String == "sslServer" ? "sslServer" : "other"
            item["policyNameIsString"] = name is String
        }
        if let policy = row[kSecTrustSettingsPolicy as String] {
            let isPolicy = CFGetTypeID(policy as CFTypeRef) == SecPolicyGetTypeID()
            item["policyIsSecPolicy"] = isPolicy
            if isPolicy {
                let properties = SecPolicyCopyProperties(unsafeBitCast(policy as CFTypeRef, to: SecPolicy.self)) as NSDictionary?
                item["policyIsSSL"] = properties?[kSecPolicyOid] as? String == kSecPolicyAppleSSL as String
                item["policyClient"] = (properties?[kSecPolicyClient] as? Bool).map { $0 as Any } ?? NSNull()
            }
        }
        return item
    }
    return view
}

// If macOS waits for consent, terminate only this owned test process. The last
// saved phase remains unknown; this timer never writes trust or retries it.
DispatchQueue.global().asyncAfter(deadline: .now() + 90) { _exit(124) }
var directory: URL?
do {
    let ca = try String(contentsOf: fixtures.appendingPathComponent("root.pem"), encoding: .ascii)
    let leaf = try String(contentsOf: fixtures.appendingPathComponent("leaf.pem"), encoding: .ascii)
    let account = try IntendedAccount(uid: 501, gid: UInt32(runner.pointee.pw_gid), name: "runner", home: "/Users/runner")
    let request = PublicTrustRequest(schemaVersion: 1, installationID: String(repeating: "a", count: 32),
        root: "/Users/runner/AmplifierTrustCheck", home: "/Users/runner/AmplifierTrustCheck/app",
        origin: "https://localhost:8941", caSHA256: MachineTrust.digest(Data(ca.utf8)), caPEM: ca, leafPEM: leaf)
    let certificate = try MachineTrust.validate(request)
    let keychain = try MachineTrust.systemKeychain()
    let before = observe(certificate)
    result["before"] = before
    result["certificateSHA256"] = MachineTrust.digest(SecCertificateCopyData(certificate) as Data)
    try require(before["copyStatus"] as? Int32 == errSecItemNotFound)
    try require(MachineTrust.storedCertificate(certificate, in: keychain) == nil)
    var template = Array("/private/tmp/amplifier-machine-trust-XXXXXX".utf8CString)
    guard let path = mkdtemp(&template) else { throw DER.invalid }
    let owned = URL(fileURLWithPath: String(cString: path)); directory = owned
    result["phase"] = "setting-trust"; try save()
    do { try MachineTrust.install(request, account: account, directory: owned) }
    catch {
        result["installErrorType"] = String(describing: type(of: error))
        if let failure = error as? PackageFailure { result["installError"] = failure.errorDescription }
    }
    do {
        let store = try RootReceiptStore(directory: owned)
        let receipt: MachineTrust.Receipt? = try store.read(request.installationID + ".json")
        result["receiptPhase"] = receipt?.phase ?? "absent"
        result["setStatus"] = receipt?.trustSettingsStatus.map { $0 as Any } ?? NSNull()
        result["owned"] = receipt?.owned ?? false
    }
    let observed = observe(certificate)
    result["afterSet"] = observed; result["phase"] = "observed-trust"; try save()
    try require(result["receiptPhase"] as? String == "installed")
    try require(result["setStatus"] as? Int32 == errSecSuccess && observed["copyStatus"] as? Int32 == errSecSuccess)
    try require(observed["exactRule"] as? Bool == true)
    try require(MachineTrust.verifyInstalled(request))
    result["effectiveLeafTrusted"] = true
    result["phase"] = "removing-owned-trust"; try save()
    try MachineTrust.remove(installationID: request.installationID, account: account, directory: owned)
    let removed = observe(certificate)
    result["afterRemove"] = removed
    let absent = try MachineTrust.storedCertificate(certificate, in: keychain) == nil
    result["exactCertificateRemoved"] = absent
    try require(removed["copyStatus"] as? Int32 == errSecItemNotFound && absent)
    try FileManager.default.removeItem(at: owned); directory = nil
    result["receiptDirectoryRemoved"] = true
    result["phase"] = "complete"; result["ok"] = true
} catch {
    result["failureType"] = String(describing: type(of: error))
    result["unconfirmedResourcesRetainedForHostedGuestDisposal"] = directory != nil
}
try save()
print("Machine trust roundtrip: \(result["ok"] as? Bool == true ? "passed" : "failed")")
exit(result["ok"] as? Bool == true ? 0 : 1)
