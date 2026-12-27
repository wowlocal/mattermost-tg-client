import Foundation
import CryptoKit

/// A Telegram-format widget in a Mattermost post (`docs/relay-telegram-widgets.md`, "The post"):
/// `props.relay_widget = {v, html, width, height, public_data, chat_data, allow_queries}`.
/// The HTML is Telegram's widget (widget-sandbox profile 1, SDK v1), so a bot writes one file for Relay and
/// Telegram; Relay draws it with Telegram's native runtime (`ChatMessageWidgetBubbleContentNode`). The post's
/// `message` is the caption.
///
/// The limits are Telegram's (`tgw-format.md`): the HTML at most 32 KB, each state at most 1024 bytes of UTF-8
/// without a NUL. A widget that breaks the HTML limits does not parse (the post shows its caption); a state that
/// breaks its limit is dropped (the widget sees `null`), as the runtime would refuse it.
public struct RelayWidgetProps: Hashable, Sendable {
    public static let propsKey = "relay_widget"
    public static let maxHTMLBytes = 32 * 1024
    public static let maxStateBytes = 1024

    public var version: Int
    public var html: String
    /// Size anchors in CSS px; 0 = auto (Telegram's `width` / `height`).
    public var width: Int32
    public var height: Int32
    public var publicData: String?
    public var chatData: String?
    /// The author allows `TelegramWidget.request` to reach it (honoured only for a bot's post: `flags`).
    public var allowQueries: Bool
    /// The post body is ordinary chat Markdown. Only its position changes.
    public var captionAbove: Bool = false

    public init(version: Int = 1, html: String, width: Int32 = 0, height: Int32 = 0, publicData: String? = nil, chatData: String? = nil, allowQueries: Bool = false) {
        self.version = version
        self.html = html
        self.width = width
        self.height = height
        self.publicData = publicData
        self.chatData = chatData
        self.allowQueries = allowQueries
    }

    /// The widget of a post's props value (an object, or that object as a JSON string); nil when there is none or its
    /// HTML is empty, over 32 KB, or holds a NUL.
    public init?(propsValue: Any?) {
        var object = propsValue as? [String: Any]
        if object == nil, let string = propsValue as? String, let data = string.data(using: .utf8) {
            object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let object, let html = object["html"] as? String else {
            return nil
        }
        let htmlBytes = html.utf8.count
        guard htmlBytes > 0, htmlBytes <= Self.maxHTMLBytes, !html.utf8.contains(0), !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        func int64(_ key: String) -> Int64? {
            switch object[key] {
            case let number as NSNumber:
                return number.int64Value
            case let string as String:
                return Int64(string)
            default:
                return nil
            }
        }
        func bool(_ key: String) -> Bool {
            if let value = object[key] as? Bool {
                return value
            }
            return (object[key] as? NSNumber)?.boolValue ?? false
        }
        self.version = int64("v").map { Int(clamping: $0) } ?? 1
        self.html = html
        self.width = Int32(clamping: max(0, int64("width") ?? 0))
        self.height = Int32(clamping: max(0, int64("height") ?? 0))
        self.publicData = Self.state(object["public_data"])
        self.chatData = Self.state(object["chat_data"])
        self.allowQueries = bool("allow_queries")
        self.captionAbove = bool("caption_above")
    }

    /// A state value as the widget gets it: text of 1–1024 bytes without a NUL; "" and anything else are `null`.
    static func state(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else {
            return nil
        }
        let bytes = string.utf8
        guard bytes.count <= Self.maxStateBytes, !bytes.contains(0) else {
            return nil
        }
        return string
    }

    /// Where the post is, for the flags Telegram's server would compute (`messageMediaWidget`'s `is_copy`,
    /// `can_query`, `background_query`) and the widget's `chatType`.
    public enum ChannelKind: Hashable, Sendable {
        /// A DM; `withAuthor`: the other member is the post's author (the viewer's DM with that bot).
        case direct(withAuthor: Bool)
        /// A group message (GM).
        case group
        /// An open or private channel.
        case channel
        /// Saved messages (a self-DM).
        case saved
    }

    public struct Flags: Hashable, Sendable {
        public var isCopy: Bool
        public var canQuery: Bool
        public var backgroundQuery: Bool
        /// `private`, `group` or `supergroup`; nil in a copy.
        public var chatType: String?

        public init(isCopy: Bool, canQuery: Bool, backgroundQuery: Bool, chatType: String?) {
            self.isCopy = isCopy
            self.canQuery = canQuery
            self.backgroundQuery = backgroundQuery
            self.chatType = chatType
        }
    }

    /// The flags of this widget in a post by `authorIsBot`'s author (the outer post's, never an override's) in
    /// `channel`; `isForward` for a Relay forward (4H): a copy never asks and has no chat state. Only a bot's own post
    /// may ask (the plugin checks the same before it forwards a request). v1 never asks in the background
    /// (docs/relay-telegram-widgets.md, §10).
    public func flags(authorIsBot: Bool, channel: ChannelKind, isForward: Bool) -> Flags {
        if isForward {
            return Flags(isCopy: true, canQuery: false, backgroundQuery: false, chatType: nil)
        }
        let chatType: String
        switch channel {
        case .direct, .saved:
            chatType = "private"
        case .group:
            chatType = "group"
        case .channel:
            chatType = "supergroup"
        }
        return Flags(isCopy: false, canQuery: self.allowQueries && authorIsBot, backgroundQuery: false, chatType: chatType)
    }

    /// `TelegramWidget.viewer.id` for a Mattermost user: an integer 1…2^53−1 (the SDK's range), the first 8 bytes of
    /// SHA-256 of the user id as a big-endian integer, modulo 2^53 − 1, plus 1. The plugin sends the bot the same
    /// number (`from.tg_id`) with every request, so a widget that draws per viewer works with ids the bot stored.
    public static func viewerId(userId: String) -> Int64 {
        let digest = SHA256.hash(data: Data(userId.utf8))
        var value: UInt64 = 0
        for byte in digest.prefix(8) {
            value = (value << 8) | UInt64(byte)
        }
        return Int64(value % ((UInt64(1) << 53) - 1)) + 1
    }
}
