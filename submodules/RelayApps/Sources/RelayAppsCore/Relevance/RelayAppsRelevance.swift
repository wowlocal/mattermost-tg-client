import Foundation
import UIKit

/// A problem with a bot's request, in words it can act on.
public struct RelevanceSpecProblem: Error {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// The relevance engine of one account, wired to its apps (design §7.1 P3; SPEC.md §7):
///
/// - Inputs: every app's widgets (the layout's manifests), its `relevance.lock.json` from the cached head, and its
///   data with each key's update time, fed to the engine when the manager changes.
/// - Sync with the plugin (0.13.1): the apps' event logs (`POST` / `GET …/events?after=`), their state, the person's
///   synced choices (`PUT /v1/relevance/person`), other devices' counters (`GET /v1/relevance`), and this device's
///   report (`PUT /v1/relevance/device`, 5 s after a change). On a pull of the apps, the foreground, and the plugin's
///   `app_changed kind=events|state` and `relevance_changed` events.
/// - The page bridge (`relay.event`, `relay.state`, `relay.widget.relevance`, `snooze`, `dismiss`, `done`):
///   `bridge(appId:widget:body:snapshot:)`.
/// - The Apps tab's composition: `composeApps`.
/// - The Hub: this account's `RelayHubStore.relevance` is this engine's `RelevanceHubProvider`; the store's widgets
///   (with their data) and the bots' scenes (`GET /v1/hub`, `hub_changed kind=scenes`) feed the engine.
@MainActor
public final class RelayAppsRelevance {
    private static var all: [RelayAppsAccountKey: RelayAppsRelevance] = [:]

    /// The account's relevance, made (and installed as the Hub's provider) on first use.
    public static func relevance(for manager: RelayAppsManager) -> RelayAppsRelevance {
        if let existing = self.all[manager.account] {
            return existing
        }
        let relevance = RelayAppsRelevance(manager: manager)
        self.all[manager.account] = relevance
        return relevance
    }

    public static func existing(account: RelayAppsAccountKey) -> RelayAppsRelevance? {
        return self.all[account]
    }

    /// The plugin's `relevance_changed {kind: person | counters}`.
    public static let changedEvent = "custom_org.relaychat.browser_relevance_changed"
    /// Posted (object: the relevance) when verdicts moved; `userInfo["targets"]`: `[RelevanceTarget]`.
    public static let didChange = Notification.Name("RelayAppsRelevance.didChange")
    /// Posted (object: the relevance) when the person acted on a widget itself (`relay.widget.done`, a dismiss): the
    /// tab applies the change after the "done" beat instead of waiting for its next appearance (design §5.3).
    public static let personActed = Notification.Name("RelayAppsRelevance.personActed")
    /// The "done" beat (design §5.3).
    public static let doneBeat: TimeInterval = 1.2

    public let engine: RelevanceEngine
    public let provider: RelevanceHubProvider
    public let account: RelayAppsAccountKey
    private weak var manager: RelayAppsManager?
    private var observer: Int?
    private var lifecycle: [NSObjectProtocol] = []
    private var appSignatures: [String: String] = [:]
    private var stateEtags: [String: String] = [:]
    private var syncing = false
    private var syncAgain = false
    /// A pull was asked for while a push-only sync ran: the next round pulls too.
    private var pullAgain = false
    private var hubObserver: Int?
    private var hubSignature = ""
    /// Page writes per app (relay.event, relay.state.set): times of the last minute's, by the real clock.
    private var pageWrites: [String: [Date]] = [:]
    /// A page may write this many times a minute, and no more while this many events wait to be sent (offline).
    public static let pageWritesPerMinute = 60
    public static let maxPendingEvents = 200
    private var lastSync: Date?
    private var pushWork: DispatchWorkItem?
    private var reportWork: DispatchWorkItem?
    /// The plugin has no relevance routes (before 0.13.1): no sync this session; the engine still runs locally.
    public private(set) var serverUnsupported = false
    public private(set) var log: [String] = []

    private init(manager: RelayAppsManager) {
        self.manager = manager
        self.account = manager.account
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("relay-apps/\(manager.account.rawValue)", isDirectory: true)
        let device = RelevanceDevice(id: RelayAppsRelevance.deviceId(), form: UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone")
        self.engine = RelevanceEngine(device: device, directory: directory)
        self.provider = RelevanceHubProvider(engine: self.engine)
        self.engine.onChange = { [weak self] targets in
            self?.engineChanged(targets)
        }
        self.engine.person.onChange = { [weak self] in
            guard let self else { return }
            self.engine.refresh()
            self.schedulePush()
        }
        self.observer = manager.addObserver { [weak self] in
            self?.appsChanged()
        }
        let center = NotificationCenter.default
        self.lifecycle.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.engine.foreground = true
                self?.sync(reason: "foreground")
            }
        })
        self.lifecycle.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.engine.foreground = false
            }
        })
        self.engine.foreground = UIApplication.shared.applicationState != .background
        // The Hub of this account asks this engine (per account, not the process-wide provider).
        let hub = RelayHubStore.store(for: manager)
        hub.relevance = self.provider
        self.hubObserver = hub.addObserver(early: true) { [weak self] in
            self?.hubChanged()
        }
        self.appsChanged()
        self.hubChanged()
    }

    /// This install's device id (`ios-<12 hex>`; never `bot` or `server`, which the plugin reserves).
    static func deviceId() -> String {
        let key = "relayRelevance.deviceId"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let id = "ios-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    /// "Suggestions on top" (design §2.5): promoted tiles move to the front; off, rules only hide and resize. Per device.
    public var suggestionsOnTop: Bool {
        get {
            return UserDefaults.standard.object(forKey: "relayRelevance.suggestionsOnTop.\(self.account.rawValue)") as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "relayRelevance.suggestionsOnTop.\(self.account.rawValue)")
            NotificationCenter.default.post(name: RelayAppsRelevance.personActed, object: self)
        }
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        self.log.append("\(stamp) \(text)")
        if self.log.count > 80 {
            self.log.removeFirst(self.log.count - 80)
        }
    }

    // MARK: Inputs

    /// The manager changed (a pull, a head, data, the layout): the apps the engine knows follow.
    private func appsChanged() {
        guard let manager = self.manager else { return }
        var seen = Set<String>()
        for app in manager.apps {
            seen.insert(app.id)
            let specs = manager.layout.widgets(app.id)
            let data = manager.data(app.id)
            let signature = "\(app.headVersion ?? "-")|\(data?.etag ?? "-")|\(specs.map { "\($0.id):\($0.name)" }.joined(separator: ","))|\(app.botUserId)"
            if self.appSignatures[app.id] == signature {
                continue
            }
            self.appSignatures[app.id] = signature
            var lock: Result<RelevanceLock, RelevanceSpec.Failure>?
            if let raw = manager.headSnapshot(app.id)?.files["relevance.lock.json"] {
                lock = RelevanceLock.decode(json: raw)
            }
            var items: [String: RelexValue] = [:]
            var updated: [String: Double] = [:]
            for (key, item) in data?.items ?? [:] {
                items[key] = (try? RelexValue(json: item.json)) ?? .null
                updated[key] = Double(item.updatedAt)
            }
            self.engine.setApp(RelevanceApp(id: app.id, bot: app.botUserId, widgets: specs.map { RelevanceApp.Widget(id: $0.id, name: $0.name) }, lock: lock, lockVersion: app.headVersion ?? "", data: .map(items), dataUpdated: updated, dataEtag: data?.etag ?? ""))
        }
        for id in self.appSignatures.keys where !seen.contains(id) {
            self.appSignatures[id] = nil
            self.engine.removeApp(id)
        }
        // A pull of the apps is also the moment to pull the relevance inputs (at most every 20 s from here).
        if manager.lastSync != nil, (self.lastSync.map { Date().timeIntervalSince($0) > 20 } ?? true) {
            self.sync(reason: "apps")
        }
    }

    /// The Hub store changed: its widgets (spec, data, data time) go to the engine.
    private func hubChanged() {
        guard let manager = self.manager else { return }
        let widgets = RelayHubStore.store(for: manager).widgets
        // A live card's newer local value (docs/relay-hub-live.md §8) does not move `dataRev`: its data and check time count.
        let signature = widgets.map { "\($0.id)|\($0.relevance?.hashValue ?? 0)|\($0.dataRev)|\($0.updatedAt.timeIntervalSince1970)|\($0.data?.hashValue ?? 0)|\($0.checkedAt?.timeIntervalSince1970 ?? 0)" }.joined(separator: ",")
        guard signature != self.hubSignature else { return }
        self.hubSignature = signature
        self.engine.setHubWidgets(widgets.map(RelayAppsRelevance.hubInput))
    }

    /// A Hub widget as the engine reads it. The data's etag is the server's `data_rev` and, for a live card, its check
    /// time: a live card's own check changes its data without moving `data_rev` (docs/relay-hub-live.md §8), and the
    /// engine's cache keys on the etag, so without the check time it kept the verdict of the old data (rc-3: the rain
    /// card's `now` went to 0 on the device and its "show while it rains" verdict stayed).
    nonisolated static func hubInput(_ widget: RelayHubWidget) -> RelevanceHubWidget {
        let data = widget.data.flatMap { try? RelexValue(json: Data($0.utf8)) } ?? .emptyMap
        var etag = "\(widget.dataRev)"
        if widget.live != nil, let checked = widget.checkedAt {
            etag += "@\(Int64((checked.timeIntervalSince1970 * 1000.0).rounded()))"
        }
        return RelevanceHubWidget(id: widget.id, bot: widget.bot, slug: widget.slug, relevanceJSON: widget.relevance, data: data, dataUpdatedAt: widget.updatedAt, dataEtag: etag)
    }

    /// The bots' Hub scenes (`GET /v1/hub`'s `scenes: {<bot>: compiled}`).
    private var sceneBots: Set<String> = []

    private func pullScenes() async {
        guard let response = await self.request("GET", "v1/hub"), response.status == 200 else { return }
        var seen = Set<String>()
        if case let .map(scenes) = response.value["scenes"] {
            for (bot, compiled) in scenes where !compiled.isNull {
                seen.insert(bot)
                self.engine.setHubScenes(bot: bot, scenes: compiled)
            }
        }
        for bot in self.sceneBots.subtracting(seen) {
            self.engine.setHubScenes(bot: bot, scenes: nil)
        }
        self.sceneBots = seen
    }

    /// The plugin's `hub_changed`: `kind=scenes` pulls the scenes (the store pulls the rest itself).
    public func handleHubEvent(data: Data) {
        guard let object = try? RelexValue(json: data), object["kind"].string == "scenes" else { return }
        Task { @MainActor in
            await self.pullScenes()
        }
    }

    private func engineChanged(_ targets: Set<RelevanceTarget>) {
        NotificationCenter.default.post(name: RelayAppsRelevance.didChange, object: self, userInfo: ["targets": Array(targets)])
        NotificationCenter.default.post(name: RelayWidgetRelevanceProviders.didChange, object: nil)
        // Widget pages draw their face (`relay.widget.onRelevance`).
        let apps = Set(targets.compactMap(\.app))
        for app in apps {
            self.manager?.widgets.relevanceDidChange(app)
        }
        self.scheduleReport()
    }

    // MARK: The person's actions on a tile (the menu, design §5.2; "Hidden for now", §5.1)

    public func pin(_ target: RelevanceTarget) {
        self.engine.person.pin(target)
    }

    public func unpin(_ target: RelevanceTarget) {
        self.engine.person.unpin(target)
    }

    public func snooze(_ target: RelevanceTarget, _ option: RelevancePerson.SnoozeOption) {
        let now = self.engine.now
        self.engine.person.snooze(target, until: RelevancePerson.snoozeEnd(option, now: now, timeZone: .current), now: now)
    }

    public func endSnooze(_ target: RelevanceTarget) {
        self.engine.endSnooze(target)
        self.schedulePush()
    }

    public func showLess(_ target: RelevanceTarget) {
        self.engine.person.showLess(target, now: self.engine.now)
    }

    public func showNow(_ target: RelevanceTarget) {
        self.engine.person.showNow(target, now: self.engine.now, timeZone: .current)
    }

    /// Every choice about the target goes (tests and the debug remote).
    public func forget(_ target: RelevanceTarget) {
        let device = self.engine.device.id
        let now = self.nowMs
        self.engine.person.update { $0.forget(target.key, now: now, device: device) }
        self.engine.endSnooze(target)
    }

    public func isPinned(_ target: RelevanceTarget) -> Bool {
        return self.engine.person.state.isPinned(target.key)
    }

    // MARK: Engagement (RelayWidgetHost)

    /// A widget tile was on screen for a second (once per appearance).
    func noteSeen(app: String, widget: String) {
        self.engine.store(app: app).noteSeen(widget: widget, at: self.nowMs)
    }

    /// A tap that opened the app, or a use of an interactive widget's control.
    func noteUsed(app: String, widget: String, _ use: RelevanceEngagement.Use) {
        self.engine.store(app: app).noteUsed(widget: widget, use, at: self.nowMs)
    }

    private var nowMs: Double {
        return (self.engine.now.timeIntervalSince1970 * 1000).rounded(.down)
    }

    // MARK: The Apps tab (design §2.5)

    public struct AppsComposition {
        /// The grid's items, composed (sizes included).
        public var items: [RelayAppsGridItem]
        /// "Hidden for now".
        public var hidden: [RelevanceCompose.Hidden]
        public var promoted: Set<String>
        public var pinned: Set<String>
        public var verdicts: [String: RelevanceVerdict]
    }

    /// The tab's current verdicts for `items` (taken when the tab appears; the tab keeps them while it is looked at).
    public func appsVerdicts(for items: [RelayAppsGridItem]) -> [String: RelevanceVerdict] {
        return self.engine.appsVerdicts(for: items)
    }

    /// `items` in the stored order → what the tab shows (design §2.5), with `verdicts` (`appsVerdicts`; a tile that
    /// has none, one that arrived meanwhile, takes its live verdict).
    public func composeApps(_ items: [RelayAppsGridItem], layout: RelayAppsLayoutState, verdicts: [String: RelevanceVerdict]) -> AppsComposition {
        var all = verdicts
        for item in items {
            if let target = RelevanceEngine.target(of: item), all[target.key] == nil {
                all[target.key] = self.engine.verdict(target, surface: .apps)
            }
        }
        let tiles = self.engine.appsTiles(items, layout: layout)
        let options = RelevanceCompose.AppsOptions(promote: self.engine.device.form == "tablet" ? 4 : 2, suggestionsOnTop: self.suggestionsOnTop)
        let result = RelevanceCompose.apps(tiles, verdicts: all, options: options)
        var byKey: [String: RelayAppsGridItem] = [:]
        for item in items {
            byKey[RelevanceEngine.target(of: item)?.key ?? "browser"] = item
        }
        var out: [RelayAppsGridItem] = []
        for tile in result.tiles {
            guard let item = byKey[tile.key] else { continue }
            if case let .widget(app, widget, size) = item, let composed = tile.size.flatMap(RelayWidgetSize.init(rawValue:)), composed != size {
                out.append(.widget(app: app, widget: widget, size: composed))
            } else {
                out.append(item)
            }
        }
        return AppsComposition(items: out, hidden: result.hidden, promoted: Set(result.tiles.filter(\.promoted).map(\.key)), pinned: Set(result.tiles.filter(\.pinned).map(\.key)), verdicts: all)
    }

    // MARK: The page bridge (`/__relay/relevance`)

    /// `relay.event`, `relay.state.*`, `relay.widget.relevance`, `snooze`, `dismiss`, `done`. `snapshot`: a bot's
    /// offscreen look at the app, which writes nothing.
    func bridge(appId: String, widget: String?, body: Data?, snapshot: Bool) -> [String: Any] {
        guard let body, let request = try? RelexValue(json: body), let op = request["op"].string else {
            return ["ok": false, "error": "bad_request"]
        }
        let store = self.engine.store(app: appId)
        let now = self.nowMs
        let writes: Set<String> = ["event", "state.set", "snooze", "dismiss", "done"]
        if snapshot, writes.contains(op) {
            return ["ok": false, "error": "snapshot", "message": "relay.\(op) writes nothing in a snapshot (a bot's offscreen look at the app)"]
        }
        let widgetId = request["widget"].string ?? widget
        // A page that writes in a loop, or a backlog while offline, is refused rather than flooding the log.
        if op == "event" || op == "state.set" {
            let now = Date()
            var times = (self.pageWrites[appId] ?? []).filter { now.timeIntervalSince($0) < 60 }
            if times.count >= RelayAppsRelevance.pageWritesPerMinute {
                return ["ok": false, "error": "rate_limited", "message": "relay.\(op): at most \(RelayAppsRelevance.pageWritesPerMinute) writes a minute"]
            }
            if op == "event", store.pendingEvents().count >= RelayAppsRelevance.maxPendingEvents {
                return ["ok": false, "error": "backlog", "message": "relay.event: \(RelayAppsRelevance.maxPendingEvents) events wait to be sent; try again when online"]
            }
            times.append(now)
            self.pageWrites[appId] = times
        }
        do {
            switch op {
            case "event":
                guard let type = request["type"].string, !type.isEmpty else {
                    return ["ok": false, "error": "bad_type", "message": "relay.event(type, props): type is a string"]
                }
                try store.append(type: type, props: request["props"], at: now)
                self.schedulePush()
                return ["ok": true, "value": NSNull()]
            case "state.get":
                return ["ok": true, "value": store.state.value[request["key"].string ?? ""].jsonObject]
            case "state.all":
                return ["ok": true, "value": store.state.value.jsonObject]
            case "state.set":
                guard let key = request["key"].string, !key.isEmpty else {
                    return ["ok": false, "error": "bad_key"]
                }
                try store.setState(key, request["value"], at: now)
                self.schedulePush()
                return ["ok": true, "value": NSNull()]
            case "relevance":
                guard let widgetId else {
                    return ["ok": true, "value": NSNull()]
                }
                return ["ok": true, "value": self.pageVerdict(app: appId, widget: widgetId, snapshot: snapshot)]
            case "snooze":
                guard let widgetId else {
                    return ["ok": false, "error": "not_a_widget", "message": "relay.widget.snooze is for widgets"]
                }
                var until = request["until"].number ?? 0
                if let duration = request["duration"].number {
                    until = now + duration
                }
                guard until > now else {
                    return ["ok": false, "error": "bad_until", "message": "relay.widget.snooze(duration ms | until: Date or ms in the future)"]
                }
                try store.append(type: "snooze", widget: widgetId, props: .map(["until": .number(until.rounded())]), at: now)
                self.personActed(app: appId, widget: widgetId)
                return ["ok": true, "value": NSNull()]
            case "dismiss":
                guard let widgetId else {
                    return ["ok": false, "error": "not_a_widget"]
                }
                try store.append(type: "dismiss", widget: widgetId, at: now)
                self.personActed(app: appId, widget: widgetId)
                return ["ok": true, "value": NSNull()]
            case "done":
                guard let widgetId else {
                    return ["ok": false, "error": "not_a_widget"]
                }
                try store.append(type: "\(widgetId).done", props: request["props"], at: now)
                self.personActed(app: appId, widget: widgetId)
                return ["ok": true, "value": NSNull()]
            default:
                return ["ok": false, "error": "unknown_op", "message": "unknown relevance op \(op)"]
            }
        } catch RelevanceStoreError.tooLarge {
            return ["ok": false, "error": "too_large", "message": "props at most 256 bytes; a state value 4 KB, the state 32 KB"]
        } catch {
            return ["ok": false, "error": "invalid", "message": "\(error)"]
        }
    }

    /// What `relay.widget.relevance` shows a widget's page: `{show, rule, face, priority, reason, by}`. `snapshot`: a
    /// bot's offscreen render (design §6.5), which may draw another face (`snapshotFaces`).
    func pageVerdict(app: String, widget: String, snapshot: Bool = false) -> [String: Any] {
        if snapshot, let face = self.snapshotFaces["\(app)/\(widget)"] {
            return face
        }
        return RelayAppsRelevance.faceJSON(self.engine.verdict(.widget(app: app, widget: widget), surface: .apps), by: nil)
    }

    public static func faceJSON(_ v: RelevanceVerdict, by: String?) -> [String: Any] {
        return ["show": v.show, "rule": v.rule ?? NSNull(), "face": v.face ?? NSNull(), "priority": v.priority, "reason": v.reason ?? NSNull(), "by": by ?? v.by.rawValue]
    }

    /// The faces offscreen renders draw (`relevance_snapshot` as of another instant, `widget_snapshot face=`), by
    /// `<app>/<widget>`; only snapshot pages read them, so nothing on the person's screen changes.
    public var snapshotFaces: [String: [String: Any]] = [:]

    // MARK: A bot's look ahead (design §6.5): `at` and `with`

    /// `at`: ms since the epoch, ISO 8601, or relative to now (`+3d`, `-2h`).
    public static func instant(_ text: String?, now: Date) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if let ms = Double(text), ms.isFinite {
            return Date(timeIntervalSince1970: ms / 1000)
        }
        if text.hasPrefix("+") || text.hasPrefix("-"), let ms = RelevanceSpec.duration(String(text.dropFirst())) {
            return now.addingTimeInterval((text.hasPrefix("-") ? -ms : ms) / 1000)
        }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) {
            return date
        }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: text)
    }

    /// `with: {events: [{app, type, widget?, props?, at?}], data: [{app, key, value} | {hub: <slug>, value}],
    /// state: [{app, key, value}]}` (JSON text) → hypothetical inputs, only for `bot`'s own apps and Hub widgets.
    public func overlay(_ json: String?, bot: String, at: Date) -> Result<RelevanceEngine.Overlay?, RelevanceSpecProblem> {
        guard let json, !json.isEmpty else { return .success(nil) }
        guard let value = try? RelexValue(json: Data(json.utf8)), case .map = value else {
            return .failure(RelevanceSpecProblem("with is a JSON object: {events?, data?, state?}"))
        }
        guard let manager = self.manager else { return .success(nil) }
        func ownApp(_ id: String?) -> String? {
            guard let id = id?.lowercased(), let app = manager.app(id), app.botUserId == bot else { return nil }
            return id
        }
        var overlay = RelevanceEngine.Overlay()
        let atMs = (at.timeIntervalSince1970 * 1000).rounded(.down)
        if case let .list(items) = value["events"] {
            for (i, item) in items.enumerated() {
                guard let app = ownApp(item["app"].string), let type = item["type"].string, !type.isEmpty else {
                    return .failure(RelevanceSpecProblem("with.events[\(i)]: {app (one of yours), type, widget?, props?, at?}"))
                }
                let t = RelayAppsRelevance.instant(item["at"].string ?? item["at"].number.map { Relex.numberText($0) }, now: at).map { ($0.timeIntervalSince1970 * 1000).rounded(.down) } ?? atMs
                overlay.events[app, default: []].append(RelexEvent(id: "with-\(i)", t: t, type: type, widget: item["widget"].string, props: item["props"]))
            }
        }
        if case let .list(items) = value["data"] {
            for (i, item) in items.enumerated() {
                if let slug = item["hub"].string {
                    guard let widget = RelayHubStore.store(for: manager).widgets.first(where: { $0.bot == bot && $0.slug == slug }) else {
                        return .failure(RelevanceSpecProblem("with.data[\(i)]: you have no Hub widget \(slug)"))
                    }
                    overlay.hubData[widget.id] = item["value"]
                    continue
                }
                guard let app = ownApp(item["app"].string), let key = item["key"].string else {
                    return .failure(RelevanceSpecProblem("with.data[\(i)]: {app (one of yours), key, value} or {hub: <slug>, value}"))
                }
                overlay.data[app, default: [:]][key] = item["value"]
            }
        }
        if case let .list(items) = value["state"] {
            for (i, item) in items.enumerated() {
                guard let app = ownApp(item["app"].string), let key = item["key"].string else {
                    return .failure(RelevanceSpecProblem("with.state[\(i)]: {app (one of yours), key, value}"))
                }
                overlay.state[app, default: [:]][key] = item["value"]
            }
        }
        return .success(overlay)
    }

    /// The app's state etag as the last pull saw it (`relevance_explain`'s inputs).
    public func stateEtag(_ app: String) -> String? {
        return self.stateEtags[app]
    }

    /// The tab's items as the grid shows them (the layout's, of apps and widgets that exist; `widgets_first`).
    public func appsItems() -> [RelayAppsGridItem] {
        guard let manager = self.manager else { return [] }
        let layout = manager.layout
        let items = layout.items.filter { item in
            switch item {
            case .browser:
                return true
            case let .app(id):
                return manager.app(id) != nil
            case let .widget(app, widget, _):
                return manager.app(app) != nil && layout.widget(app, widget) != nil
            }
        }
        if layout.widgetsFirst == true {
            return items.filter { $0.widgetKey != nil } + items.filter { $0.widgetKey == nil }
        }
        return items
    }

    private func personActed(app: String, widget: String) {
        self.schedulePush()
        NotificationCenter.default.post(name: RelayAppsRelevance.personActed, object: self, userInfo: ["app": app, "widget": widget])
    }

    // MARK: Sync (SPEC §7)

    private func schedulePush() {
        self.pushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.sync(reason: "push", pull: false)
            }
        }
        self.pushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// The plugin's events: `app_changed {app, kind: events | state}` and `relevance_changed`.
    public func handleEvent(name: String, data: Data) {
        guard let object = try? RelexValue(json: data) else { return }
        if name == RelayAppsRelevance.changedEvent {
            self.sync(reason: "relevance_changed \(object["kind"].string ?? "")")
            return
        }
        let kind = object["kind"].string ?? ""
        if kind == "events" || kind == "state", let app = object["app"].string {
            Task { @MainActor in
                if kind == "events" {
                    await self.pullEvents(app)
                } else {
                    await self.pullState(app)
                }
            }
        }
    }

    /// Sends what is pending, then (`pull`) brings the inputs in step.
    public func sync(reason: String, pull: Bool = true) {
        Task { @MainActor in
            await self.syncNow(reason: reason, pull: pull)
        }
    }

    public func syncNow(reason: String, pull: Bool = true) async {
        guard !self.serverUnsupported, self.manager != nil else { return }
        if self.syncing {
            self.syncAgain = true
            if pull {
                self.pullAgain = true
            }
            return
        }
        self.syncing = true
        defer { self.syncing = false }
        var doPull = pull
        repeat {
            self.syncAgain = false
            await self.pushPending()
            if doPull {
                await self.pullRelevance(reason: reason)
                await self.pullScenes()
            }
            doPull = self.pullAgain
            self.pullAgain = false
        } while self.syncAgain || doPull
    }

    private func request(_ method: String, _ path: String, _ body: Any? = nil) async -> (status: Int, value: RelexValue)? {
        guard let manager = self.manager else { return nil }
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        guard let response = await manager.request(method, path, body: data) else {
            return nil
        }
        if response.status == 404, path.hasPrefix("v1/relevance") {
            self.serverUnsupported = true
            self.note("the plugin has no relevance routes: local only")
        }
        return (response.status, (try? RelexValue(json: response.body)) ?? .null)
    }

    private func pushPending() async {
        let device = self.engine.device.id
        for app in self.appSignatures.keys.sorted() {
            let store = self.engine.store(app: app)
            let pending = store.pendingEvents()
            if !pending.isEmpty {
                for chunk in stride(from: 0, to: pending.count, by: 50).map({ Array(pending[$0 ..< min($0 + 50, pending.count)]) }) {
                    let events: [[String: Any]] = chunk.map { e in
                        var out: [String: Any] = ["id": e.id ?? "", "t": Relex.int64(e.t), "type": e.type]
                        if let widget = e.widget {
                            out["widget"] = widget
                        }
                        if !e.props.isNull {
                            out["props"] = e.props.jsonObject
                        }
                        return out
                    }
                    guard let response = await self.request("POST", "v1/apps/\(app)/events", ["device": device, "events": events]), response.status == 200 else {
                        self.note("events \(app): not sent")
                        break
                    }
                    var done: [String] = []
                    for key in ["accepted", "duplicates"] {
                        if case let .list(ids) = response.value[key] {
                            done += ids.compactMap(\.string)
                        }
                    }
                    if case let .list(rejected) = response.value["rejected"] {
                        for item in rejected {
                            if let id = item["id"].string {
                                done.append(id)
                                self.note("event \(id) rejected: \(item["error"].string ?? "") \(item["detail"].string ?? "")")
                            }
                        }
                    }
                    store.acknowledgeEvents(done, seq: nil)
                }
            }
            for (key, entry) in store.pendingState() {
                let sent: (status: Int, value: RelexValue)?
                if entry.value.isNull {
                    let escaped = key.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? key
                    sent = await self.request("DELETE", "v1/apps/\(app)/state/\(escaped)?t=\(Relex.int64(entry.t))&device=\(device)")
                } else {
                    let escaped = key.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? key
                    sent = await self.request("PUT", "v1/apps/\(app)/state/\(escaped)", ["value": entry.value.jsonObject, "t": Relex.int64(entry.t), "device": device])
                }
                if let sent, sent.status == 200 {
                    store.acknowledgeState([key: entry])
                    if let etag = sent.value["etag"].string {
                        self.stateEtags[app] = etag
                    }
                }
            }
        }
        let targets = self.engine.person.state.wireTargets()
        if !targets.isEmpty {
            var body: [String: Any] = [:]
            for (key, target) in targets {
                var entry: [String: Any] = ["t": Relex.int64(target.t)]
                entry["snoozed_until"] = target.snoozedUntil.map { Relex.int64($0) as Any } ?? NSNull()
                if let less = target.showLess {
                    entry["show_less"] = less
                }
                body[key] = entry
            }
            if let response = await self.request("PUT", "v1/relevance/person", ["device": device, "targets": body]), response.status == 200 {
                self.engine.person.acknowledge(wire: targets)
                self.mergePerson(response.value["person"])
            }
        }
    }

    /// `full`: a full read (`GET /v1/relevance`): choices it no longer lists were cleared elsewhere.
    private func mergePerson(_ person: RelexValue, full: Bool = false) {
        var wire: [String: RelevancePersonState.WireTarget] = [:]
        if case let .map(targets) = person["targets"] {
            for (key, value) in targets {
                guard let t = value["t"].number else { continue }
                // 0 (or null) is no snooze.
                wire[key] = RelevancePersonState.WireTarget(snoozedUntil: value["snoozed_until"].number.flatMap { $0 > 0 ? $0 : nil }, showLess: Relex.int(value["show_less"].number).map { Swift.max(0, Swift.min(RelevancePersonState.maxShowLess, $0)) }, t: t, device: value["device"].string)
            }
        } else if !full {
            return
        }
        self.engine.person.merge(wire: wire, full: full)
    }

    private func pullRelevance(reason: String) async {
        guard let response = await self.request("GET", "v1/relevance"), response.status == 200 else {
            self.note("pull (\(reason)) failed")
            return
        }
        self.lastSync = Date()
        let value = response.value
        if case let .map(apps) = value["apps"] {
            for (app, info) in apps where self.appSignatures[app] != nil {
                if let seq = Relex.int(info["events_seq"].number), seq != self.engine.store(app: app).log.serverSeq {
                    await self.pullEvents(app)
                }
                if let etag = info["state_etag"].string, etag != self.stateEtags[app] {
                    await self.pullState(app)
                }
            }
        }
        if case .map = value["person"] {
            self.mergePerson(value["person"], full: true)
        }
        if case let .list(devices) = value["devices"] {
            var byApp: [String: [String: [String: RelevanceEngagement.Counters]]] = [:]
            for entry in devices {
                let device = entry["device"].string ?? entry["device"]["id"].string ?? ""
                guard !device.isEmpty, device != self.engine.device.id, case let .map(counters) = entry["counters"] else { continue }
                for (key, raw) in counters {
                    guard case let .widget(app, widget)? = RelevanceTarget(key: key), let data = try? JSONSerialization.data(withJSONObject: raw.jsonObject), let decoded = try? JSONDecoder().decode(RelevanceEngagement.Counters.self, from: data) else { continue }
                    byApp[app, default: [:]][device, default: [:]][widget] = decoded
                }
            }
            for (app, devices) in byApp where self.appSignatures[app] != nil {
                for (device, counters) in devices {
                    self.engine.store(app: app).mergeCounters(device: device, counters)
                }
            }
        }
        self.note("pull (\(reason)): \(self.appSignatures.count) apps")
    }

    private func pullEvents(_ app: String) async {
        let store = self.engine.store(app: app)
        guard let response = await self.request("GET", "v1/apps/\(app)/events?after=\(store.log.serverSeq)"), response.status == 200 else {
            return
        }
        let value = response.value
        var events: [RelexEvent] = []
        if case let .list(items) = value["events"] {
            events = items.compactMap { RelexEvent(value: $0) }
        }
        let seq = Relex.int(value["seq"].number) ?? store.log.serverSeq
        let serverNow = value["server_time"].number
        if value["reset"].isTrue {
            store.replaceEvents(events, seq: seq, now: self.nowMs, serverNow: serverNow)
        } else {
            store.mergeEvents(events, seq: seq, now: self.nowMs, serverNow: serverNow)
        }
        self.note("events \(app): \(events.count) after seq, now \(seq)\(value["reset"].isTrue ? " (reset)" : "")")
    }

    private func pullState(_ app: String) async {
        guard let response = await self.request("GET", "v1/apps/\(app)/state"), response.status == 200 else {
            return
        }
        var entries: [String: RelevanceAppState.Entry] = [:]
        if case let .map(items) = response.value["items"] {
            for (key, item) in items {
                entries[key] = RelevanceAppState.Entry(value: item["value"], t: item["t"].number ?? 0, device: item["device"].string ?? "")
            }
        }
        self.engine.store(app: app).mergeState(entries)
        self.stateEtags[app] = response.value["etag"].string
    }

    private func scheduleReport() {
        guard !self.serverUnsupported else { return }
        self.reportWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { @MainActor in
                    await self.sendReport()
                }
            }
        }
        self.reportWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    /// `PUT /v1/relevance/device` (debounced 5 s after a change).
    public func sendReport() async {
        let report = self.engine.report(deviceName: UIDevice.current.name)
        guard let data = try? JSONEncoder().encode(report), let object = try? JSONSerialization.jsonObject(with: data) else { return }
        if let response = await self.request("PUT", "v1/relevance/device", object), response.status == 200 {
            self.note("report: \(report.verdicts.count) verdicts")
        }
    }

    // MARK: DEBUG

    public func debugState() -> [String: Any] {
        func verdicts(_ surface: RelevanceSurface) -> [String: Any] {
            var out: [String: Any] = [:]
            for (target, v) in self.engine.allVerdicts(surface: surface) {
                out[target.key] = ["show": v.show, "by": v.by.rawValue, "rule": v.rule ?? NSNull(), "face": v.face ?? NSNull(), "priority": v.priority, "size": v.size ?? NSNull(), "reason": v.reason ?? NSNull(), "until": v.until.map { Relex.int64($0) as Any } ?? NSNull(), "error": v.error ?? NSNull()] as [String: Any]
            }
            return out
        }
        var stores: [String: Any] = [:]
        for app in self.appSignatures.keys.sorted() {
            let store = self.engine.store(app: app)
            stores[app] = ["events": store.log.events.count, "serverSeq": store.log.serverSeq, "pendingEvents": store.pendingEvents().count, "state": store.state.value.jsonObject, "pendingState": store.pendingState().count, "last": store.log.events.suffix(5).map { "\($0.type)@\(Relex.int64($0.t))" }] as [String: Any]
        }
        return [
            "device": ["id": self.engine.device.id, "form": self.engine.device.form] as [String: Any],
            "now": Relex.int64(self.nowMs),
            "clockOverride": self.engine.clockOverride.map { Relex.int64($0.timeIntervalSince1970 * 1000) as Any } ?? NSNull(),
            "foreground": self.engine.foreground,
            "timer": self.engine.scheduledAt.map { Relex.int64($0.timeIntervalSince1970 * 1000) as Any } ?? NSNull(),
            "suggestionsOnTop": self.suggestionsOnTop,
            "serverUnsupported": self.serverUnsupported,
            "apps": verdicts(.apps),
            "hub": verdicts(.hub),
            "stores": stores,
            "person": ["pins": self.engine.person.state.pins, "hidden": self.engine.person.state.hidden, "outbox": self.engine.person.state.outbox, "snoozes": self.engine.person.state.snoozes.mapValues { Relex.int64($0.value) }, "showLess": self.engine.person.state.showLess.mapValues { $0.value }] as [String: Any],
            // An Array, not a slice: the debug remote writes this with JSONSerialization, which raises on a slice.
            "log": Array(self.log.suffix(30))
        ]
    }
}
