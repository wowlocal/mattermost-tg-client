import Foundation
import UIKit

/// The person's Hub on this device (docs/relay-nav-activity-hub.md, §5.4): the widgets bots placed for them, kept in
/// step with the plugin and on disk so the panel opens at once and offline.
///
/// - Gated on the plugin's `hub` feature (`GET /v2/config` `features`): without it there is no Hub (no pull, no hint,
///   no menu row), and the last answer is kept on disk so a launch starts from it.
/// - Pulls `GET /v1/hub` at launch, on the WebSocket's hello, on return to the foreground, on the `hub_changed` event
///   (unless the event carried all of the change: a data tick applies inline) and when the panel opens.
/// - Fetches each widget's html by its `html_rev` (`GET /v1/hub/widgets/{bot}/{slug}/html`), never in the list.
/// - Keeps `relay-hub/<account>/hub.json`, `layout.json` (the person's order and sizes, local to this device) and
///   `html/<id>-<rev>.html`; the widget host keeps `pictures/`.
/// - The person's Remove (`DELETE /v1/hub/widgets/{bot}/{slug}`) and Mute (`PUT /v1/hub/mute`) apply here at once and
///   on the server for every device.
///
/// One per account (`store(account:transport:)`); unit-testable with any `RelayPluginTransport` and a directory.
@MainActor
public final class RelayHubStore {
    private static var stores: [RelayAppsAccountKey: RelayHubStore] = [:]

    /// The account's store; the first call makes it with `transport`.
    public static func store(account: RelayAppsAccountKey, transport: @autoclosure () -> RelayPluginTransport) -> RelayHubStore {
        if let existing = self.stores[account] {
            return existing
        }
        let store = RelayHubStore(account: account, transport: transport())
        self.stores[account] = store
        return store
    }

    /// The store of the apps manager's account, on the manager's transport.
    public static func store(for manager: RelayAppsManager) -> RelayHubStore {
        let store = self.store(account: manager.account, transport: manager.transport)
        // Live cards run the manager's widgets (docs/relay-hub-live.md).
        RelayHubLiveRunner.attach(manager: manager, store: store)
        return store
    }

    public static func existing(account: RelayAppsAccountKey) -> RelayHubStore? {
        return self.stores[account]
    }

    /// `custom_org.relaychat.browser_hub_changed`.
    public static let changedEvent = "custom_org.relaychat.browser_hub_changed"
    /// The plugin's feature name in `/v2/config` `features` (and the commands' features).
    public static let feature = "hub"
    /// Live cards' device writes (`PUT …/live`, plugin 0.16.6).
    public static let liveFeatureName = "hub_live"

    public let account: RelayAppsAccountKey
    let transport: RelayPluginTransport
    let directory: URL
    private let now: () -> Date

    /// The plugin's `hub` feature: nil before the first answer (and no answer on disk).
    public private(set) var featureEnabled: Bool?
    /// Every widget the list had (muted ones flagged), with its data, as the server has them.
    private(set) var records: [RelayHubWidget] = []
    /// Every widget the list had (muted ones flagged), with its data, and a live card's newer value from this device
    /// applied (docs/relay-hub-live.md §1): what the cards, the composition and the relevance engine read.
    public var widgets: [RelayHubWidget] {
        return self.records.map(self.applyLive)
    }
    /// This device's state of each live card, by widget id (`live.json`).
    private(set) var liveStates: [String: RelayHubLiveLocal] = [:]
    /// The plugin's `hub_live` feature (0.16.6): live checks go to the server; without it they stay on this device.
    public private(set) var liveFeature = false
    public private(set) var mutedBots: [RelayHubMutedBot] = []
    /// The person's monotonic Hub revision, and the one they saw when they last opened the Hub.
    public private(set) var rev: Int64 = 0
    public private(set) var seenRev: Int64 = 0
    public private(set) var layout = RelayHubLayoutState()
    public private(set) var lastSync: Date?
    public private(set) var lastSyncFailed = false
    private var lastConfig: Date?
    /// Recent events (DEBUG state).
    public private(set) var log: [String] = []

    /// The relevance provider; the shared one unless a test sets its own.
    public var relevance: RelayWidgetRelevance?
    private var effectiveRelevance: RelayWidgetRelevance {
        return self.relevance ?? RelayWidgetRelevanceProviders.provider
    }

    private var observers: [Int: @MainActor () -> Void] = [:]
    /// Observers that run before the others (the relevance engine's input sync): a surface that composes on the same
    /// change then reads verdicts of the widgets as they are now, not "no spec" for a card the engine has not met yet.
    private var earlyObservers: Set<Int> = []
    private var nextObserver = 0
    private var pulling = false
    private var pullAgain = false
    /// The reason the next coalesced pull runs with: a config reason (launch, hello, foreground) wins.
    private var pullAgainReason: String?
    private var pullWaiters: [CheckedContinuation<Void, Never>] = []
    private var htmlFetches: [String: Task<String?, Never>] = [:]
    /// The person's Removes not yet confirmed by a list without the widget (at most a minute): a list read before the
    /// DELETE landed does not bring the tile back.
    private var removedLocally: [String: Date] = [:]
    /// Removes the person made without a connection (QA 2026-12-14: offline, Remove took the card away and the next
    /// pull brought it back, the server never heard of it). Sent again after each pull that reaches the server; kept
    /// on disk. Telegram queues what the person does offline the same way.
    struct PendingRemove: Codable, Equatable {
        var id: String
        var bot: String
        var slug: String
        var at: Date
        /// The removed card's `created_at` (the server's clock): a listed card with another one is a re-post.
        var createdAt: Date?

        /// The tombstone's time for `apply` (a listed card created after it is new).
        var tombstone: Date {
            return self.createdAt ?? self.at
        }

        func isSame(_ widget: RelayHubWidget) -> Bool {
            guard widget.id == self.id else {
                return false
            }
            if let createdAt = self.createdAt {
                return widget.createdAt == createdAt
            }
            return widget.createdAt <= self.at
        }
    }
    private(set) var pendingRemoves: [PendingRemove] = []
    private var clockTimer: Foundation.Timer?
    private var foregroundObserver: NSObjectProtocol?
    private var relevanceObserver: NSObjectProtocol?

    /// The live views and pictures of this account's widgets.
    public private(set) lazy var host: RelayHubWidgetHost = RelayHubWidgetHost(store: self, directory: self.directory.appendingPathComponent("pictures", isDirectory: true))

    /// `directory` and `now` for tests; Relay's is `Application Support/relay-hub/<account>/`.
    public init(account: RelayAppsAccountKey, transport: RelayPluginTransport, directory: URL? = nil, now: @escaping () -> Date = Date.init, observeApp: Bool = true) {
        self.account = account
        self.transport = transport
        self.now = now
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = base.appendingPathComponent("relay-hub/\(account.rawValue)", isDirectory: true)
        }
        let htmlFolder = self.directory.appendingPathComponent("html", isDirectory: true)
        try? FileManager.default.createDirectory(at: htmlFolder, withIntermediateDirectories: true)
        // Files of the first naming (`<id>-<rev>.html`, whose prefixes overlapped) are fetched again.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: htmlFolder.path)) ?? [] where !name.contains("~") {
            try? FileManager.default.removeItem(at: htmlFolder.appendingPathComponent(name))
        }
        self.load()
        self.capacity = RelayHubComposer.deviceCapacity
        if observeApp {
            self.foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.pull(reason: "foreground")
                }
            }
            self.relevanceObserver = NotificationCenter.default.addObserver(forName: RelayWidgetRelevanceProviders.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.notify()
                }
            }
        }
    }

    // MARK: Observers

    /// `changed` runs on every change of the widgets, their data, the layout, the feature or the seen revision.
    /// `early`: runs before every other observer (the relevance engine takes the new widgets before a surface composes).
    public func addObserver(early: Bool = false, _ changed: @escaping @MainActor () -> Void) -> Int {
        self.nextObserver += 1
        self.observers[self.nextObserver] = changed
        if early {
            self.earlyObservers.insert(self.nextObserver)
        }
        return self.nextObserver
    }

    public func removeObserver(_ token: Int) {
        self.observers[token] = nil
        self.earlyObservers.remove(token)
    }

    private func notify() {
        self.scheduleClock()
        let tokens = self.observers.keys.sorted { a, b in
            let ea = self.earlyObservers.contains(a), eb = self.earlyObservers.contains(b)
            return ea != eb ? ea : a < b
        }
        for token in tokens {
            self.observers[token]?()
        }
    }

    /// The clock changes the panel too (a widget expires or goes stale, a relevance recheck): one timer for the
    /// earliest.
    private func scheduleClock() {
        self.clockTimer?.invalidate()
        self.clockTimer = nil
        guard self.featureEnabled == true, let next = RelayHubArrangement.nextChange(widgets: self.widgets, relevance: self.effectiveRelevance, now: self.now()) else {
            return
        }
        let delay = max(0.5, next.timeIntervalSince(self.now()) + 0.05)
        let timer = Foundation.Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.notify()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.clockTimer = timer
    }

    // MARK: Reading

    /// The relevance engine for the Hub: a test's, else the account's (`RelayAppsRelevance`, made at the agent
    /// coordinator's start). Nil: the static Hub.
    public var relevanceSource: RelayHubRelevanceSource?
    private var accountSource: RelayAppsRelevanceHubSource?

    var hubSource: RelayHubRelevanceSource? {
        if let source = self.relevanceSource {
            return source
        }
        if let source = self.accountSource {
            return source
        }
        guard let relevance = RelayAppsRelevance.existing(account: self.account) else {
            return nil
        }
        let source = RelayAppsRelevanceHubSource(relevance: relevance)
        self.accountSource = source
        return source
    }

    /// The slot budget in half-row units (6 on a phone, 8 on a tablet).
    public var capacity: Int = 6

    /// The person's Smart Hub switch (relevance design §2.6), per device; on by default. Off: no ranking (the person's
    /// order, no budget, no resizing, no back-fill, no scenes, no new-card placement); a hide verdict still hides (a
    /// bot's own "show only when" rule is its content, not ranking: relevance SPEC §4, "Smart Hub off").
    public var smartHub: Bool {
        get {
            return self.layout.smart ?? true
        }
        set {
            self.layout.smart = newValue
            self.saveLayout()
            self.notify()
        }
    }

    /// The panel as it would appear now: the engine's composition (pins, priority into the budget, More, Hidden for
    /// now) when an engine runs, else the static Hub.
    public func compose() -> RelayHubComposed {
        guard self.featureEnabled == true else {
            return .empty
        }
        let now = self.now()
        guard let source = self.hubSource else {
            return RelayHubComposer.arranged(widgets: self.widgets, layout: self.layout, relevance: self.effectiveRelevance, now: now)
        }
        let smart = self.smartHub
        let widgets = self.widgets
        // Verdicts with Smart Hub off too: a widget its bot's rules hide stays hidden (SPEC §4, "Smart Hub off").
        return RelayHubComposer.compose(widgets: widgets, layout: self.layout, pins: source.hubPins, verdicts: source.hubVerdicts(for: widgets.map(\.id)), scenes: smart ? source.hubScenes() : [:], capacity: self.capacity, smart: smart, previous: self.layout.lastShown ?? [], fresh: smart ? self.freshIds : [], now: now)
    }

    // MARK: New cards (SPEC §4, "Hub composition: new cards")

    /// What the person sees of a card: it was created (re-posted: a new `created_at`), or the bot changed its content
    /// (`html_rev`, `data_rev`). A live card's own checks move `data_rev` too, so for one only a re-post or a new
    /// template counts: its value ticking every 15 minutes is not news.
    public static func seenKey(_ widget: RelayHubWidget) -> String {
        let created = Int64((widget.createdAt.timeIntervalSince1970 * 1000.0).rounded())
        if widget.live != nil {
            return "\(created)|\(widget.htmlRev)"
        }
        return "\(created)|\(widget.htmlRev)|\(widget.dataRev)"
    }

    /// The cards the person has not seen since the bot created or changed them.
    public var freshIds: Set<String> {
        guard let seen = self.layout.seen else {
            return []
        }
        return Set(self.records.filter { seen[$0.id] != RelayHubStore.seenKey($0) }.map(\.id))
    }

    /// These cards were on screen long enough to be seen (about a second): they follow the relevance rules again.
    public func markCardsSeen(_ ids: [String]) {
        var seen = self.layout.seen ?? [:]
        var changed = false
        for id in ids {
            guard let widget = self.records.first(where: { $0.id == id }) else {
                continue
            }
            let key = RelayHubStore.seenKey(widget)
            if seen[id] != key {
                seen[id] = key
                changed = true
            }
        }
        guard changed else {
            return
        }
        self.layout.seen = seen
        self.saveLayout()
        self.notify()
    }

    /// The panel appeared with these tiles: at the next appearance they get the stickiness bonus.
    public func noteShown(_ ids: [String]) {
        guard self.layout.lastShown != ids else {
            return
        }
        self.layout.lastShown = ids
        self.saveLayout()
    }

    /// The panel's tiles now, in order.
    public func tiles() -> [RelayHubTile] {
        return self.compose().tiles
    }

    public func widget(_ id: String) -> RelayHubWidget? {
        return self.records.first { $0.id == id }.map(self.applyLive)
    }

    /// The feature is on and at least one widget shows, or one is hidden for now, or a bot is muted: the pull and the
    /// menu row exist (the hint only with widgets). The footer's "Hidden for now" and Unmute are the only ways back, and
    /// muting the only bot (or hiding every card) used to make the whole Hub, that footer included, unreachable
    /// (QA 2026-12-14; Android's `RelayHub.reachable` already kept it).
    public var isAvailable: Bool {
        return self.isAvailable(self.compose())
    }

    private func isAvailable(_ composed: RelayHubComposed) -> Bool {
        return !composed.isEmpty || !composed.hidden.isEmpty || (self.featureEnabled == true && !self.mutedBots.isEmpty)
    }

    /// A widget changed since the person last opened the Hub (the hint's dot).
    public var hasUnseenChanges: Bool {
        return self.isAvailable && self.rev > self.seenRev
    }

    /// `isAvailable`, `hintBotIds`, `hasUnseenChanges` and `hintLabel` from one composition: the chat list's title hint
    /// reads all four at every layout of the list, and each of them composed the Hub again (relevance verdicts for
    /// every card), several times per incoming message (PERF-001).
    public var hintState: RelayHubHintState {
        let composed = self.compose()
        let available = self.isAvailable(composed)
        return RelayHubHintState(isAvailable: available, botIds: composed.hintBots, hasUnseenChanges: available && self.rev > self.seenRev, label: composed.hintLabel)
    }

    /// Up to three bots for the title hint: the first three tiles' (with an engine), else the newest change first.
    public var hintBotIds: [String] {
        return self.compose().hintBots
    }

    /// The hint's short label: the reason of the most urgent visible widget with priority 90 or more.
    public var hintLabel: String? {
        return self.compose().hintLabel
    }

    /// The launcher's peek of the Hub (§5.4): the kept picture of the top tile in this theme, nil when there is none.
    public func peekPicture(dark: Bool) -> UIImage? {
        guard let top = self.tiles().first else {
            return nil
        }
        return self.host.picture(for: top.widget, dark: dark)
    }

    /// The person opened the Hub: the dot goes.
    public func markSeen() {
        guard self.seenRev != self.rev else {
            return
        }
        self.seenRev = self.rev
        self.save()
        self.notify()
    }

    // MARK: The html

    /// `html/<id>~<revision>.html`. `~` never occurs in an id (bot ids are alphanumeric, slugs `[a-z0-9-]`), so one
    /// widget's prefix never matches another's (`bot.foo~` and `bot.foo-bar~`).
    private static func safeName(_ text: String) -> String {
        return String(text.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_" ? $0 : "_" })
    }

    private func htmlPrefix(_ id: String) -> String {
        return RelayHubStore.safeName(id) + "~"
    }

    private func htmlFile(_ id: String, _ rev: String) -> URL {
        return self.directory.appendingPathComponent("html/\(self.htmlPrefix(id))\(RelayHubStore.safeName(rev)).html")
    }

    /// The widget's html at its current revision, from disk; nil before it was fetched.
    public func html(for widget: RelayHubWidget) -> String? {
        guard let raw = try? Data(contentsOf: self.htmlFile(widget.id, widget.revisionKey)) else {
            return nil
        }
        return String(data: raw, encoding: .utf8)
    }

    /// The html, fetched when this revision is not on disk yet (one fetch per id and revision at a time).
    public func ensureHTML(_ widget: RelayHubWidget) async -> String? {
        if let html = self.html(for: widget) {
            return html
        }
        let key = "\(widget.id)#\(widget.revisionKey)"
        if let running = self.htmlFetches[key] {
            return await running.value
        }
        let task = Task { @MainActor [weak self] () -> String? in
            guard let self else {
                return nil
            }
            guard let response = await self.transport.request(method: "GET", path: "v1/hub/widgets/\(widget.bot)/\(widget.slug)/html", body: nil, timeout: 20.0), response.status == 200, let html = String(data: response.body, encoding: .utf8) else {
                self.note("html \(widget.id)@\(widget.htmlRev): not fetched")
                return nil
            }
            try? response.body.write(to: self.htmlFile(widget.id, widget.revisionKey), options: .atomic)
            self.dropOtherHTML(widget.id, keep: widget.revisionKey)
            self.note("html \(widget.id)@\(widget.htmlRev): \(response.body.count) bytes")
            return html
        }
        self.htmlFetches[key] = task
        let html = await task.value
        self.htmlFetches[key] = nil
        if html != nil {
            self.notify()
        }
        return html
    }

    private func dropOtherHTML(_ id: String, keep: String) {
        let folder = self.directory.appendingPathComponent("html", isDirectory: true)
        let keepName = self.htmlFile(id, keep).lastPathComponent
        let prefix = self.htmlPrefix(id)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) && name != keepName {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: Sync

    static let configReasons: Set<String> = ["install", "launch", "connected", "foreground"]

    /// Starts a pull (several at once become one, plus one more after it).
    public func pull(reason: String) {
        Task { @MainActor in
            await self.pullNow(reason: reason)
        }
    }

    public func pullNow(reason: String) async {
        if self.pulling {
            self.pullAgain = true
            if self.pullAgainReason.map({ !RelayHubStore.configReasons.contains($0) }) ?? true {
                self.pullAgainReason = reason
            }
            await withCheckedContinuation { continuation in
                self.pullWaiters.append(continuation)
            }
            return
        }
        self.pulling = true
        var current = reason
        repeat {
            self.pullAgain = false
            await self.pullOnce(reason: current)
            current = self.pullAgainReason ?? reason
            self.pullAgainReason = nil
        } while self.pullAgain
        self.pulling = false
        let waiters = self.pullWaiters
        self.pullWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func pullOnce(reason: String) async {
        let configDue = self.featureEnabled == nil || RelayHubStore.configReasons.contains(reason) || self.lastConfig.map { self.now().timeIntervalSince($0) > 600.0 } ?? true
        if configDue {
            await self.refreshFeature()
        }
        guard self.featureEnabled == true else {
            self.note("pull (\(reason)): no hub feature")
            self.notify()
            return
        }
        guard let response = await self.transport.request(method: "GET", path: "v1/hub", body: nil, timeout: 20.0) else {
            self.lastSyncFailed = true
            self.note("pull (\(reason)) failed: the plugin could not be reached")
            self.notify()
            return
        }
        guard response.status == 200, let list = RelayHubList.decode(response.body) else {
            self.lastSyncFailed = true
            self.note("pull (\(reason)) failed: \(response.status)")
            if response.status == 404 {
                // The route is gone (an older plugin came back): no Hub until the config says otherwise.
                self.featureEnabled = false
                self.save()
            }
            self.notify()
            return
        }
        self.apply(list)
        self.lastSync = self.now()
        self.lastSyncFailed = false
        self.note("pull (\(reason)): \(list.widgets.count) widgets, rev \(list.rev), \(list.mutedBots.count) muted")
        self.notify()
        self.sendPendingLive()
        await self.sendPendingRemoves()
        for widget in self.widgets where !widget.muted && !widget.isExpired(now: self.now()) {
            _ = await self.ensureHTML(widget)
        }
    }

    /// `GET /v2/config`: the plugin's `features` decide whether there is a Hub. No answer keeps the last one.
    private func refreshFeature() async {
        guard let response = await self.transport.request(method: "GET", path: "v2/config", body: nil, timeout: 10.0), response.status == 200, let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] else {
            self.note("config: no answer (feature \(self.featureEnabled.map { "\($0)" } ?? "unknown"))")
            return
        }
        self.lastConfig = self.now()
        let features = (object["features"] as? [Any])?.compactMap { $0 as? String } ?? []
        let enabled = features.contains(RelayHubStore.feature)
        let live = features.contains(RelayHubStore.liveFeatureName)
        if live != self.liveFeature {
            self.liveFeature = live
            self.save()
        }
        if enabled != self.featureEnabled {
            self.featureEnabled = enabled
            self.note("config: hub \(enabled ? "on" : "off")")
            self.save()
            self.notify()
        }
    }

    /// The list replaces what the device had (a bot's replace keeps its id, so the person's place and size stay).
    func apply(_ list: RelayHubList) {
        let previous = Dictionary(self.records.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let now = self.now()
        let listed = Set(list.widgets.map(\.id))
        // A tombstone goes once a list no longer has the widget, or after a minute.
        self.removedLocally = self.removedLocally.filter { listed.contains($0.key) && now.timeIntervalSince($0.value) < 60.0 }
        // A remove still to send stays a tombstone however long it waits; the bot posting it again ends it.
        self.pendingRemoves.removeAll { pending in
            !list.widgets.contains { pending.isSame($0) }
        }
        for pending in self.pendingRemoves {
            self.removedLocally[pending.id] = pending.tombstone
        }
        var widgets = list.widgets.filter { widget in
            guard let removedAt = self.removedLocally[widget.id] else {
                return true
            }
            // Posted again after the removal (the bot's after_removal): a new widget.
            return widget.createdAt > removedAt
        }
        for index in widgets.indices {
            if let old = previous[widgets[index].id], old.createdAt != widgets[index].createdAt {
                // Removed and posted again: a new widget under the same id (its revisions start over). Nothing of the
                // old one is reused: html, live view, pictures.
                self.host.forget(old.id)
                self.dropOtherHTML(old.id, keep: widgets[index].revisionKey)
                continue
            }
            // An event's newer data that the list (read before it) does not have yet stays.
            if let old = previous[widgets[index].id], old.dataRev > widgets[index].dataRev {
                widgets[index].data = old.data
                widgets[index].fields = old.fields
                widgets[index].dataRev = old.dataRev
            }
            if let old = previous[widgets[index].id] {
                if old.live != widgets[index].live || (old.checkedAt != nil && widgets[index].checkedAt == nil) {
                    // Another source, unbound, or re-posted (the server cleared its check): this device's value and
                    // state for the old source go.
                    self.resetLive.insert(widgets[index].id)
                } else if let oldChecked = old.checkedAt, let listed = widgets[index].checkedAt, oldChecked > listed {
                    // A live check an event brought that the list (read before it) does not have yet stays too.
                    widgets[index].checkedAt = oldChecked
                }
            }
        }
        self.records = widgets
        if !self.resetLive.isEmpty {
            for id in self.resetLive {
                self.liveStates[id] = nil
            }
            self.resetLive.removeAll()
            self.saveLive()
        }
        self.pruneLive()
        self.mutedBots = list.mutedBots
        if self.seenRev == 0 && self.rev == 0 {
            // The first list on this device is not news.
            self.seenRev = list.rev
        }
        self.rev = max(self.rev, list.rev)
        var layout = self.layout
        layout.prune(keeping: Set(widgets.map(\.id)))
        if layout.seen == nil {
            // The first list on this device (or the first since new cards were tracked) is not news.
            layout.seen = Dictionary(widgets.map { ($0.id, RelayHubStore.seenKey($0)) }, uniquingKeysWith: { a, _ in a })
        }
        if layout != self.layout {
            self.layout = layout
            self.saveLayout()
        }
        let gone = Set(previous.keys).subtracting(widgets.map(\.id))
        for id in gone {
            self.host.forget(id)
        }
        self.save()
    }

    /// `hub_changed {bot, slug, kind, rev, data_rev?, data?, fields?, html_rev?, meta?}`: a data tick on a known widget
    /// applies at once (the panel's live view gets its new `publicData`, no pull), a new `html_rev` fetches the html;
    /// a post, a remove, a mute, `meta: true`, or a revision gap (a missed event) pulls.
    public func handleEvent(data: Data) {
        guard let change = RelayHubChange.decode(data) else {
            return
        }
        self.note("event \(change.kind.rawValue) \(change.id) rev \(change.rev.map { "\($0)" } ?? "-") data_rev \(change.dataRev.map { "\($0)" } ?? "-")")
        if self.featureEnabled != true {
            // The plugin sends Hub events, so it has the feature: ask its config again.
            self.pull(reason: "event \(change.kind.rawValue)")
            return
        }
        if self.apply(change) {
            self.pull(reason: "event \(change.kind.rawValue)")
        }
    }

    /// Applies an event; true when a pull must follow.
    @discardableResult
    func apply(_ change: RelayHubChange) -> Bool {
        guard change.kind == .update, let index = self.records.firstIndex(where: { $0.id == change.id }) else {
            return true
        }
        var widget = self.records[index]
        var changed = false
        let carriesData = change.data != nil || change.fields != nil
        if carriesData, change.dataRev.map({ $0 > widget.dataRev }) ?? true {
            if case let .some(value) = change.data {
                widget.data = value
            }
            if case let .some(value) = change.fields {
                widget.fields = value
            }
            if let dataRev = change.dataRev {
                widget.dataRev = dataRev
            }
            widget.updatedAt = self.now()
            changed = true
        }
        if let checkedAt = change.checkedAt, checkedAt > (widget.checkedAt ?? .distantPast) {
            // A device's live check: the fields (when they changed) came above; no `rev`, so the dot stays.
            widget.checkedAt = checkedAt
            changed = true
        }
        var fetchHTML = false
        if let htmlRev = change.htmlRev, htmlRev != widget.htmlRev {
            widget.htmlRev = htmlRev
            widget.updatedAt = self.now()
            changed = true
            fetchHTML = true
        }
        // Every write the person sees moves `rev` by one (data ticks too): a gap means an event was missed. The meta
        // (title, size, link, ends, relevance) comes only with the list.
        var needsPull = change.meta || (!carriesData && change.htmlRev == nil && change.checkedAt == nil)
        if let rev = change.rev {
            if rev > self.rev + 1 {
                needsPull = true
            } else if rev > self.rev {
                self.rev = rev
                changed = true
            }
        }
        if changed {
            self.records[index] = widget
            self.save()
            self.notify()
        }
        if fetchHTML {
            Task { @MainActor in
                _ = await self.ensureHTML(widget)
            }
        }
        return needsPull
    }

    // MARK: The person's controls

    /// Move to Top: with an engine, "pin at the top" (the person's manual order is the pinned list).
    public func moveToTop(_ id: String) {
        self.layout.moveToTop(id, now: self.now())
        self.saveLayout()
        self.hubSource?.hubPin(id, at: 0)
        self.notify()
    }

    // MARK: The person's relevance choices (relevance design §5.2)

    public var hasRelevance: Bool {
        return self.hubSource != nil
    }

    /// "back …" for a Hidden for Now row (relevance SPEC §5).
    public func returnLabel(for hidden: RelayHubHiddenTile) -> String? {
        return self.hubSource?.hubReturnLabel(hidden.widget.id, until: hidden.until, reason: hidden.reason)
    }

    public func isPinned(_ id: String) -> Bool {
        return self.hubSource?.hubPins.contains(id) ?? false
    }

    /// Always Show (pinned at the end of the pins) / Stop Always Showing.
    public func setAlwaysShow(_ id: String, _ on: Bool) {
        guard let source = self.hubSource else {
            return
        }
        if on {
            source.hubPin(id, at: nil)
        } else {
            source.hubUnpin(id)
            self.layout.order.removeAll { $0 == id }
            self.saveLayout()
        }
        self.notify()
    }

    /// Hide for Now ▸ 1 Hour / Until Tomorrow / A Week (synced).
    public func hideForNow(_ id: String, _ option: RelevancePerson.SnoozeOption) {
        self.hubSource?.hubSnooze(id, option)
        self.notify()
    }

    public func endSnooze(_ id: String) {
        self.hubSource?.hubEndSnooze(id)
        self.notify()
    }

    /// Show Less Like This (one level; the bot sees it in its report).
    public func showLess(_ id: String) {
        self.hubSource?.hubShowLess(id)
        self.notify()
    }

    /// Show Now: back until midnight on this device.
    public func showNow(_ id: String) {
        self.hubSource?.hubShowNow(id)
        self.notify()
    }

    /// Nil: the bot's size again.
    public func setSize(_ size: RelayHubSize?, for id: String) {
        guard let widget = self.widget(id) else {
            return
        }
        self.layout.setSize(size == widget.size ? nil : size, for: id)
        self.saveLayout()
        self.notify()
    }

    /// Remove (all devices): gone here at once, then `DELETE /v1/hub/widgets/{bot}/{slug}` (the server keeps a
    /// tombstone for 7 days). False when the server refused it (a pull brings it back).
    @discardableResult
    public func remove(_ id: String) async -> Bool {
        guard let widget = self.widget(id) else {
            return false
        }
        self.records.removeAll { $0.id == id }
        self.removedLocally[id] = self.now()
        self.host.forget(id)
        self.save()
        self.notify()
        let response = await self.transport.request(method: "DELETE", path: "v1/hub/widgets/\(widget.bot)/\(widget.slug)", body: nil, timeout: 20.0)
        let ok = response.map { (200 ..< 300).contains($0.status) || $0.status == 404 } ?? false
        self.note("remove \(id): \(response.map { "\($0.status)" } ?? "no answer")")
        if response == nil {
            // No connection: the card stays gone here and the remove goes when the server is back.
            self.pendingRemoves.removeAll { $0.id == id }
            self.pendingRemoves.append(PendingRemove(id: id, bot: widget.bot, slug: widget.slug, at: self.removedLocally[id] ?? self.now(), createdAt: widget.createdAt))
            self.save()
            return true
        }
        if !ok {
            self.removedLocally[id] = nil
            await self.pullNow(reason: "remove failed")
        }
        return ok
    }

    /// The removes made offline, now that the server answers: done (or already gone) drops them; a refusal brings the
    /// card back with the next pull; no answer keeps them for the next time.
    private func sendPendingRemoves() async {
        guard !self.pendingRemoves.isEmpty else {
            return
        }
        var refused = false
        for pending in self.pendingRemoves {
            let response = await self.transport.request(method: "DELETE", path: "v1/hub/widgets/\(pending.bot)/\(pending.slug)", body: nil, timeout: 20.0)
            guard let response else {
                // Still no answer: the rest waits too (each would hold the pull for its timeout).
                break
            }
            self.note("remove \(pending.id) (queued): \(response.status)")
            let status = response.status
            if status == 401 || status == 408 || status == 429 || status >= 500 {
                // Not a refusal: tried again after the next pull.
                continue
            }
            self.pendingRemoves.removeAll { $0.id == pending.id }
            if !((200 ..< 300).contains(status) || status == 404) {
                self.removedLocally[pending.id] = nil
                refused = true
            }
        }
        self.save()
        if refused {
            self.pullAgain = true
            if self.pullAgainReason.map({ !RelayHubStore.configReasons.contains($0) }) ?? true {
                self.pullAgainReason = "remove refused"
            }
        }
    }

    /// Mute or unmute a bot (all devices): its widgets hide or show here at once, then `PUT /v1/hub/mute {bot, muted}`.
    @discardableResult
    public func setMuted(bot: String, muted: Bool) async -> Bool {
        let name = self.widgets.first(where: { $0.bot == bot })?.botName ?? self.mutedBots.first(where: { $0.bot == bot })?.name ?? bot
        for index in self.records.indices where self.records[index].bot == bot {
            self.records[index].muted = muted
        }
        if muted {
            if !self.mutedBots.contains(where: { $0.bot == bot }) {
                self.mutedBots.append(RelayHubMutedBot(bot: bot, name: name))
            }
        } else {
            self.mutedBots.removeAll { $0.bot == bot }
        }
        self.save()
        self.notify()
        let body = try? JSONSerialization.data(withJSONObject: ["bot": bot, "muted": muted])
        let response = await self.transport.request(method: "PUT", path: "v1/hub/mute", body: body, timeout: 20.0)
        let ok = response.map { (200 ..< 300).contains($0.status) } ?? false
        self.note("\(muted ? "mute" : "unmute") \(bot): \(response.map { "\($0.status)" } ?? "no answer")")
        // Unmuted widgets were hidden, perhaps for long: their current state comes with a pull either way.
        await self.pullNow(reason: muted ? "mute" : "unmute")
        return ok
    }

    // MARK: Live cards (docs/relay-hub-live.md)

    /// The widget as the cards read it: a live card's newer local value applied (its fields, the data mirror, the
    /// check time; `updatedAt` at least the check, so a card kept current never dims), and this device's status. The
    /// `dataRev` stays the server's (the ordering guards and caches key on it; pictures add `checkedAt`).
    func applyLive(_ record: RelayHubWidget) -> RelayHubWidget {
        guard record.live != nil else {
            return record
        }
        var widget = record
        if let local = self.liveStates[record.id], local.createdAt == record.createdMs {
            if let fields = local.fields, let at = local.at, at > (record.checkedAt ?? .distantPast) {
                widget.fields = fields
                widget.data = fields
                widget.checkedAt = at
            }
            if local.status == .needsPerson || local.status == .error {
                widget.liveCard = RelayHubLiveCard(status: local.status, blockers: local.blockers)
            }
        }
        if let checked = widget.checkedAt, checked > widget.updatedAt {
            widget.updatedAt = checked
        }
        return widget
    }

    /// This device's state of a live card (for the current incarnation of the widget), nil when none.
    public func liveState(_ id: String) -> RelayHubLiveLocal? {
        guard let record = self.records.first(where: { $0.id == id }), let local = self.liveStates[id], local.createdAt == record.createdMs else {
            return nil
        }
        return local
    }

    /// The last good value's time: this device's or the server's (another device's check counts).
    public func liveLastGood(_ id: String) -> Date? {
        guard let record = self.records.first(where: { $0.id == id }) else {
            return nil
        }
        let local = self.liveState(id)?.at
        switch (local, record.checkedAt) {
        case let (.some(a), .some(b)):
            return max(a, b)
        case let (a, b):
            return a ?? b
        }
    }

    /// Drops the local states of widgets that are gone or were posted again.
    private func pruneLive() {
        let current = Dictionary(self.records.map { ($0.id, $0.createdMs) }, uniquingKeysWith: { a, _ in a })
        let kept = self.liveStates.filter { current[$0.key] == $0.value.createdAt }
        if kept.count != self.liveStates.count {
            self.liveStates = kept
            self.saveLive()
        }
    }

    private func updateLive(_ id: String, _ change: (inout RelayHubLiveLocal) -> Void) {
        guard let record = self.records.first(where: { $0.id == id }) else {
            return
        }
        var local = self.liveStates[id].flatMap { $0.createdAt == record.createdMs ? $0 : nil } ?? RelayHubLiveLocal(createdAt: record.createdMs)
        change(&local)
        self.liveStates[id] = local
        self.saveLive()
    }

    /// A run started (the backoff counts from here).
    public func noteLiveAttempt(_ id: String) {
        self.updateLive(id) { $0.lastAttempt = self.now() }
    }

    /// What a run found: a good value goes on the card at once (and to the server when due); a needs-person or an
    /// error keeps the last good value and counts toward the backoff.
    public func recordLive(_ id: String, outcome: RelayHubLive.Outcome, fromTile: Bool = false) {
        guard let record = self.records.first(where: { $0.id == id }), record.live != nil else {
            return
        }
        let now = self.now()
        var send = false
        let shown = self.applyLive(record).fields
        self.updateLive(id) { local in
            if !fromTile {
                local.lastAttempt = local.lastAttempt ?? now
            }
            switch outcome.status {
            case .ok:
                if let fields = outcome.fields {
                    let merged = RelayHubLive.merged(fields: fields, keepingTitleOf: record.fields)
                    let at = min(outcome.at ?? now, now)
                    if at > (self.liveLastGood(id) ?? .distantPast) {
                        let changed = merged != shown
                        let serverOld = record.checkedAt.map { now.timeIntervalSince($0) > (record.live?.every ?? RelayHubLiveBinding.defaultEvery) * RelayHubLive.resendFraction } ?? true
                        local.fields = merged
                        local.at = at
                        if changed || serverOld {
                            local.pending = true
                            send = true
                        }
                    }
                }
                if fromTile {
                    // A tile cannot tell whether its own fetch met a sign-in: it never clears a needs-you or an error
                    // (only a run does).
                    break
                }
                local.status = .ok
                local.blockers = []
                local.url = nil
                local.reason = nil
                local.failures = 0
            case .needsPerson, .error:
                local.failures = local.status == outcome.status ? local.failures + 1 : 1
                local.status = outcome.status
                local.blockers = outcome.blockers
                local.url = outcome.url
                local.reason = outcome.reason
            case .none:
                break
            }
        }
        self.note("live \(id): \(outcome.status.rawValue)\(outcome.reason.map { " (\($0))" } ?? "")")
        self.notify()
        if send {
            self.sendPendingLive()
        }
    }

    /// A tile on screen called `relay.widget.card(...)`: at most once a minute per card, never a run.
    public func tileCard(app: String, widget widgetId: String, fields: String, at: Date?) {
        let now = self.now()
        for record in self.records where record.live?.app == app && record.live?.widget == widgetId {
            if let last = self.liveState(record.id)?.lastTileCard, now.timeIntervalSince(last) < RelayHubLive.minimumGap {
                continue
            }
            if self.liveState(record.id)?.status == .needsPerson {
                continue
            }
            self.updateLive(record.id) { $0.lastTileCard = now }
            self.recordLive(record.id, outcome: RelayHubLive.Outcome(status: .ok, fields: fields, at: at.map { min($0, now) } ?? now), fromTile: true)
        }
    }

    private var liveSending: Set<String> = []
    /// Live cards whose source changed in the list being applied.
    private var resetLive: Set<String> = []

    /// `PUT /v1/hub/widgets/{bot}/{slug}/live {fields, age_ms}` for every pending value (plugin feature `hub_live`).
    func sendPendingLive() {
        guard self.liveFeature else {
            return
        }
        for (id, local) in self.liveStates where local.pending && !self.liveSending.contains(id) {
            guard let record = self.records.first(where: { $0.id == id }), record.createdMs == local.createdAt, record.live != nil, let fields = local.fields, let at = local.at, let object = try? JSONSerialization.jsonObject(with: Data(fields.utf8)) else {
                continue
            }
            self.liveSending.insert(id)
            let age = max(0, Int64(self.now().timeIntervalSince(at) * 1000.0))
            let body = try? JSONSerialization.data(withJSONObject: ["fields": object, "age_ms": age])
            Task { @MainActor in
                let response = await self.transport.request(method: "PUT", path: "v1/hub/widgets/\(record.bot)/\(record.slug)/live", body: body, timeout: 20.0)
                self.liveSending.remove(id)
                let status = response?.status ?? 0
                self.note("live \(id): PUT \(status == 0 ? "no answer" : "\(status)")")
                guard self.liveState(id)?.at == at else {
                    // A newer value came meanwhile: it is pending on its own.
                    return
                }
                switch status {
                case 200:
                    self.updateLive(id) { $0.pending = false }
                    if let object = response.flatMap({ (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] }), let checked = RelayHubJSON.date(object["checked_at"]), let index = self.records.firstIndex(where: { $0.id == id }), checked > (self.records[index].checkedAt ?? .distantPast) {
                        // The server's stamp (its clock) for this value. Accepted: the record now holds this value (the
                        // server's clock may be ahead of this device's). Stale: another device's newer check, which
                        // its event or the next list brings.
                        self.records[index].checkedAt = checked
                        if object["stale"] as? Bool != true {
                            self.records[index].fields = fields
                            self.records[index].data = fields
                        }
                        self.save()
                        self.notify()
                    }
                case 400, 404, 409:
                    // The server will not take it (bad fields, the card unbound or gone): the card shows the server's
                    // value again, and the bot sees why in the app's log.
                    self.updateLive(id) { local in
                        local.pending = false
                        local.fields = nil
                        local.at = nil
                    }
                    let detail = response.flatMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] }.flatMap { $0["detail"] as? String } ?? "status \(status)"
                    self.liveRejected?(record, detail)
                    self.notify()
                default:
                    // 429, a server error or no network: kept, sent with the next pull.
                    break
                }
            }
        }
    }

    /// The server refused a live value (the runner writes it to the app's log for the bot).
    public var liveRejected: ((RelayHubWidget, String) -> Void)?

    // MARK: Disk

    private struct HubFile: Codable {
        var feature: Bool?
        var rev: Int64
        var seenRev: Int64
        var widgets: [RelayHubWidget]
        var mutedBots: [RelayHubMutedBot]
        var syncedAt: Date?
        var liveFeature: Bool?
        var pendingRemoves: [PendingRemove]?
    }

    private var liveURL: URL {
        return self.directory.appendingPathComponent("live.json")
    }

    private var hubURL: URL {
        return self.directory.appendingPathComponent("hub.json")
    }

    private var layoutURL: URL {
        return self.directory.appendingPathComponent("layout.json")
    }

    private func load() {
        if let raw = try? Data(contentsOf: self.hubURL), let file = try? JSONDecoder().decode(HubFile.self, from: raw) {
            self.featureEnabled = file.feature
            self.rev = file.rev
            self.seenRev = file.seenRev
            self.records = file.widgets
            self.mutedBots = file.mutedBots
            self.liveFeature = file.liveFeature ?? false
            self.lastSync = file.syncedAt
            self.pendingRemoves = file.pendingRemoves ?? []
            for pending in self.pendingRemoves {
                self.removedLocally[pending.id] = pending.tombstone
            }
        }
        if let raw = try? Data(contentsOf: self.layoutURL), let layout = try? JSONDecoder().decode(RelayHubLayoutState.self, from: raw) {
            self.layout = layout
        }
        if let raw = try? Data(contentsOf: self.liveURL), let states = try? JSONDecoder().decode([String: RelayHubLiveLocal].self, from: raw) {
            self.liveStates = states
        }
    }

    private func saveLive() {
        if let raw = try? JSONEncoder().encode(self.liveStates) {
            try? raw.write(to: self.liveURL, options: .atomic)
        }
    }

    private func save() {
        let file = HubFile(feature: self.featureEnabled, rev: self.rev, seenRev: self.seenRev, widgets: self.records, mutedBots: self.mutedBots, syncedAt: self.lastSync, liveFeature: self.liveFeature, pendingRemoves: self.pendingRemoves.isEmpty ? nil : self.pendingRemoves)
        if let raw = try? JSONEncoder().encode(file) {
            try? raw.write(to: self.hubURL, options: .atomic)
        }
    }

    private func saveLayout() {
        if let raw = try? JSONEncoder().encode(self.layout) {
            try? raw.write(to: self.layoutURL, options: .atomic)
        }
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 40 {
            self.log.removeFirst(self.log.count - 40)
        }
    }

    // MARK: Debug

    public func debugState() -> [String: Any] {
        let now = self.now()
        let relevance = self.effectiveRelevance
        let tiles = self.tiles()
        let widgets = self.widgets.map { widget -> [String: Any] in
            var verdict: RelayWidgetRelevanceVerdict?
            let hidden = RelayHubArrangement.hiddenReason(widget, relevance: relevance, now: now, verdict: &verdict)
            var item: [String: Any] = [
                "id": widget.id,
                "bot": widget.bot,
                "bot_name": widget.botName,
                "slug": widget.slug,
                "title": widget.title,
                "size": widget.size.rawValue,
                "sizes": widget.sizes.map(\.rawValue),
                "shown_size": RelayHubArrangement.size(of: widget, layout: self.layout).rawValue,
                "template": widget.template ?? NSNull(),
                "data": widget.data ?? NSNull(),
                "fields": widget.fields ?? NSNull(),
                "public_data_bytes": widget.publicData?.utf8.count ?? -1,
                "data_rev": widget.dataRev,
                "html_rev": widget.htmlRev,
                "html_cached": self.html(for: widget) != nil,
                "link": widget.link.json,
                "stale": widget.isStale(now: now),
                "muted": widget.muted,
                "created_at": Int64(widget.createdAt.timeIntervalSince1970 * 1000.0),
                "updated_at": Int64(widget.updatedAt.timeIntervalSince1970 * 1000.0),
            ]
            if let expiresAt = widget.expiresAt {
                item["expires_at"] = Int64(expiresAt.timeIntervalSince1970 * 1000.0)
            }
            if let live = widget.live {
                var state: [String: Any] = ["app": live.app, "widget": live.widget, "every": live.every]
                state["checked_at"] = widget.checkedAt.map { Int64($0.timeIntervalSince1970 * 1000.0) } ?? NSNull()
                if let local = self.liveState(widget.id) {
                    state["status"] = local.status.rawValue
                    state["at"] = local.at.map { Int64($0.timeIntervalSince1970 * 1000.0) } ?? NSNull()
                    state["blockers"] = local.blockers
                    state["url"] = local.url ?? NSNull()
                    state["reason"] = local.reason ?? NSNull()
                    state["failures"] = local.failures
                    state["pending"] = local.pending
                    state["last_attempt"] = local.lastAttempt.map { Int64($0.timeIntervalSince1970 * 1000.0) } ?? NSNull()
                }
                item["live"] = state
            }
            if let hidden {
                item["hidden"] = hidden.rawValue
            }
            if let verdict {
                item["relevance"] = ["visible": verdict.visible, "score": verdict.score ?? NSNull(), "reason": verdict.reason ?? NSNull()] as [String: Any]
            }
            return item
        }
        return [
            "feature": self.featureEnabled.map { $0 ? "on" : "off" } ?? "unknown",
            "available": self.isAvailable,
            "rev": self.rev,
            "seen_rev": self.seenRev,
            "unseen": self.hasUnseenChanges,
            "hint_bots": self.hintBotIds,
            "order": tiles.map(\.id),
            "relevance": self.hubSource != nil,
            "smart_hub": self.smartHub,
            "live_feature": self.liveFeature,
            "capacity": self.capacity,
            "tile_sizes": tiles.map(\.size.rawValue),
            "layout": ["order": self.layout.order, "sizes": self.layout.sizes.mapValues(\.rawValue)] as [String: Any],
            "muted_bots": self.mutedBots.map { ["bot": $0.bot, "name": $0.name] },
            "widgets": widgets,
            "last_sync": self.lastSync.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull(),
            "last_sync_failed": self.lastSyncFailed,
            "log": Array(self.log.suffix(20)),
        ]
    }
}
