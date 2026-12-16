import Foundation

/// What the start page shows while the person types in the bottom address field (docs/relay-browser-v2.md, 3.3; the
/// lab's `start-relay-typing`), in this order: «Сайты» (favourites and visits that match), «Попросить Виталика · site»
/// (requests for the top site), «Из ваших чатов» (matching links), «Поиск» (the web search). Pure.
public struct StartSuggestions: Hashable, Sendable {
    /// One of the person's own visits (RelayBrowsingContext), newest or not.
    public struct Visit: Hashable, Sendable {
        public var url: String
        public var title: String
        /// When it was last shown (seconds since 1970).
        public var at: Double

        public init(url: String, title: String, at: Double) {
            self.url = url
            self.title = title
            self.at = at
        }
    }

    public struct SiteRow: Hashable, Sendable {
        public var url: String
        /// "dns-shop.ru" or "dns-shop.ru/cart": what the row shows and what the query is highlighted in.
        public var display: String
        public var host: String
        public var title: String
        public var isFavorite: Bool
        /// The person's visits of this site in the last 7 days (0 when unknown).
        public var visitsThisWeek: Int
        /// The last visit of this page (seconds since 1970), nil when never seen.
        public var lastAt: Double?

        public init(url: String, display: String, host: String, title: String, isFavorite: Bool, visitsThisWeek: Int, lastAt: Double?) {
            self.url = url
            self.display = display
            self.host = host
            self.title = title
            self.isFavorite = isFavorite
            self.visitsThisWeek = visitsThisWeek
            self.lastAt = lastAt
        }
    }

    public enum Section: Hashable, Sendable {
        case sites([SiteRow])
        case ask(bot: String, site: String, chips: [StartAsk.Chip])
        case chatLinks([StartPageModel.ChatLink])
        case search([String])
    }

    public var query: String
    public var sections: [Section]

    public static let maxSites = 4
    public static let maxChatLinks = 3
    public static let maxEmptySites = 6

    /// - Parameters:
    ///   - favorites: the person's favourites in their order.
    ///   - visits: the person's own visits (any order).
    ///   - chatLinks: links from the person's chats (any order).
    ///   - askBot: the default bot's name, nil when there is none (no «Попросить» section).
    ///   - now: the clock (seconds since 1970).
    public init(query: String, favorites: [StartPageModel.Site], visits: [Visit], chatLinks: [StartPageModel.ChatLink], askBot: String?, now: Double) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = trimmed
        let needle = StartSuggestions.normalize(trimmed)
        let candidates = StartSuggestions.candidates(favorites: favorites, visits: visits, now: now)
        var sections: [Section] = []
        if needle.isEmpty {
            // The field is focused but empty: the person's sites, favourites first.
            let rows = Array(candidates.sorted(by: StartSuggestions.order).prefix(StartSuggestions.maxEmptySites))
            if !rows.isEmpty {
                sections.append(.sites(rows))
            } else {
                // No sites yet (a new person, or history just cleared): the start page's links from the chats stay
                // in view rather than a blank sheet (pipeline BROW-043; checklist N9).
                let links = StartPageModel.chatLinks(chatLinks)
                if !links.isEmpty {
                    sections.append(.chatLinks(Array(links.prefix(StartSuggestions.maxChatLinks))))
                }
            }
            self.sections = sections
            return
        }
        let ranked = candidates.compactMap { row -> (SiteRow, Int)? in
            guard let rank = StartSuggestions.rank(row, needle) else {
                return nil
            }
            return (row, rank)
        }.sorted { a, b in
            if a.1 != b.1 {
                return a.1 < b.1
            }
            return StartSuggestions.order(a.0, b.0)
        }.map(\.0)
        let sites = Array(ranked.prefix(StartSuggestions.maxSites))
        if !sites.isEmpty {
            sections.append(.sites(sites))
        }
        if let askBot, !askBot.isEmpty, let top = sites.first {
            let site = StartPageModel.Site(url: top.url, title: favorites.first(where: { $0.host == top.host })?.title ?? top.title)
            let chips = StartAsk.chips(for: site)
            if !chips.isEmpty {
                sections.append(.ask(bot: askBot, site: top.host, chips: chips))
            }
        }
        let links = StartPageModel.chatLinks(chatLinks).filter { link in
            return [link.title, link.site, StartPageModel.linkKey(link.url), link.sender, link.chat].contains { StartSuggestions.normalize($0).contains(needle) }
        }
        if !links.isEmpty {
            sections.append(.chatLinks(Array(links.prefix(StartSuggestions.maxChatLinks))))
        }
        sections.append(.search([trimmed]))
        self.sections = sections
    }

    /// Lowercased, without a scheme or `www.`: what the person types is compared with what rows show.
    static func normalize(_ text: String) -> String {
        var value = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
        }
        if value.hasPrefix("www.") {
            value = String(value.dropFirst(4))
        }
        return value
    }

    /// One row per favourite site (its host) and per visited page (host and path) that is not a favourite's start:
    /// visits fill in the favourites' counts and times.
    static func candidates(favorites: [StartPageModel.Site], visits: [Visit], now: Double) -> [SiteRow] {
        let week = now - 7 * 24 * 3600
        var weekly: [String: Int] = [:]
        var lastByHost: [String: Double] = [:]
        for visit in visits where StartPageModel.isWebSite(visit.url) {
            let host = AgentStepPhrase.siteOf(visit.url)
            guard !host.isEmpty else { continue }
            if visit.at >= week {
                weekly[host, default: 0] += 1
            }
            lastByHost[host] = max(lastByHost[host] ?? 0, visit.at)
        }
        var rows: [SiteRow] = []
        var seen = Set<String>()
        for favorite in favorites where StartPageModel.isWebSite(favorite.url) && !favorite.host.isEmpty {
            guard seen.insert(favorite.host).inserted else { continue }
            rows.append(SiteRow(url: favorite.url, display: favorite.host, host: favorite.host, title: favorite.title, isFavorite: true, visitsThisWeek: weekly[favorite.host] ?? 0, lastAt: lastByHost[favorite.host]))
        }
        for visit in visits.sorted(by: { $0.at > $1.at }) where StartPageModel.isWebSite(visit.url) {
            let host = AgentStepPhrase.siteOf(visit.url)
            guard !host.isEmpty else { continue }
            let display = StartSuggestions.display(visit.url, host: host)
            guard seen.insert(display).inserted else { continue }
            let title = visit.title.trimmingCharacters(in: .whitespacesAndNewlines)
            // One row per page (rc-2, owner): a tab of the same page («github.com/…/pull/1/files», «…/commits») has
            // the page's title and its address under the page's. It joins the page's row, which shows the page's own
            // (shorter) address and the newest visit; the list keeps the place of the newer one.
            if let index = rows.firstIndex(where: { !$0.isFavorite && StartSuggestions.samePage($0, display: display, host: host, title: title) }) {
                if display.count < rows[index].display.count {
                    rows[index].url = visit.url
                    rows[index].display = display
                }
                continue
            }
            rows.append(SiteRow(url: visit.url, display: display, host: host, title: title, isFavorite: false, visitsThisWeek: weekly[host] ?? 0, lastAt: visit.at))
        }
        return rows
    }

    /// The same page to the person: the same site and title, and one address is the other's or under it at a «/»
    /// ("github.com/a/pull/1" and "github.com/a/pull/1/files"; not "…/pull/1" and "…/pull/12"). Different pages of
    /// a site that share a title ("Вход", an app's one title) keep their rows unless one is under the other.
    static func samePage(_ row: SiteRow, display: String, host: String, title: String) -> Bool {
        guard row.host == host, !title.isEmpty, row.title == title else {
            return false
        }
        let (short, long) = row.display.count <= display.count ? (row.display, display) : (display, row.display)
        return long == short || long.hasPrefix(short + "/")
    }

    /// "dns-shop.ru/cart" for https://www.dns-shop.ru/cart/?x=1: the host and the path, no query, no trailing slash.
    static func display(_ url: String, host: String) -> String {
        var path = URLComponents(string: url)?.path ?? ""
        while path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        return host + path
    }

    /// Lower is better, nil is no match: the address starts with it, a word of the host starts with it, the address
    /// contains it, the title contains it.
    static func rank(_ row: SiteRow, _ needle: String) -> Int? {
        let display = row.display.lowercased()
        if display.hasPrefix(needle) {
            return 0
        }
        let words = row.host.split(whereSeparator: { $0 == "." || $0 == "-" }).map { $0.lowercased() }
        if words.contains(where: { $0.hasPrefix(needle) }) {
            return 1
        }
        if display.contains(needle) {
            return 2
        }
        if row.title.lowercased().contains(needle) {
            return 3
        }
        return nil
    }

    /// Favourites first, then the most visited this week, then the newest, then the shorter address.
    static func order(_ a: SiteRow, _ b: SiteRow) -> Bool {
        if a.isFavorite != b.isFavorite {
            return a.isFavorite
        }
        if a.visitsThisWeek != b.visitsThisWeek {
            return a.visitsThisWeek > b.visitsThisWeek
        }
        if (a.lastAt ?? 0) != (b.lastAt ?? 0) {
            return (a.lastAt ?? 0) > (b.lastAt ?? 0)
        }
        return a.display.count < b.display.count
    }

    /// The sections and their rows in plain words, for the debug remote.
    public func debugSections(_ strings: AgentStrings, now: Double) -> [StartDebugSection] {
        return self.sections.map { section in
            switch section {
            case let .sites(rows):
                return StartDebugSection(name: "sites", rows: rows.map { "\($0.display) · \(strings.siteDetail($0, now: now))" })
            case let .ask(bot, site, chips):
                return StartDebugSection(name: "ask", rows: [strings.askBot(bot) + " · " + site] + chips.map { strings.askChipLabel($0, withSite: false) })
            case let .chatLinks(links):
                return StartDebugSection(name: "chatLinks", rows: links.map { strings.chatLinkRow($0, now: nil) })
            case let .search(queries):
                return StartDebugSection(name: "search", rows: queries)
            }
        }
    }
}
