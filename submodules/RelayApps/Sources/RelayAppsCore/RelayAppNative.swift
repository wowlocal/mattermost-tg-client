import Foundation
import UIKit
import WebKit
import RelayAgentBrowser

/// What the app glue gives the native helpers (set by RelayAgentSession's `AgentBrowserSession`).
public struct RelayAppNativeEnvironment {
    /// The website data store Relay's browser uses for a page at this URL (`RelayBrowserWebsiteData`).
    public var dataStore: @MainActor (URL) -> WKWebsiteDataStore
    /// The browser's `applicationNameForUserAgent`.
    public var applicationNameForUserAgent: String
    /// Where hidden pages live: a view in the window's hierarchy (WebKit throttles pages outside one).
    public var hostView: @MainActor () -> UIView?
    /// Shows `url` to the person in Relay's browser with a bar that says `reason` and has Done; returns when they
    /// tap Done (`done`), close the browser (`closed`) or tap Stop (`stopped`), or nil at once when it cannot be
    /// shown (no window, the app in the background). It must return when the calling task is cancelled.
    public var presentForPerson: @MainActor (_ url: URL, _ appId: String, _ reason: String) async -> String?
    /// The cloud browser's lease (docs/relay-cloud-handoff.md): waits while the cloud holds the URL's site; nil to go
    /// on, else why not (the call fails `site_in_cloud`). Set by the session when the hand-off is set up.
    public var siteLease: (@MainActor (URL) async -> String?)? = nil

    public init(
        dataStore: @escaping @MainActor (URL) -> WKWebsiteDataStore,
        applicationNameForUserAgent: String,
        hostView: @escaping @MainActor () -> UIView?,
        presentForPerson: @escaping @MainActor (_ url: URL, _ appId: String, _ reason: String) async -> String?
    ) {
        self.dataStore = dataStore
        self.applicationNameForUserAgent = applicationNameForUserAgent
        self.hostView = hostView
        self.presentForPerson = presentForPerson
    }
}

/// The native helpers every bot app has (docs/relay-agent-browser.md, "Native helpers"): `relay.fetch` (an HTTP
/// request made by Relay with the cookies of Relay's browser, no CORS) and `relay.browse` (a page loaded in a hidden
/// web view on the browser's data store, a function run in it), and `relay.log` (a line in the app's activity log).
/// The page reaches them through its scheme handler: `POST /__relay/fetch`, `/__relay/browse`, `/__relay/browse/close`,
/// `/__relay/log`. No permission: the apps are the person's own tools, written by bots they chat with.
///
/// Sessions: by default both helpers act in the person's own browser session (`session: 'shared'`: the store
/// `RelayBrowserWebsiteData` gives Relay's browser for the URL, so its cookies, storage and sign-ins, for every
/// website); `session: 'isolated'` is a clean store of the call's own (a non-persistent `WKWebsiteDataStore` per
/// hidden page; for `relay.fetch`, no cookies sent or saved). Every outcome goes to the app's activity log
/// (`RelayAppActivityLog`), which its bot reads with `app_log`.
@MainActor
public final class RelayAppNative {
    public var environment: RelayAppNativeEnvironment?
    /// The app's name for the bar ("Sign in on github.com so <name> can read the page"); the manager sets it.
    var appName: @MainActor (String) -> String = { $0 }

    /// Hidden pages alive at once (busy and kept); a call beyond waits for one, closing the oldest idle kept page
    /// first.
    static let maxPages = 4
    /// A kept page nobody used for this long is closed.
    static let keptIdleLimit: TimeInterval = 300.0
    /// The largest response body `relay.fetch` returns.
    static let maxResponseBytes: Int64 = 64 * 1024 * 1024

    private var pages: [RelayAppHiddenPage] = []
    private var sweepTimer: Foundation.Timer?
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Cookies are the browser's (WKHTTPCookieStore), sent and saved by hand at every hop.
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60.0
        configuration.timeoutIntervalForResource = 300.0
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
    private var cachedUserAgent: String?
    /// Every app's recent helper outcomes and `relay.log` lines (`app_log`); the manager gives it its directory.
    public let activity = RelayAppActivityLog()
    /// Recent calls (DEBUG state).
    private(set) var log: [String] = []
    private(set) var stats: [String: Int] = [:]

    private var memoryObserver: NSObjectProtocol?
    /// The apps' background tabs (`relay.background`, docs/relay-background-tabs.md): a pool of their own.
    public let backgroundTabs = RelayAppBackgroundTabs()

    init() {
        // Idle kept pages go first when memory runs short (a hidden page is a whole web content process).
        self.memoryObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let idle = self.pages.filter { !$0.busy }
                if !idle.isEmpty {
                    self.note("browse: memory warning, closed \(idle.count) idle kept page(s)")
                }
                idle.forEach { self.close($0) }
                self.backgroundTabs.memoryWarning()
            }
        }
        self.backgroundTabs.native = self
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 80 {
            self.log.removeFirst(self.log.count - 80)
        }
    }

    // MARK: Routing

    /// Answers `POST /__relay/fetch`, `/__relay/browse`, `/__relay/browse/close` and `/__relay/log` of app `appId`.
    /// `origin` says where the call came from for the activity log: `app` (an app screen), `widget` (a widget on the
    /// Apps tab or the Hub), `snapshot` (a bot's offscreen snapshot: `relay.browse` there never shows anything).
    func respond(appId: String, path: String, request: URLRequest, origin: String = "app") async -> RelayAppPage.Response {
        guard request.httpMethod?.uppercased() == "POST" else {
            return RelayAppNative.failure(405, "bad_args", "\(path) takes POST (use relay.fetch / relay.browse)")
        }
        let body = RelayAppNative.body(of: request)
        switch path {
        case "/__relay/fetch":
            guard let raw = request.value(forHTTPHeaderField: "X-Relay-Request"), let data = Data(base64Encoded: raw), let descriptor = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return RelayAppNative.failure(400, "bad_args", "no request descriptor (X-Relay-Request)")
            }
            return await self.fetch(appId: appId, descriptor: descriptor, body: body, origin: origin)
        case "/__relay/browse":
            guard let body, var descriptor = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                return RelayAppNative.failure(400, "bad_args", "the body must be the browse descriptor as JSON")
            }
            if origin == "snapshot" || origin == RelayHubCardRun.origin {
                // A bot's offscreen look, or a live Hub card's run (docs/relay-hub-live.md §4): the hidden tab runs,
                // but nothing is ever shown to the person, and it never takes over a page the app keeps.
                descriptor["interactive"] = false
                descriptor["show"] = false
                descriptor["keep"] = nil
            } else if origin == RelayHubCardRun.tapOrigin {
                // The person tapped a card that needs them: the page is shown to them (Relay's bar, Done).
                descriptor["interactive"] = true
                descriptor["keep"] = nil
            }
            if origin == RelayHubCardRun.origin || origin == RelayHubCardRun.tapOrigin, self.pages.count >= RelayAppNative.maxPages, !self.pages.contains(where: { $0.key == nil && !$0.busy }) {
                // A card run never closes a page an app keeps open for its own follow-up calls.
                return RelayAppNative.failure(200, "busy", "relay.browse: Relay's hidden tabs are all in use; the card is checked again later", extra: ["url": descriptor["url"] as? String ?? ""])
            }
            return await self.browse(appId: appId, descriptor: descriptor, origin: origin)
        case "/__relay/log":
            let object = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
            let level = (object["level"] as? String).flatMap { ["debug", "info", "warn", "error"].contains($0) ? $0 : nil } ?? "info"
            let text = object["text"] as? String ?? ""
            guard self.logAllowance(appId) else {
                return RelayAppNative.json(200, ["ok": false, "error": "rate_limited", "message": "relay.log keeps at most \(RelayAppNative.logLinesPerMinute) lines a minute"])
            }
            self.activity.append(RelayAppActivityLog.Entry(kind: "log", origin: origin, code: "ok", text: text, level: level), app: appId)
            return RelayAppNative.json(200, ["ok": true])
        case _ where path.hasPrefix(RelayAppBackgroundTabs.pathPrefix):
            return await self.backgroundTabs.respond(appId: appId, op: String(path.dropFirst(RelayAppBackgroundTabs.pathPrefix.count)), body: body, origin: origin)
        case "/__relay/browse/close":
            if origin == "snapshot" || origin == RelayHubCardRun.origin || origin == RelayHubCardRun.tapOrigin {
                return RelayAppNative.json(200, ["ok": true, "closed": 0])
            }
            let descriptor = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
            let closed = self.closePages(appId: appId, key: descriptor["keep"] as? String)
            return RelayAppNative.json(200, ["ok": true, "closed": closed])
        default:
            return RelayAppNative.failure(404, "bad_args", "unknown helper \(path)")
        }
    }

    static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: size)
            if read <= 0 {
                break
            }
            data.append(buffer, count: read)
        }
        return data
    }

    static func json(_ status: Int, _ object: [String: Any], headers: [String: String] = [:]) -> RelayAppPage.Response {
        var all = headers
        all["Content-Type"] = "application/json"
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false,\"error\":\"internal\"}".utf8)
        return RelayAppPage.Response(status: status, headers: all, body: body)
    }

    static func failure(_ status: Int, _ code: String, _ message: String, extra: [String: Any] = [:]) -> RelayAppPage.Response {
        var object: [String: Any] = ["ok": false, "error": code, "message": message]
        for (key, value) in extra {
            object[key] = value
        }
        return RelayAppNative.json(status, object)
    }

    // MARK: relay.fetch

    /// The browser's user agent: what `navigator.userAgent` says in a web view made like the browser's (in the
    /// window's hierarchy, as hidden pages are; at most 3 s, else the same string built by hand, so a slow web
    /// content process never holds a request).
    private func userAgent() async -> String {
        if let cached = self.cachedUserAgent {
            return cached
        }
        let appName = self.environment?.applicationNameForUserAgent ?? ""
        let os = UIDevice.current.systemVersion.replacingOccurrences(of: ".", with: "_")
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad; CPU OS \(os) like Mac OS X" : "iPhone; CPU iPhone OS \(os) like Mac OS X"
        let built = "Mozilla/5.0 (\(device)) AppleWebKit/605.1.15 (KHTML, like Gecko) \(appName)"
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.applicationNameForUserAgent = appName
        let probe = WKWebView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0), configuration: configuration)
        probe.alpha = 0.01
        probe.isUserInteractionEnabled = false
        probe.accessibilityElementsHidden = true
        self.environment?.hostView()?.insertSubview(probe, at: 0)
        let once = RelayOnce()
        let agent: String? = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            probe.evaluateJavaScript("navigator.userAgent") { value, _ in
                let text = value as? String
                MainActor.assumeIsolated {
                    once.run { continuation.resume(returning: text) }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                once.run { continuation.resume(returning: nil) }
            }
        }
        probe.removeFromSuperview()
        if let agent, !agent.isEmpty {
            self.cachedUserAgent = agent
            return agent
        }
        self.note("user agent: the probe did not answer in 3 s; using the built one")
        return built
    }

    func fetch(appId: String, descriptor: [String: Any], body: Data?, origin: String = "app") async -> RelayAppPage.Response {
        let started = Date()
        guard let raw = descriptor["url"] as? String, let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else {
            let message = "relay.fetch needs an absolute http(s) URL, got \((descriptor["url"] as? String).map { "\"\($0.prefix(200))\"" } ?? "none")"
            self.activity.append(RelayAppActivityLog.Entry(kind: "fetch", origin: origin, code: "invalid_url", message: message), app: appId)
            return RelayAppNative.failure(400, "invalid_url", message)
        }
        if let refusal = await self.environment?.siteLease?(url) {
            self.activity.append(RelayAppActivityLog.Entry(kind: "fetch", origin: origin, url: url.absoluteString, code: "site_in_cloud", message: refusal), app: appId)
            return RelayAppNative.failure(409, "site_in_cloud", refusal)
        }
        let method = ((descriptor["method"] as? String) ?? "GET").uppercased()
        let redirectMode = (descriptor["redirect"] as? String) ?? "follow"
        // `session: 'isolated'` is `credentials: 'omit'`: nothing of the person's session goes out or comes back.
        let isolated = (descriptor["session"] as? String) == "isolated"
        let withCookies = (descriptor["credentials"] as? String) != "omit" && !isolated
        let timeout = max(1.0, min(300.0, ((descriptor["timeout"] as? NSNumber)?.doubleValue ?? 60000.0) / 1000.0))
        let store = self.environment?.dataStore(url) ?? WKWebsiteDataStore.default()
        let cookies = withCookies ? RelayAppNativeCookies(store: store.httpCookieStore) : nil

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        var ownCookie: String?
        for pair in (descriptor["headers"] as? [[Any]]) ?? [] {
            guard pair.count == 2, let name = pair[0] as? String, let value = pair[1] as? String else { continue }
            if name.lowercased() == "cookie" {
                ownCookie = value
                continue
            }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(await self.userAgent(), forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        if request.value(forHTTPHeaderField: "Accept-Language") == nil {
            request.setValue(Locale.preferredLanguages.prefix(3).enumerated().map { $0.offset == 0 ? $0.element : "\($0.element);q=\(String(format: "%.1f", 1.0 - Double($0.offset) * 0.2))" }.joined(separator: ", "), forHTTPHeaderField: "Accept-Language")
        }
        let jarCookie = await cookies?.header(for: url)
        let cookieHeader = [jarCookie, ownCookie].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
        if !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        if let body, !body.isEmpty, method != "GET", method != "HEAD" {
            request.httpBody = body
        }

        let delegate = RelayAppFetchDelegate(mode: redirectMode, cookies: cookies)
        let response: URLResponse
        let data: Data
        do {
            (data, response) = try await self.session.data(for: request, delegate: delegate)
        } catch let error {
            let urlError = error as? URLError
            let code: String
            if Task.isCancelled || urlError?.code == .cancelled {
                code = delegate.refusedRedirect != nil ? "redirect" : "cancelled"
            } else if urlError?.code == .timedOut {
                code = "timeout"
            } else {
                code = "network"
            }
            var message = error.localizedDescription
            if let refused = delegate.refusedRedirect {
                message = "the response redirected to \(refused) and redirect is \"error\""
            }
            self.count("fetch.\(code)")
            self.note("fetch \(appId) \(method) \(url.host ?? "") → \(code): \(message)")
            self.activity.append(RelayAppActivityLog.Entry(kind: "fetch", origin: origin, url: url.absoluteString, code: code, ms: Int(Date().timeIntervalSince(started) * 1000.0), message: message, session: withCookies ? "shared" : "isolated"), app: appId)
            return RelayAppNative.failure(502, code, message, extra: ["url": url.absoluteString, "url_error": urlError?.code.rawValue ?? 0])
        }
        guard let http = response as? HTTPURLResponse else {
            return RelayAppNative.failure(502, "network", "not an HTTP response")
        }
        if Int64(data.count) > RelayAppNative.maxResponseBytes {
            self.activity.append(RelayAppActivityLog.Entry(kind: "fetch", origin: origin, url: url.absoluteString, status: http.statusCode, code: "too_large", ms: Int(Date().timeIntervalSince(started) * 1000.0)), app: appId)
            return RelayAppNative.failure(502, "too_large", "the response is \(data.count) bytes; relay.fetch returns at most \(RelayAppNative.maxResponseBytes)")
        }
        let headerFields = http.allHeaderFields.reduce(into: [String: String]()) { result, item in
            if let key = item.key as? String, let value = item.value as? String {
                result[key] = value
            }
        }
        let saved = await cookies?.save(headers: headerFields, url: http.url ?? url) ?? 0
        let headers: [[String]] = headerFields.map { [$0.key.lowercased(), $0.value] }.sorted { $0[0] < $1[0] }
        let meta: [String: Any] = [
            "status": http.statusCode,
            "url": (http.url ?? url).absoluteString,
            "redirected": !delegate.redirects.isEmpty,
            "redirects": delegate.redirects,
            "headers": headers,
            "cookies_saved": saved + delegate.cookiesSaved,
            "ms": Int(Date().timeIntervalSince(started) * 1000.0)
        ]
        let metaData = (try? JSONSerialization.data(withJSONObject: meta)) ?? Data("{}".utf8)
        self.count("fetch.ok")
        self.note("fetch \(appId) \(method) \(url.host ?? "")\(url.path.prefix(60)) → \(http.statusCode), \(data.count) bytes, \(meta["ms"] ?? 0) ms, cookies saved \(saved + delegate.cookiesSaved)")
        // An HTTP error is an answer for the app (ok: false), and the code the log keeps says so.
        self.activity.append(RelayAppActivityLog.Entry(kind: "fetch", origin: origin, url: (http.url ?? url).absoluteString, status: http.statusCode, code: (200...399).contains(http.statusCode) ? "ok" : "http_\(http.statusCode)", ms: meta["ms"] as? Int, session: withCookies ? "shared" : "isolated"), app: appId)
        return RelayAppPage.Response(status: 200, headers: [
            "Content-Type": "application/octet-stream",
            "X-Relay-Meta": metaData.base64EncodedString()
        ], body: data)
    }

    /// `relay.log` lines an app may write a minute; the rest are dropped and counted in one line after the minute.
    nonisolated static let logLinesPerMinute = 60
    private var logWindows: [String: (start: Date, count: Int, dropped: Int)] = [:]

    private func logAllowance(_ appId: String, now: Date = Date()) -> Bool {
        var window = self.logWindows[appId] ?? (now, 0, 0)
        if now.timeIntervalSince(window.start) >= 60.0 {
            if window.dropped > 0 {
                self.activity.append(RelayAppActivityLog.Entry(kind: "log", origin: "app", code: "ok", text: "relay.log: \(window.dropped) lines dropped (over \(RelayAppNative.logLinesPerMinute) a minute)", level: "warn"), app: appId)
            }
            window = (now, 0, 0)
        }
        window.count += 1
        let allowed = window.count <= RelayAppNative.logLinesPerMinute
        if !allowed {
            window.dropped += 1
        }
        self.logWindows[appId] = window
        return allowed
    }

    private func count(_ key: String) {
        self.stats[key, default: 0] += 1
    }

    // MARK: relay.browse

    enum ParsedBrowse {
        case success(BrowseRequest)
        case failure(RelayAppPage.Response)
    }

    struct BrowseRequest {
        enum WaitFor {
            case selector(String)
            case function(String)
        }

        /// Whose website data the hidden page uses: the person's browser session (the default, every website) or a
        /// clean store of the page's own.
        enum Session: String {
            case shared
            case isolated
        }

        var url: URL?
        var source: String
        var args: [Any]
        var isolated: Bool
        var timeout: TimeInterval
        var waitFor: WaitFor?
        var keep: String?
        var show: Bool
        var interactive: Bool
        var reload: Bool
        var personTimeout: TimeInterval
        var session: Session = .shared
        /// A live Hub card's run (docs/relay-hub-live.md §4): waits for a free page rather than closing one an app keeps.
        var neverEvict = false
    }

    static func parseBrowse(_ d: [String: Any]) -> ParsedBrowse {
        guard let source = d["fn"] as? String, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(RelayAppNative.failure(400, "bad_args", "relay.browse needs fn: a function or its source"))
        }
        var url: URL?
        if let raw = d["url"] as? String, !raw.isEmpty {
            guard let parsed = URL(string: raw), let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https", parsed.host != nil else {
                return .failure(RelayAppNative.failure(400, "invalid_url", "relay.browse needs an absolute http(s) URL, got \"\(raw.prefix(200))\""))
            }
            url = parsed
        }
        let keep = (d["keep"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if url == nil && keep == nil {
            return .failure(RelayAppNative.failure(400, "bad_args", "relay.browse needs a url (or a kept page: opts.keep)"))
        }
        var session = BrowseRequest.Session.shared
        if let raw = d["session"], !(raw is NSNull) {
            guard let name = raw as? String, let parsed = BrowseRequest.Session(rawValue: name) else {
                return .failure(RelayAppNative.failure(400, "bad_args", "relay.browse: session is 'shared' (the person's browser session, the default) or 'isolated' (a clean store of the call's own)"))
            }
            session = parsed
        }
        var waitFor: BrowseRequest.WaitFor?
        if let wait = d["waitFor"] as? [String: Any] {
            if let selector = wait["selector"] as? String, !selector.isEmpty {
                waitFor = .selector(selector)
            } else if let fn = wait["fn"] as? String, !fn.isEmpty {
                waitFor = .function(fn)
            }
        }
        let ms = { (key: String, fallback: Double, low: Double, high: Double) -> TimeInterval in
            return max(low, min(high, (d[key] as? NSNumber)?.doubleValue ?? fallback)) / 1000.0
        }
        return .success(BrowseRequest(
            url: url,
            source: source,
            args: (d["args"] as? [Any]) ?? [],
            isolated: (d["world"] as? String) == "isolated",
            timeout: ms("timeout", 30000.0, 1000.0, 300000.0),
            waitFor: waitFor,
            keep: keep,
            show: (d["show"] as? Bool) ?? false,
            interactive: (d["interactive"] as? Bool) ?? true,
            reload: (d["reload"] as? Bool) ?? false,
            personTimeout: ms("personTimeout", 600000.0, 5000.0, 1800000.0),
            session: session
        ))
    }

    /// `wait_for` as a bot passes it to `app_browse_debug`: a function's source when it reads like one, else a CSS
    /// selector.
    nonisolated static func waitForDescriptor(_ text: String) -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeFunction = trimmed.range(of: "^(async\\b|function\\b|\\(|[A-Za-z_$][\\w$]*\\s*=>)", options: .regularExpression) != nil
        return looksLikeFunction ? ["fn": trimmed] : ["selector": trimmed]
    }

    /// What one browse did, for its answer, the activity log and `app_browse_debug`.
    final class BrowseTrace {
        var phase = "load"
        var loadMs: Int?
        var settleMs: Int?
        var waitMs: Int?
        var runMs: Int?
        var waitForMatched: Bool?
        var challenge: [String] = []
    }

    func browse(appId: String, descriptor: [String: Any], origin: String = "app") async -> RelayAppPage.Response {
        return await self.browse(appId: appId, descriptor: descriptor, origin: origin, inspect: nil).response
    }

    /// The browse; `inspect` runs on the hidden page after the call and before the page is closed or kept (the
    /// debug report reads the page there) and returns the values to keep out of the activity log (cookie values).
    func browse(appId: String, descriptor: [String: Any], origin: String, debugConsole: Bool = false, inspect: ((RelayAppHiddenPage, BrowseTrace) async -> [String])?) async -> (response: RelayAppPage.Response, trace: BrowseTrace) {
        let trace = BrowseTrace()
        var request: BrowseRequest
        switch RelayAppNative.parseBrowse(descriptor) {
        case let .success(value):
            request = value
            request.neverEvict = origin == RelayHubCardRun.origin || origin == RelayHubCardRun.tapOrigin
        case let .failure(response):
            self.logBrowse(appId: appId, origin: origin, url: descriptor["url"] as? String, response: response, session: nil)
            return (response, trace)
        }
        let started = Date()
        if let url = request.url, let refusal = await self.environment?.siteLease?(url) {
            let response = RelayAppNative.failure(200, "site_in_cloud", refusal)
            self.logBrowse(appId: appId, origin: origin, url: url.absoluteString, response: response, session: request.session)
            return (response, trace)
        }
        guard let page = await self.acquire(appId: appId, request: request, deadline: started.addingTimeInterval(request.timeout), debugConsole: debugConsole) else {
            let response: RelayAppPage.Response
            if Task.isCancelled {
                response = RelayAppNative.failure(499, "cancelled", "the app stopped waiting")
            } else {
                response = RelayAppNative.failure(200, "timeout", "no hidden page became free within the timeout (at most \(RelayAppNative.maxPages) at once)")
            }
            self.logBrowse(appId: appId, origin: origin, url: request.url?.absoluteString, response: response, session: request.session)
            return (response, trace)
        }
        let response = await self.browse(on: page, appId: appId, request: request, started: started, trace: trace)
        var secrets: [String] = []
        if let inspect {
            secrets = await inspect(page, trace)
        }
        page.busy = false
        page.lastUsed = Date()
        if request.keep == nil || page.isBroken || debugConsole {
            self.close(page)
        }
        self.scheduleSweep()
        self.logBrowse(appId: appId, origin: origin, url: request.url?.absoluteString, response: response, session: request.session, secrets: secrets)
        return (response, trace)
    }

    /// One browse outcome in the app's activity log (the answer's own fields; never the value).
    private func logBrowse(appId: String, origin: String, url: String?, response: RelayAppPage.Response, session: BrowseRequest.Session?, secrets: [String] = []) {
        let object = (try? JSONSerialization.jsonObject(with: RelayAppNative.metaPrefix(response.body))) as? [String: Any] ?? [:]
        let ok = object["ok"] as? Bool ?? false
        let finalURL = (object["url"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url
        self.activity.append(RelayAppActivityLog.Entry(kind: "browse", origin: origin, url: finalURL, status: (object["status"] as? NSNumber)?.intValue, code: ok ? "ok" : (object["error"] as? String ?? "failed"), ms: (object["ms"] as? NSNumber)?.intValue, blockers: object["blockers"] as? [String], title: (object["title"] as? String).map { RelayAppNative.scrub($0, secrets: secrets) }, message: ok ? nil : (object["message"] as? String).map { RelayAppNative.scrub($0, secrets: secrets) }, session: session?.rawValue), app: appId)
    }

    /// The answer's JSON without the app's value (a success's body ends with `"value":<the page's JSON>}`; the meta is
    /// everything before it), so the log never parses or keeps what the page returned.
    nonisolated static func metaPrefix(_ body: Data) -> Data {
        guard let marker = ",\"value\":".data(using: .utf8), let range = body.range(of: marker) else {
            return body
        }
        var meta = body.subdata(in: body.startIndex ..< range.lowerBound)
        meta.append(Data("}".utf8))
        return meta
    }

    private func acquire(appId: String, request: BrowseRequest, deadline: Date, debugConsole: Bool = false) async -> RelayAppHiddenPage? {
        while !Task.isCancelled {
            for broken in self.pages where broken.isBroken && !broken.busy {
                self.close(broken)
            }
            if !debugConsole, let key = request.keep, let page = self.pages.first(where: { $0.appId == appId && $0.key == key && $0.session == request.session }) {
                if !page.busy {
                    page.busy = true
                    return page
                }
            } else if !debugConsole, request.keep != nil, request.url == nil {
                // A follow-up call on a kept page that is gone (closed, expired).
                return nil
            } else if self.pages.count < RelayAppNative.maxPages {
                guard let url = request.url, let environment = self.environment else {
                    return nil
                }
                // Shared: the store Relay's browser gives this URL (the person's cookies, storage and sign-ins, for
                // every website). Isolated: a clean store that lives and dies with this page.
                let store = request.session == .isolated ? WKWebsiteDataStore.nonPersistent() : environment.dataStore(url)
                let page = RelayAppHiddenPage(appId: appId, key: debugConsole ? nil : request.keep, session: request.session, dataStore: store, applicationName: environment.applicationNameForUserAgent, host: environment.hostView(), captureConsole: debugConsole)
                page.busy = true
                self.pages.append(page)
                return page
            } else if !request.neverEvict, let idle = self.pages.filter({ !$0.busy }).min(by: { $0.lastUsed < $1.lastUsed }) {
                self.note("browse: closing idle kept page \(idle.appId)/\(idle.key ?? "") for a new one")
                self.close(idle)
                continue
            }
            if Date() >= deadline {
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return nil
    }

    private func close(_ page: RelayAppHiddenPage) {
        page.close()
        self.pages.removeAll { $0 === page }
    }

    /// Closes the app's kept pages (`key` nil: all of them); returns how many.
    @discardableResult
    func closePages(appId: String, key: String?) -> Int {
        let matching = self.pages.filter { $0.appId == appId && !$0.busy && (key == nil || $0.key == key) }
        matching.forEach { self.close($0) }
        return matching.count
    }

    private func scheduleSweep() {
        guard self.sweepTimer == nil, !self.pages.isEmpty else {
            return
        }
        self.sweepTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Date()
                for page in self.pages where !page.busy && now.timeIntervalSince(page.lastUsed) > RelayAppNative.keptIdleLimit {
                    self.note("browse: kept page \(page.appId)/\(page.key ?? "") idle for 5 min, closed")
                    self.close(page)
                }
                if self.pages.isEmpty {
                    self.sweepTimer?.invalidate()
                    self.sweepTimer = nil
                }
            }
        }
    }

    private static func reason(blockers: [String], host: String, appName: String) -> String {
        if blockers.contains("login") {
            return "Sign in on \(host) so \(appName) can read the page."
        }
        if blockers.contains("two_factor") {
            return "Enter the code on \(host) so \(appName) can read the page."
        }
        if blockers.contains("captcha") || blockers.contains("challenge") {
            return "Complete the check on \(host) so \(appName) can read the page."
        }
        if blockers.contains("payment") {
            return "\(host) shows a payment step; finish or close it."
        }
        return "\(appName) asked to show you this page."
    }

    /// How long a check has been on the page: `observe` gives the blockers that count now (none until the check has
    /// stayed `RelayAppNative.challengePersistence`; a page without one starts the clock again).
    struct ChallengeWatch {
        private(set) var since: Date?
        private(set) var last: [String] = []

        var isShowing: Bool {
            return self.since != nil
        }

        mutating func observe(_ found: [String], now: Date = Date()) -> [String] {
            guard !found.isEmpty else {
                self.since = nil
                return []
            }
            let since = self.since ?? now
            self.since = since
            self.last = found
            return now.timeIntervalSince(since) >= RelayAppNative.challengePersistence ? found : []
        }

        mutating func reset() {
            self.since = nil
        }
    }

    /// How long a bot check (`challenge`) must stay on the page before it counts as a blocker: a site's JavaScript
    /// check usually clears by itself within a few seconds (Ozon's did in about 10 s, measured 2026-12-07).
    nonisolated static let challengePersistence: TimeInterval = 6.0

    /// The `challenge` blockers a page shows now (`RelayAppHiddenPage.challengeProbe`): a captcha frame; a short page
    /// with a bot check's wording; or a short page the server answered 403, 429 or 503. A long page is content, even
    /// with such a word on it.
    nonisolated static func challengeBlockers(status: Int?, textLength: Int, wording: Bool, captchaFrames: Int) -> [String] {
        if captchaFrames > 0 {
            return ["challenge", "captcha"]
        }
        let short = textLength < 3000
        if short, wording {
            return ["challenge"]
        }
        if short, let status, [403, 429, 503].contains(status) {
            return ["challenge"]
        }
        return []
    }

    /// The browse flow on `page` (load, settle, waitFor, blockers and the person, fn); also a background tab's `open`.
    func browse(on page: RelayAppHiddenPage, appId: String, request: BrowseRequest, started: Date, trace: BrowseTrace) async -> RelayAppPage.Response {
        var deadline = started.addingTimeInterval(request.timeout)
        func remaining() -> TimeInterval {
            return max(0.5, deadline.timeIntervalSinceNow)
        }
        var extra: [String: Any] = ["session": request.session.rawValue]
        var waitStarted: Date?
        func fail(_ code: String, _ message: String, blockers: [String]? = nil, more: [String: Any] = [:]) -> RelayAppPage.Response {
            var object = extra
            // What the hidden page showed when it gave up: the app (and its bot, through the log) can tell a site's
            // check, an error page or a layout its parser does not know apart.
            object["url"] = page.webView.url?.absoluteString ?? request.url?.absoluteString ?? ""
            object["title"] = page.webView.title ?? ""
            object["status"] = page.status ?? 0
            object["phase"] = trace.phase
            object["ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
            if let waitStarted {
                object["waited_ms"] = Int(Date().timeIntervalSince(waitStarted) * 1000.0)
            }
            if let blockers {
                object["blockers"] = blockers
            }
            for (key, value) in more {
                object[key] = value
            }
            self.count("browse.\(code)")
            self.note("browse \(appId) \(request.url?.host ?? page.key ?? "") → \(code): \(message) [\(trace.phase), status \(page.status ?? 0), \"\((page.webView.title ?? "").prefix(60))\"]")
            return RelayAppNative.failure(200, code, message, extra: object)
        }

        // Bot checks (`challenge`): when one was first seen, and whether it has stayed long enough to count.
        var watch = ChallengeWatch()
        func challengeNow() async -> [String] {
            let found = await page.challenge()
            if !found.isEmpty {
                trace.challenge = found
            }
            return watch.observe(found)
        }

        let reused = page.loadedURL != nil
        let loadStarted = Date()
        if let url = request.url, page.loadedURL != url || request.reload {
            let failure = await page.load(url, timeout: remaining())
            trace.loadMs = Int(Date().timeIntervalSince(loadStarted) * 1000.0)
            if let failure {
                if page.crashed {
                    return fail("page_crashed", "the page's web content process ended while it loaded")
                }
                if failure == "timeout" {
                    extra["load_timed_out"] = true
                } else {
                    return fail("load_failed", failure)
                }
            }
        } else if page.loadedURL == nil {
            return fail("bad_args", "the kept page has no address yet: pass a url")
        }
        extra["reused"] = reused && request.url.map { page.loadedURL == $0 } ?? true
        trace.phase = "settle"
        let settleStarted = Date()
        await page.agent.waitForSettle(quietMs: 350, timeout: min(8.0, remaining()))
        trace.settleMs = Int(Date().timeIntervalSince(settleStarted) * 1000.0)

        let world: WKContentWorld = request.isolated ? RelayAppHiddenPage.isolatedWorld : .page
        var showPending = request.show
        var personRounds = 0
        trace.phase = "wait"
        waitStarted = Date()
        outer: while true {
            if Task.isCancelled {
                return fail("cancelled", "the app stopped waiting")
            }
            if page.crashed {
                return fail("page_crashed", "the page's web content process ended")
            }
            var satisfied = true
            if let waitFor = request.waitFor {
                satisfied = await page.check(waitFor, args: request.args, world: world)
                trace.waitForMatched = satisfied
            }
            var blockers: [String] = []
            if !(satisfied && request.waitFor != nil) {
                blockers = await page.agent.blockers()
                for item in await challengeNow() where !blockers.contains(item) {
                    blockers.append(item)
                }
            }
            if page.agent.isFrozen {
                return fail("page_frozen", "the page's JavaScript stopped answering")
            }
            if showPending || !blockers.isEmpty {
                if personRounds >= 1 {
                    return fail("needs_person", "the page still needs the person (\(blockers.joined(separator: ", "))) after they had it", blockers: blockers)
                }
                if !request.interactive && !showPending {
                    return fail("needs_person", "the page needs the person: \(blockers.joined(separator: ", ")) (interactive: false)\(blockers.contains("challenge") ? "; the site shows a check that did not clear by itself (\(Int(RelayAppNative.challengePersistence)) s): interactive: true shows it to the person once" : "")", blockers: blockers)
                }
                if request.session == .isolated {
                    // The person's browser has their own session, not this page's store: what they did there would
                    // not reach this page.
                    if blockers.isEmpty {
                        return fail("needs_person", "opts.show cannot show an isolated session to the person (session: 'shared' can)", blockers: blockers)
                    }
                    return fail("needs_person", "the page needs the person (\(blockers.joined(separator: ", "))), and an isolated session cannot be shown to them (session: 'shared' can)", blockers: blockers)
                }
                guard let environment = self.environment, let shown = page.webView.url ?? request.url ?? page.loadedURL else {
                    return fail("needs_person", "the page needs the person: \(blockers.joined(separator: ", "))", blockers: blockers)
                }
                showPending = false
                personRounds += 1
                trace.phase = "person"
                let host = shown.host ?? "the site"
                let reason = RelayAppNative.reason(blockers: blockers, host: host, appName: self.appName(appId))
                self.note("browse \(appId): showing \(host) to the person (\(blockers.isEmpty ? "show" : blockers.joined(separator: ", ")))")
                let personStarted = Date()
                let outcome = await RelayAppNative.withTimeout(request.personTimeout) {
                    await environment.presentForPerson(shown, appId, reason)
                }
                let personSeconds = Date().timeIntervalSince(personStarted)
                deadline = deadline.addingTimeInterval(personSeconds)
                extra["person"] = outcome ?? "not_shown"
                extra["person_ms"] = Int(personSeconds * 1000.0)
                guard let outcome else {
                    return fail("needs_person", "the page needs the person (\(blockers.joined(separator: ", "))) and Relay could not show it (in the background, or no window)", blockers: blockers)
                }
                if outcome == "stopped" {
                    return fail("cancelled", "the person tapped Stop", blockers: blockers)
                }
                if outcome == "timeout" {
                    return fail("needs_person", "the person did not finish within personTimeout", blockers: blockers)
                }
                if Task.isCancelled {
                    return fail("cancelled", "the app stopped waiting")
                }
                // Load the address again: after a sign-in it shows what the app asked for.
                if let again = page.loadedURL {
                    _ = await page.load(again, timeout: remaining())
                    await page.agent.waitForSettle(quietMs: 350, timeout: min(8.0, remaining()))
                }
                watch.reset()
                trace.phase = "wait"
                continue outer
            }
            if request.waitFor == nil, watch.isShowing, Date() >= deadline {
                // Out of time with a check still on the page: what fn would read is the check, not the page.
                return fail("needs_person", "the page still shows a site check (\(watch.last.joined(separator: ", "))) at the timeout; interactive: true shows it to the person once", blockers: watch.last)
            }
            if request.waitFor == nil, watch.isShowing, Date() < deadline {
                // A site check is on the page and nothing says what the app waits for: let it clear by itself (it
                // reloads into the page) or stay long enough to count, rather than run fn on the check.
                try? await Task.sleep(nanoseconds: 500_000_000)
                await page.agent.waitForSettle(quietMs: 350, timeout: min(3.0, remaining()))
                continue outer
            }
            if !satisfied, let waitFor = request.waitFor {
                var ticks = 0
                while Date() < deadline {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if Task.isCancelled || page.crashed {
                        continue outer
                    }
                    if await page.check(waitFor, args: request.args, world: world) {
                        satisfied = true
                        trace.waitForMatched = true
                        break
                    }
                    ticks += 1
                    if ticks % 6 == 0, personRounds == 0 {
                        var found = await page.agent.blockers()
                        found.append(contentsOf: await challengeNow())
                        if !found.isEmpty {
                            continue outer
                        }
                    }
                }
                trace.waitMs = Int(Date().timeIntervalSince(waitStarted ?? Date()) * 1000.0)
                if !satisfied {
                    let what: String
                    switch waitFor {
                    case let .selector(selector):
                        what = "no element matches \(selector)"
                    case .function:
                        what = "waitFor never returned a truthy value"
                    }
                    var blockers = await page.agent.blockers()
                    // A check still on the page at the end is why nothing matched: say so, not just "timed out".
                    let challenge = await page.challenge()
                    if !challenge.isEmpty {
                        trace.challenge = challenge
                        blockers.append(contentsOf: challenge.filter { !blockers.contains($0) })
                        return fail("needs_person", "\(what): the page still shows a site check (\(blockers.joined(separator: ", "))) at the timeout; interactive: true shows it to the person once", blockers: blockers)
                    }
                    let shown = (page.webView.title ?? "").isEmpty ? "" : " (the page loaded: \"\((page.webView.title ?? "").prefix(80))\", HTTP \(page.status ?? 0); the content the app looks for is not there)"
                    return fail("wait_timeout", "\(what) within the timeout\(shown)", blockers: blockers)
                }
            }
            break
        }
        if trace.waitMs == nil {
            trace.waitMs = Int(Date().timeIntervalSince(waitStarted ?? Date()) * 1000.0)
        }

        trace.phase = "run"
        let runStarted = Date()
        let outcome = await page.run(request.source, args: request.args, world: world, timeout: remaining())
        trace.runMs = Int(Date().timeIntervalSince(runStarted) * 1000.0)
        let ms = Int(Date().timeIntervalSince(started) * 1000.0)
        extra["ms"] = ms
        switch outcome {
        case let .value(json):
            var meta = extra
            meta["ok"] = true
            meta["url"] = page.webView.url?.absoluteString ?? ""
            meta["title"] = page.webView.title ?? ""
            meta["status"] = page.status ?? 0
            meta["kept"] = request.keep != nil
            meta["world"] = request.isolated ? "isolated" : "page"
            self.count("browse.ok")
            self.note("browse \(appId) \(page.webView.url?.host ?? "") → ok, \(json.utf8.count) bytes of JSON, \(ms) ms\(extra["person"].map { ", person \($0)" } ?? "")")
            // The value is JSON the page made (JSON.stringify): spliced in as is, never parsed here.
            var body = (try? JSONSerialization.data(withJSONObject: meta)) ?? Data("{\"ok\":true}".utf8)
            body.removeLast()
            body.append(Data(",\"value\":".utf8))
            body.append(Data(json.utf8))
            body.append(Data("}".utf8))
            return RelayAppPage.Response(status: 200, headers: ["Content-Type": "application/json"], body: body)
        case let .failed(code, message, stack):
            return fail(code, message, more: stack.isEmpty ? [:] : ["stack": stack])
        case .frozen:
            page.isBroken = true
            return fail("timeout", "fn did not finish within the timeout and the page's JavaScript stopped answering; the page was closed")
        }
    }

    // MARK: app_browse_debug

    /// The cookie names (never values) the store would send to `url`: how a bot tells whether the person has a
    /// session there.
    static func cookieNames(store: WKWebsiteDataStore, url: URL) async -> [String] {
        let all = await store.httpCookieStore.allCookies()
        return Array(Set(RelayAppNativeCookies.matching(all, for: url).map { $0.name })).sorted()
    }

    /// The values of the cookies `store` would send to any of `urls` (only to take them out of what a bot reads).
    static func cookieValues(store: WKWebsiteDataStore, urls: [URL]) async -> [String] {
        let all = await store.httpCookieStore.allCookies()
        var values = Set<String>()
        for url in urls {
            for cookie in RelayAppNativeCookies.matching(all, for: url) where cookie.value.count >= 6 {
                values.insert(cookie.value)
                // A page often logs a value decoded (`%3D` as `=`): take that spelling out too.
                if let decoded = cookie.value.removingPercentEncoding, decoded != cookie.value, decoded.count >= 6 {
                    values.insert(decoded)
                }
            }
        }
        // The longest first, so a value inside another is not left half-replaced.
        return values.sorted { $0.count > $1.count }
    }

    /// `text` with every one of `secrets` replaced by `[cookie]`: a site's console or page can print a cookie's value
    /// (Ozon logs its `xcid`), and a bot never reads one (owner's rule: names and counts only).
    nonisolated static func scrub(_ text: String, secrets: [String]) -> String {
        var out = text
        for secret in secrets where !secret.isEmpty && out.contains(secret) {
            out = out.replacingOccurrences(of: secret, with: "[cookie]")
        }
        // Best effort beyond the session's own cookies: anything shaped like a JWT (an access token in storage or a
        // page's state) is not shown either.
        if out.contains("eyJ") {
            out = out.replacingOccurrences(of: "eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{4,}", with: "[token]", options: .regularExpression)
        }
        return out
    }

    nonisolated static func cookieSummary(_ names: [String]) -> [String: Any] {
        return ["count": names.count, "names": Array(names.prefix(40))]
    }

    /// `app_browse_debug` (docs/relay-agent-browser.md, "Debugging an app's data refresh"): a hidden-tab browse on
    /// this phone now, as the app would run it (`appId`'s pages and limits, its activity log with origin `debug`), and
    /// what a bot needs to see why it fails: the outcome and its fields, timings per phase, whether `waitFor` matched,
    /// the page's text and console, the session's cookie names before and after (never values), and a picture of the
    /// hidden page. `interactive` defaults to false: the person sees nothing unless the bot asks for it.
    public func debugBrowse(appId: String, url raw: String, waitFor: String?, fn: String?, session: String?, interactive: Bool, timeoutMs: Double, screenshot: Bool) async -> (report: [String: Any], jpeg: Data?) {
        let started = Date()
        var descriptor: [String: Any] = [
            "url": raw,
            "fn": (fn?.isEmpty == false ? fn : nil) ?? "() => null",
            "timeout": max(1000.0, min(120000.0, timeoutMs)),
            "interactive": interactive,
            "show": false,
            "world": "page"
        ]
        if let session, !session.isEmpty {
            descriptor["session"] = session
        }
        if let waitFor, !waitFor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            descriptor["waitFor"] = RelayAppNative.waitForDescriptor(waitFor)
        }
        var cookiesBefore: [String]?
        if let url = URL(string: raw), url.host != nil, session != "isolated", let environment = self.environment {
            cookiesBefore = await RelayAppNative.cookieNames(store: environment.dataStore(url), url: url)
        }
        var text = ""
        var console: [[String: String]] = []
        var cookiesAfter: [String]?
        var secrets: [String] = []
        var userAgent = ""
        var finalURL: URL?
        var jpeg: Data?
        let outcome = await self.browse(appId: appId, descriptor: descriptor, origin: "debug", debugConsole: true) { page, _ in
            console = page.consoleLines
            finalURL = page.webView.url
            // Every read is bounded, and none is tried on a page that crashed or froze: the run must give its hidden
            // page back whatever the page does.
            let readable = page.isReadable
            if readable {
                text = await page.evaluate("const b = document.body; return b ? (b.innerText || '').slice(0, 4000) : '';", world: RelayAppHiddenPage.isolatedWorld) as? String ?? ""
                userAgent = await page.evaluate("return navigator.userAgent", world: RelayAppHiddenPage.isolatedWorld) as? String ?? ""
            }
            if let url = page.webView.url ?? URL(string: raw), url.host != nil {
                cookiesAfter = await RelayAppNative.cookieNames(store: page.webView.configuration.websiteDataStore, url: url)
            }
            secrets = await RelayAppNative.cookieValues(store: page.webView.configuration.websiteDataStore, urls: [page.webView.url, URL(string: raw)].compactMap { $0 }.filter { $0.host != nil })
            if screenshot, readable {
                jpeg = await page.screenshotJPEG(timeout: 3.0)
            }
            return secrets
        }
        let answer = (try? JSONSerialization.jsonObject(with: outcome.response.body)) as? [String: Any] ?? [:]
        var report = RelayAppNative.debugReport(answer: answer, trace: outcome.trace, requestURL: raw, finalURL: finalURL?.absoluteString, text: text, console: console, cookiesBefore: cookiesBefore, cookiesAfter: cookiesAfter, totalMs: Int(Date().timeIntervalSince(started) * 1000.0), secrets: secrets)
        report["user_agent"] = userAgent.isEmpty ? (self.cachedUserAgent ?? "") : userAgent
        report["app"] = appId
        return (report, jpeg)
    }

    /// The debug run's report from the browse's answer and trace (pure: tested in RelayAppsCoreTests).
    nonisolated static func debugReport(answer: [String: Any], trace: BrowseTrace, requestURL: String, finalURL: String?, text: String, console: [[String: String]], cookiesBefore: [String]?, cookiesAfter: [String]?, totalMs: Int, secrets: [String] = []) -> [String: Any] {
        let ok = answer["ok"] as? Bool ?? false
        let clean = { (value: String) in RelayAppNative.scrub(value, secrets: secrets) }
        var report: [String: Any] = [
            "outcome": ok ? "ok" : (answer["error"] as? String ?? "failed"),
            // Without query or fragment (an OAuth redirect carries a code or a token there), as the activity log.
            "url": RelayAppActivityLog.redact(clean((answer["url"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? finalURL ?? requestURL)),
            "requested_url": RelayAppActivityLog.redact(requestURL),
            "status": answer["status"] ?? 0,
            "title": clean(answer["title"] as? String ?? ""),
            "blockers": answer["blockers"] ?? [String](),
            "session": answer["session"] ?? "shared",
            // Scrubbed before it is cut, so a value at the cut is never left half there.
            "text": String(clean(text).prefix(2000)),
            "console": Array(console.prefix(50)).map { line in line.mapValues { clean($0) } }
        ]
        if !ok {
            report["message"] = clean(answer["message"] as? String ?? "")
            report["phase"] = answer["phase"] ?? trace.phase
        }
        if !trace.challenge.isEmpty {
            report["challenge_seen"] = trace.challenge
        }
        report["wait_for_matched"] = trace.waitForMatched.map { $0 as Any } ?? NSNull()
        var timings: [String: Any] = ["total_ms": totalMs]
        timings["load_ms"] = trace.loadMs
        timings["settle_ms"] = trace.settleMs
        timings["wait_ms"] = trace.waitMs
        timings["run_ms"] = trace.runMs
        timings["person_ms"] = answer["person_ms"]
        report["timings"] = timings
        if ok, let value = answer["value"] {
            if let data = try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed]), var json = String(data: data, encoding: .utf8) {
                json.removeFirst()
                json.removeLast()
                json = clean(json)
                report["value"] = json.count > 4000 ? String(json.prefix(4000)) + "…" : json
            }
        }
        var cookies: [String: Any] = ["host": URL(string: requestURL)?.host ?? ""]
        cookies["before"] = cookiesBefore.map { RelayAppNative.cookieSummary($0) } ?? ["count": 0, "names": [String](), "note": "isolated session: nothing from the person's"]
        if let cookiesAfter {
            cookies["after"] = RelayAppNative.cookieSummary(cookiesAfter)
        }
        report["cookies"] = cookies
        return report
    }

    /// `body`, or `"timeout"` after `seconds` (the body's task is cancelled).
    static func withTimeout(_ seconds: TimeInterval, _ body: @escaping @MainActor () async -> String?) async -> String? {
        return await withTaskGroup(of: String??.self) { group in
            group.addTask { @MainActor in
                return .some(await body())
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return .some("timeout")
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? nil
        }
    }

    func debugState() -> [String: Any] {
        return [
            "pages": self.pages.map { page -> [String: Any] in
                return [
                    "app": page.appId, "keep": page.key ?? "", "busy": page.busy, "url": page.webView.url?.absoluteString ?? "",
                    "idle_s": Int(Date().timeIntervalSince(page.lastUsed)), "in_window": page.webView.window != nil,
                    "frame": "\(Int(page.webView.frame.width))x\(Int(page.webView.frame.height))", "holder_alpha": page.holder.alpha
                ]
            },
            "stats": self.stats,
            "log": self.log,
            "userAgent": self.cachedUserAgent ?? ""
        ]
    }
}

/// The browser's cookies for `relay.fetch`: read before every request and redirect hop, written from every
/// response's Set-Cookie (the store is the one Relay's browser and `relay.browse` use, so a session stays one).
@MainActor
final class RelayAppNativeCookies {
    let store: WKHTTPCookieStore

    init(store: WKHTTPCookieStore) {
        self.store = store
    }

    /// The Cookie header the browser would send to `url` (a top-level navigation: SameSite does not hold any back).
    func header(for url: URL) async -> String? {
        let all = await self.store.allCookies()
        let matching = RelayAppNativeCookies.matching(all, for: url)
        guard !matching.isEmpty else {
            return nil
        }
        return matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    nonisolated static func matching(_ all: [HTTPCookie], for url: URL) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else {
            return []
        }
        let path = url.path.isEmpty ? "/" : url.path
        let secure = url.scheme?.lowercased() == "https" || host == "localhost" || host == "127.0.0.1"
        let now = Date()
        return all.filter { cookie in
            if let expires = cookie.expiresDate, expires < now {
                return false
            }
            if cookie.isSecure && !secure {
                return false
            }
            var domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") {
                domain.removeFirst()
                if !(host == domain || host.hasSuffix("." + domain)) {
                    return false
                }
            } else if host != domain {
                return false
            }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            if path != cookiePath {
                guard path.hasPrefix(cookiePath), cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/") else {
                    return false
                }
            }
            return true
        }.sorted { $0.path.count > $1.path.count }
    }

    /// Saves the response's Set-Cookie headers; an expired cookie deletes the stored one. Returns how many changed.
    func save(headers: [String: String], url: URL) async -> Int {
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard !parsed.isEmpty else {
            return 0
        }
        let now = Date()
        var existing: [HTTPCookie]?
        for cookie in parsed {
            if let expires = cookie.expiresDate, expires <= now {
                if existing == nil {
                    existing = await self.store.allCookies()
                }
                for old in existing ?? [] where old.name == cookie.name && old.domain.lowercased() == cookie.domain.lowercased() && old.path == cookie.path {
                    await self.store.deleteCookie(old)
                }
            } else {
                await self.store.setCookie(cookie)
            }
        }
        return parsed.count
    }
}

/// One `relay.fetch` request's redirects: cookies saved and sent again at every hop, the redirect mode honoured.
final class RelayAppFetchDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let mode: String
    let cookies: RelayAppNativeCookies?
    private let lock = NSLock()
    private var _redirects: [String] = []
    private var _refused: String?
    private var _saved = 0

    init(mode: String, cookies: RelayAppNativeCookies?) {
        self.mode = mode
        self.cookies = cookies
    }

    private func locked(_ body: () -> Void) {
        self.lock.lock()
        body()
        self.lock.unlock()
    }

    var redirects: [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self._redirects
    }

    var refusedRedirect: String? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self._refused
    }

    var cookiesSaved: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self._saved
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, item in
            if let key = item.key as? String, let value = item.value as? String {
                result[key] = value
            }
        }
        let from = response.url
        let cookies = self.cookies
        if let from, let cookies {
            let saved = await cookies.save(headers: headers, url: from)
            self.locked { self._saved += saved }
        }
        switch self.mode {
        case "manual":
            // The 3xx response itself is the answer.
            return nil
        case "error":
            self.locked { self._refused = request.url?.absoluteString ?? "?" }
            task.cancel()
            return nil
        default:
            break
        }
        var next = request
        next.setValue(nil, forHTTPHeaderField: "Cookie")
        if let url = next.url, let cookies, let header = await cookies.header(for: url) {
            next.setValue(header, forHTTPHeaderField: "Cookie")
        }
        self.locked { self._redirects.append(next.url?.absoluteString ?? "") }
        return next
    }
}

/// A web view off screen for `relay.browse`: on the browser's data store (the person's sign-ins; or, for
/// `session: 'isolated'`, a clean store of its own), with the browser's user agent, in the window's hierarchy (WebKit
/// throttles pages outside one): inside a 1 pt holder at the bottom of the root container, alpha 0.01, no touches,
/// hidden from accessibility (the pattern of `WebProxyCarrierWindowHost`). The web view itself has a phone's size, so
/// pages lay out as on screen. It is never a visible tab's web view and never takes focus or navigates one: the
/// person's tabs only share its cookies and storage.
@MainActor
final class RelayAppHiddenPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let isolatedWorld = WKContentWorld.world(name: "relay-app-browse")
    static let consoleHandler = "relayHiddenConsole"

    let appId: String
    let key: String?
    let session: RelayAppNative.BrowseRequest.Session
    let webView: WKWebView
    let holder: UIView
    let agent: AgentPage
    var busy = false
    var lastUsed = Date()
    /// The address the page was last asked to load (its original, before redirects).
    private(set) var loadedURL: URL?
    /// The main frame's HTTP status.
    private(set) var status: Int?
    private(set) var crashed = false
    /// Closed after the call (frozen, crashed).
    var isBroken = false
    /// `app_browse_debug`: what the page wrote to its console (and its uncaught errors) while the call ran.
    private(set) var consoleLines: [[String: String]] = []
    private let capturesConsole: Bool
    private var loadContinuation: CheckedContinuation<String?, Never>?

    /// `configure`: a background tab's additions to the configuration before the web view is made (its media rules,
    /// scripts and handlers, `RelayAppBackgroundTabs`).
    init(appId: String, key: String?, session: RelayAppNative.BrowseRequest.Session = .shared, dataStore: WKWebsiteDataStore, applicationName: String, host: UIView?, captureConsole: Bool = false, configure: (@MainActor (WKWebViewConfiguration) -> Void)? = nil) {
        self.appId = appId
        self.key = key
        self.session = session
        self.capturesConsole = captureConsole
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        let consoleProxy = RelayHiddenConsoleProxy()
        if captureConsole {
            // Only for a bot's debug run: the site's console calls and uncaught errors, each line capped.
            let controller = WKUserContentController()
            controller.add(consoleProxy, name: RelayAppHiddenPage.consoleHandler)
            controller.addUserScript(WKUserScript(source: RelayAppHiddenPage.consoleScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            configuration.userContentController = controller
        }
        configuration.applicationNameForUserAgent = applicationName
        configuration.allowsInlineMediaPlayback = true
        // A hidden page never plays sound by itself.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configure?(configuration)
        let size = host?.window?.bounds.size ?? host?.bounds.size ?? CGSize(width: 390.0, height: 844.0)
        self.webView = WKWebView(frame: CGRect(origin: .zero, size: CGSize(width: max(320.0, size.width), height: max(480.0, size.height))), configuration: configuration)
        self.holder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
        self.agent = AgentPage(webView: self.webView)
        super.init()
        consoleProxy.page = self
        self.webView.navigationDelegate = self
        self.webView.uiDelegate = self
        self.webView.isUserInteractionEnabled = false
        self.webView.isAccessibilityElement = false
        self.webView.accessibilityElementsHidden = true
        self.webView.allowsLinkPreview = false
        if #available(iOS 16.4, *) {
            self.webView.isInspectable = true
        }
        self.holder.clipsToBounds = true
        self.holder.isUserInteractionEnabled = false
        self.holder.accessibilityElementsHidden = true
        self.holder.alpha = 0.01
        self.holder.addSubview(self.webView)
        if let host {
            host.insertSubview(self.holder, at: 0)
        } else if let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.windows.first(where: \.isKeyWindow) }).first {
            window.insertSubview(self.holder, at: 0)
        }
    }

    func close() {
        self.finishLoad("closed")
        self.webView.stopLoading()
        if self.capturesConsole {
            self.webView.configuration.userContentController.removeScriptMessageHandler(forName: RelayAppHiddenPage.consoleHandler)
        }
        self.webView.navigationDelegate = nil
        self.webView.uiDelegate = nil
        self.webView.removeFromSuperview()
        self.holder.removeFromSuperview()
    }

    /// Loads `url` and waits for it: nil when it finished, `timeout` when it was still loading after `timeout`
    /// (the caller goes on: such pages often have their content), else why it failed.
    func load(_ url: URL, timeout: TimeInterval) async -> String? {
        self.finishLoad("replaced")
        self.loadedURL = url
        self.status = nil
        return await withCheckedContinuation { continuation in
            self.loadContinuation = continuation
            self.webView.load(URLRequest(url: url))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.5, timeout) * 1_000_000_000))
                self?.finishLoad("timeout")
            }
        }
    }

    private func finishLoad(_ outcome: String?) {
        guard let continuation = self.loadContinuation else {
            return
        }
        self.loadContinuation = nil
        continuation.resume(returning: outcome)
    }

    enum RunOutcome: Sendable {
        case value(String)
        case failed(code: String, message: String, stack: String)
        case frozen
    }

    static func functionExpression(_ source: String) -> String {
        return "(\n\(source)\n)"
    }

    /// Runs `source` (a function's source) as an async function with `args` in the main frame and `world`; its
    /// value as JSON text.
    func run(_ source: String, args: [Any], world: WKContentWorld, timeout: TimeInterval) async -> RunOutcome {
        let ms = Int(timeout * 1000.0)
        let body = """
        const __relayFn = \(RelayAppHiddenPage.functionExpression(source));
        const __relayRun = async () => {
          try {
            const v = await __relayFn(...__relayArgs);
            let s;
            try { s = JSON.stringify(v === undefined ? null : v); } catch (e) { return {error: 'not_serializable', message: 'the value cannot be JSON: ' + String(e && e.message || e)}; }
            return {value: s === undefined ? 'null' : s};
          } catch (e) {
            return {error: 'script_error', message: String(e && e.message || e), stack: String(e && e.stack || '')};
          }
        };
        return await Promise.race([__relayRun(), new Promise((r) => setTimeout(() => r({error: 'timeout', message: 'fn did not finish within \(ms) ms'}), \(ms)))]);
        """
        let once = RelayOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<RunOutcome, Never>) in
            self.webView.callAsyncJavaScript(body, arguments: ["__relayArgs": args], in: nil, in: world) { result in
                let outcome = RelayAppHiddenPage.outcome(result)
                MainActor.assumeIsolated {
                    once.run { continuation.resume(returning: outcome) }
                }
            }
            Task { @MainActor in
                // Past the script's own timeout: its JavaScript is stuck (a busy loop).
                try? await Task.sleep(nanoseconds: UInt64((timeout + 3.0) * 1_000_000_000))
                once.run { continuation.resume(returning: .frozen) }
            }
        }
    }

    nonisolated static func outcome(_ result: Result<Any, Error>) -> RunOutcome {
        switch result {
        case let .success(value):
            guard let object = value as? [String: Any] else {
                return .failed(code: "script_error", message: "no answer from the page", stack: "")
            }
            if let json = object["value"] as? String {
                return .value(json)
            }
            return .failed(code: object["error"] as? String ?? "script_error", message: object["message"] as? String ?? "failed", stack: object["stack"] as? String ?? "")
        case let .failure(error):
            let info = (error as NSError).userInfo
            let message = info["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            return .failed(code: "script_error", message: message, stack: "")
        }
    }

    static let consoleScript = """
    (function () {
      if (window.__relayConsoleHooked) return;
      window.__relayConsoleHooked = true;
      const post = (level, args) => {
        try {
          const text = Array.from(args).map((a) => {
            try { return typeof a === 'string' ? a : (a instanceof Error ? a.name + ': ' + a.message : JSON.stringify(a)); } catch (e) { return String(a); }
          }).join(' ');
          window.webkit.messageHandlers.relayHiddenConsole.postMessage({level: level, text: String(text).slice(0, 300)});
        } catch (e) {}
      };
      ['log', 'info', 'warn', 'error', 'debug'].forEach((level) => {
        const original = console[level];
        console[level] = function () { post(level, arguments); return original.apply(this, arguments); };
      });
      window.addEventListener('error', (e) => post('error', ['uncaught: ' + (e.message || '') + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : '')]));
      window.addEventListener('unhandledrejection', (e) => post('error', ['unhandled rejection: ' + String(e.reason && e.reason.message || e.reason)]));
    })();
    """

    func addConsoleLine(_ body: Any) {
        guard let object = body as? [String: Any], self.consoleLines.count < 50 else {
            return
        }
        let level = object["level"] as? String ?? "log"
        let text = String((object["text"] as? String ?? "").prefix(300))
        self.consoleLines.append(["level": level, "text": text])
    }

    /// What a bot check looks like now, read in the isolated world (the site's script cannot fake or see it).
    static let challengeProbe = """
    const b = document.body;
    const text = b ? (b.innerText || '') : '';
    const sample = (document.title || '') + ' ' + text.slice(0, 3000);
    const words = /just a moment|checking your browser|verify (that )?you are (a )?human|are you a robot|attention required|access denied|доступ ограничен|подтвердите,? что вы не робот|вы не робот|проверка браузера|antibot/i.test(sample);
    // A captcha the person would have to solve: a visible frame of a captcha service. reCAPTCHA v3's invisible frame
    // and its badge sit on ordinary pages and are not a check (as PageScript's captchaOnScreen and Android).
    const frames = Array.from(document.querySelectorAll('iframe')).filter((f) => {
      const src = f.src || '';
      if (!/recaptcha|hcaptcha|challenges\\.cloudflare|turnstile|smartcaptcha|captcha/i.test(src)) return false;
      if (/size=invisible/i.test(src) || f.closest('.grecaptcha-badge')) return false;
      const r = f.getBoundingClientRect();
      const st = getComputedStyle(f);
      return r.width >= 40 && r.height >= 40 && st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || 1) > 0.05;
    }).length;
    return {len: text.length, words: words, frames: frames};
    """

    /// `body` run as an async function in `world`, or nil after `timeout` (a page whose JavaScript is stuck never
    /// answers, and a call that waits for it would hold its hidden page forever).
    func evaluate(_ body: String, arguments: [String: Any] = [:], world: WKContentWorld, timeout: TimeInterval = 2.0) async -> Any? {
        let once = RelayOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            self.webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
                let value: Any? = (try? result.get()).flatMap { $0 }
                MainActor.assumeIsolated {
                    once.run { continuation.resume(returning: value) }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                once.run { continuation.resume(returning: nil) }
            }
        }
    }

    /// The page as JPEG, or nil after `timeout`.
    func screenshotJPEG(timeout: TimeInterval = 3.0) async -> Data? {
        let once = RelayOnce()
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        configuration.snapshotWidth = NSNumber(value: Double(min(600.0, self.webView.bounds.width)))
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            self.webView.takeSnapshot(with: configuration) { image, _ in
                let data = image?.jpegData(compressionQuality: 0.6)
                MainActor.assumeIsolated {
                    once.run { continuation.resume(returning: data) }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                once.run { continuation.resume(returning: nil) }
            }
        }
    }

    /// Whether the page can still be read (not crashed, broken or frozen).
    var isReadable: Bool {
        return !self.crashed && !self.isBroken && !self.agent.isFrozen
    }

    /// The `challenge` (and `captcha`) blockers the page shows now (`RelayAppNative.challengeBlockers`).
    func challenge() async -> [String] {
        guard let value = await self.evaluate(RelayAppHiddenPage.challengeProbe, world: RelayAppHiddenPage.isolatedWorld) as? [String: Any] else {
            return []
        }
        return RelayAppNative.challengeBlockers(status: self.status, textLength: (value["len"] as? NSNumber)?.intValue ?? 0, wording: value["words"] as? Bool ?? false, captchaFrames: (value["frames"] as? NSNumber)?.intValue ?? 0)
    }

    /// Whether `waitFor` holds now.
    func check(_ waitFor: RelayAppNative.BrowseRequest.WaitFor, args: [Any], world: WKContentWorld) async -> Bool {
        let body: String
        var arguments: [String: Any] = ["__relayArgs": args]
        switch waitFor {
        case let .selector(selector):
            body = "try { return !!document.querySelector(__relaySelector); } catch (e) { return false; }"
            arguments["__relaySelector"] = selector
        case let .function(source):
            body = "try { return !!(await \(RelayAppHiddenPage.functionExpression(source))(...__relayArgs)); } catch (e) { return false; }"
        }
        return await self.evaluate(body, arguments: arguments, world: world, timeout: 3.0) as? Bool ?? false
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        self.finishLoad(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled {
            return
        }
        self.finishLoad(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled {
            // Replaced by another navigation (a redirect by script): wait for that one.
            return
        }
        self.finishLoad(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        // Never another app (itms, tel, a custom scheme) from a hidden page.
        decisionHandler(["http", "https", "about", "data", "blob"].contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
            self.status = http.statusCode
        }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        self.crashed = true
        self.isBroken = true
        self.finishLoad("the page's web content process ended")
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // A new window (target=_blank, window.open) opens in the same hidden page.
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

/// The hidden page's console handler; weak to the page (the content controller retains its handlers).
final class RelayHiddenConsoleProxy: NSObject, WKScriptMessageHandler {
    weak var page: RelayAppHiddenPage?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            self.page?.addConsoleLine(message.body)
        }
    }
}

/// Runs its body once: the first of a callback and a timer wins.
@MainActor
final class RelayOnce {
    private var done = false

    func run(_ body: () -> Void) {
        guard !self.done else { return }
        self.done = true
        body()
    }
}
