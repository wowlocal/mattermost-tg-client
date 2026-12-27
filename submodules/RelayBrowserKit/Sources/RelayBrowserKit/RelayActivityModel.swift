import Foundation

/// What the Live Activity shows (docs/relay-live-activity.md, "Review and decisions" 4): built from every live agent
/// task of the account (the watched one too, unlike the in-app island), the chat's progress feed (the step's words,
/// the step count, the done summary and answer) and the background tabs. Pure; the app gathers the inputs.
public enum RelayActivityModel {
    /// One agent task as the app sees it.
    public struct Task: Hashable, Sendable {
        public enum Phase: String, Hashable, Sendable {
            case working
            /// Between commands (the bot thinks); still a working task for the activity.
            case waiting
            /// The person took the page over.
            case personHasPage
            /// A hand-over: the person has to act on the page.
            case needsYou
            /// A hand-over that asks to allow a consequential step (2.4).
            case confirm
        }

        /// What the chat says once the turn ended (its `relay_progress` is no longer running).
        public struct Finished: Hashable, Sendable {
            /// «✓ 9 шагов · 4 мин».
            public var summary: String
            /// The bot's answer (its first line is shown).
            public var answer: String
            public var failed: Bool
            public var at: Date

            public init(summary: String, answer: String, failed: Bool = false, at: Date) {
                self.summary = summary
                self.answer = answer
                self.failed = failed
                self.at = at
            }
        }

        public var id: String
        public var bot: String
        public var title: String
        public var site: String
        public var phase: Phase
        /// The page went to the cloud browser when Relay was hidden (or the cloud holds the task).
        public var inCloud: Bool
        /// Relay is in the background and the task did not go to the cloud: iOS has suspended it.
        public var paused: Bool
        /// The step's icon («👆»).
        public var icon: String
        /// The step in the chat's words («👆 Нажимаю «В корзину»»).
        public var step: String
        /// The hand-over's request, or the question to allow.
        public var message: String
        public var started: Date
        /// When the current state began (the request came, Relay was hidden): the timer stops there.
        public var stateSince: Date?
        public var steps: Int
        /// When the task last did something (the front among equals is the most recent).
        public var lastActivity: Date
        /// Set when the chat says the turn ended and the task does nothing more (no command, no hand-over).
        public var finished: Finished?

        public init(id: String, bot: String, title: String = "", site: String = "", phase: Phase = .working, inCloud: Bool = false, paused: Bool = false, icon: String = "", step: String = "", message: String = "", started: Date, stateSince: Date? = nil, steps: Int = 0, lastActivity: Date? = nil, finished: Finished? = nil) {
            self.id = id
            self.bot = bot
            self.title = title
            self.site = site
            self.phase = phase
            self.inCloud = inCloud
            self.paused = paused
            self.icon = icon
            self.step = step
            self.message = message
            self.started = started
            self.stateSince = stateSince
            self.steps = steps
            self.lastActivity = lastActivity ?? started
            self.finished = finished
        }

        /// The person is wanted (a request or a question), whatever else.
        public var wantsPerson: Bool {
            return self.finished == nil && (self.phase == .needsYou || self.phase == .confirm)
        }
    }

    /// The app's background tabs (docs/relay-background-tabs.md).
    public struct Background: Hashable, Sendable {
        public var count: Int
        public var playing: Bool
        /// The front tab's name («Roveband»).
        public var label: String

        public init(count: Int = 0, playing: Bool = false, label: String = "") {
            self.count = count
            self.playing = playing
            self.label = label
        }
    }

    public struct Input: Hashable, Sendable {
        public var account: String
        public var tasks: [Task]
        public var background: Background
        public var language: AgentLanguage
        public var lockDetails: Bool
        public var now: Date

        public init(account: String, tasks: [Task], background: Background = Background(), language: AgentLanguage = .ru, lockDetails: Bool = false, now: Date = Date()) {
            self.account = account
            self.tasks = tasks
            self.background = background
            self.language = language
            self.lockDetails = lockDetails
            self.now = now
        }
    }

    /// The task the activity speaks for: the oldest request or question waiting on the person, else the task that
    /// worked most recently, else the most recently finished one.
    public static func front(_ tasks: [Task]) -> Task? {
        let live = tasks.filter { $0.finished == nil }
        if let wanted = live.filter({ $0.wantsPerson }).min(by: { ($0.stateSince ?? $0.lastActivity) < ($1.stateSince ?? $1.lastActivity) }) {
            return wanted
        }
        if let latest = live.max(by: { $0.lastActivity < $1.lastActivity }) {
            return latest
        }
        return tasks.max { ($0.finished?.at ?? .distantPast) < ($1.finished?.at ?? .distantPast) }
    }

    /// The activity's content; nil when there is nothing to show (no task, no background tab): the activity ends.
    public static func content(_ input: Input) -> RelayActivityContent? {
        let now = Int(input.now.timeIntervalSince1970)
        let lang = input.language.rawValue
        let background = input.background
        guard let front = self.front(input.tasks) else {
            guard background.count > 0 else {
                return nil
            }
            return RelayActivityContent(state: .backgroundOnly, account: input.account, backgroundTabs: background.count, playing: background.playing, lang: lang, lockDetails: input.lockDetails, updated: now, title: background.label)
        }
        let live = input.tasks.filter { $0.finished == nil }
        let more = max(0, live.count - (front.finished == nil ? 1 : 0))
        let started = Int(front.started.timeIntervalSince1970)
        let since = Int((front.stateSince ?? input.now).timeIntervalSince1970)
        var content = RelayActivityContent(state: .working, account: input.account, task: front.id, bot: front.bot, icon: front.icon, steps: front.steps, started: started, stopped: 0, more: more, backgroundTabs: background.count, playing: background.playing, lang: lang, lockDetails: input.lockDetails, updated: now, title: front.title, site: front.site, step: front.step)
        if let finished = front.finished {
            content.state = .done
            content.icon = finished.failed ? "⚠️" : "✓"
            content.stopped = max(started, Int(finished.at.timeIntervalSince1970))
            content.summary = RelayActivityContent.truncate(finished.summary, bytes: RelayActivityContent.Limit.summary)
            content.message = RelayActivityContent.truncate(RelayActivityContent.firstLine(finished.answer), bytes: RelayActivityContent.Limit.message)
            content.step = ""
            return content
        }
        let strings = AgentStrings(input.language)
        switch front.phase {
        case .needsYou:
            content.state = .needsYou
            content.icon = "✋"
            content.stopped = since
            content.message = RelayActivityContent.truncate(front.message, bytes: RelayActivityContent.Limit.message)
        case .confirm:
            content.state = .confirm
            content.icon = "?"
            content.stopped = since
            content.message = RelayActivityContent.truncate(front.message, bytes: RelayActivityContent.Limit.message)
        case .working, .waiting, .personHasPage:
            if front.inCloud {
                content.state = .inCloud
                content.icon = "☁️"
            } else if front.paused {
                content.state = .paused
                content.stopped = since
            } else if front.phase == .personHasPage {
                content.icon = "✋"
                content.step = "✋ " + strings.youHaveThePage
                content.stopped = since
            }
        }
        return content
    }

    /// How the activity moves from one content to the next: a transition (another state or front task) goes out at
    /// once; a change within a state is coalesced (at most one update per `coalesce`, 2 s).
    public static let coalesce: TimeInterval = 2.0

    public static func isTransition(from old: RelayActivityContent?, to new: RelayActivityContent?) -> Bool {
        guard let old, let new else {
            return (old == nil) != (new == nil)
        }
        return old.state != new.state || old.task != new.task || old.account != new.account
    }

    /// Whether two contents differ in anything the person sees (`updated` aside).
    public static func differs(_ a: RelayActivityContent?, _ b: RelayActivityContent?) -> Bool {
        guard var a, var b else {
            return (a == nil) != (b == nil)
        }
        a.updated = 0
        b.updated = 0
        return a != b
    }

    /// When a task's state is stale: only while updates are expected (working, in the cloud); a request, a question,
    /// a pause or done can wait for the person as long as it takes.
    public static func staleDate(_ content: RelayActivityContent, now: Date) -> Date? {
        switch content.state {
        case .working:
            return now.addingTimeInterval(10 * 60)
        default:
            return nil
        }
    }
}
