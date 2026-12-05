import CryptoKit
import Foundation

// The relevance model (design §2): targets, surfaces, the verdict, and the compiled spec as devices receive it
// (`relevance.lock.json` with the app's version; a Hub widget's `relevance`; a bot's Hub scenes), with the version and
// limit checks. Anything a device cannot run fails open: the widget shows, `by: error` (§2.4).

/// Where a verdict applies (`surface` in an expression).
public enum RelevanceSurface: String, Codable, CaseIterable {
    case apps
    case hub
}

/// What a spec attaches to (§2.1).
public enum RelevanceTarget: Hashable, Codable, CustomStringConvertible {
    /// An app's widget: `widget:<app>/<widget>`.
    case widget(app: String, widget: String)
    /// An app's icon tile: `app:<app>`.
    case icon(app: String)
    /// A Hub widget (format `html`): `hub:<id>`, the Hub's widget id `<bot>.<slug>`.
    case hub(id: String)

    public var key: String {
        switch self {
        case let .widget(app, widget):
            return "widget:\(app)/\(widget)"
        case let .icon(app):
            return "app:\(app)"
        case let .hub(id):
            return "hub:\(id)"
        }
    }

    public var description: String {
        return self.key
    }

    public init?(key: String) {
        if key.hasPrefix("widget:") {
            let rest = key.dropFirst("widget:".count)
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            self = .widget(app: String(rest[..<slash]), widget: String(rest[rest.index(after: slash)...]))
        } else if key.hasPrefix("app:") {
            self = .icon(app: String(key.dropFirst("app:".count)))
        } else if key.hasPrefix("hub:") {
            self = .hub(id: String(key.dropFirst("hub:".count)))
        } else {
            return nil
        }
    }

    /// Whether the plugin accepts this key (SPEC §7: `widget:<app>/<widget>`, `app:<app>`, `hub:<bot>.<slug>`); one key
    /// it refuses makes it refuse the whole request, so anything else stays on the device.
    public static func isSyncable(_ key: String) -> Bool {
        return key.range(of: #"^(widget:[a-z0-9-]{1,40}/[A-Za-z0-9_-]{1,40}|app:[a-z0-9-]{1,40}|hub:[a-z0-9]{26}\.[a-z0-9-]{1,30})$"#, options: .regularExpression) != nil
    }

    public var app: String? {
        switch self {
        case let .widget(app, _), let .icon(app):
            return app
        case .hub:
            return nil
        }
    }

    /// `<app>/<widget>`: the Apps grid's widget key (`RelayAppsGridItem.widgetKey`) and `visible()`'s name.
    public var widgetKey: String? {
        if case let .widget(app, widget) = self {
            return "\(app)/\(widget)"
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let key = try decoder.singleValueContainer().decode(String.self)
        guard let target = RelevanceTarget(key: key) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a relevance target: \(key)"))
        }
        self = target
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.key)
    }
}

/// A target's verdict on one surface (§2.2): a pure function of the compiled spec, the inputs and the time, with the
/// person's choices, the group and the Hub scene applied on top (§2.4).
public struct RelevanceVerdict: Equatable, Codable {
    /// Who decided (§2.2).
    public enum By: String, Codable {
        case rule
        case pin
        /// Hidden by the person ("You hid it").
        case person
        case snooze
        case scene
        case group
        /// "Show Now": back until midnight on this device (§2.4).
        case showNow = "show_now"
        /// Fail open: the spec could not run.
        case error
        /// No spec.
        case none
    }

    public static let promotedPriority = 70
    public static let demotedPriority = 30
    /// The Hub hint carries the reason at or above this (owner decision 4).
    public static let hintPriority = 90

    public var show: Bool
    public var by: By
    /// The rule that matched, or "otherwise"; nil without a spec.
    public var rule: String?
    /// The face the widget's page draws (defaults to the rule id).
    public var face: String?
    /// 0…100, 50 by default.
    public var priority: Int
    /// `s`, `m`, `l`, or nil.
    public var size: String?
    public var reason: String?
    /// The earliest instant (ms since the epoch) the verdict can change with the inputs unchanged.
    public var until: Double?
    /// The same for the wording.
    public var reasonUntil: Double?
    /// Why the spec failed open (`by == .error`), or the rules it skipped.
    public var error: String?

    public init(show: Bool, by: By, rule: String? = nil, face: String? = nil, priority: Int = 50, size: String? = nil, reason: String? = nil, until: Double? = nil, reasonUntil: Double? = nil, error: String? = nil) {
        self.show = show
        self.by = by
        self.rule = rule
        self.face = face
        self.priority = priority
        self.size = size
        self.reason = reason
        self.until = until
        self.reasonUntil = reasonUntil
        self.error = error
    }

    /// No spec: shown, priority 50.
    public static let noSpec = RelevanceVerdict(show: true, by: .none)

    /// Fail open (§2.4).
    public static func failOpen(_ why: String) -> RelevanceVerdict {
        return RelevanceVerdict(show: true, by: .error, error: why)
    }

    /// The rules' verdict, before the person (whose layer also applies `outcome.snoozeUntil`).
    public init(outcome: RelexOutcome) {
        self.init(show: outcome.show, by: .rule, rule: outcome.rule, face: outcome.face, priority: outcome.priority, size: outcome.size, reason: outcome.reason, until: outcome.until, reasonUntil: outcome.reasonUntil, error: outcome.errors.isEmpty ? nil : outcome.errors.joined(separator: "; "))
    }

    /// The priority used for ordering: rounded down to a multiple of 5, so a slowly climbing value does not reshuffle.
    public var orderPriority: Int {
        return self.priority - self.priority % 5
    }

    public var isPromoted: Bool {
        return self.priority >= RelevanceVerdict.promotedPriority
    }

    public var isDemoted: Bool {
        return self.priority <= RelevanceVerdict.demotedPriority
    }

    public var untilDate: Date? {
        return self.until.map { Date(timeIntervalSince1970: $0 / 1000) }
    }
}

/// `group` on a spec (§2.3): among one bot's visible widgets sharing `id`, only `max` stay.
public struct RelevanceGroup: Equatable, Codable {
    public enum Pick: String, Codable {
        /// The lowest `order` (onboarding chains).
        case first
        /// The highest priority.
        case best
    }

    public var id: String
    public var pick: Pick
    public var max: Int
    public var order: Double

    public init(id: String, pick: Pick = .first, max: Int = 1, order: Double = 0) {
        self.id = id
        self.pick = pick
        self.max = max
        self.order = order
    }

    init?(value: RelexValue) {
        guard case .map = value, let id = value["id"].string, !id.isEmpty else { return nil }
        self.init(id: id, pick: value["pick"].string.flatMap(Pick.init(rawValue:)) ?? .first, max: Swift.max(1, Swift.min(1000, Relex.int(value["max"].number) ?? 1)), order: value["order"].number ?? 0)
    }
}

/// The limits of §4.4 a device checks (the checker and the server refuse these first; a device that meets one anyway
/// fails open).
public enum RelevanceLimits {
    public static let rules = 12
    public static let lets = 8
    public static let tracks = 4
    public static let nodesPerExpression = 200
    public static let depthPerExpression = 16
    /// A compiled target's JSON (the source limit is 8 KB; its IR is larger).
    public static let compiledBytes = 64 * 1024
    public static let steps = 2000
    public static let eventsPerApp = 500
    public static let eventDays = 90.0
    public static let propsBytes = 256
    public static let stateBytes = 32 * 1024
    public static let stateKeyBytes = 4 * 1024
    public static let recheckFloorMs: Double = 60_000
    public static let flipsPerDay = 6
}

/// One target's compiled spec, or why it cannot run.
public struct RelevanceSpec: Equatable {
    public var program: RelexProgram
    public var group: RelevanceGroup?
    /// The spec's hash (the lock's, else SHA-256 of its canonical JSON): part of the cache key.
    public var hash: String
    /// Names passed to `visible()`: the targets this one must be evaluated after.
    public var dependencies: [String]

    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// The IR is newer than this device runs.
        case newerVersion(Int)
        case corrupt(String)
        case overLimit(String)

        public var description: String {
            switch self {
            case let .newerVersion(v):
                return "IR version \(v) is newer than this device runs (\(Relex.irVersion))"
            case let .corrupt(why):
                return "corrupt: \(why)"
            case let .overLimit(why):
                return "over the limits: \(why)"
            }
        }
    }

    public init(program: RelexProgram, group: RelevanceGroup? = nil, hash: String, dependencies: [String] = []) {
        self.program = program
        self.group = group
        self.hash = hash
        self.dependencies = dependencies
    }

    /// Decodes a compiled spec (`{v, track, lets, rules, otherwise, group}`), or a lock entry that wraps one
    /// (`{hash, spec}`, SPEC §7; `{hash, ir}` is read too).
    public static func decode(_ value: RelexValue) -> Result<RelevanceSpec, Failure> {
        var spec = value
        var hash = value["hash"].string
        for wrapper in ["spec", "ir"] {
            if case .map = value[wrapper], value["rules"].isNull, value["otherwise"].isNull {
                spec = value[wrapper]
                hash = hash ?? spec["hash"].string
                break
            }
        }
        guard case .map = spec else {
            return .failure(.corrupt("a spec is a JSON object"))
        }
        // `v` must be the integer 1 (SPEC §4): absent, fractional or another version fails open.
        let version = spec["v"].isNull ? value["v"] : spec["v"]
        guard let v = version.number else {
            return .failure(.corrupt("no IR version"))
        }
        if v != Double(Relex.irVersion) {
            return v > Double(Relex.irVersion) && v == v.rounded() ? .failure(.newerVersion(Relex.int(v) ?? 0)) : .failure(.corrupt("IR version \(Relex.numberText(v))"))
        }
        let size = spec.jsonSize
        if size > RelevanceLimits.compiledBytes {
            return .failure(.overLimit("\(size) bytes"))
        }
        let rulesValue = spec["rules"]
        guard case let .list(ruleItems) = (rulesValue.isNull ? RelexValue.list([]) : rulesValue) else {
            return .failure(.corrupt("\"rules\" is a list"))
        }
        if spec["rules"].isNull && spec["otherwise"].isNull {
            return .failure(.corrupt("no rules and no otherwise"))
        }
        if ruleItems.count > RelevanceLimits.rules {
            return .failure(.overLimit("\(ruleItems.count) rules (at most \(RelevanceLimits.rules))"))
        }
        var lets: [String: RelexNode] = [:]
        let letsValue = spec["lets"].isNull ? spec["let"] : spec["lets"]
        if case let .map(map) = letsValue {
            if map.count > RelevanceLimits.lets {
                return .failure(.overLimit("\(map.count) let names (at most \(RelevanceLimits.lets))"))
            }
            for (name, ir) in map {
                lets[name] = RelexNode(ir: ir)
            }
        }
        var track: [String: RelexValue] = [:]
        if case let .map(map) = spec["track"] {
            if map.count > RelevanceLimits.tracks {
                return .failure(.overLimit("\(map.count) stocks (at most \(RelevanceLimits.tracks))"))
            }
            track = map
        }
        var rules: [RelexRule] = []
        for (index, item) in ruleItems.enumerated() {
            guard case .map = item else {
                return .failure(.corrupt("rules[\(index)] is not an object"))
            }
            rules.append(self.rule(item, id: item["id"].string ?? "rule\(index + 1)", when: true))
        }
        let otherwise = spec["otherwise"].isNull ? RelexRule(id: "otherwise", when: nil, hide: false) : self.rule(spec["otherwise"], id: spec["otherwise"]["id"].string ?? "otherwise", when: false)
        let program = RelexProgram(lets: lets, track: track, rules: rules, otherwise: otherwise)
        if let problem = self.checkExpressions(program) {
            return .failure(.overLimit(problem))
        }
        var dependencies: [String] = []
        for node in self.expressions(program) {
            for name in node.literalArguments(of: .visible) where !dependencies.contains(name) {
                dependencies.append(name)
            }
        }
        return .success(RelevanceSpec(program: program, group: RelevanceGroup(value: spec["group"]), hash: hash ?? RelevanceSpec.hash(of: spec), dependencies: dependencies))
    }

    /// Decodes JSON text.
    public static func decode(json: Data) -> Result<RelevanceSpec, Failure> {
        guard let value = try? RelexValue(json: json) else {
            return .failure(.corrupt("not JSON"))
        }
        return self.decode(value)
    }

    /// A Hub widget's `relevance` (SPEC §7): a compiled spec when it has `v` or `rules`; any other object is a 0.13.0
    /// opaque hint, which is no spec (nil). Text that is not a JSON object fails open.
    public static func decodeHub(json: String?) -> Result<RelevanceSpec, Failure>? {
        guard let json else { return nil }
        guard let value = try? RelexValue(json: Data(json.utf8)), case .map = value else {
            return .failure(.corrupt("a Hub widget's relevance is not a JSON object"))
        }
        if value["v"].isNull && value["rules"].isNull {
            return nil
        }
        return self.decode(value)
    }

    public static func hash(of value: RelexValue) -> String {
        let digest = SHA256.hash(data: value.jsonData())
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func rule(_ item: RelexValue, id: String, when: Bool) -> RelexRule {
        var whenNode: RelexNode?
        if when, !item["when"].isNull {
            whenNode = RelexNode(ir: item["when"])
        }
        var priority = RelexPriority.none
        switch item["priority"] {
        case .null:
            break
        case let .number(n):
            priority = .fixed(n)
        case let other:
            priority = .expression(RelexNode(ir: other))
        }
        var reason: [RelexReasonPart]?
        switch item["reason"] {
        case let .list(parts):
            reason = parts.map { part in
                switch part {
                case let .string(s):
                    return .text(s)
                case .map where !part["ir"].isNull:
                    return .expression(RelexNode(ir: part["ir"]))
                default:
                    return .unreadable
                }
            }
        case let .string(s) where !s.isEmpty:
            reason = [.text(s)]
        default:
            break
        }
        var recheck: Double?
        switch item["recheck"] {
        case let .number(n):
            recheck = n
        case let .string(s):
            recheck = RelevanceSpec.duration(s)
        default:
            break
        }
        return RelexRule(id: id, when: whenNode, hide: item["do"].string == "hide", priority: priority, size: item["size"].string, reason: reason, face: item["face"].string, recheckMs: recheck)
    }

    /// "90m", "6h", "3d", "2w", "30s" → ms.
    public static func duration(_ text: String) -> Double? {
        guard let unit = text.last, let n = Double(text.dropLast()) else { return nil }
        switch unit {
        case "s": return n * Relex.secondMs
        case "m": return n * Relex.minuteMs
        case "h": return n * Relex.hourMs
        case "d": return n * Relex.dayMs
        case "w": return n * 7 * Relex.dayMs
        default: return nil
        }
    }

    private static func expressions(_ program: RelexProgram) -> [RelexNode] {
        var out: [RelexNode] = Array(program.lets.values)
        for rule in program.rules + [program.otherwise] {
            if let when = rule.when {
                out.append(when)
            }
            if case let .expression(node) = rule.priority {
                out.append(node)
            }
            for part in rule.reason ?? [] {
                if case let .expression(node) = part {
                    out.append(node)
                }
            }
        }
        return out
    }

    private static func checkExpressions(_ program: RelexProgram) -> String? {
        for node in self.expressions(program) {
            if node.nodeCount > RelevanceLimits.nodesPerExpression {
                return "an expression of \(node.nodeCount) nodes (at most \(RelevanceLimits.nodesPerExpression))"
            }
            if node.depth > RelevanceLimits.depthPerExpression {
                return "an expression \(node.depth) deep (at most \(RelevanceLimits.depthPerExpression))"
            }
        }
        return nil
    }
}

/// An app's `relevance.lock.json` (§6.1), generated by the checker and pushed with the app's version:
/// `{v, compiler?, hash?, widgets: {<widget id>: compiled spec}, icon?: compiled spec}`.
public struct RelevanceLock: Equatable {
    public var widgets: [String: Result<RelevanceSpec, RelevanceSpec.Failure>]
    public var icon: Result<RelevanceSpec, RelevanceSpec.Failure>?

    public init(widgets: [String: Result<RelevanceSpec, RelevanceSpec.Failure>] = [:], icon: Result<RelevanceSpec, RelevanceSpec.Failure>? = nil) {
        self.widgets = widgets
        self.icon = icon
    }

    /// A lock that cannot be read at all fails every target of the app open (the engine's `lockFailure`).
    public static func decode(_ value: RelexValue) -> Result<RelevanceLock, RelevanceSpec.Failure> {
        guard case .map = value else {
            return .failure(.corrupt("relevance.lock.json is a JSON object"))
        }
        if let v = value["v"].number, v > Double(Relex.irVersion) {
            return .failure(.newerVersion(Relex.int(v) ?? 0))
        }
        var lock = RelevanceLock()
        if case let .map(widgets) = value["widgets"] {
            for (id, spec) in widgets {
                lock.widgets[id] = RelevanceSpec.decode(spec)
            }
        } else if !value["widgets"].isNull {
            return .failure(.corrupt("\"widgets\" is an object"))
        }
        if !value["icon"].isNull {
            lock.icon = RelevanceSpec.decode(value["icon"])
        }
        return .success(lock)
    }

    public static func decode(json: Data) -> Result<RelevanceLock, RelevanceSpec.Failure> {
        guard let value = try? RelexValue(json: json) else {
            return .failure(.corrupt("relevance.lock.json is not JSON"))
        }
        return self.decode(value)
    }
}

/// A bot's Hub scenes (§2.6, target `hub`), compiled: the first scene whose `when` is true arranges that bot's Hub
/// widgets.
public struct RelevanceScenes: Equatable {
    public struct Slot: Equatable {
        /// The bot's Hub widget slug.
        public var widget: String
        public var size: String?
        public var priority: Int?

        public init(widget: String, size: String? = nil, priority: Int? = nil) {
            self.widget = widget
            self.size = size
            self.priority = priority
        }
    }

    public struct Scene: Equatable {
        public var id: String
        public var name: String
        public var when: RelexNode
        public var priority: RelexPriority
        /// nil: all of the bot's widgets (`"slots": "all"`).
        public var slots: [Slot]?

        public init(id: String, name: String, when: RelexNode, priority: RelexPriority = .none, slots: [Slot]?) {
            self.id = id
            self.name = name
            self.when = when
            self.priority = priority
            self.slots = slots
        }
    }

    public var scenes: [Scene]
    public var lets: [String: RelexNode]
    public var hash: String

    public static func decode(_ value: RelexValue) -> Result<RelevanceScenes, RelevanceSpec.Failure> {
        if let v = value["v"].number, v > Double(Relex.irVersion) {
            return .failure(.newerVersion(Relex.int(v) ?? 0))
        }
        guard case let .list(items) = value["scenes"] else {
            return .failure(.corrupt("\"scenes\" is a list"))
        }
        var scenes: [Scene] = []
        for (index, item) in items.enumerated() {
            guard let id = item["id"].string else {
                return .failure(.corrupt("scenes[\(index)] has no id"))
            }
            let when = RelexNode(ir: item["when"])
            if when.nodeCount > RelevanceLimits.nodesPerExpression || when.depth > RelevanceLimits.depthPerExpression {
                return .failure(.overLimit("scenes[\(index)].when"))
            }
            var slots: [Slot]?
            if case let .list(slotItems) = item["slots"] {
                slots = slotItems.compactMap { slot in
                    guard let widget = slot["widget"].string else { return nil }
                    return Slot(widget: widget, size: slot["size"].string, priority: slot["priority"].number.flatMap { Relex.int(Swift.max(0, Swift.min(100, Relex.round($0)))) })
                }
            }
            var priority = RelexPriority.none
            switch item["priority"] {
            case .null:
                break
            case let .number(n):
                priority = .fixed(n)
            case let other:
                priority = .expression(RelexNode(ir: other))
            }
            scenes.append(Scene(id: id, name: item["name"].string ?? id, when: when, priority: priority, slots: slots))
        }
        var lets: [String: RelexNode] = [:]
        if case let .map(map) = value["lets"] {
            for (name, ir) in map {
                lets[name] = RelexNode(ir: ir)
            }
        }
        return .success(RelevanceScenes(scenes: scenes, lets: lets, hash: value["hash"].string ?? RelevanceSpec.hash(of: value)))
    }
}

/// The active scene of one bot, for the Hub's composition.
public struct RelevanceActiveScene: Equatable {
    public var id: String
    public var name: String
    public var priority: Int
    /// nil: all of the bot's widgets.
    public var slots: [RelevanceScenes.Slot]?
    public var until: Double?

    public init(id: String, name: String, priority: Int, slots: [RelevanceScenes.Slot]?, until: Double? = nil) {
        self.id = id
        self.name = name
        self.priority = priority
        self.slots = slots
        self.until = until
    }
}
