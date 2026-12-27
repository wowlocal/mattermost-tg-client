import Foundation

/// What a widget draws for a card, from its template and fields (docs/relay-home-widgets.md, D2). Pure; the SwiftUI
/// views only lay it out. The rules for `stat`/`progress`/`list` follow the Hub's card (infra/relay-browser/hub,
/// compact-lines.json: number text, tight units, step percent); the new templates follow home-vectors.json.
public struct RelayHomeContent: Equatable {
    public enum Tone: String, Equatable {
        case neutral
        case ok
        case warn
        case bad
        case info

        init(_ text: String?) {
            self = text.flatMap { Tone(rawValue: $0) } ?? .neutral
        }
    }

    public enum Visual: Equatable {
        case icon(String)
        case chart(String)
    }

    public struct Row: Equatable {
        public var label: String
        public var value: String?
        /// `ok`, `warn`, `bad`, `info`, nil: none.
        public var state: Tone?
    }

    public struct Side: Equatable {
        public var name: String
        public var score: Int
    }

    public enum Body: Equatable {
        /// The title alone (raw html, unknown template, or no value).
        case titleOnly
        /// `stat`: the value with its unit (`tight`: no space, «42%»), a caption, a delta with its trend, a spark.
        case stat(value: String, unit: String?, tight: Bool, caption: String?, delta: String?, trend: String?, spark: [Double])
        /// `progress`: the steps (≤ 6), the current one, the percent 0…100, the eta and caption.
        case progress(steps: [String], current: Int?, percent: Double?, eta: String?, caption: String?)
        /// `list`: rows (≤ 8 on a home card, ≤ 4 on a Hub card).
        case list(rows: [Row])
        /// `chart`: line or bars over the points (≤ 24), labels, the shown value.
        case chart(kind: String, points: [Double], labels: [String], value: String?, unit: String?, caption: String?)
        /// `note`: the text (lines), an optional moment («через 25 мин»), a caption.
        case note(lines: [String], when: Date?, caption: String?)
        /// `scoreboard`: two sides, the caption, who serves, the ± step.
        case scoreboard(sides: [Side], caption: String?, serving: Int?, step: Int)
        /// `snapshot` (and Apps widgets): the app's picture.
        case picture
    }

    public var title: String
    public var tone: Tone
    public var visual: Visual?
    public var body: Body

    public init(title: String, tone: Tone = .neutral, visual: Visual? = nil, body: Body) {
        self.title = title
        self.tone = tone
        self.visual = visual
        self.body = body
    }

    // MARK: Limits (the server's, read defensively)

    public static let maxSteps = 6
    public static let maxHubRows = 4
    public static let maxHomeRows = 8
    public static let maxPoints = 24
    public static let maxSpark = 12
    public static let maxNoteChars = 600
    static let tightUnits: Set<String> = ["%", "‰", "°", "°C", "°F", "°С"]

    /// The content of `item`.
    public static func make(_ item: RelayHomeItem) -> RelayHomeContent {
        if item.kind == .app {
            return RelayHomeContent(title: item.title, body: .picture)
        }
        return self.make(title: item.title, template: item.template, fields: item.fields, visual: item.visual, home: item.placement == "home")
    }

    public static func make(title widgetTitle: String, template: String?, fields: String?, visual: String?, home: Bool) -> RelayHomeContent {
        let object: [String: Any] = {
            guard let fields, let bytes = fields.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                return [:]
            }
            return parsed
        }()
        let title = self.text(object["title"]) ?? widgetTitle
        let tone = Tone(self.text(object["tone"]))
        let visual = self.visual(visual)
        func make(_ body: Body) -> RelayHomeContent {
            return RelayHomeContent(title: title, tone: tone, visual: visual, body: body)
        }
        switch template {
        case "stat":
            guard let value = self.text(object["value"]) else {
                return make(.titleOnly)
            }
            let unit = self.text(object["unit"])
            return make(.stat(value: value, unit: unit, tight: unit.map { self.tightUnits.contains($0) } ?? false, caption: self.text(object["caption"]), delta: self.text(object["delta"]), trend: self.text(object["trend"]), spark: self.numbers(object["spark"], limit: self.maxSpark)))
        case "progress":
            let steps = Array(((object["steps"] as? [Any]) ?? []).compactMap { self.text($0) }.prefix(self.maxSteps))
            var current: Int?
            if !steps.isEmpty, let raw = self.number(object["current"]) {
                current = Int(min(Double(steps.count - 1), max(0.0, raw.rounded(.down))))
            }
            var percent: Double?
            if let raw = self.number(object["percent"]) {
                percent = min(100.0, max(0.0, raw))
            } else if steps.count > 1, let current {
                percent = Double(current) * 100.0 / Double(steps.count - 1)
            } else if steps.count == 1, current != nil {
                // A single step is the whole way (home-vectors.json).
                percent = 100.0
            }
            let eta = self.text(object["eta"])
            if steps.isEmpty && percent == nil && eta == nil {
                return make(.titleOnly)
            }
            return make(.progress(steps: steps, current: current, percent: percent, eta: eta, caption: self.text(object["caption"])))
        case "list":
            let limit = home ? self.maxHomeRows : self.maxHubRows
            let rows = Array(((object["rows"] as? [Any]) ?? []).compactMap { raw -> Row? in
                guard let row = raw as? [String: Any], let label = self.text(row["label"]) else {
                    return nil
                }
                let state = self.text(row["state"]).flatMap { Tone(rawValue: $0) }
                return Row(label: label, value: self.text(row["value"]), state: state == .neutral ? nil : state)
            }.prefix(limit))
            return rows.isEmpty ? make(.titleOnly) : make(.list(rows: rows))
        case "chart":
            let points = self.numbers(object["points"], limit: self.maxPoints)
            let kind = self.text(object["kind"]) == "bars" ? "bars" : "line"
            let labels = Array(((object["labels"] as? [Any]) ?? []).compactMap { self.text($0) }.prefix(self.maxPoints))
            let value = self.text(object["value"]) ?? points.last.map { self.numberText($0) }
            if points.isEmpty && value == nil {
                return make(.titleOnly)
            }
            return make(.chart(kind: kind, points: points, labels: labels, value: value, unit: self.text(object["unit"]), caption: self.text(object["caption"])))
        case "note":
            let raw = (object["text"] as? String) ?? ""
            let clipped = String(raw.prefix(self.maxNoteChars))
            let lines = clipped.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            var trimmed = Array(lines.drop(while: { $0.isEmpty }))
            while let last = trimmed.last, last.isEmpty {
                trimmed.removeLast()
            }
            let when = self.date(object["when"])
            if trimmed.isEmpty && when == nil {
                return make(.titleOnly)
            }
            return make(.note(lines: trimmed, when: when, caption: self.text(object["caption"])))
        case "scoreboard":
            let sides = ((object["sides"] as? [Any]) ?? []).prefix(2).compactMap { raw -> Side? in
                guard let side = raw as? [String: Any] else {
                    return nil
                }
                let name = self.text(side["name"]) ?? ""
                let score = self.number(side["score"]).map { Int(max(0.0, min(9999.0, $0.rounded(.down)))) } ?? 0
                return Side(name: name, score: score)
            }
            guard sides.count == 2 else {
                return make(.titleOnly)
            }
            var serving: Int?
            if let raw = self.number(object["serving"]), raw == 0 || raw == 1 {
                serving = Int(raw)
            }
            let step = self.number(object["step"]).map { Int(max(1.0, min(100.0, $0.rounded(.down)))) } ?? 1
            return make(.scoreboard(sides: sides, caption: self.text(object["caption"]), serving: serving, step: step))
        case "snapshot":
            return make(.picture)
        default:
            return make(.titleOnly)
        }
    }

    // MARK: Values

    /// The line after «bot · » in Settings and the widget picker: without a list bullet of its own, so it reads «Agent
    /// Browser · Итоги релиза», not «… · • Итоги…» (rc-2 UX HOME-005). `line` itself stays the shared vectors' value.
    public var subtitleLine: String {
        var text = self.line
        for bullet in ["• ", "· ", "- ", "– ", "— ", "* "] where text.hasPrefix(bullet) {
            text = String(text.dropFirst(bullet.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        return text
    }

    /// The value line the way the Hub's card writes it («42%», «128 мс», «Тесты · 33%», «API · ok +3»), for the
    /// accessory widgets and VoiceOver.
    public var line: String {
        switch self.body {
        case .titleOnly, .picture:
            return ""
        case let .stat(value, unit, tight, caption, _, _, _):
            if let unit {
                return tight ? value + unit : value + " " + unit
            }
            if let caption {
                return value + " " + caption
            }
            return value
        case let .progress(steps, current, percent, eta, _):
            var parts: [String] = []
            if let current {
                parts.append(steps[current])
            }
            if let percent {
                parts.append("\(Int(percent.rounded()))%")
            }
            if parts.isEmpty, let eta {
                parts.append(eta)
            }
            return parts.joined(separator: " · ")
        case let .list(rows):
            guard let first = rows.first else {
                return ""
            }
            var line = first.value.map { first.label + " · " + $0 } ?? first.label
            if rows.count > 1 {
                line += " +\(rows.count - 1)"
            }
            return line
        case let .chart(_, _, _, value, unit, _):
            guard let value else {
                return ""
            }
            guard let unit else {
                return value
            }
            return self.tightUnit(unit) ? value + unit : value + " " + unit
        case let .note(lines, _, _):
            return lines.first(where: { !$0.isEmpty }) ?? ""
        case let .scoreboard(sides, _, _, _):
            return "\(sides[0].name) \(sides[0].score) : \(sides[1].score) \(sides[1].name)".trimmingCharacters(in: .whitespaces)
        }
    }

    /// The progress ring's or the stat gauge's fraction 0…1, when there is one (circular accessory, small widget).
    public var fraction: Double? {
        switch self.body {
        case let .progress(_, _, percent, _, _):
            return percent.map { $0 / 100.0 }
        case let .stat(value, unit, _, _, _, _, _):
            guard unit?.trimmingCharacters(in: .whitespaces) == "%", let number = Self.leadingNumber(value) else {
                return nil
            }
            return min(100.0, max(0.0, number)) / 100.0
        default:
            return nil
        }
    }

    func tightUnit(_ unit: String) -> Bool {
        return Self.tightUnits.contains(unit)
    }

    // MARK: Parsing helpers (as the Hub's: numbers in full, booleans are not numbers)

    static func visual(_ raw: String?) -> Visual? {
        guard let raw, let bytes = raw.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            return nil
        }
        if let icon = object["icon"] as? String {
            let text = icon.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = text.unicodeScalars.count
            return count > 0 && count <= 8 ? .icon(text) : nil
        }
        if let chart = object["chart"] as? String, ["spark", "bars", "ring"].contains(chart) {
            return .chart(chart)
        }
        return nil
    }

    static func isBool(_ number: NSNumber) -> Bool {
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, !self.isBool(number), number.doubleValue.isFinite else {
            return nil
        }
        return number.doubleValue
    }

    static func numbers(_ value: Any?, limit: Int) -> [Double] {
        return Array(((value as? [Any]) ?? []).compactMap { self.number($0) }.prefix(limit))
    }

    static func text(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber:
            if self.isBool(number) || !number.doubleValue.isFinite {
                return nil
            }
            return self.numberText(number.doubleValue)
        default:
            return nil
        }
    }

    /// A number in full, never in exponent form («1240», «2.5»), as the Hub's card.
    public static func numberText(_ value: Double) -> String {
        if value == value.rounded() {
            if abs(value) < 1e15 {
                return String(Int64(value))
            }
            return String(format: "%.0f", value)
        }
        let shortest = "\(value)"
        if !shortest.contains("e") {
            return shortest
        }
        var text = String(format: "%.20f", value)
        while text.hasSuffix("0") {
            text.removeLast()
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        return text
    }

    /// An ISO 8601 time («2026-12-15T10:00:00+01:00», with or without fractions) or ms since 1970.
    static func date(_ value: Any?) -> Date? {
        if let ms = self.number(value), ms > 0 {
            return Date(timeIntervalSince1970: ms / 1000.0)
        }
        guard let text = self.text(value) else {
            return nil
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    /// A number at the start of a text («54%», «-3.5 kg», «2,5»).
    static func leadingNumber(_ text: String) -> Double? {
        var digits = ""
        var seenDigit = false
        var seenPoint = false
        for (index, character) in text.drop(while: { $0 == " " }).enumerated() {
            if character == "-", index == 0 {
                digits.append(character)
            } else if character.isASCII, character.isNumber {
                digits.append(character)
                seenDigit = true
            } else if (character == "." || character == ","), seenDigit, !seenPoint {
                digits.append(".")
                seenPoint = true
            } else {
                break
            }
        }
        if digits.hasSuffix(".") {
            digits.removeLast()
        }
        return seenDigit ? Double(digits) : nil
    }
}
