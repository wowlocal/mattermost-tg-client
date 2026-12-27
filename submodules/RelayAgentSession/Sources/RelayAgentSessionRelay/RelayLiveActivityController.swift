import Foundation
import UIKit
import ActivityKit
import SwiftSignalKit
import TelegramCore
import AccountContext
import MattermostSync
import MattermostSyncCore
import RelayAgentSession
import RelayBrowserKit
import RelayLiveActivityKit
import MattermostPush

/// The agent's Live Activity, phase A: local updates only (docs/relay-live-activity.md, "Review and decisions").
///
/// - One app-wide activity, for the front task of every account's agent work (the account is in the content and the
///   link), started while Relay is in the foreground: at a task's start, or the first background tab.
/// - Updated on every change the session reports (`AgentBrowserSession.activityHook`, called before
///   `updatePresence`'s early returns), coalesced to one update per 2 s; a transition (another state or front task)
///   at once, and once more at resign-active.
/// - At `didEnterBackground` the session writes the true state (paused, or in the cloud) inside a background task.
/// - Done: `end(final, dismissalPolicy: .after(+15 min))` at once, or `.immediate` when the task's chat is on screen.
/// - At launch an activity left by an earlier run is adopted (and ended if nothing is live) and any other one ended.
/// - While an activity is live, its needs-you alert replaces the local `relay-agent-*` and "paused" notifications;
///   they stay when Live Activities are off for Relay or the request failed.
///
/// Phase B (server pushes): the activity is requested with `pushType: .token`; its push token (and
/// `frequentPushesEnabled`) is registered with the account's browser plugin (`POST /v2/live-activities`), which
/// pushes the activity's content through APNs while Relay is suspended. The plugin drives at `didEnterBackground`
/// (`POST …/driver` "server" with the content just written, inside the background task) and the app again once it is
/// active ("app"); an ended activity is deleted. Local updates carry their time (`update(_:alertConfiguration:
/// timestamp:)`, iOS 17.2+) so the system orders them with the pushes; on 16.2–17.1 the app updates only while it
/// drives.
@MainActor
public final class RelayLiveActivityController {
    public static let shared = RelayLiveActivityController()

    static let lockDetailsKey = "relay.liveActivity.lockDetails"
    static let enabledKey = "relay.liveActivity.enabled"

    /// «Подробности на заблокированном экране»: off by default (the lock screen shows the generic tier).
    public var lockDetails: Bool {
        get { UserDefaults.standard.bool(forKey: RelayLiveActivityController.lockDetailsKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: RelayLiveActivityController.lockDetailsKey)
            self.refresh(.changed, force: true)
        }
    }

    /// Relay's own switch (DEBUG remote; on by default). The system's is `areActivitiesEnabled`.
    public var enabled: Bool {
        get { UserDefaults.standard.object(forKey: RelayLiveActivityController.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: RelayLiveActivityController.enabledKey)
            self.refresh(.changed, force: true)
        }
    }

    private var installed = false
    /// The live activity (`Activity<RelayAgentActivityAttributes>`, type-erased for the iOS 15 minimum).
    private var activityBox: AnyObject?
    private var activityId: String?
    /// The content last given to the system, and when.
    private(set) var sent: RelayActivityContent?
    private var sentAt: Date = .distantPast
    /// The newest content not yet sent (coalesced).
    private var pending: RelayActivityContent?
    private var coalesceTimer: Foundation.Timer?
    /// The front task of the last content (its chat tells done after the task's page closes).
    private var lastFront: (account: String, task: String)?
    /// The done content the activity ended with (it stays on the lock screen up to 15 min): not started again.
    private var endedDone: RelayActivityContent?
    /// Why the last request failed (no activity was started), nil when it did not.
    private(set) var requestError: String?
    /// The DEBUG remote's content in place of the computed one (`activity-fake`), nil normally.
    var fakeContent: RelayActivityContent?
    private(set) var log: [String] = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var orphanCheck: Foundation.Timer?

    // Phase B: the push registration.
    enum Driver: String {
        case app
        case server
    }

    /// The activity's push token (hex), nil until ActivityKit gives one.
    private var pushToken: String?
    private var frequentPushes = false
    private(set) var driver: Driver = .app
    /// Where the token is registered: the account (the plugin of the activity's account), the device, the activity.
    private var registration: (account: String, deviceId: String, activityId: String, token: String, frequent: Bool)?
    /// The plugin's answer: it can push (the calls plugin's APNs sender is configured), nil before one.
    private(set) var pushSupported: Bool?
    private(set) var pushError: String?
    private var pushLog: [String] = []
    /// The server pushed an `end` while it drove (a done): the app does not start the same task's activity again
    /// right away (its own model learns of the done from the chat a moment later).
    private var serverEnded: (content: RelayActivityContent, at: Date)?
    /// The plugin's view of the registrations (`activity-server`), for the DEBUG remote.
    private var serverView: Any?
    private var pushWatchers: [String: Task<Void, Never>] = [:]
    /// The hide's driver request keeps Relay running until it has left.
    private var driverTask: UIBackgroundTaskIdentifier = .invalid
    private var driverRequests = 0
    private var driverSeq: Int64 = 0

    private init() {
    }

    // MARK: Installation

    /// Once per process (the first coordinator): the session's hook, and the activities an earlier run left.
    func install() {
        guard !self.installed else {
            return
        }
        self.installed = true
        AgentBrowserSession.activityHook = { session, event in
            MainActor.assumeIsolated {
                RelayLiveActivityController.shared.refresh(event)
            }
        }
        if #available(iOS 16.2, *) {
            self.frequentPushes = ActivityAuthorizationInfo().frequentPushesEnabled
            Task { @MainActor in
                for await enabled in ActivityAuthorizationInfo().frequentPushEnablementUpdates {
                    let controller = RelayLiveActivityController.shared
                    if controller.frequentPushes != enabled {
                        controller.frequentPushes = enabled
                        controller.note("frequent pushes: \(enabled ? "on" : "off")")
                        controller.register()
                    }
                }
            }
            self.adoptOrphans()
        }
    }

    @available(iOS 16.2, *)
    private func adoptOrphans() {
        var adopted = false
        for activity in Activity<RelayAgentActivityAttributes>.activities {
            if !adopted, RelayLiveActivityController.isShown(activity.activityState), activity.attributes.version == RelayAgentActivityAttributes.currentVersion {
                adopted = true
                self.activityBox = activity
                self.activityId = activity.id
                self.sent = activity.content.state
                self.note("launch: adopted \(activity.id) (\(activity.content.state.state.rawValue))")
                self.observe(activity)
            } else {
                self.note("launch: ended orphan \(activity.id)")
                Task {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        guard adopted else {
            return
        }
        // The tasks are the process's own: a new launch has none until the plugin hands them back (the cloud's after
        // a routes refresh). Give it a moment, then end what nothing feeds.
        self.orphanCheck = Foundation.Timer.scheduledTimer(withTimeInterval: 15.0, repeats: false) { _ in
            MainActor.assumeIsolated {
                let controller = RelayLiveActivityController.shared
                if controller.compute() == nil {
                    controller.note("launch: the adopted activity has nothing live; ended")
                    controller.endActivity(final: nil, immediate: true)
                }
            }
        }
    }

    // MARK: The content

    /// The content for every account's agent work: the most urgent account's front task.
    func compute() -> RelayActivityContent? {
        if let fake = self.fakeContent {
            return fake
        }
        var best: RelayActivityContent?
        for coordinator in RelayAgentBrowserCoordinator.coordinators.values {
            guard let content = coordinator.activityContent(lockDetails: self.lockDetails) else {
                continue
            }
            if best.map({ RelayLiveActivityController.rank(content) > RelayLiveActivityController.rank($0) }) ?? true {
                best = content
            }
        }
        return best
    }

    static func rank(_ content: RelayActivityContent) -> Int {
        switch content.state {
        case .needsYou: return 7
        case .confirm: return 6
        case .working: return 5
        case .inCloud: return 4
        case .paused: return 3
        case .done: return 2
        case .backgroundOnly: return 1
        }
    }

    // MARK: Updates

    private var systemEnabled: Bool {
        if #available(iOS 16.2, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        return false
    }

    /// Whether an activity is live now (its alert then replaces the agent's local notifications).
    public var isLive: Bool {
        guard #available(iOS 16.2, *), let activity = self.activityBox as? Activity<RelayAgentActivityAttributes> else {
            return false
        }
        return RelayLiveActivityController.isShown(activity.activityState)
    }

    func refresh(_ event: AgentBrowserSession.ActivityEvent, force: Bool = false) {
        guard #available(iOS 16.2, *) else {
            return
        }
        guard self.installed else {
            return
        }
        var force = force
        if event == .active, self.driver == .server {
            // The server's pushes changed what the system shows: the app's content goes out again whatever it sent.
            force = true
        }
        if event == .active {
            // The app drives again before its own update (on 16.2–17.1 it updates only while it drives).
            self.postDriver(.app)
        }
        self.refreshContent(event, force: force)
        if event == .background {
            // After the true state is written: the plugin goes on from it.
            self.postDriver(.server)
        }
    }

    @available(iOS 16.2, *)
    private func refreshContent(_ event: AgentBrowserSession.ActivityEvent, force: Bool) {
        let content = self.enabled ? self.compute() : nil
        let now = Date()
        if event == .background {
            self.beginBackgroundTask()
        }
        if event == .active, let ended = self.endedDone, self.chatOnScreen(ended) {
            // The person opened the answer: the done activity left on the lock screen goes.
            self.dismissEnded()
        }
        guard RelayActivityModel.differs(content, self.sent) || force || (self.activityBox == nil && content != nil) else {
            self.pending = nil
            self.endBackgroundTaskIfIdle()
            return
        }
        let transition = RelayActivityModel.isTransition(from: self.sent, to: content)
        let urgent = transition || force || event == .resignActive || event == .background
        if urgent || now.timeIntervalSince(self.sentAt) >= RelayActivityModel.coalesce {
            self.coalesceTimer?.invalidate()
            self.coalesceTimer = nil
            self.pending = nil
            self.apply(content, alert: nil)
        } else {
            self.pending = content
            if self.coalesceTimer == nil {
                let left = max(0.1, RelayActivityModel.coalesce - now.timeIntervalSince(self.sentAt))
                self.coalesceTimer = Foundation.Timer.scheduledTimer(withTimeInterval: left, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        let controller = RelayLiveActivityController.shared
                        controller.coalesceTimer = nil
                        if controller.pending != nil {
                            controller.pending = nil
                            controller.apply(controller.enabled ? controller.compute() : nil, alert: nil)
                        }
                    }
                }
            }
        }
    }

    /// Sends `content`: starts, updates or ends the activity.
    @available(iOS 16.2, *)
    private func apply(_ content: RelayActivityContent?, alert: AlertConfiguration?) {
        let previous = self.sent
        if let content, content.task.isEmpty == false || content.state == .backgroundOnly {
            self.lastFront = (content.account, content.task)
        }
        guard var content else {
            // Nothing live. A task whose page closed as the turn ended: its chat may say done.
            if let previous, previous.state != .done, previous.state != .inCloud, let done = self.doneAfterClose() {
                self.endActivity(final: done, immediate: self.chatOnScreen(done))
            } else {
                self.endActivity(final: nil, immediate: true)
            }
            self.sent = nil
            return
        }
        content.updated = Int(Date().timeIntervalSince1970)
        let activity = self.activityBox as? Activity<RelayAgentActivityAttributes>
        if content.state == .done {
            if let ended = self.endedDone, ended.task == content.task, ended.account == content.account {
                self.sent = content
                self.endBackgroundTaskIfIdle()
                return
            }
            if activity != nil {
                self.endActivity(final: content, immediate: self.chatOnScreen(content))
            }
            self.sent = content
            return
        }
        if let ended = self.serverEnded, ended.content.task == content.task, ended.content.account == content.account, !content.wantsPerson, Date().timeIntervalSince(ended.at) < 60.0 {
            // The server ended this task's activity as done while Relay was away; the chat will say so here too.
            self.note("start: skipped, the server ended \(content.task) a moment ago")
            return
        }
        self.endedDone = nil
        if let activity, RelayLiveActivityController.isShown(activity.activityState) {
            self.sent = content
            self.registerIfMoved(content)
            self.sentAt = Date()
            let state = ActivityContent(state: content, staleDate: RelayActivityModel.staleDate(content, now: Date()))
            if #available(iOS 17.2, *) {
                // Ordered with the server's pushes by time (decision 3): an older push that arrives later is ignored.
                self.note("update: \(content.debugText(lockScreen: false))\(alert != nil ? " (alert)" : "")")
                let now = Date()
                Task { @MainActor in
                    await activity.update(state, alertConfiguration: alert, timestamp: now)
                    self.endBackgroundTaskIfIdle()
                }
            } else if self.driver == .app {
                self.note("update: \(content.debugText(lockScreen: false))\(alert != nil ? " (alert)" : "")")
                Task { @MainActor in
                    await activity.update(state, alertConfiguration: alert)
                    self.endBackgroundTaskIfIdle()
                }
            } else {
                // Before 17.2 an update has no time to order it by: the server drives alone.
                self.note("update: skipped, the server drives (iOS < 17.2)")
            }
            return
        }
        self.start(content)
    }

    @available(iOS 16.2, *)
    private func start(_ content: RelayActivityContent) {
        guard self.systemEnabled else {
            self.requestError = "Live Activities are off for Relay"
            self.sent = nil
            return
        }
        // ActivityKit starts an activity only from the foreground: the next time Relay is active it is started.
        guard UIApplication.shared.applicationState != .background else {
            self.note("start: deferred (background)")
            self.sent = nil
            return
        }
        // Done activities left on the lock screen go first: one activity at a time.
        self.dismissEnded()
        do {
            let state = ActivityContent(state: content, staleDate: RelayActivityModel.staleDate(content, now: Date()))
            let activity: Activity<RelayAgentActivityAttributes>
            do {
                activity = try Activity<RelayAgentActivityAttributes>.request(attributes: RelayAgentActivityAttributes(), content: state, pushType: .token)
            } catch {
                // Without push (no aps-environment, the push service refused): local updates only, as phase A.
                self.note("start: push token refused (\(error)); local updates only")
                activity = try Activity<RelayAgentActivityAttributes>.request(attributes: RelayAgentActivityAttributes(), content: state, pushType: nil)
            }
            self.activityBox = activity
            self.activityId = activity.id
            self.requestError = nil
            self.sent = content
            self.sentAt = Date()
            self.note("start: \(activity.id) \(content.debugText(lockScreen: false))")
            self.serverEnded = nil
            self.observe(activity)
        } catch {
            self.requestError = "\(error)"
            self.sent = nil
            self.note("start failed: \(error)")
        }
    }

    /// Whether the system still shows the activity: active, or stale (the server's working content carries a stale
    /// date; a quiet stretch greys it, it is not over).
    @available(iOS 16.2, *)
    static func isShown(_ state: ActivityState) -> Bool {
        return state == .active || state == .stale
    }

    @available(iOS 16.2, *)
    private func observe(_ activity: Activity<RelayAgentActivityAttributes>) {
        let id = activity.id
        Task { @MainActor in
            for await state in activity.activityStateUpdates {
                self.note("state \(id): \(state)")
                if !RelayLiveActivityController.isShown(state), self.activityId == id {
                    // The person swiped it away, the system ended it (8 h), or the server's push ended it (done): a
                    // new one starts with the next change while Relay is open.
                    if self.driver == .server || activity.content.state.state == .done {
                        let last = activity.content.state
                        self.serverEnded = (last, Date())
                        if last.state == .done {
                            self.endedDone = last
                        }
                    }
                    self.activityBox = nil
                    self.activityId = nil
                    self.sent = nil
                    self.unregister(activityId: id)
                }
            }
        }
        self.pushWatchers[id]?.cancel()
        self.pushWatchers[id] = Task { @MainActor in
            for await data in activity.pushTokenUpdates {
                let token = MattermostPushDevice.hexToken(data)
                guard self.activityId == id else {
                    break
                }
                self.note("push token \(token.prefix(8))…")
                self.pushToken = token
                self.register()
            }
        }
    }

    /// Ends the live activity; `final` stays on the lock screen up to 15 minutes unless `immediate`.
    func endActivity(final: RelayActivityContent?, immediate: Bool) {
        guard #available(iOS 16.2, *), let activity = self.activityBox as? Activity<RelayAgentActivityAttributes> else {
            return
        }
        self.activityBox = nil
        self.activityId = nil
        self.endedDone = final?.state == .done ? final : nil
        self.unregister(activityId: activity.id)
        let content = final.map { ActivityContent(state: $0, staleDate: nil) }
        let policy: ActivityUIDismissalPolicy = immediate ? .immediate : .after(Date().addingTimeInterval(15 * 60))
        self.note("end: \(final?.debugText(lockScreen: false) ?? "-") \(immediate ? "immediate" : "after 15 min")")
        Task { @MainActor in
            await activity.end(content, dismissalPolicy: policy)
            self.endBackgroundTaskIfIdle()
        }
    }

    /// Every ended activity still on the lock screen goes now.
    private func dismissEnded() {
        guard #available(iOS 16.2, *) else {
            return
        }
        self.endedDone = nil
        for activity in Activity<RelayAgentActivityAttributes>.activities where activity.id != self.activityId {
            Task {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// The front task's chat says the turn ended (the task itself is gone: its page closed).
    private func doneAfterClose() -> RelayActivityContent? {
        guard let front = self.lastFront, !front.task.isEmpty, let previous = self.sent,
              let coordinator = RelayAgentBrowserCoordinator.coordinators.values.first(where: { $0.session.account.rawValue == front.account }) else {
            return nil
        }
        return coordinator.doneContent(after: previous)
    }

    private func chatOnScreen(_ content: RelayActivityContent) -> Bool {
        guard let coordinator = RelayAgentBrowserCoordinator.coordinators.values.first(where: { $0.session.account.rawValue == content.account }) else {
            return false
        }
        return UIApplication.shared.applicationState == .active && coordinator.isTaskChatOnScreen(task: content.task)
    }

    // MARK: Push (phase B)

    /// The coordinator whose plugin hears of the activity: the content's account, else the first running one.
    private func pushCoordinator(account: String?) -> RelayAgentBrowserCoordinator? {
        let all = RelayAgentBrowserCoordinator.coordinators.values
        if let account, !account.isEmpty, let match = all.first(where: { $0.session.account.rawValue == account }) {
            return match
        }
        return all.first { !$0.session.isSuspended } ?? all.first
    }

    private func pushRequest(_ coordinator: RelayAgentBrowserCoordinator, _ method: String, _ path: String, _ body: [String: Any]?) async -> (status: Int, body: Data)? {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return await RelayAgentPluginSession(accountId: coordinator.accountId).request(method: method, path: path, body: data, timeout: 10.0)
    }

    private func contentObject(_ content: RelayActivityContent?) -> Any? {
        guard let content, let data = try? JSONEncoder().encode(content) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private func pushNote(_ text: String) {
        self.note(text)
        self.pushLog.append(text)
        if self.pushLog.count > 20 {
            self.pushLog.removeFirst(self.pushLog.count - 20)
        }
    }

    /// `POST /v2/live-activities`: the activity's push token with the account's plugin (again when the token, the
    /// account or `frequentPushesEnabled` changes).
    func register() {
        guard let token = self.pushToken, let activityId = self.activityId else {
            return
        }
        guard let coordinator = self.pushCoordinator(account: self.sent?.account) else {
            return
        }
        let account = coordinator.session.account.rawValue
        let deviceId = coordinator.session.deviceId
        if let current = self.registration, current.account == account, current.deviceId == deviceId, current.activityId == activityId, current.token == token, current.frequent == self.frequentPushes {
            return
        }
        if let previous = self.registration, previous.account != account || previous.deviceId != deviceId {
            // The activity speaks for another account now: the old plugin stops pushing.
            if let old = self.pushCoordinator(account: previous.account), old.session.account.rawValue == previous.account {
                Task { @MainActor in
                    _ = await self.pushRequest(old, "DELETE", "v2/live-activities/\(previous.deviceId)?activity_id=\(previous.activityId)", nil)
                }
            }
        }
        let environment = MattermostPushDevice.currentEnvironment()
        var body: [String: Any] = [
            "device_id": deviceId,
            "activity_id": activityId,
            "token": token,
            "environment": environment.rawValue,
            "bundle_id": Bundle.main.bundleIdentifier ?? "",
            "frequent_pushes_enabled": self.frequentPushes,
            "driver": self.driver.rawValue,
            "seq": self.driverSeq
        ]
        if let content = self.contentObject(self.sent) {
            body["content"] = content
        }
        let frequent = self.frequentPushes
        self.registration = (account, deviceId, activityId, token, frequent)
        Task { @MainActor in
            guard let response = await self.pushRequest(coordinator, "POST", "v2/live-activities", body) else {
                self.pushError = "register: no answer"
                self.registration = nil
                self.pushNote("register: no answer from the plugin")
                return
            }
            if response.status == 200, let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] {
                self.pushSupported = object["push"] as? Bool ?? false
                self.pushError = nil
                self.pushNote("registered \(token.prefix(8))… (\(environment.rawValue), push \(self.pushSupported == true ? "on" : "off"), driver \(self.driver.rawValue))")
            } else {
                // An older plugin (404) or a refusal: local updates only.
                self.pushError = "register: HTTP \(response.status)"
                self.pushSupported = false
                self.pushNote("register refused: HTTP \(response.status)")
            }
        }
    }

    /// The activity speaks for another account now: its registration moves to that account's plugin.
    private func registerIfMoved(_ content: RelayActivityContent) {
        if let registration = self.registration, !content.account.isEmpty, registration.account != content.account {
            self.note("push: the activity moved to account \(content.account)")
            self.register()
        }
    }

    /// `DELETE /v2/live-activities/{device}`: the activity ended.
    private func unregister(activityId: String) {
        self.pushWatchers.removeValue(forKey: activityId)?.cancel()
        guard let registration = self.registration, registration.activityId == activityId else {
            return
        }
        self.registration = nil
        self.pushToken = nil
        guard let coordinator = self.pushCoordinator(account: registration.account) else {
            return
        }
        Task { @MainActor in
            let response = await self.pushRequest(coordinator, "DELETE", "v2/live-activities/\(registration.deviceId)?activity_id=\(activityId)", nil)
            self.pushNote("unregistered \(activityId.prefix(8)): HTTP \(response?.status ?? 0)")
        }
    }

    /// `POST /v2/live-activities/{device}/driver`: who updates the activity now. At the hide, inside its own
    /// background task (the request must leave before iOS suspends Relay), with the content just written.
    private func postDriver(_ driver: Driver) {
        let previous = self.driver
        self.driver = driver
        // Each change is numbered (milliseconds, increasing): the plugin ignores one older than what it has, so a quick
        // background → foreground → background cannot end on a late "app".
        self.driverSeq = max(self.driverSeq + 1, Int64(Date().timeIntervalSince1970 * 1000.0))
        let seq = self.driverSeq
        guard let registration = self.registration, self.isLive, let coordinator = self.pushCoordinator(account: registration.account) else {
            return
        }
        if previous == driver && driver == .app {
            return
        }
        var body: [String: Any] = ["driver": driver.rawValue, "activity_id": registration.activityId, "seq": seq]
        if driver == .server, let content = self.contentObject(self.sent) {
            body["content"] = content
        }
        if self.driverTask == .invalid {
            self.driverTask = UIApplication.shared.beginBackgroundTask(withName: "Relay live activity driver") {
                MainActor.assumeIsolated {
                    RelayLiveActivityController.shared.endDriverTask()
                }
            }
        }
        self.driverRequests += 1
        Task { @MainActor in
            // "server" is retried while the background task lasts (without it needs-you comes without its alert and
            // steps are not pushed); "app" once (the app's own updates go on anyway).
            let attempts = driver == .server ? 4 : 1
            var response: (status: Int, body: Data)?
            for attempt in 0 ..< attempts {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
                    if self.driverSeq != seq || self.driverTask == .invalid {
                        break // a newer change took over, or iOS is suspending Relay
                    }
                }
                response = await self.pushRequest(coordinator, "POST", "v2/live-activities/\(registration.deviceId)/driver", body)
                if let status = response?.status, status < 500 {
                    break
                }
            }
            self.pushNote("driver \(driver.rawValue) #\(seq % 100000): HTTP \(response?.status ?? 0)")
            if response?.status == 404 {
                // The plugin lost the registration (expired, an older plugin): register again.
                self.registration = nil
                self.register()
            }
            self.driverRequests -= 1
            if self.driverRequests <= 0 {
                self.endDriverTask()
            }
        }
    }

    private func endDriverTask() {
        self.driverRequests = 0
        guard self.driverTask != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(self.driverTask)
        self.driverTask = .invalid
    }

    /// `activity-server`: fetches the plugin's view of this person's registrations (`GET /v2/live-activities`).
    func debugFetchServer() {
        guard let coordinator = self.pushCoordinator(account: self.registration?.account ?? self.sent?.account) else {
            self.serverView = "no account"
            return
        }
        Task { @MainActor in
            let response = await self.pushRequest(coordinator, "GET", "v2/live-activities", nil)
            if let response, let object = try? JSONSerialization.jsonObject(with: response.body) {
                self.serverView = object
            } else {
                self.serverView = "HTTP \(response?.status ?? 0)"
            }
        }
    }

    // MARK: The notifications it replaces

    /// The agent's local notification `id` is replaced by the activity (true: not posted). A request or a question
    /// lights the screen with the activity's alert (generic words: «Виталику нужны вы», «Откройте Relay»).
    func replacesNotification(id: String) -> Bool {
        guard #available(iOS 16.2, *), id.hasPrefix("relay-agent-"), self.enabled, self.isLive else {
            return false
        }
        let content = self.enabled ? self.compute() : nil
        guard let content else {
            return false
        }
        let isRequest = id != "relay-agent-paused" && id != "relay-agent-cloud"
        if isRequest, content.wantsPerson {
            let strings = content.strings
            let alert = AlertConfiguration(title: LocalizedStringResource(stringLiteral: strings.activityNeedsYou(content.bot)), body: LocalizedStringResource(stringLiteral: strings.activityOpenRelay), sound: .default)
            self.coalesceTimer?.invalidate()
            self.coalesceTimer = nil
            self.pending = nil
            self.apply(content, alert: alert)
        } else if RelayActivityModel.differs(content, self.sent) {
            self.apply(content, alert: nil)
        }
        self.note("notification \(id): replaced by the activity")
        return true
    }

    // MARK: Background task

    private func beginBackgroundTask() {
        guard self.backgroundTask == .invalid else {
            return
        }
        self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Relay live activity") {
            MainActor.assumeIsolated {
                RelayLiveActivityController.shared.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTaskIfIdle() {
        guard self.backgroundTask != .invalid else {
            return
        }
        // A moment for the update to reach the system.
        Queue.mainQueue().after(1.0) {
            MainActor.assumeIsolated {
                RelayLiveActivityController.shared.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard self.backgroundTask != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(self.backgroundTask)
        self.backgroundTask = .invalid
    }

    // MARK: DEBUG

    func note(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        self.log.append("\(formatter.string(from: Date())) \(text)")
        if self.log.count > 60 {
            self.log.removeFirst(self.log.count - 60)
        }
    }

    /// The DEBUG remote's `activity` state.
    func debugState() -> [String: Any] {
        var state: [String: Any] = [
            "enabled": self.enabled,
            "systemEnabled": self.systemEnabled,
            "lockDetails": self.lockDetails,
            "live": self.isLive,
            "id": self.activityId ?? "",
            "requestError": self.requestError ?? "",
            "fake": self.fakeContent != nil,
            "log": self.log
        ]
        if let sent = self.sent {
            state["state"] = sent.state.rawValue
            state["lock"] = sent.debugText(lockScreen: true)
            state["island"] = sent.debugText(lockScreen: false)
            if let data = try? JSONEncoder().encode(sent), let object = try? JSONSerialization.jsonObject(with: data) {
                state["content"] = object
                state["bytes"] = data.count
            }
        } else {
            state["state"] = "none"
        }
        if let computed = self.compute() {
            state["computed"] = computed.debugText(lockScreen: false)
        }
        if #available(iOS 16.2, *) {
            state["system"] = Activity<RelayAgentActivityAttributes>.activities.map { "\($0.id) \($0.activityState) \($0.content.state.state.rawValue)" }
        }
        state["tasks"] = RelayAgentBrowserCoordinator.coordinators.values.flatMap { $0.session.activityDebugTasks() }
        var push: [String: Any] = [
            "token": self.pushToken.map { String($0.prefix(8)) + "…" } ?? "",
            "registered": self.registration != nil,
            "account": self.registration?.account ?? "",
            "driver": self.driver.rawValue,
            "frequent": self.frequentPushes,
            "supported": self.pushSupported.map { $0 ? "yes" : "no" } ?? "unknown",
            "error": self.pushError ?? "",
            "environment": MattermostPushDevice.currentEnvironment().rawValue,
            "log": self.pushLog
        ]
        if let ended = self.serverEnded {
            push["serverEnded"] = "\(ended.content.state.rawValue) \(ended.content.task)"
        }
        if let server = self.serverView {
            push["server"] = server
        }
        state["push"] = push
        return state
    }

    /// `activity-fake state=… bot=… title=…`: drives the activity with a made-up content (shots of every state); `off`
    /// goes back to the computed one.
    func debugFake(_ content: RelayActivityContent?) {
        self.fakeContent = content
        self.refresh(.changed, force: true)
    }

    func debugEnd() {
        self.endActivity(final: nil, immediate: true)
        self.sent = nil
    }
}

// MARK: The coordinator's part

extension RelayAgentBrowserCoordinator {
    /// This account's content: its live tasks with their chats' progress, and its background tabs.
    func activityContent(lockDetails: Bool) -> RelayActivityContent? {
        var tasks: [RelayActivityModel.Task] = []
        for item in self.session.activityTasks() {
            var model = item.model
            // A remote tab, or a legacy event without a topic, must never
            // inherit a channel-wide answer from a previous local task.
            if self.activityConversations.count >= 64, self.activityConversations[model.id] == nil,
               let key = self.activityConversations.keys.first {
                self.activityConversations.removeValue(forKey: key)
            }
            self.activityConversations[model.id] = item.conversation
            if let conversation = item.conversation, let feed = self.activityFeed(conversation: conversation, since: model.started) {
                if feed.props.state == .running {
                    // Between commands the chat's line is the freshest (a narration, a search); during one, the device's.
                    if !item.executing, let current = feed.props.current, !current.text.isEmpty {
                        model.step = "\(current.icon) \(current.text)"
                        model.icon = current.icon
                    }
                    model.steps = max(model.steps, feed.props.steps.filter { !$0.isQuiet && !$0.isNote }.reduce(0) { $0 + $1.count })
                } else if !item.busy {
                    model.finished = self.finished(feed, conversation: conversation)
                    model.steps = feed.props.steps.filter { !$0.isNote }.reduce(0) { $0 + $1.count }
                }
            }
            tasks.append(model)
        }
        let pool = self.apps.native.backgroundTabs
        let tabs = pool.tabs
        let front = tabs.first { $0.playing } ?? tabs.first { $0.isAudio } ?? tabs.first
        let label = front.map { tab -> String in
            let info = pool.appInfo(tab.appId)
            return tab.label.isEmpty || tab.label == tab.host ? info.name : tab.label
        } ?? ""
        let background = RelayActivityModel.Background(count: tabs.count, playing: tabs.contains { $0.playing }, label: label)
        let frontId = RelayActivityModel.front(tasks)?.id
        let input = RelayActivityModel.Input(account: self.session.account.rawValue, tasks: tasks, background: background, language: self.session.activityLanguage(task: frontId), lockDetails: lockDetails, now: Date())
        return RelayActivityModel.content(input)
    }

    /// The topic's newest progress post, if it belongs to a task started at `since` (a minute's slack).
    private func activityFeed(conversation: Conversation, since: Date) -> (props: RelayProgressProps, at: Int64)? {
        guard let progress = self.channelProgress[conversation], Double(progress.at) / 1000.0 >= since.timeIntervalSince1970 - 60.0 else {
            return nil
        }
        return progress
    }

    private func finished(_ feed: (props: RelayProgressProps, at: Int64), conversation: Conversation) -> RelayActivityModel.Task.Finished {
        let props = feed.props
        var answer = ""
        if let reply = self.channelAnswer[conversation], reply.at >= feed.at {
            answer = reply.text
        }
        let at = props.finished.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? Date(timeIntervalSince1970: Double(feed.at) / 1000.0)
        return RelayActivityModel.Task.Finished(summary: props.summary ?? AgentProgressBlock.summary(props), answer: answer, failed: props.state == .failed, at: at)
    }

    /// The done content for a front task whose page closed as its turn ended (its chat's progress post is finished).
    func doneContent(after previous: RelayActivityContent) -> RelayActivityContent? {
        guard previous.state != .inCloud, let conversation = self.activityConversations[previous.task] else {
            return nil
        }
        guard let feed = self.channelProgress[conversation], feed.props.state != .running, previous.started == 0 || Double(feed.at) / 1000.0 >= Double(previous.started) - 60.0 else {
            return nil
        }
        let finished = self.finished(feed, conversation: conversation)
        var content = previous
        content.state = .done
        content.icon = finished.failed ? "⚠️" : "✓"
        content.summary = RelayActivityContent.truncate(finished.summary, bytes: RelayActivityContent.Limit.summary)
        content.message = RelayActivityContent.truncate(RelayActivityContent.firstLine(finished.answer), bytes: RelayActivityContent.Limit.message)
        content.step = ""
        content.more = 0
        content.stopped = max(previous.started, Int(finished.at.timeIntervalSince1970))
        content.updated = Int(Date().timeIntervalSince1970)
        return content
    }

    /// Whether the task's conversation is the screen on top now (its answer has been seen: done ends at once).
    func isTaskChatOnScreen(task: String) -> Bool {
        guard let conversation = self.activityConversations[task],
              let topic = MattermostSync.taskTopic(accountId: self.accountId, channelId: conversation.channelId, rootPostId: conversation.rootId),
              let chat = self.rootController?.viewControllers.last as? ChatController else {
            return false
        }
        guard chat.chatLocation.peerId == topic.peerId else { return false }
        if conversation.rootId.isEmpty { return chat.chatLocation.threadId == nil }
        guard let root = topic.rootMessageId else { return false }
        return chat.chatLocation.threadId == Int64(root.id)
    }

    /// The activity's link (`relay://agent?account=…&task=…`), from Relay's URL opener after the app lock: the task's
    /// page, else the overview.
    public static func openActivityLink(account: String, task: String) {
        let coordinator = self.coordinators.values.first { $0.session.account.rawValue == account && !$0.session.isSuspended }
            ?? self.coordinators.values.first { !$0.session.isSuspended }
        guard let coordinator else {
            return
        }
        RelayLiveActivityController.shared.note("link: account \(account) task \(task)")
        // The person opened it: a done activity left on the lock screen has been seen.
        if let sent = RelayLiveActivityController.shared.sent, sent.state == .done {
            RelayLiveActivityController.shared.endActivity(final: nil, immediate: true)
        }
        // The app is coming to the foreground: act once it has (the navigation must be able to push).
        Queue.mainQueue().after(0.4) {
            MainActor.assumeIsolated {
                if !coordinator.session.openFromActivity(task: task), let conversation = coordinator.activityConversations[task] {
                    // The task is gone (done): its conversation, where the answer is.
                    coordinator.openChat(channelId: conversation.channelId, rootPostId: conversation.rootId)
                }
            }
        }
    }

    /// The link's account (`AccountRecordId`), or nil when the URL is not the activity's link.
    public static func activityLinkTarget(url: String) -> (accountId: AccountRecordId?, account: String, task: String)? {
        guard let parsed = URL(string: url), let link = RelayActivityLink(url: parsed) else {
            return nil
        }
        let coordinator = self.coordinators.values.first { $0.session.account.rawValue == link.account }
        return (coordinator?.accountId, link.account, link.task)
    }
}
