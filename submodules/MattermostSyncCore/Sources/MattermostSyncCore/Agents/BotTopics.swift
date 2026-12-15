import Foundation

/// Bot topics (docs/relay-bot-topics.md): a DM with a bot that answers in threads is shown as Telegram's bot forum,
/// one topic per Mattermost thread. The decisions here are pure (tested in `BotTopicsTests`); MattermostSync applies
/// them to Postbox and the Android bridge mirrors them.
public enum BotTopics {
    /// The debug override (Debug ▸ remote `bot-topics`): `auto` follows the learned reply style.
    public enum Override: String, Codable, Sendable {
        case auto
        /// Every bot DM is a forum.
        case on
        /// No bot DM is a forum.
        case off
    }

    /// Telegram's six topic icon colours (`ForumCreateTopicScreen.iconColors`).
    public static let iconColors: [Int32] = [0x6FB9F0, 0xFFD67E, 0xCB86DB, 0x8EEE98, 0xFF93B2, 0xFB6F5F]

    /// Telegram's interface language is Russian (set by the app from its strings, never the device's language): the
    /// words Relay makes here, such as a captionless voice root's topic title, follow it.
    public static var interfaceIsRussian = false

    /// Telegram's placeholder length (`PendingMessageManager`: the first 16 characters of the text).
    public static let placeholderLength = 16

    /// Whether the DM with a bot is shown as a forum: the override, else a bot whose learned style is thread, else
    /// (style unknown) the stored DM's evidence (a bot reply in the thread of an own post).
    public static func isForum(override: Override, perBot: Override?, style: AgentReplyStyle?, storedThreadEvidence: Bool) -> Bool {
        switch perBot ?? override {
        case .on:
            return true
        case .off:
            return false
        case .auto:
            switch style {
            case .thread:
                return true
            case .flat:
                return false
            case nil:
                return storedThreadEvidence
            }
        }
    }

    /// One post of a bot's DM for `replyStyle(newestFirst:…)`.
    public struct StylePost: Equatable, Sendable {
        public var id: String
        public var userId: String
        /// The thread root; empty for a top-level post.
        public var rootId: String
        public var message: String
        /// `props.from_plugin`: a plugin's note, not the bot's model answering.
        public var fromPlugin: Bool
        /// A system post (non-empty `type`).
        public var isSystem: Bool

        public init(id: String, userId: String, rootId: String, message: String, fromPlugin: Bool = false, isSystem: Bool = false) {
            self.id = id
            self.userId = userId
            self.rootId = rootId
            self.message = message
            self.fromPlugin = fromPlugin
            self.isSystem = isSystem
        }
    }

    /// The bot's reply style from the DM's newest posts (newest first): the person's newest top-level post that the bot
    /// answered decides — a bot post in its thread is "thread", only bot top-level posts after it "flat"; commands and
    /// plugin notes say nothing (QA 2026-12-14: a fresh install read an old thread reply as the style of a bot that
    /// answers flat, and its DM opened as a forum).
    public static func replyStyle(newestFirst posts: [StylePost], botUserId: String, ownUserId: String) -> AgentReplyStyle? {
        var repliedRoots = Set<String>()
        var botPostedTopLevel = false
        // A bot's top-level post that starts its own thread (an app task, a report with replies) is no flat answer.
        let threadRoots = Set(posts.map(\.rootId).filter { !$0.isEmpty })
        for post in posts {
            if post.isSystem {
                continue
            }
            if post.userId == botUserId {
                if post.fromPlugin || (post.rootId.isEmpty && threadRoots.contains(post.id)) {
                    continue
                }
                if post.rootId.isEmpty {
                    botPostedTopLevel = true
                } else {
                    repliedRoots.insert(post.rootId)
                }
            } else if post.userId == ownUserId, post.rootId.isEmpty, !post.message.trimmingCharacters(in: .whitespaces).hasPrefix("/") {
                if repliedRoots.contains(post.id) {
                    return .thread
                }
                if botPostedTopLevel {
                    return .flat
                }
            }
        }
        return nil
    }

    /// The decision a DM's override, its bot's learned style and the sticky set make before the stored history is
    /// looked at: true (a forum), false (not one, and no longer sticky), nil (decide by `isForum` with the history's
    /// evidence). A sticky DM stays a forum while the style is unknown or thread; a bot seen answering flat (a settled
    /// flat turn) takes it out, else every message would open a topic whose answers land in "New Chat" (QA 2026-12-14).
    public static func stickyDecision(effective: Override, style: AgentReplyStyle?, isSticky: Bool) -> Bool? {
        switch effective {
        case .on:
            return true
        case .off:
            return false
        case .auto:
            if style == .flat {
                return false
            }
            return isSticky ? true : nil
        }
    }

    /// Whether a top-level post of a forum DM is a topic root: every top-level post of the person, and every
    /// top-level post (of the bot) that has replies. A bot's top-level post without replies (a notification, cron
    /// output) stays outside topics, in the "New Chat" feed.
    public static func isTopicRoot(isOwn: Bool, hasReplies: Bool, isSystem: Bool, text: String = "") -> Bool {
        if isSystem {
            return false
        }
        // A slash command posted as text (one the server doesn't know, e.g. Hermes' /new) is no topic.
        if isOwn && !hasReplies && text.hasPrefix("/") {
            return false
        }
        return isOwn || hasReplies
    }

    /// The thread id of a message in a forum DM: a reply's root's local id, a topic root's own, else none.
    public static func threadId(rootLocalId: Int32?, ownLocalId: Int32, isTopicRoot: Bool) -> Int64? {
        if let rootLocalId {
            return Int64(rootLocalId)
        }
        return isTopicRoot ? Int64(ownLocalId) : nil
    }

    /// The topic's title: the stored one (the bot's or the person's), else Telegram's placeholder (the first 16
    /// characters of the root's first line), else the first file's name, else "New Thread".
    /// `mediaLabel`: what a captionless root is when it's no plain file («Голосовое сообщение», "Photo"): a voice
    /// message's file name ("Voice message 2026-12-14 22.31.05.ogg") cut to 16 characters read "Voice message 20".
    public static func title(stored: String?, rootText: String, fileName: String?, mediaLabel: String? = nil) -> String {
        if let stored = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
            return stored
        }
        let firstLine = rootText.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let cleaned = firstLine.trimmingCharacters(in: .whitespaces)
        if !cleaned.isEmpty {
            return String(cleaned.prefix(placeholderLength))
        }
        if let mediaLabel, !mediaLabel.isEmpty {
            return mediaLabel
        }
        if let fileName, !fileName.isEmpty {
            return String(fileName.prefix(placeholderLength))
        }
        return BotTopics.interfaceIsRussian ? "Новый тред" : "New Thread"
    }

    /// A stable icon colour for a topic, from its root post id.
    public static func iconColor(rootPostId: String) -> Int32 {
        var hash: UInt32 = 2166136261
        for byte in rootPostId.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16777619
        }
        return iconColors[Int(hash % UInt32(iconColors.count))]
    }

    /// A stored message of a topic (the root or a reply), as the read state needs it.
    public struct Message: Equatable, Sendable {
        public var localId: Int32
        public var createAt: Int64
        public var isIncoming: Bool
        /// A part after the first of a multi-file post (`<post id>#NN`): never counted.
        public var isLaterPart: Bool

        public init(localId: Int32, createAt: Int64, isIncoming: Bool, isLaterPart: Bool = false) {
            self.localId = localId
            self.createAt = createAt
            self.isIncoming = isIncoming
            self.isLaterPart = isLaterPart
        }
    }

    /// What a topic's thread record says about reading.
    public struct ReadState: Equatable, Sendable {
        public var incomingUnreadCount: Int32
        public var maxIncomingReadId: Int32
        public var maxKnownMessageId: Int32
        public var maxOutgoingReadId: Int32
    }

    /// The topic's read state from its stored messages and the server's thread (`last_viewed_at`, `unread_replies`).
    /// - `lastViewedAt`: nil when the person doesn't follow the thread (then everything stored counts as read, as
    ///   Mattermost has no unread replies for it).
    /// - `serverUnread`: the server's `unread_replies` (it counts replies not stored yet too); nil: count the stored
    ///   incoming messages after `lastViewedAt`.
    /// `maxIncomingReadId` is the newest message created at or before `lastViewedAt` (Telegram's topic view opens just
    /// after it, with the unread separator), the newest stored one when nothing is unread, the root when nothing read
    /// is stored.
    public static func readState(messages: [Message], lastViewedAt: Int64?, serverUnread: Int64?) -> ReadState {
        let sorted = messages.sorted(by: { $0.localId < $1.localId })
        let maxKnown = sorted.last?.localId ?? 0
        guard let lastViewedAt else {
            return ReadState(incomingUnreadCount: 0, maxIncomingReadId: maxKnown, maxKnownMessageId: maxKnown, maxOutgoingReadId: maxKnown)
        }
        var maxRead: Int32 = 0
        var storedUnread: Int32 = 0
        for message in sorted {
            if message.createAt <= lastViewedAt || !message.isIncoming {
                if message.createAt <= lastViewedAt {
                    maxRead = max(maxRead, message.localId)
                }
            } else if !message.isLaterPart {
                storedUnread += 1
            }
        }
        var unread = storedUnread
        if let serverUnread {
            unread = Int32(clamping: max(0, serverUnread))
        }
        if unread == 0 {
            maxRead = maxKnown
        } else if maxRead == 0, let first = sorted.first {
            // Nothing read stored (a bot's topic seen for the first time, or its read part not loaded): the root.
            // Never ≤ 1: Telegram's topic view would open at the chat's oldest message.
            maxRead = first.localId
        }
        return ReadState(incomingUnreadCount: unread, maxIncomingReadId: maxRead, maxKnownMessageId: maxKnown, maxOutgoingReadId: maxKnown)
    }
}
