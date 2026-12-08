import Foundation

/// Which composer texts run as Mattermost slash commands (`POST /commands/execute`) instead of being posted.
///
/// As in Mattermost's own clients, a message whose first character is `/` is a command, with these
/// exceptions, which are posted as text:
/// - `//…` (the escape for a message that starts with a slash);
/// - a first word with another `/` in it: a path such as `/usr/bin/env` or `/path/to/file`;
/// - a lone `/` or a slash followed by whitespace.
/// A command the server doesn't know (`api.command.execute_command.not_found.app_error`) can still be posted
/// as text when the user confirms.
public enum SlashCommand {
    public struct Parsed: Equatable {
        /// The trigger without the slash, lowercased (`away` for `/Away`).
        public var trigger: String
        /// The text after the trigger, without leading whitespace.
        public var arguments: String
    }

    public static func parse(_ text: String) -> Parsed? {
        guard text.hasPrefix("/"), !text.hasPrefix("//") else {
            return nil
        }
        let body = text.dropFirst()
        let firstWord = body.prefix(while: { !$0.isWhitespace })
        if firstWord.isEmpty || firstWord.contains("/") {
            return nil
        }
        let rest = body.dropFirst(firstWord.count).drop(while: { $0.isWhitespace })
        return Parsed(trigger: firstWord.lowercased(), arguments: String(rest))
    }

    /// The server's error id for an unknown trigger.
    public static let notFoundErrorId = "api.command.execute_command.not_found.app_error"

    /// What the composer does with a command the server doesn't know: in a DM with a bot it is the bot's own command
    /// (Hermes reads `/approve`, `/deny`, `/stop`, `/new`, `/status` as messages) and goes out as typed; elsewhere the
    /// person is asked first. 2026-12-07: `/approve` in Виталик's DM showed "Unknown Command".
    public enum UnknownCommandAction: Equatable {
        case sendAsMessage
        case ask
    }

    public static func unknownCommandAction(isBotChat: Bool) -> UnknownCommandAction {
        return isBotChat ? .sendAsMessage : .ask
    }

    /// A bot's command offered in its DM's `/` suggestions next to the server's.
    public struct BotCommand: Equatable {
        public var trigger: String
        public var description: String

        public init(trigger: String, description: String) {
            self.trigger = trigger
            self.description = description
        }
    }

    /// The Hermes gateway's commands a person types in a bot's DM (hermes-agent `gateway/run_busy.py`), most used first.
    public static let hermesCommands: [BotCommand] = [
        BotCommand(trigger: "approve", description: "Approve the pending command"),
        BotCommand(trigger: "deny", description: "Deny the pending command"),
        BotCommand(trigger: "stop", description: "Stop the current task"),
        BotCommand(trigger: "new", description: "Start a new session"),
        BotCommand(trigger: "status", description: "Session status"),
        BotCommand(trigger: "retry", description: "Retry the last message"),
        BotCommand(trigger: "model", description: "Show or switch the model"),
        BotCommand(trigger: "usage", description: "Token usage"),
        BotCommand(trigger: "compress", description: "Compress the context"),
        BotCommand(trigger: "help", description: "The bot's commands")
    ]

    /// The bot commands that complete `userInput` (the first line without the slash): its first word as a prefix, case
    /// insensitive; none once arguments are typed, and none whose trigger is in `exclude` (the server's own).
    public static func botCommandSuggestions(_ userInput: String, commands: [BotCommand] = SlashCommand.hermesCommands, exclude: Set<String> = []) -> [BotCommand] {
        guard !userInput.contains(where: { $0.isWhitespace }) else {
            return []
        }
        let prefix = userInput.lowercased()
        return commands.filter { $0.trigger.hasPrefix(prefix) && !exclude.contains($0.trigger) }
    }
}
