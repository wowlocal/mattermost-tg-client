import Foundation

/// The Live Activity's content (docs/relay-live-activity.md, "Review and decisions" 9 and 10): what the lock screen
/// and the Dynamic Island show for the agent's front task. It is the activity's `ContentState` (RelayLiveActivityKit
/// makes it one): Codable with short keys and integer epoch seconds, since the system decodes a push's
/// `content-state` with a default `JSONDecoder` (a `Date` there would be seconds since 2001). Every text is cut by
/// UTF-8 bytes (Cyrillic is 2 B a letter), so the whole payload stays far under ActivityKit's 4 KB.
///
/// Two privacy tiers: the generic one (the bot, the state, the step's icon, the step count, the time) is what the
/// lock screen shows by default; the details (the title, the site, the step's words, the request, the answer) show in
/// the Dynamic Island (the phone is unlocked there) and on the lock screen only with «Подробности на заблокированном
/// экране» on (`lockDetails`).
public struct RelayActivityContent: Codable, Hashable, Sendable {
    public enum State: String, Codable, Hashable, Sendable, CaseIterable {
        /// The agent works on the phone (Relay is open, or was until a moment ago).
        case working
        /// Relay went to the background and iOS suspends it: the task waits until the person comes back.
        case paused
        /// The task's page moved to the cloud browser at the hide: it goes on there.
        case inCloud = "cloud"
        /// A hand-over: the person has to do something on the page.
        case needsYou = "needs"
        /// A consequential step the bot asks the person to allow (docs/relay-browser-v2.md, 2.4).
        case confirm
        /// The turn ended (the chat's summary); the activity ends soon after.
        case done
        /// No agent task, only background tabs (a radio playing).
        case backgroundOnly = "bg"
    }

    public var state: State
    /// The Mattermost account (`AccountRecordId`'s raw value): the link opens the task in it.
    public var account: String
    /// The front task's id (`<bot>/<task>`), empty when none (background tabs only).
    public var task: String
    public var bot: String
    /// The step's icon («👆», «⏳»), «✋» while the person has the page.
    public var icon: String
    /// The steps so far (the chat's, else the device's).
    public var steps: Int
    /// Epoch seconds the front task started (the elapsed timer's start), 0 without one.
    public var started: Int
    /// Epoch seconds the timer stopped at (paused, waiting on the person, done), 0 while it runs.
    public var stopped: Int
    /// The other live tasks («и ещё 2»).
    public var more: Int
    public var backgroundTabs: Int
    public var playing: Bool
    /// "ru" or "en": the language of Relay's own words (AgentStrings) in the extension.
    public var lang: String
    /// The person's setting «Подробности на заблокированном экране».
    public var lockDetails: Bool
    /// When this content was made (epoch seconds; a later push or update with an older one is stale).
    public var updated: Int

    // The details tier.
    /// The task's title («Запись МИД · Минск»), or the background tab's name.
    public var title: String
    public var site: String
    /// The step in the chat's words («👆 Нажимаю «В корзину»»).
    public var step: String
    /// The hand-over request, the question to allow, or the answer's first line once done.
    public var message: String
    /// «✓ 9 шагов · 4 мин» once done.
    public var summary: String

    /// Byte budgets per text (UTF-8, cut on a character boundary with «…»).
    public enum Limit {
        public static let id = 128
        public static let bot = 48
        public static let icon = 16
        public static let title = 96
        public static let site = 64
        public static let step = 140
        public static let message = 240
        public static let summary = 64
        /// ActivityKit's limit for the attributes and the content state together.
        public static let payload = 4096
    }

    public init(state: State, account: String = "", task: String = "", bot: String = "", icon: String = "", steps: Int = 0, started: Int = 0, stopped: Int = 0, more: Int = 0, backgroundTabs: Int = 0, playing: Bool = false, lang: String = "ru", lockDetails: Bool = false, updated: Int = 0, title: String = "", site: String = "", step: String = "", message: String = "", summary: String = "") {
        self.state = state
        self.account = RelayActivityContent.truncate(account, bytes: Limit.id)
        self.task = RelayActivityContent.truncate(task, bytes: Limit.id)
        self.bot = RelayActivityContent.truncate(bot, bytes: Limit.bot)
        self.icon = RelayActivityContent.truncate(icon, bytes: Limit.icon)
        self.steps = max(0, steps)
        self.started = max(0, started)
        self.stopped = max(0, stopped)
        self.more = max(0, more)
        self.backgroundTabs = max(0, backgroundTabs)
        self.playing = playing
        self.lang = lang == "en" ? "en" : "ru"
        self.lockDetails = lockDetails
        self.updated = max(0, updated)
        self.title = RelayActivityContent.truncate(title, bytes: Limit.title)
        self.site = RelayActivityContent.truncate(site, bytes: Limit.site)
        self.step = RelayActivityContent.truncate(step, bytes: Limit.step)
        self.message = RelayActivityContent.truncate(message, bytes: Limit.message)
        self.summary = RelayActivityContent.truncate(summary, bytes: Limit.summary)
    }

    // MARK: Codable (short keys; every key optional on decode, so a server payload may leave fields out)

    enum CodingKeys: String, CodingKey {
        case state = "s"
        case account = "a"
        case task = "t"
        case bot = "b"
        case icon = "i"
        case steps = "n"
        case started = "st"
        case stopped = "sp"
        case more = "m"
        case backgroundTabs = "bg"
        case playing = "pl"
        case lang = "l"
        case lockDetails = "ld"
        case updated = "u"
        case title = "ti"
        case site = "si"
        case step = "x"
        case message = "ms"
        case summary = "su"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decodeIfPresent(String.self, forKey: .state) ?? State.working.rawValue
        self.init(
            state: State(rawValue: raw) ?? .working,
            account: try c.decodeIfPresent(String.self, forKey: .account) ?? "",
            task: try c.decodeIfPresent(String.self, forKey: .task) ?? "",
            bot: try c.decodeIfPresent(String.self, forKey: .bot) ?? "",
            icon: try c.decodeIfPresent(String.self, forKey: .icon) ?? "",
            steps: try c.decodeIfPresent(Int.self, forKey: .steps) ?? 0,
            started: try c.decodeIfPresent(Int.self, forKey: .started) ?? 0,
            stopped: try c.decodeIfPresent(Int.self, forKey: .stopped) ?? 0,
            more: try c.decodeIfPresent(Int.self, forKey: .more) ?? 0,
            backgroundTabs: try c.decodeIfPresent(Int.self, forKey: .backgroundTabs) ?? 0,
            playing: try c.decodeIfPresent(Bool.self, forKey: .playing) ?? false,
            lang: try c.decodeIfPresent(String.self, forKey: .lang) ?? "ru",
            lockDetails: try c.decodeIfPresent(Bool.self, forKey: .lockDetails) ?? false,
            updated: try c.decodeIfPresent(Int.self, forKey: .updated) ?? 0,
            title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
            site: try c.decodeIfPresent(String.self, forKey: .site) ?? "",
            step: try c.decodeIfPresent(String.self, forKey: .step) ?? "",
            message: try c.decodeIfPresent(String.self, forKey: .message) ?? "",
            summary: try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(self.state.rawValue, forKey: .state)
        try c.encode(self.account, forKey: .account)
        try c.encode(self.task, forKey: .task)
        try c.encode(self.bot, forKey: .bot)
        try c.encode(self.icon, forKey: .icon)
        try c.encode(self.steps, forKey: .steps)
        try c.encode(self.started, forKey: .started)
        try c.encode(self.stopped, forKey: .stopped)
        try c.encode(self.more, forKey: .more)
        try c.encode(self.backgroundTabs, forKey: .backgroundTabs)
        try c.encode(self.playing, forKey: .playing)
        try c.encode(self.lang, forKey: .lang)
        try c.encode(self.lockDetails, forKey: .lockDetails)
        try c.encode(self.updated, forKey: .updated)
        try c.encode(self.title, forKey: .title)
        try c.encode(self.site, forKey: .site)
        try c.encode(self.step, forKey: .step)
        try c.encode(self.message, forKey: .message)
        try c.encode(self.summary, forKey: .summary)
    }

    // MARK: Texts

    /// Cuts `text` to at most `bytes` UTF-8 bytes on a character boundary, ending in «…» when it was cut.
    public static func truncate(_ text: String, bytes: Int) -> String {
        if text.utf8.count <= bytes {
            return text
        }
        let ellipsis = "…"
        let budget = bytes - ellipsis.utf8.count
        guard budget > 0 else {
            return ""
        }
        var used = 0
        var result = ""
        for character in text {
            let size = String(character).utf8.count
            if used + size > budget {
                break
            }
            used += size
            result.append(character)
        }
        return result.trimmingCharacters(in: .whitespaces) + ellipsis
    }

    /// The first non-empty line of a text (the answer's).
    public static func firstLine(_ text: String) -> String {
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
    }

    public var strings: AgentStrings {
        return AgentStrings(self.lang == "en" ? .en : .ru)
    }

    /// The bot's initial for the avatar; «▶» with only background tabs.
    public var avatarLetter: String {
        if self.state == .backgroundOnly {
            return "▶"
        }
        return self.bot.first.map { String($0).uppercased() } ?? "•"
    }

    /// Whether the details tier shows: always in the Dynamic Island; on the lock screen with the setting on.
    public func showsDetails(lockScreen: Bool) -> Bool {
        return !lockScreen || self.lockDetails
    }

    /// The timer runs (working, in the cloud).
    public var timerRuns: Bool {
        return self.started > 0 && self.stopped == 0 && (self.state == .working || self.state == .inCloud)
    }

    /// The trailing glyph of the compact island: «✋» needs you, «?» confirm, «✓» done, «▶2» background tabs, else
    /// the step's icon.
    public var compactTrailing: String {
        switch self.state {
        case .needsYou:
            return "✋"
        case .confirm:
            return "?"
        case .done:
            return "✓"
        case .paused:
            return "⏸"
        case .inCloud:
            return "☁"
        case .backgroundOnly:
            return "▶\(self.backgroundTabs)"
        case .working:
            if self.backgroundTabs > 0 && self.icon.isEmpty {
                return "▶\(self.backgroundTabs)"
            }
            return self.icon.isEmpty ? "⚙️" : self.icon
        }
    }

    /// The minimal presentation's glyph (another app's activity shares the island).
    public var minimal: String {
        switch self.state {
        case .needsYou:
            return "✋"
        case .confirm:
            return "?"
        case .done:
            return "✓"
        case .backgroundOnly:
            return "▶"
        default:
            return self.avatarLetter
        }
    }

    /// The first line: the generic one, or with details the step / the request's heading.
    public func headline(details: Bool) -> String {
        let s = self.strings
        switch self.state {
        case .working:
            if details, !self.step.isEmpty {
                return self.step
            }
            return s.activityWorking(self.bot)
        case .paused:
            return s.activityPaused(self.bot)
        case .inCloud:
            return s.activityInCloud(self.bot)
        case .needsYou:
            if details {
                let name = !self.title.isEmpty ? self.title : self.site
                return name.isEmpty ? s.needsYou : "\(s.needsYou) · \(name)"
            }
            return s.activityNeedsYou(self.bot)
        case .confirm:
            return details ? s.activityAsks(self.bot, site: self.site) : s.activityAsks(self.bot)
        case .done:
            return self.summary.isEmpty ? "✓ \(s.done)" : self.summary
        case .backgroundOnly:
            if details, !self.title.isEmpty {
                return self.playing ? "\(self.title) · \(s.activityPlaying)" : self.title
            }
            return s.backgroundTabsCount(self.backgroundTabs)
        }
    }

    /// The second line: «Виталик · DNS · корзина», the request, the question, the answer; generic: the step count.
    public func detail(details: Bool) -> String {
        let s = self.strings
        switch self.state {
        case .working, .paused, .inCloud:
            let place = self.title.isEmpty ? self.site : self.title
            if details, !place.isEmpty {
                return self.bot.isEmpty ? place : "\(self.bot) · \(place)"
            }
            return self.steps > 0 ? s.activitySteps(self.steps) : ""
        case .needsYou:
            return details && !self.message.isEmpty ? self.message : s.activityOpenRelay
        case .confirm:
            return details && !self.message.isEmpty ? self.message : s.activityOpenRelay
        case .done:
            return details ? self.message : self.bot
        case .backgroundOnly:
            return ""
        }
    }

    /// «и ещё 2», empty when it is the only task.
    public var moreText: String {
        return self.more > 0 ? self.strings.activityMore(self.more) : ""
    }

    /// Whether the person's tap is what the activity waits for (orange or purple, the «Открыть» button).
    public var wantsPerson: Bool {
        return self.state == .needsYou || self.state == .confirm
    }

    /// One line for the DEBUG state and the tests: "needs: Виталику нужны вы — Откройте Relay (+1)".
    public func debugText(lockScreen: Bool) -> String {
        let details = self.showsDetails(lockScreen: lockScreen)
        var text = "\(self.state.rawValue): \(self.headline(details: details))"
        let second = self.detail(details: details)
        if !second.isEmpty {
            text += " — \(second)"
        }
        if self.more > 0 {
            text += " (+\(self.more))"
        }
        return text
    }

    /// The link a tap opens: `relay://agent?account=…&task=…`.
    public var url: URL? {
        return RelayActivityLink(account: self.account, task: self.task).url
    }
}

/// `relay://agent?account=<id>&task=<bot>/<task>`: the activity's tap opens the task (or the overview without one).
public struct RelayActivityLink: Hashable, Sendable {
    public static let scheme = "relay"
    public static let host = "agent"

    public var account: String
    public var task: String

    public init(account: String, task: String) {
        self.account = account
        self.task = task
    }

    public var url: URL? {
        var components = URLComponents()
        components.scheme = RelayActivityLink.scheme
        components.host = RelayActivityLink.host
        var items: [URLQueryItem] = []
        if !self.account.isEmpty {
            items.append(URLQueryItem(name: "account", value: self.account))
        }
        if !self.task.isEmpty {
            items.append(URLQueryItem(name: "task", value: self.task))
        }
        components.queryItems = items.isEmpty ? nil : items
        return components.url
    }

    /// The link's parts, nil for any other URL.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == RelayActivityLink.scheme, url.host?.lowercased() == RelayActivityLink.host else {
            return nil
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        self.account = items.first { $0.name == "account" }?.value ?? ""
        self.task = items.first { $0.name == "task" }?.value ?? ""
    }
}
