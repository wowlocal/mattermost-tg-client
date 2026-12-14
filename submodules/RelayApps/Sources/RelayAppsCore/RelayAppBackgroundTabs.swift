import Foundation
import UIKit
import WebKit

/// What Relay gives the background tabs for audio (Relay's adapter: `ManagedAudioSession` and the call state;
/// docs/relay-background-tabs.md, "Audio").
@MainActor
public protocol RelayBackgroundAudioHosting: AnyObject {
    /// Keeps Relay running while an audio tab plays (a mixable session and a silent player), so a gap between tracks
    /// does not let iOS suspend it. Never interrupts the page's own audio (WebKit plays it on a session of its own).
    func setKeepAlive(_ on: Bool)
    /// Relay's own audio a page must not play over: a call or a recording.
    var relayAudioBusy: Bool { get }
}

/// An app's background tabs (`relay.background`, docs/relay-background-tabs.md): hidden pages owned by the app, not by
/// one of its screens, addressed by a name. They outlive the app's page, card, tiles and the Apps tab, and live until
/// the app closes them, the person stops them (the indicator, the app's menus), 30 minutes without a call while not
/// playing (unless `keepalive`), a memory warning (idle, not playing), the app's deletion, a head that drops a
/// capability they use, the account leaving, or Relay's end. A pool of their own: `relay.browse`'s eviction, its
/// 5-minute sweep and the app's last screen never close one.
///
/// Capabilities (`relay.json` `"background"`): `audio` (the page may play, also with Relay in the background: WebKit
/// keeps audio-only media playing with the audio background mode, Relay keeps itself running between tracks) and
/// `keepalive` (never idle-closed; Android also keeps it running in the background). A tab without `audio` is silent:
/// its media playback is suspended and Web Audio refused, so a call (a user gesture on iOS) cannot start sound the
/// person cannot see.
@MainActor
public final class RelayAppBackgroundTabs {
    nonisolated static let pathPrefix = "/__relay/background/"
    nonisolated static let ops = ["open", "eval", "media", "status", "close"]
    nonisolated static var paths: Set<String> {
        return Set(RelayAppBackgroundTabs.ops.map { RelayAppBackgroundTabs.pathPrefix + $0 })
    }
    public nonisolated static let maxPerApp = 2
    public nonisolated static let maxTotal = 4
    /// A tab that is not playing and that nobody called for this long is closed (unless `keepalive`).
    public static var idleLimit: TimeInterval = 1800.0
    /// The keep-alive stays this long after the last playing tab paused (a short pause, the next track).
    nonisolated static let keepAliveTail: TimeInterval = 30.0
    nonisolated static let mediaActions: Set<String> = ["play", "pause", "toggle", "next", "previous", "seek"]
    nonisolated static let maxMessageBytes = 64 * 1024

    @MainActor
    public final class Tab {
        public let appId: String
        public let name: String
        public internal(set) var label: String
        public internal(set) var capabilities: Set<String>
        let page: RelayAppHiddenPage
        let handlers: RelayBackgroundTabHandlers
        public internal(set) var state: String = "loading"
        public let since: Date
        public internal(set) var lastUsed: Date
        var busy = false
        public internal(set) var playing = false
        var lastPlaying: Date?
        /// The page's own description of what plays (Media Session, the element): display only.
        public internal(set) var media: [String: Any] = [:]
        var lastMessage: Any?
        var messageTimes: [Date] = []
        var pendingMessage: Any?
        var suspendedForRelayAudio = false
        var closed = false

        init(appId: String, name: String, label: String, capabilities: Set<String>, page: RelayAppHiddenPage, handlers: RelayBackgroundTabHandlers, now: Date) {
            self.appId = appId
            self.name = name
            self.label = label
            self.capabilities = capabilities
            self.page = page
            self.handlers = handlers
            self.since = now
            self.lastUsed = now
        }

        public var isAudio: Bool {
            return self.capabilities.contains("audio")
        }

        public var keepsAlive: Bool {
            return self.capabilities.contains("keepalive")
        }

        public var url: String {
            return self.page.webView.url?.absoluteString ?? self.page.loadedURL?.absoluteString ?? ""
        }

        public var title: String {
            return self.page.webView.title ?? ""
        }

        public var host: String {
            return self.page.webView.url?.host ?? self.page.loadedURL?.host ?? ""
        }

        /// The tab's web view (the tab overview's picture of it: docs/relay-browser-v2.md, 3.1).
        public var webView: WKWebView {
            return self.page.webView
        }

        /// The media's title for the indicator: "Song — Artist", else the page's title.
        public var mediaLine: String {
            let title = (self.media["title"] as? String) ?? ""
            let artist = (self.media["artist"] as? String) ?? ""
            if !title.isEmpty {
                return artist.isEmpty ? title : "\(title) — \(artist)"
            }
            return ""
        }
    }

    weak var native: RelayAppNative?
    public weak var audioHost: RelayBackgroundAudioHosting? {
        didSet {
            self.keepAliveOn = false
            self.updateKeepAlive()
        }
    }
    /// The capabilities the app's head declares (the manager sets it); nil while the head is not on the device.
    var declared: @MainActor (String) -> Set<String>? = { _ in [] }
    /// Sends a `relay:background` event to the app's open surfaces (the manager sets it).
    var dispatch: @MainActor (String, [String: Any]) -> Void = { _, _ in }
    /// The app's name, emoji and colour for the indicator (the manager sets it).
    public var appInfo: @MainActor (String) -> (name: String, icon: String, color: String) = { ($0, "", "") }
    public private(set) var tabs: [Tab] = []
    private var observers: [Int: @MainActor () -> Void] = [:]
    private var nextObserver = 0
    private var timer: Foundation.Timer?
    private var keepAliveOn = false
    private var ticks = 0
    /// Recent events (DEBUG state).
    private(set) var log: [String] = []

    init() {
    }

    // MARK: Observers (the indicator, the menus)

    public func addObserver(_ fn: @escaping @MainActor () -> Void) -> Int {
        self.nextObserver += 1
        self.observers[self.nextObserver] = fn
        return self.nextObserver
    }

    public func removeObserver(_ token: Int) {
        self.observers[token] = nil
    }

    private func changed() {
        for fn in self.observers.values {
            fn()
        }
    }

    public func tabs(appId: String) -> [Tab] {
        return self.tabs.filter { $0.appId == appId }
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 60 {
            self.log.removeFirst(self.log.count - 60)
        }
    }

    // MARK: Policy (pure, tested in RelayAppsCoreTests)

    /// What a surface may call: a snapshot only reads; another origin that is not the app's own page or widget (a
    /// live Hub card's run) reads and runs code in an open tab; the app's page and widgets do everything.
    nonisolated static func allowed(op: String, origin: String) -> Bool {
        switch origin {
        case "app", "widget":
            return true
        case "snapshot":
            return op == "status"
        default:
            return op == "status" || op == "eval"
        }
    }

    /// Whether an eval that got no answer closes the tab as crashed: not from a live Hub card's run (origin `card`,
    /// `card-tap`), whose timeout is cut to the run's budget and may end before a suspended tab wakes.
    nonisolated static func closesOnFrozenEval(origin: String) -> Bool {
        return origin != "card" && origin != "card-tap"
    }

    /// Why a new tab cannot be made: 2 per app, 4 in all (the tab it replaces does not count).
    nonisolated static func limitProblem(appId: String, alive: [String]) -> String? {
        if alive.filter({ $0 == appId }).count >= RelayAppBackgroundTabs.maxPerApp {
            return "an app has at most \(RelayAppBackgroundTabs.maxPerApp) background tabs: close one first"
        }
        if alive.count >= RelayAppBackgroundTabs.maxTotal {
            return "Relay keeps at most \(RelayAppBackgroundTabs.maxTotal) background tabs in all: close one first"
        }
        return nil
    }

    /// An open that makes an audio tab needs the person's tap in the calling page; reattaching needs none.
    nonisolated static func needsTap(creating: Bool, audio: Bool, tapped: Bool?) -> Bool {
        return creating && audio && tapped == false
    }

    nonisolated static func idleExpired(lastUsed: Date, now: Date, playing: Bool, keepalive: Bool, busy: Bool, limit: TimeInterval) -> Bool {
        return !playing && !keepalive && !busy && now.timeIntervalSince(lastUsed) > limit
    }

    /// Whether Relay keeps itself running: a tab plays, or one played within the tail.
    nonisolated static func keepAliveWanted(now: Date, audioTabs: [(playing: Bool, lastPlaying: Date?)]) -> Bool {
        for tab in audioTabs {
            if tab.playing {
                return true
            }
            if let last = tab.lastPlaying, now.timeIntervalSince(last) < RelayAppBackgroundTabs.keepAliveTail {
                return true
            }
        }
        return false
    }

    /// Capabilities asked for: known names only.
    nonisolated static func parseCapabilities(_ raw: Any?) -> (Set<String>, String?) {
        guard let raw, !(raw is NSNull) else {
            return ([], nil)
        }
        guard let list = raw as? [Any] else {
            return ([], "capabilities is a list: ['audio'], ['keepalive'] or []")
        }
        var result = Set<String>()
        for item in list {
            guard let name = item as? String, RelayAppManifest.backgroundCapabilities.contains(name) else {
                return ([], "unknown capability \(item): audio, keepalive")
            }
            result.insert(name)
        }
        return (result, nil)
    }

    nonisolated static func validName(_ raw: Any?) -> String? {
        guard let name = raw as? String else {
            return nil
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1 ... 64).contains(trimmed.count) ? trimmed : nil
    }

    /// The state word from WebKit's media state (`WKMediaPlaybackState` raw values: none 0, playing 1, paused 2,
    /// suspended 3) and what the tab was.
    nonisolated static func state(mediaState: Int, previous: String) -> String {
        switch mediaState {
        case 1:
            return "playing"
        case 2, 3:
            return "paused"
        default:
            return previous == "playing" || previous == "paused" ? "ready" : (previous == "loading" ? "loading" : "ready")
        }
    }

    // MARK: Status

    func status(_ tab: Tab) -> [String: Any] {
        var object: [String: Any] = [
            "name": tab.name,
            "app": tab.appId,
            "url": tab.url,
            "title": tab.title,
            "label": tab.label,
            "capabilities": tab.capabilities.sorted(),
            "state": tab.closed ? "closed" : tab.state,
            "since": Int64(tab.since.timeIntervalSince1970 * 1000.0),
            "last_used": Int64(tab.lastUsed.timeIntervalSince1970 * 1000.0),
            "session": tab.page.session.rawValue
        ]
        if tab.isAudio {
            var media = tab.media
            media["playing"] = tab.playing
            object["media"] = media
        }
        if let message = tab.lastMessage {
            object["last_message"] = message
        }
        return object
    }

    // MARK: Routing

    /// Answers `POST /__relay/background/<op>` of app `appId`.
    func respond(appId: String, op: String, body: Data?, origin: String) async -> RelayAppPage.Response {
        let descriptor = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        guard RelayAppBackgroundTabs.ops.contains(op) else {
            return RelayAppNative.failure(404, "bad_args", "unknown relay.background call \(op)")
        }
        guard RelayAppBackgroundTabs.allowed(op: op, origin: origin) else {
            return RelayAppNative.failure(200, "snapshot", "relay.background.\(op) does not run here (\(origin)): only status\(origin == "snapshot" ? "" : " and eval")")
        }
        switch op {
        case "open":
            return await self.open(appId: appId, descriptor: descriptor, origin: origin)
        case "eval":
            return await self.eval(appId: appId, descriptor: descriptor, origin: origin)
        case "media":
            return await self.media(appId: appId, descriptor: descriptor, origin: origin)
        case "status":
            if let name = RelayAppBackgroundTabs.validName(descriptor["name"]) {
                let tab = self.tabs.first { $0.appId == appId && $0.name == name }
                // Reading a tab is using it (a page or a live Hub card that follows it keeps it from the idle rule).
                tab?.lastUsed = Date()
                return RelayAppNative.json(200, ["ok": true, "tab": tab.map { self.status($0) } ?? NSNull()])
            }
            return RelayAppNative.json(200, ["ok": true, "tabs": self.tabs(appId: appId).map { self.status($0) }])
        default:
            let name = RelayAppBackgroundTabs.validName(descriptor["name"])
            let closing = self.tabs.filter { $0.appId == appId && (name == nil || $0.name == name) }
            for tab in closing {
                self.close(tab, reason: "app", origin: origin)
            }
            return RelayAppNative.json(200, ["ok": true, "closed": closing.count])
        }
    }

    private func logEntry(_ tab: Tab?, appId: String, op: String, origin: String, code: String, message: String? = nil, ms: Int? = nil) {
        var url: String?
        if let tab, let parsed = URL(string: tab.url), var components = URLComponents(url: parsed, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            url = components.string
        }
        let text = tab.map { "\(op) \($0.name)" } ?? op
        self.native?.activity.append(RelayAppActivityLog.Entry(kind: "background", origin: origin, url: url, code: code, ms: ms, title: tab?.title, message: message, text: text), app: appId)
        self.note("\(appId)/\(tab?.name ?? "-") \(op) → \(code)\(message.map { ": \($0)" } ?? "")")
    }

    // MARK: open

    private func open(appId: String, descriptor: [String: Any], origin: String) async -> RelayAppPage.Response {
        guard let name = RelayAppBackgroundTabs.validName(descriptor["name"]) else {
            return RelayAppNative.failure(400, "bad_args", "relay.background.open needs a name (1 to 64 characters)")
        }
        let (capabilities, capabilityProblem) = RelayAppBackgroundTabs.parseCapabilities(descriptor["capabilities"])
        if let capabilityProblem {
            return RelayAppNative.failure(400, "bad_args", "relay.background.open: \(capabilityProblem)")
        }
        let declared = self.declared(appId) ?? []
        let missing = capabilities.subtracting(declared)
        if !missing.isEmpty {
            self.logEntry(nil, appId: appId, op: "open", origin: origin, code: "not_declared")
            return RelayAppNative.failure(200, "not_declared", "relay.json does not declare \(missing.sorted().joined(separator: ", ")): add \"background\": [\(capabilities.sorted().map { "\"\($0)\"" }.joined(separator: ", "))] and push a new version")
        }
        var browseDescriptor = descriptor
        browseDescriptor["keep"] = name
        if (browseDescriptor["fn"] as? String)?.isEmpty ?? true {
            browseDescriptor["fn"] = "() => null"
        }
        let request: RelayAppNative.BrowseRequest
        switch RelayAppNative.parseBrowse(browseDescriptor) {
        case let .success(value):
            request = value
        case let .failure(response):
            return response
        }
        var existing = self.tabs.first { $0.appId == appId && $0.name == name }
        // A tab that must become audible, or another session, needs a fresh web view (its configuration is fixed):
        // checked first, and the working tab is closed only once the new one is about to be made.
        let replaced = existing.flatMap { tab -> Tab? in
            return (capabilities.contains("audio") && !tab.isAudio) || tab.page.session != request.session || tab.page.crashed || tab.page.isBroken ? tab : nil
        }
        if replaced != nil {
            existing = nil
        }
        let tab: Tab
        let created: Bool
        var browseRequest = request
        if let existing {
            tab = existing
            created = false
            tab.capabilities.formUnion(capabilities)
        } else {
            if RelayAppBackgroundTabs.needsTap(creating: true, audio: capabilities.contains("audio"), tapped: descriptor["tapped"] as? Bool) {
                self.logEntry(nil, appId: appId, op: "open", origin: origin, code: "needs_tap")
                return RelayAppNative.failure(200, "needs_tap", "relay.background.open with audio starts only after the person tapped the page: call it in the button's click handler")
            }
            if let problem = RelayAppBackgroundTabs.limitProblem(appId: appId, alive: self.tabs.filter { $0 !== replaced }.map { $0.appId }) {
                self.logEntry(nil, appId: appId, op: "open", origin: origin, code: "limit", message: problem)
                return RelayAppNative.failure(200, "limit", problem)
            }
            guard let url = request.url ?? replaced?.page.loadedURL else {
                return RelayAppNative.failure(400, "bad_args", "no background tab \"\(name)\" is open: relay.background.open needs a url to make one")
            }
            guard let environment = self.native?.environment else {
                return RelayAppNative.failure(200, "load_failed", "Relay has no window for a background tab")
            }
            if let replaced {
                self.close(replaced, reason: "app", origin: origin)
            }
            // A replaced tab with no url given loads the address the old one was on.
            browseRequest.url = url
            let store = request.session == .isolated ? WKWebsiteDataStore.nonPersistent() : environment.dataStore(url)
            let handlers = RelayBackgroundTabHandlers()
            let audio = capabilities.contains("audio")
            let page = RelayAppHiddenPage(appId: appId, key: "background:\(name)", session: request.session, dataStore: store, applicationName: environment.applicationNameForUserAgent, host: environment.hostView(), configure: { configuration in
                RelayAppBackgroundTabs.configure(configuration, audio: audio, handlers: handlers)
            })
            tab = Tab(appId: appId, name: name, label: "", capabilities: capabilities, page: page, handlers: handlers, now: Date())
            handlers.onMedia = { [weak self, weak tab] body in
                guard let self, let tab else { return }
                self.mediaPosted(tab, body)
            }
            handlers.onMessage = { [weak self, weak tab] body in
                guard let self, let tab else { return }
                self.messagePosted(tab, body)
            }
            if !audio {
                RelayAppBackgroundTabs.silence(page.webView)
            }
            created = true
            self.tabs.append(tab)
            self.scheduleTimer()
        }
        if let label = descriptor["label"] as? String, !label.trimmingCharacters(in: .whitespaces).isEmpty {
            tab.label = String(label.prefix(60))
        } else if tab.label.isEmpty {
            tab.label = request.url?.host ?? tab.host
        }
        if created {
            self.emit(tab, kind: "state")
        }
        while tab.busy {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled || tab.closed {
                return RelayAppNative.failure(499, "cancelled", "the app stopped waiting")
            }
        }
        tab.busy = true
        let started = Date()
        // Its own task: the calling page may go (the person closes the card right after the tap) and its request be
        // cancelled; the tab still loads, waits for the person if needed, and runs fn.
        let work = Task { @MainActor [weak self] () -> RelayAppPage.Response in
            guard let native = self?.native else {
                return RelayAppNative.failure(200, "load_failed", "Relay has no native helpers")
            }
            return await native.browse(on: tab.page, appId: appId, request: browseRequest, started: started, trace: RelayAppNative.BrowseTrace())
        }
        let response = await work.value
        tab.busy = false
        tab.lastUsed = Date()
        let meta = (try? JSONSerialization.jsonObject(with: RelayAppNative.metaPrefix(response.body))) as? [String: Any] ?? [:]
        let ok = meta["ok"] as? Bool ?? false
        let ms = Int(Date().timeIntervalSince(started) * 1000.0)
        guard ok else {
            let code = meta["error"] as? String ?? "failed"
            self.logEntry(tab, appId: appId, op: "open", origin: origin, code: code, message: meta["message"] as? String, ms: ms)
            if tab.page.crashed || tab.page.isBroken || (created && code != "needs_person") {
                self.close(tab, reason: tab.page.crashed ? "crashed" : "app", origin: origin, log: false)
            } else if code == "needs_person" {
                // Kept: the indicator says "Needs you" and Show Page lets the person sign in; the next open goes on.
                tab.state = "needs_person"
                self.emit(tab, kind: "state")
            }
            return response
        }
        if !tab.isAudio {
            RelayAppBackgroundTabs.silence(tab.page.webView)
        }
        if tab.state == "loading" || tab.state == "needs_person" {
            tab.state = "ready"
        }
        self.logEntry(tab, appId: appId, op: "open", origin: origin, code: "ok", ms: ms)
        self.emit(tab, kind: "state")
        self.pollMedia(tab)
        var answer: [String: Any] = ["ok": true, "tab": self.status(tab), "created": created]
        for key in ["url", "title", "status", "ms", "person", "load_timed_out"] {
            if let value = meta[key] {
                answer[key] = value
            }
        }
        return RelayAppBackgroundTabs.answer(answer, value: RelayAppBackgroundTabs.value(of: response.body))
    }

    // MARK: eval

    private func eval(appId: String, descriptor: [String: Any], origin: String) async -> RelayAppPage.Response {
        guard let name = RelayAppBackgroundTabs.validName(descriptor["name"]), let tab = self.tabs.first(where: { $0.appId == appId && $0.name == name }) else {
            return RelayAppNative.failure(200, "no_tab", "no background tab \"\(descriptor["name"] as? String ?? "")\" is open: relay.background.open makes one")
        }
        guard let source = descriptor["fn"] as? String, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return RelayAppNative.failure(400, "bad_args", "relay.background.eval needs fn: a function or its source")
        }
        let timeout = max(1.0, min(300.0, ((descriptor["timeout"] as? NSNumber)?.doubleValue ?? 30000.0) / 1000.0))
        let world: WKContentWorld = (descriptor["world"] as? String) == "isolated" ? RelayAppHiddenPage.isolatedWorld : .page
        let deadline = Date().addingTimeInterval(timeout)
        while tab.busy {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled || tab.closed {
                return RelayAppNative.failure(499, "cancelled", "the app stopped waiting")
            }
            if Date() >= deadline {
                return RelayAppNative.failure(200, "timeout", "the background tab stayed busy with another call")
            }
        }
        tab.busy = true
        let started = Date()
        let outcome = await tab.page.run(source, args: (descriptor["args"] as? [Any]) ?? [], world: world, timeout: max(0.5, deadline.timeIntervalSinceNow))
        tab.busy = false
        tab.lastUsed = Date()
        let ms = Int(Date().timeIntervalSince(started) * 1000.0)
        if !tab.isAudio {
            RelayAppBackgroundTabs.silence(tab.page.webView)
        }
        switch outcome {
        case let .value(json):
            self.logEntry(tab, appId: appId, op: "eval", origin: origin, code: "ok", ms: ms)
            self.pollMedia(tab)
            return RelayAppBackgroundTabs.answer(["ok": true, "ms": ms], value: Data(json.utf8))
        case let .failed(code, message, stack):
            self.logEntry(tab, appId: appId, op: "eval", origin: origin, code: code, message: message, ms: ms)
            if tab.page.crashed {
                self.close(tab, reason: "crashed", origin: origin, log: false)
                return RelayAppNative.failure(200, "page_crashed", "the background tab's web content process ended; open it again")
            }
            return RelayAppNative.failure(200, code, message, extra: stack.isEmpty ? [:] : ["stack": stack])
        case .frozen:
            guard RelayAppBackgroundTabs.closesOnFrozenEval(origin: origin) else {
                // A live Hub card's run, its timeout cut to what is left of the run (in background refresh the tab's
                // process may still be waking): the person's tab stays; the app's own next eval decides.
                self.logEntry(tab, appId: appId, op: "eval", origin: origin, code: "timeout", message: "the tab did not answer within the card run; kept open", ms: ms)
                return RelayAppNative.failure(200, "timeout", "fn did not finish within the card run; the background tab stays open")
            }
            self.logEntry(tab, appId: appId, op: "eval", origin: origin, code: "timeout", message: "the page's JavaScript stopped answering", ms: ms)
            self.close(tab, reason: "crashed", origin: origin, log: false)
            return RelayAppNative.failure(200, "timeout", "fn did not finish and the page's JavaScript stopped answering; the background tab was closed")
        }
    }

    // MARK: media

    private func media(appId: String, descriptor: [String: Any], origin: String) async -> RelayAppPage.Response {
        guard let name = RelayAppBackgroundTabs.validName(descriptor["name"]), let tab = self.tabs.first(where: { $0.appId == appId && $0.name == name }) else {
            return RelayAppNative.failure(200, "no_tab", "no background tab \"\(descriptor["name"] as? String ?? "")\" is open")
        }
        guard let action = descriptor["action"] as? String, RelayAppBackgroundTabs.mediaActions.contains(action) else {
            return RelayAppNative.failure(400, "bad_args", "relay.background.media: action is play, pause, toggle, next, previous or seek")
        }
        guard tab.isAudio else {
            return RelayAppNative.failure(200, "not_declared", "\"\(name)\" is not an audio tab: open it with capabilities: ['audio']")
        }
        let outcome = await self.perform(action, value: descriptor["value"], on: tab)
        tab.lastUsed = Date()
        self.logEntry(tab, appId: appId, op: "media", origin: origin, code: outcome == nil ? "failed" : "ok", message: outcome == nil ? "the page did not answer" : "\(action) via \(outcome ?? "")")
        try? await Task.sleep(nanoseconds: 300_000_000)
        self.pollMedia(tab)
        try? await Task.sleep(nanoseconds: 150_000_000)
        if outcome == nil {
            return RelayAppNative.json(200, ["ok": false, "error": "no_answer", "message": "the page did not answer the media action", "tab": self.status(tab)])
        }
        return RelayAppNative.json(200, ["ok": true, "via": outcome ?? NSNull(), "tab": self.status(tab)])
    }

    /// Runs a media action in the tab (the page's Media Session handler, else its element); playing one pauses the
    /// others. Nil when the page did not answer.
    @discardableResult
    public func perform(_ action: String, value: Any? = nil, on tab: Tab) async -> String? {
        if action == "play" || (action == "toggle" && !tab.playing) {
            for other in self.tabs where other !== tab && other.isAudio && other.playing {
                _ = await other.page.evaluate("return await (window.__relayMediaAction ? window.__relayMediaAction('pause') : 'none');", world: .page, timeout: 2.0)
            }
        }
        let resolved = action == "toggle" ? (tab.playing ? "pause" : "play") : action
        let argument: Any = (value as? NSNumber) ?? NSNull()
        let result = await tab.page.evaluate("return await (window.__relayMediaAction ? window.__relayMediaAction(__relayAction, __relayValue) : 'none');", arguments: ["__relayAction": resolved, "__relayValue": argument], world: .page, timeout: 3.0)
        return result as? String
    }

    // MARK: Closing

    /// The person's Stop (the indicator, the app's menus).
    public func stop(_ tab: Tab) {
        self.close(tab, reason: "person", origin: "person")
    }

    public func stopAll() {
        for tab in self.tabs {
            self.close(tab, reason: "person", origin: "person")
        }
    }

    /// Closes every tab of `appId` (deleted, `removed`), or of every app (`account`).
    public func closeApp(_ appId: String?, reason: String) {
        for tab in self.tabs where appId == nil || tab.appId == appId {
            self.close(tab, reason: reason, origin: "relay")
        }
    }

    func close(_ tab: Tab, reason: String, origin: String, log: Bool = true) {
        guard !tab.closed else {
            return
        }
        tab.closed = true
        tab.playing = false
        if log {
            self.logEntry(tab, appId: tab.appId, op: "close", origin: origin, code: reason)
        } else {
            self.note("\(tab.appId)/\(tab.name) closed: \(reason)")
        }
        let webView = tab.page.webView
        if #available(iOS 15.0, *) {
            // Silent at once (removing the web view stops it only when WebKit tears the page down).
            webView.pauseAllMediaPlayback(completionHandler: nil)
            webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: RelayBackgroundTabHandlers.mediaName, contentWorld: .page)
        controller.removeScriptMessageHandler(forName: RelayBackgroundTabHandlers.messageName, contentWorld: RelayAppHiddenPage.isolatedWorld)
        tab.page.close()
        self.tabs.removeAll { $0 === tab }
        self.emit(tab, kind: "closed", reason: reason)
        self.updateKeepAlive()
        if self.tabs.isEmpty {
            self.timer?.invalidate()
            self.timer = nil
        }
    }

    /// A memory warning: tabs that do not play and were not used for a minute go (never a playing one).
    func memoryWarning() {
        let now = Date()
        for tab in self.tabs where !tab.playing && !tab.busy && !tab.keepsAlive && now.timeIntervalSince(tab.lastUsed) > 60.0 {
            self.close(tab, reason: "memory", origin: "relay")
        }
    }

    /// The app's head changed: tabs whose capabilities it no longer declares go.
    func headChanged(_ appId: String) {
        guard let declared = self.declared(appId) else {
            return
        }
        for tab in self.tabs(appId: appId) where !tab.capabilities.isSubset(of: declared) {
            if tab.capabilities.subtracting(declared) == ["keepalive"] {
                // Only keepalive went: the tab stays, under the idle rule again.
                tab.capabilities.remove("keepalive")
                self.note("\(appId)/\(tab.name) lost keepalive")
                self.emit(tab, kind: "state")
            } else {
                self.close(tab, reason: "capability", origin: "relay")
            }
        }
    }

    // MARK: Events

    private func emit(_ tab: Tab, kind: String, reason: String? = nil, data: Any? = nil) {
        var detail: [String: Any] = ["name": tab.name, "kind": kind, "status": self.status(tab)]
        if let reason {
            detail["reason"] = reason
        }
        if let data {
            detail["data"] = data
        }
        self.dispatch(tab.appId, detail)
        self.changed()
    }

    private func mediaPosted(_ tab: Tab, _ body: Any) {
        guard !tab.closed, let object = body as? [String: Any] else {
            return
        }
        var media: [String: Any] = [:]
        for key in ["title", "artist", "album", "artwork", "playbackState"] {
            if let text = object[key] as? String {
                media[key] = String(text.prefix(key == "artwork" ? 2000 : 300))
            }
        }
        for key in ["position", "duration"] {
            if let number = object[key] as? NSNumber, number.doubleValue.isFinite {
                media[key] = number.doubleValue
            }
        }
        if let actions = object["actions"] as? [String] {
            media["actions"] = Array(actions.prefix(12))
        }
        if let running = object["audioContext"] as? Bool {
            media["audio_context"] = running
        }
        let titleChanged = (media["title"] as? String) != (tab.media["title"] as? String) || (media["artist"] as? String) != (tab.media["artist"] as? String)
        tab.media = media
        if titleChanged {
            self.emit(tab, kind: "media")
        }
        // The page's word is a hint; WebKit's own state (the poll) is the truth.
        self.pollMedia(tab)
    }

    private func messagePosted(_ tab: Tab, _ body: Any) {
        guard !tab.closed, let text = body as? String, text.utf8.count <= RelayAppBackgroundTabs.maxMessageBytes else {
            return
        }
        guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else {
            return
        }
        let now = Date()
        tab.lastUsed = now
        tab.messageTimes = tab.messageTimes.filter { now.timeIntervalSince($0) < 1.0 }
        guard tab.messageTimes.count < 4 else {
            // Over 4 a second: the newest waits and goes out when the second is over (a burst ends on its last value).
            let first = tab.pendingMessage == nil
            tab.pendingMessage = value
            if first, let oldest = tab.messageTimes.first {
                let delay = max(0.05, 1.0 - now.timeIntervalSince(oldest))
                Task { @MainActor [weak self, weak tab] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard let self, let tab, !tab.closed, let pending = tab.pendingMessage else { return }
                    tab.pendingMessage = nil
                    tab.messageTimes.append(Date())
                    tab.lastMessage = pending
                    self.emit(tab, kind: "message", data: pending)
                }
            }
            return
        }
        tab.messageTimes.append(now)
        tab.pendingMessage = nil
        tab.lastMessage = value
        self.emit(tab, kind: "message", data: value)
    }

    // MARK: The clock: media state, guards, keep-alive, idle

    private func scheduleTimer() {
        guard self.timer == nil else {
            return
        }
        self.timer = Foundation.Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
    }

    public func tick() {
        self.ticks += 1
        let now = Date()
        let busy = self.audioHost?.relayAudioBusy ?? false
        for tab in self.tabs {
            if tab.page.crashed {
                self.close(tab, reason: "crashed", origin: "relay")
                continue
            }
            if RelayAppBackgroundTabs.idleExpired(lastUsed: tab.lastUsed, now: now, playing: tab.playing, keepalive: tab.keepsAlive, busy: tab.busy, limit: RelayAppBackgroundTabs.idleLimit) {
                self.close(tab, reason: "idle", origin: "relay")
                continue
            }
            if tab.isAudio {
                // A call or a recording: the page must not play over it (an auto-advance would take the audio).
                if busy != tab.suspendedForRelayAudio, #available(iOS 15.0, *) {
                    tab.suspendedForRelayAudio = busy
                    tab.page.webView.setAllMediaPlaybackSuspended(busy, completionHandler: nil)
                    self.note("\(tab.appId)/\(tab.name) \(busy ? "suspended for Relay's call or recording" : "resumed")")
                }
                self.pollMedia(tab)
            }
        }
        // Capabilities a new head dropped (every 30 s; also on each head change).
        if self.ticks % 15 == 0 {
            for appId in Set(self.tabs.map { $0.appId }) {
                self.headChanged(appId)
            }
        }
        self.updateKeepAlive()
    }

    /// Reads WebKit's media state of an audio tab (the truth for `playing`).
    public func pollMedia(_ tab: Tab) {
        guard tab.isAudio, !tab.closed else {
            return
        }
        if #available(iOS 15.0, *) {
            tab.page.webView.requestMediaPlaybackState { [weak self, weak tab] state in
                MainActor.assumeIsolated {
                    guard let self, let tab, !tab.closed else { return }
                    self.apply(mediaState: state.rawValue, to: tab)
                }
            }
        }
    }

    func apply(mediaState: Int, to tab: Tab) {
        let playing = mediaState == 1
        let next = tab.state == "needs_person" && !playing ? tab.state : RelayAppBackgroundTabs.state(mediaState: mediaState, previous: tab.state)
        let wasPlaying = tab.playing
        if wasPlaying && !playing {
            tab.lastPlaying = Date()
        }
        tab.playing = playing
        if playing {
            tab.lastPlaying = Date()
            tab.lastUsed = Date()
            // One playing tab at a time.
            for other in self.tabs where other !== tab && other.isAudio && other.playing {
                Task { @MainActor in
                    _ = await other.page.evaluate("return await (window.__relayMediaAction ? window.__relayMediaAction('pause') : 'none');", world: .page, timeout: 2.0)
                }
            }
        }
        if next != tab.state || wasPlaying != playing {
            tab.state = next
            self.emit(tab, kind: "state")
        }
        self.updateKeepAlive()
    }

    private func updateKeepAlive() {
        let audio = self.tabs.filter { $0.isAudio }.map { (playing: $0.playing, lastPlaying: $0.lastPlaying) }
        let wanted = RelayAppBackgroundTabs.keepAliveWanted(now: Date(), audioTabs: audio)
        if wanted != self.keepAliveOn {
            self.keepAliveOn = wanted
            self.note("keep-alive \(wanted ? "on" : "off")")
        }
        // Every time: the host's holder may have been displaced (a voice message, a call) and must come back.
        self.audioHost?.setKeepAlive(wanted)
    }

    // MARK: Web view configuration and scripts

    static func configure(_ configuration: WKWebViewConfiguration, audio: Bool, handlers: RelayBackgroundTabHandlers) {
        configuration.allowsPictureInPictureMediaPlayback = false
        let controller = configuration.userContentController
        controller.add(handlers, contentWorld: RelayAppHiddenPage.isolatedWorld, name: RelayBackgroundTabHandlers.messageName)
        controller.addUserScript(WKUserScript(source: RelayAppBackgroundTabs.tabScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: RelayAppHiddenPage.isolatedWorld))
        if audio {
            // The person tapped to open it; the page then plays and advances tracks itself (sites that make a new
            // element per track would otherwise need a gesture each time).
            configuration.mediaTypesRequiringUserActionForPlayback = []
            controller.add(handlers, contentWorld: .page, name: RelayBackgroundTabHandlers.mediaName)
            controller.addUserScript(WKUserScript(source: RelayAppBackgroundTabs.mediaScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        } else {
            controller.addUserScript(WKUserScript(source: RelayAppBackgroundTabs.silenceScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
            controller.addUserScript(WKUserScript(source: RelayAppBackgroundTabs.silenceScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: RelayAppHiddenPage.isolatedWorld))
        }
    }

    /// A tab without `audio` stays silent: its media suspended (again after every load or call: a navigation may
    /// reset it).
    static func silence(_ webView: WKWebView) {
        if #available(iOS 15.0, *) {
            webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
    }

    /// `relayTab.post(data)` in the isolated world (the site's scripts cannot reach it): what the app installed with
    /// `eval(…, {world: 'isolated'})` posts values back to the app.
    static let tabScript = """
    (function () {
      if (window.relayTab) return;
      const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.relayBackgroundTab;
      window.relayTab = Object.freeze({
        post: (data) => {
          let s;
          try { s = JSON.stringify(data === undefined ? null : data); } catch (e) { return false; }
          if (!h || typeof s !== 'string' || new TextEncoder().encode(s).length > 65536) return false;
          h.postMessage(s);
          return true;
        }
      });
    })();
    """

    /// Refuses Web Audio in a tab without `audio` (media suspension does not stop it).
    static let silenceScript = """
    (function () {
      const deny = function () { throw new DOMException('This background tab has no audio (relay.json background: audio)', 'NotAllowedError'); };
      for (const name of ['AudioContext', 'webkitAudioContext']) {
        try { Object.defineProperty(window, name, {value: deny, configurable: false, writable: false}); } catch (e) {}
      }
      try { if (window.speechSynthesis) Object.defineProperty(window.speechSynthesis, 'speak', {value: deny, configurable: false, writable: false}); } catch (e) {}
    })();
    """

    /// The media observer of an audio tab (page world, where the site's Media Session calls happen): what plays, its
    /// metadata and the actions the page handles, for display only; `__relayMediaAction` runs the page's handler, else
    /// its element.
    static let mediaScript = """
    (function () {
      if (window.__relayBackgroundMedia) return;
      window.__relayBackgroundMedia = true;
      const els = new Set();
      const handlers = {};
      let meta = null, pstate = '', contextRunning = false, last = 0, timer = null;
      const post = (m) => { try { window.webkit.messageHandlers.relayBackgroundMedia.postMessage(m); } catch (e) {} };
      const current = () => {
        let el = null;
        for (const e of els) { if (!e.paused && !e.ended) { el = e; break; } }
        if (!el) { for (const e of els) el = e; }
        if (!el) el = document.querySelector('audio, video');
        return el;
      };
      const snapshot = () => {
        const el = current();
        const art = meta && meta.artwork && meta.artwork.length ? String(meta.artwork[meta.artwork.length - 1].src || '') : '';
        return {
          playing: !!(el && !el.paused && !el.ended),
          title: meta ? String(meta.title || '') : '', artist: meta ? String(meta.artist || '') : '', album: meta ? String(meta.album || '') : '',
          artwork: art, position: el ? Number(el.currentTime) || 0 : 0, duration: el && isFinite(el.duration) ? Number(el.duration) : 0,
          actions: Object.keys(handlers), playbackState: pstate, audioContext: contextRunning
        };
      };
      const send = () => {
        const now = Date.now();
        if (now - last < 250) { if (!timer) timer = setTimeout(() => { timer = null; send(); }, 260); return; }
        last = now;
        post(snapshot());
      };
      const watch = (el) => {
        if (!el || els.has(el)) return;
        els.add(el);
        ['play', 'playing', 'pause', 'ended', 'emptied', 'durationchange', 'loadedmetadata'].forEach((t) => el.addEventListener(t, send));
      };
      const play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () { watch(this); const r = play.apply(this, arguments); send(); return r; };
      document.addEventListener('play', (e) => { if (e.target instanceof HTMLMediaElement) { watch(e.target); send(); } }, true);
      const ms = navigator.mediaSession;
      if (ms) {
        const setHandler = ms.setActionHandler.bind(ms);
        ms.setActionHandler = function (action, handler) {
          if (handler) handlers[action] = handler; else delete handlers[action];
          try { return setHandler(action, handler); } finally { send(); }
        };
        const proto = Object.getPrototypeOf(ms);
        const md = Object.getOwnPropertyDescriptor(proto, 'metadata');
        if (md && md.set) {
          try { Object.defineProperty(ms, 'metadata', {configurable: true, get() { return md.get.call(ms); }, set(v) { meta = v; md.set.call(ms, v); send(); }}); } catch (e) {}
        }
        const ps = Object.getOwnPropertyDescriptor(proto, 'playbackState');
        if (ps && ps.set) {
          try { Object.defineProperty(ms, 'playbackState', {configurable: true, get() { return ps.get.call(ms); }, set(v) { pstate = String(v); ps.set.call(ms, v); send(); }}); } catch (e) {}
        }
      }
      const AC = window.AudioContext || window.webkitAudioContext;
      if (AC) {
        const Wrapped = function () {
          const ctx = new AC(...arguments);
          const update = () => { contextRunning = ctx.state === 'running'; send(); };
          try { ctx.addEventListener('statechange', update); } catch (e) {}
          update();
          return ctx;
        };
        Wrapped.prototype = AC.prototype;
        try { window.AudioContext = Wrapped; window.webkitAudioContext = Wrapped; } catch (e) {}
      }
      const call = (action, details) => {
        const h = handlers[action];
        if (!h) return false;
        try { h(Object.assign({action: action}, details || {})); } catch (e) {}
        return true;
      };
      window.__relayMediaAction = async (action, value) => {
        const el = current();
        switch (action) {
          case 'play':
            if (call('play')) return 'handler';
            if (el) { try { await el.play(); } catch (e) { return 'refused'; } return 'element'; }
            return 'none';
          case 'pause':
            if (call('pause')) return 'handler';
            if (el) { el.pause(); return 'element'; }
            return 'none';
          case 'next':
            return call('nexttrack') ? 'handler' : 'none';
          case 'previous':
            if (call('previoustrack')) return 'handler';
            if (el) { el.currentTime = 0; return 'element'; }
            return 'none';
          case 'seek': {
            const t = Number(value) || 0;
            if (call('seekto', {seekTime: t})) return 'handler';
            if (el) { el.currentTime = t; return 'element'; }
            return 'none';
          }
        }
        return 'none';
      };
      setInterval(() => { const el = current(); if (el && !el.paused) send(); }, 5000);
    })();
    """

    // MARK: Answers

    /// A success's JSON with the page's value spliced in unparsed (as `relay.browse` answers).
    nonisolated static func answer(_ meta: [String: Any], value: Data?) -> RelayAppPage.Response {
        var body = (try? JSONSerialization.data(withJSONObject: meta)) ?? Data("{\"ok\":true}".utf8)
        if let value {
            body.removeLast()
            body.append(Data(",\"value\":".utf8))
            body.append(value)
            body.append(Data("}".utf8))
        }
        return RelayAppPage.Response(status: 200, headers: ["Content-Type": "application/json"], body: body)
    }

    /// The value a browse answer carries (everything after `,"value":`, without the closing brace), or nil.
    nonisolated static func value(of body: Data) -> Data? {
        guard let marker = ",\"value\":".data(using: .utf8), let range = body.range(of: marker), body.count > range.upperBound else {
            return nil
        }
        return body.subdata(in: range.upperBound ..< body.index(before: body.endIndex))
    }

    // MARK: DEBUG

    #if DEBUG
    /// Opens a background tab as an app's page would (`relay.background.open {name, url, label}`), for the debug remote
    /// (`bgtabs do=open`): the tab overview's and the island's checks. Nil when it opened, else the error.
    public func debugOpen(appId: String, name: String, url: String, label: String) async -> String? {
        let body = try? JSONSerialization.data(withJSONObject: ["name": name, "url": url, "label": label])
        let response = await self.respond(appId: appId, op: "open", body: body, origin: "app")
        let meta = (try? JSONSerialization.jsonObject(with: RelayAppNative.metaPrefix(response.body))) as? [String: Any] ?? [:]
        if meta["ok"] as? Bool == true {
            return nil
        }
        return (meta["error"] as? String).map { "\($0): \(meta["message"] as? String ?? "")" } ?? "status \(response.status)"
    }
    #endif

    public func debugState() -> [String: Any] {
        return [
            "tabs": self.tabs.map { tab -> [String: Any] in
                var object = self.status(tab)
                object["busy"] = tab.busy
                object["suspended_for_relay_audio"] = tab.suspendedForRelayAudio
                return object
            },
            "keepAlive": self.keepAliveOn,
            "audioHost": self.audioHost != nil,
            "relayAudioBusy": self.audioHost?.relayAudioBusy ?? false,
            "log": self.log
        ]
    }
}

/// The app's menus (its card's ⋯, its tile's long-press): "Stop Background Tab" while the app has one.
@MainActor
func relayBackgroundTabsMenu(_ background: RelayAppBackgroundTabs, appId: String) -> [UIMenuElement] {
    let tabs = background.tabs(appId: appId)
    guard !tabs.isEmpty else {
        return []
    }
    let title = tabs.count == 1 ? "Stop Background Tab" : "Stop Background Tabs (\(tabs.count))"
    let subtitle = tabs.map { $0.mediaLine.isEmpty ? $0.label : $0.mediaLine }.joined(separator: ", ")
    return [RelayMenus.action(title: title, subtitle: subtitle, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak background] in
        guard let background else { return }
        for tab in background.tabs(appId: appId) {
            background.stop(tab)
        }
    }]
}

/// A background tab's script message handlers (the media observer in the page world, `relayTab.post` in the isolated
/// world); weak to the tab through its closures (the content controller retains its handlers).
final class RelayBackgroundTabHandlers: NSObject, WKScriptMessageHandler {
    static let mediaName = "relayBackgroundMedia"
    static let messageName = "relayBackgroundTab"
    var onMedia: (@MainActor (Any) -> Void)?
    var onMessage: (@MainActor (Any) -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        let name = message.name
        MainActor.assumeIsolated {
            if name == RelayBackgroundTabHandlers.mediaName {
                self.onMedia?(body)
            } else if name == RelayBackgroundTabHandlers.messageName {
                self.onMessage?(body)
            }
        }
    }
}
