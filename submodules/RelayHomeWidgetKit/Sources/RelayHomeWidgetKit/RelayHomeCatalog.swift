import Foundation

/// The sources the person can put on the Home Screen (docs/relay-home-widgets.md, review decisions 3, 5, 9), as the app
/// last saw them: every signed-in account's home cards. Only the app writes it; the widget extension reads it beside
/// its own files (`RelayHomeFetched`, `RelayHomeOverlay`, `RelayHomePlaced`). Everything the
/// extension shows is in here already in the person's language: it has no Relay logic beyond the templates.
public struct RelayHomeCatalog: Codable, Equatable {
    /// The file's layout version: a catalog written by a newer or older Relay with another layout is ignored (the
    /// widgets show the "open Relay" state until the app writes it again).
    public static let currentVersion = 1

    public var version: Int
    /// When the app wrote it (ms since 1970).
    public var writtenAt: Int64
    public var accounts: [RelayHomeAccount]
    public var items: [RelayHomeItem]
    /// The language of Relay's interface (`ru`, `en`): the extension's own few words follow it, not the system's.
    public var lang: String

    public init(version: Int = RelayHomeCatalog.currentVersion, writtenAt: Int64, accounts: [RelayHomeAccount], items: [RelayHomeItem], lang: String = "en") {
        self.version = version
        self.writtenAt = writtenAt
        self.accounts = accounts
        self.items = items
        self.lang = lang
    }

    enum CodingKeys: String, CodingKey {
        case version
        case writtenAt = "written_at"
        case accounts
        case items
        case lang
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(Int.self, forKey: .version)
        self.writtenAt = try container.decodeIfPresent(Int64.self, forKey: .writtenAt) ?? 0
        self.accounts = try container.decodeIfPresent([RelayHomeAccount].self, forKey: .accounts) ?? []
        self.items = try container.decodeIfPresent([RelayHomeItem].self, forKey: .items) ?? []
        self.lang = try container.decodeIfPresent(String.self, forKey: .lang) ?? "en"
    }

    public func item(_ key: String) -> RelayHomeItem? {
        return self.items.first(where: { $0.key == key })
    }

    public func account(_ id: String) -> RelayHomeAccount? {
        return self.accounts.first(where: { $0.id == id })
    }
}

/// A signed-in account. Its `id` is the server's host and the Mattermost user id (review decision 10): stable when the
/// person signs in again, so placed widgets survive it; `recordId` is the local account record (the Keychain's and the
/// links' account), which a new sign-in changes.
public struct RelayHomeAccount: Codable, Equatable {
    /// `<host>/<user id>` (`RelayHomeAccount.id(server:userId:)`).
    public var id: String
    /// The account record id (`AccountRecordId.int64` in decimal): `MattermostSessionKeychain.token(accountId:)`.
    public var recordId: String
    /// The name shown when there are several accounts («alice · chat.example.com»).
    public var name: String
    /// The server's base URL (`https://chat.example.com`).
    public var server: String
    public var userId: String

    public init(recordId: String, name: String, server: String, userId: String) {
        self.id = RelayHomeAccount.id(server: server, userId: userId)
        self.recordId = recordId
        self.name = name
        self.server = server
        self.userId = userId
    }

    /// `<host[:port]>/<user id>`, lowercased host; the server's path is kept (a server under a sub-path).
    public static func id(server: String, userId: String) -> String {
        guard let url = URL(string: server), let host = url.host?.lowercased() else {
            return server.lowercased() + "/" + userId
        }
        var text = host
        if let port = url.port {
            text += ":\(port)"
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !path.isEmpty {
            text += "/" + path
        }
        return text + "/" + userId
    }

    enum CodingKeys: String, CodingKey {
        case id
        case recordId = "record_id"
        case name
        case server
        case userId = "user_id"
    }
}

/// One source the person can choose for a widget.
public struct RelayHomeItem: Codable, Equatable {
    public enum Kind: String, Codable {
        /// A Hub card or a home card: drawn natively from its template and fields.
        case card
        /// An Apps widget: drawn as the picture the app rendered (`RelayHomeShots`).
        case app
    }

    /// `RelayHomeKey`: the account and the card's `bot.slug`.
    public var key: String
    public var account: String
    public var kind: Kind
    /// The bot's user id and the name the person knows it by.
    public var bot: String
    public var botName: String
    /// The bot's DM with the person (the card's `channel_id`): what a chat link opens.
    public var channelId: String?
    public var title: String
    /// `hub` or `home` for cards; nil for Apps widgets.
    public var placement: String?
    /// The card's template (`stat`, `progress`, `list`, `chart`, `note`, `scoreboard`, `snapshot`); nil: title only.
    public var template: String?
    /// The template's fields as JSON text (≤ 2048 bytes).
    public var fields: String?
    /// The card's visual as JSON text (`{icon}` or `{chart}`), nil when none.
    public var visual: String?
    /// What a tap opens, as a `relay://` link the app routes (D6).
    public var link: String?
    /// When the bot last wrote the data, and when a device last checked a live source (ms since 1970).
    public var updatedAt: Int64
    public var checkedAt: Int64?
    /// Seconds after the data's time when it counts as stale (the bot's `stale_after`; live: 2 × every).
    public var staleAfter: Int?
    /// When the card ends (ms since 1970, the bot's `expires_in`): from then on it is gone.
    public var expiresAt: Int64?
    /// The card is kept current by a phone run of an Apps widget (its refresh needs the app).
    public var live: Bool
    /// The bot's server-side slug and the card's `data_rev` (the scoreboard's `base_rev`).
    public var slug: String?
    public var dataRev: Int64?
    /// Apps widgets (and `snapshot` cards): the app and widget ids, and the sizes it declares (`s`, `m`, `l`).
    public var app: String?
    public var widget: String?
    public var sizes: [String]?

    public init(key: String, account: String, kind: Kind, bot: String, botName: String, channelId: String? = nil, title: String, placement: String? = nil, template: String? = nil, fields: String? = nil, visual: String? = nil, link: String? = nil, updatedAt: Int64, checkedAt: Int64? = nil, staleAfter: Int? = nil, expiresAt: Int64? = nil, live: Bool = false, slug: String? = nil, dataRev: Int64? = nil, app: String? = nil, widget: String? = nil, sizes: [String]? = nil) {
        self.key = key
        self.account = account
        self.kind = kind
        self.bot = bot
        self.botName = botName
        self.channelId = channelId
        self.title = title
        self.placement = placement
        self.template = template
        self.fields = fields
        self.visual = visual
        self.link = link
        self.updatedAt = updatedAt
        self.checkedAt = checkedAt
        self.staleAfter = staleAfter
        self.expiresAt = expiresAt
        self.live = live
        self.slug = slug
        self.dataRev = dataRev
        self.app = app
        self.widget = widget
        self.sizes = sizes
    }

    enum CodingKeys: String, CodingKey {
        case key
        case account
        case kind
        case bot
        case botName = "bot_name"
        case channelId = "channel_id"
        case title
        case placement
        case template
        case fields
        case visual
        case link
        case updatedAt = "updated_at"
        case checkedAt = "checked_at"
        case staleAfter = "stale_after"
        case expiresAt = "expires_at"
        case live
        case slug
        case dataRev = "data_rev"
        case app
        case widget
        case sizes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.key = try container.decode(String.self, forKey: .key)
        self.account = try container.decode(String.self, forKey: .account)
        self.kind = try container.decode(Kind.self, forKey: .kind)
        self.bot = try container.decodeIfPresent(String.self, forKey: .bot) ?? ""
        self.botName = try container.decodeIfPresent(String.self, forKey: .botName) ?? ""
        self.channelId = try container.decodeIfPresent(String.self, forKey: .channelId)
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.placement = try container.decodeIfPresent(String.self, forKey: .placement)
        self.template = try container.decodeIfPresent(String.self, forKey: .template)
        self.fields = try container.decodeIfPresent(String.self, forKey: .fields)
        self.visual = try container.decodeIfPresent(String.self, forKey: .visual)
        self.link = try container.decodeIfPresent(String.self, forKey: .link)
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
        self.checkedAt = try container.decodeIfPresent(Int64.self, forKey: .checkedAt)
        self.staleAfter = try container.decodeIfPresent(Int.self, forKey: .staleAfter)
        self.expiresAt = try container.decodeIfPresent(Int64.self, forKey: .expiresAt)
        self.live = try container.decodeIfPresent(Bool.self, forKey: .live) ?? false
        self.slug = try container.decodeIfPresent(String.self, forKey: .slug)
        self.dataRev = try container.decodeIfPresent(Int64.self, forKey: .dataRev)
        self.app = try container.decodeIfPresent(String.self, forKey: .app)
        self.widget = try container.decodeIfPresent(String.self, forKey: .widget)
        self.sizes = try container.decodeIfPresent([String].self, forKey: .sizes)
    }

    /// The data's own time (D5): a live source's check, else the bot's write.
    public var dataTime: Int64 {
        if let checkedAt, checkedAt > self.updatedAt {
            return checkedAt
        }
        return self.updatedAt
    }
}

/// The keys (review decision 10): `<account id>|<bot>.<slug>` for a home card, so the widget follows the slug (a
/// re-post revives it) and the account's server and user (a new sign-in keeps it); `<account id>|app|<app>/<widget>`
/// for an Apps widget (pictures, phase P2b).
public enum RelayHomeKey {
    public static func card(account: String, bot: String, slug: String) -> String {
        return "\(account)|\(bot).\(slug)"
    }

    public static func app(account: String, app: String, widget: String) -> String {
        return "\(account)|app|\(app)/\(widget)"
    }

    /// The account a key belongs to (before the first `|`), nil for a malformed key.
    public static func account(of key: String) -> String? {
        guard let bar = key.firstIndex(of: "|") else {
            return nil
        }
        let account = String(key[..<bar])
        return account.isEmpty ? nil : account
    }
}

/// QA's simulated clock (the debug remote's `home op=age h=N`; docs/relay-home-widgets.md HOME-F11): the item as if
/// its data were `milliseconds` older (negative: newer, to undo an earlier age), so the footer's «Обновлено …» and its
/// stale colour can be checked without waiting hours. Only the debug remote calls it.
extension RelayHomeItem {
    public func aged(byMilliseconds milliseconds: Int64) -> RelayHomeItem {
        guard milliseconds != 0 else {
            return self
        }
        var item = self
        item.updatedAt = max(0, item.updatedAt - milliseconds)
        if let checkedAt = item.checkedAt {
            item.checkedAt = max(0, checkedAt - milliseconds)
        }
        return item
    }
}

extension RelayHomeCatalog {
    /// Every item `aged(byMilliseconds:)` (the debug remote's simulated clock); `writtenAt` stays.
    public func aged(byMilliseconds milliseconds: Int64) -> RelayHomeCatalog {
        guard milliseconds != 0 else {
            return self
        }
        var catalog = self
        catalog.items = catalog.items.map { $0.aged(byMilliseconds: milliseconds) }
        return catalog
    }
}
