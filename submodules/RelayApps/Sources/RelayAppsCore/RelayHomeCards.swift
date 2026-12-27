import Foundation
import RelayHomeWidgetKit
#if canImport(WidgetKit)
import WidgetKit
#endif

/// One account's home cards (docs/relay-home-widgets.md, review decision 5): the cards bots made for the Home Screen,
/// a collection of their own on the server (`GET /v1/home`, the `home_changed` event), never mixed with the Hub. The
/// store keeps the server's list in memory; the App Group catalog (`RelayHomeCatalogWriter`) is its only copy on disk.
/// One per account (`store(for:)`); unit-testable with any `RelayPluginTransport`.
@MainActor
public final class RelayHomeCardsStore {
    private static var stores: [RelayAppsAccountKey: RelayHomeCardsStore] = [:]

    public static func store(account: RelayAppsAccountKey, transport: @autoclosure () -> RelayPluginTransport) -> RelayHomeCardsStore {
        if let existing = self.stores[account] {
            return existing
        }
        let store = RelayHomeCardsStore(account: account, transport: transport())
        self.stores[account] = store
        return store
    }

    public static func store(for manager: RelayAppsManager) -> RelayHomeCardsStore {
        return self.store(account: manager.account, transport: manager.transport)
    }

    public static func existing(account: RelayAppsAccountKey) -> RelayHomeCardsStore? {
        return self.stores[account]
    }

    /// `custom_org.relaychat.browser_home_changed`.
    public static let changedEvent = RelayHomeServer.changedEvent


    public let account: RelayAppsAccountKey
    let transport: RelayPluginTransport

    /// The server's cards, keyed by the account record (`RelayHomeCatalogWriter` re-keys them by the stable account id).
    public private(set) var items: [RelayHomeItem] = []
    public private(set) var rev: Int64 = 0
    /// The server has home widgets (plugin 0.18.0): nil before the first answer.
    public private(set) var featureEnabled: Bool?
    public private(set) var lastPull: Date?
    public private(set) var lastError: String?

    private var pulling = false
    private var pullAgain = false
    private var observers: [Int: @MainActor () -> Void] = [:]
    private var nextObserver = 0

    init(account: RelayAppsAccountKey, transport: RelayPluginTransport) {
        self.account = account
        self.transport = transport
    }

    public func addObserver(_ changed: @escaping @MainActor () -> Void) -> Int {
        let token = self.nextObserver
        self.nextObserver += 1
        self.observers[token] = changed
        return token
    }

    public func removeObserver(_ token: Int) {
        self.observers[token] = nil
    }

    private func notify() {
        for observer in self.observers.values {
            observer()
        }
        RelayHomeCatalogWriter.shared.cardsChanged()
    }

    public func item(bot: String, slug: String) -> RelayHomeItem? {
        return self.items.first(where: { $0.bot == bot && $0.slug == slug })
    }

    // MARK: Server

    /// The `home_changed` event: the list is small, so any change pulls it (coalesced).
    public func handleEvent(data: Data) {
        self.pull(reason: "event")
    }

    public func pull(reason: String) {
        Task { @MainActor in
            await self.pullNow(reason: reason)
        }
    }

    public func pullNow(reason: String) async {
        if self.pulling {
            self.pullAgain = true
            return
        }
        self.pulling = true
        var tapsSent = false
        repeat {
            self.pullAgain = false
            // Taps the widget queued go first, on every pass: a pull asked while one runs (`connected` during the
            // launch pull's wait) is a pass of this loop (HOME-008, review fix).
            if await self.flushTaps() {
                tapsSent = true
            }
            await self.pullOnce()
        } while self.pullAgain
        self.pulling = false
        if tapsSent {
            // After the pull: the catalog with the taps is written now (not after the writer's 1 s delay), and the
            // widget reloads only when it draws differently (review fix).
            RelayHomeCatalogWriter.shared.writeNow(reason: "taps-sent")
        }
    }

    // MARK: Scoreboard taps (HOME-008)

    /// Score taps the widget queued (`overlay.json`: made offline, or whose request the extension could not finish in its
    /// 1.5 s) are sent by the app too, at open and on reconnect (every pull: launch, foreground, `connected`). Before,
    /// only ↻ pressed online sent them. Each op keeps its `op_id` and the server takes an op once (it remembers the last
    /// 64 per card), so a tap the extension also sends never counts twice.
    @discardableResult
    func flushTaps() async -> Bool {
        guard let store = RelayHomeStore.shared(), let accountId = RelayHomeCatalogWriter.shared.account(recordId: self.account.rawValue)?.id else {
            return false
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        // Fresh ops only (the extension drops older ones), this account's, one batch of at most 50 per card per pass:
        // below the server's memory of the last 64 op ids, so a batch the extension sends meanwhile cannot make an op
        // count twice (review fix).
        let fresh = store.readOverlay().ops.filter { now - $0.at <= RelayHomeOverlay.maxAgeMs && RelayHomeLink.card(of: $0.key)?.account == accountId }
        var sent = false
        for key in Set(fresh.map(\.key)).sorted() {
            guard let card = RelayHomeLink.card(of: key) else {
                continue
            }
            let ops = Array(fresh.filter { $0.key == key }.prefix(RelayHomeServer.maxOpsPerCall))
            guard let answer = await self.transport.request(method: "POST", path: "v1/home/widgets/\(card.bot)/\(card.slug)/action", body: RelayHomeServer.opsBody(ops), timeout: 10) else {
                continue
            }
            switch RelayHomeServer.actionResult(status: answer.status, body: answer.body) {
            case let .done(result):
                // Under the queue's lock: the extension may queue a tap meanwhile.
                store.mutateOverlay { $0.ops.removeAll(where: { result.done.contains($0.opId) }) }
                sent = true
            case .rejected:
                let sentIds = Set(ops.map(\.opId))
                store.mutateOverlay { $0.ops.removeAll(where: { sentIds.contains($0.opId) }) }
                sent = true
            case .retry:
                break
            }
        }
        return sent
    }

    private func pullOnce() async {
        guard let answer = await self.transport.request(method: "GET", path: "v1/home", body: nil, timeout: 15) else {
            self.lastError = "no answer"
            return
        }
        self.lastPull = Date()
        switch answer.status {
        case 200:
            guard let list = RelayHomeServer.decodeList(answer.body, account: self.account.rawValue) else {
                self.lastError = "bad list"
                return
            }
            self.lastError = nil
            let changed = list.items != self.items || self.featureEnabled != true
            self.featureEnabled = true
            self.rev = list.rev
            self.items = list.items
            if changed {
                self.notify()
            }
        case 404:
            // An older server without home widgets.
            self.lastError = nil
            let changed = self.featureEnabled != false || !self.items.isEmpty
            self.featureEnabled = false
            self.items = []
            if changed {
                self.notify()
            }
        default:
            self.lastError = "status \(answer.status)"
        }
    }

    /// The person removes a card (review decision 13): `DELETE /v1/home/widgets/{bot}/{slug}`. True when it is gone.
    public func remove(bot: String, slug: String) async -> Bool {
        guard let answer = await self.transport.request(method: "DELETE", path: "v1/home/widgets/\(bot)/\(slug)", body: nil, timeout: 15) else {
            return false
        }
        guard answer.status == 200 || answer.status == 204 || answer.status == 404 else {
            return false
        }
        self.items.removeAll(where: { $0.bot == bot && $0.slug == slug })
        self.notify()
        return true
    }

    public func debugState() -> [String: Any] {
        return [
            "account": self.account.rawValue,
            "feature": self.featureEnabled.map { $0 ? "on" : "off" } ?? "unknown",
            "rev": self.rev,
            "items": self.items.map { ["key": $0.key, "title": $0.title, "template": $0.template ?? "", "updated_at": $0.updatedAt] },
            "last_pull": self.lastPull.map { $0.timeIntervalSince1970 } ?? 0,
            "last_error": self.lastError ?? "",
        ]
    }
}

/// Writes the App Group catalog from every signed-in account's home cards and reloads the widgets whose card changed
/// (docs/relay-home-widgets.md, D4/D5 and review decisions 3, 4, 10). The Relay adapter tells it the accounts and the
/// language; it is the catalog's only writer.
@MainActor
public final class RelayHomeCatalogWriter {
    public static let shared = RelayHomeCatalogWriter()

    /// The two widget kinds the extension declares (Telegram/RelayLiveActivity/RelayHomeWidget.swift).
    public static let kinds = ["org.relaychat.home", "org.relaychat.home.lock"]

    /// Every signed-in account (record id → stable account), set by the adapter.
    public private(set) var accounts: [RelayHomeAccount] = []
    public private(set) var lang: String = "en"
    public private(set) var lastWrite: Date?
    public private(set) var lastReload: (at: Date, reason: String)?
    /// Store injected by tests; the App Group's otherwise.
    var storeOverride: RelayHomeStore?
    private var pending = false

    private var store: RelayHomeStore? {
        return self.storeOverride ?? RelayHomeStore.shared()
    }

    /// The account list is real: MattermostSync reported a start, a stop or an expiry, or a non-empty list. Until then
    /// nothing is written, so a launch whose syncs have not started yet never writes a catalog without accounts (every
    /// placed widget would say «Нет доступа», review fix 6).
    public private(set) var accountsKnown = false
    /// The debug remote's simulated clock (`home op=age h=N`, debug builds only): the cards' data written this much
    /// older; 0 in every release build (nothing else sets it).
    public var debugAgeMilliseconds: Int64 = 0

    /// `confirmed`: from MattermostSync's account hook (an empty list then means everyone signed out).
    public func setAccounts(_ accounts: [RelayHomeAccount], confirmed: Bool) {
        if confirmed || !accounts.isEmpty {
            self.accountsKnown = true
        }
        guard accounts != self.accounts else {
            return
        }
        self.accounts = accounts
        self.schedule(reason: "accounts")
    }

    public func setLanguage(_ lang: String) {
        guard lang != self.lang else {
            return
        }
        self.lang = lang
        self.schedule(reason: "language")
    }

    func cardsChanged() {
        self.schedule(reason: "cards")
    }

    /// Writes at most once a second (several stores answer together at launch).
    private func schedule(reason: String) {
        guard !self.pending else {
            return
        }
        self.pending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self.pending = false
            self.writeNow(reason: reason)
        }
    }

    /// The catalog for the accounts: a loaded store's cards, else the cards the previous catalog had for that account
    /// (an account whose session has not started this launch keeps its widgets). Signed-out accounts drop out. Pure.
    static func compose(accounts: [RelayHomeAccount], loaded: [String: [RelayHomeItem]], previous: RelayHomeCatalog?, lang: String, now: Date, debugAgeMilliseconds: Int64 = 0) -> RelayHomeCatalog {
        var items: [RelayHomeItem] = []
        for account in accounts {
            if let cards = loaded[account.recordId] {
                for card in cards {
                    var item = card.aged(byMilliseconds: debugAgeMilliseconds)
                    item.account = account.id
                    item.key = RelayHomeKey.card(account: account.id, bot: card.bot, slug: card.slug ?? "")
                    items.append(item)
                }
            } else if let previous {
                items.append(contentsOf: previous.items.filter { $0.account == account.id })
            }
        }
        return RelayHomeCatalog(writtenAt: Int64(now.timeIntervalSince1970 * 1000.0), accounts: accounts, items: items, lang: lang)
    }

    /// The keys whose drawing changes between two catalogs (a card's data, a removal, its account signing out).
    static func changedKeys(old: RelayHomeCatalog?, new: RelayHomeCatalog) -> Set<String> {
        var oldByKey: [String: RelayHomeItem] = [:]
        for item in old?.items ?? [] {
            oldByKey[item.key] = item
        }
        var changed = Set<String>()
        for item in new.items where oldByKey[item.key] != item {
            changed.insert(item.key)
        }
        let newKeys = Set(new.items.map(\.key))
        for key in oldByKey.keys where !newKeys.contains(key) {
            changed.insert(key)
        }
        return changed
    }

    public func writeNow(reason: String) {
        guard let store = self.store, self.accountsKnown else {
            return
        }
        var loaded: [String: [RelayHomeItem]] = [:]
        for account in self.accounts {
            if let cards = RelayHomeCardsStore.existing(account: RelayAppsAccountKey(account.recordId)), cards.featureEnabled != nil {
                loaded[account.recordId] = cards.items
            }
        }
        let previous = store.readCatalog()
        let catalog = RelayHomeCatalogWriter.compose(accounts: self.accounts, loaded: loaded, previous: previous, lang: self.lang, now: Date(), debugAgeMilliseconds: self.debugAgeMilliseconds)
        let changed = RelayHomeCatalogWriter.changedKeys(old: previous, new: catalog)
        let accountsChanged = previous?.accounts != catalog.accounts || previous?.lang != catalog.lang
        if !changed.isEmpty || accountsChanged || previous == nil {
            store.writeCatalog(catalog)
            self.lastWrite = Date()
            // Pictures of cards no longer in the catalog (removed, or a signed-out account's: D10) leave the device;
            // `relay-home` survives launches now (it was swept at every launch before, review fix).
            var shots = store.readShotIndex()
            let gone = shots.prune(keep: Set(catalog.items.map(\.key)))
            if !gone.isEmpty {
                store.writeShotIndex(shots)
                for file in gone {
                    try? FileManager.default.removeItem(at: store.shotsDirectory.appendingPathComponent(file))
                }
            }
        }
        // Reload only when a placed widget draws differently (the budget, review decision 7): placed keys come from
        // the extension (`placed.json`, also widgets that took the default).
        let placed = store.readPlaced().current(now: Int64(Date().timeIntervalSince1970 * 1000.0))
        if accountsChanged || !changed.isDisjoint(with: placed) || (previous == nil && !placed.isEmpty) {
            self.reload(reason: reason)
        }
    }

    /// At foreground: score taps still waiting (made offline) get sent by the extension's next timeline, so ask for one
    /// (review fix 11).
    public func reloadIfTapsPending() {
        guard let store = self.store, !store.readOverlay().ops.isEmpty else {
            return
        }
        self.reload(reason: "pending-taps")
    }

    public func reload(reason: String) {
        self.lastReload = (Date(), reason)
        #if canImport(WidgetKit)
        for kind in RelayHomeCatalogWriter.kinds {
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
        }
        #endif
    }


    /// The stable account of a record id.
    public func account(recordId: String) -> RelayHomeAccount? {
        return self.accounts.first(where: { $0.recordId == recordId })
    }

    public func debugState() -> [String: Any] {
        let store = self.store
        let catalog = store?.readCatalog()
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        return [
            "accounts": self.accounts.map { ["id": $0.id, "record": $0.recordId, "name": $0.name] },
            "lang": self.lang,
            "catalog_items": catalog?.items.map { $0.key } ?? [],
            "catalog_written_at": catalog?.writtenAt ?? 0,
            "placed": Array(store?.readPlaced().current(now: now) ?? []).sorted(),
            "overlay_ops": store?.readOverlay().ops.count ?? 0,
            "last_reload": self.lastReload.map { ["at": $0.at.timeIntervalSince1970, "reason": $0.reason] as [String: Any] } ?? [:],
            "app_group": store != nil,
        ]
    }
}
