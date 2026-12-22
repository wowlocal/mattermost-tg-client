import Foundation
import UIKit
import WebKit

/// One web view showing a bot app from the device's cache (docs/relay-agent-browser.md, "Bot apps").
///
/// - The app is served from `relayapp://<id>/` by `RelayAppSchemeHandler` (the host, lowercased, is the app id), in
///   the account's apps data store: each app is its own origin, a secure context, with its own localStorage,
///   IndexedDB and origin private file system that persist across launches.
/// - Every response is `Cache-Control: no-store` (without it WebKit served stale scripts after a new version), and a
///   page load is pinned to one snapshot: the main document request takes the cached head, its subresources come
///   from the same snapshot.
/// - `/__data/<key>` answers the data the bot pushed (`/__data` all of it), and a `relay:data` event tells the page
///   when it changes. `window.relay` wraps both.
/// - `relay.agent` (`tools`, `call`, `ask`, `tell`, `status`) reaches the app's bot through `/__relay/agent`
///   (RelayAppAgent).
/// - A script at document start captures the console, uncaught errors and failed loads (the load report a push
///   waits for, and the agent's `console`), and restores the scroll position across reloads.
@MainActor
final class RelayAppPage: NSObject {
    enum Purpose {
        case show
        /// A hidden page at the app's origin that clears its storage.
        case reset
        /// One of the app's widgets on the Apps tab (docs/relay-agent-browser.md, "Widgets"): its entry, top level at
        /// the app's origin (so the app's storage), transparent over native glass, not scrolling.
        case widget(RelayWidgetSpec, RelayWidgetSize)
    }

    /// What a widget page reported when it became ready: how (`signal`: `relay.widget.ready()`, `auto`: loaded,
    /// fonts, two frames and no data or helper request for 50 ms, `timeout`), when, and its layout.
    struct WidgetReady {
        var how: String
        /// From the start of the load.
        var ms: Int
        var at: Date
        var viewport: CGSize
        var content: CGSize
        var background: String
        var htmlBackground: String

        var overflowX: Bool {
            return self.content.width > self.viewport.width + 1.0
        }

        var overflowY: Bool {
            return self.content.height > self.viewport.height + 1.0
        }
    }

    struct LoadReport {
        var version: String
        var started: Date
        var finished: Date?
        /// Console lines (`error: …` and the like) the page logged while it loaded.
        var errors: [String]
        var failed: String?

        var durationMs: Int {
            return Int(((self.finished ?? Date()).timeIntervalSince(self.started)) * 1000.0)
        }
    }

    static let scheme = "relayapp"
    static let maxConsoleLines = 300

    let appId: String
    let purpose: Purpose
    private(set) weak var manager: RelayAppsManager?
    let webView: WKWebView
    private let schemeHandler = RelayAppSchemeHandler()
    private let messageProxy = RelayAppMessageProxy()
    /// The person's taps on a widget page: only they open its links (`leaveApp`).
    private let linkTaps = RelayLinkTapWitness()

    /// The snapshot the current page load shows.
    private(set) var pinned: RelayAppSnapshot?
    /// Console lines since the page loaded, oldest first: `log: …`, `warn: …`, `error: …`, `uncaught: …`.
    private(set) var console: [String] = []
    private(set) var loads = 0
    private var linksNotOpened = Set<String>()
    private(set) var current: LoadReport?
    private(set) var lastLoad: LoadReport?
    private var loadWaiters: [(id: UUID, version: String?, continuation: CheckedContinuation<LoadReport?, Never>)] = []
    private var resetContinuation: CheckedContinuation<[String: Any]?, Never>?
    /// Links out of the app the page opens (a link, `location`, `window.open`, `relay.openLink`), as written, with
    /// the open marker `relay.openLink` adds (`RelayLinkOpen`); the host opens them in Relay's browser by default. A
    /// widget's come here only with the person's tap behind them (`leaveApp`).
    var openLink: ((String) -> Void)?
    var onLoad: ((LoadReport) -> Void)?
    /// Widgets: the page became ready (again after a reload; a `signal` after an `auto` one too).
    var onWidgetReady: ((WidgetReady) -> Void)?
    /// Widgets: open the app at this path (a tap outside the widget's controls, a link, `relay.widget.open`).
    var onWidgetOpen: ((String) -> Void)?
    /// Widgets: the person used one of the widget's controls (an interactive widget).
    var onWidgetUsed: (() -> Void)?
    /// The web content process ended (the page reloads itself).
    var onProcessTerminated: (() -> Void)?
    private(set) var widgetReady: WidgetReady?
    /// The theme a widget page shows (its CSS variables and `prefers-color-scheme`).
    private(set) var widgetTheme: RelayWidgetTheme?
    /// A bot's offscreen snapshot of the page (docs/relay-widget-snapshot.md): a load nobody sees, so it must not
    /// act. `relay.agent` (except `status` and `tools`) and `relay.browse` answer `snapshot` instead of waking the bot,
    /// spending model calls or showing the person a sign-in; `relay.fetch` and the app's data work.
    ///
    /// A snapshot page shares the app's website data store with the person's live pages, so its storage writes go to a
    /// throwaway overlay (`snapshotStorageScript`): reads see the app's real `localStorage` / `sessionStorage`, writes
    /// stay in the snapshot. Before it, a snapshot whose `relay.browse` was refused saved the app's "no connection"
    /// state over the last good data, and the person's tile showed it (vitalik review 2026-12-21, «Прогресс»).
    /// A live Hub card's run (`cardRun`) is the person's own refresh, not a look: its writes persist (a card keeps its
    /// last good values between runs), so it gets no overlay.
    var snapshotMode = false {
        didSet {
            (self.webView as? RelayAppWebView)?.refusesFirstResponder = self.snapshotMode
        }
    }

    /// The overlay is on this page (`load()` adds it to a snapshot that is not a card run).
    private(set) var storageSandboxed = false

    var sandboxesStorage: Bool {
        return self.snapshotMode && self.cardRun == nil
    }
    /// A snapshot the bot asked to exercise `relay.browse` (`browse: true`): the hidden tab runs, with
    /// `interactive: false` forced (never shown to the person).
    var snapshotAllowsBrowse = false
    /// A live Hub card's run of this widget (docs/relay-hub-live.md §4): a snapshot page whose `relay.widget.card` /
    /// `needsPerson` calls and browse answers are collected here.
    var cardRun: RelayHubCardRun?

    /// Where this page's native helper calls come from, for the app's activity log.
    var nativeOrigin: String {
        if let run = self.cardRun {
            return run.interactive ? RelayHubCardRun.tapOrigin : RelayHubCardRun.origin
        }
        if self.snapshotMode {
            return "snapshot"
        }
        if case .widget = self.purpose {
            return "widget"
        }
        return "app"
    }

    /// The page's native helper calls still running (`RelayAppSchemeHandler.nativeInFlight`).
    var nativeInFlight: Int {
        return self.schemeHandler.nativeInFlight
    }

    var widgetSpec: (spec: RelayWidgetSpec, size: RelayWidgetSize)? {
        if case let .widget(spec, size) = self.purpose {
            return (spec, size)
        }
        return nil
    }

    init(manager: RelayAppsManager, appId: String, purpose: Purpose, widgetTheme: RelayWidgetTheme? = nil, frame: CGRect = CGRect(x: 0.0, y: 0.0, width: 390.0, height: 844.0)) {
        self.manager = manager
        self.appId = appId.lowercased()
        self.purpose = purpose
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = manager.dataStore
        configuration.setURLSchemeHandler(self.schemeHandler, forURLScheme: RelayAppPage.scheme)
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let controller = WKUserContentController()
        controller.add(self.messageProxy, name: "relayApp")
        controller.addUserScript(WKUserScript(source: RelayAppPage.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if case let .widget(spec, size) = purpose {
            controller.addUserScript(WKUserScript(source: RelayAppPage.widgetScript(spec: spec, size: size, theme: widgetTheme), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        } else {
            controller.addUserScript(WKUserScript(source: RelayAppPage.colorSchemeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        configuration.userContentController = controller
        self.webView = RelayAppWebView(frame: frame, configuration: configuration)
        self.widgetTheme = widgetTheme
        super.init()
        self.schemeHandler.page = self
        self.messageProxy.page = self
        RelayAppPage.live.add(self)
        self.webView.navigationDelegate = self
        self.webView.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) {
            // A personal tool: Safari's Web Inspector may attach to apps.
            self.webView.isInspectable = true
        }
        self.webView.accessibilityIdentifier = "relay-app-webview"
        if case let .widget(spec, _) = purpose {
            // Over native glass: transparent, no scrolling or bouncing (the Apps tab scrolls), no link previews or
            // selection. Only an interactive widget takes touches; any other is tapped as a whole (the cell).
            self.webView.isOpaque = false
            self.webView.backgroundColor = .clear
            self.webView.scrollView.backgroundColor = .clear
            self.webView.scrollView.isScrollEnabled = false
            self.webView.scrollView.bounces = false
            self.webView.scrollView.contentInsetAdjustmentBehavior = .never
            if #available(iOS 15.0, *) {
                // Not yet drawn areas stay transparent (in the dark theme WebKit's under-page colour is near black).
                self.webView.underPageBackgroundColor = .clear
            }
            self.webView.scrollView.showsVerticalScrollIndicator = false
            self.webView.scrollView.showsHorizontalScrollIndicator = false
            self.webView.allowsLinkPreview = false
            self.webView.isUserInteractionEnabled = spec.interactive
            self.webView.accessibilityIdentifier = "relay-widget-webview-\(appId.lowercased())-\(spec.id)"
            self.webView.addGestureRecognizer(self.linkTaps)
            if let widgetTheme {
                self.webView.overrideUserInterfaceStyle = widgetTheme.isDark ? .dark : .light
            }
        }
    }

    /// `relay.fetch` / `relay.browse` (RelayAppNative).
    var native: RelayAppNative? {
        return self.manager?.native
    }

    /// `relay.agent` (RelayAppAgent).
    var agent: RelayAppAgent? {
        return self.manager?.agent
    }

    /// `.show`: the route to open (a widget's `open`, e.g. `/#today`) instead of the app's root.
    var startPath: String?
    /// The page was asked to load at least once (an app screen prewarmed on touch-down).
    private(set) var loadRequested = false
    /// When `load` was first asked for (DEBUG timing: the asked → started → finished gaps of a slow first load).
    private(set) var loadRequestedAt: Date?

    var rootURL: URL {
        if case .show = self.purpose, let path = self.startPath, path.hasPrefix("/"), path != "/", let url = URL(string: "\(RelayAppPage.scheme)://\(self.appId)\(path)") {
            return url
        }
        if case let .widget(spec, size) = self.purpose {
            let entry = spec.entry.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? spec.entry
            return URL(string: "\(RelayAppPage.scheme)://\(self.appId)/\(entry)?widget=\(spec.id)&size=\(size.rawValue)") ?? URL(string: "\(RelayAppPage.scheme)://\(self.appId)/")!
        }
        return URL(string: "\(RelayAppPage.scheme)://\(self.appId)/")!
    }

    /// Loads the app's cached head.
    func load() {
        self.loadRequested = true
        if self.loadRequestedAt == nil {
            self.loadRequestedAt = Date()
        }
        if self.sandboxesStorage, !self.storageSandboxed {
            // Every snapshot page is set up (snapshotMode, cardRun) before its first load: at document start of it.
            self.webView.configuration.userContentController.addUserScript(RelayAppPage.snapshotStorageUserScript)
            self.storageSandboxed = true
        }
        self.webView.load(URLRequest(url: self.rootURL))
    }

    /// Widgets: the theme changed. The CSS variables and `prefers-color-scheme` follow at once, without a reload; the
    /// document-start script is rewritten so a later reload starts with it.
    func updateWidgetTheme(_ theme: RelayWidgetTheme) {
        guard case let .widget(spec, size) = self.purpose, theme != self.widgetTheme else {
            return
        }
        self.widgetTheme = theme
        self.webView.overrideUserInterfaceStyle = theme.isDark ? .dark : .light
        let controller = self.webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: RelayAppPage.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: RelayAppPage.widgetScript(spec: spec, size: size, theme: theme), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if self.storageSandboxed {
            controller.addUserScript(RelayAppPage.snapshotStorageUserScript)
        }
        self.webView.evaluateJavaScript("window.__relayWidgetTheme && window.__relayWidgetTheme(\(theme.cssJSON), \(theme.isDark)); 0", completionHandler: nil)
    }

    /// Widgets: the bot's data changed. A page that listens (`relay.onData`, a `relay:data` listener) gets the event;
    /// one that read the data at load (`relay.data`, `/__data`) without listening is reloaded, so it still updates;
    /// one that never read it is left alone (a push for another widget of the app does not reload it).
    func deliverDataToWidget() {
        guard self.loads > 0, let data = self.manager?.data(self.appId) else {
            self.reloadToHead()
            return
        }
        let keys = data.items.keys.sorted()
        let keysString = (try? JSONSerialization.data(withJSONObject: keys)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let script = "(function () { if ((window.__relayDataListeners | 0) > 0) { window.dispatchEvent(new CustomEvent('relay:data', {detail: {keys: \(keysString), updatedAt: \(data.updatedAt), etag: \(RelayAppPage.jsString(data.etag))}})); return 'event'; } return window.__relayReadData ? 'reload' : 'none'; })()"
        self.webView.evaluateJavaScript(script) { [weak self] value, _ in
            MainActor.assumeIsolated {
                let outcome = value as? String
                if outcome != "event" && outcome != "none" {
                    self?.reloadToHead()
                }
            }
        }
    }

    /// Widgets: the widget's verdict for `relay.widget.relevance` and `relay.widget.onRelevance` (design §3.6: the
    /// page draws its face, "Buy" / "Ordering…" / "Arriving Tue").
    func deliverRelevance() {
        guard self.loads > 0, let spec = self.widgetSpec?.spec, let manager = self.manager, let relevance = RelayAppsRelevance.existing(account: manager.account) else {
            return
        }
        let verdict = relevance.pageVerdict(app: self.appId, widget: spec.id, snapshot: self.snapshotMode)
        guard let data = try? JSONSerialization.data(withJSONObject: verdict), let json = String(data: data, encoding: .utf8) else {
            return
        }
        self.webView.evaluateJavaScript("window.__relayRelevance && window.__relayRelevance(\(json)); 0", completionHandler: nil)
    }

    /// `/__relay/relevance`: `relay.event`, `relay.state`, `relay.widget.relevance` and the widget's own choices.
    func respondRelevance(_ request: URLRequest) -> Response {
        guard let manager = self.manager else {
            return RelayAppPage.text(503, "no manager")
        }
        let relevance = RelayAppsRelevance.relevance(for: manager)
        let answer = relevance.bridge(appId: self.appId, widget: self.widgetSpec?.spec.id, body: request.httpBody, snapshot: self.snapshotMode)
        let body = (try? JSONSerialization.data(withJSONObject: answer)) ?? Data("{}".utf8)
        return Response(status: 200, headers: ["Content-Type": "application/json"], body: body)
    }

    /// Widgets: waits until the page has nothing more to draw for now (the widget script's `__relayWidgetSettled`:
    /// two frames in a row with no data request for 50 ms and no CSS transition or finite animation running), at
    /// most `timeout`. False when it did not settle in time or cannot say: not loaded, reloaded meanwhile, or out
    /// of the window, where frames do not run.
    func widgetSettled(timeout: TimeInterval) async -> Bool {
        guard self.loads > 0, self.webView.window != nil else {
            return false
        }
        let value = try? await self.webView.callAsyncJavaScript("return window.__relayWidgetSettled ? await window.__relayWidgetSettled(\(Int(timeout * 1000.0))) : 'none'", arguments: [:], in: nil, contentWorld: .page)
        return (value as? String) == "settled" && self.webView.window != nil
    }

    /// Widgets: the app was closed or the tab came back (the app may have changed its storage). A page that
    /// registered `relay.widget.onRefresh` runs it; any other is reloaded.
    func refreshWidget(completion: ((String) -> Void)? = nil) {
        guard self.loads > 0 else {
            completion?("loading")
            return
        }
        self.webView.evaluateJavaScript("(function () { const fns = window.__relayRefresh || []; if (fns.length) { for (const fn of fns) { try { fn(); } catch (e) { console.error(e); } } return 'event'; } return 'reload'; })()") { [weak self] value, _ in
            MainActor.assumeIsolated {
                if (value as? String) == "event" {
                    completion?("event")
                } else {
                    self?.reloadToHead()
                    completion?("reload")
                }
            }
        }
    }

    /// Reloads the page on the cached head, keeping the scroll position (the page's session storage carries it).
    func reloadToHead() {
        guard self.webView.url != nil, self.loads > 0 else {
            self.load()
            return
        }
        self.webView.evaluateJavaScript("try { sessionStorage.setItem('__relay_scroll', JSON.stringify([window.scrollX, window.scrollY])) } catch (e) {}; 0") { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.webView.url?.scheme == RelayAppPage.scheme {
                    self.webView.reload()
                } else {
                    self.load()
                }
            }
        }
    }

    /// Every page alive (apps, cards, widgets, snapshots), for events that reach all of an app's surfaces.
    static let live = NSHashTable<RelayAppPage>.weakObjects()

    /// A `relay:background` event (docs/relay-background-tabs.md) in every loaded page of `appId` but snapshots.
    static func dispatchBackgroundEvent(appId: String, detail: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: detail), let text = String(data: json, encoding: .utf8) else {
            return
        }
        let script = "window.dispatchEvent(new CustomEvent('relay:background', {detail: \(text)})); 0"
        for page in RelayAppPage.live.allObjects where page.appId == appId && !page.snapshotMode && page.loads > 0 {
            page.webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    /// Tells the page that the bot's data changed: `relay:data` with the keys and when.
    func dispatchDataEvent() {
        guard self.loads > 0, let data = self.manager?.data(self.appId) else {
            return
        }
        let keys = data.items.keys.sorted()
        guard let keysJSON = try? JSONSerialization.data(withJSONObject: keys), let keysString = String(data: keysJSON, encoding: .utf8) else {
            return
        }
        let script = "window.dispatchEvent(new CustomEvent('relay:data', {detail: {keys: \(keysString), updatedAt: \(data.updatedAt), etag: \(RelayAppPage.jsString(data.etag))}})); 0"
        self.webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// Waits until a page load of `version` (any, when nil) has finished, at most `timeout`; its report, or nil.
    /// Two animation frames in the page: its first frame has been drawn and committed. At most `timeout`.
    func waitForFirstPaint(timeout: TimeInterval) async {
        let webView = self.webView
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                _ = try? await webView.callAsyncJavaScript("await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))); return 1;", arguments: [:], in: nil, contentWorld: .page)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            }
            await group.next()
            group.cancelAll()
        }
    }

    func waitForLoad(version: String?, timeout: TimeInterval) async -> LoadReport? {
        if let last = self.lastLoad, self.current == nil, version == nil || last.version == version {
            return last
        }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            self.loadWaiters.append((id, version, continuation))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.0, timeout) * 1_000_000_000))
                guard let self else { return }
                if let index = self.loadWaiters.firstIndex(where: { $0.id == id }) {
                    self.loadWaiters.remove(at: index)
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    // MARK: Storage reset

    /// Clears the origin's storage in the page shown (then the caller reloads it).
    func clearStorageInPage() async -> [String: Any]? {
        let result = try? await self.webView.callAsyncJavaScript(RelayAppPage.clearStorageBody, arguments: [:], in: nil, contentWorld: .page)
        return result as? [String: Any]
    }

    /// A `.reset` page: loads the reset page at the app's origin and waits for it (10 s at most).
    func runReset() async -> [String: Any]? {
        return await withCheckedContinuation { continuation in
            self.resetContinuation = continuation
            self.webView.load(URLRequest(url: URL(string: "\(RelayAppPage.scheme)://\(self.appId)/__relay/reset")!))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self?.finishReset(nil)
            }
        }
    }

    private func finishReset(_ result: [String: Any]?) {
        guard let continuation = self.resetContinuation else {
            return
        }
        self.resetContinuation = nil
        continuation.resume(returning: result)
    }

    // MARK: Serving

    struct Response {
        var status: Int
        var headers: [String: String]
        var body: Data
    }

    /// What `relayapp://<host>/<path>` answers.
    func respond(to request: URLRequest) -> Response {
        guard let url = request.url, let host = url.host?.lowercased() else {
            return RelayAppPage.text(400, "bad request")
        }
        guard host == self.appId else {
            // Another app's origin: apps are separate (and a page cannot read it anyway).
            return RelayAppPage.text(404, "not found: apps cannot load each other's files")
        }
        var path = url.path
        if path.isEmpty || path == "/" {
            path = "/index.html"
        }
        if path == "/__relay/reset" {
            return Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(RelayAppPage.resetPage.utf8))
        }
        if path == "/__relay/info.json" {
            let app = self.manager?.app(self.appId)
            let info: [String: Any] = ["app": self.appId, "version": self.pinned?.version ?? "", "name": app?.name ?? "", "bot": app?.botName ?? "", "data_etag": app?.dataEtag ?? "", "data_updated_at": app?.dataUpdatedAt ?? 0]
            return Response(status: 200, headers: ["Content-Type": "application/json"], body: (try? JSONSerialization.data(withJSONObject: info)) ?? Data("{}".utf8))
        }
        if path == "/__data" || path == "/__data/" {
            guard let data = self.manager?.data(self.appId) else {
                return Response(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"etag\":\"\",\"updated_at\":0,\"items\":{}}".utf8))
            }
            return Response(status: 200, headers: ["Content-Type": "application/json", "X-Relay-Updated-At": "\(data.updatedAt)"], body: data.indexJSON())
        }
        if path.hasPrefix("/__data/") {
            let key = String(path.dropFirst("/__data/".count))
            guard let item = self.manager?.data(self.appId)?.items[key] else {
                return Response(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"no data for this key yet\"}".utf8))
            }
            return Response(status: 200, headers: ["Content-Type": "application/json", "X-Relay-Updated-At": "\(item.updatedAt)"], body: item.json)
        }
        let isMainDocument = request.mainDocumentURL == nil || request.mainDocumentURL == url
        if isMainDocument || self.pinned == nil {
            // A new page load: pin the cached head for it and its subresources.
            self.pinned = self.manager?.headSnapshot(self.appId)
        }
        guard let snapshot = self.pinned else {
            return Response(status: 503, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(RelayAppPage.notCachedPage.utf8))
        }
        var file = String(path.dropFirst())
        if snapshot.files[file] == nil, !file.contains("."), snapshot.files["index.html"] != nil {
            // A client-side route (history.pushState) reloaded: the app's index.
            file = "index.html"
        }
        guard let body = snapshot.files[file] else {
            return RelayAppPage.text(404, "not found: \(file) is not in version \(snapshot.version)")
        }
        return Response(status: 200, headers: ["Content-Type": RelayAppPage.mimeType(file)], body: body)
    }

    static func text(_ status: Int, _ text: String) -> Response {
        return Response(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
    }

    static func mimeType(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map", "webmanifest": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "txt", "md": return "text/plain; charset=utf-8"
        case "csv": return "text/csv; charset=utf-8"
        case "xml": return "application/xml"
        case "wasm": return "application/wasm"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        default: return "application/octet-stream"
        }
    }

    // MARK: Messages from the page

    fileprivate func handleMessage(_ body: Any) {
        guard let object = body as? [String: Any], let type = object["type"] as? String else {
            return
        }
        switch type {
        case "console":
            let level = object["level"] as? String ?? "log"
            self.appendConsole("\(level): \(object["text"] as? String ?? "")")
        case "error":
            let kind = object["kind"] as? String ?? "error"
            let line = kind == "resource" ? "error: \(object["text"] as? String ?? "")" : "\(kind): \(object["text"] as? String ?? "")"
            self.appendConsole(line)
        case "reset":
            self.finishReset(object)
        case "widget-ready":
            let number = { (key: String) -> CGFloat in CGFloat((object[key] as? NSNumber)?.doubleValue ?? 0.0) }
            let ready = WidgetReady(how: object["how"] as? String ?? "auto", ms: (object["ms"] as? NSNumber)?.intValue ?? 0, at: Date(), viewport: CGSize(width: number("w"), height: number("h")), content: CGSize(width: number("sw"), height: number("sh")), background: object["bg"] as? String ?? "", htmlBackground: object["htmlBg"] as? String ?? "")
            self.widgetReady = ready
            self.onWidgetReady?(ready)
            self.deliverRelevance()
        case "widget-tap":
            self.widgetAskedToOpen(self.widgetSpec?.spec.open ?? "/", how: "a tap outside its controls")
        case "widget-open":
            var path = object["path"] as? String ?? (self.widgetSpec?.spec.open ?? "/")
            if !path.hasPrefix("/") {
                path = "/" + path
            }
            self.widgetAskedToOpen(path, how: "relay.widget.open")
        case "widget-used":
            self.onWidgetUsed?()
        case "widget-card":
            // relay.widget.card(fields, {at}) (docs/relay-hub-live.md §2): a card run collects it; a tile on screen
            // updates the bound cards (at most once a minute each); a plain snapshot drops it.
            guard let fields = RelayHubLive.fieldsText(object["fields"]) else {
                self.appendConsole("warn: relay.widget.card: fields must be an object of the card's template fields (at most 1024 bytes as JSON)")
                return
            }
            let at = RelayHubLive.pageTime(object["at"])
            if let run = self.cardRun {
                run.cards.append(RelayHubLive.CardCall(fields: fields, calledAt: Date(), at: at))
            } else if !self.snapshotMode, let spec = self.widgetSpec, let manager = self.manager {
                RelayHubLiveRunner.existing(account: manager.account)?.tileCard(app: self.appId, widget: spec.spec.id, fields: fields, at: at)
            }
        case "widget-needs-person":
            if let run = self.cardRun {
                run.needs.append(RelayHubLive.NeedsCall(blocker: object["blocker"] as? String, url: object["url"] as? String))
            }
        default:
            break
        }
    }

    /// A widget asked to open its app (a tap outside an interactive widget's controls, `relay.widget.open`, a link to
    /// another page of the app). A widget that opens nothing (a widget-only app, `"opens": false`) notes it in its
    /// console instead, for the bot's report.
    private func widgetAskedToOpen(_ path: String, how: String) {
        if let spec = self.widgetSpec?.spec, !spec.opensApp {
            self.appendConsole("warn: \(how) \(path): this widget does not open its app (relay.json \"page\": false or \"opens\": false)")
            return
        }
        self.onWidgetOpen?(path)
    }

    private func appendConsole(_ line: String) {
        self.console.append(String(line.prefix(2000)))
        if self.console.count > RelayAppPage.maxConsoleLines {
            self.console.removeFirst(self.console.count - RelayAppPage.maxConsoleLines)
        }
        if RelayAppPage.isErrorLine(line), var current = self.current {
            current.errors.append(line)
            self.current = current
        }
    }

    /// A link out of the app: a widget's only from the person's tap (docs/relay-inline-widgets.md §9), an app's own page
    /// as it asks.
    private func leaveApp(_ url: String) {
        if case .widget = self.purpose {
            let verdict = self.linkTaps.take()
            guard verdict == .open else {
                self.noteLinkNotOpened(url, verdict)
                return
            }
        }
        self.openLink?(url)
    }

    /// A widget's link that did not open, for its bot: the page's console and, once per load and reason (a timer may try
    /// for ever), the app's log.
    func noteLinkNotOpened(_ url: String, _ verdict: RelayLinkTapRule.Verdict) {
        self.appendConsole("warn: link not opened, \(verdict.reason): \(RelayAppActivityLog.redact(url))")
        guard self.linksNotOpened.insert("\(self.loads) \(verdict.rawValue)").inserted else {
            return
        }
        self.manager?.native.activity.append(RelayAppActivityLog.Entry(kind: "link", origin: self.nativeOrigin, url: url, code: verdict.rawValue, message: verdict.reason), app: self.appId)
    }

    static func isErrorLine(_ line: String) -> Bool {
        return line.hasPrefix("error:") || line.hasPrefix("uncaught:") || line.hasPrefix("unhandledrejection:")
    }

    private func loadStarted() {
        self.console.removeAll()
        self.widgetReady = nil
        self.current = LoadReport(version: "", started: Date(), finished: nil, errors: [], failed: nil)
    }

    private func loadFinished(failed: String?) {
        guard var report = self.current else {
            return
        }
        self.current = nil
        report.finished = Date()
        report.version = self.pinned?.version ?? ""
        report.failed = failed
        self.loads += 1
        self.lastLoad = report
        let waiters = self.loadWaiters
        self.loadWaiters.removeAll()
        for waiter in waiters {
            if waiter.version == nil || waiter.version == report.version {
                waiter.continuation.resume(returning: report)
            } else {
                self.loadWaiters.append(waiter)
            }
        }
        self.onLoad?(report)
    }

    static func jsString(_ value: String) -> String {
        return (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    // MARK: Scripts

    /// At document start in every load: console and error capture, scroll restore, `window.relay`.
    /// App pages: `color-scheme: light dark` at the lowest specificity, so a page that sets no colours draws its text
    /// for the theme (`prefers-color-scheme` follows the view's style). A page's own `color-scheme` meta or CSS wins.
    /// Its black default text was unreadable on the card's dark glass and the dark screen.
    /// A snapshot page's storage (`snapshotMode`): `localStorage` and `sessionStorage` read through to the app's real
    /// ones and write into an in-memory overlay that dies with the page. `__relaySnapshotStorage` says it is on.
    static let snapshotStorageScript = """
    (function () {
      var hasOwn = Object.prototype.hasOwnProperty;
      function overlay(real) {
        var set = Object.create(null), gone = Object.create(null), cleared = false;
        function realGet(k) { try { return real ? real.getItem(k) : null; } catch (e) { return null; } }
        function get(k) { k = String(k); if (hasOwn.call(set, k)) return set[k]; if (cleared || gone[k]) return null; return realGet(k); }
        function keys() {
          var out = [], seen = Object.create(null), i, k;
          if (!cleared && real) {
            try { for (i = 0; i < real.length; i++) { k = real.key(i); if (k !== null && !gone[k]) { seen[k] = 1; out.push(k); } } } catch (e) {}
          }
          for (k in set) { if (!seen[k]) out.push(k); }
          return out;
        }
        var api = {
          getItem: get,
          setItem: function (k, v) { k = String(k); set[k] = String(v); delete gone[k]; },
          removeItem: function (k) { k = String(k); delete set[k]; gone[k] = 1; },
          clear: function () { set = Object.create(null); gone = Object.create(null); cleared = true; },
          key: function (i) { var ks = keys(); return i >= 0 && i < ks.length ? ks[i] : null; }
        };
        var proto = Object.create(typeof Storage === "function" ? Storage.prototype : Object.prototype);
        // As a Storage: methods on the prototype, keys as properties (storage.key, storage[k], k in storage,
        // Object.keys, for…in, delete, assignment).
        return new Proxy(Object.create(proto), {
          get: function (t, p) {
            if (p === "length") return keys().length;
            if (typeof p === "symbol") return undefined;
            if (hasOwn.call(api, p)) return api[p];
            var v = get(p);
            return v === null ? undefined : v;
          },
          set: function (t, p, v) { if (typeof p !== "symbol") api.setItem(p, v); return true; },
          has: function (t, p) { return typeof p !== "symbol" && (hasOwn.call(api, p) || p === "length" || get(p) !== null); },
          deleteProperty: function (t, p) { if (typeof p !== "symbol") api.removeItem(p); return true; },
          ownKeys: function () { return keys(); },
          getOwnPropertyDescriptor: function (t, p) {
            if (typeof p === "symbol") return undefined;
            var v = get(p);
            return v === null ? undefined : { value: v, writable: true, enumerable: true, configurable: true };
          },
          getPrototypeOf: function () { return proto; }
        });
      }
      var on = true;
      ["localStorage", "sessionStorage"].forEach(function (name) {
        var real = null, made = null;
        try { real = window[name]; } catch (e) {}
        try { made = overlay(real); Object.defineProperty(window, name, { value: made, configurable: true, enumerable: true }); } catch (e) {}
        try { if (window[name] !== made) on = false; } catch (e) { on = false; }
      });
      window.__relaySnapshotStorage = on;
    })();
    """

    static let snapshotStorageUserScript = WKUserScript(source: RelayAppPage.snapshotStorageScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)

    static let colorSchemeScript = """
    (function () {
      var style = document.createElement('style');
      style.textContent = ':where(html) { color-scheme: light dark; }';
      (document.head || document.documentElement).appendChild(style);
      document.addEventListener('DOMContentLoaded', function () {
        if (document.querySelector('meta[name="color-scheme"]')) { style.remove(); }
      });
    })();
    """

    static let bridgeScript = """
    (function () {
      if (window.__relayAppBridge) return;
      window.__relayAppBridge = true;
      const post = (m) => { try { window.webkit.messageHandlers.relayApp.postMessage(m); } catch (e) {} };
      const fmt = (v) => {
        if (typeof v === 'string') return v;
        if (v instanceof Error) return String(v.stack || v);
        try { const s = JSON.stringify(v); return s === undefined ? String(v) : s; } catch (e) { return String(v); }
      };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level];
        console[level] = function (...args) {
          try { post({type: 'console', level: level, text: args.map(fmt).join(' ').slice(0, 2000)}); } catch (e) {}
          return original.apply(console, args);
        };
      }
      const here = (u) => String(u || '').replace(location.origin, '');
      window.addEventListener('error', (e) => {
        const t = e.target;
        if (t && t !== window && (t.src || t.href)) {
          post({type: 'error', kind: 'resource', text: 'failed to load ' + here(t.src || t.href)});
          return;
        }
        post({type: 'error', kind: 'uncaught', text: String(e.message || 'error') + (e.filename ? ' at ' + here(e.filename) + ':' + e.lineno + ':' + e.colno : '')});
      }, true);
      window.addEventListener('unhandledrejection', (e) => post({type: 'error', kind: 'unhandledrejection', text: fmt(e.reason)}));
      try {
        const saved = sessionStorage.getItem('__relay_scroll');
        if (saved) {
          sessionStorage.removeItem('__relay_scroll');
          const xy = JSON.parse(saved);
          const restore = () => window.scrollTo(xy[0], xy[1]);
          document.addEventListener('DOMContentLoaded', restore);
          window.addEventListener('load', () => { restore(); setTimeout(restore, 60); });
        }
      } catch (e) {}
      const relay = {
        app: location.host,
        info: async () => (await fetch('/__relay/info.json')).json(),
        data: async (key) => {
          const r = await fetch('/__data/' + encodeURIComponent(key));
          if (!r.ok) return undefined;
          return { value: await r.json(), updatedAt: Number(r.headers.get('X-Relay-Updated-At')) || 0 };
        },
        allData: async () => (await fetch('/__data')).json(),
        onData: (fn) => window.addEventListener('relay:data', (e) => fn(e.detail)),
        age: (ms) => {
          const s = Math.max(0, (Date.now() - ms) / 1000);
          if (s < 45) return 'just now';
          if (s < 3600) return Math.round(s / 60) + ' min ago';
          if (s < 86400) return Math.floor(s / 3600) + ' h ago';
          return Math.floor(s / 86400) + ' d ago';
        }
      };
      // Links (docs/relay-inline-widgets.md, "Links"): in Relay's browser by default; {open: 'external'} the system
      // browser, {open: 'app'} another app. The mode rides in the URL's fragment as the navigation leaves the app.
      relay.openLink = async (url, opts) => {
        let u;
        try { u = new URL(String(url), location.href); } catch (e) { return { ok: false, error: 'invalid_url' }; }
        const scheme = u.protocol.slice(0, -1).toLowerCase();
        if (['javascript', 'data', 'file', 'about', 'blob', 'vbscript', 'content', 'intent', 'ftp', 'ws', 'wss'].includes(scheme)) return { ok: false, error: 'invalid_url' };
        const open = opts && opts.open;
        // With open given, an earlier marker in the fragment goes (never the query's), then this call's; without, a
        // marker the URL already has stays and says how it opens.
        let href = u.href;
        const h = href.indexOf('#');
        if (h >= 0 && open) href = href.slice(0, h) + href.slice(h).replace(/([#&])relay-open=[^&#]*$/, '');
        if (open === 'external' || open === 'app') {
          const i = href.indexOf('#');
          href += (i < 0 ? '#' : (i === href.length - 1 ? '' : '&')) + 'relay-open=' + open;
        }
        location.assign(href);
        return { ok: true };
      };
      // Native helpers (docs/relay-agent-browser.md, "Native helpers"): Relay makes the request, or loads the page,
      // with the cookies of its browser; no CORS.
      const b64 = (text) => {
        const bytes = new TextEncoder().encode(text);
        let s = '';
        for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        return btoa(s);
      };
      const unb64 = (b) => new TextDecoder().decode(Uint8Array.from(atob(b), (c) => c.charCodeAt(0)));
      const helperError = (Kind, name, out) => {
        const e = new Kind(name + ': ' + (out.message || out.error || 'failed'));
        e.code = out.error || 'failed';
        for (const k of ['blockers', 'url', 'person', 'status', 'title', 'phase', 'session', 'ms', 'waited_ms']) if (out[k] !== undefined) e[k] = out[k];
        if (out.stack) e.pageStack = out.stack;
        return e;
      };
      const isBodyInit = (b) => typeof b === 'string' || b instanceof Blob || b instanceof ArrayBuffer || ArrayBuffer.isView(b) || b instanceof FormData || b instanceof URLSearchParams;
      relay.fetch = async (input, init) => {
        init = init || {};
        let url = input, method = 'GET', body = init.body, signal = init.signal;
        const headers = new Map();
        const addHeaders = (h) => {
          if (!h) return;
          const list = (h instanceof Headers) ? Array.from(h.entries()) : (Array.isArray(h) ? h : Object.keys(h).map((k) => [k, h[k]]));
          for (const [k, v] of list) headers.set(String(k).toLowerCase(), [String(k), String(v)]);
        };
        if (input instanceof Request) {
          url = input.url; method = input.method; signal = signal || input.signal;
          addHeaders(input.headers);
          if (body === undefined && method !== 'GET' && method !== 'HEAD') body = await input.clone().arrayBuffer();
        }
        url = String(url instanceof URL ? url.href : url);
        if (init.method) method = String(init.method);
        method = method.toUpperCase();
        addHeaders(init.headers);
        let payload;
        if (body !== undefined && body !== null && method !== 'GET' && method !== 'HEAD') {
          if (isBodyInit(body)) {
            // The browser encodes it (a form's boundary, a string's charset), as fetch would.
            const probe = new Request(location.href, {method: 'POST', body: body});
            const type = probe.headers.get('content-type');
            if (type && (body instanceof FormData || !headers.has('content-type'))) headers.set('content-type', ['Content-Type', type]);
            payload = await probe.arrayBuffer();
          } else {
            payload = new TextEncoder().encode(JSON.stringify(body));
            if (!headers.has('content-type')) headers.set('content-type', ['Content-Type', 'application/json']);
          }
        }
        const desc = {url: url, method: method, headers: Array.from(headers.values()), redirect: init.redirect || 'follow',
          credentials: (init.credentials === 'omit' || init.session === 'isolated') ? 'omit' : 'include', timeout: init.timeout || 60000};
        if (init.session != null) desc.session = String(init.session);
        let r;
        try {
          r = await fetch('/__relay/fetch', {method: 'POST', headers: {'X-Relay-Request': b64(JSON.stringify(desc))}, body: payload, signal: signal});
        } catch (e) {
          if (e && e.name === 'AbortError') throw e;
          throw helperError(TypeError, 'relay.fetch', {error: 'bridge', message: String(e && e.message || e)});
        }
        const meta = r.headers.get('X-Relay-Meta');
        if (!meta) {
          let out = {};
          try { out = await r.json(); } catch (e) {}
          throw helperError(TypeError, 'relay.fetch', out);
        }
        const m = JSON.parse(unb64(meta));
        const empty = [101, 103, 204, 205, 304].includes(m.status) || method === 'HEAD';
        const out = new Headers();
        for (const [k, v] of m.headers) { try { out.append(k, v); } catch (e) {} }
        const res = new Response(empty ? null : r.body, {status: m.status >= 200 && m.status <= 599 ? m.status : 200, headers: out});
        Object.defineProperty(res, 'url', {value: m.url});
        Object.defineProperty(res, 'redirected', {value: !!m.redirected});
        if (!(m.status >= 200 && m.status <= 599)) {
          Object.defineProperty(res, 'status', {value: m.status});
          Object.defineProperty(res, 'ok', {value: false});
        }
        Object.defineProperty(res, 'relay', {value: {redirects: m.redirects, cookiesSaved: m.cookies_saved, ms: m.ms}});
        return res;
      };
      const fnSource = (fn, what) => {
        if (typeof fn === 'function') return fn.toString();
        if (typeof fn === 'string') return /^\\s*(async\\b|function\\b|\\(|[A-Za-z_$][\\w$]*\\s*=>)/.test(fn) ? fn : 'async function () {\\n' + fn + '\\n}';
        throw new TypeError('relay.browse: ' + what + ' must be a function or its source');
      };
      relay.browse = async (url, fn, opts) => {
        opts = opts || {};
        const desc = {url: url == null ? null : String(url instanceof URL ? url.href : url), fn: fnSource(fn, 'fn'), args: opts.args || [],
          world: opts.world === 'isolated' ? 'isolated' : 'page', timeout: opts.timeout, show: !!opts.show,
          interactive: opts.interactive !== false, reload: !!opts.reload, personTimeout: opts.personTimeout};
        if (opts.session != null) desc.session = String(opts.session);
        if (opts.keep) desc.keep = opts.keep === true ? desc.url : String(opts.keep);
        if (opts.waitFor != null) desc.waitFor = typeof opts.waitFor === 'string' ? {selector: opts.waitFor} : {fn: fnSource(opts.waitFor, 'waitFor')};
        let r, out;
        try {
          r = await fetch('/__relay/browse', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(desc), signal: opts.signal});
        } catch (e) {
          if (e && e.name === 'AbortError') throw e;
          throw helperError(Error, 'relay.browse', {error: 'bridge', message: String(e && e.message || e)});
        }
        try { out = await r.json(); } catch (e) { throw helperError(Error, 'relay.browse', {error: 'bridge', message: 'no answer (' + r.status + ')'}); }
        if (!out.ok) {
          const e = helperError(Error, 'relay.browse', out);
          e.name = 'RelayBrowseError';
          throw e;
        }
        return opts.detail ? out : out.value;
      };
      relay.browse.close = async (key) => (await fetch('/__relay/browse/close', {method: 'POST', body: JSON.stringify({keep: key == null ? null : String(key)})})).json();
      // Background tabs (docs/relay-background-tabs.md): hidden pages the app owns, by name, that outlive its screens.
      const bgError = (out) => { const e = helperError(Error, 'relay.background', out); e.name = 'RelayBackgroundError'; return e; };
      const bgCall = async (op, body, signal) => {
        let r, out;
        try {
          r = await fetch('/__relay/background/' + op, {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body), signal: signal});
        } catch (e) {
          if (e && e.name === 'AbortError') throw e;
          throw bgError({error: 'bridge', message: String(e && e.message || e)});
        }
        try { out = await r.json(); } catch (e) { throw bgError({error: 'bridge', message: 'no answer (' + r.status + ')'}); }
        if (!out.ok) throw bgError(out);
        return out;
      };
      relay.background = {
        open: async (name, url, opts) => {
          opts = opts || {};
          const ua = navigator.userActivation;
          const desc = {name: String(name), url: url == null ? null : String(url instanceof URL ? url.href : url),
            capabilities: Array.isArray(opts.capabilities) ? opts.capabilities.map(String) : [], args: opts.args || [],
            world: opts.world === 'isolated' ? 'isolated' : 'page', timeout: opts.timeout, interactive: opts.interactive !== false,
            reload: !!opts.reload, show: !!opts.show, personTimeout: opts.personTimeout, tapped: ua ? !!(ua.isActive || ua.hasBeenActive) : true};
          if (opts.fn != null) desc.fn = fnSource(opts.fn, 'fn');
          if (opts.label != null) desc.label = String(opts.label);
          if (opts.session != null) desc.session = String(opts.session);
          if (opts.waitFor != null) desc.waitFor = typeof opts.waitFor === 'string' ? {selector: opts.waitFor} : {fn: fnSource(opts.waitFor, 'waitFor')};
          return bgCall('open', desc, opts.signal);
        },
        eval: async (name, fn, opts) => {
          opts = opts || {};
          const out = await bgCall('eval', {name: String(name), fn: fnSource(fn, 'fn'), args: opts.args || [], world: opts.world === 'isolated' ? 'isolated' : 'page', timeout: opts.timeout}, opts.signal);
          return opts.detail ? out : out.value;
        },
        media: async (name, action, value) => (await bgCall('media', {name: String(name), action: String(action), value: value})).tab,
        status: async (name) => { const out = await bgCall('status', name == null ? {} : {name: String(name)}); return name == null ? out.tabs : out.tab; },
        close: async (name) => bgCall('close', name == null ? {} : {name: String(name)}),
        on: (fn) => { const h = (e) => fn(e.detail); window.addEventListener('relay:background', h); return () => window.removeEventListener('relay:background', h); }
      };
      // relay.location (docs/relay-location-widgets.md): the device location through Relay (CoreLocation; the OS
      // prompt on first use), and navigator.geolocation over it: WebKit gives relayapp:// pages none that works.
      const geoCodes = {PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3};
      const geoError = (code, message) => {
        const e = Object.create((typeof GeolocationPositionError === 'function' && GeolocationPositionError.prototype) || Object.prototype);
        Object.defineProperties(e, {code: {value: code, enumerable: true}, message: {value: message || '', enumerable: true}});
        for (const k in geoCodes) Object.defineProperty(e, k, {value: geoCodes[k]});
        return e;
      };
      const geoRequest = async (opts) => {
        opts = opts || {};
        const body = {enableHighAccuracy: !!(opts.enableHighAccuracy || opts.accuracy === 'high'),
          maximumAge: Math.min(1e12, Number(opts.maximumAge != null ? opts.maximumAge : (opts.maxAge != null ? opts.maxAge : 0)) || 0),
          timeout: (opts.timeout == null || opts.timeout === Infinity) ? 20000 : Math.max(0, Number(opts.timeout) || 0)};
        let out;
        try {
          const r = await fetch('/__relay/location', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body)});
          out = await r.json();
        } catch (e) {
          out = {ok: false, code: 2, error: 'unavailable', message: String(e && e.message || e)};
        }
        if (!out || !out.ok) throw geoError((out && out.code) || 2, (out && out.message) || 'Position unavailable');
        return out;
      };
      const toPosition = (o) => {
        const coords = {latitude: o.latitude, longitude: o.longitude, accuracy: o.accuracy, altitude: o.altitude, altitudeAccuracy: o.altitudeAccuracy, heading: o.heading, speed: o.speed};
        coords.toJSON = () => Object.assign({}, coords, {toJSON: undefined});
        const position = {coords: coords, timestamp: o.timestamp};
        position.toJSON = () => ({coords: coords.toJSON(), timestamp: o.timestamp});
        return position;
      };
      relay.location = async (opts) => {
        try {
          const o = await geoRequest(opts);
          return {lat: o.latitude, lon: o.longitude, accuracy: o.accuracy, at: o.timestamp, altitude: o.altitude, heading: o.heading, speed: o.speed};
        } catch (g) {
          const e = new Error('relay.location: ' + g.message);
          e.name = 'RelayLocationError';
          e.code = g.code === 1 ? 'denied' : g.code === 3 ? 'timeout' : 'unavailable';
          e.geoCode = g.code;
          throw e;
        }
      };
      const watches = new Map();
      let watchSeq = 0;
      const startWatch = (onFix, onError, opts) => {
        const id = ++watchSeq;
        const every = Math.max(5000, Number(opts && opts.interval) || 15000);
        const tick = async () => {
          if (!watches.has(id)) return;
          if (document.visibilityState !== 'hidden') {
            try { const o = await geoRequest(Object.assign({}, opts, {maximumAge: (opts && opts.maximumAge != null) ? Math.min(every, Number(opts.maximumAge) || 0) : every})); if (watches.has(id)) onFix(o); }
            catch (e) { if (watches.has(id) && onError) onError(e); if (e && e.code === 1) { watches.delete(id); return; } }
          }
          if (watches.has(id)) watches.set(id, setTimeout(tick, every));
        };
        watches.set(id, 0);
        tick();
        return id;
      };
      const stopWatch = (id) => { const t = watches.get(id); if (t) clearTimeout(t); watches.delete(id); };
      relay.location.watch = (fn, opts) => startWatch((o) => fn({lat: o.latitude, lon: o.longitude, accuracy: o.accuracy, at: o.timestamp}), opts && opts.onError, opts);
      relay.location.clear = stopWatch;
      const geolocation = {
        getCurrentPosition: (success, error, options) => {
          geoRequest(options).then((o) => { try { success(toPosition(o)); } catch (e) { console.error(e); } },
            (e) => { if (typeof error === 'function') { try { error(e); } catch (x) { console.error(x); } } });
        },
        watchPosition: (success, error, options) => startWatch((o) => { try { success(toPosition(o)); } catch (e) { console.error(e); } },
          (e) => { if (typeof error === 'function') { try { error(e); } catch (x) { console.error(x); } } }, options),
        clearWatch: (id) => stopWatch(id)
      };
      try { Object.defineProperty(Navigator.prototype, 'geolocation', {get: () => geolocation, configurable: true}); } catch (e) {}
      try { Object.defineProperty(navigator, 'geolocation', {get: () => geolocation, configurable: true}); } catch (e) {}
      // relay.log (docs/relay-agent-browser.md, "Debugging an app's data refresh"): a line in the app's activity log,
      // which its bot reads with relay_app_log. relay.log.debug / .info / .warn / .error set the level (as on Android).
      const logLine = (level, args) => {
        const text = Array.from(args).map((a) => { try { return typeof a === 'string' ? a : (a instanceof Error ? a.name + ': ' + a.message : JSON.stringify(a)); } catch (e) { return String(a); } }).join(' ').slice(0, 500);
        return fetch('/__relay/log', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({level: level, text: text})}).then(() => true, () => false);
      };
      relay.log = function () { return logLine('info', arguments); };
      relay.log.debug = function () { return logLine('debug', arguments); };
      relay.log.info = function () { return logLine('info', arguments); };
      relay.log.warn = function () { return logLine('warn', arguments); };
      relay.log.error = function () { return logLine('error', arguments); };
      // relay.agent (docs/relay-agent-browser.md, "relay.agent"): the app calls its bot through Relay.
      class RelayAgentError extends Error {
        constructor(out) {
          super('relay.agent: ' + (out.detail || out.message || out.error || 'failed'));
          this.name = 'RelayAgentError';
          this.code = out.error || 'failed';
          this.detail = out;
          if (out.retry_after_ms !== undefined) this.retryAfterMs = out.retry_after_ms;
        }
      }
      const agentRequest = async (op, payload, opts) => {
        opts = opts || {};
        let r, out;
        try {
          r = await fetch('/__relay/agent', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(Object.assign({op: op}, payload)), signal: opts.signal});
        } catch (e) {
          if (e && e.name === 'AbortError') throw e;
          throw new RelayAgentError({error: 'bridge', detail: String(e && e.message || e)});
        }
        try { out = await r.json(); } catch (e) { throw new RelayAgentError({error: 'bridge', detail: 'no answer (' + r.status + ')'}); }
        if (!out.ok) throw new RelayAgentError(out);
        return opts.detail ? out : out.value;
      };
      const callOpts = (opts) => ({timeout: opts.timeout, maxAge: opts.maxAge, into: opts.into});
      relay.agent = {
        tools: (name, opts) => agentRequest('tools', {name: name ? String(name) : undefined}, opts),
        call: (name, args, opts) => { opts = opts || {}; return agentRequest('call', Object.assign({name: String(name), args: args || {}}, callOpts(opts)), opts); },
        ask: (text, opts) => { opts = opts || {}; return agentRequest('ask', Object.assign({text: String(text), data: opts.data === undefined ? null : opts.data, schema: opts.schema}, callOpts(opts)), opts); },
        tell: (event, data) => agentRequest('tell', {event: String(event), data: data === undefined ? null : data}),
        status: () => agentRequest('status', {})
      };
      // App tasks (docs/relay-widget-tasks.md): a button sends the bot on a job in its own topic.
      const taskEnded = (s) => s === 'done' || s === 'failed' || s === 'cancelled';
      const taskWatch = new Map();
      const task = (spec) => {
        const ua = navigator.userActivation;
        return agentRequest('task', {spec: spec || {}, tapped: ua ? !!(ua.isActive || ua.hasBeenActive) : true});
      };
      task.status = (id, opts) => { opts = opts || {}; return agentRequest('task_status', {id: String(id), since: opts.since, wait: opts.wait}, opts); };
      task.list = () => agentRequest('task_list', {});
      task.cancel = (id) => agentRequest('task_cancel', {id: String(id)});
      task.open = (id) => agentRequest('task_open', {id: String(id)});
      task.policy = () => agentRequest('task_policy', {});
      const taskFollow = async (id, w) => {
        let version = -1, failures = 0;
        while (w.update.size + w.done.size > 0) {
          let v;
          try {
            v = await task.status(id, version < 0 ? {} : {since: version, wait: 20});
            failures = 0;
          } catch (e) {
            // Errors that never clear (an unknown task, an older plugin, a bad id, a refusal): stop following.
            if (e && (e.code === 'not_found' || e.code === 'unsupported' || e.code === 'bad_args' || String(e.code).indexOf('http_4') === 0)) break;
            failures += 1;
            await new Promise((r) => setTimeout(r, Math.min(30000, 1500 * failures)));
            continue;
          }
          if (v.version === version) continue;
          version = v.version;
          for (const fn of Array.from(w.update)) { try { fn(v); } catch (e) { console.error(e); } }
          if (taskEnded(v.state)) {
            for (const fn of Array.from(w.done)) { try { fn(v); } catch (e) { console.error(e); } }
            break;
          }
        }
        taskWatch.delete(id);
      };
      const taskListen = (kind, id, fn) => {
        id = String(id);
        let w = taskWatch.get(id);
        const start = !w;
        if (!w) { w = {update: new Set(), done: new Set()}; taskWatch.set(id, w); }
        w[kind].add(fn);
        if (start) taskFollow(id, w);
        return () => { w[kind].delete(fn); };
      };
      task.onUpdate = (id, fn) => taskListen('update', id, fn);
      task.onDone = (id, fn) => taskListen('done', id, fn);
      relay.agent.task = task;
      window.RelayAgentError = RelayAgentError;
      // Relevance (design §3.6): the app's synced event log and state, read by its widgets' rules.
      const relevanceRequest = async (op, payload) => {
        const r = await fetch('/__relay/relevance', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(Object.assign({op: op}, payload || {}))});
        let out;
        try { out = await r.json(); } catch (e) { throw new Error('relay: no answer (' + r.status + ')'); }
        if (!out.ok) { const e = new Error('relay.' + op + ': ' + (out.message || out.error || 'failed')); e.code = out.error; throw e; }
        return out.value;
      };
      window.__relayRelevanceRequest = relevanceRequest;
      window.__relayStateListeners = window.__relayStateListeners || [];
      relay.event = (type, props) => relevanceRequest('event', {type: String(type), props: props === undefined ? null : props});
      relay.state = {
        get: (key) => relevanceRequest('state.get', {key: String(key)}),
        all: () => relevanceRequest('state.all', {}),
        set: async (key, value) => {
          await relevanceRequest('state.set', {key: String(key), value: value === undefined ? null : value});
          for (const fn of window.__relayStateListeners) { try { fn({key: String(key), value: value}); } catch (e) { console.error(e); } }
        },
        onChange: (fn) => { if (typeof fn === 'function') window.__relayStateListeners.push(fn); }
      };
      Object.defineProperty(window, 'relay', {value: relay, configurable: true, writable: true});
    })();
    """

    /// A widget page's additions at document start, after the bridge (docs/relay-agent-browser.md, "Widgets"):
    ///
    /// - `<html class="relay-widget relay-s|m|l">` (and `relay-interactive`), zero-specificity defaults (transparent
    ///   background, no margin, nothing scrolls or selects), Relay's theme as CSS variables (`--relay-text`,
    ///   `--relay-secondary`, `--relay-accent`, `--relay-good`, `--relay-warn`, `--relay-bad`);
    /// - `relay.widget = {id, size, interactive, opens, ready(), onRefresh(fn), onSize(fn), open(path)}` (`opens`
    ///   false: a widget-only app's widget or `"opens": false`, and `open` only warns in the console);
    /// - the ready gate: `relay.widget.ready()`, or else the load, `document.fonts.ready`, two frames and no `/__data`
    ///   or `/__relay/*` request (the native helpers; never `/__relay/agent`: an ask takes seconds) for 50 ms; at most
    ///   5 s (`timeout`). A `ready()` after an automatic one is reported again (the native side snapshots it anew).
    ///   Each report carries the layout (viewport, content size, backgrounds) for the agent's `overflow`;
    /// - `__relayWidgetSettled(maxMs)`: resolves `settled` after two frames in a row with no such request for 50 ms
    ///   and no CSS transition or finite animation running (an endless one never settles, so it is not counted), else
    ///   `timeout`;
    /// - `relay:data` listeners are counted, so the native side knows whether to send the event or reload;
    /// - an interactive widget: a click that the page handled (a control, `[data-relay-action]`, a default prevented)
    ///   stays in the widget, any other click opens the app (unless the widget opens nothing).
    static func widgetScript(spec: RelayWidgetSpec, size: RelayWidgetSize, theme: RelayWidgetTheme?) -> String {
        let config: [String: Any] = ["id": spec.id, "size": size.rawValue, "interactive": spec.interactive, "open": spec.open, "opens": spec.opensApp]
        let configJSON = (try? JSONSerialization.data(withJSONObject: config)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let themeJSON = theme?.cssJSON ?? "{}"
        let isDark = theme?.isDark ?? false
        return """
        (function () {
          if (window.__relayWidgetInstalled) return;
          window.__relayWidgetInstalled = true;
          const W = \(configJSON);
          const post = (m) => { try { window.webkit.messageHandlers.relayApp.postMessage(m); } catch (e) {} };
          const t0 = performance.now();
          const css = ':where(html.relay-widget), :where(html.relay-widget) body { background: transparent; margin: 0; overflow: hidden; -webkit-user-select: none; user-select: none; -webkit-touch-callout: none; -webkit-tap-highlight-color: transparent; -webkit-text-size-adjust: 100%; } :where(html.relay-widget) { color: var(--relay-text); color-scheme: light dark; } :where(html.relay-interactive) { cursor: pointer; }';
          const setTheme = (vars, dark) => {
            const root = document.documentElement;
            if (!root) return;
            for (const k in vars) root.style.setProperty(k, vars[k]);
            root.classList.toggle('relay-dark', !!dark);
          };
          window.__relayWidgetTheme = setTheme;
          const install = () => {
            const root = document.documentElement;
            root.classList.add('relay-widget', 'relay-' + W.size);
            if (W.interactive) root.classList.add('relay-interactive');
            const style = document.createElement('style');
            style.id = '__relay_widget_css';
            style.textContent = css;
            root.insertBefore(style, root.firstChild);
            // A widget is laid out at its tile's size: without a viewport tag WebKit would use 980 px and shrink it.
            // A page's own tag, parsed later, still wins.
            const viewport = document.createElement('meta');
            viewport.name = 'viewport';
            viewport.content = 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no';
            root.insertBefore(viewport, root.firstChild);
            setTheme(\(themeJSON), \(isDark));
          };
          if (document.documentElement) install(); else document.addEventListener('readystatechange', install, {once: true});
          window.__relayDataListeners = 0;
          window.__relayRefresh = [];
          const addListener = window.addEventListener;
          window.addEventListener = function (type) {
            if (type === 'relay:data') window.__relayDataListeners++;
            return addListener.apply(this, arguments);
          };
          let inflight = 0, quietSince = performance.now();
          const nativeFetch = window.fetch;
          window.fetch = function (input) {
            let u = null;
            try { u = new URL(input instanceof Request ? input.url : String(input), location.href); } catch (e) {}
            const tracked = u && u.host === location.host && u.protocol === location.protocol && (u.pathname.indexOf('/__data') === 0 || (u.pathname.indexOf('/__relay/') === 0 && u.pathname !== '/__relay/agent'));
            const p = nativeFetch.apply(this, arguments);
            if (tracked && u.pathname.indexOf('/__data') === 0) window.__relayReadData = true;
            if (tracked) {
              inflight++;
              const done = () => { inflight--; quietSince = performance.now(); };
              p.then(done, done);
            }
            return p;
          };
          const metrics = () => {
            const de = document.documentElement, b = document.body;
            const bg = (el) => { try { return el ? getComputedStyle(el).backgroundColor : ''; } catch (e) { return ''; } };
            return {w: window.innerWidth, h: window.innerHeight, sw: Math.max(de ? de.scrollWidth : 0, b ? b.scrollWidth : 0),
              sh: Math.max(de ? de.scrollHeight : 0, b ? b.scrollHeight : 0), bg: bg(b), htmlBg: bg(de)};
          };
          let reported = null;
          const report = (how) => {
            if (reported === 'signal' || (reported && how !== 'signal')) return;
            reported = how;
            post(Object.assign({type: 'widget-ready', how: how, ms: Math.round(performance.now() - t0)}, metrics()));
          };
          const frame = () => new Promise((r) => requestAnimationFrame(() => r()));
          window.addEventListener('load', async () => {
            try { await Promise.race([document.fonts.ready, new Promise((r) => setTimeout(r, 1500))]); } catch (e) {}
            await frame(); await frame();
            const check = () => {
              if (reported) return;
              if (inflight === 0 && performance.now() - quietSince >= 50) report('auto'); else setTimeout(check, 50);
            };
            check();
          });
          setTimeout(() => report('timeout'), 5000);
          // Settled: nothing more to draw for now. The native side waits for it before it takes the tile's snapshot
          // or shows the page in place of one, so neither catches a bar that is still growing or a "loading" state.
          const busy = () => {
            if (inflight > 0 || performance.now() - quietSince < 50) return true;
            try {
              return document.getAnimations().some((a) => {
                if (a.playState !== 'running') return false;
                const timing = a.effect && a.effect.getComputedTiming ? a.effect.getComputedTiming() : null;
                return !timing || isFinite(timing.endTime);
              });
            } catch (e) { return false; }
          };
          window.__relayWidgetSettled = (maxMs) => new Promise((resolve) => {
            const start = performance.now();
            let quietFrames = 0;
            const tick = () => {
              if (performance.now() - start >= maxMs) { resolve('timeout'); return; }
              quietFrames = busy() ? 0 : quietFrames + 1;
              if (quietFrames >= 2) { resolve('settled'); return; }
              requestAnimationFrame(tick);
            };
            requestAnimationFrame(tick);
            // Frames do not run while the page is out of the window.
            setTimeout(() => resolve('timeout'), maxMs + 300);
          });
          const relay = window.relay || {};
          const relevanceListeners = [];
          relay.widget = {
            id: W.id, size: W.size, interactive: !!W.interactive, opens: W.opens !== false,
            ready: () => { requestAnimationFrame(() => requestAnimationFrame(() => report('signal'))); },
            onRefresh: (fn) => { if (typeof fn === 'function') window.__relayRefresh.push(fn); },
            onSize: (fn) => { if (typeof fn === 'function') addListener.call(window, 'resize', () => fn({width: window.innerWidth, height: window.innerHeight, size: W.size})); },
            open: (path) => {
              if (W.opens === false) { console.warn('relay.widget.open: this widget does not open its app (relay.json "page": false or "opens": false)'); return; }
              post({type: 'widget-open', path: path == null ? W.open : String(path)});
            },
            // Relevance (design §3.6): this widget's verdict, its face, and the person's choices from inside it.
            relevance: null,
            onRelevance: (fn) => { if (typeof fn === 'function') { relevanceListeners.push(fn); if (relay.widget.relevance) { try { fn(relay.widget.relevance); } catch (e) { console.error(e); } } } },
            snooze: (what) => {
              const req = window.__relayRelevanceRequest;
              if (what instanceof Date) return req('snooze', {widget: W.id, until: what.getTime()});
              if (what && typeof what === 'object' && what.until != null) return req('snooze', {widget: W.id, until: Number(what.until instanceof Date ? what.until.getTime() : what.until)});
              return req('snooze', {widget: W.id, duration: Number(what)});
            },
            dismiss: () => window.__relayRelevanceRequest('dismiss', {widget: W.id}),
            done: (props) => window.__relayRelevanceRequest('done', {widget: W.id, props: props === undefined ? null : props}),
            // Live Hub cards (docs/relay-hub-live.md §2): the bound card's template fields, posted at once (no frame:
            // a background run has none); {at} is the value's own time (a cached value keeps its time).
            card: (fields, opts) => {
              let at = null;
              if (opts && opts.at != null) { const v = opts.at instanceof Date ? opts.at.getTime() : Number(opts.at); if (isFinite(v)) at = v; }
              let plain = null;
              try { plain = JSON.parse(JSON.stringify(fields)); } catch (e) {}
              post({type: 'widget-card', fields: plain, at: at});
            },
            needsPerson: (o) => {
              o = o || {};
              post({type: 'widget-needs-person', blocker: o.blocker == null ? null : String(o.blocker), url: o.url == null ? null : String(o.url)});
            }
          };
          window.__relayRelevance = (v) => {
            relay.widget.relevance = v;
            document.documentElement && v && v.face && document.documentElement.setAttribute('data-relay-face', v.face);
            for (const fn of relevanceListeners) { try { fn(v); } catch (e) { console.error(e); } }
          };
          if (W.interactive) {
            // iOS WebKit sends a tap's click only to an element that looks clickable (a click listener on it or an
            // ancestor element, or cursor: pointer); a listener on window does not count. Hence <html> and the CSS.
            const controls = 'a, button, input, select, textarea, label, summary, [data-relay-action], [role=button], [onclick], [contenteditable]';
            const onClick = (e) => {
              const t = e.target && e.target.closest ? e.target.closest(controls) : null;
              if (t || e.defaultPrevented) { post({type: 'widget-used'}); return; }
              // A widget that opens nothing: a tap beside its controls is just a tap.
              if (W.opens !== false) post({type: 'widget-tap'});
            };
            const attach = () => document.documentElement.addEventListener('click', onClick);
            if (document.documentElement) attach(); else document.addEventListener('readystatechange', attach, {once: true});
          }
        })();
        """
    }

    /// The body of an async function that clears the origin's storage.
    static let clearStorageBody = """
    const out = {};
    try { localStorage.clear(); out.localStorage = 'cleared'; } catch (e) { out.localStorage = String(e); }
    try { sessionStorage.clear(); out.sessionStorage = 'cleared'; } catch (e) { out.sessionStorage = String(e); }
    try {
      const dbs = indexedDB.databases ? await indexedDB.databases() : [];
      for (const d of dbs) {
        await new Promise((resolve) => { const q = indexedDB.deleteDatabase(d.name); q.onsuccess = q.onerror = q.onblocked = () => resolve(); });
      }
      out.indexedDB = dbs.length;
    } catch (e) { out.indexedDB = String(e); }
    try {
      const root = await navigator.storage.getDirectory();
      const names = [];
      for await (const [name] of root.entries()) names.push(name);
      for (const name of names) await root.removeEntry(name, {recursive: true});
      out.opfs = names.length;
    } catch (e) { out.opfs = String(e); }
    return out;
    """

    static var resetPage: String {
        return """
        <!doctype html><meta charset="utf-8"><title>reset</title><script>
        (async () => { \(clearStorageBody.replacingOccurrences(of: "return out;", with: "out.type = 'reset'; window.webkit.messageHandlers.relayApp.postMessage(out);")) })();
        </script>
        """
    }

    static let notCachedPage = """
    <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <style>body{font:17px -apple-system,system-ui;color:#888;display:flex;align-items:center;justify-content:center;height:90vh;text-align:center;padding:24px}</style>
    <p>This app has no version on this device yet.<br>It appears once Relay reaches the server.</p>
    """
}

extension RelayAppPage: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        self.loadStarted()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        self.loadFinished(failed: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.loadFinished(failed: error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.loadFinished(failed: error.localizedDescription)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.cancel)
            return
        }
        if case let .widget(spec, _) = self.purpose, scheme == RelayAppPage.scheme, navigationAction.targetFrame?.isMainFrame != false {
            // A widget only ever shows its entry: a link (or a form) to another page of the app opens the app there.
            let entryPath = "/" + spec.entry
            if url.host?.lowercased() == self.appId, url.path == entryPath || (url.path.isEmpty && entryPath == "/index.html") {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                var path = url.path.isEmpty ? "/" : url.path
                if let query = url.query {
                    path += "?" + query
                }
                if let fragment = url.fragment {
                    path += "#" + fragment
                }
                self.widgetAskedToOpen(path, how: "a link to")
            }
            return
        }
        if scheme == RelayAppPage.scheme || scheme == "about" || scheme == "blob" || scheme == "data" {
            decisionHandler(.allow)
            return
        }
        if navigationAction.targetFrame?.isMainFrame != false {
            // Links out of the app open in Relay's browser, or as `relay.openLink`'s marker says
            // (docs/relay-inline-widgets.md, "Links"); before, they left Relay for the system browser.
            decisionHandler(.cancel)
            self.leaveApp(url.absoluteString)
            return
        }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        self.appendConsole("error: the page's web content process ended; reloading")
        self.onProcessTerminated?()
        self.load()
    }
}

/// `relayapp://` requests, answered from the page's pinned snapshot (WebKit calls it on the main thread).
final class RelayAppSchemeHandler: NSObject, WKURLSchemeHandler {
    weak var page: RelayAppPage?
    /// The native helpers' requests in flight (`/__relay/fetch`, `/__relay/browse`): answered later; a task WebKit
    /// stopped (the page went away, the app aborted it) is cancelled and never answered (WebKit raises on that).
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    static let nativePaths: Set<String> = Set(["/__relay/fetch", "/__relay/browse", "/__relay/browse/close", "/__relay/log"]).union(RelayAppBackgroundTabs.paths)
    static let agentPath = "/__relay/agent"
    /// `relay.event`, `relay.state`, `relay.widget.relevance` (RelayAppsRelevance.bridge).
    static let relevancePath = "/__relay/relevance"
    /// `relay.agent` calls in flight (answered later; cancelled when WebKit stops them).
    private var agentRunning: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// `relay.location` / `navigator.geolocation` (RelayAppLocation): the OS prompt and the fix take their time.
    static let locationPath = "/__relay/location"
    private var locationRunning: [ObjectIdentifier: Task<Void, Never>] = [:]

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        MainActor.assumeIsolated {
            let request = urlSchemeTask.request
            guard let url = request.url else {
                urlSchemeTask.didFailWithError(URLError(.badURL))
                return
            }
            if let page = self.page, page.snapshotMode, url.host?.lowercased() == page.appId, RelayAppSchemeHandler.refusedInSnapshot(path: url.path, body: request.httpBody, allowsBrowse: page.snapshotAllowsBrowse, cardRun: page.cardRun != nil) {
                if let entry = RelayAppSchemeHandler.snapshotRefusalEntry(path: url.path, body: request.httpBody, origin: page.nativeOrigin) {
                    // In the app's activity log, as the skip it is (a refusal nobody saw read as a failed fetch).
                    page.manager?.native.activity.append(entry, app: page.appId)
                }
                RelayAppSchemeHandler.send(RelayAppSchemeHandler.snapshotRefusal(url.path), url: url, to: urlSchemeTask)
                return
            }
            if url.path == RelayAppSchemeHandler.relevancePath, let page = self.page, url.host?.lowercased() == page.appId {
                RelayAppSchemeHandler.send(page.respondRelevance(request), url: url, to: urlSchemeTask)
                return
            }
            if url.path == RelayAppSchemeHandler.locationPath, let page = self.page, url.host?.lowercased() == page.appId {
                // A page nobody sees (a snapshot, a Hub card's run) never shows the OS prompt.
                let key = ObjectIdentifier(urlSchemeTask)
                let mayAsk = !page.snapshotMode && page.cardRun == nil
                self.locationRunning[key] = Task { @MainActor [weak self] in
                    let response = await RelayAppLocation.shared.respond(request: request, mayAsk: mayAsk)
                    guard let self, self.locationRunning.removeValue(forKey: key) != nil else {
                        return
                    }
                    RelayAppSchemeHandler.send(response, url: url, to: urlSchemeTask)
                }
                return
            }
            if url.path == RelayAppSchemeHandler.agentPath, let page = self.page, url.host?.lowercased() == page.appId, let agent = page.agent {
                // relay.agent: kept apart from the native helpers (a widget's ready gate never waits for it).
                let key = ObjectIdentifier(urlSchemeTask)
                let appId = page.appId
                self.agentRunning[key] = Task { @MainActor [weak self] in
                    let response = await agent.respond(appId: appId, request: request)
                    guard let self, self.agentRunning.removeValue(forKey: key) != nil else {
                        return
                    }
                    RelayAppSchemeHandler.send(response, url: url, to: urlSchemeTask)
                }
                return
            }
            if RelayAppSchemeHandler.nativePaths.contains(url.path), let page = self.page, url.host?.lowercased() == page.appId, let native = page.native {
                let key = ObjectIdentifier(urlSchemeTask)
                let appId = page.appId
                let path = url.path
                let origin = page.nativeOrigin
                let run = page.cardRun
                let sent = run.map { $0.prepare(request, path: path) } ?? request
                self.running[key] = Task { @MainActor [weak self] in
                    let response = await native.respond(appId: appId, path: path, request: sent, origin: origin)
                    run?.answered(path: path, response: response)
                    guard let self, self.running.removeValue(forKey: key) != nil else {
                        return
                    }
                    RelayAppSchemeHandler.send(response, url: url, to: urlSchemeTask)
                }
                return
            }
            let response = self.page?.respond(to: request) ?? RelayAppPage.text(404, "not found")
            RelayAppSchemeHandler.send(response, url: url, to: urlSchemeTask)
        }
    }

    /// What a snapshot page may not do: `relay.browse` (a hidden tab, maybe a sign-in shown to the person) unless the
    /// bot asked for it (`browse: true`: then it runs, never shown to the person, `RelayAppNative.respond`), and
    /// `relay.agent` calls other than `status` and `tools` (`tell` wakes the bot, `call` and `ask` spend its tools and
    /// model). The body is read from `httpBody` only (reading a body stream here would leave the helper an empty one):
    /// a body WebKit sends as a stream is refused, which is the safe side. `cardRun`: a live Hub card's run (a snapshot
    /// page too), which may also run code in an open background tab (docs/relay-background-tabs.md §4).
    static func refusedInSnapshot(path: String, body: Data?, allowsBrowse: Bool = false, cardRun: Bool = false) -> Bool {
        if path == "/__relay/browse" || path == "/__relay/browse/close" {
            return !allowsBrowse
        }
        // Background tabs: a snapshot may read their status, never open, run code in, play or close one; a card run
        // may read and eval (so a kept-warm tab can feed a live card), never open, play or close one. The origin
        // policy (`RelayAppBackgroundTabs.allowed`) says the same for origin `card`.
        if path.hasPrefix(RelayAppBackgroundTabs.pathPrefix) {
            let op = String(path.dropFirst(RelayAppBackgroundTabs.pathPrefix.count))
            return !(op == "status" || (cardRun && op == "eval"))
        }
        guard path == RelayAppSchemeHandler.agentPath else {
            return false
        }
        let op = (body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["op"] as? String ?? ""
        // App tasks: a snapshot may read them, never start, cancel or open one.
        return !["status", "tools", "task_status", "task_list", "task_policy"].contains(op)
    }

    /// The activity-log line of a `relay.browse` a snapshot page did not run: kind `browse`, code `snapshot`, the URL
    /// it asked for. Other refusals (relay.agent, background tabs, closing a tab) are not logged.
    static func snapshotRefusalEntry(path: String, body: Data?, origin: String) -> RelayAppActivityLog.Entry? {
        guard path == "/__relay/browse" else {
            return nil
        }
        let descriptor = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        return RelayAppActivityLog.Entry(kind: "browse", origin: origin, url: descriptor["url"] as? String, code: "snapshot", message: "skip: snapshot (offscreen render): relay.browse does not run here, the live tile runs it")
    }

    static func snapshotRefusal(_ path: String) -> RelayAppPage.Response {
        let what = path == RelayAppSchemeHandler.agentPath ? "relay.agent" : (path.hasPrefix(RelayAppBackgroundTabs.pathPrefix) ? "relay.background" : "relay.browse")
        let object: [String: Any] = ["ok": false, "error": "snapshot", "message": "\(what) does not run in a snapshot (a bot's offscreen look at the app)", "detail": "\(what) does not run in a snapshot"]
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return RelayAppPage.Response(status: 200, headers: ["Content-Type": "application/json"], body: body)
    }

    static func send(_ response: RelayAppPage.Response, url: URL, to urlSchemeTask: any WKURLSchemeTask) {
        var headers = response.headers
        headers["Cache-Control"] = "no-store"
        headers["Content-Length"] = "\(response.body.count)"
        guard let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        urlSchemeTask.didReceive(http)
        urlSchemeTask.didReceive(response.body)
        urlSchemeTask.didFinish()
    }

    /// Native helper calls (`relay.fetch`, `relay.browse`) still running: a snapshot that lets them run waits for none.
    var nativeInFlight: Int {
        return self.running.count
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        MainActor.assumeIsolated {
            // Files are answered synchronously in start; a native helper's request or an agent call is cancelled.
            self.running.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
            self.agentRunning.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
            self.locationRunning.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
        }
    }
}

/// The `relayApp` script message handler; weak to the page (the content controller retains its handlers).
final class RelayAppMessageProxy: NSObject, WKScriptMessageHandler {
    weak var page: RelayAppPage?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            self.page?.handleMessage(message.body)
        }
    }
}

/// The web view of an app or a widget. Its safe area can be held: UIKit gives a view under a transformed ancestor
/// no safe area, so an app scaled for the morph would be told `env(safe-area-inset-top)` is 0 and lay itself out
/// again 62 pt higher in the first frame, and back when the transform is gone. While held, WebKit (which reads this
/// view's `safeAreaInsets`) keeps telling the page the insets of the view at full size.
final class RelayAppWebView: WKWebView {
    /// A bot's offscreen snapshot (docs/relay-widget-snapshot.md): never the first responder, so a page that focuses
    /// an input on load starts no input session and the person's keys stay where they are (as the agent's staged
    /// browser page, docs/relay-agent-offscreen.md, "Focus").
    var refusesFirstResponder = false

    override var canBecomeFirstResponder: Bool {
        return self.refusesFirstResponder ? false : super.canBecomeFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        return self.refusesFirstResponder ? false : super.becomeFirstResponder()
    }

    var heldSafeAreaInsets: UIEdgeInsets? {
        didSet {
            if self.heldSafeAreaInsets != oldValue {
                // WebKit sends the page its insets when they change.
                self.safeAreaInsetsDidChange()
            }
        }
    }

    override var safeAreaInsets: UIEdgeInsets {
        return self.heldSafeAreaInsets ?? super.safeAreaInsets
    }
}
