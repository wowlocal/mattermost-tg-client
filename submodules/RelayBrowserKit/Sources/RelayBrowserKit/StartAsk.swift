import Foundation

/// «Попросить Виталика» (docs/relay-browser-v2.md, 3.3): what the default bot can be asked to do on a site, static per
/// kind of site for now. A chip opens the bot's chat with the request typed in, not sent.
public enum StartAsk {
    public enum Kind: String, Hashable, Sendable {
        case shop
        case tracking
        case generic
    }

    public enum Action: String, Hashable, Sendable {
        /// «Собрать корзину».
        case cart
        /// «Найти дешевле».
        case cheaper
        /// «Проверить статус заказа».
        case orderStatus
        /// «Что нового на github.com».
        case whatsNew
    }

    public struct Chip: Hashable, Sendable {
        public var action: Action
        /// The site's host ("dns-shop.ru") and its short name ("DNS").
        public var site: String
        public var name: String

        public init(action: Action, site: String, name: String) {
            self.action = action
            self.site = site
            self.name = name
        }
    }

    /// Parcel and order tracking: carriers and post offices.
    static let trackingHosts = ["dhl.", "ups.com", "fedex.", "cdek.", "pochta.ru", "belpost.by", "evropochta.by", "17track.", "boxberry.", "dpd.", "usps.com", "parcelsapp.", "track24.", "gdeposylka."]
    /// Shops and marketplaces (the host or one of its labels).
    static let shopHosts = ["dns-shop.", "ozon.", "wildberries.", "wb.ru", "market.yandex.", "avito.", "aliexpress.", "amazon.", "ebay.", "kufar.", "onliner.by", "21vek.", "lamoda.", "citilink.", "mvideo.", "eldorado.", "plati.", "megamarket.", "sbermegamarket.", "ikea.", "zara.", "steampowered.", "playstation.com", "etsy.", "temu.", "shein.", "joom.", "kaspi.", "e-katalog.", "5element.by", "oz.by", "emall.by"]

    /// The kind of a site from its host (and title: "… интернет-магазин", "… Store").
    public static func kind(host: String, title: String = "") -> Kind {
        let host = host.lowercased()
        if host.isEmpty {
            return .generic
        }
        if StartAsk.trackingHosts.contains(where: { host.hasPrefix($0) || host.contains("." + $0) }) || host.contains("track") {
            return .tracking
        }
        if StartAsk.shopHosts.contains(where: { host.hasPrefix($0) || host.contains("." + $0) }) {
            return .shop
        }
        let labels = host.split(whereSeparator: { $0 == "." || $0 == "-" }).map(String.init)
        if labels.contains(where: { ["shop", "store", "market", "mall"].contains($0) }) {
            return .shop
        }
        let title = title.lowercased()
        if ["магазин", "маркет", " shop", "store"].contains(where: { title.contains($0) }) {
            return .shop
        }
        return .generic
    }

    /// What a site's kind offers, the most useful first (a shop also tracks its orders, as the lab's typing shot shows).
    public static func actions(_ kind: Kind) -> [Action] {
        switch kind {
        case .shop:
            return [.cart, .cheaper, .orderStatus]
        case .tracking:
            return [.orderStatus]
        case .generic:
            return [.whatsNew]
        }
    }

    /// Every chip for one site (the typing suggestions' «Попросить Виталика · dns-shop.ru»).
    public static func chips(for site: StartPageModel.Site) -> [Chip] {
        guard !site.host.isEmpty else {
            return []
        }
        return StartAsk.actions(StartAsk.kind(host: site.host, title: site.title)).map { Chip(action: $0, site: site.host, name: site.shortName) }
    }

    /// The start page's chips: each site's first request in the sites' order (favourites, then recent), then the sites'
    /// second requests, up to `limit`; one site's chips never repeat.
    public static func hubChips(sites: [StartPageModel.Site], limit: Int) -> [Chip] {
        var seen = Set<String>()
        let perSite = sites.filter { !$0.host.isEmpty && seen.insert($0.host).inserted }.map { StartAsk.chips(for: $0) }
        var result: [Chip] = []
        var round = 0
        while result.count < limit {
            var added = false
            for chips in perSite where round < chips.count {
                result.append(chips[round])
                added = true
                if result.count == limit {
                    break
                }
            }
            if !added {
                break
            }
            round += 1
        }
        return result
    }
}

extension StartAsk {
    /// What an ask chip puts in the bot's composer (the owner, 2026-12-13): the request alone when there is no unsent
    /// draft; otherwise the draft stays and the request goes on a new line below it. Nil separator: replace (empty).
    public static func draftSeparator(_ draft: String) -> String? {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        return draft.hasSuffix("\n") ? "" : "\n"
    }

    /// The draft ends with this request already (the chip tapped again): nothing is added (QA B31: four taps left
    /// «Собери корзину на dns-shop.ru:» four times in the composer).
    public static func draftEnds(_ draft: String, with request: String) -> Bool {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        return !request.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(request)
    }

    /// The composer's text for a draft and a request (the plain-text form of the rule above).
    public static func composerText(draft: String, request: String) -> String {
        if draftEnds(draft, with: request) {
            return draft
        }
        guard let separator = draftSeparator(draft) else {
            return request
        }
        return draft + separator + request
    }
}
