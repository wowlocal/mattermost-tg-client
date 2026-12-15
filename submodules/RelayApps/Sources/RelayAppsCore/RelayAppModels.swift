import Foundation

/// One version of an app as the plugin lists it (`GET /v1/apps`).
public struct RelayAppVersionInfo: Codable, Equatable {
    public var id: String
    public var createdAt: Int64
    public var size: Int
    public var files: Int
    public var message: String?
    /// The version a rollback copied.
    public var from: String?
}

/// An app as the plugin lists it: what the Apps tab shows and the head the device keeps cached.
public struct RelayAppSummary: Codable, Equatable {
    public var id: String
    public var name: String
    public var icon: String?
    public var color: String?
    public var botUserId: String
    public var botUsername: String?
    public var botDisplayName: String?
    public var channelId: String
    /// Empty before the bot's first push.
    public var head: String?
    public var versions: [RelayAppVersionInfo]?
    public var createdAt: Int64
    public var updatedAt: Int64
    public var dataEtag: String?
    public var dataUpdatedAt: Int64?
    /// The bot's setting for the app's icon tile (`PATCH /v1/apps/{id} {show_icon}`, plugin 0.9.3): false hides it
    /// (the app keeps its page and its widgets open it), true shows it whatever the manifest says, nil: the manifest.
    public var showIcon: Bool?
    /// The bot's open mode for the app's tiles (`PATCH /v1/apps/{id} {open_mode}`, plugin 0.12.0): `expand` or
    /// `fullscreen`; nil: the manifest's (docs/relay-apps-layout.md).
    public var openMode: String?

    public var botName: String {
        if let name = self.botDisplayName, !name.isEmpty {
            return name
        }
        return self.botUsername ?? "Bot"
    }

    public var headVersion: String? {
        guard let head = self.head, !head.isEmpty else {
            return nil
        }
        return head
    }

    static func decodeList(_ data: Data) -> [RelayAppSummary]? {
        return self.decodeListAndLayout(data)?.apps
    }

    /// The list and the bots' layouts of the tab that come with it (plugin 0.12.0; none before, or when no bot set
    /// one).
    static func decodeListAndLayout(_ data: Data) -> (apps: [RelayAppSummary], layouts: [RelayAppsBotLayout])? {
        struct List: Decodable {
            var apps: [RelayAppSummary]
        }
        struct WithLayouts: Decodable {
            var layouts: [RelayAppsBotLayout]?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let list = try? decoder.decode(List.self, from: data) else {
            return nil
        }
        // Layouts this build cannot read leave the list alone.
        return (list.apps, (try? decoder.decode(WithLayouts.self, from: data))?.layouts ?? [])
    }
}

/// One immutable whole-app snapshot (`GET /v1/apps/{id}/versions/{ver}`), files decoded.
public final class RelayAppSnapshot {
    public let app: String
    public let version: String
    public let files: [String: Data]

    init(app: String, version: String, files: [String: Data]) {
        self.app = app
        self.version = version
        self.files = files
    }

    /// Decodes the plugin's JSON (files base64).
    static func decode(_ data: Data) -> RelayAppSnapshot? {
        struct Raw: Decodable {
            var id: String
            var app: String
            var files: [String: Data]
        }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else {
            return nil
        }
        return RelayAppSnapshot(app: raw.app, version: raw.id, files: raw.files)
    }

    var totalBytes: Int {
        return self.files.values.reduce(0) { $0 + $1.count }
    }

    /// The version's `relay.json` (widgets), parsed once; an app without one has no widgets.
    public private(set) lazy var manifest: RelayAppManifest = {
        guard let raw = self.files[RelayAppManifest.fileName] else {
            return RelayAppManifest(widgets: [])
        }
        return RelayAppManifest.parse(raw, files: Set(self.files.keys)).manifest
    }()
}

/// A widget's size on the Apps tab's 4-column grid (docs/relay-agent-browser.md, "Widgets"): S is 2×2 cells, M 4×2,
/// L 4×4, as on the iOS home screen.
public enum RelayWidgetSize: String, Codable, CaseIterable, Comparable {
    case s, m, l

    /// Columns and rows of the icon grid the size takes.
    public var span: (columns: Int, rows: Int) {
        switch self {
        case .s: return (2, 2)
        case .m: return (4, 2)
        case .l: return (4, 4)
        }
    }

    public var title: String {
        switch self {
        case .s: return RelayAppsStrings.current.small
        case .m: return RelayAppsStrings.current.medium
        case .l: return RelayAppsStrings.current.large
        }
    }

    public static func < (lhs: RelayWidgetSize, rhs: RelayWidgetSize) -> Bool {
        return RelayWidgetSize.allCases.firstIndex(of: lhs)! < RelayWidgetSize.allCases.firstIndex(of: rhs)!
    }
}

/// One widget an app declares in its `relay.json`: a page of the app (its own HTML entry, the app's origin and
/// storage) shown inline in the Apps tab.
public struct RelayWidgetSpec: Codable, Equatable {
    public var id: String
    public var name: String
    /// The HTML file in the app's folder that renders the widget.
    public var entry: String
    public var sizes: [RelayWidgetSize]
    public var defaultSize: RelayWidgetSize
    /// The app route a tap opens ("/" by default).
    public var open: String
    /// Taps go to the widget's page (a button that logs a glass); other taps still open the app.
    public var interactive: Bool
    /// False: a tap on the widget opens nothing (`"opens": false`, or every widget of a widget-only app, `"page":
    /// false`); nil or true: it opens the app at `open`. Optional, as the four below, for `layout.json`.
    public var opens: Bool?
    /// A Telegram-format widget file (profile 1, SDK v1) beside `entry` (docs/relay-telegram-widgets.md, §4): what
    /// Telegram's native widget runtime draws when the widget runs natively (`RelayNativeWidgets.usesNative`).
    /// Optional, as the next three: `layout.json` keeps specs with synthesized Codable, and older files lack them.
    public var tgEntry: String?
    /// `web` (nil: the default) or `telegram`; only a widget with a `tg_entry` honours `telegram`.
    public var renderer: String?
    /// The app data key whose value (JSON, at most 1024 bytes) is the native widget's `publicData` (`data`).
    public var dataKey: String?
    /// The widget declares a `queries` handler: its `TelegramWidget.request` may reach the bot (`canQuery`).
    public var hasQueries: Bool?

    public init(id: String, name: String, entry: String, sizes: [RelayWidgetSize], defaultSize: RelayWidgetSize, open: String, interactive: Bool, opens: Bool? = nil, tgEntry: String? = nil, renderer: String? = nil, dataKey: String? = nil, hasQueries: Bool? = nil) {
        self.id = id
        self.opens = opens
        self.name = name
        self.entry = entry
        self.sizes = sizes
        self.defaultSize = defaultSize
        self.open = open
        self.interactive = interactive
        self.tgEntry = tgEntry
        self.renderer = renderer
        self.dataKey = dataKey
        self.hasQueries = hasQueries
    }

    /// A tap (on the tile, outside an interactive widget's controls, `relay.widget.open`, a link to another page of
    /// the app) opens the app. False for `"opens": false` and for every widget of a widget-only app (`"page": false`).
    public var opensApp: Bool {
        return self.opens != false
    }
}

/// `relay.json` at the top of an app's folder. The plugin validates it on push (400 bad_manifest) with the same rules;
/// the device skips what it cannot use instead of failing, so an old or hand-made version still opens.
///
/// A widget-only app (docs/relay-agent-browser.md, "Widget-only apps") says `"page": false`: it has no page (its
/// versions need no `index.html`), no icon on the Apps tab, and its widgets open nothing. One widget of an app with a
/// page may say `"opens": false` instead: a tap on it opens nothing, the app's icon still opens the app.
public struct RelayAppManifest: Equatable {
    public static let fileName = "relay.json"
    public static let maxWidgets = 4
    /// Bumped when `parse` reads more of a widget: the layout file's manifests read with an older parser are read
    /// again (`RelayAppsLayoutState.AppWidgets.parser`), so a head cached before keeps no stale spec. 2: `tg_entry`,
    /// `renderer`, `data`, `queries`. 3: `page`, `opens`. 4: `show_icon`. 5: `open_mode`, `card_height`.
    public static let parserRevision = 5

    public var widgets: [RelayWidgetSpec]
    /// False: a widget-only app (`"page": false`), with no page to open.
    public var page: Bool
    /// False (`"show_icon": false`): the app has no icon tile on the Apps tab while one of its widgets is there; it
    /// keeps its page, and its widgets open it (docs/relay-agent-browser.md, "Hidden app icons").
    public var showIcon: Bool
    /// `"open_mode"`: what a tap on the app's tiles does (docs/relay-apps-layout.md); nil: by the tile (a widget
    /// expands, an icon opens full screen).
    public var openMode: RelayAppOpenMode?
    /// `"card_height"`: the expanded card's height in points (240…900); nil: the default.
    public var cardHeight: Double?
    /// `"background"` (and the alias `"background_audio": true`): what the app's background tabs may do
    /// (docs/relay-background-tabs.md): `audio`, `keepalive`. Unknown names are skipped.
    public var background: Set<String>

    public init(widgets: [RelayWidgetSpec], page: Bool = true, showIcon: Bool = true, openMode: RelayAppOpenMode? = nil, cardHeight: Double? = nil, background: Set<String> = []) {
        self.widgets = widgets
        self.page = page
        self.showIcon = showIcon
        self.openMode = openMode
        self.cardHeight = cardHeight
        self.background = background
    }

    /// The background capabilities a device knows.
    public static let backgroundCapabilities: Set<String> = ["audio", "keepalive"]

    /// `"background"` / `"background_audio"` of a parsed relay.json: the known capabilities and what was wrong.
    static func parseBackground(_ object: [String: Any]) -> (Set<String>, [String]) {
        var result = Set<String>()
        var problems: [String] = []
        if let raw = object["background"] {
            if let list = raw as? [Any] {
                for item in list {
                    guard let name = item as? String else {
                        problems.append("background must be a list of names")
                        continue
                    }
                    if RelayAppManifest.backgroundCapabilities.contains(name) {
                        result.insert(name)
                    } else {
                        problems.append("background: unknown capability \(name)")
                    }
                }
            } else {
                problems.append("background must be a list of names (audio, keepalive)")
            }
        }
        if let raw = object["background_audio"] {
            if let flag = RelayAppManifest.jsonBool(raw) {
                if flag {
                    result.insert("audio")
                }
            } else {
                problems.append("background_audio must be true or false")
            }
        }
        return (result, problems)
    }

    public func widget(_ id: String) -> RelayWidgetSpec? {
        return self.widgets.first { $0.id == id }
    }

    static func validId(_ id: String) -> Bool {
        guard (1 ... 30).contains(id.count) else {
            return false
        }
        return id.unicodeScalars.allSatisfy { ("a" ... "z").contains($0) || ("0" ... "9").contains($0) || $0 == "-" }
    }

    /// The manifest and what was wrong with it (each problem as the plugin words it). `files`: the version's paths,
    /// so an entry that is not there is skipped.
    public static func parse(_ data: Data, files: Set<String>?) -> (manifest: RelayAppManifest, problems: [String]) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (RelayAppManifest(widgets: []), ["relay.json is not a JSON object"])
        }
        var problems: [String] = []
        // `page`: a JSON boolean (NSNumber from a bool literal); anything else keeps the page.
        var page = true
        if let raw = object["page"] {
            if let flag = RelayAppManifest.jsonBool(raw) {
                page = flag
            } else {
                problems.append("page must be true or false")
            }
        }
        // `show_icon`: a JSON boolean; anything else keeps the icon.
        var showIcon = true
        if let raw = object["show_icon"] {
            if let flag = RelayAppManifest.jsonBool(raw) {
                showIcon = flag
            } else {
                problems.append("show_icon must be true or false")
            }
        }
        // `open_mode`: "expand" or "fullscreen"; anything else: by the tile.
        var openMode: RelayAppOpenMode?
        if let raw = object["open_mode"] {
            if let text = raw as? String, let mode = RelayAppOpenMode(rawValue: text) {
                openMode = mode
            } else {
                problems.append("open_mode must be \"expand\" or \"fullscreen\"")
            }
        }
        var cardHeight: Double?
        if let raw = object["card_height"] {
            if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), (240.0 ... 900.0).contains(number.doubleValue) {
                cardHeight = number.doubleValue
            } else {
                problems.append("card_height must be a number of points from 240 to 900")
            }
        }
        let (background, backgroundProblems) = RelayAppManifest.parseBackground(object)
        problems.append(contentsOf: backgroundProblems)
        let needsWidget = (page ? [] : ["page: false needs at least one widget"]) + (showIcon ? [] : ["show_icon: false needs at least one widget"])
        guard let raw = object["widgets"] else {
            return (RelayAppManifest(widgets: [], page: page, showIcon: showIcon, openMode: openMode, cardHeight: cardHeight, background: background), problems + needsWidget)
        }
        guard let list = raw as? [Any] else {
            return (RelayAppManifest(widgets: [], page: page, showIcon: showIcon, openMode: openMode, cardHeight: cardHeight, background: background), problems + ["widgets must be a list"])
        }
        var widgets: [RelayWidgetSpec] = []
        for (index, item) in list.enumerated() {
            let at = "widgets[\(index)]"
            guard let w = item as? [String: Any] else {
                problems.append("\(at) must be an object")
                continue
            }
            guard let id = w["id"] as? String, RelayAppManifest.validId(id) else {
                problems.append("\(at).id must be 1 to 30 of a-z, 0-9 and -")
                continue
            }
            if widgets.contains(where: { $0.id == id }) {
                problems.append("\(at).id \(id) is used twice")
                continue
            }
            guard var entry = w["entry"] as? String, !entry.isEmpty else {
                problems.append("\(at).entry is required (the widget's HTML file)")
                continue
            }
            while entry.hasPrefix("/") {
                entry.removeFirst()
            }
            if let files, !files.contains(entry) {
                problems.append("\(at).entry \(entry) is not in the files")
                continue
            }
            var sizes: [RelayWidgetSize] = []
            if let rawSizes = w["sizes"] as? [Any] {
                for value in rawSizes {
                    if let text = value as? String, let size = RelayWidgetSize(rawValue: text.lowercased()), !sizes.contains(size) {
                        sizes.append(size)
                    } else {
                        problems.append("\(at).sizes must be among s, m, l")
                    }
                }
            }
            if sizes.isEmpty {
                problems.append("\(at).sizes needs at least one of s, m, l")
                continue
            }
            var defaultSize = sizes[0]
            if let text = w["default"] as? String {
                if let size = RelayWidgetSize(rawValue: text.lowercased()), sizes.contains(size) {
                    defaultSize = size
                } else {
                    problems.append("\(at).default must be one of its sizes")
                }
            }
            var open = (w["open"] as? String) ?? "/"
            if !open.hasPrefix("/") {
                open = "/" + open
            }
            let name = ((w["name"] as? String) ?? id).trimmingCharacters(in: .whitespacesAndNewlines)
            // The Telegram-format entry (docs/relay-telegram-widgets.md, §4.1): skipped, with the widget kept on its
            // web entry, when it is not a file of the version.
            var tgEntry: String?
            if var raw = w["tg_entry"] as? String, !raw.isEmpty {
                while raw.hasPrefix("/") {
                    raw.removeFirst()
                }
                if let files, !files.contains(raw) {
                    problems.append("\(at).tg_entry \(raw) is not in the files")
                } else {
                    tgEntry = raw
                }
            }
            var renderer: String?
            if let raw = w["renderer"] as? String {
                if raw == "web" || raw == "telegram" {
                    renderer = raw
                } else {
                    problems.append("\(at).renderer must be \"web\" or \"telegram\"")
                }
            }
            let dataKey = (w["data"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let hasQueries = (w["queries"] as? [String: Any]) != nil
            // `opens`: false, or a widget-only app, and a tap opens nothing (nil: it opens the app, as before).
            var opens: Bool? = page ? nil : false
            if let raw = w["opens"] {
                if let flag = RelayAppManifest.jsonBool(raw) {
                    if !flag {
                        opens = false
                    }
                } else {
                    problems.append("\(at).opens must be true or false")
                }
            }
            widgets.append(RelayWidgetSpec(id: id, name: String((name.isEmpty ? id : name).prefix(40)), entry: entry, sizes: sizes.sorted(), defaultSize: defaultSize, open: String(open.prefix(200)), interactive: (w["interactive"] as? Bool) ?? false, opens: opens, tgEntry: tgEntry, renderer: renderer, dataKey: dataKey, hasQueries: tgEntry == nil ? nil : hasQueries))
            if widgets.count == RelayAppManifest.maxWidgets, index < list.count - 1 {
                problems.append("an app has at most \(RelayAppManifest.maxWidgets) widgets")
                break
            }
        }
        if widgets.isEmpty {
            problems.append(contentsOf: needsWidget)
        }
        return (RelayAppManifest(widgets: widgets, page: page, showIcon: showIcon, openMode: openMode, cardHeight: cardHeight, background: background), problems)
    }

    /// A JSON `true` / `false` (JSONSerialization gives NSNumber for both bools and numbers: only a bool counts).
    static func jsonBool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }
}

/// The data a bot pushed for an app (`GET /v1/apps/{id}/data`): each key's value as JSON and when it came.
public struct RelayAppData {
    public struct Item {
        public var json: Data
        /// Unix ms.
        public var updatedAt: Int64
    }

    public var etag: String
    public var updatedAt: Int64
    public var items: [String: Item]

    static func decode(_ data: Data) -> RelayAppData? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        var items: [String: Item] = [:]
        for (key, value) in object["items"] as? [String: Any] ?? [:] {
            guard let entry = value as? [String: Any], let raw = entry["value"] else {
                continue
            }
            guard let json = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]) else {
                continue
            }
            items[key] = Item(json: json, updatedAt: (entry["updated_at"] as? NSNumber)?.int64Value ?? 0)
        }
        return RelayAppData(etag: object["etag"] as? String ?? "", updatedAt: (object["updated_at"] as? NSNumber)?.int64Value ?? 0, items: items)
    }

    /// `{etag, updated_at, items: {key: {value, updated_at}}}` for `/__data`.
    func indexJSON() -> Data {
        var parts: [String] = []
        for key in self.items.keys.sorted() {
            guard let item = self.items[key], let value = String(data: item.json, encoding: .utf8), let keyJSON = try? JSONSerialization.data(withJSONObject: key, options: [.fragmentsAllowed]), let keyString = String(data: keyJSON, encoding: .utf8) else {
                continue
            }
            parts.append("\(keyString):{\"value\":\(value),\"updated_at\":\(item.updatedAt)}")
        }
        let etag = (try? JSONSerialization.data(withJSONObject: self.etag, options: [.fragmentsAllowed])).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        return Data("{\"etag\":\(etag),\"updated_at\":\(self.updatedAt),\"items\":{\(parts.joined(separator: ","))}}".utf8)
    }
}

/// How long ago, short: "now", "5m", "3h", "2d".
public func relayAppAge(sinceMs: Int64, now: Date = Date()) -> String {
    let seconds = max(0, now.timeIntervalSince1970 - Double(sinceMs) / 1000.0)
    if seconds < 45 {
        return "now"
    } else if seconds < 3600 {
        return "\(max(1, Int((seconds / 60.0).rounded())))m"
    } else if seconds < 86400 {
        return "\(Int(seconds / 3600.0))h"
    } else {
        return "\(Int(seconds / 86400.0))d"
    }
}
