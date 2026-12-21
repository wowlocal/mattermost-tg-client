import Foundation

// The Hub's records as the device reads them (docs/relay-nav-activity-hub.md, §5.5): the person's list
// (`GET /v1/hub`), the `hub_changed` event, and what is kept on disk (`relay-hub/<account>/hub.json`).

/// A Hub tile's size: `s` = half the panel's width × 96 pt (two per row), `m` = the full width × 96 pt.
public enum RelayHubSize: String, Codable, CaseIterable, Equatable {
    case s
    case m

    public var title: String {
        return self == .s ? RelayAppsStrings.current.small : RelayAppsStrings.current.wide
    }
}

/// What a tap on a tile opens (§5.2): the bot's chat (the default), one of its posts, one of its apps (full screen, the
/// Hub closed first), or a link: a web page in the in-app browser unless its `open` says the system browser or an app
/// (kept as the URL's marker, `RelayLinkOpen`), or an app's own scheme.
public enum RelayHubLink: Equatable, Codable {
    case chat
    case post(String)
    case app(String, path: String?)
    case url(String)

    /// From the record's `link` object; anything unreadable is the chat.
    public init(json: Any?) {
        guard let object = json as? [String: Any] else {
            self = .chat
            return
        }
        if let post = object["post"] as? String, !post.isEmpty {
            self = .post(post)
        } else if let app = object["app"] as? String, !app.isEmpty {
            let path = object["path"] as? String
            self = .app(app.lowercased(), path: path?.isEmpty == true ? nil : path)
        } else if let url = object["url"] as? String, !url.isEmpty {
            // `open` (server plugin 0.23.0; docs/relay-inline-widgets.md, "Links") rides in the URL as its marker, so
            // the cached link keeps it in the same shape; a URL marked by the bot plugin for an older server already
            // has it. No `open` and no marker: Relay's in-app browser.
            if let open = RelayLinkOpen(value: object["open"]), RelayLinkOpen.split(url).open == nil {
                self = .url(RelayLinkOpen.marked(url, open: open))
            } else {
                self = .url(url)
            }
        } else {
            self = .chat
        }
    }

    public var json: [String: Any] {
        switch self {
        case .chat:
            return ["chat": true]
        case let .post(id):
            return ["post": id]
        case let .app(id, path):
            var out: [String: Any] = ["app": id]
            if let path {
                out["path"] = path
            }
            return out
        case let .url(url):
            return ["url": url]
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, value, path
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let value = try container.decodeIfPresent(String.self, forKey: .value) ?? ""
        switch kind {
        case "post":
            self = .post(value)
        case "app":
            self = .app(value, path: try container.decodeIfPresent(String.self, forKey: .path))
        case "url":
            self = .url(value)
        default:
            self = .chat
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .chat:
            try container.encode("chat", forKey: .kind)
        case let .post(id):
            try container.encode("post", forKey: .kind)
            try container.encode(id, forKey: .value)
        case let .app(id, path):
            try container.encode("app", forKey: .kind)
            try container.encode(id, forKey: .value)
            try container.encodeIfPresent(path, forKey: .path)
        case let .url(url):
            try container.encode("url", forKey: .kind)
            try container.encode(url, forKey: .value)
        }
    }
}

/// One widget a bot placed in the person's Hub: the list's meta (never the html, which is fetched by `htmlRev`) with
/// its data inline.
public struct RelayHubWidget: Equatable, Codable {
    /// `<bot_id>.<slug>`: stable across the bot's replaces.
    public var id: String
    public var bot: String
    public var botUsername: String
    public var botDisplayName: String
    /// The bot's DM with the person (the link `{chat: true}`).
    public var channelId: String
    public var slug: String
    public var title: String
    /// The bot's size, and the sizes it allows (the person may pick among them).
    public var size: RelayHubSize
    public var sizes: [RelayHubSize]
    public var link: RelayHubLink
    /// `stat` | `progress` | `list` when Hermes rendered the html from a template; `fields` its JSON text.
    public var template: String?
    public var fields: String?
    /// The card's leading picture (plugin 0.16.4): `{icon}` or `{chart}` as JSON text, nil when none.
    public var visual: String?
    /// The runtime's `publicData` (JSON text, at most 1024 bytes), nil when none.
    public var data: String?
    public var dataRev: Int64
    /// The html's revision (the html route's ETag).
    public var htmlRev: String
    /// Seconds after `updatedAt` when the tile dims.
    public var staleAfter: Double?
    public var expiresAt: Date?
    /// The relevance engine's opaque object (JSON text, ≤ 2 KB), stored and returned unchanged.
    public var relevance: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// The person muted the bot (the list flags its widgets; the panel hides them).
    public var muted: Bool
    /// A live card's source widget (plugin 0.16.6, docs/relay-hub-live.md), nil for a static card.
    public var live: RelayHubLiveBinding?
    /// When a device last confirmed the fields from the source (the server's `checked_at`, or this device's newer
    /// value as the store hands the widget out).
    public var checkedAt: Date?
    /// This device's state of a live card (needs the person, an error), set by the store; never from the server.
    public var liveCard: RelayHubLiveCard?

    public init(id: String, bot: String, botUsername: String = "", botDisplayName: String = "", channelId: String = "", slug: String, title: String = "", size: RelayHubSize = .s, sizes: [RelayHubSize]? = nil, link: RelayHubLink = .chat, template: String? = nil, fields: String? = nil, visual: String? = nil, data: String? = nil, dataRev: Int64 = 0, htmlRev: String = "", staleAfter: Double? = nil, expiresAt: Date? = nil, relevance: String? = nil, createdAt: Date, updatedAt: Date? = nil, muted: Bool = false, live: RelayHubLiveBinding? = nil, checkedAt: Date? = nil) {
        self.id = id
        self.bot = bot
        self.botUsername = botUsername
        self.botDisplayName = botDisplayName
        self.channelId = channelId
        self.slug = slug
        self.title = title
        self.size = size
        self.sizes = sizes ?? [size]
        self.link = link
        self.template = template
        self.fields = fields
        self.visual = visual
        self.data = data
        self.dataRev = dataRev
        self.htmlRev = htmlRev
        self.staleAfter = staleAfter
        self.expiresAt = expiresAt
        self.relevance = relevance
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.muted = muted
        self.live = live
        self.checkedAt = checkedAt
    }

    /// What a picture of the widget's state is keyed by: `dataRev`, and for a live card also its check time (a
    /// device's newer value does not move `dataRev`).
    public var pictureRev: Int64 {
        guard self.live != nil, let checkedAt = self.checkedAt else {
            return self.dataRev
        }
        return self.dataRev &* 1_000_003 &+ Int64((checkedAt.timeIntervalSince1970 * 1000.0).rounded())
    }

    /// `created_at` in ms: with the id, what a live card's local state belongs to.
    public var createdMs: Int64 {
        return Int64((self.createdAt.timeIntervalSince1970 * 1000.0).rounded())
    }

    /// The name the person knows the bot by.
    public var botName: String {
        if !self.botDisplayName.isEmpty {
            return self.botDisplayName
        }
        return self.botUsername.isEmpty ? self.bot : self.botUsername
    }

    /// What the runtime gets as `publicData`: the compact JSON text of `data` (plugin 0.13.0: a template widget's
    /// `data` mirrors its `fields` when only fields are sent; its html reads `publicData`), else a template widget's
    /// `fields`. Nil when over 1024 bytes (the runtime's limit).
    public var publicData: String? {
        let value = self.data ?? (self.template != nil ? self.fields : nil)
        guard let value, value.utf8.count <= 1024 else {
            return nil
        }
        return value
    }

    /// What identifies the widget's html: its `html_rev` within this incarnation. A removed widget's slug posted
    /// again starts `html_rev` (and `data_rev`) over, with a new `created_at`, so the html cache, the live view and
    /// the pictures key on both.
    public var revisionKey: String {
        return "\(Int64((self.createdAt.timeIntervalSince1970 * 1000.0).rounded()))-\(self.htmlRev)"
    }

    /// The person may pick another size.
    public var canResize: Bool {
        return Set(self.sizes).count > 1
    }

    public func isExpired(now: Date) -> Bool {
        guard let expiresAt else {
            return false
        }
        return expiresAt <= now
    }

    /// Older than `stale_after`: the tile dims.
    public func isStale(now: Date) -> Bool {
        guard let staleAfter, staleAfter > 0 else {
            return false
        }
        return now.timeIntervalSince(self.updatedAt) > staleAfter
    }

    /// When this widget's look changes by the clock alone (it goes stale, it expires), after `now`.
    public func nextClockChange(after now: Date) -> Date? {
        var dates: [Date] = []
        if let expiresAt, expiresAt > now {
            dates.append(expiresAt)
        }
        if let staleAfter, staleAfter > 0 {
            let staleAt = self.updatedAt.addingTimeInterval(staleAfter)
            if staleAt > now {
                dates.append(staleAt)
            }
        }
        return dates.min()
    }

    // MARK: Decoding the plugin's JSON

    /// A widget meta of `GET /v1/hub` (§5.5). Nil without a bot or slug.
    public static func decode(_ object: [String: Any]) -> RelayHubWidget? {
        guard let bot = RelayHubJSON.string(object["bot"]) ?? RelayHubJSON.string(object["bot_id"]), !bot.isEmpty, let slug = RelayHubJSON.string(object["slug"]), !slug.isEmpty else {
            return nil
        }
        let id = RelayHubJSON.string(object["id"]).flatMap { $0.isEmpty ? nil : $0 } ?? "\(bot).\(slug)"
        let size = RelayHubJSON.string(object["size"]).flatMap { RelayHubSize(rawValue: $0.lowercased()) } ?? .s
        var sizes = (object["sizes"] as? [Any])?.compactMap { RelayHubJSON.string($0).flatMap { RelayHubSize(rawValue: $0.lowercased()) } } ?? []
        if !sizes.contains(size) {
            sizes.insert(size, at: 0)
        }
        let created = RelayHubJSON.date(object["created_at"]) ?? Date(timeIntervalSince1970: 0)
        return RelayHubWidget(
            id: id,
            bot: bot,
            botUsername: RelayHubJSON.string(object["bot_username"]) ?? "",
            botDisplayName: RelayHubJSON.string(object["bot_display_name"]) ?? "",
            channelId: RelayHubJSON.string(object["channel_id"]) ?? "",
            slug: slug,
            title: RelayHubJSON.string(object["title"]) ?? "",
            size: size,
            sizes: sizes,
            link: RelayHubLink(json: object["link"]),
            template: RelayHubJSON.string(object["template"]).flatMap { $0.isEmpty ? nil : $0 },
            fields: RelayHubJSON.jsonText(object["fields"]),
            visual: RelayHubJSON.jsonText(object["visual"]),
            data: RelayHubJSON.jsonText(object["data"]),
            dataRev: RelayHubJSON.int64(object["data_rev"]) ?? 0,
            htmlRev: RelayHubJSON.rev(object["html_rev"]) ?? "",
            staleAfter: RelayHubJSON.double(object["stale_after"]),
            expiresAt: RelayHubJSON.date(object["expires_at"]),
            relevance: RelayHubJSON.jsonText(object["relevance"]),
            createdAt: created,
            updatedAt: RelayHubJSON.date(object["updated_at"]) ?? created,
            muted: (object["muted"] as? Bool) ?? false,
            live: RelayHubLiveBinding(json: object["live"]),
            checkedAt: RelayHubJSON.date(object["checked_at"])
        )
    }
}

/// A bot the person muted (§5.3): its widgets are hidden on every device; the footer unmutes it.
public struct RelayHubMutedBot: Equatable, Codable {
    public var bot: String
    public var name: String

    public init(bot: String, name: String) {
        self.bot = bot
        self.name = name
    }
}

/// The person's Hub as `GET /v1/hub` answers it.
public struct RelayHubList: Equatable {
    public var widgets: [RelayHubWidget]
    public var mutedBots: [RelayHubMutedBot]
    public var rev: Int64

    /// `{widgets, muted_bots, rev}`. `muted_bots` may list ids or `{id|bot, username?, display_name?}` objects; the
    /// names come from the objects, else from the bot's flagged widgets.
    public static func decode(_ data: Data) -> RelayHubList? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let widgets = (object["widgets"] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(RelayHubWidget.decode) }
        var muted: [RelayHubMutedBot] = []
        for entry in (object["muted_bots"] as? [Any]) ?? (object["muted"] as? [Any]) ?? [] {
            var bot: String?
            var name = ""
            if let id = entry as? String {
                bot = id
            } else if let item = entry as? [String: Any] {
                bot = RelayHubJSON.string(item["id"]) ?? RelayHubJSON.string(item["bot"]) ?? RelayHubJSON.string(item["user_id"])
                name = RelayHubJSON.string(item["display_name"]) ?? RelayHubJSON.string(item["bot_display_name"]) ?? RelayHubJSON.string(item["username"]) ?? ""
            }
            guard let bot, !bot.isEmpty, !muted.contains(where: { $0.bot == bot }) else {
                continue
            }
            if name.isEmpty, let widget = widgets.first(where: { $0.bot == bot }) {
                name = widget.botName
            }
            muted.append(RelayHubMutedBot(bot: bot, name: name.isEmpty ? bot : name))
        }
        // A widget flagged muted whose bot the list forgot to name: muted all the same.
        for widget in widgets where widget.muted && !muted.contains(where: { $0.bot == widget.bot }) {
            muted.append(RelayHubMutedBot(bot: widget.bot, name: widget.botName))
        }
        return RelayHubList(widgets: widgets, mutedBots: muted, rev: RelayHubJSON.int64(object["rev"]) ?? 0)
    }
}

/// `custom_org.relaychat.browser_hub_changed {bot, slug, id, kind: post|update|remove|mute, rev, data_rev?, data?,
/// fields?, html_rev?, meta?}` (plugin 0.13.0: `rev` moves on every write the person sees, data ticks included; `data`
/// and `fields` are inline when the data changed; `meta: true` when the record's other fields changed).
public struct RelayHubChange: Equatable {
    public enum Kind: String {
        case post
        case update
        case remove
        case mute
        case unknown
    }

    public var bot: String
    public var slug: String
    public var kind: Kind
    public var rev: Int64?
    public var dataRev: Int64?
    /// Present in the event (a JSON `null` clears it): JSON text, or nil for null.
    public var data: String??
    public var fields: String??
    public var htmlRev: String?
    /// Title, size, link, expiry, staleness, relevance or template changed: the list has them.
    public var meta: Bool
    /// A device's live check (plugin 0.16.6): when it confirmed the fields. Such events carry no `rev`.
    public var checkedAt: Date?

    public var id: String {
        return "\(self.bot).\(self.slug)"
    }

    public init(bot: String, slug: String, kind: Kind, rev: Int64? = nil, dataRev: Int64? = nil, data: String?? = .none, fields: String?? = .none, htmlRev: String? = nil, meta: Bool = false) {
        self.bot = bot
        self.slug = slug
        self.kind = kind
        self.rev = rev
        self.dataRev = dataRev
        self.data = data
        self.fields = fields
        self.htmlRev = htmlRev
        self.meta = meta
    }

    public static func decode(_ data: Data) -> RelayHubChange? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let bot = RelayHubJSON.string(object["bot"]) ?? RelayHubJSON.string(object["bot_id"]) ?? ""
        let slug = RelayHubJSON.string(object["slug"]) ?? ""
        var change = RelayHubChange(bot: bot, slug: slug, kind: Kind(rawValue: (RelayHubJSON.string(object["kind"]) ?? "").lowercased()) ?? .unknown)
        change.rev = RelayHubJSON.int64(object["rev"])
        change.dataRev = RelayHubJSON.int64(object["data_rev"])
        if object.keys.contains("data") {
            change.data = .some(RelayHubJSON.jsonText(object["data"]))
        }
        if object.keys.contains("fields") {
            change.fields = .some(RelayHubJSON.jsonText(object["fields"]))
        }
        change.htmlRev = RelayHubJSON.rev(object["html_rev"])
        change.meta = (object["meta"] as? Bool) ?? false
        change.checkedAt = RelayHubJSON.date(object["checked_at"])
        return change
    }
}

/// Reading the plugin's loosely typed JSON.
enum RelayHubJSON {
    static func string(_ value: Any?) -> String? {
        if let value = value as? String {
            return value
        }
        if let value = value as? NSNumber {
            return value.stringValue
        }
        return nil
    }

    static func int64(_ value: Any?) -> Int64? {
        if let value = value as? NSNumber {
            return value.int64Value
        }
        if let value = value as? String {
            return Int64(value)
        }
        return nil
    }

    static func double(_ value: Any?) -> Double? {
        if let value = value as? NSNumber {
            return value.doubleValue
        }
        if let value = value as? String {
            return Double(value)
        }
        return nil
    }

    /// A revision (number or string), without an ETag's quotes.
    static func rev(_ value: Any?) -> String? {
        guard var text = self.string(value), !text.isEmpty else {
            return nil
        }
        if text.hasPrefix("W/") {
            text.removeFirst(2)
        }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// Milliseconds since 1970 (the plugin's timestamps), seconds when small, or an ISO 8601 string.
    static func date(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            let raw = number.doubleValue
            if raw <= 0 {
                return nil
            }
            return Date(timeIntervalSince1970: raw > 100_000_000_000 ? raw / 1000.0 : raw)
        }
        if let text = value as? String, !text.isEmpty {
            if let number = Double(text) {
                return self.date(NSNumber(value: number))
            }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) {
                return date
            }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: text)
        }
        return nil
    }

    /// A JSON value as its text (`data`, `fields`, `relevance`); nil for absent or null.
    static func jsonText(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else {
            return nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
