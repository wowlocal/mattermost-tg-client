import Foundation
import Postbox

// MATTERMOST: bot topics (docs/relay-bot-topics.md). MattermostSync writes one forum-topic record per Mattermost thread
// of a bot's DM, as Telegram stores a forum topic (`MessageHistoryThreadData`): the topic strip, the "has topics"
// check, the topic header and the chat list's topic line read it. The stored form's initializer is internal here.
public func mattermostSetForumTopic(transaction: Transaction, peerId: PeerId, threadId: Int64, data: MessageHistoryThreadData?) {
    if let data {
        if let stored = StoredMessageHistoryThreadInfo(data) {
            transaction.setMessageHistoryThreadInfo(peerId: peerId, threadId: threadId, info: stored)
        }
    } else {
        transaction.setMessageHistoryThreadInfo(peerId: peerId, threadId: threadId, info: nil)
    }
}

public func mattermostForumTopic(transaction: Transaction, peerId: PeerId, threadId: Int64) -> MessageHistoryThreadData? {
    return transaction.getMessageHistoryThreadInfo(peerId: peerId, threadId: threadId)?.data.get(MessageHistoryThreadData.self)
}

/// The topics of a chat (thread ids), as the topic strip lists them.
public func mattermostForumTopicIds(transaction: Transaction, peerId: PeerId) -> [Int64] {
    return transaction.getMessageHistoryThreadIndex(peerId: peerId, limit: 10_000).map(\.threadId)
}

/// Marks a chat's topic list complete (Telegram's forums keep a boundary of what the server listed; without one the
/// topic strip shows nothing and asks Telegram's network), as `ForumChannels` does after a full load. Nil clears it.
public func mattermostSetForumTopicListComplete(transaction: Transaction, peerId: PeerId, isComplete: Bool) {
    if isComplete {
        if transaction.getPeerThreadCombinedState(peerId: peerId)?.validIndexBoundary?.messageId == 1 {
            return
        }
        transaction.setPeerThreadCombinedState(peerId: peerId, state: StoredPeerThreadCombinedState(PeerThreadCombinedState(validIndexBoundary: StoredPeerThreadCombinedState.Index(timestamp: 0, threadId: 0, messageId: 1))))
    } else {
        transaction.setPeerThreadCombinedState(peerId: peerId, state: nil)
    }
}
