import Foundation
import UIKit
import WebKit
import RelayAgentBrowser
import RelayBrowserKit
import RelayCloudHandoff

// Cloud-first on the phone (docs/relay-cloud-first.md, plugin 0.22.0). The plugin opens new agent task pages in the
// cloud; a page comes to the phone only for a hand-over (or the person's «Взять управление») and goes back when the
// person's part is over. This file:
//
// - the page report (`pageReport`): the phone's task pages and their sites, the person's own page, and that this build
//   knows cloud-first (the plugin's truth of "a task's page is on a phone");
// - the seed: the site's cookies from the agent store for a start the plugin committed (`seed`), with the jar
//   generation this device last applied (`noteApplied`);
// - the return: «Готово», «Не могу», «Вернуть», `done_url`, the agent's take_back and the first command after consent
//   commit the page's site to the cloud at once (`returnToCloud`), and only then end the hand-over in the plugin;
// - «Взять управление» on a cloud task: Bring back, then Take over on the restored page (`takeOverRemote`);
// - a give-back that names no device is adopted before its pages open (`adoptFirst`, multi-device).

extension AgentSessionCloud {
    /// The person's cloud browser runs cloud-first on this device.
    var isCloudFirst: Bool {
        return self.isOn && self.cache.isCloudFirst
    }

    // MARK: The page report

    /// The task pages on this phone with a website, their sites, and the site of the person's own page while Relay is
    /// open. `excluding`: pages that are leaving (a commit's).
    func pageReport(excluding: Set<String> = []) -> CloudPageReport {
        guard let session = self.session else {
            return CloudPageReport(pages: [], visibleSites: [])
        }
        var pages: [CloudReportedPage] = []
        for task in session.liveTasks() where !excluding.contains(task.key.id) {
            guard let page = task.browser, page.agentPageApp == nil, let url = page.agentPageWebView?.url, let site = CloudSite.site(of: url) else {
                continue
            }
            pages.append(CloudReportedPage(bot: task.bot.botUserId, task: task.key.task, site: site))
        }
        // Pages being restored here: on the phone from the moment the restore begins (the plugin must not start them in
        // the cloud again under the person; review 2, #1).
        for (key, site) in self.restoringSites where !excluding.contains(key) && !pages.contains(where: { "\($0.bot)/\($0.task)" == key }) {
            let parts = key.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 {
                pages.append(CloudReportedPage(bot: parts[0], task: parts[1], site: site))
            }
        }
        var visible: [String] = []
        if AgentBrowserSession.applicationState() == .active, let url = session.offscreenScreens?.personBrowserOnScreenURL, let site = CloudSite.site(of: url) {
            visible.append(site)
        }
        // The code grants of the bots that may start tasks (as a commit carries them per task).
        var grants: [String: CloudEvalGrant] = [:]
        for bot in self.consentNow().bots {
            let trusted = session.isTrusted(bot)
            let origins = Array(session.siteGrants[bot] ?? []).sorted()
            if trusted || !origins.isEmpty {
                grants[bot] = CloudEvalGrant(trusted: trusted, origins: origins)
            }
        }
        return CloudPageReport(pages: pages, visibleSites: visible, grants: grants)
    }

    /// A restore of these task pages begins here: the report names them at once.
    func beginRestoring(_ keys: [String], site: String) {
        guard self.isCloudFirst, !keys.isEmpty else {
            return
        }
        for key in keys {
            self.restoringSites[key] = site
        }
        self.allowedBotsChanged()
    }

    /// The restore ended (the page is there, or it never came): the report says what is.
    func endRestoring(_ keys: [String]) {
        var changed = false
        for key in keys where self.restoringSites.removeValue(forKey: key) != nil {
            changed = true
        }
        if changed {
            self.allowedBotsChanged()
        }
    }

    // MARK: The seed

    /// One offscreen settings read per burst of task opens. This runs alongside the cookie and ticket
    /// reads, so a cold WebKit process does not delay a seed that was already waiting on the network.
    private func prepareStartProfile() -> Task<Void, Never>? {
        if let cached = self.lastStartProfile, Date().timeIntervalSince(cached.at) < 60 { return nil }
        if let current = self.startProfileTask { return current }
        guard UIApplication.shared.applicationState == .active else { return nil }
        let viewport = self.session?.screens?.windowContainerView?.bounds.size ?? UIScreen.main.bounds.size
        let name = self.session?.screens?.applicationNameForUserAgent ?? ""
        let read = Task { @MainActor [weak self] in
            let profile = await CloudTransfer.startProfile(applicationName: name, viewport: viewport)
            guard let self, !Task.isCancelled else { return }
            self.startProfileTask = nil
            if self.isCloudFirst, let profile { self.lastStartProfile = (Date(), profile) }
        }
        self.startProfileTask = read
        return read
    }

    /// A start the plugin committed while this device is here (`seed`): the site's cookies from the agent pages' store,
    /// once per start, with the jar generation this device last applied for the site (the service's jar rule).
    func seed(_ route: CloudRoute) {
        let mark = "\(route.site) e\(route.epoch)"
        guard self.isCloudFirst, !self.seeded.contains(mark), let url = URL(string: "https://\(route.site)/"), let store = self.session?.screens?.websiteDataStore(for: url) else {
            return
        }
        self.seeded.insert(mark)
        if self.seeded.count > 64, let any = self.seeded.first(where: { $0 != mark }) {
            self.seeded.remove(any)
        }
        let site = route.site
        let epoch = route.epoch
        let applied = self.appliedGen(site: site)
        Task { @MainActor in
            let started = Date()
            let displayRead = self.prepareStartProfile()
            let ticketRead = Task { @MainActor in await self.sync.validTicket() }
            let all = await store.httpCookieStore.allCookies()
            let filter = CloudImportFilter(sites: [site])
            let cookies = all.filter { filter.allows(cookieDomain: $0.domain) }.map { CloudJSON(any: CloudCookieCodec.encode($0)) }
            guard let ticket = await ticketRead.value else {
                self.seeded.remove(mark)
                self.note("seed \(site): no ticket")
                return
            }
            let remaining = 1.8 - Date().timeIntervalSince(started)
            if let displayRead, remaining > 0 {
                _ = await CloudSync.bounded(remaining) { await displayRead.value; return true }
            }
            guard self.isCloudFirst else { return }
            let profile = self.lastStartProfile.flatMap { Date().timeIntervalSince($0.at) < 60 ? $0.value : nil }
            let request = CloudSeedRequest(epoch: epoch, cookies: cookies, appliedGen: applied, deviceProfile: profile)
            // The service may not know the commit yet (it buffers a seed of a later epoch, but a 409 can still come):
            // tried again within the start's wait; marked sent only once taken (review 2, #9).
            var ok = false
            for attempt in 0 ..< 6 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                ok = await CloudServiceClient(ticket: ticket).seed(site: site, request)
                if ok || Date().timeIntervalSince(started) > 2.4 {
                    break
                }
            }
            if !ok {
                self.seeded.remove(mark)
            }
            self.note("seed \(site) e\(epoch): \(cookies.count) cookie(s), applied gen \(applied), \(ok ? "taken" : "not taken") in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        }
    }

    private static func appliedKey(_ account: String) -> String {
        return "relay.cloud.appliedGen.\(account)"
    }

    /// The jar generation of the last mailbox this device applied for the site (0: none).
    func appliedGen(site: String) -> Int64 {
        let all = UserDefaults.standard.dictionary(forKey: AgentSessionCloud.appliedKey(self.mirrorAccount)) as? [String: NSNumber] ?? [:]
        return all[site]?.int64Value ?? 0
    }

    /// A mailbox was applied here (a restore, or without a page): its generation is this device's now.
    func noteApplied(site: String, mailbox: CloudMailbox) {
        guard mailbox.gen > 0 else {
            return
        }
        let key = AgentSessionCloud.appliedKey(self.mirrorAccount)
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: NSNumber] ?? [:]
        if (all[site]?.int64Value ?? 0) < mailbox.gen {
            all[site] = NSNumber(value: mailbox.gen)
            if all.count > 256, let oldest = all.min(by: { $0.value.int64Value < $1.value.int64Value })?.key {
                all[oldest] = nil
            }
            UserDefaults.standard.set(all, forKey: key)
        }
    }

    // MARK: Adopt first (multi-device)

    /// `POST /v2/cloud/adopted` before the pages open: true when this device may restore (adopted, or the plugin could
    /// not be reached: the adoption stays owed); false when another device has it.
    func adoptFirst(site: String, epoch: Int64) async -> Bool {
        let body = JSONEncoder.cloud(CloudAdoptedRequest(deviceId: self.deviceId, site: site, epoch: epoch))
        let response = await self.plugin.request(method: "POST", path: CloudPaths.adopted, body: body, timeout: 10.0)
        guard (self.routes.epochs[site] ?? 0) <= epoch else { return false }
        switch response?.status {
        case let status? where status < 300:
            self.note("adopted \(site) e\(epoch) before restoring")
            if let envelope = response.flatMap({ try? JSONDecoder().decode(CloudRouteEnvelope.self, from: $0.body) }) {
                self.routes.apply(envelope.route)
            }
            return true
        case 409:
            return false
        default:
            self.pending.owesAdoption(site: site, epoch: epoch)
            return true
        }
    }

    // MARK: Take over a cloud task

    /// «Взять управление» on a task in the cloud: Bring back (the service finishes the step and writes the state), then
    /// the restored page in Take over, on screen; «Вернуть» returns it.
    func takeOverRemote(_ remote: CloudRemoteTask) {
        guard let session = self.session else {
            return
        }
        Task { @MainActor in
            if self.bringingBack.contains(remote.site) {
                // another task of the site is being brought back: this one comes with it (review 2, #13)
                let end = Date().addingTimeInterval(30.0)
                while self.bringingBack.contains(remote.site), Date() < end {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            } else {
                await self.bringBack(site: remote.site, reason: .person)
            }
            guard let task = session.task(id: remote.key), task.browser != nil else {
                self.note("take over \(remote.key): no page came back")
                return
            }
            if task.handOver == nil, task.takenOverSince == nil {
                session.takeOver(task)
            }
            _ = session.watch(task)
        }
    }

    // MARK: The return

    /// Whether the task's page goes back to the cloud now that the person's part is over: cloud-first, a website page
    /// of a site that is neither kept on the phone nor refused lately, and not already on its way.
    func offersReturn(_ task: AgentTask) -> Bool {
        guard self.isCloudFirst, let page = task.browser, page.agentPageApp == nil,
              let url = page.agentPageWebView?.url, let site = CloudSite.site(of: url) else { return false }
        return !self.cache.settings.keptOnPhone.contains(site)
    }

    func shouldReturn(_ task: AgentTask, explicit: Bool = false) -> Bool {
        return self.returnBlock(task, explicit: explicit) == nil
    }

    func returnBlock(_ task: AgentTask, explicit: Bool) -> CloudTransferDiagnostics.Code? {
        guard self.isCloudFirst else { return .disabled }
        guard !task.returningToCloud else { return .busy }
        guard let page = task.browser, page.agentPageApp == nil, let url = page.agentPageWebView?.url,
              let site = CloudSite.site(of: url) else { return .noPage }
        if self.cache.settings.keptOnPhone.contains(site) { return .keptLocal }
        if !explicit, let refused = self.refusedAt[site], Date().timeIntervalSince(refused) < CloudFence.refusalMemory {
            return .refused
        }
        if let session = self.session, session.liveTasks().contains(where: { other in
            other !== task && other.personHas && other.browser?.agentPageWebView?.url.flatMap { CloudSite.site(of: $0) } == site
        }) {
            return .userControl
        }
        return self.committing.isEmpty ? nil : .busy
    }

    /// The commit only reserves the site. Wait for the worker to authenticate and accept this task.
    /// Socket events normally settle it. An unanswered refresh never authorizes local execution.
    private func verifiedOwner(site: String, key: String, wait: String?, snapshot: String?) async -> Bool {
        var next = Date().addingTimeInterval(3)
        while !Task.isCancelled, self.session != nil {
            guard let route = self.routes.route(site: site) else { return false }
            switch route.state {
            case .phone:
                return false
            case .cloud:
                return route.confirmsReturn(key: key, wait: wait, snapshot: snapshot)
            case .committed, .moving:
                if Date() >= next {
                    _ = await self.refreshRoutes(evaluate: false)
                    next = Date().addingTimeInterval(4)
                } else {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        }
        return false
    }

    /// Keep the source fenced and its hand-over open through the site's sign-in check.
    func returnToCloud(_ task: AgentTask, note: String?, receipt snapshot: String = UUID().uuidString,
                       origin: CloudTransferDiagnostics.Code = .consent, then: @escaping @MainActor (Bool) -> Void) {
        let began = ProcessInfo.processInfo.systemUptime
        CloudTransferDiagnostics.record(snapshot, .start, origin)
        guard let session = self.session, let url = task.browser?.agentPageWebView?.url, let site = CloudSite.site(of: url) else {
            CloudTransferDiagnostics.record(snapshot, .finish, .noPage)
            then(false)
            return
        }
        task.returningToCloud = true
        // Every live task page of the site goes together (one holder per site), if it may.
        var tasks: [(task: AgentTask, site: String)] = [(task: task, site: site)]
        for other in session.liveTasks() where other !== task && !other.personHas {
            if let u = other.browser?.agentPageWebView?.url, CloudSite.site(of: u) == site, other.browser?.agentPageApp == nil {
                tasks.append((task: other, site: site))
                other.returningToCloud = true
            }
        }
        var notes: [String: String] = [:]
        if let note {
            notes[task.key.id] = note
        }
        self.committing = Set(tasks.map { $0.task.key.id })
        let hideAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        self.note("return \(task.key.id) (\(site)) to the cloud")
        self.lastCommitRefused[site] = nil
        // The person may go Home right after «Готово»: the return finishes in the background (review 2, #3).
        let wait = task.personReturnWait
        // The automatic return after permission must also prove a fresh,
        // complete upload. Only an actual person wait needs a wait ID.
        CloudTransferDiagnostics.record(snapshot, .eligibility, .ready, pages: tasks.count)
        let keys = Set(tasks.map { $0.task.key.id })
        for item in tasks {
            item.task.returningSnapshot = snapshot
            item.task.uploadPercent = nil
        }
        // The entire site moves together. Until every total is known the
        // progress bar would be misleading, so stay in the preparing phase.
        var parts: [String: (sent: Int, size: Int)] = [:]
        self.sync.onUpload = { [weak task] key, receipt, sent, size in
            guard let task, task.returningSnapshot == snapshot, receipt == snapshot, keys.contains(key) else { return }
            parts[key] = (sent, size)
            guard parts.count == keys.count else { return }
            let total = parts.values.reduce(0) { $0 + $1.size }
            let done = parts.values.reduce(0) { $0 + $1.sent }
            let percent = 100 * done / max(1, total)
            guard percent != task.uploadPercent else { return }
            task.uploadPercent = percent
            task.bar?.refreshUpload()
        }
        let background = CloudReturnBackgroundTask()
        Task { @MainActor in
            // The page stays followed (warm sync) until it closes: the shadow has what the person did.
            self.followPages()
            guard wait == nil || task.personReturnWait == wait else {
                CloudTransferDiagnostics.record(snapshot, .finish, .cancelled)
                background.end()
                self.committing.removeAll()
                if task.returningSnapshot == snapshot { self.sync.onUpload = nil }
                for item in tasks where item.task.returningSnapshot == snapshot {
                    item.task.returningSnapshot = nil
                    item.task.returningToCloud = false
                }
                then(false)
                return
            }
            await self.commit(tasks, hideAt: hideAt, debugForce: false, returning: notes, returnSnapshot: snapshot) { [self] acknowledged in
                Task { @MainActor in
                    let received = acknowledged ? await self.verifiedOwner(site: site, key: task.key.id, wait: wait, snapshot: snapshot) : false
                    let verified = received && task.personReturnWait == wait
                    if acknowledged {
                        let outcome: CloudTransferDiagnostics.Code = received ? .success : .refusal(self.lastCommitRefused[site])
                        CloudTransferDiagnostics.record(snapshot, .owner, outcome)
                    }
                    CloudTransferDiagnostics.record(snapshot, .finish, verified ? .success : .failed, pages: tasks.count,
                        elapsedMs: Int((ProcessInfo.processInfo.systemUptime - began) * 1000))
                    defer { background.end() }
                    if task.returningSnapshot == snapshot { self.sync.onUpload = nil }
                    for item in tasks where item.task.returningSnapshot == snapshot {
                        item.task.returningSnapshot = nil
                        item.task.returningToCloud = false
                    }
                    if verified {
                        self.refusedAt[site] = nil
                        for item in tasks { item.task.cloudFallback = nil }
                    } else {
                        task.cloudFallback = self.lastCommitRefused[site] ?? "cloud_unavailable"
                        for item in tasks where self.unresolvedCommits[site] == nil && self.routes.isPhones(site: site, deviceId: self.deviceId) {
                            self.unfence(item.task.key.id)
                        }
                    }
                    then(verified)
                    if verified {
                        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
                        self.session?.presenceOverlay().showToast(strings.continuesInCloud(task.botName), seconds: 3.0)
                    } else {
                        for item in tasks { self.session?.runNext(item.task) }
                    }
                    self.evaluate(site: site)
                    self.session?.updatePresence()
                }
            }
        }
    }

    /// After the person's part (Готово, Не могу, Вернуть, done_url, the agent's take_back): the page returns to the
    /// cloud and the hand-over's ends go to the plugin once the commit is answered; without cloud-first they go at once.
    func finishPersonPart(_ task: AgentTask) {
        guard let session = self.session else {
            return
        }
        let waits = task.deferredWaits
        task.deferredWaits = []
        let auto = task.endAuto
        task.endAuto = nil
        let endAll: @MainActor (String) -> Void = { [weak session] state in
            for wait in waits {
                session?.endPersonWait(wait.wait, state: wait.state, auto: auto)
                session?.store.removePersonWait(wait.wait.id)
                session?.endingWaits.remove(wait.wait.id)
            }
            _ = state
        }
        let pending = task.pendingTakeBack
        task.pendingTakeBack = nil
        guard self.shouldReturn(task, explicit: pending != nil) else {
            endAll("here")
            pending?(false)
            session.runNext(task)
            return
        }
        let note = task.giveBack.map { String($0.note.prefix(400)) }
        self.returnToCloud(task, note: note, origin: pending == nil ? .automatic : .agent) { landed in
            if landed {
                // The cloud's first result says what the person did; the phone's own note would never be read.
                task.giveBack = nil
            }
            endAll(landed ? "cloud" : "phone")
            pending?(landed)
        }
    }

    // MARK: done_url

    /// The page of a hand-over reached its `done_url`: once the load finishes, the hand-over ends for the person
    /// (`auto: done_url`) and the page returns.
    func checkDoneURL(key: String, webView: WKWebView) {
        guard self.isCloudFirst, let session = self.session, let task = session.task(id: key), !task.returningToCloud, !task.cloudReturnFailed, task.handOver != nil, let pattern = task.doneURL else {
            return
        }
        guard CloudDoneURL.matches(pattern, url: webView.url), webView.url?.path != "/__relay_restore__",
              webView.url?.absoluteString != task.doneURLStart else {
            return // the hand-over's own page (or the restore's) never ends it (review 2, #16)
        }
        Task { @MainActor [weak webView] in
            let end = Date().addingTimeInterval(10.0)
            while let webView, webView.isLoading, Date() < end {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let webView, !task.returningToCloud, !task.cloudReturnFailed, task.handOver != nil, CloudDoneURL.matches(pattern, url: webView.url) else {
                return
            }
            self.note("done_url reached on \(key)")
            task.endAuto = "done_url"
            _ = session.finishHandOver(task)
        }
    }

    // MARK: take_back (the agent)

    /// The agent's `take_back`: the page the person has goes back to the cloud. The answer comes once the commit is
    /// answered: `moved_to: cloud`, or `not_moved`.
    func takeBack(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard let session = self.session else {
            return .failure("unavailable", "no session")
        }
        let key = AgentTaskKey(bot: command.botUserId, task: command.task)
        if let remote = self.remoteTasks.first(where: { $0.key == key.id }) {
            var result = AgentBrowserResult(ok: true, outcome: "the page already runs in the person's cloud browser (\(remote.site))")
            result.extra["moved_to"] = "cloud"
            result.extra["moved"] = false
            return result
        }
        guard let task = session.task(id: key.id), task.browser != nil else {
            return .failure("not_moved", "this phone has no page of the task")
        }
        guard self.isCloudFirst else {
            return .failure("not_moved", "the person's cloud browser is off: the page stays on their phone")
        }
        if task.returningToCloud, !session.personHasPage(task) {
            // The page left by itself after the person's Allow: nobody has it.
            return .failure("return_pending", "the page is already on its way to the person's cloud browser")
        }
        if task.cloudReturnFailed || task.returningToCloud || (task.takenOverSince != nil && task.handOver == nil) {
            return .failure("person_in_control", "the person took the page over themselves; wait for them to give it back")
        }
        // A requested transfer is a new attempt. An earlier refusal only stops the automatic returns.
        guard self.shouldReturn(task, explicit: true) else {
            return .failure("not_moved", "this page stays on the person's phone (the site is kept there, or another page of it is in use)")
        }
        let landed: Bool = await withCheckedContinuation { continuation in
            var resumed = false
            let resume: @MainActor (Bool) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            if task.handOver != nil {
                task.endAuto = "agent"
                task.pendingTakeBack = resume
                if !session.finishHandOver(task) {
                    resume(false)
                }
            } else {
                self.returnToCloud(task, note: nil, origin: .agent) { landed in resume(landed) }
            }
        }
        if landed {
            let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
            session.presenceOverlay().showToast(strings.takenToCloud(task.botName), seconds: 3.0)
            var result = AgentBrowserResult(ok: true, outcome: "the page went back to the person's cloud browser; read it again before acting")
            result.extra["moved_to"] = "cloud"
            result.extra["moved"] = true
            return result
        }
        return .failure("not_moved", "the cloud browser could not take the page just now; it stays with the person")
    }
}

extension AgentBrowserSession {
    /// The host's pages changed (the person's own browser: a navigation, a minimize, a close): the page report may say
    /// something else now (cloud-first).
    public func cloudPagesChanged() {
        self.cloud?.allowedBotsChanged()
    }
}

/// A background task for a cloud-first return (ended once, by the return or by iOS).
@MainActor
final class CloudReturnBackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {
        self.id = UIApplication.shared.beginBackgroundTask(withName: "Relay cloud return") { [weak self] in
            MainActor.assumeIsolated {
                self?.end()
            }
        }
    }

    func end() {
        guard self.id != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(self.id)
        self.id = .invalid
    }
}
