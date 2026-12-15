import Foundation

/// The widgets' links into Relay (docs/relay-home-widgets.md, D6): `relay://home?key=<key>[&check=1]` opens what the
/// card's link says (its chat, an app, a page); without a key, Relay opens as it was. `relay://home/add?bot=&slug=`
/// opens the «На экран «Домой»» sheet of a card of the account on screen. Pure.
public enum RelayHomeLink {
    public enum Target: Equatable {
        /// A widget's tap: the card's key (nil: just open Relay), `check`: the ↻ of a phone-run card.
        case open(key: String?, check: Bool)
        /// The chat button: the sheet for the bot's card.
        case add(bot: String, slug: String)
    }

    public static func open(account: String?, key: String?, check: Bool = false) -> URL {
        var components = URLComponents()
        components.scheme = "relay"
        components.host = "home"
        var items: [URLQueryItem] = []
        if let key {
            items.append(URLQueryItem(name: "key", value: key))
        }
        if check {
            items.append(URLQueryItem(name: "check", value: "1"))
        }
        components.queryItems = items.isEmpty ? nil : items
        return components.url ?? URL(string: "relay://home")!
    }

    public static func add(bot: String, slug: String) -> URL {
        var components = URLComponents()
        components.scheme = "relay"
        components.host = "home"
        components.path = "/add"
        components.queryItems = [URLQueryItem(name: "bot", value: bot), URLQueryItem(name: "slug", value: slug)]
        return components.url!
    }

    public static func parse(_ text: String) -> Target? {
        guard let components = URLComponents(string: text), components.scheme?.lowercased() == "relay", components.host?.lowercased() == "home" else {
            return nil
        }
        let query = components.queryItems ?? []
        func value(_ name: String) -> String? {
            return query.first(where: { $0.name == name })?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        if path == "add" {
            guard let bot = value("bot"), let slug = value("slug") else {
                return nil
            }
            return .add(bot: bot, slug: slug)
        }
        guard path.isEmpty else {
            return nil
        }
        return .open(key: value("key"), check: value("check") == "1")
    }

    /// The bot and slug of a card key (`<account>|<bot>.<slug>`): the bot id never has a dot, the slug may not.
    public static func card(of key: String) -> (account: String, bot: String, slug: String)? {
        guard let account = RelayHomeKey.account(of: key) else {
            return nil
        }
        let rest = key.dropFirst(account.count + 1)
        guard !rest.hasPrefix("app|"), let dot = rest.firstIndex(of: ".") else {
            return nil
        }
        let bot = String(rest[..<dot])
        let slug = String(rest[rest.index(after: dot)...])
        guard !bot.isEmpty, !slug.isEmpty else {
            return nil
        }
        return (account, bot, slug)
    }
}
