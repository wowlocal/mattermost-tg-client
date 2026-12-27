import Testing
@testable import RelayBrowserKit

struct StartPageModelTests {
    @Test func sectionsInOrderAndEmptyOnesLeftOut() {
        #expect(StartPageModel(live: [], background: [], favorites: [], recent: []).isEmpty)
        let model = StartPageModel(
            live: [
                .init(id: "a", bot: "Виталик", title: "Profi", site: "profi.ru", state: .waiting, line: "Жду отклики"),
                .init(id: "b", bot: "Виталик", title: "Запись МИД", site: "zapis.mfa.gov.by", state: .needsYou, line: "Введите код"),
            ],
            background: [.init(id: "t", app: "DHL", label: "5870138083", site: "dhl.com", state: .paused)],
            favorites: [.init(url: "https://www.dns-shop.ru/", title: "DNS"), .init(url: "relayapp://x", title: "App")],
            recent: [
                .init(url: "https://dns-shop.ru/cart", title: "Корзина"),
                .init(url: "https://github.com/wowlocal", title: "GitHub"),
                .init(url: "https://github.com/other", title: "GitHub"),
                .init(url: "about:blank", title: ""),
            ]
        )
        // With favourites the hub shows no recent sites (the lab's `start-relay-*`).
        guard model.sections.count == 2, case let .live(tasks, tabs) = model.sections[0], case let .favorites(favorites) = model.sections[1] else {
            Issue.record("sections: \(model.sections)")
            return
        }
        #expect(tasks.map(\.id) == ["b", "a"])
        #expect(tabs.map(\.id) == ["t"])
        #expect(favorites.map(\.host) == ["dns-shop.ru"])
        #expect(model.liveCount == 3)
        // Without favourites, recent sites take their place: one row per host.
        let fresh = StartPageModel(live: [], background: [], favorites: [], recent: [
            .init(url: "https://dns-shop.ru/cart", title: "Корзина"),
            .init(url: "https://github.com/wowlocal", title: "GitHub"),
            .init(url: "https://github.com/other", title: "GitHub"),
        ])
        guard case let .recent(recent) = fresh.sections.first else {
            Issue.record("sections: \(fresh.sections)")
            return
        }
        #expect(recent.map(\.host) == ["dns-shop.ru", "github.com"])
    }

    /// The lab's hub: live, favourites, chat links, ask, apps, in that order.
    @Test func theHubInTheLabsOrder() {
        let now = 1_800_000_000.0
        let model = StartPageModel(
            live: [.init(id: "a", bot: "Виталик", title: "Profi · дверная ручка", site: "profi.ru", state: .waiting, line: "Жду отклики мастеров · 3 из 5")],
            background: [],
            favorites: [.init(url: "https://www.dns-shop.ru/", title: "DNS"), .init(url: "https://www.dhl.com/", title: "DHL"), .init(url: "https://github.com/", title: "GitHub")],
            recent: [],
            chatLinks: [
                .init(url: "https://music.apple.com/x", title: "«Минск FM — в дорогу», плейлист", sender: "Аня", chat: "Семья", date: now - 2 * 3600),
                .init(url: "https://github.com/wowlocal/relay-ios/pull/412", title: "relay-ios #412: agent dock", sender: "Виталик", chat: "Relay dev", date: now - 5 * 3600),
                .init(url: "https://www.dns-shop.ru/product/1/", title: "MSI GeForce RTX 5070 Ventus 2X", sender: "Саша", chat: "Железо", date: now - 30 * 3600),
                .init(url: "https://dns-shop.ru/product/1", title: "the same link, older", sender: "Саша", chat: "Железо", date: now - 40 * 3600),
                .init(url: "https://www.dhl.com/track?id=5870138083", title: "Отслеживание 5870138083", sender: "DHL-бот", chat: "", date: now - 36 * 3600),
                .init(url: "relayapp://x", title: "not a page", sender: "", chat: "", date: now),
            ],
            askBot: "Виталик",
            apps: [.init(id: "1", name: "МИД · запись", glyph: "🗓"), .init(id: "2", name: "PSN Турция", glyph: "")]
        )
        let names = model.debugSections(AgentStrings(.ru), now: now).map(\.name)
        #expect(names == ["live", "favorites", "chatLinks", "ask", "apps"])
        guard case let .chatLinks(links, total) = model.sections[2], case let .ask(bot, chips) = model.sections[3], case let .apps(apps) = model.sections[4] else {
            Issue.record("sections: \(model.sections)")
            return
        }
        #expect(links.map(\.site) == ["music.apple.com", "github.com", "dns-shop.ru"])
        // One row per address (the newest send); not pages are left out.
        #expect(total == 4)
        let ru = AgentStrings(.ru)
        #expect(ru.chatLinkDetail(links[0], now: now) == "music.apple.com · Аня · «Семья» · 2\u{00A0}ч")
        #expect(ru.chatLinkDetail(links[2], now: now) == "dns-shop.ru · Саша · «Железо» · вчера")
        #expect(bot == "Виталик" && ru.askBot(bot) == "Попросить Виталика")
        // Each site's first request, then the shop's second.
        #expect(chips.map { ru.askChipLabel($0, withSite: true) } == ["Собрать корзину · DNS", "Проверить статус заказа · DHL", "Что нового · GitHub", "Найти дешевле · DNS"])
        #expect(apps.map(\.glyph) == ["🗓", "P"])
        #expect(ru.allCount(model.liveCount) == "Все · 1")
    }

    @Test func favoritesEdited() {
        var favorites = RelayBrowserFavorites(items: (0 ..< 10).map { .init(url: "https://s\($0).example/", title: "S\($0)") })
        let shown = favorites.items.prefix(8).map(\.url)
        // Moved s3 first, removed s5; s8 and s9 (not shown) keep their place after.
        let edited = ["https://s3.example/"] + shown.filter { $0 != "https://s3.example/" && $0 != "https://s5.example/" }
        favorites.apply(shown: shown, edited: edited)
        #expect(favorites.items.map(\.title) == ["S3", "S0", "S1", "S2", "S4", "S6", "S7", "S8", "S9"])
    }

    @Test func siteNames() {
        let dns = StartPageModel.Site(url: "https://www.dns-shop.ru/", title: "")
        #expect(dns.shortName == "dns-shop" && dns.letter == "D")
        let mfa = StartPageModel.Site(url: "https://zapis.mfa.gov.by/", title: "МИД")
        #expect(mfa.shortName == "МИД" && mfa.letter == "М")
        #expect(dns.colorIndex(count: 6) == StartPageModel.Site(url: "https://dns-shop.ru/cart", title: "x").colorIndex(count: 6))
    }

    @Test func favoritesOnePerHost() {
        var favorites = RelayBrowserFavorites()
        let added = favorites.add(url: "https://dns-shop.ru/", title: "DNS")
        let replaced = favorites.add(url: "https://www.dns-shop.ru/cart", title: "DNS cart")
        #expect(added && replaced)
        #expect(favorites.items.count == 1 && favorites.items[0].title == "DNS cart")
        let blank = favorites.add(url: "about:blank", title: "")
        #expect(!blank)
        #expect(favorites.contains(url: "https://dns-shop.ru/x"))
        favorites.remove(url: "https://dns-shop.ru/anything")
        #expect(favorites.items.isEmpty)
        for i in 0 ..< 30 {
            favorites.add(url: "https://site\(i).example/", title: "")
        }
        #expect(favorites.items.count == RelayBrowserFavorites.limit)
    }
}

struct SiteBadgeTests {
    @Test func brandsAndLetters() {
        #expect(SiteBadge.of(url: "https://www.dns-shop.ru/cart").glyph == "D")
        #expect(SiteBadge.of(url: "https://zapis.mfa.gov.by/").glyph == "М")
        let dhl = SiteBadge.of(url: "https://www.dhl.com/track")
        #expect(dhl.glyph == "DHL" && dhl.textColor == 0xD40511)
        let other = SiteBadge.of(url: "https://example.org/", title: "")
        #expect(other.glyph == "E" && SiteBadge.palette.contains(other.color))
    }
}
