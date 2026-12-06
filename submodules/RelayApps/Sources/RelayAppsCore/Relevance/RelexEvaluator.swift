import Foundation

// Relex's evaluator (design §3–§4.2): a tree walk over the compiled JSON IR with a function table, where every value
// carries its slope in time and its horizon, so a verdict knows the exact instant it can next change. Ported from the
// design study's Swift port (`~/relay-builds/relevance-design/ports/swift`), itself a port of `relex/relex.js`; the
// conformance vectors are the specification. Where the reference inherited JavaScript behaviour that design §3.7
// pins differently (structural equality, scalar string order, no `pow`, absent = null, events ordered by (t, id)),
// this follows §3.7.

// MARK: - The IR

/// A compiled expression. Scalars are literals; an array `[op, …args]` is a node (§3.2).
public indirect enum RelexNode: Equatable {
    case literal(RelexValue)
    case call(RelexOp, [RelexNode])
    /// A function this device does not know: evaluating it fails (the rule is skipped, §2.3).
    case unknown(String, [RelexNode])

    /// Reads a node from the IR's JSON.
    public init(ir: RelexValue) {
        guard case let .list(items) = ir else {
            self = .literal(ir)
            return
        }
        let args = items.dropFirst().map { RelexNode(ir: $0) }
        if case let .string(name)? = items.first, let op = RelexOp(rawValue: name) {
            self = .call(op, args)
        } else {
            self = .unknown(items.first.map { Relex.text($0) } ?? "", args)
        }
    }

    /// Nodes in the tree (the IR limit counts them, §4.4).
    public var nodeCount: Int {
        switch self {
        case .literal:
            return 1
        case let .call(_, args), let .unknown(_, args):
            return 1 + args.reduce(0) { $0 + $1.nodeCount }
        }
    }

    public var depth: Int {
        switch self {
        case .literal:
            return 1
        case let .call(_, args), let .unknown(_, args):
            return 1 + (args.map(\.depth).max() ?? 0)
        }
    }

    /// The literal names passed to `function` anywhere in the tree (`visible("x")`, `task("y")`).
    public func literalArguments(of function: RelexOp) -> [String] {
        switch self {
        case .literal:
            return []
        case let .call(op, args):
            var out: [String] = []
            if op == function, case let .literal(.string(name))? = args.first {
                out.append(name)
            }
            for arg in args {
                out.append(contentsOf: arg.literalArguments(of: function))
            }
            return out
        case let .unknown(_, args):
            return args.flatMap { $0.literalArguments(of: function) }
        }
    }

    /// The `var` names the tree reads.
    func variableNames() -> [String] {
        switch self {
        case .literal:
            return []
        case let .call(op, args):
            if op == .var_, case let .literal(.string(name))? = args.first {
                return [name]
            }
            return args.flatMap { $0.variableNames() }
        case let .unknown(_, args):
            return args.flatMap { $0.variableNames() }
        }
    }
}

/// The operators and the function table (`library.json`, design §3.4).
public enum RelexOp: String {
    case var_ = "var", get, list, map
    case and = "&&", or = "||", not = "!", cond = "?:", coalesce = "??", neg
    case add = "+", sub = "-", mul = "*", div = "/", mod = "%"
    case eq = "==", ne = "!=", lt = "<", le = "<=", gt = ">", ge = ">=", in_ = "in"
    case time_between, date_between, days_until, since, happened, count, last, sum
    case seen_count, used_count, ignored_count, since_used, snoozed, dismissed
    case stock, rate, runout_in, runout_at, age, stale, fresh, has, task, task_active, visible, at
    case between, min, max, abs, round, floor, ceil, clamp, scale, avg, stddev, zscore, pct_change, len, score, day, ago
}

/// One entry of an app's event log (§3.6): `{id, t, type, widget?, props, device?}`.
public struct RelexEvent: Equatable, Codable {
    public var id: String?
    /// Milliseconds since the epoch.
    public var t: Double
    public var type: String
    /// The widget id inside its app, for the widget's own events (`shown`, `tap`, `snooze`, `dismiss`, …).
    public var widget: String?
    public var props: RelexValue
    public var device: String?

    public init(id: String? = nil, t: Double, type: String, widget: String? = nil, props: RelexValue = .null, device: String? = nil) {
        self.id = id
        self.t = t
        self.type = type
        self.widget = widget
        self.props = props
        self.device = device
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id)
        self.t = try container.decode(Double.self, forKey: .t)
        self.type = try container.decode(String.self, forKey: .type)
        self.widget = try container.decodeIfPresent(String.self, forKey: .widget)
        self.props = try container.decodeIfPresent(RelexValue.self, forKey: .props) ?? .null
        self.device = try container.decodeIfPresent(String.self, forKey: .device)
    }

    /// From the log's JSON (`{t, type, …}`); nil without a numeric `t` or a string `type`.
    public init?(value: RelexValue) {
        guard let t = value["t"].number, let type = value["type"].string else { return nil }
        self.init(id: value["id"].string, t: t, type: type, widget: value["widget"].string, props: value["props"], device: value["device"].string)
    }

    /// Log order: (t, id), a missing id sorting as "", stable (SPEC §3 Events).
    public static func logOrder(_ events: [RelexEvent]) -> [RelexEvent] {
        return events.enumerated().sorted { a, b in
            if a.element.t != b.element.t {
                return a.element.t < b.element.t
            }
            let ia = a.element.id ?? "", ib = b.element.id ?? ""
            if !Relex.scalarsEqual(ia, ib) {
                return Relex.scalarsLess(ia, ib)
            }
            return a.offset < b.offset
        }.map(\.element)
    }
}

/// Everything a verdict is a function of (§2.2, §3.6), besides the compiled spec.
public struct RelexInputs {
    /// Milliseconds since the epoch.
    public var now: Double
    /// The device's zone (`ctx.tz`); nil or unknown: the fixed `tzOffsetMin`.
    public var tz: TimeZone?
    /// A fixed offset from UTC in minutes, used without `tz`.
    public var tzOffsetMin: Double
    public var data: RelexValue
    /// Each data key's update time (ms).
    public var dataUpdated: [String: Double]
    public var state: RelexValue
    /// The app's log, the person's synced choices that are events, and this widget's engagement as events.
    public var events: [RelexEvent]
    /// `{form, platform, id, size_class}`.
    public var device: RelexValue
    /// `"apps"` or `"hub"`.
    public var surface: String
    public var place: String?
    /// The widget id inside its app (selects the widget's own events); nil for an icon or a Hub widget.
    public var widget: String?
    public var app: String?
    /// Other widgets' visibility for `visible()`, by `<app>/<widget>`; an unknown one is visible.
    public var verdicts: [String: Bool]
    /// `{size, pinned, shown_at}`.
    public var selfInfo: RelexValue
    public var online: Bool
    /// A snooze from the person's synced choices (ms, `ctx.person.snoozed_until`), besides `snooze` events in the log.
    public var snoozedUntil: Double?
    /// `ctx.person` for the conformance vectors (the engine applies the person with `RelevancePersonState`).
    public var person: RelevancePersonState.Choice?
    /// The step budget of one verdict (§4.4).
    public var maxSteps: Int
    public init(now: Double, tz: TimeZone? = nil, tzOffsetMin: Double = 0, data: RelexValue = .emptyMap, dataUpdated: [String: Double] = [:], state: RelexValue = .emptyMap, events: [RelexEvent] = [], device: RelexValue = .emptyMap, surface: String = "apps", place: String? = nil, widget: String? = nil, app: String? = nil, verdicts: [String: Bool] = [:], selfInfo: RelexValue = .emptyMap, online: Bool = true, snoozedUntil: Double? = nil, person: RelevancePersonState.Choice? = nil, maxSteps: Int = 2000) {
        self.now = now
        self.tz = tz
        self.tzOffsetMin = tzOffsetMin
        self.data = data
        self.dataUpdated = dataUpdated
        self.state = state
        self.events = events
        self.device = device
        self.surface = surface
        self.place = place
        self.widget = widget
        self.app = app
        self.verdicts = verdicts
        self.selfInfo = selfInfo
        self.online = online
        self.snoozedUntil = snoozedUntil
        self.person = person
        self.maxSteps = maxSteps
    }

    /// From a conformance vector's `ctx` (SPEC §5: `{now, tz, tzOffsetMin, data, dataUpdated, state, events, device,
    /// surface, place, online, widget, app, verdicts, self, person, maxSteps}`).
    public init(context ctx: RelexValue) {
        var updated: [String: Double] = [:]
        if case let .map(map) = ctx["dataUpdated"] {
            for (key, value) in map {
                if let t = value.number {
                    updated[key] = t
                }
            }
        }
        var verdicts: [String: Bool] = [:]
        if case let .map(map) = ctx["verdicts"] {
            for (key, value) in map {
                if case let .bool(show) = value["show"] {
                    verdicts[key] = show
                }
            }
        }
        var events: [RelexEvent] = []
        if case let .list(items) = ctx["events"] {
            events = items.compactMap { RelexEvent(value: $0) }
        }
        func mapOrEmpty(_ value: RelexValue) -> RelexValue {
            return value.isPresent ? value : .emptyMap
        }
        let steps = Relex.int(ctx["maxSteps"].number) ?? 0
        let person = ctx["person"]
        var choice: RelevancePersonState.Choice?
        if case .map = person {
            choice = RelevancePersonState.Choice(pinned: person["pinned"].isTrue, hidden: person["hidden"].isTrue, less: Relex.int(person["less"].number) ?? 0, snoozedUntil: person["snoozed_until"].number)
        }
        self.init(now: ctx["now"].number ?? .nan, tz: ctx["tz"].string.flatMap(TimeZone.init(identifier:)), tzOffsetMin: ctx["tzOffsetMin"].number ?? 0, data: mapOrEmpty(ctx["data"]), dataUpdated: updated, state: mapOrEmpty(ctx["state"]), events: events, device: mapOrEmpty(ctx["device"]), surface: ctx["surface"].string.flatMap { $0.isEmpty ? nil : $0 } ?? "apps", place: ctx["place"].string, widget: ctx["widget"].string, app: ctx["app"].string, verdicts: verdicts, selfInfo: mapOrEmpty(ctx["self"]), online: ctx["online"] != .bool(false), snoozedUntil: choice?.snoozedUntil, person: choice, maxSteps: steps > 0 ? steps : 2000)
    }
}

// MARK: - Rules

/// A rule's `priority`: absent (50), a number, or an expression.
public enum RelexPriority: Equatable {
    case none
    case fixed(Double)
    case expression(RelexNode)
}

/// One piece of a reason: text, or an `{expression}` filled in at evaluation.
public enum RelexReasonPart: Equatable {
    case text(String)
    case expression(RelexNode)
    /// A part the device cannot read: printed as "?".
    case unreadable
}

/// A compiled rule (§2.3), or the `otherwise` outcome (id "otherwise", no `when`).
public struct RelexRule: Equatable {
    public var id: String
    /// nil: never matches.
    public var when: RelexNode?
    public var hide: Bool
    public var priority: RelexPriority
    public var size: String?
    public var reason: [RelexReasonPart]?
    public var face: String?
    /// The bot's ceiling on the recheck interval (`"recheck": "15m"`, compiled to ms).
    public var recheckMs: Double?

    public init(id: String, when: RelexNode?, hide: Bool, priority: RelexPriority = .none, size: String? = nil, reason: [RelexReasonPart]? = nil, face: String? = nil, recheckMs: Double? = nil) {
        self.id = id
        self.when = when
        self.hide = hide
        self.priority = priority
        self.size = size
        self.reason = reason
        self.face = face
        self.recheckMs = recheckMs
    }
}

/// What the evaluator runs: the `let` names, the stocks, the rules and `otherwise`.
public struct RelexProgram: Equatable {
    public var lets: [String: RelexNode]
    /// `track` as written (stocks, §3.5).
    public var track: [String: RelexValue]
    public var rules: [RelexRule]
    public var otherwise: RelexRule

    public init(lets: [String: RelexNode] = [:], track: [String: RelexValue] = [:], rules: [RelexRule], otherwise: RelexRule = RelexRule(id: "otherwise", when: nil, hide: false)) {
        self.lets = lets
        self.track = track
        self.rules = rules
        self.otherwise = otherwise
    }
}

/// The rules' answer for one target on one surface (the verdict before the person, groups and scenes, §2.4).
public struct RelexOutcome: Equatable {
    public var show: Bool
    /// An active snooze (the log's `snooze` events or the person's synced one) until this instant; the person layer
    /// applies it (`RelevancePersonState.apply`: a pin and the person's hide come first, SPEC §4 step 5).
    public var snoozeUntil: Double?
    /// The matched rule's id, or "otherwise".
    public var rule: String
    public var face: String
    /// 0…100.
    public var priority: Int
    public var size: String?
    public var reason: String?
    /// The earliest instant (ms) the outcome can change with the inputs unchanged; nil: only an input can change it.
    public var until: Double?
    /// The same for the wording (never schedules work).
    public var reasonUntil: Double?
    public var steps: Int
    /// Rules skipped for an error (`"<rule>: <message>"`), for the report and `explain`.
    public var errors: [String]
}

public enum RelexEvaluator {
    /// Runs the rules top to bottom; the first whose `when` is true supplies the outcome (§2.3).
    public static func evaluate(_ program: RelexProgram, _ inputs: RelexInputs) -> RelexOutcome {
        let env = RelexEnv(program: program, inputs: inputs)
        var h = Double.infinity
        var hit: RelexRule?
        var errors: [String] = []
        let snooze = env.snoozed()
        for rule in program.rules {
            guard let when = rule.when else { continue }
            let res: RelexRes
            do {
                res = try env.eval(when)
            } catch {
                errors.append("\(rule.id): \((error as? RelexError)?.message ?? "error")")
                continue
            }
            h = Relex.mn(h, res.h)
            if res.v.isTrue {
                hit = rule
                break
            }
        }
        let rule = hit ?? program.otherwise
        if let recheck = rule.recheckMs, recheck > 0 {
            h = Relex.mn(h, env.now + Swift.max(Relex.minuteMs, recheck))
        }
        // Rank and wording need no exact instants: a non-affine one is refreshed every half hour.
        env.tick = 6 * Relex.tickMs
        var priority = 50.0
        switch rule.priority {
        case .none:
            break
        case let .fixed(value):
            priority = value
        case let .expression(node):
            do {
                let p = try env.eval(node)
                if let n = p.v.number {
                    priority = n
                }
                h = Relex.mn(h, p.h)
                if moves(p.s) {
                    h = Relex.mn(h, env.now + Relex.mx(Relex.minuteMs, Swift.abs(5 / p.s)))
                }
            } catch {
                errors.append("\(rule.id).priority: \((error as? RelexError)?.message ?? "error")")
            }
        }
        priority = Relex.mx(0, Relex.mn(100, Relex.round(priority)))
        var reason: String?
        var rh = Double.infinity
        if let parts = rule.reason {
            var text = ""
            for part in parts {
                switch part {
                case let .text(s):
                    text += s
                case .unreadable:
                    text += "?"
                case let .expression(node):
                    guard let x = try? env.eval(node) else {
                        text += "?"
                        continue
                    }
                    rh = Relex.mn(rh, x.h)
                    if moves(x.s) {
                        rh = Relex.mn(rh, env.now + Relex.minuteMs)
                    }
                    switch x.v {
                    case let .number(n):
                        text += Relex.reasonNumber(n)
                    case let .bool(b):
                        text += b ? "true" : "false"
                    case let .string(s):
                        text += s
                    default:
                        text += "?"
                    }
                }
            }
            reason = text
        }
        // An event already in the log but after now (a device clock a little ahead) counts from its t.
        for event in env.events where event.t > env.now {
            h = Relex.mn(h, event.t)
        }
        return RelexOutcome(show: !rule.hide, snoozeUntil: snooze.v.isTrue ? snooze.h : nil, rule: rule.id, face: (rule.face?.isEmpty == false ? rule.face : nil) ?? rule.id, priority: Int(priority.isNaN ? 50 : priority), size: rule.size?.isEmpty == false ? rule.size : nil, reason: reason, until: h.isFinite ? h.rounded(.up) : nil, reasonUntil: rh.isFinite ? rh.rounded(.up) : nil, steps: env.steps, errors: errors)
    }

    /// One expression's value and horizon (the Hub scenes' `when`, `explain`).
    public static func value(of node: RelexNode, lets: [String: RelexNode] = [:], track: [String: RelexValue] = [:], inputs: RelexInputs) -> (value: RelexValue, until: Double?)? {
        guard case let .success(result) = self.valueOrError(of: node, lets: lets, track: track, inputs: inputs) else { return nil }
        return result
    }

    /// The same, with the error's kind (`cycle`, `budget`, `unknown_function`).
    public static func valueOrError(of node: RelexNode, lets: [String: RelexNode] = [:], track: [String: RelexValue] = [:], inputs: RelexInputs) -> Result<(value: RelexValue, until: Double?), RelexError> {
        let env = RelexEnv(program: RelexProgram(lets: lets, track: track, rules: []), inputs: inputs)
        do {
            let res = try env.eval(node)
            return .success((res.v, res.h.isFinite ? res.h.rounded(.up) : nil))
        } catch let error as RelexError {
            return .failure(error)
        } catch {
            return .failure(RelexError(kind: .other, message: "\(error)"))
        }
    }
}

// MARK: - The tree walk

public struct RelexError: Error, Equatable {
    public enum Kind: String {
        case cycle
        case budget
        case unknownFunction = "unknown_function"
        case other
    }

    public let kind: Kind
    public let message: String
}

/// {v, s, h}: the value now, its slope per ms, and the earliest instant it can change with the inputs unchanged.
struct RelexRes {
    var v: RelexValue
    var s: Double
    var h: Double
    /// Slopes of a map's members that move (`task(x).since`), which `get` passes on.
    var members: [String: Double]? = nil
}

@inline(__always)
private func K(_ v: RelexValue, _ h: Double = .infinity) -> RelexRes {
    return RelexRes(v: v, s: 0, h: h)
}

/// A slope that is neither zero nor NaN.
@inline(__always)
private func moves(_ s: Double) -> Bool {
    return s != 0 && !s.isNaN
}

private let S = Relex.secondMs, M = Relex.minuteMs, H = Relex.hourMs, D = Relex.dayMs
private let INF = Double.infinity
private let weekdays = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
private let dayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
private let dayparts: [(from: Double, name: String)] = [(0, "night"), (6, "morning"), (12, "afternoon"), (18, "evening")]
private let taskStates = ["started", "needs_you", "done", "failed", "cancelled"]
private let useEvents = ["tap", "open", "action"]
private let scoreWeights: [(key: String, weight: Double)] = [("urgency", 40), ("value", 25), ("habit", 20), ("freshness", 15)]

private struct LocalParts {
    let dayStartUtc: Double, ms: Double, hour: Double, minute: Double
    /// 0 = mon; -1 outside the calendar's range.
    let weekday: Int
    let y: Double, mo: Double, dom: Double
}

struct RelexStock {
    var level: Double?
    var perDay: Double?
    var slope: Double
    var h: Double
}

private struct TaskView {
    var state: String
    var since: Double
    var at: Double
    var result: RelexValue
    var h: Double
}

/// A running task with no `<name>.*` event for this long reads as failed (SPEC §3 Tasks), unless its `started` event
/// says `stale_after`.
private let taskLiveness = 30 * Relex.minuteMs

private func pad(_ n: Double) -> String {
    return (n < 10 ? "0" : "") + Relex.numberText(n)
}

/// Days since 1970-01-01 → proleptic Gregorian date.
private func civil(fromDays z0: Int) -> (y: Int, m: Int, d: Int) {
    let z = z0 + 719468
    let era = (z >= 0 ? z : z - 146096) / 146097
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let m = mp < 10 ? mp + 3 : mp - 9
    return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, doy - (153 * mp + 2) / 5 + 1)
}

private func days(fromCivil y0: Int, _ m: Int, _ d: Int) -> Int {
    let y = m <= 2 ? y0 - 1 : y0
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
    return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
}

private func digits(_ b: [UInt8], _ from: Int, _ n: Int) -> Double? {
    var x = 0.0
    for i in from ..< (from + n) {
        guard i < b.count, b[i] >= 48, b[i] <= 57 else { return nil }
        x = x * 10 + Double(b[i] - 48)
    }
    return x
}

/// "7:30", "07:30" → ms into the day.
private func parseClock(_ s: String) -> Double? {
    let b = Array(s.utf8)
    let hl = b.count - 3
    guard hl == 1 || hl == 2, b[hl] == 58, let h = digits(b, 0, hl), let m = digits(b, hl + 1, 2), h <= 24 else { return nil }
    return h * H + m * M
}

/// "12-01" or "2026-12-01" → month * 100 + day, and whether a year was given.
private func parseMonthDay(_ s: String) -> (hasYear: Bool, k: Double)? {
    let b = Array(s.utf8)
    let o = b.count - 5
    guard o == 0 || o == 5, b[o + 2] == 45, let mo = digits(b, o, 2), let d = digits(b, o + 3, 2) else { return nil }
    if o == 5 {
        guard digits(b, 0, 4) != nil, b[4] == 45 else { return nil }
    }
    return (o == 5, mo * 100 + d)
}

final class RelexEnv {
    let program: RelexProgram
    let inputs: RelexInputs
    let now: Double
    let offMs: Double
    let events: [RelexEvent]
    let maxSteps: Int
    var tick = Relex.tickMs
    var steps = 0
    private var stocks: [String: RelexStock] = [:]
    private var letCache: [String: RelexRes] = [:]
    private var letStack: [String] = []
    private var localCache: LocalParts?

    /// The device's zone, nil for a fixed offset.
    let zone: TimeZone?
    /// The zone's next offset change after `now` (ms), ∞ without one.
    let transition: Double

    init(program: RelexProgram, inputs: RelexInputs) {
        self.program = program
        self.inputs = inputs
        self.now = inputs.now
        self.zone = inputs.tz
        if let zone = inputs.tz, inputs.now.isFinite {
            let date = Date(timeIntervalSince1970: inputs.now / 1000)
            self.offMs = Double(zone.secondsFromGMT(for: date)) * 1000
            self.transition = zone.nextDaylightSavingTimeTransition(after: date).map { ($0.timeIntervalSince1970 * 1000).rounded(.up) } ?? INF
        } else {
            self.offMs = inputs.tzOffsetMin * M
            self.transition = INF
        }
        self.events = RelexEvent.logOrder(inputs.events)
        self.maxSteps = inputs.maxSteps > 0 ? inputs.maxSteps : 2000
    }

    private var local: LocalParts {
        if let cached = self.localCache {
            return cached
        }
        let parts = self.localParts(self.now)
        self.localCache = parts
        return parts
    }

    /// A calendar horizon computed with `offset(now)`, capped at the zone's next offset change (SPEC §3 Calendar).
    @inline(__always)
    private func cal(_ h: Double) -> Double {
        return self.transition <= h ? self.transition : h
    }

    private func offset(at t: Double) -> Double {
        guard let zone = self.zone, t.isFinite, t != self.now else { return self.offMs }
        return Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: t / 1000))) * 1000
    }

    /// The local calendar at `t` (with the offset at `t`).
    private func localParts(_ t: Double) -> LocalParts {
        let offMs = self.offset(at: t)
        let l = t + offMs
        let dayStart = (l / D).rounded(.down) * D
        let ms = l - dayStart
        var weekday = -1
        var y = Double.nan, mo = Double.nan, dom = Double.nan
        if l.isFinite && Swift.abs(l) <= 8.64e15 {
            let dayNum = Int((l.rounded(.towardZero) / D).rounded(.down))
            weekday = ((dayNum % 7) + 7 + 3) % 7 // 1970-01-01 was a Thursday
            let c = civil(fromDays: dayNum)
            y = Double(c.y)
            mo = Double(c.m)
            dom = Double(c.d)
        }
        return LocalParts(dayStartUtc: dayStart - offMs, ms: ms, hour: (ms / H).rounded(.down), minute: (ms.truncatingRemainder(dividingBy: H) / M).rounded(.down), weekday: weekday, y: y, mo: mo, dom: dom)
    }

    private func todayString(_ L: LocalParts) -> String {
        return Relex.numberText(L.y) + "-" + pad(L.mo) + "-" + pad(L.dom)
    }

    /// "2026-12-20" or "2026-12-20T09:30" (a prefix) → the local instant.
    private func parseDate(_ s: String) -> Double? {
        let b = Array(s.utf8)
        guard b.count >= 10, b[4] == 45, b[7] == 45, let y = digits(b, 0, 4), let mo = digits(b, 5, 2), let d = digits(b, 8, 2) else { return nil }
        var hh = 0.0, mm = 0.0
        if b.count >= 16, b[10] == 84, b[13] == 58, let h1 = digits(b, 11, 2), let m1 = digits(b, 14, 2) {
            hh = h1
            mm = m1
        }
        let year = Int(y) + (y <= 99 ? 1900 : 0)
        let m0 = Int(mo) - 1
        let ym = year + Int((Double(m0) / 12).rounded(.down))
        let dayNum = days(fromCivil: ym, ((m0 % 12) + 12) % 12 + 1, 1) + Int(d) - 1
        return Double(dayNum) * D + hh * H + mm * M - offMs
    }

    // MARK: events

    private func eventsOf(_ type: RelexValue) -> [RelexEvent] {
        guard case let .string(name) = type else { return [] }
        return self.events.filter { Relex.scalarsEqual($0.type, name) && $0.t <= now }
    }

    /// The widget's own events (an event without a widget, or a target without one, counts for all).
    private func selfEvents(_ types: [String]) -> [RelexEvent] {
        let mine = self.inputs.widget.flatMap { $0.isEmpty ? nil : $0 }
        return self.events.filter { e in
            guard types.contains(where: { Relex.scalarsEqual($0, e.type) }), e.t <= now else { return false }
            guard let widget = e.widget, !widget.isEmpty, let mine else { return true }
            return Relex.scalarsEqual(widget, mine)
        }
    }

    private func windowCount(_ list: [RelexEvent], _ win: RelexValue) -> (n: Int, h: Double) {
        guard let w = win.number else { return (list.count, INF) }
        var n = 0, h = INF
        for e in list where e.t > now - w {
            n += 1
            h = Relex.mn(h, e.t + w)
        }
        return (n, h)
    }

    /// A snooze in the log (the latest `snooze` event's `until`) or in the person's synced choices.
    func snoozed() -> RelexRes {
        var until = -INF
        if let last = self.selfEvents(["snooze"]).last, let u = last.props["until"].number, u > now {
            until = u
        }
        if let u = self.inputs.snoozedUntil, u > now {
            until = Swift.max(until, u)
        }
        return until > now ? K(.bool(true), until) : K(.bool(false))
    }

    // MARK: stocks

    private func stock(_ name: RelexValue) -> RelexStock? {
        guard case let .string(key) = name, let config = self.program.track[key], config.isPresent else { return nil }
        if let cached = self.stocks[key] {
            return cached
        }
        let stock = RelevanceTrack.stock(config: config, events: self.events, now: self.now)
        self.stocks[key] = stock
        return stock
    }

    // MARK: tasks

    private func taskView(_ name: RelexValue) -> TaskView? {
        guard case let .string(nm) = name else { return nil }
        var last: TaskView?
        var lastStarted: RelexEvent?
        var live = -INF
        for e in self.events where e.t <= now {
            guard let dot = e.type.utf8.lastIndex(of: 46) else { continue }
            let prefix = e.type[..<dot]
            // Any `<name>.<x>` keeps a running task alive (`<name>.progress`); `<name>.x.done` is another task's.
            if e.type.utf8.count > nm.utf8.count, e.type.utf8.starts(with: nm.utf8), e.type.utf8[e.type.utf8.index(e.type.utf8.startIndex, offsetBy: nm.utf8.count)] == 46 {
                live = Swift.max(live, e.t)
            }
            guard prefix.utf8.elementsEqual(nm.utf8) else { continue }
            let state = String(e.type[e.type.utf8.index(after: dot)...])
            if taskStates.contains(state) {
                last = TaskView(state: state, since: now - e.t, at: e.t, result: e.props.isPresent ? e.props : .emptyMap, h: INF)
                if state == "started" {
                    lastStarted = e
                }
            }
        }
        guard var view = last else { return nil }
        if view.state == "started" {
            view.state = "running"
            var limit = taskLiveness
            if let custom = lastStarted?.props["stale_after"].number, custom > 0 {
                limit = custom
            }
            if now > live + limit {
                view.state = "failed"
                view.at = live + limit
                view.since = now - view.at
                view.result = .map(["error": .string("stale")])
            } else {
                view.h = live + limit + 1
            }
        }
        return view
    }

    // MARK: nodes

    func eval(_ node: RelexNode) throws -> RelexRes {
        switch node {
        case let .literal(value):
            return K(value)
        case let .unknown(name, args):
            try self.count()
            for arg in args {
                _ = try self.eval(arg)
            }
            throw RelexError(kind: .unknownFunction, message: "unknown function \(name)()")
        case let .call(op, a):
            try self.count()
            func ev(_ i: Int) throws -> RelexRes {
                return i < a.count ? try self.eval(a[i]) : K(.null)
            }
            switch op {
            case .var_:
                if case let .literal(.string(name))? = a.first {
                    return try self.evalVar(name)
                }
                return K(.null)
            case .get:
                // A map: a string key, or an integral number as its digits. A list: an integral index in range.
                let o = try ev(0), k = try ev(1)
                var v = RelexValue.null
                var slope = 0.0
                switch (o.v, k.v) {
                case let (.map(m), .string(key)):
                    v = m[key] ?? .null
                    slope = o.members?[key] ?? 0
                case let (.map(m), .number(n)) where n.isFinite && n == n.rounded(.towardZero):
                    v = m[Relex.numberText(n)] ?? .null
                case let (.list(items), .number(n)) where n.isFinite && n == n.rounded(.towardZero) && n >= 0 && n < Double(items.count):
                    v = items[Int(n)]
                default:
                    break
                }
                return RelexRes(v: v, s: v.number == nil ? 0 : slope, h: Relex.mn(o.h, k.h))
            case .list:
                var xs: [RelexValue] = []
                var h = INF
                xs.reserveCapacity(a.count)
                for x in a {
                    let r = try self.eval(x)
                    xs.append(r.v)
                    h = Relex.mn(h, r.h)
                }
                return K(.list(xs), h)
            case .map:
                var o: [String: RelexValue] = [:]
                var h = INF
                var i = 0
                while i + 1 < a.count {
                    let x = try self.eval(a[i + 1])
                    let key: String
                    if case let .literal(k) = a[i] {
                        key = Relex.text(k)
                    } else {
                        key = ""
                    }
                    o[key] = x.v
                    h = Relex.mn(h, x.h)
                    if moves(x.s) {
                        h = Relex.mn(h, now + tick)
                    }
                    i += 2
                }
                return K(.map(o), h)
            case .and:
                let l = try ev(0)
                if !l.v.isTrue {
                    return K(.bool(false), l.h)
                }
                let r = try ev(1)
                return K(.bool(r.v.isTrue), Relex.mn(l.h, r.h))
            case .or:
                let l = try ev(0)
                if l.v.isTrue {
                    return K(.bool(true), l.h)
                }
                let r = try ev(1)
                return K(.bool(r.v.isTrue), Relex.mn(l.h, r.h))
            case .not:
                let x = try ev(0)
                return K(.bool(!x.v.isTrue), x.h)
            case .cond:
                let c = try ev(0)
                let x = try ev(c.v.isTrue ? 1 : 2)
                return RelexRes(v: x.v, s: x.s, h: Relex.mn(c.h, x.h), members: x.members)
            case .coalesce:
                let l = try ev(0)
                if !l.v.isNull {
                    return l
                }
                let r = try ev(1)
                return RelexRes(v: r.v, s: r.s, h: Relex.mn(l.h, r.h), members: r.members)
            case .neg:
                let x = try ev(0)
                if let d = x.v.number {
                    return RelexRes(v: .number(-d), s: -x.s, h: x.h)
                }
                return K(.null, x.h)
            case .add, .sub, .mul, .div, .mod:
                let l = try ev(0), r = try ev(1)
                return self.arith(op, l, r)
            case .eq, .ne, .lt, .le, .gt, .ge:
                let l = try ev(0), r = try ev(1)
                return self.compare(op, l, r)
            case .in_:
                let x = try ev(0), xs = try ev(1)
                let h = Relex.mn(Relex.mn(x.h, xs.h), moves(x.s) ? now + tick : INF)
                switch (xs.v, x.v) {
                case let (.list(items), _):
                    return K(.bool(items.contains { $0 == x.v }), h)
                case let (.string(hay), .string(needle)):
                    return K(.bool(Relex.contains(hay, needle)), h)
                case let (.map(m), _):
                    return K(.bool(m[Relex.text(x.v)] != nil), h)
                default:
                    return K(.bool(false), h)
                }
            default:
                return try self.evalCall(op, a)
            }
        }
    }

    private func count() throws {
        self.steps += 1
        if self.steps > self.maxSteps {
            throw RelexError(kind: .budget, message: "the expression is too expensive (step budget)")
        }
    }

    /// Numbers are always finite: a result that is not (overflow, NaN) is null.
    private func arith(_ op: RelexOp, _ l: RelexRes, _ r: RelexRes) -> RelexRes {
        let res = self.arithmetic(op, l, r)
        if case let .number(n) = res.v, !n.isFinite {
            return K(.null, res.h)
        }
        return res
    }

    private func arithmetic(_ op: RelexOp, _ l: RelexRes, _ r: RelexRes) -> RelexRes {
        let h = Relex.mn(l.h, r.h)
        if op == .add, case let .string(x) = l.v, case let .string(y) = r.v {
            return K(.string(x + y), h)
        }
        guard let lv = l.v.number, let rv = r.v.number else { return K(.null, h) }
        switch op {
        case .add:
            return RelexRes(v: .number(lv + rv), s: l.s + r.s, h: h)
        case .sub:
            return RelexRes(v: .number(lv - rv), s: l.s - r.s, h: h)
        case .mul:
            if moves(l.s) && moves(r.s) {
                return RelexRes(v: .number(lv * rv), s: 0, h: Relex.mn(h, now + tick))
            }
            return RelexRes(v: .number(lv * rv), s: l.s * rv + r.s * lv, h: h)
        case .div:
            if rv == 0 {
                return K(.null, moves(r.s) ? Relex.mn(h, now + tick) : h)
            }
            if moves(r.s) {
                return RelexRes(v: .number(lv / rv), s: 0, h: Relex.mn(h, now + tick))
            }
            return RelexRes(v: .number(lv / rv), s: l.s / rv, h: h)
        default:
            // %: the sign follows the divisor (a floored modulo).
            if rv == 0 {
                return K(.null, h)
            }
            return RelexRes(v: .number(lv - rv * (lv / rv).rounded(.down)), s: 0, h: moves(l.s) || moves(r.s) ? Relex.mn(h, now + tick) : h)
        }
    }

    private func compare(_ op: RelexOp, _ l: RelexRes, _ r: RelexRes) -> RelexRes {
        var h = Relex.mn(l.h, r.h)
        if let lv = l.v.number, let rv = r.v.number {
            let d = lv - rv, ds = l.s - r.s
            if ds != 0 {
                // The instant the two meet; horizons are whole milliseconds, after the crossing (§3.7 #6).
                let cross = now - d / ds
                if cross > now {
                    h = Relex.mn(h, cross.rounded(.down) + 1)
                } else if cross == now {
                    h = Relex.mn(h, now + 1)
                }
            }
            switch op {
            case .eq: return K(.bool(d == 0), h)
            case .ne: return K(.bool(d != 0), h)
            case .lt: return K(.bool(d < 0), h)
            case .le: return K(.bool(d <= 0), h)
            case .gt: return K(.bool(d > 0), h)
            default: return K(.bool(d >= 0), h)
            }
        }
        if op == .eq {
            return K(.bool(l.v == r.v), h)
        }
        if op == .ne {
            return K(.bool(l.v != r.v), h)
        }
        if case let .string(x) = l.v, case let .string(y) = r.v {
            let c = Relex.scalarsLess(x, y) ? -1 : Relex.scalarsLess(y, x) ? 1 : 0
            switch op {
            case .lt: return K(.bool(c < 0), h)
            case .le: return K(.bool(c <= 0), h)
            case .gt: return K(.bool(c > 0), h)
            default: return K(.bool(c >= 0), h)
            }
        }
        // An ordering with null, or between different types, is false.
        return K(.bool(false), h)
    }

    private func evalVar(_ name: String) throws -> RelexRes {
        // `let` names live with the variables and shadow the built-in ones (§3.7 #9).
        if let ir = self.program.lets[name] {
            if self.letStack.contains(name) {
                throw RelexError(kind: .cycle, message: "let \"\(name)\" refers to itself")
            }
            if let hit = self.letCache[name] {
                return hit
            }
            self.letStack.append(name)
            defer { self.letStack.removeLast() }
            let r = try self.eval(ir)
            self.letCache[name] = r
            return r
        }
        let L = self.local
        let nextDay = L.dayStartUtc + D
        switch name {
        case "now":
            return RelexRes(v: .number(now), s: 1, h: INF)
        case "hour":
            return K(.number(L.hour), cal(L.dayStartUtc + (L.hour + 1) * H))
        case "minute":
            let local = now + offMs
            return K(.number(L.minute), cal(now - (local - (local / M).rounded(.down) * M) + M))
        case "minutes":
            return RelexRes(v: .number(L.ms / M), s: 1 / M, h: cal(nextDay))
        case "weekday":
            return K(L.weekday >= 0 ? .string(weekdays[L.weekday]) : .null, cal(nextDay))
        case "is_weekend":
            return K(.bool(L.weekday == 5 || L.weekday == 6), cal(nextDay))
        case "today":
            return K(.string(self.todayString(L)), cal(nextDay))
        case "month":
            return K(.number(L.mo), cal(nextDay))
        case "day_of_month":
            return K(.number(L.dom), cal(nextDay))
        case "daypart":
            var part = "night", next = 6.0
            for (i, p) in dayparts.enumerated() where L.hour >= p.from {
                part = p.name
                next = i + 1 < dayparts.count ? dayparts[i + 1].from : 24
            }
            return K(.string(part), cal(L.dayStartUtc + next * H))
        case "surface":
            return K(.string(self.inputs.surface.isEmpty ? "apps" : self.inputs.surface))
        case "place":
            return K(self.inputs.place.map { .string($0) } ?? .null)
        case "online":
            return K(.bool(self.inputs.online))
        case "data":
            return K(self.inputs.data)
        case "state":
            return K(self.inputs.state)
        case "device":
            return K(self.inputs.device)
        case "self":
            return K(self.inputs.selfInfo)
        case "tasks":
            var names: [String] = []
            for e in self.events {
                guard let dot = e.type.utf8.lastIndex(of: 46), dot != e.type.utf8.startIndex else { continue }
                let state = String(e.type[e.type.utf8.index(after: dot)...])
                let task = String(e.type[..<dot])
                if taskStates.contains(state), !names.contains(task) {
                    names.append(task)
                }
            }
            var running = 0.0, needs = 0.0, failed = 0.0
            var h = INF
            for task in names {
                guard let view = self.taskView(.string(task)) else { continue }
                h = Relex.mn(h, view.h)
                switch view.state {
                case "running": running += 1
                case "needs_you": needs += 1
                case "failed": failed += 1
                default: break
                }
            }
            return K(.map(["running": .number(running), "needs_you": .number(needs), "failed": .number(failed)]), h)
        default:
            return K(.null)
        }
    }

    // MARK: the function library

    private func evalCall(_ op: RelexOp, _ a: [RelexNode]) throws -> RelexRes {
        var args: [RelexRes] = []
        var hAll = INF
        args.reserveCapacity(a.count)
        for x in a {
            let r = try self.eval(x)
            args.append(r)
            hAll = Relex.mn(hAll, r.h)
        }
        func v(_ i: Int) -> RelexValue {
            return i < args.count ? args[i].v : .null
        }
        func num(_ i: Int) -> Double? {
            return v(i).number
        }
        func pure(_ val: RelexValue) -> RelexRes {
            return K(val, args.contains { $0.s != 0 } ? Relex.mn(hAll, now + tick) : hAll)
        }
        switch op {
        case .time_between:
            guard let fromS = v(0).string, let toS = v(1).string, let from = parseClock(fromS), let to = parseClock(toS) else { return K(.null) }
            let L = self.local
            let inside = from <= to ? (L.ms >= from && L.ms < to) : (L.ms >= from || L.ms < to)
            return K(.bool(inside), cal(Relex.mn(L.dayStartUtc + from + (from > L.ms ? 0 : D), L.dayStartUtc + to + (to > L.ms ? 0 : D))))
        case .date_between:
            guard let s0 = v(0).string, let s1 = v(1).string, let A = parseMonthDay(s0), let B = parseMonthDay(s1) else { return K(.null) }
            let L = self.local
            let h = cal(L.dayStartUtc + D)
            if A.hasYear && B.hasYear {
                let t = self.todayString(L)
                return K(.bool(!Relex.scalarsLess(t, s0) && !Relex.scalarsLess(s1, t)), h)
            }
            let cur = L.mo * 100 + L.dom
            return K(.bool(A.k <= B.k ? (cur >= A.k && cur <= B.k) : (cur >= A.k || cur <= B.k)), h)
        case .days_until:
            guard let s = v(0).string, let t = self.parseDate(s) else { return K(.null) }
            // Computed with today's offset: a daylight-saving change before the next local midnight moves it.
            let nextDay = self.local.dayStartUtc + D
            return RelexRes(v: .number((t - now) / D), s: -1 / D, h: Relex.mn(hAll, self.transition <= nextDay ? self.transition : INF))
        case .since:
            guard let e = self.eventsOf(v(0)).last else { return K(.null) }
            return RelexRes(v: .number(now - e.t), s: 1, h: INF)
        case .happened:
            let c = self.windowCount(self.eventsOf(v(0)), v(1))
            return K(.bool(c.n > 0), c.h)
        case .count:
            let c = self.windowCount(self.eventsOf(v(0)), v(1))
            return K(.number(Double(c.n)), c.h)
        case .last:
            guard let e = self.eventsOf(v(0)).last else { return K(.null) }
            var o: [String: RelexValue] = [:]
            switch e.props {
            case let .map(m):
                o = m
            case let .list(items):
                for (i, x) in items.enumerated() {
                    o[String(i)] = x
                }
            default:
                break
            }
            o["t"] = .number(e.t)
            return K(.map(o))
        case .sum:
            var list = self.eventsOf(v(0)), h = INF
            if let w = num(2) {
                list = list.filter { $0.t > now - w }
                for e in list {
                    h = Relex.mn(h, e.t + w)
                }
            }
            let key = Relex.text(v(1))
            var acc = 0.0
            for e in list {
                acc += e.props[key].number ?? 0
            }
            return K(.number(acc), h)
        case .seen_count:
            let c = self.windowCount(self.selfEvents(["shown"]), v(0))
            return K(.number(Double(c.n)), c.h)
        case .used_count:
            let c = self.windowCount(self.selfEvents(useEvents), v(0))
            return K(.number(Double(c.n)), c.h)
        case .ignored_count:
            let lastUse = self.selfEvents(useEvents).last?.t ?? -INF
            return K(.number(Double(self.selfEvents(["shown"]).filter { $0.t > lastUse }.count)))
        case .since_used:
            guard let e = self.selfEvents(useEvents).last else { return K(.null) }
            return RelexRes(v: .number(now - e.t), s: 1, h: INF)
        case .snoozed:
            return self.snoozed()
        case .dismissed:
            let c = self.windowCount(self.selfEvents(["dismiss"]), v(0))
            return K(.bool(c.n > 0), c.h)
        case .stock:
            let t = self.stock(v(0))
            guard let t, let lv = t.level else { return K(.null, t?.h ?? INF) }
            return RelexRes(v: .number(lv), s: t.slope, h: t.h)
        case .rate:
            let t = self.stock(v(0))
            return K(t?.perDay.map { .number($0) } ?? .null, t?.h ?? INF)
        case .runout_in, .runout_at:
            let t = self.stock(v(0))
            guard let t, let lv = t.level, let pd = t.perDay, pd != 0, !pd.isNaN else { return K(.null, t?.h ?? INF) }
            let ms = lv / (pd / D)
            let slopeIn: Double = moves(t.slope) ? -1 : 0
            // runout_at = now + runout_in: fixed while the stock drains at its rate, moving with now under `use`.
            return op == .runout_in ? RelexRes(v: .number(ms), s: slopeIn, h: t.h) : RelexRes(v: .number(now + ms), s: 1 + slopeIn, h: t.h)
        case .age:
            guard let key = v(0).string, let u = self.inputs.dataUpdated[key] else { return K(.null) }
            return RelexRes(v: .number(now - u), s: 1, h: INF)
        case .stale, .fresh:
            guard let key = v(0).string, let u = self.inputs.dataUpdated[key], let w = num(1) else { return K(.bool(op == .stale), hAll) }
            let isStale = now - u > w
            return K(.bool(op == .stale ? isStale : !isStale), isStale ? hAll : Relex.mn(hAll, u + w + 1))
        case .has:
            return K(.bool(!v(0).isNull), hAll)
        case .task:
            guard let t = self.taskView(v(0)) else {
                return K(.map(["state": .null, "since": .null, "at": .null, "result": .null]), hAll)
            }
            // `since` moves with time; the map's members are read through `get`, which keeps no slope, so a
            // comparison on `task(x).since` gets its crossing from this map's horizon instead.
            return RelexRes(v: .map(["state": .string(t.state), "since": .number(t.since), "at": .number(t.at), "result": t.result]), s: 0, h: Relex.mn(hAll, t.h), members: ["since": 1])
        case .task_active:
            let t = self.taskView(v(0))
            return K(.bool(t?.state == "running" || t?.state == "needs_you"), Relex.mn(hAll, t?.h ?? INF))
        case .visible:
            let key = Relex.text(v(0))
            let full = key.contains("/") || (self.inputs.app ?? "").isEmpty ? key : (self.inputs.app ?? "") + "/" + key
            if let show = self.inputs.verdicts[full] {
                return K(.bool(show), hAll)
            }
            return K(.bool(true), hAll)
        case .at:
            guard let place = self.inputs.place, let wanted = v(0).string else { return K(.bool(false), hAll) }
            return K(.bool(Relex.scalarsEqual(place, wanted)), hAll)
        case .between:
            let lo = self.compare(.ge, args.count > 0 ? args[0] : K(.null), args.count > 1 ? args[1] : K(.null))
            let hi = self.compare(.le, args.count > 0 ? args[0] : K(.null), args.count > 2 ? args[2] : K(.null))
            return K(.bool(lo.v.isTrue && hi.v.isTrue), Relex.mn(lo.h, hi.h))
        case .min, .max:
            guard !args.isEmpty, args.allSatisfy({ $0.v.number != nil }) else { return K(.null, hAll) }
            var best = args[0], h = hAll
            for x in args.dropFirst() {
                let c = self.compare(op == .min ? .lt : .gt, x, best)
                h = Relex.mn(h, c.h)
                if c.v.isTrue {
                    best = x
                }
            }
            return RelexRes(v: best.v, s: best.s, h: h)
        case .abs:
            guard let x = num(0) else { return K(.null, hAll) }
            let s = args[0].s
            // At 0 it leaves upward whichever way x moves.
            let up = x > 0 || (x == 0 && s >= 0)
            return RelexRes(v: .number(Swift.abs(x)), s: up ? s : -s, h: moves(s) && x != 0 ? Relex.mn(hAll, self.crossing(x, s, 0)) : hAll)
        case .round:
            guard let x = num(0) else { return K(.null, hAll) }
            guard !v(1).isNull else { return self.stepped(x, args[0].s, 1, 0.5, hAll) }
            // `d` an integer in [-15, 15]; 10^d by repeated multiplication (no `pow`).
            guard let d = num(1), d == d.rounded(.towardZero), d >= -15, d <= 15 else { return K(.null, hAll) }
            let q = Relex.powerOfTen(Int(Swift.abs(d)))
            if d >= 0 {
                return self.stepped(x, args[0].s, q, 0.5, hAll)
            }
            let r = self.stepped(x / q, args[0].s / q, 1, 0.5, hAll)
            return K(.number((r.v.number ?? 0) * q), r.h)
        case .floor:
            guard let x = num(0) else { return K(.null, hAll) }
            return self.stepped(x, args[0].s, 1, 0, hAll)
        case .ceil:
            guard let x = num(0) else { return K(.null, hAll) }
            let f = self.stepped(-x, -args[0].s, 1, 0, hAll)
            return K(.number(-(f.v.number ?? 0)), f.h)
        case .clamp:
            guard let x = args.first else { return K(.null, hAll) }
            return self.scaleLike(x, num(1), num(2), num(1), num(2), hAll)
        case .scale:
            guard let x = args.first else { return K(.null, hAll) }
            return self.scaleLike(x, num(1), num(2), num(3), num(4), hAll)
        case .avg:
            let xs = self.nums(v(0))
            return K(xs.isEmpty ? .null : .number(xs.reduce(0, +) / Double(xs.count)), hAll)
        case .stddev:
            return K(self.sd(self.nums(v(0))).map { .number($0) } ?? .null, hAll)
        case .zscore:
            let xs = self.nums(v(1))
            guard let x = num(0), let s = self.sd(xs), moves(s) else { return pure(.null) }
            return pure(.number((x - xs.reduce(0, +) / Double(xs.count)) / s))
        case .pct_change:
            guard let x = num(0), let y = num(1), y != 0 else { return pure(.null) }
            return pure(.number((x - y) / Swift.abs(y) * 100))
        case .len:
            switch v(0) {
            case let .list(items):
                return K(.number(Double(items.count)), hAll)
            case let .string(s):
                return K(.number(Double(s.unicodeScalars.count)), hAll)
            case let .map(m):
                return K(.number(Double(m.count)), hAll)
            default:
                return K(.null, hAll)
            }
        case .score:
            guard case let .map(o) = v(0) else { return K(.null, hAll) }
            // The order of the additions is part of the result (§3.7 #13).
            var sum = 0.0, wsum = 0.0
            for w in scoreWeights {
                if let x = o[w.key]?.number {
                    sum += w.weight * Relex.mn(1, Relex.mx(0, x))
                    wsum += w.weight
                }
            }
            return K(wsum != 0 ? .number(Relex.round(100 * sum / wsum)) : .null, hAll)
        case .day:
            guard let t = num(0) else { return K(.null, hAll) }
            let L = self.local, T = self.localParts(t)
            let diff = Relex.round((T.dayStartUtc - L.dayStartUtc) / D)
            let name = T.weekday >= 0 ? dayNames[T.weekday] : "?"
            let txt = diff == 0 ? "today" : diff == 1 ? "tomorrow" : diff == -1 ? "yesterday"
                : diff > 1 && diff < 7 ? name : name + " " + Relex.numberText(T.dom) + "." + pad(T.mo)
            return K(.string(txt), cal(L.dayStartUtc + D))
        case .ago:
            guard let x0 = num(0) else { return K(.null, hAll) }
            let x = Swift.abs(x0)
            let txt = x >= 2 * D ? Relex.numberText(Relex.round(x / D)) + " days" : x >= D ? "1 day"
                : x >= 2 * H ? Relex.numberText(Relex.round(x / H)) + " hours" : x >= H ? "1 hour"
                : Relex.numberText(Relex.mx(1, Relex.round(x / M))) + " min"
            // The wording is a step function of a moving duration: its next step is exact.
            let s = x0 >= 0 ? args[0].s : -args[0].s
            let unit = x >= 2 * D ? D : x >= 2 * H ? H : M
            var h = self.stepped(x / unit, s / unit, 1, 0.5, hAll).h
            for edge in [H, 2 * H, D, 2 * D] {
                h = Relex.mn(h, self.crossing(x, s, edge))
            }
            return K(.string(txt), h)
        default:
            throw RelexError(kind: .unknownFunction, message: "unknown function \(op.rawValue)()")
        }
    }

    /// floor(x * p + shift) / p of a moving number: a step function whose next step is known exactly.
    private func stepped(_ xv: Double, _ xs: Double, _ p: Double, _ shift: Double, _ hAll: Double) -> RelexRes {
        let y = xv * p + shift
        // Half up is `Relex.round`, not `floor(x + 0.5)`, which is wrong at 0.49999999999999994 (§3.7 #1).
        let f = shift == 0.5 ? Relex.round(xv * p) : y.rounded(.down)
        var h = hAll
        if moves(xs) {
            let ys = xs * p
            let dt = ys > 0 ? (f + 1 - y) / ys : (y - f) / -ys
            h = Relex.mn(h, now + Relex.mx(1, dt.rounded(.down) + 1))
        }
        return K(.number(f / p), h)
    }

    private func nums(_ x: RelexValue) -> [Double] {
        guard case let .list(items) = x else { return [] }
        // Lists over 500 items are not counted (§4.4).
        guard items.count <= 500 else { return [] }
        return items.compactMap(\.number)
    }

    private func sd(_ xs: [Double]) -> Double? {
        if xs.count < 2 {
            return nil
        }
        let m = xs.reduce(0, +) / Double(xs.count)
        return (xs.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(xs.count - 1)).squareRoot()
    }

    /// The first whole ms after a moving x meets `level` (now + 1 when it meets it now); ∞ when it never will.
    private func crossing(_ xv: Double, _ xs: Double, _ level: Double) -> Double {
        if !moves(xs) {
            return INF
        }
        let t = now - (xv - level) / xs
        if t > now {
            return t.rounded(.down) + 1
        }
        return t == now ? now + 1 : INF
    }

    private func scaleLike(_ x: RelexRes, _ a: Double?, _ b: Double?, _ c: Double?, _ d: Double?, _ hAll: Double) -> RelexRes {
        guard let xv = x.v.number, let a, let b, let c, let d, a != b else { return K(.null, hAll) }
        let lo = Relex.mn(a, b), hi = Relex.mx(a, b)
        let k = (d - c) / (b - a)
        let cl = Relex.mn(hi, Relex.mx(lo, xv))
        var h = hAll, s = 0.0
        if moves(x.s) {
            // Inside, or on an edge and moving into the range: it moves with x until the edge it moves toward.
            if (xv > lo && xv < hi) || (xv == lo && x.s > 0) || (xv == hi && x.s < 0) {
                s = x.s * k
                h = Relex.mn(h, self.crossing(xv, x.s, x.s > 0 ? hi : lo))
            } else {
                h = Relex.mn(h, self.crossing(xv, x.s, xv <= lo ? lo : hi))
            }
        }
        return RelexRes(v: .number(c + (cl - a) * k), s: s, h: h)
    }
}
