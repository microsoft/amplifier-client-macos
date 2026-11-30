import Foundation

/// Bonjour is an untrusted reachability hint, never a saved credential route.
public struct NearbyHostHint: Equatable {
    public let installationID: String
    public let origin: String
    public let name: String
    public init?(hostname: String, port: Int, properties: [String: Data]) {
        guard properties.count <= 8, properties.values.allSatisfy({ $0.count <= 256 }),
              let identity = properties["installationId"].flatMap({ String(data: $0, encoding: .utf8) }),
              identity.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
              properties["scheme"] == Data("https".utf8), (1...65535).contains(port) else { return nil }
        let host = hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
        guard host.lowercased() == "amplifier-" + identity + ".local" else { return nil }
        self.installationID = identity
        self.origin = "https://amplifier-" + identity + ".local:" + String(port)
        let label = properties["label"].flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let cleaned = NoticeText.plain(label, limit: 60)
        self.name = cleaned.isEmpty ? "Amplifier" : cleaned
    }
    public func matchesConnection(origin: String) -> Bool {
        guard let proposed = try? Endpoint(origin), let expected = try? Endpoint(self.origin) else { return false }
        return proposed == expected
    }
}

public struct NearbyHostChoice: Identifiable {
    public let id: String
    public let title: String
    public let saved: RegisteredService?
    public let hint: NearbyHostHint?
}

public enum NearbyHosts {
    public static func choices(saved: [RegisteredService], hints: [NearbyHostHint]) -> [NearbyHostChoice] {
        let groups = Dictionary(grouping: hints, by: \.installationID)
        // Conflicting origins for one advertised identity are not a route choice.
        let unique = groups.values.compactMap { rows -> NearbyHostHint? in
            Set(rows.map(\.origin)).count == 1 ? rows.first : nil
        }
        let known = saved.filter { $0.endpoint.url.scheme == "https" }
        let existing = known.map { service in
            let hint = unique.first { $0.matchesConnection(origin: service.address) }
            return NearbyHostChoice(id: service.id, title: service.displayName + (service.paused ? " · Disconnected" : " · Saved"),
                                    saved: service, hint: hint)
        }
        let unknown = unique.filter { hint in !known.contains { hint.matchesConnection(origin: $0.address) } }
            .sorted { $0.name == $1.name ? $0.origin < $1.origin : $0.name < $1.name }
            .map { hint in NearbyHostChoice(id: "nearby:" + hint.installationID,
                title: hint.name + " · Nearby · " + String(hint.installationID.suffix(6)), saved: nil, hint: hint) }
        return existing + unknown
    }
}
