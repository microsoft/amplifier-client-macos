import Foundation

/// Small bounded DER reader for the privileged importer's allowlist. Security
/// separately verifies signatures, dates and the actual leaf/hostname chain.
/// It never parses a path, imports a key or loads code from the user's home.
struct DER {
    let tag: UInt8
    let bytes: [UInt8]
    let encoded: [UInt8]

    static func parse(_ bytes: [UInt8]) throws -> DER {
        var offset = 0
        let value = try take(bytes, offset: &offset)
        guard offset == bytes.count else { throw invalid }
        return value
    }
    static var invalid: PackageFailure { .refused("The public certificate is not the constrained Amplifier identity.") }
    private static func take(_ data: [UInt8], offset: inout Int) throws -> DER {
        let start = offset
        guard data.count <= 32_768, offset + 2 <= data.count else { throw invalid }
        let tag = data[offset]; offset += 1
        let first = data[offset]; offset += 1
        var size = Int(first)
        if first & 0x80 != 0 {
            let count = Int(first & 0x7f)
            guard (1...2).contains(count), offset + count <= data.count, data[offset] != 0 else { throw invalid }
            size = 0
            for byte in data[offset..<offset + count] { size = (size << 8) | Int(byte) }
            offset += count
            guard size >= 128, count == 1 || size > 255 else { throw invalid }
        }
        guard offset + size <= data.count else { throw invalid }
        let content = Array(data[offset..<offset + size]); offset += size
        return DER(tag: tag, bytes: content, encoded: Array(data[start..<offset]))
    }
    func children(_ expected: UInt8) throws -> [DER] {
        guard tag == expected else { throw Self.invalid }
        var offset = 0, values: [DER] = []
        while offset < bytes.count { values.append(try Self.take(bytes, offset: &offset)) }
        return values
    }
}

struct CertificateShape {
    let tbs: DER
    let signature: Data
    let notBefore: Date
    let notAfter: Date
    private let extensions: [String: (Bool, DER)]

    init(_ der: Data) throws {
        let certificate = try DER.parse(Array(der)).children(0x30)
        guard certificate.count == 3 else { throw DER.invalid }
        tbs = certificate[0]
        let body = try tbs.children(0x30)
        // v3, serial, algorithm, issuer, validity, subject, SPKI, extensions.
        guard body.count == 8, body[0].encoded == [0xa0, 3, 2, 1, 2],
              body[2].encoded == certificate[1].encoded,
              certificate[1].encoded == [0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 1, 0x0b, 5, 0],
              certificate[2].tag == 3, certificate[2].bytes.first == 0 else { throw DER.invalid }
        signature = Data(certificate[2].bytes.dropFirst())
        let validity = try body[4].children(0x30)
        guard validity.count == 2 else { throw DER.invalid }
        notBefore = try Self.date(validity[0]); notAfter = try Self.date(validity[1])
        let wrapper = try body[7].children(0xa3)
        guard wrapper.count == 1 else { throw DER.invalid }
        var found: [String: (Bool, DER)] = [:]
        for item in try wrapper[0].children(0x30) {
            let fields = try item.children(0x30)
            guard (2...3).contains(fields.count), fields[0].tag == 6,
                  fields.last?.tag == 4 else { throw DER.invalid }
            let oid = fields[0].bytes.map { String(format: "%02x", $0) }.joined()
            let critical = fields.count == 3
            guard (!critical || fields[1].encoded == [1, 1, 255]), found[oid] == nil else { throw DER.invalid }
            found[oid] = (critical, try DER.parse(fields.last!.bytes))
        }
        extensions = found
    }
    private static func date(_ node: DER) throws -> Date {
        let format: String
        switch node.tag { case 0x17: format = "yyMMddHHmmss'Z'"; case 0x18: format = "yyyyMMddHHmmss'Z'"; default: throw DER.invalid }
        let parser = DateFormatter(); parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0); parser.dateFormat = format; parser.isLenient = false
        parser.twoDigitStartDate = Date(timeIntervalSince1970: -631_152_000) // X.509 UTCTime starts at 1950.
        guard let text = String(bytes: node.bytes, encoding: .ascii), text.last == "Z",
              text.count == (node.tag == 0x17 ? 13 : 15), let value = parser.date(from: text) else { throw DER.invalid }
        return value
    }
    func validateRoot(stableName: String, now: Date) throws {
        let body = try tbs.children(0x30)
        guard body[3].encoded == body[5].encoded else { throw DER.invalid }
        let name = try body[5].children(0x30)
        guard name.count == 1 else { throw DER.invalid }
        let set = try name[0].children(0x31)
        guard set.count == 1 else { throw DER.invalid }
        let attribute = try set[0].children(0x30)
        guard attribute.count == 2, attribute[0].encoded == [6, 3, 0x55, 4, 3],
              [UInt8(0x0c), 0x13].contains(attribute[1].tag),
              ["Amplifier Local CA", "Amplifier Unified Local CA"].contains(
                String(bytes: attribute[1].bytes, encoding: .utf8) ?? ""),
              now >= notBefore, now < notAfter,
              extensions["551d13"]?.0 == true,
              extensions["551d13"]?.1.encoded == [0x30, 6, 1, 1, 255, 2, 1, 0],
              extensions["551d0f"]?.0 == true,
              extensions["551d0f"]?.1.encoded == [3, 2, 1, 6],
              let constraint = extensions["551d1e"], constraint.0 else { throw DER.invalid }
        // Only the canonical root's exact four permitted names; no minimum,
        // maximum, excluded subtrees, wildcard, subnet or extra name form.
        let constraints = try constraint.1.children(0x30)
        guard constraints.count == 1 else { throw DER.invalid }
        let subtrees = try constraints[0].children(0xa0)
        var names: Set<Data> = []
        for subtree in subtrees {
            let fields = try subtree.children(0x30)
            guard fields.count == 1 else { throw DER.invalid }
            names.insert(Data([fields[0].tag] + fields[0].bytes))
        }
        let expected: Set<Data> = [Data([0x82] + Array("localhost".utf8)), Data([0x82] + Array(stableName.utf8)),
            Data([0x87, 127, 0, 0, 1, 255, 255, 255, 255]),
            Data([0x87] + Array(repeating: UInt8(0), count: 15) + [1] + Array(repeating: UInt8(255), count: 16))]
        guard subtrees.count == 4, names == expected,
              extensions.allSatisfy({ !$0.value.0 || ["551d13", "551d0f", "551d1e"].contains($0.key) }) else { throw DER.invalid }
    }

    func validateLeaf(now: Date) throws {
        guard now >= notBefore, now < notAfter,
              extensions["551d13"]?.0 == true, extensions["551d13"]?.1.encoded == [0x30, 0],
              extensions["551d0f"]?.1.encoded == [3, 2, 5, 0xa0],
              extensions["551d25"]?.1.encoded == [0x30, 0x0a, 6, 8, 0x2b, 6, 1, 5, 5, 7, 3, 1] else { throw DER.invalid }
    }
}
