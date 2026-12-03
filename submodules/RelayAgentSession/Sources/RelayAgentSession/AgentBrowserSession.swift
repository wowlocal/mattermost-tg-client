import Foundation
import UIKit
import WebKit
import RelayAgentBrowser
import RelayAppsCore

/// Relay Agent Browser (`docs/relay-agent-browser.md`): a bot's commands from the `org.relaychat.browser` plugin,
/// run in the host's browser after the person allows that bot, one at a time, with a bar on the page that says who is
/// driving and lets the person take the page over or stop the agent. While a command runs, a cover over the page keeps
/// the person's touches from racing it. JavaScript a bot wrote (`eval`) also needs the person's answer in a sheet,
/// for each run or for the site until the browser closes.
///
/// The page may also be a bot app (`relayapp://<id>`): the session keeps whichever page screen is on top
/// (`AgentPageHost`), so the browser tools work on apps too. A bot needs no permission on its own app, and its `eval`
/// runs there without a sheet; app commands (`app_open`, `app_report`: the load report a push waits for) run without
/// one too. Bot apps themselves live in RelayAppsCore.
///
/// Contract v2 (plugin 0.4.0): a command runs only after this device claimed it (the ack), its result is posted
/// again until the deadline, the phase of every claimed command is saved so a relaunch can say what was lost
/// (`app_restarted`), and while the person has the page (a hand-over or Take over) commands are refused at once
/// (`person_in_control`). A hand-over does not hold the bot's command: its end (Done, Give back after a refusal,
/// Stop, a closed browser, a relaunch) is posted to the plugin, which tells the bot.
///
/// Telegram-free: the host (Relay's `RelayAgentBrowserCoordinator` in RelayAgentSessionRelay, or the Relay Lab)
/// gives it the plugin session, its screens, how to present a sheet and where the permissions are kept
/// (`AgentSessionHost.swift`), and keeps it alive.
@MainActor
public final class AgentBrowserSession: AgentBrowserHost {
    public let account: RelayAppsAccountKey
    /// The account's bot apps.
    public let apps: RelayAppsManager
    private let plugin: AgentPluginSession
    private weak var screens: AgentSessionScreens?
    private weak var presentation: AgentSessionPresenting?
    private weak var permissionsStore: AgentPermissionsStore?
    private var subscription: AgentPluginSubscription?
    private lazy var executor = AgentBrowserExecutor(host: self)
    public let store: RelayAgentBrowserStore

    /// Claimed commands waiting to run, in the order they arrived.
    private var queue: [AgentBrowserCommand] = []
    /// The command being run (from its permission prompt to its result).
    private var runningCommand: AgentBrowserCommand?
    /// The running command is acting on the page (after its permission): the cover is up unless the person has it.
    private var executing = false
    /// Commands the plugin says are over (answered elsewhere, expired, cancelled before they ran).
    private var resolvedIds = Set<String>()
    /// Commands this device has seen (a WebSocket replay after a reconnect may deliver one again).
    private var seenIds: [String] = []
    /// Claimed commands the bot cancelled.
    private var cancelledIds = Set<String>()
    /// The running command stopped early because of its cancel (a `wait` ended, a prompt closed).
    private var cancelStoppedRun = false
    /// Bots the person allowed, for as long as the browser they drive stays open.
    private var allowedBots = Set<String>()
    /// Bots allowed on this device for good (Always Allow), from the host's store.
    private var permissions = RelayAgentBrowserPermissions()
    private var permissionsLoaded = false
    private var permissionsWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeBot: AgentBrowserCommand?
    /// The page the agent drives: the host's browser or a bot app.
    private weak var browser: AgentPageHost?
    /// The running command acts on its bot's own app: no permission needed.
    private var runningOnOwnApp = false
    private var bar: RelayAgentBrowserBar?
    private var cover: RelayAgentBrowserCover?
    private var consentSheet: RelayAgentConsentSheet?
    /// Origins where a bot may run its code without asking again (Allow on This Site), by bot user id. They end
    /// with the bot's browser permission: Stop, closing the browser, `close`.
    private var siteGrants: [String: Set<String>] = [:]
    private var evalSheet: RelayAgentEvalSheet?
    private var urlObservation: NSKeyValueObservation?
    /// This session's evals, newest last (DEBUG state).
    private var evalLog: [[String: Any]] = []
    /// The server's `EvalAllowedSites`, as the latest eval command carried them (nil before any eval).
    private var evalAllowedSites: [String]?

    /// The bot handed the page over (`hand_over`): until Done, Stop or a closed browser.
    private var handOver: (id: String, bot: String, since: Date)?
    /// When a bot's command last acted on the page, and the browser the person minimized while a bot drove it: the
    /// bot's later commands leave that one minimized (except a hand-over, which needs the person) until they bring it
    /// back. Before 2026-12-01 every command maximized it again, over the chat the person had gone to (end-to-end
    /// campaign: carol could not send /stop mid-task).
    private var lastDriveAt: Date?
    private weak var personMinimized: AgentPageHost?
    /// A pause between two commands longer than this ends the task the person minimized the page during.
    private static let personMinimizedTaskGap: TimeInterval = 30.0
    /// Since when the person has the page (Take over), and that time's id.
    private var takenOverSince: Date?
    private var takeOverId: String?
    /// The running command saw the person take the page over.
    private var takenOverDuringRun = false
    /// Commands refused while the person had the page (the bar counts them).
    private var refusedWhilePersonHasPage = 0
    /// Told with the next command's result after the person gave the page back: how long they had it.
    private var giveBack: (note: String, seconds: Int)?
    /// Checks that the browser is still there while the person has the page (a closed browser ends a hand-over).
    private var personTimer: Foundation.Timer?
    /// The page shown to the person for a `relay.browse` that needs them (a sign-in), while they have it.
    public private(set) var personPage: AgentPersonPage?

    // MARK: Offscreen (docs/relay-agent-offscreen.md)

    /// The agent's pages run offscreen: on the stage, with the chip, the cards and the attention state, when the host
    /// supports it (`AgentOffscreenScreens`, `AgentPresenceHosting`). Off: the full-height browser and the sheets, as
    /// before (DEBUG remote `agent-browser do=offscreen on=0`).
    public var offscreenEnabled = true {
        didSet {
            self.updatePresence()
        }
    }
    /// Where the agent's pages live while nobody watches them.
    public let stage = AgentOffscreenStage()
    /// The app's state (UIKit's; unit tests set it: their process has no application).
    static var applicationState: () -> UIApplication.State = {
        return UIApplication.shared.applicationState
    }
    private weak var offscreenScreens: AgentOffscreenScreens?
    private weak var presenceHost: AgentPresenceHosting?
    private var presence: AgentPresenceOverlay?
    /// The permission and code questions as cards (offscreen), and how each is answered.
    private var consentCard: AgentPromptCard?
    private var consentResolve: ((RelayAgentConsentAnswer) -> Void)?
    private var evalCard: AgentPromptCard?
    private var evalResolve: ((RelayAgentEvalAnswer) -> Void)?
    /// The bot's request on the page while the person watches a page handed to them.
    private var requestCard: AgentRequestCard?
    /// The hand-over's message (the bot's own words, else its reason) and the element it points at.
    private var handOverMessage: String?
    private var handOverIndex: Int?
    /// The bot needs the person and they have not opened the page since: the chip glows.
    private var attentionPending = false
    /// The attention's notification went out (Relay in the background): once per request.
    private var attentionNotified = false
    /// The glow and the edge glow stop after this; the chip keeps saying the bot needs the person.
    public var attentionTimeout: TimeInterval = 600.0
    /// The phone is kept awake for the running task (docs/relay-agent-offscreen.md, "Sleep, lock and background").
    private var keepAwake: AgentKeepAwake.Token?
    /// A pause between commands longer than this ends the task: the phone may sleep again (DEBUG `keep-awake-gap`).
    public var keepAwakeGap: TimeInterval = 180.0
    /// When the last command ended (the model thinks between steps), nil once the task ended (Stop, close, an error
    /// that ends it).
    private var lastCommandEndedAt: Date?
    /// Counts the ends of the person's tasks with the agent (Stop, an account switch): a command that was running
    /// when the task ended neither restarts the keep-awake nor reports success.
    private var taskEpoch = 0
    /// The task a running command belongs to.
    private var executingEpoch: Int?
    private var keepAwakeTimer: Foundation.Timer?
    /// An agent page nobody drove for this long is closed (the chip goes).
    public var idlePageClose: TimeInterval = 300.0
    private var idleCloseTimer: Foundation.Timer?
    /// Another account is on screen (`suspendOffscreen`): commands are not claimed, so the bot hears
    /// client_unavailable at once; the account's return (`resumeOffscreen`) ends it.
    private(set) var suspended = false
    /// The command running when Relay left the foreground finishes and reports under this.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var deliveriesInFlight = 0
    private var lifecycleObservers: [NSObjectProtocol] = []
    /// Keep-awake and background events, for the DEBUG state.
    private var awakeLog: [String] = []
    /// The executor's last activity line ("Typing in Search…"), for the chip.
    private var presenceActivity = ""
    /// The pages under the agent's page on the stage (an opener under its popup), oldest first. Every end of the
    /// agent's page (close, Stop, the idle close, an account switch) closes them too (`closeAgentPages`).
    fileprivate var pageStack: [WeakPage] = []

    fileprivate struct WeakPage {
        weak var page: AgentPageHost?
    }

    /// The agent's page the person has now (a hand-over, Take over): the host lifts its refusals until it ends.
    private weak var personControlPage: AgentPageHost?

    /// The plugin knows the `declined` end state (I can't on the request card).
    private var handOverCanDecline = false

    /// Recent claim, delivery and hand-over troubles and relaunch reports (DEBUG state).
    private var debugEvents: [String] = [] {
        didSet {
            if self.debugEvents.count > 40 {
                self.debugEvents.removeFirst(self.debugEvents.count - 40)
            }
        }
    }

    /// `account` keys the saved phases and hand-overs (Relay: the account record id's int64, as before the split).
    /// Nothing runs until `start`.
    public init(account: RelayAppsAccountKey, apps: RelayAppsManager, plugin: AgentPluginSession) {
        self.account = account
        self.apps = apps
        self.plugin = plugin
        self.store = RelayAgentBrowserStore(account: account)
    }

    /// Connects the hosts (held weakly: the host keeps itself and the session alive) and starts: the plugin's
    /// events, the saved permissions, the report of what the last launch left, the native helpers' environment and
    /// an apps pull.
    public func start(screens: AgentSessionScreens, presentation: AgentSessionPresenting, permissions: AgentPermissionsStore, offscreen: AgentOffscreenScreens? = nil, presence: AgentPresenceHosting? = nil) {
        self.screens = screens
        self.presentation = presentation
        self.permissionsStore = permissions
        self.offscreenScreens = offscreen
        self.presenceHost = presence
        self.suspended = false
        self.observeLifecycle()
        AgentPage.isAppActive = {
            return AgentBrowserSession.applicationState() == .active
        }
        self.subscription = self.plugin.subscribe { [weak self] event in
            self?.handle(event)
        }
        permissions.loadPermissions { [weak self] value in
            self?.permissionsDidLoad(value)
        }
        self.reportWhatTheLastLaunchLeft()
        self.installNativeHelpers()
        self.apps.pull(reason: "install")
    }

    /// Stops the plugin's events (the Lab, when it signs out or changes mode). Relay's session lives as long as the
    /// app.
    public func stopEvents() {
        self.subscription?.cancel()
        self.subscription = nil
        self.lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        self.lifecycleObservers.removeAll()
        self.suspendOffscreen(reason: "the session stopped")
    }

    public var deviceId: String {
        return self.store.deviceId
    }

    /// Adds a line to the DEBUG state's events.
    public func note(_ event: String) {
        self.debugEvents.append(event)
    }

    // MARK: Events

    private func handle(_ event: AgentPluginEvent) {
        if event.name == RelayAppsManager.changedEvent {
            self.apps.handleEvent(data: event.data)
            return
        }
        if event.name == "hello" {
            self.apps.pull(reason: "connected")
            return
        }
        if event.name == AgentBrowserCommand.resolvedEvent {
            if let id = AgentBrowserCommand.decodeResolvedId(data: event.data) {
                self.resolvedIds.insert(id)
                if let index = self.queue.firstIndex(where: { $0.id == id }) {
                    self.queue.remove(at: index)
                    self.store.setPhase(nil, for: id)
                }
            }
            return
        }
        if event.name == AgentBrowserCommand.cancelEvent {
            if let id = AgentBrowserCommand.decodeResolvedId(data: event.data) {
                self.cancel(id)
            }
            return
        }
        guard event.name == AgentBrowserCommand.commandEvent, let command = AgentBrowserCommand.decode(data: event.data) else {
            return
        }
        // A command is delivered once per device: a WebSocket replay after a reconnect may repeat it.
        guard !self.seenIds.contains(command.id) else {
            return
        }
        self.seenIds.append(command.id)
        if self.seenIds.count > 500 {
            self.seenIds.removeFirst(self.seenIds.count - 500)
        }
        Task { @MainActor in
            await self.claimAndQueue(command)
        }
    }

    /// Claims the command for this device (contract v2: no other device runs it, and a late claim is refused) and
    /// queues it, or refuses it at once while the person has the page.
    private func claimAndQueue(_ command: AgentBrowserCommand) async {
        var command = command
        if AgentBrowserSession.applicationState() == .background {
            // iOS is suspending Relay and its pages: a claim now would sit queued until the deadline. Unclaimed, the
            // bot hears client_unavailable after the ack window (docs/relay-agent-offscreen.md, "Lock and app switch").
            self.debugEvents.append("not claimed in the background: \(command.action) \(command.id.prefix(8))")
            return
        }
        if self.suspended {
            // Another account is on screen: this one has no window for the page.
            self.debugEvents.append("not claimed while suspended: \(command.action) \(command.id.prefix(8))")
            return
        }
        if command.action == "app_report", let app = command.string("app"), self.apps.openScreens(appId: app.lowercased()).isEmpty, !self.showsWidgets(of: app.lowercased()) {
            // A device that shows the app (or the Apps tab with one of its widgets) claims its load report first;
            // this one answers only if none does.
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if command.contractVersion >= 2 {
            guard let claim = await self.claim(command) else {
                return
            }
            command.deadline = Date().addingTimeInterval(claim.remaining)
            if claim.cancelled {
                self.cancelledIds.insert(command.id)
            }
        } else {
            // A plugin before 0.4.0: the v1 ack, which claims nothing; the first answer wins.
            let plugin = self.plugin
            Task {
                _ = await plugin.request(method: "POST", path: "v1/commands/\(command.id)/ack", body: nil, timeout: 20.0)
            }
        }
        if self.resolvedIds.contains(command.id) {
            return
        }
        if command.action == "widget_report" {
            // A post's widget as this device runs it: no prompt, no queue, nothing on screen changes; only for a bot
            // the person allowed on this device (and, in widgetReport, only for its own post).
            self.store.setPhase(.executing, for: command)
            await self.loadPermissions()
            let bot = command.botUserId
            let allowed = self.allowedBots.contains(bot) || (self.permissions.alwaysAllowed.contains(bot) && !self.permissions.askNextTime.contains(bot))
            var result = AgentBrowserResult.failure("not_allowed", "the person has not allowed \(command.botDisplayName) on this device")
            if allowed {
                result = await self.screens?.widgetReport(command) ?? .failure("unavailable", "no screens")
            }
            self.deliver(result, for: command)
            return
        }
        if command.action == "page_text" {
            // Reads only what the person already looked at: no permission, no queue, no bar, and also while the
            // person has the page.
            self.store.setPhase(.executing, for: command)
            let result = await self.pageText(command)
            self.deliver(result, for: command)
            return
        }
        self.store.setPhase(.queued, for: command)
        if self.cancelledIds.contains(command.id) {
            self.deliver(.failure("cancelled", "the bot cancelled this command before it ran"), for: command)
            return
        }
        if self.personHasPage() {
            self.refuseWhilePersonHasPage(command)
            return
        }
        self.queue.append(command)
        self.updateKeepAwake()
        self.runNext()
    }

    /// `POST /v2/commands/{id}/ack`, again while the network fails, for at most the ack window (8 s). The time left
    /// until the deadline, or nil when the plugin refused the claim (another device has it, it expired, the bot
    /// cancelled it) or the plugin could not be reached: the command is dropped.
    private func claim(_ command: AgentBrowserCommand) async -> (remaining: TimeInterval, cancelled: Bool)? {
        let body = try? JSONSerialization.data(withJSONObject: ["device_id": self.store.deviceId, "contract_version": 2])
        let started = Date()
        var delay: UInt64 = 300_000_000
        while true {
            if let response = await self.plugin.request(method: "POST", path: "v2/commands/\(command.id)/ack", body: body, timeout: 5.0) {
                let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
                if response.status == 200, let remaining = (object["remaining_ms"] as? NSNumber)?.doubleValue {
                    return (remaining / 1000.0, object["cancel_requested"] as? Bool ?? false)
                }
                if response.status < 500 {
                    self.debugEvents.append("claim \(command.id.prefix(8)): \(response.status) \(object["error"] as? String ?? "")")
                    return nil
                }
            }
            if Date().timeIntervalSince(started) > 8.0 {
                self.debugEvents.append("claim \(command.id.prefix(8)): gave up")
                return nil
            }
            try? await Task.sleep(nanoseconds: delay)
            delay = min(delay * 2, 2_000_000_000)
        }
    }

    /// Posts the result: again while the network or the server fails, until the command's deadline (contract v2;
    /// the plugin stores the first, and the same result again is fine). Its saved phase goes once it is delivered
    /// or refused.
    private func deliver(_ result: AgentBrowserResult, for command: AgentBrowserCommand) {
        let plugin = self.plugin
        let body = result.json()
        let path = command.contractVersion >= 2 ? "v2/commands/\(command.id)/result?device_id=\(self.store.deviceId)" : "v1/commands/\(command.id)/result"
        let deadline = command.deadline
        self.store.setPhase(.delivering, for: command)
        self.deliveriesInFlight += 1
        Task { @MainActor in
            defer {
                self.deliveriesInFlight -= 1
                self.endBackgroundTaskIfIdle()
            }
            var delay: UInt64 = 500_000_000
            while true {
                if let response = await plugin.request(method: "POST", path: path, body: body, timeout: 20.0), response.status < 500 {
                    if response.status >= 300 {
                        self.debugEvents.append("result \(command.id.prefix(8)): \(response.status)")
                    }
                    break
                }
                if Date() >= deadline {
                    self.debugEvents.append("result \(command.id.prefix(8)): not delivered by the deadline")
                    break
                }
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 4_000_000_000)
            }
            self.store.setPhase(nil, for: command.id)
        }
    }

    /// The bot cancelled a command this device claimed: a queued one is answered at once, a running one stops at
    /// its next chance (a `wait` ends, a prompt closes) and answers `cancelled`.
    private func cancel(_ id: String) {
        self.cancelledIds.insert(id)
        if let index = self.queue.firstIndex(where: { $0.id == id }) {
            let command = self.queue.remove(at: index)
            self.deliver(.failure("cancelled", "the bot cancelled this command before it ran"), for: command)
            return
        }
        if self.runningCommand?.id == id {
            self.consentSheet?.answer(.deny)
            self.evalSheet?.answer(.deny)
            self.consentResolve?(.deny)
            self.evalResolve?(.deny)
        }
    }

    private func runNext() {
        // In the background the page is being suspended: queued commands wait for the foreground (or their deadline).
        guard self.runningCommand == nil, !self.queue.isEmpty, !self.personHasPage(), AgentBrowserSession.applicationState() != .background else {
            return
        }
        let command = self.queue.removeFirst()
        self.runningCommand = command
        self.cancelStoppedRun = false
        Task { @MainActor in
            var result = await self.run(command)
            if self.cancelledIds.contains(command.id) {
                if self.cancelStoppedRun, result.ok {
                    result = .failure("cancelled", "the bot cancelled this command; it stopped early (\(result.outcome))")
                } else if result.ok {
                    result.outcome += " (The cancel came while it ran; it finished anyway.)"
                    result.extra["cancel_came_late"] = true
                } else if result.error != "page_frozen" {
                    result = .failure("cancelled", "the bot cancelled this command; it stopped before finishing")
                }
            }
            if !self.resolvedIds.contains(command.id) || self.cancelledIds.contains(command.id) {
                self.deliver(result, for: command)
            } else {
                self.store.setPhase(nil, for: command.id)
            }
            self.runningCommand = nil
            // The task goes on while the model thinks between steps (set when a command acted), unless this result
            // ended it.
            if AgentBrowserSession.endsTask(action: command.action, result: result) {
                self.lastCommandEndedAt = nil
            }
            self.updateKeepAwake()
            self.updatePresence()
            self.refreshThumbnail()
            self.scheduleIdleClose()
            self.runNext()
            self.endBackgroundTaskIfIdle()
        }
    }

    private func run(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        if command.deadline < Date() || self.resolvedIds.contains(command.id) {
            return .failure("timeout", "the command expired before the device could run it")
        }
        if self.cancelledIds.contains(command.id) {
            return .failure("cancelled", "the bot cancelled this command before it ran")
        }
        if command.action.hasPrefix("app_") {
            return await self.runAppCommand(command)
        }
        await self.waitForAgentPageInTransit()
        self.dropClosedAgentPage()
        let page = self.currentPage(for: command)
        let opensWebsite = (command.action == "open" || command.action == "navigate") && command.string("url") != nil
        self.runningOnOwnApp = !opensWebsite && page?.agentPageApp?.botUserId == command.botUserId
        if self.runningOnOwnApp {
            if command.action == "hand_over" {
                self.runningOnOwnApp = false
                return .failure("not_supported", "the page is the person's app: they can use it already; ask them in the chat instead of handing it over")
            }
            return await self.execute(command)
        }
        if self.browser == nil {
            // The browser the person allowed was closed: ask again (unless the bot is always allowed).
            self.allowedBots.removeAll()
            self.siteGrants.removeAll()
            self.removeBar()
        }
        if page == nil, !["open", "navigate"].contains(command.action) {
            // Nothing to act on: answer at once, without asking the person. Asking first answered no_browser
            // anyway, and the permission (which lasts while a browser is open) was gone again by the bot's open,
            // so the person was asked twice in a row (end-to-end campaign, scenario 4: a snapshot before open).
            if ["close", "status"].contains(command.action) {
                return AgentBrowserResult(ok: true, outcome: "no browser is open")
            }
            var detail = "no browser is open on the person's device; call open (with a url) first"
            if self.offscreenActive, let shown = self.offscreenScreens?.personBrowserURL {
                // Offscreen the agent never drives the person's own browser: it opens that address in its own page.
                detail = "your page is not open; the person's own browser shows \(shown.absoluteString): call open with that url to work on it in your page (same sign-ins), or page_text to read it"
            }
            return .failure("no_browser", detail)
        }
        if !self.allowedBots.contains(command.botUserId) {
            guard command.action != "close" else {
                return AgentBrowserResult(ok: true, outcome: "no browser is open")
            }
            await self.loadPermissions()
            let bot = command.botUserId
            if !self.permissions.alwaysAllowed.contains(bot) || self.permissions.askNextTime.contains(bot) {
                self.store.setPhase(.consent, for: command)
                let answer = await self.askConsent(command)
                if self.cancelledIds.contains(command.id) {
                    return .failure("cancelled", "the bot cancelled this command while the person was asked")
                }
                if self.resolvedIds.contains(command.id) {
                    return .failure("timeout", "the bot stopped waiting")
                }
                if answer == .deny {
                    return .failure("denied", "the person did not allow \(command.botDisplayName) to use their browser")
                }
                var updated = self.permissions
                updated.askNextTime.removeAll { $0 == bot }
                if answer == .always, !updated.alwaysAllowed.contains(bot) {
                    updated.alwaysAllowed.append(bot)
                }
                self.savePermissions(updated)
            }
            self.allowedBots.insert(bot)
        }
        if let refusal = await self.refuseWhilePersonTypes(command) {
            return refusal
        }
        return await self.execute(command)
    }

    /// Runs an allowed command on the page (the executor), with the cover up and the bar's state kept.
    private func execute(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        self.store.setPhase(.executing, for: command)
        self.activeBot = command
        // Keeping the page minimized is for the task in progress: commands of a running task follow each other
        // within seconds, a new request comes after a pause (the campaign's next scenario ran hidden without this).
        if let last = self.lastDriveAt, Date().timeIntervalSince(last) > AgentBrowserSession.personMinimizedTaskGap {
            self.personMinimized = nil
        }
        self.lastDriveAt = Date()
        self.bar?.update(forgettable: self.permissions.alwaysAllowed.contains(command.botUserId))
        let epoch = self.taskEpoch
        self.executing = true
        self.executingEpoch = epoch
        self.takenOverDuringRun = false
        self.updateCover()
        // Held from the task's first command on (before, the hold began only when a command ended).
        self.updateKeepAwake()
        self.updatePresence()
        var result = await self.executor.execute(command)
        self.executing = false
        self.executingEpoch = nil
        self.updateCover()
        if epoch != self.taskEpoch {
            // The person stopped the agent (or the account changed) while this ran: whatever it did, the bot no
            // longer has the browser, and the phone may sleep (the task ended at Stop, not now).
            var stopped = AgentBrowserResult.failure("stopped", "the person stopped you while \(command.action) ran (\(result.outcome)); you no longer have their browser. Ask in the chat before doing more.")
            stopped.url = result.url
            stopped.title = result.title
            self.runningOnOwnApp = false
            return stopped
        }
        // The task goes on while the model thinks between steps (keep-awake, with or without offscreen); only commands
        // that acted count.
        self.lastCommandEndedAt = Date()
        if self.offscreenActive {
            if let page = self.browser, let lines = self.offscreenScreens?.takeDialogs(page), !lines.isEmpty {
                AgentBrowserSession.applyPageNotes(lines, to: &result)
            }
            if command.action == "type", command.bool("submit") != true, result.ok, let page = self.browser, self.offscreenScreens?.isWatched(page) == true, let webView = page.agentPageWebView, let index = command.int("index"), let text = command.string("text") {
                // The person may have typed into the same field meanwhile: say what it shows, not what was sent.
                if let check = await AgentPage(webView: webView).fieldShows(index, text: text), !check.matches {
                    var refused = AgentBrowserResult.failure("person_typing", "the person typed into this field while you did; it now shows \(check.shown.isEmpty ? "something else" : "\"\(check.shown)\"") rather than your text. They are using the page: wait, or ask them in the chat.")
                    refused.url = result.url
                    refused.title = result.title
                    refused.observation = result.observation
                    result = refused
                }
            }
        }
        if command.action == "hand_over", result.ok {
            // After the executor cleared its rings: point at the element the bot named, on a watched page.
            self.pointAtHandOverElement()
        }
        if let giveBack = self.giveBack, command.action != "hand_over" {
            self.giveBack = nil
            if command.action != "close" {
                // The page may have changed under the bot: say so, and show it as it is now.
                result.outcome = giveBack.note + " " + result.outcome
                result.extra["person_had_page_s"] = giveBack.seconds
                if result.observation == nil, result.error != "page_frozen" {
                    await self.executor.attachObservation(to: &result)
                }
            }
        }
        if self.takenOverDuringRun {
            self.takenOverDuringRun = false
            result.outcome += " The person took the page over while this ran; until they give it back your commands answer person_in_control."
            result.extra["taken_over"] = true
            // The bot learns of the take-over from this result and ends its turn, so it may send nothing that could
            // be refused: the take-over record it waits on starts here too (the plugin stores it from this result),
            // and Give back ends it. Without it Give back told nobody and the bot never carried on.
            if self.takenOverSince != nil, let takeOverId = self.takeOverId {
                let wait = RelayAgentBrowserStore.PersonWait(id: "pc-\(takeOverId.prefix(36))-\(command.botUserId.prefix(8))", kind: "take_over", bot: command.botUserId, channel: command.channelId)
                self.store.addPersonWait(wait)
                result.extra["handover_id"] = wait.id
                result.extra["handover_kind"] = wait.kind
            }
        }
        if command.action == "close" {
            self.allowedBots.remove(command.botUserId)
            self.siteGrants[command.botUserId] = nil
        }
        if command.action == "eval" {
            self.evalAllowedSites = command.evalAllowedSites
        }
        if command.action == "eval", let approval = result.extra["approval"] as? String {
            self.evalLog.append([
                "time": ISO8601DateFormatter().string(from: Date()),
                "bot": command.botUsername,
                "botUserId": command.botUserId,
                "origin": result.extra["origin"] as? String ?? "",
                "approval": approval,
                "codeLength": command.string("code")?.count ?? 0,
                "ok": result.ok
            ])
            if self.evalLog.count > 200 {
                self.evalLog.removeFirst(self.evalLog.count - 200)
            }
        }
        self.updateCodeGrantOnBar()
        self.runningOnOwnApp = false
        return result
    }

    // MARK: Bot apps

    /// `app_open {app}`: shows the bot's app (its cached head) so the browser tools act on it; `app_report {app,
    /// version, wait_ms?, screenshot?}`: after a push, how the open app loaded that version (or that it is not open).
    private func runAppCommand(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard let appId = command.string("app")?.lowercased(), !appId.isEmpty else {
            return .failure("bad_args", "\(command.action) needs app (the app id)")
        }
        let manager = self.apps
        if manager.app(appId) == nil {
            await manager.pullNow(reason: "\(command.action) \(appId)")
        }
        guard let app = manager.app(appId) else {
            return .failure("app_not_found", "the device has no app \(appId) (deleted, or not this person's)")
        }
        guard app.botUserId == command.botUserId else {
            return .failure("not_your_app", "\(appId) was made by another bot")
        }
        if let version = command.string("version"), !version.isEmpty {
            await manager.ensureVersion(appId, version)
        }
        switch command.action {
        case "app_open":
            guard let screen = self.screens?.openApp(appId) else {
                return .failure("unavailable", "the app cannot be shown now")
            }
            if self.offscreenActive, self.browser !== screen {
                // Commands act on the app now: the agent's website pages would stay on the stage unreachable.
                self.closeAgentPages(keepWatched: true)
            }
            self.browser = screen
            self.removeBar()
            var report = await screen.loadReport(version: app.headVersion ?? "", timeout: 8.0)
            report.removeValue(forKey: "waited_ms")
            var result = AgentBrowserResult(ok: report["reloaded"] as? Bool ?? false, outcome: "showing \(app.name) (\(appId) \(app.head ?? "no version")) on the person's phone; the browser tools (snapshot, click, type, screenshot, console, eval) now act on it")
            result.url = screen.agentPageWebView?.url?.absoluteString
            result.title = screen.agentPageWebView?.title
            result.extra = report
            if result.ok {
                // Through the executor: the agent's indexes then name this observation's elements.
                await self.executor.attachObservation(to: &result)
            }
            return result
        case "app_report":
            let version = command.string("version") ?? app.headVersion ?? ""
            let wait = min(max(command.double("wait_ms") ?? 3000.0, 200.0), 15000.0) / 1000.0
            // Widgets first: they render whether or not the app is open (docs/relay-agent-browser.md, "Widgets").
            let widgets = await self.widgetReports(appId: appId, version: version, timeout: max(wait, 4.0))
            let wantsSheet = command.string("screenshot") == "widgets"
            guard let screen = self.screens?.appScreens(appId).first else {
                var result = AgentBrowserResult(ok: true, outcome: "\(app.name) is not open on the person's phone; \(version) is cached there (its icon in the Apps tab shows New or Updated) and loads when they open it")
                result.extra = ["open": false, "app": appId, "cached_version": manager.headSnapshot(appId)?.version ?? ""]
                if let widgets {
                    result.extra["widgets"] = widgets
                    result.outcome += "; " + AgentBrowserSession.describeWidgets(widgets)
                    if command.bool("screenshot") == true || wantsSheet {
                        result.imageJPEG = await self.widgetContactSheet(appId: appId)
                    }
                }
                return result
            }
            let report = await screen.loadReport(version: version, timeout: wait)
            let reloaded = report["reloaded"] as? Bool ?? false
            let errors = (report["errors"] as? [String])?.count ?? 0
            var result = AgentBrowserResult(ok: reloaded, outcome: reloaded ? "the open app reloaded \(version) in \(report["load_ms"] ?? 0) ms with \(errors) error\(errors == 1 ? "" : "s")" : (report["detail"] as? String ?? "the open app did not reload"))
            if !reloaded {
                result.error = "not_reloaded"
            }
            result.extra = report
            if let widgets {
                result.extra["widgets"] = widgets
                result.outcome += "; " + AgentBrowserSession.describeWidgets(widgets)
            }
            result.url = screen.agentPageWebView?.url?.absoluteString
            if wantsSheet, widgets != nil {
                result.imageJPEG = await self.widgetContactSheet(appId: appId)
            } else if command.bool("screenshot") == true, let webView = screen.agentPageWebView {
                result.imageJPEG = await AgentPage(webView: webView).screenshotJPEG()
            }
            return result
        default:
            return .failure("unknown_action", "unknown app action \(command.action); use app_open or app_report")
        }
    }

    // MARK: Widgets (docs/relay-agent-browser.md, "Widgets")

    /// The Apps tab is on screen with one of the app's widgets.
    private func showsWidgets(of appId: String) -> Bool {
        guard self.apps.widgets.tabVisible, AgentBrowserSession.applicationState() == .active else {
            return false
        }
        return self.apps.layout.items.contains { $0.appId == appId && $0.widgetKey != nil }
    }

    /// The grid's metrics on this screen (the tab's own when it was laid out).
    private func widgetMetrics() -> RelayAppsGridMetrics {
        let width = self.screens?.windowContainerView?.bounds.width ?? UIScreen.main.bounds.width
        return RelayAppsGridMetrics(width: max(320.0, width) - RelayAppsGridMetrics.gutter * 2.0)
    }

    /// Where the app's widgets are on the tab: their size and that they show.
    private func placedWidgets(_ appId: String) -> [String: (RelayWidgetSize, Bool)] {
        var placed: [String: (RelayWidgetSize, Bool)] = [:]
        for item in self.apps.layout.items {
            if case let .widget(app, widget, size) = item, app == appId {
                placed[widget] = (size, true)
            }
        }
        return placed
    }

    /// Each widget's report for a push (nil when the version declares none): ready or not and how, timing, errors,
    /// console, overflow and background, from the live tile or an off-screen render. In the background nothing
    /// renders: `{rendered: false, reason: "relay in background"}`.
    private func widgetReports(appId: String, version: String, timeout: TimeInterval) async -> [[String: Any]]? {
        let manager = self.apps
        let snapshot = manager.snapshot(appId, version: version) ?? manager.headSnapshot(appId)
        guard let specs = snapshot?.manifest.widgets, !specs.isEmpty else {
            return nil
        }
        let placed = self.placedWidgets(appId)
        guard AgentBrowserSession.applicationState() != .background else {
            return specs.map { ["id": $0.id, "size": (placed[$0.id]?.0 ?? $0.defaultSize).rawValue, "rendered": false, "reason": "relay in background", "shown_in_tab": placed[$0.id] != nil] }
        }
        let metrics = self.widgetMetrics()
        // Widgets that Telegram's runtime draws (`tg_entry`, docs/relay-telegram-widgets.md §4) report from it
        // (`rendered_by: telegram`); the others from their web pages. In the manifest's order.
        let native = specs.filter { manager.usesNativeWidget(app: appId, spec: $0) }
        let web = specs.filter { spec in !native.contains { $0.id == spec.id } }
        var reports: [String: [String: Any]] = [:]
        if !web.isEmpty {
            for report in await manager.widgets.report(app: appId, version: version, placed: placed, specs: web, sizeFor: { metrics.glassSize($0) }, timeout: timeout) {
                reports[report["id"] as? String ?? ""] = report
            }
        }
        if !native.isEmpty {
            for report in await manager.nativeWidgets.report(app: appId, version: version, placed: placed, specs: native, sizeFor: { metrics.glassSize($0) }, timeout: timeout) {
                reports[report["id"] as? String ?? ""] = report
            }
        }
        return specs.compactMap { reports[$0.id] }
    }

    private func widgetContactSheet(appId: String) async -> Data? {
        let manager = self.apps
        guard let specs = manager.headSnapshot(appId)?.manifest.widgets, !specs.isEmpty, let current = self.presentation?.appsTheme else {
            return nil
        }
        let metrics = self.widgetMetrics()
        let mine = current.widgetTheme
        let other = current.isDark ? RelayWidgetTheme(isDark: false, text: .black, secondary: UIColor(white: 0.45, alpha: 1.0), accent: current.accent) : RelayWidgetTheme(isDark: true, text: .white, secondary: UIColor(white: 0.62, alpha: 1.0), accent: current.accent)
        let themes = mine.isDark ? [other, mine] : [mine, other]
        return await manager.widgets.contactSheet(app: appId, specs: specs, placed: self.placedWidgets(appId), sizeFor: { metrics.glassSize($0) }, themes: themes)
    }

    public static func describeWidgets(_ widgets: [[String: Any]]) -> String {
        let parts = widgets.map { w -> String in
            let id = "\(w["id"] ?? "")@\(w["size"] ?? "")"
            guard (w["rendered"] as? Bool) == true else {
                return "\(id) not rendered (\(w["reason"] ?? ""))"
            }
            var notes: [String] = ["\(w["ready"] ?? "") \(w["ready_ms"] ?? 0) ms"]
            if let errors = w["errors"] as? [String], !errors.isEmpty {
                notes.append("\(errors.count) error\(errors.count == 1 ? "" : "s")")
            }
            if let overflow = w["overflow"] as? [String: Any], (overflow["x"] as? Bool) == true || (overflow["y"] as? Bool) == true {
                let content = overflow["content"] as? [Int] ?? []
                let viewport = overflow["viewport"] as? [Int] ?? []
                if content.count == 2, viewport.count == 2 {
                    notes.append("overflows: content \(content[0])×\(content[1]) in \(viewport[0])×\(viewport[1])")
                } else {
                    notes.append("overflows")
                }
            }
            if let background = w["background"] as? String, background != "transparent" {
                notes.append("opaque background")
            }
            return "\(id) \(notes.joined(separator: ", "))"
        }
        return "widgets: " + parts.joined(separator: "; ")
    }

    // MARK: Relaunch

    /// What the previous launch of the app left unfinished: claimed commands are answered `app_restarted` with the
    /// phase they were in (when the bot still waits), and the hand-overs the person had end as `app_lost`.
    private func reportWhatTheLastLaunchLeft() {
        let now = Date()
        for entry in self.store.takePending() where entry.deadline > now.timeIntervalSince1970 {
            let command = entry.command
            var result = AgentBrowserResult.failure("app_restarted", "the Relay app restarted while this command was \(entry.phase.description); it did not finish. Read the page again (client_browser_snapshot) before going on.")
            result.extra["phase"] = entry.phase.rawValue
            self.debugEvents.append("relaunch: \(entry.id.prefix(8)) app_restarted (\(entry.phase.rawValue))")
            self.deliver(result, for: command)
        }
        for wait in self.store.takePersonWaits() {
            self.debugEvents.append("relaunch: hand-over \(wait.id.prefix(8)) app_lost")
            self.endPersonWait(wait, state: "app_lost")
        }
    }

    // MARK: Saved permissions

    private func permissionsDidLoad(_ value: RelayAgentBrowserPermissions) {
        guard !self.permissionsLoaded else {
            return
        }
        self.permissions = value
        self.permissionsLoaded = true
        let waiters = self.permissionsWaiters
        self.permissionsWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func loadPermissions() async {
        if self.permissionsLoaded {
            return
        }
        await withCheckedContinuation { continuation in
            self.permissionsWaiters.append(continuation)
        }
    }

    private func savePermissions(_ value: RelayAgentBrowserPermissions) {
        guard value != self.permissions else {
            return
        }
        self.permissions = value
        if let bot = self.activeBot?.botUserId {
            self.bar?.update(forgettable: value.alwaysAllowed.contains(bot))
        }
        self.updateCodeGrantOnBar()
        self.permissionsStore?.savePermissions(value)
    }

    // MARK: Eval

    public func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval {
        if self.isTrusted(request.botUserId) {
            return .trusted
        }
        if self.siteGrants[request.botUserId]?.contains(request.origin) == true {
            return .site
        }
        guard let presentation = self.presentation, let theme = presentation.sheetTheme, !self.resolvedIds.contains(request.commandId), !self.cancelledIds.contains(request.commandId) else {
            return .denied
        }
        let answer: RelayAgentEvalAnswer = self.offscreenActive ? await self.askEvalOnCard(request, theme: theme) : await withCheckedContinuation { continuation in
            let sheet = RelayAgentEvalSheet(theme: theme, botName: request.botName, origin: request.origin, purpose: request.purpose, code: request.code, world: request.world)
            sheet.onAnswer = { [weak self] answer in
                self?.evalSheet = nil
                continuation.resume(returning: answer)
            }
            self.evalSheet = sheet
            presentation.presentSheet(sheet)
            // The bot stops waiting at its deadline.
            let wait = max(1.0, request.deadline.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak sheet] in
                sheet?.answer(.deny)
            }
        }
        if self.resolvedIds.contains(request.commandId) || self.cancelledIds.contains(request.commandId) {
            return .denied
        }
        switch answer {
        case .deny:
            return .denied
        case .once:
            return .once
        case .site:
            // Only while the bot still holds the browser (Stop may have ended it meanwhile).
            guard self.allowedBots.contains(request.botUserId) else {
                return .denied
            }
            self.siteGrants[request.botUserId, default: []].insert(request.origin)
            self.updateCodeGrantOnBar()
            return .site
        }
    }

    /// An always-allowed bot (Always Allow) that holds the browser now: fully trusted, so its code runs without the
    /// sheet on every site the server allows. Stop ends that until the person allows it again.
    private func isTrusted(_ bot: String) -> Bool {
        return self.allowedBots.contains(bot) && self.permissions.alwaysAllowed.contains(bot) && !self.permissions.askNextTime.contains(bot)
    }

    /// The bar says so while the driving bot may run its code on the page shown without asking: a site grant, or a
    /// trusted bot on a site the server allows (or on any, before an eval has told the device which).
    private func updateCodeGrantOnBar() {
        guard let bar = self.bar else {
            return
        }
        var line: String?
        if let bot = self.activeBot?.botUserId, let url = self.browser?.agentPageWebView?.url, let origin = AgentEvalSites.origin(of: url) {
            let site = AgentEvalSites.displayOrigin(origin)
            if self.isTrusted(bot) {
                if let sites = self.evalAllowedSites {
                    line = AgentEvalSites.matches(url, patterns: sites) ? "</> Always allowed to run code on \(site)" : nil
                } else {
                    line = "</> Always allowed to run code on allowed sites"
                }
            } else if self.siteGrants[bot]?.contains(origin) == true {
                line = "</> Can run its own code on \(site) without asking"
            }
        }
        bar.update(codeGrant: line)
    }

    // MARK: Consent

    /// The prompt's text. Page reads (observations) never carry what is typed into password fields; code the bot
    /// runs (eval) can read the page, which the code sheet says, or runs without one for a bot the person always
    /// allows, so the prompt promises only what holds for every bot.
    public static let consentDetail = "It will open pages, read them and tap and type on them in Relay's browser. Its page reads leave out what you type into password fields. You can take the page over or stop it at any time."

    private func askConsent(_ command: AgentBrowserCommand) async -> RelayAgentConsentAnswer {
        guard let presentation = self.presentation, let theme = presentation.sheetTheme else {
            return .deny
        }
        var detail = AgentBrowserSession.consentDetail
        var wants = ""
        if let url = command.string("url"), let host = URL(string: url)?.host ?? URL(string: "https://" + url)?.host {
            detail = "It wants to open \(host).\n\n" + detail
            wants = "It wants to open \(host). "
        }
        if self.offscreenActive {
            return await self.askConsentOnCard(command, detail: wants + AgentBrowserSession.consentCardDetail)
        }
        return await withCheckedContinuation { continuation in
            let sheet = RelayAgentConsentSheet(theme: theme, botName: command.botName, detail: detail)
            sheet.onAnswer = { [weak self] answer in
                self?.consentSheet = nil
                continuation.resume(returning: answer)
            }
            self.consentSheet = sheet
            presentation.presentSheet(sheet)
            // The bot stops waiting at its deadline.
            let wait = max(1.0, command.deadline.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak sheet] in
                sheet?.answer(.deny)
            }
        }
    }

    // MARK: page_text

    /// `page_text {url?}`: the text of a page the person looked at (the host's browsing context). No permission: it
    /// reads only what they already looked at, and changes nothing.
    private func pageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let result = await self.screens?.pageText(command) ?? .failure("unknown_page", "the person's phone has no page to read (no browser open, nothing kept)")
        self.debugEvents.append("page_text \(command.botUsername): \(result.ok ? (result.extra["source"] as? String ?? "") : (result.error ?? "")) \(result.url ?? "")")
        return result
    }

    // MARK: Bot apps' native helpers (relay.fetch, relay.browse)

    /// `relay.fetch` and `relay.browse` act as the host's browser: its data store (the person's sign-ins), its user
    /// agent; hidden pages live in the window's root container (as the WEB proxy carrier's web view); a page that
    /// needs the person opens in the browser with a bar (Done, Stop).
    private func installNativeHelpers() {
        self.apps.native.environment = RelayAppNativeEnvironment(
            dataStore: { [weak self] url in
                guard let screens = self?.screens else {
                    return WKWebsiteDataStore.default()
                }
                return screens.websiteDataStore(for: url)
            },
            applicationNameForUserAgent: self.screens?.applicationNameForUserAgent ?? "",
            hostView: { [weak self] in
                return self?.screens?.windowContainerView
            },
            presentForPerson: { [weak self] url, appId, reason in
                guard let self else {
                    return nil
                }
                return await self.presentForPerson(url: url, appId: appId, reason: reason)
            }
        )
    }

    /// Opens `url` in the host's browser with a bar ("<app> handed you the page", the reason, Done, Stop) and waits:
    /// `done` (Done; the browser closes), `closed` (the person closed the browser), `stopped` (Stop), or nil at
    /// once when it cannot be shown. A cancelled call removes the bar and leaves the browser to the person.
    private func presentForPerson(url: URL, appId: String, reason: String) async -> String? {
        guard AgentBrowserSession.applicationState() == .active, self.personPage == nil, let screens = self.screens else {
            return nil
        }
        let appName = self.apps.app(appId)?.name ?? appId
        guard let browser = screens.openBrowser(url: url) else {
            return nil
        }
        let page = AgentPersonPage(page: browser, screens: screens, appName: appName, reason: reason)
        self.personPage = page
        self.debugEvents.append("relay.browse: \(appId) shows \(url.host ?? "") to the person")
        let outcome = await withTaskCancellationHandler {
            await page.wait()
        } onCancel: {
            Task { @MainActor in
                page.finish("cancelled")
            }
        }
        if self.personPage === page {
            self.personPage = nil
        }
        self.debugEvents.append("relay.browse: the person → \(outcome)")
        return outcome
    }

    // MARK: AgentBrowserHost

    public func agentWebView(open: Bool, url: URL?) async -> WKWebView? {
        if self.offscreenActive {
            return await self.offscreenWebView(open: open, url: url)
        }
        let screens = self.screens
        if let page = screens?.topPage() ?? self.browser, !(url != nil && page.agentPageApp != nil) {
            // (A website never opens inside an app: an address with an app on top opens a new browser.)
            let action = self.runningCommand?.action ?? ""
            if let screens, screens.isMinimized(page), page === self.personMinimized, action != "hand_over" {
                // Minimized by the person while the bot drove (above): the command runs on it where it is.
                self.debugEvents.append("browser: kept minimized for \(action) (the person put it away)")
            } else if let screens, screens.isMinimized(page), !AgentBrowserSession.readOnlyActions.contains(action) {
                self.debugEvents.append("browser: maximized the minimized browser for \(self.runningCommand?.action ?? "")")
                screens.maximize(page)
                for _ in 0 ..< 30 where screens.isMinimized(page) {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            if page !== self.browser {
                self.removeBar()
                self.removeCover()
            }
            self.browser = page
            self.showBar(on: page)
            // An instant page or a document on top has no web view: a new browser opens the address instead.
            if let webView = page.agentPageWebView {
                self.updateCover()
                return webView
            }
        }
        guard open, let controller = screens?.openBrowser(url: url ?? URL(string: "https://duckduckgo.com/")!) else {
            return nil
        }
        self.browser = controller
        for _ in 0 ..< 60 {
            if let webView = controller.agentPageWebView {
                self.showBar(on: controller)
                self.updateCover()
                return webView
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return controller.agentPageWebView
    }

    /// Commands that only read the page: a minimized browser stays minimized for them; the others bring it back
    /// on top so the person sees the agent act.
    private static let readOnlyActions: Set<String> = ["snapshot", "status", "extract", "screenshot", "console", "page_text", "close"]

    public func agentIsOwnApp(url: URL, botUserId: String) -> Bool {
        guard url.scheme?.lowercased() == "relayapp", let id = url.host?.lowercased() else {
            return false
        }
        return self.apps.app(id)?.botUserId == botUserId
    }

    public func agentConsole() -> [String]? {
        return self.browser?.agentPageConsole()
    }

    public func agentPendingHTTPAuth() -> String? {
        guard let browser = self.browser else {
            return nil
        }
        return self.screens?.pendingHTTPAuth(on: browser)
    }

    public func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool {
        guard let browser = self.browser else {
            return false
        }
        self.showBar(on: browser)
        self.handOver = (id: command.id, bot: command.botUserId, since: Date())
        self.refusedWhilePersonHasPage = 0
        self.store.addPersonWait(RelayAgentBrowserStore.PersonWait(id: command.id, kind: "hand_over", bot: command.botUserId, channel: command.channelId, features: command.features))
        // The bot's own words for the person (`message`, contract v2 additive), else its reason, else a default.
        let message = command.string("message").flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? (command.string("reason").flatMap { $0.isEmpty ? nil : $0 })
            ?? "\(command.botName) needs you to finish something on this page. Tap Done when you're finished."
        self.handOverMessage = String(message.prefix(400))
        self.handOverIndex = command.int("index")
        // "I can't" only where the plugin knows the end state for it (0.8.2): an older one would turn it into "gave
        // the page back", and the bot would carry on as if it were done. Kept with the hand-over (the store), since it
        // is tapped after the command ended.
        self.handOverCanDecline = self.store.personWaits[command.id]?.canDecline ?? command.features.contains("handover_declined")
        self.givePersonThePage(browser)
        self.bar?.showHandOver(reason: self.handOverMessage ?? reason)
        self.startPersonTimer()
        self.updateCover()
        if self.offscreenActive, browser.agentPageApp == nil {
            if self.offscreenScreens?.isWatched(browser) == true {
                self.showRequestCard()
            } else {
                self.startAttention()
            }
        }
        self.updateKeepAwake()
        self.updatePresence()
        return true
    }

    public func agentCloseBrowser() {
        self.siteGrants.removeAll()
        self.removeBar()
        self.removeCover()
        // `close` as a bot's first command on its own app: the session has not taken the page yet (`agentWebView`
        // does that for every action that needs the page), and "closed the browser" closed nothing.
        let page = self.browser ?? (self.runningOnOwnApp ? self.screens?.topPage() : nil)
        if self.offscreenActive, page == nil || page?.agentPageApp == nil {
            // The agent's own page (staged, watched or on its way back) and the openers under it: the host closes
            // them all and lets them go.
            self.closeAgentPages(keepWatched: false)
        } else {
            page?.agentPageClose()
        }
        self.browser = nil
        if self.handOver != nil || self.takenOverSince != nil {
            self.endPersonControl(state: "browser_closed")
        }
        self.lastCommandEndedAt = nil
        self.updateKeepAwake()
        self.updatePresence()
    }

    public func agentActivity(_ text: String) {
        self.bar?.update(activity: text)
        self.presenceActivity = text
        self.updatePresence()
    }

    public func agentInterruption() -> String? {
        if let id = self.runningCommand?.id, self.cancelledIds.contains(id) {
            self.cancelStoppedRun = true
            return "the bot cancelled this command"
        }
        if self.personHasPage() {
            return "the person took the page over"
        }
        if let bot = self.runningCommand?.botUserId, !self.allowedBots.contains(bot), !self.runningOnOwnApp {
            return "the person stopped you"
        }
        return nil
    }

    // MARK: The host's browser events (minimize, the browsing context)

    /// A bot's command is acting on `page` now, and the person does not have it (the browsing context records the
    /// visit as the bot's).
    public func isBotDriving(_ page: AgentPageHost) -> Bool {
        return self.executing && self.browser === page && self.handOver == nil && self.takenOverSince == nil
    }

    public var activeBotName: String {
        return self.activeBot?.botName ?? self.runningCommand?.botName ?? "Agent"
    }

    /// The person minimized `page`. While a bot drives it (a command within the last task's gap), its next commands
    /// must not bring it back over what the person went to do (write in the chat, send /stop).
    public func personMinimized(_ page: AgentPageHost) {
        if page === self.browser, let last = self.lastDriveAt, Date().timeIntervalSince(last) < AgentBrowserSession.personMinimizedTaskGap {
            self.personMinimized = page
            self.debugEvents.append("browser: the person minimized it while the bot drove; kept minimized")
        }
    }

    /// The person brought `page` back.
    public func personMaximized(_ page: AgentPageHost) {
        if self.personMinimized === page {
            self.personMinimized = nil
        }
    }

    /// The person wrote to a bot: a new request. A page they put away during the last task comes back on top for the
    /// next one.
    public func personSentRequest() {
        self.personMinimized = nil
    }

    // MARK: The person has the page (hand-over, Take over)

    /// Whether the person has the page: the bot handed it over, or they took it. A browser closed meanwhile ends it.
    private func personHasPage() -> Bool {
        guard self.handOver != nil || self.takenOverSince != nil else {
            return false
        }
        if self.browser == nil {
            self.endPersonControl(state: "browser_closed")
            return false
        }
        return true
    }

    /// A command that comes while the person has the page is refused at once (contract v2), naming the time the
    /// person has it, so the bot can wait for its end (the plugin tells it).
    private func refuseWhilePersonHasPage(_ command: AgentBrowserCommand) {
        let wait: RelayAgentBrowserStore.PersonWait
        if let handOver = self.handOver, handOver.bot == command.botUserId {
            wait = RelayAgentBrowserStore.PersonWait(id: handOver.id, kind: "hand_over", bot: command.botUserId, channel: command.channelId)
        } else {
            let base = self.handOver?.id ?? self.takeOverId ?? UUID().uuidString
            wait = RelayAgentBrowserStore.PersonWait(id: "pc-\(base.prefix(36))-\(command.botUserId.prefix(8))", kind: "take_over", bot: command.botUserId, channel: command.channelId)
            self.store.addPersonWait(wait)
        }
        let detail = self.handOver != nil
            ? "the person is still doing what you handed the page over for; a message comes in this chat when they are done: wait for it"
            : "the person took the page over; a message comes in this chat when they give it back: wait for it (or ask them in the chat to tap Give back)"
        var result = AgentBrowserResult.failure("person_in_control", detail)
        result.extra["handover_id"] = wait.id
        result.extra["handover_kind"] = wait.kind
        self.deliver(result, for: command)
        self.refusedWhilePersonHasPage += 1
        if self.takenOverSince != nil {
            self.bar?.showPersonHasPage(refused: self.refusedWhilePersonHasPage)
        }
    }

    /// The person takes the page (Take over): the running command finishes, later ones are refused until Give back.
    @discardableResult
    public func takeOver() -> Bool {
        guard self.takenOverSince == nil, self.handOver == nil, self.browser != nil, let bar = self.bar else {
            return false
        }
        self.takenOverSince = Date()
        self.takeOverId = "takeover-" + UUID().uuidString.lowercased()
        self.refusedWhilePersonHasPage = 0
        if self.executing {
            self.takenOverDuringRun = true
        }
        let waiting = self.queue
        self.queue.removeAll()
        waiting.forEach { self.refuseWhilePersonHasPage($0) }
        if let browser = self.browser {
            self.givePersonThePage(browser)
        }
        bar.showPersonHasPage(refused: self.refusedWhilePersonHasPage)
        self.startPersonTimer()
        self.updateCover()
        return true
    }

    /// The person gives the page back (Give back): the next result says how long they had it; a bot whose command
    /// was refused meanwhile is told (through the plugin), otherwise nothing is sent.
    @discardableResult
    public func giveBackPage() -> Bool {
        guard let since = self.takenOverSince else {
            return false
        }
        let seconds = Int(Date().timeIntervalSince(since).rounded())
        self.endPersonControl(state: "done")
        self.resetPersonInput()
        self.giveBack = (note: "The person took the page for \(seconds)s and gave it back; the page may have changed.", seconds: seconds)
        self.bar?.showDriving()
        self.updateCover()
        self.runNext()
        return true
    }

    /// Done on a hand-over: the bot is told (through the plugin) and its next result shows the page as it is now.
    @discardableResult
    public func finishHandOver() -> Bool {
        guard let handOver = self.handOver else {
            return false
        }
        let seconds = Int(Date().timeIntervalSince(handOver.since).rounded())
        self.endPersonControl(state: "done")
        self.resetPersonInput()
        self.giveBack = (note: "The person had the page for \(seconds)s and tapped Done; the page may have changed.", seconds: seconds)
        self.bar?.showDriving()
        self.updateCover()
        self.runNext()
        return true
    }

    /// Ends the person's time with the page and every hand-over a bot waits on (`done`, `stopped`,
    /// `browser_closed`).
    private func endPersonControl(state: String) {
        self.handOver = nil
        self.takenOverSince = nil
        self.takeOverId = nil
        self.refusedWhilePersonHasPage = 0
        self.personTimer?.invalidate()
        self.personTimer = nil
        for wait in self.store.takePersonWaits() {
            // "I can't" is the hand-over's own answer, where its plugin knows it; any other wait ends done.
            let ended = state == "declined" && !(wait.kind == "hand_over" && wait.canDecline) ? "done" : state
            self.endPersonWait(wait, state: ended)
        }
        self.handOverMessage = nil
        self.handOverIndex = nil
        if let page = self.personControlPage {
            self.personControlPage = nil
            self.offscreenScreens?.setPersonHasPage(page, false)
        }
        self.stopAttention()
        self.removeRequestCard()
        self.updateKeepAwake()
        self.updatePresence()
    }

    /// `POST /v2/handovers/{id}/end`, again while the network fails (for up to ten minutes).
    private func endPersonWait(_ wait: RelayAgentBrowserStore.PersonWait, state: String) {
        let plugin = self.plugin
        let body = try? JSONSerialization.data(withJSONObject: ["state": state, "kind": wait.kind, "bot_user_id": wait.bot, "channel_id": wait.channel])
        self.debugEvents.append("hand-over \(wait.id.prefix(12)) → \(state)")
        Task { @MainActor in
            let started = Date()
            var delay: UInt64 = 500_000_000
            while true {
                if let response = await plugin.request(method: "POST", path: "v2/handovers/\(wait.id)/end", body: body, timeout: 20.0), response.status < 500 {
                    if let fallback = RelayAgentBrowserStore.fallbackEndState(sent: state, status: response.status) {
                        // A plugin before 0.8.2 knows no `declined`: end it `done` (the bot's next result still says
                        // the person tapped I can't). Only on 400: other refusals are not that.
                        self.debugEvents.append("hand-over \(wait.id.prefix(12)): the plugin refused \(state) (\(response.status)), ending \(fallback)")
                        self.endPersonWait(wait, state: fallback)
                    }
                    break
                }
                if Date().timeIntervalSince(started) > 600.0 {
                    break
                }
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 8_000_000_000)
            }
        }
    }

    private func startPersonTimer() {
        guard self.personTimer == nil else {
            return
        }
        self.personTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.personHasPage()
            }
        }
    }

    // MARK: Cover

    /// Up while a command acts on the page, except while the person has it (Take over, a hand-over).
    private func updateCover() {
        let wanted = self.executing && self.takenOverSince == nil && self.handOver == nil
        guard wanted, let webView = self.browser?.agentPageWebView else {
            self.removeCover()
            return
        }
        if let cover = self.cover, cover.superview === webView {
            return
        }
        self.removeCover()
        let cover = RelayAgentBrowserCover(frame: webView.bounds, botName: self.activeBotName)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.onTouch = { [weak self] in
            guard let self else { return }
            self.bar?.showHint("\(self.activeBotName) is working — tap Take over to help")
        }
        webView.addSubview(cover)
        self.cover = cover
    }

    private func removeCover() {
        self.cover?.removeFromSuperview()
        self.cover = nil
    }

    // MARK: Bar

    private func showBar(on browser: AgentPageHost) {
        if browser.agentPageApp != nil {
            // A bot app is the person's own tool: no bar over it (commands still raise the cover while they run).
            return
        }
        let name = self.activeBotName
        if let bar = self.bar, bar.superview === browser.agentPageContainerView {
            bar.update(name: name)
            return
        }
        self.bar?.removeFromSuperview()
        let bar = RelayAgentBrowserBar(name: name)
        self.urlObservation = browser.agentPageWebView?.observe(\.url, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.updateCodeGrantOnBar()
                }
            }
        }
        bar.onStop = { [weak self] forget in
            self?.stop(forget: forget)
        }
        bar.onDone = { [weak self] in
            self?.finishHandOver()
        }
        bar.onTakeOver = { [weak self] in
            self?.takeOver()
        }
        bar.onGiveBack = { [weak self] in
            self?.giveBackPage()
        }
        bar.onMinimize = { [weak self] in
            self?.unwatchAgentPage()
        }
        bar.showsMinimize = self.offscreenActive
        bar.translatesAutoresizingMaskIntoConstraints = false
        let container = browser.agentPageContainerView
        container.addSubview(bar)
        // Over the browser's toolbar; above the keyboard while one is up (the person typing on the page during a
        // hand-over must still reach Done / Give back).
        let resting = bar.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor, constant: -64.0)
        resting.priority = .defaultHigh
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 12.0),
            bar.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -12.0),
            resting,
            bar.bottomAnchor.constraint(lessThanOrEqualTo: container.keyboardLayoutGuide.topAnchor, constant: -8.0)
        ])
        self.bar = bar
        if let bot = self.activeBot?.botUserId {
            bar.update(forgettable: self.permissions.alwaysAllowed.contains(bot))
        }
        if self.takenOverSince != nil {
            bar.showPersonHasPage(refused: self.refusedWhilePersonHasPage)
        }
        self.updateCodeGrantOnBar()
    }

    private func removeBar() {
        self.urlObservation = nil
        self.bar?.removeFromSuperview()
        self.bar = nil
    }

    /// The person stops the agent (Stop): it loses the browser until they allow it again, and the next command asks
    /// again even if the bot is always allowed (`forget` also drops that saved permission). Waiting commands are
    /// answered, and a hand-over ends as `stopped`.
    public func stop(forget: Bool) {
        var bots = self.allowedBots
        if let bot = self.activeBot?.botUserId {
            bots.insert(bot)
        }
        var updated = self.permissions
        if forget {
            updated.alwaysAllowed.removeAll { bots.contains($0) }
            updated.askNextTime.removeAll { bots.contains($0) }
        } else {
            for bot in bots where updated.alwaysAllowed.contains(bot) && !updated.askNextTime.contains(bot) {
                updated.askNextTime.append(bot)
            }
        }
        self.savePermissions(updated)
        self.taskEpoch += 1
        self.allowedBots.removeAll()
        self.siteGrants.removeAll()
        self.evalSheet?.answer(.deny)
        self.evalResolve?(.deny)
        self.consentResolve?(.deny)
        let waiting = self.queue
        self.queue.removeAll()
        for command in waiting {
            self.deliver(.failure("stopped", "the person stopped the agent"), for: command)
        }
        self.endPersonControl(state: "stopped")
        self.giveBack = nil
        self.removeBar()
        self.removeCover()
        if self.offscreenActive {
            // A page the person is looking at stays, as their own browser now; the rest close.
            self.closeAgentPages(keepWatched: true)
        }
        self.lastCommandEndedAt = nil
        self.updateKeepAwake()
        self.updatePresence()
    }

    // MARK: Answers from outside the sheets (debug remotes)

    /// Answers the permission sheet as its buttons do; false when none is up.
    @discardableResult
    public func answerConsent(_ answer: RelayAgentConsentAnswer) -> Bool {
        if let resolve = self.consentResolve {
            resolve(answer)
            return true
        }
        guard let sheet = self.consentSheet else {
            return false
        }
        sheet.answer(answer)
        return true
    }

    /// Answers the code sheet as its buttons do; false when none is up.
    @discardableResult
    public func answerEval(_ answer: RelayAgentEvalAnswer) -> Bool {
        if let sheet = self.evalSheet {
            sheet.answer(answer)
            return true
        }
        // The card (offscreen): as Review then the answer, or Don't Allow.
        if let resolve = self.evalResolve {
            resolve(answer)
            return true
        }
        return false
    }

    /// The session's state (the DEBUG remotes' `state`).
    public func debugState() -> [String: Any] {
        var state: [String: Any] = [
            "allowedBots": Array(self.allowedBots),
            "alwaysAllowedBots": self.permissions.alwaysAllowed,
            "trustedBots": self.allowedBots.filter { self.isTrusted($0) }.sorted(),
            "evalAllowedSites": self.evalAllowedSites ?? [],
            "askNextTime": self.permissions.askNextTime,
            "running": self.runningCommand != nil,
            "runningAction": self.runningCommand?.action ?? "",
            "queued": self.queue.count,
            "consentVisible": self.consentSheet != nil || self.consentResolve != nil,
            "evalPromptVisible": self.evalSheet != nil || self.evalResolve != nil,
            "siteGrants": self.siteGrants.mapValues { Array($0).sorted() },
            "evalLog": self.evalLog,
            "handedOver": self.handOver != nil,
            "handOverId": self.handOver?.id ?? "",
            "takenOver": self.takenOverSince != nil,
            "coverVisible": self.cover?.superview != nil,
            "browserOpen": self.browser != nil,
            "deviceId": self.store.deviceId,
            "pending": self.store.pending.mapValues { $0.phase.rawValue },
            "personWaits": self.store.personWaits.mapValues { $0.kind },
            "cancelled": Array(self.cancelledIds),
            "events": self.debugEvents,
            "appActive": AgentPage.isAppActive(),
            "bar": self.bar.map { $0.debugText } ?? ""
        ]
        if let webView = self.browser?.agentPageWebView {
            state["url"] = webView.url?.absoluteString ?? ""
            state["title"] = webView.title ?? ""
        }
        if let sheet = self.consentSheet {
            state["consentPrompt"] = sheet.debugText
        } else if let card = self.consentCard {
            state["consentPrompt"] = card.debugText
        }
        if let sheet = self.evalSheet {
            state["evalPrompt"] = sheet.debugText
        } else if let card = self.evalCard {
            state["evalPrompt"] = card.debugText
        }
        state.merge(self.offscreenDebugState()) { _, new in new }
        return state
    }
}

// MARK: Offscreen (docs/relay-agent-offscreen.md)

extension AgentBrowserSession {
    /// The card's version of the permission prompt's detail: short, and it says where the agent works.
    public static let consentCardDetail = "It works in the background in its own page; tap its chip to watch or take over. Its page reads leave out what you type into password fields."

    /// Offscreen is on and the host supports it.
    var offscreenActive: Bool {
        return self.offscreenEnabled && self.offscreenScreens != nil && self.presenceHost != nil
    }

    /// The page a command works on (offscreen): the agent's page while it is alive, else the bot's own app when the
    /// person has it on top; never the person's own browser.
    fileprivate func currentPage(for command: AgentBrowserCommand) -> AgentPageHost? {
        guard self.offscreenActive else {
            return self.screens?.topPage() ?? self.browser
        }
        if let browser = self.browser {
            return browser
        }
        if let top = self.screens?.topPage(), let app = top.agentPageApp, app.botUserId == command.botUserId {
            return top
        }
        return nil
    }

    /// The agent's page is alive: on the stage, watched, or on its way back to the stage (an unwatch's animation).
    func isAgentPageAlive(_ page: AgentPageHost) -> Bool {
        if page.agentPageApp != nil {
            return self.screens?.isShown(page) ?? false
        }
        guard let offscreen = self.offscreenScreens else {
            return false
        }
        return self.stage.contains(page.agentPageContainerView) || offscreen.isWatched(page) || offscreen.isInTransit(page)
    }

    /// A command that comes while the agent's page moves back to the stage waits for it (at most 2 s), so it acts on
    /// the page in its place rather than on one between two windows.
    func waitForAgentPageInTransit() async {
        guard self.offscreenActive, let offscreen = self.offscreenScreens else {
            return
        }
        for _ in 0 ..< 40 {
            guard let page = self.browser, offscreen.isInTransit(page) else {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The agent's page went away (the person closed it, the host let it go): forget it.
    func dropClosedAgentPage() {
        guard self.offscreenActive, let page = self.browser else {
            return
        }
        if !self.isAgentPageAlive(page) {
            self.debugEvents.append("offscreen: the agent's page is gone")
            self.browser = nil
            self.removeBar()
            self.removeCover()
            self.updatePresence()
        }
    }

    /// `agentWebView` offscreen: the agent's page (made on the stage when a command opens one), or the bot's app.
    fileprivate func offscreenWebView(open: Bool, url: URL?) async -> WKWebView? {
        if !self.stage.pages.isEmpty, let container = self.screens?.windowContainerView {
            // Still at the back (a new root goes in at index 0).
            self.stage.install(in: container)
        }
        await self.waitForAgentPageInTransit()
        self.dropClosedAgentPage()
        let command = self.runningCommand
        if let command, let page = self.currentPage(for: command), !(url != nil && page.agentPageApp != nil) {
            if page !== self.browser {
                self.removeBar()
                self.removeCover()
            }
            self.browser = page
            self.showBar(on: page)
            if let webView = page.agentPageWebView {
                self.updateCover()
                self.updatePresence()
                return webView
            }
        }
        guard open, let offscreen = self.offscreenScreens, let container = self.screens?.windowContainerView else {
            return nil
        }
        self.stage.install(in: container)
        let start = url ?? offscreen.personBrowserURL ?? URL(string: "https://duckduckgo.com/")!
        guard let page = offscreen.makeOffscreenBrowser(url: start, stage: self.stage) else {
            return nil
        }
        self.debugEvents.append("offscreen: opened the agent's page on the stage (\(start.host ?? ""))")
        self.browser = page
        for _ in 0 ..< 60 {
            if let webView = page.agentPageWebView {
                // A tap on the status bar scrolls what the person sees, never the staged page.
                webView.scrollView.scrollsToTop = false
                self.showBar(on: page)
                self.updateCover()
                self.updatePresence()
                return webView
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return page.agentPageWebView
    }

    /// Closes the agent's pages: the one commands act on and the openers under it (an app the bot drives is the
    /// person's and stays). They are forgotten first, so a page's own close event (`agentPageClosed`) finds nothing to
    /// bring back. `keepWatched`: a page the person is looking at stays as their own browser (Stop).
    func closeAgentPages(keepWatched: Bool) {
        var pages: [AgentPageHost] = self.pageStack.compactMap { $0.page }
        self.pageStack.removeAll()
        if let browser = self.browser, browser.agentPageApp == nil {
            pages.append(browser)
            self.browser = nil
            self.removeBar()
            self.removeCover()
            self.removeRequestCard()
        }
        guard let offscreen = self.offscreenScreens else {
            return
        }
        for page in pages.reversed() where page.agentPageApp == nil {
            if keepWatched, offscreen.isWatched(page) {
                offscreen.releaseAgentPage(page)
                page.agentPageWebView?.scrollView.scrollsToTop = true
                self.debugEvents.append("offscreen: the watched page stays as the person's browser")
            } else {
                offscreen.closeAgentPage(page, stage: self.stage)
            }
        }
        if !pages.isEmpty {
            self.debugEvents.append("offscreen: closed the agent's pages (\(pages.count))")
        }
    }

    /// The account is no longer the one on screen (another account is active), or the session stops: its agent pages
    /// close, its questions are answered no, the person's time with a page ends, the chip goes and the phone may sleep.
    /// Saved permissions stay as they are (this is not Stop).
    public func suspendOffscreen(reason: String) {
        self.suspended = true
        self.taskEpoch += 1
        self.allowedBots.removeAll()
        self.siteGrants.removeAll()
        self.consentResolve?(.deny)
        self.evalResolve?(.deny)
        self.consentSheet?.answer(.deny)
        self.evalSheet?.answer(.deny)
        if self.handOver != nil || self.takenOverSince != nil {
            self.endPersonControl(state: "browser_closed")
        }
        self.closeAgentPages(keepWatched: false)
        self.lastCommandEndedAt = nil
        self.updateKeepAwake()
        if let presence = self.presence {
            presence.chipVisible = false
            self.presenceHost?.hidePresence(presence)
        }
        self.debugEvents.append("offscreen: suspended (\(reason))")
    }

    /// The account is on screen again: its commands are claimed again.
    public func resumeOffscreen() {
        guard self.suspended else {
            return
        }
        self.suspended = false
        self.debugEvents.append("offscreen: resumed")
    }

    /// A page the person watches and types on is theirs for that moment: the bot's input there is refused
    /// (`person_typing`) rather than mixed into what they type.
    fileprivate func refuseWhilePersonTypes(_ command: AgentBrowserCommand) async -> AgentBrowserResult? {
        guard self.offscreenActive, AgentBrowserSession.inputActions.contains(command.action), let page = self.browser, page.agentPageApp == nil, self.offscreenScreens?.isWatched(page) == true, let webView = page.agentPageWebView else {
            return nil
        }
        guard await AgentPage(webView: webView).personIsTyping() else {
            return nil
        }
        self.debugEvents.append("offscreen: refused \(command.action): the person is typing on the watched page")
        var result = AgentBrowserResult.failure("person_typing", "the person is typing on this page (they are watching it); your \(command.action) was not done so it does not mix with what they type. Wait a little and try again, or ask them in the chat.")
        result.url = webView.url?.absoluteString
        result.title = webView.title
        return result
    }

    /// The person has `page` now: what the host refuses on an agent's page (the share sheet, passkeys, payments, the
    /// clipboard) is theirs to use until the bot has it back (`endPersonControl`).
    fileprivate func givePersonThePage(_ page: AgentPageHost) {
        guard self.offscreenActive, page.agentPageApp == nil, self.personControlPage !== page else {
            return
        }
        if let previous = self.personControlPage {
            self.offscreenScreens?.setPersonHasPage(previous, false)
        }
        self.personControlPage = page
        self.offscreenScreens?.setPersonHasPage(page, true)
    }

    /// Actions that would type into a field the person may be typing in. Not `click`: a tap never mixes text, and
    /// refusing it left the bot stuck on a page the person had just used.
    static let inputActions: Set<String> = ["type", "press", "select", "set_checked"]

    /// The person gave the page back or put it away: their last typing there no longer refuses the bot's.
    fileprivate func resetPersonInput() {
        guard let webView = self.browser?.agentPageWebView else {
            return
        }
        let page = AgentPage(webView: webView)
        Task { @MainActor in
            await page.resetPersonInput()
        }
    }

    /// Whether a command's result ends the person's task with the agent: the phone may sleep at once rather than after
    /// the gap. A step that failed on the page (a stale index, a field that took no text) does not: the bot's next
    /// command follows within seconds.
    static func endsTask(action: String, result: AgentBrowserResult) -> Bool {
        if action == "close" || action == "hand_over" {
            return true
        }
        let ending: Set<String> = ["denied", "stopped", "page_frozen", "page_crashed", "no_browser", "timeout", "cancelled", "not_allowed", "unavailable", "person_in_control", "app_restarted"]
        return ending.contains(result.error ?? "")
    }

    /// The host's notes about the page since the last command (`takeDialogs`) go into the result: as `dialogs`, and a
    /// note with a code (`[file_input_blocked]`, `[page_crashed]`) fails the result with that code.
    static func applyPageNotes(_ lines: [String], to result: inout AgentBrowserResult) {
        var codes: [String] = []
        let clean = lines.map { line -> String in
            guard line.hasPrefix("["), let end = line.firstIndex(of: "]") else {
                return line
            }
            let code = String(line[line.index(after: line.startIndex) ..< end])
            if !code.isEmpty, code.allSatisfy({ $0.isLetter || $0 == "_" }) {
                codes.append(code)
                return String(line[line.index(after: end)...]).trimmingCharacters(in: .whitespaces)
            }
            return line
        }
        result.extra["dialogs"] = clean
        result.outcome += " While nobody watched, the page raised (answered on the phone): " + clean.joined(separator: "; ") + "."
        guard !codes.isEmpty else {
            return
        }
        result.extra["blocked"] = codes
        if codes.contains("page_crashed") {
            result.ok = false
            result.error = "page_crashed"
            result.outcome = "The page crashed (its web content process ended) and was reloaded, or left blank if it kept crashing; what you did may be lost. Take a snapshot before going on. " + result.outcome
        } else if codes.contains("file_input_blocked") {
            result.ok = false
            result.error = "file_input_blocked"
            result.outcome = "The page opened a file picker; it was not shown because nobody watches this page and only the person may choose their files. Hand the page over (hand_over with a message saying which file to choose) instead. " + result.outcome
        }
    }

    // MARK: Watching

    /// The page is one of the agent's (the one commands act on, or an opener under a popup), not an app: what it
    /// loads is the bot's browsing, never the person's (an OAuth callback landing in the opener while the popup is in
    /// front included).
    public func isAgentPage(_ page: AgentPageHost) -> Bool {
        guard self.offscreenActive, page.agentPageApp == nil else {
            return false
        }
        return page === self.browser || self.pageStack.contains { $0.page === page }
    }

    /// The agent's page opened a window (a sign-in popup) on the stage: the agent's commands act on it until it closes,
    /// then on the opener again.
    public func agentPageOpened(_ page: AgentPageHost, opener: AgentPageHost) {
        guard self.browser === opener else {
            return
        }
        self.pageStack.append(WeakPage(page: opener))
        self.removeBar()
        self.removeCover()
        self.browser = page
        self.showBar(on: page)
        self.debugEvents.append("offscreen: the page opened a window; commands act on it")
        self.updatePresence()
    }

    /// A page of the agent's closed itself (a popup's `window.close()`, ✕ while watched): the opener is the agent's
    /// page again, if there is one.
    public func agentPageClosed(_ page: AgentPageHost) {
        self.pageStack.removeAll { $0.page == nil || $0.page === page }
        guard self.browser === page else {
            return
        }
        self.removeBar()
        self.removeCover()
        self.browser = self.pageStack.popLast()?.page
        if let opener = self.browser {
            self.showBar(on: opener)
            self.debugEvents.append("offscreen: the window closed; commands act on its opener")
        }
        self.updatePresence()
    }

    /// The host put the watched page back on the stage itself (it left the navigation some other way).
    public func agentPageWentOffscreen(_ page: AgentPageHost) {
        self.removeRequestCard()
        page.agentPageWebView?.scrollView.scrollsToTop = false
        self.updatePresence()
    }

    /// The agent's page's web view (offscreen or watched), for DEBUG tools.
    public var agentPageWebView: WKWebView? {
        guard let page = self.browser, page.agentPageApp == nil else {
            return nil
        }
        return page.agentPageWebView
    }

    /// Whether the person watches the agent's page now.
    public var isWatchingAgentPage: Bool {
        guard self.offscreenActive, let page = self.browser, page.agentPageApp == nil else {
            return false
        }
        return self.offscreenScreens?.isWatched(page) ?? false
    }

    /// The chip's tap: the same page, shown as the host's browser, with the bar (and the request card during a
    /// hand-over). The attention ends: the person opened it.
    @discardableResult
    public func watchAgentPage() -> Bool {
        guard self.offscreenActive, let page = self.browser, page.agentPageApp == nil, let offscreen = self.offscreenScreens else {
            return false
        }
        if offscreen.isWatched(page) {
            return true
        }
        guard offscreen.watch(page, stage: self.stage) else {
            return false
        }
        self.debugEvents.append("offscreen: the person watches the page")
        page.agentPageWebView?.scrollView.scrollsToTop = true
        self.bar?.showsMinimize = true
        self.stopAttention()
        if self.handOver != nil {
            self.showRequestCard()
        }
        self.updatePresence()
        return true
    }

    /// The page goes back offscreen (the bar's ⌄, the browser's minimize): the agent goes on.
    public func unwatchAgentPage() {
        guard self.offscreenActive, let page = self.browser, page.agentPageApp == nil, let offscreen = self.offscreenScreens, offscreen.isWatched(page) else {
            return
        }
        self.removeRequestCard()
        self.resetPersonInput()
        offscreen.unwatch(page, stage: self.stage)
        page.agentPageWebView?.scrollView.scrollsToTop = false
        self.debugEvents.append("offscreen: the page went back offscreen")
        self.updatePresence()
    }

    // MARK: The chip

    fileprivate func presenceOverlay() -> AgentPresenceOverlay {
        if let presence = self.presence {
            return presence
        }
        let overlay = AgentPresenceOverlay(frame: UIScreen.main.bounds)
        overlay.chip.onTap = { [weak self] in
            guard let self, let presence = self.presence else { return }
            if !presence.restorePutAwayCards() {
                self.watchAgentPage()
            }
        }
        overlay.chip.onMenu = { [weak self] action in
            guard let self else { return }
            switch action {
            case .watch:
                self.watchAgentPage()
            case .takeOver:
                self.watchAgentPage()
                self.takeOver()
            case .stop:
                self.stop(forget: false)
            case .stopAndForget:
                self.stop(forget: true)
            }
        }
        if let place = self.presenceHost?.chipPlace {
            overlay.setChipPlace(leading: place.leading, heightShare: place.heightShare)
        }
        overlay.onChipMoved = { [weak self] leading, share in
            self?.presenceHost?.chipPlace = (leading, share)
        }
        overlay.onCardsChanged = { [weak self] in
            self?.updatePresence()
        }
        self.presence = overlay
        return overlay
    }

    /// The chip, the cards and the overlay follow the session: shown while a bot has an offscreen page nobody
    /// watches, or a card waits.
    func updatePresence() {
        guard let host = self.presenceHost else {
            return
        }
        guard self.offscreenActive else {
            if let presence = self.presence {
                host.hidePresence(presence)
            }
            return
        }
        let page = self.browser.flatMap { $0.agentPageApp == nil ? $0 : nil }
        let watched = page.map { self.offscreenScreens?.isWatched($0) ?? false } ?? false
        // A question the person swiped away waits behind the chip, with or without a page (the first command's
        // permission comes before any page): the chip is how it comes back.
        let waitingQuestion = self.presence?.hasPutAwayCards ?? false
        let chipShown = (page != nil && !watched && self.activeBot != nil) || waitingQuestion
        let cards = self.consentCard != nil || self.evalCard != nil
        guard chipShown || cards || self.presence?.attentionShown == true else {
            if let presence = self.presence {
                presence.chipVisible = false
                host.hidePresence(presence)
            }
            return
        }
        let overlay = self.presenceOverlay()
        var state = AgentPresenceState(botName: self.activeBotName)
        state.site = page?.agentPageWebView?.url?.host ?? ""
        state.working = self.executing
        state.activity = self.executing ? self.presenceActivity : ""
        state.awake = self.keepAwake != nil
        state.attention = self.handOver != nil ? self.handOverMessage : nil
        state.personHasPage = self.takenOverSince != nil
        state.pendingQuestion = waitingQuestion
        if waitingQuestion, page == nil || watched {
            state.activity = "Waiting for your answer: tap to see the question"
        }
        overlay.chip.update(state)
        overlay.chip.forgettable = self.activeBot.map { self.permissions.alwaysAllowed.contains($0.botUserId) } ?? false
        overlay.chipVisible = chipShown
        host.showPresence(overlay)
    }

    /// The chip's picture of the page, after each command (a small `takeSnapshot`, ~30–50 ms).
    fileprivate func refreshThumbnail() {
        guard self.offscreenActive, let presence = self.presence, presence.chipVisible, let webView = self.browser?.agentPageWebView else {
            return
        }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        configuration.snapshotWidth = 90
        webView.takeSnapshot(with: configuration) { [weak presence] image, _ in
            presence?.chip.setThumbnail(image)
        }
    }

    // MARK: Cards

    fileprivate func askConsentOnCard(_ command: AgentBrowserCommand, detail: String) async -> RelayAgentConsentAnswer {
        let overlay = self.presenceOverlay()
        return await withCheckedContinuation { continuation in
            var card: AgentPromptCard?
            let resolve: (RelayAgentConsentAnswer) -> Void = { [weak self] answer in
                guard let self, let shown = card, !shown.isFinished else { return }
                shown.finish()
                if self.consentCard === shown {
                    self.consentCard = nil
                    self.consentResolve = nil
                }
                self.updatePresence()
                continuation.resume(returning: answer)
            }
            card = AgentPromptCard(kind: "consent", title: "\(command.botName) wants to use your browser", detail: detail, buttons: [
                AgentPromptCard.Button(title: "Don't Allow", identifier: "relay-agent-card-deny", action: { resolve(.deny) }),
                AgentPromptCard.Button(title: "Allow", identifier: "relay-agent-card-allow", primary: true, menu: [
                    (title: "Always Allow \(command.botName)", identifier: "relay-agent-card-allow-always", action: { resolve(.always) })
                ], action: { resolve(.allow) })
            ])
            self.consentCard = card
            self.consentResolve = resolve
            overlay.show(card!)
            self.updatePresence()
            // The bot stops waiting at its deadline.
            let wait = max(1.0, command.deadline.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                resolve(.deny)
            }
        }
    }

    /// The code question as a card: Don't Allow, or Review (the code sheet, on the person's tap: code is never
    /// approved unseen).
    fileprivate func askEvalOnCard(_ request: AgentEvalRequest, theme: AgentSheetTheme) async -> RelayAgentEvalAnswer {
        let overlay = self.presenceOverlay()
        let site = AgentEvalSites.displayOrigin(request.origin)
        return await withCheckedContinuation { continuation in
            var card: AgentPromptCard?
            var finished = false
            let resolve: (RelayAgentEvalAnswer) -> Void = { [weak self] answer in
                guard !finished else { return }
                finished = true
                card?.finish()
                if let self {
                    self.evalCard = nil
                    self.evalResolve = nil
                    self.evalSheet = nil
                    self.updatePresence()
                }
                continuation.resume(returning: answer)
            }
            card = AgentPromptCard(kind: "eval", title: "\(request.botName) wants to run code on \(site)", detail: "The bot says: \(request.purpose)", code: request.code, buttons: [
                AgentPromptCard.Button(title: "Don't Allow", identifier: "relay-agent-card-eval-deny", action: { resolve(.deny) }),
                AgentPromptCard.Button(title: "Review…", identifier: "relay-agent-card-eval-review", primary: true, action: { [weak self] in
                    guard let self, let presentation = self.presentation, self.evalSheet == nil else { return }
                    card?.finish()
                    self.evalCard = nil
                    let sheet = RelayAgentEvalSheet(theme: theme, botName: request.botName, origin: request.origin, purpose: request.purpose, code: request.code, world: request.world)
                    sheet.onAnswer = { answer in
                        resolve(answer)
                    }
                    self.evalSheet = sheet
                    presentation.presentSheet(sheet)
                    self.updatePresence()
                })
            ])
            self.evalCard = card
            self.evalResolve = resolve
            overlay.show(card!)
            self.updatePresence()
            let wait = max(1.0, request.deadline.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.evalSheet?.answer(.deny)
                resolve(.deny)
            }
        }
    }

    // MARK: Attention

    /// The bot needs the person and the page is offscreen: the chip glows, the screen's edges glow, one haptic, and a
    /// notification when Relay is in the background (now or later, once).
    fileprivate func startAttention() {
        guard !self.attentionPending else {
            return
        }
        self.attentionPending = true
        self.attentionNotified = false
        let overlay = self.presenceOverlay()
        self.updatePresence()
        overlay.attention(true)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        self.debugEvents.append("attention: \(self.activeBotName) needs the person (haptic)")
        // The glow is not forever: after this the chip still says "Needs you", quietly.
        let id = self.handOver?.id
        DispatchQueue.main.asyncAfter(deadline: .now() + self.attentionTimeout) { [weak self] in
            guard let self, self.handOver?.id == id else { return }
            self.debugEvents.append("attention: timed out")
            self.stopAttention()
        }
        if AgentBrowserSession.applicationState() == .background {
            self.notifyAttention()
        }
    }

    fileprivate func notifyAttention() {
        guard self.attentionPending, !self.attentionNotified, let host = self.presenceHost, let handOver = self.handOver else {
            return
        }
        self.attentionNotified = true
        host.notifyPerson(id: "relay-agent-\(handOver.id)", title: "\(self.activeBotName) needs you", body: self.handOverMessage ?? "Open Relay to finish something on the page.")
        self.debugEvents.append("attention: notification posted")
    }

    func stopAttention() {
        guard self.attentionPending else {
            return
        }
        self.attentionPending = false
        self.presence?.attention(false)
        if let handOver = self.handOver {
            self.presenceHost?.withdrawNotification(id: "relay-agent-\(handOver.id)")
        }
    }

    // MARK: The request card

    fileprivate func showRequestCard() {
        guard self.requestCard == nil, let handOver = self.handOver, let page = self.browser, let webView = page.agentPageWebView else {
            return
        }
        let container = page.agentPageContainerView
        let card = AgentRequestCard(botName: self.activeBotName, message: self.handOverMessage ?? "", site: webView.url?.host ?? "", canDecline: self.handOverCanDecline, avatar: nil)
        card.onDone = { [weak self] in
            self?.finishHandOver()
        }
        card.onCant = { [weak self] in
            self?.declineHandOver()
        }
        card.onStop = { [weak self] in
            self?.stop(forget: false)
        }
        card.onPlacementChanged = { [weak self, weak card, weak container, weak webView] in
            guard let card, let container, let webView else { return }
            UIView.animate(withDuration: 0.25) {
                card.layout(in: container, pageFrame: webView.convert(webView.bounds, to: container), bottomInset: 0.0)
            }
            _ = self
        }
        container.addSubview(card)
        card.layout(in: container, pageFrame: webView.convert(webView.bounds, to: container), bottomInset: 0.0)
        // Again once the page's screen has finished appearing (a push moves the web view under it).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak card] in
            card?.onPlacementChanged?()
        }
        self.requestCard = card
        // The bar's hand-over form would say the same: the card has the actions.
        self.bar?.isHidden = true
        let bot = handOver.bot
        Task { @MainActor [weak self, weak card] in
            guard let image = await self?.presenceHost?.botAvatar(botUserId: bot) else { return }
            card?.setAvatar(image)
        }
        self.pointAtHandOverElement()
    }

    fileprivate func removeRequestCard() {
        self.requestCard?.removeFromSuperview()
        self.requestCard = nil
        self.bar?.isHidden = false
    }

    /// Rings the element the bot pointed at (its index from the last observation) and brings it into view.
    fileprivate func pointAtHandOverElement() {
        guard let index = self.handOverIndex, let webView = self.browser?.agentPageWebView else {
            return
        }
        let page = AgentPage(webView: webView)
        Task { @MainActor [weak self] in
            await page.scrollIntoView(index)
            await page.highlight(index)
            // The card goes to the other half from the element, so it never covers what the person must use.
            if let span = await page.elementSpan(index), let card = self?.requestCard {
                card.place(atBottom: (span.top + span.bottom) / 2.0 < 0.5)
            }
        }
    }

    /// I can't, on the request card: the hand-over ends (`declined`; `done` on a plugin before 0.8.2) and the bot's
    /// next result says so.
    @discardableResult
    public func declineHandOver() -> Bool {
        guard let handOver = self.handOver else {
            return false
        }
        let seconds = Int(Date().timeIntervalSince(handOver.since).rounded())
        self.endPersonControl(state: "declined")
        self.resetPersonInput()
        self.giveBack = (note: "The person had the page for \(seconds)s and tapped I can't: they could not do what you asked. Ask them in the chat what went wrong; do not retry the same thing.", seconds: seconds)
        self.bar?.showDriving()
        self.updateCover()
        self.runNext()
        return true
    }

    /// The request card's text (DEBUG).
    public var requestCardText: String? {
        return self.requestCard?.debugText
    }

    // MARK: Keep awake

    /// Holds the phone awake while the agent works: a command claimed, queued or running, or the last one ended
    /// less than `keepAwakeGap` ago; never while the person has the page, in the background, or after the task ended.
    func updateKeepAwake() {
        let active = AgentBrowserSession.applicationState() != .background
        let recent = self.lastCommandEndedAt.map { Date().timeIntervalSince($0) < self.keepAwakeGap } ?? false
        // The whole run: a command acting on the page, and the model's thinking between commands (the gap). A
        // command waiting for the permission does not start it: a bot the person has not allowed never keeps the
        // screen on.
        // A command still running after Stop does not count: Stop ends the task at once.
        let working = (self.executing && self.executingEpoch == self.taskEpoch) || recent
        let personHas = self.handOver != nil || self.takenOverSince != nil
        // Also in Low Power Mode: the owner's explicit wish (a lock mid-task loses the task), bounded by the gap.
        let wanted = working && active && !personHas
        if wanted, self.keepAwake == nil {
            self.keepAwake = AgentKeepAwake.shared.acquire("agent \(self.activeBotName)")
            self.awakeLog.append("\(AgentBrowserSession.clock()) awake: held")
        } else if !wanted, let token = self.keepAwake {
            token.release()
            self.keepAwake = nil
            self.awakeLog.append("\(AgentBrowserSession.clock()) awake: released (\(!active ? "background" : personHas ? "the person has the page" : "idle"))")
        }
        if self.awakeLog.count > 30 {
            self.awakeLog.removeFirst(self.awakeLog.count - 30)
        }
        self.keepAwakeTimer?.invalidate()
        self.keepAwakeTimer = nil
        if wanted, self.runningCommand == nil, self.queue.isEmpty, let ended = self.lastCommandEndedAt {
            let left = max(0.5, self.keepAwakeGap - Date().timeIntervalSince(ended) + 0.1)
            self.keepAwakeTimer = Foundation.Timer.scheduledTimer(withTimeInterval: left, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateKeepAwake()
                    self?.updatePresence()
                }
            }
        }
    }

    fileprivate static func clock() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }

    /// An agent page nobody drove for `idlePageClose` closes (unless the person has it or watches it).
    fileprivate func scheduleIdleClose() {
        self.idleCloseTimer?.invalidate()
        guard self.offscreenActive, self.browser != nil else {
            return
        }
        self.idleCloseTimer = Foundation.Timer.scheduledTimer(withTimeInterval: self.idlePageClose, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.runningCommand == nil, self.queue.isEmpty, self.handOver == nil, self.takenOverSince == nil, self.consentCard == nil, self.evalCard == nil, !self.isWatchingAgentPage, let page = self.browser, page.agentPageApp == nil else {
                    return
                }
                self.debugEvents.append("offscreen: closed the agent's page after \(Int(self.idlePageClose))s without commands")
                self.agentCloseBrowser()
            }
        }
    }

    // MARK: Background

    fileprivate func observeLifecycle() {
        guard self.lifecycleObservers.isEmpty else {
            return
        }
        let center = NotificationCenter.default
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.beginBackgroundTaskIfWorking()
            }
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasWorking = self.executing || self.keepAwake != nil
                self.beginBackgroundTaskIfWorking()
                self.updateKeepAwake()
                self.notifyAttention()
                if wasWorking, !self.attentionPending, let host = self.presenceHost, self.offscreenActive {
                    // iOS suspends Relay and the page within seconds: say so once, rather than let the task die quietly.
                    host.notifyPerson(id: "relay-agent-paused", title: "\(self.activeBotName) paused", body: "Relay is in the background, so the task on \(self.browser?.agentPageWebView?.url?.host ?? "the page") is paused. Open Relay to let it continue.")
                    self.debugEvents.append("background: paused notification posted")
                }
                self.awakeLog.append("\(AgentBrowserSession.clock()) background (running: \(self.runningCommand?.action ?? "none"), queued: \(self.queue.count))")
            }
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.awakeLog.append("\(AgentBrowserSession.clock()) active")
                self.presenceHost?.withdrawNotification(id: "relay-agent-paused")
                // Another writer of isIdleTimerDisabled (Telegram's share sheet, imports) may have reset it.
                AgentKeepAwake.shared.reassert()
                self.updateKeepAwake()
                self.runNext()
                self.endBackgroundTaskIfIdle()
            }
        })
    }

    /// Relay leaves the foreground mid-command: a background task lets the command finish and its result go out.
    fileprivate func beginBackgroundTaskIfWorking() {
        guard self.backgroundTask == .invalid, self.runningCommand != nil || self.deliveriesInFlight > 0 else {
            return
        }
        self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Relay agent command") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.awakeLog.append("\(AgentBrowserSession.clock()) background task expired (running: \(self.runningCommand?.action ?? "none"))")
                self.endBackgroundTask()
            }
        }
        self.awakeLog.append("\(AgentBrowserSession.clock()) background task began (running: \(self.runningCommand?.action ?? "none"))")
    }

    func endBackgroundTaskIfIdle() {
        guard self.backgroundTask != .invalid, self.runningCommand == nil, self.deliveriesInFlight == 0 else {
            return
        }
        self.awakeLog.append("\(AgentBrowserSession.clock()) background task ended: command done and delivered")
        self.endBackgroundTask()
    }

    fileprivate func endBackgroundTask() {
        guard self.backgroundTask != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(self.backgroundTask)
        self.backgroundTask = .invalid
    }

    // MARK: DEBUG

    fileprivate func offscreenDebugState() -> [String: Any] {
        var state: [String: Any] = [
            "offscreen": self.offscreenActive,
            "keepAwake": AgentKeepAwake.shared.debugState.merging(["session": self.keepAwake != nil, "gap": self.keepAwakeGap, "log": self.awakeLog]) { _, new in new },
            "attention": self.attentionPending,
            "attentionNotified": self.attentionNotified,
            "backgroundTask": self.backgroundTask != .invalid,
            "suspended": self.suspended,
            "stagedPageFocus": "refused by the host's web view while staged"
        ]
        if let page = self.browser, page.agentPageApp == nil, self.offscreenActive {
            state["stage"] = (self.offscreenScreens?.isWatched(page) ?? false) ? "watched" : (self.stage.contains(page.agentPageContainerView) ? "offscreen" : ((self.offscreenScreens?.isInTransit(page) ?? false) ? "in_transit" : "gone"))
            state["openers"] = self.pageStack.compactMap { $0.page }.count
        } else {
            state["stage"] = self.browser == nil ? "none" : "app"
        }
        state["stagePages"] = self.stage.pages.count
        if let presence = self.presence {
            state["presence"] = presence.debugText
            state["chipVisible"] = presence.chipVisible && presence.superview != nil
        }
        if let message = self.handOverMessage {
            state["handOverMessage"] = message
        }
        if let card = self.requestCard {
            state["requestCard"] = card.debugText
        }
        return state
    }
}

extension AgentBrowserCommand {
    /// The bot's display name, else its username.
    var botName: String {
        return self.botDisplayName.isEmpty ? self.botUsername : self.botDisplayName
    }
}
