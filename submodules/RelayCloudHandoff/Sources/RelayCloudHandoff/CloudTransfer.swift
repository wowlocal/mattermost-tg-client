#if canImport(WebKit)
import Foundation
import WebKit

/// The WebKit half of the hand-off (ported from the prototype's Transfer.swift and AutoSync.swift): reads a task page's
/// state for the sync, installs the sync hooks, fences a page, and applies the cloud's final state into a page with the
/// merges (CloudMerge) and the import filter. The page-side code is CloudScripts. Values are secrets: nothing here
/// logs one; results carry names and counts.
@MainActor
public enum CloudTransfer {
    static func js(_ webView: WKWebView, _ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        return try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
    }

    /// transfer.js `dump(opts)` in the page's main world; empty when the page refused it.
    public static func dump(_ webView: WKWebView, storage: Bool = true, big: Bool, pageState: Bool = true) async -> [String: Any] {
        var options: [String: Any] = [:]
        if !big {
            options["idb"] = false
            options["cache"] = false
        }
        if !pageState {
            options["page"] = false
        }
        // The signature is the signed-in check's: pageSignature() plus the generic signals the cloud computes the same
        // way (CloudScripts.genericSignalsBody, handoff.py's GENERIC_SIGNALS), so the takeover compares like with like.
        let body = CloudScripts.transfer + "\nconst d = await __relayT.dump(opts); d.signature = " + CloudScripts.phoneSignatureExpression + "; return d;"
        let value = (try? await CloudTransfer.js(webView, body, ["opts": options])) as? [String: Any]
        return value ?? [:]
    }

    static func strings(_ value: Any?) -> [String: String] {
        guard let object = value as? [String: Any] else {
            return [:]
        }
        var out: [String: String] = [:]
        for (key, item) in object {
            out[key] = (item as? String) ?? CloudJSON.canonicalString(item)
        }
        return out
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

        public init() {
        }

        public var summary: String {
            return "cookies \(self.cookiesSet) set, \(self.cookiesDeleted) deleted; \(self.origins) origin(s), \(self.stores) store(s); kept on phone \(self.keptPhone.count), conflicts \(self.conflicts.count), filtered \(self.filtered)"
        }
    }

    /// Applies the cloud's final state into `webView` (a task's staged page, before its page loads): cookies three-way
    /// against the mirror's values; each origin's storage written from a blank document of it (sessionStorage lands in
    /// this tab), per key against the mirror's hashes, with IndexedDB per store and Cache Storage when the cloud
    /// changed it; the final page's origin last. Then the page (`page`'s address, else the bundle's) and its scroll
    /// and fields. Only what `filter` allows is applied.
    /// `cancelled`: the take-back no longer wants the page (its task was closed meanwhile): the waits end at once.
    public static func apply(_ mailbox: CloudMailbox, page: CloudMailbox.Page?, mirror: CloudShadowMirror?, filter: CloudImportFilter, to webView: WKWebView, cancelled: @escaping @MainActor () -> Bool = { false }) async -> Applied {
        let base = mirror ?? CloudShadowMirror()
        var applied = await CloudTransfer.applyCookies(mailbox, mirror: mirror, filter: filter, to: webView.configuration.websiteDataStore.httpCookieStore)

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
            // A path of its own: with the origin root as base URL, a page URL that differs only by its #fragment would
            // be a same-document navigation and the real page would never load (measured on Juice Shop's #/basket).
            guard let blank = URL(string: origin + "/__relay_restore__") else {
                continue
            }
            if cancelled() {
                return applied
            }
            await CloudNavigationWaiter.load(webView, until: blank, cancelled: cancelled) {
                webView.loadHTMLString("<!doctype html><title>restore</title>", baseURL: blank)
            }
            let phone = await CloudTransfer.dump(webView, big: false, pageState: false)
            let local = CloudMerge.storage(phone: CloudTransfer.strings(phone["localStorage"]), cloud: CloudTransfer.strings(data["localStorage"]?.any), base: base.localStorage[origin] ?? [:])
            // sessionStorage lives with the page, and the phone's page closed when the cloud took the site: the restore's
            // fresh page always reads empty, which against the base would look like the phone deleting every key (the
            // lab's `session` case came back signed out). The phone cannot have changed it since, so the cloud's
            // values are taken as they are.
            let session = CloudMerge.storage(phone: [:], cloud: CloudTransfer.strings(data["sessionStorage"]?.any), base: [:])
            applied.keptPhone += (local.keptPhone + session.keptPhone).map { "storage " + $0 }
            applied.conflicts += local.conflicts + session.conflicts
            var seed: [String: Any] = ["localStorage": local.merged, "sessionStorage": session.merged]
            if let caches = data["cacheStorage"]?.arrayValue, !caches.isEmpty, CloudMerge.hash(json: CloudJSON.array(caches).any) != base.caches[origin] {
                seed["cacheStorage"] = CloudJSON.array(caches).any
            }
            _ = try? await CloudTransfer.js(webView, CloudScripts.transfer + "\nreturn await __relayT.seed(data, {replace: true});", ["data": seed])
            let stores = CloudMerge.indexedDB(cloud: data["indexedDB"]?.arrayValue ?? [], base: base.stores[origin] ?? [:])
            if !stores.write.isEmpty {
                _ = try? await CloudTransfer.js(webView, CloudScripts.transfer + "\nreturn await __relayT.seedStores(dbs);", ["dbs": CloudJSON.array(stores.write).any])
            }
            applied.stores += stores.tookCloud.count
            applied.origins += 1
        }
        if let url = finalURL, filter.allows(url: url.absoluteString), !cancelled() {
            await CloudNavigationWaiter.load(webView, until: url, cancelled: cancelled) {
                webView.load(URLRequest(url: url))
            }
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
    public static func applyCookies(_ mailbox: CloudMailbox, mirror: CloudShadowMirror?, filter: CloudImportFilter, to cookieStore: WKHTTPCookieStore) async -> Applied {
        var applied = Applied()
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
            if let object = cookie.any as? [String: Any], let decoded = CloudCookieCodec.decode(object) {
                await cookieStore.setCookie(decoded)
                applied.cookiesSet += 1
            }
        }
        for key in cookies.delete {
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
    /// Main-frame hosts the page went through, redirects included (an identity provider that signs in with a 302 never
    /// appears in the back list, but its cookie is what a silent re-auth in the cloud needs). Only the main frame's
    /// address feeds it (the session's KVO on `url`): never an iframe's.
    public private(set) var visitedHosts: [String] = []

    public init(webView: WKWebView) {
        self.webView = webView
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
        guard let webView = self.webView, let url = webView.url, let host = url.host, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        let history = webView.backForwardList.backList.suffix(5).map { $0.url.absoluteString }.filter { $0.hasPrefix("http") }
        // The hosts in play: the page's own, and the main frame's recent hosts (redirects, the back list). Recomputed on
        // every read, so it never only grows; the page's iframes and the origins its scripts call are not in it.
        let hosts = CloudHostsInPlay.hosts(current: host, visited: self.visitedHosts, history: history)
        let scope = CloudImportFilter(sites: [CloudSite.site(ofHost: host)], hosts: hosts)
        var snapshot = CloudPageSnapshot(url: url.absoluteString, origin: CloudSite.origin(of: url))
        snapshot.misc["hosts"] = .array(hosts.sorted().map { .string($0) })
        if storage {
            let dump = await CloudTransfer.dump(webView, big: big)
            if dump.isEmpty {
                return nil
            }
            let observed = dump["observed"] as? [String: Any] ?? [:]
            snapshot.localStorage = CloudTransfer.strings(dump["localStorage"])
            snapshot.sessionStorage = CloudTransfer.strings(dump["sessionStorage"])
            if big {
                snapshot.indexedDB = CloudJSON(any: dump["indexedDB"]).arrayValue ?? []
                snapshot.cacheStorage = CloudJSON(any: dump["cacheStorage"]).arrayValue ?? []
                snapshot.nonExtractableKeys = dump["nonExtractableKeys"] as? Bool
            }
            snapshot.misc["pageState"] = CloudJSON(any: dump["pageState"])
            snapshot.misc["observed"] = CloudJSON(any: observed)
            snapshot.misc["history"] = CloudJSON(any: history)
            snapshot.misc["phoneSignature"] = CloudJSON(any: dump["signature"])
            snapshot.misc["viewport"] = .object(["width": .number(Double(Int(webView.bounds.width))), "height": .number(Double(Int(webView.bounds.height)))])
        }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        for cookie in cookies where scope.allows(cookieDomain: cookie.domain) {
            snapshot.cookies[CloudCookieCodec.key(cookie)] = CloudJSON(any: CloudCookieCodec.encode(cookie))
        }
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
