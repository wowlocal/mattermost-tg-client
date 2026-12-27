import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// Something the chat screens act on for an agent turn in a bot's DM (docs/relay-thread-follow.md).
public enum MattermostAgentEvent {
    /// Open the thread of the person's post (`threadId` = the root's local id), if the person is still where they
    /// sent it from.
    case openThread(peerId: PeerId, threadId: Int64, afterSend: Bool)
    /// The bot answered in its thread (for VoiceOver).
    case answered(peerId: PeerId, threadId: Int64)
    /// The bot answered in the DM, not in the thread the person may be looking at.
    case answeredInChat(peerId: PeerId, threadId: Int64, answerMessageId: MessageId?)
}

/// One account's agent turns: the pure state (`AgentTurns`, MattermostSyncCore) and what has been shown of it.
final class AgentTurnsRuntime {
    let turns: MMLocked<AgentTurns>
    let events = ValuePipe<MattermostAgentEvent>()
    /// Per channel: the root that carries the footer state, and the state written.
    let shown = MMLocked<[String: (root: MessageId, state: RelayAgentTurnAttribute.State?, phase: AgentTurnPhase)]>([:])
    /// Per channel: the thread space and the bot whose typing was mirrored into it.
    let mirrored = MMLocked<[String: (space: PeerActivitySpace, botPeerId: PeerId)]>([:])
    let ticking = MMLocked<Bool>(false)

    init(styles: [String: AgentReplyStyle]) {
        self.turns = MMLocked(AgentTurns(styles: styles))
    }
}

/// A bot's post or edit in its DM (docs/relay-browser-v2.md, 2.2): the agent's dock under a page shows the progress
/// line of the task's conversation and, once the turn ended, the answer.
public struct MattermostAgentPostEvent: Sendable {
    public let channelId: String
    public let botUserId: String
    public let postId: String
    public let rootId: String
    /// The post's `relay_progress` (a progress post), nil for any other post.
    public let progress: RelayProgressProps?
    public let message: String
    public let at: Int64
}

public extension MattermostSync {
    /// Every bot post and edit of an account's bot DMs, as they arrive.
    static func agentPostEvents(accountId: AccountRecordId) -> Signal<MattermostAgentPostEvent, NoError> {
        return MattermostAccountSync.agentPostPipe(accountId: accountId).signal()
    }

    /// Agent turn events of an account, for its chat screens.
    static func agentEvents(accountId: AccountRecordId) -> Signal<MattermostAgentEvent, NoError> {
        return MattermostAccountSync.agentRuntimePipe(accountId: accountId).signal()
    }
}

extension MattermostAccountSync {
    static let agentStyleCursor = "agent_reply_styles"
    private static let agentRuntimes = MMLocked<[AccountRecordId: AgentTurnsRuntime]>([:])
    private static let agentPipes = MMLocked<[AccountRecordId: ValuePipe<MattermostAgentEvent>]>([:])

    private static let agentPostPipes = MMLocked<[AccountRecordId: ValuePipe<MattermostAgentPostEvent>]>([:])

    static func agentPostPipe(accountId: AccountRecordId) -> ValuePipe<MattermostAgentPostEvent> {
        return self.agentPostPipes.with { pipes in
            if let pipe = pipes[accountId] {
                return pipe
            }
            let pipe = ValuePipe<MattermostAgentPostEvent>()
            pipes[accountId] = pipe
            return pipe
        }
    }

    private func emitAgentPost(_ post: Post, botUserId: String, progress: RelayProgressProps?) {
        MattermostAccountSync.agentPostPipe(accountId: self.account.id).putNext(MattermostAgentPostEvent(channelId: post.channelId, botUserId: botUserId, postId: post.id, rootId: post.rootId, progress: progress, message: post.message, at: MattermostAccountSync.nowMs()))
    }

    static func agentRuntimePipe(accountId: AccountRecordId) -> ValuePipe<MattermostAgentEvent> {
        return self.agentPipes.with { pipes in
            if let pipe = pipes[accountId] {
                return pipe
            }
            let pipe = ValuePipe<MattermostAgentEvent>()
            pipes[accountId] = pipe
            return pipe
        }
    }

    private var agentRuntime: AgentTurnsRuntime {
        let accountId = self.account.id
        if let runtime = MattermostAccountSync.agentRuntimes.with({ $0[accountId] }) {
            return runtime
        }
        var styles: [String: AgentReplyStyle] = [:]
        if let raw = self.store.cursor(MattermostAccountSync.agentStyleCursor), let data = raw.data(using: .utf8), let decoded = try? JSONDecoder().decode([String: AgentReplyStyle].self, from: data) {
            styles = decoded
        }
        let created = AgentTurnsRuntime(styles: styles)
        return MattermostAccountSync.agentRuntimes.with { runtimes in
            if let existing = runtimes[accountId] {
                return existing
            }
            runtimes[accountId] = created
            return created
        }
    }

    private static func nowMs() -> Int64 {
        return Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// The bot of a DM channel, when the feature applies: a DM (not Saved Messages) with a bot account, while
    /// collapsed reply threads hide the replies from the DM.
    private func agentBot(channelId: String) -> (botUserId: String, peerId: PeerId)? {
        guard self.isCollapsedThreads, let channelState = self.channelState(channelId), channelState.kind == .direct, let partner = channelState.channel.directMessagePartnerId(myUserId: self.ownUserId), partner != self.ownUserId else {
            return nil
        }
        guard self.state.with({ $0.users[partner]?.isBot }) == true else {
            return nil
        }
        return (partner, channelState.peerId)
    }

    private func rootMessageId(channelId: String, peerId: PeerId, rootPostId: String) -> MessageId? {
        guard let entry = self.store.entries(channelId: channelId, postIds: [rootPostId])[rootPostId], !entry.isDeleted else {
            return nil
        }
        return MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: entry.localId)
    }

    // MARK: Inputs

    /// The person's own top-level post in a bot's DM: from this device's send (`sendElapsedMs`: Send to the
    /// server's answer) or from elsewhere (nil).
    func agentOwnPostSent(_ post: Post, sendElapsedMs: Double?) async {
        guard post.type.isEmpty, let bot = self.agentBot(channelId: post.channelId) else {
            return
        }
        let runtime = self.agentRuntime
        if !post.rootId.isEmpty {
            // A reply in one of the DM's threads: that thread becomes the turn (typing and "replying…" follow it).
            runtime.turns.with { $0.ownReplyPosted(channelId: post.channelId, botUserId: bot.botUserId, postId: post.id, rootId: post.rootId, at: MattermostAccountSync.nowMs()) }
            await self.reconcileAgentTurns()
            self.ensureAgentTicking()
            return
        }
        if runtime.turns.with({ $0.style(botUserId: bot.botUserId) }) == nil, let inferred = await self.inferAgentStyle(peerId: bot.peerId) {
            MMLog.log("agent: \(bot.botUserId) answers in \(inferred.rawValue) (from the stored history)")
            runtime.turns.with { $0.setStyle(inferred, botUserId: bot.botUserId) }
            self.saveAgentStyles(runtime)
            self.addTask(Task { [weak self] in
                await self?.refreshBotTopics(reason: "style learned")
            })
        }
        let effects = runtime.turns.with { $0.ownRootPosted(channelId: post.channelId, botUserId: bot.botUserId, postId: post.id, message: post.message, at: MattermostAccountSync.nowMs(), sendElapsedMs: sendElapsedMs, hasFiles: !post.fileIds.isEmpty) }
        MMLog.log("agent: turn on \(post.id) in \(post.channelId) (sent in \(sendElapsedMs.map { "\(Int($0)) ms" } ?? "elsewhere"))")
        await self.applyAgentEffects(effects, channelId: post.channelId, peerId: bot.peerId)
        await self.reconcileAgentTurns()
        self.ensureAgentTicking()
    }

    /// A post in a channel (live): the bot's posts in its DM feed the turn.
    func agentPosted(_ post: Post) async {
        if post.userId == self.ownUserId {
            await self.agentOwnPostSent(post, sendElapsedMs: nil)
            return
        }
        guard post.type.isEmpty, post.props["from_plugin"]?.boolValue != true, let bot = self.agentBot(channelId: post.channelId), bot.botUserId == post.userId else {
            return
        }
        let runtime = self.agentRuntime
        // A progress post in plain words (docs/relay-agent-progress.md) is progress whatever its fallback text says.
        let progressProps = RelayProgressProps(propsValue: post.props[RelayProgressProps.propsKey]?.foundationObject)
        let isProgress = progressProps != nil
        self.emitAgentPost(post, botUserId: bot.botUserId, progress: progressProps)
        let effects = runtime.turns.with { $0.botPosted(channelId: post.channelId, botUserId: post.userId, postId: post.id, rootId: post.rootId, message: post.message, at: MattermostAccountSync.nowMs(), isProgress: isProgress) }
        // The answer ends the "working" in the DM's title at once (a remote typing activity otherwise lasts 8 s).
        if !isProgress, AgentProgressText.kind(of: post.message) == .answer, let botPeerId = self.userPeerId(post.userId) {
            self.account.mattermostRemoveRemoteInputActivity(chatPeerId: PeerActivitySpace(peerId: bot.peerId, category: .global), peerId: botPeerId, activity: .typingText)
        }
        await self.applyAgentEffects(effects, channelId: post.channelId, peerId: bot.peerId)
        await self.reconcileAgentTurns()
        self.ensureAgentTicking()
    }

    func agentEdited(_ post: Post) async {
        guard post.userId != self.ownUserId, let bot = self.agentBot(channelId: post.channelId) else {
            return
        }
        let progress = RelayProgressProps(propsValue: post.props[RelayProgressProps.propsKey]?.foundationObject)
        if bot.botUserId == post.userId {
            self.emitAgentPost(post, botUserId: bot.botUserId, progress: progress)
        }
        // A progress post's last edit (the turn ended: the summary) is not the bot working.
        if progress?.isFinished == true {
            return
        }
        self.agentRuntime.turns.with { $0.botEdited(channelId: post.channelId, postId: post.id, message: post.message, at: MattermostAccountSync.nowMs(), isProgress: progress != nil) }
        await self.reconcileAgentTurns()
    }

    func agentDeleted(_ post: Post) async {
        guard self.agentBot(channelId: post.channelId) != nil else {
            return
        }
        self.agentRuntime.turns.with { $0.postDeleted(channelId: post.channelId, postId: post.id) }
        await self.reconcileAgentTurns()
    }

    /// The bot's typing without a thread: also shown in the thread of its turn (Hermes types in the channel).
    func agentTyping(_ typing: TypingEvent, userPeerId: PeerId) {
        guard let bot = self.agentBot(channelId: typing.channelId), bot.botUserId == typing.userId else {
            return
        }
        let runtime = self.agentRuntime
        let root = runtime.turns.with { $0.botTyping(channelId: typing.channelId, botUserId: typing.userId, parentId: typing.parentId, at: MattermostAccountSync.nowMs()) }
        if let root = root, let rootId = self.rootMessageId(channelId: typing.channelId, peerId: bot.peerId, rootPostId: root) {
            let space = PeerActivitySpace(peerId: bot.peerId, category: .thread(Int64(rootId.id)))
            self.account.mattermostAddRemoteInputActivity(chatPeerId: space, peerId: userPeerId, activity: .typingText)
            runtime.mirrored.with { $0[typing.channelId] = (space, userPeerId) }
        }
        // A silent turn coming back to life shows at once, not at the next tick.
        self.addTask(Task { [weak self] in
            await self?.reconcileAgentTurns()
        })
        self.ensureAgentTicking()
    }

    // MARK: Effects and the footer state

    /// The learned reply style of a bot (nil: not known yet).
    func agentStyle(botUserId: String) -> AgentReplyStyle? {
        return self.agentRuntime.turns.with { $0.style(botUserId: botUserId) }
    }

    /// A style read from the history (this device had none): kept as if learned.
    func noteInferredStyle(_ style: AgentReplyStyle, botUserId: String) {
        let runtime = self.agentRuntime
        MMLog.log("agent: \(botUserId) answers in \(style.rawValue) (from the server's history)")
        let set = runtime.turns.with { turns -> Bool in
            // A style learned for real meanwhile (a live turn during the request) wins.
            guard turns.style(botUserId: botUserId) == nil else {
                return false
            }
            turns.setStyle(style, botUserId: botUserId)
            return true
        }
        if set {
            self.saveAgentStyles(runtime)
        }
    }

    private func saveAgentStyles(_ runtime: AgentTurnsRuntime) {
        let styles = runtime.turns.with { $0.styles }
        if let data = try? JSONEncoder().encode(styles), let raw = String(data: data, encoding: .utf8) {
            self.store.setCursor(MattermostAccountSync.agentStyleCursor, raw)
        }
    }

    private func applyAgentEffects(_ effects: [AgentTurnEffect], channelId: String, peerId: PeerId) async {
        let runtime = self.agentRuntime
        let pipe = MattermostAccountSync.agentRuntimePipe(accountId: self.account.id)
        for effect in effects {
            switch effect {
            case let .styleLearned(botUserId, style):
                MMLog.log("agent: \(botUserId) answers in \(style.rawValue)")
                self.saveAgentStyles(runtime)
                // Bot topics: a bot learned to answer in threads gets its DM shown as its forum; one learned to answer
                // flat leaves forum mode (its answers would miss the topics).
                self.addTask(Task { [weak self] in
                    await self?.refreshBotTopics(reason: "style learned")
                })
            case let .openThread(_, rootPostId, trigger):
                // Bot topics: in a forum DM the person is already in the topic (or "New Thread" moves into it).
                if self.isForumChannel(channelId) {
                    continue
                }
                guard let root = self.rootMessageId(channelId: channelId, peerId: peerId, rootPostId: rootPostId) else {
                    continue
                }
                MMLog.log("agent: open the thread of \(rootPostId) (\(trigger == .sent ? "sent" : "first reply"))")
                pipe.putNext(.openThread(peerId: peerId, threadId: Int64(root.id), afterSend: trigger == .sent))
            case let .answeredFlat(_, rootPostId, answerPostId):
                guard let root = self.rootMessageId(channelId: channelId, peerId: peerId, rootPostId: rootPostId) else {
                    continue
                }
                pipe.putNext(.answeredInChat(peerId: peerId, threadId: Int64(root.id), answerMessageId: self.rootMessageId(channelId: channelId, peerId: peerId, rootPostId: answerPostId)))
            }
        }
    }

    private func ensureAgentTicking() {
        let runtime = self.agentRuntime
        let start = runtime.ticking.with { ticking -> Bool in
            if ticking {
                return false
            }
            ticking = true
            return true
        }
        guard start else {
            return
        }
        self.addTask(Task { [weak self] in
            // The flag is the account's (it outlives this sync): whatever ends the loop (no more work, this sync
            // stopped or released) clears it, so the next event starts a loop again.
            defer {
                runtime.ticking.with { $0 = false }
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self = self, !Task.isCancelled else {
                    return
                }
                if await self.reconcileAgentTurns() {
                    continue
                }
                // Nothing changes with time any more. An event in the meantime saw the flag still set and started
                // no loop, so look once more before leaving.
                runtime.ticking.with { $0 = false }
                if !self.agentTurnsBusy() {
                    return
                }
                let resume = runtime.ticking.with { ticking -> Bool in
                    if ticking {
                        return false
                    }
                    ticking = true
                    return true
                }
                if !resume {
                    return
                }
            }
        })
    }

    /// After a (re)connect: the indicators follow the turns again at once, and the tick runs while they change.
    func agentResume() async {
        await self.reconcileAgentTurns()
        self.ensureAgentTicking()
    }

    /// Some turn still changes with time (an active one, or one that answered within the last 10 s).
    private func agentTurnsBusy() -> Bool {
        let now = MattermostAccountSync.nowMs()
        return self.agentRuntime.turns.with { turns in
            turns.turns.values.contains { turn in
                let phase = turns.phase(of: turn, at: now)
                return phase.isActive || phase == .answered && turn.lastAnswerAt.map({ now - $0 < 10_000 }) == true
                    || turn.answeredFlat && !turn.flatSettled && !turn.followUp && turn.threadReplyCount == 0
            }
        }
    }

    /// Writes each turn's footer state on its root, ends mirrored typing with the turn, and reports answers. Everything
    /// that depends on the ID map, and the state it writes, is read inside the one transaction: transactions run one
    /// at a time, so the last one to run writes the latest state. True while some turn still changes with time.
    @discardableResult
    func reconcileAgentTurns() async -> Bool {
        let runtime = self.agentRuntime
        if !self.isConnected.current {
            runtime.turns.with { $0.connectionLost() }
        }
        // What ended turns teach (a turn that ended flat makes the bot flat).
        let settled = runtime.turns.with { $0.settle(at: MattermostAccountSync.nowMs()) }
        for case let .styleLearned(botUserId, style) in settled {
            MMLog.log("agent: \(botUserId) answers in \(style.rawValue)")
            self.saveAgentStyles(runtime)
            // Bot topics: a bot learned to answer flat leaves forum mode now, not at the next reconnect (review).
            self.addTask(Task { [weak self] in
                await self?.refreshBotTopics(reason: "style learned")
            })
        }
        let answered: [(PeerId, Int64)] = await self.postbox.mmTransaction { transaction in
            let now = MattermostAccountSync.nowMs()
            let snapshot = runtime.turns.with { turns in turns.turns.values.map { ($0, turns.phase(of: $0, at: now), turns.footer(of: $0, at: now)) } }
            var answered: [(PeerId, Int64)] = []
            var liveChannels = Set<String>()
            for (turn, phase, footer) in snapshot {
                liveChannels.insert(turn.channelId)
                guard let channelState = self.channelState(turn.channelId), let root = self.rootMessageId(channelId: turn.channelId, peerId: channelState.peerId, rootPostId: turn.rootPostId) else {
                    continue
                }
                let previous = runtime.shown.with { $0[turn.channelId] }
                if previous?.root == root, previous?.phase.isActive == true, phase == .answered, !turn.answeredFlat {
                    answered.append((channelState.peerId, Int64(root.id)))
                }
                if !phase.isActive, let mirrored = runtime.mirrored.with({ $0.removeValue(forKey: turn.channelId) }) {
                    self.account.mattermostRemoveRemoteInputActivity(chatPeerId: mirrored.space, peerId: mirrored.botPeerId, activity: .typingText)
                }
                if let previous = previous, previous.root != root {
                    MattermostAccountSync.setAgentTurnState(nil, messageId: previous.root, transaction: transaction)
                }
                // Bot topics: no "replying…" footer in a forum DM (the topic's tab and title show the work).
                let state: RelayAgentTurnAttribute.State? = self.isForumChannel(turn.channelId) ? nil : footer.map { $0 == .replying ? .replying : .noReply }
                // Compared with what the root carries: a rewrite of the root (an edit) drops attributes.
                MattermostAccountSync.setAgentTurnState(state, messageId: root, transaction: transaction)
                runtime.shown.with { $0[turn.channelId] = (root, state, phase) }
            }
            // A turn that ended (a slash command, a deleted root): its root carries nothing any more.
            let ended = runtime.shown.with { shown -> [MessageId] in
                let gone = shown.filter { !liveChannels.contains($0.key) }
                for key in gone.keys {
                    shown.removeValue(forKey: key)
                }
                return gone.values.map { $0.root }
            }
            for root in ended {
                MattermostAccountSync.setAgentTurnState(nil, messageId: root, transaction: transaction)
            }
            return answered
        }
        let pipe = MattermostAccountSync.agentRuntimePipe(accountId: self.account.id)
        for (peerId, threadId) in answered {
            pipe.putNext(.answered(peerId: peerId, threadId: threadId))
        }
        return self.agentTurnsBusy()
    }

    private static func setAgentTurnState(_ state: RelayAgentTurnAttribute.State?, messageId: MessageId, transaction: Transaction) {
        guard let message = transaction.getMessage(messageId) else {
            return
        }
        let current = message.attributes.first(where: { $0 is RelayAgentTurnAttribute }) as? RelayAgentTurnAttribute
        if current?.state == state && current?.session == RelayAgentTurnAttribute.currentSession || current == nil && state == nil {
            return
        }
        transaction.updateMessage(messageId, update: { current in
            var attributes = current.attributes.filter { !($0 is RelayAgentTurnAttribute) }
            if let state = state {
                attributes.append(RelayAgentTurnAttribute(state: state))
            }
            return .update(StoreMessage.mmCopy(of: current, id: current.id, threadId: current.threadId, attributes: attributes, media: current.media))
        })
    }

    /// A bot's style from the stored DM: a reply of the bot in the thread of the person's own post.
    func inferAgentStyle(peerId: PeerId) async -> AgentReplyStyle? {
        return await self.postbox.mmTransaction { transaction -> AgentReplyStyle? in
            // Newest first, the newest answered turn decides (QA 2026-12-14: an old thread reply made a fresh install
            // show a flat bot's DM as a forum): the person's top-level post (a topic root in a forum layout is its own
            // thread) answered in its thread is "thread"; answered only with the bot's top-level posts, "flat".
            var found: AgentReplyStyle?
            var repliedThreads = Set<Int64>()
            var botPostedTopLevel = false
            transaction.scanTopMessages(peerId: peerId, namespace: Namespaces.Message.Cloud, limit: 100, { message in
                if message.flags.contains(.Incoming) {
                    guard message.author?.id == peerId else {
                        return true
                    }
                    if let threadId = message.threadId, threadId != Int64(message.id.id) {
                        repliedThreads.insert(threadId)
                    } else if message.threadId == nil, !repliedThreads.contains(Int64(message.id.id)), !message.attributes.contains(where: { $0 is ReplyMessageAttribute }) {
                        // A bot's top-level post that starts a thread (a topic root, an app task) or a reply whose root
                        // is not stored says nothing about how it answers.
                        botPostedTopLevel = true
                    }
                    return true
                }
                let isTopLevel = message.threadId == nil || message.threadId == Int64(message.id.id)
                guard isTopLevel, !message.text.trimmingCharacters(in: .whitespaces).hasPrefix("/") else {
                    return true
                }
                if repliedThreads.contains(Int64(message.id.id)) {
                    found = .thread
                    return false
                }
                if botPostedTopLevel {
                    found = .flat
                    return false
                }
                return true
            })
            return found
        }
    }

}
