import Foundation
import RelayBrowserKit
import RelayCloudHandoff
import UIKit
import WebKit
import RelayAgentBrowser
import RelayAppsCore

/// Relay Agent Browser (`docs/relay-agent-browser.md`): a bot's commands from the `org.relaychat.browser` plugin,
/// run in the host's browser after the person allows that bot, with a bar on the page that says who is driving and
/// lets the person take the page over or stop the agent. While a command runs, a cover over the page keeps the
/// person's touches from racing it. JavaScript a bot wrote (`eval`) also needs the person's answer in a sheet, for
/// each run or for the site until the browser closes.
///
/// **Tasks** (docs/relay-agent-tasks.md): every command belongs to a task, its bot's user id and the task id it
/// carries ("" for the bot's default task). Each task has its own queue, run one command at a time, its own page stack
/// on the stage, its own executor and everything the person's control of a page touches (`AgentTask`); tasks run
/// concurrently. Offscreen off, every command goes to one account task (the visible browser is the only page), as
/// before tasks. The session keeps what is per account: claims, permissions per bot, the prompts, the chip and the
/// list, the cap of live pages and eviction.
///
/// The page may also be a bot app (`relayapp://<id>`): a bot needs no permission on its own app, and its `eval` runs
/// there without a sheet; app commands (`app_open`, `app_report`) run without one too. Bot apps live in RelayAppsCore.
///
/// Contract v2 (plugin 0.4.0): a command runs only after this device claimed it (the ack), its result is posted
/// again until the deadline, the phase of every claimed command is saved so a relaunch can say what was lost
/// (`app_restarted`), and while the person has a task's page (a hand-over or Take over) that task's commands are
/// refused at once (`person_in_control`). A hand-over does not hold the bot's command: its end (Done, Give back after a
/// refusal, Stop, a closed browser, a relaunch) is posted to the plugin, which tells the bot.
///
/// Telegram-free: the host (Relay's `RelayAgentBrowserCoordinator` in RelayAgentSessionRelay, or the Relay Lab)
/// gives it the plugin session, its screens, how to present a sheet and where the permissions are kept
/// (`AgentSessionHost.swift`), and keeps it alive.
@MainActor
public final class AgentBrowserSession: AgentBrowserHost {
    public let account: RelayAppsAccountKey
    /// The account's bot apps.
    public let apps: RelayAppsManager
    let plugin: AgentPluginSession
    weak var screens: AgentSessionScreens?
    weak var presentation: AgentSessionPresenting?
    private weak var permissionsStore: AgentPermissionsStore?
    private var subscription: AgentPluginSubscription?
    public let store: RelayAgentBrowserStore

    // MARK: Tasks

    /// The live tasks, by key (a record exists while it has a page or a command, or the person has its page).
    var tasks: [AgentTaskKey: AgentTask] = [:]
    /// The order the tasks were made in (the list's rows, the DEBUG state).
    var taskOrder: [AgentTaskKey] = []
    /// The one session-wide epoch counter: a task records the value it runs under, and Stop or a close moves it.
    var epochCounter = 0
    let pageLocks = AgentPageLocks()
    /// Tasks whose pages were evicted to make room, with their last address (10 minutes): their next command hears
    /// `task_closed: evicted` and `last_url`.
    var evicted: [AgentTaskKey: (url: String, at: Date)] = [:]
    /// When each bot last lost a page to eviction: its permission outlives the eviction for the idle close window.
    var botEvictedAt: [String: Date] = [:]
    /// The bots that had a task in this session (Stop all and its "forget" act on them even after their pages
    /// closed, as Stop did on the last active bot before tasks).
    var knownBots = Set<String>()
    /// Notes for a task's next result (a window refused because its stack is full).
    var taskNotes: [AgentTaskKey: [String]] = [:]
    /// The cloud browser hand-off (AgentBrowserSessionCloud.swift), once the host set it up.
    var cloud: AgentSessionCloud?
    /// Hand-over waits whose end waits for a cloud-first return (still in the store until it is sent).
    var endingWaits = Set<String>()

    // MARK: Per account

    /// Commands the plugin says are over (answered elsewhere, expired, cancelled before they ran).
    var resolvedIds = Set<String>()
    /// Commands this device has seen (a WebSocket replay after a reconnect may deliver one again).
    private var seenIds: [String] = []
    /// Claimed commands the bot cancelled.
    var cancelledIds = Set<String>()
    /// Bots the person allowed, for as long as any page they drive stays open (or a command of theirs is between its
    /// Allow and its page).
    var allowedBots = Set<String>() {
        didSet {
            // The cloud mirrors this permission (docs/relay-cloud-wire.md, "Allowed bots").
            self.cloudAllowedBotsChanged()
        }
    }
    /// Bots the person stopped (one of their tasks) while their other tasks go on: any new page asks again, even for an
    /// always-allowed bot, and their code is not trusted, until the person allows them again.
    var stopMarked = Set<String>() {
        didSet {
            self.cloudAllowedBotsChanged()
        }
    }
    /// Bots allowed on this device for good (Always Allow), from the host's store.
    var permissions = RelayAgentBrowserPermissions() {
        didSet {
            self.cloudAllowedBotsChanged()
        }
    }
    private var permissionsLoaded = false
    private var permissionsWaiters: [CheckedContinuation<Void, Never>] = []
    /// Origins where a bot may run its code without asking again (Allow on This Site), by bot user id. They end
    /// with the bot's browser permission: Stop, closing its last page, `close`.
    var siteGrants: [String: Set<String>] = [:]
    /// This session's evals, newest last (DEBUG state).
    private var evalLog: [[String: Any]] = []
    /// The server's `EvalAllowedSites`, as the latest eval command carried them (nil before any eval).
    var evalAllowedSites: [String]?
    /// The permission questions, one per bot, each with the commands waiting on it.
    var consentPrompts: [String: ConsentPrompt] = [:]
    /// The code questions, one shown at a time (the first), the others waiting.
    var evalPrompts: [EvalPrompt] = []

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
    weak var offscreenScreens: AgentOffscreenScreens?
    weak var presenceHost: AgentPresenceHosting?
    var presence: AgentPresenceOverlay?
    /// The glow and the edge glow stop after this; the chip keeps saying the bot needs the person.
    public var attentionTimeout: TimeInterval = 600.0
    /// A pause between commands longer than this ends the task: the phone may sleep again (DEBUG `keep-awake-gap`).
    public var keepAwakeGap: TimeInterval = 180.0
    /// How long after the last command the stage is parked (PERF-002).
    public var stageParkDelay: TimeInterval = 2.0
    var stageParkWork: DispatchWorkItem?
    /// The longest a command waits for its parked page to wake (`wakeStagedPage`).
    public var stageWakeCap: TimeInterval = 0.5
    /// The last waits for a parked page to wake (debug state `stageWakes`).
    var stageWakes: [[String: Any]] = []
    /// When a command last unparked the stage.
    var stageUnparkedAt: Date?
    /// An agent page nobody drove for this long is closed (the chip goes).
    public var idlePageClose: TimeInterval = 300.0
    /// Another account is on screen (`suspendOffscreen`): commands are not claimed, so the bot hears
    /// client_unavailable at once; the account's return (`resumeOffscreen`) ends it.
    var suspended = false
    public var isSuspended: Bool {
        return self.suspended
    }
    /// The commands running when Relay left the foreground finish and report under this.
    var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    var deliveriesInFlight = 0
    var lifecycleObservers: [NSObjectProtocol] = []
    /// Keep-awake and background events, for the DEBUG state.
    var awakeLog: [String] = []
    /// The task list is open (the chip's tap with two tasks or more; the bottom bar's ⧉ checks that it showed).
    public internal(set) var listShown = false

    // MARK: The cap (docs/relay-agent-tasks.md, "The cap and eviction")

    /// N: the live task pages per account (measured, docs/relay-agent-tasks.md "Measurements").
    public static let maxLivePages = 3
    /// DEBUG override of N (`do=max-pages n=`).
    public var maxLivePagesOverride: Int?
    /// A task idle at least this long (since its last command ended) may be evicted (DEBUG `do=evict-after s=`).
    public var evictableAfter: TimeInterval = 90.0
    /// How long a bot needing a page waits for the running command of a page over another bot's share.
    public var overShareWait: TimeInterval = 5.0
    /// A person-held task nobody watched for this long ends as if the person closed it.
    public var personHeldLimit: TimeInterval = 1800.0
    /// After a memory warning, N is one lower until then.
    var memoryWarningUntil: Date?

    /// Every command's start and end per task, newest last (DEBUG state `commandLog`: the real-model scenario reads
    /// the tasks' overlap and cross-talk from it).
    var commandLog: [[String: Any]] = []
    /// The island's last shown state (islandActiveChanged).
    var lastIslandActive: Bool?
    var stripRefreshTask: Task<Void, Never>?
    /// The Live Activity (docs/relay-live-activity.md): the tasks whose pages went to the cloud at the last hide, and
    /// when Relay was hidden (the paused tasks' timers stop there). Both cleared when Relay is active again.
    var activityMoving: Set<AgentTaskKey> = []
    var activityHiddenAt: Date?

    func logCommand(_ task: AgentTask, _ command: AgentBrowserCommand, _ phase: String, _ result: AgentBrowserResult? = nil) {
        var entry: [String: Any] = ["t": Int(Date().timeIntervalSince1970 * 1000), "task": task.key.id, "id": String(command.id.prefix(12)), "action": command.action, "phase": phase]
        if phase == "start" {
            // The conversation's language the plugin sent (0.26.0), and whether the command asks to confirm a step.
            entry["lang"] = command.string("lang") ?? ""
            if command.jsonArgs["confirm"] != nil {
                entry["confirm"] = true
            }
        }
        if let result {
            entry["ok"] = result.ok
            entry["error"] = result.error ?? ""
            entry["url"] = result.url ?? ""
        }
        self.commandLog.append(entry)
        if self.commandLog.count > 300 {
            self.commandLog.removeFirst(self.commandLog.count - 300)
        }
    }

    /// Recent claim, delivery and hand-over troubles and relaunch reports (DEBUG state).
    var debugEvents: [String] = [] {
        didSet {
            if self.debugEvents.count > 60 {
                self.debugEvents.removeFirst(self.debugEvents.count - 60)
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

    // MARK: Task records

    /// The task a command goes to (docs/relay-agent-tasks.md, "Which task a command goes to"): its bot and task id
    /// offscreen; the one account task while offscreen is off.
    func taskKey(for command: AgentBrowserCommand) -> AgentTaskKey {
        guard self.offscreenActive else {
            return .account
        }
        return AgentTaskKey(bot: command.botUserId, task: command.task)
    }

    /// The command's task, made when it has no record.
    func task(for command: AgentBrowserCommand) -> AgentTask {
        let key = self.taskKey(for: command)
        if let task = self.tasks[key] {
            task.bot = command
            task.channelId = command.channelId
            if let title = command.taskTitle, title != task.title {
                task.title = title
                // A later job in the same task (the bot reuses its task for the next request): the dock names it, not
                // the first one (QA chat #5: «Ноутбук в DNS» stayed while the island said «Запись на приём»).
                task.bar?.update(subtitle: self.dockSubtitle(task))
            }
            return task
        }
        let task = AgentTask(key: key, command: command, epoch: self.epochCounter)
        task.session = self
        if !command.botUserId.isEmpty {
            self.knownBots.insert(command.botUserId)
        }
        self.tasks[key] = task
        self.taskOrder.append(key)
        return task
    }

    /// The bot's default task (tests and the session-level host callbacks).
    func ensureTask(bot: String, task id: String = "", name: String = "Agent") -> AgentTask {
        let command = AgentBrowserCommand(id: "local-\(UUID().uuidString.prefix(8))", action: "open", args: [:], botUserId: bot, botUsername: name, botDisplayName: name, channelId: "", deadline: .distantFuture, contractVersion: 2, evalAllowedSites: [], task: id)
        return self.task(for: command)
    }

    /// The tasks, oldest first.
    var orderedTasks: [AgentTask] {
        return self.taskOrder.compactMap { self.tasks[$0] }
    }

    public func taskKeys() -> [String] {
        return self.orderedTasks.map { $0.key.id }
    }

    /// The task with this key (`<bot>/<task>`), else nil.
    func task(id: String?) -> AgentTask? {
        guard let id, !id.isEmpty else {
            return nil
        }
        if let key = AgentTaskKey(id: id), let task = self.tasks[key] {
            return task
        }
        // A bare task id when one bot has it.
        let matches = self.orderedTasks.filter { $0.key.task == id }
        return matches.count == 1 ? matches.first : nil
    }

    /// The task the person's controls act on when none is named: the watched one, else the front one of the chip,
    /// else the only one.
    func focusTask() -> AgentTask? {
        if let watched = self.watchedTask() {
            return watched
        }
        return self.frontTask() ?? self.orderedTasks.last
    }

    /// Forgets a task with nothing left: no page, no command, the person does not have its page.
    func dropTaskIfDone(_ task: AgentTask) {
        // Paths that empty a queue without a command ending (cancel, Stop, a resolved command, close all) come here.
        self.updateStageParking()
        guard self.tasks[task.key] === task, task.browser == nil, task.pages.isEmpty, task.queue.isEmpty, task.runningCommand == nil, !task.personHas, !self.hasPrompt(of: task) else {
            return
        }
        task.invalidateTimers()
        task.keepAwake?.release()
        task.keepAwake = nil
        task.urlObservation = nil
        self.tasks[task.key] = nil
        self.taskOrder.removeAll { $0 == task.key }
    }

    /// Whether the bot has a live page in another task (its permission lasts while it does).
    func botHasLivePage(_ bot: String, except: AgentTask? = nil) -> Bool {
        // A page of the bot in the cloud counts too (docs/relay-cloud-handoff.md, finding 6).
        return self.tasks.values.contains { $0 !== except && $0.bot.botUserId == bot && $0.browser != nil } || self.cloudHasRemoteTask(bot: bot)
    }

    /// The bot's permission (and its site grants) ends once nothing of it is left: no page, no other command past its
    /// Allow, no page evicted within the idle close window.
    func dropPermissionIfUnused(_ bot: String, except task: AgentTask? = nil) {
        guard self.allowedBots.contains(bot), !self.botHasLivePage(bot, except: task) else {
            return
        }
        if self.tasks.values.contains(where: { $0 !== task && $0.bot.botUserId == bot && ($0.executing || $0.runningCommand != nil) }) {
            return
        }
        if let at = self.botEvictedAt[bot], Date().timeIntervalSince(at) < self.idlePageClose {
            return
        }
        self.allowedBots.remove(bot)
        self.siteGrants[bot] = nil
    }

    // MARK: Events

    private func handle(_ event: AgentPluginEvent) {
        if self.cloudHandle(event) {
            return
        }
        if event.name == RelayAppsManager.changedEvent {
            self.apps.handleEvent(data: event.data)
            // Widget relevance (SPEC.md §7): kind=events and kind=state pull that app's log or state.
            RelayAppsRelevance.relevance(for: self.apps).handleEvent(name: event.name, data: event.data)
            return
        }
        if event.name == RelayAppsRelevance.changedEvent {
            RelayAppsRelevance.relevance(for: self.apps).handleEvent(name: event.name, data: event.data)
            return
        }
        if event.name == RelayHubStore.changedEvent {
            // The Hub (docs/relay-nav-activity-hub.md §5.4): a data tick applies inline, anything else pulls.
            RelayHubStore.store(for: self.apps).handleEvent(data: event.data)
            // Widget relevance: kind=scenes pulls the bots' Hub scenes.
            RelayAppsRelevance.relevance(for: self.apps).handleHubEvent(data: event.data)
            return
        }
        if event.name == RelayHomeCardsStore.changedEvent {
            // Home Screen widgets (docs/relay-home-widgets.md): the bots' home cards, a collection of their own.
            RelayHomeCardsStore.store(for: self.apps).handleEvent(data: event.data)
            return
        }
        if event.name == "hello" {
            self.apps.pull(reason: "connected")
            RelayAppsRelevance.relevance(for: self.apps).sync(reason: "connected")
            RelayHubStore.store(for: self.apps).pull(reason: "connected")
            RelayHomeCardsStore.store(for: self.apps).pull(reason: "connected")
            return
        }
        if event.name == AgentBrowserCommand.resolvedEvent {
            if let id = AgentBrowserCommand.decodeResolvedId(data: event.data) {
                self.resolvedIds.insert(id)
                for task in self.orderedTasks {
                    if let index = task.queue.firstIndex(where: { $0.id == id }) {
                        task.queue.remove(at: index)
                        self.store.setPhase(nil, for: id)
                        self.dropTaskIfDone(task)
                    }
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

    /// The cloud hand-off released these claimed commands to the plugin (the commit): it publishes them again with the
    /// same ids, and this device must take them then (docs/relay-cloud-wire.md, "Held").
    func forgetSeen(_ ids: [String]) {
        guard !ids.isEmpty else {
            return
        }
        let forget = Set(ids)
        self.seenIds.removeAll { forget.contains($0) }
    }

    /// Claims the command for this device (contract v2: no other device runs it, and a late claim is refused) and
    /// queues it in its task, or refuses it at once while the person has that task's page.
    /// Agent control's actions (docs/relay-agent-control.md), answered by the host's `agentControl`.
    public static let controlActions: Set<String> = ["ui_settings_list", "ui_settings_get", "ui_settings_set", "ui_navigate", "ui_screen"]

    private func claimAndQueue(_ command: AgentBrowserCommand) async {
        var command = command
        if AgentBrowserSession.applicationState() == .background {
            // iOS is suspending Relay and its pages: a claim now would sit queued until the deadline. Unclaimed, the
            // bot hears client_unavailable after the ack window (docs/relay-agent-offscreen.md, "Lock and app switch").
            self.debugEvents.append("not claimed in the background: \(command.action) \(command.id.prefix(8))")
            return
        }
        if AgentBrowserSession.controlActions.contains(command.action), AgentBrowserSession.applicationState() != .active {
            // Agent control acts on what the person is looking at: only a Relay in front of them claims it (not an
            // unfocused Mac window or the app switcher; docs/relay-agent-control.md, decision 2).
            self.debugEvents.append("not claimed while inactive: \(command.action) \(command.id.prefix(8))")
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
        } else if !command.task.isEmpty, self.offscreenActive, !["open", "navigate", "page_text", "status", "widget_report"].contains(command.action), !AgentBrowserSession.snapshotActions.contains(command.action), self.tasks[self.taskKey(for: command)]?.browser == nil {
            // Several devices of one person: the one that holds the task's page claims its later commands first.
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
        if let cloud = self.cloud, !AgentBrowserSession.controlActions.contains(command.action), cloud.isRestoring(self.taskKey(for: command).id) {
            // (Agent control has no page to wait for.) The task's page is being restored from the cloud's state: the command runs after the restore (at most
            // 30 s), not on a half-applied page. The default task (`<bot>/`) too.
            await cloud.waitForRestore(self.taskKey(for: command).id)
            if self.resolvedIds.contains(command.id) {
                return
            }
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
        if AgentBrowserSession.snapshotActions.contains(command.action) {
            // A bot's offscreen look at what it made (docs/relay-widget-snapshot.md): no prompt, no queue, no task
            // page, nothing on screen changes; only the app's own bot or the post's author (checked in runSnapshot).
            self.store.setPhase(.executing, for: command)
            let result = await self.runSnapshot(command)
            self.deliver(result, for: command)
            return
        }
        if AgentBrowserSession.controlActions.contains(command.action) {
            // Agent control (docs/relay-agent-control.md): the app's settings, screen and navigation. No prompt, no
            // queue, no task page; the host decides what reaches the screen (a banner while the person types).
            if self.cancelledIds.contains(command.id) {
                // /stop before it ran: nothing moves.
                self.deliver(.failure("cancelled", "the bot cancelled this command before it ran"), for: command)
                return
            }
            self.store.setPhase(.executing, for: command)
            let result = await self.screens?.agentControl(command) ?? .failure("unsupported", "no screens")
            self.deliver(result, for: command)
            return
        }
        if command.action == "page_text" {
            // Reads only what the person already looked at (or the asking bot's own page): no permission, no queue,
            // no bar, and also while the person has a page.
            self.store.setPhase(.executing, for: command)
            let result = await self.pageText(command)
            self.deliver(result, for: command)
            return
        }
        if command.action == "take_back" {
            // Cloud-first: the agent takes the page the person has back to the cloud (also while they have it).
            self.store.setPhase(.executing, for: command)
            let result = await self.cloud?.takeBack(command) ?? .failure("not_moved", "the cloud browser is off on this phone")
            self.deliver(result, for: command)
            return
        }
        self.store.setPhase(.queued, for: command)
        if self.cancelledIds.contains(command.id) {
            self.deliver(.failure("cancelled", "the bot cancelled this command before it ran"), for: command)
            return
        }
        let task = self.task(for: command)
        self.noteLanguage(task, command)
        if command.cloudFirst {
            // Here only for the person's consent: after it, the page returns to the cloud.
            task.returnAfterConsent = true
        }
        if let fallback = command.cloudFallback {
            task.cloudFallback = fallback
        }
        if self.personHasPage(task) {
            if task.pausedByTouch {
                // A tap paused the agent: the command waits a little for «Продолжить» (docs/relay-browser-v2.md,
                // review 6) rather than ending the bot's turn at once.
                self.holdWhilePaused(task, command)
                return
            }
            self.refuseWhilePersonHasPage(task, command)
            self.dropTaskIfDone(task)
            return
        }
        task.queue.append(command)
        self.updateKeepAwake(task)
        self.runNext(task)
    }

    /// `POST /v2/commands/{id}/ack`, again while the network fails, for at most the ack window (8 s). The time left
    /// until the deadline, or nil when the plugin refused the claim (another device has it, it expired, the bot
    /// cancelled it) or the plugin could not be reached: the command is dropped. The body says what this device runs
    /// (`features`: `tasks` while it runs a page per task, `tap_at` always).
    private func claim(_ command: AgentBrowserCommand) async -> (remaining: TimeInterval, cancelled: Bool)? {
        var body: [String: Any] = ["device_id": self.store.deviceId, "contract_version": 2]
        // tap_at: the device taps at a screenshot's point (plugin 0.14.0 hands over on apps without it).
        // widget_snapshot, app_snapshot, chat_widget_snapshot: offscreen snapshots (plugin 0.11.0 refuses them to a device
        // that does not list them).
        // app_control: agent control (plugin 0.19.0 refuses ui_* to a device that does not list it).
        body["features"] = (self.offscreenActive ? ["tasks"] : [String]()) + ["tap_at"] + self.snapshotFeatures
            + (self.screens?.runsAgentControl == true ? ["app_control"] : [])
            // cloud-first (docs/relay-cloud-first.md): the agent's take_back of a page the person has
            + ["cloud_take_back"]
        let data = try? JSONSerialization.data(withJSONObject: body)
        let started = Date()
        var delay: UInt64 = 300_000_000
        while true {
            if let response = await self.plugin.request(method: "POST", path: "v2/commands/\(command.id)/ack", body: data, timeout: 5.0) {
                let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
                if response.status == 200, let remaining = (object["remaining_ms"] as? NSNumber)?.doubleValue {
                    return (remaining / 1000.0, object["cancel_requested"] as? Bool ?? false)
                }
                if response.status < 500 {
                    self.debugEvents.append("claim \(command.id.prefix(8)): \(response.status) \(object["error"] as? String ?? "")")
                    if object["error"] as? String == "routed_elsewhere" {
                        // Held or bound for the cloud (docs/relay-cloud-wire.md, "Held"): the plugin publishes it again
                        // later with the same id, and this device must take it then.
                        self.seenIds.removeAll { $0 == command.id }
                    }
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
    /// or refused. Every result names its task (absent for the default task).
    func deliver(_ result: AgentBrowserResult, for command: AgentBrowserCommand) {
        var result = result
        if !command.task.isEmpty {
            result.extra["task"] = command.task
        }
        let plugin = self.plugin
        let path = command.contractVersion >= 2 ? "v2/commands/\(command.id)/result?device_id=\(self.store.deviceId)" : "v1/commands/\(command.id)/result"
        let deadline = command.deadline
        self.store.setPhase(.delivering, for: command)
        self.deliveriesInFlight += 1
        Task { @MainActor in
            defer {
                self.deliveriesInFlight -= 1
                self.endBackgroundTaskIfIdle()
            }
            let body = await result.deliveryBody()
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

    /// The bot cancelled a command this device claimed: a queued one is answered at once (in whichever task it waits),
    /// a running one stops at its next chance (a `wait` ends, a prompt closes) and answers `cancelled`.
    private func cancel(_ id: String) {
        self.cancelledIds.insert(id)
        for task in self.orderedTasks {
            if let index = task.queue.firstIndex(where: { $0.id == id }) {
                let command = task.queue.remove(at: index)
                self.deliver(.failure("cancelled", "the bot cancelled this command before it ran"), for: command)
                self.dropTaskIfDone(task)
                return
            }
            // Held while a touch paused the agent (docs/relay-browser-v2.md, review 6).
            if let index = task.heldCommands.firstIndex(where: { $0.id == id }) {
                let command = task.heldCommands.remove(at: index)
                task.heldTimers.removeValue(forKey: id)?.invalidate()
                self.deliver(.failure("cancelled", "the bot cancelled this command before it ran"), for: command)
                return
            }
        }
        // Only that command's questions close (another task's waiter on the same card stays).
        self.denyPrompts(commandId: id)
    }

    func runNext(_ task: AgentTask) {
        // In the background the page is being suspended: queued commands wait for the foreground (or their deadline).
        guard task.runningCommand == nil, !task.queue.isEmpty, !self.personHasPage(task), !task.returningToCloud, AgentBrowserSession.applicationState() != .background else {
            return
        }
        let command = task.queue.removeFirst()
        task.runningCommand = command
        task.cancelStoppedRun = false
        let wasParked = self.stage.isParked
        self.updateStageParking()
        if wasParked {
            self.stageUnparkedAt = Date()
        }
        // Another task's command just after the unpark wakes its page too: it was parked as long (review).
        let wakes = wasParked || self.stageUnparkedAt.map { Date().timeIntervalSince($0) < self.stageWakeCap } ?? false
        task.lastActivity = Date()
        self.logCommand(task, command, "start")
        // The wait itself runs in the executor, after the person's gesture and inside `execute`'s epoch and page lock
        // (`agentWakeParkedPage`), so a Stop or close during it is answered as during the command.
        task.pendingWakeId = wakes ? command.id : nil
        Task { @MainActor in
            var result = await self.run(task, command)
            if self.cancelledIds.contains(command.id) {
                if task.cancelStoppedRun, result.ok {
                    result = .failure("cancelled", "the bot cancelled this command; it stopped early (\(result.outcome))")
                } else if result.ok {
                    result.outcome += " (The cancel came while it ran; it finished anyway.)"
                    result.extra["cancel_came_late"] = true
                } else if result.error != "page_frozen" {
                    result = .failure("cancelled", "the bot cancelled this command; it stopped before finishing")
                }
            }
            if command.action == "status" {
                result.extra["tasks"] = self.botTasks(command.botUserId)
            }
            if command.action == "close" {
                result.extra["channel_pages"] = self.channelPages(bot: command.botUserId, channel: command.channelId)
            }
            self.logCommand(task, command, "end", result)
            if task.yieldedOpenId == command.id {
                task.yieldedOpenId = nil
                self.store.setPhase(nil, for: command.id)
            } else if !self.resolvedIds.contains(command.id) || self.cancelledIds.contains(command.id) {
                self.deliver(result, for: command)
            } else {
                self.store.setPhase(nil, for: command.id)
            }
            task.runningCommand = nil
            if command.cloudFirst && task.browser == nil {
                // A failed or already closed first open leaves no local page whose
                // close callback could end the session-only permission.
                self.dropPermissionIfUnused(command.botUserId)
            }
            task.lastActivity = Date()
            if task.evictAfterCommand {
                // Another bot waits for this page (its bot is over its share): it closes before the next command.
                task.evictAfterCommand = false
                if self.mayYieldOverShare(task) {
                    self.evictTask(task)
                }
            }
            // The task goes on while the model thinks between steps (set when a command acted), unless this result
            // ended it.
            if AgentBrowserSession.endsTask(action: command.action, result: result) {
                task.lastCommandEndedAt = nil
            }
            self.updateKeepAwake(task)
            self.updatePresence()
            self.refreshThumbnail(task)
            self.scheduleIdleClose(task)
            if task.returnAfterConsent, result.ok, !self.personHasPage(task), let cloud = self.cloud, cloud.shouldReturn(task) {
                // Cloud-first: the person allowed the bot; its page goes to the cloud now (the rest runs there).
                task.returnAfterConsent = false
                cloud.returnToCloud(task, note: nil) { _ in }
            }
            self.runNext(task)
            self.dropTaskIfDone(task)
            self.endBackgroundTaskIfIdle()
            self.updateStageParking()
        }
    }

    /// The stage is live (alpha 0.01, as a shown page) while any task runs or queues a command, and parked
    /// `stageParkDelay` after the last one ends (PERF-002).
    func updateStageParking() {
        let busy = self.tasks.values.contains { $0.runningCommand != nil || !$0.queue.isEmpty }
        self.stageParkWork?.cancel()
        self.stageParkWork = nil
        if busy {
            self.stage.isParked = false
            return
        }
        guard !self.stage.isParked else {
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else {
                    return
                }
                self.stageParkWork = nil
                if !self.tasks.values.contains(where: { $0.runningCommand != nil || !$0.queue.isEmpty }) {
                    self.stage.isParked = true
                }
            }
        }
        self.stageParkWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + self.stageParkDelay, execute: work)
    }

    /// The first command after the stage was parked (PERF-002): its page on the stage gets a frame and says it is
    /// visible before the command acts, at most `stageWakeCap` (`AgentPage.awaitAwake`). Each wait is kept for the
    /// debug state (`stageWakes`), so a device run shows whether WebKit throttled the parked page at all.
    /// The executor's hook (`AgentBrowserHost.agentWakeParkedPage`): the running command's wait, once.
    func agentWakeParkedPage(task: AgentTask) async -> Bool {
        guard let id = task.pendingWakeId, let command = task.runningCommand, command.id == id else {
            return false
        }
        task.pendingWakeId = nil
        return await self.wakeStagedPage(task, command)
    }

    @discardableResult
    func wakeStagedPage(_ task: AgentTask, _ command: AgentBrowserCommand) async -> Bool {
        guard let page = self.currentPage(task, for: command), page.agentPageApp == nil, self.stage.contains(page.agentPageContainerView), let webView = page.agentPageWebView else {
            return false
        }
        let report = await AgentPage.awaitAwake(webView, capMs: Int(self.stageWakeCap * 1000.0))
        var entry = report.debugValue
        entry["action"] = command.action
        entry["id"] = command.id
        self.stageWakes.append(entry)
        if self.stageWakes.count > 10 {
            self.stageWakes.removeFirst(self.stageWakes.count - 10)
        }
        return true
    }

    private func run(_ task: AgentTask, _ command: AgentBrowserCommand) async -> AgentBrowserResult {
        if command.deadline < Date() || self.resolvedIds.contains(command.id) {
            return .failure("timeout", "the command expired before the device could run it")
        }
        if self.cancelledIds.contains(command.id) {
            return .failure("cancelled", "the bot cancelled this command before it ran")
        }
        if command.action.hasPrefix("app_") {
            return await self.runAppCommand(task, command)
        }
        if command.action == "close", command.bool("all") == true {
            return self.closeAllTasks(of: command, from: task)
        }
        await self.waitForAgentPageInTransit(task)
        self.dropClosedAgentPage(task)
        let page = self.currentPage(task, for: command)
        let opensWebsite = (command.action == "open" || command.action == "navigate") && command.string("url") != nil
        task.runningOnOwnApp = !opensWebsite && page?.agentPageApp?.botUserId == command.botUserId
        if task.runningOnOwnApp {
            if command.action == "hand_over" {
                task.runningOnOwnApp = false
                return .failure("not_supported", "the page is the person's app: they can use it already; ask them in the chat instead of handing it over")
            }
            return await self.execute(task, command)
        }
        if task.browser == nil {
            // The pages the person allowed were closed: ask again (unless the bot is always allowed).
            self.dropPermissionIfUnused(command.botUserId, except: task)
            self.removeBar(task)
        }
        if page == nil, !["open", "navigate"].contains(command.action) {
            // Nothing to act on: answer at once, without asking the person. Asking first answered no_browser
            // anyway, and the permission (which lasts while a page is open) was gone again by the bot's open, so
            // the person was asked twice in a row (end-to-end campaign, scenario 4: a snapshot before open).
            if ["close", "status"].contains(command.action) {
                var result = AgentBrowserResult(ok: true, outcome: "no browser is open")
                self.markClosed(task.key, in: &result)
                return result
            }
            var detail = "no browser is open on the person's device; call open (with a url) first"
            if self.offscreenActive, let shown = self.offscreenScreens?.personBrowserURL {
                // Offscreen the agent never drives the person's own browser: it opens that address in its own page.
                detail = "your page is not open; the person's own browser shows \(shown.absoluteString): call open with that url to work on it in your page (same sign-ins), or page_text to read it"
            }
            var result = AgentBrowserResult.failure("no_browser", detail)
            self.markClosed(task.key, in: &result)
            return result
        }
        // A new page goes through the cap before the person is asked (no card for a page that cannot be made).
        let needsNewPage = page == nil && self.offscreenActive
        if needsNewPage, let refusal = self.canMakeRoom(for: task) {
            return self.busyResult(refusal, bot: command.botUserId)
        }
        let bot = command.botUserId
        if !self.allowedBots.contains(bot) || (needsNewPage && self.stopMarked.contains(bot)) {
            guard command.action != "close" else {
                return AgentBrowserResult(ok: true, outcome: "no browser is open")
            }
            await self.loadPermissions()
            if !self.permissions.alwaysAllowed.contains(bot) || self.permissions.askNextTime.contains(bot) || self.stopMarked.contains(bot) {
                self.store.setPhase(.consent, for: command)
                let answer = await self.askConsent(task, command)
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
            self.stopMarked.remove(bot)
        }
        if let refusal = await self.refuseWhilePersonTypes(task, command) {
            return refusal
        }
        if page == nil, opensWebsite, command.action == "open", command.cloudFirst,
           command.contractVersion >= 2, command.features.contains("cloud_consent_start"),
           let cloud = self.cloud, cloud.isCloudFirst {
            task.returnAfterConsent = false
            if let result = await self.startAfterConsent(task, command, cloud) {
                return result
            }
        }
        return await self.execute(task, command)
    }

    /// Keep the native prompt. The site first sees the URL in the cloud. Only a
    /// definite refusal before the transfer permits the local executor to run.
    private func startAfterConsent(_ task: AgentTask, _ command: AgentBrowserCommand, _ cloud: AgentSessionCloud) async -> AgentBrowserResult? {
        let path = "v2/commands/\(command.id)/cloud-start?device_id=\(self.store.deviceId)"
        cloud.allowedBotsChanged()
        var uncertain = false
        let epoch = task.epoch
        for attempt in 0 ..< 6 {
            guard !self.cancelledIds.contains(command.id), !self.resolvedIds.contains(command.id),
                  !Task.isCancelled, command.deadline > Date(), task.epoch == epoch,
                  self.allowedBots.contains(command.botUserId), !self.stopMarked.contains(command.botUserId),
                  task.browser == nil, !self.personHasPage(task) else {
                return .failure("cancelled", "the task changed before its first page opened")
            }
            let status = await self.plugin.request(method: "POST", path: path, body: nil, timeout: 4.0)?.status
            if status == 204 {
                task.yieldedOpenId = command.id
                // A session grant lasts while this task is remote, even if the
                // route event arrives later than the HTTP acknowledgement.
                await cloud.refreshRoutes()
                return AgentBrowserResult(ok: true, outcome: "the cloud accepted the unopened command")
            }
            if status == 412 && !uncertain {
                guard task.epoch == epoch, task.browser == nil, !self.personHasPage(task),
                      self.allowedBots.contains(command.botUserId), !self.stopMarked.contains(command.botUserId),
                      !self.cancelledIds.contains(command.id), !self.resolvedIds.contains(command.id), command.deadline > Date() else {
                    return .failure("cancelled", "the task changed while checking the cloud")
                }
                return nil
            }
            if status != 425 {
                guard (status ?? 500) >= 500, !uncertain else { break }
                uncertain = true
            }
            if attempt < 5 {
                try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 180_000_000)
            }
        }
        return .failure("cloud_unavailable", "could not confirm the cloud start, so Relay did not open a second copy")
    }

    /// Runs an allowed command on the task's page (the executor), with the cover up and the bar's state kept, holding
    /// the page's lock.
    private func execute(_ task: AgentTask, _ command: AgentBrowserCommand) async -> AgentBrowserResult {
        self.store.setPhase(.executing, for: command)
        task.bot = command
        task.endedBy = nil
        // Keeping the page minimized is for the task in progress: commands of a running task follow each other
        // within seconds, a new request comes after a pause (the campaign's next scenario ran hidden without this).
        if let last = task.lastDriveAt, Date().timeIntervalSince(last) > AgentBrowserSession.personMinimizedTaskGap {
            task.personMinimized = nil
        }
        task.lastDriveAt = Date()
        task.bar?.update(forgettable: self.permissions.alwaysAllowed.contains(command.botUserId))
        // The epoch before the page's lock: a Stop while this command waits for the lock stops it.
        let epoch = task.epoch
        let lockedPage = self.currentPage(task, for: command)
        if let lockedPage {
            await self.pageLocks.acquire(lockedPage)
        }
        defer {
            if let lockedPage {
                self.pageLocks.release(lockedPage)
            }
        }
        if epoch != task.epoch {
            task.runningOnOwnApp = false
            if task.endedBy == "closed" {
                var closed = AgentBrowserResult.failure("no_browser", "this task's page was closed before \(command.action) could run; open it again to go on")
                closed.extra["task_closed"] = "closed"
                return closed
            }
            return .failure("stopped", "the person stopped you before \(command.action) ran; you no longer have their browser. Ask in the chat before doing more.")
        }
        task.executing = true
        task.executingEpoch = epoch
        if task.bar?.mode == .done {
            task.bar?.showDriving()
        }
        task.takenOverDuringRun = false
        task.capRefused = nil
        self.updateCover(task)
        // Held from the task's first command on (before, the hold began only when a command ended).
        self.updateKeepAwake(task)
        self.updatePresence()
        var result: AgentBrowserResult
        if command.action == "tap_at", task.giveBack != nil {
            // The person had the page since any screenshot the bot holds: a point of it may land on what they opened.
            result = .failure("stale_screenshot", "the person had the page since your screenshot: take a new client_browser_screenshot and use its pixels")
        } else {
            result = await task.executor.execute(command)
        }
        task.executing = false
        task.executingEpoch = nil
        self.updateCover(task)
        if epoch != task.epoch {
            // The person stopped this task (or it was closed, or the account changed) while this ran: whatever it
            // did, the bot no longer has this page, and the phone may sleep (the task ended then, not now).
            var stopped: AgentBrowserResult
            if task.endedBy == "closed" {
                stopped = .failure("no_browser", "this task's page was closed while \(command.action) ran (\(result.outcome)); open it again to go on")
                stopped.extra["task_closed"] = "closed"
            } else {
                stopped = .failure("stopped", "the person stopped you while \(command.action) ran (\(result.outcome)); you no longer have their browser. Ask in the chat before doing more.")
            }
            stopped.url = result.url
            stopped.title = result.title
            task.runningOnOwnApp = false
            return stopped
        }
        if let refusal = task.capRefused {
            task.capRefused = nil
            task.runningOnOwnApp = false
            return self.busyResult(refusal, bot: command.botUserId)
        }
        // The task goes on while the model thinks between steps (keep-awake, with or without offscreen); only commands
        // that acted count.
        task.lastCommandEndedAt = Date()
        if self.offscreenActive {
            if let page = task.browser {
                var lines = self.offscreenScreens?.takeDialogs(page) ?? []
                lines += self.takeTaskNotes(task)
                if !lines.isEmpty {
                    AgentBrowserSession.applyPageNotes(lines, to: &result)
                }
            }
            if command.action == "type", command.bool("submit") != true, result.ok, let page = task.browser, self.offscreenScreens?.isWatched(page) == true, let webView = page.agentPageWebView, let index = command.int("index"), let text = command.string("text") {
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
            self.pointAtHandOverElement(task)
        }
        if let giveBack = task.giveBack, command.action != "hand_over" {
            task.giveBack = nil
            if command.action != "close" {
                // The page may have changed under the bot: say so, and show it as it is now.
                result.outcome = giveBack.note + " " + result.outcome
                result.extra["person_had_page_s"] = giveBack.seconds
                if result.observation == nil, result.error != "page_frozen" {
                    await task.executor.attachObservation(to: &result)
                }
            }
        }
        if task.takenOverDuringRun {
            task.takenOverDuringRun = false
            result.outcome += " The person took the page over while this ran; until they give it back your commands answer person_in_control."
            result.extra["taken_over"] = true
            // The bot learns of the take-over from this result and ends its turn, so it may send nothing that could
            // be refused: the take-over record it waits on starts here too (the plugin stores it from this result),
            // and Give back ends it. Without it Give back told nobody and the bot never carried on.
            if task.takenOverSince != nil, let takeOverId = task.takeOverId {
                let wait = RelayAgentBrowserStore.PersonWait(id: "pc-\(takeOverId.prefix(36))-\(command.botUserId.prefix(8))", kind: "take_over", bot: command.botUserId, channel: command.channelId, task: task.key.id)
                self.store.addPersonWait(wait)
                result.extra["handover_id"] = wait.id
                result.extra["handover_kind"] = wait.kind
            }
        }
        if command.action == "close" {
            // The permission and the site grants end with the bot's last page.
            if !self.botHasLivePage(command.botUserId, except: task) {
                self.allowedBots.remove(command.botUserId)
                self.siteGrants[command.botUserId] = nil
            }
        }
        if command.action == "eval" {
            self.evalAllowedSites = command.evalAllowedSites
        }
        if command.action == "eval", let approval = result.extra["approval"] as? String {
            self.evalLog.append([
                "time": ISO8601DateFormatter().string(from: Date()),
                "bot": command.botUsername,
                "botUserId": command.botUserId,
                "task": command.task,
                "origin": result.extra["origin"] as? String ?? "",
                "approval": approval,
                "codeLength": command.string("code")?.count ?? 0,
                "ok": result.ok
            ])
            if self.evalLog.count > 200 {
                self.evalLog.removeFirst(self.evalLog.count - 200)
            }
        }
        self.updateCodeGrantOnBar(task)
        task.runningOnOwnApp = false
        return result
    }

    /// `close {all: true}`: every task of this bot closes; their running commands end through their epoch and answer
    /// `no_browser` (`task_closed: closed`), their queued commands likewise.
    private func closeAllTasks(of command: AgentBrowserCommand, from current: AgentTask) -> AgentBrowserResult {
        var closed = 0
        var closedTasks: [String] = []
        for task in self.orderedTasks where task.bot.botUserId == command.botUserId {
            closedTasks.append(task.key.task)
            if !task.pages.isEmpty || task.browser != nil {
                closed += 1
            }
            if task !== current {
                self.epochCounter += 1
                task.epoch = self.epochCounter
                task.endedBy = "closed"
            }
            let waiting = task.queue
            task.queue.removeAll()
            for queued in waiting {
                var result = AgentBrowserResult.failure("no_browser", "the bot closed all its pages (close {all: true}) before this ran")
                result.extra["task_closed"] = "closed"
                self.deliver(result, for: queued)
            }
            self.denyPrompts(task: task)
            self.closeTaskPages(task, keepWatched: false)
            if task.personHas {
                self.endPersonControl(task, state: "browser_closed")
            }
            task.lastCommandEndedAt = nil
            self.updateKeepAwake(task)
            if task !== current {
                self.dropTaskIfDone(task)
            }
        }
        self.allowedBots.remove(command.botUserId)
        self.siteGrants[command.botUserId] = nil
        self.updatePresence()
        var result = AgentBrowserResult(ok: true, outcome: closed == 0 ? "no browser is open" : "closed \(closed) page\(closed == 1 ? "" : "s") of yours")
        result.extra["closed_tasks"] = closedTasks
        return result
    }

    /// `status`'s `tasks`: this bot's tasks on the device (never another bot's, never whether anyone watches).
    func botTasks(_ bot: String) -> [[String: Any]] {
        var list: [[String: Any]] = []
        for task in self.orderedTasks where task.bot.botUserId == bot && task.key != .account {
            let state: String = task.personHas ? "person" : (task.runningCommand != nil || !task.queue.isEmpty ? "working" : (task.browser == nil ? "closed" : "idle"))
            var entry: [String: Any] = ["task": task.key.task, "state": state, "url": task.browser?.agentPageWebView?.url?.absoluteString ?? ""]
            if let title = task.title {
                entry["title"] = title
            }
            list.append(entry)
        }
        for (key, value) in self.evicted where key.bot == bot && self.tasks[key] == nil && Date().timeIntervalSince(value.at) < 600.0 {
            list.append(["task": key.task, "state": "closed", "url": value.url])
        }
        return list
    }

    /// How many live pages the bot still has from that channel (the plugin keeps the binding while there are some).
    func channelPages(bot: String, channel: String) -> Int {
        return self.tasks.values.filter { $0.bot.botUserId == bot && $0.channelId == channel && $0.browser != nil && $0.browser?.agentPageApp == nil }.count
    }

    /// An evicted task's command learns why its page is gone, and where it was.
    func markClosed(_ key: AgentTaskKey, in result: inout AgentBrowserResult) {
        guard let entry = self.evicted[key], Date().timeIntervalSince(entry.at) < 600.0 else {
            return
        }
        result.extra["task_closed"] = "evicted"
        result.extra["last_url"] = entry.url
        if !result.ok {
            result.outcome = "your page for this task was closed to make room for another task; open it again (it was at \(entry.url))"
        }
    }

    // MARK: Bot apps

    /// `app_open {app}`: shows the bot's app (its cached head) so the browser tools act on it; `app_report {app,
    /// version, wait_ms?, screenshot?}`: after a push, how the open app loaded that version (or that it is not open).
    private func runAppCommand(_ task: AgentTask, _ command: AgentBrowserCommand) async -> AgentBrowserResult {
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
            if !manager.hasPage(appId) {
                return .failure("no_page", "\(appId) is a widget-only app (relay.json \"page\": false): it has no page to open; app_report renders its widgets")
            }
            guard let screen = self.screens?.openApp(appId) else {
                return .failure("unavailable", "the app cannot be shown now")
            }
            if self.offscreenActive, task.browser !== screen {
                // Commands act on the app now: the task's website pages would stay on the stage unreachable.
                self.closeTaskPages(task, keepWatched: true)
            }
            task.browser = screen
            self.removeBar(task)
            // Two tasks of one bot take turns on its app (one command per page).
            await self.pageLocks.acquire(screen)
            defer {
                self.pageLocks.release(screen)
            }
            var report = await screen.loadReport(version: app.headVersion ?? "", timeout: 8.0)
            report.removeValue(forKey: "waited_ms")
            var result = AgentBrowserResult(ok: report["reloaded"] as? Bool ?? false, outcome: "showing \(app.name) (\(appId) \(app.head ?? "no version")) on the person's phone; the browser tools (snapshot, click, type, screenshot, console, eval) now act on it")
            result.url = screen.agentPageWebView?.url?.absoluteString
            result.title = screen.agentPageWebView?.title
            result.extra = report
            if result.ok {
                // Through the executor: the agent's indexes then name this observation's elements.
                await task.executor.attachObservation(to: &result)
            }
            return result
        case "app_report":
            let version = command.string("version") ?? app.headVersion ?? ""
            let wait = min(max(command.double("wait_ms") ?? 3000.0, 200.0), 15000.0) / 1000.0
            // Widgets first: they render whether or not the app is open (docs/relay-agent-browser.md, "Widgets").
            let widgets = await self.widgetReports(appId: appId, version: version, timeout: max(wait, 4.0))
            let wantsSheet = command.string("screenshot") == "widgets"
            guard let screen = self.screens?.appScreens(appId).first else {
                let page = manager.hasPage(appId)
                var result = AgentBrowserResult(ok: true, outcome: page ? "\(app.name) is not open on the person's phone; \(version) is cached there (its icon in the Apps tab shows New or Updated) and loads when they open it" : "\(app.name) is a widget-only app (no page); \(version) is cached on the person's phone")
                result.extra = ["open": false, "app": appId, "cached_version": manager.headSnapshot(appId)?.version ?? ""]
                if !page {
                    result.extra["page"] = false
                }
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
    func widgetMetrics() -> RelayAppsGridMetrics {
        let width = self.screens?.windowContainerView?.bounds.width ?? UIScreen.main.bounds.width
        return RelayAppsGridMetrics(width: max(320.0, width) - RelayAppsGridMetrics.gutter * 2.0)
    }

    /// Where the app's widgets are on the tab: their size and that they show.
    func placedWidgets(_ appId: String) -> [String: (RelayWidgetSize, Bool)] {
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

    func loadPermissions() async {
        if self.permissionsLoaded {
            return
        }
        await withCheckedContinuation { continuation in
            self.permissionsWaiters.append(continuation)
        }
    }

    func savePermissions(_ value: RelayAgentBrowserPermissions) {
        guard value != self.permissions else {
            return
        }
        self.permissions = value
        for task in self.orderedTasks {
            task.bar?.update(forgettable: value.alwaysAllowed.contains(task.bot.botUserId))
            self.updateCodeGrantOnBar(task)
        }
        self.permissionsStore?.savePermissions(value)
    }

    // MARK: Eval

    func agentApproveEval(task: AgentTask, _ request: AgentEvalRequest) async -> AgentEvalApproval {
        if self.isTrusted(request.botUserId) {
            return .trusted
        }
        if self.siteGrants[request.botUserId]?.contains(request.origin) == true {
            return .site
        }
        guard let presentation = self.presentation, let theme = presentation.sheetTheme, !self.resolvedIds.contains(request.commandId), !self.cancelledIds.contains(request.commandId) else {
            return .denied
        }
        let answer = await self.askEval(task, request, theme: theme)
        if self.resolvedIds.contains(request.commandId) || self.cancelledIds.contains(request.commandId) {
            return .denied
        }
        switch answer {
        case .deny:
            return .denied
        case .once:
            return .once
        case .site:
            // Only while the bot still holds a page (Stop may have ended it meanwhile).
            guard self.allowedBots.contains(request.botUserId) else {
                return .denied
            }
            self.siteGrants[request.botUserId, default: []].insert(request.origin)
            for task in self.orderedTasks where task.bot.botUserId == request.botUserId {
                self.updateCodeGrantOnBar(task)
            }
            return .site
        }
    }

    /// An always-allowed bot (Always Allow) that holds a page now: fully trusted, so its code runs without the sheet
    /// on every site the server allows. Stop (of any of its tasks) ends that until the person allows it again.
    func isTrusted(_ bot: String) -> Bool {
        return self.allowedBots.contains(bot) && self.permissions.alwaysAllowed.contains(bot) && !self.permissions.askNextTime.contains(bot) && !self.stopMarked.contains(bot)
    }

    /// The bar says so while the task's bot may run its code on the page shown without asking: a site grant, or a
    /// trusted bot on a site the server allows (or on any, before an eval has told the device which).
    func updateCodeGrantOnBar(_ task: AgentTask) {
        guard let bar = task.bar else {
            return
        }
        var line: String?
        let bot = task.bot.botUserId
        let strings = self.strings(task)
        if let url = task.browser?.agentPageWebView?.url, let origin = AgentEvalSites.origin(of: url) {
            let site = AgentEvalSites.displayOrigin(origin)
            if self.isTrusted(bot) {
                if let sites = self.evalAllowedSites {
                    line = AgentEvalSites.matches(url, patterns: sites) ? "</> " + strings.codeGrant(site) : nil
                } else {
                    line = "</> " + strings.codeGrantAllowedSites
                }
            } else if self.siteGrants[bot]?.contains(origin) == true {
                line = "</> " + strings.siteCodeGrant(site)
            }
        }
        bar.update(codeGrant: line)
    }

    // MARK: page_text

    /// `page_text {url?}`: the text of a page the person looked at (the host's browsing context), or of the asking
    /// bot's own task page. No permission: it reads only what they already looked at, and changes nothing.
    private func pageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let result = await self.screens?.pageText(command) ?? .failure("unknown_page", "the person's phone has no page to read (no browser open, nothing kept)")
        self.debugEvents.append("page_text \(command.botUsername): \(result.ok ? (result.extra["source"] as? String ?? "") : (result.error ?? "")) \(result.url ?? "")")
        return result
    }

    /// The asking bot's own task pages (a host's `page_text` may read them; never another bot's).
    public func agentPages(ofBot bot: String) -> [AgentPageHost] {
        guard self.offscreenActive else {
            return []
        }
        return self.orderedTasks.filter { $0.bot.botUserId == bot && !$0.personHas }.flatMap { $0.pages }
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

    // MARK: AgentBrowserHost, per task

    func agentPageTarget(task: AgentTask, open: Bool, url: URL?) async -> AgentBrowserTarget? {
        if self.offscreenActive {
            return await self.offscreenWebView(task, open: open, url: url)
        }
        let screens = self.screens
        if let page = screens?.topPage() ?? task.browser, !(url != nil && page.agentPageApp != nil) {
            // (A website never opens inside an app: an address with an app on top opens a new browser.)
            let action = task.runningCommand?.action ?? ""
            if let screens, screens.isMinimized(page), page === task.personMinimized, action != "hand_over" {
                // Minimized by the person while the bot drove (above): the command runs on it where it is.
                self.debugEvents.append("browser: kept minimized for \(action) (the person put it away)")
            } else if let screens, screens.isMinimized(page), !AgentBrowserSession.readOnlyActions.contains(action) {
                self.debugEvents.append("browser: maximized the minimized browser for \(action)")
                screens.maximize(page)
                for _ in 0 ..< 30 where screens.isMinimized(page) {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            if page !== task.browser {
                self.removeBar(task)
                self.removeCover(task)
            }
            task.browser = page
            self.showBar(task, on: page)
            // An instant page or a document on top has no web view: a new browser opens the address instead.
            if let webView = page.agentPageWebView {
                self.updateCover(task)
                return (webView, false)
            }
        }
        guard open, let controller = screens?.openBrowser(url: url ?? URL(string: "https://duckduckgo.com/")!) else {
            return nil
        }
        task.browser = controller
        for _ in 0 ..< 60 {
            if let webView = controller.agentPageWebView {
                self.showBar(task, on: controller)
                self.updateCover(task)
                return (webView, url != nil)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return controller.agentPageWebView.map { ($0, url != nil) }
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

    func agentPendingHTTPAuth(task: AgentTask) -> String? {
        guard let browser = task.browser else {
            return nil
        }
        return self.screens?.pendingHTTPAuth(on: browser)
    }

    func agentHandOver(task: AgentTask, command: AgentBrowserCommand, reason: String) -> Bool {
        guard let browser = task.browser else {
            return false
        }
        self.showBar(task, on: browser)
        task.handOver = (id: command.id, bot: command.botUserId, since: Date())
        task.cloudReturnExpected = self.cloud?.offersReturn(task) == true
        task.refusedWhilePersonHasPage = 0
        self.store.addPersonWait(RelayAgentBrowserStore.PersonWait(id: command.id, kind: "hand_over", bot: command.botUserId, channel: command.channelId, features: command.features, task: task.key.id))
        // The bot's own words for the person (`message`, contract v2 additive), else its reason, else a default.
        let message = command.string("message").flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? (command.string("reason").flatMap { $0.isEmpty ? nil : $0 })
            ?? "\(command.botName) needs you to finish something on this page. Tap Done when you're finished."
        task.handOverMessage = String(message.prefix(400))
        task.handOverIndex = command.int("index")
        task.doneURL = command.string("done_url")
        task.doneURLStart = browser.agentPageWebView?.url?.absoluteString
        // "I can't" only where the plugin knows the end state for it (0.8.2): an older one would turn it into "gave
        // the page back", and the bot would carry on as if it were done. Kept with the hand-over (the store), since it
        // is tapped after the command ended.
        task.handOverCanDecline = self.store.personWaits[command.id]?.canDecline ?? command.features.contains("handover_declined")
        task.handOverConfirm = AgentConfirm.parse(json: command.jsonArgs["confirm"])
        self.givePersonThePage(task, browser)
        task.bar?.showHandOver(reason: task.handOverMessage ?? reason, canDecline: task.handOverCanDecline, confirm: task.handOverConfirm, site: browser.agentPageWebView?.url?.host ?? "")
        self.startPersonTimer(task)
        self.updateCover(task)
        if self.offscreenActive, browser.agentPageApp == nil {
            if self.offscreenScreens?.isWatched(browser) == true {
                self.showRequestCard(task)
            } else {
                self.startAttention(task)
            }
        }
        self.updateKeepAwake(task)
        self.updatePresence()
        return true
    }

    func agentCloseBrowser(task: AgentTask) {
        self.removeBar(task)
        self.removeCover(task)
        // `close` as a bot's first command on its own app: the session has not taken the page yet (`agentWebView`
        // does that for every action that needs the page), and "closed the browser" closed nothing.
        let page = task.browser ?? (task.runningOnOwnApp ? self.screens?.topPage() : nil)
        if self.offscreenActive, page == nil || page?.agentPageApp == nil {
            // The task's own pages (staged, watched or on their way back) and the openers under them: the host closes
            // them all and lets them go.
            self.closeTaskPages(task, keepWatched: false)
        } else {
            page?.agentPageClose()
        }
        task.browser = nil
        // The site grants end with the bot's last page.
        if !self.botHasLivePage(task.bot.botUserId, except: task) {
            self.siteGrants[task.bot.botUserId] = nil
        }
        if task.personHas {
            self.endPersonControl(task, state: "browser_closed")
        }
        task.lastCommandEndedAt = nil
        self.updateKeepAwake(task)
        self.updatePresence()
    }

    func agentActivity(task: AgentTask, _ text: String) {
        // An empty line ends the command: the dock keeps the last step (without its "…"); the chip says it thinks.
        if text.isEmpty {
            task.bar?.update(activity: task.lastStep)
        } else {
            task.bar?.update(activity: text)
        }
        task.activity = text
        self.updatePresence()
    }

    /// The step a command takes, in the task's language and the chat's words (docs/relay-browser-v2.md, D2): the dock
    /// and the chip show it; its text goes beside the ring.
    func agentStep(task: AgentTask, _ activity: AgentBrowserActivity) -> String {
        let step = AgentStepPhrase.step(AgentActivity(action: activity.action, label: activity.label, value: activity.value, title: activity.title), language: self.language(task))
        task.lastStep = step.line
        task.stepIcon = step.icon
        if !step.quiet, task.steps.last != step.line {
            task.steps.append(step.line)
            if task.steps.count > 8 {
                task.steps.removeFirst(task.steps.count - 8)
            }
            task.bar?.update(steps: task.steps)
        }
        task.bar?.update(activity: step.line + "…")
        task.activity = step.text
        self.updatePresence()
        return step.text
    }

    // MARK: Language (docs/relay-browser-v2.md, D1 and review 9)

    /// Pins every agent string (tests and the DEBUG remote), whatever the conversation's language.
    public static var languageOverride: AgentLanguage?
    private static let rememberedLanguageKey = "relay.agent.language"

    /// The person's last conversation language with a bot (the start page and other chrome without a conversation).
    public static var rememberedLanguage: AgentLanguage? {
        return UserDefaults.standard.string(forKey: AgentBrowserSession.rememberedLanguageKey).flatMap(AgentLanguage.init(rawValue:))
    }

    /// Sets (or clears, nil) the remembered conversation language (the DEBUG remote, tests).
    public static func setRememberedLanguage(_ language: AgentLanguage?) {
        if let language {
            UserDefaults.standard.set(language.rawValue, forKey: AgentBrowserSession.rememberedLanguageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: AgentBrowserSession.rememberedLanguageKey)
        }
    }

    /// The chrome language when no conversation says it.
    /// Telegram's in-app language (Settings ▸ Language), set by the app: Relay's words follow it as Telegram's own do,
    /// so a screen never mixes Telegram's English with Relay's Russian (pipeline CHAT-001). Nil (the Relay Lab, tests):
    /// the conversation's language, as before.
    public static var telegramLanguage: AgentLanguage?

    public static var chromeLanguage: AgentLanguage {
        return AgentBrowserSession.languageOverride ?? AgentBrowserSession.telegramLanguage ?? AgentLanguage.resolve(progressLang: nil, texts: [], remembered: AgentBrowserSession.rememberedLanguage, preferredLanguages: Locale.preferredLanguages)
    }

    func language(_ task: AgentTask) -> AgentLanguage {
        if let override = AgentBrowserSession.languageOverride {
            return override
        }
        if let telegram = AgentBrowserSession.telegramLanguage {
            return telegram
        }
        if let language = task.language {
            return language
        }
        return AgentLanguage.resolve(progressLang: AgentLanguage.detectName(task.title)?.rawValue, texts: [], remembered: AgentBrowserSession.rememberedLanguage, preferredLanguages: Locale.preferredLanguages)
    }

    func strings(_ task: AgentTask) -> AgentStrings {
        return AgentStrings(self.language(task))
    }

    /// Latches the task's language from the first text of the conversation that tells it: the task's title, a hand-over
    /// message, an eval's purpose.
    func noteLanguage(_ task: AgentTask, _ command: AgentBrowserCommand) {
        guard task.language == nil else {
            return
        }
        // A plugin that knows the conversation's language says it (`lang`); else the conversation's own sentences (a
        // hand-over message, an eval's purpose); the task's title only when it is Russian (a Latin title is usually a
        // brand: "RTX 5070"). Never what it types: a search says nothing about the conversation.
        let said = command.string("lang").flatMap(AgentLanguage.init(rawValue:))
        let sentences: [String?] = [command.string("message"), command.string("reason"), command.string("purpose")]
        for language in [said, AgentLanguage.detectName(command.taskTitle)] + sentences.map({ AgentLanguage.detect($0) }) {
            if let language {
                task.language = language
                UserDefaults.standard.set(language.rawValue, forKey: AgentBrowserSession.rememberedLanguageKey)
                task.bar?.update(strings: AgentStrings(language))
                self.updatePresence()
                return
            }
        }
    }

    func agentInterruption(task: AgentTask) -> String? {
        if let id = task.runningCommand?.id, self.cancelledIds.contains(id) {
            task.cancelStoppedRun = true
            return "the bot cancelled this command"
        }
        if let running = task.executingEpoch, running != task.epoch {
            return task.endedBy == "closed" ? "the page was closed" : "the person stopped you"
        }
        if self.personHasPage(task) {
            return "the person took the page over"
        }
        if let bot = task.runningCommand?.botUserId, !self.allowedBots.contains(bot), !task.runningOnOwnApp {
            return "the person stopped you"
        }
        return nil
    }

    /// rc-3 BROW-073: the longest a command waits for the person's gesture on its page; then it acts anyway (a finger
    /// left resting on the screen must not stall the agent).
    static var personGestureMaxWait: TimeInterval = 15.0

    /// The person's gesture wins (BROW-073): while a finger is on the task's page (a drag of the browser sheet, a
    /// scroll of their own) or the sheet still settles after it, a command that moves the page waits. The agent is not
    /// paused and nothing is reported to the bot but the time taken. The page is the one the command will act on
    /// (`agentWebView`: the page on top, else the task's; offscreen, the task's own), and the wait ends 3 s before the
    /// command's deadline at the latest.
    @discardableResult
    func agentWaitForPersonGesture(task: AgentTask) async -> Bool {
        let deadline = task.runningCommand?.deadline ?? .distantFuture
        let limit = min(AgentBrowserSession.personGestureMaxWait, deadline.timeIntervalSinceNow - 3.0)
        let waited = await AgentBrowserSession.waitWhilePersonTouches(limit: limit, touching: {
            let page = self.offscreenActive ? task.browser : (self.screens?.topPage() ?? task.browser)
            return page?.agentPagePersonTouching ?? false
        }, stop: {
            return self.agentInterruption(task: task) != nil
        })
        if waited > 0.0 {
            let action = task.runningCommand?.action ?? "?"
            self.debugEvents.append("browser: \(action) waited \(Int(waited * 1000.0)) ms for the person's gesture")
        }
        return waited > 0.0
    }

    /// The wait itself: `touching` polled every 50 ms until it reads false, `stop` reads true, `limit` seconds pass or
    /// the Swift task is cancelled. Returns how long it waited (0: the finger was not down).
    static func waitWhilePersonTouches(limit: TimeInterval, touching: () -> Bool, stop: () -> Bool) async -> TimeInterval {
        let started = Date()
        var waited = false
        while touching(), !stop(), Date().timeIntervalSince(started) < limit {
            waited = true
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                break
            }
        }
        return waited ? max(0.001, Date().timeIntervalSince(started)) : 0.0
    }

    // MARK: AgentBrowserHost, the session's own (DEBUG tools and tests): the focus task, else the default task

    private func hostTask() -> AgentTask {
        return self.focusTask() ?? self.ensureTask(bot: "")
    }

    public func agentWebView(open: Bool, url: URL?) async -> WKWebView? {
        return await self.agentPageTarget(open: open, url: url)?.webView
    }

    public func agentPageTarget(open: Bool, url: URL?) async -> AgentBrowserTarget? {
        return await self.agentPageTarget(task: self.hostTask(), open: open, url: url)
    }

    public func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool {
        return self.agentHandOver(task: self.task(for: command), command: command, reason: reason)
    }

    public func agentCloseBrowser() {
        guard let task = self.focusTask() else {
            return
        }
        self.agentCloseBrowser(task: task)
        self.dropTaskIfDone(task)
    }

    public func agentInterruption() -> String? {
        return self.focusTask().flatMap { self.agentInterruption(task: $0) }
    }

    public func agentActivity(_ text: String) {
        if let task = self.focusTask() {
            self.agentActivity(task: task, text)
        }
    }

    public func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval {
        return await self.agentApproveEval(task: self.hostTask(), request)
    }

    public func agentConsole() -> [String]? {
        return self.focusTask()?.browser?.agentPageConsole()
    }

    public func agentPendingHTTPAuth() -> String? {
        return self.focusTask().flatMap { self.agentPendingHTTPAuth(task: $0) }
    }

    public func agentWaitForPersonGesture() async -> Bool {
        guard let task = self.focusTask() else {
            return false
        }
        return await self.agentWaitForPersonGesture(task: task)
    }

    public func agentWakeParkedPage() async -> Bool {
        guard let task = self.focusTask() else {
            return false
        }
        return await self.agentWakeParkedPage(task: task)
    }

    // MARK: The host's browser events (minimize, the browsing context)

    /// The task whose page `page` is (any page of its stack).
    func owner(of page: AgentPageHost) -> AgentTask? {
        return self.orderedTasks.first { $0.owns(page) }
    }

    /// A bot's command is acting on `page` now, and the person does not have it (the browsing context records the
    /// visit as the bot's).
    public func isBotDriving(_ page: AgentPageHost) -> Bool {
        return self.orderedTasks.contains { $0.executing && $0.browser === page && !$0.personHas }
    }

    /// Who drives `page` for the browsing context: the bot of the task it belongs to (its name and the task's title)
    /// while that bot has it (a page the person has is theirs); nil for the person's own browsing.
    public func botDriving(_ page: AgentPageHost) -> (bot: String, botName: String, title: String?)? {
        guard let task = self.owner(of: page), !task.personHas else {
            return nil
        }
        let driving = task.executing || (self.isAgentPage(page) && self.offscreenScreens?.isWatched(page) != true)
        guard driving else {
            return nil
        }
        return (task.bot.botUserId, task.botName, task.title)
    }

    /// The bot whose task `page` is (an offscreen task page), whoever has it now: a visit on it while the person has it
    /// stays that bot's for every other bot.
    public func taskPageOwner(_ page: AgentPageHost) -> (bot: String, botName: String, title: String?)? {
        guard self.isAgentPage(page), let task = self.owner(of: page) else {
            return nil
        }
        return (task.bot.botUserId, task.botName, task.title)
    }

    public var activeBotName: String {
        return self.focusTask()?.botName ?? "Agent"
    }

    /// The person minimized `page`. While a bot drives it (a command within the last task's gap), its next commands
    /// must not bring it back over what the person went to do (write in the chat, send /stop).
    public func personMinimized(_ page: AgentPageHost) {
        for task in self.orderedTasks where task.browser === page {
            if let last = task.lastDriveAt, Date().timeIntervalSince(last) < AgentBrowserSession.personMinimizedTaskGap {
                task.personMinimized = page
                self.debugEvents.append("browser: the person minimized it while the bot drove; kept minimized")
            }
        }
    }

    /// The person brought `page` back.
    public func personMaximized(_ page: AgentPageHost) {
        for task in self.orderedTasks where task.personMinimized === page {
            task.personMinimized = nil
        }
    }

    /// The person wrote to a bot: a new request. A page they put away during the last task comes back on top for the
    /// next one.
    public func personSentRequest() {
        for task in self.orderedTasks {
            task.personMinimized = nil
        }
    }

    /// A pause between two commands longer than this ends the task the person minimized the page during.
    static let personMinimizedTaskGap: TimeInterval = 30.0

    // MARK: The person has the page (hand-over, Take over)

    /// Whether the person has the task's page: the bot handed it over, or they took it. A page closed meanwhile ends
    /// it.
    func personHasPage(_ task: AgentTask) -> Bool {
        guard task.personHas else {
            return false
        }
        if task.browser == nil {
            self.endPersonControl(task, state: "browser_closed")
            return false
        }
        return true
    }

    /// A command that comes while the person has its task's page is refused at once (contract v2), naming the time
    /// the person has it, so the bot can wait for its end (the plugin tells it).
    func refuseWhilePersonHasPage(_ task: AgentTask, _ command: AgentBrowserCommand) {
        let wait: RelayAgentBrowserStore.PersonWait
        if let handOver = task.handOver, handOver.bot == command.botUserId {
            wait = RelayAgentBrowserStore.PersonWait(id: handOver.id, kind: "hand_over", bot: command.botUserId, channel: command.channelId, task: task.key.id)
        } else {
            let base = task.handOver?.id ?? task.takeOverId ?? UUID().uuidString
            wait = RelayAgentBrowserStore.PersonWait(id: "pc-\(base.prefix(36))-\(command.botUserId.prefix(8))", kind: "take_over", bot: command.botUserId, channel: command.channelId, task: task.key.id)
            self.store.addPersonWait(wait)
        }
        let detail = task.handOver != nil
            ? "the person is still doing what you handed the page over for; a message comes in this chat when they are done: wait for it"
            : "the person took the page over; a message comes in this chat when they give it back: wait for it (or ask them in the chat to tap Resume, «Продолжить», under the page)"
        var result = AgentBrowserResult.failure("person_in_control", detail)
        result.extra["handover_id"] = wait.id
        result.extra["handover_kind"] = wait.kind
        self.deliver(result, for: command)
        task.refusedWhilePersonHasPage += 1
        if task.takenOverSince != nil {
            task.bar?.showPersonHasPage(refused: task.refusedWhilePersonHasPage)
        }
    }

    /// The person takes the task's page (Take over): the running command finishes, later ones are refused until Give
    /// back.
    @discardableResult
    func takeOver(_ task: AgentTask) -> Bool {
        // While a transfer is in doubt neither side can give away the page.
        // Once it lands, taking control follows the remote Bring back path.
        guard !task.returningToCloud, self.cloud?.fenced[task.key.id] == nil,
              task.takenOverSince == nil, task.handOver == nil, let browser = task.browser else {
            return false
        }
        if task.bar == nil {
            self.showBar(task, on: browser)
        }
        task.takenOverSince = Date()
        task.takeOverId = "takeover-" + UUID().uuidString.lowercased()
        task.cloudReturnExpected = self.cloud?.offersReturn(task) == true
        // The page is the person's now: the bot's screenshot and indexes stop holding (tap_at, the review's item 2).
        task.executor.forgetPage()
        task.refusedWhilePersonHasPage = 0
        if task.executing {
            task.takenOverDuringRun = true
        }
        let waiting = task.queue
        task.queue.removeAll()
        if task.pausedByTouch {
            waiting.forEach { self.holdWhilePaused(task, $0) }
        } else {
            waiting.forEach { self.refuseWhilePersonHasPage(task, $0) }
        }
        self.givePersonThePage(task, browser)
        task.bar?.showPersonHasPage(refused: task.refusedWhilePersonHasPage)
        self.startPersonTimer(task)
        self.updateCover(task)
        self.updateKeepAwake(task)
        self.updatePresence()
        return true
    }

    @discardableResult
    func giveBackPage(_ task: AgentTask) -> Bool {
        guard task.takenOverSince != nil else { return false }
        return self.resumePersonPage(task)
    }

    @discardableResult
    func finishHandOver(_ task: AgentTask) -> Bool {
        guard task.handOver != nil else { return false }
        return self.resumePersonPage(task)
    }

    /// Keep the person in control while the server binds this exact wait
    /// to this device. A retry of an acknowledged request is idempotent.
    private func confirmOnDevice(_ task: AgentTask) {
        guard task.cloudReturnFailed, !task.returningToCloud, let wait = task.personReturnWait else { return }
        let state = task.cloudReturnDeclined && task.handOver != nil ? "declined" : "done"
        let fields: [String: Any] = [
            "state": state, "kind": task.handOver == nil ? "take_over" : "hand_over",
            "bot_user_id": task.bot.botUserId, "channel_id": task.channelId,
            "task": task.key.task, "device_id": self.store.deviceId, "local_only": true
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: fields) else { return }
        task.cloudReturnAttempt += 1
        let attempt = task.cloudReturnAttempt
        task.returningToCloud = true
        task.bar?.refreshCloudReturn()
        Task { @MainActor [weak self, weak task] in
            guard let self, let task else { return }
            let response = await self.plugin.request(method: "POST", path: "v2/handovers/\(wait)/end", body: body, timeout: 10.0)
            guard task.cloudReturnAttempt == attempt, task.personReturnWait == wait, task.personHas else { return }
            task.returningToCloud = false
            guard let response, response.status == 200,
                  let reply = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any],
                  reply["local_device"] as? String == self.store.deviceId,
                  reply["id"] as? String == wait, reply["state"] as? String == state,
                  reply["bot"] as? String == task.bot.botUserId, reply["channel"] as? String == task.channelId,
                  (reply["task"] as? String ?? "") == task.key.task else {
                task.cloudFallback = "local_unconfirmed"
                task.bar?.refreshCloudReturn()
                self.updatePresence()
                return
            }
            self.store.removePersonWait(wait)
            _ = self.resumePersonPage(task, here: true)
        }
    }

    /// Keep the person's wait open until the worker has restored the authenticated page. The only
    /// local fallback after a failed transfer is a separate choice, scoped to this page and wait.
    @discardableResult
    func resumePersonPage(_ task: AgentTask, here: Bool = false) -> Bool {
        guard let since = task.handOver?.since ?? task.takenOverSince, !task.returningToCloud,
              !here || task.cloudReturnFailed else { return false }
        let seconds = Int(Date().timeIntervalSince(since).rounded())
        let auto = task.endAuto
        let pending = task.pendingTakeBack
        task.pendingTakeBack = nil
        task.endAuto = nil
        let declined = task.cloudReturnDeclined
        let finalState = declined ? "declined" : "done"
        let summary: String
        if declined {
            summary = "The person declined this request. Do not retry the step or treat this as approval."
        } else if let confirm = task.handOverConfirm {
            summary = "The person allowed it once: \(confirm.title) Go ahead with exactly that step, nothing more."
        } else if task.handOver == nil {
            summary = "The person took the page for \(seconds)s and gave it back; the page may have changed."
        } else if auto == "done_url" {
            summary = "The person had the page for \(seconds)s and it reached the address you gave (done_url)."
        } else if auto == "agent" {
            summary = "The person had the page for \(seconds)s; you took it back (take_back)."
        } else {
            summary = "The person had the page for \(seconds)s and tapped Done; the page may have changed."
        }

        if !here, task.cloudReturnExpected || self.cloud?.offersReturn(task) == true {
            task.cloudReturnExpected = true
            // A Take Over may have no command or server wait yet. Persist it
            // even when we fail locally before sending a commit.
            if task.handOver == nil, let wait = task.personReturnWait {
                self.store.addPersonWait(RelayAgentBrowserStore.PersonWait(id: wait, kind: "take_over", bot: task.bot.botUserId, channel: task.channelId, task: task.key.id))
            }
            task.cloudReturnAttempt += 1
            let attempt = task.cloudReturnAttempt
            let receipt = UUID().uuidString
            let origin: CloudTransferDiagnostics.Code
            if task.cloudReturnFailed { origin = .retry }
            else if auto == "agent" { origin = .agent }
            else if auto != nil { origin = .automatic }
            else { origin = .manual }
            task.cloudReturnFailed = false
            let finish: @MainActor (Bool) -> Void = { [weak self, weak task] verified in
                guard let self, let task, task.cloudReturnAttempt == attempt, task.personHas else {
                    pending?(false)
                    return
                }
                if verified {
                    let held = self.takeHeldCommands(task)
                    task.deferPersonWaits = true
                    self.endPersonControl(task, state: finalState)
                    task.deferPersonWaits = false
                    for wait in task.deferredWaits {
                        self.endPersonWait(wait.wait, state: wait.state, auto: auto)
                        self.store.removePersonWait(wait.wait.id)
                        self.endingWaits.remove(wait.wait.id)
                    }
                    task.deferredWaits.removeAll()
                    for command in held {
                        self.deliver(.failure("taken_over", "the page moved to the cloud; read it again"), for: command)
                    }
                    task.giveBack = nil
                    self.resetPersonInput(task)
                } else {
                    task.cloudReturnFailed = true
                    task.doneURL = nil
                    task.cloudFallback = task.cloudFallback ?? "cloud_unavailable"
                    task.bar?.refreshCloudReturn()
                }
                self.updateCover(task)
                self.updatePresence()
                pending?(verified)
            }
            let reason = self.cloud?.returnBlock(task, explicit: auto == nil || auto == "agent")
            guard let cloud = self.cloud, reason == nil, task.personReturnWait != nil else {
                let code = reason ?? (self.cloud == nil ? .disabled : .userControl)
                CloudTransferDiagnostics.record(receipt, .start, origin)
                CloudTransferDiagnostics.record(receipt, .eligibility, code)
                CloudTransferDiagnostics.record(receipt, .finish, .failed)
                finish(false)
                return true
            }
            cloud.returnToCloud(task, note: String(summary.prefix(400)), receipt: receipt, origin: origin, then: finish)
            task.bar?.refreshCloudReturn()
            return true
        }
        guard !task.cloudReturnFailed || here else { pending?(false); return false }
        let held = self.takeHeldCommands(task)
        self.endPersonControl(task, state: finalState, localOnly: here)
        self.resetPersonInput(task)
        task.giveBack = (note: summary, seconds: seconds)
        task.bar?.showDriving()
        self.updateCover(task)
        task.queue.insert(contentsOf: held, at: 0)
        pending?(false)
        self.runNext(task)
        return true
    }

    /// I can't, on the request card: the hand-over ends (`declined`; `done` on a plugin before 0.8.2) and the bot's
    /// next result says so.
    @discardableResult
    func declineHandOver(_ task: AgentTask) -> Bool {
        guard !task.returningToCloud, !task.cloudReturnFailed, let handOver = task.handOver else {
            return false
        }
        if task.cloudReturnExpected || self.cloud?.offersReturn(task) == true {
            task.cloudReturnDeclined = true
            return self.resumePersonPage(task)
        }
        let seconds = Int(Date().timeIntervalSince(handOver.since).rounded())
        let confirm = task.handOverConfirm
        let returning = self.cloud?.shouldReturn(task) == true
        task.deferPersonWaits = returning
        self.endPersonControl(task, state: "declined")
        task.deferPersonWaits = false
        self.resetPersonInput(task)
        if let confirm {
            task.giveBack = (note: "The person declined: \(confirm.title) Do not do it; ask them in the chat what they want instead.", seconds: seconds)
        } else {
            task.giveBack = (note: "The person had the page for \(seconds)s and tapped I can't: they could not do what you asked. Ask them in the chat what went wrong; do not retry the same thing.", seconds: seconds)
        }
        task.bar?.showDriving()
        self.updateCover(task)
        if returning, let cloud = self.cloud {
            cloud.finishPersonPart(task)
        } else {
            self.runNext(task)
        }
        return true
    }

    // The person's controls without a task named (the bar, the DEBUG remotes, the Lab): the focus task, or the task
    // that has what is asked for.

    @discardableResult
    public func takeOver(task id: String? = nil) -> Bool {
        guard let task = self.task(id: id) ?? self.focusTask() else {
            return false
        }
        return self.takeOver(task)
    }

    @discardableResult
    public func giveBackPage(task id: String? = nil) -> Bool {
        guard let task = self.task(id: id) ?? self.orderedTasks.first(where: { $0.takenOverSince != nil }) else {
            return false
        }
        return self.giveBackPage(task)
    }

    @discardableResult
    public func finishHandOver(task id: String? = nil) -> Bool {
        guard let task = self.task(id: id) ?? self.handOverTask() else {
            return false
        }
        return self.finishHandOver(task)
    }

    @discardableResult
    public func declineHandOver(task id: String? = nil) -> Bool {
        guard let task = self.task(id: id) ?? self.handOverTask() else {
            return false
        }
        return self.declineHandOver(task)
    }

    /// The hand-over the person is most likely answering: the watched task's, else the oldest.
    private func handOverTask() -> AgentTask? {
        if let watched = self.watchedTask(), watched.handOver != nil {
            return watched
        }
        return self.orderedTasks.filter { $0.handOver != nil }.min { ($0.handOver?.since ?? .distantPast) < ($1.handOver?.since ?? .distantPast) }
    }

    /// Ends the person's time with the task's page and every hand-over a bot waits on for that task (`done`,
    /// `stopped`, `browser_closed`, `declined`).
    func endPersonControl(_ task: AgentTask, state: String, localOnly: Bool = false) {
        task.cloudReturnAttempt += 1
        task.cloudReturnFailed = false
        task.cloudReturnExpected = false
        task.cloudReturnDeclined = false
        // Whatever the person did meanwhile, the bot's screenshot and indexes are from before it.
        task.executor.forgetPage()
        task.handOver = nil
        task.takenOverSince = nil
        task.takeOverId = nil
        task.refusedWhilePersonHasPage = 0
        task.personHeldUnwatchedSince = nil
        task.pausedByTouch = false
        task.personTimer?.invalidate()
        task.personTimer = nil
        if state != "done", !task.heldCommands.isEmpty {
            let held = self.takeHeldCommands(task)
            held.forEach { self.deliver(.failure(state == "stopped" ? "stopped" : "no_browser", "the person \(state == "stopped" ? "stopped you" : "closed the page") while your command waited"), for: $0) }
        }
        let waits = task.deferPersonWaits
            ? self.store.personWaits(task: task.key.id, excluding: self.endingWaits)
            : self.store.personWaits(task: task.key.id, excluding: self.endingWaits).map { wait -> RelayAgentBrowserStore.PersonWait in
                self.store.removePersonWait(wait.id)
                return wait
            }
        for wait in waits {
            // "I can't" is the hand-over's own answer, where its plugin knows it; any other wait ends done.
            let ended = state == "declined" && !(wait.kind == "hand_over" && wait.canDecline) ? "done" : state
            if task.deferPersonWaits {
                // Cloud-first: told once the page's return is committed (AgentSessionCloud.finishPersonPart). It stays in
                // the store meanwhile, so a relaunch still ends it (app_lost); no other end takes it twice.
                self.endingWaits.insert(wait.id)
                task.deferredWaits.append((wait: wait, state: ended))
            } else {
                self.endPersonWait(wait, state: ended, localOnly: localOnly)
            }
        }
        task.handOverMessage = nil
        task.handOverIndex = nil
        task.handOverConfirm = nil
        if let page = task.personControlPage {
            task.personControlPage = nil
            self.offscreenScreens?.setPersonHasPage(page, false)
        }
        self.stopAttention(task)
        self.removeRequestCard(task)
        self.updateKeepAwake(task)
        self.updatePresence()
    }

    /// `POST /v2/handovers/{id}/end`, again while the network fails (for up to ten minutes).
    func endPersonWait(_ wait: RelayAgentBrowserStore.PersonWait, state: String, auto: String? = nil, localOnly: Bool = false) {
        let plugin = self.plugin
        var fields: [String: Any] = ["state": state, "kind": wait.kind, "bot_user_id": wait.bot, "channel_id": wait.channel, "device_id": self.store.deviceId]
        if let key = wait.task.flatMap(AgentTaskKey.init(id:)), key.bot == wait.bot {
            fields["task"] = key.task
            if localOnly { fields["local_only"] = true }
        }
        if let auto {
            // cloud-first: ended without the person's tap (done_url, the agent's take_back)
            fields["auto"] = auto
        }
        let body = try? JSONSerialization.data(withJSONObject: fields)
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

    /// Every second while the person has the task's page: a closed page ends it, and a person-held page nobody watched
    /// for `personHeldLimit` ends as if the person closed it (a forgotten hand-over cannot keep the phone full).
    func startPersonTimer(_ task: AgentTask) {
        guard task.personTimer == nil else {
            return
        }
        task.personTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak task] _ in
            MainActor.assumeIsolated {
                guard let self, let task else { return }
                guard self.personHasPage(task) else { return }
                guard self.offscreenActive, let page = task.browser, page.agentPageApp == nil else { return }
                if self.offscreenScreens?.isWatched(page) == true {
                    task.personHeldUnwatchedSince = nil
                    return
                }
                let since = task.personHeldUnwatchedSince ?? Date()
                task.personHeldUnwatchedSince = since
                if Date().timeIntervalSince(since) >= self.personHeldLimit {
                    self.debugEvents.append("task \(task.key.id): the person held the page unwatched for \(Int(self.personHeldLimit))s; closed")
                    self.endPersonControl(task, state: "browser_closed")
                    self.closeTaskPages(task, keepWatched: false)
                    self.updatePresence()
                    self.dropTaskIfDone(task)
                }
            }
        }
    }

    // MARK: Cover

    /// Up while a command acts on the task's page, except while the person has it (Take over, a hand-over); a Take over
    /// during the command keeps it up until the command returns (it stops before acting: docs/relay-browser-v2.md,
    /// review 1), so the person's touches never race it. A tap on it pauses the agent (D4).
    func updateCover(_ task: AgentTask) {
        self.updateGlow(task)
        let wanted = task.executing && (!task.personHas || task.takenOverDuringRun)
        guard wanted, let webView = task.browser?.agentPageWebView else {
            self.removeCover(task)
            return
        }
        if let cover = task.cover, cover.superview === webView {
            return
        }
        self.removeCover(task)
        let cover = RelayAgentBrowserCover(frame: webView.bounds, botName: task.botName, strings: self.strings(task))
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.onTap = { [weak self, weak task] in
            guard let self, let task else { return }
            self.pauseByTouch(task)
        }
        webView.addSubview(cover)
        task.cover = cover
    }

    // MARK: The glow (docs/relay-browser-v2.md, 2.3)

    /// Around the task's page while the agent drives it (a command runs or ran in the last 20 s; purple) or needs the
    /// person (a hand-over; orange); none while the person has the page otherwise, or on a bot's app.
    func updateGlow(_ task: AgentTask) {
        let mode: RelayAgentPageGlow.Mode?
        if task.handOver != nil {
            // A question to allow a step is the agent's own (purple); a hand-over needs the person (orange).
            mode = task.handOverConfirm != nil ? .driving : .needsYou
        } else if task.personHas || task.bar?.mode == .done {
            mode = nil
        } else if task.executing || task.runningCommand != nil || (task.lastCommandEndedAt.map { Date().timeIntervalSince($0) < 20.0 } ?? false) {
            mode = .driving
        } else {
            mode = nil
        }
        guard let mode, let page = task.browser, page.agentPageApp == nil, let webView = page.agentPageWebView else {
            task.glow?.removeFromSuperview()
            task.glow = nil
            return
        }
        if let glow = task.glow, glow.superview === webView {
            glow.set(mode: mode)
            return
        }
        task.glow?.removeFromSuperview()
        let glow = RelayAgentPageGlow(frame: webView.bounds)
        glow.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glow.set(mode: mode)
        // Under the cover (which takes the taps), over the page.
        if let cover = task.cover, cover.superview === webView {
            webView.insertSubview(glow, belowSubview: cover)
        } else {
            webView.addSubview(glow)
        }
        task.glow = glow
        // The purple glow goes on its own once the agent has been quiet for a while.
        if mode == .driving {
            DispatchQueue.main.asyncAfter(deadline: .now() + 21.0) { [weak self, weak task] in
                guard let self, let task else { return }
                self.updateGlow(task)
            }
        }
    }

    // MARK: Touch pauses the agent (docs/relay-browser-v2.md, D4; review 5 and 6)

    /// A tap on the task's page: the agent pauses and the page is the person's («Страница у вас · Продолжить»). Only
    /// while the task is live (a command runs or ran within `keepAwakeGap`), never while a consent or code question is
    /// up, on a bot's app, or when the person already has the page.
    @discardableResult
    func pauseByTouch(_ task: AgentTask) -> Bool {
        guard !task.personHas, let browser = task.browser, browser.agentPageApp == nil, !self.hasPrompt(of: task) else {
            return false
        }
        let live = task.executing || task.runningCommand != nil || !task.queue.isEmpty || (task.lastCommandEndedAt.map { Date().timeIntervalSince($0) < self.keepAwakeGap } ?? false)
        guard live else {
            return false
        }
        task.pausedByTouch = true
        guard self.takeOver(task) else {
            task.pausedByTouch = false
            return false
        }
        if let webView = browser.agentPageWebView {
            let page = AgentPage(webView: webView)
            Task { @MainActor in
                await page.hidePointer()
            }
        }
        self.debugEvents.append("task \(task.key.id): paused by a touch on the page")
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }

    /// The tap recognizer on the task's web view (between commands; the cover takes taps during one).
    /// The DEBUG remote and the Lab: as if the person tapped the task's page.
    @discardableResult
    public func pauseByTouch(task id: String?) -> Bool {
        guard let task = self.task(id: id) ?? self.focusTask() else {
            return false
        }
        return self.pauseByTouch(task)
    }

    func installTouchPause(_ task: AgentTask) {
        guard let webView = task.browser?.agentPageWebView, task.browser?.agentPageApp == nil else {
            self.removeTouchPause(task)
            return
        }
        if let pause = task.touchPause, pause.view === webView {
            return
        }
        self.removeTouchPause(task)
        task.touchPause = AgentTouchPause(view: webView) { [weak self, weak task] in
            guard let self, let task else { return }
            self.pauseByTouch(task)
        }
    }

    func removeTouchPause(_ task: AgentTask) {
        task.touchPause?.remove()
        task.touchPause = nil
    }

    /// A command that came while a touch paused the agent: it waits up to `pauseHold` (within its own deadline) for
    /// «Продолжить», then is refused as any command while the person has the page.
    static var pauseHold: TimeInterval = 15.0

    func holdWhilePaused(_ task: AgentTask, _ command: AgentBrowserCommand) {
        task.heldCommands.append(command)
        self.debugEvents.append("task \(task.key.id): \(command.action) held while paused by touch")
        // Each command its own wait, within its own deadline (a later one never extends an earlier one's).
        let wait = max(0.5, min(AgentBrowserSession.pauseHold, command.deadline.timeIntervalSinceNow - 3.0))
        let id = command.id
        task.heldTimers[id] = Foundation.Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self, weak task] _ in
            MainActor.assumeIsolated {
                guard let self, let task else { return }
                task.heldTimers[id] = nil
                guard let index = task.heldCommands.firstIndex(where: { $0.id == id }) else { return }
                let held = task.heldCommands.remove(at: index)
                if self.personHasPage(task) {
                    self.refuseWhilePersonHasPage(task, held)
                } else {
                    task.queue.append(held)
                    self.runNext(task)
                }
            }
        }
    }

    /// The held commands leave the hold (resumed, stopped, closed): their timers go.
    func takeHeldCommands(_ task: AgentTask) -> [AgentBrowserCommand] {
        let held = task.heldCommands
        task.heldCommands.removeAll()
        task.heldTimers.values.forEach { $0.invalidate() }
        task.heldTimers.removeAll()
        return held
    }

    func removeCover(_ task: AgentTask) {
        task.cover?.removeFromSuperview()
        task.cover = nil
    }

    // MARK: Bar

    func showBar(_ task: AgentTask, on browser: AgentPageHost) {
        if browser.agentPageApp != nil {
            // A bot app is the person's own tool: no bar over it (commands still raise the cover while they run).
            return
        }
        let name = task.label
        if let bar = task.bar, bar.superview === browser.agentPageContainerView {
            bar.update(name: name)
            return
        }
        if let bar = task.bar, bar.isDocked, bar.superview != nil, task.dockedOn === browser {
            bar.update(name: name)
            return
        }
        self.removeBar(task)
        // Offscreen off, tasks share the visible browser: one bar on a page, the running task's.
        for other in self.orderedTasks where other !== task && (other.bar?.superview === browser.agentPageContainerView || other.dockedOn === browser) {
            self.removeBar(other)
        }
        let bar = RelayAgentBrowserBar(name: name, strings: self.strings(task))
        task.urlObservation = browser.agentPageWebView?.observe(\.url, options: [.new]) { [weak self, weak task] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let task {
                        self?.updateCodeGrantOnBar(task)
                    }
                }
            }
        }
        bar.onStop = { [weak self, weak task] forget in
            guard let self, let task else { return }
            if forget {
                self.stopBot(task.bot.botUserId, forget: true)
            } else {
                self.stop(task)
            }
        }
        bar.cloudUpload = { [weak task] in
            guard let task, task.returningSnapshot != nil else { return nil }
            return task.uploadPercent ?? -1
        }
        bar.returnState = { [weak self, weak task] in
            guard let self, let task, task.personHas else { return .local }
            if task.returningToCloud { return .sending }
            if task.cloudReturnFailed {
                switch task.cloudFallback {
                case "refused", "login_required": return .unverified
                case "snapshot_size": return .tooLarge
                case "snapshot_rate": return .limited
                case "local_unconfirmed": return .localUnconfirmed
                case "snapshot_changed": return .changed
                case "snapshot_incomplete": return .incomplete
                case "snapshot_connection": return .connection
                case "snapshot_busy": return .busy
                default: return .failed
                }
            }
            if self.cloud?.offersReturn(task) == true { task.cloudReturnExpected = true }
            return task.cloudReturnExpected ? .offered : .local
        }
        bar.onReturnDecision = { [weak self, weak task] here in
            guard let self, let task, task.cloudReturnFailed else { return }
            if here { self.confirmOnDevice(task) } else { self.resumePersonPage(task) }
        }
        bar.onDone = { [weak self, weak task] in
            guard let self, let task else { return }
            self.finishHandOver(task)
        }
        bar.onTakeOver = { [weak self, weak task] in
            guard let self, let task else { return }
            self.takeOver(task)
        }
        bar.onGiveBack = { [weak self, weak task] in
            guard let self, let task else { return }
            self.giveBackPage(task)
        }
        bar.onMinimize = { [weak self] in
            self?.unwatchAgentPage()
        }
        bar.onCant = { [weak self, weak task] in
            guard let self, let task else { return }
            self.declineHandOver(task)
        }
        bar.onClosePage = { [weak self, weak task] in
            guard let self, let task, let page = task.browser else { return }
            self.removeBar(task)
            page.agentPageClose()
        }
        bar.onOpenChat = { [weak self, weak task] in
            guard let self, let task else { return }
            if self.offscreenActive, let page = task.browser, self.offscreenScreens?.isWatched(page) == true {
                self.unwatchAgentPage()
            }
            AgentBrowserSession.openChat?(self, task.channelId)
        }
        bar.showsMinimize = self.offscreenActive
        bar.update(subtitle: self.dockSubtitle(task))
        if !task.lastStep.isEmpty {
            bar.update(activity: task.lastStep)
        }
        bar.update(steps: task.steps)
        let bot = task.bot.botUserId
        Task { @MainActor [weak self, weak bar] in
            guard let image = await self?.presenceHost?.botAvatar(botUserId: bot) else { return }
            bar?.setAvatar(image)
        }
        // Docked under the page (docs/relay-browser-v2.md, D3): the page gets shorter instead of covered. A page that
        // cannot dock gets the floating bar over the toolbar, as before.
        bar.isDocked = true
        if browser.agentPageSetAccessory(bar) {
            task.dockedOn = browser
            bar.onHeightChange = { [weak browser] in
                browser?.agentPageAccessoryNeedsLayout()
            }
        } else {
            bar.isDocked = false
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
        }
        task.bar = bar
        self.installTouchPause(task)
        bar.update(forgettable: self.permissions.alwaysAllowed.contains(task.bot.botUserId))
        if task.takenOverSince != nil {
            bar.showPersonHasPage(refused: task.refusedWhilePersonHasPage)
        } else if task.handOver != nil {
            bar.showHandOver(reason: task.handOverMessage ?? "", canDecline: task.handOverCanDecline, confirm: task.handOverConfirm, site: browser.agentPageWebView?.url?.host ?? "")
        }
        if task.requestCard != nil {
            bar.isHidden = true
        }
        self.updateCodeGrantOnBar(task)
    }

    /// «Виталик · DNS · корзина · на телефоне» (or «в облаке»).
    func dockSubtitle(_ task: AgentTask) -> String {
        let strings = self.strings(task)
        // A bar is only ever on the device's own page: a task in the cloud shows the person "Use here" instead.
        return "\(task.label) · \(strings.onThisDevice(isPad: UIDevice.current.userInterfaceIdiom == .pad))"
    }

    func removeBar(_ task: AgentTask) {
        task.urlObservation = nil
        if let page = task.dockedOn {
            _ = page.agentPageSetAccessory(nil)
            task.dockedOn = nil
        }
        task.bar?.removeFromSuperview()
        task.bar = nil
        task.glow?.removeFromSuperview()
        task.glow = nil
        self.removeTouchPause(task)
    }

    // MARK: Stop

    /// Stop on one task (docs/relay-agent-tasks.md, "Permission and Stop"): its queue and running command answer
    /// `stopped`, its hand-over ends `stopped`, its pages close (a watched page stays as the person's own browser), its
    /// keep-awake goes. The bot is then marked: its other tasks go on, but any new page asks again and its code is not
    /// trusted; the mark is saved (`askNextTime`) when this was its last live task.
    func stop(_ task: AgentTask) {
        let bot = task.bot.botUserId
        self.epochCounter += 1
        task.epoch = self.epochCounter
        task.endedBy = "stopped"
        self.denyPrompts(task: task)
        let waiting = task.queue
        task.queue.removeAll()
        for command in waiting {
            self.deliver(.failure("stopped", "the person stopped the agent"), for: command)
        }
        self.endPersonControl(task, state: "stopped")
        task.giveBack = nil
        self.removeBar(task)
        self.removeCover(task)
        if self.offscreenActive {
            // A page the person is looking at stays, as their own browser now; the rest close.
            self.closeTaskPages(task, keepWatched: true)
        } else {
            task.browser = nil
        }
        task.lastCommandEndedAt = nil
        self.updateKeepAwake(task)
        let othersLive = self.tasks.values.contains { $0 !== task && $0.bot.botUserId == bot && ($0.browser != nil || $0.runningCommand != nil) }
        if othersLive {
            self.stopMarked.insert(bot)
        } else {
            self.stopMarked.remove(bot)
            self.allowedBots.remove(bot)
            self.siteGrants[bot] = nil
        }
        // Saved at once, also while the bot's other tasks go on: the mark lives in memory, and after a relaunch (no
        // task survives one) the saved askNextTime is what makes its next page ask. Its running tasks are not affected:
        // they are allowed already, and only a new page asks.
        var updated = self.permissions
        if updated.alwaysAllowed.contains(bot), !updated.askNextTime.contains(bot) {
            updated.askNextTime.append(bot)
        }
        self.savePermissions(updated)
        self.debugEvents.append("stop: task \(task.key.id)\(othersLive ? " (the bot's other tasks go on; it asks before a new page)" : "")")
        self.updatePresence()
        self.dropTaskIfDone(task)
    }

    /// Stop all of a bot's tasks (`forget`: and its saved permission).
    func stopBot(_ bot: String, forget: Bool) {
        for task in self.orderedTasks where task.bot.botUserId == bot {
            self.stop(task)
        }
        var updated = self.permissions
        if forget {
            updated.alwaysAllowed.removeAll { $0 == bot }
            updated.askNextTime.removeAll { $0 == bot }
        } else if updated.alwaysAllowed.contains(bot), !updated.askNextTime.contains(bot) {
            updated.askNextTime.append(bot)
        }
        self.savePermissions(updated)
        self.stopMarked.remove(bot)
        self.allowedBots.remove(bot)
        self.siteGrants[bot] = nil
        self.updatePresence()
    }

    /// Stop all (the list's footer, the DEBUG remote's `stop`): every task of every bot loses its page until the
    /// person allows the bot again, and the next command asks again even if the bot is always allowed (`forget` also
    /// drops that saved permission). Waiting commands are answered, and hand-overs end as `stopped`.
    public func stop(forget: Bool) {
        var bots = self.allowedBots.union(self.knownBots)
        for task in self.orderedTasks {
            bots.insert(task.bot.botUserId)
        }
        bots.remove("")
        var updated = self.permissions
        if forget {
            updated.alwaysAllowed.removeAll { bots.contains($0) }
            updated.askNextTime.removeAll { bots.contains($0) }
        } else {
            for bot in bots where updated.alwaysAllowed.contains(bot) && !updated.askNextTime.contains(bot) {
                updated.askNextTime.append(bot)
            }
        }
        for task in self.orderedTasks {
            self.stop(task)
        }
        self.cloudStopAll()
        self.denyAllPrompts()
        self.savePermissions(updated)
        self.allowedBots.removeAll()
        self.siteGrants.removeAll()
        self.stopMarked.removeAll()
        self.updatePresence()
    }

    /// Stop of one task by key (`<bot>/<task>`), or of the focus task.
    @discardableResult
    public func stop(task id: String?) -> Bool {
        guard let task = self.task(id: id) ?? self.focusTask() else {
            return false
        }
        self.stop(task)
        return true
    }

    // MARK: Answers from outside the sheets (debug remotes)

    /// Answers the permission question as its buttons do (the oldest one up); false when none is up.
    @discardableResult
    public func answerConsent(_ answer: RelayAgentConsentAnswer) -> Bool {
        guard let prompt = self.consentPrompts.values.min(by: { $0.since < $1.since }) else {
            return false
        }
        // As the alert's button: the oldest question is the one up; its alert goes.
        self.answerConsentPrompt(bot: prompt.bot, answer)
        return true
    }

    /// Answers the code question shown (the first queued) as its buttons do; false when none is up.
    @discardableResult
    public func answerEval(_ answer: RelayAgentEvalAnswer) -> Bool {
        guard let prompt = self.evalPrompts.first else {
            return false
        }
        if let sheet = prompt.sheet {
            sheet.answer(answer)
        } else {
            // The card (offscreen): as Review then the answer, or Don't Allow.
            self.resolveEval(prompt, answer)
        }
        return true
    }

    /// The session's state (the DEBUG remotes' `state`). The single-page fields describe the focus task (the watched
    /// one, else the front one); `tasks` lists every task.
    public func debugState() -> [String: Any] {
        let focus = self.focusTask()
        let running = self.orderedTasks.first { $0.runningCommand != nil }
        var state: [String: Any] = [
            "allowedBots": Array(self.allowedBots),
            "alwaysAllowedBots": self.permissions.alwaysAllowed,
            "trustedBots": self.allowedBots.filter { self.isTrusted($0) }.sorted(),
            "stopMarkedBots": self.stopMarked.sorted(),
            "evalAllowedSites": self.evalAllowedSites ?? [],
            "askNextTime": self.permissions.askNextTime,
            "running": running != nil,
            "runningAction": (focus?.runningCommand ?? running?.runningCommand)?.action ?? "",
            "queued": self.orderedTasks.reduce(0) { $0 + $1.queue.count },
            "consentVisible": !self.consentPrompts.isEmpty,
            "evalPromptVisible": !self.evalPrompts.isEmpty,
            "evalPromptsQueued": self.evalPrompts.count,
            "siteGrants": self.siteGrants.mapValues { Array($0).sorted() },
            "evalLog": self.evalLog,
            "handedOver": self.orderedTasks.contains { $0.handOver != nil },
            "handOverId": (self.handOverTask()?.handOver?.id) ?? "",
            "takenOver": self.orderedTasks.contains { $0.takenOverSince != nil },
            "coverVisible": self.orderedTasks.contains { $0.cover?.superview != nil },
            "browserOpen": self.orderedTasks.contains { $0.browser != nil },
            "deviceId": self.store.deviceId,
            "pending": self.store.pending.mapValues { $0.phase.rawValue },
            "personWaits": self.store.personWaits.mapValues { $0.kind },
            "personWaitTasks": self.store.personWaits.mapValues { $0.task ?? "" },
            "cancelled": Array(self.cancelledIds),
            "events": self.debugEvents,
            "commandLog": self.commandLog,
            "appActive": AgentPage.isAppActive(),
            "bar": focus?.bar.map { $0.debugText } ?? ""
        ]
        if let webView = focus?.browser?.agentPageWebView {
            state["url"] = webView.url?.absoluteString ?? ""
            state["title"] = webView.title ?? ""
            if webView.window != nil {
                state["webViewFrame"] = NSCoder.string(for: webView.convert(webView.bounds, to: nil))
            }
        }
        // How the docked panel is composited (the done card showed the page through it): its alpha up the hierarchy,
        // its frame, and what lies over it in its superview.
        if let bar = focus?.bar, bar.window != nil {
            var alpha: CGFloat = 1.0
            var view: UIView? = bar
            while let current = view {
                alpha *= current.alpha
                view = current.superview
            }
            var info: [String: Any] = ["effectiveAlpha": Double(alpha), "alpha": Double(bar.alpha), "presentationOpacity": Double(bar.layer.presentation()?.opacity ?? -1.0),
                                       "frame": NSCoder.string(for: bar.convert(bar.bounds, to: nil)), "background": bar.backgroundColor.map { "\($0.resolvedColor(with: bar.traitCollection))" } ?? "nil"]
            if let superview = bar.superview, let index = superview.subviews.firstIndex(of: bar) {
                info["above"] = superview.subviews[(index + 1)...].filter { !$0.isHidden && $0.alpha > 0.01 && $0.frame.intersects(bar.frame) }.map { "\(type(of: $0)) alpha \($0.alpha) \(NSCoder.string(for: $0.frame))" }
            }
            state["barLayer"] = info
        }
        if let prompt = self.consentPrompts.values.min(by: { $0.since < $1.since }) {
            state["consentPrompt"] = prompt.alert?.debugText ?? ""
            state["consentAlertShown"] = prompt.alert != nil
            state["consentWaiters"] = prompt.waiters.map { $0.id }
        }
        if let prompt = self.evalPrompts.first {
            state["evalPrompt"] = prompt.sheet?.debugText ?? prompt.card?.debugText ?? ""
        }
        state.merge(self.offscreenDebugState()) { _, new in new }
        state.merge(self.tasksDebugState()) { _, new in new }
        return state
    }
}

extension AgentBrowserCommand {
    /// The bot's display name, else its username.
    var botName: String {
        return self.botDisplayName.isEmpty ? self.botUsername : self.botDisplayName
    }
}
