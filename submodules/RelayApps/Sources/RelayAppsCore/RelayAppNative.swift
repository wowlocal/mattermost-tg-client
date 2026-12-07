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
/// web view on the browser's data store, a function run in it). The page reaches them through its scheme handler:
/// `POST /__relay/fetch`, `/__relay/browse`, `/__relay/browse/close`. No permission: the apps are the person's own
/// tools, written by bots they chat with.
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
    /// Recent calls (DEBUG state).
    private(set) var log: [String] = []
    private(set) var stats: [String: Int] = [:]

    private var memoryObserver: NSObjectProtocol?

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
            }
        }
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 80 {
            self.log.removeFirst(self.log.count - 80)
        }
    }

    // MARK: Routing

    /// Answers `POST /__relay/fetch`, `/__relay/browse` and `/__relay/browse/close` of app `appId`.
    func respond(appId: String, path: String, request: URLRequest) async -> RelayAppPage.Response {
        guard request.httpMethod?.uppercased() == "POST" else {
            return RelayAppNative.failure(405, "bad_args", "\(path) takes POST (use relay.fetch / relay.browse)")
        }
        let body = RelayAppNative.body(of: request)
        switch path {
        case "/__relay/fetch":
            guard let raw = request.value(forHTTPHeaderField: "X-Relay-Request"), let data = Data(base64Encoded: raw), let descriptor = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return RelayAppNative.failure(400, "bad_args", "no request descriptor (X-Relay-Request)")
            }
            return await self.fetch(appId: appId, descriptor: descriptor, body: body)
        case "/__relay/browse":
            guard let body, let descriptor = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                return RelayAppNative.failure(400, "bad_args", "the body must be the browse descriptor as JSON")
            }
            return await self.browse(appId: appId, descriptor: descriptor)
        case "/__relay/browse/close":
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

    func fetch(appId: String, descriptor: [String: Any], body: Data?) async -> RelayAppPage.Response {
        let started = Date()
        guard let raw = descriptor["url"] as? String, let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else {
            return RelayAppNative.failure(400, "invalid_url", "relay.fetch needs an absolute http(s) URL, got \((descriptor["url"] as? String).map { "\"\($0.prefix(200))\"" } ?? "none")")
        }
        if let refusal = await self.environment?.siteLease?(url) {
            return RelayAppNative.failure(409, "site_in_cloud", refusal)
        }
        let method = ((descriptor["method"] as? String) ?? "GET").uppercased()
        let redirectMode = (descriptor["redirect"] as? String) ?? "follow"
        let withCookies = (descriptor["credentials"] as? String) != "omit"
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
            return RelayAppNative.failure(502, code, message, extra: ["url": url.absoluteString, "url_error": urlError?.code.rawValue ?? 0])
        }
        guard let http = response as? HTTPURLResponse else {
            return RelayAppNative.failure(502, "network", "not an HTTP response")
        }
        if Int64(data.count) > RelayAppNative.maxResponseBytes {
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
        return RelayAppPage.Response(status: 200, headers: [
            "Content-Type": "application/octet-stream",
            "X-Relay-Meta": metaData.base64EncodedString()
        ], body: data)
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
            personTimeout: ms("personTimeout", 600000.0, 5000.0, 1800000.0)
        ))
    }

    func browse(appId: String, descriptor: [String: Any]) async -> RelayAppPage.Response {
        let request: BrowseRequest
        switch RelayAppNative.parseBrowse(descriptor) {
        case let .success(value):
            request = value
        case let .failure(response):
            return response
        }
        let started = Date()
        if let url = request.url, let refusal = await self.environment?.siteLease?(url) {
            return RelayAppNative.failure(200, "site_in_cloud", refusal)
        }
        guard let page = await self.acquire(appId: appId, request: request, deadline: started.addingTimeInterval(request.timeout)) else {
            if Task.isCancelled {
                return RelayAppNative.failure(499, "cancelled", "the app stopped waiting")
            }
            return RelayAppNative.failure(200, "timeout", "no hidden page became free within the timeout (at most \(RelayAppNative.maxPages) at once)")
        }
        let response = await self.browse(on: page, appId: appId, request: request, started: started)
        page.busy = false
        page.lastUsed = Date()
        if request.keep == nil || page.isBroken {
            self.close(page)
        }
        self.scheduleSweep()
        return response
    }

    private func acquire(appId: String, request: BrowseRequest, deadline: Date) async -> RelayAppHiddenPage? {
        while !Task.isCancelled {
            for broken in self.pages where broken.isBroken && !broken.busy {
                self.close(broken)
            }
            if let key = request.keep, let page = self.pages.first(where: { $0.appId == appId && $0.key == key }) {
                if !page.busy {
                    page.busy = true
                    return page
                }
            } else if request.keep != nil, request.url == nil {
                // A follow-up call on a kept page that is gone (closed, expired).
                return nil
            } else if self.pages.count < RelayAppNative.maxPages {
                guard let url = request.url, let environment = self.environment else {
                    return nil
                }
                let page = RelayAppHiddenPage(appId: appId, key: request.keep, dataStore: environment.dataStore(url), applicationName: environment.applicationNameForUserAgent, host: environment.hostView())
                page.busy = true
                self.pages.append(page)
                return page
            } else if let idle = self.pages.filter({ !$0.busy }).min(by: { $0.lastUsed < $1.lastUsed }) {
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
        if blockers.contains("captcha") {
            return "Solve the check on \(host) so \(appName) can read the page."
        }
        if blockers.contains("payment") {
            return "\(host) shows a payment step; finish or close it."
        }
        return "\(appName) asked to show you this page."
    }

    private func browse(on page: RelayAppHiddenPage, appId: String, request: BrowseRequest, started: Date) async -> RelayAppPage.Response {
        var deadline = started.addingTimeInterval(request.timeout)
        func remaining() -> TimeInterval {
            return max(0.5, deadline.timeIntervalSinceNow)
        }
        var extra: [String: Any] = [:]
        func fail(_ code: String, _ message: String, blockers: [String]? = nil, more: [String: Any] = [:]) -> RelayAppPage.Response {
            var object = extra
            object["url"] = page.webView.url?.absoluteString ?? request.url?.absoluteString ?? ""
            if let blockers {
                object["blockers"] = blockers
            }
            for (key, value) in more {
                object[key] = value
            }
            self.count("browse.\(code)")
            self.note("browse \(appId) \(request.url?.host ?? page.key ?? "") → \(code): \(message)")
            return RelayAppNative.failure(200, code, message, extra: object)
        }

        let reused = page.loadedURL != nil
        if let url = request.url, page.loadedURL != url || request.reload {
            let failure = await page.load(url, timeout: remaining())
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
        await page.agent.waitForSettle(quietMs: 350, timeout: min(8.0, remaining()))

        let world: WKContentWorld = request.isolated ? RelayAppHiddenPage.isolatedWorld : .page
        var showPending = request.show
        var personRounds = 0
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
            }
            let blockers = satisfied && request.waitFor != nil ? [] : await page.agent.blockers()
            if page.agent.isFrozen {
                return fail("page_frozen", "the page's JavaScript stopped answering")
            }
            if showPending || !blockers.isEmpty {
                if personRounds >= 1 {
                    return fail("needs_person", "the page still needs the person (\(blockers.joined(separator: ", "))) after they had it", blockers: blockers)
                }
                if !request.interactive && !showPending {
                    return fail("needs_person", "the page needs the person: \(blockers.joined(separator: ", ")) (interactive: false)", blockers: blockers)
                }
                guard let environment = self.environment, let shown = page.webView.url ?? request.url ?? page.loadedURL else {
                    return fail("needs_person", "the page needs the person: \(blockers.joined(separator: ", "))", blockers: blockers)
                }
                showPending = false
                personRounds += 1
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
                        break
                    }
                    ticks += 1
                    if ticks % 6 == 0, personRounds == 0, !(await page.agent.blockers()).isEmpty {
                        continue outer
                    }
                }
                if !satisfied {
                    let what: String
                    switch waitFor {
                    case let .selector(selector):
                        what = "no element matches \(selector)"
                    case .function:
                        what = "waitFor never returned a truthy value"
                    }
                    return fail("wait_timeout", "\(what) within the timeout", blockers: await page.agent.blockers())
                }
            }
            break
        }

        let outcome = await page.run(request.source, args: request.args, world: world, timeout: remaining())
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

/// A web view off screen for `relay.browse`: on the browser's data store (the person's sign-ins), with the
/// browser's user agent, in the window's hierarchy (WebKit throttles pages outside one): inside a 1 pt holder at the
/// bottom of the root container, alpha 0.01, no touches, hidden from accessibility (the pattern of
/// `WebProxyCarrierWindowHost`). The web view itself has a phone's size, so pages lay out as on screen.
@MainActor
final class RelayAppHiddenPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let isolatedWorld = WKContentWorld.world(name: "relay-app-browse")

    let appId: String
    let key: String?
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
    private var loadContinuation: CheckedContinuation<String?, Never>?

    init(appId: String, key: String?, dataStore: WKWebsiteDataStore, applicationName: String, host: UIView?) {
        self.appId = appId
        self.key = key
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = applicationName
        configuration.allowsInlineMediaPlayback = true
        // A hidden page never plays sound by itself.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let size = host?.window?.bounds.size ?? host?.bounds.size ?? CGSize(width: 390.0, height: 844.0)
        self.webView = WKWebView(frame: CGRect(origin: .zero, size: CGSize(width: max(320.0, size.width), height: max(480.0, size.height))), configuration: configuration)
        self.holder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
        self.agent = AgentPage(webView: self.webView)
        super.init()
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
        let value = try? await self.webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: world)
        return value as? Bool ?? false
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
