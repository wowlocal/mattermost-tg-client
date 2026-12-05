import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostSyncCore

/// The Activity tab's Mentions segment (docs/relay-nav-activity-hub.md §2): its counter and its unread rows.
public extension MattermostSync {
    /// Unread channel mentions of the account (`MentionTotals.total`: channels only, DMs and GMs excluded), updated
    /// live as counts change (a new mention, a read here or on another device). 0 while the account is not running.
    static func totalMentionsBadge(accountId: AccountRecordId) -> Signal<Int, NoError> {
        return self.mentionsRunningSync(accountId: accountId)
        |> mapToSignal { sync -> Signal<Int, NoError> in
            guard let sync = sync else {
                return .single(0)
            }
            return sync.mentionsVersionPromise.get()
            |> map { _ -> Int in
                return sync.totalMentions()
            }
            |> distinctUntilChanged
        }
    }

    /// The current Mentions counter (the debug remote's `nav do=state`).
    static func currentMentionsTotal(accountId: AccountRecordId) -> Int {
        return self.sync(accountId: accountId)?.totalMentions() ?? 0
    }

    /// Which of `messageIds` (Recent Mentions rows) are newer than their channel's `last_viewed_at`: the rows marked
    /// unread and listed first. Unknown messages (not in the ID map) count as read.
    static func unreadMentionMessageIds(accountId: AccountRecordId, messageIds: [MessageId]) -> Set<MessageId> {
        guard let sync = self.sync(accountId: accountId) else {
            return Set()
        }
        var result = Set<MessageId>()
        var byChannel: [String: [MessageId]] = [:]
        for messageId in messageIds {
            if let channelId = sync.channelId(forPeerId: messageId.peerId) {
                byChannel[channelId, default: []].append(messageId)
            }
        }
        for (channelId, ids) in byChannel {
            guard let lastViewedAt = sync.channelState(channelId)?.member.lastViewedAt else {
                continue
            }
            for id in ids {
                guard let entry = sync.store.entries(channelId: channelId, fromLocalId: id.id, ascending: true, limit: 1).first, entry.localId == id.id, !entry.isDeleted else {
                    continue
                }
                if MentionTotals.isUnread(createAt: entry.createAt, lastViewedAt: lastViewedAt) {
                    result.insert(id)
                }
            }
        }
        return result
    }

    /// Recent Mentions rows in the Activity tab's order: the unread ones first (`MentionTotals.unreadFirst`), each
    /// group in the server's order; with the unread set.
    static func mentionsUnreadFirst(accountId: AccountRecordId, messageIds: [MessageId]) -> (ordered: [MessageId], unread: Set<MessageId>) {
        let unread = self.unreadMentionMessageIds(accountId: accountId, messageIds: messageIds)
        return (MentionTotals.unreadFirst(messageIds, isUnread: { unread.contains($0) }), unread)
    }

    /// Fires whenever a channel's mention count changes (the Mentions list re-reads its unread rows).
    static func mentionsChanged(accountId: AccountRecordId) -> Signal<Int, NoError> {
        return self.mentionsRunningSync(accountId: accountId)
        |> mapToSignal { sync -> Signal<Int, NoError> in
            guard let sync = sync else {
                return .single(0)
            }
            return sync.mentionsVersionPromise.get()
        }
    }

    private static func mentionsRunningSync(accountId: AccountRecordId) -> Signal<MattermostAccountSync?, NoError> {
        if let sync = self.sync(accountId: accountId) {
            return .single(sync)
        }
        return self.signal {
            return await self.waitForRunningSync(accountId: accountId)
        }
    }
}

extension MattermostAccountSync {
    func totalMentions() -> Int {
        let channels = self.state.with { state -> [MentionTotals.Channel] in
            return state.channels.values.map { MentionTotals.Channel(showsMentionBadge: $0.showsMentionBadge, mentionCount: Int64($0.mentionCount)) }
        }
        return MentionTotals.total(channels)
    }
}
