import Foundation
import UIKit
import WebKit
import RelayAgentBrowser
import RelayAppsCore
import RelayCloudHandoff
import RelayBrowserKit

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
// - Stop all → `cloudStopAll`;
// - the permission's properties (`allowedBots`, `stopMarked`, `permissions`) → `cloudAllowedBotsChanged` (the plugin's
//   copy of the bots the person allowed);
// - a claimed command of a task under restore → `isRestoring` / `waitForRestore` (the restoring gate);
// - the commit's released commands → `forgetSeen` (the plugin publishes them again with the same ids).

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

    /// A site's commit that got no answer.
    final class UnresolvedCommit {
        let site: String
        let tasks: [AgentTask]
        let taken: [(task: AgentTask, commands: [AgentBrowserCommand])]

        init(site: String, tasks: [AgentTask], taken: [(task: AgentTask, commands: [AgentBrowserCommand])]) {
            self.site = site
            self.tasks = tasks
            self.taken = taken
        }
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
    private var pagelessWrites: [String: CloudTransfer.PendingWrite] = [:]
    public internal(set) var routes = CloudRouteTable() {
        didSet {
            for (site, write) in self.pagelessWrites where !self.routes.ownsReturn(site: site, epoch: write.epoch, deviceId: self.deviceId) {
                write.cancel()
            }
        }
    }
    var turnActivity = CloudTurnActivity()
    private weak var choiceSheet: AgentCloudChoiceSheet?
    private var answeringChoice = false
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
    /// Sites whose final state may wait in the service's mailbox for this device (committed here, or seen in the
    /// cloud): applied on Bring back, when the route comes back to this device, at launch, and when the person turns the
    /// setting off. Kept on disk beside the mirrors.
    var pending = CloudPendingTakeBacks() {
        didSet {
            if self.pending != oldValue {
                CloudMirrorStore.savePending(self.pending, account: self.mirrorAccount)
                self.updateTicketKeeping()
            }
        }
    }
    /// Commands of a task whose page is being restored wait for the restore (at most 30 s).
    let restoreGate = CloudRestoreGate()
    /// The routes were asked at least once since the hand-off went on (an empty table says nothing before that).
    var routesKnown = false
    /// What the plugin was last told of the person's consent (nil: not told since the hand-off went on).
    var sentConsent: CloudConsent?
    /// Cloud-first: the page report last sent, and when.
    var sentReport: CloudPageReport?
    var reportSentAt: Date?
    /// Seeds sent, per "site e<epoch>" (one per start).
    var seeded = Set<String>()
    var lastStartProfile: (at: Date, value: CloudJSON)?
    var startProfileTask: Task<Void, Never>?
    /// Sites whose commit got no answer (a timeout, a 5xx): their pages stay fenced and their queued commands aside
    /// until the routes say whether the plugin committed them.
    var unresolvedCommits: [String: UnresolvedCommit] = [:]
    /// Cloud-first returns whose commit got no answer: told once the routes settle it.
    var returnsAwaitingRoutes: [String: [(Bool) -> Void]] = [:]
    /// The plugin's refusal code of the last commit per site (a return's row note says why).
    var lastCommitRefused: [String: String] = [:]
    /// Task pages being restored here, and their sites (in the page report before their web view has the site).
    var restoringSites: [String: String] = [:]
    var allowedBotsCheck: Task<Void, Never>?
    /// Sites that refused the cloud, and when (24 hours).
    var refusedAt: [String: Date] = [:]
    /// Task keys being committed (the hide).
    public internal(set) var committing = Set<String>()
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
        let mirrors = CloudMirrorStore.load(account: session.account.rawValue)
        self.mirrors = mirrors
        // Saved again at once: a mirror from before misc held hashes is hashed on load, and the old file goes.
        CloudMirrorStore.save(mirrors, account: session.account.rawValue)
        self.pending = CloudMirrorStore.loadPending(account: session.account.rawValue)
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
                // Held from the first sign of a hide (before didEnterBackground) until the commit's answer: without it
                // iOS may suspend Relay mid-commit (the simulator does so fast). Ended on becoming active again.
                self.beginCommitBackgroundTask()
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
        let settingWasOn = self.cache.isOn
        let oldTier = self.cache.settings.effectiveTier
        self.cache = cache
        if self.isOn, oldTier != cache.settings.effectiveTier {
            self.sync.tierChanged()
        }
        if self.isOn != wasOn {
            self.note("setting: \(self.isOn ? "on" : "off")")
        }
        if !self.isOn {
            // The person turned the setting off: the plugin gives the sites back and refuses new tickets (cloud_off),
            // so the ticket in hand (kept fresh while sites were away) reads their mailboxes for a last take-back.
            let finalTicket = settingWasOn && !cache.isOn ? self.sync.unexpiredTicket(margin: 5.0) : nil
            self.turnOff()
            if settingWasOn, !cache.isOn {
                Task { @MainActor in
                    await self.finalTakeBack(ticket: finalTicket)
                }
            }
        } else {
            self.followPages()
            if !wasOn {
                self.routesKnown = false
                self.sentConsent = nil
                Task { @MainActor in
                    _ = await self.refreshRoutes()
                }
            }
        }
        self.updateTicketKeeping()
        self.publishStatus()
    }

    /// The ticket stays fresh without a socket while sites may wait in a mailbox (their take-back reads it).
    func updateTicketKeeping() {
        self.sync.keepTicketFresh(self.isOn && !self.pending.isEmpty)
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
        self.startProfileTask?.cancel()
        self.startProfileTask = nil
        self.lastStartProfile = nil
        self.dismissChoice()
        for key in Array(self.fenced.keys) {
            self.unfence(key)
        }
        for key in Array(self.followed.keys) {
            self.unfollow(key)
        }
        self.sync.stop()
        self.sync.keepTicketFresh(false)
        self.idleTimer?.invalidate()
        self.idleTimer = nil
        self.allowedBotsCheck?.cancel()
        self.allowedBotsCheck = nil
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
        // A task came or went (updatePresence): a bot's last live task ending changes the bots allowed.
        self.allowedBotsChanged()
        guard let session = self.session, self.isOn else {
            return
        }
        var live = Set<String>()
        for task in session.liveTasks() {
            guard let page = task.browser, page.agentPageApp == nil, let webView = page.agentPageWebView, let url = webView.url, let site = CloudSite.site(of: url) else {
                continue
            }
            let key = task.key.id
            // Phone-only is a hard boundary, including close/commit and
            // any export still being computed when the setting changed.
            if self.cache.settings.keptOnPhone.contains(site) {
                if self.followed[key] != nil { self.unfollow(key) }
                continue
            }
            live.insert(key)
            // A user-initiated retry always performs its own fresh read.
            let keepLocal = self.refusedAt[site].map { Date().timeIntervalSince($0) < CloudFence.refusalMemory } == true ||
                task.cloudFallback == "login_required"
            defer { self.sync.pauseWarmSync(page: key, paused: keepLocal) }
            let excluded = Set(self.cache.settings.keptOnPhone)
            if let existing = self.followed[key], existing.webView === webView, existing.page.phoneOnly == excluded {
                if existing.site != site {
                    existing.site = site
                    self.sync.register(page: key, site: site, source: existing.page)
                }
                continue
            }
            // A settings change invalidates pending reads of an earlier
            // redirect history, even when the visible origin is unchanged.
            if self.followed[key] != nil { self.unfollow(key) }
            let source = CloudWebPage(webView: webView, phoneOnly: excluded)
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

    func unfollow(_ key: String) {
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
        if let site = CloudSite.site(of: url), self.cache.settings.keptOnPhone.contains(site) {
            self.unfollow(key)
            self.allowedBotsChanged()
            return
        }
        if let site = CloudSite.site(of: url), site != followed.site {
            followed.site = site
            self.sync.register(page: key, site: site, source: followed.page)
            self.allowedBotsChanged() // the report names the page's site
        }
        self.sync.pageChanged(key, kind: "navigation")
        self.checkDoneURL(key: key, webView: webView)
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
            facts.refusedAt = task.cloudFallback == "login_required" ? Date() : self.refusedAt[site]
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
    /// final storage delta if time allows. The hold is per site: a site moves only when every live task on it may move
    /// (CloudFence.commitBySite); one task the person is using keeps the whole site, and its other tasks, here.
    func commitOnHide(debugForce: Bool = false) -> Set<AgentTaskKey> {
        self.sync.appState = .background
        self.idleTimer?.invalidate()
        self.idleTimer = nil
        guard self.isOn, self.committing.isEmpty else {
            if self.committing.isEmpty {
                self.endBackgroundTask()
            }
            return []
        }
        let verdicts = self.committability()
        let decision = CloudFence.commitBySite(verdicts.map { CloudFence.SitePage(key: $0.0.key.id, site: $0.1, verdict: $0.2) })
        for (task, site, _) in verdicts {
            if let reason = decision.kept[task.key.id] {
                self.note("hide: \(task.key.id) (\(site ?? "-")) stays: \(reason)")
            }
        }
        let moving = decision.committedKeys
        // A site whose last commit got no answer stays as it is until the routes tell.
        let candidates = verdicts.filter { moving.contains($0.0.key.id) && self.unresolvedCommits[$0.1 ?? ""] == nil }
        guard !candidates.isEmpty else {
            // Nothing moves: the background task begun at the resign is not needed.
            self.endBackgroundTask()
            return []
        }
        self.committing = Set(candidates.map { $0.0.key.id })
        self.sync.inBackgroundTask = true
        if !debugForce {
            self.beginCommitBackgroundTask()
        }
        let hideAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        let tasks = candidates.map { (task: $0.0, site: $0.1 ?? "") }
        Task { @MainActor in
            await self.commit(tasks, hideAt: hideAt, debugForce: debugForce, returning: nil)
        }
        return Set(candidates.map { $0.0.key })
    }

    /// Relay is in the foreground again: a commit still on its way is dropped (the pages would be fenced while the
    /// person uses them, with an old `hide_at`).
    private func commitAbandoned(debugForce: Bool) -> Bool {
        return !debugForce && AgentBrowserSession.applicationState() == .active
    }

    /// `returning` (cloud-first, docs/relay-cloud-first.md): the person's part is over and the pages go back to the cloud
    /// now, Relay open: no background task, no abandon on becoming active, `immediate` with each task's note, no
    /// notification. `done` gets whether the sites were committed (false: refused, or not known yet: the pages stay
    /// here).
    func commit(_ tasks: [(task: AgentTask, site: String)], hideAt: Int64, debugForce: Bool, returning: [String: String]?, returnSnapshot: String? = nil, done: ((Bool) -> Void)? = nil) async {
        guard let session = self.session else {
            done?(false)
            return
        }
        var landed = false
        var awaitingRoutes = false
        defer {
            self.committing.removeAll()
            if returning == nil {
                self.sync.inBackgroundTask = false
                self.endBackgroundTask()
            }
            if !awaitingRoutes {
                done?(landed)
            }
        }
        // The budget from the hide (CloudCommitBudget): the request leaves within about 4 s whatever a phase waits for
        // (a backgrounded page's JavaScript may not answer at all). Each phase's time goes into the log and lastCommit.
        let guarded = tasks.first { returning?[$0.task.key.id] != nil && $0.task.personHas }?.task
        let waitId = guarded?.personReturnWait
        guard (returning == nil) == (returnSnapshot == nil), guarded == nil || waitId != nil else {
            CloudTransferDiagnostics.record(returnSnapshot, .eligibility, .userControl)
            return
        }
        let budget = CloudCommitBudget(hide: Date(timeIntervalSince1970: Double(hideAt) / 1000.0), explicitReturn: returnSnapshot != nil)
        var phases: [String: Int] = [:]
        var mark = Date()
        let lap: (String) -> Void = { name in
            phases[name] = Int(Date().timeIntervalSince(mark) * 1000)
            mark = Date()
        }
        // 1. A running command gets until the grace's end (1.5 s after the hide) to finish and deliver.
        while Date() < budget.graceEnd, tasks.contains(where: { $0.task.runningCommand != nil }) || session.deliveriesInFlight > 0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        lap("grace")
        var interrupted: [CloudInterrupted] = []
        // 2. Claimed but only queued: taken off the queue now (nothing runs them on a fenced page); released in the
        // commit, or put back if there is no commit.
        var takenQueues: [(task: AgentTask, commands: [AgentBrowserCommand])] = []
        for (task, _) in tasks {
            if let running = task.runningCommand {
                let phase: CloudInterrupted.Phase = session.store.pending[running.id]?.phase == .delivering ? .delivering : .executing
                interrupted.append(CloudInterrupted(id: running.id, phase: phase))
            }
            if !task.queue.isEmpty {
                takenQueues.append((task: task, commands: task.queue))
                task.queue.removeAll()
            }
        }
        let taken = takenQueues
        let released = taken.flatMap { $0.commands.map { $0.id } }
        // 3. The fence's rule list on every page (native: it applies whether the page's JavaScript runs or not).
        for (task, _) in tasks {
            await self.fenceRulesNow(task.key.id)
        }
        lap("fence")
        // 4. Each page, the pages together, by the pages' mark (3.5 s after the hide): the pause (new fetch/XHR held);
        // when the page's script answers it, what was in flight drains (a token refresh under way writes its rotated
        // token first) and the final delta carries storage and cookies; when it does not (asleep in the background,
        // so nothing in it runs either), the cookie delta alone (no page script).
        // A hard deadline (CloudRace): at the pages' mark the commit goes on with what finished; a page that did not
        // finish keeps the shadow of its warm sync (the take-back's merge covers the gap), and the step it was at is
        // logged.
        let keys = tasks.map { $0.task.key.id }
        phases["bgLeftAtPages"] = Int(min(UIApplication.shared.backgroundTimeRemaining, 999.0) * 1000)
        let gate = returnSnapshot == nil ? nil : CloudTabGate(tabs: keys.count)
        let jobs: [@MainActor (Int, CloudRace.Progress) async -> String] = keys.map { key in
            return { [weak self] index, progress in
                guard let self else { return "gone" }
                return await self.finalDelta(key, budget: budget, index: index, progress: progress, returnSnapshot: returnSnapshot, tabs: keys.count, gate: gate)
            }
        }
        let race = await CloudRace.run(deadline: budget.pagesEnd, jobs: jobs)
        var outcomes: [String: Int] = [:]
        for (_, result) in race.finished {
            outcomes[result, default: 0] += 1
        }
        if !race.timedOut.isEmpty {
            CloudTransferDiagnostics.record(returnSnapshot, .capture, .timeout, pages: race.timedOut.count)
        }
        for (index, step) in race.timedOut.sorted(by: { $0.key < $1.key }) {
            outcomes["deadline at \(step)", default: 0] += 1
            self.note("commit: \(keys[index]) hit the deadline at \(step); its warm sync stands")
        }
        lap("pages")
        // A worker can take ownership as soon as the POST leaves. Do not
        // make that possible before the matching base is durable. Recheck
        // identity and consent below, after suspension for the write.
        self.saveMirrors(keys)
        guard await CloudMirrorStore.flush(account: self.mirrorAccount), self.session === session,
              self.isOn, !Task.isCancelled else {
            self.putBack(taken.filter { session.task(id: $0.task.key.id) === $0.task && $0.task.browser != nil }, why: "merge base not saved")
            for (task, site) in tasks where self.routes.isPhones(site: site, deviceId: self.deviceId) {
                self.unfence(task.key.id)
            }
            CloudTransferDiagnostics.record(returnSnapshot, .commit, .notSaved)
            self.note("commit: could not persist merge base or the session closed")
            return
        }
        lap("saved")
        if let returnSnapshot {
            // Require a successful storage delta for THIS pass. isSynced by itself
            // also describes a successful older pass if the last read timed out.
            let ready = outcomes["storage"] == tasks.count && keys.allSatisfy { self.sync.isSynced(page: $0) }
            guard ready, let first = tasks.first, self.isCloudFirst,
                  !self.cache.settings.keptOnPhone.contains(first.site),
                  !session.liveTasks().contains(where: { other in
                      other.personHas && other !== guarded &&
                      other.browser?.agentPageWebView?.url.flatMap { CloudSite.site(of: $0) } == first.site
                  }),
                  tasks.allSatisfy({ item in
                      guard item.task.returningToCloud, item.task.returningSnapshot == returnSnapshot,
                            item.task.personReturnWait == (item.task === guarded ? waitId : nil),
                            item.task.personHas == (item.task === guarded),
                            let url = item.task.browser?.agentPageWebView?.url else { return false }
                      return session.task(id: item.task.key.id) === item.task && CloudSite.site(of: url) == item.site &&
                          self.sync.confirms(page: item.task.key.id, snapshot: returnSnapshot, url: url.absoluteString)
                  }) else {
                self.note("return: no confirmed final state or the person stopped the task (\(outcomes))")
                CloudTransferDiagnostics.record(returnSnapshot, .commit, ready ? .stale : .notConfirmed,
                    pages: tasks.count, elapsedMs: Int(max(0, Date().timeIntervalSince(budget.hide)) * 1000))
                for (task, site) in tasks {
                    if let issue = self.sync.returnFailure(page: task.key.id, snapshot: returnSnapshot) {
                        switch issue {
                        case .changedCookies, .changedStorage, .changedDatabase, .changedCache, .changedInput, .changedPage,
                             .wrongDocument, .verificationMismatch:
                            self.lastCommitRefused[site] = "snapshot_changed"
                        case .storageIncomplete, .nonPortableKeys, .skippedDatabase, .missingStorage:
                            self.lastCommitRefused[site] = "snapshot_incomplete"
                        case .offline, .disconnected:
                            self.lastCommitRefused[site] = "snapshot_connection"
                        case .timeout, .busy, .pageAsleep:
                            self.lastCommitRefused[site] = "snapshot_busy"
                        case .tooLarge:
                            self.lastCommitRefused[site] = "snapshot_size"
                        case .rateLimit:
                            self.lastCommitRefused[site] = "snapshot_rate"
                        default: break
                        }
                        continue
                    }
                    if outcomes["page did not answer"] != nil || outcomes["storage (unsettled)"] != nil || !race.timedOut.isEmpty {
                        self.lastCommitRefused[site] = "snapshot_busy"
                        continue
                    }
                    guard let why = self.sync.overBudget(page: task.key.id) else { continue }
                    if why.contains("too large") || why.contains("exceeds") {
                        self.lastCommitRefused[site] = "snapshot_size"
                    } else if why.contains("minute") || why.contains("rate limit") {
                        self.lastCommitRefused[site] = "snapshot_rate"
                    }
                }
                self.putBack(taken.filter { session.task(id: $0.task.key.id) === $0.task && $0.task.browser != nil }, why: "return not sent")
                for (task, site) in tasks where self.routes.isPhones(site: site, deviceId: self.deviceId) {
                    self.unfence(task.key.id)
                }
                return
            }
        }
        if returning == nil, self.commitAbandoned(debugForce: debugForce) {
            // Before the request: nothing was committed by this device. A site some other route holds meanwhile (the
            // plugin's away commit, another device) is not let go here: it goes the normal way (un-fence or Bring back).
            self.note("commit: abandoned before the request, Relay is active again (\(self.phaseText(phases)))")
            self.putBack(taken, why: "active again")
            for site in Set(tasks.map { $0.site }) {
                if self.routes.isPhones(site: site, deviceId: self.deviceId) {
                    for (task, taskSite) in tasks where taskSite == site {
                        self.unfence(task.key.id)
                    }
                } else {
                    self.evaluate(site: site)
                }
            }
            self.lastCommit = ["hideAt": hideAt, "abandoned": true, "phases": phases, "pages": outcomes]
            return
        }
        // 6. The commit.
        var sites: [String: [CloudCommitTask]] = [:]
        for (task, site) in tasks {
            let url = task.browser?.agentPageWebView?.url?.absoluteString ?? ""
            let bot = task.bot.botUserId
            let grant = CloudEvalGrant(trusted: session.isTrusted(bot), origins: Array(session.siteGrants[bot] ?? []).sorted())
            sites[site, default: []].append(CloudCommitTask(bot: bot, task: task.key.task, title: task.title ?? "", url: url, eval: grant, note: returning?[task.key.id]))
        }
        let consent = self.consentNow()
        let allowedBots = consent.bots
        // The report goes with the commit, without the pages that move (they are the cloud's from now on).
        let movingKeys = Set(tasks.map { $0.task.key.id })
        let report = self.pageReport(excluding: movingKeys)
        var request = CloudCommitRequest(deviceId: self.deviceId, hideAt: hideAt, sites: sites.keys.sorted().map { CloudCommitSite(site: $0, tasks: sites[$0] ?? []) }, interrupted: interrupted, released: released, allowedBots: consent.bots, continueTasks: consent.tasks, immediate: returning != nil, report: self.cache.isOn ? report : nil)
        if let waitId {
            request.requireCloud = true
            request.returnWait = waitId
        }
        request.returnSnapshot = returnSnapshot
        let started = Date()
        phases["toRequest"] = Int(started.timeIntervalSince(budget.hide) * 1000)
        CloudTransferDiagnostics.record(returnSnapshot, .commit, .started, pages: tasks.count)
        let response = await self.plugin.request(method: "POST", path: CloudPaths.commit, body: JSONEncoder.cloud(request), timeout: 4.0)
        lap("request")
        CloudTransferDiagnostics.record(returnSnapshot, .commit, response == nil ? .offline : .ready,
            status: response?.status, elapsedMs: phases["request"])
        var committedSites: [String] = []
        if let response, response.status == 200, let answer = try? JSONDecoder().decode(CloudRoutesResponse.self, from: response.body) {
            // The plugin has the released commands: it publishes them again with the same ids (a return within 10 s
            // un-fences the site and they come back here), so this device must take them again.
            for (_, commands) in taken {
                for command in commands {
                    session.store.setPhase(nil, for: command.id)
                }
            }
            session.forgetSeen(released)
            self.sentConsent = consent
            self.sentReport = report
            self.reportSentAt = Date()
            let now = Int64(Date().timeIntervalSince1970 * 1000.0)
            for route in answer.routes {
                if let refused = route.refused {
                    // Not committable on the server's side: the route stays phone and the page here goes on.
                    self.note("commit: \(route.site) refused (\(refused))")
                    CloudTransferDiagnostics.record(returnSnapshot, .commit, .refusal(refused))
                    self.lastCommitRefused[route.site] = refused
                    for (task, site) in tasks where site == route.site {
                        self.unfence(task.key.id)
                    }
                    continue
                }
                self.routes.apply(route)
                if route.state != .phone {
                    committedSites.append(route.site)
                    let routeTasks = tasks.filter { $0.site == route.site }.map { CloudRouteTask(bot: $0.task.bot.botUserId, botName: $0.task.botName, task: $0.task.key.task, title: $0.task.title, channel: $0.task.channelId, url: $0.task.browser?.agentPageWebView?.url?.absoluteString) }
                    self.pending.noteCommitted(site: route.site, tasks: route.tasks.isEmpty ? routeTasks : route.tasks, epoch: route.epoch, now: now)
                }
            }
        } else if let response, response.status >= 400, response.status < 500 {
            // Refused outright (nothing committed): the pages stay here (paused by iOS, as without the hand-off), and so
            // do their commands.
            self.note("commit: refused (\(response.status))")
            self.putBack(taken, why: "no commit")
            for (task, _) in tasks {
                self.unfence(task.key.id)
            }
            if returning == nil {
                self.notifyPaused(tasks.map { $0.task })
            }
        } else {
            // No answer (a timeout, a 5xx, an unreadable body): the plugin may have committed, and then holds the
            // released commands. The pages stay fenced and the commands aside until the routes say (now, or on the
            // next refresh); only a site the plugin says is this phone's gets them back.
            self.note("commit: no answer (\(response.map { "\($0.status)" } ?? "unreachable")); asking the routes")
            for site in Set(tasks.map { $0.site }) {
                let siteTasks = tasks.filter { $0.site == site }.map { $0.task }
                self.unresolvedCommits[site] = UnresolvedCommit(site: site, tasks: siteTasks, taken: taken.filter { item in siteTasks.contains { $0 === item.task } })
            }
            for attempt in 0 ..< 3 where !self.unresolvedCommits.isEmpty {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                if UIApplication.shared.applicationState == .background, UIApplication.shared.backgroundTimeRemaining < 3.0 {
                    break
                }
                _ = await self.refreshRoutes(evaluate: false)
            }
            committedSites = self.lastResolvedLanded.filter { site in tasks.contains { $0.site == site } }
            self.lastResolvedLanded = []
            if !self.unresolvedCommits.isEmpty {
                self.note("commit: \(self.unresolvedCommits.keys.sorted().joined(separator: ",")) unresolved; fenced until the routes answer")
                let open = Set(tasks.map { $0.site }).filter { self.unresolvedCommits[$0] != nil }
                if returning != nil, let done, let site = open.first, open.count == 1 {
                    // A return with no answer is neither landed nor failed: the hand-over stays open and the page fenced
                    // until the routes settle it (review 2, #4).
                    self.returnsAwaitingRoutes[site, default: []].append(done)
                    awaitingRoutes = true
                }
            }
        }
        self.lastCommit = ["hideAt": hideAt, "sites": sites.keys.sorted(), "committed": committedSites, "interrupted": interrupted.map { $0.id }, "released": released, "allowedBots": allowedBots.count, "ms": Int(Date().timeIntervalSince(started) * 1000), "phases": phases, "pages": outcomes]
        self.note("commit: \(committedSites.joined(separator: ",")) (interrupted \(interrupted.count), released \(released.count); \(self.phaseText(phases)); pages \(outcomes.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", ")))")
        // 7. Queue the merge bases before releasing the committed pages.
        let moved = tasks.filter { committedSites.contains($0.site) }
        landed = !moved.isEmpty && moved.count == tasks.count
        CloudTransferDiagnostics.record(returnSnapshot, .commit, awaitingRoutes ? .pending : landed ? .success : .failed,
            pages: moved.count)
        self.saveMirrors(moved.map { $0.task.key.id })
        // 8. One notification for what moved (not for a return: the person is looking).
        if !moved.isEmpty, returning == nil {
            self.notifyMoved(moved)
        }
        // 9. The storage delta once more, if time allows (bounded too; the page is fenced, so this only catches a late
        // write), and the merge base again.
        var storageSynced: [String] = []
        for item in moved where returnSnapshot == nil && (UIApplication.shared.backgroundTimeRemaining > 3.0 || UIApplication.shared.applicationState != .background) {
            if await self.sync.syncStorage(page: item.task.key.id) {
                storageSynced.append(item.task.key.id)
            }
        }
        self.saveMirrors(storageSynced)
        if !(await CloudMirrorStore.flush(account: self.mirrorAccount)) {
            self.note("commit: late merge update not persisted")
        }
        self.publishStatus()
    }

    /// No commit: the queued commands taken off at the hide are this device's again, in their order, before anything
    /// queued since (their ids stay seen: the plugin never heard of a release).
    private func putBack(_ taken: [(task: AgentTask, commands: [AgentBrowserCommand])], why: String) {
        guard let session = self.session, !taken.isEmpty else {
            return
        }
        for (task, commands) in taken {
            task.queue.insert(contentsOf: commands, at: 0)
            for command in commands {
                session.store.setPhase(.queued, for: command)
            }
        }
        self.note("commit: \(taken.reduce(0) { $0 + $1.commands.count }) queued command(s) kept here (\(why))")
    }

    /// Sites the last resolution found committed (the commit's own notification and merge bases use it).
    var lastResolvedLanded: [String] = []

    /// After a routes refresh: each site whose commit got no answer is settled by its route (CloudFence.commitOutcome).
    /// Landed: the plugin holds the released commands (it publishes them again with the same ids), the site is pending
    /// a take-back. Not landed: the commands are this device's again and the pages go on.
    func resolveUnresolvedCommits() {
        guard let session = self.session, !self.unresolvedCommits.isEmpty else {
            return
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        var settled: [(waiters: [(Bool) -> Void], landed: Bool)] = []
        for (site, commit) in self.unresolvedCommits {
            let route = self.routes.route(site: site)
            let outcome = CloudFence.commitOutcome(route: route, deviceId: self.deviceId)
            if let waiters = self.returnsAwaitingRoutes.removeValue(forKey: site) {
                if case .landed = outcome {
                    settled.append((waiters: waiters, landed: true))
                } else {
                    settled.append((waiters: waiters, landed: false))
                }
            }
            switch outcome {
            case .landed:
                let ids = commit.taken.flatMap { $0.commands.map { $0.id } }
                for id in ids {
                    session.store.setPhase(nil, for: id)
                }
                session.forgetSeen(ids)
                let routeTasks = commit.tasks.map { CloudRouteTask(bot: $0.bot.botUserId, botName: $0.botName, task: $0.key.task, title: $0.title, channel: $0.channelId, url: $0.browser?.agentPageWebView?.url?.absoluteString) }
                self.pending.noteCommitted(site: site, tasks: (route?.tasks.isEmpty ?? true) ? routeTasks : (route?.tasks ?? routeTasks), epoch: route?.epoch ?? 0, now: now)
                self.saveMirrors(commit.tasks.map { $0.key.id })
                self.lastResolvedLanded.append(site)
                self.note("commit: \(site) had landed (the routes say \(route?.state.rawValue ?? "-"))")
            case .notLanded:
                self.putBack(commit.taken, why: "the routes say the phone has \(site)")
                for task in commit.tasks {
                    self.unfence(task.key.id)
                }
                if AgentBrowserSession.applicationState() == .background {
                    self.notifyPaused(commit.tasks)
                }
                self.note("commit: \(site) had not landed")
            }
        }
        self.unresolvedCommits.removeAll()
        for item in settled {
            for waiter in item.waiters {
                waiter(item.landed)
            }
        }
    }

    /// The pages' merge bases as the sync has them now, kept (and saved) for their take-back.
    private func saveMirrors(_ keys: [String]) {
        var mirrors = self.mirrors
        for key in keys {
            if let mirror = self.sync.mirror(page: key) {
                mirrors[key] = mirror
            }
        }
        if mirrors != self.mirrors {
            self.mirrors = mirrors
        }
    }

    /// The commit's background task (once; while the hand-off runs and a task page is followed).
    func beginCommitBackgroundTask() {
        guard self.backgroundTask == .invalid, self.isOn, !self.followed.isEmpty else {
            return
        }
        self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Relay cloud commit") { [weak self] in
            MainActor.assumeIsolated {
                self?.note("hide: background task expired")
                self?.endBackgroundTask()
            }
        }
        if self.backgroundTask == .invalid {
            self.note("hide: no background task granted")
        }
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
        let strings = moved.first.map { session.strings($0.task) } ?? AgentStrings(AgentBrowserSession.chromeLanguage)
        if moved.count == 1, let first = moved.first {
            host.notifyPerson(id: "relay-agent-cloud", title: strings.notifyCloudTitle(first.task.label), body: strings.notifyCloudBody(bot: first.task.botName, site: first.site), userInfo: ["relayAgentAccount": session.account.rawValue, "relayAgentTask": first.task.key.id])
        } else {
            let names = moved.map { "\($0.task.label) (\($0.site))" }
            host.notifyPerson(id: "relay-agent-cloud", title: strings.notifyCloudManyTitle(moved.count), body: strings.notifyCloudManyBody(names), userInfo: ["relayAgentAccount": session.account.rawValue])
        }
        session.debugEvents.append("background: cloud notification posted (\(moved.count))")
    }

    private func notifyPaused(_ tasks: [AgentTask]) {
        guard let session = self.session, let host = session.presenceHost, !tasks.isEmpty else {
            return
        }
        let names = tasks.map { $0.label }
        // The commit did not take them: the Live Activity says paused, not in the cloud.
        session.activityMoving.subtract(tasks.map { $0.key })
        session.activityChanged(.background)
        let strings = session.strings(tasks[0])
        host.notifyPerson(id: "relay-agent-paused", title: tasks.count == 1 ? strings.notifyPausedTitle(names[0]) : strings.notifyPausedManyTitle(tasks.count), body: strings.notifyCloudFailedBody(names), userInfo: ["relayAgentAccount": session.account.rawValue])
    }

    // MARK: The fence

    /// The commit's fence, native part only (the rule list): the page's pause comes with its final delta.
    func fenceRulesNow(_ key: String) async {
        guard let webView = self.webView(key) else {
            return
        }
        if self.fenced[key] == nil {
            self.note("fence \(key) (commit)")
        }
        self.fenced[key] = .commit
        await CloudTransfer.fenceRules(webView, true)
    }

    /// One page's last word before the commit, by the budget's pages mark: the pause; then, if the page's script
    /// answered, the settle and the storage-and-cookie delta (the cookie delta alone when that one does not go
    /// through); if not, the cookie delta alone. What happened, for the log.
    private func finalDelta(_ key: String, budget: CloudCommitBudget, index: Int, progress: CloudRace.Progress, returnSnapshot: String?, tabs: Int, gate: CloudTabGate?) async -> String {
        // A tab that gives up before its read must not hold the others.
        defer { gate?.arrive(index) }
        guard let webView = self.webView(key) else {
            CloudTransferDiagnostics.record(returnSnapshot, .fence, .noPage)
            return "no page"
        }
        CloudTransferDiagnostics.record(returnSnapshot, .fence, .started)
        progress.step(index, "pause")
        let awake = await CloudTransfer.pause(webView, true, within: min(returnSnapshot == nil ? CloudCommitBudget.pauseAnswer : 1.0, budget.left(until: budget.pagesEnd)))
        guard awake else {
            if returnSnapshot != nil {
                CloudTransferDiagnostics.record(returnSnapshot, .fence, .pageAsleep)
                return "page did not answer"
            }
            progress.step(index, "cookies (script asleep)")
            let cookies = await self.sync.syncCookies(page: key, within: budget.left(until: budget.pagesEnd))
            return cookies ? "cookies (script asleep)" : "nothing (script asleep)"
        }
        var settled = true
        let settleLimit = budget.settleLimit()
        if settleLimit > 0.05 {
            progress.step(index, "settle")
            settled = await CloudTransfer.settle(webView, limit: settleLimit, quiet: 0.2)
        }
        CloudTransferDiagnostics.record(returnSnapshot, .settle, settled ? .ready : .notSettled)
        if let gate {
            progress.step(index, "tabs")
            gate.arrive(index)
            guard await gate.everyone(until: budget.pagesEnd) else { return "other tabs not settled" }
        }
        progress.step(index, "storage")
        if await self.sync.syncStorage(page: key, within: budget.left(until: budget.pagesEnd), returnSnapshot: returnSnapshot, returnTabs: tabs) {
            return settled ? "storage" : "storage (unsettled)"
        }
        if returnSnapshot != nil { return "storage not confirmed" }
        progress.step(index, "cookies")
        let cookies = await self.sync.syncCookies(page: key, within: budget.left(until: budget.pagesEnd))
        return cookies ? "cookies" : "nothing"
    }

    func phaseText(_ phases: [String: Int]) -> String {
        return ["grace", "fence", "pages", "toRequest", "request", "bgLeftAtPages"].compactMap { name in phases[name].map { "\(name) \($0) ms" } }.joined(separator: ", ")
    }

    /// The fence, awaited: the rule list and the page's pause are in place when it returns.
    func fenceNow(_ key: String, _ kind: FenceKind) async {
        guard let webView = self.webView(key) else {
            return
        }
        if self.fenced[key] == nil {
            self.note("fence \(key) (\(kind.rawValue))")
        }
        self.fenced[key] = kind
        await CloudTransfer.fence(webView, true)
    }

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
        self.sync.releaseReturn(page: key)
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
        if self.committing.isEmpty {
            self.endBackgroundTask()
        }
        guard self.isOn else {
            return
        }
        self.session?.presenceHost?.withdrawNotification(id: "relay-agent-cloud")
        // The page report again on every return (the plugin keeps the cloud-first starts for a device that reported lately).
        self.reportSentAt = nil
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
        let asked = Date()
        guard let response = await self.plugin.request(method: "GET", path: CloudPaths.routes(deviceId: self.deviceId), body: nil, timeout: 10.0), response.status == 200, let answer = try? JSONDecoder().decode(CloudRoutesResponse.self, from: response.body) else {
            self.note("routes: unreachable")
            return false
        }
        // An answer older than a change that landed meanwhile (an event, a commit) does not undo it (epochs).
        let previousBots = Set(self.routes.remoteTasks().map { $0.bot })
        self.routes.replaceAll(answer.routes, requestedAt: asked)
        self.routesKnown = true
        self.allowAlwaysAllowed(Set(self.routes.remoteTasks().map { $0.bot }))
        // A commit with no answer is settled first: its sites' pages stay fenced until then.
        self.resolveUnresolvedCommits()
        self.notePending()
        // Give-backs no device took yet (`pending_takeback`: Relay was closed when the cloud gave the site back): this
        // device takes them back as a Bring back would, then adopts them (evaluateAll, through the pending sites).
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        for route in answer.routes where route.pendingTakeback && self.routes.epochs[route.site] == route.epoch {
            self.pending.note(route, deviceId: self.deviceId, now: now)
        }
        self.releaseEndedSessions(previousBots, updates: answer.routes)
        self.showPendingChoice()
        self.allowedBotsChanged()
        if evaluate {
            self.evaluateAll()
        }
        self.session?.updatePresence()
        self.publishStatus()
        return true
    }

    func evaluateAll() {
        var sites = Set(self.routes.routes.keys)
        // Sites whose state may wait in a mailbox (launch: the routes list no phone route).
        sites.formUnion(self.pending.sites.keys)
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
        if self.unresolvedCommits[site] != nil {
            // Its commit got no answer: it stays as it is until the routes say (resolveUnresolvedCommits).
            return
        }
        let route = self.routes.route(site: site)
        let action = CloudFence.returnAction(route: route, deviceId: self.deviceId, now: Date(), personAsked: personAsked)
        switch action {
        case .resumeHere:
            if self.isReturning(site: site) {
                // The site is still this phone's while its pages upload. Letting them go here (the 15 s timer) would
                // cancel the upload; the return lets them go itself when it fails.
                break
            }
            if self.routesKnown, self.pending.entry(site: site) != nil, !self.bringingBack.contains(site) {
                if self.pending.due(in: self.routes, deviceId: self.deviceId).contains(site) {
                    // The site came back to this device without a Bring back from here (a give-back while Relay was
                    // away, a service restart, Stop): its final state waits in the mailbox.
                    Task { @MainActor in
                        await self.takeBack(site: site, client: nil)
                    }
                    break
                } else if self.pending.heldElsewhere(in: self.routes, deviceId: self.deviceId).contains(site) {
                    // Another device took it back and applies the mailbox.
                    self.pending.remove(site: site)
                }
            }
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
            if let route, route.state == .cloud {
                self.closeLocalPages(on: route)
            }
        case .elsewhere:
            break
        }
        self.session?.updatePresence()
    }

    /// The person's part is over and the site's pages are on their way to the cloud.
    private func isReturning(site: String) -> Bool {
        return self.localKeys(site: site).contains { key in
            self.committing.contains(key) && self.session?.task(id: key)?.returningSnapshot != nil
        }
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
            self.pending.note(route, deviceId: self.deviceId, now: Int64(Date().timeIntervalSince1970 * 1000.0))
        }
        for site in sites where !answered.contains(site) {
            // No route back: the phone's.
            self.routes.remove(site: site)
        }
        for site in sites where self.routes.route(site: site) == nil || self.routes.route(site: site)?.heldBy(device: self.deviceId) == true {
            // Un-fenced before any takeover: nothing waits in a mailbox.
            self.pending.remove(site: site)
        }
        for site in sites {
            self.evaluate(site: site)
        }
    }

    /// Route events are account-wide. A local tab on another device can
    /// share this site without participating in this transfer.
    func closeLocalPages(on route: CloudRoute) {
        let site = route.site
        guard let session = self.session else {
            return
        }
        for key in self.localKeys(site: site) where route.confirmsReturn(key: key, wait: nil, snapshot: nil) {
            guard let task = session.task(id: key) else {
                continue
            }
            // The button still owns its wait. Finish it before disposing of the source page.
            if task.personHas { continue }
            if let receipt = task.returningSnapshot, route.origin != "return" || route.returnSnapshot != receipt { continue }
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

    /// An older restore may have been reading cookies when the next hand-over arrived. The
    /// phone route is no longer in routes.routes, so a queued Bring back alone would miss it.
    private func finishSiteReturn(_ site: String, epoch: Int64) {
        self.bringingBack.remove(site)
        let again = self.bringBackAgain.removeValue(forKey: site)
        if let latest = self.pending.entry(site: site)?.adopt, latest > epoch {
            self.note("take back \(site): a newer return e\(latest) arrived during e\(epoch)")
            self.evaluate(site: site)
        } else if let again, let route = self.routes.route(site: site), !route.heldBy(device: self.deviceId) {
            Task { @MainActor in
                await self.bringBack(site: site, reason: again)
            }
        }
    }

    /// `POST /v2/cloud/bringback`, then (when the route is the phone's) the mailbox into each task's new staged page,
    /// made through the cap (evict-or-wait as for a new page), the hand-over's card on it if the bot handed over. The
    /// site's tasks are under restore from the start: a command the plugin publishes as the route comes back waits for
    /// the restore (CloudRestoreGate). The mailbox is acknowledged only once every page took it.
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
        var returnEpoch = self.routes.epochs[site] ?? 0
        let before = self.routes.route(site: site)
        let routeTasks = before?.tasks ?? self.pending.entry(site: site)?.tasks ?? []
        let keys = routeTasks.map { $0.key }
        self.restoreGate.begin(keys)
        self.beginRestoring(keys, site: site)
        defer {
            self.restoreGate.end(keys)
            self.endRestoring(keys)
            self.finishSiteReturn(site, epoch: returnEpoch)
        }
        if let before {
            self.pending.note(before, deviceId: self.deviceId, now: Int64(Date().timeIntervalSince1970 * 1000.0))
        }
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
        guard await self.waitUntilPhones(site: site, timeout: 90.0) else {
            self.note("bring back \(site): the cloud did not give it back in 90 s")
            return
        }
        returnEpoch = self.routes.epochs[site] ?? 0
        let isCurrent = { self.routes.ownsReturn(site: site, epoch: returnEpoch, deviceId: self.deviceId) }
        let client = await self.sync.validTicket().map { CloudServiceClient(ticket: $0) }
        var fetched = await client?.fetchMailbox(site: site) ?? .failed
        for _ in 0 ..< 2 where fetched == .failed {
            // Not reached is not "no mailbox": asked again before giving up for now.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            fetched = await client?.fetchMailbox(site: site) ?? .failed
        }
        guard isCurrent() else { return }
        if fetched == .failed {
            // The state stays with the service: the site is pending, and its take-back (on the next evaluation, or at
            // launch) reads the mailbox again. Nothing is reopened at the route's address meanwhile.
            if self.pending.entry(site: site) == nil {
                self.pending.noteCommitted(site: site, tasks: routeTasks, epoch: before?.epoch ?? 0, now: Int64(Date().timeIntervalSince1970 * 1000.0))
            }
            self.note("bring back \(site): the mailbox could not be read\(client == nil ? " (no ticket)" : ""); the take-back tries again")
            self.wakeLeaseWaiters(site: site, held: false)
            session.updatePresence()
            self.publishStatus()
            return
        }
        var mailbox: CloudMailbox?
        if case let .found(found) = fetched {
            if let entry = self.pending.entry(site: site), !entry.accepts(mailboxEpoch: found.epoch) {
                // An earlier hand-off's, left with the service: not this one's state.
                self.note("bring back \(site): the mailbox is an earlier hand-off's (e\(found.epoch) < e\(entry.epoch))")
            } else {
                mailbox = found
            }
        }
        let left: [CloudRouteTask]
        if let mailbox, mailbox.reopening(routeTasks).isEmpty {
            // Nothing reopens (the task ended in the cloud: `task_end`, Stop, a page marked ended): the bundle still
            // comes back, without a page.
            for key in self.localKeys(site: site) where self.fenced[key] != nil {
                self.unfence(key)
            }
            await self.applyWithoutPage(site: site, mailbox: mailbox, why: "bring back (\(reason.rawValue)) with no page to reopen")
            left = []
        } else if let mailbox {
            left = await self.restoreAll(mailbox.reopening(routeTasks), site: site, mailbox: mailbox)
        } else {
            left = await self.restoreAll(routeTasks, site: site, mailbox: nil)
        }
        guard isCurrent() else { return }
        if let mailbox, let client, left.isEmpty {
            await client.ackMailbox(site: site, epoch: mailbox.epoch)
        }
        guard isCurrent() else { return }
        // A page that found no room keeps its state in the mailbox (a later launch or take-back applies it); the rest
        // were restored (or reopened at their address when there was no mailbox to read).
        if mailbox != nil {
            self.pending.keep(site: site, tasks: left)
        } else {
            self.pending.remove(site: site)
        }
        self.wakeLeaseWaiters(site: site, held: false)
        session.updatePresence()
        self.publishStatus()
    }

    /// Until the route of `site` is this phone's (an event, or the routes asked every 3 s), at most `timeout`.
    func waitUntilPhones(site: String, timeout: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        var lastAsked = Date()
        while Date() < end {
            if self.routes.isPhones(site: site, deviceId: self.deviceId) {
                return true
            }
            if Date().timeIntervalSince(lastAsked) > 3.0 {
                lastAsked = Date()
                _ = await self.refreshRoutes(evaluate: false)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return self.routes.isPhones(site: site, deviceId: self.deviceId)
    }

    /// The site came back to this device without a Bring back from here (or the setting went off): its mailbox into
    /// the tasks' pages, acknowledged only once every page took it. `client`: the service with a ticket in hand (the
    /// last take-back, when the plugin no longer issues one); nil asks for one.
    func takeBack(site: String, client given: CloudServiceClient?) async {
        guard let entry = self.pending.entry(site: site), !self.bringingBack.contains(site) else {
            return
        }
        self.bringingBack.insert(site)
        let returnEpoch = self.routes.epochs[site] ?? 0
        let isCurrent = { self.routes.ownsReturn(site: site, epoch: returnEpoch, deviceId: self.deviceId) }
        let keys = entry.tasks.map { $0.key }
        self.restoreGate.begin(keys)
        self.beginRestoring(keys, site: site)
        defer {
            self.restoreGate.end(keys)
            self.endRestoring(keys)
            self.finishSiteReturn(site, epoch: returnEpoch)
        }
        guard !entry.tasks.isEmpty else {
            for key in self.localKeys(site: site) where self.fenced[key] != nil {
                self.unfence(key)
            }
            guard let epoch = entry.adopt else {
                // This device's own hand-off with no task left (Stop, the task's end): nothing to restore.
                self.pending.remove(site: site)
                return
            }
            if !entry.owed {
                // A give-back whose route names no task (the bot ended it in the cloud): no page is reopened, the
                // mailbox's cookies go to the site's data store, and the mailbox is acknowledged.
                var client = given
                if client == nil, let ticket = await self.sync.validTicket() {
                    client = CloudServiceClient(ticket: ticket)
                }
                let fetched = await client?.fetchMailbox(site: site) ?? .failed
                guard isCurrent() else { return }
                switch fetched {
                case .failed:
                    self.note("take back \(site): the mailbox could not be read, tried again later")
                    return
                case .none:
                    break
                case let .found(mailbox):
                    if entry.accepts(mailboxEpoch: mailbox.epoch) {
                        await self.applyWithoutPage(site: site, mailbox: mailbox, why: "no task on the route")
                    }
                    guard isCurrent() else { return }
                    if let client {
                        await client.ackMailbox(site: site, epoch: mailbox.epoch)
                    }
                }
            }
            guard isCurrent() else { return }
            self.pending.remove(site: site)
            await self.adopt(site: site, epoch: epoch)
            return
        }
        var client = given
        if client == nil, let ticket = await self.sync.validTicket() {
            client = CloudServiceClient(ticket: ticket)
        }
        let fetched = await client?.fetchMailbox(site: site) ?? .failed
        guard isCurrent() else { return }
        switch fetched {
        case .none:
            if let epoch = entry.adopt {
                // A give-back with no state written (a task that started in the cloud): its pages open at their
                // addresses, the hand-over card on them, as a Bring back without a mailbox.
                let left = await self.restoreAll(entry.tasks, site: site, mailbox: nil)
                guard isCurrent() else { return }
                self.pending.keep(site: site, tasks: left)
                if left.isEmpty {
                    await self.adopt(site: site, epoch: epoch)
                }
            } else {
                // Un-fenced before a takeover, or another device applied it: nothing waits.
                self.pending.remove(site: site)
            }
        case .failed:
            // The pages here go on as they are; the mailbox is tried again on the next evaluation or launch.
            self.note("take back \(site): the mailbox could not be read\(client == nil ? " (no ticket)" : ""), tried again later")
        case let .found(mailbox):
            if !entry.accepts(mailboxEpoch: mailbox.epoch) {
                // An earlier hand-off's state: never applied over this one; the service may drop it.
                self.note("take back \(site): the mailbox is an earlier hand-off's (e\(mailbox.epoch) < e\(entry.epoch))")
                self.pending.remove(site: site)
                if let client {
                    await client.ackMailbox(site: site, epoch: mailbox.epoch)
                }
                break
            }
            let reopen = mailbox.reopening(entry.tasks)
            var adoptedFirst = false
            if !reopen.isEmpty, let epoch = entry.adopt, self.cache.isCloudFirst {
                // Cloud-first (review #9): a give-back that names no device is the first device's: adopt before opening
                // pages, so two devices never both restore it.
                guard await self.adoptFirst(site: site, epoch: epoch) else {
                    self.note("take back \(site): another device took it")
                    guard isCurrent() else { return }
                    self.pending.remove(site: site)
                    break
                }
                guard isCurrent() else { return }
                adoptedFirst = true
            }
            let left: [CloudRouteTask]
            if reopen.isEmpty {
                await self.applyWithoutPage(site: site, mailbox: mailbox, why: "every task ended in the cloud")
                left = []
            } else {
                left = await self.restoreAll(reopen, site: site, mailbox: mailbox)
            }
            guard isCurrent() else { return }
            if left.isEmpty, let client {
                await client.ackMailbox(site: site, epoch: mailbox.epoch)
            }
            guard isCurrent() else { return }
            self.pending.keep(site: site, tasks: left)
            if left.isEmpty, !adoptedFirst, let epoch = entry.adopt {
                await self.adopt(site: site, epoch: epoch)
            }
            self.note("take back \(site): \(entry.tasks.count - left.count) of \(entry.tasks.count) page(s) restored")
        }
        guard isCurrent() else { return }
        // Whatever came of it, a page of the site still fenced here goes on (the route is this phone's).
        for key in self.localKeys(site: site) where self.fenced[key] != nil {
            self.unfence(key)
        }
        self.wakeLeaseWaiters(site: site, held: false)
        self.session?.updatePresence()
        self.publishStatus()
    }

    /// A give-back that reopens no page here (no task on the route, or every task ended in the cloud): the cookies and
    /// each origin's storage (localStorage, IndexedDB, Cache Storage) per key against the saved bases, so a refresh
    /// token the cloud rotated never stays stale here. Written from a short-lived hidden web view on a blank document of
    /// each origin (no site script runs).
    func applyWithoutPage(site: String, mailbox: CloudMailbox, why: String) async {
        let epoch = self.routes.epochs[site] ?? 0
        guard let url = URL(string: "https://\(site)/"), let store = self.session?.screens?.websiteDataStore(for: url) else {
            self.note("take back \(site): \(why); no data store, nothing applied")
            return
        }
        let container = self.session?.screens?.windowContainerView
        let write = CloudTransfer.PendingWrite(epoch: epoch)
        self.pagelessWrites[site] = write
        defer { self.pagelessWrites[site] = nil }
        let result = await write.run {
            await CloudTransfer.applyWithoutPage(mailbox, mirrors: self.mirrors, filter: CloudImportFilter(sites: mailbox.filterSites(site), hosts: [site]), dataStore: store, attach: { webView in
                guard let container else { return }
                webView.alpha = 0.01
                webView.isUserInteractionEnabled = false
                container.insertSubview(webView, at: 0)
            }, cancelled: {
                Task.isCancelled || !self.routes.ownsReturn(site: site, epoch: epoch, deviceId: self.deviceId)
            })
        }
        guard let applied = result else {
            self.note("take back \(site): cancelled obsolete state write e\(epoch)")
            return
        }
        guard self.routes.ownsReturn(site: site, epoch: epoch, deviceId: self.deviceId) else { return }
        if applied.failed.isEmpty {
            // only what was written is this device's generation (review 2, #7)
            self.noteApplied(site: site, mailbox: mailbox)
        }
        self.note("take back \(site): \(why); no page reopened (\(applied.summary))")
        if !applied.failed.isEmpty {
            self.note("take back \(site): storage not written for \(applied.failed.joined(separator: ", ")) (cookies only there)")
        }
    }

    /// `POST /v2/cloud/adopted`: this device took back a `pending_takeback` route. A 409: another device adopted it
    /// (or the route moved on), nothing more to do here.
    /// Not reached: the adoption stays owed (pending, with nothing to restore) and is sent on the next evaluation.
    func adopt(site: String, epoch: Int64) async {
        let body = JSONEncoder.cloud(CloudAdoptedRequest(deviceId: self.deviceId, site: site, epoch: epoch))
        let response = await self.plugin.request(method: "POST", path: CloudPaths.adopted, body: body, timeout: 10.0)
        guard (self.routes.epochs[site] ?? 0) <= epoch else { return }
        switch response?.status {
        case let status? where status < 300:
            self.note("adopted \(site) e\(epoch)")
            self.pending.remove(site: site)
            if let envelope = response.flatMap({ try? JSONDecoder().decode(CloudRouteEnvelope.self, from: $0.body) }) {
                self.routes.apply(envelope.route)
            }
        case 409:
            self.note("adopted \(site): another device has it, or the route moved on (409)")
            self.pending.remove(site: site)
        default:
            self.note("adopted \(site): not told (\(response.map { "\($0.status)" } ?? "unreachable")), owed")
            self.pending.owesAdoption(site: site, epoch: epoch)
        }
    }

    /// The person turned the setting off: the plugin un-fences the committed sites and asks the service to give the
    /// others back. Their final state is read with the ticket in hand (the plugin refuses new ones now) and applied, as a
    /// take-back would.
    func finalTakeBack(ticket: CloudTicket?) async {
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        for route in self.routes.routes.values {
            self.pending.note(route, deviceId: self.deviceId, now: now)
        }
        let sites = self.pending.sites.keys.sorted()
        guard !sites.isEmpty else {
            return
        }
        guard let ticket else {
            self.note("setting off: no ticket in hand; \(sites.joined(separator: ",")) stay in the mailbox")
            return
        }
        self.note("setting off: the last take-back of \(sites.joined(separator: ","))")
        let end = Date().addingTimeInterval(90.0)
        while Date() < end {
            _ = await self.refreshRoutes(evaluate: false)
            if sites.allSatisfy({ self.routes.isPhones(site: $0, deviceId: self.deviceId) }) {
                break
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        let client = CloudServiceClient(ticket: ticket)
        for site in sites where self.routes.isPhones(site: site, deviceId: self.deviceId) {
            await self.takeBack(site: site, client: client)
        }
    }

    /// Restores each task's page of the site from `mailbox` (nil: reopened at its address). The tasks that found no
    /// room on the phone (still waiting for their state).
    func restoreAll(_ routeTasks: [CloudRouteTask], site: String, mailbox: CloudMailbox?) async -> [CloudRouteTask] {
        // A page of the site still here was fenced at the commit: let go, or the restore's own loads are blocked.
        for key in self.localKeys(site: site) where self.fenced[key] != nil {
            self.unfence(key)
        }
        var left: [CloudRouteTask] = []
        for routeTask in routeTasks {
            let restored = await self.restore(routeTask, site: site, mailbox: mailbox)
            if !restored {
                left.append(routeTask)
            }
        }
        return left
    }

    /// One task's page. False when there was no room for it on the phone; true when it was restored, reopened, or the
    /// task was closed meanwhile.
    func restore(_ routeTask: CloudRouteTask, site: String, mailbox: CloudMailbox?) async -> Bool {
        guard let session = self.session else {
            return false
        }
        let task = session.ensureTask(bot: routeTask.bot, task: routeTask.task, name: routeTask.botName.isEmpty ? "Agent" : routeTask.botName)
        if let title = routeTask.title {
            task.title = title
        }
        task.channelId = routeTask.channel
        // A page of the task still live here (a give-back of a takeover that failed, the page never left): without a
        // mailbox it is kept as it is, never reloaded at the route's address.
        let hadLivePage = task.browser?.agentPageWebView?.url.flatMap { CloudSite.site(of: $0) } != nil
        // The cap: wait for room (a page frees, or one becomes evictable) up to a minute.
        let end = Date().addingTimeInterval(60.0)
        while task.browser == nil, session.canMakeRoom(for: task) != nil, Date() < end {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        guard let (webView, _) = await session.offscreenWebView(task, open: true, url: URL(string: "about:blank")) else {
            self.note("bring back \(task.key.id): no room on the phone (\(task.capRefused?.rawValue ?? "no page"))")
            task.capRefused = nil
            session.dropTaskIfDone(task)
            return false
        }
        let key = task.key.id
        if self.followed[key] != nil || self.sync.site(page: key) != nil {
            // A page of the task the sync still follows (one kept live here): let go during the restore (its merge base
            // saved), then followed afresh below, so its first sync is a full one: the service dropped the site's shadow
            // at the give-back.
            self.unfollow(key)
        }
        let page = mailbox?.page(bot: routeTask.bot, task: routeTask.task)
        if let mailbox {
            let mirror = self.mirrors[key]
            // The filter: the route's site and the hosts the phone's own page went through (never the cloud's list).
            var hosts = mirror?.hosts ?? []
            hosts.insert(site)
            let closed: @MainActor () -> Bool = { [weak session, weak task] in
                guard let session, let task else { return true }
                return session.task(id: key) !== task
            }
            let applied = await CloudTransfer.apply(mailbox, page: page ?? CloudMailbox.Page(bot: routeTask.bot, task: routeTask.task, url: routeTask.url), mirror: mirror, filter: CloudImportFilter(sites: mailbox.filterSites(site), hosts: hosts), to: webView, cancelled: closed)
            if applied.failed.isEmpty, !closed() {
                self.noteApplied(site: site, mailbox: mailbox)
            }
            self.mirrors[key] = nil
            if closed() {
                // The bot closed the task during the take-back: no page is kept for it.
                self.note("restore \(key): the task was closed meanwhile")
                return true
            }
            self.note("restored \(key): \(applied.summary)")
        } else if hadLivePage {
            self.note("restored \(key): no mailbox, the live page kept as it is")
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
            task.cloudReturnExpected = self.isCloudFirst
            task.handOverMessage = String((handover.message ?? "\(task.botName) needs you to finish something on this page. Tap Done when you're finished.").prefix(400))
            task.handOverIndex = handover.index
            task.doneURL = handover.doneURL
            task.doneURLStart = routeTask.url ?? browser.agentPageWebView?.url?.absoluteString
            session.store.addPersonWait(RelayAgentBrowserStore.PersonWait(id: handover.id, kind: "hand_over", bot: routeTask.bot, channel: routeTask.channel, task: key))
            session.showBar(task, on: browser)
            session.givePersonThePage(task, browser)
            task.bar?.showHandOver(reason: task.handOverMessage ?? "")
            session.startPersonTimer(task)
            session.updateCover(task)
            session.watch(task)
        }
        // Followed like a page the bot opened (the sync hooks, the cookie observer, the address), with a full first
        // sync: what the person does on it next (a sign-in) streams to the shadow before the next hide.
        self.followPages()
        if self.followed[key] != nil {
            self.note("restored \(key): followed, a full sync first")
        }
        // As the consent path for an Always-Allowed bot: allowed this session (no prompt).
        self.allowAlwaysAllowed([routeTask.bot])
        return true
    }

    /// The consent path's own rule for an Always-Allowed bot, without a prompt: a bot whose task comes back from the
    /// cloud, or that has a task there, is allowed this session when Always Allow holds for it (not stopped, not marked
    /// to ask next time). After a relaunch the session's list is empty, and a task that never passed the consent path
    /// here would read as untrusted (its eval grant `trusted: false`). Nothing else is ever added here.
    func allowAlwaysAllowed(_ bots: Set<String>) {
        let bots = bots.filter { !$0.isEmpty }
        guard !bots.isEmpty, let session = self.session else {
            return
        }
        Task { @MainActor [weak session] in
            guard let session else { return }
            await session.loadPermissions()
            for bot in bots.sorted() where !session.allowedBots.contains(bot) && session.permissions.alwaysAllowed.contains(bot) && !session.permissions.askNextTime.contains(bot) && !session.stopMarked.contains(bot) {
                session.allowedBots.insert(bot)
            }
        }
    }

    /// A cloud-only task has no local page-close callback. End its temporary
    /// permission on the last close, whether observed by event or by refresh.
    private func releaseEndedSessions(_ previous: Set<String>, updates: [CloudRoute]) {
        guard !previous.isEmpty, let session = self.session else { return }
        let returning = updates.filter { $0.state == .phone && self.routes.epochs[$0.site] == $0.epoch }
        let ended = CloudAllowedBots.endedSessions(previous: previous,
            current: Set(self.routes.remoteTasks().map { $0.bot }),
            returning: Set(returning.flatMap { $0.tasks }.map { $0.bot }))
        for bot in ended {
            session.dropPermissionIfUnused(bot)
        }
    }

    // MARK: Events

    func handle(_ event: AgentPluginEvent) -> Bool {
        if event.name == CloudPaths.routeEvent {
            guard let envelope = try? JSONDecoder().decode(CloudRouteEnvelope.self, from: event.data) else {
                return true
            }
            let route = envelope.route
            let previousBots = Set(self.routes.route(site: route.site)?.tasks.map { $0.bot } ?? [])
            let epochBefore = self.routes.route(site: route.site)?.epoch
            let applied = self.routes.apply(route)
            // Only the change that refused counts: the plugin keeps `failed` on the route until its next state change
            // and publishes the same epoch again on every task-list change, which re-recorded the refusal each time.
            if applied, route.state == .phone, let failed = route.failed {
                self.lastCommitRefused[route.site] = failed
            }
            if applied, route.siteRefusedCloud, epochBefore.map({ route.epoch > $0 }) ?? true {
                // The site would not continue in the cloud: it stays on the phone for 24 hours.
                self.refusedAt[route.site] = Date()
            }
            if applied {
                if route.inCloud {
                    self.allowAlwaysAllowed(Set(route.tasks.map { $0.bot }))
                }
                self.pending.note(route, deviceId: self.deviceId, now: Int64(Date().timeIntervalSince1970 * 1000.0))
                // A remote task came or went: the bots allowed may follow.
                self.releaseEndedSessions(previousBots, updates: [route])
                self.showPendingChoice()
                self.allowedBotsChanged()
            }
            self.note("route \(route.site): \(route.state.rawValue) e\(route.epoch)")
            if applied, route.state == .committed, route.seed, route.cloudFirst {
                self.seed(route)
            }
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
        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        var state = AgentPresenceState(botName: remote.botName.isEmpty ? strings.agent : remote.botName, site: remote.site)
        state.strings = strings
        state.key = remote.key
        state.title = remote.title
        state.inCloud = true
        state.activity = remote.state == .cloud ? strings.inTheCloud : strings.movingToCloud
        let now = Date()
        switch self.turnActivity.indicator(for: remote, now: now, workingWindow: AgentBrowserSession.islandWorkingWindow) {
        case .needsPerson:
            state.attention = (remote.handover ?? remote.choice)?.message ?? strings.stateNeedsYou
        case let .working(until):
            state.working = true
            state.cloudRefreshAt = until
        case let .finished(at):
            let expiry = at.addingTimeInterval(RelayAgentStrip.doneLinger)
            if at <= now, now < expiry {
                state.cloudFinishedAt = at
                state.cloudRefreshAt = expiry
            }
        case .idle:
            break
        }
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
            // Cloud-first: «Взять управление» (and «На телефон») is a hand-over the person starts: the page comes here
            // in Take over and returns on «Вернуть» (docs/relay-cloud-first.md).
            self.takeOverRemote(remote)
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
        } else if !forget {
            // As Stop of a task here while the bot's other tasks go on: they go on, a new page asks first.
            session.stopMarked.insert(remote.bot)
        }
    }

    func stopAll() {
        for remote in self.remoteTasks {
            self.stop(remote, forget: false)
        }
    }

    private func dismissChoice() {
        self.choiceSheet?.onAnswer = nil
        self.choiceSheet?.answer(false)
        self.choiceSheet = nil
    }

    /// Only structured choices have this path. No URL is loaded by the phone,
    /// and the only data returned is the person's explicit one-step decision.
    private func showPendingChoice() {
        let pending = self.remoteTasks.filter { $0.choice != nil }
        if let sheet = self.choiceSheet {
            if pending.contains(where: { $0.choice?.id == sheet.id && $0.epoch == sheet.epoch }) {
                return
            }
            self.dismissChoice()
        }
        guard !self.answeringChoice, self.isCloudFirst, AgentBrowserSession.applicationState() == .active,
              let session = self.session, let presentation = session.presentation, let theme = presentation.sheetTheme,
              let remote = pending.first, let choice = remote.choice, let message = choice.message else {
            return
        }
        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        let name = remote.botName.isEmpty ? strings.anAgent : remote.botName
        let sheet = AgentCloudChoiceSheet(theme: theme, id: choice.id, epoch: remote.epoch, strings: strings,
            heading: strings.asks(name, site: remote.site), message: message)
        sheet.onAnswer = { [weak self] allow in
            guard let self else { return }
            self.choiceSheet = nil
            guard self.isCloudFirst, !self.answeringChoice,
                  self.remoteTasks.contains(where: { $0.key == remote.key && $0.epoch == remote.epoch && $0.choice == choice }) else {
                return
            }
            self.answeringChoice = true
            Task { @MainActor in
                let body = try? JSONSerialization.data(withJSONObject: ["state": allow ? "done" : "declined"])
                let path = "v2/handovers/\(choice.id)/end"
                for attempt in 0 ..< 3 {
                    if let response = await self.plugin.request(method: "POST", path: path, body: body, timeout: 5.0), response.status < 500 {
                        break
                    }
                    if attempt < 2 { try? await Task.sleep(nanoseconds: 500_000_000) }
                }
                self.answeringChoice = false
                await self.refreshRoutes()
            }
        }
        self.choiceSheet = sheet
        presentation.presentSheet(sheet)
    }

    /// Watch: the cloud's frames, read-only, with Bring back and Stop.
    func watch(_ remote: CloudRemoteTask) {
        guard let session = self.session, let theme = session.presentation?.sheetTheme else {
            return
        }
        let sheet = AgentCloudWatchSheet(theme: theme, title: "\(remote.label) · \(remote.site)", strings: AgentStrings(AgentBrowserSession.chromeLanguage))
        sheet.fetchFrame = { [weak self] in
            // Frames only while Watch is on screen and Relay is active (cloud-first: the phone stays cool).
            guard let self, AgentBrowserSession.applicationState() == .active, let ticket = await self.sync.validTicket() else { return nil }
            return await CloudServiceClient(ticket: ticket).frame(site: remote.site, bot: remote.bot, task: remote.task)
        }
        sheet.onBringBack = { [weak self] in
            self?.takeOverRemote(remote)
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
        let anAgent = AgentStrings(AgentBrowserSession.chromeLanguage).anAgent
        let holder = route.tasks.first.map { $0.botName.isEmpty ? anAgent : $0.botName } ?? anAgent
        return (holder, site, route)
    }

    /// Use here: the site comes back to the phone (un-fenced if only committed, else brought back). True once it is
    /// the phone's, false after `timeout`.
    func useHere(site: String, timeout: TimeInterval = 90.0) async -> Bool {
        guard let route = self.routes.lease(site: site, deviceId: self.deviceId) else {
            return true
        }
        switch route.state {
        case _ where route.cloudFirst && route.state != .phone:
            // Cloud-first: the agent's page comes here in Take over (it waits), and returns on «Вернуть».
            for remote in self.remoteTasks where remote.site == site {
                self.takeOverRemote(remote)
            }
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
            if lease.route.state == .committed, !lease.route.committedToCloud, lease.route.device == self.deviceId || lease.route.device.isEmpty, !unfenced, AgentBrowserSession.applicationState() == .active {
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

    // MARK: The bots the person allowed (docs/relay-cloud-wire.md, "Allowed bots")

    /// The person's consent as the plugin needs it (CloudAllowedBots), from the session's own Allow / Always Allow
    /// state; nothing here asks the person anything:
    /// - `bots`: may start new tasks without asking (allowed this session or Always Allow, minus stopped and
    ///   ask-next-time). A bot is never in it because the plugin reports a task of it;
    /// - `tasks`: every live task, a page on the phone or a task in the cloud (routes), whose commands go on.
    func consentNow() -> CloudConsent {
        guard let session = self.session else {
            return CloudConsent(bots: [], tasks: [])
        }
        let bots = CloudAllowedBots.bots(allowedThisSession: session.allowedBots, alwaysAllowed: session.permissions.alwaysAllowed, askNextTime: session.permissions.askNextTime, stopped: session.stopMarked)
        // As botHasLivePage: a task with a page (a bot app's too).
        let phone = session.orderedTasks.filter { $0.browser != nil }.map { $0.key.id }
        let cloud = self.routes.remoteTasks().map { $0.key }
        return CloudConsent(bots: bots, tasks: CloudAllowedBots.tasks(phone: phone, cloud: cloud))
    }

    /// The consent may have changed (Allow, Always Allow, Stop, forget, ask next time, a task opened or ended here or in
    /// the cloud): once the routes are known, `PUT /v2/cloud/allowed-bots {device_id, bots, tasks}` when either list
    /// differs from what the plugin was last told. Coalesced on the main queue.
    func allowedBotsChanged() {
        guard self.isOn, self.allowedBotsCheck == nil else {
            return
        }
        self.allowedBotsCheck = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            defer { self.allowedBotsCheck = nil }
            // Again while the lists changed during the request (a change meanwhile found this check running).
            while self.isOn, self.routesKnown, !Task.isCancelled {
                let consent = self.consentNow()
                // The page report rides along (cloud-first): sent when it changes, and at least every 30 minutes (the
                // plugin trusts a report 2 hours).
                let report = self.pageReport()
                let stale = self.reportSentAt.map { Date().timeIntervalSince($0) > 30 * 60 } ?? true
                guard consent != self.sentConsent || report != self.sentReport || stale else {
                    return
                }
                let body = JSONEncoder.cloud(CloudAllowedBotsRequest(deviceId: self.deviceId, bots: consent.bots, tasks: consent.tasks, report: report))
                let response = await self.plugin.request(method: "PUT", path: CloudPaths.allowedBots, body: body, timeout: 10.0)
                guard let response, response.status < 300 else {
                    // Not told: the next change, or the next commit (which carries both lists), tells it.
                    self.note("allowed bots: not sent (\(response.map { "\($0.status)" } ?? "unreachable"))")
                    return
                }
                self.sentConsent = consent
                self.sentReport = report
                self.reportSentAt = Date()
                self.note("allowed bots: \(consent.bots.count), tasks \(consent.tasks.count), pages \(report.pages.count)")
            }
        }
    }

    /// Every route the table has, into the pending take-backs (a site seen in the cloud may come back while away).
    func notePending() {
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        var pending = self.pending
        for route in self.routes.routes.values {
            pending.note(route, deviceId: self.deviceId, now: now)
        }
        if pending != self.pending {
            self.pending = pending
        }
    }

    // MARK: The restoring gate

    func isRestoring(_ key: String) -> Bool {
        return self.restoreGate.isRestoring(key)
    }

    /// Until the task's restore ends, at most 30 s.
    func waitForRestore(_ key: String) async {
        let ended = await self.restoreGate.wait(key)
        if !ended {
            self.note("restore \(key): a command waited 30 s and goes on")
        }
    }

    // MARK: CloudSyncDelegate

    public func cloudSync(_ sync: CloudSync, socketAction action: CloudFence.SocketAction) {
        switch action {
        case .none:
            break
        case .fence:
            // A page the person has (a hand-over, Take over) is never paused under them (cloud-first, review #17).
            for key in sync.pageKeys where self.fenced[key] == nil && self.session?.task(id: key)?.personHas != true {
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
            "pending": self.pending.sites.keys.sorted().map { ["site": $0, "tasks": self.pending.sites[$0]?.tasks.map { $0.key } ?? [], "epoch": self.pending.sites[$0]?.epoch ?? 0] as [String: Any] },
            "restoring": self.restoreGate.keys,
            "allowedBots": self.consentNow().bots.count,
            "continueTasks": self.consentNow().tasks.count,
            "consentSent": self.sentConsent.map { ["bots": $0.bots.count, "tasks": $0.tasks.count] } ?? [:],
            "unresolvedCommits": self.unresolvedCommits.keys.sorted(),
            "routesKnown": self.routesKnown,
            "refused": self.refusedAt.mapValues { Int(Date().timeIntervalSince($0)) },
            "lastCommit": self.lastCommit,
            "sync": self.sync.debugState(),
            "log": Array(self.log.suffix(40))
        ]
    }
}

/// A choice in the running cloud page. The source and action are separate
/// from the agent's text. Longer summaries scroll without hiding the buttons.
private final class AgentCloudChoiceSheet: AgentQuestionSheet<Bool> {
    let id: String
    let epoch: Int64
    private let strings: AgentStrings
    private let heading = UILabel()
    private let summary = UILabel()
    private let scroll = UIScrollView()

    init(theme: AgentSheetTheme, id: String, epoch: Int64, strings: AgentStrings, heading: String, message: String) {
        self.id = id
        self.epoch = epoch
        self.strings = strings
        super.init(theme: theme, dismissAnswer: false)
        self.keepContentClear = true
        self.heading.text = heading
        self.summary.text = message
    }

    required init?(coder: NSCoder) { preconditionFailure() }

    override func loadContent() {
        self.heading.font = .systemFont(ofSize: 16, weight: .semibold)
        self.heading.textColor = self.theme.primaryText
        self.heading.numberOfLines = 0
        self.heading.accessibilityIdentifier = "relay-cloud-choice-source"
        self.summary.font = .systemFont(ofSize: 16)
        self.summary.textColor = self.theme.primaryText
        self.summary.numberOfLines = 0
        self.summary.accessibilityIdentifier = "relay-cloud-choice-message"
        self.scroll.addSubview(self.heading)
        self.scroll.addSubview(self.summary)
        self.cardView.addSubview(self.scroll)
        self.addButton(self.strings.allowOnce, answer: true, weight: .semibold, identifier: "relay-cloud-choice-allow")
        self.addButton(self.strings.decline, answer: false, weight: .regular, identifier: "relay-cloud-choice-decline")
    }

    override func layoutContent(width: CGFloat, available: CGFloat) -> CGFloat {
        let limit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let headingHeight = ceil(self.heading.sizeThatFits(limit).height)
        self.heading.frame = CGRect(x: 0, y: 0, width: width, height: headingHeight)
        self.summary.frame = CGRect(x: 0, y: headingHeight + 12, width: width, height: ceil(self.summary.sizeThatFits(limit).height))
        let height = min(max(0, available - 36), self.summary.frame.maxY)
        self.scroll.frame = CGRect(x: 16, y: 18, width: width, height: height)
        self.scroll.contentSize = CGSize(width: width, height: self.summary.frame.maxY)
        return height + 36
    }
}

/// Watch: the cloud's last frame of a task's page, every second, read-only, with Bring back and Stop.
final class AgentCloudWatchSheet: AgentSheetView {
    var fetchFrame: (() async -> Data?)?
    var onBringBack: (() -> Void)?
    var onStop: (() -> Void)?
    private let titleText: String
    private let strings: AgentStrings
    private let titleLabel = UILabel()
    private let imageView = UIImageView()
    private let statusLabel = UILabel()
    private var timer: Foundation.Timer?
    private var fetching = false

    init(theme: AgentSheetTheme, title: String, strings: AgentStrings) {
        self.titleText = title
        self.strings = strings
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
        self.statusLabel.text = self.strings.cloudReadOnly
        self.statusLabel.font = .systemFont(ofSize: 13.0)
        self.statusLabel.textColor = self.theme.secondaryText
        self.statusLabel.textAlignment = .center
        self.cardView.addSubview(self.statusLabel)
        self.addButton(self.strings.takeOver, weight: .semibold, identifier: "relay-agent-cloud-watch-bringback") { [weak self] in
            guard let self else { return }
            _ = self.finish { self.onBringBack?() }
        }
        self.addButton(self.strings.stop, weight: .regular, identifier: "relay-agent-cloud-watch-stop") { [weak self] in
            guard let self else { return }
            _ = self.finish { self.onStop?() }
        }
        self.addButton(self.strings.menuClose, weight: .regular, identifier: "relay-agent-cloud-watch-close") { [weak self] in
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
        // One fetch at a time (a slow frame never stacks requests).
        guard let fetchFrame = self.fetchFrame, !self.fetching else {
            return
        }
        self.fetching = true
        Task { @MainActor [weak self] in
            let data = await fetchFrame()
            guard let self else { return }
            self.fetching = false
            if let data, let image = UIImage(data: data) {
                self.imageView.image = image
                self.statusLabel.text = self.strings.cloudReadOnly
            } else if self.imageView.image == nil {
                self.statusLabel.text = self.strings.noCloudPicture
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

    /// Allow, Always Allow, Stop, forget, ask next time: the cloud's copy of the permission follows.
    func cloudAllowedBotsChanged() {
        self.cloud?.allowedBotsChanged()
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

    /// The same DM can have several independent topics and browser tabs.
    public func updateCloudTurn(channel: String, bot: String, root: String, started: Int64, updated: Int64, running: Bool) {
        guard let cloud = self.cloud, cloud.isOn else { return }
        let changed = running
            ? cloud.turnActivity.update(channel: channel, bot: bot, root: root, started: started, updated: updated)
            : cloud.turnActivity.end(channel: channel, bot: bot, root: root, started: started, finished: updated)
        guard changed, cloud.remoteTasks.contains(where: { $0.channel == channel && $0.bot == bot && $0.root == root }) else {
            return
        }
        self.updatePresence()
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
    /// DEBUG: forgets every site's 24-hour refusal (the lab's cases share one site; a runner clears it after a guarded case).
    public func cloudDebugForgetRefused() {
        self.cloud?.refusedAt.removeAll()
    }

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
@MainActor
enum CloudMirrorStore {
    static func url(account: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let safe = account.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return base.appendingPathComponent("relay-cloud", isDirectory: true).appendingPathComponent(safe.isEmpty ? "default" : safe, isDirectory: true).appendingPathComponent("mirrors.json")
    }

    static func load(account: String) -> [String: CloudShadowMirror] {
        guard let url = CloudMirrorStore.url(account: account) else { return [:] }
        if let latest = CloudMirrorWrites.shared.latest(at: url) { return latest }
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: CloudShadowMirror].self, from: data)) ?? [:]
    }

    static func pendingURL(account: String) -> URL? {
        return CloudMirrorStore.url(account: account)?.deletingLastPathComponent().appendingPathComponent("pending.json")
    }

    static func loadPending(account: String) -> CloudPendingTakeBacks {
        guard let url = CloudMirrorStore.pendingURL(account: account), let data = try? Data(contentsOf: url) else {
            return CloudPendingTakeBacks()
        }
        return (try? JSONDecoder().decode(CloudPendingTakeBacks.self, from: data)) ?? CloudPendingTakeBacks()
    }

    static func savePending(_ pending: CloudPendingTakeBacks, account: String) {
        guard var url = CloudMirrorStore.pendingURL(account: account) else {
            return
        }
        if pending.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(pending) else {
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    static func save(_ mirrors: [String: CloudShadowMirror], account: String) {
        guard let url = CloudMirrorStore.url(account: account) else { return }
        CloudMirrorWrites.shared.save(mirrors, at: url)
    }

    static func flush(account: String) async -> Bool {
        guard let url = CloudMirrorStore.url(account: account) else { return false }
        return await CloudMirrorWrites.shared.flush(at: url)
    }
}
