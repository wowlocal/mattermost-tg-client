import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import AccountContext
import MattermostSync

// MATTERMOST: bot topics (docs/relay-bot-topics.md, "Reopening a bot DM"). A bot forum DM reopens in the topic the
// person was last in, or in "New Chat" if they were last there. Before, it always opened in "New Chat", so a follow-up
// typed right away started a new topic by mistake (2026-12-07 demos: «в хабе ок, а виджет в apps…» became its own topic
// instead of going into the MFA topic). Remembered per account and chat for the app session.
final class RelayBotTopicMemory {
    private static let lock = NSLock()
    /// "<account>|<peer>" → the topic's thread id; no entry: "New Chat".
    private static var topics: [String: Int64] = [:]

    private static func key(_ accountId: AccountRecordId, _ peerId: PeerId) -> String {
        return "\(accountId.int64)|\(peerId.toInt64())"
    }

    /// The topic to reopen the chat in, nil for "New Chat".
    static func threadId(accountId: AccountRecordId, peerId: PeerId) -> Int64? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.topics[self.key(accountId, peerId)]
    }

    /// The person is in `threadId` of the chat (nil: "New Chat"; a topic still being created counts as "New Chat",
    /// since it moves into its topic by itself and is remembered then).
    static func note(accountId: AccountRecordId, peerId: PeerId, threadId: Int64?) {
        self.lock.lock()
        defer { self.lock.unlock() }
        if let threadId, threadId != EngineMessage.newTopicThreadId {
            self.topics[self.key(accountId, peerId)] = threadId
        } else {
            self.topics.removeValue(forKey: self.key(accountId, peerId))
        }
    }

    /// A bot DM shown as Telegram's bot forum in its user-managed form (topics are the DM's top-level posts).
    static func isBotForum(_ peer: Peer?) -> Bool {
        guard let user = peer as? TelegramUser, let botInfo = user.botInfo else {
            return false
        }
        return botInfo.flags.contains(.hasForum) && botInfo.flags.contains(.forumManagedByUser)
    }
}

extension ChatControllerImpl {
    /// Remembers where the person is in a bot forum DM (called when the chat's thread changes and when it goes away).
    func relayNoteBotTopic() {
        guard MattermostBackend.isEnabled, let peerId = self.chatLocation.peerId else {
            return
        }
        if case .standard(.previewing) = self.mode {
            return
        }
        switch self.chatLocation {
        case .peer, .replyThread:
            break
        case .customChatContents:
            return
        }
        guard RelayBotTopicMemory.isBotForum(self.presentationInterfaceState.renderedPeer?.chatMainPeer) else {
            return
        }
        RelayBotTopicMemory.note(accountId: self.context.account.id, peerId: peerId, threadId: self.chatLocation.threadId)
    }
}

/// `navigateToChatControllerImpl`: a bot forum DM opened plainly (no message, no thread, not a preview) opens in the
/// remembered topic, if it still exists. True when it took the navigation over.
func relayNavigateToRememberedBotTopic(_ params: NavigateToChatControllerParams) -> Bool {
    guard MattermostBackend.isEnabled, case let .peer(peer) = params.chatLocation, params.subject == nil, params.chatController == nil, params.botStart == nil, params.attachBotStart == nil, params.botAppStart == nil, params.activateMessageSearch == nil, RelayBotTopicMemory.isBotForum(peer._asPeer()) else {
        return false
    }
    let context = params.context
    guard let threadId = RelayBotTopicMemory.threadId(accountId: context.account.id, peerId: peer.id) else {
        return false
    }
    let _ = (context.account.postbox.transaction { transaction -> Bool in
        return transaction.getMessageHistoryThreadInfo(peerId: peer.id, threadId: threadId) != nil
    }
    |> deliverOnMainQueue).startStandalone(next: { exists in
        if !exists {
            // The topic is gone (deleted): "New Chat", as before.
            RelayBotTopicMemory.note(accountId: context.account.id, peerId: peer.id, threadId: nil)
            navigateToChatControllerImpl(params)
            return
        }
        navigateToChatControllerImpl(params.relayWithChatLocation(.replyThread(ChatReplyThreadMessage(
            peerId: peer.id,
            threadId: threadId,
            channelMessageId: nil,
            isChannelPost: false,
            isForumPost: true,
            isMonoforumPost: false,
            maxMessage: nil,
            maxReadIncomingMessageId: nil,
            maxReadOutgoingMessageId: nil,
            unreadCount: 0,
            initialFilledHoles: IndexSet(),
            initialAnchor: .automatic,
            isNotAvailable: false
        ))))
    })
    return true
}

private extension NavigateToChatControllerParams {
    func relayWithChatLocation(_ chatLocation: NavigateToChatControllerParams.Location) -> NavigateToChatControllerParams {
        return NavigateToChatControllerParams(
            navigationController: self.navigationController,
            chatController: self.chatController,
            context: self.context,
            chatLocation: chatLocation,
            chatLocationContextHolder: self.chatLocationContextHolder,
            subject: self.subject,
            botStart: self.botStart,
            attachBotStart: self.attachBotStart,
            botAppStart: self.botAppStart,
            updateTextInputState: self.updateTextInputState,
            activateInput: self.activateInput,
            keepStack: self.keepStack,
            useExisting: self.useExisting,
            useBackAnimation: self.useBackAnimation,
            purposefulAction: self.purposefulAction,
            scrollToEndIfExists: self.scrollToEndIfExists,
            activateMessageSearch: self.activateMessageSearch,
            peekData: self.peekData,
            reportReason: self.reportReason,
            animated: self.animated,
            forceAnimatedScroll: self.forceAnimatedScroll,
            options: self.options,
            parentGroupId: self.parentGroupId,
            chatListFilter: self.chatListFilter,
            chatNavigationStack: self.chatNavigationStack,
            changeColors: self.changeColors,
            setupController: self.setupController,
            pushController: self.pushController,
            completion: self.completion,
            chatListCompletion: self.chatListCompletion,
            forceOpenChat: self.forceOpenChat,
            customChatNavigationStack: self.customChatNavigationStack,
            skipAgeVerification: self.skipAgeVerification
        )
    }
}
