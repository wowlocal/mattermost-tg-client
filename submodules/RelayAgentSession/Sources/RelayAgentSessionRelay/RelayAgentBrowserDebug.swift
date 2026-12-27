#if DEBUG
import Foundation
import UIKit
import WebKit
import SwiftSignalKit
import Display
import AccountContext
import BrowserUI
import MattermostSync
import MattermostUI
import RelayAgentBrowser
import RelayApps
import RelayAppsCore
import RelayAgentSession
import RelayBrowserKit

// Debug remote (`tools/relay-remote.py <udid> agent-browser do=<…>`): the prompts' buttons and the bar's, through the
// same code as the taps, and the coordinator's state. do: state, allow, allow-always, deny, done, stop, forget,
// takeover, giveback, eval-once, eval-site, eval-deny, ws-reconnect (drop the WebSocket and connect again at once),
// js (run test code in the page world of the browser on top or the minimized one), cloud-state, cloud-commit,
// cloud-bringback, cloud-fence, cloud-refresh (the cloud browser hand-off).
extension RelayAgentBrowserCoordinator {
    func installDebugCommands() {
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
                if let context = self.context, let root = self.rootController, let url = command["url"] as? String, !url.isEmpty {
                    root.pushViewController(BrowserScreen(context: context, subject: .webPage(url: url)))
                } else {
                    error = "browse needs url="
                }
            // `frames on=1|0`: keeps the simulator drawing (a 1 pt view whose colour changes every frame). Headless
            // simulators capture screenshots and deliver AXe's touches on a display refresh, so on a screen where
            // nothing moves (a sheet, the keyboard put away) they waited minutes. Tests only.
            case "frames":
                RelayDebugFrameKeeper.shared.set(on: (command["on"] as? String ?? "1") != "0", in: self.mainWindow?.hostView.containerView)
                extra["frames"] = RelayDebugFrameKeeper.shared.isOn
            case "minimize":
                if let screen = self.rootController?.viewControllers.last as? BrowserScreen {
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
                if let screen = self.rootController?.viewControllers.last as? BrowserScreen {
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
                let which = command["which"] as? String ?? "top"
                let webView: WKWebView?
                if which == "agent" {
                    // The agent's own page, on the stage or watched (docs/relay-agent-offscreen.md); `task=<key>`: that
                    // task's page.
                    if let task = command["task"] as? String, !task.isEmpty {
                        webView = self.session.agentPageWebView(task: task)
                    } else {
                        webView = self.session.agentPageWebView
                    }
                } else {
                    let screen = which == "minimized" ? self.minimizedBrowser() : self.rootController?.viewControllers.reversed().compactMap({ $0 as? BrowserScreen }).first
                    webView = screen?.relayAgentWebView
                }
                if let webView, !code.isEmpty {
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
                // `bot=<user id>`: the descriptor as that bot's DM would get it (its own tasks' titles and pages).
                self.browsing.debugBot = (command["bot"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            case "clear-history":
                self.clearBrowsingHistory()
            case "allow", "allow-always", "deny":
                if !self.session.answerConsent(what == "allow" ? .allow : (what == "allow-always" ? .always : .deny)) {
                    error = "no permission prompt"
                }
            // Tasks (docs/relay-agent-tasks.md, "DEBUG remotes"): `task=<bot user id>/<task id>` (the default task:
            // `<bot>/`) names the task; without it the verbs act on the only task, or the front one. `stop task=` is
            // one task's Stop; `stop` without one and `stop-all` are Stop all.
            case "done":
                if !self.session.finishHandOver(task: command["task"] as? String) {
                    error = "the page is not handed over"
                }
            case "stop", "forget":
                if what == "stop", let task = command["task"] as? String, !task.isEmpty {
                    if !self.session.stop(task: task) {
                        error = "no task \(task)"
                    }
                } else {
                    self.session.stop(forget: what == "forget")
                }
            case "stop-all":
                self.session.stop(forget: false)
            case "takeover":
                if !self.session.takeOver(task: command["task"] as? String) {
                    error = "cannot take over now (no browser, already taken over, or handed over)"
                }
            case "giveback":
                if !self.session.giveBackPage(task: command["task"] as? String) {
                    error = "the person does not have the page"
                }
            // Browser v2 (docs/relay-browser-v2.md): `pause-touch` as a tap on the agent's page (D4); `favorite-add
            // url= title=`, `favorite-clear`; `language lang=ru|en|auto` pins the agent's words.
            case "pause-touch":
                if !self.session.pauseByTouch(task: command["task"] as? String) {
                    error = "no live agent page to pause"
                }
            case "favorite-add":
                if let url = command["url"] as? String, self.favorites.add(url: url, title: command["title"] as? String ?? "") {
                    self.saveFavorites()
                } else {
                    error = "favorite-add needs an http(s) url="
                }
            case "favorite-clear":
                self.favorites = RelayBrowserFavorites()
                self.saveFavorites()
            // Phase 3 (3.3): the hub's «Изменить» (`start-edit on=1|0`, `start-edit-move from= to=`,
            // `start-edit-remove host=`), a chip (`start-ask n=`), «Все» under the chat links (`start-chats-all`).
            case "start-edit", "start-edit-move", "start-edit-remove", "start-ask", "start-chats-all":
                guard let startPage = self.startPages.compactMap({ $0.view }).first(where: { $0.window != nil && !$0.isHidden }) else {
                    error = "no start page shown"
                    break
                }
                switch what {
                case "start-edit":
                    let ok = (command["on"] as? String ?? "1") != "0" ? startPage.beginEditingFavorites() : startPage.endEditingFavorites()
                    if !ok {
                        error = "no favourites to edit, or already in that mode"
                    }
                case "start-edit-move":
                    if !startPage.moveFavorite(from: Int(command["from"] as? String ?? "") ?? -1, to: Int(command["to"] as? String ?? "") ?? -1) {
                        error = "not editing, or no such tiles"
                    }
                case "start-edit-remove":
                    if !startPage.removeFavorite(host: command["host"] as? String ?? "") {
                        error = "not editing, or no such tile"
                    }
                case "start-ask":
                    if !startPage.performAsk(index: Int(command["n"] as? String ?? "0") ?? 0) {
                        error = "no such chip"
                    }
                default:
                    if (command["on"] as? String ?? "1") != "0" {
                        startPage.showAllChatLinks()
                    } else if !startPage.dismissAllChatLinks() {
                        error = "the list is not shown"
                    }
                }
            case "pop":
                // The top screen goes (back from the bot's chat a chip opened, or a start page).
                if let root = self.rootController, root.viewControllers.count > 1 {
                    _ = root.popViewController(animated: false)
                } else {
                    error = "nothing to pop"
                }
            case "browser-tile":
                // As the Apps tab's Browser tile opens it (RelayAppsTabController.relayAppsOpenBrowser).
                if let context = self.context, let root = self.rootController {
                    let browser = BrowserScreen(context: context, subject: .webPage(url: "about:blank"))
                    browser.relayFocusAddressOnAppear = BrowserScreen.relayStartPageFactory == nil
                    browser.relayWantsStartPage = true
                    root.pushViewController(browser)
                } else {
                    error = "no root controller"
                }
            // Phase 3 (docs/relay-browser-v2.md, 3.1 and 3.2): `tabs on=1|0` opens the tab overview as ⧉ on the browser on
            // top does (or closes it); `tabs-tap group=agent|background|yours index=N [close=1]` taps a card (or its ✕);
            // `tabs-stop` asks «Стоп» on the agents' group; `island-tap` taps the island; `island on=1|0` switches it
            // (off: the Phase 1–2 chip and capsule).
            case "tabs":
                if (command["on"] as? String ?? "1") != "0" {
                    if !self.showOverview(from: self.rootController?.viewControllers.last as? BrowserScreen) {
                        error = "the overview is off"
                    }
                } else {
                    self.closeOverview()
                }
            case "tabs-tap":
                let group = TabOverviewModel.Group(rawValue: command["group"] as? String ?? "agent") ?? .agent
                let index = Int(command["index"] as? String ?? "0") ?? 0
                if !(self.overviewController?.debugTap(group: group, index: index, close: (command["close"] as? String ?? "0") == "1") ?? false) {
                    error = "no such card"
                }
            case "tabs-stop":
                if let overview = self.overviewController {
                    overview.debugStopAll()
                } else {
                    error = "no overview"
                }
            case "island-tap":
                if !self.session.debugTapIsland() {
                    error = "no island"
                }
            case "island-demo":
                // `state=working|needs|done|off`: a made-up task on the strip (or the island), for renders of its
                // looks. `done`: the bot's turn ended now («✓ Готово» for a few seconds, then the strip leaves).
                let state = command["state"] as? String ?? "working"
                if state == "off" {
                    AgentBrowserSession.debugIslandTasks = []
                } else {
                    let needs = state == "needs"
                    let done = state == "done"
                    // `count=N`: N such tasks (a tap then opens the task list, as with several real ones).
                    let count = max(1, min(5, Int(command["count"] as? String ?? "1") ?? 1))
                    AgentBrowserSession.debugIslandTasks = (0 ..< count).map { index in RelayIslandModel.Task(
                        id: index == 0 ? "debug/island-demo" : "debug/island-demo-\(index)",
                        bot: command["bot"] as? String ?? "Agent Browser",
                        title: command["title"] as? String ?? (needs ? "Запись МИД · Минск" : "DNS · корзина"),
                        site: command["site"] as? String ?? (needs ? "zapis.mfa.gov.by" : "dns-shop.ru"),
                        state: needs ? .needsYou : (done ? .waiting : .working),
                        icon: command["icon"] as? String ?? (needs ? "👆" : (done ? "✓" : "⌨️")),
                        message: needs ? (command["message"] as? String ?? "Введи код с картинки и нажми Confirm.") : "",
                        finishedAt: done ? Date() : nil
                    ) }
                }
                self.session.refreshIsland()
                extra["island"] = AgentBrowserSession.debugIslandTasks.map { "\($0.state)" }
                extra["strip"] = RelayAgentStatusBar.debugState
            case "island-strip":
                // The strip (RelayAgentStatusBar.swift) is the default; `on=0` brings the floating island back.
                RelayAgentStatusBar.enabled = (command["on"] as? String ?? "1") != "0"
                self.session.refreshIsland()
                extra["islandStatusBar"] = RelayAgentStatusBar.enabled
                extra["strip"] = RelayAgentStatusBar.debugState
            case "fake-call":
                // `on=1|0`: a call's bar without a call (Telegram's call bar look), so the strip's row under a call
                // can be checked on a simulator (docs/relay-agent-status-strip.md, STRIP-F6).
                if !RelayAgentStatusBar.debugFakeCall((command["on"] as? String ?? "1") != "0", rootController: self.rootController) {
                    error = "no root controller"
                }
                self.session.refreshIsland()
                extra["strip"] = RelayAgentStatusBar.debugState
            case "island":
                AgentBrowserSession.usesIsland = (command["on"] as? String ?? "1") != "0"
                self.session.refreshIsland()
                self.backgroundTabsHost?.refreshIndicator()
            case "language":
                // `lang=ru|en|auto` pins the agent's words; `remember=ru|en|clear` sets the remembered conversation
                // language (the start page's).
                if let value = command["lang"] as? String {
                    AgentBrowserSession.languageOverride = AgentLanguage(rawValue: value)
                }
                if let value = command["remember"] as? String {
                    AgentBrowserSession.setRememberedLanguage(AgentLanguage(rawValue: value))
                }
            case "task-list":
                if (command["on"] as? String ?? "1") != "0" {
                    if !self.session.showList() {
                        error = "no task pages"
                    }
                } else {
                    self.session.hideList()
                }
            case "max-pages":
                let n = Int(command["n"] as? String ?? "") ?? 0
                self.session.maxLivePagesOverride = n > 0 ? n : nil
            case "evict-after":
                if let raw = command["s"] as? String, let seconds = Double(raw) {
                    self.session.evictableAfter = max(0.0, seconds)
                } else {
                    error = "evict-after needs s=<seconds>"
                }
            case "person-held-limit":
                if let raw = command["s"] as? String, let seconds = Double(raw) {
                    self.session.personHeldLimit = max(1.0, seconds)
                } else {
                    error = "person-held-limit needs s=<seconds>"
                }
            case "memory-warning":
                self.session.handleMemoryWarning()
            // `notification-open task=<key>`: what a tap on the task's attention notification does (the response
            // handler Relay's notification delegate calls), with the user info the session posts.
            case "notification-open":
                var info: [AnyHashable: Any] = ["relayAgent": "relay-agent-debug", "relayAgentAccount": self.session.account.rawValue]
                if let task = command["task"] as? String, !task.isEmpty {
                    info["relayAgentTask"] = task
                }
                _ = RelayAgentBrowserCoordinator.handleNotificationResponse(userInfo: info)
            case "eval-once", "eval-site", "eval-deny":
                if !self.session.answerEval(what == "eval-once" ? .once : (what == "eval-site" ? .site : .deny)) {
                    error = "no eval sheet"
                }
            // Offscreen (docs/relay-agent-offscreen.md): `watch` as the chip's tap, `unwatch` as the bar's ⌄,
            // `offscreen on=0|1`, `keep-awake-gap s=<seconds>` (tests: the gap after the last command),
            // `request-done|request-cant|request-stop` as the request card's buttons.
            case "watch":
                let watched: Bool
                if let task = command["task"] as? String, !task.isEmpty {
                    watched = self.session.watchAgentPage(task: task)
                } else {
                    watched = self.session.watchAgentPage()
                }
                if !watched {
                    error = "no agent page to watch (or it cannot be shown now)"
                }
            case "unwatch":
                if !self.session.isWatchingAgentPage {
                    error = "the agent page is not watched"
                } else {
                    self.session.unwatchAgentPage()
                }
            case "offscreen":
                self.session.offscreenEnabled = (command["on"] as? String ?? "1") != "0"
            // `crash-page [which=agent|top]`: ends the page's web content process (WebKit's test SPI, DEBUG builds only)
            // to check the reload and the agent's `page_crashed`.
            case "crash-page":
                let which = command["which"] as? String ?? "agent"
                let taskWebView = (command["task"] as? String).flatMap { self.session.agentPageWebView(task: $0) }
                let webView = which == "agent" ? (taskWebView ?? self.session.agentPageWebView) : self.rootController?.viewControllers.reversed().compactMap({ $0 as? BrowserScreen }).first?.relayAgentWebView
                let selector = NSSelectorFromString("_killWebContentProcess")
                if let webView, webView.responds(to: selector) {
                    webView.perform(selector)
                } else {
                    error = "crash-page needs a page (which=agent|top)"
                }
            case "keep-awake-gap":
                if let raw = command["s"] as? String, let seconds = Double(raw) {
                    self.session.keepAwakeGap = max(1.0, seconds)
                } else {
                    error = "keep-awake-gap needs s=<seconds>"
                }
            case "request-done":
                if !self.session.finishHandOver(task: command["task"] as? String) {
                    error = "the page is not handed over"
                }
            case "request-cant":
                if !self.session.declineHandOver(task: command["task"] as? String) {
                    error = "the page is not handed over"
                }
            case "request-stop":
                if !self.session.stop(task: command["task"] as? String) {
                    error = "no task"
                }
            case "ws-reconnect":
                let accountId = self.accountId
                Task {
                    let done = await MattermostSync.agentBrowserReconnectWebSocket(accountId: accountId)
                    await MainActor.run {
                        self.session.note(done ? "websocket: reconnect forced" : "websocket: no socket to reconnect")
                    }
                }
            // The cloud browser hand-off (docs/relay-cloud-handoff.md): `cloud-state` (its state under `cloud`),
            // `cloud-commit` (commits as a hide would while Relay stays open), `cloud-bringback site=`,
            // `cloud-fence on=1|0 [task=]` (fences a task's page as a commit does, without the plugin), `cloud-refresh`
            // (the setting and the routes again).
            case "cloud-state":
                break
            case "cloud-commit":
                extra["committed"] = self.session.cloudDebugCommit()
            case "cloud-bringback":
                if let site = command["site"] as? String, !site.isEmpty {
                    self.session.cloudDebugBringBack(site: site)
                } else {
                    error = "cloud-bringback needs site="
                }
            case "cloud-fence":
                if !self.session.cloudDebugFence(task: command["task"] as? String, on: (command["on"] as? String ?? "1") != "0") {
                    error = "no task, or the hand-off is not set up"
                }
            case "cloud-forget-refused":
                self.session.cloudDebugForgetRefused()
            case "cloud-refresh":
                self.session.cloudDebugRefresh()
            // The Live Activity: `activity` (its state), `activity-details on=1|0` (the setting «Подробности на
            // заблокированном экране»; no settings screen has the agent's switches yet), `activity-enabled on=1|0`
            // (Relay's own switch), `activity-refresh`, `activity-end`, `activity-link task=` (the tap's link, as the
            // URL opener runs it), `activity-fake state=working|paused|cloud|needs|confirm|done|bg bot= title= site=
            // step= message= summary= steps= more= bg=` (made-up content for shots; `off=1` back to the real one),
            // `activity-server` (the browser plugin's view of the push registration, phase B).
            case "activity", "activity-refresh":
                RelayLiveActivityController.shared.refresh(.changed, force: what == "activity-refresh")
            case "activity-details":
                RelayLiveActivityController.shared.lockDetails = (command["on"] as? String ?? "1") != "0"
            case "activity-enabled":
                RelayLiveActivityController.shared.enabled = (command["on"] as? String ?? "1") != "0"
            case "activity-end":
                RelayLiveActivityController.shared.debugEnd()
            case "activity-server":
                // The plugin's view of the push registration (phase B); read it from `activity.push.server` a moment later.
                RelayLiveActivityController.shared.debugFetchServer()
            case "activity-link":
                RelayAgentBrowserCoordinator.openActivityLink(account: command["account"] as? String ?? self.session.account.rawValue, task: command["task"] as? String ?? "")
            case "activity-fake":
                if (command["off"] as? String) == "1" {
                    RelayLiveActivityController.shared.debugFake(nil)
                } else {
                    let raw = command["state"] as? String ?? "working"
                    guard let state = RelayActivityContent.State(rawValue: raw) else {
                        error = "activity-fake: unknown state \(raw)"
                        break
                    }
                    func int(_ key: String) -> Int { Int(command[key] as? String ?? "") ?? 0 }
                    let now = Int(Date().timeIntervalSince1970)
                    let started = now - (Int(command["elapsed"] as? String ?? "") ?? 95)
                    let stops = state == .paused || state == .needsYou || state == .confirm || state == .done
                    let content = RelayActivityContent(state: state, account: self.session.account.rawValue, task: command["task"] as? String ?? "debug/fake", bot: command["bot"] as? String ?? "Виталик", icon: command["icon"] as? String ?? "👆", steps: int("steps"), started: state == .backgroundOnly ? 0 : started, stopped: stops ? now : 0, more: int("more"), backgroundTabs: int("bg"), playing: (command["playing"] as? String) == "1", lang: command["lang"] as? String ?? "ru", lockDetails: RelayLiveActivityController.shared.lockDetails, updated: now, title: command["title"] as? String ?? "", site: command["site"] as? String ?? "", step: command["step"] as? String ?? "", message: command["message"] as? String ?? "", summary: command["summary"] as? String ?? "")
                    RelayLiveActivityController.shared.debugFake(content)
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
                    if what.hasPrefix("cloud-") {
                        state["cloud"] = self.session.cloudDebugState()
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
                if let root = self.rootController {
                    root.popToRoot(animated: false)
                    if let tabs = self.rootTabController, let index = tabs.controllers.firstIndex(where: { $0 is RelayAppsTabController }) {
                        tabs.selectedIndex = index
                    } else {
                        error = "no Apps tab"
                    }
                }
            case "open":
                if manager.app(appId) != nil, !manager.hasPage(appId) {
                    error = "\(appId) is a widget-only app (relay.json page: false): no page to open"
                } else if let context = self.context, let root = self.rootController, manager.app(appId) != nil {
                    let screen = RelayAppScreen(context: context, appId: appId)
                    screen.coversFullWidthMaster = root.fillingMaster
                    root.pushViewController(screen)
                    let report = await screen.loadReport(version: manager.app(appId)?.headVersion ?? "", timeout: 8.0)
                    extra["load"] = report
                } else {
                    error = "no app \(appId)"
                }
            case "close":
                if let screen = manager.openRelayScreens(appId: appId).first ?? (self.rootController?.viewControllers.last as? RelayAppScreen) {
                    screen.agentPageClose()
                } else {
                    error = "no open app"
                }
            case "browser-tile":
                if let tabs = self.rootTabController, let tab = tabs.controllers.first(where: { $0 is RelayAppsTabController }) as? RelayAppsTabController {
                    tab.debugOpenBrowser()
                } else {
                    error = "no Apps tab"
                }
            case "person-done", "person-stop":
                if let page = self.session.personPage {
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
            // `widget-remove`, `widget-show`, `tab-scroll y=`, `morph-slow factor=`, `morph-state`, `rotate to=`, `scrollbench
            // [matrix=quick|full|smoke]`, `bench-state`, `renderer value=`, `renderer-choice app= widget= value=`. The
            // state's `nativeWidgets` has the Telegram-rendered ones (problem, first frame ms).
            case "widgets":
                extra["tiles"] = self.appsTab()?.debugTiles() ?? []
            // `icon app= value=hide|show|default`: the person's Hide Icon / Show Icon, as the menus do it (default: follow
            // the bot and the manifest again); the state's manifests have `iconHidden`, `iconChoice`, `botShowIcon`.
            case "icon":
                switch command["value"] as? String ?? "" {
                case "hide":
                    manager.setIconChoice(app: appId, shown: false)
                case "show":
                    manager.setIconChoice(app: appId, shown: true)
                case "default":
                    manager.setIconChoice(app: appId, shown: nil)
                default:
                    error = "value: hide, show or default"
                }
                extra["iconHidden"] = manager.iconHidden(appId)
            // `widget-menu app= [widget=]`: the tile's long-press menu as titles (widget-only apps: no Open).
            case "widget-menu":
                let widget = (command["widget"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if let titles = self.appsTab()?.debugMenu(appId: appId, widget: widget) {
                    extra["menu"] = titles
                } else {
                    error = "no such tile"
                }
            // `renderer value=manifest|web|telegram` (docs/relay-telegram-widgets.md §4.2): which renderer draws the
            // widgets that have both entries; `manifest` follows the person's menu choice and then `relay.json`.
            // `renderer-choice app= widget= value=web|telegram|manifest`: the menu's switch, as the person does it.
            case "renderer":
                let value = command["value"] as? String ?? "manifest"
                if ["manifest", "web", "telegram"].contains(value) {
                    manager.setRendererOverride(value)
                } else {
                    error = "value: manifest, web or telegram"
                }
            case "renderer-choice":
                let value = command["value"] as? String ?? "manifest"
                let widget = command["widget"] as? String ?? ""
                if manager.layout.widget(appId, widget) == nil {
                    error = "no widget \(appId)/\(widget)"
                } else if ["manifest", "web", "telegram"].contains(value) {
                    manager.setWidgetRenderer(app: appId, widget: widget, renderer: value == "manifest" ? nil : value)
                } else {
                    error = "value: manifest, web or telegram"
                }
            case "tap":
                if let tab = self.appsTab() {
                    let widget = (command["widget"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    if !tab.debugOpen(appId: appId, widget: widget) {
                        error = "no such tile"
                    } else {
                        // A widget-only app's tile, or a widget that says "opens": false: the tap opened nothing.
                        extra["opens"] = manager.hasPage(appId) && (widget.flatMap { manager.layout.widget(appId, $0)?.opensApp } ?? true)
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
            // The expanded card (docs/relay-apps-layout.md): `card-state` (state, rects, marks, frame probes),
            // `card-collapse`, `card-fullscreen`, `card-swipe fraction= release=0|1`, `card-slow factor=`,
            // `open-mode app= value=card|fullscreen|default` (the menu's Tap Opens), `move app= [widget=] to=`
            // (Move to Top is to=1), `layout-report` (what the device tells the bots).
            case "card-state":
                extra["card"] = self.appsTab()?.debugCardState() ?? [:]
            case "card-collapse", "card-fullscreen", "card-swipe":
                let fraction = CGFloat(Double(command["fraction"] as? String ?? "0.5") ?? 0.5)
                let release = (command["release"] as? String ?? "1") != "0"
                if !(self.appsTab()?.debugCard(String(what.dropFirst(5)), fraction: fraction, release: release) ?? false) {
                    error = "no card"
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
                extra["card"] = self.appsTab()?.debugCardState() ?? [:]
            // `card-js code=`: runs code in the card's page (and gives its scroll view's offset and insets).
            case "card-js":
                guard let webView = self.appsTab()?.debugCardWebView else {
                    error = "no card"
                    break
                }
                let scroll = webView.scrollView
                extra["scroll"] = ["offsetY": scroll.contentOffset.y, "insetTop": scroll.adjustedContentInset.top, "contentHeight": scroll.contentSize.height, "height": scroll.bounds.height, "frame": NSCoder.string(for: webView.frame)]
                do {
                    let value = try await webView.callAsyncJavaScript(command["code"] as? String ?? "return null", arguments: [:], in: nil, contentWorld: .page)
                    extra["value"] = value.map { "\($0)" } ?? NSNull()
                } catch let e {
                    error = "\(e)"
                }
            // `chats-tab`: the first tab (Chats), as a tap on it (iPad: the split comes back).
            case "chats-tab":
                if let tabs = self.rootTabController {
                    tabs.selectedIndex = 0
                    extra["selected"] = tabs.selectedIndex
                }
            // `ask app=`: the card's / menu's "Ask <bot>" (a chat pushed; iPad: Chats take over from the Apps tab).
            case "ask":
                if let tab = self.appsTab(), let app = manager.app(appId) {
                    tab.relayAppsAskBot(app)
                } else {
                    error = "no such app"
                }
            // `nav-state`: what the navigation shows (iPad: the split filled by the Apps tab, or not).
            case "nav-state":
                if let root = self.rootController {
                    extra["fillingMaster"] = root.fillingMaster
                    extra["controllers"] = root.viewControllers.map { String(describing: type(of: $0)) }
                    extra["selectedTab"] = self.rootTabController?.selectedIndex ?? -1
                }
            // `window-frame w= h=`: lays the app out at a Split View / Stage Manager size (the window's frame takes
            // the size, as multitasking gives it; w=0 restores the screen's). For the iPad option screenshots.
            case "window-frame":
                if let window = self.rootTabController?.view.window {
                    let w = (command["w"] as? NSNumber)?.doubleValue ?? Double(command["w"] as? String ?? "") ?? 0.0
                    let h = (command["h"] as? NSNumber)?.doubleValue ?? Double(command["h"] as? String ?? "") ?? 0.0
                    let screen = window.windowScene?.coordinateSpace.bounds ?? window.screen.bounds
                    window.transform = .identity
                    if (command["rotated"] as? String) == "1" {
                        // Landscape where the simulator cannot rotate (headless, iPadOS keeps a resizable app's
                        // orientation the person's): the window is laid out landscape and turned on the screen.
                        window.bounds = CGRect(x: 0.0, y: 0.0, width: w, height: h)
                        window.center = CGPoint(x: screen.midX, y: screen.midY)
                        window.transform = CGAffineTransform(rotationAngle: -CGFloat.pi / 2.0)
                    } else {
                        window.frame = w > 0.0 ? CGRect(x: 0.0, y: 0.0, width: w, height: h > 0.0 ? h : screen.height) : screen
                    }
                    window.rootViewController?.view.frame = window.bounds
                    let rotated = (command["rotated"] as? String) == "1"
                    debugLayoutWindowContent(window, size: window.bounds.size, orientation: rotated ? .landscapeLeft : .portrait)
                    extra["frame"] = NSCoder.string(for: window.frame)
                    extra["bounds"] = NSCoder.string(for: window.bounds)
                }
            case "card-slow":
                RelayAppsGridView.debugSetCardSlow(Double(command["factor"] as? String ?? "1") ?? 1.0)
            // `warm value=on|off`: the warm web page for app opens (RelayWarmWebProcess), off to measure without it.
            case "warm":
                RelayWarmWebProcess.debugDisabled = (command["value"] as? String) == "off"
                extra["warm"] = manager.warmProcess.debugState()
            case "open-mode":
                switch command["value"] as? String ?? "" {
                case "card":
                    manager.setOpenMode(app: appId, mode: .expand)
                case "fullscreen":
                    manager.setOpenMode(app: appId, mode: .fullscreen)
                case "default":
                    manager.setOpenMode(app: appId, mode: nil)
                default:
                    error = "value: card, fullscreen or default"
                }
                extra["openMode"] = ["widget": manager.openMode(appId, icon: false).rawValue, "icon": manager.openMode(appId, icon: true).rawValue]
            case "move":
                let widget = (command["widget"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if !(self.appsTab()?.debugMove(appId: appId, widget: widget, to: Int(command["to"] as? String ?? "1") ?? 1) ?? false) {
                    error = "no such tile"
                }
            case "layout-report":
                extra["report"] = manager.layoutReportBody()
            // `rotate to=portrait|landscape`: asks the scene for that orientation (the morph's rotation checks).
            case "rotate":
                if #available(iOS 16.0, *), let scene = self.mainWindow?.hostView.containerView.window?.windowScene {
                    let landscape = (command["to"] as? String ?? "portrait") == "landscape"
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait), errorHandler: nil)
                } else {
                    error = "no window scene"
                }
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
                guard let screen = manager.openRelayScreens(appId: appId).first ?? (self.rootController?.viewControllers.last as? RelayAppScreen), let webView = screen.agentPageWebView else {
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
            state["personPage"] = self.session.personPage?.debugText ?? ""
            state["widgets"] = manager.widgets.debugState()
            state["nativeWidgets"] = manager.nativeWidgets.debugState()
            state["bench"] = RelayScrollBenchmark.status
            // `geometry`: where the last morph put things, in window coordinates (its rect against the tile's own);
            // `probe`: its hand-over, frame by frame (the frames with two pictures of the tile or none).
            state["morph"] = ["last": RelayAppMorph.lastMarks, "slowFactor": RelayAppMorph.slowFactor, "screen": (self.rootController?.viewControllers.last as? RelayAppScreen)?.morphDebugState ?? [:], "geometry": RelayAppMorph.lastGeometry, "probe": RelayAppMorph.lastProbe]
            for (key, value) in extra {
                state[key] = value
            }
            if let top = self.rootController?.viewControllers.last {
                state["top"] = "\(type(of: top))"
            }
            if let screen = (self.rootController?.viewControllers.last as? RelayAppScreen) {
                state["openApp"] = screen.appId
                state["shownVersion"] = screen.shownVersion ?? ""
                state["loads"] = screen.loadCount
                state["console"] = Array((screen.agentPageConsole() ?? []).suffix(40))
                state["url"] = screen.agentPageWebView?.url?.absoluteString ?? ""
            }
            completion(error == nil, error, state)
        }
    }

    /// The session's state plus Relay's navigation: the screen on top, browsers on the stack and minimized.
    private func debugState() -> [String: Any] {
        var state = self.session.debugState()
        // The Live Activity (docs/relay-live-activity.md): id, state, the content sent (and its two tiers' lines).
        state["activity"] = RelayLiveActivityController.shared.debugState()
        if let top = self.rootController?.viewControllers.last {
            state["top"] = "\(type(of: top))"
        }
        if let root = self.rootController {
            state["browsersOnStack"] = root.viewControllers.filter { $0 is BrowserScreen }.count
            state["browsersMinimized"] = (root.minimizedContainer?.controllers ?? []).filter { $0 is BrowserScreen }.count
        }
        // Offscreen: the staged screens, whether the stage is in the window and under the root (index 0 or below
        // it), the overlay, the notifications posted.
        state["stagedScreens"] = self.stagedScreens.count
        state["transitScreens"] = self.transitScreens.count
        state["closedWebViewsAlive"] = RelayAgentBrowserCoordinator.closedWebViewsAlive
        state["stageInWindow"] = self.session.stage.isInstalled
        if let container = self.windowContainerView, let index = container.subviews.firstIndex(where: { $0 === self.session.stage.view }), let rootView = self.rootController?.view, let rootIndex = container.subviews.firstIndex(where: { $0 === rootView }) {
            state["stageUnderRoot"] = index < rootIndex
        }
        state["watchedScreen"] = self.watchedScreen != nil
        state["presenceShown"] = self.presenceController?.isPresented ?? false
        state["notifications"] = Array(self.postedNotifications.suffix(10))
        state["idleTimerDisabled"] = UIApplication.shared.isIdleTimerDisabled
        state["taskKeys"] = self.session.taskKeys()
        state["favorites"] = self.favorites.items.map(\.url)
        // Phase 3: the tab overview (shown, its groups and cards, the footer) and the island (mode, words, frame).
        state["overview"] = self.overviewController?.debugState ?? ["shown": false]
        state["usesIsland"] = AgentBrowserSession.usesIsland
        state["strip"] = RelayAgentStatusBar.debugState
        // PERF-004: every layer of the app's windows with an animation running now (a loop keeps the render server
        // drawing even where nothing changes on screen), with whether it can be seen at all.
        state["animations"] = RelayDebugAnimations.running()
        if let startPage = self.startPages.compactMap({ $0.view }).first(where: { $0.window != nil && !$0.isHidden }) {
            state["startPage"] = startPage.debugText
            state["startPageSections"] = startPage.debugSections
            state["startEditing"] = startPage.isEditingFavorites
            state["startEditHosts"] = startPage.editingFavoriteHosts
            state["startChatsListShown"] = startPage.chatLinksSheetShown
        }
        state["defaultBot"] = self.defaultBot()?.name ?? ""
        state["chatLinks"] = self.chatLinks.prefix(8).map { "\($0.title) — \($0.url) — \($0.sender) — \($0.chat)" }
        if let top = self.rootController?.viewControllers.last as? BrowserScreen, let typing = top.relayTypingView as? RelayStartTypingHost {
            state["startTyping"] = ["query": typing.content.query, "sections": typing.content.debugSections] as [String: Any]
        }
        if let top = self.rootController?.viewControllers.last as? BrowserScreen {
            state["topShowsStartPage"] = top.relayShowsStartPage
            state["topAccessoryShown"] = top.relayBottomAccessoryShown
            state["topBottomChrome"] = top.relayBottomChromeShown
            state["topChromeCollapse"] = Double(top.relayChromeCollapse)
        }
        // The agent's web view on screen (window points), so a test can tap the page where the person would.
        if let webView = self.session.agentPageWebView, let window = webView.window {
            let frame = webView.convert(webView.bounds, to: window)
            state["agentWebViewFrame"] = [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) }
        }
        // Where the keyboard's input goes: the first responder's type, and whether it is inside the stage.
        RelayDebugFirstResponder.found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.relayDebugReportFirstResponder(_:)), to: nil, from: nil, for: nil)
        if let responder = RelayDebugFirstResponder.found {
            state["firstResponder"] = "\(type(of: responder))"
            state["firstResponderInStage"] = (responder as? UIView)?.isDescendant(of: self.session.stage.view) ?? false
        } else {
            state["firstResponder"] = ""
            state["firstResponderInStage"] = false
        }
        return state
    }

    /// The Apps tab of this account, if it is in the root tab bar.
    private func appsTab() -> RelayAppsTabController? {
        return self.rootTabController?.controllers.first(where: { $0 is RelayAppsTabController }) as? RelayAppsTabController
    }
}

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


/// The first responder, for the DEBUG state (an action sent to nil goes to it).
@MainActor
enum RelayDebugFirstResponder {
    static weak var found: UIResponder?
}

extension UIResponder {
    @objc fileprivate func relayDebugReportFirstResponder(_ sender: Any?) {
        MainActor.assumeIsolated {
            RelayDebugFirstResponder.found = self
        }
    }
}

/// DEBUG: the layers with animations in the app's windows (PERF-004): `<views up the tree> <key>: <animation>
/// <seen|unseen>`, unseen when a layer above it is hidden or (nearly) transparent; UIKit's own `match*` animations
/// left out. At most 40.
@MainActor
enum RelayDebugAnimations {
    static func running() -> [String] {
        var out: [String] = []
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else {
                continue
            }
            for window in scene.windows {
                self.walk(window.layer, path: ["\(type(of: window))"], opacity: 1.0, out: &out)
            }
        }
        return out
    }

    private static func walk(_ layer: CALayer, path: [String], opacity: Float, out: inout [String]) {
        if out.count >= 40 {
            return
        }
        let effective = layer.isHidden ? 0.0 : opacity * layer.opacity
        var path = path
        if let view = layer.delegate as? UIView {
            let name = view.accessibilityIdentifier.map { "\(type(of: view))#\($0)" } ?? "\(type(of: view))"
            path = Array((path + [name]).suffix(4))
        }
        for key in layer.animationKeys() ?? [] {
            // UIKit's glass keeps `match*` animations of infinite duration on its layers: they follow another layer
            // and draw nothing by themselves.
            guard let animation = layer.animation(forKey: key), !animation.duration.isInfinite else {
                continue
            }
            let keyPath = (animation as? CAPropertyAnimation)?.keyPath ?? ""
            let repeats = animation.repeatCount.isInfinite ? "∞" : String(format: "%.0f", animation.repeatCount)
            out.append("\(path.joined(separator: " > ")) \(type(of: layer)).\(key) [\(keyPath) \(String(format: "%.2f", animation.duration))s ×\(repeats)] \(effective > 0.02 ? "seen" : "unseen")")
        }
        for sublayer in layer.sublayers ?? [] {
            self.walk(sublayer, path: path, opacity: effective, out: &out)
        }
    }
}
#endif
