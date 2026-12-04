import Foundation

// MATTERMOST: Telegram Premium perks that work against a Mattermost server, which has no Premium tier.
//
// Relay never turns `isPremium` on: that would also switch on features that need Telegram's servers (Premium
// stickers and emoji packs, transcription, boosts, …). Instead each Premium gate that only guards client-side or
// Mattermost-backed behaviour asks `RelayPremium.unlocks(_:)` for its own perk, next to its `isPremium` check:
//
//     if !context.isPremium && !RelayPremium.unlocks(.richFormatting) { /* Telegram's upsell */ }
//
// Call sites are marked `// MATTERMOST:`. With the Mattermost backend off every perk is locked, so Telegram's own
// behaviour is unchanged.
public enum RelayPremium {
    public enum Perk {
        /// Rich formatting in the composer and the expanded editor: headings, lists, tables, pull quotes, code
        /// blocks, formulas, details. MattermostSync sends the document as markdown (`OutgoingRichText`), so there is
        /// no "Remove Formatting?" alert, no "Subscribe to Premium" toast and no Premium stars on the formatting tools.
        case richFormatting
    }

    public static func unlocks(_ perk: Perk) -> Bool {
        switch perk {
        case .richFormatting:
            return MattermostBackend.isEnabled
        }
    }
}

// MATTERMOST: Telegram caps a text message at 4096 characters for everyone (longer text is sent as several messages,
// and an edit can't grow past it). A Mattermost post takes up to the server's `MaxPostSize` (16383 by default), which
// the synthetic configuration stores as `message_length_limit` (`UserLimits.maxMessageLength`).
public enum RelayMessageLength {
    public static let telegramLimit = 4096

    /// The longest text the composer puts in one message (post): in Relay, `maxMessageLength` less room for the markup
    /// the text's formatting and link URLs add when it becomes markdown (an eighth, at least 512 characters); Telegram's
    /// 4096 otherwise. MattermostSync refuses a post whose markdown still ends up too long, with a notice, rather than
    /// sending it.
    public static func limit(maxMessageLength: Int32) -> Int {
        guard MattermostBackend.isEnabled, maxMessageLength > 0 else {
            return self.telegramLimit
        }
        let limit = Int(maxMessageLength)
        return max(min(limit, self.telegramLimit), limit - max(512, limit / 8))
    }
}
