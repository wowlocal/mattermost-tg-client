import Foundation

/// A bot's progress post in plain words (docs/relay-agent-progress.md, "The data"):
/// `props.relay_progress = {v, id, seg, state, lang, after, started, finished?, summary?, current?, steps[],
/// reasoning?, dropped?}`, set by the Hermes plugin on the post Hermes edits during a turn. The post's `message` is a
/// plain-text fallback for apps that don't read it.
public struct RelayProgressProps: Hashable, Sendable {
    /// Telegram's language ("ru" / "en"), set by the app: the block's words follow it (nil: the post's `lang`).
    nonisolated(unsafe) public static var uiLanguage: String?

    public static let propsKey = "relay_progress"
    /// Bounds on what is drawn, whatever a post carries.
    public static let maxSteps = 200
    public static let maxReasoning = 40
    public static let maxText = 200
    public static let maxDetail = 300
    public static let maxReasoningText = 1200

    public enum State: String, Hashable, Sendable {
        case running
        case done
        case failed
        case stopped
    }

    public struct Step: Hashable, Sendable {
        public var icon: String
        public var text: String
        public var detail: String?
        public var isNote: Bool
        public var isQuiet: Bool
        public var isError: Bool
        /// Seconds since the turn started.
        public var t: Double
        /// The same step repeated (shown as ×n).
        public var count: Int

        public init(icon: String, text: String, detail: String? = nil, isNote: Bool = false, isQuiet: Bool = false, isError: Bool = false, t: Double = 0, count: Int = 1) {
            self.icon = icon
            self.text = text
            self.detail = detail
            self.isNote = isNote
            self.isQuiet = isQuiet
            self.isError = isError
            self.t = t
            self.count = max(1, count)
        }
    }

    public struct Reasoning: Hashable, Sendable {
        public var text: String
        public var t: Double

        public init(text: String, t: Double) {
            self.text = text
            self.t = t
        }
    }

    /// A live summary line (0.25.4, the person's opt-in): what the agent is doing, in a few plain words.
    public struct Summary: Hashable, Sendable {
        public var icon: String
        public var text: String
        public var t: Double

        public init(icon: String, text: String, t: Double) {
            self.icon = icon
            self.text = text
            self.t = t
        }
    }

    public var version: Int
    public var id: String
    public var seg: Int
    public var state: State
    /// "ru" or "en": the language the person wrote in (the summary and the fallbacks use it).
    public var lang: String
    /// The bot's default for after the answer: keep the collapsed summary, or remove the steps.
    public var removeAfterAnswer: Bool
    /// Milliseconds since 1970.
    public var started: Int64
    public var finished: Int64?
    /// Milliseconds of the post's last write (a running line shows the minutes since `started`).
    public var updated: Int64?
    public var summary: String?
    public var current: (icon: String, text: String)?
    public var steps: [Step]
    public var reasoning: [Reasoning]
    public var summaries: [Summary] = []
    public var dropped: Int

    public static func == (lhs: RelayProgressProps, rhs: RelayProgressProps) -> Bool {
        return lhs.version == rhs.version && lhs.id == rhs.id && lhs.seg == rhs.seg && lhs.state == rhs.state && lhs.lang == rhs.lang && lhs.removeAfterAnswer == rhs.removeAfterAnswer && lhs.started == rhs.started && lhs.finished == rhs.finished && lhs.summary == rhs.summary && lhs.current?.icon == rhs.current?.icon && lhs.current?.text == rhs.current?.text && lhs.steps == rhs.steps && lhs.reasoning == rhs.reasoning && lhs.summaries == rhs.summaries && lhs.dropped == rhs.dropped
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(self.id)
        hasher.combine(self.seg)
        hasher.combine(self.state)
        hasher.combine(self.steps)
        hasher.combine(self.finished)
    }

    public init(id: String = "", seg: Int = 1, state: State = .running, lang: String = "en", removeAfterAnswer: Bool = false, started: Int64 = 0, finished: Int64? = nil, summary: String? = nil, current: (icon: String, text: String)? = nil, steps: [Step] = [], reasoning: [Reasoning] = [], dropped: Int = 0) {
        self.version = 1
        self.id = id
        self.seg = seg
        self.state = state
        self.lang = lang
        self.removeAfterAnswer = removeAfterAnswer
        self.started = started
        self.finished = finished
        self.updated = nil
        self.summary = summary
        self.current = current
        self.steps = steps
        self.reasoning = reasoning
        self.dropped = dropped
    }

    /// The progress of a post's props value (an object, or that object as a JSON string); nil when there is none, its
    /// version is newer than this build reads, or it has neither steps nor a current step.
    public init?(propsValue: Any?) {
        var object = propsValue as? [String: Any]
        if object == nil, let string = propsValue as? String, let data = string.data(using: .utf8) {
            object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let object else {
            return nil
        }
        // Every number from the post is finite and clamped before it becomes an integer: a NaN, an infinity or 1e300
        // would trap in Int(_:) (a malformed post must never crash the sync).
        func number(_ value: Any?, _ range: ClosedRange<Double> = -1e13 ... 1e13) -> Double? {
            let raw: Double?
            switch value {
            case let number as NSNumber:
                raw = number.doubleValue
            case let string as String:
                raw = Double(string)
            default:
                raw = nil
            }
            guard let raw, raw.isFinite else {
                return nil
            }
            return min(max(raw, range.lowerBound), range.upperBound)
        }
        let small: ClosedRange<Double> = 0 ... 9999
        let time: ClosedRange<Double> = 0 ... 1e13
        func text(_ value: Any?, _ limit: Int) -> String? {
            guard let string = value as? String else {
                return nil
            }
            let clean = string.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ").trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else {
                return nil
            }
            return clean.count > limit ? String(clean.prefix(limit - 1)) + "…" : clean
        }
        let version = number(object["v"], small).map { Int($0) } ?? 1
        guard version == 1 else {
            return nil
        }
        self.version = version
        self.id = (object["id"] as? String) ?? ""
        self.seg = max(1, number(object["seg"], small).map { Int($0) } ?? 1)
        self.state = (object["state"] as? String).flatMap(State.init(rawValue:)) ?? .running
        // The block's own words (the summary, «Работаю…») follow Telegram's language when the app sets it, as
        // Telegram's own strings do (pipeline CHAT-001); the bot's step texts stay as the bot wrote them.
        self.lang = RelayProgressProps.uiLanguage ?? ((object["lang"] as? String) == "ru" ? "ru" : "en")
        self.removeAfterAnswer = (object["after"] as? String) == "remove"
        self.started = Int64(number(object["started"], time) ?? 0)
        self.finished = number(object["finished"], time).map { Int64($0) }
        self.updated = number(object["updated"], time).map { Int64($0) }
        self.summary = text(object["summary"], 80)
        if let current = object["current"] as? [String: Any], let currentText = text(current["text"], Self.maxText) {
            self.current = (text(current["icon"], 8) ?? "⚙️", currentText)
        } else {
            self.current = nil
        }
        var steps: [Step] = []
        for raw in (object["steps"] as? [Any] ?? []).suffix(Self.maxSteps) {
            guard let step = raw as? [String: Any], let stepText = text(step["text"], Self.maxText) else {
                continue
            }
            steps.append(Step(icon: text(step["icon"], 8) ?? "⚙️", text: stepText, detail: text(step["detail"], Self.maxDetail), isNote: (step["kind"] as? String) == "note", isQuiet: (step["quiet"] as? Bool) ?? false, isError: (step["err"] as? Bool) ?? false, t: number(step["t"], 0 ... 1e7) ?? 0, count: number(step["n"], 1 ... 9999).map { Int($0) } ?? 1))
        }
        self.steps = steps
        var reasoning: [Reasoning] = []
        for raw in (object["reasoning"] as? [Any] ?? []).suffix(Self.maxReasoning) {
            guard let entry = raw as? [String: Any], let entryText = text(entry["text"], Self.maxReasoningText) else {
                continue
            }
            reasoning.append(Reasoning(text: entryText, t: number(entry["t"], 0 ... 1e7) ?? 0))
        }
        self.reasoning = reasoning
        var summaries: [Summary] = []
        for raw in (object["summaries"] as? [Any] ?? []).suffix(Self.maxReasoning) {
            guard let entry = raw as? [String: Any], let entryText = text(entry["text"], 120) else {
                continue
            }
            summaries.append(Summary(icon: text(entry["icon"], 8) ?? "💭", text: entryText, t: number(entry["t"], 0 ... 1e7) ?? 0))
        }
        self.summaries = summaries
        self.dropped = number(object["dropped"], small).map { Int($0) } ?? 0
        if self.steps.isEmpty && self.current == nil {
            return nil
        }
    }

    /// Whether the turn has ended (the summary replaces the current step).
    public var isFinished: Bool {
        return self.state != .running
    }
}

/// The person's choices for progress posts (Relay settings, docs/relay-agent-progress.md §5).
public struct AgentProgressSettings: Hashable, Sendable, Codable {
    /// Show the model's reasoning in the expanded history.
    public var showReasoning: Bool
    /// Keep the steps (the collapsed summary) after the answer; nil follows the bot's default.
    public var keepAfterAnswer: Bool?
    /// Each step's technical line (the tool and its arguments) in the expanded history.
    public var showDetails: Bool
    /// The live summaries (0.25.4) between the steps in the expanded history.
    public var showSummaries: Bool

    public init(showReasoning: Bool = false, keepAfterAnswer: Bool? = nil, showDetails: Bool = true, showSummaries: Bool = false) {
        self.showReasoning = showReasoning
        self.keepAfterAnswer = keepAfterAnswer
        self.showDetails = showDetails
        self.showSummaries = showSummaries
    }

    private enum CodingKeys: String, CodingKey {
        case showReasoning, keepAfterAnswer, showDetails, showSummaries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.showReasoning = try container.decodeIfPresent(Bool.self, forKey: .showReasoning) ?? false
        self.keepAfterAnswer = try container.decodeIfPresent(Bool.self, forKey: .keepAfterAnswer)
        self.showDetails = try container.decodeIfPresent(Bool.self, forKey: .showDetails) ?? true
        self.showSummaries = try container.decodeIfPresent(Bool.self, forKey: .showSummaries) ?? false
    }
}

/// A progress post as the text of one message: a block quote collapsed to its first line (the current step, or the
/// summary once the turn ended) that expands into every step, with each step's technical detail as a secondary line
/// and, if the person wants it, the model's reasoning between them.
public enum AgentProgressBlock {
    public struct Rendered: Hashable, Sendable {
        public var text: String
        public var entities: [TextEntity]
        /// The person (or the bot's default) removes the steps after the answer: the message is not shown.
        public var hidden: Bool
    }

    public static func summary(_ props: RelayProgressProps) -> String {
        // The plugin's `summary` is worded in the conversation's language; with Telegram's language set (the app),
        // the block words it itself, so a Russian interface never shows «✓ 1 step · 19 s» (rc-1 QA CHAT-024).
        if RelayProgressProps.uiLanguage == nil, let summary = props.summary {
            return summary
        }
        let count = props.steps.filter { !$0.isNote }.reduce(0) { $0 + $1.count }
        let seconds = props.finished.map { Double(max(0, $0 - props.started)) / 1000.0 } ?? 0
        return summaryText(steps: count, seconds: seconds, lang: props.lang, state: props.state)
    }

    /// «✓ 14 шагов · 2 мин» / "✓ 14 steps · 2 min" (the plugin sends the same in `summary`).
    public static func summaryText(steps: Int, seconds: Double, lang: String, state: RelayProgressProps.State) -> String {
        let secs = max(0, Int(seconds.rounded()))
        let duration: String
        if secs < 60 {
            duration = lang == "ru" ? "\(secs) с" : "\(secs) s"
        } else {
            let minutes = Int((Double(secs) / 60.0).rounded())
            duration = lang == "ru" ? "\(minutes) мин" : "\(minutes) min"
        }
        let count: String
        let mark: String
        if lang == "ru" {
            let n10 = steps % 10, n100 = steps % 100
            let word = (n10 == 1 && n100 != 11) ? "шаг" : ((2 ... 4).contains(n10) && !(12 ... 14).contains(n100)) ? "шага" : "шагов"
            count = "\(steps) \(word)"
            mark = state == .failed ? "!  Ошибка ·" : state == .stopped ? "■  Остановлено ·" : "✓"
        } else {
            count = "\(steps) step" + (steps == 1 ? "" : "s")
            mark = state == .failed ? "!  Failed ·" : state == .stopped ? "■  Stopped ·" : "✓"
        }
        return "\(mark) \(count) · \(duration)"
    }

    /// The first line: the summary once finished, else the current step (with the minutes so far after the first one).
    public static func header(_ props: RelayProgressProps) -> String {
        if props.isFinished {
            return summary(props)
        }
        let active = props.current?.text ?? props.steps.last(where: { !$0.isQuiet })?.text ?? props.steps.last?.text
            ?? (props.lang == "ru" ? "Работаю" : "Working")
        var line = "●  " + active
        if !line.hasSuffix("…") && !line.hasSuffix("...") { line += "…" }
        if let updated = props.updated, props.started > 0, updated - props.started >= 60_000 {
            let minutes = Int((Double(updated - props.started) / 60_000.0).rounded(.down))
            line += props.lang == "ru" ? " · \(minutes) мин" : " · \(minutes) min"
        }
        return line
    }

    /// Relative to the start of the turn, including across progress segments.
    private static func timed(_ seconds: Double, _ value: String) -> String {
        let t = Int(min(1e7, max(0, seconds.isFinite ? seconds : 0)))
        return String(format: "%d:%02d  ", t / 60, t % 60) + value
    }

    public static func render(_ props: RelayProgressProps, settings: AgentProgressSettings = AgentProgressSettings()) -> Rendered {
        let keep = settings.keepAfterAnswer ?? !props.removeAfterAnswer
        let hidden = props.isFinished && !keep

        var text = header(props)
        var entities: [TextEntity] = []
        func length(_ string: String) -> Int {
            return (string as NSString).length
        }
        func appendLine(_ line: String, secondary: Bool) {
            text += "\n"
            let start = length(text)
            text += line
            if secondary {
                entities.append(TextEntity(range: start ..< length(text), type: .secondary))
            }
        }
        if props.dropped > 0 {
            appendLine(props.lang == "ru" ? "… ещё \(props.dropped) раньше" : "… \(props.dropped) earlier", secondary: true)
        }
        // Steps, reasoning and live summaries in time order (reasoning and summaries come before the step after them).
        var notes: [(t: Double, line: String)] = []
        if settings.showReasoning {
            notes += props.reasoning.map { (t: $0.t, line: timed($0.t, $0.text)) }
        }
        if settings.showSummaries {
            notes += props.summaries.map { (t: $0.t, line: timed($0.t, $0.text)) }
        }
        var pending = notes.enumerated().sorted { ($0.element.t, $0.offset) < ($1.element.t, $1.offset) }.map { $0.element }[...]
        for step in props.steps {
            while let next = pending.first, next.t <= step.t {
                appendLine(next.line, secondary: true)
                pending = pending.dropFirst()
            }
            let title = step.text + (step.count > 1 ? " ×\(step.count)" : "") + (step.isError ? (props.lang == "ru" ? " · Ошибка" : " · Failed") : "")
            appendLine(timed(step.t, title), secondary: false)
            if settings.showDetails, let detail = step.detail {
                appendLine(detail, secondary: true)
            }
        }
        for entry in pending {
            appendLine(entry.line, secondary: true)
        }
        entities.insert(TextEntity(range: 0 ..< length(text), type: .collapsedQuote(lines: 1)), at: 0)
        return Rendered(text: text, entities: entities, hidden: hidden)
    }
}
