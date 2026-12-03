import Foundation
import Postbox

/// A Telegram-format widget in a Mattermost post (docs/relay-telegram-widgets.md, §3.2): what
/// `ChatMessageWidgetBubbleContentNode` runs with Telegram's native widget runtime. An attribute rather than a `Media`
/// (upstream's `TelegramMediaWidget`): our `EngineMedia.init` traps on a media class it does not know, and it is called
/// from the chat list, search, shared media and notifications. The message's text is the widget's caption.
///
/// The raw props, as MattermostSync read them from a bot's post; the flags Telegram's server would compute
/// (`can_query`, `chat_type`) are derived when the bubble lays out, from the message's author and chat, so they never go
/// stale. `updateAt` is the post's server-assigned `update_at`: MattermostSync keeps the newer of two writes.
public final class RelayWidgetMessageAttribute: MessageAttribute, Equatable {
    public let postId: String
    public let html: String
    public let width: Int32
    public let height: Int32
    public let chatData: String?
    public let publicData: String?
    public let allowQueries: Bool
    public let updateAt: Int64
    /// The post's author (Mattermost user id; "" in a message stored before it was kept): the server's widget bots
    /// (`widget_bots`) are checked against it.
    public let authorId: String

    public init(postId: String, html: String, width: Int32, height: Int32, chatData: String?, publicData: String?, allowQueries: Bool, updateAt: Int64, authorId: String = "") {
        self.postId = postId
        self.html = html
        self.width = width
        self.height = height
        self.chatData = chatData
        self.publicData = publicData
        self.allowQueries = allowQueries
        self.updateAt = updateAt
        self.authorId = authorId
    }

    public init(decoder: PostboxDecoder) {
        self.postId = decoder.decodeStringForKey("pid", orElse: "")
        self.html = decoder.decodeStringForKey("h", orElse: "")
        self.width = decoder.decodeInt32ForKey("w", orElse: 0)
        self.height = decoder.decodeInt32ForKey("ht", orElse: 0)
        self.chatData = decoder.decodeOptionalStringForKey("cd")
        self.publicData = decoder.decodeOptionalStringForKey("pd")
        self.allowQueries = decoder.decodeInt32ForKey("aq", orElse: 0) != 0
        self.updateAt = decoder.decodeInt64ForKey("u", orElse: 0)
        self.authorId = decoder.decodeStringForKey("au", orElse: "")
    }

    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeString(self.postId, forKey: "pid")
        encoder.encodeString(self.html, forKey: "h")
        encoder.encodeInt32(self.width, forKey: "w")
        encoder.encodeInt32(self.height, forKey: "ht")
        if let chatData = self.chatData {
            encoder.encodeString(chatData, forKey: "cd")
        } else {
            encoder.encodeNil(forKey: "cd")
        }
        if let publicData = self.publicData {
            encoder.encodeString(publicData, forKey: "pd")
        } else {
            encoder.encodeNil(forKey: "pd")
        }
        encoder.encodeInt32(self.allowQueries ? 1 : 0, forKey: "aq")
        encoder.encodeInt64(self.updateAt, forKey: "u")
        encoder.encodeString(self.authorId, forKey: "au")
    }

    public static func ==(lhs: RelayWidgetMessageAttribute, rhs: RelayWidgetMessageAttribute) -> Bool {
        return lhs.postId == rhs.postId && lhs.html == rhs.html && lhs.width == rhs.width && lhs.height == rhs.height && lhs.chatData == rhs.chatData && lhs.publicData == rhs.publicData && lhs.allowQueries == rhs.allowQueries && lhs.updateAt == rhs.updateAt && lhs.authorId == rhs.authorId
    }
}

public extension Message {
    /// The widget this message carries (a bot's Mattermost post with `props.relay_widget`), if any.
    var relayWidget: RelayWidgetMessageAttribute? {
        for attribute in self.attributes {
            if let attribute = attribute as? RelayWidgetMessageAttribute {
                return attribute
            }
        }
        return nil
    }
}
