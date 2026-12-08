import Foundation

/// How a bot answers the person's top-level post in its DM.
public enum AgentReplyStyle: String, Codable, Sendable {
    /// In a thread under the person's post (Hermes `MATTERMOST_REPLY_MODE=thread`).
    case thread
    /// As top-level posts in the DM.
    case flat
}

/// What a turn shows (docs/relay-thread-follow.md, "Feedback").
public enum AgentTurnPhase: Equatable, Sendable {
    /// Sent, nothing from the bot yet, within the wait grace.
    case waiting
    /// The bot is typing or reporting progress.
    case working
    /// The bot answered (a post that is not progress) and stopped working.
    case answered
    /// Nothing from the bot for the silence window, no answer.
    case silent
    /// The connection is down, or came back without fresh evidence: nothing is shown from memory.
    case unknown

    /// The bot is (as far as we know) still on it: the indicators show.
    public var isActive: Bool {
        return self == .waiting || self == .working
    }
}

public enum AgentTurnFooter: Equatable, Sendable {
    case replying
    case noReply
}

/// One turn: the person's top-level post in a bot's DM and what the bot did since.
public struct AgentTurn: Equatable, Sendable {
    public let channelId: String
    public let botUserId: String
    public let rootPostId: String
    public let startedAt: Int64
    /// The last typing event, progress post or progress edit (ms).
    public internal(set) var lastActivityAt: Int64?
    /// The first answer post (in the thread, or flat).
    public internal(set) var answeredAt: Int64?
    /// The last answer post.
    public internal(set) var lastAnswerAt: Int64?
    /// Bot posts in the root's thread so far.
    public internal(set) var threadReplyCount: Int = 0
    /// The answer came flat (into the DM, not the thread).
    public internal(set) var answeredFlat: Bool = false
    /// The progress post (Hermes edits one post as tools run).
    public internal(set) var progressPostId: String?
    /// The thread was asked to open for this turn (once per root).
    public internal(set) var openRequested: Bool = false
    /// The connection dropped during the turn: only fresh evidence shows it again.
    public internal(set) var needsFreshEvidence: Bool = false
    /// The person sent it from this device just now (not another device, not a send queued long ago).
    public internal(set) var localSend: Bool = false
    /// The person's reply in a thread (a follow-up), not a new top-level post: never opens, never teaches "flat".
    public internal(set) var followUp: Bool = false
    /// The flat answer was committed as the bot's style (once per turn).
    public internal(set) var flatSettled: Bool = false
    /// The person's reply that made this turn (a follow-up): its echo doesn't start it again.
    public internal(set) var followUpPostId: String?
}

/// Why the thread opens.
public enum AgentThreadOpenTrigger: Equatable, Sendable {
    /// Right after the person's post was confirmed, for a bot known to answer in threads.
    case sent
    /// On the bot's first reply in the thread, for a bot whose style was not known (this device's send, within
    /// `firstReplyOpenWindow` of it).
    case firstReply
}

public enum AgentTurnEffect: Equatable, Sendable {
    case openThread(channelId: String, rootPostId: String, trigger: AgentThreadOpenTrigger)
    case styleLearned(botUserId: String, style: AgentReplyStyle)
    /// The bot answered flat while the person's root waited for a thread reply.
    case answeredFlat(channelId: String, rootPostId: String, answerPostId: String)
}

/// Agent turns in bots' DMs: which bots answer in threads, when to open the thread, and what the indicators show.
/// Pure state; `MattermostSync` feeds it WebSocket events and acts on its effects. Times are milliseconds.
public struct AgentTurns: Sendable {
    public struct Timing: Sendable {
        /// After the send, how long "working" shows before the bot's first sign of life.
        public var waitGrace: Int64 = 30_000
        /// After the bot's last sign of life, how long "working" stays without an answer.
        public var silence: Int64 = 30_000
        /// After an answer, typing within this window is the same turn's typing loop winding down.
        public var answerSettle: Int64 = 3_000
        /// After an answer, how long renewed typing or progress counts as the same turn going on.
        public var active: Int64 = 8_000
        /// A turn's channel typing is attributed to its thread for at most this long.
        public var mirrorMaxAge: Int64 = 30 * 60_000
        /// A flat bot post counts as the answer to a root only this soon after it.
        public var flatAnswerWindow: Int64 = 10 * 60_000
        /// The confirmed send opens the thread only this soon after Send (ms on the device's clock).
        public var openAfterSendCap: Double = 1_500
        /// The bot's first thread reply opens the thread only this soon after the send.
        public var firstReplyOpenWindow: Int64 = 90_000
        public init() {}
    }

    public var timing: Timing
    public private(set) var styles: [String: AgentReplyStyle]
    /// The newest turn per DM channel.
    public private(set) var turns: [String: AgentTurn] = [:]
    /// The person's recent roots per channel (for thread evidence on older roots).
    private var ownRoots: [String: [String]] = [:]

    public init(styles: [String: AgentReplyStyle] = [:], timing: Timing = Timing()) {
        self.styles = styles
        self.timing = timing
    }

    public func style(botUserId: String) -> AgentReplyStyle? {
        return self.styles[botUserId]
    }

    /// A style known from elsewhere (the stored history).
    public mutating func setStyle(_ style: AgentReplyStyle, botUserId: String) {
        self.styles[botUserId] = style
    }

    public func turn(channelId: String) -> AgentTurn? {
        return self.turns[channelId]
    }

    /// The person posted top-level in a bot's DM. `sendElapsedMs` is the time from Send to the server's
    /// confirmation when this device sent it just now (nil: another device, a send queued long ago, the echo
    /// before the confirmation). Only such sends open the thread: at once (a known thread bot, a text post, a
    /// fast confirmation), or on the bot's first thread reply within `firstReplyOpenWindow`. A slash command is no
    /// turn.
    public mutating func ownRootPosted(channelId: String, botUserId: String, postId: String, message: String, at: Int64, sendElapsedMs: Double?, hasFiles: Bool = false) -> [AgentTurnEffect] {
        if message.trimmingCharacters(in: .whitespaces).hasPrefix("/") {
            // A command supersedes the turn before it (the bot's typing now is the command's).
            self.turns[channelId] = nil
            return []
        }
        let opensNow = self.styles[botUserId] == .thread && sendElapsedMs.map { $0 <= self.timing.openAfterSendCap } == true && !hasFiles
        if var existing = self.turns[channelId], existing.rootPostId == postId {
            // The post's echo after its request, or a replay. The echo can come first, before this device's send
            // reports its confirmation: that one still makes it this device's send, and may open the thread.
            if sendElapsedMs != nil && !existing.localSend {
                existing.localSend = true
                self.turns[channelId] = existing
            }
            guard opensNow, !existing.openRequested, existing.threadReplyCount == 0 else {
                return []
            }
            existing.openRequested = true
            self.turns[channelId] = existing
            return [.openThread(channelId: channelId, rootPostId: postId, trigger: .sent)]
        }
        if (self.ownRoots[channelId] ?? []).contains(postId) {
            return []  // a late echo of an older post: the newer turn stays
        }
        var roots = self.ownRoots[channelId] ?? []
        roots.append(postId)
        self.ownRoots[channelId] = Array(roots.suffix(20))
        var turn = AgentTurn(channelId: channelId, botUserId: botUserId, rootPostId: postId, startedAt: at)
        turn.localSend = sendElapsedMs != nil
        var effects: [AgentTurnEffect] = []
        if opensNow {
            turn.openRequested = true
            effects.append(.openThread(channelId: channelId, rootPostId: postId, trigger: .sent))
        }
        self.turns[channelId] = turn
        return effects
    }

    /// The person replied in a thread of the bot's DM (a follow-up in the current thread, or in an older one): that
    /// thread becomes the turn, so the bot's typing and "replying…" follow it. Nothing opens (the person is there).
    public mutating func ownReplyPosted(channelId: String, botUserId: String, postId: String, rootId: String, at: Int64) {
        let previous = self.turns[channelId]
        if previous?.followUpPostId == postId {
            return  // the reply's echo after its request, or a replay
        }
        var turn = AgentTurn(channelId: channelId, botUserId: botUserId, rootPostId: rootId, startedAt: at)
        turn.openRequested = true
        turn.followUp = true
        turn.followUpPostId = postId
        if let previous = previous, previous.rootPostId == rootId {
            turn.threadReplyCount = previous.threadReplyCount
        }
        self.turns[channelId] = turn
    }

    /// A post by the bot in its DM (`rootId` empty: top-level). Plugin posts (`props.from_plugin`) are not the
    /// bot's model talking and are ignored.
    /// `isProgress`: the post carries `props.relay_progress` (docs/relay-agent-progress.md): it is the progress post
    /// whatever its text says (its fallback text, "✓ 14 шагов · 2 мин", reads like an answer).
    public mutating func botPosted(channelId: String, botUserId: String, postId: String, rootId: String, message: String, at: Int64, isProgress: Bool = false) -> [AgentTurnEffect] {
        var effects: [AgentTurnEffect] = []
        let kind = isProgress ? .progress : AgentProgressText.kind(of: message)
        if !rootId.isEmpty {
            // A reply under one of the person's roots: the bot answers in threads.
            if (self.ownRoots[channelId] ?? []).contains(rootId) {
                effects += self.learn(botUserId: botUserId, style: .thread)
            }
            guard var turn = self.turns[channelId], turn.rootPostId == rootId, turn.botUserId == botUserId else {
                return effects
            }
            turn.threadReplyCount += 1
            turn.answeredFlat = false  // a stray flat post before it was not the answer
            if turn.threadReplyCount == 1 && !turn.openRequested && turn.localSend && at - turn.startedAt <= self.timing.firstReplyOpenWindow {
                turn.openRequested = true
                effects.append(.openThread(channelId: channelId, rootPostId: rootId, trigger: .firstReply))
            }
            self.record(kind: kind, postId: postId, at: at, turn: &turn)
            self.turns[channelId] = turn
            return effects
        }
        // Top-level: the answer to the waiting root, when the bot answers flat.
        guard var turn = self.turns[channelId], turn.botUserId == botUserId, !turn.followUp, at >= turn.startedAt, at - turn.startedAt <= self.timing.flatAnswerWindow, turn.threadReplyCount == 0 else {
            return effects
        }
        if kind == .answer && turn.answeredAt == nil {
            // The answer came flat (the "replied in the chat" notice, only while the turn has no thread reply). The
            // style becomes flat only when the turn ends that way (`settle`): one top-level post teaches nothing yet.
            turn.answeredFlat = true
            effects.append(.answeredFlat(channelId: channelId, rootPostId: turn.rootPostId, answerPostId: postId))
        }
        self.record(kind: kind, postId: postId, at: at, turn: &turn)
        self.turns[channelId] = turn
        return effects
    }

    /// An edit of a bot post: the progress post growing is the bot working.
    /// `isProgress` as in `botPosted`.
    public mutating func botEdited(channelId: String, postId: String, message: String, at: Int64, isProgress: Bool = false) {
        guard var turn = self.turns[channelId], turn.progressPostId == postId, isProgress || AgentProgressText.kind(of: message) == .progress else {
            return
        }
        if let answer = turn.lastAnswerAt, at - answer < self.timing.answerSettle {
            return  // the progress post's last flush, after the answer
        }
        turn.lastActivityAt = at
        turn.needsFreshEvidence = false
        self.turns[channelId] = turn
    }

    /// The bot's typing in its DM. Returns the root whose thread the typing belongs to when it was sent without a
    /// `parent_id` (Hermes types in the channel), so it shows in the thread too; nil when it doesn't belong.
    public mutating func botTyping(channelId: String, botUserId: String, parentId: String, at: Int64) -> String? {
        guard var turn = self.turns[channelId], turn.botUserId == botUserId, parentId.isEmpty || parentId == turn.rootPostId else {
            return nil
        }
        if let answer = turn.lastAnswerAt, at - answer < self.timing.answerSettle {
            return nil  // the typing loop of the turn that just answered, winding down
        }
        turn.lastActivityAt = at
        turn.needsFreshEvidence = false
        self.turns[channelId] = turn
        if turn.answeredFlat || self.styles[botUserId] == .flat || at - turn.startedAt > self.timing.mirrorMaxAge {
            return nil
        }
        return parentId.isEmpty ? turn.rootPostId : nil
    }

    /// Commits what ended turns teach: a turn that answered flat and stayed without a thread reply for the silence
    /// window after its last answer makes the bot "flat". Called with the indicators' tick.
    public mutating func settle(at now: Int64) -> [AgentTurnEffect] {
        var effects: [AgentTurnEffect] = []
        for key in Array(self.turns.keys) {
            guard var turn = self.turns[key], turn.answeredFlat, !turn.flatSettled, !turn.followUp, turn.threadReplyCount == 0 else {
                continue
            }
            let last = max(turn.lastAnswerAt ?? turn.startedAt, turn.lastActivityAt ?? turn.startedAt)
            guard now - last >= self.timing.silence else {
                continue
            }
            turn.flatSettled = true
            self.turns[key] = turn
            effects += self.learn(botUserId: turn.botUserId, style: .flat)
        }
        return effects
    }

    /// The root was deleted: its turn ends.
    public mutating func postDeleted(channelId: String, postId: String) {
        if self.turns[channelId]?.rootPostId == postId {
            self.turns[channelId] = nil
        }
    }

    /// The WebSocket dropped: events may be missed, so turns show nothing until fresh evidence.
    public mutating func connectionLost() {
        for key in self.turns.keys {
            self.turns[key]?.needsFreshEvidence = true
        }
    }

    public func phase(channelId: String, at now: Int64) -> AgentTurnPhase? {
        return self.turns[channelId].map { self.phase(of: $0, at: now) }
    }

    public func phase(of turn: AgentTurn, at now: Int64) -> AgentTurnPhase {
        if turn.needsFreshEvidence {
            return .unknown
        }
        if let answered = turn.lastAnswerAt {
            if let last = turn.lastActivityAt, last > answered, now - last <= self.timing.active {
                return .working  // more after an interim answer
            }
            return .answered
        }
        guard let last = turn.lastActivityAt else {
            return now - turn.startedAt <= self.timing.waitGrace ? .waiting : .silent
        }
        return now - last <= self.timing.silence ? .working : .silent
    }

    /// What the person's post shows (its replies button): "replying" while the bot works, "no reply" when it went
    /// silent without a reply. Nothing for a bot that answers flat, and, for a bot whose style isn't known yet,
    /// nothing until it shows a sign of life (so bots that never answer leave no trace).
    public func footer(of turn: AgentTurn, at now: Int64) -> AgentTurnFooter? {
        let style = self.styles[turn.botUserId]
        if style == .flat || turn.answeredFlat {
            return nil
        }
        let alive = turn.lastActivityAt != nil || turn.threadReplyCount > 0
        switch self.phase(of: turn, at: now) {
        case .working:
            return .replying
        case .waiting:
            return style == .thread ? .replying : nil
        case .silent:
            return turn.threadReplyCount == 0 && !turn.followUp && (style == .thread || alive) ? .noReply : nil
        case .answered, .unknown:
            return nil
        }
    }

    private func record(kind: AgentPostKind, postId: String, at: Int64, turn: inout AgentTurn) {
        turn.needsFreshEvidence = false
        switch kind {
        case .progress:
            turn.progressPostId = postId
            turn.lastActivityAt = at
        case .transcript:
            turn.lastActivityAt = at
        case .answer:
            if turn.answeredAt == nil {
                turn.answeredAt = at
            }
            turn.lastAnswerAt = at
        }
    }

    private mutating func learn(botUserId: String, style: AgentReplyStyle) -> [AgentTurnEffect] {
        if self.styles[botUserId] == style {
            return []
        }
        self.styles[botUserId] = style
        return [.styleLearned(botUserId: botUserId, style: style)]
    }
}
