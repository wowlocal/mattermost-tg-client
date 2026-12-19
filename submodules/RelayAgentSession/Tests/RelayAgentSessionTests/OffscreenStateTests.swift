import XCTest
import UIKit
import WebKit
import RelayAgentBrowser
import RelayAppsCore
import RelayBrowserKit
@testable import RelayAgentSession

// The offscreen page state machine (docs/relay-agent-offscreen.md, "Watching" and "Closing"): the agent's page and the
// openers under it on the stage, watched, on their way back (in transit), and every way it ends. Driven through the
// real `AgentBrowserSession` with a host that keeps pages as Relay's and the Lab's do.

/// The plugin: claims succeed, results are recorded, the session's other requests find nothing.
final class FakePlugin: AgentPluginSession, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(path: String, body: Data?)] = []
    var handler: (@MainActor (AgentPluginEvent) -> Void)?

    /// What a claim answers as the time left (ms).
    var remainingMs = 60000

    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        self.lock.lock()
        self.recorded.append((path, body))
        let remaining = self.remainingMs
        self.lock.unlock()
        if path.hasSuffix("/ack") {
            return (200, try! JSONSerialization.data(withJSONObject: ["remaining_ms": remaining]))
        }
        if path.contains("/result") || path.contains("/handovers/") {
            return (200, Data("{}".utf8))
        }
        return (404, Data("{}".utf8))
    }

    @MainActor
    func cancelEvent(_ id: String) {
        self.handler?(AgentPluginEvent(name: AgentBrowserCommand.cancelEvent, data: try! JSONSerialization.data(withJSONObject: ["id": id])))
    }

    @MainActor
    func subscribe(_ handler: @escaping @MainActor (AgentPluginEvent) -> Void) -> AgentPluginSubscription {
        self.handler = handler
        return AgentPluginSubscription {}
    }

    /// Whether a request to a path containing `part` was made.
    func requested(_ part: String) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.recorded.contains { $0.path.contains(part) }
    }

    /// The results posted for command `id`.
    func results(_ id: String) -> [[String: Any]] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.recorded.filter { $0.path.contains("commands/\(id)/result") }.compactMap { entry in
            entry.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    /// The bodies posted to paths containing `part`.
    func bodies(_ part: String) -> [[String: Any]] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.recorded.filter { $0.path.contains(part) }.compactMap { entry in
            entry.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    @MainActor
    func send(_ action: String, id: String, bot: String = "bot1", args: [String: Any] = [:], task: String? = nil, title: String? = nil) {
        let argsJSON = String(data: try! JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
        var event: [String: Any] = ["id": id, "action": action, "args": argsJSON, "bot_user_id": bot, "bot_username": "testbot",
                                    "bot_display_name": "Test Bot", "channel_id": "ch", "contract_version": 2]
        if let task {
            event["task"] = task
        }
        if let title {
            event["task_title"] = title
        }
        self.handler?(AgentPluginEvent(name: AgentBrowserCommand.commandEvent, data: try! JSONSerialization.data(withJSONObject: event)))
    }
}

/// A browser page: a container with a web view, as `BrowserScreen` and the Lab's browser are.
@MainActor
final class FakePage: AgentPageHost {
    let container = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 390.0, height: 844.0))
    let webView: WKWebView
    let name: String

    /// `url`: the address the page claims (no network: the HTML is local).
    init(_ name: String, url: URL? = nil) {
        self.name = name
        self.webView = WKWebView(frame: self.container.bounds)
        self.container.addSubview(self.webView)
        self.webView.loadHTMLString("<html><body><h1>\(name)</h1><input id=e placeholder=Email></body></html>", baseURL: url ?? URL(string: "https://example.com/\(name)"))
    }

    var agentPageWebView: WKWebView? { self.webView }
    var agentPageContainerView: UIView { self.container }
    var agentPageApp: (id: String, botUserId: String)? { nil }
    func agentPageConsole() -> [String]? { nil }
    func agentPageClose() {}
}

/// The host: pages staged, watched or in transit as Relay keeps them (`RelayAgentOffscreen.swift`); unwatch leaves the
/// page in transit until `finishTransit` (the navigation's animation).
@MainActor
final class FakeHost: AgentSessionScreens, AgentSessionPresenting, AgentPermissionsStore, AgentOffscreenScreens, AgentPresenceHosting {
    let window = UIWindow(frame: CGRect(x: 0.0, y: 0.0, width: 390.0, height: 844.0))
    let root = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 390.0, height: 844.0))
    var permissions = RelayAgentBrowserPermissions()
    var made: [FakePage] = []
    var staged: [FakePage] = []
    var transit: [FakePage] = []
    weak var watched: FakePage?
    var closed: [FakePage] = []
    var released: [FakePage] = []
    var overlay: AgentPresenceOverlay?
    var presenceShown = false
    weak var stage: AgentOffscreenStage?

    init() {
        self.window.addSubview(self.root)
        self.window.isHidden = false
    }

    // AgentSessionScreens
    func topPage() -> AgentPageHost? { nil }
    func openBrowser(url: URL) -> AgentPageHost? { nil }
    func isMinimized(_ page: AgentPageHost) -> Bool { false }
    func maximize(_ page: AgentPageHost) {}
    func pendingHTTPAuth(on page: AgentPageHost) -> String? { nil }
    func isShown(_ page: AgentPageHost) -> Bool { false }
    func loadedContainerView(of page: AgentPageHost) -> UIView? { nil }
    func closeShownPage(_ page: AgentPageHost) {}
    func openApp(_ appId: String) -> AgentAppScreen? { nil }
    func appScreens(_ appId: String) -> [AgentAppScreen] { [] }
    var windowContainerView: UIView? { self.root }
    func websiteDataStore(for url: URL) -> WKWebsiteDataStore { .nonPersistent() }
    var applicationNameForUserAgent: String { "" }
    func pageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult { .failure("unknown_page", "none") }

    // AgentSessionPresenting
    var sheetTheme: AgentSheetTheme? { .system }
    var appsTheme: RelayAppsTheme? { nil }
    func presentSheet(_ sheet: AgentSheetView) {}
    /// Every permission alert presented, in order (Telegram's alert in Relay).
    var alerts: [AgentConsentAlert] = []
    var openAlerts: [AgentConsentAlert] { self.alerts.filter { !$0.isClosed } }
    func presentConsentAlert(_ alert: AgentConsentAlert) -> Bool {
        self.alerts.append(alert)
        return true
    }

    // AgentPermissionsStore
    func loadPermissions(_ completion: @escaping @MainActor (RelayAgentBrowserPermissions) -> Void) {
        completion(self.permissions)
    }
    func savePermissions(_ value: RelayAgentBrowserPermissions) {
        self.permissions = value
    }

    // AgentOffscreenScreens
    func makeOffscreenBrowser(url: URL, stage: AgentOffscreenStage) -> AgentPageHost? {
        self.stage = stage
        let page = FakePage("page\(self.made.count + 1)", url: url)
        self.made.append(page)
        stage.add(page.container)
        self.staged.append(page)
        return page
    }

    /// A window the page opened (a sign-in popup), staged over its opener as Relay does.
    func openPopup(over opener: FakePage, session: AgentBrowserSession) -> FakePage {
        let popup = FakePage("popup\(self.made.count + 1)")
        self.made.append(popup)
        session.stage.add(popup.container)
        self.staged.append(popup)
        session.agentPageOpened(popup, opener: opener)
        return popup
    }

    func watch(_ page: AgentPageHost, stage: AgentOffscreenStage) -> Bool {
        guard let page = page as? FakePage, self.staged.contains(where: { $0 === page }) else {
            return false
        }
        stage.remove(page.container)
        self.staged.removeAll { $0 === page }
        self.root.addSubview(page.container)
        self.watched = page
        return true
    }

    func unwatch(_ page: AgentPageHost, stage: AgentOffscreenStage) {
        guard let page = page as? FakePage, self.watched === page else {
            return
        }
        self.watched = nil
        self.transit.append(page)
    }

    /// The navigation let go of the page: it goes on the stage.
    func finishTransit(_ page: FakePage) {
        guard self.transit.contains(where: { $0 === page }), let stage = self.stage else {
            return
        }
        self.transit.removeAll { $0 === page }
        stage.add(page.container)
        self.staged.append(page)
    }

    func isWatched(_ page: AgentPageHost) -> Bool { self.watched === (page as? FakePage) }
    func isInTransit(_ page: AgentPageHost) -> Bool { self.transit.contains { $0 === (page as? FakePage) } }

    func closeAgentPage(_ page: AgentPageHost, stage: AgentOffscreenStage) {
        guard let page = page as? FakePage else { return }
        self.closed.append(page)
        stage.remove(page.container)
        page.container.removeFromSuperview()
        self.staged.removeAll { $0 === page }
        self.transit.removeAll { $0 === page }
        if self.watched === page {
            self.watched = nil
        }
    }

    func releaseAgentPage(_ page: AgentPageHost) {
        guard let page = page as? FakePage else { return }
        self.released.append(page)
        if self.watched === page {
            self.watched = nil
        }
        self.staged.removeAll { $0 === page }
        self.transit.removeAll { $0 === page }
    }

    var personBrowserURL: URL? { nil }

    /// Each lift (true) and restore (false) of the agent page's refusals.
    var personHasPage: [Bool] = []
    func setPersonHasPage(_ page: AgentPageHost, _ value: Bool) {
        self.personHasPage.append(value)
    }

    // AgentPresenceHosting
    func showPresence(_ overlay: AgentPresenceOverlay) {
        self.overlay = overlay
        self.presenceShown = true
    }
    func hidePresence(_ overlay: AgentPresenceOverlay) {
        self.presenceShown = false
    }
    func notifyPerson(id: String, title: String, body: String) {}
    func withdrawNotification(id: String) {}
    func botAvatar(botUserId: String) async -> UIImage? { nil }
    var chipPlace: (leading: Bool, heightShare: CGFloat)?
}

@MainActor
final class OffscreenStateTests: XCTestCase {
    private var session: AgentBrowserSession!
    private var host: FakeHost!
    private var plugin: FakePlugin!

    override func setUp() async throws {
        // These pin the Phase 1–2 chip, its stack and the "more" pill (the island's off switch); IslandTests the island.
        AgentBrowserSession.usesIsland = false
        AgentBrowserSession.applicationState = { .active }
        // No system idle timer in a test process: the keep-awake's hold is counted only.
        AgentKeepAwake.shared.systemHold = { return {} }
        let account = RelayAppsAccountKey("tests-\(UUID().uuidString.prefix(8))")
        self.plugin = FakePlugin()
        let apps = RelayAppsManager.manager(account: account, transport: self.plugin)
        self.session = AgentBrowserSession(account: account, apps: apps, plugin: self.plugin)
        self.host = FakeHost()
        // bot1 is always allowed; bot2 is asked.
        self.host.permissions = RelayAgentBrowserPermissions(alwaysAllowed: ["bot1"])
        self.session.start(screens: self.host, presentation: self.host, permissions: self.host, offscreen: self.host, presence: self.host)
    }

    override func tearDown() async throws {
        self.session.stopEvents()
        self.session = nil
        self.host = nil
    }

    /// bot1's default task's page (commands bot1 sends without a task act on it).
    private func openAgentPage() async -> FakePage {
        let task = self.session.ensureTask(bot: "bot1")
        let webView = await self.session.agentWebView(task: task, open: true, url: URL(string: "https://example.com/")!)
        XCTAssertNotNil(webView)
        return self.host.made.last!
    }

    private func ids(_ pages: [FakePage]) -> Set<ObjectIdentifier> {
        return Set(pages.map { ObjectIdentifier($0) })
    }

    // MARK: Closing closes every page

    func testCloseClosesTheOpenerUnderAPopup() async {
        let page = await self.openAgentPage()
        let popup = self.host.openPopup(over: page, session: self.session)
        XCTAssertTrue(self.session.isAgentPage(popup))
        XCTAssertEqual(self.session.stage.pages.count, 2)

        self.session.agentCloseBrowser()

        XCTAssertEqual(self.ids(self.host.closed), self.ids([page, popup]))
        XCTAssertTrue(self.session.stage.pages.isEmpty, "nothing stays on the stage after close")
        // The popup's own close event comes after: it must not bring the opener back as the agent's page.
        self.session.agentPageClosed(popup)
        XCTAssertNil(self.session.agentPageWebView)
        XCTAssertFalse(self.session.isAgentPage(page))
    }

    func testStopClosesTheOpenerUnderAPopup() async {
        let page = await self.openAgentPage()
        let popup = self.host.openPopup(over: page, session: self.session)

        self.session.stop(forget: false)

        XCTAssertEqual(self.ids(self.host.closed), self.ids([page, popup]))
        XCTAssertTrue(self.session.stage.pages.isEmpty, "nothing stays on the stage after Stop")
        self.session.agentPageClosed(popup)
        XCTAssertNil(self.session.agentPageWebView, "a closed opener never comes back to life")
    }

    func testSuspendClosesEverythingAndHidesTheChip() async {
        let page = await self.openAgentPage()
        _ = self.host.openPopup(over: page, session: self.session)

        self.session.suspendOffscreen(reason: "another account is active")

        XCTAssertEqual(self.host.closed.count, 2)
        XCTAssertTrue(self.session.stage.pages.isEmpty)
        XCTAssertFalse(self.host.presenceShown)
        XCTAssertFalse(AgentKeepAwake.shared.isHeld)
    }

    // MARK: Stop while the person watches

    func testStopWhileWatchingKeepsThePageAsThePersonsAndClosesTheRest() async {
        let page = await self.openAgentPage()
        let popup = self.host.openPopup(over: page, session: self.session)
        XCTAssertTrue(self.session.watchAgentPage())
        XCTAssertTrue(self.host.isWatched(popup))

        self.session.stop(forget: false)

        XCTAssertEqual(self.ids(self.host.released), self.ids([popup]), "the watched page is released, not closed")
        XCTAssertEqual(self.ids(self.host.closed), self.ids([page]), "the opener under it closes")
        XCTAssertFalse(self.host.isWatched(popup), "the host no longer counts it as watched (personBrowser sees it)")
        XCTAssertFalse(self.session.isAgentPage(popup))
        XCTAssertTrue(self.session.stage.pages.isEmpty)
    }

    // MARK: In transit

    func testACommandDuringUnwatchKeepsThePage() async {
        let page = await self.openAgentPage()
        XCTAssertTrue(self.session.watchAgentPage())
        self.session.unwatchAgentPage()
        XCTAssertTrue(self.host.isInTransit(page))
        XCTAssertFalse(self.session.stage.contains(page.container))

        // Neither watched nor staged: alive all the same.
        self.session.dropClosedAgentPage()
        XCTAssertTrue(self.session.isAgentPage(page), "a page in transit is not dropped")

        // A command meanwhile waits for it to land on the stage.
        let host = self.host!
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                host.finishTransit(page)
            }
        }
        let started = Date()
        await self.session.waitForAgentPageInTransit()
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertTrue(self.session.stage.contains(page.container))
        XCTAssertTrue(self.session.agentPageWebView === page.webView)
    }

    func testAPageThatLeftWithoutTransitIsDropped() async {
        let page = await self.openAgentPage()
        // The host let it go some other way (not staged, watched or in transit).
        self.session.stage.remove(page.container)
        self.host.staged.removeAll()
        self.session.dropClosedAgentPage()
        XCTAssertNil(self.session.agentPageWebView)
    }

    func testClosingAPageInTransitClosesIt() async {
        let page = await self.openAgentPage()
        XCTAssertTrue(self.session.watchAgentPage())
        self.session.unwatchAgentPage()
        self.session.agentCloseBrowser()
        XCTAssertEqual(self.ids(self.host.closed), self.ids([page]))
        XCTAssertFalse(self.host.isInTransit(page))
        self.host.finishTransit(page)
        XCTAssertTrue(self.session.stage.pages.isEmpty, "a closed page never lands on the stage")
    }

    // MARK: Keep-awake and Stop

    func testWhatEndsTheTask() {
        for error in ["stopped", "page_crashed", "no_browser", "timeout", "denied", "page_frozen", "cancelled"] {
            XCTAssertTrue(AgentBrowserSession.endsTask(action: "click", result: .failure(error, "")), error)
        }
        XCTAssertFalse(AgentBrowserSession.endsTask(action: "click", result: AgentBrowserResult(ok: false, outcome: "click failed", error: "action_failed")))
        XCTAssertFalse(AgentBrowserSession.endsTask(action: "click", result: AgentBrowserResult(ok: true, outcome: "clicked")))
        XCTAssertTrue(AgentBrowserSession.endsTask(action: "close", result: AgentBrowserResult(ok: true, outcome: "closed")))
    }

    func testStopDuringARunningCommandReleasesTheKeepAwakeAtOnce() async throws {
        _ = await self.openAgentPage()
        self.plugin.send("wait", id: "w1", args: ["seconds": 6])
        // Running, and the phone is kept awake.
        for _ in 0 ..< 100 where !(AgentKeepAwake.shared.isHeld && (self.session.debugState()["runningAction"] as? String) == "wait") {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(AgentKeepAwake.shared.isHeld, "held while the command runs")

        self.session.stop(forget: false)
        XCTAssertFalse(AgentKeepAwake.shared.isHeld, "Stop releases at once, while the command is still ending")

        for _ in 0 ..< 100 where self.plugin.results("w1").isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let result = try XCTUnwrap(self.plugin.results("w1").first)
        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["error"] as? String, "stopped", "an interrupted command does not report success")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(AgentKeepAwake.shared.isHeld, "the command's end does not hold the phone again")
    }

    // MARK: Whose browsing

    func testAnOpenerUnderAPopupIsStillTheAgentsPage() async {
        let page = await self.openAgentPage()
        let popup = self.host.openPopup(over: page, session: self.session)
        // An OAuth callback landing in the opener while the popup is in front is the bot's browsing.
        XCTAssertTrue(self.session.isAgentPage(page))
        XCTAssertTrue(self.session.isAgentPage(popup))
        self.session.agentPageClosed(popup)
        XCTAssertTrue(self.session.isAgentPage(page))
    }

    // MARK: The person has the page

    func testTakeOverLiftsTheRefusalsUntilGiveBack() async {
        _ = await self.openAgentPage()
        XCTAssertTrue(self.session.watchAgentPage())
        XCTAssertTrue(self.session.takeOver())
        XCTAssertEqual(self.host.personHasPage, [true], "the person may share, pay and use passkeys on the page")
        XCTAssertTrue(self.session.giveBackPage())
        XCTAssertEqual(self.host.personHasPage, [true, false], "refused again once the bot has the page")
    }

    // MARK: Several accounts

    func testASuspendedAccountClaimsNothing() async throws {
        self.session.suspendOffscreen(reason: "another account is active")
        self.plugin.send("snapshot", id: "s1")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(self.plugin.requested("commands/s1/ack"), "not claimed: the bot hears client_unavailable at once")
        self.session.resumeOffscreen()
        self.plugin.send("snapshot", id: "s2")
        for _ in 0 ..< 40 where !self.plugin.requested("commands/s2/ack") {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(self.plugin.requested("commands/s2/ack"), "claimed again once the account is back")
    }

    // MARK: The person's typing

    func testOnlyTypingActionsWaitForThePerson() {
        XCTAssertFalse(AgentBrowserSession.inputActions.contains("click"), "a tap never mixes text; refusing it locked the bot out")
        XCTAssertTrue(AgentBrowserSession.inputActions.isSuperset(of: ["type", "press", "select", "set_checked"]))
    }

    // MARK: Page notes

    func testCodedPageNotesFailTheResult() {
        var result = AgentBrowserResult(ok: true, outcome: "clicked “Upload a file”.")
        AgentBrowserSession.applyPageNotes(["[file_input_blocked] the page opened a file picker", "alert: hi (answered OK)"], to: &result)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error, "file_input_blocked")
        XCTAssertEqual(result.extra["dialogs"] as? [String], ["the page opened a file picker", "alert: hi (answered OK)"])
        XCTAssertTrue(result.outcome.contains("hand_over"))

        var crashed = AgentBrowserResult(ok: true, outcome: "observed the page")
        AgentBrowserSession.applyPageNotes(["[page_crashed] the page's web content process ended"], to: &crashed)
        XCTAssertEqual(crashed.error, "page_crashed")

        var plain = AgentBrowserResult(ok: true, outcome: "clicked")
        AgentBrowserSession.applyPageNotes(["confirm: Sure? (answered Cancel)"], to: &plain)
        XCTAssertTrue(plain.ok)
        XCTAssertNil(plain.extra["blocked"])
    }

    // MARK: A parked page wakes before the next command (PERF-002 guard)

    func testTheFirstCommandAfterParkingWaitsForItsPageToWakeAndSucceeds() async throws {
        let page = await self.openAgentPage()
        self.session.stageParkDelay = 0.2
        await self.until { !page.webView.isLoading }
        self.plugin.send("snapshot", id: "k1")
        let firstAnswer = await self.result("k1")
        let first = try XCTUnwrap(firstAnswer)
        XCTAssertEqual(first["ok"] as? Bool, true)
        await self.until(3.0) { self.session.stage.isParked }
        XCTAssertTrue(self.session.stage.isParked, "parked after the delay")

        self.plugin.send("snapshot", id: "k2")
        let secondAnswer = await self.result("k2")
        let second = try XCTUnwrap(secondAnswer)
        XCTAssertEqual(second["ok"] as? Bool, true, "the first command after parking succeeds: \(second)")
        XCTAssertTrue(second.description.contains("Email"), "it saw the page's field: \(second)")
        let wake = try XCTUnwrap(self.session.stageWakes.last(where: { $0["id"] as? String == "k2" }), "k2 waited for its page: \(self.session.stageWakes)")
        XCTAssertEqual(wake["action"] as? String, "snapshot")
        XCTAssertLessThan(wake["ms"] as? Int ?? 9999, 900, "capped: \(wake)")
        let state = self.session.debugState()
        XCTAssertNotNil((state["stageWakes"] as? [[String: Any]])?.last)
        XCTAssertNotNil(state["stageParked"])
    }

    func testTheWakeWaitIsCappedForAPageThatNeverDraws() async {
        // Not in a window: no animation frame ever comes.
        let webView = WKWebView(frame: CGRect(x: 0.0, y: 0.0, width: 100.0, height: 100.0))
        webView.loadHTMLString("<html><body>x</body></html>", baseURL: URL(string: "https://example.com/"))
        await self.until { !webView.isLoading }
        let started = Date()
        let report = await AgentPage.awaitAwake(webView, capMs: 300)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.2, "the cap ends the wait")
        XCTAssertLessThan(report.waitedMs, 300 + 150 + 300, "\(report)")
        if !report.frame {
            XCTAssertTrue(report.capped, "no frame: the cap ended it \(report)")
        }
    }

    // MARK: The permission question is Telegram's alert (docs/relay-consent-alert.md, BROW-050)

    private func until(_ timeout: TimeInterval = 10.0, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func result(_ id: String) async -> [String: Any]? {
        await self.until { !self.plugin.results(id).isEmpty }
        return self.plugin.results(id).first
    }

    func testThePermissionQuestionIsAnAlertNotACard() async throws {
        self.plugin.send("open", id: "o1", bot: "bot2", args: ["url": "https://example.com/"])
        await self.until { !self.host.alerts.isEmpty }
        let alert = try XCTUnwrap(self.host.alerts.first)
        // In the language of the conversation (here the chrome's: the simulator's).
        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        XCTAssertEqual(alert.title, strings.consentAlertTitle)
        XCTAssertEqual(alert.text, strings.consentAlertText(bot: "Test Bot", sites: ["example.com"], isPad: UIDevice.current.userInterfaceIdiom == .pad, cloud: false))
        XCTAssertTrue(alert.text.hasPrefix("**Test Bot** "), alert.text)
        XCTAssertEqual([alert.allowTitle, alert.alwaysAllowTitle, alert.cancelTitle], [strings.allow, strings.alwaysAllow, strings.cancel])
        XCTAssertTrue(self.host.overlay?.visibleCards.isEmpty ?? true, "no card at the top")
        XCTAssertFalse(self.host.overlay?.hasPutAwayCards ?? false)
        XCTAssertTrue(self.plugin.results("o1").isEmpty, "the command waits for the person")
        XCTAssertEqual(self.session.debugState()["consentAlertShown"] as? Bool, true)
        // «Отмена» (or a tap outside, which the host answers the same way).
        alert.answer(.deny)
        let r = await self.result("o1")
        XCTAssertEqual(r?["error"] as? String, "denied")
        XCTAssertTrue(self.session.consentPrompts.isEmpty)
        XCTAssertTrue(self.host.made.isEmpty, "no page")
    }

    func testAllowAndAlwaysAllowThroughTheAlert() async throws {
        self.plugin.send("open", id: "o1", bot: "bot2", args: ["url": "https://example.com/"])
        await self.until { !self.host.alerts.isEmpty }
        self.host.alerts[0].answer(.allow)
        let r1 = await self.result("o1")
        XCTAssertEqual(r1?["ok"] as? Bool, true)
        XCTAssertFalse(self.host.permissions.alwaysAllowed.contains("bot2"), "Allow is for this session")
        self.plugin.send("open", id: "o2", bot: "bot3", args: ["url": "https://example.org/"])
        await self.until { self.host.alerts.count == 2 }
        self.host.alerts[1].answer(.always)
        let r2 = await self.result("o2")
        XCTAssertEqual(r2?["ok"] as? Bool, true)
        XCTAssertTrue(self.host.permissions.alwaysAllowed.contains("bot3"), "Always Allow is saved")
        XCTAssertEqual(self.host.alerts.count, 2, "nobody asked twice")
    }

    func testTwoBotsQuestionsComeUpOneAfterTheOther() async throws {
        self.plugin.send("open", id: "o2", bot: "bot2", args: ["url": "https://a.example.com/"])
        await self.until { !self.host.alerts.isEmpty }
        self.plugin.send("open", id: "o3", bot: "bot3", args: ["url": "https://b.example.com/"])
        await self.until { self.session.consentPrompts["bot3"] != nil }
        XCTAssertEqual(self.host.openAlerts.count, 1, "one alert at a time")
        XCTAssertTrue(self.host.alerts[0].text.contains("a.example.com"))
        XCTAssertEqual(self.session.debugState()["consentVisible"] as? Bool, true)
        self.host.alerts[0].answer(.deny)
        await self.until { self.host.alerts.count == 2 }
        XCTAssertEqual(self.host.openAlerts.count, 1)
        XCTAssertTrue(self.host.alerts[1].text.contains("b.example.com"), "bot3's question comes up after")
        let r2 = await self.result("o2")
        XCTAssertEqual(r2?["error"] as? String, "denied")
        XCTAssertTrue(self.plugin.results("o3").isEmpty, "bot3 still waits")
        // Stop all: every question goes, answered no.
        self.session.stop(forget: false)
        let r3 = await self.result("o3")
        XCTAssertEqual(r3?["error"] as? String, "denied")
        XCTAssertTrue(self.host.alerts[1].isClosed)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(self.host.alerts.count, 2, "no alert after Stop all")
    }

    func testTheDeadlineTakesTheAlertAway() async throws {
        self.plugin.remainingMs = 1500
        self.plugin.send("open", id: "o1", bot: "bot2", args: ["url": "https://example.com/"])
        await self.until { !self.host.alerts.isEmpty }
        let alert = try XCTUnwrap(self.host.alerts.first)
        let r = await self.result("o1")
        XCTAssertEqual(r?["error"] as? String, "denied")
        XCTAssertTrue(alert.isClosed, "the alert left by itself")
        XCTAssertTrue(self.session.consentPrompts.isEmpty)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(self.host.alerts.count, 1, "it does not come back")
    }
}
