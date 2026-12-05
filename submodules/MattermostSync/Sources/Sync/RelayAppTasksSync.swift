import Foundation
import Postbox
import TelegramCore

/// App tasks (docs/relay-widget-tasks.md): where a task's topic is on this device, for `relay.agent.task.open`.
public struct MattermostTaskTopic {
    /// The bot's DM (or the app's channel).
    public let peerId: PeerId
    /// The topic's root message, when it is stored here already.
    public let rootMessageId: MessageId?
    /// The chat is a bot forum (bot topics): the topic is a tab of the chat, not a reply thread.
    public let isForum: Bool
}

extension MattermostSync {
    public static func taskTopic(accountId: AccountRecordId, channelId: String, rootPostId: String) -> MattermostTaskTopic? {
        guard let sync = self.sync(accountId: accountId), let peerId = sync.relayCallPeerId(channelId: channelId) else {
            return nil
        }
        var root: MessageId?
        if !rootPostId.isEmpty, let entry = sync.store.entries(channelId: channelId, postIds: [rootPostId])[rootPostId], !entry.isDeleted {
            root = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: entry.localId)
        }
        return MattermostTaskTopic(peerId: peerId, rootMessageId: root, isForum: sync.isForumChannel(channelId))
    }
}
