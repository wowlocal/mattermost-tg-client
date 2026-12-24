import Foundation
import UIKit
import WebKit
import SwiftSignalKit
import Display
import TelegramCore
import AccountContext
import BrowserUI
import MattermostSync
import MattermostSyncCore
import RelayAgentBrowser
import RelayApps
import RelayAppsCore
import RelayAgentSession
import RelayBrowserKit

/// Relay's host of the agent session (docs/relay-agent-browser.md): RelayAgentSession's `AgentBrowserSession` runs the
/// bots' commands; this adapter gives it Relay's side, one per account:
///
/// - the plugin session: MattermostSync's requests and WebSocket events (`hello` included);
/// - the screens: the navigation stack (the browser or bot app on top, else the minimized browser), `BrowserScreen`
///   (open, minimize, its HTTP sign-in dialog, its website data and user agent), `RelayAppScreen`;
/// - the presentation: the sheets in a Telegram `ViewController` shell on the window's root, Relay's theme;
/// - the permissions: the account's preferences (`RelayAgentBrowserPermissions.key`);
/// - the browsing context (what the person looked at, `page_text`) and, in DEBUG, the debug remote
///   (`RelayAgentBrowserDebug.swift`).
///
/// Its own Bazel module (out of TelegramUI): editing it or the session core rebuilds neither TelegramUI nor the app's
/// other modules, only this module and the link.
@MainActor
public final class RelayAgentBrowserCoordinator {
    static var coordinators: [AccountRecordId: RelayAgentBrowserCoordinator] = [:]

    /// Installs the account's coordinator, or points the existing one at a new application context. `owner` is the
    /// application context (`AuthorizedApplicationContext`): while it is gone, the coordinator has no context, root
    /// or window, as when it held the application context itself before it left TelegramUI.
    public static func install(owner: AnyObject, context: AccountContext, rootController: NavigationController, rootTabController: @escaping () -> TabBarController?, mainWindow: Window1) {
        let accountId = context.account.id
        // One account is on screen at a time: the others' agent pages, chips and questions go (docs/relay-agent-
        // offscreen.md, "Several accounts").
        for (id, other) in self.coordinators where id != accountId {
            other.session.suspendOffscreen(reason: "another account is active")
            other.backgroundTabsHost?.accountLeft()
        }
        if let existing = self.coordinators[accountId] {
            existing.attach(owner: owner, context: context, rootController: rootController, rootTabController: rootTabController, mainWindow: mainWindow)
            existing.session.resumeOffscreen()
            // The process-wide hooks (the keep-awake's idle-timer extension) follow the account on screen.
            existing.installOffscreen()
            existing.installHub()
            existing.installBackgroundTabs()
            return
        }
        let coordinator = RelayAgentBrowserCoordinator(accountId: accountId)
        coordinator.attach(owner: owner, context: context, rootController: rootController, rootTabController: rootTabController, mainWindow: mainWindow)
        self.coordinators[accountId] = coordinator
        coordinator.start()
    }

    let accountId: AccountRecordId
    let session: AgentBrowserSession
    /// What the person looked at (browsing context): the posts they send to bots in DMs carry it.
    let browsing: RelayBrowsingContext
    private weak var owner: AnyObject?
    private weak var weakContext: AccountContext?
    private weak var weakRootController: NavigationController?
    private var rootTabControllerProvider: () -> TabBarController? = { nil }
    private weak var weakMainWindow: Window1?
    private var permissionsDisposable: Disposable?
    private var resignObserver: NSObjectProtocol?
    /// The plugin's `widgets_enabled` (the widgets' kill switch), read at launch and on every WebSocket hello.
    var widgetConfigDisposable: Disposable?
    var widgetConfigObserver: NSObjectProtocol?
    /// Offscreen (docs/relay-agent-offscreen.md, `RelayAgentOffscreen.swift`): the agent's browsers on the stage
    /// (kept here while they are there), the one the person watches (the navigation keeps it), the chip's overlay.
    var stagedScreens: [BrowserScreen] = []
    weak var watchedScreen: BrowserScreen?
    /// Watched pages on their way back to the stage (the navigation's removal animates): kept, and alive for the
    /// session.
    var transitScreens: [BrowserScreen] = []
    var presenceController: RelayAgentPresenceController?
    /// The notifications the agent posted (DEBUG state).
    var postedNotifications: [String] = []
    /// The cloud browser setting's cache (RelayAgentCloud.swift).
    var cloudSettingsDisposable: Disposable?
    /// The apps' background tabs: the indicator and the audio host (RelayAgentBackgroundTabs.swift).
    var backgroundTabsHost: RelayBackgroundTabsHost?
    /// Browser v2 (RelayBrowserV2.swift): the person's favourites, the start pages shown and their refresh timer.
    var favorites = RelayBrowserFavorites()
    var startPages: [RelayStartPageEntry] = []
    var startPageTimer: Foundation.Timer?
    /// The dock's progress feed (RelayBrowserV2.swift): each bot conversation's latest progress post and answer.
    var agentPostsDisposable: Disposable?
    typealias Conversation = AgentBrowserCommand.Conversation
    var activityConversations: [String: Conversation] = [:]
    var channelProgress: [Conversation: (props: RelayProgressProps, at: Int64)] = [:]
    var channelAnswer: [Conversation: (text: String, at: Int64)] = [:]
    /// Phase 3 (RelayTabOverviewController.swift): the tab overview while it is shown.
    var overviewController: RelayTabOverviewController?
    /// Browser UI v4 (RelayBrowserUIv4.swift, UI4-1): the person's tabs in one stable order (the bar's swipe, «Ваши»).
    var tabStrip = TabStrip()
    /// The browsers of the strip's tabs, weakly: one between Telegram's strip and the navigation keeps its place.
    var tabStripScreens: [String: RelayWeakBrowser] = [:]
    /// UI4-4: the address of the person's tab closed last («Открыть закрытую вкладку» in ⧉'s menu).
    var lastClosedTab: String?
    /// Browsers whose close was reported (`.closing`): a close reported twice (the tab overview's ✕ reports it, then the
    /// strip it empties reports it again) is handled once.
    let closedBrowsers = NSHashTable<BrowserScreen>.weakObjects()
    private var stripCloseObserver: NSObjectProtocol?
    /// Phase 3 (3.3): links people sent in the person's chats, newest first, while a start page is shown.
    var chatLinks: [StartPageModel.ChatLink] = []
    /// The typing suggestions over a start page (they show the chat links too while the start page is covered).
    let typingViews = NSHashTable<UIView>.weakObjects()
    var chatLinksDisposable: Disposable?
    /// Telegram's list text size for Relay's browser views (`RelayTextSize`, QA B17).
    var textSizeDisposable: Disposable?

    private init(accountId: AccountRecordId) {
        self.accountId = accountId
        let apps = RelayAppsManager.manager(accountId: accountId)
        self.session = AgentBrowserSession(account: RelayAppsAccountKey(accountId: accountId), apps: apps, plugin: RelayAgentPluginSession(accountId: accountId))
        self.browsing = RelayBrowsingContext.install(accountId: accountId, deviceId: self.session.deviceId)
    }

    private func attach(owner: AnyObject, context: AccountContext, rootController: NavigationController, rootTabController: @escaping () -> TabBarController?, mainWindow: Window1) {
        self.owner = owner
        self.weakContext = context
        self.weakRootController = rootController
        self.rootTabControllerProvider = rootTabController
        self.weakMainWindow = mainWindow
    }

    private func start() {
        self.session.start(screens: self, presentation: self, permissions: self, offscreen: self, presence: self)
        self.installOffscreen()
        self.installBrowsingContext()
        self.installWidgetConfig()
        self.installHub()
        self.installRelevance()
        self.installAppTasks()
        self.installCloud()
        self.installBackgroundTabs()
        self.installBrowserV2()
        // The agent's Live Activity (docs/relay-live-activity.md): one for the app, installed with the first account.
        RelayLiveActivityController.shared.install()
        #if DEBUG
        self.installDebugCommands()
        self.installHubDebugCommands()
        self.installRelevanceDebugCommands()
        #endif
    }

    var apps: RelayAppsManager {
        return self.session.apps
    }

    var context: AccountContext? {
        return self.owner == nil ? nil : self.weakContext
    }

    var rootController: NavigationController? {
        return self.owner == nil ? nil : self.weakRootController
    }

    var rootTabController: TabBarController? {
        return self.owner == nil ? nil : self.rootTabControllerProvider()
    }

    var mainWindow: Window1? {
        return self.owner == nil ? nil : self.weakMainWindow
    }

    /// The browser the person minimized last, if any.
    func minimizedBrowser() -> BrowserScreen? {
        return self.rootController?.minimizedContainer?.controllers.reversed().compactMap({ $0 as? BrowserScreen }).first
    }

    /// The person's own browser (open or minimized), never the agent's page.
    func personBrowser() -> BrowserScreen? {
        if let top = self.rootController?.viewControllers.reversed().compactMap({ $0 as? BrowserScreen }).first(where: { !self.session.isAgentPage($0) && $0 !== self.watchedScreen }) {
            return top
        }
        return self.minimizedBrowser()
    }

    /// The browser the person sees or minimized (the newest), for snapshots and `page_text`.
    func liveBrowser() -> BrowserScreen? {
        if let top = self.rootController?.viewControllers.reversed().compactMap({ $0 as? BrowserScreen }).first {
            return top
        }
        return self.minimizedBrowser()
    }

    // MARK: Browsing context (docs/relay-agent-browser.md, "Browsing context")

    /// Every browser reports its page, minimize, close; app screens their appearance; the app's resign-active
    /// snapshots the live page; the post builder asks for the descriptor; the browser's menu clears it all.
    private func installBrowsingContext() {
        BrowserScreen.relayEventHandler = { screen, event in
            MainActor.assumeIsolated {
                let coordinator = RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]
                coordinator?.browserEvent(screen, event)
                // cloud-first: the page report names the site of the person's own page on screen (it may have
                // changed: a navigation, a minimize, a close)
                coordinator?.session.cloudPagesChanged()
            }
        }
        BrowserScreen.relayClearHistory = { screen in
            MainActor.assumeIsolated {
                RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.clearBrowsingHistory()
            }
        }
        MattermostSync.relayDeviceIdProvider = { accountId in
            return RelayAgentDeviceIds.id(for: accountId)
        }
        RelayAgentDeviceIds.set(self.session.deviceId, for: self.accountId)
        MattermostSync.relayContextProvider = { accountId, channelId, rootId, botUserId in
            // A post the person writes to a bot (this is asked only for those) is a new request: a page they put
            // away during the last task comes back on top for the next one.
            Queue.mainQueue().async {
                MainActor.assumeIsolated {
                    RelayAgentBrowserCoordinator.coordinators[accountId]?.session.personSentRequest()
                }
            }
            return RelayBrowsingContext.forAccount(accountId)?.descriptor(channelId: channelId, rootId: rootId, botUserId: botUserId)
        }
        // Chained: the launcher's recents (`RelayAppsRecents`) may have hooked in first.
        let previousAppearance = self.apps.onScreenAppearance
        self.apps.onScreenAppearance = { [weak self] appId, shown in
            previousAppearance?(appId, shown)
            guard let self else { return }
            let app = self.apps.app(appId)
            self.browsing.recordApp(id: appId, name: app?.name ?? appId, bot: app?.botName, open: shown)
        }
        // Using an interactive widget (logging a glass on the tile) is using its app.
        let previousWidgetUsed = self.apps.onWidgetUsed
        self.apps.onWidgetUsed = { [weak self] appId in
            previousWidgetUsed?(appId)
            guard let self, let app = self.apps.app(appId) else { return }
            self.browsing.recordApp(id: appId, name: app.name, bot: app.botName, open: false)
        }
        // A browser closed in Telegram's minimized strip (its ✕, a swipe, «Закрыть все») hears nothing from the strip:
        // the strip tells (`MinimizedContainerImpl.relayControllerClosedNotification`), and it is closed as by its own ✕
        // (browser UI v4 review 4: «Открыть закрытую вкладку» missed it).
        self.stripCloseObserver = NotificationCenter.default.addObserver(forName: Notification.Name("RelayMinimizedControllerClosed"), object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let screen = notification.object as? BrowserScreen, screen.relayAccountId == self.accountId else {
                    return
                }
                BrowserScreen.relayEventHandler?(screen, .closing)
                // The strip keeps `isMinimized` set on a page it dropped, so `.closing`'s delayed check never calls it
                // closed: the agent's browsing context would still describe it as minimized (rc-3 review).
                Queue.mainQueue().after(0.7) { [weak self, weak screen] in
                    MainActor.assumeIsolated {
                        guard let self, let screen else { return }
                        let inStrip = self.rootController?.minimizedContainer?.controllers.contains(where: { $0 === screen }) ?? false
                        let onStack = self.rootController?.viewControllers.contains(where: { $0 === screen }) ?? false
                        if !inStrip && !onStack {
                            self.setLiveState("closed", screen: screen)
                        }
                    }
                }
            }
        }
        self.resignObserver = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // The person's own browser, never a task's page they happen to watch (docs/relay-agent-tasks.md).
                guard let self, let screen = self.personBrowser() else { return }
                self.takeSnapshot(of: screen, reason: "background")
            }
        }
    }

    private func browserEvent(_ screen: BrowserScreen, _ event: BrowserScreen.RelayEvent) {
        self.tabsChanged(screen, event)
        switch event {
        case .updated:
            guard let page = screen.relayPage, !page.url.isEmpty, page.url != "about:blank" else {
                return
            }
            // A bot's command acting on this browser drives it; otherwise the person does (also during a hand-over:
            // the trail they browse is theirs). A task's own page is its bot's between its commands too (nobody
            // watches it); each visit names the bot and its task (docs/relay-agent-tasks.md, "The browsing context").
            // A task's page the person has (a hand-over, Take over) is browsed by the person but stays that bot's: its
            // visits name the bot, so no other bot ever sees them.
            let driving = self.session.botDriving(screen)
            let owner = driving ?? self.session.taskPageOwner(screen)
            self.browsing.recordVisit(url: page.url, title: page.title, kind: page.kind, driver: driving != nil ? "bot" : "person", bot: owner?.botName, botId: owner?.bot, task: owner?.title, screen: screen)
            if driving == nil {
                self.setLiveState(screen.isMinimized ? "minimized" : "foreground", screen: screen)
            }
        case .minimized:
            self.setLiveState("minimized", screen: screen)
            self.takeSnapshot(of: screen, reason: "minimize")
            // The person put the page away while a bot works on it (to write in the chat, to send /stop): its next
            // commands must not bring it back over what they are doing.
            self.session.personMinimized(screen)
        case .maximized:
            self.setLiveState("foreground", screen: screen)
            self.session.personMaximized(screen)
        case .disappearing:
            self.agentScreenDisappearing(screen)
            if !screen.isMinimized {
                self.takeSnapshot(of: screen, reason: "close")
            }
            // Closed, minimized, or covered by another screen: tell once the transition is over.
            Queue.mainQueue().after(0.7) { [weak self, weak screen] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard let screen else { return }
                    if screen.isMinimized {
                        self.setLiveState("minimized", screen: screen)
                    } else if let stack = self.rootController?.viewControllers, stack.contains(where: { $0 === screen }) {
                        self.setLiveState(stack.last === screen ? "foreground" : "background", screen: screen)
                    } else {
                        // Closed without `.closing` (Telegram's swipe back): «Открыть закрытую вкладку» brings it back
                        // (browser UI v4, review 4).
                        self.noteTabClosing(screen)
                        self.setLiveState("closed", screen: screen)
                    }
                }
            }
        case .closing:
            if self.closedBrowsers.contains(screen) {
                return
            }
            self.closedBrowsers.add(screen)
            self.noteTabClosing(screen)
            self.agentScreenClosing(screen)
            self.takeSnapshot(of: screen, reason: "close")
            Queue.mainQueue().after(0.7) { [weak self, weak screen] in
                MainActor.assumeIsolated {
                    if let self, let screen, !screen.isMinimized, !(self.rootController?.viewControllers.contains(where: { $0 === screen }) ?? false) {
                        self.setLiveState("closed", screen: screen)
                    }
                }
            }
        }
    }

    /// The person's live browser only: a task's page never becomes the context's live browser.
    private func setLiveState(_ state: String, screen: BrowserScreen) {
        if self.session.isAgentPage(screen), state != "closed" {
            return
        }
        self.browsing.setLiveState(state, screen: screen)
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
        guard let visit = self.browsing.visit(forKey: key) else {
            return
        }
        // A bot's page is not the person's browsing: its text is never kept (page_text would hand one bot's task page
        // to another after it closed; docs/relay-agent-tasks.md, "The browsing context").
        guard visit.driver != "bot", !self.session.isAgentPage(screen) else {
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
                self.session.note("browsing: kept \(snapshot.key) (\(reason), \(snapshot.text.count) chars)")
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

    /// `page_text {url?}`: the live page when the browser (open or minimized) shows it, else the copy kept when the
    /// person left it.
    private func readPageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let wanted = command.string("url").flatMap { $0.isEmpty ? nil : $0 }
        let wantedKey = wanted.map { RelayBrowsingContext.key($0) }
        // The person's own browser (not a task's page they watch), else a page of the asking bot's own task when the
        // bot names its address; never another bot's page (docs/relay-agent-tasks.md, "The browsing context").
        var candidate: BrowserScreen? = self.personBrowser()
        if let wantedKey, let own = self.session.agentPages(ofBot: command.botUserId).compactMap({ $0 as? BrowserScreen }).first(where: { RelayBrowsingContext.key($0.relayAgentWebView?.url?.absoluteString ?? "") == wantedKey }) {
            if candidate.flatMap({ $0.relayAgentWebView?.url?.absoluteString }).map({ RelayBrowsingContext.key($0) }) != wantedKey {
                candidate = own
            }
        }
        if let screen = candidate, let webView = screen.relayAgentWebView, let current = webView.url?.absoluteString, current != "about:blank", wantedKey == nil || wantedKey == RelayBrowsingContext.key(current) {
            if let snapshot = await self.readPage(webView: webView, reason: "page_text") {
                // Kept only when it is the person's own browsing: text read from a bot's task page is never kept
                // (another bot's page_text would be served it from the store).
                let ownTaskPage = self.session.isAgentPage(screen)
                if !ownTaskPage, self.browsing.personVisited(key: snapshot.key) {
                    self.browsing.addSnapshot(snapshot)
                }
                var result = AgentBrowserResult(ok: true, outcome: ownTaskPage ? "the text of your own page for this task, as it is now" : "the text of the page the person's browser shows now (\(screen.isMinimized ? "minimized" : "open"))")
                result.url = snapshot.url
                result.title = snapshot.title
                result.extra = ["source": "live", "state": screen.isMinimized ? "minimized" : "open", "text": snapshot.text, "visible_text": snapshot.viewport]
                if let selection = snapshot.selection {
                    result.extra["selection"] = selection
                }
                return result
            }
        }
        // Kept text only of pages the person browsed (a store from an older build may hold a bot's).
        if let snapshot = self.browsing.personSnapshot(forKey: wantedKey) {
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
        // A page another bot's task visited is not the person's: as unknown as a page nobody visited.
        if let wantedKey, let visit = self.browsing.visit(forKey: wantedKey), visit.botId == nil || visit.botId == command.botUserId {
            var result = AgentBrowserResult.failure("no_text", visit.kind == "web" ? "the person visited this page but their phone kept no text of it (only the last few pages are kept)" : "an Instant View or document page: only its address and title are known")
            result.url = visit.url
            result.title = visit.title
            return result
        }
        var result = AgentBrowserResult.failure("unknown_page", wanted == nil ? "the person's phone has no page to read (no browser open, nothing kept)" : "the person's phone has no page with that address in its recent browsing")
        result.extra["recent"] = self.browsing.recentAddresses(for: command.botUserId, limit: 5)
        return result
    }

    /// Clear Browsing History (the browser's menu): the visits, the kept page texts, the app used; the next post to
    /// a bot carries nothing of them.
    func clearBrowsingHistory() {
        self.browsing.clear()
        self.lastSnapshotAt.removeAll()
        self.session.note("browsing: history cleared")
    }
}

// MARK: The session's hosts

extension RelayAgentBrowserCoordinator: AgentSessionScreens {
    public func topPage() -> AgentPageHost? {
        guard let navigationController = self.rootController else {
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

    public func openBrowser(url: URL) -> AgentPageHost? {
        guard let context = self.context, let navigationController = self.rootController else {
            return nil
        }
        let controller = BrowserScreen(context: context, subject: .webPage(url: url.absoluteString))
        // An agent's page: never the start page over it (docs/relay-browser-v2.md, review 11).
        controller.relayIsAgentPage = true
        navigationController.pushViewController(controller)
        return controller
    }

    public func isMinimized(_ page: AgentPageHost) -> Bool {
        return (page as? BrowserScreen)?.isMinimized ?? false
    }

    public func maximize(_ page: AgentPageHost) {
        (page as? BrowserScreen)?.relayMaximize()
    }

    public func pendingHTTPAuth(on page: AgentPageHost) -> String? {
        return (page as? BrowserScreen)?.relayPendingHTTPAuthHost
    }

    public func isShown(_ page: AgentPageHost) -> Bool {
        guard let root = self.rootController else {
            return false
        }
        return root.viewControllers.contains(where: { $0 === page })
    }

    public func loadedContainerView(of page: AgentPageHost) -> UIView? {
        guard let controller = page as? UIViewController, controller.isViewLoaded else {
            return nil
        }
        return controller.view
    }

    public func closeShownPage(_ page: AgentPageHost) {
        guard let controller = page as? ViewController else {
            return
        }
        if let root = self.rootController, root.viewControllers.contains(where: { $0 === controller }) {
            root.filterController(controller, animated: true)
        } else {
            controller.dismiss()
        }
    }

    public func openApp(_ appId: String) -> AgentAppScreen? {
        if let open = self.apps.openRelayScreens(appId: appId).first, open.navigationController != nil {
            return open
        }
        // The app's card is up on the Apps tab: it goes full screen (the same page), not a second screen.
        if self.apps.promoteCard?(appId) == true, let open = self.apps.openRelayScreens(appId: appId).first, open.navigationController != nil {
            return open
        }
        guard let context = self.context, let navigationController = self.rootController else {
            return nil
        }
        let screen = RelayAppScreen(context: context, appId: appId)
        // iPad: over the Apps tab when it fills the window now (an app the agent opens from a chat stays in the split).
        screen.coversFullWidthMaster = self.rootController?.fillingMaster == true
        navigationController.pushViewController(screen)
        return screen
    }

    public func appScreens(_ appId: String) -> [AgentAppScreen] {
        return self.apps.openRelayScreens(appId: appId)
    }

    public var windowContainerView: UIView? {
        return self.mainWindow?.hostView.containerView
    }

    public func websiteDataStore(for url: URL) -> WKWebsiteDataStore {
        guard let context = self.context else {
            return WKWebsiteDataStore.default()
        }
        return RelayBrowserWebsiteData.dataStore(context: context, url: url).store
    }

    public var applicationNameForUserAgent: String {
        return RelayBrowserWebsiteData.applicationNameForUserAgent
    }

    public func pageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        return await self.readPageText(command)
    }

    public var runsAgentControl: Bool {
        return MattermostUIHooks.agentControl != nil
    }

    /// Agent control (docs/relay-agent-control.md): TelegramUI runs it (it sees Settings, the chat list, the chats).
    public func agentControl(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard let context = self.context, let run = MattermostUIHooks.agentControl else {
            return .failure("unsupported", "this client has no agent control")
        }
        var args: [String: Any] = [:]
        for (key, value) in command.args {
            if let json = command.jsonArgs[key], let data = json.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) {
                args[key] = object
                continue
            }
            switch value {
            case let .string(s): args[key] = s
            case let .number(n): args[key] = n
            case let .bool(b): args[key] = b
            case .other: break
            }
        }
        let request = RelayAgentControlRequest(id: command.id, action: command.action, args: args, botUserId: command.botUserId,
                                               botUsername: command.botUsername, botDisplayName: command.botDisplayName,
                                               channelId: command.channelId, receivedAt: Date())
        var object = await run(context, request)
        let ok = object.removeValue(forKey: "ok") as? Bool ?? false
        let error = object.removeValue(forKey: "error") as? String
        let outcome = object.removeValue(forKey: "outcome") as? String ?? (ok ? "done" : (object["detail"] as? String ?? "failed"))
        var result = AgentBrowserResult(ok: ok, outcome: outcome, error: error)
        result.extra = object
        return result
    }
}

extension RelayAgentBrowserCoordinator: AgentSessionPresenting {
    public var sheetTheme: AgentSheetTheme? {
        guard let context = self.context else {
            return nil
        }
        return AgentSheetTheme(presentationTheme: context.sharedContext.currentPresentationData.with({ $0 }).theme)
    }

    public var appsTheme: RelayAppsTheme? {
        guard let context = self.context else {
            return nil
        }
        return RelayAppsTheme(presentationTheme: context.sharedContext.currentPresentationData.with({ $0 }).theme)
    }

    public func presentSheet(_ sheet: AgentSheetView) {
        self.context?.sharedContext.mainWindow?.present(RelayAgentSheetController(sheet: sheet), on: .root)
    }
}

extension RelayAgentBrowserCoordinator: AgentPermissionsStore {
    public func loadPermissions(_ completion: @escaping @MainActor (RelayAgentBrowserPermissions) -> Void) {
        guard let context = self.context else {
            return
        }
        self.permissionsDisposable = (context.engine.data.get(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: RelayAgentBrowserPermissions.key))
        |> deliverOnMainQueue).start(next: { entry in
            MainActor.assumeIsolated {
                completion(entry?.get(RelayAgentBrowserPermissions.self) ?? RelayAgentBrowserPermissions())
            }
        })
    }

    public func savePermissions(_ value: RelayAgentBrowserPermissions) {
        guard let context = self.context else {
            return
        }
        let _ = context.engine.preferences.update(id: RelayAgentBrowserPermissions.key, { _ in
            return EnginePreferencesEntry(value)
        }).start()
    }
}

extension RelayAgentBrowserPermissions {
    /// The preferences key: Relay's own number, clear of `ApplicationSpecificPreferencesKeyValues` (16...23 used).
    static let key: EngineDataBuffer = applicationSpecificPreferencesKey(1001)
}

/// The plugin through the account's Mattermost session: `MattermostSync.agentBrowserRequest` and the account's
/// WebSocket events (`MattermostSync.agentBrowserEvents`, `hello` included), delivered on the main queue.
struct RelayAgentPluginSession: AgentPluginSession, @unchecked Sendable {
    let accountId: AccountRecordId

    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        return await MattermostSync.agentBrowserRequest(accountId: self.accountId, method: method, path: path, body: body, timeout: timeout)
    }

    @MainActor
    func subscribe(_ handler: @escaping @MainActor (AgentPluginEvent) -> Void) -> AgentPluginSubscription {
        let disposable = (MattermostSync.agentBrowserEvents(accountId: self.accountId)
        |> deliverOnMainQueue).start(next: { event in
            MainActor.assumeIsolated {
                handler(AgentPluginEvent(name: event.name, data: event.data))
            }
        })
        return AgentPluginSubscription {
            disposable.dispose()
        }
    }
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
        // An agent's page on the stage has no navigation to leave: its `.closing` takes it off the stage.
        self.dismiss()
    }

    /// rc-3 BROW-073: the agent's page actions wait for the person's finger on this browser.
    public var agentPagePersonTouching: Bool {
        return self.relayPersonIsTouching
    }
}

/// A bot app's screen as the agent drives it (its load reports for `app_open` / `app_report`).
extension RelayAppScreen: @retroactive AgentAppScreen {
}

/// Agent control: each account's agent device id, readable off the main thread (posts are built on the Postbox queue).
enum RelayAgentDeviceIds {
    private static let ids = Atomic<[AccountRecordId: String]>(value: [:])

    static func set(_ id: String, for accountId: AccountRecordId) {
        let _ = self.ids.modify { current in
            var next = current
            next[accountId] = id
            return next
        }
    }

    static func id(for accountId: AccountRecordId) -> String? {
        return self.ids.with { $0[accountId] }
    }
}
