import Foundation
import Postbox

/// A bot's progress post in plain words (docs/relay-agent-progress.md): the message's text is drawn from
/// `props.relay_progress` (one block quote collapsed to the current step, or to the summary once the turn ended).
///
/// `props` is the raw value as the post carried it and `updateAt` the post's server-assigned `update_at`: a catch-up
/// page older than the stored message never rolls a finished turn back to running (MattermostSync keeps the newer of
/// two writes and draws the text from it). `hidden`: the person (or the bot's default) removes the steps after the
/// answer, so the chat history leaves the message out.
public final class RelayProgressMessageAttribute: MessageAttribute, Equatable {
    public let postId: String
    public let props: String
    public let updateAt: Int64
    public let isFinished: Bool
    public let hidden: Bool

    public init(postId: String, props: String, updateAt: Int64, isFinished: Bool, hidden: Bool) {
        self.postId = postId
        self.props = props
        self.updateAt = updateAt
        self.isFinished = isFinished
        self.hidden = hidden
    }

    public init(decoder: PostboxDecoder) {
        self.postId = decoder.decodeStringForKey("pid", orElse: "")
        self.props = decoder.decodeStringForKey("p", orElse: "")
        self.updateAt = decoder.decodeInt64ForKey("u", orElse: 0)
        self.isFinished = decoder.decodeInt32ForKey("f", orElse: 0) != 0
        self.hidden = decoder.decodeInt32ForKey("h", orElse: 0) != 0
    }

    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeString(self.postId, forKey: "pid")
        encoder.encodeString(self.props, forKey: "p")
        encoder.encodeInt64(self.updateAt, forKey: "u")
        encoder.encodeInt32(self.isFinished ? 1 : 0, forKey: "f")
        encoder.encodeInt32(self.hidden ? 1 : 0, forKey: "h")
    }

    public static func ==(lhs: RelayProgressMessageAttribute, rhs: RelayProgressMessageAttribute) -> Bool {
        return lhs.postId == rhs.postId && lhs.props == rhs.props && lhs.updateAt == rhs.updateAt && lhs.isFinished == rhs.isFinished && lhs.hidden == rhs.hidden
    }
}

public extension Message {
    /// The progress this message draws (a bot's Mattermost post with `props.relay_progress`), if any.
    var relayProgress: RelayProgressMessageAttribute? {
        for attribute in self.attributes {
            if let attribute = attribute as? RelayProgressMessageAttribute {
                return attribute
            }
        }
        return nil
    }
}

/// The person's choices for agents' progress posts (Settings › Agent progress; docs/relay-agent-progress.md §5), kept
/// in the account's preferences: MattermostSync reads them when it draws a progress post.
public struct RelayAgentProgressPreferences: Codable, Equatable {
    public static let key: ValueBoxKey = applicationSpecificPreferencesKey(1003)

    /// Show the model's reasoning in the expanded history (the client side of `reasoningMode`).
    public var showReasoning: Bool
    /// Keep the steps (collapsed to the summary) after the answer; nil follows the bot's default.
    public var keepAfterAnswer: Bool?
    // Agent progress (experimental, 0.25.4): the options the Hermes plugin reads from the person's posts to a bot
    // (`props.relay_progress_prefs`); nil is the default. docs/relay-agent-progress.md, "0.25.4".
    /// "off" (default), "rules", "llm".
    public var liveSummary: String?
    /// Seconds between summaries: 5 or 10 (default).
    public var summaryCadence: Int32?
    /// "hidden" (default), "short", "full".
    public var reasoningMode: String?
    /// Each step's technical line in the expanded history (default on).
    public var showDetails: Bool?
    /// When the person last changed an option the plugin reads (ms since 1970): the newest change wins there.
    public var changedAt: Int64?

    public init(showReasoning: Bool = false, keepAfterAnswer: Bool? = nil) {
        self.showReasoning = showReasoning
        self.keepAfterAnswer = keepAfterAnswer
    }

    public var effectiveLiveSummary: String {
        return ["rules", "llm"].contains(self.liveSummary ?? "") ? self.liveSummary! : "off"
    }

    public var effectiveCadence: Int32 {
        return self.summaryCadence == 5 ? 5 : 10
    }

    public var effectiveReasoningMode: String {
        if let mode = self.reasoningMode, ["hidden", "short", "full"].contains(mode) {
            return mode
        }
        return self.showReasoning ? "full" : "hidden"
    }

    /// The post props key the plugin reads (docs/relay-agent-progress.md, "0.25.4").
    public static let propsKey = "relay_progress_prefs"
}
