import Testing
@testable import RelayBrowserKit

struct StartSuggestionsTests {
    let now = 1_800_000_000.0

    func visits() -> [StartSuggestions.Visit] {
        var visits = (0 ..< 14).map { StartSuggestions.Visit(url: "https://www.dns-shop.ru/product/\($0)/", title: "Товар \($0)", at: now - Double($0) * 3600) }
        visits.append(.init(url: "https://www.dns-shop.ru/cart/", title: "Корзина", at: now - 30 * 3600))
        visits.append(.init(url: "https://news.example/dns", title: "DNS news", at: now - 100))
        visits.append(.init(url: "https://old.example/", title: "Old", at: now - 30 * 86400))
        return visits
    }

    /// The lab's `start-relay-typing` for «dns»: the favourite, then the cart; three requests for the shop; the chat
    /// link; the search.
    @Test func typingDnsAsInTheLab() {
        let favorites: [StartPageModel.Site] = [.init(url: "https://www.dns-shop.ru/", title: "DNS"), .init(url: "https://github.com/", title: "GitHub")]
        let links: [StartPageModel.ChatLink] = [
            .init(url: "https://www.dns-shop.ru/product/1/", title: "MSI GeForce RTX 5070 Ventus 2X", sender: "Саша", chat: "Железо", date: now - 30 * 3600),
            .init(url: "https://music.apple.com/x", title: "Минск FM", sender: "Аня", chat: "Семья", date: now - 3600),
        ]
        let suggestions = StartSuggestions(query: " dns", favorites: favorites, visits: self.visits(), chatLinks: links, askBot: "Виталик", now: now)
        let ru = AgentStrings(.ru)
        let sections = suggestions.debugSections(ru, now: now)
        #expect(sections.map(\.name) == ["sites", "ask", "chatLinks", "search"])
        guard case let .sites(rows) = suggestions.sections[0] else {
            Issue.record("\(suggestions.sections)")
            return
        }
        #expect(rows[0].display == "dns-shop.ru" && rows[0].isFavorite)
        #expect(ru.siteDetail(rows[0], now: now) == "Избранное · 15 раз за неделю")
        // Pages of the site come next, most visited site first, then the newest page.
        #expect(rows.count == StartSuggestions.maxSites)
        #expect(rows.contains { $0.display == "dns-shop.ru/product/0" })
        let cart = StartSuggestions(query: "dns-shop.ru/c", favorites: favorites, visits: self.visits(), chatLinks: [], askBot: nil, now: now)
        guard case let .sites(cartRows) = cart.sections[0] else {
            Issue.record("\(cart.sections)")
            return
        }
        #expect(cartRows.map(\.display) == ["dns-shop.ru/cart"])
        #expect(ru.siteDetail(cartRows[0], now: now) == "Корзина · вчера")
        // No bot, no «Попросить».
        #expect(!cart.debugSections(ru, now: now).map(\.name).contains("ask"))
        #expect(sections[1].rows == ["Попросить Виталика · dns-shop.ru", "Собрать корзину", "Найти дешевле", "Проверить статус заказа"])
        #expect(sections[2].rows == ["MSI GeForce RTX 5070 Ventus 2X — dns-shop.ru · Саша · «Железо»"])
        #expect(sections[3].rows == ["dns"])
    }

    @Test func titlesAndWordsMatchToo() {
        let suggestions = StartSuggestions(query: "shop", favorites: [], visits: self.visits(), chatLinks: [], askBot: nil, now: now)
        guard case let .sites(rows) = suggestions.sections.first else {
            Issue.record("\(suggestions.sections)")
            return
        }
        // "shop" is a word of dns-shop.ru's host (rank 1), so its pages come; nothing else matches.
        #expect(rows.allSatisfy { $0.host == "dns-shop.ru" })
        let news = StartSuggestions(query: "news", favorites: [], visits: self.visits(), chatLinks: [], askBot: "Виталик", now: now)
        guard case let .sites(newsRows) = news.sections.first, case let .ask(_, site, chips) = news.sections[1] else {
            Issue.record("\(news.sections)")
            return
        }
        #expect(newsRows.map(\.display) == ["news.example/dns"])
        #expect(site == "news.example" && chips.map(\.action) == [.whatsNew])
    }

    @Test func emptyQueryListsThePersonsSites() {
        let suggestions = StartSuggestions(query: "", favorites: [.init(url: "https://github.com/", title: "GitHub")], visits: self.visits(), chatLinks: [], askBot: "Виталик", now: now)
        #expect(suggestions.sections.count == 1)
        guard case let .sites(rows) = suggestions.sections[0] else {
            Issue.record("\(suggestions.sections)")
            return
        }
        #expect(rows.first?.display == "github.com" && rows.count == StartSuggestions.maxEmptySites)
    }

    /// BROW-043: no sites (no history, no favourites), the empty field keeps the chats' links, newest first.
    @Test func emptyQueryWithoutSitesListsChatLinks() {
        let links: [StartPageModel.ChatLink] = (0 ..< 5).map {
            .init(url: "https://example.com/\($0)", title: "Link \($0)", sender: "Аня", chat: "Семья", date: now - Double($0) * 3600)
        }
        let suggestions = StartSuggestions(query: " ", favorites: [], visits: [], chatLinks: links.reversed(), askBot: "Виталик", now: now)
        #expect(suggestions.sections.count == 1)
        guard case let .chatLinks(rows) = suggestions.sections.first else {
            Issue.record("\(suggestions.sections)")
            return
        }
        #expect(rows.map(\.url) == ["https://example.com/0", "https://example.com/1", "https://example.com/2"])
        let nothing = StartSuggestions(query: "", favorites: [], visits: [], chatLinks: [], askBot: nil, now: now)
        #expect(nothing.sections.isEmpty)
    }

    @Test func siteKinds() {
        #expect(StartAsk.kind(host: "dns-shop.ru") == .shop)
        #expect(StartAsk.kind(host: "ozon.ru") == .shop)
        #expect(StartAsk.kind(host: "store.steampowered.com") == .shop)
        #expect(StartAsk.kind(host: "plati.market") == .shop)
        #expect(StartAsk.kind(host: "example.com", title: "Лучший интернет-магазин") == .shop)
        #expect(StartAsk.kind(host: "dhl.com") == .tracking)
        #expect(StartAsk.kind(host: "www.cdek.ru") == .tracking)
        #expect(StartAsk.kind(host: "github.com") == .generic)
        #expect(StartAsk.kind(host: "zapis.mfa.gov.by") == .generic)
    }

    /// rc-2 (owner): one row per page. A pull request seen as …/pull/1, its tabs …/pull/1/files and …/pull/1/commits
    /// (the same title) and with a query or a slash is one row with the page's address, the newest time, and its tabs
    /// still found by typing. Tabs seen without the page are one row too. Pages that only share a title keep their rows:
    /// numbered siblings, and pages under the site's root (an app's one title).
    @Test func onePagePerRow() {
        let title = "Cache unchanged WebView snapshots by everlasting · Pull Request #1 · wowlocal/relay-android"
        let pr2 = "Second · Pull Request #2 · wowlocal/relay-android"
        let visits: [StartSuggestions.Visit] = [
            .init(url: "https://github.com/wowlocal/relay-android/pull/1/commits", title: title, at: now - 30),
            .init(url: "https://github.com/wowlocal/relay-android/pull/1/files", title: title, at: now - 60),
            .init(url: "https://github.com/wowlocal/relay-android/pull/1", title: title, at: now - 600),
            .init(url: "https://github.com/wowlocal/relay-android/pull/1/?tab=checks#top", title: title, at: now - 900),
            .init(url: "https://github.com/wowlocal/relay-android/pull/2/files", title: pr2, at: now - 1000),
            .init(url: "https://github.com/wowlocal/relay-android/pull/2/checks", title: pr2, at: now - 1100),
            .init(url: "https://app.example.com/doc/1", title: "App", at: now - 1200),
            .init(url: "https://app.example.com/doc/2", title: "App", at: now - 1300),
            .init(url: "https://app.example.com/inbox", title: "App", at: now - 1400),
            .init(url: "https://app.example.com/", title: "App", at: now - 1500),
        ]
        let empty = StartSuggestions(query: "", favorites: [], visits: visits, chatLinks: [], askBot: nil, now: now)
        let rows = StartSuggestions.candidates(favorites: [], visits: visits, now: now)
        #expect(rows.map(\.display) == [
            "github.com/wowlocal/relay-android/pull/1",
            "github.com/wowlocal/relay-android/pull/2/files",
            "app.example.com/doc/1",
            "app.example.com/doc/2",
            "app.example.com/inbox",
            "app.example.com",
        ])
        #expect(rows[0].url == "https://github.com/wowlocal/relay-android/pull/1")
        #expect(rows[0].lastAt == now - 30)
        #expect(Set(rows[0].otherDisplays) == ["github.com/wowlocal/relay-android/pull/1/commits", "github.com/wowlocal/relay-android/pull/1/files"])
        #expect(rows[1].otherDisplays == ["github.com/wowlocal/relay-android/pull/2/checks"])
        guard case let .sites(emptyRows) = empty.sections.first else {
            Issue.record("\(empty.sections)")
            return
        }
        #expect(emptyRows.filter { $0.title == title }.count == 1)
        // Typing a tab's address finds the page's row.
        let typed = StartSuggestions(query: "github.com/wowlocal/relay-android/pull/1/fi", favorites: [], visits: visits, chatLinks: [], askBot: nil, now: now)
        guard case let .sites(typedRows) = typed.sections.first else {
            Issue.record("\(typed.sections)")
            return
        }
        #expect(typedRows.map(\.display) == ["github.com/wowlocal/relay-android/pull/1"])
        #expect(StartSuggestions.pageAddress("127.0.0.1/github.html/files") == "127.0.0.1/github.html")
        #expect(StartSuggestions.pageAddress("app.example.com/inbox") == "app.example.com/inbox")
        #expect(StartSuggestions.pageAddress("example.com/item/x7") == "example.com/item/x7")
    }

    @Test func requestsAndNames() {
        let ru = AgentStrings(.ru)
        let en = AgentStrings(.en)
        let cart = StartAsk.Chip(action: .cart, site: "dns-shop.ru", name: "DNS")
        #expect(ru.askRequest(cart) == "Собери корзину на dns-shop.ru: ")
        #expect(en.askRequest(StartAsk.Chip(action: .whatsNew, site: "github.com", name: "GitHub")) == "What's new on github.com?")
        #expect(en.askBot("Vitalik") == "Ask Vitalik")
        #expect(AgentStrings.ruAccusative("Андрей") == "Андрея")
        #expect(AgentStrings.ruAccusative("Маша") == "Машу")
        #expect(AgentStrings.ruAccusative("agent-browser") == "agent-browser")
        #expect(AgentStrings.ruAccusative("Агент Браузер") == "Агент Браузер")
        #expect([ru.ago(30), ru.ago(600), ru.ago(7200), ru.ago(30 * 3600), ru.ago(3 * 86400)] == ["сейчас", "10 мин", "2 ч", "вчера", "3 дн"])
        #expect(ru.timesThisWeek(3) == "3 раза за неделю" && en.timesThisWeek(1) == "1 time this week")
    }
}

struct AskDraftTests {
    @Test func aChipNeverReplacesADraft() {
        #expect(StartAsk.composerText(draft: "", request: "Собери корзину на dns-shop.ru: ") == "Собери корзину на dns-shop.ru: ")
        #expect(StartAsk.composerText(draft: "  \n", request: "Найди дешевле") == "Найди дешевле")
        #expect(StartAsk.composerText(draft: "привет", request: "Найди дешевле") == "привет\nНайди дешевле")
        // The same chip again: the draft stays as it is (QA B31).
        #expect(StartAsk.composerText(draft: "Собери корзину на dns-shop.ru: ", request: "Собери корзину на dns-shop.ru: ") == "Собери корзину на dns-shop.ru: ")
        #expect(StartAsk.composerText(draft: "привет\nНайди дешевле", request: "Найди дешевле") == "привет\nНайди дешевле")
        #expect(StartAsk.composerText(draft: "привет\n", request: "Найди дешевле") == "привет\nНайди дешевле")
    }
}
