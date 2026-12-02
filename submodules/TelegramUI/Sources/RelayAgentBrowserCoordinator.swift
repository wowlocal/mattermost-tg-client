import Foundation
import UIKit
import WebKit
import SwiftSignalKit
import Display
import TelegramCore
import AccountContext
import BrowserUI
import MattermostSync
import RelayAgentBrowser
import RelayApps
import RelayAppsCore
#if DEBUG
import MattermostUI
#endif

/// Relay Agent Browser (`docs/relay-agent-browser.md`): a bot's commands from the `org.relaychat.browser` plugin,
/// run in the in-app browser after the person allows that bot, one at a time, with a bar on the page that says who is
/// driving and lets the person take the page over or stop the agent. While a command runs, a cover over the page keeps
/// the person's touches from racing it. JavaScript a bot wrote (`eval`) also needs the person's answer in a sheet,
/// for each run or for the site until the browser closes.
///
/// The page may also be a bot app (`RelayAppScreen`, `relayapp://<id>`): the coordinator keeps whichever page screen
/// is on top (`AgentPageHost`), so the browser tools work on apps too. A bot needs no permission on its own app, and
/// its `eval` runs there without a sheet; app commands (`app_open`, `app_report`: the load report a push waits for)
/// run without one too. Bot apps themselves live in RelayApps.
///
/// Contract v2 (plugin 0.4.0): a command runs only after this device claimed it (the ack), its result is posted
/// again until the deadline, the phase of every claimed command is saved so a relaunch can say what was lost
/// (`app_restarted`), and while the person has the page (a hand-over or Take over) commands are refused at once
/// (`person_in_control`). A hand-over does not hold the bot's command: its end (Done, Give back after a refusal,
/// Stop, a closed browser, a relaunch) is posted to the plugin, which tells the bot.
@MainActor
final class RelayAgentBrowserCoordinator: AgentBrowserHost {
    private static var coordinators: [AccountRecordId: RelayAgentBrowserCoordinator] = [:]

    static func install(context: AuthorizedApplicationContext) {
        let accountId = context.context.account.id
        if let existing = self.coordinators[accountId] {
            existing.applicationContext = context
            return
        }
        self.coordinators[accountId] = RelayAgentBrowserCoordinator(applicationContext: context)
    }

    private weak var applicationContext: AuthorizedApplicationContext?
    private let accountId: AccountRecordId
    private var disposable: Disposable?
    private lazy var executor = AgentBrowserExecutor(host: self)
    private let store: RelayAgentBrowserStore
    /// What the person looked at (browsing context): the posts they send to bots in DMs carry it.
    private let browsing: RelayBrowsingContext
    private var resignObserver: NSObjectProtocol?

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
    /// Bots allowed on this device for good (Always Allow), from the account's preferences.
    private var permissions = RelayAgentBrowserPermissions()
    private var permissionsLoaded = false
    private var permissionsWaiters: [CheckedContinuation<Void, Never>] = []
    private var permissionsDisposable: Disposable?
    private var activeBot: AgentBrowserCommand?
    /// The page the agent drives: the in-app browser or a bot app.
    private weak var browser: AgentPageHost?
    /// The running command acts on its bot's own app: no permission needed.
    private var runningOnOwnApp = false
    private var bar: RelayAgentBrowserBar?
    private var cover: RelayAgentBrowserCover?
    private var consentSheet: RelayAgentConsentSheetController?
    /// Origins where a bot may run its code without asking again (Allow on This Site), by bot user id. They end
    /// with the bot's browser permission: Stop, closing the browser, `close`.
    private var siteGrants: [String: Set<String>] = [:]
    private var evalSheet: RelayAgentEvalSheetController?
    private var urlObservation: NSKeyValueObservation?
    /// This session's evals, newest last (DEBUG state).
    private var evalLog: [[String: Any]] = []
    /// The server's `EvalAllowedSites`, as the latest eval command carried them (nil before any eval).
    private var evalAllowedSites: [String]?

    /// The bot handed the page over (`hand_over`): until Done, Stop or a closed browser.
    private var handOver: (id: String, bot: String, since: Date)?
    /// Since when the person has the page (Take over), and that time's id.
    /// When a bot's command last acted on the page, and the browser the person minimized while a bot drove it: the
    /// bot's later commands leave that one minimized (except a hand-over, which needs the person) until they bring it
    /// back. Before 2026-12-01 every command maximized it again, over the chat the person had gone to (end-to-end
    /// campaign: carol could not send /stop mid-task).
    private var lastDriveAt: Date?
    private weak var personMinimized: BrowserScreen?
    /// A pause between two commands longer than this ends the task the person minimized the page during.
    private static let personMinimizedTaskGap: TimeInterval = 30.0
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

    private init(applicationContext: AuthorizedApplicationContext) {
        self.applicationContext = applicationContext
        self.accountId = applicationContext.context.account.id
        self.store = RelayAgentBrowserStore(accountId: applicationContext.context.account.id)
        self.browsing = RelayBrowsingContext.install(accountId: applicationContext.context.account.id, deviceId: self.store.deviceId)
        AgentPage.isAppActive = {
            return UIApplication.shared.applicationState == .active
        }
        self.disposable = (MattermostSync.agentBrowserEvents(accountId: self.accountId)
        |> deliverOnMainQueue).start(next: { [weak self] event in
            MainActor.assumeIsolated {
                self?.handle(event)
            }
        })
        self.permissionsDisposable = (applicationContext.context.engine.data.get(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: RelayAgentBrowserPermissions.key))
        |> deliverOnMainQueue).start(next: { [weak self] entry in
            MainActor.assumeIsolated {
                self?.permissionsDidLoad(entry?.get(RelayAgentBrowserPermissions.self) ?? RelayAgentBrowserPermissions())
            }
        })
        self.reportWhatTheLastLaunchLeft()
        self.installNativeHelpers()
        self.installBrowsingContext()
        RelayAppsManager.manager(accountId: self.accountId).pull(reason: "install")
        #if DEBUG
        self.installDebugCommands()
        #endif
    }

    private var apps: RelayAppsManager {
        return RelayAppsManager.manager(accountId: self.accountId)
    }

    private var context: AccountContext? {
        return self.applicationContext?.context
    }

    // MARK: Events

    private func handle(_ event: MattermostAgentBrowserEvent) {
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
            let accountId = self.accountId
            Task {
                _ = await MattermostSync.agentBrowserPost(accountId: accountId, path: "commands/\(command.id)/ack", body: nil)
            }
        }
        if self.resolvedIds.contains(command.id) {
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
            if let response = await MattermostSync.agentBrowserRequest(accountId: self.accountId, method: "POST", path: "v2/commands/\(command.id)/ack", body: body, timeout: 5.0) {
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
        let accountId = self.accountId
        let body = result.json()
        let path = command.contractVersion >= 2 ? "v2/commands/\(command.id)/result?device_id=\(self.store.deviceId)" : "v1/commands/\(command.id)/result"
        let deadline = command.deadline
        self.store.setPhase(.delivering, for: command)
        Task { @MainActor in
            var delay: UInt64 = 500_000_000
            while true {
                if let response = await MattermostSync.agentBrowserRequest(accountId: accountId, method: "POST", path: path, body: body, timeout: 20.0), response.status < 500 {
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
        }
    }

    private func runNext() {
        guard self.runningCommand == nil, !self.queue.isEmpty, !self.personHasPage() else {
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
            self.runNext()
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
        let page = self.visiblePage() ?? self.browser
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
            return .failure("no_browser", "no browser is open on the person's device; call open (with a url) first")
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
        return await self.execute(command)
    }

    /// Runs an allowed command on the page (the executor), with the cover up and the bar's state kept.
    private func execute(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        self.store.setPhase(.executing, for: command)
        self.activeBot = command
        // Keeping the page minimized is for the task in progress: commands of a running task follow each other
        // within seconds, a new request comes after a pause (the campaign's next scenario ran hidden without this).
        if let last = self.lastDriveAt, Date().timeIntervalSince(last) > RelayAgentBrowserCoordinator.personMinimizedTaskGap {
            self.personMinimized = nil
        }
        self.lastDriveAt = Date()
        self.bar?.update(forgettable: self.permissions.alwaysAllowed.contains(command.botUserId))
        self.executing = true
        self.takenOverDuringRun = false
        self.updateCover()
        var result = await self.executor.execute(command)
        self.executing = false
        self.updateCover()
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
            let screen: RelayAppScreen
            if let open = manager.openRelayScreens(appId: appId).first, open.navigationController != nil {
                screen = open
            } else {
                guard let context = self.context, let navigationController = self.applicationContext?.rootController else {
                    return .failure("unavailable", "the app cannot be shown now")
                }
                screen = RelayAppScreen(context: context, appId: appId)
                navigationController.pushViewController(screen)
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
            guard let screen = manager.openRelayScreens(appId: appId).first else {
                var result = AgentBrowserResult(ok: true, outcome: "\(app.name) is not open on the person's phone; \(version) is cached there (its icon in the Apps tab shows New or Updated) and loads when they open it")
                result.extra = ["open": false, "app": appId, "cached_version": manager.headSnapshot(appId)?.version ?? ""]
                if let widgets {
                    result.extra["widgets"] = widgets
                    result.outcome += "; " + RelayAgentBrowserCoordinator.describeWidgets(widgets)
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
                result.outcome += "; " + RelayAgentBrowserCoordinator.describeWidgets(widgets)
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

    /// The Apps tab of this account, if it is in the root tab bar.
    private func appsTab() -> RelayAppsTabController? {
        return self.applicationContext?.rootController.rootTabController?.controllers.first(where: { $0 is RelayAppsTabController }) as? RelayAppsTabController
    }

    /// The Apps tab is on screen with one of the app's widgets.
    private func showsWidgets(of appId: String) -> Bool {
        guard self.apps.widgets.tabVisible, UIApplication.shared.applicationState == .active else {
            return false
        }
        return self.apps.layout.items.contains { $0.appId == appId && $0.widgetKey != nil }
    }

    /// The grid's metrics on this screen (the tab's own when it was laid out).
    private func widgetMetrics() -> RelayAppsGridMetrics {
        let width = self.applicationContext?.mainWindow.hostView.containerView.bounds.width ?? UIScreen.main.bounds.width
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
        guard UIApplication.shared.applicationState != .background else {
            return specs.map { ["id": $0.id, "size": (placed[$0.id]?.0 ?? $0.defaultSize).rawValue, "rendered": false, "reason": "relay in background", "shown_in_tab": placed[$0.id] != nil] }
        }
        let metrics = self.widgetMetrics()
        return await manager.widgets.report(app: appId, version: version, placed: placed, specs: specs, sizeFor: { metrics.glassSize($0) }, timeout: timeout)
    }

    private func widgetContactSheet(appId: String) async -> Data? {
        let manager = self.apps
        guard let specs = manager.headSnapshot(appId)?.manifest.widgets, !specs.isEmpty, let presentationData = self.context?.sharedContext.currentPresentationData.with({ $0 }) else {
            return nil
        }
        let metrics = self.widgetMetrics()
        let current = presentationData.theme
        let mine = RelayWidgetTheme(isDark: current.overallDarkAppearance, text: current.list.itemPrimaryTextColor, secondary: current.list.itemSecondaryTextColor, accent: current.list.itemAccentColor)
        let other = current.overallDarkAppearance ? RelayWidgetTheme(isDark: false, text: .black, secondary: UIColor(white: 0.45, alpha: 1.0), accent: current.list.itemAccentColor) : RelayWidgetTheme(isDark: true, text: .white, secondary: UIColor(white: 0.62, alpha: 1.0), accent: current.list.itemAccentColor)
        let themes = mine.isDark ? [other, mine] : [mine, other]
        return await manager.widgets.contactSheet(app: appId, specs: specs, placed: self.placedWidgets(appId), sizeFor: { metrics.glassSize($0) }, themes: themes)
    }

    static func describeWidgets(_ widgets: [[String: Any]]) -> String {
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
        guard let context = self.context else {
            return
        }
        let _ = context.engine.preferences.update(id: RelayAgentBrowserPermissions.key, { _ in
            return EnginePreferencesEntry(value)
        }).start()
    }

    // MARK: Eval

    func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval {
        if self.isTrusted(request.botUserId) {
            return .trusted
        }
        if self.siteGrants[request.botUserId]?.contains(request.origin) == true {
            return .site
        }
        guard let context = self.context, !self.resolvedIds.contains(request.commandId), !self.cancelledIds.contains(request.commandId) else {
            return .denied
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let answer: RelayAgentEvalSheetController.Answer = await withCheckedContinuation { continuation in
            let controller = RelayAgentEvalSheetController(presentationData: presentationData, botName: request.botName, origin: request.origin, purpose: request.purpose, code: request.code, world: request.world)
            controller.onAnswer = { [weak self] answer in
                self?.evalSheet = nil
                continuation.resume(returning: answer)
            }
            self.evalSheet = controller
            context.sharedContext.mainWindow?.present(controller, on: .root)
            // The bot stops waiting at its deadline.
            let wait = max(1.0, request.deadline.timeIntervalSinceNow)
            Queue.mainQueue().after(wait) { [weak controller] in
                controller?.answer(.deny)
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
    static let consentDetail = "It will open pages, read them and tap and type on them in Relay's browser. Its page reads leave out what you type into password fields. You can take the page over or stop it at any time."

    private func askConsent(_ command: AgentBrowserCommand) async -> RelayAgentConsentAnswer {
        guard let context = self.context else {
            return .deny
        }
        var detail = RelayAgentBrowserCoordinator.consentDetail
        if let url = command.string("url"), let host = URL(string: url)?.host ?? URL(string: "https://" + url)?.host {
            detail = "It wants to open \(host).\n\n" + detail
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        return await withCheckedContinuation { continuation in
            let controller = RelayAgentConsentSheetController(presentationData: presentationData, botName: command.botName, detail: detail)
            controller.onAnswer = { [weak self] answer in
                self?.consentSheet = nil
                continuation.resume(returning: answer)
            }
            self.consentSheet = controller
            context.sharedContext.mainWindow?.present(controller, on: .root)
            // The bot stops waiting at its deadline.
            let wait = max(1.0, command.deadline.timeIntervalSinceNow)
            Queue.mainQueue().after(wait) { [weak controller] in
                controller?.answer(.deny)
            }
        }
    }

    // MARK: Browsing context (docs/relay-agent-browser.md, "Browsing context")

    /// Every browser reports its page, minimize, close; app screens their appearance; the app's resign-active
    /// snapshots the live page; the post builder asks for the descriptor; the browser's menu clears it all.
    private func installBrowsingContext() {
        BrowserScreen.relayEventHandler = { screen, event in
            MainActor.assumeIsolated {
                RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.browserEvent(screen, event)
            }
        }
        BrowserScreen.relayClearHistory = { screen in
            MainActor.assumeIsolated {
                RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.clearBrowsingHistory()
            }
        }
        MattermostSync.relayContextProvider = { accountId, channelId in
            // A post the person writes to a bot (this is asked only for those) is a new request: a page they put
            // away during the last task comes back on top for the next one.
            Queue.mainQueue().async {
                MainActor.assumeIsolated {
                    RelayAgentBrowserCoordinator.coordinators[accountId]?.personMinimized = nil
                }
            }
            return RelayBrowsingContext.forAccount(accountId)?.descriptor(channelId: channelId)
        }
        self.apps.onScreenAppearance = { [weak self] appId, shown in
            guard let self else { return }
            let app = self.apps.app(appId)
            self.browsing.recordApp(id: appId, name: app?.name ?? appId, bot: app?.botName, open: shown)
        }
        // Using an interactive widget (logging a glass on the tile) is using its app.
        self.apps.onWidgetUsed = { [weak self] appId in
            guard let self, let app = self.apps.app(appId) else { return }
            self.browsing.recordApp(id: appId, name: app.name, bot: app.botName, open: false)
        }
        self.resignObserver = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let screen = self.liveBrowser() else { return }
                self.takeSnapshot(of: screen, reason: "background")
            }
        }
    }

    /// The browser the person sees or minimized (the newest), for snapshots and `page_text`.
    private func liveBrowser() -> BrowserScreen? {
        if let top = self.applicationContext?.rootController.viewControllers.reversed().compactMap({ $0 as? BrowserScreen }).first {
            return top
        }
        return self.minimizedBrowser()
    }

    private func browserEvent(_ screen: BrowserScreen, _ event: BrowserScreen.RelayEvent) {
        switch event {
        case .updated:
            guard let page = screen.relayPage, !page.url.isEmpty, page.url != "about:blank" else {
                return
            }
            // A bot's command acting on this browser drives it; otherwise the person does (also during a hand-over:
            // the trail they browse is theirs).
            let botDriving = self.executing && self.browser === screen && self.handOver == nil && self.takenOverSince == nil
            self.browsing.recordVisit(url: page.url, title: page.title, kind: page.kind, driver: botDriving ? "bot" : "person", bot: botDriving ? self.activeBotName : nil, screen: screen)
            self.browsing.setLiveState(screen.isMinimized ? "minimized" : "foreground", screen: screen)
        case .minimized:
            self.browsing.setLiveState("minimized", screen: screen)
            self.takeSnapshot(of: screen, reason: "minimize")
            // The person put the page away while a bot works on it (to write in the chat, to send /stop): its next
            // commands must not bring it back over what they are doing.
            if screen === self.browser, let last = self.lastDriveAt, Date().timeIntervalSince(last) < RelayAgentBrowserCoordinator.personMinimizedTaskGap {
                self.personMinimized = screen
                self.debugEvents.append("browser: the person minimized it while the bot drove; kept minimized")
            }
        case .maximized:
            self.browsing.setLiveState("foreground", screen: screen)
            if self.personMinimized === screen {
                self.personMinimized = nil
            }
        case .disappearing:
            if !screen.isMinimized {
                self.takeSnapshot(of: screen, reason: "close")
            }
            // Closed, minimized, or covered by another screen: tell once the transition is over.
            Queue.mainQueue().after(0.7) { [weak self, weak screen] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard let screen else { return }
                    if screen.isMinimized {
                        self.browsing.setLiveState("minimized", screen: screen)
                    } else if let stack = self.applicationContext?.rootController.viewControllers, stack.contains(where: { $0 === screen }) {
                        self.browsing.setLiveState(stack.last === screen ? "foreground" : "background", screen: screen)
                    } else {
                        self.browsing.setLiveState("closed", screen: screen)
                    }
                }
            }
        case .closing:
            self.takeSnapshot(of: screen, reason: "close")
            Queue.mainQueue().after(0.7) { [weak self, weak screen] in
                MainActor.assumeIsolated {
                    if let self, let screen, !screen.isMinimized, !(self.applicationContext?.rootController.viewControllers.contains(where: { $0 === screen }) ?? false) {
                        self.browsing.setLiveState("closed", screen: screen)
                    }
                }
            }
        }
    }

    /// When each page was last kept, so a close right after a minimize does not read it twice.
    private var lastSnapshotAt: [String: Date] = [:]

    /// Keeps the text of the page a browser shows (the visible part, up to 8,000 characters of the whole page, the
    /// selection). Instant View and document pages have no web view: their visit keeps the address and title only.
    private func takeSnapshot(of screen: BrowserScreen, reason: String) {
        guard let webView = screen.relayAgentWebView, let page = screen.relayPage, page.kind == "web", page.url != "about:blank" else {
            return
        }
        let key = RelayBrowsingContext.key(page.url)
        // Only pages in the history: a page left open across Clear Browsing History stays forgotten until the person
        // browses again.
        guard self.browsing.visit(forKey: key) != nil else {
            return
        }
        // The person looked at it until now ("last seen" in the post).
        self.browsing.touchLastVisit(key: key)
        if let last = self.lastSnapshotAt[key], Date().timeIntervalSince(last) < 1.5 {
            return
        }
        self.lastSnapshotAt[key] = Date()
        Task { @MainActor in
            if let snapshot = await self.readPage(webView: webView, reason: reason) {
                self.browsing.addSnapshot(snapshot)
                self.debugEvents.append("browsing: kept \(snapshot.key) (\(reason), \(snapshot.text.count) chars)")
            }
        }
    }

    /// The page's text now: visible part, whole page (8,000 characters, as `extract`), selection.
    private func readPage(webView: WKWebView, reason: String) async -> RelayBrowsingContext.Snapshot? {
        guard let url = webView.url?.absoluteString, url != "about:blank" else {
            return nil
        }
        let page = AgentPage(webView: webView)
        let full = await page.observe(full: true)
        if page.isFrozen {
            return nil
        }
        let viewport = await page.observe(full: false)
        var selection: String?
        if let value = try? await webView.callAsyncJavaScript("return String(window.getSelection ? window.getSelection() : '').slice(0, 2000)", arguments: [:], in: nil, contentWorld: .defaultClient) as? String {
            let line = RelayBrowsingContext.oneLine(value, 500)
            selection = line.isEmpty ? nil : line
        }
        return RelayBrowsingContext.Snapshot(url: url, title: webView.title ?? full.title, key: RelayBrowsingContext.key(url), at: RelayBrowsingContext.now(), viewport: String(viewport.text.prefix(2000)), text: String(full.text.prefix(8000)), selection: selection, reason: reason)
    }

    /// `page_text {url?}`: the text of a page the person looked at. The live page when the browser (open or
    /// minimized) shows it, else the copy kept when they left it. No permission: it reads only what they already
    /// looked at, and changes nothing.
    private func pageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let result = await self.readPageText(command)
        self.debugEvents.append("page_text \(command.botUsername): \(result.ok ? (result.extra["source"] as? String ?? "") : (result.error ?? "")) \(result.url ?? "")")
        return result
    }

    private func readPageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let wanted = command.string("url").flatMap { $0.isEmpty ? nil : $0 }
        let wantedKey = wanted.map { RelayBrowsingContext.key($0) }
        if let screen = self.liveBrowser(), let webView = screen.relayAgentWebView, let current = webView.url?.absoluteString, current != "about:blank", wantedKey == nil || wantedKey == RelayBrowsingContext.key(current) {
            if let snapshot = await self.readPage(webView: webView, reason: "page_text") {
                if self.browsing.visit(forKey: snapshot.key) != nil {
                    self.browsing.addSnapshot(snapshot)
                }
                var result = AgentBrowserResult(ok: true, outcome: "the text of the page the person's browser shows now (\(screen.isMinimized ? "minimized" : "open"))")
                result.url = snapshot.url
                result.title = snapshot.title
                result.extra = ["source": "live", "state": screen.isMinimized ? "minimized" : "open", "text": snapshot.text, "visible_text": snapshot.viewport]
                if let selection = snapshot.selection {
                    result.extra["selection"] = selection
                }
                return result
            }
        }
        if let snapshot = self.browsing.snapshot(forKey: wantedKey) {
            let age = Int(((RelayBrowsingContext.now() - snapshot.at) / 1000.0).rounded())
            var result = AgentBrowserResult(ok: true, outcome: "the text the person's phone kept of this page \(age)s ago (when they \(snapshot.reason == "minimize" ? "minimized the browser" : snapshot.reason == "background" ? "left the app" : snapshot.reason == "page_text" ? "last asked" : "closed it")); it may have changed since")
            result.url = snapshot.url
            result.title = snapshot.title
            result.extra = ["source": "snapshot", "captured_age_s": age, "text": snapshot.text, "visible_text": snapshot.viewport]
            if let selection = snapshot.selection {
                result.extra["selection"] = selection
            }
            return result
        }
        if let wantedKey, let visit = self.browsing.visit(forKey: wantedKey) {
            var result = AgentBrowserResult.failure("no_text", visit.kind == "web" ? "the person visited this page but their phone kept no text of it (only the last few pages are kept)" : "an Instant View or document page: only its address and title are known")
            result.url = visit.url
            result.title = visit.title
            return result
        }
        var result = AgentBrowserResult.failure("unknown_page", wanted == nil ? "the person's phone has no page to read (no browser open, nothing kept)" : "the person's phone has no page with that address in its recent browsing")
        result.extra["recent"] = self.browsing.visits.suffix(5).reversed().map(\.url)
        return result
    }

    /// Clear Browsing History (the browser's menu): the visits, the kept page texts, the app used; the next post to
    /// a bot carries nothing of them.
    private func clearBrowsingHistory() {
        self.browsing.clear()
        self.lastSnapshotAt.removeAll()
        self.debugEvents.append("browsing: history cleared")
    }

    // MARK: Bot apps' native helpers (relay.fetch, relay.browse)

    /// The page shown to the person for a `relay.browse` that needs them (a sign-in), while they have it.
    private var personPage: RelayAppPersonPage?

    /// `relay.fetch` and `relay.browse` act as Relay's browser: its data store (the person's sign-ins), its user
    /// agent; hidden pages live in the window's root container (as the WEB proxy carrier's web view); a page that
    /// needs the person opens in the browser with a bar (Done, Stop).
    private func installNativeHelpers() {
        self.apps.native.environment = RelayAppNativeEnvironment(
            dataStore: { [weak self] url in
                guard let context = self?.context else {
                    return WKWebsiteDataStore.default()
                }
                return RelayBrowserWebsiteData.dataStore(context: context, url: url).store
            },
            applicationNameForUserAgent: RelayBrowserWebsiteData.applicationNameForUserAgent,
            hostView: { [weak self] in
                return self?.applicationContext?.mainWindow.hostView.containerView
            },
            presentForPerson: { [weak self] url, appId, reason in
                guard let self else {
                    return nil
                }
                return await self.presentForPerson(url: url, appId: appId, reason: reason)
            }
        )
    }

    /// Opens `url` in Relay's browser with a bar ("<app> handed you the page", the reason, Done, Stop) and waits:
    /// `done` (Done; the browser closes), `closed` (the person closed the browser), `stopped` (Stop), or nil at
    /// once when it cannot be shown. A cancelled call removes the bar and leaves the browser to the person.
    private func presentForPerson(url: URL, appId: String, reason: String) async -> String? {
        guard UIApplication.shared.applicationState == .active, self.personPage == nil, let context = self.context, let root = self.applicationContext?.rootController else {
            return nil
        }
        let appName = self.apps.app(appId)?.name ?? appId
        let browser = BrowserScreen(context: context, subject: .webPage(url: url.absoluteString))
        root.pushViewController(browser)
        let page = RelayAppPersonPage(browser: browser, root: root, appName: appName, reason: reason)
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

    func agentWebView(open: Bool, url: URL?) async -> WKWebView? {
        if let page = self.visiblePage() ?? self.browser, !(url != nil && page.agentPageApp != nil) {
            // (A website never opens inside an app: an address with an app on top opens a new browser.)
            let action = self.runningCommand?.action ?? ""
            if let screen = page as? BrowserScreen, screen.isMinimized, screen === self.personMinimized, action != "hand_over" {
                // Minimized by the person while the bot drove (above): the command runs on it where it is.
                self.debugEvents.append("browser: kept minimized for \(action) (the person put it away)")
            } else if let screen = page as? BrowserScreen, screen.isMinimized, !RelayAgentBrowserCoordinator.readOnlyActions.contains(action) {
                self.debugEvents.append("browser: maximized the minimized browser for \(self.runningCommand?.action ?? "")")
                screen.relayMaximize()
                for _ in 0 ..< 30 where screen.isMinimized {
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
        guard open, let context = self.context, let navigationController = self.applicationContext?.rootController else {
            return nil
        }
        let controller = BrowserScreen(context: context, subject: .webPage(url: (url ?? URL(string: "https://duckduckgo.com/")!).absoluteString))
        navigationController.pushViewController(controller)
        self.browser = controller
        for _ in 0 ..< 60 {
            if let webView = controller.relayAgentWebView {
                self.showBar(on: controller)
                self.updateCover()
                return webView
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return controller.relayAgentWebView
    }

    /// The topmost page screen: a browser or a bot app on the navigation stack, else the browser the person
    /// minimized last (it stays alive in the minimized container: `open` reuses it instead of pushing another).
    private func visiblePage() -> AgentPageHost? {
        guard let navigationController = self.applicationContext?.rootController else {
            return nil
        }
        if let page = navigationController.viewControllers.reversed().compactMap({ controller -> AgentPageHost? in
            if let browser = controller as? BrowserScreen {
                return browser
            }
            return controller as? RelayAppScreen
        }).first {
            return page
        }
        return self.minimizedBrowser()
    }

    /// The browser the person minimized last, if any.
    private func minimizedBrowser() -> BrowserScreen? {
        return self.applicationContext?.rootController.minimizedContainer?.controllers.reversed().compactMap({ $0 as? BrowserScreen }).first
    }

    /// Commands that only read the page: a minimized browser stays minimized for them; the others bring it back
    /// on top so the person sees the agent act.
    private static let readOnlyActions: Set<String> = ["snapshot", "status", "extract", "screenshot", "console", "page_text", "close"]

    func agentIsOwnApp(url: URL, botUserId: String) -> Bool {
        guard url.scheme?.lowercased() == "relayapp", let id = url.host?.lowercased() else {
            return false
        }
        return self.apps.app(id)?.botUserId == botUserId
    }

    func agentConsole() -> [String]? {
        return self.browser?.agentPageConsole()
    }

    func agentPendingHTTPAuth() -> String? {
        return (self.browser as? BrowserScreen)?.relayPendingHTTPAuthHost
    }

    func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool {
        guard let browser = self.browser else {
            return false
        }
        self.showBar(on: browser)
        self.handOver = (id: command.id, bot: command.botUserId, since: Date())
        self.refusedWhilePersonHasPage = 0
        self.store.addPersonWait(RelayAgentBrowserStore.PersonWait(id: command.id, kind: "hand_over", bot: command.botUserId, channel: command.channelId))
        self.bar?.showHandOver(reason: reason)
        self.startPersonTimer()
        self.updateCover()
        return true
    }

    func agentCloseBrowser() {
        self.siteGrants.removeAll()
        self.removeBar()
        self.removeCover()
        if let browser = self.browser {
            browser.agentPageClose()
        }
        self.browser = nil
        if self.handOver != nil || self.takenOverSince != nil {
            self.endPersonControl(state: "browser_closed")
        }
    }

    func agentActivity(_ text: String) {
        self.bar?.update(activity: text)
    }

    func agentInterruption() -> String? {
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

    /// The person takes the page: the running command finishes, later ones are refused until Give back.
    @discardableResult
    private func takeOver() -> Bool {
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
        bar.showPersonHasPage(refused: self.refusedWhilePersonHasPage)
        self.startPersonTimer()
        self.updateCover()
        return true
    }

    /// The person gives the page back: the next result says how long they had it; a bot whose command was refused
    /// meanwhile is told (through the plugin), otherwise nothing is sent.
    @discardableResult
    private func giveBackPage() -> Bool {
        guard let since = self.takenOverSince else {
            return false
        }
        let seconds = Int(Date().timeIntervalSince(since).rounded())
        self.endPersonControl(state: "done")
        self.giveBack = (note: "The person took the page for \(seconds)s and gave it back; the page may have changed.", seconds: seconds)
        self.bar?.showDriving()
        self.updateCover()
        self.runNext()
        return true
    }

    /// Done on a hand-over: the bot is told (through the plugin) and its next result shows the page as it is now.
    @discardableResult
    private func finishHandOver() -> Bool {
        guard let handOver = self.handOver else {
            return false
        }
        let seconds = Int(Date().timeIntervalSince(handOver.since).rounded())
        self.endPersonControl(state: "done")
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
            self.endPersonWait(wait, state: state)
        }
    }

    /// `POST /v2/handovers/{id}/end`, again while the network fails (for up to ten minutes).
    private func endPersonWait(_ wait: RelayAgentBrowserStore.PersonWait, state: String) {
        let accountId = self.accountId
        let body = try? JSONSerialization.data(withJSONObject: ["state": state, "kind": wait.kind, "bot_user_id": wait.bot, "channel_id": wait.channel])
        self.debugEvents.append("hand-over \(wait.id.prefix(12)) → \(state)")
        Task { @MainActor in
            let started = Date()
            var delay: UInt64 = 500_000_000
            while true {
                if let response = await MattermostSync.agentBrowserRequest(accountId: accountId, method: "POST", path: "v2/handovers/\(wait.id)/end", body: body, timeout: 20.0), response.status < 500 {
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

    private var activeBotName: String {
        return self.activeBot?.botName ?? "Agent"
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

    /// The person stops the agent: it loses the browser until they allow it again, and the next command asks again
    /// even if the bot is always allowed (`forget` also drops that saved permission). Waiting commands are answered,
    /// and a hand-over ends as `stopped`.
    private func stop(forget: Bool) {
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
        self.allowedBots.removeAll()
        self.siteGrants.removeAll()
        self.evalSheet?.answer(.deny)
        let waiting = self.queue
        self.queue.removeAll()
        for command in waiting {
            self.deliver(.failure("stopped", "the person stopped the agent"), for: command)
        }
        self.endPersonControl(state: "stopped")
        self.giveBack = nil
        self.removeBar()
        self.removeCover()
    }

    /// Recent claim, delivery and hand-over troubles and relaunch reports (DEBUG state).
    private var debugEvents: [String] = [] {
        didSet {
            if self.debugEvents.count > 40 {
                self.debugEvents.removeFirst(self.debugEvents.count - 40)
            }
        }
    }
}

/// What the coordinator keeps across launches, in the app's defaults per account: this device's id (for claims),
/// the phase of every claimed command (a relaunch reports it, `app_restarted`), and the hand-overs bots wait on (a
/// relaunch ends them, `app_lost`).
@MainActor
final class RelayAgentBrowserStore {
    enum Phase: String, Codable {
        case queued
        case consent
        case executing
        case delivering

        var description: String {
            switch self {
            case .queued: return "waiting to run"
            case .consent: return "waiting for the person to allow the bot"
            case .executing: return "running"
            case .delivering: return "done, while its result was being sent"
            }
        }
    }

    struct Pending: Codable {
        var id: String
        var phase: Phase
        /// The device's deadline (seconds since 1970).
        var deadline: Double
        var action: String
        var bot: String
        var botUsername: String
        var channel: String
        var contractVersion: Int

        var command: AgentBrowserCommand {
            return AgentBrowserCommand(id: self.id, action: self.action, args: [:], botUserId: self.bot, botUsername: self.botUsername, botDisplayName: self.botUsername, channelId: self.channel, deadline: Date(timeIntervalSince1970: self.deadline), contractVersion: self.contractVersion, evalAllowedSites: [])
        }
    }

    struct PersonWait: Codable, Equatable {
        var id: String
        var kind: String
        var bot: String
        var channel: String
    }

    private let defaults = UserDefaults.standard
    private let pendingKey: String
    private let waitsKey: String
    let deviceId: String
    private(set) var pending: [String: Pending]
    private(set) var personWaits: [String: PersonWait]

    init(accountId: AccountRecordId) {
        self.pendingKey = "relayAgentBrowser.pending.\(accountId.int64)"
        self.waitsKey = "relayAgentBrowser.personWaits.\(accountId.int64)"
        if let id = UserDefaults.standard.string(forKey: "relayAgentBrowser.deviceId") {
            self.deviceId = id
        } else {
            self.deviceId = "ios-" + UUID().uuidString.lowercased()
            UserDefaults.standard.set(self.deviceId, forKey: "relayAgentBrowser.deviceId")
        }
        let decoder = JSONDecoder()
        self.pending = (UserDefaults.standard.data(forKey: self.pendingKey)).flatMap { try? decoder.decode([String: Pending].self, from: $0) } ?? [:]
        self.personWaits = (UserDefaults.standard.data(forKey: self.waitsKey)).flatMap { try? decoder.decode([String: PersonWait].self, from: $0) } ?? [:]
    }

    func setPhase(_ phase: Phase, for command: AgentBrowserCommand) {
        self.pending[command.id] = Pending(id: command.id, phase: phase, deadline: command.deadline.timeIntervalSince1970, action: command.action, bot: command.botUserId, botUsername: command.botUsername, channel: command.channelId, contractVersion: command.contractVersion)
        self.save()
    }

    /// nil: the command is over on this device.
    func setPhase(_ phase: Phase?, for id: String) {
        if phase == nil, self.pending.removeValue(forKey: id) != nil {
            self.save()
        }
    }

    func takePending() -> [Pending] {
        let all = Array(self.pending.values)
        self.pending.removeAll()
        self.save()
        return all
    }

    func addPersonWait(_ wait: PersonWait) {
        self.personWaits[wait.id] = wait
        self.save()
    }

    func takePersonWaits() -> [PersonWait] {
        let all = Array(self.personWaits.values)
        if !all.isEmpty {
            self.personWaits.removeAll()
            self.save()
        }
        return all
    }

    private func save() {
        let encoder = JSONEncoder()
        self.defaults.set(try? encoder.encode(self.pending), forKey: self.pendingKey)
        self.defaults.set(try? encoder.encode(self.personWaits), forKey: self.waitsKey)
    }
}


/// The bots an account always allows to use the browser (Always Allow on the permission prompt), in the account's
/// preferences: kept when the browser closes and across launches, and gone with the account when it logs out.
struct RelayAgentBrowserPermissions: Codable, Equatable {
    /// The preferences key: Relay's own number, clear of `ApplicationSpecificPreferencesKeyValues` (16...23 used).
    static let key: EngineDataBuffer = applicationSpecificPreferencesKey(1001)

    var alwaysAllowed: [String] = []
    /// Always-allowed bots the person stopped: their next command asks again (Stop means "ask me next time").
    var askNextTime: [String] = []
}

/// The in-app browser as a page the agent drives.
extension BrowserScreen: @retroactive AgentPageHost {
    public var agentPageWebView: WKWebView? {
        return self.relayAgentWebView
    }

    public var agentPageContainerView: UIView {
        return self.view
    }

    public var agentPageApp: (id: String, botUserId: String)? {
        return nil
    }

    public func agentPageConsole() -> [String]? {
        return nil
    }

    public func agentPageClose() {
        self.dismiss()
    }
}

private extension AgentBrowserCommand {
    var botName: String {
        return self.botDisplayName.isEmpty ? self.botUsername : self.botDisplayName
    }
}

#if DEBUG
// Debug remote (`tools/relay-remote.py <udid> agent-browser do=<…>`): the prompts' buttons and the bar's, through the
// same code as the taps, and the coordinator's state. do: state, allow, allow-always, deny, done, stop, forget,
// takeover, giveback, eval-once, eval-site, eval-deny, ws-reconnect (drop the WebSocket and connect again at once),
// js (run test code in the page world of the browser on top or the minimized one).
extension RelayAgentBrowserCoordinator {
    fileprivate func installDebugCommands() {
        let previous = MattermostDebugChatCommands.handler
        MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
            if action == "apps", let self {
                MainActor.assumeIsolated {
                    self.runAppsDebugCommand(command, completion: completion)
                }
                return true
            }
            guard action == "agent-browser", let self else {
                return previous?(action, command, completion) ?? false
            }
            MainActor.assumeIsolated {
                self.runDebugCommand(command["do"] as? String ?? "state", command: command, completion: completion)
            }
            return true
        }
    }

    private func runDebugCommand(_ what: String, command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        Task { @MainActor in
            var error: String?
            var extra: [String: Any] = [:]
            switch what {
            // Browsing context: `browse url=` opens a page as a tapped link does; `minimize`, `maximize`,
            // `close-browser` as the person's gestures and buttons; `select text=` selects that text on the page;
            // `context` (the visits, kept pages, app, what each DM was told, the next descriptor); `clear-history` as
            // the browser's menu item.
            case "browse":
                if let context = self.context, let root = self.applicationContext?.rootController, let url = command["url"] as? String, !url.isEmpty {
                    root.pushViewController(BrowserScreen(context: context, subject: .webPage(url: url)))
                } else {
                    error = "browse needs url="
                }
            // `frames on=1|0`: keeps the simulator drawing (a 1 pt view whose colour changes every frame). Headless
            // simulators capture screenshots and deliver AXe's touches on a display refresh, so on a screen where
            // nothing moves (a sheet, the keyboard put away) they waited minutes. Tests only.
            case "frames":
                RelayDebugFrameKeeper.shared.set(on: (command["on"] as? String ?? "1") != "0", in: self.applicationContext?.mainWindow.hostView.containerView)
                extra["frames"] = RelayDebugFrameKeeper.shared.isOn
            case "minimize":
                if let screen = self.applicationContext?.rootController.viewControllers.last as? BrowserScreen {
                    screen.relayMinimize()
                } else {
                    error = "no browser on top"
                }
            case "maximize":
                if let screen = self.minimizedBrowser() {
                    screen.relayMaximize()
                } else {
                    error = "no minimized browser"
                }
            case "close-browser":
                if let screen = self.applicationContext?.rootController.viewControllers.last as? BrowserScreen {
                    screen.dismiss()
                } else {
                    error = "no browser on top"
                }
            case "select":
                let text = command["text"] as? String ?? ""
                if let webView = self.liveBrowser()?.relayAgentWebView, !text.isEmpty {
                    let script = "const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT); let n; while ((n = walker.nextNode())) { const i = n.data.indexOf(text); if (i >= 0) { const r = document.createRange(); r.setStart(n, i); r.setEnd(n, i + text.length); const s = getSelection(); s.removeAllRanges(); s.addRange(r); return String(s); } } return null;"
                    let selected = try? await webView.callAsyncJavaScript(script, arguments: ["text": text], in: nil, contentWorld: .defaultClient)
                    if selected as? String == nil {
                        error = "text not found on the page"
                    }
                } else {
                    error = "select needs text= and a browser"
                }
            // `js code=<body> [which=top|minimized]`: runs `code` as the body of an async function in the page world
            // of the browser on top (or the last minimized one, e.g. the page under a sign-in popup) and returns
            // what it returns in `js` (strings as they are, anything else as its description), with the page's
            // address in `jsUrl`. Tests only (the sign-in popup checks); not the agent's `eval`.
            case "js":
                let code = command["code"] as? String ?? ""
                let screen = (command["which"] as? String) == "minimized" ? self.minimizedBrowser() : self.applicationContext?.rootController.viewControllers.reversed().compactMap({ $0 as? BrowserScreen }).first
                if let webView = screen?.relayAgentWebView, !code.isEmpty {
                    extra["jsUrl"] = webView.url?.absoluteString ?? ""
                    do {
                        let value = try await webView.callAsyncJavaScript(code, arguments: [:], in: nil, contentWorld: .page)
                        if let value = value as? String {
                            extra["js"] = value
                        } else {
                            extra["js"] = value.map { "\($0)" } ?? "undefined"
                        }
                    } catch {
                        extra["jsError"] = "\(error)"
                    }
                } else {
                    error = "js needs code= and a browser (which=top|minimized)"
                }
            case "context":
                break
            case "clear-history":
                self.clearBrowsingHistory()
            case "allow", "allow-always", "deny":
                if let sheet = self.consentSheet {
                    sheet.answer(what == "allow" ? .allow : (what == "allow-always" ? .always : .deny))
                } else {
                    error = "no permission prompt"
                }
            case "done":
                if !self.finishHandOver() {
                    error = "the page is not handed over"
                }
            case "stop", "forget":
                self.stop(forget: what == "forget")
            case "takeover":
                if !self.takeOver() {
                    error = "cannot take over now (no browser, already taken over, or handed over)"
                }
            case "giveback":
                if !self.giveBackPage() {
                    error = "the person does not have the page"
                }
            case "eval-once", "eval-site", "eval-deny":
                if let sheet = self.evalSheet {
                    sheet.answer(what == "eval-once" ? .once : (what == "eval-site" ? .site : .deny))
                } else {
                    error = "no eval sheet"
                }
            case "ws-reconnect":
                let accountId = self.accountId
                Task {
                    let done = await MattermostSync.agentBrowserReconnectWebSocket(accountId: accountId)
                    await MainActor.run {
                        self.debugEvents.append(done ? "websocket: reconnect forced" : "websocket: no socket to reconnect")
                    }
                }
            case "state":
                break
            default:
                error = "unknown: \(what)"
            }
            if what == "context" || what == "clear-history" || what == "browse" || what == "minimize" || what == "maximize" || what == "close-browser" || what == "select" {
                extra["browsing"] = self.browsing.debugState()
            }
            Queue.mainQueue().after(0.3) {
                MainActor.assumeIsolated {
                    var state = self.debugState()
                    for (key, value) in extra {
                        state[key] = value
                    }
                    completion(error == nil, error, state)
                }
            }
    
        }
    }

    /// `tools/relay-remote.py <udid> apps do=<…> [app=<id>] [code=<js>]`: state (the manager's list, cache, badges,
    /// sync log, and the open app's load and console), tab (select the Apps tab), open, close, pull, reset, delete
    /// (no confirmation), js (run `code` as the body of an async function in the open app's page world).
    private func runAppsDebugCommand(_ command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        let what = command["do"] as? String ?? "state"
        let appId = (command["app"] as? String)?.lowercased() ?? ""
        let manager = self.apps
        Task { @MainActor in
            var error: String?
            var extra: [String: Any] = [:]
            switch what {
            case "state":
                break
            case "pull":
                await manager.pullNow(reason: "debug")
            case "tab":
                if let root = self.applicationContext?.rootController {
                    root.popToRoot(animated: false)
                    if let tabs = root.rootTabController, let index = tabs.controllers.firstIndex(where: { $0 is RelayAppsTabController }) {
                        tabs.selectedIndex = index
                    } else {
                        error = "no Apps tab"
                    }
                }
            case "open":
                if let context = self.context, let root = self.applicationContext?.rootController, manager.app(appId) != nil {
                    let screen = RelayAppScreen(context: context, appId: appId)
                    root.pushViewController(screen)
                    let report = await screen.loadReport(version: manager.app(appId)?.headVersion ?? "", timeout: 8.0)
                    extra["load"] = report
                } else {
                    error = "no app \(appId)"
                }
            case "close":
                if let screen = manager.openRelayScreens(appId: appId).first ?? (self.applicationContext?.rootController.viewControllers.last as? RelayAppScreen) {
                    screen.agentPageClose()
                } else {
                    error = "no open app"
                }
            case "browser-tile":
                if let root = self.applicationContext?.rootController, let tabs = root.rootTabController, let tab = tabs.controllers.first(where: { $0 is RelayAppsTabController }) as? RelayAppsTabController {
                    tab.debugOpenBrowser()
                } else {
                    error = "no Apps tab"
                }
            case "person-done", "person-stop":
                if let page = self.personPage {
                    page.finish(what == "person-done" ? "done" : "stopped")
                } else {
                    error = "no page shown to the person"
                }
            // relay.agent: `agent-hold on=1|0` keeps tells in the outbox (the outbox test terminates Relay before the
            // send lands), `agent-flush` sends it, `agent-cache-clear` empties the result cache; `state` has `agent`.
            case "agent-hold":
                manager.agent.holdOutbox = "\(command["on"] ?? "1")" != "0"
            case "agent-flush":
                await manager.agent.flushNow(reason: "debug")
            case "agent-cache-clear":
                manager.agent.clearCache()
            case "reset":
                await manager.resetStorage(appId)
            case "delete":
                if !(await manager.delete(appId)) {
                    error = "delete failed"
                }
            // Widgets (docs/relay-agent-browser.md, "Widgets"): `widgets` (the host: window, live, LRU, snapshots,
            // each entry's readiness and overflow; the tab's tiles with their frames), `tap app= [widget=]` (a tap
            // on the tile, with the morph), `widget-policy policy=`, `glass glass=liquid|blur|none`,
            // `widget-js app= widget= [size=] code=`, `widget-kill …` (the web process), `widget-size … size=`,
            // `widget-remove`, `widget-show`, `tab-scroll y=`, `morph-slow factor=`, `morph-state`, `scrollbench
            // [matrix=quick|full|smoke]`, `bench-state`.
            case "widgets":
                extra["tiles"] = self.appsTab()?.debugTiles() ?? []
            case "tap":
                if let tab = self.appsTab() {
                    if !tab.debugOpen(appId: appId, widget: (command["widget"] as? String).flatMap { $0.isEmpty ? nil : $0 }) {
                        error = "no such tile"
                    } else {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                } else {
                    error = "no Apps tab"
                }
            case "widget-policy":
                if let policy = RelayWidgetHost.Policy(rawValue: command["policy"] as? String ?? "") {
                    manager.widgets.policy = policy
                } else {
                    error = "policy: live, snapshotWhileScrolling or snapshotOnly"
                }
            case "glass":
                if let glass = RelayTileGlass(rawValue: command["glass"] as? String ?? ""), let tab = self.appsTab() {
                    tab.debugSetGlass(glass)
                } else {
                    error = "glass: liquid, blur or none"
                }
            case "widget-js", "widget-kill", "widget-size", "widget-remove", "widget-show":
                let widget = command["widget"] as? String ?? ""
                let placedSize = manager.layout.items.compactMap { item -> RelayWidgetSize? in
                    if case let .widget(app, id, size) = item, app == appId, id == widget { return size }
                    return nil
                }.first
                let size = RelayWidgetSize(rawValue: command["size"] as? String ?? "") ?? placedSize ?? .s
                let key = RelayWidgetHost.Key(app: appId, widget: widget, size: size)
                switch what {
                case "widget-js":
                    do {
                        let value = try await manager.widgets.evaluate(key, code: command["code"] as? String ?? "return null")
                        if let value, JSONSerialization.isValidJSONObject([value]) {
                            extra["value"] = value
                        } else {
                            extra["value"] = value.map { "\($0)" } ?? NSNull()
                        }
                    } catch let e {
                        error = "\(e)"
                    }
                case "widget-kill":
                    if !manager.widgets.killProcess(key) {
                        error = "no live page for \(key)"
                    }
                case "widget-size":
                    manager.setWidgetSize(app: appId, widget: widget, size: size)
                case "widget-remove":
                    manager.removeWidget(app: appId, widget: widget)
                default:
                    manager.showWidget(app: appId, widget: widget)
                }
            case "reveal":
                if let tab = self.appsTab() {
                    if !tab.debugReveal(appId: appId, widget: (command["widget"] as? String).flatMap { $0.isEmpty ? nil : $0 }) {
                        error = "no such tile"
                    }
                } else {
                    error = "no Apps tab"
                }
            case "tab-scroll":
                if let tab = self.appsTab() {
                    tab.debugScroll(to: CGFloat(Double(command["y"] as? String ?? "0") ?? 0.0))
                } else {
                    error = "no Apps tab"
                }
            case "morph-slow":
                RelayAppMorph.slowFactor = max(0.1, min(40.0, Double(command["factor"] as? String ?? "1") ?? 1.0))
                extra["slowFactor"] = RelayAppMorph.slowFactor
            case "morph-state":
                break
            case "scrollbench":
                if let tab = self.appsTab() {
                    if !tab.startBenchmark(matrix: command["matrix"] as? String ?? "quick") {
                        error = "a benchmark runs already (or the tab has not loaded)"
                    }
                } else {
                    error = "no Apps tab"
                }
            case "bench-state":
                break
            case "js":
                guard let screen = manager.openRelayScreens(appId: appId).first ?? (self.applicationContext?.rootController.viewControllers.last as? RelayAppScreen), let webView = screen.agentPageWebView else {
                    error = "no open app"
                    break
                }
                do {
                    let value = try await webView.callAsyncJavaScript(command["code"] as? String ?? "return null", arguments: [:], in: nil, contentWorld: .page)
                    if let value, JSONSerialization.isValidJSONObject([value]) {
                        extra["value"] = value
                    } else {
                        extra["value"] = value.map { "\($0)" } ?? NSNull()
                    }
                } catch let e {
                    error = "\(e)"
                }
            default:
                error = "unknown: \(what)"
            }
            var state = manager.debugState()
            state["personPage"] = self.personPage?.debugText ?? ""
            state["widgets"] = manager.widgets.debugState()
            state["bench"] = RelayScrollBenchmark.status
            state["morph"] = ["last": RelayAppMorph.lastMarks, "slowFactor": RelayAppMorph.slowFactor, "screen": (self.applicationContext?.rootController.viewControllers.last as? RelayAppScreen)?.morphDebugState ?? [:]]
            for (key, value) in extra {
                state[key] = value
            }
            if let top = self.applicationContext?.rootController.viewControllers.last {
                state["top"] = "\(type(of: top))"
            }
            if let screen = (self.applicationContext?.rootController.viewControllers.last as? RelayAppScreen) {
                state["openApp"] = screen.appId
                state["shownVersion"] = screen.shownVersion ?? ""
                state["loads"] = screen.loadCount
                state["console"] = Array((screen.agentPageConsole() ?? []).suffix(40))
                state["url"] = screen.agentPageWebView?.url?.absoluteString ?? ""
            }
            completion(error == nil, error, state)
        }
    }

    private func debugState() -> [String: Any] {
        var state: [String: Any] = [
            "allowedBots": Array(self.allowedBots),
            "alwaysAllowedBots": self.permissions.alwaysAllowed,
            "trustedBots": self.allowedBots.filter { self.isTrusted($0) }.sorted(),
            "evalAllowedSites": self.evalAllowedSites ?? [],
            "askNextTime": self.permissions.askNextTime,
            "running": self.runningCommand != nil,
            "runningAction": self.runningCommand?.action ?? "",
            "queued": self.queue.count,
            "consentVisible": self.consentSheet != nil,
            "evalPromptVisible": self.evalSheet != nil,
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
        if let top = self.applicationContext?.rootController.viewControllers.last {
            state["top"] = "\(type(of: top))"
        }
        if let root = self.applicationContext?.rootController {
            state["browsersOnStack"] = root.viewControllers.filter { $0 is BrowserScreen }.count
            state["browsersMinimized"] = (root.minimizedContainer?.controllers ?? []).filter { $0 is BrowserScreen }.count
        }
        if let sheet = self.consentSheet {
            state["consentPrompt"] = sheet.debugText
        }
        if let sheet = self.evalSheet {
            state["evalPrompt"] = sheet.debugText
        }
        return state
    }
}
#endif

/// Over the web view while a command acts on the page: swallows the person's touches so they cannot race the agent,
/// and reports them (the bar then shows a hint). The browser's header, the bar and the system's gestures are not
/// under it.
final class RelayAgentBrowserCover: UIView {
    var onTouch: (() -> Void)?

    /// A layer that draws nothing gets no real touches (CLAUDE.md, "iOS 26/27 windows and touch delivery"):
    /// transparent contents make the cover hit-testable without drawing.
    private static let transparentImage: CGImage? = {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: CGSize(width: 1.0, height: 1.0), format: format).image { _ in }.cgImage
    }()

    init(frame: CGRect, botName: String) {
        super.init(frame: frame)
        self.layer.contents = RelayAgentBrowserCover.transparentImage
        self.accessibilityIdentifier = "relay-agent-browser-cover"
        self.isAccessibilityElement = true
        self.accessibilityLabel = "\(botName) is working on this page"
        self.accessibilityHint = "Tap Take over on the bar to use the page yourself."
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        self.onTouch?()
    }
}

/// "<Bot> is using this page · Take over · Stop"; while the bot handed the page over, its request and "Done"; while
/// the person took it over, "You have the page · Give back". Touching and holding Stop offers Stop and Forget
/// Permission when the bot is always allowed.
final class RelayAgentBrowserBar: UIView {
    var onStop: ((_ forget: Bool) -> Void)?
    var onDone: (() -> Void)?
    var onTakeOver: (() -> Void)?
    var onGiveBack: (() -> Void)?

    private enum Mode {
        case driving
        case handedOver
        case personHasPage
    }

    private var name: String
    private var mode = Mode.driving
    private let titleLabel = UILabel()
    private let activityLabel = UILabel()
    private let takeOverButton = UIButton(type: .system)
    private let giveBackButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)
    private let dot = UIView()
    /// "Can run its own code on <site>" while a site grant covers the page.
    private let codeLabel = UILabel()
    /// Above the bar for a moment after a touch on the cover.
    private let hintView = UIView()
    private let hintLabel = UILabel()
    private var hintGeneration = 0

    private static let accent = UIColor(red: 0.16, green: 0.67, blue: 0.93, alpha: 1.0)

    init(name: String) {
        self.name = name
        super.init(frame: .zero)
        self.backgroundColor = UIColor(white: 0.08, alpha: 0.92)
        self.layer.cornerRadius = 18.0
        self.layer.cornerCurve = .continuous
        self.accessibilityIdentifier = "relay-agent-browser-bar"

        self.dot.backgroundColor = RelayAgentBrowserBar.accent
        self.dot.layer.cornerRadius = 4.0
        self.titleLabel.font = .systemFont(ofSize: 14.0, weight: .semibold)
        self.titleLabel.textColor = .white
        self.titleLabel.numberOfLines = 2
        self.activityLabel.font = .systemFont(ofSize: 12.0)
        self.activityLabel.textColor = UIColor(white: 1.0, alpha: 0.7)
        self.activityLabel.numberOfLines = 3

        func configure(_ button: UIButton, _ title: String, _ color: UIColor, _ identifier: String, _ action: @escaping () -> Void) {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 15.0, weight: .semibold)
            button.tintColor = color
            button.accessibilityIdentifier = identifier
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        }
        configure(self.takeOverButton, "Take over", RelayAgentBrowserBar.accent, "relay-agent-browser-take-over", { [weak self] in self?.onTakeOver?() })
        configure(self.giveBackButton, "Give back", RelayAgentBrowserBar.accent, "relay-agent-browser-give-back", { [weak self] in self?.onGiveBack?() })
        configure(self.doneButton, "Done", RelayAgentBrowserBar.accent, "relay-agent-browser-done", { [weak self] in self?.onDone?() })
        configure(self.stopButton, "Stop", UIColor(red: 1.0, green: 0.42, blue: 0.4, alpha: 1.0), "relay-agent-browser-stop", { [weak self] in self?.onStop?(false) })
        self.stopButton.showsMenuAsPrimaryAction = false

        self.codeLabel.font = .systemFont(ofSize: 12.0, weight: .semibold)
        self.codeLabel.textColor = UIColor(red: 1.0, green: 0.72, blue: 0.3, alpha: 1.0)
        self.codeLabel.numberOfLines = 2
        self.codeLabel.isHidden = true
        self.codeLabel.accessibilityIdentifier = "relay-agent-browser-code-grant"

        let texts = UIStackView(arrangedSubviews: [self.titleLabel, self.codeLabel, self.activityLabel])
        texts.axis = .vertical
        texts.spacing = 2.0
        let row = UIStackView(arrangedSubviews: [self.dot, texts, self.takeOverButton, self.giveBackButton, self.doneButton, self.stopButton])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10.0
        row.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(row)

        self.hintView.backgroundColor = UIColor(white: 0.08, alpha: 0.92)
        self.hintView.layer.cornerRadius = 14.0
        self.hintView.layer.cornerCurve = .continuous
        self.hintView.alpha = 0.0
        self.hintView.isUserInteractionEnabled = false
        self.hintView.translatesAutoresizingMaskIntoConstraints = false
        self.hintView.accessibilityIdentifier = "relay-agent-browser-hint"
        self.hintLabel.font = .systemFont(ofSize: 13.0, weight: .medium)
        self.hintLabel.textColor = .white
        self.hintLabel.numberOfLines = 2
        self.hintLabel.textAlignment = .center
        self.hintLabel.translatesAutoresizingMaskIntoConstraints = false
        self.hintView.addSubview(self.hintLabel)
        self.addSubview(self.hintView)

        NSLayoutConstraint.activate([
            self.dot.widthAnchor.constraint(equalToConstant: 8.0),
            self.dot.heightAnchor.constraint(equalToConstant: 8.0),
            row.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 14.0),
            row.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -12.0),
            row.topAnchor.constraint(equalTo: self.topAnchor, constant: 10.0),
            row.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -10.0),
            self.hintView.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.hintView.widthAnchor.constraint(lessThanOrEqualTo: self.widthAnchor),
            self.hintView.bottomAnchor.constraint(equalTo: self.topAnchor, constant: -8.0),
            self.hintLabel.leadingAnchor.constraint(equalTo: self.hintView.leadingAnchor, constant: 14.0),
            self.hintLabel.trailingAnchor.constraint(equalTo: self.hintView.trailingAnchor, constant: -14.0),
            self.hintLabel.topAnchor.constraint(equalTo: self.hintView.topAnchor, constant: 8.0),
            self.hintLabel.bottomAnchor.constraint(equalTo: self.hintView.bottomAnchor, constant: -8.0)
        ])
        self.showDriving()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(name: String) {
        self.name = name
        if self.mode == .driving {
            self.titleLabel.text = "\(name) is using this page"
        }
    }

    func update(activity: String) {
        guard self.mode == .driving else { return }
        self.activityLabel.text = activity
        self.activityLabel.isHidden = activity.isEmpty
    }

    /// The line that says the bot can run its own code here without asking, or nil.
    func update(codeGrant line: String?) {
        if let line {
            self.codeLabel.text = line
            self.codeLabel.isHidden = false
        } else {
            self.codeLabel.text = nil
            self.codeLabel.isHidden = true
        }
    }

    /// Whether Stop offers Stop and Forget Permission on touch and hold (the bot is always allowed).
    func update(forgettable: Bool) {
        self.stopButton.menu = forgettable ? UIMenu(children: [
            UIAction(title: "Stop and Forget Permission", image: UIImage(systemName: "xmark.shield"), attributes: .destructive) { [weak self] _ in
                self?.onStop?(true)
            }
        ]) : nil
    }

    func showDriving() {
        self.mode = .driving
        self.titleLabel.text = "\(self.name) is using this page"
        self.activityLabel.text = ""
        self.activityLabel.isHidden = true
        self.setButtons(takeOver: true, giveBack: false, done: false)
    }

    func showHandOver(reason: String) {
        self.mode = .handedOver
        self.titleLabel.text = "\(self.name) handed you the page"
        self.activityLabel.text = reason + "\nTap Done when you're finished."
        self.activityLabel.isHidden = false
        self.setButtons(takeOver: false, giveBack: false, done: true)
    }

    /// `refused`: the bot's commands turned away meanwhile (it is told when the person gives the page back).
    func showPersonHasPage(refused: Int) {
        self.mode = .personHasPage
        self.titleLabel.text = "You have the page"
        let requests = refused == 0 ? "" : " · it asked \(refused) time\(refused == 1 ? "" : "s")"
        self.activityLabel.text = "\(self.name) waits until you give it back\(requests)."
        self.activityLabel.isHidden = false
        self.setButtons(takeOver: false, giveBack: true, done: false)
    }

    private func setButtons(takeOver: Bool, giveBack: Bool, done: Bool) {
        self.takeOverButton.isHidden = !takeOver
        self.giveBackButton.isHidden = !giveBack
        self.doneButton.isHidden = !done
        if !takeOver {
            self.hideHint()
        }
    }

    /// A line above the bar for a few seconds.
    func showHint(_ text: String) {
        self.hintLabel.text = text
        self.hintGeneration += 1
        let generation = self.hintGeneration
        UIView.animate(withDuration: 0.2) {
            self.hintView.alpha = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.hintGeneration == generation else { return }
            self.hideHint()
        }
    }

    private func hideHint() {
        UIView.animate(withDuration: 0.3) {
            self.hintView.alpha = 0.0
        }
    }

    var debugText: String {
        let buttons = [(self.takeOverButton, "[Take over]"), (self.giveBackButton, "[Give back]"), (self.doneButton, "[Done]")].filter { !$0.0.isHidden }.map(\.1)
        return ([self.titleLabel.text ?? "", self.codeLabel.isHidden ? "" : (self.codeLabel.text ?? ""), self.activityLabel.isHidden ? "" : (self.activityLabel.text ?? "")] + buttons + [self.stopButton.menu == nil ? "[Stop]" : "[Stop (hold: Forget)]", self.hintView.alpha > 0.0 ? "hint: \(self.hintLabel.text ?? "")" : ""]).filter { !$0.isEmpty }.joined(separator: " | ")
    }
}

/// A page a bot app's `relay.browse` shows the person (a sign-in it needs): the browser it opened, a bar with the
/// reason, Done and Stop, and a check every half second that the browser is still there.
@MainActor
final class RelayAppPersonPage {
    private weak var browser: BrowserScreen?
    private weak var root: NavigationController?
    private let bar: RelayAgentBrowserBar
    private var continuation: CheckedContinuation<String, Never>?
    private var outcome: String?
    private var timer: Foundation.Timer?

    init(browser: BrowserScreen, root: NavigationController, appName: String, reason: String) {
        self.browser = browser
        self.root = root
        self.bar = RelayAgentBrowserBar(name: appName)
        self.bar.showHandOver(reason: reason)
        self.bar.onDone = { [weak self] in
            self?.finish("done")
        }
        self.bar.onStop = { [weak self] _ in
            self?.finish("stopped")
        }
        self.bar.translatesAutoresizingMaskIntoConstraints = false
        self.timer = Foundation.Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
    }

    var debugText: String {
        return self.bar.debugText
    }

    private func tick() {
        guard let browser = self.browser, let root = self.root, root.viewControllers.contains(where: { $0 === browser }) else {
            self.finish("closed")
            return
        }
        if self.bar.superview == nil, browser.isViewLoaded {
            let container = browser.view!
            container.addSubview(self.bar)
            NSLayoutConstraint.activate([
                self.bar.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 12.0),
                self.bar.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -12.0),
                self.bar.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor, constant: -64.0)
            ])
        }
    }

    func wait() async -> String {
        if let outcome = self.outcome {
            return outcome
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.tick()
        }
    }

    /// Ends it: Done also closes the browser (the app continues), Stop and a cancel leave it to the person.
    func finish(_ outcome: String) {
        guard self.outcome == nil else {
            return
        }
        self.outcome = outcome
        self.timer?.invalidate()
        self.timer = nil
        self.bar.removeFromSuperview()
        if outcome == "done", let browser = self.browser {
            if let root = self.root, root.viewControllers.contains(where: { $0 === browser }) {
                root.filterController(browser, animated: true)
            } else {
                browser.dismiss()
            }
        }
        if let continuation = self.continuation {
            self.continuation = nil
            continuation.resume(returning: outcome)
        }
    }
}

#if DEBUG
/// Debug remote `agent-browser do=frames`: a 1 pt view, almost transparent, whose colour changes on every display
/// frame, so a headless simulator keeps refreshing (its screenshots and injected touches wait for a refresh).
@MainActor
final class RelayDebugFrameKeeper: NSObject {
    static let shared = RelayDebugFrameKeeper()
    private var view: UIView?
    private var link: CADisplayLink?
    private var flip = false

    var isOn: Bool { self.link != nil }

    func set(on: Bool, in container: UIView?) {
        if on, self.link == nil, let container {
            let view = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            view.alpha = 0.02
            container.addSubview(view)
            self.view = view
            let link = CADisplayLink(target: self, selector: #selector(self.tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !on {
            self.link?.invalidate()
            self.link = nil
            self.view?.removeFromSuperview()
            self.view = nil
        }
    }

    @objc private func tick() {
        self.flip.toggle()
        self.view?.backgroundColor = self.flip ? .black : .white
        self.view?.superview?.bringSubviewToFront(self.view!)
    }
}
#endif
