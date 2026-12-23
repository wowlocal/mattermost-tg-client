import Foundation

/// Private, live profile data. The settings page keeps these in memory until it closes.
public struct RelayAgentProfile: Equatable {
    public let model: RelayAgentModelRoute?
    public let enabled: Int
    public let total: Int

    public init?(_ answer: [String: Any]) {
        guard let enabled = answer["enabled"] as? Int, let total = answer["total"] as? Int,
              enabled >= 0, enabled <= total, total <= 1000 else { return nil }
        self.model = RelayAgentModelRoute(answer["model"])
        self.enabled = enabled
        self.total = total
    }

    public static func matches(_ query: String, _ fields: String...) -> Bool {
        let combined = fields.joined(separator: " ")
        return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy {
            combined.localizedCaseInsensitiveContains(String($0))
        }
    }

    public struct Skill: Decodable, Equatable {
        public let id: String
        public let description: String
        public let category: String
        public var enabled: Bool
        public let locked: String?

        public var title: String {
            return self.id.split(separator: "/").last.map(String.init)?.replacingOccurrences(of: "-", with: " ") ?? self.id
        }

        public var update: [String: Any] { ["id": self.id, "enabled": self.enabled] }

        public func acknowledged(_ result: [String: Any]) -> Bool {
            struct Receipt: Decodable { let id: String; let enabled: Bool; let ok: Bool }
            guard let data = try? JSONSerialization.data(withJSONObject: result),
                  let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return false }
            return receipt.ok && receipt.id == self.id && receipt.enabled == self.enabled
        }
    }

    public struct Memory: Decodable, Equatable {
        public let id: String
        public let enabled: Bool
        public let entries: [String]
    }

    public static func skills(_ answer: [String: Any]) -> [Skill]? {
        guard let items = answer["skills"] as? [Any], items.count <= 1000,
              let data = try? JSONSerialization.data(withJSONObject: items),
              let rows = try? JSONDecoder().decode([Skill].self, from: data),
              rows.allSatisfy({ !$0.id.isEmpty }), Set(rows.map(\.id)).count == rows.count else { return nil }
        return rows
    }

    public static func memory(_ answer: [String: Any]) -> [Memory]? {
        guard let items = answer["groups"] as? [Any], items.count == 2,
              let data = try? JSONSerialization.data(withJSONObject: items),
              let groups = try? JSONDecoder().decode([Memory].self, from: data),
              Set(groups.map(\.id)) == ["user", "memory"],
              groups.allSatisfy({ $0.enabled || $0.entries.isEmpty }) else { return nil }
        return groups
    }
}
