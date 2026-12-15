import Foundation

// The relevance engine of one account on this device (design §4): it assembles the inputs, evaluates every target in
// dependency order, applies the person's choices and the groups, caches the verdicts with their key and horizon, and
// keeps one timer at the earliest horizon while the app is in the foreground. Main thread only.
//
// Integration (P3/P4; not wired yet):
// - The manager (RelayAppsManager) calls `setApp` when an app's head, manifest or data changes (`relevance.lock.json`
//   from the cached head, data and its per-key update times and etag), `removeApp` when it goes, `store(app:)` for the
//   app's event log and state (the page bridge's `relay.event` / `relay.state.set`, task lifecycle events, the pull of
//   `GET /v1/apps/{id}/events?after=` and the state, and their outboxes), and sets `foreground`.
// - The Apps grid (RelayAppsGridView.currentItems) maps its items with `appsTiles(_:layout:)`, asks
//   `appsVerdicts(for:)`, and runs `RelevanceCompose.apps` when the tab appears; the tile menu calls `person` (pin,
//   snooze, show less) and `dismiss`; "Hidden for now" is the result's `hidden`.
// - The Hub calls `setHubWidgets` / `setHubScenes` from its store, and composes with `hubVerdicts(for:)`,
//   `activeScenes()` and `RelevanceCompose.hub`; `RelevanceHubProvider` backs the `RelayWidgetRelevance` seam.
// - `onChange` says which targets' verdicts moved (a timer, an input); surfaces apply them when they next appear.

/// The device's side of the inputs (§3.6).
public struct RelevanceDevice: Equatable {
    public var id: String
    /// "phone" or "tablet".
    public var form: String
    public var platform: String
    /// "compact" or "regular".
    public var sizeClass: String
    /// The saved place the device is at (phase 6), or nil.
    public var place: String?
    public var online: Bool

    public init(id: String, form: String, platform: String = "ios", sizeClass: String = "compact", place: String? = nil, online: Bool = true) {
        self.id = id
        self.form = form
        self.platform = platform
        self.sizeClass = sizeClass
        self.place = place
        self.online = online
    }

    var value: RelexValue {
        return .map(["id": .string(self.id), "form": .string(self.form), "platform": .string(self.platform), "size_class": .string(self.sizeClass)])
    }

    var cacheKey: String {
        return "\(self.form)|\(self.sizeClass)|\(self.place ?? "-")|\(self.online)"
    }
}

/// An app as the engine knows it: its bot, its widgets, its compiled specs and its data.
public struct RelevanceApp {
    public struct Widget: Equatable {
        public var id: String
        /// The manifest's name ("After: <name>" for a group's waiting widgets).
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public var id: String
    public var bot: String
    public var widgets: [Widget]
    /// The decoded `relevance.lock.json`, nil when the version has none (no specs: every target shown).
    public var lock: Result<RelevanceLock, RelevanceSpec.Failure>?
    /// A token of the lock's content (the version id): part of the cache key.
    public var lockVersion: String
    public var data: RelexValue
    /// Each data key's update time (ms).
    public var dataUpdated: [String: Double]
    public var dataEtag: String

    public init(id: String, bot: String, widgets: [Widget], lock: Result<RelevanceLock, RelevanceSpec.Failure>? = nil, lockVersion: String = "", data: RelexValue = .emptyMap, dataUpdated: [String: Double] = [:], dataEtag: String = "") {
        self.id = id
        self.bot = bot
        self.widgets = widgets
        self.lock = lock
        self.lockVersion = lockVersion
        self.data = data
        self.dataUpdated = dataUpdated
        self.dataEtag = dataEtag
    }
}

/// A Hub widget of format `html` with its own spec (§6.1: `relay_hub_post(…, relevance: spec)`).
public struct RelevanceHubWidget {
    /// The Hub's id, `<bot>.<slug>`.
    public var id: String
    public var bot: String
    public var slug: String
    /// nil: no spec.
    public var spec: Result<RelevanceSpec, RelevanceSpec.Failure>?
    public var data: RelexValue
    public var dataUpdated: [String: Double]
    public var dataEtag: String

    public init(id: String, bot: String, slug: String, spec: Result<RelevanceSpec, RelevanceSpec.Failure>?, data: RelexValue = .emptyMap, dataUpdated: [String: Double] = [:], dataEtag: String = "") {
        self.id = id
        self.bot = bot
        self.slug = slug
        self.spec = spec
        self.data = data
        self.dataUpdated = dataUpdated
        self.dataEtag = dataEtag
    }

    /// From the Hub record's `relevance` JSON text (nil: no spec).
    public init(id: String, bot: String, slug: String, relevanceJSON: String?, data: RelexValue = .emptyMap, dataUpdatedAt: Date? = nil, dataEtag: String = "") {
        let spec = RelevanceSpec.decodeHub(json: relevanceJSON)
        var updated: [String: Double] = [:]
        if let at = dataUpdatedAt, case let .map(map) = data {
            for key in map.keys {
                updated[key] = at.timeIntervalSince1970 * 1000
            }
        }
        self.init(id: id, bot: bot, slug: slug, spec: spec, data: data, dataUpdated: updated, dataEtag: dataEtag)
    }
}

/// The one timer (§4.2). The default runs a `Timer` on the main run loop.
public protocol RelevanceScheduler: AnyObject {
    /// Replaces the pending fire, if any.
    func schedule(at date: Date, _ fire: @escaping () -> Void)
    func cancel()
}

public final class RelevanceTimerScheduler: RelevanceScheduler {
    private var timer: Timer?

    public init() {
    }

    public func schedule(at date: Date, _ fire: @escaping () -> Void) {
        self.timer?.invalidate()
        let timer = Timer(fire: date, interval: 0, repeats: false) { _ in fire() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func cancel() {
        self.timer?.invalidate()
        self.timer = nil
    }
}

/// What a device reports (`PUT /v1/relevance/device`, SPEC §7; the caller debounces it by 5 s): one verdict per
/// target (a Hub widget's on the Hub, the others' on the Apps tab), pins, Show Now, flapping and the counters.
public struct RelevanceDeviceReport: Encodable, Equatable {
    public struct Device: Encodable, Equatable {
        public var id: String
        public var name: String?
        public var form: String
        public var platform: String
        public var tz: String
    }

    public struct Engine: Encodable, Equatable {
        public var ir: Int
        public var version: String
    }

    public struct Verdict: Encodable, Equatable {
        public var show: Bool
        public var by: String
        public var rule: String?
        public var priority: Int
        public var size: String?
        public var reason: String?
        public var until: Double?
        public var error: String?
    }

    public var device: Device
    public var engine: Engine
    public var verdicts: [String: Verdict]
    public var pins: [String]
    public var shownNow: [String: Double]
    public var flapping: [String]
    /// target → counters.
    public var counters: [String: RelevanceEngagement.Counters]

    enum CodingKeys: String, CodingKey {
        case device, engine, verdicts, pins
        case shownNow = "shown_now"
        case flapping, counters
    }
}

public final class RelevanceEngine {
    public let person: RelevancePerson
    public var device: RelevanceDevice {
        didSet {
            if self.device != oldValue {
                self.refresh()
            }
        }
    }

    /// While false, no timer runs (§4.1: no background evaluation).
    public var foreground = false {
        didSet {
            if self.foreground != oldValue {
                if self.foreground {
                    self.refresh()
                } else {
                    self.scheduler.cancel()
                    self.scheduledAt = nil
                }
            }
        }
    }

    /// The debug remote's `relevance do=set-now`: the engine's clock (nil: the real one).
    public var clockOverride: Date? {
        didSet {
            self.refresh()
        }
    }

    /// The targets whose verdict moved (show, by, rule, priority or size), after a timer or an input change.
    public var onChange: ((Set<RelevanceTarget>) -> Void)?

    public private(set) var scheduledAt: Date?

    /// Hypothetical inputs for `relevance_snapshot` / `relevance_explain` (design §6.5): evaluated as if they were in
    /// the apps' logs, data and state and the Hub widgets' data; nothing is written, nothing cached.
    public struct Overlay {
        public var events: [String: [RelexEvent]]
        public var data: [String: [String: RelexValue]]
        public var state: [String: [String: RelexValue]]
        /// A Hub widget's data, by its id.
        public var hubData: [String: RelexValue]

        public init(events: [String: [RelexEvent]] = [:], data: [String: [String: RelexValue]] = [:], state: [String: [String: RelexValue]] = [:], hubData: [String: RelexValue] = [:]) {
            self.events = events
            self.data = data
            self.state = state
            self.hubData = hubData
        }
    }

    /// Set only while `verdictsAt` / `explain` run (synchronously, on the main thread).
    private var overlay: Overlay?
    /// When the timer last fired (ms): the next fire is at least a minute after it (§4.4), whatever refreshed since.
    private var lastFireMs: Double?
    /// Verdicts never say "until" further than this ahead (a far horizon, a tiny consumption rate).
    public static let maxHorizonMs: Double = 10 * 365.25 * Relex.dayMs

    private let directory: URL?
    private let clock: () -> Date
    let timeZone: () -> TimeZone
    private let scheduler: RelevanceScheduler
    private var apps: [String: RelevanceApp] = [:]
    private var stores: [String: RelevanceStore] = [:]
    private var hubWidgets: [String: RelevanceHubWidget] = [:]
    private var scenes: [String: Result<RelevanceScenes, RelevanceSpec.Failure>] = [:]

    private struct BatchKey: Hashable {
        var bot: String
        var surface: RelevanceSurface
    }

    private struct Batch {
        var key: String
        /// When it was evaluated: a clock that went back before it (a manual change, `set-now`) evaluates again.
        var at: Double = 0
        var verdicts: [RelevanceTarget: RelevanceVerdict]
        var scene: RelevanceActiveScene?
        var sceneError: String?
        var until: Double?
    }

    private var batches: [BatchKey: Batch] = [:]
    private var lastPublished: [BatchKey: [RelevanceTarget: RelevanceVerdict]] = [:]
    private var flips: [RelevanceTarget: [Double]] = [:]
    /// The last verdicts written to `relevance.json`, for the first frame after launch (§4.3).
    private var mirrored: [String: [String: RelevanceVerdict]] = [:]

    /// `directory`: the account's `relay-apps/<account>/` (nil: in memory only, for tests).
    public init(device: RelevanceDevice, directory: URL?, clock: @escaping () -> Date = Date.init, timeZone: @escaping () -> TimeZone = { TimeZone.current }, scheduler: RelevanceScheduler = RelevanceTimerScheduler()) {
        self.device = device
        self.directory = directory
        self.clock = clock
        self.timeZone = timeZone
        self.scheduler = scheduler
        // The account's own files under `_relevance/` (an app id never starts with "_", so no app's folder is it).
        let own = directory?.appendingPathComponent("_relevance", isDirectory: true)
        RelevanceEngine.migrate(directory)
        self.person = RelevancePerson(directory: own, device: device.id)
        if let file = own?.appendingPathComponent("verdicts.json"), let data = try? Data(contentsOf: file), let mirrored = try? JSONDecoder().decode([String: [String: RelevanceVerdict]].self, from: data) {
            self.mirrored = mirrored
        }
        self.person.onChange = { [weak self] in
            self?.refresh()
        }
    }

    /// Before `_relevance/`: `relevance/person.json` and `relevance.json` in the account's folder.
    private static func migrate(_ directory: URL?) {
        guard let directory else { return }
        let fm = FileManager.default
        let own = directory.appendingPathComponent("_relevance", isDirectory: true)
        let moves = [(directory.appendingPathComponent("relevance/person.json"), own.appendingPathComponent("person.json")), (directory.appendingPathComponent("relevance.json"), own.appendingPathComponent("verdicts.json"))]
        for (from, to) in moves where fm.fileExists(atPath: from.path) && !fm.fileExists(atPath: to.path) {
            try? fm.createDirectory(at: own, withIntermediateDirectories: true)
            try? fm.moveItem(at: from, to: to)
        }
    }

    /// The engine's clock.
    public var now: Date {
        return self.clockOverride ?? self.clock()
    }

    // MARK: - Inputs

    /// An app's head, manifest, lock or data changed (a new head re-evaluates its targets, §4.1).
    public func setApp(_ app: RelevanceApp) {
        self.apps[app.id] = app
        self.refresh(bot: app.bot)
    }

    /// The app's data changed (`app_changed kind=data`).
    public func setAppData(app id: String, data: RelexValue, updated: [String: Double], etag: String) {
        guard var app = self.apps[id] else { return }
        app.data = data
        app.dataUpdated = updated
        app.dataEtag = etag
        self.setApp(app)
    }

    public func removeApp(_ id: String) {
        guard let app = self.apps.removeValue(forKey: id) else { return }
        self.stores[id] = nil
        self.refresh(bot: app.bot)
    }

    /// The app's event log, state and counters (created on first use).
    public func store(app id: String) -> RelevanceStore {
        if let store = self.stores[id] {
            return store
        }
        let store = RelevanceStore(app: id, device: self.device.id, directory: self.directory?.appendingPathComponent("\(id)/relevance", isDirectory: true))
        store.onChange = { [weak self] in
            guard let self, let bot = self.apps[id]?.bot else { return }
            self.refresh(bot: bot)
        }
        self.stores[id] = store
        return store
    }

    /// The Hub's widgets with specs (replaces the set).
    public func setHubWidgets(_ widgets: [RelevanceHubWidget]) {
        let bots = Set(self.hubWidgets.values.map(\.bot)).union(widgets.map(\.bot))
        self.hubWidgets = Dictionary(widgets.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for bot in bots {
            self.refresh(bot: bot)
        }
    }

    /// A bot's compiled Hub scenes (nil: none). Their `data` is `{<slug>: that Hub widget's data}` (SPEC §4).
    public func setHubScenes(bot: String, scenes: RelexValue?) {
        self.scenes[bot] = scenes.map(RelevanceScenes.decode)
        self.refresh(bot: bot)
    }

    // MARK: - The person's actions that are events

    /// The widget's ✕ or the tile menu's dismiss: a `dismiss` event in the app's log (`dismissed()` reads it).
    public func dismiss(app: String, widget: String) {
        try? self.store(app: app).append(type: "dismiss", widget: widget, at: self.nowMs)
    }

    /// "End Snooze" ends both kinds: the person's synced one and a page's `relay.widget.snooze` in the log.
    public func endSnooze(_ target: RelevanceTarget) {
        let now = self.now
        self.person.endSnooze(target, now: now)
        if case let .widget(app, widget) = target, let last = self.store(app: app).log.events.last(where: { $0.type == "snooze" && ($0.widget == nil || $0.widget == widget) }), (last.props["until"].number ?? 0) > self.nowMs {
            try? self.store(app: app).append(type: "snooze", widget: widget, props: .map(["until": .number(self.nowMs)]), at: self.nowMs)
        }
    }

    // MARK: - Verdicts

    /// The verdict of one target on one surface, from the cache while it is current.
    public func verdict(_ target: RelevanceTarget, surface: RelevanceSurface) -> RelevanceVerdict {
        guard let bot = self.bot(of: target) else {
            return self.mirrored[surface.rawValue]?[target.key] ?? self.person.state.apply(.noSpec, key: target.key, now: self.nowMs)
        }
        return self.batch(bot: bot, surface: surface).verdicts[target] ?? self.person.state.apply(.noSpec, key: target.key, now: self.nowMs)
    }

    /// Verdicts for the Apps grid's items, keyed as `RelevanceCompose.apps` wants (`RelevanceTarget.key`).
    public func appsVerdicts(for items: [RelayAppsGridItem]) -> [String: RelevanceVerdict] {
        var out: [String: RelevanceVerdict] = [:]
        for item in items {
            guard let target = RelevanceEngine.target(of: item) else { continue }
            out[target.key] = self.verdict(target, surface: .apps)
        }
        return out
    }

    /// The Apps grid's items as composition tiles: the Browser fixed, pins from the person, the sizes the widgets
    /// declare. `personSizes`: the person's Size choices (`<app>/<widget>` → size), when the grid keeps them apart.
    public func appsTiles(_ items: [RelayAppsGridItem], layout: RelayAppsLayoutState, personSizes: [String: String] = [:]) -> [RelevanceCompose.AppsTile] {
        return items.map { item in
            switch item {
            case .browser:
                return RelevanceCompose.AppsTile(key: "browser", fixed: true)
            case let .app(id):
                let key = RelevanceTarget.icon(app: id).key
                return RelevanceCompose.AppsTile(key: key, pinned: self.person.state.isPinned(key))
            case let .widget(app, widget, size):
                let key = RelevanceTarget.widget(app: app, widget: widget).key
                let sizes = layout.widget(app, widget)?.sizes.map(\.rawValue) ?? [size.rawValue]
                return RelevanceCompose.AppsTile(key: key, pinned: self.person.state.isPinned(key), personSize: personSizes["\(app)/\(widget)"], size: size.rawValue, sizes: sizes)
            }
        }
    }

    public static func target(of item: RelayAppsGridItem) -> RelevanceTarget? {
        switch item {
        case .browser:
            return nil
        case let .app(id):
            return .icon(app: id)
        case let .widget(app, widget, _):
            return .widget(app: app, widget: widget)
        }
    }

    /// Verdicts for Hub tiles by their ids: a registered Hub widget's own, else no spec.
    public func hubVerdicts(for ids: [String]) -> [String: RelevanceVerdict] {
        var out: [String: RelevanceVerdict] = [:]
        for id in ids {
            out[id] = self.verdict(.hub(id: id), surface: .hub)
        }
        return out
    }

    /// Each bot's active Hub scene.
    public func activeScenes() -> [String: RelevanceActiveScene] {
        var out: [String: RelevanceActiveScene] = [:]
        for bot in self.scenes.keys {
            if let scene = self.batch(bot: bot, surface: .hub).scene, !scene.id.isEmpty {
                out[bot] = scene
            }
        }
        return out
    }

    /// Every current verdict of a surface (the debug remote's `relevance do=state`).
    public func allVerdicts(surface: RelevanceSurface) -> [RelevanceTarget: RelevanceVerdict] {
        var out: [RelevanceTarget: RelevanceVerdict] = [:]
        for bot in self.bots {
            out.merge(self.batch(bot: bot, surface: surface).verdicts) { _, new in new }
        }
        return out
    }

    /// Whether the target flipped between shown and hidden more than six times in the last day (§4.4).
    public func isFlapping(_ target: RelevanceTarget) -> Bool {
        let since = self.nowMs - Relex.dayMs
        return (self.flips[target] ?? []).filter { $0 > since }.count > RelevanceLimits.flipsPerDay
    }

    /// The engine's version in reports.
    public static let version = "1.0"

    /// `deviceName`: the device's name for the bot's report ("iPhone 18 Pro").
    public func report(deviceName: String? = nil) -> RelevanceDeviceReport {
        var verdicts: [String: RelevanceDeviceReport.Verdict] = [:]
        var flapping: [String] = []
        for surface in RelevanceSurface.allCases {
            for (target, v) in self.allVerdicts(surface: surface) {
                let isHub: Bool
                if case .hub = target {
                    isHub = true
                } else {
                    isHub = false
                }
                guard isHub == (surface == .hub) else { continue }
                verdicts[target.key] = RelevanceDeviceReport.Verdict(show: v.show, by: v.by.rawValue, rule: v.rule, priority: v.priority, size: v.size, reason: v.reason, until: v.until, error: v.error)
                if self.isFlapping(target) {
                    flapping.append(target.key)
                }
            }
        }
        let zone = self.timeZone()
        var counters: [String: RelevanceEngagement.Counters] = [:]
        for (app, store) in self.stores {
            for (widget, value) in store.engagement.dailyAggregates(timeZone: zone) {
                counters[RelevanceTarget.widget(app: app, widget: widget).key] = value
            }
        }
        let now = self.nowMs
        let device = RelevanceDeviceReport.Device(id: self.device.id, name: deviceName, form: self.device.form, platform: self.device.platform, tz: zone.identifier)
        // Only keys the plugin accepts: one it refuses would refuse the whole report (SPEC §7).
        let ok = RelevanceTarget.isSyncable
        return RelevanceDeviceReport(device: device, engine: .init(ir: Relex.irVersion, version: RelevanceEngine.version), verdicts: verdicts.filter { ok($0.key) }, pins: self.person.state.pins.filter(ok), shownNow: self.person.state.shownNow.filter { $0.value > now && ok($0.key) }, flapping: flapping.sorted().filter(ok), counters: counters.filter { ok($0.key) })
    }

    /// Every verdict of a surface as at `date`, with `overlay`'s hypothetical inputs: fresh, uncached, nothing kept
    /// (`relevance_snapshot`, `relevance_explain at=`). The person's choices apply as at that instant.
    public func verdictsAt(_ date: Date, surface: RelevanceSurface, overlay: Overlay? = nil) -> [RelevanceTarget: RelevanceVerdict] {
        return self.batchesAt(date, surface: surface, overlay: overlay).verdicts
    }

    /// Each bot's active Hub scene as at `date`.
    public func activeScenesAt(_ date: Date, overlay: Overlay? = nil) -> [String: RelevanceActiveScene] {
        return self.batchesAt(date, surface: .hub, overlay: overlay).scenes
    }

    private func batchesAt(_ date: Date, surface: RelevanceSurface, overlay: Overlay?) -> (verdicts: [RelevanceTarget: RelevanceVerdict], scenes: [String: RelevanceActiveScene]) {
        let saved = self.overlay
        self.overlay = overlay ?? saved
        defer { self.overlay = saved }
        let now = (date.timeIntervalSince1970 * 1000).rounded(.down)
        let offsetMin = Double(self.timeZone().secondsFromGMT(for: date)) / 60
        let horizon = now + RelevanceEngine.maxHorizonMs
        var verdicts: [RelevanceTarget: RelevanceVerdict] = [:]
        var scenes: [String: RelevanceActiveScene] = [:]
        for bot in self.bots {
            let batch = self.evaluate(bot: bot, surface: surface, now: now, offsetMin: offsetMin)
            for (target, var v) in batch.verdicts {
                if let u = v.until, u > horizon {
                    v.until = horizon
                }
                verdicts[target] = v
            }
            if let scene = batch.scene, !scene.id.isEmpty {
                scenes[bot] = scene
            }
        }
        return (verdicts, scenes)
    }

    /// A widget drawn in one of its faces (`widget_snapshot face=`, design §6.5): the rule whose face (or id) is
    /// `face`, as if it matched now (its priority, size and reason evaluated with the current inputs). nil: no such
    /// face; "otherwise" names the otherwise outcome.
    public func faceVerdict(_ target: RelevanceTarget, face: String) -> RelevanceVerdict? {
        guard case let .widget(appId, widget) = target, let app = self.apps[appId], case let .success(lock)? = app.lock, case let .success(spec)? = lock.widgets[widget] else {
            return nil
        }
        let program = spec.program
        var rule: RelexRule?
        if face == "otherwise" || (program.otherwise.face ?? program.otherwise.id) == face {
            rule = program.otherwise
        } else {
            rule = program.rules.first { ($0.face ?? $0.id) == face } ?? program.rules.first { $0.id == face }
        }
        guard var chosen = rule else { return nil }
        chosen.when = .literal(.bool(true))
        let now = self.nowMs
        let entry = Entry(target: target, spec: .success(spec), app: app, hub: nil, dependencies: [])
        let inputs = self.inputs(entry, surface: .apps, now: now, offsetMin: Double(self.timeZone().secondsFromGMT(for: self.now)) / 60, visible: [:])
        let outcome = RelexEvaluator.evaluate(RelexProgram(lets: program.lets, track: program.track, rules: [chosen], otherwise: program.otherwise), inputs)
        var verdict = RelevanceVerdict(outcome: outcome)
        verdict.show = true
        return verdict
    }

    func knowsHubWidget(_ id: String) -> Bool {
        return self.hubWidgets[id] != nil
    }

    /// One verdict outside the cache (a Hub widget the engine was not given), with no data.
    func evaluateDetached(_ target: RelevanceTarget, spec: Result<RelevanceSpec, RelevanceSpec.Failure>, surface: RelevanceSurface, now: Date) -> RelevanceVerdict {
        let ms = (now.timeIntervalSince1970 * 1000).rounded(.down)
        let offset = Double(self.timeZone().secondsFromGMT(for: now)) / 60
        switch spec {
        case let .failure(failure):
            return self.person.state.apply(.failOpen(failure.description), key: target.key, now: ms)
        case let .success(spec):
            let inputs = RelexInputs(now: ms, tz: self.timeZone(), tzOffsetMin: offset, device: self.device.value, surface: surface.rawValue, place: self.device.place, online: self.device.online, snoozedUntil: self.person.state.snoozedUntil(target.key, now: ms))
            let outcome = RelexEvaluator.evaluate(spec.program, inputs)
            return self.person.state.apply(RelevanceVerdict(outcome: outcome), key: target.key, now: ms, snoozedUntil: outcome.snoozeUntil)
        }
    }

    // MARK: - Evaluation

    var nowMs: Double {
        return (self.now.timeIntervalSince1970 * 1000).rounded(.down)
    }

    private var bots: Set<String> {
        return Set(self.apps.values.map(\.bot)).union(self.hubWidgets.values.map(\.bot)).union(self.scenes.keys)
    }

    private func bot(of target: RelevanceTarget) -> String? {
        switch target {
        case let .widget(app, _), let .icon(app):
            return self.apps[app]?.bot
        case let .hub(id):
            return self.hubWidgets[id]?.bot
        }
    }

    /// Re-evaluates what is stale (all bots, or one), publishes the moves, and sets the timer.
    public func refresh(bot: String? = nil) {
        var changed = Set<RelevanceTarget>()
        let targetBots = bot.map { [$0] } ?? Array(self.bots)
        for b in targetBots {
            for surface in RelevanceSurface.allCases {
                let key = BatchKey(bot: b, surface: surface)
                let batch = self.batch(bot: b, surface: surface)
                let before = self.lastPublished[key] ?? [:]
                for (target, v) in batch.verdicts {
                    let old = before[target]
                    if old == nil || old!.show != v.show || old!.by != v.by || old!.rule != v.rule || old!.priority != v.priority || old!.size != v.size {
                        changed.insert(target)
                        if let old, old.show != v.show {
                            self.flips[target, default: []].append(self.nowMs)
                        }
                    }
                }
                for target in before.keys where batch.verdicts[target] == nil {
                    changed.insert(target)
                }
                self.lastPublished[key] = batch.verdicts
            }
        }
        // Bots that are gone.
        if bot == nil {
            let live = self.bots
            for key in Array(self.lastPublished.keys) where !live.contains(key.bot) {
                if let old = self.lastPublished[key] {
                    changed.formUnion(old.keys)
                }
                self.lastPublished[key] = nil
                self.batches[key] = nil
            }
        }
        self.pruneFlips()
        self.schedule()
        if !changed.isEmpty {
            self.saveMirror()
            self.onChange?(changed)
        }
    }

    private func schedule() {
        guard self.foreground else {
            self.scheduler.cancel()
            self.scheduledAt = nil
            return
        }
        let now = self.nowMs
        var earliest = Double.infinity
        for (key, batch) in self.batches where self.bots.contains(key.bot) {
            if let until = batch.until {
                earliest = Swift.min(earliest, until)
            }
        }
        guard earliest.isFinite else {
            self.scheduler.cancel()
            self.scheduledAt = nil
            return
        }
        // Not less than 60 s after the last fire (§4.4); an overdue recheck runs now, however busy other bots keep
        // the engine meanwhile.
        let floor = (self.lastFireMs ?? -Double.infinity) + RelevanceLimits.recheckFloorMs
        let at = Date(timeIntervalSince1970: Swift.max(earliest, floor, now) / 1000)
        if self.scheduledAt == at {
            return
        }
        self.scheduledAt = at
        self.scheduler.schedule(at: at) { [weak self] in
            guard let self else { return }
            self.scheduledAt = nil
            self.lastFireMs = self.nowMs
            self.refresh()
        }
    }

    private func pruneFlips() {
        let since = self.nowMs - Relex.dayMs
        for (target, list) in self.flips {
            let kept = list.filter { $0 > since }
            self.flips[target] = kept.isEmpty ? nil : kept
        }
    }

    private func saveMirror() {
        guard let file = self.directory?.appendingPathComponent("_relevance/verdicts.json") else { return }
        var out: [String: [String: RelevanceVerdict]] = [:]
        for (key, verdicts) in self.lastPublished {
            for (target, v) in verdicts {
                out[key.surface.rawValue, default: [:]][target.key] = v
            }
        }
        self.mirrored = out
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(out) {
            try? data.write(to: file, options: .atomic)
        }
    }

    /// The cache key of a bot's batch (§4.3): its specs, data, state, log and counters, the person's choices, the
    /// device, the zone and the surface.
    private func cacheKey(bot: String, surface: RelevanceSurface, offsetMin: Double) -> String {
        var parts: [String] = [surface.rawValue, self.device.cacheKey, "\(self.person.revision)", self.timeZone().identifier, "\(offsetMin)"]
        for app in self.apps.values.filter({ $0.bot == bot }).sorted(by: { $0.id < $1.id }) {
            parts.append("\(app.id):\(app.lockVersion):\(app.dataEtag):\(app.widgets.map(\.id).joined(separator: ",")):\(self.stores[app.id]?.revision ?? "-")")
        }
        for widget in self.hubWidgets.values.filter({ $0.bot == bot }).sorted(by: { $0.id < $1.id }) {
            let hash: String
            switch widget.spec {
            case let .success(spec)?: hash = spec.hash
            case .failure?: hash = "error"
            case nil: hash = "-"
            }
            parts.append("\(widget.id):\(hash):\(widget.dataEtag)")
        }
        if let scenes = self.scenes[bot] {
            parts.append("scenes:\((try? scenes.get())?.hash ?? "error")")
        }
        return parts.joined(separator: "|")
    }

    private func batch(bot: String, surface: RelevanceSurface) -> Batch {
        let now = self.nowMs
        let zone = self.timeZone()
        let date = Date(timeIntervalSince1970: now / 1000)
        let offsetMin = Double(zone.secondsFromGMT(for: date)) / 60
        let key = self.cacheKey(bot: bot, surface: surface, offsetMin: offsetMin)
        let batchKey = BatchKey(bot: bot, surface: surface)
        if let cached = self.batches[batchKey], cached.key == key, cached.at <= now, now < (cached.until ?? .infinity) {
            return cached
        }
        var batch = self.evaluate(bot: bot, surface: surface, now: now, offsetMin: offsetMin)
        batch.key = key
        batch.at = now
        // (The evaluator caps calendar horizons at the zone's next offset change itself.) No verdict looks further
        // ahead than ten years: a reported instant stays a sane integer.
        let horizon = now + RelevanceEngine.maxHorizonMs
        for (target, v) in batch.verdicts {
            if let u = v.until, u > horizon {
                batch.verdicts[target]?.until = horizon
            }
            if let u = v.reasonUntil, u > horizon {
                batch.verdicts[target]?.reasonUntil = horizon
            }
        }
        if let u = batch.scene?.until, u > horizon {
            batch.scene?.until = horizon
        }
        var until = Double.infinity
        for v in batch.verdicts.values {
            if let u = v.until {
                until = Swift.min(until, u)
            }
        }
        if let u = batch.scene?.until {
            until = Swift.min(until, u)
        }
        batch.until = until.isFinite ? until : nil
        self.batches[batchKey] = batch
        return batch
    }

    private struct Entry {
        var target: RelevanceTarget
        var spec: Result<RelevanceSpec, RelevanceSpec.Failure>?
        var app: RelevanceApp?
        var hub: RelevanceHubWidget?
        /// `<app>/<widget>` names this target's `visible()` reads.
        var dependencies: [String]
    }

    private func evaluate(bot: String, surface: RelevanceSurface, now: Double, offsetMin: Double) -> Batch {
        var entries: [Entry] = []
        for app in self.apps.values.filter({ $0.bot == bot }).sorted(by: { $0.id < $1.id }) {
            var lockFailure: RelevanceSpec.Failure?
            var lock: RelevanceLock?
            switch app.lock {
            case let .success(value)?: lock = value
            case let .failure(failure)?: lockFailure = failure
            case nil: break
            }
            for widget in app.widgets {
                let spec: Result<RelevanceSpec, RelevanceSpec.Failure>? = lockFailure.map { .failure($0) } ?? lock?.widgets[widget.id]
                let deps = ((try? spec?.get())?.dependencies ?? []).map { $0.contains("/") ? $0 : "\(app.id)/\($0)" }
                entries.append(Entry(target: .widget(app: app.id, widget: widget.id), spec: spec, app: app, hub: nil, dependencies: deps))
            }
            let iconSpec: Result<RelevanceSpec, RelevanceSpec.Failure>? = lockFailure.map { .failure($0) } ?? lock?.icon
            let iconDeps = ((try? iconSpec?.get())?.dependencies ?? []).map { $0.contains("/") ? $0 : "\(app.id)/\($0)" }
            entries.append(Entry(target: .icon(app: app.id), spec: iconSpec, app: app, hub: nil, dependencies: iconDeps))
        }
        for widget in self.hubWidgets.values.filter({ $0.bot == bot }).sorted(by: { $0.id < $1.id }) {
            let deps = (try? widget.spec?.get())?.dependencies ?? []
            entries.append(Entry(target: .hub(id: widget.id), spec: widget.spec, app: nil, hub: widget, dependencies: deps))
        }
        let ordered = self.dependencyOrder(entries)
        var verdicts: [RelevanceTarget: RelevanceVerdict] = [:]
        var visible: [String: Bool] = [:]
        func run(_ entry: Entry) {
            var v = self.ruleVerdict(entry, surface: surface, now: now, offsetMin: offsetMin, visible: visible)
            for dep in entry.dependencies {
                if let other = self.verdictByName(dep, in: verdicts), let u = other.until {
                    v.until = Swift.min(v.until ?? .infinity, u)
                }
            }
            verdicts[entry.target] = v
            if let name = entry.target.widgetKey {
                visible[name] = v.show
            }
        }
        for entry in ordered {
            run(entry)
        }
        let grouped = self.applyGroups(entries: ordered, verdicts: &verdicts)
        if !grouped.isEmpty {
            // Widgets whose visible() read a group's loser see the group's answer.
            for name in grouped {
                visible[name] = false
            }
            for entry in ordered where entry.dependencies.contains(where: grouped.contains) {
                run(entry)
            }
            _ = self.applyGroups(entries: ordered, verdicts: &verdicts)
        }
        var batch = Batch(key: "", verdicts: verdicts, scene: nil, sceneError: nil, until: nil)
        if surface == .hub, let scenes = self.scenes[bot] {
            switch scenes {
            case let .success(value):
                var data: [String: RelexValue] = [:]
                var updated: [String: Double] = [:]
                for widget in self.hubWidgets.values where widget.bot == bot {
                    data[widget.slug] = widget.data
                    if let at = widget.dataUpdated.values.max() {
                        updated[widget.slug] = at
                    }
                }
                batch.scene = self.activeScene(value, data: .map(data), dataUpdated: updated, now: now, offsetMin: offsetMin)
            case let .failure(failure):
                batch.sceneError = failure.description
            }
        }
        return batch
    }

    private func verdictByName(_ name: String, in verdicts: [RelevanceTarget: RelevanceVerdict]) -> RelevanceVerdict? {
        guard let slash = name.firstIndex(of: "/") else { return nil }
        return verdicts[.widget(app: String(name[..<slash]), widget: String(name[name.index(after: slash)...]))]
    }

    /// Targets after the ones their `visible()` reads; a cycle keeps the declared order.
    private func dependencyOrder(_ entries: [Entry]) -> [Entry] {
        var byName: [String: Int] = [:]
        for (index, entry) in entries.enumerated() {
            if let name = entry.target.widgetKey {
                byName[name] = index
            }
        }
        var state = [Int](repeating: 0, count: entries.count) // 0 new, 1 visiting, 2 done
        var out: [Entry] = []
        func visit(_ index: Int) {
            if state[index] != 0 {
                return
            }
            state[index] = 1
            for dep in entries[index].dependencies {
                if let other = byName[dep], state[other] == 0 {
                    visit(other)
                }
            }
            state[index] = 2
            out.append(entries[index])
        }
        for index in entries.indices {
            visit(index)
        }
        return out
    }

    private func ruleVerdict(_ entry: Entry, surface: RelevanceSurface, now: Double, offsetMin: Double, visible: [String: Bool]) -> RelevanceVerdict {
        let key = entry.target.key
        let personState = self.person.state
        guard let specResult = entry.spec else {
            return personState.apply(.noSpec, key: key, now: now)
        }
        let spec: RelevanceSpec
        switch specResult {
        case let .success(value):
            spec = value
        case let .failure(failure):
            return personState.apply(.failOpen(failure.description), key: key, now: now)
        }
        let inputs = self.inputs(entry, surface: surface, now: now, offsetMin: offsetMin, visible: visible)
        let outcome = RelexEvaluator.evaluate(spec.program, inputs)
        return personState.apply(RelevanceVerdict(outcome: outcome), key: key, now: now, snoozedUntil: outcome.snoozeUntil)
    }

    private func inputs(_ entry: Entry, surface: RelevanceSurface, now: Double, offsetMin: Double, visible: [String: Bool]) -> RelexInputs {
        let key = entry.target.key
        let personState = self.person.state
        var widgetId: String?
        if case let .widget(_, widget) = entry.target {
            widgetId = widget
        }
        var events: [RelexEvent] = []
        var state = RelexValue.emptyMap
        var data = RelexValue.emptyMap
        var updated: [String: Double] = [:]
        if let app = entry.app {
            let store = self.store(app: app.id)
            events = store.events(widget: widgetId, timeZone: self.timeZone())
            state = store.state.value
            data = app.data
            updated = app.dataUpdated
            if let overlay = self.overlay {
                events += overlay.events[app.id] ?? []
                if let extra = overlay.data[app.id], !extra.isEmpty, case var .map(map) = data {
                    for (key, value) in extra {
                        map[key] = value
                        updated[key] = now
                    }
                    data = .map(map)
                }
                if let extra = overlay.state[app.id], !extra.isEmpty, case var .map(map) = state {
                    for (key, value) in extra {
                        map[key] = value.isNull ? nil : value
                    }
                    state = .map(map)
                }
            }
        } else if let hub = entry.hub {
            data = hub.data
            updated = hub.dataUpdated
            if let value = self.overlay?.hubData[hub.id] {
                data = value
                if case let .map(map) = value {
                    for key in map.keys {
                        updated[key] = now
                    }
                }
            }
        }
        var selfInfo: [String: RelexValue] = ["pinned": .bool(personState.isPinned(key))]
        if let widgetId, let app = entry.app, let shown = self.stores[app.id]?.engagement.local[widgetId]?.last(where: { $0.kind == "shown" }) {
            selfInfo["shown_at"] = .number(shown.t)
        }
        return RelexInputs(now: now, tz: self.timeZone(), tzOffsetMin: offsetMin, data: data, dataUpdated: updated, state: state, events: events, device: self.device.value, surface: surface.rawValue, place: self.device.place, widget: widgetId, app: entry.app?.id, verdicts: visible, selfInfo: .map(selfInfo), online: self.device.online, snoozedUntil: personState.snoozedUntil(key, now: now), maxSteps: RelevanceLimits.steps)
    }

    /// `explain` (design §6.2; the debug remote): each rule's `when` on this device now, its value and horizon (or its
    /// error), the `let`s, the matched rule and the verdict. Other widgets' `visible()` read the current verdicts.
    public func explain(_ target: RelevanceTarget, surface: RelevanceSurface, at: Date? = nil, overlay: Overlay? = nil) -> [String: Any] {
        let date = at ?? self.now
        let now = (date.timeIntervalSince1970 * 1000).rounded(.down)
        let offsetMin = Double(self.timeZone().secondsFromGMT(for: date)) / 60
        let saved = self.overlay
        self.overlay = overlay
        defer { self.overlay = saved }
        let hypothetical = at != nil || overlay != nil
        let all = hypothetical ? self.verdictsAt(date, surface: surface, overlay: overlay) : self.allVerdicts(surface: surface)
        var entry = Entry(target: target, spec: nil, app: nil, hub: nil, dependencies: [])
        switch target {
        case let .widget(app, widget):
            entry.app = self.apps[app]
            if let lock = entry.app?.lock {
                switch lock {
                case let .success(value): entry.spec = value.widgets[widget]
                case let .failure(failure): entry.spec = .failure(failure)
                }
            }
        case let .icon(app):
            entry.app = self.apps[app]
            if let lock = entry.app?.lock {
                switch lock {
                case let .success(value): entry.spec = value.icon
                case let .failure(failure): entry.spec = .failure(failure)
                }
            }
        case let .hub(id):
            entry.hub = self.hubWidgets[id]
            entry.spec = entry.hub?.spec
        }
        // SPEC.md §8 (`relevance_explain`); the device, its name, the state etag and the composition are the caller's.
        var out: [String: Any] = ["target": target.key, "surface": surface.rawValue, "at": Relex.int64(now)]
        let verdict = hypothetical ? (all[target] ?? self.person.state.apply(.noSpec, key: target.key, now: now)) : self.verdict(target, surface: surface)
        out["verdict"] = RelevanceEngine.verdictObject(verdict)
        let choice = self.person.state.choice(target.key)
        out["person"] = ["pinned": choice.pinned, "hidden": choice.hidden, "less": choice.less, "snoozed_until": choice.snoozedUntil.flatMap { $0 > now ? Relex.int64($0) as Any : nil } ?? NSNull(), "shown_now_until": choice.shownNowUntil.flatMap { $0 > now ? Relex.int64($0) as Any : nil } ?? NSNull()] as [String: Any]
        var visible: [String: Bool] = [:]
        for (other, v) in all {
            if let name = other.widgetKey {
                visible[name] = v.show
            }
        }
        let inputs = self.inputs(entry, surface: surface, now: now, offsetMin: offsetMin, visible: visible)
        var inputsOut: [String: Any] = ["events": inputs.events.filter { $0.t <= now }.count, "last_events": inputs.events.filter { $0.t <= now }.suffix(10).map { ["t": Relex.int64($0.t), "type": $0.type] as [String: Any] }, "data_keys": Array((inputs.data.jsonObject as? [String: Any] ?? [:]).keys).sorted(), "state": inputs.state.jsonObject, "tz": self.timeZone().identifier]
        if let app = entry.app {
            inputsOut["events_seq"] = self.stores[app.id]?.log.serverSeq ?? 0
            inputsOut["data_etag"] = app.dataEtag
        } else if let hub = entry.hub {
            inputsOut["data_etag"] = hub.dataEtag
        }
        out["inputs"] = inputsOut
        guard let specResult = entry.spec else {
            out["spec"] = "none"
            return out
        }
        guard case let .success(spec) = specResult else {
            if case let .failure(failure) = specResult {
                out["spec"] = "fails open: \(failure)"
            }
            return out
        }
        func describe(_ node: RelexNode) -> [String: Any] {
            switch RelexEvaluator.valueOrError(of: node, lets: spec.program.lets, track: spec.program.track, inputs: inputs) {
            case let .success(result):
                return ["value": result.value.jsonObject, "until": result.until.map { Relex.int64($0) as Any } ?? NSNull()]
            case let .failure(error):
                return ["error": error.message, "code": error.kind.rawValue]
            }
        }
        out["spec"] = spec.hash
        out["lets"] = spec.program.lets.mapValues { describe($0) }
        // The trace (SPEC §4 step 1): every rule looked at, up to the one that matched.
        var rules: [[String: Any]] = []
        for rule in spec.program.rules {
            var item: [String: Any] = ["rule": rule.id, "do": rule.hide ? "hide" : "show"]
            var matched = false
            if let when = rule.when {
                let result = describe(when)
                item.merge(result) { _, new in new }
                if result["error"] == nil {
                    matched = (result["value"] as? Bool) == true
                    item["matched"] = matched
                }
            } else {
                item["matched"] = false
            }
            rules.append(item)
            if matched {
                break
            }
        }
        out["rules"] = rules
        return out
    }

    /// A verdict as SPEC §8 writes it.
    public static func verdictObject(_ v: RelevanceVerdict) -> [String: Any] {
        return ["show": v.show, "by": v.by.rawValue, "rule": v.rule ?? NSNull(), "face": v.face ?? NSNull(), "priority": v.priority, "size": v.size ?? NSNull(), "reason": v.reason ?? NSNull(), "until": v.until.map { Relex.int64($0) as Any } ?? NSNull(), "reason_until": v.reasonUntil.map { Relex.int64($0) as Any } ?? NSNull(), "error": v.error ?? NSNull()]
    }

    /// Groups (§2.3): among one bot's visible widgets sharing a group id, only `max` stay; pinned and Show Now ones
    /// always stay (and count). Returns the `<app>/<widget>` names the groups hid.
    private func applyGroups(entries: [Entry], verdicts: inout [RelevanceTarget: RelevanceVerdict]) -> Set<String> {
        var groups: [String: [(entry: Entry, group: RelevanceGroup)]] = [:]
        var groupOrder: [String] = []
        for entry in entries {
            guard let group = (try? entry.spec?.get())?.group else { continue }
            if groups[group.id] == nil {
                groupOrder.append(group.id)
            }
            groups[group.id, default: []].append((entry, group))
        }
        var hidden = Set<String>()
        for id in groupOrder {
            guard let members = groups[id] else { continue }
            let shown = members.filter { verdicts[$0.entry.target]?.show == true }
            let fixed = shown.filter { m in verdicts[m.entry.target].map { $0.by == .pin || $0.by == .showNow } ?? false }
            let rest = shown.filter { m in !fixed.contains(where: { $0.entry.target == m.entry.target }) }
            let pick = members.first?.group.pick ?? .first
            let max = members.map(\.group.max).min() ?? 1
            let sorted = rest.sorted { a, b in
                let va = verdicts[a.entry.target]?.priority ?? 50, vb = verdicts[b.entry.target]?.priority ?? 50
                if pick == .best, va != vb {
                    return va > vb
                }
                if a.group.order != b.group.order {
                    return a.group.order < b.group.order
                }
                return a.entry.target.key < b.entry.target.key
            }
            let room = Swift.max(0, max - fixed.count)
            let winners = Array(sorted.prefix(room)) + fixed
            guard let winner = winners.first else { continue }
            let winnerName = self.name(of: winner.entry)
            for loser in sorted.dropFirst(room) {
                guard var v = verdicts[loser.entry.target] else { continue }
                v.show = false
                v.by = .group
                v.reason = RelayAppsStrings.current.after(winnerName)
                verdicts[loser.entry.target] = v
                if let name = loser.entry.target.widgetKey {
                    hidden.insert(name)
                }
            }
        }
        return hidden
    }

    private func name(of entry: Entry) -> String {
        switch entry.target {
        case let .widget(_, widget):
            return entry.app?.widgets.first(where: { $0.id == widget })?.name ?? widget
        case let .icon(app):
            return app
        case .hub:
            return entry.hub?.slug ?? entry.target.key
        }
    }

    private func activeScene(_ scenes: RelevanceScenes, data: RelexValue, dataUpdated: [String: Double], now: Double, offsetMin: Double) -> RelevanceActiveScene? {
        let inputs = RelexInputs(now: now, tz: self.timeZone(), tzOffsetMin: offsetMin, data: data, dataUpdated: dataUpdated, device: self.device.value, surface: RelevanceSurface.hub.rawValue, place: self.device.place, online: self.device.online)
        var until = Double.infinity
        for scene in scenes.scenes {
            guard let result = RelexEvaluator.value(of: scene.when, lets: scenes.lets, inputs: inputs) else { continue }
            if let u = result.until {
                until = Swift.min(until, u)
            }
            if result.value.isTrue {
                var priority = 50
                switch scene.priority {
                case .none:
                    break
                case let .fixed(n):
                    priority = Int(Swift.max(0, Swift.min(100, Relex.round(n))))
                case let .expression(node):
                    if let p = RelexEvaluator.value(of: node, lets: scenes.lets, inputs: inputs), let n = p.value.number {
                        priority = Int(Swift.max(0, Swift.min(100, Relex.round(n))))
                        if let u = p.until {
                            until = Swift.min(until, u)
                        }
                    }
                }
                return RelevanceActiveScene(id: scene.id, name: scene.name, priority: priority, slots: scene.slots, until: until.isFinite ? until : nil)
            }
        }
        // No scene is active (the bot's widgets compete as they are); when one may become active still matters.
        return until.isFinite ? RelevanceActiveScene(id: "", name: "", priority: 50, slots: nil, until: until) : nil
    }
}

/// The Hub's answer for one widget, in the shape of `RelayWidgetRelevanceVerdict` (`{visible, score?, recheck_at?,
/// reason?}`, docs/relay-nav-activity-hub.md §5.2).
public struct RelevanceHubAnswer: Equatable {
    public var visible: Bool
    /// The ordering priority (rounded to 5); nil without a spec ("no opinion").
    public var score: Double?
    public var recheckAt: Date?
    public var reason: String?
    public var verdict: RelevanceVerdict
}

/// Backs the Hub's `RelayWidgetRelevance` seam (branch relay/nav-hub, `RelayAppsCore/RelayWidgetRelevance.swift`)
/// with the engine (the conformance: `RelevanceHubProvider+Seam.swift`).
public final class RelevanceHubProvider {
    public let engine: RelevanceEngine

    public init(engine: RelevanceEngine) {
        self.engine = engine
    }

    /// `id`: the Hub's `<bot>.<slug>`; `relevance`: the record's `relevance` JSON text. A widget the engine knows
    /// (`setHubWidgets`) answers from its cache; another is evaluated from its spec with no data.
    public func answer(id: String, bot: String, relevance: String?, now: Date) -> RelevanceHubAnswer {
        var verdict: RelevanceVerdict
        if self.engine.knowsHubWidget(id) {
            verdict = self.engine.verdict(.hub(id: id), surface: .hub)
        } else if let spec = RelevanceSpec.decodeHub(json: relevance) {
            verdict = self.engine.evaluateDetached(.hub(id: id), spec: spec, surface: .hub, now: now)
        } else {
            verdict = self.engine.person.state.apply(.noSpec, key: RelevanceTarget.hub(id: id).key, now: now.timeIntervalSince1970 * 1000)
        }
        // A widget without a spec scores 50 (SPEC §4: no spec is priority 50), as one whose rules say so.
        let score = Double(verdict.orderPriority)
        return RelevanceHubAnswer(visible: verdict.show, score: score, recheckAt: verdict.untilDate, reason: verdict.reason, verdict: verdict)
    }
}

