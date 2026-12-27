#if canImport(WebKit)
import Foundation
import WebKit

/// The WebKit half of the hand-off (ported from the prototype's Transfer.swift and AutoSync.swift): reads a task page's
/// state for the sync, installs the sync hooks, fences a page, and applies the cloud's final state into a page with the
/// merges (CloudMerge) and the import filter. The page-side code is CloudScripts. Values are secrets: nothing here
/// logs one; results carry names and counts.
@MainActor
public enum CloudTransfer {
    /// Read only the existing page-profile allowlist, without opening the task URL or using a site store.
    public static func startProfile(applicationName: String, viewport: CGSize = .zero) async -> CloudJSON? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if !applicationName.isEmpty {
            config.applicationNameForUserAgent = applicationName
        }
        let blank = WKWebView(frame: CGRect(origin: .zero, size: viewport), configuration: config)
        if viewport.width >= 640 {
            // Let WebKit select its normal tablet content mode on a non-network document.
            await CloudNavigationWaiter.load(blank, until: URL(string: "about:blank"), timeout: 0.6) {
                blank.loadHTMLString("<!doctype html><title>Relay</title>", baseURL: nil)
            }
        }
        let data = try? await blank.evaluateJavaScript(CloudScripts.deviceProfileExpression)
        return CloudDeviceProfile.collect(data)
    }

    static func js(_ webView: WKWebView, _ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        return try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
    }

    /// transfer.js `dump(opts)` in the page's main world; empty when the page refused it.
    public static func dump(_ webView: WKWebView, storage: Bool = true, big: Bool, pageState: Bool = true, deviceProfile: Bool = false) async -> [String: Any] {
        guard let text = await dumpText(webView, big: big, pageState: pageState, deviceProfile: deviceProfile) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    fileprivate static func dumpText(_ webView: WKWebView, big: Bool, pageState: Bool = true, deviceProfile: Bool = false,
                                     returning: Bool = false, tabs: Int = 1) async -> String? {
        var options: [String: Any] = [:]
        if !big {
            options["idb"] = false
            options["cache"] = false
        }
        if !pageState {
            options["page"] = false
        }
        if returning && big {
            options["room"] = CloudReturnUpload.storageRoom(tabs: tabs)
        }
        // The signature is the signed-in check's: pageSignature() plus the generic signals the cloud computes the same
        // way (CloudScripts.genericSignalsBody, handoff.py's GENERIC_SIGNALS), so the takeover compares like with like.
        let profile = deviceProfile ? "d.deviceProfile = " + CloudScripts.deviceProfileExpression + "; " : ""
        let body = CloudScripts.transfer + "\nconst d = await __relayT.dump(opts); d.signature = " + CloudScripts.phoneSignatureExpression + "; "
            + "try { d.viewport = {width: innerWidth, height: innerHeight, hidden: document.hidden}; } catch (_) {} "
            + profile + """
            const text = JSON.stringify(d);
            if (text.length > maxBytes) {
                let units = 0;
                for (const key of ['localStorage','sessionStorage','indexedDB','cacheStorage']) {
                    units += JSON.stringify(d[key] || {}).length;
                    if (units > maxBytes) return '{"storageTooLarge":true}';
                }
            }
            return text;
            """
        // A single string avoids thousands of Foundation objects being
        // bridged on the UI executor. Byte accounting still runs in Swift.
        return (try? await CloudTransfer.js(webView, body, ["opts": options, "maxBytes": returning ? CloudReturnUpload.maximumBytes : CloudBudget.shadowLimit])) as? String
    }

    // MARK: The sync hooks

    private static let controllersWithHooks = NSHashTable<WKUserContentController>.weakObjects()

    /// Installs the sync hooks (document start, main frame, page world) and the message handler on the page's content
    /// controller, once; and runs them now in the loaded document.
    public static func installSyncHooks(on webView: WKWebView, handler: WKScriptMessageHandler) {
        let controller = webView.configuration.userContentController
        if !CloudTransfer.controllersWithHooks.contains(controller) {
            CloudTransfer.controllersWithHooks.add(controller)
            controller.add(handler, contentWorld: .page, name: CloudScripts.syncHandlerName)
            if !controller.userScripts.contains(where: { $0.source.hasPrefix(CloudScripts.syncHooksMarker) }) {
                controller.addUserScript(WKUserScript(source: CloudScripts.syncHooks, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
            }
        }
        webView.evaluateJavaScript(CloudScripts.syncHooks, in: nil, in: .page) { _ in }
    }

    // MARK: The fence

    private static var compiledFence: WKContentRuleList?

    static func fenceRuleList() async -> WKContentRuleList? {
        if let list = CloudTransfer.compiledFence {
            return list
        }
        let store = WKContentRuleListStore.default()
        let list: WKContentRuleList? = await withCheckedContinuation { continuation in
            store?.compileContentRuleList(forIdentifier: CloudFence.ruleListIdentifier, encodedContentRuleList: CloudFence.blockEverythingRules) { list, _ in
                continuation.resume(returning: list)
            }
        }
        CloudTransfer.compiledFence = list
        return list
    }

    /// Pauses a page (every load blocked by the rule list, new fetch/XHR held by the hooks), or lets it go. The rule
    /// list is added first: a load the page starts while the pause script is on its way is blocked already.
    public static func fence(_ webView: WKWebView, _ on: Bool) async {
        let controller = webView.configuration.userContentController
        if let list = await CloudTransfer.fenceRuleList() {
            if on {
                controller.add(list)
            } else {
                controller.remove(list)
            }
        }
        _ = try? await webView.evaluateJavaScript(CloudScripts.pause(on), in: nil, contentWorld: .page)
    }

    /// The fence's rule list alone (no page script: it applies to a page whose JavaScript sleeps in the background).
    public static func fenceRules(_ webView: WKWebView, _ on: Bool) async {
        let controller = webView.configuration.userContentController
        if let list = await CloudTransfer.fenceRuleList() {
            if on {
                controller.add(list)
            } else {
                controller.remove(list)
            }
        }
    }

    /// The page's pause (new fetch/XHR held), waited for at most `within`: true when the page's script answered (it
    /// runs; storage can be read), false when it did not (a backgrounded page's JS asleep: the pause still lands when
    /// it wakes).
    public static func pause(_ webView: WKWebView, _ on: Bool, within: TimeInterval) async -> Bool {
        return await CloudSync.bounded(within) {
            // `; true`: a page without the hooks still answers (its script runs), and undefined is no result.
            let value = try? await webView.evaluateJavaScript(CloudScripts.pause(on) + "; true", in: nil, contentWorld: .page)
            return (value as? Bool) == true
        }
    }

    /// The commit's settle (CloudScripts.settle): after the fence, until the page's fetch/XHR in flight are answered
    /// and quiet for `quiet` seconds, at most `limit` (also when the page's script does not answer at all). True when
    /// it settled.
    public static func settle(_ webView: WKWebView, limit: TimeInterval = 2.0, quiet: TimeInterval = 0.3) async -> Bool {
        return await CloudSync.bounded(limit + 0.5) {
            let value = (try? await CloudTransfer.js(webView, CloudScripts.settle, ["limit": Int(limit * 1000.0), "quiet": Int(quiet * 1000.0)])) as? [String: Any]
            return (value?["settled"] as? Bool) ?? false
        }
    }

    // MARK: Take-back

    /// Applying a closed tab's state can wait on WebKit callbacks that ignore
    /// Task cancellation. Release the site immediately when its lease changes.
    /// The operation checks its cancellation before every subsequent write.
    @MainActor
    public final class PendingWrite {
        public let epoch: Int64
        private var worker: Task<Void, Never>?
        private var waiting: CheckedContinuation<Applied?, Never>?
        private var ended = false

        public init(epoch: Int64) {
            self.epoch = epoch
        }

        public func run(_ work: @escaping @MainActor () async -> Applied) async -> Applied? {
            guard !self.ended, self.worker == nil else { return nil }
            return await withCheckedContinuation { continuation in
                self.waiting = continuation
                self.worker = Task { @MainActor [weak self] in
                    guard !Task.isCancelled else { return }
                    let result = await work()
                    self?.finish(result)
                }
            }
        }

        public func cancel() {
            self.worker?.cancel()
            self.finish(nil)
        }

        private func finish(_ result: Applied?) {
            guard !self.ended else { return }
            self.ended = true
            self.worker = nil
            let waiting = self.waiting
            self.waiting = nil
            waiting?.resume(returning: result)
        }
    }

    public struct Applied: Equatable {
        public var cookiesSet = 0
        public var cookiesDeleted = 0
        /// Cookie keys and storage keys where the phone's offline edit stayed.
        public var keptPhone: [String] = []
        /// Storage keys changed on both sides (the cloud's won).
        public var conflicts: [String] = []
        public var origins = 0
        public var stores = 0
        /// Left out by the import filter.
        public var filtered = 0
        public var url: String?
        public var fieldsRestored = 0
        /// Origins whose storage could not be written (their blank document did not load).
        public var failed: [String] = []

        public init() {
        }

        mutating func add(_ other: Applied) {
            self.cookiesSet += other.cookiesSet
            self.cookiesDeleted += other.cookiesDeleted
            self.keptPhone += other.keptPhone
            self.conflicts += other.conflicts
            self.origins += other.origins
            self.stores += other.stores
            self.filtered += other.filtered
            self.failed += other.failed
        }

        public var summary: String {
            return "cookies \(self.cookiesSet) set, \(self.cookiesDeleted) deleted; \(self.origins) origin(s), \(self.stores) store(s); kept on phone \(self.keptPhone.count), conflicts \(self.conflicts.count), filtered \(self.filtered)" + (self.failed.isEmpty ? "" : "; not written \(self.failed.count)")
        }
    }

    /// Applies the cloud's final state into `webView` (a task's staged page, before its page loads): cookies three-way
    /// against the mirror's values; each origin's storage written from a blank document of it (sessionStorage lands in
    /// this tab), per key against the mirror's hashes, with IndexedDB per store and Cache Storage when the cloud
    /// changed it; the final page's origin last. Then the page (`page`'s address, else the bundle's) and its scroll
    /// and fields. Only what `filter` allows is applied.
    /// `cancelled`: the take-back no longer wants the page (its task was closed meanwhile): the waits end at once.
    /// One origin's storage into `webView` from a blank document of that origin (no network, no site script): its
    /// localStorage per key against the base, sessionStorage as the cloud's (`sessionStorage`; else left out: a page-less
    /// take-back has no tab for it), Cache Storage when the cloud changed it, IndexedDB per store. Nothing when the
    /// document did not become that origin's (`origins` stays 0, `failed` names it).
    static func applyOrigin(_ origin: String, data: CloudJSON, base: CloudShadowMirror, into webView: WKWebView, sessionStorage: Bool, cancelled: @escaping @MainActor () -> Bool) async -> Applied {
        var applied = Applied()
        // A path of its own: with the origin root as base URL, a page URL that differs only by its #fragment would be a
        // same-document navigation and the real page would never load (measured on Juice Shop's #/basket).
        guard let blank = URL(string: origin + "/__relay_restore__") else {
            applied.failed.append(origin)
            return applied
        }
        // A newly staged WebView can finish its initial about:blank after the first bootstrap
        // request. Only retry our local HTML document. Never replay a real navigation.
        for attempt in 0 ..< 2 {
            guard !cancelled() else { return applied }
            await CloudNavigationWaiter.load(webView, until: blank, cancelled: cancelled) {
                webView.loadHTMLString("<!doctype html><meta name=referrer content=no-referrer><title>restore</title>", baseURL: blank)
            }
            if attempt != 0 || (webView.url != nil && webView.url?.absoluteString != "about:blank") {
                break
            }
        }
        guard !cancelled(), let url = webView.url, CloudSite.origin(of: url) == origin else {
            applied.failed.append(origin)
            return applied
        }
        guard let text = await CloudTransfer.dumpText(webView, big: false, pageState: false),
              !cancelled(), let payload = await CloudStorageCodec.restore(text, origin: origin,
                data: data, base: base, sessionStorage: sessionStorage),
              !cancelled(), webView.url == blank else {
            applied.failed.append(origin)
            return applied
        }
        applied.keptPhone += payload.kept
        applied.conflicts += payload.conflicts
        // Never interpolate page data into script source.
        let seedScript = CloudScripts.transfer + "\nreturn await __relayT.seed(JSON.parse(payload), {replace: true});"
        let seeded = try? await CloudTransfer.js(webView, seedScript, ["payload": payload.seed]) as? [String: Any]
        guard !cancelled(), webView.url == blank, (seeded?["errors"] as? [Any])?.isEmpty == true else {
            applied.failed.append(origin)
            return applied
        }
        if let dbs = payload.databases {
            let storeScript = CloudScripts.transfer + "\nreturn await __relayT.seedStores(JSON.parse(payload));"
            let written = try? await CloudTransfer.js(webView, storeScript, ["payload": dbs]) as? [String: Any]
            guard !cancelled(), webView.url == blank, (written?["errors"] as? [Any])?.isEmpty == true else {
                applied.failed.append(origin)
                return applied
            }
        }
        applied.stores += payload.storeCount
        applied.origins += 1
        return applied
    }

    /// The origins a take-back without a page applies: the mailbox's web origins the filter allows, none that failed to
    /// export, sorted.
    nonisolated public static func storageOrigins(_ mailbox: CloudMailbox, filter: CloudImportFilter) -> [String] {
        return mailbox.origins.keys.filter { origin in
            guard let data = mailbox.origins[origin], data["error"] == nil, let url = URL(string: origin), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else {
                return false
            }
            return filter.allows(origin: origin)
        }.sorted()
    }

    /// The merge base for an origin among saved mirrors (the site's earlier pages): the first, by task key, that holds
    /// anything of the origin; nil (the cloud's values win) when none does.
    nonisolated public static func base(for origin: String, in mirrors: [String: CloudShadowMirror]) -> CloudShadowMirror? {
        for key in mirrors.keys.sorted() {
            guard let mirror = mirrors[key] else {
                continue
            }
            if mirror.localStorage[origin] != nil || mirror.stores[origin] != nil || mirror.caches[origin] != nil {
                return mirror
            }
        }
        return nil
    }

    /// A take-back with no page (its route names no task): the mailbox's cookies, then each origin's localStorage,
    /// IndexedDB and Cache Storage (per key and per store against the base), written from a short-lived hidden web view
    /// on the site's data store, on a blank document of each origin (no network, no site script). `attach` puts the web
    /// view in a window (WebKit throttles a view in none); it is torn down after. An origin whose document could not be
    /// made is listed in `failed` (its cookies still went).
    public static func applyWithoutPage(_ mailbox: CloudMailbox, mirrors: [String: CloudShadowMirror], filter: CloudImportFilter, dataStore: WKWebsiteDataStore, attach: ((WKWebView) -> Void)? = nil, cancelled: @escaping @MainActor () -> Bool = { false }) async -> Applied {
        // The cookies' base: every saved page's values together (a cookie is the site's, whichever page synced it).
        var cookieBase = CloudShadowMirror()
        for key in mirrors.keys.sorted() {
            cookieBase.cookieValues.merge(mirrors[key]?.cookieValues ?? [:]) { _, newer in newer }
        }
        var applied = await CloudTransfer.applyCookies(mailbox, mirror: cookieBase, filter: filter, to: dataStore.httpCookieStore, cancelled: cancelled)
        guard !cancelled() else { return applied }
        let origins = CloudTransfer.storageOrigins(mailbox, filter: filter)
        applied.filtered += mailbox.origins.keys.filter { !filter.allows(origin: $0) }.count
        guard !origins.isEmpty else {
            return applied
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        attach?(webView)
        defer {
            webView.stopLoading()
            webView.removeFromSuperview()
        }
        for origin in origins {
            guard !cancelled(), let data = mailbox.origins[origin] else {
                break
            }
            let one = await CloudTransfer.applyOrigin(origin, data: data, base: CloudTransfer.base(for: origin, in: mirrors) ?? CloudShadowMirror(), into: webView, sessionStorage: false, cancelled: cancelled)
            applied.add(one)
        }
        return applied
    }

    public static func apply(_ mailbox: CloudMailbox, page: CloudMailbox.Page?, mirror: CloudShadowMirror?, filter: CloudImportFilter, to webView: WKWebView, cancelled: @escaping @MainActor () -> Bool = { false }) async -> Applied {
        let base = mirror ?? CloudShadowMirror()
        var applied = await CloudTransfer.applyCookies(mailbox, mirror: mirror, filter: filter, to: webView.configuration.websiteDataStore.httpCookieStore, cancelled: cancelled)

        let finalURL = (page?.url ?? mailbox.url).flatMap { URL(string: $0) }
        let finalOrigin = finalURL.map { CloudSite.origin(of: $0) }
        let origins = mailbox.origins.keys.sorted { a, b in
            // The final page's origin last.
            if (a == finalOrigin) != (b == finalOrigin) {
                return b == finalOrigin
            }
            return a < b
        }
        for origin in origins {
            guard let data = mailbox.origins[origin], data["error"] == nil else {
                continue
            }
            guard filter.allows(origin: origin) else {
                applied.filtered += 1
                continue
            }
            if cancelled() {
                return applied
            }
            var tab = data
            if var object = data.objectValue, page?.sessionStorage != nil || mailbox.pages.count > 1 {
                // Storage of a particular tab must never be taken from its sibling.
                let scoped = origin == finalOrigin ? (page?.sessionStorage ?? [:]) : [:]
                object["sessionStorage"] = .object(scoped.mapValues { .string($0) })
                tab = .object(object)
            }
            let one = await CloudTransfer.applyOrigin(origin, data: tab, base: base, into: webView, sessionStorage: true, cancelled: cancelled)
            applied.add(one)
        }
        if let url = finalURL, filter.allows(url: url.absoluteString), !cancelled() {
            await CloudNavigationWaiter.load(webView, until: url, cancelled: cancelled) {
                // Only replace the temporary document we just made. Back must never land on it.
                if webView.url?.path == "/__relay_restore__", applied.origins > 0 {
                    webView.callAsyncJavaScript("location.replace(destination)", arguments: ["destination": url.absoluteString],
                                                in: nil, in: .defaultClient, completionHandler: nil)
                } else {
                    webView.load(URLRequest(url: url))
                }
            }
            guard !cancelled() else { return applied }
            applied.url = url.absoluteString
            if let state = page?.pageState, state != .null {
                let restored = (try? await CloudTransfer.js(webView, CloudScripts.transfer + "\nreturn await __relayT.restoreState(ps);", ["ps": state.any])) as? [String: Any]
                applied.fieldsRestored = (restored?["fields"] as? NSNumber)?.intValue ?? 0
            }
        }
        return applied
    }
}

extension CloudTransfer {
    /// The mailbox's cookies alone, three-way against the mirror's values, into a cookie store (the site's data store):
    /// the whole of a take-back whose route names no task (the bot ended it in the cloud), and the first part of
    /// `apply`. Only what `filter` allows.
    public static func applyCookies(_ mailbox: CloudMailbox, mirror: CloudShadowMirror?, filter: CloudImportFilter, to cookieStore: WKHTTPCookieStore, cancelled: @MainActor () -> Bool = { false }) async -> Applied {
        var applied = Applied()
        guard !cancelled() else { return applied }
        let base = mirror ?? CloudShadowMirror()
        let phoneCookies = await cookieStore.allCookies()
        var byKey: [String: HTTPCookie] = [:]
        var phoneValues: [String: String] = [:]
        for cookie in phoneCookies {
            let key = CloudCookieCodec.key(cookie)
            byKey[key] = cookie
            phoneValues[key] = cookie.value
        }
        let cookies = CloudMerge.cookies(cloud: mailbox.cookies, deleted: mailbox.deleted, phone: phoneValues, base: base.cookieValues, filter: filter)
        for cookie in cookies.set {
            guard !cancelled() else { return applied }
            if let object = cookie.any as? [String: Any], let decoded = CloudCookieCodec.decode(object) {
                await cookieStore.setCookie(decoded)
                applied.cookiesSet += 1
            }
        }
        for key in cookies.delete {
            guard !cancelled() else { return applied }
            if let cookie = byKey[key] {
                await cookieStore.deleteCookie(cookie)
                applied.cookiesDeleted += 1
            }
        }
        applied.keptPhone += cookies.keptPhone.map { "cookie " + ($0.split(separator: "|").first.map(String.init) ?? "") }
        applied.filtered += cookies.filtered
        return applied
    }
}

/// Awaits a navigation's end: polls until the web view stopped loading on `target`'s host and path, or settled anywhere
/// (a redirect) for 1 s.
@MainActor
public enum CloudNavigationWaiter {
    public static func load(_ webView: WKWebView, until target: URL?, timeout: TimeInterval = 25.0, cancelled: @MainActor () -> Bool = { false }, _ start: () -> Void) async {
        start()
        let end = Date().addingTimeInterval(timeout)
        var idleSince: Date?
        try? await Task.sleep(nanoseconds: 80_000_000)
        while Date() < end, !cancelled() {
            if !webView.isLoading {
                if let target, let url = webView.url, url.host == target.host, url.path == target.path || (target.path.isEmpty && url.path == "/") {
                    return
                }
                if let since = idleSince {
                    if Date().timeIntervalSince(since) > 1.0 {
                        return
                    }
                } else {
                    idleSince = Date()
                }
            } else {
                idleSince = nil
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// A task page as the sync reads it.
@MainActor
public final class CloudWebPage: CloudPageSource {
    public weak var webView: WKWebView?
    private var profile: (origin: String, readAt: TimeInterval, value: CloudJSON?)?
    private var lastVisibleViewport: (origin: String, size: CloudJSON)?
    /// Main-frame hosts the page went through, redirects included (an identity provider that signs in with a 302 never
    /// appears in the back list, but its cookie is what a silent re-auth in the cloud needs). Only the main frame's
    /// address feeds it (the session's KVO on `url`): never an iframe's.
    public private(set) var visitedHosts: [String] = []

    public let phoneOnly: Set<String>

    public init(webView: WKWebView, phoneOnly: Set<String> = []) {
        self.webView = webView
        self.phoneOnly = phoneOnly
    }

    public func noteVisited(host: String) {
        let host = host.lowercased()
        self.visitedHosts.removeAll { $0 == host }
        self.visitedHosts.append(host)
        if self.visitedHosts.count > 20 {
            self.visitedHosts.removeFirst(self.visitedHosts.count - 20)
        }
    }

    public func snapshot(storage: Bool, big: Bool) async -> CloudPageSnapshot? {
        await self.snapshot(storage: storage, big: big, returning: false)
    }

    public func snapshotForReturn(tabs: Int) async -> CloudPageSnapshot? {
        await self.snapshot(storage: true, big: true, returning: true, tabs: tabs)
    }

    public func snapshotForReturnCheck() async -> CloudPageSnapshot? {
        await self.snapshot(storage: true, big: false, returning: true)
    }

    private func snapshot(storage: Bool, big: Bool, returning: Bool, tabs: Int = 1) async -> CloudPageSnapshot? {
        guard let webView = self.webView, let url = webView.url, let host = url.host, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        guard !self.phoneOnly.contains(CloudSite.site(ofHost: host)) else { return nil }
        let history = CloudHostsInPlay.allowedHistory(webView.backForwardList.backList.suffix(5).map { $0.url.absoluteString }, excluding: self.phoneOnly)
        // The hosts in play: the page's own, and the main frame's recent hosts (redirects, the back list). Recomputed on
        // every read, so it never only grows; the page's iframes and the origins its scripts call are not in it.
        let hosts = CloudHostsInPlay.hosts(current: host, visited: self.visitedHosts, history: history, excluding: self.phoneOnly)
        let scope = CloudImportFilter(sites: [CloudSite.site(ofHost: host)], hosts: hosts)
        let origin = CloudSite.origin(of: url)
        var snapshot = CloudPageSnapshot(url: url.absoluteString, origin: origin)
        if storage {
            let now = ProcessInfo.processInfo.systemUptime
            let refresh = big || self.profile?.origin != origin || now - (self.profile?.readAt ?? 0) >= 60
            guard let text = await CloudTransfer.dumpText(webView, big: big, deviceProfile: refresh, returning: returning, tabs: tabs),
                  webView.url?.absoluteString == url.absoluteString, !Task.isCancelled,
                  let capture = await CloudStorageCodec.capture(text, url: url.absoluteString, origin: origin, big: big, phoneOnly: self.phoneOnly),
                  self.webView === webView, webView.url?.absoluteString == url.absoluteString,
                  !Task.isCancelled else { return nil }
            snapshot = capture.snapshot
            if snapshot.misc["storageTooLarge"] == .bool(true) { return snapshot }
            if refresh { self.profile = (origin, now, capture.profile) }
            if let profile = self.profile, profile.origin == origin {
                snapshot.misc["deviceProfile"] = profile.value ?? .null
            }
            snapshot.misc["history"] = .array(history.map { .string($0) })
            if capture.visible, let viewport = capture.viewport {
                self.lastVisibleViewport = (origin, viewport)
            }
            if !capture.visible, let last = self.lastVisibleViewport, last.origin == origin {
                snapshot.misc["viewport"] = last.size
            } else {
                snapshot.misc["viewport"] = capture.viewport ?? .object([
                    "width": .number(Double(Int(webView.bounds.width))), "height": .number(Double(Int(webView.bounds.height)))
                ])
            }
        }
        snapshot.misc["hosts"] = .array(hosts.sorted().map { .string($0) })
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        for cookie in cookies where scope.allows(cookieDomain: cookie.domain) {
            snapshot.cookies[CloudCookieCodec.key(cookie)] = CloudJSON(any: CloudCookieCodec.encode(cookie))
        }
        guard webView.url?.absoluteString == snapshot.url else { return nil }
        return snapshot
    }
}

/// The sync hooks' message handler: one per session, routing by web view.
@MainActor
public final class CloudSyncMessageHandler: NSObject, WKScriptMessageHandler {
    public var onMessage: ((WKWebView, String) -> Void)?

    public override init() {
        super.init()
    }

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView = message.webView, let kind = message.body as? String else {
            return
        }
        self.onMessage?(webView, kind)
    }
}
#endif
