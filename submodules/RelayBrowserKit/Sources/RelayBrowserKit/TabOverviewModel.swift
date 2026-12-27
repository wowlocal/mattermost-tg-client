import Foundation

/// The tab overview (docs/relay-browser-v2.md, 3.1): one grid of every page the person has, in three groups — the
/// agents' live pages («Задачи агента»), the apps' background tabs («Фоновые») and the person's own minimized browsers
/// («Ваши»). Pure: the app gathers the inputs (the session's tasks, the background pool, the minimized container), the
/// view draws the sections, their cards and the footer.
public struct TabOverviewModel: Hashable, Sendable {
    public enum Group: String, Hashable, Sendable {
        case agent
        case background
        case yours
    }

    /// The card's outline: the page the overview was opened from, an agent's page waiting on the person, another
    /// agent's page, or none.
    public enum Accent: String, Hashable, Sendable {
        case current
        case needsYou
        case agent
        case none
    }

    /// The badge's colour: orange for the person, purple for an agent, dark for a background tab.
    public enum BadgeStyle: String, Hashable, Sendable {
        case needsYou
        case agent
        case background
    }

    /// A background tab and when it was opened («DHL · 30 мин»).
    public struct BackgroundEntry: Hashable, Sendable {
        public var tab: StartPageModel.BackgroundTab
        public var since: Date

        public init(tab: StartPageModel.BackgroundTab, since: Date) {
            self.tab = tab
            self.since = since
        }
    }

    /// One of the person's own browsers (minimized, or the one the overview was opened from).
    public struct OwnTab: Hashable, Sendable {
        public var id: String
        public var title: String
        public var url: String
        public var current: Bool

        public init(id: String, title: String, url: String, current: Bool = false) {
            self.id = id
            self.title = title
            self.url = url
            self.current = current
        }
    }

    public struct Card: Hashable, Sendable {
        public var id: String
        public var group: Group
        /// The footer's host ("dns-shop.ru"); the card's name when there is none.
        public var site: String
        /// What the card's footer reads: a tab of the person's by its page's title («Видеокарты RTX 5070 — DNS»,
        /// «Новая вкладка»; pipeline BROW-019: it read the host), an agent's or a background tab by its site.
        public var title: String = ""
        /// The favicon tile's letter and colour index.
        public var letter: String
        public var colorIndex: Int
        /// The badge over the picture: its glyph ("✋", "●", "▶", "⏸" or none) and words; empty words: no badge.
        public var badgeIcon: String
        public var badge: String
        public var badgeStyle: BadgeStyle
        public var accent: Accent
        /// An agent's page in the cloud browser (☁), else on the phone; nil for pages that are not an agent's.
        public var inCloud: Bool?
        /// A background tab that can play or pause.
        public var playable: Bool
        public var playing: Bool

        /// A card whose footer reads its site.
        static func titled(id: String, group: Group, site: String, letter: String, colorIndex: Int, badgeIcon: String, badge: String, badgeStyle: BadgeStyle, accent: Accent, inCloud: Bool?, playable: Bool, playing: Bool) -> Card {
            var card = Card(id: id, group: group, site: site, letter: letter, colorIndex: colorIndex, badgeIcon: badgeIcon, badge: badge, badgeStyle: badgeStyle, accent: accent, inCloud: inCloud, playable: playable, playing: playing)
            card.title = site
            return card
        }

        /// "✋ Нужны вы", for the DEBUG state and VoiceOver.
        public var badgeLine: String {
            return self.badgeIcon.isEmpty ? self.badge : "\(self.badgeIcon) \(self.badge)"
        }
    }

    public struct Section: Hashable, Sendable {
        public var group: Group
        /// «Задачи агента · 2» (the view sets it in capitals).
        public var title: String
        /// «Стоп» on the agents' group: every agent task stops.
        public var stop: String?
        public var cards: [Card]
    }

    public var agent: [StartPageModel.LiveTask]
    /// The task whose page the overview was opened from, if any (its card is outlined in blue).
    public var currentAgent: String?
    public var background: [BackgroundEntry]
    public var yours: [OwnTab]

    public init(agent: [StartPageModel.LiveTask], currentAgent: String? = nil, background: [BackgroundEntry], yours: [OwnTab]) {
        self.agent = agent
        self.currentAgent = currentAgent
        self.background = background
        self.yours = yours
    }

    public var isEmpty: Bool {
        return self.agent.isEmpty && self.background.isEmpty && self.yours.isEmpty
    }

    /// The colours a favicon tile picks from (the view holds the palette).
    public static let colorCount = 8

    // MARK: Ordering

    /// The agents' pages: the ones waiting on the person first, then those working, the person's, the idle ones; in
    /// the order the session lists them otherwise.
    public var orderedAgent: [StartPageModel.LiveTask] {
        func rank(_ state: StartPageModel.LiveTask.State) -> Int {
            switch state {
            case .needsYou:
                return 0
            case .working:
                return 1
            case .personHasPage:
                return 2
            case .waiting:
                return 3
            }
        }
        return self.agent.enumerated().sorted { lhs, rhs in
            let l = rank(lhs.element.state)
            let r = rank(rhs.element.state)
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// The background tabs: one that needs the person first, then the pool's order.
    public var orderedBackground: [BackgroundEntry] {
        return self.background.filter { $0.tab.state == .needsYou } + self.background.filter { $0.tab.state != .needsYou }
    }

    // MARK: What the view draws

    public func sections(_ strings: AgentStrings, now: Date = Date()) -> [Section] {
        var sections: [Section] = []
        let agent = self.orderedAgent
        if !agent.isEmpty {
            sections.append(Section(group: .agent, title: "\(strings.overviewAgentTasks) · \(agent.count)", stop: strings.stop, cards: agent.map { self.card($0, strings) }))
        }
        let background = self.orderedBackground
        if !background.isEmpty {
            sections.append(Section(group: .background, title: "\(strings.overviewBackground) · \(background.count)", stop: nil, cards: background.map { self.card($0, strings, now: now) }))
        }
        if !self.yours.isEmpty {
            sections.append(Section(group: .yours, title: "\(strings.overviewYours) · \(self.yours.count)", stop: nil, cards: self.yours.map { self.card($0) }))
        }
        return sections
    }

    /// «Виталик · 2 · фон · 2»: each bot with its live pages (in the grid's order), then the background tabs; the
    /// person's own pages count when there is nothing else.
    public func footer(_ strings: AgentStrings) -> String {
        var bots: [(String, Int)] = []
        for task in self.orderedAgent {
            let name = task.bot.isEmpty ? "?" : task.bot
            if let index = bots.firstIndex(where: { $0.0 == name }) {
                bots[index].1 += 1
            } else {
                bots.append((name, 1))
            }
        }
        var parts = bots.map { "\($0.0) · \($0.1)" }
        if !self.background.isEmpty {
            parts.append("\(strings.overviewBackgroundShort) · \(self.background.count)")
        }
        if parts.isEmpty, !self.yours.isEmpty {
            parts.append(strings.tabsCount(self.yours.count))
        }
        guard !parts.isEmpty else {
            return strings.noTabs
        }
        // «Фон · 1» when the background tabs come first (QA B19: the footer began with a lowercase «фон»); a bot's
        // name stays as written.
        if bots.isEmpty, let first = parts.first {
            parts[0] = first.prefix(1).uppercased() + first.dropFirst()
        }
        return parts.joined(separator: " · ")
    }

    private static func tile(_ site: String, _ fallback: String) -> (String, Int) {
        let model = StartPageModel.Site(url: site.isEmpty ? fallback : (site.contains("://") ? site : "https://\(site)/"), title: "")
        let name = site.isEmpty ? fallback : site
        let letter = name.first.map { String($0).uppercased() } ?? "•"
        return (letter, model.colorIndex(count: TabOverviewModel.colorCount))
    }

    private func card(_ task: StartPageModel.LiveTask, _ strings: AgentStrings) -> Card {
        let icon: String
        let badge: String
        let style: BadgeStyle
        switch task.state {
        case .needsYou:
            (icon, badge, style) = ("✋", strings.needsYou, .needsYou)
        case .working:
            (icon, badge, style) = ("●", strings.botState(task.bot, strings.stateWorking), .agent)
        case .personHasPage:
            (icon, badge, style) = ("", strings.youHaveThePage, .agent)
        case .waiting:
            (icon, badge, style) = ("", strings.botState(task.bot, strings.stateWaiting), .agent)
        }
        let accent: Accent = task.id == self.currentAgent ? .current : (task.state == .needsYou ? .needsYou : .agent)
        let (letter, color) = TabOverviewModel.tile(task.site, task.title.isEmpty ? task.bot : task.title)
        return Card.titled(id: task.id, group: .agent, site: task.site.isEmpty ? (task.title.isEmpty ? task.bot : task.title) : task.site, letter: letter, colorIndex: color, badgeIcon: icon, badge: badge, badgeStyle: style, accent: accent, inCloud: task.inCloud, playable: false, playing: false)
    }

    private func card(_ entry: BackgroundEntry, _ strings: AgentStrings, now: Date) -> Card {
        let tab = entry.tab
        // The tab's own label when it names something other than its site («DHL»), else the app's name.
        let label = tab.label.trimmingCharacters(in: .whitespaces)
        let name = !label.isEmpty && label != tab.site ? label : (tab.app.isEmpty ? tab.site : tab.app)
        let icon: String
        let badge: String
        var style = BadgeStyle.background
        switch tab.state {
        case .playing:
            (icon, badge) = ("▶", name)
        case .paused:
            (icon, badge) = ("⏸", name)
        case .needsYou:
            (icon, badge) = ("✋", "\(strings.needsYou) · \(name)")
            style = .needsYou
        case .opening:
            (icon, badge) = ("", "\(name) · \(strings.opening)")
        case .keeping:
            (icon, badge) = ("", "\(name) · \(strings.ageShort(now.timeIntervalSince(entry.since)))")
        }
        let (letter, color) = TabOverviewModel.tile(tab.site, name)
        return Card.titled(id: tab.id, group: .background, site: tab.site.isEmpty ? name : tab.site, letter: letter, colorIndex: color, badgeIcon: icon, badge: badge, badgeStyle: style, accent: tab.state == .needsYou ? .needsYou : .none, inCloud: nil, playable: tab.state == .playing || tab.state == .paused, playing: tab.state == .playing)
    }

    private func card(_ tab: OwnTab) -> Card {
        let site = AgentStepPhrase.siteOf(tab.url)
        let (letter, color) = TabOverviewModel.tile(site, tab.title)
        var card = Card(id: tab.id, group: .yours, site: site.isEmpty ? tab.title : site, letter: letter, colorIndex: color, badgeIcon: "", badge: "", badgeStyle: .background, accent: tab.current ? .current : .none, inCloud: nil, playable: false, playing: false)
        card.title = tab.title.isEmpty ? card.site : tab.title
        return card
    }

    /// One line per section for the DEBUG state: "agent: zapis.mfa.gov.by [✋ Нужны вы] (current), …".
    public func debugLines(_ strings: AgentStrings, now: Date = Date()) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for section in self.sections(strings, now: now) {
            out[section.group.rawValue] = section.cards.map { card in
                var line = card.site
                if !card.badge.isEmpty {
                    line += " [\(card.badgeLine)]"
                }
                if card.inCloud == true {
                    line += " ☁"
                }
                if card.accent == .current {
                    line += " (current)"
                }
                return line
            }
        }
        return out
    }
}
