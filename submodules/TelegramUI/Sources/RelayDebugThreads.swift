import Foundation
import UIKit
import Display
import SwiftSignalKit
import Postbox
import TelegramCore
import AccountContext
import ChatMessageItemView
import ChatMessageItem
import ChatControllerInteraction
import MattermostSync
import MattermostUI

#if DEBUG // MATTERMOST: debug builds only; release builds compile none of this file (Phase 4A)

// MATTERMOST: debug only (Phase 3B). Chat-screen commands of the debug remote (`tools/relay-remote.py`), for
// checks without UI automation; each goes through the code path a tap uses:
// - `chat` (`query`): opens a chat as the chat list does;
// - `post` (`post`): a permalink: the post's thread at it (a reply, collapsed threads on) or its chat at it;
// - `replies` (`post`: a root, or `index`: the n-th visible root with a replies button, newest first): the
//   "N replies" button's action (`openMessageReplies`);
// - `threads` (`team`: a team id, default the first): the threads screen of a team, pushed (the Threads tab is the
//   same screen);
// - `follow`, `unfollow`: Follow / Unfollow Thread in the visible thread;
// - `scroll` (`to`: `top` or `bottom`) in the visible chat;
// - `visible`: the visible chat's messages (post ids, thread ids, reply buttons, texts);
// - `menu` (`post`): the message's context menu, as a long press opens it;
// - `check-thread` (`post`: a root): loads the thread and compares it with the server's;
// - `back`: pops the top screen.
extension TelegramRootController {
    func relayDebugInstallChatCommands() {
        #if DEBUG
        MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
            guard let self, let context = self.chatListController?.context else {
                return false
            }
            return self.relayDebugRunChatCommand(context: context, action: action, command: command, completion: completion)
        }
        #endif
    }

    #if DEBUG
    private var relayTopChat: ChatControllerImpl? {
        return self.viewControllers.last as? ChatControllerImpl
    }

    private func relayDebugRunChatCommand(context: AccountContext, action: String, command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) -> Bool {
        let accountId = context.account.id
        let after: (Double, @escaping () -> Void) -> Void = { delay, f in
            Queue.mainQueue().after(delay, f)
        }
        switch action {
        case "chat":
            guard let query = command["query"] as? String, let peerId = MattermostSync.debugChatPeerId(accountId: accountId, query: query) else {
                completion(false, "no chat", [:])
                return true
            }
            let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
            |> deliverOnMainQueue).startStandalone(next: { [weak self] peer in
                guard let self, let peer else {
                    completion(false, "no peer", [:])
                    return
                }
                context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: self, context: context, chatLocation: .peer(peer)))
                after(2.0) {
                    completion(true, nil, [:])
                }
            })
        case "post":
            guard let postId = command["post"] as? String else {
                completion(false, "missing post", [:])
                return true
            }
            let _ = (MattermostSync.postDestination(accountId: accountId, postId: postId)
            |> deliverOnMainQueue).startStandalone(next: { [weak self] destination in
                guard let self, let destination else {
                    completion(false, "no destination", [:])
                    return
                }
                if let threadId = destination.threadId {
                    mattermostOpenThread(context: context, navigationController: self, peerId: destination.peerId, threadId: threadId, messageId: destination.messageId)
                    after(2.5) {
                        completion(true, nil, ["threadId": threadId, "messageId": destination.messageId.map { Int($0.id) } ?? 0])
                    }
                } else {
                    let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: destination.peerId))
                    |> deliverOnMainQueue).startStandalone(next: { [weak self] peer in
                        guard let self, let peer else {
                            return
                        }
                        context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: self, context: context, chatLocation: .peer(peer), subject: destination.messageId.map { .message(id: .id($0), highlight: ChatControllerSubject.MessageHighlight(quote: nil), timecode: nil, setupReply: false) }))
                        after(2.5) {
                            completion(true, nil, ["messageId": destination.messageId.map { Int($0.id) } ?? 0])
                        }
                    })
                }
            })
        case "replies":
            guard let chat = self.relayTopChat else {
                completion(false, "no chat", [:])
                return true
            }
            var target: Message?
            if let postId = command["post"] as? String, let messageId = MattermostSync.debugMessageId(accountId: accountId, postId: postId) {
                target = chat.chatDisplayNode.historyNode.messageInCurrentHistoryView(messageId)?._asMessage()
            } else {
                let index = (command["index"] as? String).flatMap(Int.init) ?? 0
                var candidates: [Message] = []
                chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { itemNode in
                    if let item = itemNode.item, hasCommentButton(item: item) {
                        candidates.append(item.message)
                    }
                }
                candidates.sort(by: { $0.index > $1.index })
                if index < candidates.count {
                    target = candidates[index]
                }
            }
            guard let target else {
                completion(false, "no root with a replies button", [:])
                return true
            }
            chat.controllerInteraction?.openMessageReplies(target.id, true, false)
            after(2.5) {
                completion(true, nil, ["opened": Int(target.id.id)])
            }
        case "threads":
            let teamId = (command["team"] as? String) ?? MattermostSync.teams(accountId: accountId).first?.id ?? ""
            self.pushViewController(mattermostThreadsController(context: context, teamId: teamId))
            after(2.0) {
                completion(true, nil, [:])
            }
        case "follow", "unfollow":
            guard let chat = self.relayTopChat, case let .replyThread(thread) = chat.chatLocation else {
                completion(false, "no thread open", [:])
                return true
            }
            mattermostSetFollowingThread(context: context, peerId: thread.peerId, threadId: thread.threadId, following: action == "follow", present: { c in
                chat.present(c, in: .current)
            })
            after(2.0) {
                completion(true, nil, ["following": (MattermostSync.isFollowingThread(accountId: accountId, peerId: thread.peerId, threadId: thread.threadId).map { $0 ? "yes" : "no" } ?? "unknown")])
            }
        case "scroll":
            guard let chat = self.relayTopChat else {
                completion(false, "no chat", [:])
                return true
            }
            if (command["to"] as? String) == "top" {
                chat.chatDisplayNode.historyNode.scrollToStartOfHistory()
            } else {
                chat.chatDisplayNode.historyNode.scrollToEndOfHistory()
            }
            after(1.5) {
                completion(true, nil, [:])
            }
        case "bot-topics":
            // Bot topics (docs/relay-bot-topics.md): `mode` auto|on|off for every bot DM, or one `bot` (username).
            let mode = command["mode"] as? String ?? "auto"
            let bot = command["bot"] as? String
            Task {
                let ok = await MattermostSync.setBotTopicsOverride(accountId: accountId, mode: mode, bot: bot)
                let state = await MattermostSync.botTopicsState(accountId: accountId)
                Queue.mainQueue().async {
                    completion(ok, ok ? nil : "bad mode or bot", state)
                }
            }
        case "chat-list-rows":
            // The chat list view's rows as Postbox renders them: top message, its thread, the forum topic line's data.
            let _ = (context.account.viewTracker.tailChatListView(groupId: .root, count: 20)
            |> take(1)
            |> deliverOnMainQueue).startStandalone(next: { view, _ in
                var rows: [[String: Any]] = []
                for entry in view.entries {
                    if case let .MessageEntry(data) = entry {
                        rows.append([
                            "peer": data.index.messageIndex.id.peerId.toInt64(),
                            "top": Int(data.index.messageIndex.id.id),
                            "thread": data.messages.first?.threadId.map { Int($0) } ?? 0,
                            "forumTopic": data.forumTopicData.flatMap { $0.info.data.get(MessageHistoryThreadData.self)?.info.title } ?? "",
                            "forumTopicId": data.forumTopicData.map { Int($0.id) } ?? 0
                        ])
                    }
                }
                completion(true, nil, ["rows": rows])
            })
        case "bot-topics-state":
            Task {
                let state = await MattermostSync.botTopicsState(accountId: accountId)
                Queue.mainQueue().async {
                    completion(true, nil, state)
                }
            }
        case "topic":
            // Opens a topic of the visible bot forum DM in place (as tapping its tab): `thread` (a topic id) or
            // `index` (0 = the newest), or "New Chat" with `thread=0`.
            guard let chat = self.relayTopChat, let peerId = chat.chatLocation.peerId else {
                completion(false, "no chat", [:])
                return true
            }
            let threadValue = (command["thread"] as? Int).map(Int64.init) ?? (command["thread"] as? String).flatMap { Int64($0) }
            let index = command["index"] as? Int ?? (command["index"] as? String).flatMap { Int($0) }
            let _ = (context.account.postbox.transaction { transaction -> [Int64] in
                return transaction.getMessageHistoryThreadIndex(peerId: peerId, limit: 100).map(\.threadId)
            }
            |> deliverOnMainQueue).startStandalone(next: { threadIds in
                var target: Int64?
                if let threadValue {
                    target = threadValue == 0 ? nil : threadValue
                } else if let index, index < threadIds.count {
                    target = threadIds[index]
                } else {
                    completion(false, "no such topic", ["topics": threadIds])
                    return
                }
                chat.updateChatLocationThread(threadId: target, animationDirection: nil)
                after(0.8) {
                    completion(true, nil, ["thread": target ?? 0, "topics": threadIds])
                }
            })
        case "visible":
            guard let chat = self.relayTopChat else {
                completion(false, "no chat", [:])
                return true
            }
            var messages: [[String: Any]] = []
            chat.chatDisplayNode.historyNode.forEachVisibleMessageItemNode { itemNode in
                guard let item = itemNode.item else {
                    return
                }
                let message = item.message
                var entry: [String: Any] = [
                    "id": Int(message.id.id),
                    "namespace": Int(message.id.namespace),
                    "post": MattermostSync.debugPostId(accountId: accountId, messageId: message.id) ?? "",
                    "threadId": message.threadId.map { Int($0) } ?? 0,
                    "rootTag": message.tags.contains(.mattermostRootPost),
                    "repliesButton": hasCommentButton(item: item),
                    "text": String(message.text.prefix(60))
                ]
                if let attribute = message.attributes.first(where: { $0 is ReplyThreadMessageAttribute }) as? ReplyThreadMessageAttribute {
                    entry["replyCount"] = Int(attribute.count)
                    entry["latestUsers"] = attribute.latestUsers.count
                }
                messages.append(entry)
            }
            messages.sort(by: { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) })
            var chatInfo: [String: Any] = ["messages": messages, "collapsedThreads": MattermostSync.isCollapsedThreads(accountId: accountId)]
            chatInfo["location"] = chat.chatLocation.threadId.map { Int($0) } ?? 0
            if case let .replyThread(thread) = chat.chatLocation {
                chatInfo["threadId"] = thread.threadId
                chatInfo["following"] = (MattermostSync.isFollowingThread(accountId: accountId, peerId: thread.peerId, threadId: thread.threadId).map { $0 ? "yes" : "no" } ?? "unknown")
            }
            completion(true, nil, chatInfo)
        case "menu":
            guard let chat = self.relayTopChat, let postId = command["post"] as? String, let messageId = MattermostSync.debugMessageId(accountId: accountId, postId: postId) else {
                completion(false, "no chat or message", [:])
                return true
            }
            var found = false
            chat.chatDisplayNode.historyNode.forEachItemNode { node in
                if !found, let itemNode = node as? ChatMessageItemView, let item = itemNode.item, item.message.id == messageId {
                    found = true
                    itemNode.openMessageContextMenu()
                }
            }
            after(1.5) {
                completion(found, found ? nil : "message not visible", [:])
            }
        case "actions":
            // What the message menu offers for a post in the visible chat (4F: Delete for others' posts with
            // `delete_others_posts`), from the same `chatAvailableMessageActionsImpl` the menu uses.
            guard let chat = self.relayTopChat, let postId = command["post"] as? String, let messageId = MattermostSync.debugMessageId(accountId: accountId, postId: postId) else {
                completion(false, "no chat or message", [:])
                return true
            }
            let _ = (chatAvailableMessageActionsImpl(engine: chat.context.engine, accountPeerId: chat.context.account.peerId, messageIds: [messageId], keepUpdated: false)
            |> deliverOnMainQueue).startStandalone(next: { actions in
                completion(true, nil, [
                    "deleteGlobally": actions.options.contains(.deleteGlobally),
                    "deleteLocally": actions.options.contains(.deleteLocally),
                    "forward": actions.options.contains(.forward),
                    "report": actions.options.contains(.report)
                ])
            })
        case "goto", "reply":
            // `goto`: jump to a post in the visible chat (`navigateToMessage`, as a reply header or the pinned bar
            // does); `reply`: Reply on it (`setupReplyMessage`, as the menu and the swipe do).
            guard let chat = self.relayTopChat, let postId = command["post"] as? String, let messageId = MattermostSync.debugMessageId(accountId: accountId, postId: postId) else {
                completion(false, "no chat or message", [:])
                return true
            }
            if action == "goto" {
                chat.navigateToMessage(from: nil, to: .id(messageId, NavigateToMessageParams(timestamp: nil, quote: nil)))
            } else {
                chat.interfaceInteraction?.setupReplyMessage(messageId, nil, { _, f in f() })
            }
            after(2.0) {
                completion(true, nil, ["messageId": Int(messageId.id)])
            }
        case "send":
            // Types `text` into the visible chat's composer and sends it, as the send button does.
            guard let chat = self.relayTopChat, let text = command["text"] as? String else {
                completion(false, "no chat or text", [:])
                return true
            }
            chat.updateTextInputState(ChatTextInputState(inputText: NSAttributedString(string: text)))
            after(0.5) {
                chat.chatDisplayNode.sendCurrentMessage()
                after(2.5) {
                    completion(true, nil, [:])
                }
            }
        case "check-roots":
            guard let query = command["query"] as? String else {
                completion(false, "missing query", [:])
                return true
            }
            let _ = (MattermostSync.debugCheckRootHistory(accountId: accountId, query: query)
            |> deliverOnMainQueue).startStandalone(next: { report in
                completion(report["error"] == nil, report["error"] as? String, report)
            })
        case "check-thread":
            guard let postId = command["post"] as? String else {
                completion(false, "missing post", [:])
                return true
            }
            let _ = (MattermostSync.debugCheckThread(accountId: accountId, rootPostId: postId)
            |> deliverOnMainQueue).startStandalone(next: { report in
                completion(report["error"] == nil, report["error"] as? String, report)
            })
        case "back":
            if self.viewControllers.count > 1 {
                let _ = self.popViewController(animated: false)
            }
            after(1.0) {
                completion(true, nil, [:])
            }
        default:
            return false
        }
        return true
    }
    #endif
}
#endif
