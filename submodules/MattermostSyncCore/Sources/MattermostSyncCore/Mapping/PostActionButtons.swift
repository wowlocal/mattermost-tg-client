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
        return rows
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

/// Where the client keeps the answer it sent to a typed approval prompt (a sync cursor, by post id), so a
/// rewrite of the post keeps showing it.
public enum AgentApprovalAnswers {
    public static func key(postId: String) -> String {
        return "agent-approval-answer:" + postId
    }
}

/// The answers of an agent's approval (Hermes `approvals`: `once`, `session`, `always`, `deny`).
public enum AgentApprovalChoice: String, Equatable, CaseIterable {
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
///
/// The wording follows the agent's language; the commands don't. A prompt is a bot's post with the command in a
/// fenced block and, outside it, inline-code commands of one prefix (`/` or `!`, Hermes's `typed_command_prefix`)
/// that include a deny and at least one approve. Its buttons post the very command the prompt names.
public struct AgentApprovalPrompt: Equatable {
    public var prefix: String
    /// In the order once, session, always, deny.
    public var choices: [AgentApprovalChoice]

    public init(prefix: String, choices: [AgentApprovalChoice]) {
        self.prefix = prefix
        self.choices = choices
    }

    public func command(_ choice: AgentApprovalChoice) -> String {
        switch choice {
        case .once:
            return self.prefix + "approve"
        case .session:
            return self.prefix + "approve session"
        case .always:
            return self.prefix + "approve always"
        case .deny:
            return self.prefix + "deny"
        }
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
        guard message.count <= 64 * 1024, let outside = self.outsideFencedBlocks(message) else {
            return nil
        }
        var prefix: String?
        var found = Set<AgentApprovalChoice>()
        for span in self.inlineCodeSpans(outside) {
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
        return AgentApprovalPrompt(prefix: prefix, choices: AgentApprovalChoice.allCases.filter { found.contains($0) })
    }

    /// Rows of the prompt's buttons: two to a row, Deny last. `answered`: the choice already sent from this
    /// device, shown alone and disabled.
    public func rows(answered: AgentApprovalChoice?) -> [[PostActionButton]] {
        if let answered {
            return [[PostActionButton(title: "✓ " + answered.title, style: answered.style, isDisabled: true, kind: .answered)]]
        }
        let buttons = self.choices.map { choice in
            PostActionButton(title: choice.title, style: choice.style, kind: .reply(command: self.command(choice), choice: choice))
        }
        return stride(from: 0, to: buttons.count, by: 2).map { Array(buttons[$0 ..< min($0 + 2, buttons.count)]) }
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

    /// The text outside ``` fences; nil when there is no fenced block (no command shown) or one is unclosed.
    static func outsideFencedBlocks(_ text: String) -> String? {
        var outside = ""
        var inFence = false
        var sawFence = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inFence.toggle()
                sawFence = true
                outside += "\n"
                continue
            }
            if !inFence {
                outside += line + "\n"
            }
        }
        return sawFence && !inFence ? outside : nil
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
