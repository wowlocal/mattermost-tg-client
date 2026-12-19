import Foundation

/// The transcript of a voice call with an agent (docs/livekit-calls-native-ui.md, "Voice bots"): after the call record,
/// the voice worker posts, as the bot, a normal post with `props.relay_voice_transcript =
/// {v, call_id, record_post_id, duration_ms, agent_name, lines: [{role: user|agent, text}]}`. Its `message` is a
/// markdown fallback (`**Расшифровка звонка** · 2 мин` and a quote) for apps that don't read the props.
public struct RelayVoiceTranscript: Hashable, Sendable {
    public static let propsKey = "relay_voice_transcript"
    /// Bounds on what is drawn, whatever a post carries.
    public static let maxLines = 400
    public static let maxLineText = 4000
    public static let maxName = 64

    public enum Role: String, Hashable, Sendable {
        case user
        case agent
    }

    public struct Line: Hashable, Sendable {
        public var role: Role
        public var text: String

        public init(role: Role, text: String) {
            self.role = role
            self.text = text
        }
    }

    public var callId: String
    public var recordPostId: String
    public var durationMs: Int64
    public var agentName: String
    public var lines: [Line]

    public init(callId: String = "", recordPostId: String = "", durationMs: Int64 = 0, agentName: String = "", lines: [Line]) {
        self.callId = callId
        self.recordPostId = recordPostId
        self.durationMs = durationMs
        self.agentName = agentName
        self.lines = lines
    }

    /// The transcript of a post's props value (an object, or that object as a JSON string); nil when there is none,
    /// its version is not 1 (the post's markdown fallback is shown instead), or it has no line with text.
    public init?(propsValue: Any?) {
        var object = propsValue as? [String: Any]
        if object == nil, let string = propsValue as? String, let data = string.data(using: .utf8) {
            object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let object else {
            return nil
        }
        // Every number is checked finite and clamped before it becomes an integer (a malformed post must never trap).
        func number(_ value: Any?) -> Double? {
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
            return min(max(raw, 0), 1e12)
        }
        guard let version = number(object["v"]), version == 1 else {
            return nil
        }
        func clipped(_ string: String, _ limit: Int) -> String {
            return string.count > limit ? String(string.prefix(limit - 1)) + "…" : string
        }
        self.callId = (object["call_id"] as? String) ?? ""
        self.recordPostId = (object["record_post_id"] as? String) ?? ""
        self.durationMs = Int64(number(object["duration_ms"]) ?? 0)
        let name = ((object["agent_name"] as? String) ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        self.agentName = clipped(name, Self.maxName)
        var lines: [Line] = []
        for raw in (object["lines"] as? [Any] ?? []).prefix(Self.maxLines) {
            guard let entry = raw as? [String: Any], let role = (entry["role"] as? String).flatMap(Role.init(rawValue:)), let text = entry["text"] as? String else {
                continue
            }
            // One line per turn: a turn's own line breaks would read as another speaker's line.
            let clean = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
            guard !clean.isEmpty else {
                continue
            }
            lines.append(Line(role: role, text: clipped(clean, Self.maxLineText)))
        }
        guard !lines.isEmpty else {
            return nil
        }
        self.lines = lines
    }
}

/// A transcript post as the text of one message, Telegram-like: «Расшифровка звонка · 2 мин» ("Call transcript ·
/// 2 min") with the title in bold, then an expandable block quote, collapsed, with one line per turn that starts with
/// the speaker in bold («Вы»/"You", or the agent's name).
public enum RelayVoiceTranscriptBlock {
    public struct Rendered: Hashable, Sendable {
        public var text: String
        public var entities: [TextEntity]
    }

    /// The quote's lines while collapsed (Telegram's expandable quote shows three).
    public static let collapsedLines = 3

    /// «2 мин», «45 с» / "2 min", "45 s" (like the agent progress summary).
    public static func durationText(milliseconds: Int64, russian: Bool) -> String {
        let seconds = max(0, Int((Double(milliseconds) / 1000.0).rounded()))
        if seconds < 60 {
            return russian ? "\(seconds) с" : "\(seconds) s"
        }
        let minutes = Int((Double(seconds) / 60.0).rounded())
        return russian ? "\(minutes) мин" : "\(minutes) min"
    }

    /// `russian`: the app's language (Telegram's language setting, `RelayProgressProps.uiLanguage`).
    public static func render(_ transcript: RelayVoiceTranscript, russian: Bool) -> Rendered {
        func length(_ string: String) -> Int {
            return (string as NSString).length
        }
        let title = russian ? "Расшифровка звонка" : "Call transcript"
        var text = title
        var entities: [TextEntity] = [TextEntity(range: 0 ..< length(title), type: .bold)]
        if transcript.durationMs > 0 {
            text += " · " + durationText(milliseconds: transcript.durationMs, russian: russian)
        }
        text += "\n"
        let quoteStart = length(text)
        var speakers: [TextEntity] = []
        let agentName = transcript.agentName.isEmpty ? (russian ? "Агент" : "Agent") : transcript.agentName
        for (index, line) in transcript.lines.enumerated() {
            if index > 0 {
                text += "\n"
            }
            let speaker = line.role == .user ? (russian ? "Вы" : "You") : agentName
            let start = length(text)
            text += speaker + ":"
            speakers.append(TextEntity(range: start ..< length(text), type: .bold))
            text += " " + line.text
        }
        entities.append(TextEntity(range: quoteStart ..< length(text), type: .collapsedQuote(lines: collapsedLines)))
        entities.append(contentsOf: speakers)
        return Rendered(text: text, entities: entities)
    }
}
