import Foundation

/// A consequential step the bot asks the person to allow (docs/relay-browser-v2.md, 2.4): checkout, choosing a
/// contractor, sending, publishing, deleting. It travels as a `hand_over` whose args carry `confirm` (so the plugin's
/// hand-over record, watcher and end states carry it, and a client that does not know it shows an ordinary hand-over
/// with the message): «Разрешить один раз» ends it `done`, «Отклонить» `declined`.
public struct AgentConfirm: Hashable, Sendable {
    public struct Row: Hashable, Sendable {
        public var label: String
        public var value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public var title: String
    public var rows: [Row]
    public var effect: String
    /// checkout | choose | send | publish | delete | other.
    public var kind: String

    public static let maxRows = 6

    public init(title: String, rows: [Row], effect: String, kind: String) {
        self.title = title
        self.rows = rows
        self.effect = effect
        self.kind = kind
    }

    /// From the command's `confirm` argument (its JSON); nil without a title. Texts are the bot's: cleaned of
    /// invisible format characters (one site's name must not read as another's), whitespace collapsed, capped.
    public static func parse(json: String?) -> AgentConfirm? {
        guard let json, let data = json.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let title = clean(object["title"] as? String ?? "", 120)
        guard !title.isEmpty else {
            return nil
        }
        var rows: [Row] = []
        for raw in (object["rows"] as? [Any] ?? []).prefix(maxRows) {
            guard let row = raw as? [String: Any] else { continue }
            let label = clean(row["label"] as? String ?? "", 40)
            let value = clean((row["value"] as? String) ?? (row["value"].map { "\($0)" } ?? ""), 80)
            if !label.isEmpty || !value.isEmpty {
                rows.append(Row(label: label, value: value))
            }
        }
        let kinds: Set<String> = ["checkout", "choose", "send", "publish", "delete"]
        let kind = (object["kind"] as? String).flatMap { kinds.contains($0) ? $0 : nil } ?? "other"
        return AgentConfirm(title: title, rows: rows, effect: clean(object["effect"] as? String ?? "", 300), kind: kind)
    }

    static func clean(_ text: String, _ limit: Int) -> String {
        let scalars = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x200B ... 0x200F, 0x202A ... 0x202E, 0x2060 ... 0x2069, 0x061C, 0xFEFF:
                return false
            default:
                return true
            }
        }
        return AgentStepPhrase.clip(String(String.UnicodeScalarView(scalars)), limit)
    }
}
