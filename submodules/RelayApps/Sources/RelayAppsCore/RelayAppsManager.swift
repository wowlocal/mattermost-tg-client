import Foundation
import UIKit
import WebKit

/// The bot apps of one account on this device (docs/relay-agent-browser.md, "Bot apps"): the list, every app's head
/// version and data cached on disk, so apps open at once and offline, and kept in step with the plugin by a pull
/// (`GET /v1/apps`, then the heads and data that changed). The plugin's `app_changed` event is only a hint that
/// starts a pull sooner; a pull also runs at install, when the app comes to the foreground and when the Apps tab
/// shows. Open app screens are told when their head or data changes.
///
/// One per account, made by its host with the account's key and the transport to the plugin (Relay:
/// `RelayAppsManager.manager(accountId:)` in the RelayApps module).
@MainActor
public final class RelayAppsManager {
    private static var managers: [RelayAppsAccountKey: RelayAppsManager] = [:]

    /// The account's manager; the first call makes it with `transport` (later calls keep the first transport).
    public static func manager(account: RelayAppsAccountKey, transport: @autoclosure () -> RelayPluginTransport) -> RelayAppsManager {
        if let existing = self.managers[account] {
            return existing
        }
        let manager = RelayAppsManager(account: account, transport: transport())
        self.managers[account] = manager
        return manager
    }

    /// The account's manager if one was made.
    public static func existing(account: RelayAppsAccountKey) -> RelayAppsManager? {
        return self.managers[account]
    }

    public static let changedEvent = AgentEventNames.appChanged

    public let account: RelayAppsAccountKey
    let transport: RelayPluginTransport
    /// The apps, as the last pull (or the cache) listed them.
    public private(set) var apps: [RelayAppSummary] = []
    /// When the last pull reached the plugin (nil: never in this launch).
    public private(set) var lastSync: Date?
    /// The last pull failed (offline): the list is the cached one.
    public private(set) var lastSyncFailed = false

    private let directory: URL
    /// The head each app had when the person last opened it (the Updated badge).
    private var seenHeads: [String: String] = [:]
    private var snapshots: [String: RelayAppSnapshot] = [:]
    private var dataCache: [String: RelayAppData] = [:]
    private var observers: [Int: @MainActor () -> Void] = [:]
    private var nextObserver = 0
    private var screens: [WeakScreen] = []
    private var pulling = false
    private var pullAgain = false
    private var pullWaiters: [CheckedContinuation<Void, Never>] = []
    private var foregroundObserver: NSObjectProtocol?
    /// Recent sync events (DEBUG state).
    public private(set) var log: [String] = []
    /// `relay.fetch` and `relay.browse` (docs/relay-agent-browser.md, "Native helpers"); the app glue sets its
    /// environment.
    public let native = RelayAppNative()
    /// `relay.agent` (docs/relay-agent-browser.md, "relay.agent"): calls to the apps' bots, the tell outbox, presence.
    public let agent: RelayAppAgent
    /// The Apps tab's order and every app's widgets (`layout.json`; docs/relay-agent-browser.md, "Widgets").
    public private(set) var layout = RelayAppsLayoutState()
    /// The widgets' web views and snapshots.
    public private(set) lazy var widgets: RelayWidgetHost = RelayWidgetHost(manager: self, directory: self.directory)
    /// A warm web page while the Apps tab or the drawer is visible (RelayWarmWebProcess.swift).
    public private(set) lazy var warmProcess = RelayWarmWebProcess(manager: self)
    /// The widgets drawn by the host's native renderer (`RelayNativeWidgets.make`; Relay: Telegram's widget runtime)
    /// from their `tg_entry` (docs/relay-telegram-widgets.md, §4).
    public private(set) lazy var nativeWidgets: RelayNativeWidgetHost = RelayNativeWidgetHost(manager: self)
    /// Counts the changes of which renderer draws a widget (the person's menu, the DEBUG override, a new head whose
    /// native widget is on screen): the tab makes its cells again when it changes.
    public private(set) var rendererGeneration = 0
    /// The bots' layouts of the tab as the last pull saw them (docs/relay-apps-layout.md), each applied once it is
    /// ready.
    public private(set) var botLayouts: [RelayAppsBotLayout] = []
    /// The Apps tab's card for an app goes full screen (the agent's app_open: one view of the app). True when there
    /// was one (docs/relay-apps-layout.md).
    public var promoteCard: ((_ appId: String) -> Bool)?
    /// While true (a card, a morph or a menu is up) a new layout waits; set back to false, it applies.
    public var layoutApplyDeferred = false {
        didSet {
            if oldValue, !self.layoutApplyDeferred {
                self.applyBotLayoutIfReady()
            }
        }
    }
    private var reportWork: DispatchWorkItem?
    /// The plugin has no layout report route (before 0.12.0): no more reports this session.
    private var reportUnsupported = false
    /// Apps that exist only on this device (the scroll benchmark's): served like the others, never synced.
    private var localApps: [String: (summary: RelayAppSummary, snapshot: RelayAppSnapshot)] = [:]

    private struct WeakScreen {
        weak var screen: RelayAppOpenScreen?
    }

    private init(account: RelayAppsAccountKey, transport: RelayPluginTransport) {
        self.account = account
        self.transport = transport
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = base.appendingPathComponent("relay-apps/\(account.rawValue)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        self.agent = RelayAppAgent(transport: transport, directory: self.directory)
        self.loadCache()
        self.loadLayout()
        self.native.activity.directory = self.directory
        self.native.activity.willRead = { [weak self] app in
            self?.nativeWidgets.logRefusedLinks(app: app)
        }
        self.native.appName = { [weak self] id in
            return self?.app(id)?.name ?? id
        }
        // Background tabs (docs/relay-background-tabs.md): what the head declares, events to the app's surfaces.
        self.native.backgroundTabs.declared = { [weak self] id in
            return self?.headSnapshot(id)?.manifest.background
        }
        self.native.backgroundTabs.dispatch = { id, detail in
            RelayAppPage.dispatchBackgroundEvent(appId: id, detail: detail)
        }
        self.native.backgroundTabs.appInfo = { [weak self] id in
            let app = self?.app(id)
            return (app?.name ?? id, app?.icon ?? "", app?.color ?? "")
        }
        self.foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pull(reason: "foreground")
            }
        }
    }

    // MARK: Website data

    /// The website data store of this account's apps: one per account, separate from the browser's, so an app's
    /// storage (its origin is relayapp://<id>) is its own and survives relaunches.
    public lazy var dataStore: WKWebsiteDataStore = {
        if #available(iOS 17.0, *) {
            let key = "relayApps.dataStore.\(self.account.rawValue)"
            let uuid: UUID
            if let raw = UserDefaults.standard.string(forKey: key), let value = UUID(uuidString: raw) {
                uuid = value
            } else {
                uuid = UUID()
                UserDefaults.standard.set(uuid.uuidString, forKey: key)
            }
            return WKWebsiteDataStore(forIdentifier: uuid)
        }
        return WKWebsiteDataStore.default()
    }()

    // MARK: Observers

    /// `changed` runs on every change of the list, a head, data or a badge. Returns a token for `removeObserver`.
    public func addObserver(_ changed: @escaping @MainActor () -> Void) -> Int {
        self.nextObserver += 1
        self.observers[self.nextObserver] = changed
        return self.nextObserver
    }

    public func removeObserver(_ token: Int) {
        self.observers[token] = nil
    }

    private func notify() {
        for observer in self.observers.values {
            observer()
        }
    }

    /// An app screen appeared (true) or went off screen (false): the browsing context's "app they used"
    /// (docs/relay-agent-browser.md, "Browsing context"). Set by the app.
    public var onScreenAppearance: (@MainActor (_ appId: String, _ shown: Bool) -> Void)?
    /// The person used an interactive widget of the app on the Apps tab (the browsing context counts it as using the
    /// app). Set by the app.
    public var onWidgetUsed: (@MainActor (_ appId: String) -> Void)?

    func register(_ screen: RelayAppOpenScreen) {
        self.screens.removeAll { $0.screen == nil || $0.screen === screen }
        self.screens.append(WeakScreen(screen: screen))
    }

    func unregister(_ screen: RelayAppOpenScreen) {
        self.screens.removeAll { $0.screen == nil || $0.screen === screen }
    }

    /// The screens showing `appId` (normally one).
    public func openScreens(appId: String) -> [RelayAppOpenScreen] {
        return self.screens.compactMap(\.screen).filter { $0.appId == appId }
    }

    // MARK: Reading the cache

    public func app(_ id: String) -> RelayAppSummary? {
        if let local = self.localApps[id] {
            return local.summary
        }
        return self.apps.first { $0.id == id }
    }

    /// Whether the app has a page to open: false for a widget-only app (`relay.json` `"page": false`; docs/relay-agent-
    /// browser.md, "Widget-only apps"), which shows only its widgets and opens nothing.
    public func hasPage(_ id: String) -> Bool {
        if let manifest = self.layout.manifests[id], manifest.parser == RelayAppManifest.parserRevision {
            return manifest.page != false
        }
        return self.headSnapshot(id)?.manifest.page ?? true
    }

    /// The head snapshot of an app, from memory or disk; nil before it was fetched.
    public func headSnapshot(_ id: String) -> RelayAppSnapshot? {
        if let local = self.localApps[id] {
            return local.snapshot
        }
        guard let head = self.app(id)?.headVersion else {
            return nil
        }
        return self.snapshot(id, version: head)
    }

    public func snapshot(_ id: String, version: String) -> RelayAppSnapshot? {
        if let snapshot = self.snapshots[id], snapshot.version == version {
            return snapshot
        }
        guard let raw = try? Data(contentsOf: self.versionFile(id, version)), let snapshot = RelayAppSnapshot.decode(raw) else {
            return nil
        }
        self.snapshots[id] = snapshot
        return snapshot
    }

    public func data(_ id: String) -> RelayAppData? {
        if let data = self.dataCache[id] {
            return data
        }
        guard let raw = try? Data(contentsOf: self.dataFile(id)), let data = RelayAppData.decode(raw) else {
            return nil
        }
        self.dataCache[id] = data
        return data
    }

    /// New or changed since the person last opened it. Never for a widget-only app, which cannot be opened to clear
    /// it (its new widgets carry NEW on their tiles instead).
    public func badge(_ id: String) -> String? {
        guard self.localApps[id] == nil, let app = self.app(id), let head = app.headVersion, self.hasPage(id) else {
            return nil
        }
        guard let seen = self.seenHeads[id] else {
            return "New"
        }
        return seen == head ? nil : "Updated"
    }

    /// A tap on a widget that opens nothing, or a use of its controls: its NEW goes (and, for a widget-only app, which
    /// is never opened, every NEW of the app).
    public func widgetSeen(app: String, widget: String) {
        if !self.hasPage(app) {
            self.markSeen(app)
        } else if self.layout.fresh.contains("\(app)/\(widget)") {
            self.layout.fresh.remove("\(app)/\(widget)")
            self.saveLayout()
            self.notify()
        }
    }

    public func markSeen(_ id: String) {
        if self.layout.fresh.contains(where: { $0.hasPrefix("\(id)/") }) {
            self.layout.markSeen(app: id)
            self.saveLayout()
            self.notify()
        }
        guard let head = self.app(id)?.headVersion, self.seenHeads[id] != head else {
            return
        }
        self.seenHeads[id] = head
        self.saveState()
        self.notify()
    }

    // MARK: Sync

    /// Pulls that mean Relay is open on this device (launch, foreground, the WebSocket's hello, the Apps tab): the
    /// bots' presence wakes settle and the tell outbox is sent.
    static let presenceReasons: Set<String> = ["install", "launch", "foreground", "connected", "tab"]

    /// Starts a pull (several at once become one, plus one more after it).
    public func pull(reason: String) {
        if RelayAppsManager.presenceReasons.contains(reason) {
            self.agent.cameOnline(reason: reason)
        }
        Task { @MainActor in
            await self.pullNow(reason: reason)
        }
    }

    /// Pulls and returns when the list, heads and data are in step (or the plugin could not be reached).
    public func pullNow(reason: String) async {
        if self.pulling {
            self.pullAgain = true
            await withCheckedContinuation { continuation in
                self.pullWaiters.append(continuation)
            }
            return
        }
        self.pulling = true
        repeat {
            self.pullAgain = false
            await self.pullOnce(reason: reason)
        } while self.pullAgain
        self.pulling = false
        let waiters = self.pullWaiters
        self.pullWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func pullOnce(reason: String) async {
        let started = Date()
        // layout_targets=1: this build applies the most specific of per-device revisions (plugin 0.12.1).
        guard let response = await self.request("GET", "v1/apps?layout_targets=1"), response.status == 200, let decoded = RelayAppSummary.decodeListAndLayout(response.body) else {
            self.lastSyncFailed = true
            self.note("pull (\(reason)) failed: the plugin could not be reached; showing the cache")
            self.notify()
            return
        }
        let list = decoded.apps
        self.botLayouts = decoded.layouts
        if !self.reportedThisLaunch {
            // Once per launch: the plugin learns this device's form and screen (a new tablet gets its generated
            // screen from it) even when nothing on the tab changed.
            self.reportedThisLaunch = true
            self.scheduleLayoutReport()
        }
        self.lastSyncFailed = false
        self.lastSync = Date()
        let removed = Set(self.apps.map(\.id)).subtracting(list.map(\.id))
        var fetched = 0
        for app in list {
            if let head = app.headVersion, !self.hasVersion(app.id, head) {
                if await self.fetchVersion(app.id, head) {
                    fetched += 1
                }
            }
            if let etag = app.dataEtag, !etag.isEmpty, self.data(app.id)?.etag != etag {
                await self.fetchData(app.id)
            }
        }
        let previous = Dictionary(self.apps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.apps = list
        self.saveList()
        for id in removed {
            self.forgetLocally(id)
            // Deleted elsewhere (another device, the bot): its storage here goes too. Its id is never given out
            // again, so nothing could read it; this only frees the space.
            Task { @MainActor in
                await self.resetStorage(id)
            }
        }
        self.updateLayout()
        self.applyBotLayoutIfReady()
        for app in list where previous[app.id]?.head != app.head || previous[app.id]?.dataEtag != app.dataEtag {
            self.tellScreens(app.id, headChanged: previous[app.id]?.head != app.head, dataChanged: previous[app.id]?.dataEtag != app.dataEtag)
        }
        self.note("pull (\(reason)): \(list.count) apps, \(fetched) versions fetched, \(removed.count) removed, \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        self.notify()
    }

    /// `custom_org.relaychat.browser_app_changed {app, kind, head, data_etag}`: a new head is fetched at once (the
    /// edit loop: push → the open screen reloads), data likewise; then a pull brings the list in step.
    public func handleEvent(data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let id = object["app"] as? String else {
            return
        }
        let kind = object["kind"] as? String ?? ""
        let head = object["head"] as? String ?? ""
        let etag = object["data_etag"] as? String ?? ""
        self.note("event \(kind) \(id) \(kind == "data" ? etag : head)")
        Task { @MainActor in
            switch kind {
            case "version":
                if !head.isEmpty {
                    _ = await self.ensureVersion(id, head)
                }
            case "data":
                if let index = self.apps.firstIndex(where: { $0.id == id }), self.apps[index].dataEtag != etag {
                    await self.fetchData(id)
                    self.apps[index].dataEtag = etag
                    self.apps[index].dataUpdatedAt = self.data(id)?.updatedAt
                    self.saveList()
                    self.tellScreens(id, headChanged: false, dataChanged: true)
                    self.notify()
                }
            default:
                break
            }
            self.pull(reason: "event \(kind)")
        }
    }

    /// Makes `version` the app's head on this device (fetching it if needed) and tells its open screen. False when
    /// it could not be fetched.
    @discardableResult
    public func ensureVersion(_ id: String, _ version: String) async -> Bool {
        if !self.hasVersion(id, version) {
            guard await self.fetchVersion(id, version) else {
                return false
            }
        }
        if let index = self.apps.firstIndex(where: { $0.id == id }), self.apps[index].head != version {
            self.apps[index].head = version
            self.saveList()
            self.updateLayout()
            self.tellScreens(id, headChanged: true, dataChanged: false)
            self.notify()
        } else if self.app(id) == nil {
            // An app this device has not listed yet: the pull adds it.
            await self.pullNow(reason: "new app \(id)")
        }
        return true
    }

    private func hasVersion(_ id: String, _ version: String) -> Bool {
        return FileManager.default.fileExists(atPath: self.versionFile(id, version).path)
    }

    private func fetchVersion(_ id: String, _ version: String) async -> Bool {
        let started = Date()
        guard let response = await self.request("GET", "v1/apps/\(id)/versions/\(version)"), response.status == 200, let snapshot = RelayAppSnapshot.decode(response.body) else {
            self.note("fetch \(id) \(version) failed")
            return false
        }
        let folder = self.directory.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Keep only the head and the one before (a screen may still show it until it reloads).
        if let old = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let versions = RelayAppsManager.versionFiles(old)
            let sorted = versions.sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            for file in sorted.dropFirst(1) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        try? response.body.write(to: self.versionFile(id, version), options: .atomic)
        self.snapshots[id] = snapshot
        self.note("fetched \(id) \(version): \(snapshot.files.count) files, \(snapshot.totalBytes) bytes, \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        return true
    }

    /// The version files among an app folder's entries (`<version>.json`): not `data.json`, not a folder such as the
    /// activity log's `native/`, so pruning old versions never takes them.
    nonisolated static func versionFiles(_ entries: [URL]) -> [URL] {
        return entries.filter { url in
            guard url.pathExtension == "json", url.lastPathComponent != "data.json" else {
                return false
            }
            return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }
    }

    private func fetchData(_ id: String) async {
        guard let response = await self.request("GET", "v1/apps/\(id)/data"), response.status == 200, let data = RelayAppData.decode(response.body) else {
            self.note("data \(id) failed")
            return
        }
        try? FileManager.default.createDirectory(at: self.directory.appendingPathComponent(id, isDirectory: true), withIntermediateDirectories: true)
        try? response.body.write(to: self.dataFile(id), options: .atomic)
        self.dataCache[id] = data
        self.note("data \(id): \(data.items.count) keys, etag \(data.etag)")
    }

    private func tellScreens(_ id: String, headChanged: Bool, dataChanged: Bool) {
        if headChanged || dataChanged {
            // A live Hub card backed by one of this app's widgets runs it (docs/relay-hub-live.md §3).
            RelayHubLiveRunner.existing(account: self.account)?.appChanged(id)
        }
        if headChanged {
            self.widgets.headDidChange(id)
            if self.nativeWidgets.headDidChange(id) {
                self.rendererGeneration += 1
            }
        }
        if dataChanged {
            self.widgets.dataDidChange(id)
            self.nativeWidgets.dataDidChange(id)
        }
        for screen in self.openScreens(appId: id) {
            if headChanged {
                screen.headDidChange()
            }
            if dataChanged {
                screen.dataDidChange()
            }
        }
    }

    // MARK: The person's actions

    /// Deletes the app on the server (for every device), then here: its cache and its storage.
    public func delete(_ id: String) async -> Bool {
        guard let response = await self.request("DELETE", "v1/apps/\(id)"), response.status == 200 || response.status == 404 else {
            return false
        }
        await self.resetStorage(id)
        self.apps.removeAll { $0.id == id }
        self.saveList()
        self.forgetLocally(id)
        self.updateLayout()
        self.notify()
        return true
    }

    /// Clears the app's own storage on this device (localStorage, sessionStorage, IndexedDB, the origin private
    /// file system) by loading a page of the plugin's own at the app's origin that clears them: WebKit's website
    /// data records cannot address a custom scheme's origin. An open screen of the app does it in place and reloads.
    public func resetStorage(_ id: String) async {
        if let screen = self.openScreens(appId: id).first {
            await screen.resetStorageInPlace()
            return
        }
        let page = RelayAppPage(manager: self, appId: id, purpose: .reset)
        let result = await page.runReset()
        self.note("reset \(id) in a hidden page: \(result.map { "\($0)" } ?? "no answer in 10 s")")
    }

    private func forgetLocally(_ id: String) {
        // Both deletion paths (the pull's tombstone, the person's Delete) end the app's background tabs.
        self.native.backgroundTabs.closeApp(id, reason: "removed")
        self.widgets.forget(app: id)
        self.nativeWidgets.forget(app: id)
        try? FileManager.default.removeItem(at: self.directory.appendingPathComponent(id, isDirectory: true))
        self.snapshots[id] = nil
        self.dataCache[id] = nil
        if self.seenHeads.removeValue(forKey: id) != nil {
            self.saveState()
        }
    }

    // MARK: Plugin requests

    func request(_ method: String, _ path: String, body: Data? = nil) async -> (status: Int, body: Data)? {
        return await self.transport.request(method: method, path: path, body: body, timeout: 20.0)
    }

    // MARK: Files

    private func versionFile(_ id: String, _ version: String) -> URL {
        return self.directory.appendingPathComponent(id, isDirectory: true).appendingPathComponent("\(version).json")
    }

    private func dataFile(_ id: String) -> URL {
        return self.directory.appendingPathComponent(id, isDirectory: true).appendingPathComponent("data.json")
    }

    private var layoutFile: URL {
        return self.directory.appendingPathComponent("layout.json")
    }

    private var listFile: URL {
        return self.directory.appendingPathComponent("apps.json")
    }

    private var stateFile: URL {
        return self.directory.appendingPathComponent("state.json")
    }

    private func loadCache() {
        if let raw = try? Data(contentsOf: self.listFile), let list = try? JSONDecoder().decode([RelayAppSummary].self, from: raw) {
            self.apps = list
        }
        if let raw = try? Data(contentsOf: self.stateFile), let state = try? JSONDecoder().decode([String: String].self, from: raw) {
            self.seenHeads = state
        }
    }

    // MARK: Layout (docs/relay-agent-browser.md, "Widgets")

    private func loadLayout() {
        if let raw = try? Data(contentsOf: self.layoutFile), let state = try? JSONDecoder().decode(RelayAppsLayoutState.self, from: raw) {
            self.layout = state
        }
        if self.updateLayout() {
            self.saveLayout()
        }
    }

    private func saveLayout() {
        if let raw = try? JSONEncoder().encode(self.layout) {
            try? raw.write(to: self.layoutFile, options: .atomic)
        }
        self.scheduleLayoutReport()
    }

    // MARK: The bot's layout (docs/relay-apps-layout.md)

    /// Applies the bots' newer layout revisions (oldest first) once every app each is about has its head read here,
    /// unless something on the tab is up (`layoutApplyDeferred`).
    @discardableResult
    func applyBotLayoutIfReady() -> Bool {
        guard !self.botLayouts.isEmpty, !self.layoutApplyDeferred else {
            return false
        }
        var heads: [String: String] = [:]
        for app in self.apps {
            if let head = app.headVersion {
                heads[app.id] = head
            }
        }
        let ready = self.layout.applicable(self.botLayouts, heads: heads, device: RelayAppsManager.deviceId, form: RelayAppsManager.deviceForm)
        guard !ready.isEmpty else {
            return false
        }
        let ids = Set(self.apps.map(\.id))
        for layout in ready {
            self.layout.apply(layout, apps: ids)
            self.note("layout \(layout.bot.prefix(6)) rev \(layout.rev) (\(layout.target ?? "all")\(layout.generated == true ? ", generated" : "")) applied (\(layout.tiles.count) shown, \(layout.hidden.count) hidden)")
        }
        self.saveLayout()
        self.notify()
        return true
    }

    /// A change the person made on this device: kept until the bot sets another layout; the bot can see it.
    private func personChangedLayout() {
        self.layout.personChanged()
        self.saveLayout()
        self.notify()
    }

    /// The person's drag: the tile at `from` goes to `to`.
    public func moveTile(from: Int, to: Int) {
        self.layout.move(from: from, to: to)
        self.personChangedLayout()
    }

    /// Expand in place or full screen for one of the app's tiles (docs/relay-apps-layout.md).
    public func openMode(_ app: String, icon: Bool) -> RelayAppOpenMode {
        return self.layout.openMode(app, icon: icon)
    }

    /// The person's Open Full Screen / Open in Place (nil: the manifest's again).
    public func setOpenMode(app: String, mode: RelayAppOpenMode?) {
        self.layout.setOpenModeChoice(app: app, mode: mode)
        self.personChangedLayout()
    }

    /// The device's stable id for reports (the agent browser's, when it made one).
    static var deviceId: String {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: "relayAgentBrowser.deviceId") ?? defaults.string(forKey: "relayApps.deviceId") {
            return id
        }
        let id = "ios-" + UUID().uuidString.lowercased()
        defaults.set(id, forKey: "relayApps.deviceId")
        return id
    }

    /// This device's form for per-device screens (docs/relay-apps-layout.md "2b"): an iPad, and the iOS app on a Mac,
    /// are tablets.
    public static var deviceForm: String {
        return UIDevice.current.userInterfaceIdiom == .pad || ProcessInfo.processInfo.isiOSAppOnMac ? "tablet" : "phone"
    }

    private var reportedThisLaunch = false

    /// The Apps tab's width class now (the grid view says): reported, so the bot knows a narrow iPad window.
    public var tabWidthClass: String = "compact" {
        didSet {
            if oldValue != self.tabWidthClass {
                self.scheduleLayoutReport()
            }
        }
    }

    /// Tells the plugin what this device's tab shows now (2 s after the last change), so the bot can read it back.
    private func scheduleLayoutReport() {
        guard !self.reportUnsupported, self.localApps.isEmpty else {
            return
        }
        self.reportWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { @MainActor in
                    await self.reportLayout()
                }
            }
        }
        self.reportWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    public func layoutReportBody() -> [String: Any] {
        var modes: [String: String] = [:]
        for app in self.apps {
            modes[app.id] = self.layout.openMode(app.id, icon: false).rawValue
        }
        let tiles: [[String: Any]] = self.layout.reportTiles().map { tile in
            var out: [String: Any] = ["tile": tile.tile]
            out["app"] = tile.app
            out["widget"] = tile.widget
            out["size"] = tile.size
            return out
        }
        let screen = UIScreen.main.bounds.size
        let model = ProcessInfo.processInfo.isiOSAppOnMac ? "Mac" : UIDevice.current.model
        return ["device": RelayAppsManager.deviceId, "platform": "ios", "form": RelayAppsManager.deviceForm, "size_class": self.tabWidthClass,
                "screen": ["w": min(screen.width, screen.height), "h": max(screen.width, screen.height)], "model": model,
                "applied_revs": self.layout.appliedLayoutRevs ?? [:], "changed": self.layout.changedSinceLayout, "changed_by": self.layout.changedSinceLayouts ?? [:], "tiles": tiles, "open_modes": modes]
    }

    private func reportLayout() async {
        guard let body = try? JSONSerialization.data(withJSONObject: self.layoutReportBody()) else {
            return
        }
        let response = await self.request("PUT", "v1/layout/device", body: body)
        if response?.status == 404 {
            self.reportUnsupported = true
        }
    }

    /// Brings the tab's items in step with the apps and with each head's `relay.json` (read once per version and
    /// kept in the layout file). True when it changed (and was saved).
    @discardableResult
    func updateLayout() -> Bool {
        var state = self.layout
        for app in self.apps {
            guard let head = app.headVersion else {
                continue
            }
            if state.manifests[app.id]?.version == head, state.manifests[app.id]?.parser == RelayAppManifest.parserRevision {
                continue
            }
            if let snapshot = self.snapshot(app.id, version: head) {
                let before = state.manifests[app.id]?.widgets ?? []
                let widgets = snapshot.manifest.widgets
                state.manifests[app.id] = RelayAppsLayoutState.AppWidgets(version: head, widgets: widgets, parser: RelayAppManifest.parserRevision, page: snapshot.manifest.page ? nil : false, showIcon: snapshot.manifest.showIcon ? nil : false, openMode: snapshot.manifest.openMode, cardHeight: snapshot.manifest.cardHeight)
                // A new head may drop a capability its background tabs use.
                self.native.backgroundTabs.headChanged(app.id)
                for spec in before where !widgets.contains(where: { $0.id == spec.id }) {
                    self.widgets.forget(app: app.id, widget: spec.id)
                }
            }
        }
        var botShowIcon: [String: Bool] = [:]
        for app in self.apps {
            if let value = app.showIcon {
                botShowIcon[app.id] = value
            }
        }
        state.setBotShowIcon(botShowIcon)
        var botOpenMode: [String: String] = [:]
        for app in self.apps {
            if let value = app.openMode, RelayAppOpenMode(rawValue: value) != nil {
                botOpenMode[app.id] = value
            }
        }
        state.setBotOpenMode(botOpenMode)
        state.reconcile(apps: self.apps.sorted { $0.updatedAt > $1.updatedAt }.map { ($0.id, $0.updatedAt) })
        guard state != self.layout else {
            return false
        }
        self.layout = state
        self.saveLayout()
        return true
    }

    /// The person's controls: Size, Remove Widget, Show Widget.
    public func setWidgetSize(app: String, widget: String, size: RelayWidgetSize) {
        self.layout.setSize(app: app, widget: widget, size: size)
        self.personChangedLayout()
    }

    public func removeWidget(app: String, widget: String) {
        self.layout.removeWidget(app: app, widget: widget)
        self.widgets.forget(app: app, widget: widget)
        self.nativeWidgets.forget(app: app, widget: widget)
        self.personChangedLayout()
    }

    /// The person's switch in the widget's menu (`nil`: back to the manifest's `renderer`): the widget's views of
    /// both renderers go, and the tab makes its cells again.
    public func setWidgetRenderer(app: String, widget: String, renderer: String?) {
        RelayNativeWidgets.setChoice(renderer, app: app, widget: widget)
        if renderer == "telegram" {
            RelayNativeWidgets.personChoseNative?(self.account, app, widget)
        }
        self.rendererDidChange(apps: [(app, widget)])
    }

    /// The DEBUG override (`apps do=renderer value=manifest|web|telegram`): every widget with both entries.
    public func setRendererOverride(_ value: String?) {
        RelayNativeWidgets.override = (value == "manifest") ? nil : value
        var switched: [(String, String)] = []
        for (app, manifest) in self.layout.manifests {
            for spec in manifest.widgets where spec.tgEntry != nil {
                switched.append((app, spec.id))
            }
        }
        self.rendererDidChange(apps: switched)
    }

    /// Whether this account's widget runs natively now (`RelayNativeWidgets.usesNative`, through the host's gate).
    public func usesNativeWidget(app: String, spec: RelayWidgetSpec) -> Bool {
        return RelayNativeWidgets.usesNative(account: self.account, app: app, bot: self.app(app)?.botUserId ?? "", spec: spec)
    }

    /// The host's gate may answer differently now (the server's widget settings, the sentinel): every widget with a
    /// `tg_entry` is made again on the renderer it gets.
    public func nativeGateDidChange() {
        var switched: [(String, String)] = []
        for (app, manifest) in self.layout.manifests {
            for spec in manifest.widgets where spec.tgEntry != nil {
                switched.append((app, spec.id))
            }
        }
        if !switched.isEmpty {
            self.rendererDidChange(apps: switched)
        }
    }

    /// Every account's manager made so far.
    public static var all: [RelayAppsManager] {
        return Array(self.managers.values)
    }

    private func rendererDidChange(apps: [(String, String)]) {
        for (app, widget) in apps {
            self.widgets.forget(app: app, widget: widget)
            self.nativeWidgets.forget(app: app, widget: widget)
        }
        self.rendererGeneration += 1
        self.note("renderer changed for \(apps.map { "\($0.0)/\($0.1)" }.joined(separator: ", ")) (override \(RelayNativeWidgets.override ?? "manifest"))")
        self.notify()
    }

    public func showWidget(app: String, widget: String) {
        self.layout.showWidget(app: app, widget: widget)
        self.personChangedLayout()
    }

    /// Whether the app's icon tile is meant to be hidden (widget-only, the person's Hide Icon, the bot's or the
    /// manifest's `show_icon: false`); it still shows while none of the app's widgets is on the tab.
    public func iconHidden(_ id: String) -> Bool {
        return self.layout.iconHidden(id)
    }

    /// The person's Hide Icon (false) / Show Icon (true) on this device; nil follows the bot and the manifest again.
    public func setIconChoice(app: String, shown: Bool?) {
        self.layout.setIconChoice(app: app, shown: shown)
        self.personChangedLayout()
    }

    /// A tap on a widget-only app's icon (it shows only while none of the app's widgets is on the tab).
    public func showAllWidgets(app: String) {
        self.layout.showAllWidgets(app: app)
        self.personChangedLayout()
    }

    /// An app screen closed: the app may have changed its storage, so its widgets refresh.
    func screenClosed(_ appId: String) {
        self.widgets.appClosed(appId)
    }

    // MARK: Local apps (the scroll benchmark)

    func setLocalApp(_ summary: RelayAppSummary, files: [String: Data]) {
        self.localApps[summary.id] = (summary, RelayAppSnapshot(app: summary.id, version: summary.head ?? "v1", files: files))
    }

    func removeLocalApps() {
        for id in self.localApps.keys {
            self.widgets.forget(app: id)
            self.nativeWidgets.forget(app: id)
        }
        self.localApps.removeAll()
    }

    private func saveList() {
        if let raw = try? JSONEncoder().encode(self.apps) {
            try? raw.write(to: self.listFile, options: .atomic)
        }
    }

    private func saveState() {
        if let raw = try? JSONEncoder().encode(self.seenHeads) {
            try? raw.write(to: self.stateFile, options: .atomic)
        }
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 60 {
            self.log.removeFirst(self.log.count - 60)
        }
    }

    /// DEBUG state: the list, heads cached, badges, the sync log.
    public func debugState() -> [String: Any] {
        var manifests: [String: Any] = [:]
        for (app, manifest) in self.layout.manifests {
            manifests[app] = [
                "version": manifest.version,
                "parser": manifest.parser ?? 1,
                "page": manifest.page != false,
                "showIcon": manifest.showIcon != false,
                "botShowIcon": self.layout.botShowIcon?[app].map { $0 as Any } ?? NSNull(),
                "iconChoice": self.layout.iconChoice?[app].map { $0 as Any } ?? NSNull(),
                "iconHidden": self.layout.iconHidden(app),
                "openMode": self.layout.openMode(app, icon: false).rawValue,
                "iconOpenMode": self.layout.openMode(app, icon: true).rawValue,
                "manifestOpenMode": manifest.openMode?.rawValue ?? "",
                "botOpenMode": self.layout.botOpenMode?[app] ?? "",
                "openModeChoice": self.layout.openModeChoice?[app]?.rawValue ?? "",
                "cardHeight": manifest.cardHeight ?? 0,
                "noOpen": manifest.widgets.filter { !$0.opensApp }.map(\.id),
                "widgets": manifest.widgets.map { "\($0.id):\($0.sizes.map(\.rawValue).joined()):\($0.interactive ? "interactive" : "plain")" },
                "renderers": manifest.widgets.filter { $0.tgEntry != nil }.map { spec -> [String: Any] in
                    return ["id": spec.id, "tgEntry": spec.tgEntry ?? "", "manifest": spec.renderer ?? "web", "choice": RelayNativeWidgets.choice(app: app, widget: spec.id) ?? "", "native": self.usesNativeWidget(app: app, spec: spec), "data": spec.dataKey ?? "", "queries": spec.hasQueries ?? false]
                }
            ] as [String: Any]
        }
        return [
            "apps": self.apps.map { app -> [String: Any] in
                return [
                    "id": app.id, "name": app.name, "head": app.head ?? "", "cached": app.headVersion.map { self.hasVersion(app.id, $0) } ?? false,
                    "badge": self.badge(app.id) ?? "", "dataEtag": app.dataEtag ?? "", "dataKeys": self.data(app.id).map { Array($0.items.keys).sorted() } ?? [],
                    "open": !self.openScreens(appId: app.id).isEmpty
                ]
            },
            "lastSync": self.lastSync.map { ISO8601DateFormatter().string(from: $0) } ?? "",
            "lastSyncFailed": self.lastSyncFailed,
            "log": self.log,
            "native": self.native.debugState(),
            "background": self.native.backgroundTabs.debugState(),
            "warmProcess": self.warmProcess.debugState(),
            "agent": self.agent.debugState(),
            "layout": self.layout.items.map(\.debugName),
            "widgetsRemoved": Array(self.layout.removed).sorted(),
            "widgetsFresh": Array(self.layout.fresh).sorted(),
            "botLayouts": self.botLayouts.map { ["bot": $0.bot, "rev": $0.rev, "target": $0.target ?? "all", "generated": $0.generated ?? false, "widgetsFirst": $0.widgetsFirst as Any, "applied": self.layout.appliedLayoutRevs?[$0.bot] ?? 0, "tiles": $0.tiles.count, "hidden": $0.hidden.count] as [String: Any] },
            "device": ["id": RelayAppsManager.deviceId, "form": RelayAppsManager.deviceForm, "sizeClass": self.tabWidthClass, "widgetsFirst": self.layout.widgetsFirst as Any, "layoutOpenModes": self.layout.layoutOpenMode ?? [:]] as [String: Any],
            "layoutChanged": self.layout.changedSinceLayout,
            "layoutChangedBy": self.layout.changedSinceLayouts ?? [:],
            "layoutDeferred": self.layoutApplyDeferred,
            "reportUnsupported": self.reportUnsupported,
            "manifests": manifests
        ]
    }
}

/// The plugin's event names the apps use (the browser's own are in AgentBrowserCommand).
public enum AgentEventNames {
    public static let appChanged = "custom_org.relaychat.browser_app_changed"
}

/// An open app screen, as the manager tells it about changes (`RelayAppView`; `openScreens(appId:)`).
@MainActor
public protocol RelayAppOpenScreen: AnyObject {
    var appId: String { get }
    /// The host showing it (Relay: its `RelayAppScreen`).
    var screenHost: AnyObject? { get }
    /// A new head: reload shortly (pushes in a burst reload once).
    func headDidChange()
    /// New data: a `relay:data` event in the page.
    func dataDidChange()
    /// Reset data with the app open: cleared in the page, then reloaded.
    func resetStorageInPlace() async
}
