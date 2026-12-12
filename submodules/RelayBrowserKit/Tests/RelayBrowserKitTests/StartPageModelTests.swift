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
        guard model.sections.count == 3, case let .live(tasks, tabs) = model.sections[0], case let .favorites(favorites) = model.sections[1], case let .recent(recent) = model.sections[2] else {
            Issue.record("sections: \(model.sections)")
            return
        }
        #expect(tasks.map(\.id) == ["b", "a"])
        #expect(tabs.map(\.id) == ["t"])
        #expect(favorites.map(\.host) == ["dns-shop.ru"])
        // A favourite's host is not repeated in recent; one row per host.
        #expect(recent.map(\.host) == ["github.com"])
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
