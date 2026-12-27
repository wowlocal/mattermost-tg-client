import Foundation
import Postbox

// MATTERMOST: an agent turn on the person's post in a bot's DM (docs/relay-thread-follow.md). MattermostSync sets it on
// the root while the bot works and removes it when the turn ends; the "N Replies" footer then reads "Vitalik is
// replying…" (or "No reply yet"). The state lives in the app's memory: an attribute written by an earlier run of the
// app (killed mid-turn) carries another `session` and is ignored, so a stale one never shows.
public final class RelayAgentTurnAttribute: MessageAttribute, Equatable {
    public enum State: Int32 {
        /// The bot is working (or the send was just confirmed).
        case replying = 0
        /// The bot went silent without answering.
        case noReply = 1
    }

    /// This run of the app.
    public static let currentSession: Int64 = Int64.random(in: 1 ... Int64.max)

    public let state: State
    public let session: Int64

    public init(state: State, session: Int64 = RelayAgentTurnAttribute.currentSession) {
        self.state = state
        self.session = session
    }

    public init(decoder: PostboxDecoder) {
        self.state = State(rawValue: decoder.decodeInt32ForKey("s", orElse: 0)) ?? .replying
        self.session = decoder.decodeInt64ForKey("r", orElse: 0)
    }

    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeInt32(self.state.rawValue, forKey: "s")
        encoder.encodeInt64(self.session, forKey: "r")
    }

    public static func ==(lhs: RelayAgentTurnAttribute, rhs: RelayAgentTurnAttribute) -> Bool {
        return lhs.state == rhs.state && lhs.session == rhs.session
    }
}

public extension Message {
    /// The live agent turn state of this root post (nil without one, or one from an earlier run of the app).
    var relayAgentTurnState: RelayAgentTurnAttribute.State? {
        for attribute in self.attributes {
            if let attribute = attribute as? RelayAgentTurnAttribute, attribute.session == RelayAgentTurnAttribute.currentSession {
                return attribute.state
            }
        }
        return nil
    }
}
