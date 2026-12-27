import Foundation

/// The browser's start page (docs/relay-browser-v2.md, 1.7; «Relay-хаб» in Phase 3): what Relay knows instead of
/// `about:blank` and a keyboard. Pure: the app gathers the inputs, the view draws the sections.
public struct StartPageModel: Hashable, Sendable {
    /// An agent's page that is live now.
    public struct LiveTask: Hashable, Sendable {
        public enum State: String, Hashable, Sendable {
            case needsYou
            case personHasPage
            case working
            case waiting
        }

        /// The session's task id (what «Открыть» watches).
        public var id: String
        public var bot: String
        /// The task's title ("Запись МИД · Минск"), empty when it has none.
        public var title: String
        public var site: String
        public var state: State
        /// The current step, or the hand-over message while it needs the person.
        public var line: String
        public var inCloud: Bool

        public init(id: String, bot: String, title: String, site: String, state: State, line: String, inCloud: Bool = false) {
            self.id = id
            self.bot = bot
            self.title = title
            self.site = site
            self.state = state
            self.line = line
            self.inCloud = inCloud
        }
    }

    /// A bot app's page kept alive in the background (docs/relay-background-tabs.md).
    public struct BackgroundTab: Hashable, Sendable {
        public enum State: String, Hashable, Sendable {
            case playing
            case paused
            case needsYou
            case opening
            case keeping
        }

        public var id: String
        public var app: String
        public var label: String
        public var site: String
        public var state: State

        public init(id: String, app: String, label: String, site: String, state: State) {
            self.id = id
            self.app = app
            self.label = label
            self.site = site
            self.state = state
        }
    }

    public struct Site: Hashable, Sendable {
        public var url: String
        public var title: String
        public var host: String

        public init(url: String, title: String) {
            self.url = url
            self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            self.host = AgentStepPhrase.siteOf(url)
        }

        /// The tile's name: the title when short, else the host's first label ("dns-shop" for dns-shop.ru).
        public var shortName: String {
            if !self.title.isEmpty, self.title.count <= 12 {
                return self.title
            }
            let label = self.host.split(separator: ".").first.map(String.init) ?? self.host
            return label.isEmpty ? self.url : label
        }

        /// One letter for the tile.
        public var letter: String {
            let name = !self.title.isEmpty && self.title.count <= 12 ? self.title : (self.host.isEmpty ? self.url : self.host)
            return name.first.map { String($0).uppercased() } ?? "•"
        }

        /// A stable tile colour index (0..<count) from the host.
        public func colorIndex(count: Int) -> Int {
            guard count > 0 else { return 0 }
            var hash: UInt32 = 5381
            for byte in self.host.utf8 {
                hash = (hash &* 33) ^ UInt32(byte)
            }
            return Int(hash % UInt32(count))
        }
    }

    /// A link someone sent in one of the person's chats («Из ваших чатов», Phase 3).
    public struct ChatLink: Hashable, Sendable {
        public var url: String
        /// The link preview's title, else the message's text around the link, else the address.
        public var title: String
        public var site: String
        /// Who sent it ("Аня"), and the chat's name ("Семья"; empty for a direct chat with the sender).
        public var sender: String
        public var chat: String
        /// When it was sent (seconds since 1970).
        public var date: Double

        public init(url: String, title: String, sender: String, chat: String, date: Double) {
            self.url = url
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            self.site = AgentStepPhrase.siteOf(url)
            self.title = title.isEmpty ? (self.site.isEmpty ? url : self.site) : title
            self.sender = sender
            self.chat = chat
            self.date = date
        }
    }

    /// One of the person's Relay apps («Приложения»).
    public struct App: Hashable, Sendable {
        public var id: String
        public var name: String
        /// An emoji or a letter for the icon.
        public var glyph: String
        /// The icon's colour (0xRRGGBB), nil for the default.
        public var color: UInt32?

        public init(id: String, name: String, glyph: String, color: UInt32? = nil) {
            self.id = id
            self.name = name
            let glyph = glyph.trimmingCharacters(in: .whitespacesAndNewlines)
            self.glyph = glyph.isEmpty ? (name.first.map { String($0).uppercased() } ?? "•") : glyph
            self.color = color
        }
    }

    public enum Section: Hashable, Sendable {
        case live(tasks: [LiveTask], background: [BackgroundTab])
        case favorites([Site])
        case recent([Site])
        /// The newest links from the person's chats; `total` counts every link «Все» lists.
        case chatLinks([ChatLink], total: Int)
        /// «Попросить Виталика»: requests for the person's sites, typed into the bot's chat (not sent).
        case ask(bot: String, chips: [StartAsk.Chip])
        case apps([App])
    }

    public var sections: [Section]

    public static let maxFavorites = 8
    public static let maxRecent = 6
    public static let maxChatLinks = 3
    public static let maxAskChips = 4
    public static let maxApps = 5

    /// The sections, empty ones left out (the lab's `start-relay-*`): live work first (what needs the person before
    /// what runs), favourites (recent sites in their place while there are none: favourites start empty), links from
    /// the person's chats (newest first, one per address), requests for the default bot `askBot` about the person's
    /// sites, and the person's apps.
    public init(live: [LiveTask], background: [BackgroundTab], favorites: [Site], recent: [Site], chatLinks: [ChatLink] = [], askBot: String? = nil, apps: [App] = []) {
        var sections: [Section] = []
        let order: [LiveTask.State: Int] = [.needsYou: 0, .personHasPage: 1, .working: 2, .waiting: 3]
        let tasks = live.enumerated().sorted { a, b in
            let ra = order[a.element.state] ?? 9
            let rb = order[b.element.state] ?? 9
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
        let tabs = background.enumerated().sorted { a, b in
            let ra = a.element.state == .needsYou ? 0 : 1
            let rb = b.element.state == .needsYou ? 0 : 1
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
        if !tasks.isEmpty || !tabs.isEmpty {
            sections.append(.live(tasks: tasks, background: tabs))
        }
        let shownFavorites = Array(favorites.filter { StartPageModel.isWebSite($0.url) }.prefix(StartPageModel.maxFavorites))
        if !shownFavorites.isEmpty {
            sections.append(.favorites(shownFavorites))
        }
        var seen = Set(shownFavorites.map(\.host))
        var recentSites: [Site] = []
        for site in recent where StartPageModel.isWebSite(site.url) && !site.host.isEmpty && !seen.contains(site.host) {
            seen.insert(site.host)
            recentSites.append(site)
            if recentSites.count == StartPageModel.maxRecent {
                break
            }
        }
        if shownFavorites.isEmpty && !recentSites.isEmpty {
            sections.append(.recent(recentSites))
        }
        let links = StartPageModel.chatLinks(chatLinks)
        if !links.isEmpty {
            sections.append(.chatLinks(Array(links.prefix(StartPageModel.maxChatLinks)), total: links.count))
        }
        if let askBot, !askBot.isEmpty {
            let chips = StartAsk.hubChips(sites: shownFavorites + recentSites, limit: StartPageModel.maxAskChips)
            if !chips.isEmpty {
                sections.append(.ask(bot: askBot, chips: chips))
            }
        }
        let shownApps = Array(apps.prefix(StartPageModel.maxApps))
        if !shownApps.isEmpty {
            sections.append(.apps(shownApps))
        }
        self.sections = sections
    }

    /// Chat links as «Все» lists them: web pages only, newest first, one row per address (the newest send).
    public static func chatLinks(_ links: [ChatLink]) -> [ChatLink] {
        var seen = Set<String>()
        var result: [ChatLink] = []
        for link in links.sorted(by: { $0.date > $1.date }) where StartPageModel.isWebSite(link.url) && !link.site.isEmpty {
            let key = StartPageModel.linkKey(link.url)
            if seen.insert(key).inserted {
                result.append(link)
            }
        }
        return result
    }

    /// An address without its scheme, `www.`, fragment and trailing slash, lowercased: one link sent twice is one row.
    static func linkKey(_ url: String) -> String {
        var key = url.lowercased()
        if let hash = key.firstIndex(of: "#") {
            key = String(key[..<hash])
        }
        for prefix in ["https://", "http://"] where key.hasPrefix(prefix) {
            key = String(key.dropFirst(prefix.count))
        }
        if key.hasPrefix("www.") {
            key = String(key.dropFirst(4))
        }
        while key.hasSuffix("/") {
            key = String(key.dropLast())
        }
        return key
    }

    /// The live section's count for «Все · N».
    public var liveCount: Int {
        for section in self.sections {
            if case let .live(tasks, background) = section {
                return tasks.count + background.count
            }
        }
        return 0
    }

    /// The sections and their rows in plain words, for the debug remote (tools/relay-browser-v2-shots.py).
    public func debugSections(_ strings: AgentStrings, now: Double) -> [StartDebugSection] {
        return self.sections.map { section in
            switch section {
            case let .live(tasks, background):
                return StartDebugSection(name: "live", rows: tasks.map { "\($0.bot) · \($0.title.isEmpty ? $0.site : $0.title) [\($0.state.rawValue)]" } + background.map { "\($0.app) · \($0.label) [\($0.state.rawValue)]" })
            case let .favorites(sites):
                return StartDebugSection(name: "favorites", rows: sites.map { "\($0.shortName) · \($0.host)" })
            case let .recent(sites):
                return StartDebugSection(name: "recent", rows: sites.map(\.host))
            case let .chatLinks(links, total):
                return StartDebugSection(name: "chatLinks", rows: links.map { strings.chatLinkRow($0, now: now) } + ["total \(total)"])
            case let .ask(bot, chips):
                return StartDebugSection(name: "ask", rows: [strings.askBot(bot)] + chips.map { strings.askChipLabel($0, withSite: true) })
            case let .apps(apps):
                return StartDebugSection(name: "apps", rows: apps.map(\.name))
            }
        }
    }

    public var isEmpty: Bool {
        return self.sections.isEmpty
    }

    /// http(s) pages only: not the blank start page itself, bot apps (relayapp:), files or data.
    public static func isWebSite(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }
}

/// The person's favourite sites (docs/relay-browser-v2.md, D6): Relay's own ordered list per account, local only.
public struct RelayBrowserFavorites: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable {
        public var url: String
        public var title: String

        public init(url: String, title: String) {
            self.url = url
            self.title = title
        }
    }

    public static let limit = 24

    /// Starts empty (docs/relay-browser-v2.md, review 12): only sites the person chose.
    public var items: [Item]

    public init(items: [Item] = []) {
        self.items = items
    }

    public func contains(url: String) -> Bool {
        let host = AgentStepPhrase.siteOf(url)
        return !host.isEmpty && self.items.contains { AgentStepPhrase.siteOf($0.url) == host }
    }

    /// Adds a site at the end (one per host; the newest title and address win); false when the list is full.
    @discardableResult
    public mutating func add(url: String, title: String) -> Bool {
        let host = AgentStepPhrase.siteOf(url)
        guard StartPageModel.isWebSite(url), !host.isEmpty else {
            return false
        }
        if let index = self.items.firstIndex(where: { AgentStepPhrase.siteOf($0.url) == host }) {
            self.items[index] = Item(url: url, title: title)
            return true
        }
        guard self.items.count < RelayBrowserFavorites.limit else {
            return false
        }
        self.items.append(Item(url: url, title: title))
        return true
    }

    public mutating func remove(url: String) {
        let host = AgentStepPhrase.siteOf(url)
        self.items.removeAll { AgentStepPhrase.siteOf($0.url) == host }
    }

    /// «Изменить» on the start page: the sites it showed, in their new order, without the ones removed. Sites it did not
    /// show (past the first eight) keep their order after them; a shown site missing from `urls` was removed.
    public mutating func apply(shown: [String], edited urls: [String]) {
        let shownHosts = Set(shown.map { AgentStepPhrase.siteOf($0) })
        var byHost: [String: Item] = [:]
        for item in self.items {
            let host = AgentStepPhrase.siteOf(item.url)
            if byHost[host] == nil {
                byHost[host] = item
            }
        }
        var result: [Item] = []
        var used = Set<String>()
        for url in urls {
            let host = AgentStepPhrase.siteOf(url)
            if shownHosts.contains(host), let item = byHost[host], used.insert(host).inserted {
                result.append(item)
            }
        }
        for item in self.items {
            let host = AgentStepPhrase.siteOf(item.url)
            if !shownHosts.contains(host), used.insert(host).inserted {
                result.append(item)
            }
        }
        self.items = result
    }

}

/// A section of the start page or of the typing suggestions, as the debug remote reports it.
public struct StartDebugSection: Hashable, Sendable {
    public var name: String
    public var rows: [String]

    public init(name: String, rows: [String]) {
        self.name = name
        self.rows = rows
    }
}

/// A site's icon on the start page: a glyph on a colour (the lab's brand tiles for sites it knows, else the first
/// letter on a colour picked from the host).
public struct SiteBadge: Hashable, Sendable {
    public var glyph: String
    /// 0xRRGGBB.
    public var color: UInt32
    public var textColor: UInt32

    public init(glyph: String, color: UInt32, textColor: UInt32 = 0xFFFFFF) {
        self.glyph = glyph
        self.color = color
        self.textColor = textColor
    }

    /// The fallback colours, picked by the host's hash.
    public static let palette: [UInt32] = [0xFF8C00, 0x33C766, 0x29387A, 0x7A61FF, 0xF5425C, 0x298CF2, 0x33333D]

    static let known: [(suffix: String, badge: SiteBadge)] = [
        ("dns-shop.ru", SiteBadge(glyph: "D", color: 0xFC8507)),
        ("plati.market", SiteBadge(glyph: "P", color: 0x36C27A)),
        ("mfa.gov.by", SiteBadge(glyph: "М", color: 0x1B2A6B)),
        ("profi.ru", SiteBadge(glyph: "П", color: 0x7D3CF0)),
        ("dhl.com", SiteBadge(glyph: "DHL", color: 0xFFCC00, textColor: 0xD40511)),
        ("music.apple.com", SiteBadge(glyph: "♫", color: 0xFA2D48)),
        ("github.com", SiteBadge(glyph: "G", color: 0x24292F)),
        ("ozon.ru", SiteBadge(glyph: "O", color: 0x005BFF)),
        ("wildberries.ru", SiteBadge(glyph: "W", color: 0xA73AFD)),
        ("youtube.com", SiteBadge(glyph: "▶", color: 0xFF0033)),
        ("yandex.ru", SiteBadge(glyph: "Я", color: 0xFC3F1D)),
        ("ya.ru", SiteBadge(glyph: "Я", color: 0xFC3F1D)),
        ("google.com", SiteBadge(glyph: "G", color: 0x4285F4)),
        ("t.me", SiteBadge(glyph: "✈", color: 0x2AABEE)),
        ("wikipedia.org", SiteBadge(glyph: "W", color: 0x636466)),
    ]

    public static func of(_ site: StartPageModel.Site) -> SiteBadge {
        let host = site.host
        if let entry = SiteBadge.known.first(where: { host == $0.suffix || host.hasSuffix("." + $0.suffix) }) {
            return entry.badge
        }
        return SiteBadge(glyph: site.letter, color: SiteBadge.palette[site.colorIndex(count: SiteBadge.palette.count)])
    }

    public static func of(url: String, title: String = "") -> SiteBadge {
        return SiteBadge.of(StartPageModel.Site(url: url, title: title))
    }
}
