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
        if kind == .done && self.strip != .done {
            self.stripDoneAt = now
        }
        self.strip = kind
    }

    public mutating func noteTyping(_ typing: Bool) {
        self.typing = typing
    }

    public mutating func noteProgress(now: Date) {
        self.lastProgressAt = now
    }

    public mutating func noteAnswer(now: Date) {
        self.lastAnswerAt = now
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
        // The answer stopped streaming: done, once.
        if let answer = self.lastAnswerAt {
            let elapsed = now.timeIntervalSince(answer)
            if elapsed >= RelayOtterMoodState.speakingWindow && elapsed < RelayOtterMoodState.speakingWindow + RelayOtterMoodState.doneDuration {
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
            candidates.append(answer.addingTimeInterval(RelayOtterMoodState.speakingWindow + RelayOtterMoodState.doneDuration))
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
