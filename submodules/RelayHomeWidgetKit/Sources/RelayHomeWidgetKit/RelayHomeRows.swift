import Foundation

// Home Screen list bindings (docs/relay-location-widgets.md): a home `list` card's rows may carry an id, a second line,
// a position (lat/lon) and their own link; the card may declare how the phone orders and filters them (`bind`: by
// distance from the phone, by the rows' state, a limit, distance and walking time shown) and one per-row action
// (`action`: a toggle or a counter) whose state the person changes on the widget (`row_state`, synced to the server
// through the same exactly-once queue as the scoreboard). Nothing here is about a kind of place or item. Pure
// (Foundation only): the extension and the app pass the location in; the location never leaves the phone.

/// A row's state value: a toggle's bool or a counter's whole number.
public enum RelayHomeRowValue: Codable, Equatable, Hashable {
    case bool(Bool)
    case int(Int)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else {
            self = .int(try container.decode(Int.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .bool(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        }
    }

    init?(json: Any?) {
        guard let number = json as? NSNumber else {
            return nil
        }
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            self = .bool(number.boolValue)
        } else {
            self = .int(number.intValue)
        }
    }

    var json: Any {
        switch self {
        case let .bool(value):
            return value
        case let .int(value):
            return value
        }
    }

    /// A toggle on, a counter above 0.
    public var isOn: Bool {
        switch self {
        case let .bool(value):
            return value
        case let .int(value):
            return value != 0
        }
    }

    public var number: Int {
        switch self {
        case let .bool(value):
            return value ? 1 : 0
        case let .int(value):
            return value
        }
    }
}

public struct RelayHomeRowLink: Equatable {
    /// `in_app` (default), `external`, `app` (docs/relay-inline-widgets.md §9).
    public var url: String
    public var open: String
    /// Opened when `url` cannot be (an app link with its app missing).
    public var fallback: String?

    public init(url: String, open: String = "in_app", fallback: String? = nil) {
        self.url = url
        self.open = open
        self.fallback = fallback
    }
}

public struct RelayHomeRow: Equatable {
    public var id: String
    public var label: String
    public var value: String?
    public var detail: String?
    /// The row's tone (`ok`, `warn`, `bad`, `info`), as in a plain list.
    public var tone: String?
    public var lat: Double?
    public var lon: Double?
    public var link: RelayHomeRowLink?

    public init(id: String, label: String, value: String? = nil, detail: String? = nil, tone: String? = nil, lat: Double? = nil, lon: Double? = nil, link: RelayHomeRowLink? = nil) {
        self.id = id
        self.label = label
        self.value = value
        self.detail = detail
        self.tone = tone
        self.lat = lat
        self.lon = lon
        self.link = link
    }
}

public struct RelayHomeRowAction: Equatable {
    public enum Kind: String, Equatable {
        case toggle
        case counter
    }

    public var kind: Kind
    public var key: String
    public var label: String
    /// A toggle's label while on (default: the label with a check).
    public var onLabel: String?
    public var step: Int
    public var min: Int
    public var max: Int?
}

public struct RelayHomeRows: Equatable {
    public static let maxRows = 30

    public var title: String?
    public var caption: String?
    public var rows: [RelayHomeRow]
    public var sortByDistance: Bool
    /// key → the value a row's state must have to be drawn (missing state: false / 0).
    public var filter: [String: RelayHomeRowValue]
    public var limit: Int?
    public var showDistance: Bool
    public var showWalk: Bool
    public var action: RelayHomeRowAction?
    /// row id → key → value.
    public var state: [String: [String: RelayHomeRowValue]]

    /// Whether this list is bound (rows the phone orders or acts on) rather than a plain list of the Hub's kind.
    public var isBound: Bool {
        return self.sortByDistance || !self.filter.isEmpty || self.limit != nil || self.showDistance || self.showWalk || self.action != nil
    }

    /// The card needs the phone's location.
    public var needsLocation: Bool {
        return self.sortByDistance || self.showDistance || self.showWalk
    }

    /// A `list` card's fields with bindings, or nil when the card is a plain list (drawn as before).
    public static func parse(_ fields: String?) -> RelayHomeRows? {
        guard let fields, let data = fields.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        func text(_ value: Any?) -> String? {
            if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                return number.stringValue
            }
            guard let string = value as? String else {
                return nil
            }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func number(_ value: Any?) -> Double? {
            if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                return number.doubleValue
            }
            if let string = value as? String {
                return Double(string.trimmingCharacters(in: .whitespaces))
            }
            return nil
        }
        let bind = object["bind"] as? [String: Any] ?? [:]
        var action: RelayHomeRowAction?
        if let raw = object["action"] as? [String: Any], let kind = (raw["type"] as? String).flatMap({ RelayHomeRowAction.Kind(rawValue: $0) }), let key = text(raw["key"]) {
            action = RelayHomeRowAction(kind: kind, key: key, label: text(raw["label"]) ?? (kind == .toggle ? "✓" : "+1"), onLabel: text(raw["on_label"]), step: max(1, Int(number(raw["step"]) ?? 1)), min: Int(number(raw["min"]) ?? 0), max: number(raw["max"]).map { Int($0) })
        }
        let show = Set(((bind["show"] as? [Any]) ?? []).compactMap { $0 as? String })
        var filter: [String: RelayHomeRowValue] = [:]
        for (key, value) in (bind["filter"] as? [String: Any]) ?? [:] {
            if let value = RelayHomeRowValue(json: value) {
                filter[key] = value
            }
        }
        var rows: [RelayHomeRow] = []
        var seen = Set<String>()
        for (index, raw) in ((object["rows"] as? [Any]) ?? []).enumerated() {
            guard let entry = raw as? [String: Any], let label = text(entry["label"]) else {
                continue
            }
            let id = text(entry["id"]) ?? "row-\(index)"
            guard !seen.contains(id) else {
                continue
            }
            seen.insert(id)
            var lat = number(entry["lat"])
            var lon = number(entry["lon"])
            if let la = lat, let lo = lon, (-90.0 ... 90.0).contains(la), (-180.0 ... 180.0).contains(lo) {
            } else {
                lat = nil
                lon = nil
            }
            var link: RelayHomeRowLink?
            if let url = text(entry["link"]) {
                link = RelayHomeRowLink(url: url, open: "in_app")
            } else if let raw = entry["link"] as? [String: Any], let url = text(raw["url"]) {
                link = RelayHomeRowLink(url: url, open: text(raw["open"]) ?? "in_app", fallback: text(raw["fallback"]))
            }
            rows.append(RelayHomeRow(id: id, label: label, value: text(entry["value"]), detail: text(entry["detail"]), tone: text(entry["state"]), lat: lat, lon: lon, link: link))
            if rows.count == self.maxRows {
                break
            }
        }
        var state: [String: [String: RelayHomeRowValue]] = [:]
        for (id, raw) in (object["row_state"] as? [String: Any]) ?? [:] {
            var values: [String: RelayHomeRowValue] = [:]
            for (key, value) in (raw as? [String: Any]) ?? [:] {
                if let value = RelayHomeRowValue(json: value) {
                    values[key] = value
                }
            }
            state[id] = values
        }
        let limit = number(bind["limit"]).map { Swift.max(1, Int($0)) }
        let result = RelayHomeRows(title: text(object["title"]), caption: text(object["caption"]), rows: rows, sortByDistance: (bind["sort"] as? String) == "distance", filter: filter, limit: limit, showDistance: show.contains("distance"), showWalk: show.contains("walk"), action: action, state: state)
        return result.isBound ? result : nil
    }

    public func value(row: String, key: String) -> RelayHomeRowValue? {
        return self.state[row]?[key]
    }

    /// The row's state matches the filter (missing state is false / 0).
    public func passes(_ row: RelayHomeRow) -> Bool {
        for (key, wanted) in self.filter {
            let have = self.value(row: row.id, key: key)
            switch wanted {
            case let .bool(on):
                if (have?.isOn ?? false) != on {
                    return false
                }
            case let .int(number):
                if (have?.number ?? 0) != number {
                    return false
                }
            }
        }
        return true
    }

    /// Rows whose state the filter hides (e.g. the ones toggled on, for «3 из 10»).
    public var hiddenCount: Int {
        return self.rows.filter { !self.passes($0) }.count
    }

    public func row(_ id: String) -> RelayHomeRow? {
        return self.rows.first(where: { $0.id == id })
    }

    /// The rows to draw, in order: filtered, then nearest first (rows without a position last, in list order) when
    /// the card sorts by distance and there is a fix, at most `limit` (and `cap`, the family's room).
    public func drawn(from fix: RelayHomeLocationFix?, cap: Int? = nil) -> [RelayHomeDrawnRow] {
        var out: [RelayHomeDrawnRow] = []
        for (index, row) in self.rows.enumerated() where self.passes(row) {
            var meters: Double?
            if let fix, let lat = row.lat, let lon = row.lon {
                meters = RelayHomeWalk.distance(lat1: fix.lat, lon1: fix.lon, lat2: lat, lon2: lon)
            }
            out.append(RelayHomeDrawnRow(row: row, index: index, meters: meters))
        }
        if self.sortByDistance, fix != nil {
            out.sort { a, b in
                switch (a.meters, b.meters) {
                case let (x?, y?):
                    return x != y ? x < y : a.index < b.index
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                case (nil, nil):
                    return a.index < b.index
                }
            }
        }
        let limit = [self.limit, cap].compactMap { $0 }.min()
        if let limit {
            return Array(out.prefix(limit))
        }
        return out
    }

    /// `fields` with one op applied (the optimistic copy of a person's tap; the server does the same).
    public static func apply(row: String, key: String, set: RelayHomeRowValue?, add: Int?, action: RelayHomeRowAction?, to fields: String?) -> String? {
        guard let fields, let data = fields.data(using: .utf8), var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return fields
        }
        var all = object["row_state"] as? [String: Any] ?? [:]
        var values = all[row] as? [String: Any] ?? [:]
        if let set {
            values[key] = set.json
        } else if let add {
            let current = RelayHomeRowValue(json: values[key])?.number ?? 0
            var next = current + add
            next = Swift.max(action?.min ?? 0, next)
            if let top = action?.max {
                next = Swift.min(top, next)
            }
            values[key] = next
        }
        all[row] = values
        object["row_state"] = all
        guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return fields
        }
        return String(data: out, encoding: .utf8)
    }
}

public struct RelayHomeDrawnRow: Equatable {
    public var row: RelayHomeRow
    public var index: Int
    /// Straight-line metres from the phone (nil: no fix or no position).
    public var meters: Double?

    public var walk: (meters: Double, minutes: Int)? {
        return self.meters.map { RelayHomeWalk.estimate(meters: $0) }.map { ($0.walkMeters, $0.minutes) }
    }
}

/// The phone's permission as the widget sees it.
public enum RelayHomeLocationAccess: String, Codable, Equatable {
    /// Allowed (when in use) and the widget may use it.
    case allowed
    /// Never asked: Relay asks when the person opens it from the widget.
    case notAsked
    /// Denied or restricted (also: Location Services off): only Settings can change it.
    case denied
    /// The app may use it but this widget may not (`isAuthorizedForWidgetUpdates == false`).
    case widgetDenied
}

/// Distances and the walking estimate: straight line (haversine) × 1.25 for streets, at 4.8 km/h (no routing API is
/// free without an account; a row's link can open a real route).
public enum RelayHomeWalk {
    public static let detour = 1.25
    /// Metres per minute (4.8 km/h).
    public static let metersPerMinute = 80.0

    public static func distance(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let radius = 6_371_008.8
        let p1 = lat1 * .pi / 180.0
        let p2 = lat2 * .pi / 180.0
        let dp = (lat2 - lat1) * .pi / 180.0
        let dl = (lon2 - lon1) * .pi / 180.0
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return radius * 2 * atan2(sqrt(a), sqrt(max(0.0, 1 - a)))
    }

    /// Walking metres and whole minutes (rounded up, at least 1).
    public static func estimate(meters: Double) -> (walkMeters: Double, minutes: Int) {
        let walk = meters * self.detour
        return (walk, max(1, Int((walk / self.metersPerMinute).rounded(.up))))
    }

    /// «350 м», «1,2 км», «14 км».
    public static func distanceText(meters: Double, lang: String) -> String {
        let russian = lang.lowercased().hasPrefix("ru")
        if meters < 950 {
            let rounded = max(10, Int((meters / 10).rounded()) * 10)
            return russian ? "\(rounded) м" : "\(rounded) m"
        }
        let km = meters / 1000
        if km < 10 {
            let text = String(format: "%.1f", (km * 10).rounded() / 10)
            return (russian ? text.replacingOccurrences(of: ".", with: ",") : text) + (russian ? " км" : " km")
        }
        return "\(Int(km.rounded()))" + (russian ? " км" : " km")
    }

    /// «7 мин», «1 ч 5 мин», «3 ч».
    public static func minutesText(_ minutes: Int, lang: String) -> String {
        let russian = lang.lowercased().hasPrefix("ru")
        if minutes < 60 {
            return russian ? "\(minutes) мин" : "\(minutes) min"
        }
        let hours = minutes / 60
        let rest = minutes % 60
        if rest == 0 {
            return russian ? "\(hours) ч" : "\(hours) h"
        }
        return russian ? "\(hours) ч \(rest) мин" : "\(hours) h \(rest) min"
    }
}

public extension RelayHomeStore {
    /// The last row op per card, for its undo on the widget (written by whoever queued it).
    static let lastRowOpFile = "row-undo.json"
}

/// The last row op of each card (key → op), so the widget can offer its undo for a few minutes.
public struct RelayHomeRowUndo: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        public var row: String
        public var key: String
        /// The value before the op (what undo sets back).
        public var before: RelayHomeRowValue
        /// ms since 1970.
        public var at: Int64

        public init(row: String, key: String, before: RelayHomeRowValue, at: Int64) {
            self.row = row
            self.key = key
            self.before = before
            self.at = at
        }
    }

    public static let keepMs: Int64 = 10 * 60 * 1000

    public var cards: [String: Entry]

    public init(cards: [String: Entry] = [:]) {
        self.cards = cards
    }

    public func current(key: String, now: Int64) -> Entry? {
        guard let entry = self.cards[key], now - entry.at <= Self.keepMs else {
            return nil
        }
        return entry
    }
}

public extension RelayHomeStore {
    func readRowUndo() -> RelayHomeRowUndo {
        guard let data = self.read(Self.lastRowOpFile), let undo = try? JSONDecoder().decode(RelayHomeRowUndo.self, from: data) else {
            return RelayHomeRowUndo()
        }
        return undo
    }

    func writeRowUndo(_ undo: RelayHomeRowUndo) {
        if let data = try? JSONEncoder().encode(undo) {
            self.write(data, to: Self.lastRowOpFile)
        }
    }
}

/// One tap's op on a row (what a widget button sends): set a state key, or add to it.
public struct RelayHomeRowOp: Equatable {
    public var row: String
    public var stateKey: String
    public var set: RelayHomeRowValue?
    public var add: Int?

    public init(row: String, stateKey: String, set: RelayHomeRowValue?, add: Int?) {
        self.row = row
        self.stateKey = stateKey
        self.set = set
        self.add = add
    }

    /// The tap of `action` on `row` with the row's current value: a toggle flips it (as a set), a counter adds its step.
    public static func tap(_ action: RelayHomeRowAction, row: String, current: RelayHomeRowValue?) -> RelayHomeRowOp {
        switch action.kind {
        case .toggle:
            return RelayHomeRowOp(row: row, stateKey: action.key, set: .bool(!(current?.isOn ?? false)), add: nil)
        case .counter:
            return RelayHomeRowOp(row: row, stateKey: action.key, set: nil, add: action.step)
        }
    }

    /// What sets the value back to `before`.
    public static func undo(row: String, stateKey: String, before: RelayHomeRowValue) -> RelayHomeRowOp {
        return RelayHomeRowOp(row: row, stateKey: stateKey, set: before, add: nil)
    }
}
