import Foundation

/// The Activity tab's Mentions counter and the Mentions list's unread rows (docs/relay-nav-activity-hub.md §2, §2.1).
///
/// The counter is the sum of the server's mention counts over the channels that show a mention badge: public and
/// private channels only. Mattermost counts every DM and GM message as a mention, so DMs and GMs show their unread
/// count alone and stay out of it (product decision, docs/PROGRESS.md 2D). With collapsed reply threads the counts
/// are the `_root` ones (a reply's mention counts in its thread, which the Threads segment shows). A channel's count
/// clears when it is read on any device, so the counter does too.
public enum MentionTotals {
    /// One channel's part in the counter.
    public struct Channel: Equatable, Sendable {
        /// The channel shows the "@" badge (`showsMentionBadge(isChannel:isGroupMessage:)`).
        public var showsMentionBadge: Bool
        /// The server's count (`mention_count`, or `mention_count_root` with collapsed reply threads) plus live
        /// mentions since.
        public var mentionCount: Int64

        public init(showsMentionBadge: Bool, mentionCount: Int64) {
            self.showsMentionBadge = showsMentionBadge
            self.mentionCount = mentionCount
        }
    }

    /// Whether a chat's mentions count as mentions: a public or private channel, not a DM (`isChannel` false) and not
    /// a group message (a GM is a channel to Mattermost).
    public static func showsMentionBadge(isChannel: Bool, isGroupMessage: Bool) -> Bool {
        return isChannel && !isGroupMessage
    }

    /// The Mentions counter: unread channel mentions. Negative counts (never from the server, but a live decrement
    /// could undershoot) count as none.
    public static func total(_ channels: [Channel]) -> Int {
        var total: Int64 = 0
        for channel in channels where channel.showsMentionBadge && channel.mentionCount > 0 {
            total += channel.mentionCount
        }
        return Int(clamping: total)
    }

    /// A mention is unread while it is newer than its channel's `last_viewed_at` (both ms).
    public static func isUnread(createAt: Int64, lastViewedAt: Int64) -> Bool {
        return createAt > lastViewedAt
    }

    /// The Mentions list's order: the unread rows first, so the counter's N is what the person sees at the top; each
    /// group keeps the server's order (newest first).
    public static func unreadFirst<T>(_ items: [T], isUnread: (T) -> Bool) -> [T] {
        var unread: [T] = []
        var read: [T] = []
        for item in items {
            if isUnread(item) {
                unread.append(item)
            } else {
                read.append(item)
            }
        }
        return unread + read
    }

    /// The tab's badge text: Threads + Mentions, "@N" when a mention is unread (the accent), nil at zero.
    public static func activityBadge(unreadThreads: Int, threadMentions: Int, mentions: Int) -> (text: String, isAccent: Bool)? {
        let total = max(0, unreadThreads) + max(0, mentions)
        guard total > 0 else {
            return nil
        }
        let isAccent = mentions > 0 || threadMentions > 0
        return (isAccent ? "@\(total)" : "\(total)", isAccent)
    }
}
