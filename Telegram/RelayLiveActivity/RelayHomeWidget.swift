import SwiftUI
import WidgetKit
import AppIntents
import RelayHomeWidgetKit
import RelayHomeWidgetUI

// Home Screen widgets that bots build (docs/relay-home-widgets.md): one configurable kind for the Home Screen and one
// for the Lock Screen; the person picks the source in Edit Widget (an App Intent parameter over the App Group catalog
// the app writes).

// MARK: - The picker

@available(iOS 17.0, *)
struct RelayHomeItemEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = TypeDisplayRepresentation(name: "Widget")
    static var defaultQuery = RelayHomeItemQuery()

    var id: String
    var title: String
    var subtitle: String

    var displayRepresentation: DisplayRepresentation {
        return DisplayRepresentation(title: "\(self.title)", subtitle: "\(self.subtitle)")
    }

    init(id: String, title: String, subtitle: String) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
    }

    init(item: RelayHomeItem, catalog: RelayHomeCatalog) {
        var title = item.title
        if case let .icon(emoji)? = RelayHomeContent.make(item).visual {
            title = emoji + " " + title
        }
        // The bot and the value: two cards may share a title (two parcels), the value tells them apart.
        var subtitle = item.botName
        let line = RelayHomeContent.make(item).subtitleLine
        if !line.isEmpty {
            subtitle += " · " + line
        }
        if catalog.accounts.count > 1, let account = catalog.account(item.account) {
            subtitle += " · " + account.name
        }
        self.init(id: item.key, title: title, subtitle: subtitle)
    }
}

@available(iOS 17.0, *)
extension RelayHomeItemEntity {
    /// What `entities(for:)` answers for a key the catalog lacks (review decision 4): the widget then says «Виджет
    /// удалён» instead of falling back to the default.
    static let tombstoneId = "removed"

    /// The default: no card chosen yet.
    static let chooseId = "choose"

    static func choose(lang: String) -> RelayHomeItemEntity {
        return RelayHomeItemEntity(id: self.chooseId, title: RelayHomeStrings(lang: lang).russian ? "Выберите виджет" : "Choose a widget", subtitle: "")
    }

    static func tombstone(lang: String) -> RelayHomeItemEntity {
        return RelayHomeItemEntity(id: self.tombstoneId, title: RelayHomeStrings(lang: lang).removed, subtitle: "")
    }
}

@available(iOS 17.0, *)
struct RelayHomeItemQuery: EntityQuery {
    init() {
    }

    private func catalog() -> RelayHomeCatalog? {
        return RelayHomeStore.shared()?.readCatalog()
    }

    func entities(for identifiers: [RelayHomeItemEntity.ID]) async throws -> [RelayHomeItemEntity] {
        guard let catalog = self.catalog() else {
            // No catalog yet (the app never ran, a device build without the App Group): keep the stored choice (review
            // fix 10); the widget says «Откройте Relay».
            return identifiers.map { RelayHomeItemEntity(id: $0, title: $0, subtitle: "") }
        }
        return identifiers.map { key -> RelayHomeItemEntity in
            if key == RelayHomeItemEntity.chooseId {
                return RelayHomeItemEntity.choose(lang: catalog.lang)
            }
            return catalog.item(key).map { RelayHomeItemEntity(item: $0, catalog: catalog) } ?? (key == RelayHomeItemEntity.tombstoneId ? RelayHomeItemEntity.tombstone(lang: catalog.lang) : RelayHomeItemEntity(id: key, title: RelayHomeStrings(lang: catalog.lang).removed, subtitle: ""))
        }
    }

    func suggestedEntities() async throws -> [RelayHomeItemEntity] {
        guard let catalog = self.catalog(), !RelayHomeExtensionSync.lockState().locked else {
            return []
        }
        return RelayHomePicker.order(catalog.items).map { RelayHomeItemEntity(item: $0, catalog: catalog) }
    }

    /// No card by default (review decision 4, measured on the iOS 27 simulator 2026-12-15): the system does not store a
    /// default in the widget's configuration but asks again on every timeline, so an unedited widget followed whichever
    /// card was the default at the time; and with no default (nil) it took the first suggested card, which moves too.
    /// So the default is the fixed «choose» entity: an unedited widget asks the person to pick a card in Edit Widget.
    func defaultResult() async -> RelayHomeItemEntity? {
        let lang = RelayHomeStore.shared()?.readCatalog()?.lang ?? RelayHomeTimeline.systemLanguage()
        return RelayHomeItemEntity.choose(lang: lang)
    }
}

@available(iOS 17.0, *)
struct RelayHomeConfigIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Bot widget"
    static var description = IntentDescription("Shows a widget one of your bots made.")

    @Parameter(title: "Widget")
    var item: RelayHomeItemEntity?

    init() {
    }
}

// MARK: - Timeline

@available(iOS 17.0, *)
struct RelayHomeEntry: TimelineEntry {
    let date: Date
    let state: RelayHomeWidgetState
    let lang: String
    /// The tap's link (D6), nil: Relay opens as it was.
    let url: URL?
    /// The gallery's sample.
    let isPreview: Bool
    /// The location and the last row op's undo, for a list card with bindings (nil: none needed).
    var device: RelayHomeDeviceContext? = nil
}

@available(iOS 17.0, *)
enum RelayHomeTimeline {
    /// The gallery's sample (never real data): «📦 Посылка · В пути · 67%».
    static func sample(lang: String) -> RelayHomeEntry {
        let russian = RelayHomeStrings(lang: lang).russian
        // The eta says what it is (HOME-012: a bare «Чт» under the steps read as nothing).
        let fields = russian ? "{\"steps\":[\"Отправлена\",\"Сортировка\",\"В пути\",\"Доставлена\"],\"current\":2,\"eta\":\"Доставка в чт\"}" : "{\"steps\":[\"Shipped\",\"Sorting\",\"On the way\",\"Delivered\"],\"current\":2,\"eta\":\"Arrives Thu\"}"
        let now = Date()
        let item = RelayHomeItem(key: "sample", account: "", kind: .card, bot: "", botName: "", title: russian ? "Посылка" : "Parcel", placement: "home", template: "progress", fields: fields, visual: "{\"icon\":\"📦\"}", updatedAt: Int64(now.timeIntervalSince1970 * 1000.0) - 5 * 60 * 1000)
        return RelayHomeEntry(date: now, state: .item(item, picture: RelayHomePicture(light: nil, dark: nil, takenAt: nil)), lang: lang, url: nil, isPreview: true)
    }

    static func systemLanguage() -> String {
        return Locale.preferredLanguages.first ?? "en"
    }

    static func familyName(_ family: WidgetFamily) -> String {
        switch family {
        case .systemSmall:
            return "systemSmall"
        case .systemMedium:
            return "systemMedium"
        case .systemLarge:
            return "systemLarge"
        case .systemExtraLarge:
            return "systemExtraLarge"
        case .accessoryCircular:
            return "accessoryCircular"
        case .accessoryRectangular:
            return "accessoryRectangular"
        case .accessoryInline:
            return "accessoryInline"
        default:
            return "other"
        }
    }

    /// What the widget shows now (review decisions 3, 4, 10, 11): Relay's lock first, then the chosen card resolved
    /// over the app's catalog, the extension's fetched copy and the pending score taps.
    static func entry(key rawKey: String?, family: WidgetFamily, now: Date, location: Location? = nil) -> RelayHomeEntry {
        let key = rawKey == RelayHomeItemEntity.chooseId ? nil : rawKey
        guard let store = RelayHomeStore.shared(), let catalog = store.readCatalog() else {
            return RelayHomeEntry(date: now, state: key == nil ? .unconfigured : .openRelay, lang: self.systemLanguage(), url: nil, isPreview: false)
        }
        func entry(_ state: RelayHomeWidgetState, url: URL? = RelayHomeLink.open(account: nil, key: nil)) -> RelayHomeEntry {
            return RelayHomeEntry(date: now, state: state, lang: catalog.lang, url: url, isPreview: false)
        }
        if RelayHomeExtensionSync.isLocked(at: now) {
            return entry(.locked)
        }
        guard let key, key != RelayHomeItemEntity.tombstoneId else {
            return entry(key == nil ? (catalog.items.isEmpty ? .unconfigured : .choose) : .removed)
        }
        let account = RelayHomeKey.account(of: key)
        // The queue before the copy (HOME-014): the extension writes a score answer into the copy and only then takes
        // its ops out of the queue, so read in the other order a drawing never misses both.
        let overlay = store.readOverlay()
        let fetched = account.flatMap { store.readFetched(account: $0) }
        switch RelayHomeResolve.resolve(key: key, catalog: catalog, fetched: fetched, overlay: overlay) {
        case .signedOut:
            return entry(.signedOut)
        case .removed:
            return entry(.removed, url: RelayHomeLink.open(account: account, key: key))
        case let .item(item):
            let picture = (item.kind == .app || item.template == "snapshot") ? store.picture(key: key, family: self.familyName(family)) : RelayHomePicture(light: nil, dark: nil, takenAt: nil)
            var made = entry(.item(item, picture: picture), url: RelayHomeLink.open(account: account, key: key))
            if item.template == "list", let rows = RelayHomeRows.parse(item.fields) {
                // A bound list (docs/relay-location-widgets.md): the location (when it sorts or shows by distance) and
                // the undo; a tap on the small widget opens its first row's link (small widgets have no Links).
                let access = rows.needsLocation ? (location?.access ?? .notAsked) : .allowed
                let fix = rows.needsLocation ? location?.fix : nil
                let undo = store.readRowUndo().current(key: key, now: Int64(now.timeIntervalSince1970 * 1000.0))
                made.device = RelayHomeDeviceContext(access: access, fix: fix, undo: undo)
                if rows.needsLocation && access != .allowed {
                    made = RelayHomeEntry(date: made.date, state: made.state, lang: made.lang, url: RelayHomeLink.location(key: key), isPreview: false, device: made.device)
                } else if let first = rows.drawn(from: fix, cap: 1).first, first.row.link != nil {
                    made = RelayHomeEntry(date: made.date, state: made.state, lang: made.lang, url: RelayHomeLink.row(key: key, row: first.row.id), isPreview: false, device: made.device)
                }
            }
            return made
        }
    }

    /// The phone's location as a bound card sees it (read before drawing; nil: not asked for).
    struct Location {
        var access: RelayHomeLocationAccess
        var fix: RelayHomeLocationFix?
    }

    /// Whether the card behind `key` needs the location.
    static func needsLocation(key: String?) -> Bool {
        guard let key, let store = RelayHomeStore.shared(), let catalog = store.readCatalog() else {
            return false
        }
        let account = RelayHomeKey.account(of: key)
        let fetched = account.flatMap { store.readFetched(account: $0) }
        guard case let .item(item) = RelayHomeResolve.resolve(key: key, catalog: catalog, fetched: fetched, overlay: store.readOverlay()), item.template == "list" else {
            return false
        }
        return RelayHomeRows.parse(item.fields)?.needsLocation ?? false
    }

    /// Entries now and at the moments the drawing changes by itself (the stamp at midnight and when it goes stale, a
    /// note's «через N мин» minute by minute in its last hour, the auto-lock); the system asks again after 30 min, or
    /// 60 with a widget push token (review decision 7).
    static func timeline(key: String?, family: WidgetFamily, now: Date, location: Location? = nil) -> Timeline<RelayHomeEntry> {
        let first = self.entry(key: key, family: family, now: now, location: location)
        var moments: [Date] = []
        if let autolockAt = RelayHomeExtensionSync.lockState().autolockAt {
            moments.append(autolockAt)
        }
        if case let .item(item, picture) = first.state {
            let isPicture = item.kind == .app || item.template == "snapshot"
            let dataTime = isPicture ? (picture.takenAt ?? 0) : item.dataTime
            let staleAfter = isPicture ? Int(RelayHomeStamp.pictureStaleAfter) : item.staleAfter
            if let next = RelayHomeStamp.nextChange(dataTime: dataTime, staleAfter: staleAfter, now: now) {
                moments.append(next)
            }
            if let expiresAt = item.expiresAt {
                moments.append(Date(timeIntervalSince1970: Double(expiresAt) / 1000.0))
            }
            if case let .note(_, when?, _) = RelayHomeContent.make(item).body {
                // «через 21 мин» → «сейчас» → «5 мин назад» → «в 14:30»: each minute in the hour around it, and the
                // midnight that turns «завтра в» into «в» (HOME-009).
                moments.append(contentsOf: RelayHomeWhenText.moments(when: when, now: now))
            }
        }
        if let undo = first.device?.undo {
            // The undo goes when its time is up.
            moments.append(Date(timeIntervalSince1970: Double(undo.at + RelayHomeRowUndo.keepMs) / 1000.0 + 1))
        }
        var entries = [first]
        for moment in Set(moments).sorted() where moment > now && moment < now.addingTimeInterval(24 * 3600) {
            entries.append(self.entry(key: key, family: family, now: moment, location: location))
        }
        // A card drawn by distance asks again sooner (the system still decides: WidgetKit's daily budget).
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(self.nextTimeline(byDistance: location != nil))))
    }

    private static func nextTimeline(byDistance: Bool) -> TimeInterval {
        #if DEBUG
        if let seconds = RelayHomeExtensionSync.debugTimelineSeconds() {
            return seconds
        }
        #endif
        return byDistance ? 15 * 60 : 30 * 60
    }

    /// Before drawing: note the placement, fetch the card's account when its copy is old, send pending taps.
    static func prepare(key: String?, family: WidgetFamily, displaySize: CGSize) async {
        guard let store = RelayHomeStore.shared() else {
            return
        }
        let name = self.familyName(family)
        let placedKey = (key == RelayHomeItemEntity.tombstoneId || key == RelayHomeItemEntity.chooseId) ? nil : key
        await RelayHomeExtensionSync.shared.notePlacement(key: placedKey, family: name, width: Double(displaySize.width), height: Double(displaySize.height))
        await RelayHomeExtensionSync.shared.forgetSignedOut()
        guard let key = placedKey else {
            return
        }
        guard let catalog = store.readCatalog(), let accountId = RelayHomeKey.account(of: key), let account = catalog.account(accountId) else {
            return
        }
        await RelayHomeExtensionSync.shared.refresh(account: account, force: false)
        if !store.readOverlay().ops.isEmpty {
            await RelayHomeExtensionSync.shared.drain()
        }
    }
}

@available(iOS 17.0, *)
struct RelayHomeProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> RelayHomeEntry {
        return RelayHomeTimeline.sample(lang: RelayHomeStore.shared()?.readCatalog()?.lang ?? RelayHomeTimeline.systemLanguage())
    }

    func snapshot(for configuration: RelayHomeConfigIntent, in context: Context) async -> RelayHomeEntry {
        if context.isPreview && (configuration.item == nil || configuration.item?.id == RelayHomeItemEntity.chooseId) {
            return self.placeholder(in: context)
        }
        let location = await RelayHomeProvider.location(key: configuration.item?.id)
        return RelayHomeTimeline.entry(key: configuration.item?.id, family: context.family, now: Date(), location: location)
    }

    func timeline(for configuration: RelayHomeConfigIntent, in context: Context) async -> Timeline<RelayHomeEntry> {
        await RelayHomeTimeline.prepare(key: configuration.item?.id, family: context.family, displaySize: context.displaySize)
        let location = await RelayHomeProvider.location(key: configuration.item?.id)
        return RelayHomeTimeline.timeline(key: configuration.item?.id, family: context.family, now: Date(), location: location)
    }

    /// The location for a card that needs it (a fresh fix at most every few minutes; the stored one otherwise).
    static func location(key: String?) async -> RelayHomeTimeline.Location? {
        guard RelayHomeTimeline.needsLocation(key: key), let store = RelayHomeStore.shared() else {
            return nil
        }
        return await MainActor.run {
            RelayHomeWidgetLocation.shared
        }.locate(store: store)
    }
}

// MARK: - Buttons (iOS 17 App Intents in the extension)

@available(iOS 17.0, *)
struct RelayHomeRefreshIntent: AppIntent {
    static var title: LocalizedStringResource = "Refresh"
    static var isDiscoverable: Bool = false

    @Parameter(title: "Widget")
    var key: String

    init() {
    }

    init(key: String) {
        self.key = key
    }

    func perform() async throws -> some IntentResult {
        if let store = RelayHomeStore.shared(), let catalog = store.readCatalog(), let accountId = RelayHomeKey.account(of: self.key), let account = catalog.account(accountId) {
            await RelayHomeExtensionSync.shared.refresh(account: account, force: true)
        }
        return .result()
    }
}

@available(iOS 17.0, *)
struct RelayHomeScoreIntent: AppIntent {
    static var title: LocalizedStringResource = "Score"
    static var isDiscoverable: Bool = false

    @Parameter(title: "Widget")
    var key: String
    @Parameter(title: "Side")
    var side: Int
    @Parameter(title: "Delta")
    var delta: Int

    init() {
    }

    init(key: String, side: Int, delta: Int) {
        self.key = key
        self.side = side
        self.delta = delta
    }

    func perform() async throws -> some IntentResult {
        await RelayHomeExtensionSync.shared.score(key: self.key, side: self.side, delta: self.delta)
        return .result()
    }
}

@available(iOS 17.0, *)
enum RelayHomeWidgetButtons {
    static func live(lang: String) -> RelayHomeButtons {
        let russian = RelayHomeStrings(lang: lang).russian
        return RelayHomeButtons(refresh: { key, live in
        if live {
            // A phone-run source: only Relay can run it (D6), so the button opens Relay, which checks it.
            return AnyView(Link(destination: RelayHomeLink.open(account: RelayHomeKey.account(of: key), key: key, check: true)) {
                RelayHomeRefreshGlyph()
            }
            .accessibilityIdentifier("relay-home-refresh")
            .accessibilityLabel(russian ? "Обновить" : "Refresh"))
        }
        return AnyView(Button(intent: RelayHomeRefreshIntent(key: key)) {
            RelayHomeRefreshGlyph()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("relay-home-refresh")
        .accessibilityLabel(russian ? "Обновить" : "Refresh"))
    }, score: { key, side, delta, name in
        return AnyView(Button(intent: RelayHomeScoreIntent(key: key, side: side, delta: delta)) {
            RelayHomeScoreGlyph(delta: delta)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("relay-home-score-\(delta > 0 ? "plus" : "minus")-\(side)")
        .accessibilityLabel(russian ? "\(name), \(delta > 0 ? "плюс" : "минус") \(abs(delta) == 1 ? "один" : String(abs(delta)))" : "\(name), \(delta > 0 ? "plus" : "minus") \(abs(delta) == 1 ? "one" : String(abs(delta)))"))
        }, row: { key, op, title, undo, label in
            return AnyView(Button(intent: RelayHomeRowIntent(key: key, op: op, undo: undo)) {
                RelayHomeRowActionGlyph(title: title, undo: undo, on: op.set.map { !$0.isOn } ?? false)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(undo ? "relay-home-row-undo-\(op.row)" : "relay-home-row-action-\(op.row)")
            .accessibilityLabel(label))
        })
    }
}

// MARK: - Widgets

@available(iOS 17.0, *)
struct RelayHomeEntryView: View {
    let entry: RelayHomeEntry

    var body: some View {
        RelayHomeLayoutReader {
            RelayHomeWidgetView(state: self.entry.state, lang: self.entry.lang, lockDetails: false, now: self.entry.date, buttons: self.entry.isPreview ? .inert : RelayHomeWidgetButtons.live(lang: self.entry.lang))
                .environment(\.relayHomeDeviceContext, self.entry.device)
        }
        .widgetURL(self.entry.url)
    }
}

@available(iOS 17.0, *)
struct RelayHomeAccessoryEntryView: View {
    let entry: RelayHomeEntry

    var body: some View {
        RelayHomeLayoutReader {
            RelayHomeAccessoryView(state: self.entry.state, lang: self.entry.lang, now: self.entry.date)
        }
        .widgetURL(self.entry.url)
    }
}

@available(iOS 17.0, *)
struct RelayHomeWidget: Widget {
    static let kind = "org.relaychat.home"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: RelayHomeConfigIntent.self, provider: RelayHomeProvider()) { entry in
            RelayHomeEntryView(entry: entry)
        }
        .configurationDisplayName("Bot widget")
        .description("A widget one of your bots made: pick it after adding.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

/// The Lock Screen's kind (inline, circular, rectangular): the same cards, Apple's accessory styles.
@available(iOS 17.0, *)
struct RelayHomeLockWidget: Widget {
    static let kind = "org.relaychat.home.lock"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: RelayHomeConfigIntent.self, provider: RelayHomeProvider()) { entry in
            RelayHomeAccessoryEntryView(entry: entry)
        }
        .configurationDisplayName("Bot widget")
        .description("A widget one of your bots made: pick it after adding.")
        .supportedFamilies([.accessoryInline, .accessoryCircular, .accessoryRectangular])
    }
}
