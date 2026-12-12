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

    public enum Section: Hashable, Sendable {
        case live(tasks: [LiveTask], background: [BackgroundTab])
        case favorites([Site])
        case recent([Site])
    }

    public var sections: [Section]

    public static let maxFavorites = 8
    public static let maxRecent = 6

    /// The sections, empty ones left out: live work first (what needs the person before what runs), then favourites,
    /// then recent sites that are not favourites (one per host, newest first).
    public init(live: [LiveTask], background: [BackgroundTab], favorites: [Site], recent: [Site]) {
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
        if !recentSites.isEmpty {
            sections.append(.recent(recentSites))
        }
        self.sections = sections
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

}
