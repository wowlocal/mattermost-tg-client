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

/// Typed-prompt taps in flight (by post id): a second tap while one runs is dropped.
final class ApprovalTapsInFlight {
    static let shared = ApprovalTapsInFlight()

    private let posts = MMLocked<Set<String>>([])

    func begin(_ postId: String) -> Bool {
        return self.posts.with { $0.insert(postId).inserted }
    }

    func end(_ postId: String) {
        self.posts.with { _ = $0.remove(postId) }
    }
}

/// Ephemeral messages the server sends while an action waits for its answer (per account, channel and thread).
final class PostActionWaiters {
    static let shared = PostActionWaiters()

    private struct Key: Hashable {
        var accountId: AccountRecordId
        var channelId: String
    }

    private struct Waiter {
        /// The thread roots an answer to this action may carry: the action post's id and its own root ("" for none).
        var roots: Set<String>
        var handler: (Post) -> Void
    }

    private let waiters = MMLocked<[Key: [UUID: Waiter]]>([:])

    func add(accountId: AccountRecordId, channelId: String, postId: String, rootId: String, _ handler: @escaping (Post) -> Void) -> UUID {
        let id = UUID()
        let roots: Set<String> = [postId, rootId]
        self.waiters.with { $0[Key(accountId: accountId, channelId: channelId), default: [:]][id] = Waiter(roots: roots, handler: handler) }
        return id
    }

    func remove(accountId: AccountRecordId, channelId: String, id: UUID) {
        self.waiters.with { _ = $0[Key(accountId: accountId, channelId: channelId)]?.removeValue(forKey: id) }
    }

    /// Hands the post to the waiters of its channel and thread; false when nobody waits.
    func deliver(accountId: AccountRecordId, post: Post) -> Bool {
        let handlers = self.waiters.with { waiters -> [(Post) -> Void] in
            let key = Key(accountId: accountId, channelId: post.channelId)
            let matching = (waiters[key] ?? [:]).filter { $0.value.roots.contains(post.rootId) }
            for id in matching.keys {
                waiters[key]?[id] = nil
            }
            return matching.values.map(\.handler)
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
        let actionRoot = await self.postbox.mmTransaction { transaction in
            return self.threadRootPostId(replyTarget: messageId, transaction: transaction)
        } ?? ""
        let waiter = PostActionWaiters.shared.add(accountId: self.account.id, channelId: reference.channelId, postId: reference.postId, rootId: actionRoot == reference.postId ? "" : actionRoot, { post in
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

    /// The answers this device sent to typed prompts (`AgentApprovalAnswers`, one sync cursor).
    func approvalAnswers() -> AgentApprovalAnswers {
        return AgentApprovalAnswers(cursor: self.store.cursor(AgentApprovalAnswers.cursorKey))
    }

    private func setApprovalState(postId: String, _ state: AgentApprovalState) {
        var answers = self.approvalAnswers()
        answers.set(postId: postId, state: state, now: Int64(Date().timeIntervalSince1970))
        self.store.setCursor(AgentApprovalAnswers.cursorKey, answers.cursor)
    }

    /// Answers a typed prompt, only while a typed command can reach it (docs/relay-post-actions.md, "Guards"): Hermes
    /// resolves the session's *oldest* pending approval, whatever the person looks at.
    func sendApprovalReply(messageId: MessageId, reply: MattermostApprovalReplyData) async -> MattermostPostActionResult {
        guard let reference = self.postReference(for: messageId), let choice = AgentApprovalChoice(rawValue: reply.choice) else {
            return .failed("This message isn't on the server yet.")
        }
        // One tap at a time per prompt; none after an answer from this device.
        guard ApprovalTapsInFlight.shared.begin(reference.postId) else {
            return .done
        }
        defer {
            ApprovalTapsInFlight.shared.end(reference.postId)
        }
        if case .sent = self.approvalAnswers().state(postId: reference.postId) {
            return .failed(AgentApprovalState.closedMessage)
        }
        let prompt: Post
        let author: User
        let window: [Post]
        do {
            prompt = try await self.client.post(id: reference.postId)
            author = try await self.client.user(id: prompt.userId)
            let parsed = AgentApprovalPrompt.parse(message: prompt.message, attachments: prompt.props["attachments"]?.foundationObject)
            let since = AgentApprovalPending.windowStart(prompt: Self.pendingItem(prompt), deadlineSeconds: parsed?.deadlineSeconds ?? AgentApprovalPrompt.defaultDeadlineSeconds)
            window = Array(try await self.client.posts(channelId: prompt.channelId, since: since).posts.values)
        } catch {
            MMLog.log("approval: \(reference.postId) unavailable: \(error)")
            return .failed(describeError(error))
        }
        // A refusal closes the prompt on this device: the state first, then the redraw that shows it.
        func refuse(_ reason: String) async -> MattermostPostActionResult {
            MMLog.log("approval: \(choice.rawValue) for \(prompt.id) refused: \(reason)")
            self.setApprovalState(postId: prompt.id, .closed)
            await self.applyEdited(prompt)
            return .failed(AgentApprovalState.closedMessage(russian: AgentApprovalPrompt.buttonsRussian(prompt.message)))
        }
        // The author's account, never the post's props (`from_bot` is the poster's to set).
        guard author.isBot else {
            return await refuse("not a bot")
        }
        guard AgentApprovalPrompt.fingerprint(prompt.message) == reply.fingerprint, let parsed = AgentApprovalPrompt.parse(message: prompt.message, attachments: prompt.props["attachments"]?.foundationObject), parsed.choices.contains(choice) else {
            return await refuse("changed")
        }
        let verdict = AgentApprovalPending.verdict(prompt: Self.pendingItem(prompt), posts: window.map(Self.pendingItem), now: Int64(Date().timeIntervalSince1970 * 1000))
        guard verdict == .pending else {
            return await refuse("\(verdict)")
        }
        // In channels and groups Hermes reads only posts that mention it.
        let isDirect = self.channelState(prompt.channelId)?.kind == .direct
        let command = parsed.command(choice, mention: isDirect ? nil : author.username)
        do {
            // The same id for the same prompt and choice: a retry after a lost response returns the first post.
            let draft = PostDraft(channelId: prompt.channelId, message: command, rootId: prompt.rootId, pendingPostId: "\(self.ownUserId):approval.\(prompt.id).\(choice.rawValue)")
            let posted = try await self.client.createPost(draft)
            MMLog.log("approval: \(choice.rawValue) for \(prompt.id) → \(posted.id)\(prompt.rootId.isEmpty ? "" : " (thread \(prompt.rootId))")")
        } catch {
            MMLog.log("approval: \(choice.rawValue) for \(prompt.id) failed: \(error)")
            return .failed(describeError(error))
        }
        self.setApprovalState(postId: prompt.id, .sent(choice))
        await self.applyEdited(prompt)
        return .done
    }

    static func pendingItem(_ post: Post) -> AgentApprovalPending.Item {
        let attachments = (post.props["attachments"]?.arrayValue ?? []).isEmpty == false
        return AgentApprovalPending.Item(id: post.id, userId: post.userId, rootId: post.rootId, createAt: post.createAt, message: post.message, hasAttachments: attachments, isDeleted: post.deleteAt != 0)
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
