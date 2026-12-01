// Test-only account password transport for the opted-in disposable hosted Mac.
// Python owns hosted admission and the durable submission fence. This helper
// never changes trust, authorization policy, or the login keychain.
import Darwin
import Foundation
import OpenDirectory

private enum Failure: Error {
    case validation
    case api(NSError)
}

private struct PasswordInput: Decodable {
    let account: String
    let uid: Int
    let home: String
    let fullName: String
    let runId: String
    let attempt: String
    let password: String
}

private func require(_ condition: Bool) throws {
    if !condition { throw Failure.validation }
}

private func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: pattern, options: .regularExpression) == value.startIndex..<value.endIndex
}

private func metadata(_ path: String) throws -> stat {
    var info = stat()
    try require(Darwin.lstat(path, &info) == 0)
    return info
}

private func metadata(_ descriptor: Int32) throws -> stat {
    var info = stat()
    try require(Darwin.fstat(descriptor, &info) == 0)
    return info
}

private func sameFile(_ left: stat, _ right: stat) -> Bool {
    left.st_dev == right.st_dev && left.st_ino == right.st_ino
        && left.st_uid == right.st_uid && left.st_mode == right.st_mode
        && left.st_nlink == right.st_nlink
}

private func privateInput(_ path: String) throws -> PasswordInput {
    try require(matches(path, "^/Users/runner/Library/Caches/AmplifierSetupUI/fresh-[a-f0-9]{32}/os-approval-password\\.json$"))
    let url = URL(fileURLWithPath: path)
    try require(url.resolvingSymlinksInPath().path == path)
    let parent = url.deletingLastPathComponent().path
    let namedParent = try metadata(parent)
    try require(namedParent.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
                && namedParent.st_uid == 501
                && namedParent.st_mode & mode_t(0o7777) == 0o700)
    let directory = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    try require(directory >= 0)
    defer { _ = Darwin.close(directory) }
    let openedParent = try metadata(directory)
    try require(sameFile(namedParent, openedParent))
    let file = Darwin.openat(directory, "os-approval-password.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    try require(file >= 0)
    defer { _ = Darwin.close(file) }
    let before = try metadata(file)
    try require(before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
                && before.st_uid == 501 && before.st_nlink == 1
                && before.st_mode & mode_t(0o7777) == 0o600
                && before.st_size > 0 && before.st_size <= 4096)

    // Read through the checked handle with a fixed bound, including a byte to
    // detect growth. No path-based Foundation read can follow a replacement.
    var bytes = [UInt8](repeating: 0, count: 4097)
    var total = 0
    var interruptions = 0
    while total < bytes.count {
        let remaining = bytes.count - total
        let count = bytes.withUnsafeMutableBytes { buffer in
            Darwin.read(file, buffer.baseAddress!.advanced(by: total), remaining)
        }
        if count < 0 && errno == EINTR {
            interruptions += 1
            try require(interruptions <= 3)
            continue
        }
        try require(count >= 0)
        if count == 0 { break }
        total += count
    }
    let after = try metadata(file)
    let namedFile = try metadata(path)
    let finalParent = try metadata(parent)
    try require(total == Int(before.st_size) && sameFile(before, after)
                && sameFile(after, namedFile) && sameFile(openedParent, finalParent)
                && after.st_size == before.st_size
                && after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
                && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
                && after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec
                && after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
                && url.resolvingSymlinksInPath().path == path)
    let data = Data(bytes.prefix(total))
    let input: PasswordInput
    do {
        let object = try JSONSerialization.jsonObject(with: data)
        guard let fields = object as? [String: Any],
              Set(fields.keys) == Set(["account", "uid", "home", "fullName", "runId", "attempt", "password"])
        else { throw Failure.validation }
        input = try JSONDecoder().decode(PasswordInput.self, from: data)
    } catch {
        throw Failure.validation
    }
    try require(input.account == "runner" && input.uid == 501 && input.home == "/Users/runner"
                && !input.fullName.isEmpty
                && matches(input.runId, "^[1-9][0-9]*$")
                && matches(input.attempt, "^[1-9][0-9]*$")
                && matches(input.password, "^Aa1![a-f0-9]{56}$"))
    return input
}

private func accountIdentity(_ input: PasswordInput, operation: String) throws {
    let console = try metadata("/dev/console")
    let home = try metadata(input.home)
    try require(console.st_uid == 501 && home.st_uid == 501
                && home.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
                && URL(fileURLWithPath: input.home).resolvingSymlinksInPath().path == input.home)
    guard let entry = getpwuid(501), let name = entry.pointee.pw_name,
          let directory = entry.pointee.pw_dir, let gecos = entry.pointee.pw_gecos
    else { throw Failure.validation }
    let fullName = String(cString: gecos).components(separatedBy: ",")[0]
    try require(entry.pointee.pw_uid == 501 && String(cString: name) == input.account
                && String(cString: directory) == input.home && fullName == input.fullName)
    let environment = ProcessInfo.processInfo.environment
    if operation == "set" {
        try require(geteuid() == 0 && environment["SUDO_USER"] == "runner"
                    && environment["SUDO_UID"] == "501")
    } else {
        try require(getuid() == 501 && geteuid() == 501)
    }
}

private func api<T>(_ operation: () throws -> T) throws -> T {
    do { return try operation() }
    catch { throw Failure.api(error as NSError) }
}

private func run(_ arguments: [String], stage: inout String) throws -> [String: Any] {
    try require(arguments.count == 2)
    let operation = arguments[0]
    try require(operation == "set" || operation == "verify")
    let input = try privateInput(arguments[1])
    stage = "local-account-identity"
    try accountIdentity(input, operation: operation)
    let node = try api { try ODNode(session: ODSession.default(), name: "/Local/Default") }
    let record = try api {
        try node.record(withRecordType: kODRecordTypeUsers, name: input.account, attributes: nil)
    }
    let identifiers = try api { try record.values(forAttribute: kODAttributeTypeUniqueID) }
    let homes = try api { try record.values(forAttribute: kODAttributeTypeNFSHomeDirectory) }
    let names = try api { try record.values(forAttribute: kODAttributeTypeFullName) }
    guard let identifierStrings = identifiers as? [String], let homeStrings = homes as? [String],
          let nameStrings = names as? [String]
    else { throw Failure.validation }
    try require(record.recordName == input.account && identifierStrings == ["501"]
                && homeStrings == ["/Users/runner"] && nameStrings.contains(input.fullName))
    // Recheck the signed-in account before the one requested password operation.
    try accountIdentity(input, operation: operation)
    if operation == "set" {
        stage = "change-account-password"
        // Apple permits nil oldPassword when the caller has proper permissions.
        try api { try record.changePassword(nil, toPassword: input.password) }
    } else {
        stage = "verify-account-password"
        try api { try record.verifyPassword(input.password) }
    }
    return ["ok": true, "operation": operation, "uid": 501, "account": "runner"]
}

private var stage = "private-input"
private var result: [String: Any]
do {
    result = try run(Array(CommandLine.arguments.dropFirst()), stage: &stage)
} catch Failure.api(let error) {
    result = ["ok": false, "stage": stage, "failureKind": "api-refusal"]
    if error.domain == "com.apple.OpenDirectory", Int32(exactly: error.code) != nil {
        result["errorDomain"] = "com.apple.OpenDirectory"
        result["errorCode"] = error.code
    }
} catch {
    result = ["ok": false, "stage": stage, "failureKind": "validation-refusal"]
}
// Only fixed source-owned fields and a bounded numeric OD error code leave here.
// Never print a caught error, its description, userInfo, or private input.
if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
   let text = String(data: data, encoding: .utf8) {
    print(text)
} else {
    print("{\"ok\":false,\"stage\":\"private-input\",\"failureKind\":\"validation-refusal\"}")
}
