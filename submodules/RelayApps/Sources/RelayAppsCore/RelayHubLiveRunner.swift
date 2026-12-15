import Foundation
import UIKit
import WebKit

/// One live card's run of its widget (docs/relay-hub-live.md §4): what the page reported (`relay.widget.card`,
/// `relay.widget.needsPerson`) and what its browses answered, and the run's budget, which a browse's own timeout is
/// clamped to so a site check is classified (`needs_person`) before the run ends.
@MainActor
final class RelayHubCardRun {
    /// The activity log's origin of a card run's helpers (browse as in a snapshot: never shown, no kept page).
    static let origin = "card"
    /// The person's run (a tap on a card that needs them): the browse shows the page to them.
    static let tapOrigin = "card-tap"

    let deadline: Date
    let interactive: Bool
    var cards: [RelayHubLive.CardCall] = []
    var needs: [RelayHubLive.NeedsCall] = []
    var browses: [RelayHubLive.Helper] = []

    init(deadline: Date, interactive: Bool) {
        self.deadline = deadline
        self.interactive = interactive
    }

    /// A browse's descriptor with its timeout clamped to what is left of the run (the person's run keeps its own).
    func prepare(_ request: URLRequest, path: String) -> URLRequest {
        // A browse, or an eval in a background tab (docs/relay-background-tabs.md §4), ends with the run.
        guard !self.interactive, path == "/__relay/browse" || path == RelayAppBackgroundTabs.pathPrefix + "eval", let body = request.httpBody, var descriptor = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return request
        }
        let left = max(1000.0, (self.deadline.timeIntervalSinceNow - 0.5) * 1000.0)
        let asked = (descriptor["timeout"] as? NSNumber)?.doubleValue ?? 30000.0
        descriptor["timeout"] = min(asked, left)
        guard let data = try? JSONSerialization.data(withJSONObject: descriptor) else {
            return request
        }
        var request = request
        request.httpBody = data
        return request
    }

    /// A browse's answer: its code, and for one that needs the person, the blockers and the page (with its query,
    /// which the activity log strips).
    func answered(path: String, response: RelayAppPage.Response) {
        guard path == "/__relay/browse" else {
            return
        }
        let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        if object["ok"] as? Bool == true {
            self.browses.append(RelayHubLive.Helper(kind: "browse", code: "ok"))
        } else {
            let code = object["error"] as? String ?? "failed"
            let url = (object["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            self.browses.append(RelayHubLive.Helper(kind: "browse", code: code, blockers: object["blockers"] as? [String] ?? [], url: url))
        }
    }
}

/// Runs live Hub cards' widgets offscreen (docs/relay-hub-live.md §3, §4): when the person reveals the Hub, in iOS
/// background refresh, after the source app's head or data changed, and once with the page shown when the person taps
/// a card that needs them. One run at a time per account; each is a fresh widget page on the hidden stage, in the
/// snapshot mode a bot's `relay_widget_snapshot … browse: true` uses (relay.fetch and relay.browse in the person's
/// session, never shown; relay.agent refused), thrown away afterwards.
@MainActor
public final class RelayHubLiveRunner {
    private static var runners: [RelayAppsAccountKey: RelayHubLiveRunner] = [:]

    /// The account's runner (made with its Hub store, `RelayHubStore.store(for:)`).
    @discardableResult
    public static func attach(manager: RelayAppsManager, store: RelayHubStore) -> RelayHubLiveRunner {
        if let runner = self.runners[manager.account] {
            return runner
        }
        let runner = RelayHubLiveRunner(manager: manager, store: store)
        self.runners[manager.account] = runner
        return runner
    }

    public static func existing(account: RelayAppsAccountKey) -> RelayHubLiveRunner? {
        return self.runners[account]
    }

    public static var all: [RelayHubLiveRunner] {
        return Array(self.runners.values)
    }

    /// iOS background refresh (RelayBackgroundRefresh's participant): every account's due cards, most stale first,
    /// while at least `RelayHubLive.backgroundMinimum` of `budget` is left. Returns how many ran.
    public static func runBackground(budget: TimeInterval) async -> Int {
        let deadline = Date().addingTimeInterval(budget)
        var ran = 0
        for runner in self.all {
            ran += await runner.runBackground(until: deadline)
        }
        return ran
    }

    private weak var manager: RelayAppsManager?
    public let store: RelayHubStore
    private var queue: [(id: String, trigger: RelayHubLiveTrigger)] = []
    private var busy = false
    private var appChangeWork: [String: DispatchWorkItem] = [:]
    private var revealWork: DispatchWorkItem?
    public private(set) var log: [String] = []
    public private(set) var runs = 0
    /// The last run's outcome per card (DEBUG state).
    public private(set) var lastOutcome: [String: RelayHubLive.Outcome] = [:]
    /// A run in progress, for the card's "checking" state and the debug state.
    public private(set) var current: String?

    init(manager: RelayAppsManager, store: RelayHubStore) {
        self.manager = manager
        self.store = store
        store.liveRejected = { [weak self] widget, detail in
            guard let self, let live = widget.live else { return }
            // The bot reads why in relay_app_log.
            self.manager?.native.activity.append(RelayAppActivityLog.Entry(kind: "log", origin: RelayHubCardRun.origin, code: "ok", text: "Hub card \(widget.slug): the server refused relay.widget.card's fields: \(detail)", level: "warn"), app: live.app)
        }
    }

    // MARK: Triggers

    /// The person revealed the Hub (the band whole, the panel opened): the due cards run after the reveal settles,
    /// the shown ones first, then those hidden by relevance (a value may bring them back), at most 4.
    public func revealed() {
        self.revealWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let before = self.runs
                self.enqueueDue(.reveal, limit: RelayHubLive.perReveal)
                if self.queue.isEmpty && self.runs == before && !self.busy {
                    self.note("reveal: nothing due")
                }
            }
        }
        self.revealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// The source app's head or data changed (a bot's push, a new version): its cards run 2 s later, in the
    /// foreground only.
    public func appChanged(_ app: String) {
        guard UIApplication.shared.applicationState != .background, self.store.records.contains(where: { $0.live?.app == app }) else {
            return
        }
        self.appChangeWork[app]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.appChangeWork[app] = nil
                self.enqueueDue(.appChange, limit: RelayHubLive.perReveal, app: app)
            }
        }
        self.appChangeWork[app] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    /// The person tapped a card: one that needs them on this device runs its widget with the page shown to them
    /// (Relay's sign-in bar, Done). False: not such a card (the tap opens its link).
    public func tapped(_ id: String) -> Bool {
        guard let widget = self.store.widget(id), widget.live != nil, widget.liveCard?.status == .needsPerson else {
            return false
        }
        self.note("\(id): tap → the person's run")
        self.enqueue(id, .tap)
        return true
    }

    /// A tile on screen called `relay.widget.card(...)`.
    func tileCard(app: String, widget: String, fields: String, at: Date?) {
        self.store.tileCard(app: app, widget: widget, fields: fields, at: at)
    }

    // MARK: Which cards

    /// Why a card is not run now (nil: it can be).
    func exclusion(_ widget: RelayHubWidget, now: Date) -> String? {
        guard let live = widget.live else {
            return "static"
        }
        if widget.muted {
            return "muted"
        }
        if widget.isExpired(now: now) {
            return "expired"
        }
        guard let manager = self.manager, let snapshot = manager.headSnapshot(live.app) else {
            return "no_app_version"
        }
        if !snapshot.manifest.widgets.contains(where: { $0.id == live.widget }) {
            return "no_widget"
        }
        return nil
    }

    /// The candidates in run order: the Hub's shown cards, then "N more", then the ones relevance hides (never the
    /// ones the person hid or snoozed).
    private func candidates() -> [RelayHubWidget] {
        let composed = self.store.compose()
        var out: [RelayHubWidget] = []
        var seen = Set<String>()
        let add = { (widget: RelayHubWidget) in
            if widget.live != nil, !seen.contains(widget.id) {
                seen.insert(widget.id)
                out.append(widget)
            }
        }
        composed.tiles.forEach { add($0.widget) }
        composed.more.forEach { add($0.widget) }
        for hidden in composed.hidden where !hidden.snoozed && hidden.by != "person" {
            add(hidden.widget)
        }
        // No composition (no relevance source, the feature off): every live card the person has.
        if composed.tiles.isEmpty && composed.more.isEmpty {
            self.store.widgets.forEach(add)
        }
        return out
    }

    func isDue(_ widget: RelayHubWidget, _ trigger: RelayHubLiveTrigger, now: Date) -> Bool {
        let local = self.store.liveState(widget.id)
        return RelayHubLive.isDue(now: now, every: widget.live?.every ?? RelayHubLiveBinding.defaultEvery, lastGood: self.store.liveLastGood(widget.id), lastAttempt: local?.lastAttempt, status: local?.status ?? .none, failures: local?.failures ?? 0, trigger: trigger, excluded: self.exclusion(widget, now: now) != nil)
    }

    private func enqueueDue(_ trigger: RelayHubLiveTrigger, limit: Int, app: String? = nil) {
        let now = Date()
        let due = self.candidates().filter { (app == nil || $0.live?.app == app) && self.isDue($0, trigger, now: now) }.prefix(limit)
        for widget in due {
            self.enqueue(widget.id, trigger)
        }
    }

    private func enqueue(_ id: String, _ trigger: RelayHubLiveTrigger) {
        if trigger == .tap {
            // The person's tap: first in line; a run of that card now is followed by it (never dropped).
            if self.current == id {
                self.pendingTaps.insert(id)
                return
            }
            self.queue.removeAll { $0.id == id }
            self.queue.insert((id, trigger), at: 0)
        } else {
            guard self.current != id, !self.queue.contains(where: { $0.id == id }) else {
                return
            }
            self.queue.append((id, trigger))
        }
        self.pump()
    }

    /// Taps on a card that was running: run again for the person once that run ends.
    private var pendingTaps: Set<String> = []

    /// Starts the next queued run when the slot is free; the slot is taken here, before the run's task starts, so a
    /// burst of jobs runs one after another, each with its whole budget.
    private func pump() {
        guard !self.busy, !self.queue.isEmpty else {
            return
        }
        let job = self.queue.removeFirst()
        self.busy = true
        self.current = job.id
        Task { @MainActor in
            if let widget = self.store.widget(job.id), job.trigger == .tap || self.isDue(widget, job.trigger, now: Date()) {
                _ = await self.held(widget, trigger: job.trigger, budget: job.trigger == .tap ? RelayHubLive.personBudget : RelayHubLive.foregroundBudget)
            }
            self.release(job.id)
        }
    }

    private func release(_ id: String) {
        self.busy = false
        self.current = nil
        if self.pendingTaps.remove(id) != nil {
            self.queue.insert((id, .tap), at: 0)
        }
        self.pump()
    }

    private func runBackground(until deadline: Date) async -> Int {
        let now = Date()
        var due = self.candidates().filter { self.isDue($0, .background, now: now) }
        due.sort { (self.store.liveLastGood($0.id) ?? .distantPast) < (self.store.liveLastGood($1.id) ?? .distantPast) }
        var ran = 0
        for widget in due {
            if Task.isCancelled {
                break
            }
            let left = deadline.timeIntervalSinceNow
            guard left >= RelayHubLive.backgroundMinimum else {
                break
            }
            if await self.run(widget, trigger: .background, budget: min(RelayHubLive.foregroundBudget, left - 1.0)) != nil {
                ran += 1
            }
        }
        return ran
    }

    // MARK: A run

    /// Waits for the account's run slot (one run at a time), then runs. Nil: skipped (no host view yet, as in a
    /// background launch before the UI exists).
    @discardableResult
    public func run(_ widget: RelayHubWidget, trigger: RelayHubLiveTrigger, budget: TimeInterval) async -> RelayHubLive.Outcome? {
        // Waiting for the slot does not eat the run's budget; giving up when the wait alone would.
        let giveUp = Date().addingTimeInterval(budget)
        while self.busy {
            if Date() >= giveUp || Task.isCancelled {
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let left = trigger == .background ? giveUp.timeIntervalSinceNow : budget
        guard left >= (trigger == .background ? RelayHubLive.backgroundMinimum - 1.0 : 1.0) else {
            return nil
        }
        self.busy = true
        self.current = widget.id
        let outcome = await self.held(widget, trigger: trigger, budget: left)
        self.release(widget.id)
        return outcome
    }

    /// A run in the held slot; the budget counts from now.
    private func held(_ widget: RelayHubWidget, trigger: RelayHubLiveTrigger, budget: TimeInterval) async -> RelayHubLive.Outcome? {
        let deadline = Date().addingTimeInterval(budget)
        let outcome = await self.perform(widget, trigger: trigger, deadline: deadline)
        if trigger == .tap, let outcome, outcome.status == .needsPerson, let url = outcome.url.flatMap(URL.init(string:)), let live = widget.live, let environment = self.manager?.native.environment, self.lastRunShowedNothing {
            // The widget said it needs the person (`needsPerson({url})`, a fetch-based sign-in) and no hidden tab was
            // shown to them: the page opens in Relay's browser with its bar; after Done the widget runs once more.
            self.note("\(widget.id): showing \(url.host ?? "the page") to the person")
            let answer = await environment.presentForPerson(url, live.app, RelayAppsStrings.current.widgetNeedsYouHere(widget.title))
            if answer == "done" || answer == "closed", let again = self.store.widget(widget.id) {
                return await self.perform(again, trigger: .tap, deadline: Date().addingTimeInterval(RelayHubLive.foregroundBudget))
            }
        }
        return outcome
    }

    /// The last run's needs-person came from the page's own `needsPerson()`, with no browse that showed the person a
    /// page.
    private var lastRunShowedNothing = false

    private func perform(_ widget: RelayHubWidget, trigger: RelayHubLiveTrigger, deadline: Date) async -> RelayHubLive.Outcome? {
        guard let manager = self.manager, let live = widget.live else {
            return nil
        }
        guard let environment = manager.native.environment, environment.hostView() != nil else {
            self.note("\(widget.id): skipped (no window yet)")
            return nil
        }
        guard let snapshot = manager.headSnapshot(live.app), let spec = snapshot.manifest.widgets.first(where: { $0.id == live.widget }) else {
            let outcome = RelayHubLive.Outcome(status: .error, reason: "no_app_version")
            self.finish(widget, outcome: outcome, manager: manager)
            return outcome
        }
        let started = Date()
        let startedMs = Int64(started.timeIntervalSince1970 * 1000.0)
        self.store.noteLiveAttempt(widget.id)
        self.runs += 1
        let background = UIApplication.shared.applicationState == .background
        self.note("\(widget.id): run (\(trigger.rawValue)\(background ? ", background" : "")) \(live.app)/\(live.widget), \(Int(deadline.timeIntervalSince(started))) s")
        let run = RelayHubCardRun(deadline: deadline, interactive: trigger == .tap)
        let size = spec.defaultSize
        let page = RelayAppPage(manager: manager, appId: live.app, purpose: .widget(spec, size), widgetTheme: manager.widgets.theme, frame: CGRect(origin: .zero, size: RelayHubLiveRunner.frameSize(size)))
        page.snapshotMode = true
        page.snapshotAllowsBrowse = true
        page.cardRun = run
        page.openExternal = { _ in }
        let holder = manager.widgets.offscreenHolder()
        holder.addSubview(page.webView)
        defer {
            page.webView.evaluateJavaScript("window.__relayCardHold && window.__relayCardHold(); 0", completionHandler: nil)
            page.webView.stopLoading()
            page.webView.removeFromSuperview()
        }
        page.load()
        let load = await page.waitForLoad(version: nil, timeout: max(1.0, min(10.0, deadline.timeIntervalSinceNow)))
        if background {
            // One call kept pending in the page for the whole run: WebKit keeps the content process running while the
            // app waits for it (a background run's helpers otherwise stall between calls).
            let webView = page.webView
            Task { @MainActor in
                _ = try? await webView.callAsyncJavaScript("await new Promise((r) => { window.__relayCardHold = r; }); return 1;", arguments: [:], in: nil, contentWorld: .page)
            }
        }
        var quietSince: Date?
        // A page that did not load reports nothing: no wait.
        let loaded = load != nil && load?.failed == nil
        while loaded && Date() < deadline {
            if Task.isCancelled {
                // The background task expired: no outcome (the app is being suspended; this is not the source's
                // failure).
                self.note("\(widget.id): cancelled")
                return nil
            }
            let reported = !run.cards.isEmpty || !run.needs.isEmpty || run.browses.contains(where: { $0.code == "needs_person" })
            if reported && page.nativeInFlight == 0 {
                let since = quietSince ?? Date()
                quietSince = since
                if Date().timeIntervalSince(since) >= 0.4 {
                    break
                }
            } else {
                quietSince = nil
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let timedOut = Date() >= deadline
        let fetches = manager.native.activity.entries(app: live.app, since: startedMs).filter { $0.kind == "fetch" && ($0.origin == RelayHubCardRun.origin || $0.origin == RelayHubCardRun.tapOrigin) }.map { RelayHubLive.Helper(kind: "fetch", code: $0.code) }
        var failure: String?
        if load == nil {
            failure = "load_failed"
        } else if let failed = load?.failed {
            failure = "load_failed: \(failed.prefix(80))"
        } else if let error = page.console.first(where: { RelayAppPage.isErrorLine($0) }) {
            failure = "script_error: \(error.prefix(120))"
        }
        let outcome = RelayHubLive.outcome(cards: run.cards, needs: run.needs, helpers: fetches + run.browses, timedOut: timedOut, failure: failure)
        self.lastRunShowedNothing = !run.needs.isEmpty && !run.browses.contains(where: { $0.code == "needs_person" })
        self.finish(widget, outcome: outcome, manager: manager)
        self.note("\(widget.id): \(outcome.status.rawValue)\(outcome.reason.map { " (\($0))" } ?? "") in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(run.cards.count) card(), \(fetches.count + run.browses.count) helpers")
        if outcome.status == .ok, !background {
            manager.widgets.sourceDidRefresh(app: live.app, widget: live.widget)
        }
        return outcome
    }

    private func finish(_ widget: RelayHubWidget, outcome: RelayHubLive.Outcome, manager: RelayAppsManager) {
        self.lastOutcome[widget.id] = outcome
        self.store.recordLive(widget.id, outcome: outcome)
        guard let live = widget.live else { return }
        // The bot reads each run's outcome in relay_app_log.
        let text: String
        switch outcome.status {
        case .ok:
            text = "Hub card \(widget.slug): updated from relay.widget.card"
        case .needsPerson:
            text = "Hub card \(widget.slug): needs the person (\(outcome.blockers.joined(separator: ", ")))"
        default:
            text = "Hub card \(widget.slug): \(outcome.reason ?? "failed")"
        }
        manager.native.activity.append(RelayAppActivityLog.Entry(kind: "log", origin: RelayHubCardRun.origin, code: "ok", text: text, level: outcome.status == .ok ? "info" : "warn"), app: live.app)
    }

    /// A widget's tile size in points (the Apps tab's phone sizes).
    static func frameSize(_ size: RelayWidgetSize) -> CGSize {
        switch size {
        case .s:
            return CGSize(width: 171.0, height: 171.0)
        case .m:
            return CGSize(width: 362.0, height: 171.0)
        case .l:
            return CGSize(width: 362.0, height: 358.0)
        }
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 60 {
            self.log.removeFirst(self.log.count - 60)
        }
    }

    // MARK: Debug

    public func debugState() -> [String: Any] {
        let now = Date()
        let cards = self.store.widgets.filter { $0.live != nil }.map { widget -> [String: Any] in
            var item: [String: Any] = ["id": widget.id, "due_reveal": self.isDue(widget, .reveal, now: now), "due_background": self.isDue(widget, .background, now: now), "excluded": self.exclusion(widget, now: now) ?? NSNull()]
            if let outcome = self.lastOutcome[widget.id] {
                item["last"] = ["status": outcome.status.rawValue, "reason": outcome.reason ?? NSNull(), "blockers": outcome.blockers, "url": outcome.url ?? NSNull(), "fields": outcome.fields ?? NSNull()] as [String: Any]
            }
            return item
        }
        return ["runs": self.runs, "busy": self.busy, "current": self.current ?? NSNull(), "queue": self.queue.map { "\($0.id):\($0.trigger.rawValue)" }, "cards": cards, "log": Array(self.log.suffix(30))]
    }
}
