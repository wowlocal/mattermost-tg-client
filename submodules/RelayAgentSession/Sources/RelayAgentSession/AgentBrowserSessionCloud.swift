import Foundation
import UIKit
import WebKit
import RelayAgentBrowser
import RelayAppsCore
import RelayCloudHandoff

// The cloud browser hand-off on the phone (docs/relay-cloud-handoff.md, "The device › iOS"; the wire:
// docs/relay-cloud-wire.md). With Settings › Cloud browser on, an agent's task page streams its state to the cloud's
// shadow while Relay is open, is committed (and fenced here) when Relay is hidden, runs in the cloud while Relay is
// away, and comes back on Bring back, a hand-over, the task's end or 180 s without a command. Everything is in this file
// and RelayCloudHandoff; the rest of the session calls in at a few one-line hooks:
//
// - `start` → nothing (the host calls `setCloudSettings` once it has read the cached setting);
// - `handle(event)` → `cloudHandle` (the `cloud_route` event, `hello`);
// - the background observer → `cloudCommitOnHide` (and leaves the committed tasks out of "paused");
// - `updatePresence` → `cloudFollowPages` and `cloudRemoteStates` (remote tasks in the chip and the list);
// - `botHasLivePage` → `cloudHasRemoteTask` (the permission count);
// - the chip's and the rows' menus → `cloudPerform` (Watch, Bring back, Keep on phone, Stop of a remote task);
// - Stop all → `cloudStopAll`.

/// The plugin session as the hand-off's transport.
struct AgentCloudPluginTransport: CloudPluginTransport {
    let plugin: AgentPluginSession

    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        return await self.plugin.request(method: method, path: path, body: body, timeout: timeout)
    }
}

/// Cookie changes of the task pages' data stores: every followed page syncs its cookie delta.
final class AgentCloudCookieObserver: NSObject, WKHTTPCookieStoreObserver {
    var onChange: (() -> Void)?

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        DispatchQueue.main.async {
            self.onChange?()
        }
    }
}

/// The hand-off of one account's session.
@MainActor
public final class AgentSessionCloud: CloudSyncDelegate {
    enum FenceKind: String {
        /// Committed at the hide.
        case commit
        /// The sync socket was down 2 s.
        case socket
    }

    final class Followed {
        let page: CloudWebPage
        weak var webView: WKWebView?
        var site: String
        var urlObservation: NSKeyValueObservation?

        init(page: CloudWebPage, webView: WKWebView, site: String) {
            self.page = page
            self.webView = webView
            self.site = site
        }
    }

    weak var session: AgentBrowserSession?
    public let sync: CloudSync
    let plugin: AgentPluginSession
    let deviceId: String
    /// The setting as the server last said (the host's cache until then).
    public private(set) var cache = CloudSettingsCache()
    /// The host keeps the server's answer (Relay: the account's preferences, key 1002).
    public var onSettingsFetched: (@MainActor (CloudSettingsCache) -> Void)?
    public private(set) var routes = CloudRouteTable()
    var followed: [String: Followed] = [:]
    var fenced: [String: FenceKind] = [:]
    /// What the shadow had of pages that left the phone (the base of their take-back), by task key. Kept on disk
    /// (hashes only), so a take-back after a process death still merges offline edits (docs/relay-cloud-wire.md, "The
    /// merge base").
    var mirrors: [String: CloudShadowMirror] = [:] {
        didSet {
            CloudMirrorStore.save(self.mirrors, account: self.mirrorAccount)
        }
    }
    let mirrorAccount: String
    /// Sites that refused the cloud, and when (24 hours).
    var refusedAt: [String: Date] = [:]
    /// Task keys being committed (the hide).
    public private(set) var committing = Set<String>()
    /// Sites being brought back.
    var bringingBack = Set<String>()
    /// A Bring back asked while one for the same site was still running: it runs again when that one ends (dropping it
    /// left the site in the cloud: found in the integrated matrix, a person's Bring back during the previous restore).
    var bringBackAgain: [String: CloudBringBackReason] = [:]
    /// The person asked for these sites (Use here, Bring back): their lease ends when they are on the phone.
    var leaseWaiters: [String: [CheckedContinuation<Bool, Never>]] = [:]
    let messageHandler = CloudSyncMessageHandler()
    let cookieObserver = AgentCloudCookieObserver()
    let observedStores = NSHashTable<WKHTTPCookieStore>.weakObjects()
    var lifecycleObservers: [NSObjectProtocol] = []
    var idleTimer: Foundation.Timer?
    var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    var lastCommit: [String: Any] = [:]
    /// Recent events (DEBUG state). Never values.
    public private(set) var log: [String] = []

    init(session: AgentBrowserSession) {
        self.session = session
        self.mirrorAccount = session.account.rawValue
        self.mirrors = CloudMirrorStore.load(account: session.account.rawValue)
        self.plugin = session.plugin
        self.deviceId = session.deviceId
        self.sync = CloudSync(deviceId: session.deviceId, plugin: AgentCloudPluginTransport(plugin: session.plugin))
        self.sync.delegate = self
        self.messageHandler.onMessage = { [weak self] webView, kind in
            guard let self, let key = self.followed.first(where: { $0.value.webView === webView })?.key else { return }
            self.sync.pageChanged(key, kind: kind)
        }
        self.cookieObserver.onChange = { [weak self] in
            self?.sync.allPagesChanged(kind: "cookies")
        }
        let center = NotificationCenter.default
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.sync.appState == .active else { return }
                self.sync.appState = .inactive
            }
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.didBecomeActive()
            }
        })
    }

    func note(_ text: String) {
        self.log.append("\(AgentBrowserSession.clock()) \(text)")
        if self.log.count > 120 {
            self.log.removeFirst(self.log.count - 120)
        }
    }

    /// The hand-off runs: the server offers it, the person turned it on, and the agent's pages are offscreen.
    public var isOn: Bool {
        return self.cache.isOn && (self.session?.offscreenActive ?? false) && !(self.session?.isSuspended ?? true)
    }

    // MARK: Settings

    /// The cached setting (the host's preferences) or the server's answer.
    func apply(_ cache: CloudSettingsCache) {
        let wasOn = self.isOn
        self.cache = cache
        if self.isOn != wasOn {
            self.note("setting: \(self.isOn ? "on" : "off")")
        }
        if !self.isOn {
            self.turnOff()
        } else {
            self.followPages()
            if !wasOn {
                Task { @MainActor in
                    _ = await self.refreshRoutes()
                }
            }
        }
        self.publishStatus()
    }

    /// `GET /v2/config` and `GET /v2/cloud/settings`: the server's word on the setting, kept by the host.
    @discardableResult
    public func refreshSettings() async -> CloudSettingsCache? {
        guard let configResponse = await self.plugin.request(method: "GET", path: CloudPaths.config, body: nil, timeout: 10.0), configResponse.status == 200 else {
            return nil
        }
        var next = self.cache
        next.config = CloudConfig.decode(configBody: configResponse.body) ?? CloudConfig()
        if next.config?.available == true, next.config?.allowed == true, let response = await self.plugin.request(method: "GET", path: CloudPaths.settings, body: nil, timeout: 10.0), response.status == 200, let settings = try? JSONDecoder().decode(CloudSettings.self, from: response.body) {
            next.settings = settings
        } else if next.config?.available != true || next.config?.allowed != true {
            next.settings.enabled = false
        }
        next.savedAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        if next != self.cache {
            self.onSettingsFetched?(next)
        }
        self.apply(next)
        return next
    }

    /// `PUT /v2/cloud/settings` (Keep on phone from a row).
    func update(_ update: CloudSettingsUpdate) async -> Bool {
        guard let response = await self.plugin.request(method: "PUT", path: CloudPaths.settings, body: JSONEncoder.cloud(update), timeout: 10.0), response.status < 300 else {
            return false
        }
        var next = self.cache
        if let settings = try? JSONDecoder().decode(CloudSettings.self, from: response.body) {
            next.settings = settings
        } else {
            if let enabled = update.enabled {
                next.settings.enabled = enabled
                next.settings.setByPerson = true
            }
            if let tier = update.tier {
                next.settings.tier = tier
            }
            if let kept = update.keptOnPhone {
                next.settings.keptOnPhone = kept
            }
        }
        next.savedAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        self.onSettingsFetched?(next)
        self.apply(next)
        return true
    }

    private func turnOff() {
        for key in Array(self.fenced.keys) {
            self.unfence(key)
        }
        for key in Array(self.followed.keys) {
            self.unfollow(key)
        }
        self.sync.stop()
        self.idleTimer?.invalidate()
        self.idleTimer = nil
    }

    func publishStatus() {
        guard let session = self.session else {
            return
        }
        CloudHandoffStatusBoard.shared.set(.init(on: self.isOn, unreachable: self.isOn && self.sync.unreachable, cloudSites: self.routes.cloudSites), account: session.account.rawValue)
    }

    // MARK: Following the task pages (warm sync)

    /// Follows every live task page with a website while the hand-off is on: the sync hooks, the cookie observer, the
    /// address, and a page in the sync; pages that went are let go (their mirror kept for the take-back).
    func followPages() {
        guard let session = self.session, self.isOn else {
            return
        }
        var live = Set<String>()
        for task in session.liveTasks() {
            guard let page = task.browser, page.agentPageApp == nil, let webView = page.agentPageWebView, let url = webView.url, let site = CloudSite.site(of: url) else {
                continue
            }
            let key = task.key.id
            live.insert(key)
            if let existing = self.followed[key], existing.webView === webView {
                if existing.site != site {
                    existing.site = site
                    self.sync.register(page: key, site: site, source: existing.page)
                }
                continue
            }
            let source = CloudWebPage(webView: webView)
            let followed = Followed(page: source, webView: webView, site: site)
            CloudTransfer.installSyncHooks(on: webView, handler: self.messageHandler)
            let store = webView.configuration.websiteDataStore.httpCookieStore
            if !self.observedStores.contains(store) {
                self.observedStores.add(store)
                store.add(self.cookieObserver)
            }
            followed.urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.pageNavigated(key: key, webView: webView)
                    }
                }
            }
            self.followed[key] = followed
            self.sync.register(page: key, site: site, source: source)
            self.note("follow \(key) (\(site))")
        }
        for key in Array(self.followed.keys) where !live.contains(key) && self.fenced[key] == nil {
            self.unfollow(key)
        }
        if self.followed.isEmpty {
            self.sync.stop()
        } else if AgentBrowserSession.applicationState() != .background {
            self.sync.start()
        }
    }

    private func unfollow(_ key: String) {
        if let mirror = self.sync.mirror(page: key) {
            self.mirrors[key] = mirror
        }
        self.followed[key]?.urlObservation = nil
        self.followed[key] = nil
        self.sync.unregister(page: key)
        self.note("unfollow \(key)")
    }

    private func pageNavigated(key: String, webView: WKWebView) {
        guard let followed = self.followed[key], followed.webView === webView, let url = webView.url else {
            return
        }
        if let host = url.host {
            followed.page.noteVisited(host: host)
        }
        if let site = CloudSite.site(of: url), site != followed.site {
            followed.site = site
            self.sync.register(page: key, site: site, source: followed.page)
        }
        self.sync.pageChanged(key, kind: "navigation")
    }

    // MARK: Committable (finding 5)

    func facts(_ task: AgentTask) -> CloudFence.PageFacts {
        var facts = CloudFence.PageFacts()
        guard let session = self.session, let page = task.browser else {
            facts.hasLivePage = false
            return facts
        }
        facts.isAppOrWidget = page.agentPageApp != nil
        facts.personHasPage = task.personHas
        facts.questionUp = session.hasPrompt(of: task)
        if let offscreen = session.offscreenScreens {
            facts.inTransit = task.pages.contains { offscreen.isInTransit($0) }
        }
        facts.hasPopupStack = task.pageStack.contains { $0.page != nil }
        let key = task.key.id
        let site = page.agentPageWebView?.url.flatMap { CloudSite.site(of: $0) }
        facts.site = site
        if let site {
            facts.keptOnPhone = self.cache.settings.keptOnPhone.contains(site)
            facts.refusedAt = self.refusedAt[site]
        }
        facts.overBudget = self.sync.overBudget(page: key)
        facts.synced = self.sync.isSynced(page: key) && self.followed[key] != nil
        return facts
    }

    /// Each live task page and why it may or may not move (DEBUG).
    func committability() -> [(AgentTask, String?, CloudFence.Committability)] {
        guard let session = self.session else {
            return []
        }
        return session.liveTasks().map { task in
            let facts = self.facts(task)
            return (task, facts.site, CloudFence.committability(facts))
        }
    }

    // MARK: Hide → cloud

    /// `didEnterBackground`: decides at once which task pages move (the caller leaves them out of the "paused"
    /// notification), then commits them inside a background task: the running command gets 5 s, queued commands are
    /// released, the pages are fenced, the last cookie delta goes, `POST /v2/cloud/commit`, the notification, and the
    /// final storage delta if time allows.
    func commitOnHide(debugForce: Bool = false) -> Set<AgentTaskKey> {
        self.sync.appState = .background
        self.idleTimer?.invalidate()
        self.idleTimer = nil
        guard self.isOn, self.committing.isEmpty else {
            return []
        }
        let candidates = self.committability().filter { $0.2.isCommittable }
        for (task, site, verdict) in self.committability() where !verdict.isCommittable {
            self.note("hide: \(task.key.id) (\(site ?? "-")) stays: \(verdict)")
        }
        guard !candidates.isEmpty else {
            return []
        }
        self.committing = Set(candidates.map { $0.0.key.id })
        self.sync.inBackgroundTask = true
        if self.backgroundTask == .invalid, !debugForce {
            self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Relay cloud commit") { [weak self] in
                MainActor.assumeIsolated {
                    self?.note("hide: background task expired")
                    self?.endBackgroundTask()
                }
            }
        }
        let hideAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        let tasks = candidates.map { (task: $0.0, site: $0.1 ?? "") }
        Task { @MainActor in
            await self.commit(tasks, hideAt: hideAt)
        }
        return Set(candidates.map { $0.0.key })
    }

    private func commit(_ tasks: [(task: AgentTask, site: String)], hideAt: Int64) async {
        guard let session = self.session else {
            return
        }
        defer {
            self.committing.removeAll()
            self.sync.inBackgroundTask = false
            self.endBackgroundTask()
        }
        // 1. A running command gets up to 5 s to finish and deliver.
        let graceEnd = Date().addingTimeInterval(CloudFence.runningCommandGrace)
        while Date() < graceEnd, tasks.contains(where: { $0.task.runningCommand != nil }) || session.deliveriesInFlight > 0 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        var interrupted: [CloudInterrupted] = []
        var released: [String] = []
        for (task, _) in tasks {
            if let running = task.runningCommand {
                let phase: CloudInterrupted.Phase = session.store.pending[running.id]?.phase == .delivering ? .delivering : .executing
                interrupted.append(CloudInterrupted(id: running.id, phase: phase))
            }
            // 2. Claimed but only queued: released, the plugin re-targets them.
            for command in task.queue {
                released.append(command.id)
                session.store.setPhase(nil, for: command.id)
            }
            task.queue.removeAll()
        }
        // 3. The fence: no load, no new fetch/XHR, from the commit on.
        for (task, _) in tasks {
            self.fence(task.key.id, .commit)
        }
        // 4. The last cookie delta (no page script).
        for (task, _) in tasks {
            _ = await self.sync.syncCookies(page: task.key.id)
        }
        // 5. The commit.
        var sites: [String: [CloudCommitTask]] = [:]
        for (task, site) in tasks {
            let url = task.browser?.agentPageWebView?.url?.absoluteString ?? ""
            let bot = task.bot.botUserId
            let grant = CloudEvalGrant(trusted: session.isTrusted(bot), origins: Array(session.siteGrants[bot] ?? []).sorted())
            sites[site, default: []].append(CloudCommitTask(bot: bot, task: task.key.task, title: task.title ?? "", url: url, eval: grant))
        }
        let request = CloudCommitRequest(deviceId: self.deviceId, hideAt: hideAt, sites: sites.keys.sorted().map { CloudCommitSite(site: $0, tasks: sites[$0] ?? []) }, interrupted: interrupted, released: released)
        let started = Date()
        let response = await self.plugin.request(method: "POST", path: CloudPaths.commit, body: JSONEncoder.cloud(request), timeout: 4.0)
        var committedSites: [String] = []
        if let response, response.status == 200, let answer = try? JSONDecoder().decode(CloudRoutesResponse.self, from: response.body) {
            for route in answer.routes {
                if let refused = route.refused {
                    // Not committable on the server's side: the route stays phone and the page here goes on.
                    self.note("commit: \(route.site) refused (\(refused))")
                    for (task, site) in tasks where site == route.site {
                        self.unfence(task.key.id)
                    }
                    continue
                }
                self.routes.apply(route)
                if route.state != .phone {
                    committedSites.append(route.site)
                }
            }
        } else {
            // Not committed: the pages stay here (paused by iOS, as without the hand-off).
            self.note("commit: failed (\(response.map { "\($0.status)" } ?? "unreachable"))")
            for (task, _) in tasks {
                self.unfence(task.key.id)
            }
            self.notifyPaused(tasks.map { $0.task })
        }
        self.lastCommit = ["hideAt": hideAt, "sites": sites.keys.sorted(), "committed": committedSites, "interrupted": interrupted.map { $0.id }, "released": released, "ms": Int(Date().timeIntervalSince(started) * 1000)]
        self.note("commit: \(committedSites.joined(separator: ",")) (interrupted \(interrupted.count), released \(released.count))")
        // 6. One notification for what moved.
        let moved = tasks.filter { committedSites.contains($0.site) }
        if !moved.isEmpty {
            self.notifyMoved(moved)
        }
        // 7. The final storage delta, if time allows.
        for item in moved where UIApplication.shared.backgroundTimeRemaining > 3.0 || UIApplication.shared.applicationState != .background {
            _ = await self.sync.syncStorage(page: item.task.key.id)
        }
        self.publishStatus()
    }

    private func endBackgroundTask() {
        guard self.backgroundTask != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(self.backgroundTask)
        self.backgroundTask = .invalid
    }

    /// "Vitalik continues in the cloud: flights.example" (it replaces "paused" for committed tasks).
    private func notifyMoved(_ moved: [(task: AgentTask, site: String)]) {
        guard let session = self.session, let host = session.presenceHost else {
            return
        }
        if moved.count == 1, let first = moved.first {
            host.notifyPerson(id: "relay-agent-cloud", title: "\(first.task.label) continues in the cloud", body: "\(first.task.botName) continues in the cloud: \(first.site). Stop it in Relay, or send /stop.", userInfo: ["relayAgentAccount": session.account.rawValue, "relayAgentTask": first.task.key.id])
        } else {
            let names = moved.map { "\($0.task.label) (\($0.site))" }
            host.notifyPerson(id: "relay-agent-cloud", title: "\(moved.count) agent tasks continue in the cloud", body: "They continue in the cloud: \(AgentBrowserSession.listText(names)). Stop them in Relay, or send /stop.", userInfo: ["relayAgentAccount": session.account.rawValue])
        }
        session.debugEvents.append("background: cloud notification posted (\(moved.count))")
    }

    private func notifyPaused(_ tasks: [AgentTask]) {
        guard let session = self.session, let host = session.presenceHost, !tasks.isEmpty else {
            return
        }
        let names = tasks.map { $0.label }
        host.notifyPerson(id: "relay-agent-paused", title: tasks.count == 1 ? "\(names[0]) paused" : "\(tasks.count) agent tasks paused", body: "Relay is in the background and the cloud browser could not take over, so \(AgentBrowserSession.listText(names)) \(tasks.count == 1 ? "is" : "are") paused. Open Relay to let \(tasks.count == 1 ? "it" : "them") continue.", userInfo: ["relayAgentAccount": session.account.rawValue])
    }

    // MARK: The fence

    func fence(_ key: String, _ kind: FenceKind) {
        guard let webView = self.webView(key) else {
            return
        }
        if self.fenced[key] == nil {
            self.note("fence \(key) (\(kind.rawValue))")
        }
        self.fenced[key] = kind
        Task { @MainActor in
            await CloudTransfer.fence(webView, true)
        }
    }

    func unfence(_ key: String) {
        guard self.fenced.removeValue(forKey: key) != nil else {
            return
        }
        self.note("unfence \(key)")
        if let webView = self.webView(key) {
            Task { @MainActor in
                await CloudTransfer.fence(webView, false)
            }
        }
        self.sync.pageChanged(key, kind: "navigation")
        if let session = self.session, let task = session.task(id: key) {
            session.runNext(task)
        }
    }

    func webView(_ key: String) -> WKWebView? {
        if let webView = self.followed[key]?.webView {
            return webView
        }
        return self.session?.task(id: key)?.browser?.agentPageWebView
    }

    /// Task keys of the phone's pages of a site (followed or fenced).
    func localKeys(site: String) -> [String] {
        var keys = Set(self.followed.filter { $0.value.site == site }.map { $0.key })
        for key in self.fenced.keys {
            if let url = self.webView(key)?.url, CloudSite.site(of: url) == site {
                keys.insert(key)
            }
        }
        return keys.sorted()
    }

    // MARK: Open → phone

    private func didBecomeActive() {
        self.sync.appState = .active
        guard self.isOn else {
            return
        }
        self.session?.presenceHost?.withdrawNotification(id: "relay-agent-cloud")
        self.sync.reconnectNow()
        self.followPages()
        Task { @MainActor in
            _ = await self.refreshRoutes()
        }
        self.idleTimer?.invalidate()
        self.idleTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateAll()
            }
        }
    }

    /// `GET /v2/cloud/routes` (on becoming active, at launch, after the socket fence), then every site is evaluated.
    @discardableResult
    func refreshRoutes(evaluate: Bool = true) async -> Bool {
        guard let response = await self.plugin.request(method: "GET", path: CloudPaths.routes(deviceId: self.deviceId), body: nil, timeout: 10.0), response.status == 200, let answer = try? JSONDecoder().decode(CloudRoutesResponse.self, from: response.body) else {
            self.note("routes: unreachable")
            return false
        }
        self.routes.replaceAll(answer.routes)
        if evaluate {
            self.evaluateAll()
        }
        self.session?.updatePresence()
        self.publishStatus()
        return true
    }

    func evaluateAll() {
        var sites = Set(self.routes.routes.keys)
        for key in self.fenced.keys {
            if let url = self.webView(key)?.url, let site = CloudSite.site(of: url) {
                sites.insert(site)
            }
        }
        for site in sites.sorted() {
            self.evaluate(site: site)
        }
        self.publishStatus()
    }

    /// The lazy return for one site (CloudFence.returnAction), while Relay is active.
    func evaluate(site: String, personAsked: Bool = false) {
        guard AgentBrowserSession.applicationState() == .active, self.isOn else {
            return
        }
        let route = self.routes.route(site: site)
        let action = CloudFence.returnAction(route: route, deviceId: self.deviceId, now: Date(), personAsked: personAsked)
        switch action {
        case .resumeHere:
            for key in self.localKeys(site: site) where self.fenced[key] != nil {
                self.unfence(key)
            }
            self.wakeLeaseWaiters(site: site, held: false)
        case .unfence:
            Task { @MainActor in
                await self.postUnfence([site])
            }
        case let .bringBack(reason):
            Task { @MainActor in
                await self.bringBack(site: site, reason: reason)
            }
        case .stay:
            // The cloud has the site: the phone's copy of its pages is stale; they close (their mirror kept), and the
            // tasks show as remote ones.
            if route?.state == .cloud {
                self.closeLocalPages(site: site)
            }
        case .elsewhere:
            break
        }
        self.session?.updatePresence()
    }

    /// `POST /v2/cloud/unfence`: committed sites the cloud has not taken over come back as they are.
    func postUnfence(_ sites: [String]) async {
        let body = JSONEncoder.cloud(CloudUnfenceRequest(deviceId: self.deviceId, sites: sites))
        guard let response = await self.plugin.request(method: "POST", path: CloudPaths.unfence, body: body, timeout: 10.0), response.status < 300 else {
            self.note("unfence: failed for \(sites.joined(separator: ","))")
            return
        }
        let answer = (try? JSONDecoder().decode(CloudRoutesResponse.self, from: response.body))?.routes ?? []
        var answered = Set<String>()
        for route in answer {
            answered.insert(route.site)
            self.routes.apply(route)
        }
        for site in sites where !answered.contains(site) {
            // No route back: the phone's.
            self.routes.remove(site: site)
        }
        for site in sites {
            self.evaluate(site: site)
        }
    }

    /// Closes the phone's pages of a site the cloud holds (they come back with Bring back).
    func closeLocalPages(site: String) {
        guard let session = self.session else {
            return
        }
        for key in self.localKeys(site: site) {
            guard let task = session.task(id: key) else {
                continue
            }
            if let mirror = self.sync.mirror(page: key) {
                self.mirrors[key] = mirror
            }
            self.fenced[key] = nil
            self.followed[key]?.urlObservation = nil
            self.followed[key] = nil
            self.sync.unregister(page: key)
            session.epochCounter += 1
            task.epoch = session.epochCounter
            task.endedBy = "closed"
            session.closeTaskPages(task, keepWatched: false)
            task.lastCommandEndedAt = nil
            session.updateKeepAwake(task)
            session.dropTaskIfDone(task)
            self.note("closed \(key): the cloud holds \(site)")
        }
    }

    // MARK: Bring back (through the cap)

    /// `POST /v2/cloud/bringback`, then (when the route is the phone's) the mailbox into each task's new staged page,
    /// made through the cap (evict-or-wait as for a new page), the hand-over's card on it if the bot handed over.
    func bringBack(site: String, reason: CloudBringBackReason) async {
        guard let session = self.session else {
            return
        }
        if self.bringingBack.contains(site) {
            self.bringBackAgain[site] = reason
            self.note("bring back \(site): queued behind the one running")
            return
        }
        self.bringingBack.insert(site)
        defer {
            self.bringingBack.remove(site)
            if let again = self.bringBackAgain.removeValue(forKey: site), let route = self.routes.route(site: site), !route.heldBy(device: self.deviceId) {
                Task { @MainActor in
                    await self.bringBack(site: site, reason: again)
                }
            }
        }
        let before = self.routes.route(site: site)
        let body = JSONEncoder.cloud(CloudBringBackRequest(deviceId: self.deviceId, site: site, reason: reason))
        guard let response = await self.plugin.request(method: "POST", path: CloudPaths.bringBack, body: body, timeout: 10.0), response.status < 300 else {
            self.note("bring back \(site): refused")
            return
        }
        if let envelope = try? JSONDecoder().decode(CloudRouteEnvelope.self, from: response.body) {
            self.routes.apply(envelope.route)
        }
        self.note("bring back \(site) (\(reason.rawValue))")
        // The service finishes the step, writes the final state and gives the site back: a cloud_route event (phone, this
        // device), or the routes.
        let end = Date().addingTimeInterval(90.0)
        var lastAsked = Date()
        while Date() < end {
            if self.routes.route(site: site) == nil || self.routes.route(site: site)?.heldBy(device: self.deviceId) == true {
                break
            }
            if Date().timeIntervalSince(lastAsked) > 3.0 {
                lastAsked = Date()
                _ = await self.refreshRoutes(evaluate: false)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard self.routes.route(site: site) == nil || self.routes.route(site: site)?.heldBy(device: self.deviceId) == true else {
            self.note("bring back \(site): the cloud did not give it back in 90 s")
            return
        }
        var mailbox: CloudMailbox?
        var client: CloudServiceClient?
        if let ticket = await self.sync.validTicket() {
            client = CloudServiceClient(ticket: ticket)
            mailbox = await client?.mailbox(site: site)
        }
        for routeTask in before?.tasks ?? [] {
            await self.restore(routeTask, site: site, mailbox: mailbox)
        }
        if let mailbox, let client {
            await client.ackMailbox(site: site, epoch: mailbox.epoch)
        }
        self.wakeLeaseWaiters(site: site, held: false)
        session.updatePresence()
        self.publishStatus()
    }

    private func restore(_ routeTask: CloudRouteTask, site: String, mailbox: CloudMailbox?) async {
        guard let session = self.session else {
            return
        }
        let task = session.ensureTask(bot: routeTask.bot, task: routeTask.task, name: routeTask.botName.isEmpty ? "Agent" : routeTask.botName)
        if let title = routeTask.title {
            task.title = title
        }
        task.channelId = routeTask.channel
        // The cap: wait for room (a page frees, or one becomes evictable) up to a minute.
        let end = Date().addingTimeInterval(60.0)
        while task.browser == nil, session.canMakeRoom(for: task) != nil, Date() < end {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        guard let webView = await session.offscreenWebView(task, open: true, url: URL(string: "about:blank")) else {
            self.note("bring back \(task.key.id): no room on the phone (\(task.capRefused?.rawValue ?? "no page"))")
            task.capRefused = nil
            session.dropTaskIfDone(task)
            return
        }
        let key = task.key.id
        let page = mailbox?.page(bot: routeTask.bot, task: routeTask.task)
        if let mailbox {
            let mirror = self.mirrors.removeValue(forKey: key)
            var hosts = mirror?.hosts ?? []
            hosts.insert(site)
            let closed: @MainActor () -> Bool = { [weak session, weak task] in
                guard let session, let task else { return true }
                return session.task(id: key) !== task
            }
            let applied = await CloudTransfer.apply(mailbox, page: page ?? CloudMailbox.Page(bot: routeTask.bot, task: routeTask.task, url: routeTask.url), mirror: mirror, filter: CloudImportFilter(sites: [site], hosts: hosts), to: webView, cancelled: closed)
            if closed() {
                // The bot closed the task during the take-back: no page is kept for it.
                self.note("restore \(key): the task was closed meanwhile")
                return
            }
            self.note("restored \(key): \(applied.summary)")
        } else if let url = (page?.url ?? routeTask.url).flatMap({ URL(string: $0) }) {
            webView.load(URLRequest(url: url))
            self.note("restored \(key): no mailbox, reopened the address")
        }
        task.lastCommandEndedAt = Date()
        task.lastActivity = Date()
        session.updateKeepAwake(task)
        session.scheduleIdleClose(task)
        if let handover = routeTask.handover, let browser = task.browser {
            // The bot handed over in the cloud: the card on the page, as for a hand-over here.
            task.handOver = (id: handover.id, bot: routeTask.bot, since: Date())
            task.handOverMessage = String((handover.message ?? "\(task.botName) needs you to finish something on this page. Tap Done when you're finished.").prefix(400))
            task.handOverIndex = handover.index
            session.store.addPersonWait(RelayAgentBrowserStore.PersonWait(id: handover.id, kind: "hand_over", bot: routeTask.bot, channel: routeTask.channel, task: key))
            session.showBar(task, on: browser)
            session.givePersonThePage(task, browser)
            task.bar?.showHandOver(reason: task.handOverMessage ?? "")
            session.startPersonTimer(task)
            session.updateCover(task)
            session.watch(task)
        }
        self.followPages()
    }

    // MARK: Events

    func handle(_ event: AgentPluginEvent) -> Bool {
        if event.name == CloudPaths.routeEvent {
            guard let envelope = try? JSONDecoder().decode(CloudRouteEnvelope.self, from: event.data) else {
                return true
            }
            let route = envelope.route
            if self.routes.apply(route), route.siteRefusedCloud {
                // The site would not continue in the cloud: it stays on the phone for 24 hours.
                self.refusedAt[route.site] = Date()
            }
            self.note("route \(route.site): \(route.state.rawValue) e\(route.epoch)")
            self.evaluate(site: route.site)
            if route.heldBy(device: self.deviceId) {
                self.wakeLeaseWaiters(site: route.site, held: false)
            }
            self.publishStatus()
            return true
        }
        if event.name == "hello", self.isOn {
            Task { @MainActor in
                _ = await self.refreshRoutes()
            }
        }
        return false
    }

    // MARK: Remote tasks (finding 6)

    var remoteTasks: [CloudRemoteTask] {
        guard self.isOn else {
            return []
        }
        // A task with a live page here is not remote (a committed page still on the phone).
        let local = Set(self.session?.liveTasks().map { $0.key.id } ?? [])
        return self.routes.remoteTasks().filter { !local.contains($0.key) }
    }

    func presenceState(_ remote: CloudRemoteTask) -> AgentPresenceState {
        var state = AgentPresenceState(botName: remote.botName.isEmpty ? "Agent" : remote.botName, site: remote.site)
        state.key = remote.key
        state.title = remote.title
        state.inCloud = true
        state.activity = remote.state == .moving ? "Moving to the cloud…" : "In the cloud"
        state.attention = remote.handover.map { $0.message ?? "needs you" }
        state.forgettable = self.session?.permissions.alwaysAllowed.contains(remote.bot) ?? false
        return state
    }

    func perform(_ action: AgentPresenceMenuAction, key: String) -> Bool {
        guard let remote = self.remoteTasks.first(where: { $0.key == key }) else {
            return false
        }
        self.session?.hideList()
        switch action {
        case .watch:
            self.watch(remote)
        case .bringBack, .takeOver:
            Task { @MainActor in
                await self.bringBack(site: remote.site, reason: .person)
            }
        case .keepOnPhone:
            self.keepOnPhone(site: remote.site)
        case .stop:
            self.stop(remote, forget: false)
        case .stopAndForget:
            self.stop(remote, forget: true)
        }
        return true
    }

    /// Keep on phone (per site; also in Settings): saved, and a site in the cloud comes back.
    func keepOnPhone(site: String) {
        var kept = self.cache.settings.keptOnPhone
        if !kept.contains(site) {
            kept.append(site)
        }
        Task { @MainActor in
            _ = await self.update(CloudSettingsUpdate(keptOnPhone: kept))
            if self.routes.route(site: site)?.inCloud == true {
                await self.bringBack(site: site, reason: .person)
            }
        }
    }

    /// `POST /v2/cloud/stop`: the task stops wherever it runs.
    func stop(_ remote: CloudRemoteTask, forget: Bool) {
        guard let session = self.session else {
            return
        }
        let body = JSONEncoder.cloud(CloudStopRequest(bot: remote.bot, task: remote.task))
        Task { @MainActor in
            let response = await self.plugin.request(method: "POST", path: CloudPaths.stop, body: body, timeout: 10.0)
            self.note("stop \(remote.key): \(response.map { "\($0.status)" } ?? "unreachable")")
            if let response, response.status < 300, var route = self.routes.route(site: remote.site) {
                route.tasks.removeAll { $0.key == remote.key }
                self.routes.apply(route)
                session.updatePresence()
                self.publishStatus()
            }
        }
        // As Stop of a task here: the bot asks again next time (or is forgotten).
        var updated = session.permissions
        if forget {
            updated.alwaysAllowed.removeAll { $0 == remote.bot }
            updated.askNextTime.removeAll { $0 == remote.bot }
        } else if updated.alwaysAllowed.contains(remote.bot), !updated.askNextTime.contains(remote.bot) {
            updated.askNextTime.append(remote.bot)
        }
        session.savePermissions(updated)
        if !session.botHasLivePage(remote.bot) {
            session.allowedBots.remove(remote.bot)
            session.siteGrants[remote.bot] = nil
        }
    }

    func stopAll() {
        for remote in self.remoteTasks {
            self.stop(remote, forget: false)
        }
    }

    /// Watch: the cloud's frames, read-only, with Bring back and Stop.
    func watch(_ remote: CloudRemoteTask) {
        guard let session = self.session, let theme = session.presentation?.sheetTheme else {
            return
        }
        let sheet = AgentCloudWatchSheet(theme: theme, title: "\(remote.label) · \(remote.site)")
        sheet.fetchFrame = { [weak self] in
            guard let self, let ticket = await self.sync.validTicket() else { return nil }
            return await CloudServiceClient(ticket: ticket).frame(site: remote.site, bot: remote.bot, task: remote.task)
        }
        sheet.onBringBack = { [weak self] in
            Task { @MainActor in
                await self?.bringBack(site: remote.site, reason: .person)
            }
        }
        sheet.onStop = { [weak self] in
            self?.stop(remote, forget: false)
        }
        session.presentation?.presentSheet(sheet)
    }

    // MARK: The lease (finding 1)

    /// Who keeps this device from loading `url` now: a route of its site that is not this phone's.
    func lease(for url: URL) -> (holder: String, site: String, route: CloudRoute)? {
        guard self.isOn, let site = CloudSite.site(of: url), let route = self.routes.lease(site: site, deviceId: self.deviceId) else {
            return nil
        }
        let holder = route.tasks.first.map { $0.botName.isEmpty ? "An agent" : $0.botName } ?? "An agent"
        return (holder, site, route)
    }

    /// Use here: the site comes back to the phone (un-fenced if only committed, else brought back). True once it is
    /// the phone's, false after `timeout`.
    func useHere(site: String, timeout: TimeInterval = 90.0) async -> Bool {
        guard let route = self.routes.lease(site: site, deviceId: self.deviceId) else {
            return true
        }
        switch route.state {
        case .committed where route.device == self.deviceId || route.device.isEmpty:
            // Committed here, or by the plugin while the person was away (any device may un-fence that).
            await self.postUnfence([site])
        case .phone:
            // Another device has it: it comes back through Bring back too.
            Task { @MainActor in
                await self.bringBack(site: site, reason: .person)
            }
        default:
            Task { @MainActor in
                await self.bringBack(site: site, reason: .person)
            }
        }
        if self.routes.lease(site: site, deviceId: self.deviceId) == nil {
            return true
        }
        return await withCheckedContinuation { continuation in
            self.leaseWaiters[site, default: []].append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.wakeLeaseWaiters(site: site, held: true)
            }
        }
    }

    private func wakeLeaseWaiters(site: String, held: Bool) {
        guard let waiters = self.leaseWaiters.removeValue(forKey: site) else {
            return
        }
        for waiter in waiters {
            waiter.resume(returning: !held)
        }
    }

    /// `relay.fetch` / `relay.browse` on a held site: a site committed by this phone is un-fenced at once; one the
    /// cloud holds is waited for (up to 20 s); then the refusal's text, or nil to go on.
    func waitForSite(_ url: URL) async -> String? {
        let end = Date().addingTimeInterval(20.0)
        var unfenced = false
        while let lease = self.lease(for: url) {
            if lease.route.state == .committed, lease.route.device == self.deviceId || lease.route.device.isEmpty, !unfenced, AgentBrowserSession.applicationState() == .active {
                unfenced = true
                await self.postUnfence([lease.site])
                continue
            }
            if Date() > end {
                return "\(lease.holder) is using \(lease.site) in the cloud; try again when it is back on the phone"
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return nil
    }

    // MARK: CloudSyncDelegate

    public func cloudSync(_ sync: CloudSync, socketAction action: CloudFence.SocketAction) {
        switch action {
        case .none:
            break
        case .fence:
            for key in sync.pageKeys where self.fenced[key] == nil {
                self.fence(key, .socket)
            }
            self.publishStatus()
        case .checkRoutes:
            Task { @MainActor in
                let ok = await self.refreshRoutes(evaluate: false)
                if ok {
                    for (key, kind) in self.fenced where kind == .socket {
                        guard let url = self.webView(key)?.url, let site = CloudSite.site(of: url) else {
                            self.unfence(key)
                            continue
                        }
                        self.evaluate(site: site)
                    }
                }
                sync.socketRoutesChecked(resume: ok)
                self.publishStatus()
            }
        }
    }

    public func cloudSyncSocketBack(_ sync: CloudSync) {
        Task { @MainActor in
            _ = await self.refreshRoutes()
        }
    }

    public func cloudSync(_ sync: CloudSync, page: String, overBudget reason: String?) {
        self.note("budget \(page): \(reason ?? "back under")")
        self.session?.updatePresence()
    }

    public func cloudSyncNotAllowed(_ sync: CloudSync) {
        self.note("ticket refused: the feature is off for the person")
        Task { @MainActor in
            await self.refreshSettings()
        }
    }

    // MARK: DEBUG

    func debugState() -> [String: Any] {
        return [
            "on": self.isOn,
            "settings": ["enabled": self.cache.settings.enabled, "tier": self.cache.settings.tier.rawValue, "keptOnPhone": self.cache.settings.keptOnPhone, "available": self.cache.config?.available ?? false, "allowed": self.cache.config?.allowed ?? false],
            "status": CloudStatusLine.text(on: self.isOn, unreachable: self.isOn && self.sync.unreachable, cloudSites: self.routes.cloudSites),
            "routes": self.routes.routes.values.sorted { $0.site < $1.site }.map { ["site": $0.site, "state": $0.state.rawValue, "device": $0.device, "epoch": $0.epoch, "tasks": $0.tasks.map { $0.key }] as [String: Any] },
            "remote": self.remoteTasks.map { $0.key },
            "followed": self.followed.map { ["key": $0.key, "site": $0.value.site, "synced": self.sync.isSynced(page: $0.key)] as [String: Any] },
            "committable": self.committability().map { ["key": $0.0.key.id, "site": $0.1 ?? "", "verdict": $0.2.isCommittable ? "committable" : "\($0.2)"] as [String: Any] },
            "fenced": self.fenced.mapValues { $0.rawValue },
            "mirrors": Array(self.mirrors.keys).sorted(),
            "refused": self.refusedAt.mapValues { Int(Date().timeIntervalSince($0)) },
            "lastCommit": self.lastCommit,
            "sync": self.sync.debugState(),
            "log": Array(self.log.suffix(40))
        ]
    }
}

/// Watch: the cloud's last frame of a task's page, every second, read-only, with Bring back and Stop.
final class AgentCloudWatchSheet: AgentSheetView {
    var fetchFrame: (() async -> Data?)?
    var onBringBack: (() -> Void)?
    var onStop: (() -> Void)?
    private let titleText: String
    private let titleLabel = UILabel()
    private let imageView = UIImageView()
    private let statusLabel = UILabel()
    private var timer: Foundation.Timer?

    init(theme: AgentSheetTheme, title: String) {
        self.titleText = title
        super.init(theme: theme)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func loadContent() {
        self.titleLabel.text = self.titleText
        self.titleLabel.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.titleLabel.textColor = self.theme.primaryText
        self.titleLabel.textAlignment = .center
        self.titleLabel.numberOfLines = 2
        self.cardView.addSubview(self.titleLabel)
        self.imageView.contentMode = .scaleAspectFit
        self.imageView.backgroundColor = self.theme.inputBackground
        self.imageView.layer.cornerRadius = 8.0
        self.imageView.clipsToBounds = true
        self.imageView.accessibilityIdentifier = "relay-agent-cloud-watch-frame"
        self.cardView.addSubview(self.imageView)
        self.statusLabel.text = "In the cloud · read-only"
        self.statusLabel.font = .systemFont(ofSize: 13.0)
        self.statusLabel.textColor = self.theme.secondaryText
        self.statusLabel.textAlignment = .center
        self.cardView.addSubview(self.statusLabel)
        self.addButton("Bring Back to Phone", weight: .semibold, identifier: "relay-agent-cloud-watch-bringback") { [weak self] in
            guard let self else { return }
            _ = self.finish { self.onBringBack?() }
        }
        self.addButton("Stop", weight: .regular, identifier: "relay-agent-cloud-watch-stop") { [weak self] in
            guard let self else { return }
            _ = self.finish { self.onStop?() }
        }
        self.addButton("Close", weight: .regular, identifier: "relay-agent-cloud-watch-close") { [weak self] in
            guard let self else { return }
            _ = self.finish {}
        }
        self.refresh()
        self.timer = Foundation.Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.answered {
                    self.timer?.invalidate()
                    self.timer = nil
                } else {
                    self.refresh()
                }
            }
        }
    }

    private func refresh() {
        guard let fetchFrame = self.fetchFrame else {
            return
        }
        Task { @MainActor [weak self] in
            let data = await fetchFrame()
            guard let self else { return }
            if let data, let image = UIImage(data: data) {
                self.imageView.image = image
                self.statusLabel.text = "In the cloud · read-only"
            } else if self.imageView.image == nil {
                self.statusLabel.text = "No picture from the cloud yet"
            }
        }
    }

    override func layoutContent(width: CGFloat, available: CGFloat) -> CGFloat {
        let titleHeight = ceil(self.titleLabel.sizeThatFits(CGSize(width: width, height: 60.0)).height)
        self.titleLabel.frame = CGRect(x: 16.0, y: 20.0, width: width, height: titleHeight)
        let imageHeight = max(120.0, min(available - titleHeight - 40.0, width * 1.3))
        self.imageView.frame = CGRect(x: 16.0, y: 20.0 + titleHeight + 10.0, width: width, height: imageHeight)
        self.statusLabel.frame = CGRect(x: 16.0, y: self.imageView.frame.maxY + 6.0, width: width, height: 18.0)
        return titleHeight + 10.0 + imageHeight + 24.0
    }

    override func dismissUnanswered() {
        self.timer?.invalidate()
        self.timer = nil
        super.dismissUnanswered()
    }

    override var debugText: String {
        return "\(self.titleText) | \(self.statusLabel.text ?? "") | frame: \(self.imageView.image != nil)"
    }
}

// MARK: The session's side

extension AgentBrowserSession {
    /// The cached setting (the host's preferences) at start and whenever it changes (Settings › Cloud browser); then
    /// the server is asked. Returns the hand-off (the host keeps what it fetches through `onSettingsFetched`).
    @discardableResult
    public func setCloudSettings(_ cache: CloudSettingsCache?, refresh: Bool = true) -> AgentSessionCloud {
        let cloud = self.cloud ?? AgentSessionCloud(session: self)
        if self.cloud == nil {
            self.cloud = cloud
            self.installCloudLease()
        }
        if let cache {
            cloud.apply(cache)
        }
        if refresh {
            Task { @MainActor in
                await cloud.refreshSettings()
            }
        }
        return cloud
    }

    /// The hand-off, once the host set it up.
    public var cloudHandoff: AgentSessionCloud? {
        return self.cloud
    }

    /// relay.fetch / relay.browse wait for a held site (the lease).
    private func installCloudLease() {
        self.apps.native.environment?.siteLease = { [weak self] url in
            guard let cloud = self?.cloud else {
                return nil
            }
            return await cloud.waitForSite(url)
        }
    }

    func cloudHandle(_ event: AgentPluginEvent) -> Bool {
        return self.cloud?.handle(event) ?? false
    }

    /// The hide: the task keys that move to the cloud (left out of the "paused" notification).
    func cloudCommitOnHide() -> Set<AgentTaskKey> {
        return self.cloud?.commitOnHide() ?? []
    }

    func cloudFollowPages() {
        self.cloud?.followPages()
    }

    func cloudRemoteStates() -> [AgentPresenceState] {
        guard let cloud = self.cloud else {
            return []
        }
        return cloud.remoteTasks.map { cloud.presenceState($0) }
    }

    func cloudHasRemoteTask(bot: String) -> Bool {
        return self.cloud?.remoteTasks.contains { $0.bot == bot } ?? false
    }

    /// A menu's or a row's action on a remote task; false when the key is not one.
    func cloudPerform(_ action: AgentPresenceMenuAction, key: String) -> Bool {
        return self.cloud?.perform(action, key: key) ?? false
    }

    /// Keep on phone on a task here.
    func cloudKeepOnPhone(_ task: AgentTask) {
        guard let url = task.browser?.agentPageWebView?.url, let site = CloudSite.site(of: url) else {
            return
        }
        self.cloud?.keepOnPhone(site: site)
    }

    func cloudStopAll() {
        self.cloud?.stopAll()
    }

    /// The lease for the person's own browser (BrowserUI): who holds `url`'s site, unless `webView` is a task's page.
    public func cloudLease(for url: URL, webView: WKWebView?) -> (holder: String, site: String)? {
        if let webView, self.orderedTasks.contains(where: { $0.pages.contains { $0.agentPageWebView === webView } }) {
            return nil
        }
        guard let lease = self.cloud?.lease(for: url) else {
            return nil
        }
        return (lease.holder, lease.site)
    }

    /// Use here (the strip): the site comes back to the phone; true once it has.
    public func cloudUseHere(site: String) async -> Bool {
        return await self.cloud?.useHere(site: site) ?? true
    }

    // MARK: DEBUG remote

    public func cloudDebugState() -> [String: Any] {
        return self.cloud?.debugState() ?? ["on": false, "installed": false]
    }

    /// `cloud-commit`: commits as a hide would (the app stays in the foreground; no background task).
    public func cloudDebugCommit() -> [String] {
        guard let cloud = self.cloud else {
            return []
        }
        let keys = cloud.commitOnHide(debugForce: true).map { $0.id }
        // The app is still active: the sync goes on as active.
        cloud.sync.appState = AgentBrowserSession.applicationState() == .active ? .active : .background
        return keys
    }

    /// `cloud-bringback site=`.
    public func cloudDebugBringBack(site: String) {
        guard let cloud = self.cloud else {
            return
        }
        Task { @MainActor in
            await cloud.bringBack(site: site, reason: .person)
        }
    }

    /// `cloud-fence on=1|0 task=`: fences (or lets go) a task's page as a commit would, without the plugin.
    public func cloudDebugFence(task id: String?, on: Bool) -> Bool {
        guard let cloud = self.cloud, let task = self.task(id: id) ?? self.focusTask() else {
            return false
        }
        if on {
            cloud.fence(task.key.id, .commit)
        } else {
            cloud.unfence(task.key.id)
        }
        return true
    }

    /// `cloud-routes`: asks the plugin again.
    public func cloudDebugRefresh() {
        guard let cloud = self.cloud else {
            return
        }
        Task { @MainActor in
            await cloud.refreshSettings()
            _ = await cloud.refreshRoutes()
        }
    }
}

/// The take-back's merge bases on disk: `Application Support/relay-cloud/<account>/mirrors.json`, protected until the
/// first unlock, excluded from backups. A mirror holds hashes only (CloudShadowMirror).
enum CloudMirrorStore {
    static func url(account: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let safe = account.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return base.appendingPathComponent("relay-cloud", isDirectory: true).appendingPathComponent(safe.isEmpty ? "default" : safe, isDirectory: true).appendingPathComponent("mirrors.json")
    }

    static func load(account: String) -> [String: CloudShadowMirror] {
        guard let url = CloudMirrorStore.url(account: account), let data = try? Data(contentsOf: url) else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: CloudShadowMirror].self, from: data)) ?? [:]
    }

    static func save(_ mirrors: [String: CloudShadowMirror], account: String) {
        guard var url = CloudMirrorStore.url(account: account) else {
            return
        }
        if mirrors.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(mirrors) else {
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
