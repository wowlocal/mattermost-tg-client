import Foundation

/// Buttons under a post (docs/relay-post-actions.md), as plain values the iOS and macOS converters turn into an
/// inline keyboard (`ReplyMarkupMessageAttribute`):
/// - Mattermost's interactive message attachments (`props.attachments[].actions`): a tap is
///   `POST /posts/{post}/actions/{id}` (`selected_option` for menus);
/// - an agent's typed approval prompt (`AgentApprovalPrompt`): a tap posts the command the prompt asks for.
public struct PostActionButton: Equatable {
    public enum Style: Equatable {
        case plain
        case primary
        case success
        case danger
    }

    public struct Option: Equatable {
        public var text: String
        public var value: String

        public init(text: String, value: String) {
            self.text = text
            self.value = value
        }
    }

    /// One action of a message attachment.
    public struct Integration: Equatable {
        public var id: String
        public var name: String
        public var isSelect: Bool
        public var options: [Option]
        /// `users` or `channels` for dynamic menus.
        public var dataSource: String
        /// Set for actions of ephemeral posts, which are not in the database.
        public var cookie: String

        public init(id: String, name: String, isSelect: Bool = false, options: [Option] = [], dataSource: String = "", cookie: String = "") {
            self.id = id
            self.name = name
            self.isSelect = isSelect
            self.options = options
            self.dataSource = dataSource
            self.cookie = cookie
        }
    }

    public enum Kind: Equatable {
        case integration(Integration)
        /// Posts `command` as the user's message in the prompt's channel and thread.
        case reply(command: String, choice: AgentApprovalChoice)
        /// Shows what was answered; does nothing.
        case answered
    }

    public var title: String
    public var style: Style
    public var isDisabled: Bool
    public var kind: Kind

    public init(title: String, style: Style = .plain, isDisabled: Bool = false, kind: Kind) {
        self.title = title
        self.style = style
        self.isDisabled = isDisabled
        self.kind = kind
    }
}

/// `props.attachments[].actions` → rows of buttons, as Mattermost's clients lay them out on a phone: buttons
/// two to a row in their order, every menu on its own row. Actions without an id or a name are skipped (the
/// server can't route them).
public enum PostActionLayout {
    /// At most this many rows under one post (Mattermost sets no limit; a runaway integration shouldn't bury the chat).
    public static let maxRows = 12

    /// `attachments`: the `props.attachments` value as Foundation objects (`JSONValue.foundationObject`).
    public static func rows(attachments: Any?) -> [[PostActionButton]] {
        guard let attachments = attachments as? [Any] else {
            return []
        }
        var rows: [[PostActionButton]] = []
        for attachment in attachments {
            guard let attachment = attachment as? [String: Any] else {
                continue
            }
            rows.append(contentsOf: self.rows(actions: attachment["actions"]))
        }
        return Array(rows.prefix(self.maxRows))
    }

    /// Whether any attachment carries an action (button or menu), shown or not.
    public static func hasActions(attachments: Any?) -> Bool {
        guard let attachments = attachments as? [Any] else {
            return false
        }
        return attachments.contains(where: { (($0 as? [String: Any])?["actions"] as? [Any])?.isEmpty == false })
    }

    /// One attachment's `actions`.
    public static func rows(actions: Any?) -> [[PostActionButton]] {
        guard let actions = actions as? [Any] else {
            return []
        }
        var rows: [[PostActionButton]] = []
        var pending: [PostActionButton] = []
        func flush() {
            if !pending.isEmpty {
                rows.append(pending)
                pending = []
            }
        }
        for action in actions {
            guard let action = action as? [String: Any] else {
                continue
            }
            let id = scalarString(action["id"]) ?? ""
            let name = scalarString(action["name"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if id.isEmpty || name.isEmpty {
                continue
            }
            let isSelect = scalarString(action["type"]) == "select"
            let options = ((action["options"] as? [Any]) ?? []).compactMap { option -> PostActionButton.Option? in
                guard let option = option as? [String: Any], let text = scalarString(option["text"]), let value = scalarString(option["value"]) else {
                    return nil
                }
                return PostActionButton.Option(text: text, value: value)
            }
            let integration = PostActionButton.Integration(
                id: id,
                name: name,
                isSelect: isSelect,
                options: options,
                dataSource: scalarString(action["data_source"]) ?? "",
                cookie: scalarString(action["cookie"]) ?? ""
            )
            let button = PostActionButton(
                title: isSelect ? name + " ▾" : name,
                style: self.style(scalarString(action["style"]) ?? ""),
                isDisabled: scalarString(action["disabled"]) == "true",
                kind: .integration(integration)
            )
            if isSelect {
                flush()
                rows.append([button])
            } else {
                pending.append(button)
                if pending.count == 2 {
                    flush()
                }
            }
        }
        flush()
        return rows
    }

    /// Mattermost's button styles; `default`, `warning` and hex colours have no Telegram counterpart.
    public static func style(_ value: String) -> PostActionButton.Style {
        switch value.lowercased() {
        case "good", "success":
            return .success
        case "danger":
            return .danger
        case "primary":
            return .primary
        default:
            return .plain
        }
    }

    /// A JSON scalar as Mattermost's Go server reads it into a string (numbers and booleans included).
    static func scalarString(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        default:
            return nil
        }
    }
}

/// The answers of an agent's approval (Hermes `approvals`: `once`, `session`, `always`, `deny`).
public enum AgentApprovalChoice: String, Equatable, CaseIterable, Codable {
    case once
    case session
    case always
    case deny

    /// Hermes's own button labels (`gateway.exec_approval.action_*`).
    public var title: String {
        switch self {
        case .once:
            return "Allow Once"
        case .session:
            return "Allow Session"
        case .always:
            return "Always Allow"
        case .deny:
            return "Deny"
        }
    }

    public var style: PostActionButton.Style {
        switch self {
        case .once:
            return .success
        case .session, .always:
            return .plain
        case .deny:
            return .danger
        }
    }
}

/// What this device knows of a typed prompt: nothing yet (its buttons), the answer it sent (Hermes's reply in the
/// chat confirms it), or that it is no longer pending (answered elsewhere, superseded, expired).
public enum AgentApprovalState: Equatable {
    case open
    case sent(AgentApprovalChoice)
    case closed

    public static let closedTitle = "No longer pending"
    public static let closedMessage = "This request is no longer pending."
}

/// An agent's typed approval prompt: Hermes asks before a dangerous command, and on Mattermost (without its
/// `approval_buttons` card) the prompt only names the commands to type back:
///
///     ⚠️ **Hermes wants to run a command that needs your OK**
///     ```
///     rm -rf /tmp/x
///     ```
///     Why it was flagged: recursive delete
///
///     Reply `/approve` to run it once, `/approve session` to allow this pattern for the rest of this session,
///     `/approve always` to allow it permanently, or `/deny` to cancel.
///     If you don't answer within 5 minutes it will NOT run.
///
/// The wording follows the agent's language; the commands don't. A prompt is a bot's post without attachments, with
/// the command in a fenced block and, in the text after the last fence, inline-code commands of one prefix (`/` or
/// `!`, Hermes's `typed_command_prefix`) that include a deny and at least one approve. Only the text after the last
/// fence counts, so a command that itself contains fences and backticks can't add choices.
public struct AgentApprovalPrompt: Equatable {
    public var prefix: String
    /// In the order once, session, always, deny.
    public var choices: [AgentApprovalChoice]
    /// How long the agent waits (its stated deadline; Hermes's default 5 minutes when the text names none).
    public var deadlineSeconds: Int

    public init(prefix: String, choices: [AgentApprovalChoice], deadlineSeconds: Int = AgentApprovalPrompt.defaultDeadlineSeconds) {
        self.prefix = prefix
        self.choices = choices
        self.deadlineSeconds = deadlineSeconds
    }

    public static let defaultDeadlineSeconds = 300

    /// The command for `choice`; `mention` (the agent's username) in channels and groups, where Hermes only reads
    /// posts that mention it (it strips the mention before reading the command).
    public func command(_ choice: AgentApprovalChoice, mention: String? = nil) -> String {
        let command: String
        switch choice {
        case .once:
            command = self.prefix + "approve"
        case .session:
            command = self.prefix + "approve session"
        case .always:
            command = self.prefix + "approve always"
        case .deny:
            command = self.prefix + "deny"
        }
        if let mention, !mention.isEmpty {
            return "@" + mention + " " + command
        }
        return command
    }

    /// The prompt of a post: its message, when the post has no message attachments. Hermes's button card carries
    /// the same text plus an attachment, also once resolved (`[{"text": "✅ Approved once"}]`): its buttons, or
    /// their absence, are the card's own.
    public static func parse(message: String, attachments: Any?) -> AgentApprovalPrompt? {
        if let attachments = attachments as? [Any], !attachments.isEmpty {
            return nil
        }
        return self.parse(message)
    }

    /// The prompt in a post's message, or nil.
    public static func parse(_ message: String) -> AgentApprovalPrompt? {
        guard message.utf8.count <= 64 * 1024, let tail = self.textAfterLastFence(message) else {
            return nil
        }
        var prefix: String?
        var found = Set<AgentApprovalChoice>()
        for span in self.inlineCodeSpans(tail) {
            guard let (spanPrefix, choice) = self.command(span) else {
                continue
            }
            if let prefix, prefix != spanPrefix {
                return nil
            }
            prefix = spanPrefix
            found.insert(choice)
        }
        guard let prefix, found.contains(.deny), found.count >= 2 else {
            return nil
        }
        return AgentApprovalPrompt(prefix: prefix, choices: AgentApprovalChoice.allCases.filter { found.contains($0) }, deadlineSeconds: self.deadlineSeconds(tail))
    }

    /// Rows of the prompt's buttons: two to a row, Deny last; a sent or closed prompt is one disabled button.
    public func rows(state: AgentApprovalState) -> [[PostActionButton]] {
        switch state {
        case let .sent(choice):
            return [[PostActionButton(title: "✓ Sent: " + choice.title, style: choice.style, isDisabled: true, kind: .answered)]]
        case .closed:
            return [[PostActionButton(title: AgentApprovalState.closedTitle, style: .plain, isDisabled: true, kind: .answered)]]
        case .open:
            let buttons = self.choices.map { choice in
                PostActionButton(title: choice.title, style: choice.style, kind: .reply(command: self.command(choice), choice: choice))
            }
            return stride(from: 0, to: buttons.count, by: 2).map { Array(buttons[$0 ..< min($0 + 2, buttons.count)]) }
        }
    }

    /// A stable fingerprint of a prompt's text (FNV-1a 64 over UTF-8, hex): the button carries it, and a tap is
    /// refused when the post on the server no longer has the same text.
    public static func fingerprint(_ message: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in message.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    /// `/approve`, `/approve session`, `/approve always`, `/deny` (or with `!`); nothing else.
    static func command(_ span: String) -> (String, AgentApprovalChoice)? {
        let words = span.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = words.first, words.count <= 2, let prefix = first.first, prefix == "/" || prefix == "!" else {
            return nil
        }
        let name = first.dropFirst().lowercased()
        switch (name, words.count == 2 ? words[1].lowercased() : nil) {
        case ("approve", nil):
            return (String(prefix), .once)
        case ("approve", "session"):
            return (String(prefix), .session)
        case ("approve", "always"):
            return (String(prefix), .always)
        case ("deny", nil):
            return (String(prefix), .deny)
        default:
            return nil
        }
    }

    /// Whether a post's text answers a prompt: an approve or deny command, alone (after an optional `@mention`).
    public static func isAnswer(_ message: String) -> Bool {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("@"), let space = text.firstIndex(where: { $0 == " " || $0 == "\n" }) {
            text = text[space...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { $0.lowercased() }
        guard let first = words.first, let prefix = first.first, prefix == "/" || prefix == "!" else {
            return false
        }
        let name = first.dropFirst()
        return name == "approve" || name == "deny"
    }

    /// The text after the last fenced block; nil without a complete fenced block. Fences follow CommonMark: a block
    /// opened by N backticks closes on a line of at least N backticks and nothing else.
    static func textAfterLastFence(_ text: String) -> String? {
        var fence = 0
        var tail: [Substring] = []
        var sawBlock = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let ticks = trimmed.prefix(while: { $0 == "`" }).count
            if fence == 0 {
                if ticks >= 3 {
                    fence = ticks
                    tail = []
                } else {
                    tail.append(line)
                }
            } else if ticks >= fence && ticks == trimmed.count {
                fence = 0
                sawBlock = true
                tail = []
            }
        }
        return sawBlock && fence == 0 ? tail.joined(separator: "\n") : nil
    }

    /// The stated deadline: "within 5 minutes" / "30 seconds" / "1 hour" (English, Hermes's default wording);
    /// otherwise Hermes's default.
    static func deadlineSeconds(_ text: String) -> Int {
        let pattern = #"within\s+(\d+)\s*(second|sec|minute|min|hour|hr)s?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numberRange = Range(match.range(at: 1), in: text), let unitRange = Range(match.range(at: 2), in: text),
              let number = Int(text[numberRange]), number > 0 else {
            return self.defaultDeadlineSeconds
        }
        switch text[unitRange].lowercased() {
        case "second", "sec":
            return number
        case "hour", "hr":
            return number * 3600
        default:
            return number * 60
        }
    }

    /// Single-backtick spans on one line.
    static func inlineCodeSpans(_ text: String) -> [String] {
        var spans: [String] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "`", omittingEmptySubsequences: false)
            // Odd indexes are inside backticks when the line's backticks pair up.
            var index = 1
            while index < parts.count - 1 {
                let span = parts[index].trimmingCharacters(in: .whitespaces)
                if !span.isEmpty {
                    spans.append(span)
                }
                index += 2
            }
        }
        return spans
    }
}

/// Whether a typed prompt is still the one a typed answer would reach. Hermes resolves a session's *oldest* pending
/// approval on `/approve` or `/deny`, not the one a person looks at, so a tap sends its command only when the
/// prompt is the agent's only open request in its channel and thread (docs/relay-post-actions.md, "Guards").
public enum AgentApprovalPending {
    public struct Item: Equatable {
        public var id: String
        public var userId: String
        /// The thread root; empty for a top-level post.
        public var rootId: String
        /// Milliseconds.
        public var createAt: Int64
        public var message: String
        public var hasAttachments: Bool
        public var isDeleted: Bool

        public init(id: String, userId: String, rootId: String, createAt: Int64, message: String, hasAttachments: Bool = false, isDeleted: Bool = false) {
            self.id = id
            self.userId = userId
            self.rootId = rootId
            self.createAt = createAt
            self.message = message
            self.hasAttachments = hasAttachments
            self.isDeleted = isDeleted
        }
    }

    public enum Verdict: Equatable {
        case pending
        /// An approve or deny was posted after it.
        case answered
        /// The agent asked again after it.
        case superseded
        /// An older request of the agent is still open there: a typed answer would resolve that one.
        case earlierOpen
        /// Past its stated deadline.
        case expired
        /// Not a typed prompt of this agent (any more).
        case notAPrompt
    }

    /// How far back `posts` must reach: older open prompts could still be pending.
    public static func windowStart(prompt: Item, deadlineSeconds: Int) -> Int64 {
        return prompt.createAt - Int64(deadlineSeconds) * 1000 - 60_000
    }

    /// `posts`: the channel's posts from `windowStart` on (any thread; only the prompt's thread counts), the prompt
    /// included. `now` in milliseconds.
    public static func verdict(prompt: Item, posts: [Item], now: Int64) -> Verdict {
        guard !prompt.isDeleted, let parsed = AgentApprovalPrompt.parse(message: prompt.message, attachments: prompt.hasAttachments ? [true] : nil) else {
            return .notAPrompt
        }
        if now > prompt.createAt + Int64(parsed.deadlineSeconds) * 1000 {
            return .expired
        }
        let thread = posts.filter { $0.rootId == prompt.rootId && !$0.isDeleted && $0.id != prompt.id }
        var all = thread + [prompt]
        all.sort { ($0.createAt, $0.id) < ($1.createAt, $1.id) }
        // Replay Hermes's queue: each prompt of the agent opens a request until its deadline; each answer closes the
        // oldest open one.
        var open: [(id: String, until: Int64)] = []
        for item in all {
            open.removeAll { $0.until < item.createAt }
            if item.userId == prompt.userId {
                if let other = AgentApprovalPrompt.parse(message: item.message, attachments: item.hasAttachments ? [true] : nil) {
                    if item.createAt > prompt.createAt {
                        return .superseded
                    }
                    open.append((item.id, item.createAt + Int64(other.deadlineSeconds) * 1000))
                }
            } else if AgentApprovalPrompt.isAnswer(item.message) {
                if item.createAt > prompt.createAt {
                    // Any answer after the prompt: whichever request it reached, don't send a second one blind.
                    return .answered
                }
                if !open.isEmpty {
                    open.removeFirst()
                }
            }
        }
        open.removeAll { $0.until < now }
        guard let first = open.first else {
            return .answered
        }
        return first.id == prompt.id ? .pending : .earlierOpen
    }
}

/// The answers this device sent to typed prompts, by post id, kept 30 days (one sync cursor, JSON).
public struct AgentApprovalAnswers: Equatable {
    public static let cursorKey = "agent-approval-answers"
    public static let maxAgeSeconds: Int64 = 30 * 24 * 3600

    public struct Entry: Codable, Equatable {
        /// An `AgentApprovalChoice` raw value, or "closed".
        public var state: String
        /// Seconds since 1970.
        public var at: Int64
    }

    public var entries: [String: Entry]

    public init(entries: [String: Entry] = [:]) {
        self.entries = entries
    }

    public init(cursor: String?) {
        guard let cursor, let data = cursor.data(using: .utf8), let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            self.entries = [:]
            return
        }
        self.entries = entries
    }

    public var cursor: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self.entries)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    public func state(postId: String) -> AgentApprovalState {
        guard let entry = self.entries[postId] else {
            return .open
        }
        if let choice = AgentApprovalChoice(rawValue: entry.state) {
            return .sent(choice)
        }
        return .closed
    }

    /// Records `state` and drops entries older than 30 days.
    public mutating func set(postId: String, state: AgentApprovalState, now: Int64) {
        switch state {
        case .open:
            self.entries[postId] = nil
        case let .sent(choice):
            self.entries[postId] = Entry(state: choice.rawValue, at: now)
        case .closed:
            self.entries[postId] = Entry(state: "closed", at: now)
        }
        self.entries = self.entries.filter { now - $0.value.at <= AgentApprovalAnswers.maxAgeSeconds }
    }
}
