import Foundation

/// What the floating otter shows (docs/relay-otter.md, decision 6): the agent's state as agent control already tracks
/// it (the status strip's model), the agent bot typing in its DM, and its answer streaming in (Hermes streams by
/// editing the answer post). Pure: the app feeds the inputs as they arrive and asks for the mood at a time.
public enum RelayOtterMood: String, CaseIterable, Sendable {
    case idle
    case thinking
    case speaking
    case needsYou
    case done
}

public struct RelayOtterMoodState: Equatable, Sendable {
    /// The status strip's kind now (nil: no strip).
    public private(set) var strip: RelayAgentStrip.Kind?
    /// When the strip turned `done` («✓ Готово»).
    public private(set) var stripDoneAt: Date?
    /// The agent bot is typing in its DM.
    public private(set) var typing = false
    /// The last progress post (or its edit) of the agent.
    public private(set) var lastProgressAt: Date?
    /// The last answer post (or its edit) of the agent: what it says streams in.
    public private(set) var lastAnswerAt: Date?
    /// Debug remote only: the drawn mood is pinned (screenshots of each state).
    public var forced: RelayOtterMood?
    /// The answer of the run going on (or just ended) that has not had its «done» yet (rc-3 OTTE-013: a real Hermes turn
    /// keeps working after its answer — progress, typing, the strip — so the 2.4 s after the answer passed under
    /// «thinking» and the turn ended without the ✓).
    public private(set) var pendingAnswerAt: Date?
    /// When the strip stopped working / needing the person, and when the bot stopped typing.
    public private(set) var stripEndedAt: Date?
    public private(set) var typingEndedAt: Date?

    /// An answer edited within this long is being spoken.
    public static let speakingWindow: TimeInterval = 2.5
    /// A progress post keeps the otter thinking this long (Hermes edits it every few seconds while it works).
    public static let progressWindow: TimeInterval = 6.0
    /// The happy bounce and its ✓ after a streamed answer.
    public static let doneDuration: TimeInterval = 2.4
    /// After an agent task: as long as the strip's own «✓ Готово» (the two say the same thing at the same time).
    public static let stripDoneDuration: TimeInterval = RelayAgentStrip.doneLinger

    public init() {
    }

    public mutating func noteStrip(_ kind: RelayAgentStrip.Kind?, now: Date) {
        let busy = kind == .working || kind == .needsYou
        if busy {
            self.noteActivityStarts(now: now)
        }
        if kind == .done && self.strip != .done {
            self.stripDoneAt = now
        }
        if (self.strip == .working || self.strip == .needsYou) && !busy {
            self.stripEndedAt = now
        }
        self.strip = kind
    }

    /// `now` nil: the typing state alone (no run boundaries; tests of the plain priority).
    public mutating func noteTyping(_ typing: Bool, now: Date? = nil) {
        if let now {
            if typing {
                self.noteActivityStarts(now: now)
            } else if self.typing {
                self.typingEndedAt = now
            }
        }
        self.typing = typing
    }

    public mutating func noteProgress(now: Date) {
        self.noteActivityStarts(now: now)
        self.lastProgressAt = now
    }

    public mutating func noteAnswer(now: Date) {
        self.noteActivityStarts(now: now)
        self.lastAnswerAt = now
        self.pendingAnswerAt = now
    }

    /// Work comes in after the last run had ended: an answer of that run is not this run's (its «done» was then, or
    /// was due then), so this run ends with a ✓ only if it answers too.
    private mutating func noteActivityStarts(now: Date) {
        if self.pendingAnswerAt != nil, !self.busy(now: now), let end = self.activityEnd(), end <= now {
            self.pendingAnswerAt = nil
        }
    }

    private func busy(now: Date) -> Bool {
        return self.within(self.lastAnswerAt, RelayOtterMoodState.speakingWindow, now: now) || self.thinking(now: now) || self.strip == .needsYou
    }

    /// When the last run's signs of work end: the answer's speaking window, the progress window, the strip, typing.
    private func activityEnd() -> Date? {
        var ends: [Date] = []
        if let answer = self.lastAnswerAt {
            ends.append(answer.addingTimeInterval(RelayOtterMoodState.speakingWindow))
        }
        if let progress = self.lastProgressAt {
            ends.append(progress.addingTimeInterval(RelayOtterMoodState.progressWindow))
        }
        if let strip = self.stripEndedAt {
            ends.append(strip)
        }
        if let typing = self.typingEndedAt {
            ends.append(typing)
        }
        return ends.max()
    }

    private func within(_ date: Date?, _ window: TimeInterval, now: Date) -> Bool {
        guard let date else {
            return false
        }
        let elapsed = now.timeIntervalSince(date)
        return elapsed >= 0.0 && elapsed < window
    }

    private func thinking(now: Date) -> Bool {
        return self.strip == .working || self.typing || self.within(self.lastProgressAt, RelayOtterMoodState.progressWindow, now: now)
    }

    /// needsYou > speaking > thinking > done > idle.
    public func mood(now: Date) -> RelayOtterMood {
        if let forced = self.forced {
            return forced
        }
        if self.strip == .needsYou {
            return .needsYou
        }
        if self.within(self.lastAnswerAt, RelayOtterMoodState.speakingWindow, now: now) {
            return .speaking
        }
        if self.thinking(now: now) {
            return .thinking
        }
        if self.within(self.stripDoneAt, RelayOtterMoodState.stripDoneDuration, now: now) {
            return .done
        }
        // The run that answered has ended (the answer stopped streaming and nothing else is going on): done, once.
        if self.pendingAnswerAt != nil, let end = self.activityEnd() {
            let elapsed = now.timeIntervalSince(end)
            if elapsed >= 0.0 && elapsed < RelayOtterMoodState.doneDuration {
                return .done
            }
        }
        return .idle
    }

    /// When the mood changes by itself (a window ends); nil when nothing timed is pending.
    public func nextChange(now: Date) -> Date? {
        var candidates: [Date] = []
        if let answer = self.lastAnswerAt {
            candidates.append(answer.addingTimeInterval(RelayOtterMoodState.speakingWindow))
        }
        if self.pendingAnswerAt != nil, let end = self.activityEnd() {
            candidates.append(end)
            candidates.append(end.addingTimeInterval(RelayOtterMoodState.doneDuration))
        }
        if let progress = self.lastProgressAt {
            candidates.append(progress.addingTimeInterval(RelayOtterMoodState.progressWindow))
        }
        if let done = self.stripDoneAt {
            candidates.append(done.addingTimeInterval(RelayOtterMoodState.stripDoneDuration))
        }
        return candidates.filter { $0 > now }.min()
    }

    /// What VoiceOver and the debug state say for a mood.
    public static func label(_ mood: RelayOtterMood, ru: Bool) -> String {
        switch mood {
        case .idle:
            return ru ? "ассистент" : "assistant"
        case .thinking:
            return ru ? "думает" : "thinking"
        case .speaking:
            return ru ? "отвечает" : "answering"
        case .needsYou:
            return ru ? "нужны вы" : "needs you"
        case .done:
            return ru ? "готово" : "done"
        }
    }
}
