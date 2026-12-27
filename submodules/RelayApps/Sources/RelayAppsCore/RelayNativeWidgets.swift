import Foundation
import UIKit

/// The Apps tab's second widget renderer (docs/relay-telegram-widgets.md, §4): a widget whose `relay.json` entry
/// carries a Telegram-format `tg_entry` may be drawn by Telegram's native widget runtime instead of a `WKWebView`.
/// RelayAppsCore stays free of it: the host app sets `RelayNativeWidgets.make` (Relay: RelayTGWidgetKit's tile, in
/// `RelayTGAppWidgets`); a host that sets nothing (the Lab) keeps every widget on the web renderer.
@MainActor
public protocol RelayNativeWidgetView: UIView {
    /// On screen in a live tab: frames and timers run; otherwise paused (1 Hz timers, no frames).
    func setVisible(_ visible: Bool)
    /// The app data key's value (JSON text, at most 1024 bytes, else nil): the widget's `publicData`.
    func setPublicData(_ json: String?)
    func setTheme(_ theme: RelayAppsTheme)
    /// The widget's picture at its size (the morph's picture of the tile).
    func snapshotImage() -> UIImage?
    /// Why it is not running (failed to start, stopped), nil while it runs.
    var problem: String? { get }
    /// Milliseconds from creation to its first laid-out frame (the runtime's first height report).
    var firstFrameMs: Double? { get }
    /// The links the runtime refused since the last call (no tap behind them), as it says why, for the app's log.
    func takeRefusedLinks() -> [String]
}

public extension RelayNativeWidgetView {
    func takeRefusedLinks() -> [String] {
        return []
    }
}

public enum RelayNativeWidgetError: Error, Equatable {
    case timeout
    case rateLimited
    case notAllowed
    case failed
}

/// What a native widget is made from.
public struct RelayNativeWidgetRequest {
    public var account: String
    public var app: String
    public var widget: String
    public var name: String
    /// The `tg_entry` file's HTML, from the app's head.
    public var source: String
    public var publicData: String?
    public var size: CGSize
    public var theme: RelayAppsTheme
    /// The person may tap the widget's controls (`interactive`); otherwise the tile takes every touch.
    public var interactive: Bool
    /// The widget declares a `queries` handler: `TelegramWidget.request` may reach the bot.
    public var canQuery: Bool
    /// `TelegramWidget.request(data)`: a `widget_query` app call to the app's bot, answered with its `result` or an
    /// error, exactly once, on the main actor, unless the returned closure cancelled it first (the widget went).
    public var send: (_ data: String, _ completion: @escaping @MainActor (_ result: Result<String?, RelayNativeWidgetError>) -> Void) -> () -> Void
    /// A link the runtime checked, and whether the person's tap on the tile is behind it: the host opens it at once, or
    /// logs why it did not.
    public var openLink: (_ url: String, _ verdict: RelayLinkTapRule.Verdict) -> Void
}

public enum RelayNativeWidgets {
    /// Set by the host app (Relay: `RelayTGAppWidgets.install`). Nil: every widget is a web page.
    @MainActor public static var make: ((RelayNativeWidgetRequest) -> RelayNativeWidgetView?)?

    /// The DEBUG override (`apps do=renderer value=manifest|web|telegram`): nil (or `manifest`) follows the person's
    /// choice and the manifest. Only widgets with both entries are affected.
    @MainActor public static var override: String?

    private static let choiceKey = "relay.apps.widgetRenderer"

    /// The person's choice for one widget (the widget's menu: "Render with Telegram" / "Render with Web"), per device.
    @MainActor public static func choice(app: String, widget: String) -> String? {
        return (UserDefaults.standard.dictionary(forKey: RelayNativeWidgets.choiceKey) as? [String: String])?["\(app)/\(widget)"]
    }

    @MainActor public static func setChoice(_ renderer: String?, app: String, widget: String) {
        var choices = (UserDefaults.standard.dictionary(forKey: RelayNativeWidgets.choiceKey) as? [String: String]) ?? [:]
        choices["\(app)/\(widget)"] = renderer
        UserDefaults.standard.set(choices, forKey: RelayNativeWidgets.choiceKey)
    }

    /// Whether this widget runs natively now: it has a `tg_entry`, a renderer is installed, and the override, the
    /// person's choice or the manifest's `renderer` (in that order) says `telegram`. The scroll benchmark's local app
    /// follows its own specs only.
    @MainActor public static func usesNative(app: String, spec: RelayWidgetSpec) -> Bool {
        guard spec.tgEntry != nil, RelayNativeWidgets.make != nil else {
            return false
        }
        if app.hasPrefix("relay-bench-") {
            return spec.renderer == "telegram"
        }
        if let override = RelayNativeWidgets.override, override == "web" || override == "telegram" {
            return override == "telegram"
        }
        if let choice = RelayNativeWidgets.choice(app: app, widget: spec.id) {
            return choice == "telegram"
        }
        return spec.renderer == "telegram"
    }

    /// The host's gate for one account's app widget (Relay: the server's widget switch and widget bots for that
    /// account, and the boot sentinel): false keeps the widget on its web entry. Nil: no gate.
    @MainActor public static var gate: ((_ account: RelayAppsAccountKey, _ app: String, _ bot: String, _ widget: String) -> Bool)?

    /// Called when the person picks "Render with Telegram" (Relay: a widget the sentinel turned off is tried again).
    @MainActor public static var personChoseNative: ((_ account: RelayAppsAccountKey, _ app: String, _ widget: String) -> Void)?

    /// `usesNative` for an account's widget, through the host's gate (`gate`).
    @MainActor public static func usesNative(account: RelayAppsAccountKey, app: String, bot: String, spec: RelayWidgetSpec) -> Bool {
        guard RelayNativeWidgets.usesNative(app: app, spec: spec) else {
            return false
        }
        if app.hasPrefix("relay-bench-") {
            return true
        }
        return RelayNativeWidgets.gate?(account, app, bot, spec.id) ?? true
    }

    /// Whether the person can switch the widget's renderer (it has both entries and a renderer is installed).
    @MainActor public static func canSwitch(_ spec: RelayWidgetSpec) -> Bool {
        return spec.tgEntry != nil && RelayNativeWidgets.make != nil
    }
}

/// The native widgets of one account's Apps tab, beside the web pages' `RelayWidgetHost` (whose 1,200 lines assume web
/// views; docs/relay-telegram-widgets.md §4.2): a view per (app, widget, size), shown in its tile's native container
/// while the tile is displayed and kept for a while after (an LRU of `keep`: a native widget costs Relay's own
/// memory, a few hundred KB, not a web process), paused while not displayed or while the tab is away, given the app's
/// data when it changes, made again from a new head. No snapshots on disk: a native widget draws its first frame in
/// milliseconds, and the morph takes its picture from the live view (`snapshot`).
@MainActor
public final class RelayNativeWidgetHost {
    public static let keep = 8

    final class Entry {
        let key: RelayWidgetHost.Key
        let view: RelayNativeWidgetView
        let version: String
        let tgEntry: String
        var spec: RelayWidgetSpec
        weak var tile: RelayWidgetTileView?
        var lastUsed = Date()
        var publicData: String?

        init(key: RelayWidgetHost.Key, view: RelayNativeWidgetView, version: String, tgEntry: String, spec: RelayWidgetSpec) {
            self.key = key
            self.view = view
            self.version = version
            self.tgEntry = tgEntry
            self.spec = spec
        }
    }

    private weak var manager: RelayAppsManager?
    private var entries: [RelayWidgetHost.Key: Entry] = [:]
    private(set) var theme: RelayAppsTheme = .system(dark: false)
    /// The tab shows (`willAppear` … `didDisappear`) and its view is in the window: displayed widgets run.
    private var tabVisible = false
    private var inWindow = false
    /// The tab's alerts (the link confirmation).
    weak var uiHost: RelayAppsUIHost?
    /// The grid scrolls: no native view is made meanwhile (one costs the main thread ~15 ms warm, a few hundred the
    /// first time in a launch); a tile shown for the first time keeps its placeholder until the scroll stops, as the
    /// web host does with its pages.
    public private(set) var isScrolling = false
    private final class Pending {
        let key: RelayWidgetHost.Key
        let spec: RelayWidgetSpec
        let size: CGSize
        weak var tile: RelayWidgetTileView?

        init(key: RelayWidgetHost.Key, spec: RelayWidgetSpec, size: CGSize, tile: RelayWidgetTileView) {
            self.key = key
            self.spec = spec
            self.size = size
            self.tile = tile
        }
    }
    private var pending: [ObjectIdentifier: Pending] = [:]
    /// Counters for the DEBUG state and the benchmark.
    public private(set) var made = 0
    public private(set) var failed = 0
    public private(set) var log: [String] = []

    init(manager: RelayAppsManager) {
        self.manager = manager
    }

    private var active: Bool {
        return self.tabVisible && self.inWindow
    }

    private func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 40 {
            self.log.removeFirst(self.log.count - 40)
        }
    }

    /// The data key's value as `publicData`: JSON text of at most 1024 bytes (Telegram's limit), else nil.
    static func publicData(_ data: RelayAppData?, key: String?) -> String? {
        guard let key, let item = data?.items[key], let text = String(data: item.json, encoding: .utf8), text.utf8.count <= 1024 else {
            return nil
        }
        return text
    }

    /// Why a data key gives no `publicData` (for the report), nil when it gives one or none is declared.
    private static func publicDataProblem(_ data: RelayAppData?, key: String?) -> String? {
        guard let key else {
            return nil
        }
        guard let item = data?.items[key] else {
            return "data key \(key) is not set: publicData is null"
        }
        if item.json.count > 1024 {
            return "data key \(key) is \(item.json.count) bytes as JSON; publicData takes at most 1024, so it is null"
        }
        return nil
    }

    /// A native view for the widget at `version` (the head when nil), not shown anywhere.
    /// `snapshot`: a bot's offscreen look (docs/relay-widget-snapshot.md): its requests never reach the bot and its
    /// links never open (nobody sees it).
    private func makeView(app: String, spec: RelayWidgetSpec, size: CGSize, version: String?, snapshot snapshotMode: Bool = false) -> (view: RelayNativeWidgetView, version: String, tgEntry: String)? {
        guard let manager = self.manager, let tgEntry = spec.tgEntry, let make = RelayNativeWidgets.make else {
            return nil
        }
        guard let snapshot = version.flatMap({ manager.snapshot(app, version: $0) }) ?? manager.headSnapshot(app), let raw = snapshot.files[tgEntry], let source = String(data: raw, encoding: .utf8) else {
            self.note("\(app)/\(spec.id): \(tgEntry) is not in the cached version")
            return nil
        }
        let widget = spec.id
        let request = RelayNativeWidgetRequest(
            account: manager.account.rawValue,
            app: app,
            widget: widget,
            name: spec.name,
            source: source,
            publicData: RelayNativeWidgetHost.publicData(manager.data(app), key: spec.dataKey),
            size: size,
            theme: self.theme,
            interactive: spec.interactive,
            canQuery: spec.hasQueries ?? false,
            send: { [weak manager] data, completion in
                guard let manager, !snapshotMode else {
                    completion(.failure(.failed))
                    return {}
                }
                let task = Task { @MainActor in
                    let result = await RelayNativeWidgetHost.query(manager: manager, app: app, widget: widget, data: data)
                    if !Task.isCancelled {
                        completion(result)
                    }
                }
                return {
                    task.cancel()
                }
            },
            openLink: { [weak self, weak manager] url, verdict in
                guard !snapshotMode else {
                    return
                }
                guard verdict == .open else {
                    manager?.native.activity.append(RelayAppActivityLog.Entry(kind: "link", origin: "widget", url: url, code: verdict.rawValue, message: verdict.reason), app: app)
                    self?.note("\(app)/\(widget): a link not opened (\(verdict.rawValue))")
                    return
                }
                // Relay's browser, unless the marker says the system browser or an app (docs/relay-inline-widgets.md §9).
                RelayAppsLinks.open(url, app: app, manager: manager, host: self?.uiHost)
            }
        )
        guard let view = make(request) else {
            self.failed += 1
            self.note("\(app)/\(widget): the renderer refused it (failed to start)")
            return nil
        }
        self.made += 1
        return (view, snapshot.version, tgEntry)
    }

    /// Shows the widget in `tile`'s native container, making it when needed. False when it cannot run natively (the
    /// version lacks the file, the renderer refused it): the caller shows the web page instead.
    func display(_ key: RelayWidgetHost.Key, spec: RelayWidgetSpec, size: CGSize, in tile: RelayWidgetTileView) -> Bool {
        guard let manager = self.manager, let head = manager.headSnapshot(key.app)?.version else {
            return false
        }
        if let current = self.entries[key], current.version != head || current.tgEntry != spec.tgEntry {
            self.drop(current)
        }
        self.pending[ObjectIdentifier(tile)] = nil
        let entry: Entry
        if let existing = self.entries[key] {
            entry = existing
        } else if self.isScrolling, manager.headSnapshot(key.app)?.files[spec.tgEntry ?? ""] != nil {
            // Made when the scroll stops (`scrollingChanged`); the tile shows its glass and placeholder until then.
            for other in self.entries.values where other.tile === tile {
                self.release(other)
            }
            tile.hideNative()
            self.pending[ObjectIdentifier(tile)] = Pending(key: key, spec: spec, size: size, tile: tile)
            return true
        } else {
            guard let made = self.makeView(app: key.app, spec: spec, size: size, version: nil) else {
                return false
            }
            entry = Entry(key: key, view: made.view, version: made.version, tgEntry: made.tgEntry, spec: spec)
            entry.publicData = RelayNativeWidgetHost.publicData(manager.data(key.app), key: spec.dataKey)
            self.entries[key] = entry
            self.note("\(key): made (\(made.version), \(self.entries.count) kept)")
        }
        // The tile shows one widget: whatever native view it had goes back to its entry.
        for other in self.entries.values where other !== entry && other.tile === tile {
            self.release(other)
        }
        if let previous = entry.tile, previous !== tile {
            previous.hideNative()
        }
        entry.spec = spec
        entry.tile = tile
        entry.lastUsed = Date()
        entry.view.frame = CGRect(origin: .zero, size: size)
        entry.view.isUserInteractionEnabled = spec.interactive
        tile.showNative(entry.view)
        entry.view.setVisible(self.active)
        self.trim()
        return true
    }

    /// The tile went away (scrolled off, reused): its widget pauses and stays made (the LRU).
    func undisplay(_ tile: RelayWidgetTileView) {
        self.pending[ObjectIdentifier(tile)] = nil
        for entry in self.entries.values where entry.tile === tile {
            self.release(entry)
        }
        tile.hideNative()
    }

    private func release(_ entry: Entry) {
        entry.view.setVisible(false)
        entry.tile?.hideNative()
        entry.view.removeFromSuperview()
        entry.tile = nil
        entry.lastUsed = Date()
    }

    /// The runtime lets a link out only in a tap's handler and keeps its refusals to itself: they go to the app's log when
    /// it is read, one line per reason.
    func logRefusedLinks(app: String) {
        for entry in self.entries.values where entry.key.app == app {
            self.logRefusedLinks(entry)
        }
    }

    private func logRefusedLinks(_ entry: Entry) {
        for reason in Set(entry.view.takeRefusedLinks()).sorted() {
            self.manager?.native.activity.append(RelayAppActivityLog.Entry(kind: "link", origin: "widget", code: RelayLinkTapRule.Verdict.noTap.rawValue, message: reason), app: entry.key.app)
        }
    }

    private func drop(_ entry: Entry) {
        self.logRefusedLinks(entry)
        self.release(entry)
        self.entries[entry.key] = nil
    }

    /// The tile shows this widget natively now.
    public func isDisplayed(_ key: RelayWidgetHost.Key) -> Bool {
        return self.entries[key]?.tile != nil
    }

    /// The live widget's picture (the morph's, both ways): it is what the tile shows when the morph lands.
    public func snapshot(_ key: RelayWidgetHost.Key) -> UIImage? {
        return self.entries[key]?.view.snapshotImage()
    }

    func dataDidChange(_ app: String) {
        let data = self.manager?.data(app)
        for entry in self.entries.values where entry.key.app == app {
            let value = RelayNativeWidgetHost.publicData(data, key: entry.spec.dataKey)
            if value != entry.publicData {
                entry.publicData = value
                entry.view.setPublicData(value)
                self.note("\(entry.key): publicData \(value?.utf8.count ?? 0) bytes")
            }
        }
    }

    /// A new head: widgets not on a tile are dropped (made again when shown); true when a displayed one runs an older
    /// version, so the grid reloads its cells (which may also switch it to the web entry).
    func headDidChange(_ app: String) -> Bool {
        let head = self.manager?.headSnapshot(app)?.version
        var displayedStale = false
        for entry in Array(self.entries.values) where entry.key.app == app && entry.version != head {
            if entry.tile != nil {
                displayedStale = true
            } else {
                self.drop(entry)
            }
        }
        return displayedStale
    }

    public func setTheme(_ theme: RelayAppsTheme) {
        guard theme != self.theme else {
            return
        }
        self.theme = theme
        for entry in self.entries.values {
            entry.view.setTheme(theme)
        }
    }

    public func scrollingChanged(_ scrolling: Bool) {
        guard scrolling != self.isScrolling else {
            return
        }
        self.isScrolling = scrolling
        if !scrolling {
            let waiting = Array(self.pending.values)
            self.pending.removeAll()
            for item in waiting {
                guard let tile = item.tile, tile.key == item.key, tile.window != nil else {
                    continue
                }
                _ = self.display(item.key, spec: item.spec, size: item.size, in: tile)
            }
        }
    }

    func setTabVisible(_ visible: Bool) {
        self.tabVisible = visible
        self.applyVisibility()
    }

    func setInWindow(_ inWindow: Bool) {
        self.inWindow = inWindow
        self.applyVisibility()
    }

    private func applyVisibility() {
        let active = self.active
        for entry in self.entries.values {
            entry.view.setVisible(active && entry.tile != nil)
        }
    }

    /// The app or a widget went away, or its renderer changed: views and tiles.
    func forget(app: String, widget: String? = nil) {
        for entry in Array(self.entries.values) where entry.key.app == app && (widget == nil || entry.key.widget == widget) {
            self.drop(entry)
        }
    }

    /// Everything off (the benchmark resets between runs).
    func tearDownAll() {
        for entry in Array(self.entries.values) {
            self.drop(entry)
        }
        self.pending.removeAll()
    }

    private func trim() {
        let idle = self.entries.values.filter { $0.tile == nil }.sorted { $0.lastUsed < $1.lastUsed }
        for entry in idle.prefix(max(0, idle.count - RelayNativeWidgetHost.keep)) {
            self.entries[entry.key] = nil
        }
    }

    /// The benchmark's counts: native widgets on tiles, how many drew their first frame, the slowest first frame.
    func displayedCounts() -> (displayed: Int, drawn: Int, slowestFirstFrameMs: Double) {
        let shown = self.entries.values.filter { $0.tile != nil }
        let drawn = shown.compactMap { $0.view.firstFrameMs }
        return (shown.count + self.pending.count, drawn.count, drawn.max() ?? 0.0)
    }

    // MARK: The agent's report

    /// The report of the app's natively rendered widgets (`app_report`, docs/relay-telegram-widgets.md §4): the live
    /// view when its tile shows the version, else one made for the report and let go after. `rendered_by: telegram`.
    public func report(app: String, version: String?, placed: [String: (RelayWidgetSize, Bool)], specs: [RelayWidgetSpec], sizeFor: (RelayWidgetSize) -> CGSize, timeout: TimeInterval) async -> [[String: Any]] {
        var out: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(min(timeout, 4.0))
        let data = self.manager?.data(app)
        for spec in specs {
            let size = placed[spec.id]?.0 ?? spec.defaultSize
            let key = RelayWidgetHost.Key(app: app, widget: spec.id, size: size)
            var item: [String: Any] = ["id": spec.id, "name": spec.name, "size": size.rawValue, "sizes": spec.sizes.map(\.rawValue), "interactive": spec.interactive, "shown_in_tab": placed[spec.id]?.1 ?? false, "rendered_by": "telegram", "tg_entry": spec.tgEntry ?? ""]
            if !spec.opensApp {
                // A widget-only app's widget, or `"opens": false`: a tap opens nothing.
                item["opens"] = false
            }
            var view: RelayNativeWidgetView?
            var shownVersion: String?
            if let entry = self.entries[key], version == nil || entry.version == version {
                view = entry.view
                shownVersion = entry.version
            } else if let made = self.makeView(app: app, spec: spec, size: sizeFor(size), version: version) {
                made.view.frame = CGRect(origin: .zero, size: sizeFor(size))
                made.view.setVisible(true)
                view = made.view
                shownVersion = made.version
            }
            guard let view else {
                item["rendered"] = false
                item["reason"] = "the Telegram-format widget did not start (\(spec.tgEntry ?? "no tg_entry"))"
                out.append(item)
                continue
            }
            while view.firstFrameMs == nil, view.problem == nil, Date() < deadline {
                view.layoutIfNeeded()
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
            item["version"] = shownVersion ?? ""
            var errors: [String] = []
            if let problem = view.problem {
                errors.append(problem)
            }
            if let problem = RelayNativeWidgetHost.publicDataProblem(data, key: spec.dataKey) {
                item["warning"] = problem
            }
            item["errors"] = errors
            if let ms = view.firstFrameMs, view.problem == nil {
                item["rendered"] = true
                item["ready"] = "telegram"
                item["ready_ms"] = Int(ms.rounded())
            } else {
                item["rendered"] = false
                item["reason"] = view.problem ?? "no first frame within \(Int(min(timeout, 4.0) * 1000)) ms"
            }
            if self.entries[key]?.view !== view {
                view.setVisible(false)
            }
            out.append(item)
        }
        return out
    }

    // MARK: Offscreen snapshots (docs/relay-widget-snapshot.md)

    /// A natively rendered widget for a bot to look at (`widget_snapshot`): a view made for it (never the tile's) in
    /// `theme`, waited for its first frame at most `timeout`, drawn straight from Telegram's runtime (no window), then
    /// let go. `rendered_by: telegram`.
    public func offscreenSnapshot(app: String, spec: RelayWidgetSpec, size: RelayWidgetSize, frameSize: CGSize, theme: RelayAppsTheme, version: String?, timeout: TimeInterval) async -> RelayOffscreenShot {
        let started = Date()
        var report: [String: Any] = ["id": spec.id, "name": spec.name, "size": size.rawValue, "theme": theme.isDark ? "dark" : "light", "rendered_by": "telegram", "tg_entry": spec.tgEntry ?? "", "viewport": [Int(frameSize.width), Int(frameSize.height)]]
        guard let made = self.makeView(app: app, spec: spec, size: frameSize, version: version, snapshot: true) else {
            report["rendered"] = false
            report["reason"] = "the Telegram-format widget did not start (\(spec.tgEntry ?? "no tg_entry"))"
            return RelayOffscreenShot(image: nil, size: frameSize, report: report)
        }
        let view = made.view
        view.frame = CGRect(origin: .zero, size: frameSize)
        view.setTheme(theme)
        view.setVisible(true)
        defer {
            view.setVisible(false)
        }
        let deadline = started.addingTimeInterval(min(timeout, 5.0))
        while view.firstFrameMs == nil, view.problem == nil, Date() < deadline {
            view.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        // A frame or two more: the first height report comes before the tiles' draw lands.
        try? await Task.sleep(nanoseconds: 150_000_000)
        view.layoutIfNeeded()
        let image = view.snapshotImage()
        report["version"] = made.version
        report["errors"] = view.problem.map { [$0] } ?? []
        if let problem = RelayNativeWidgetHost.publicDataProblem(self.manager?.data(app), key: spec.dataKey) {
            report["warning"] = problem
        }
        if let ms = view.firstFrameMs, view.problem == nil {
            report["rendered"] = image != nil
            report["ready"] = "telegram"
            report["ready_ms"] = Int(ms.rounded())
        } else {
            report["rendered"] = false
            report["reason"] = view.problem ?? "no first frame within \(Int(min(timeout, 5.0) * 1000)) ms"
        }
        if image != nil, RelaySnapshotSheet.looksBlank(image) {
            report["blank"] = true
        }
        report["total_ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
        return RelayOffscreenShot(image: image, size: frameSize, report: report)
    }

    // MARK: Debug

    public func debugState() -> [String: Any] {
        let widgets = self.entries.values.sorted { $0.key.description < $1.key.description }.map { entry -> [String: Any] in
            return [
                "key": entry.key.description,
                "renderer": "telegram",
                "displayed": entry.tile != nil,
                "inWindow": entry.view.window != nil,
                "version": entry.version,
                "tgEntry": entry.tgEntry,
                "interactive": entry.spec.interactive,
                "dataKey": entry.spec.dataKey ?? "",
                "publicDataBytes": entry.publicData?.utf8.count ?? -1,
                "problem": entry.view.problem ?? NSNull(),
                "firstFrameMs": entry.view.firstFrameMs.map { ($0 * 10.0).rounded() / 10.0 } ?? NSNull(),
                "frame": [Int(entry.view.frame.width), Int(entry.view.frame.height)],
            ]
        }
        return ["installed": RelayNativeWidgets.make != nil, "override": RelayNativeWidgets.override ?? "manifest", "active": self.active, "scrolling": self.isScrolling, "pending": self.pending.values.map(\.key.description), "made": self.made, "failed": self.failed, "widgets": widgets, "log": Array(self.log.suffix(20))]
    }

    // MARK: Requests

    /// One `widget_query` app call (plugin 0.8.0, docs/relay-telegram-widgets.md §4.1): `POST /v2/app-calls?wait=15`
    /// `{id, app_id, kind: widget_query, widget, data}`, then `GET /v2/app-calls/{id}?wait=15` until it ends
    /// (Telegram's 15 s deadline; the plugin expires it then). `done` → its `result.result`; `timeout`, `rate_limited`,
    /// `not_allowed` (403) map onto the SDK's codes, anything else is `failed`.
    static func query(manager: RelayAppsManager, app: String, widget: String, data: String) async -> Result<String?, RelayNativeWidgetError> {
        let id = UUID().uuidString.lowercased()
        guard let body = try? JSONSerialization.data(withJSONObject: ["id": id, "app_id": app, "kind": "widget_query", "widget": widget, "data": data]) else {
            return .failure(.failed)
        }
        let deadline = Date().addingTimeInterval(22.0)
        var created = false
        while Date() < deadline, !Task.isCancelled {
            let response: (status: Int, body: Data)?
            if created {
                response = await manager.transport.request(method: "GET", path: "v2/app-calls/\(id)?wait=15", body: nil, timeout: 20.0)
            } else {
                // The same id again only answers the call's state: a retry after a lost response is safe.
                response = await manager.transport.request(method: "POST", path: "v2/app-calls?wait=15", body: body, timeout: 20.0)
            }
            guard let (status, responseBody) = response else {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            let object = (try? JSONSerialization.jsonObject(with: responseBody)) as? [String: Any] ?? [:]
            switch status {
            case 200:
                if (object["state"] as? String) == "done", (object["ok"] as? Bool) != false {
                    return .success((object["result"] as? [String: Any])?["result"] as? String)
                }
                return .failure((object["error"] as? String) == "timeout" ? .timeout : .failed)
            case 202:
                created = true
                continue
            case 429:
                return .failure(.rateLimited)
            case 403:
                return .failure(.notAllowed)
            case 500...:
                if (object["error"] as? String) == "agent_unavailable" {
                    return .failure(.failed)
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            default:
                return .failure(.failed)
            }
        }
        return .failure(Task.isCancelled ? .failed : .timeout)
    }
}
