import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// The outcome of an interactive message action, for the chat screen to show.
public enum MattermostPostActionResult {
    /// The server accepted the action; the integration's update (if any) arrives as a post edit.
    case done
    /// The integration answered with an ephemeral message ("only visible to you").
    case message(author: String, text: String)
    /// The server refused or the integration failed.
    case failed(String)
}

/// Interactive message attachments (buttons and menus, `AttachmentConverter`): the chat screen routes a
/// tap on such a callback button here instead of Telegram's bot callback query (`ChatController`'s
/// `requestMessageActionCallback`, `MattermostPostActions.swift` in TelegramUI).
public enum MattermostPostActions {
    /// The Mattermost action of a callback button's data, or nil for any other button.
    public static func action(data: MemoryBuffer?) -> MattermostPostActionData? {
        return MattermostPostActionData.decode(data)
    }

    /// A menu's options: its static options, or the known users or channels for dynamic menus
    /// (`data_source`), as Mattermost's own clients offer them.
    public static func options(accountId: AccountRecordId, action: MattermostPostActionData) -> [MattermostPostActionData.Option] {
        guard let sync = MattermostSync.sync(accountId: accountId) else {
            return action.options
        }
        switch action.dataSource {
        case "users":
            // 4H: named as the user's display setting has them.
            let users = sync.state.with { state in state.users.values.filter { $0.deleteAt == 0 && !$0.isBot } }
            return users.map { (user: $0, name: sync.displayName(of: $0)) }.sorted(by: { $0.name.lowercased() < $1.name.lowercased() }).map { item in
                return MattermostPostActionData.Option(text: item.name == item.user.username ? "@\(item.user.username)" : "\(item.name) (@\(item.user.username))", value: item.user.id)
            }
        case "channels":
            return sync.state.with { state in
                return state.channels.values.filter { $0.kind == .channel && $0.channel.type != .groupMessage && !$0.channel.isArchived }.sorted(by: { $0.channel.displayName.lowercased() < $1.channel.displayName.lowercased() }).map { channelState in
                    return MattermostPostActionData.Option(text: channelState.channel.displayName.isEmpty ? channelState.channel.name : channelState.channel.displayName, value: channelState.channel.id)
                }
            }
        default:
            return action.options
        }
    }

    /// The approval answer of a callback button's data (`AgentApprovalPrompt`), or nil for any other button.
    public static func approvalReply(data: MemoryBuffer?) -> MattermostApprovalReplyData? {
        return MattermostApprovalReplyData.decode(data)
    }

    /// Answers an agent's typed approval prompt (docs/relay-post-actions.md): posts the command as the user's
    /// message in the prompt's channel and thread (its own `root_id`, so the agent's session sees it), then
    /// shows the prompt as answered.
    public static func sendApprovalReply(accountId: AccountRecordId, messageId: MessageId, reply: MattermostApprovalReplyData) -> Signal<MattermostPostActionResult, NoError> {
        return Signal { subscriber in
            let task = Task {
                guard let sync = MattermostSync.sync(accountId: accountId) else {
                    subscriber.putNext(.failed("Not connected to a Mattermost server."))
                    subscriber.putCompletion()
                    return
                }
                let result = await sync.sendApprovalReply(messageId: messageId, reply: reply)
                subscriber.putNext(result)
                subscriber.putCompletion()
            }
            return ActionDisposable {
                task.cancel()
            }
        }
    }

    /// `POST /posts/{post}/actions/{action}` for the post of `messageId` (with the chosen menu option).
    /// Waits briefly for the integration's ephemeral answer so it can be shown with the result; a later one
    /// is shown as a notice.
    public static func perform(accountId: AccountRecordId, messageId: MessageId, action: MattermostPostActionData, selectedOption: String?) -> Signal<MattermostPostActionResult, NoError> {
        return Signal { subscriber in
            let task = Task {
                guard let sync = MattermostSync.sync(accountId: accountId) else {
                    subscriber.putNext(.failed("Not connected to a Mattermost server."))
                    subscriber.putCompletion()
                    return
                }
                let result = await sync.performPostAction(messageId: messageId, action: action, selectedOption: selectedOption)
                subscriber.putNext(result)
                subscriber.putCompletion()
            }
            return ActionDisposable {
                task.cancel()
            }
        }
    }
}

/// Ephemeral messages the server sends while an action waits for its answer (per account and channel).
final class PostActionWaiters {
    static let shared = PostActionWaiters()

    private struct Key: Hashable {
        var accountId: AccountRecordId
        var channelId: String
    }

    private let waiters = MMLocked<[Key: [UUID: (Post) -> Void]]>([:])

    func add(accountId: AccountRecordId, channelId: String, _ handler: @escaping (Post) -> Void) -> UUID {
        let id = UUID()
        self.waiters.with { $0[Key(accountId: accountId, channelId: channelId), default: [:]][id] = handler }
        return id
    }

    func remove(accountId: AccountRecordId, channelId: String, id: UUID) {
        self.waiters.with { _ = $0[Key(accountId: accountId, channelId: channelId)]?.removeValue(forKey: id) }
    }

    /// Hands the post to the waiters of its channel; false when nobody waits.
    func deliver(accountId: AccountRecordId, post: Post) -> Bool {
        let handlers = self.waiters.with { waiters -> [(Post) -> Void] in
            let key = Key(accountId: accountId, channelId: post.channelId)
            let handlers = Array((waiters[key] ?? [:]).values)
            waiters[key] = nil
            return handlers
        }
        for handler in handlers {
            handler(post)
        }
        return !handlers.isEmpty
    }
}

extension MattermostAccountSync {
    func performPostAction(messageId: MessageId, action: MattermostPostActionData, selectedOption: String?) async -> MattermostPostActionResult {
        guard let reference = self.postReference(for: messageId) else {
            return .failed("This message isn't on the server yet.")
        }
        if let channelState = self.channelState(reference.channelId) {
            // A dialog the integration opens (`trigger_id`) belongs to this chat.
            self.noteInteraction(channelId: reference.channelId, teamId: self.teamId(for: channelState))
        }
        let answer = MMLocked<Post?>(nil)
        let waiter = PostActionWaiters.shared.add(accountId: self.account.id, channelId: reference.channelId, { post in
            answer.with { $0 = post }
        })
        defer {
            PostActionWaiters.shared.remove(accountId: self.account.id, channelId: reference.channelId, id: waiter)
        }
        do {
            let response = try await self.client.performPostAction(postId: reference.postId, actionId: action.actionId, selectedOption: selectedOption, cookie: action.cookie.isEmpty ? nil : action.cookie)
            MMLog.log("action: \(action.actionId) on \(reference.postId)\(selectedOption.map { " (\($0))" } ?? "") → \(response.status.isEmpty ? "ok" : response.status)\(response.triggerId.isEmpty ? "" : ", trigger \(response.triggerId)")")
        } catch {
            MMLog.log("action: \(action.actionId) on \(reference.postId) failed: \(error)")
            return .failed(describeError(error))
        }
        // The integration's ephemeral answer, if any, comes over the WebSocket right after the response.
        for _ in 0 ..< 15 {
            if answer.current != nil {
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let post = answer.current {
            // The answer is posted as the user who acted; show it as coming from the message's author (the bot).
            let author: String? = await self.postbox.mmTransaction { transaction in
                guard let user = transaction.getMessage(messageId)?.author as? TelegramUser else {
                    return nil
                }
                return [user.firstName, user.lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            }
            return .message(author: author ?? self.ephemeralAuthorName(post), text: MattermostMarkdown.parse(post.message).text)
        }
        return .done
    }

    func sendApprovalReply(messageId: MessageId, reply: MattermostApprovalReplyData) async -> MattermostPostActionResult {
        guard let reference = self.postReference(for: messageId) else {
            return .failed("This message isn't on the server yet.")
        }
        // Only the exact commands a prompt can name, and only under a bot's prompt that still names this one.
        let prompt: Post
        do {
            prompt = try await self.client.post(id: reference.postId)
        } catch {
            MMLog.log("approval: \(reference.postId) unavailable: \(error)")
            return .failed(describeError(error))
        }
        guard prompt.deleteAt == 0, let parsed = AgentApprovalPrompt.parse(message: prompt.message, attachments: prompt.props["attachments"]?.foundationObject), let choice = AgentApprovalChoice(rawValue: reply.choice), parsed.choices.contains(choice), parsed.command(choice) == reply.command else {
            return .failed("This request has changed. Scroll to the latest one.")
        }
        do {
            let draft = PostDraft(channelId: prompt.channelId, message: reply.command, rootId: prompt.rootId, pendingPostId: "\(self.ownUserId):\(Int64(Date().timeIntervalSince1970 * 1000))")
            let posted = try await self.client.createPost(draft)
            MMLog.log("approval: \(choice.rawValue) for \(prompt.id) → \(posted.id)\(prompt.rootId.isEmpty ? "" : " (thread \(prompt.rootId))")")
        } catch {
            MMLog.log("approval: \(choice.rawValue) for \(prompt.id) failed: \(error)")
            return .failed(describeError(error))
        }
        self.store.setCursor(AgentApprovalAnswers.key(postId: prompt.id), choice.rawValue)
        await self.applyEdited(prompt)
        return .done
    }

    /// `ephemeral_message`: a message only this user sees (an integration's answer, a slash command's
    /// output). It goes to a waiting action (shown as a toast with the action's result), or into the chat as a
    /// local message (`EphemeralPosts.swift`, Phase 3D).
    func applyEphemeral(_ post: Post) async {
        if PostActionWaiters.shared.deliver(accountId: self.account.id, post: post) {
            MMLog.log("live: ephemeral message in \(post.channelId) answers an action")
            return
        }
        if MattermostMarkdown.parse(post.message).text.isEmpty && (post.props["attachments"] == nil) {
            return
        }
        await self.writeEphemeralMessage(post)
    }

    private func ephemeralAuthorName(_ post: Post) -> String {
        if let override = MattermostAccountSync.authorOverride(post), !override.username.isEmpty {
            return override.username
        }
        if let user = self.state.with({ $0.users[post.userId] }) {
            return self.displayName(of: user)
        }
        return "System"
    }
}
