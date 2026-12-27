import XCTest
import UIKit
import WebKit
@testable import RelayAgentBrowser
import RelayAppsCore
import RelayBrowserKit
@testable import RelayAgentSession

/// A page that docks the agent's panel under it, as Relay's browser does (`BrowserScreen.relaySetBottomAccessory`).
final class FakeDockPage: AgentPageHost {
    let page: FakePage
    var accessory: UIView?
    var layouts = 0

    init(_ page: FakePage) {
        self.page = page
    }

    var agentPageWebView: WKWebView? { self.page.webView }
    var agentPageContainerView: UIView { self.page.container }
    var agentPageApp: (id: String, botUserId: String)? { nil }
    func agentPageConsole() -> [String]? { nil }
    func agentPageClose() {}
    func agentPageSetAccessory(_ view: UIView?) -> Bool {
        self.accessory = view
        return true
    }
    func agentPageAccessoryNeedsLayout() {
        self.layouts += 1
    }
}

// Relay browser v2, Phase 1 (docs/relay-browser-v2.md): the docked panel, the step in the chat's words, the language,
// touch pauses the agent (D4; review 5 and 6).
@MainActor
final class BrowserV2Tests: XCTestCase {
    private var session: AgentBrowserSession!
    private var host: FakeHost!
    private var plugin: FakePlugin!

    override func setUp() async throws {
        AgentBrowserSession.applicationState = { .active }
        AgentKeepAwake.shared.systemHold = { return {} }
        AgentBrowserSession.languageOverride = nil
        let account = RelayAppsAccountKey("v2-\(UUID().uuidString.prefix(8))")
        self.plugin = FakePlugin()
        let apps = RelayAppsManager.manager(account: account, transport: self.plugin)
        self.session = AgentBrowserSession(account: account, apps: apps, plugin: self.plugin)
        self.host = FakeHost()
        self.host.permissions = RelayAgentBrowserPermissions(alwaysAllowed: ["bot1"])
        self.session.start(screens: self.host, presentation: self.host, permissions: self.host, offscreen: self.host, presence: self.host)
    }

    override func tearDown() async throws {
        AgentBrowserSession.languageOverride = nil
        AgentBrowserSession.pauseHold = 15.0
        self.session.stopEvents()
        self.session = nil
        self.host = nil
    }

    @discardableResult
    private func page(_ task: String) async -> (AgentTask, FakePage) {
        let record = self.session.ensureTask(bot: "bot1", task: task)
        _ = await self.session.agentWebView(task: record, open: true, url: URL(string: "https://\(task).example.com/")!)
        return (record, self.host.made.last!)
    }

    private func until(_ timeout: TimeInterval = 10.0, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func must(_ id: String, timeout: TimeInterval = 10.0) async throws -> [String: Any] {
        await self.until(timeout) { !self.plugin.results(id).isEmpty }
        return try XCTUnwrap(self.plugin.results(id).first, "no result for \(id)")
    }

    // MARK: Touch pauses

    func testATouchPausesOnlyALiveTask() async throws {
        let (task, _) = await self.page("a")
        XCTAssertFalse(self.session.pauseByTouch(task), "no command yet: a tap on the page is the person's own")
        self.plugin.send("snapshot", id: "s1", task: "a")
        _ = try await self.must("s1")
        XCTAssertTrue(self.session.pauseByTouch(task))
        XCTAssertNotNil(task.takenOverSince)
        XCTAssertTrue(task.pausedByTouch)
        XCTAssertFalse(self.session.pauseByTouch(task), "already the person's")
        XCTAssertTrue(self.session.giveBackPage(task: "bot1/a"))
        XCTAssertFalse(task.pausedByTouch)
    }

    func testACommandHeldWhilePausedRunsOnResume() async throws {
        let (task, _) = await self.page("a")
        self.plugin.send("snapshot", id: "s1", task: "a")
        _ = try await self.must("s1")
        XCTAssertTrue(self.session.pauseByTouch(task))
        self.plugin.send("snapshot", id: "s2", task: "a")
        await self.until(1.0) { !self.plugin.results("s2").isEmpty }
        XCTAssertTrue(self.plugin.results("s2").isEmpty, "held, not refused at once")
        XCTAssertEqual(task.heldCommands.count, 1)
        XCTAssertEqual(task.heldTimers.count, 1, "each held command has its own wait")
        XCTAssertTrue(self.session.giveBackPage(task: "bot1/a"))
        let resumed = try await self.must("s2")
        XCTAssertEqual(resumed["ok"] as? Bool, true, "\(resumed)")
    }

    func testAHeldCommandIsRefusedAfterTheHold() async throws {
        AgentBrowserSession.pauseHold = 0.5
        let (task, _) = await self.page("a")
        self.plugin.send("snapshot", id: "s1", task: "a")
        _ = try await self.must("s1")
        XCTAssertTrue(self.session.pauseByTouch(task))
        self.plugin.send("snapshot", id: "s2", task: "a")
        let refused = try await self.must("s2", timeout: 5.0)
        XCTAssertEqual(refused["error"] as? String, "person_in_control")
    }

    func testTheTakeOverButtonStillRefusesAtOnce() async throws {
        await self.page("a")
        XCTAssertTrue(self.session.takeOver(task: "bot1/a"))
        self.plugin.send("snapshot", id: "s1", task: "a")
        let refused = try await self.must("s1", timeout: 2.0)
        XCTAssertEqual(refused["error"] as? String, "person_in_control")
    }

    // MARK: The dock and the words

    func testTheStepIsTheChatsWordsInTheConversationsLanguage() async throws {
        let (task, _) = await self.page("a")
        XCTAssertNil(task.language)
        self.plugin.send("snapshot", id: "s1", task: "a", title: "Запись МИД")
        _ = try await self.must("s1")
        XCTAssertEqual(task.language, .ru, "the Russian title latches the task's language")
        let line = self.session.agentStep(task: task, AgentBrowserActivity(action: "click", label: "В корзину", english: "Tapping “В корзину” button"))
        XCTAssertEqual(line, "Нажимаю «В корзину»")
        XCTAssertEqual(task.lastStep, "👆 Нажимаю «В корзину»")
        // An English title later does not flip it (latched).
        self.plugin.send("snapshot", id: "s2", task: "a", title: "flights")
        _ = try await self.must("s2")
        XCTAssertEqual(task.language, .ru)
    }

    func testTheBarDocksUnderThePageAndCarriesTheHandOver() async throws {
        AgentBrowserSession.languageOverride = .ru
        let (task, made) = await self.page("a")
        let dock = FakeDockPage(made)
        // The fake page the task opened floats its bar (it cannot dock); the docking page gets a new one.
        self.session.removeBar(task)
        self.session.showBar(task, on: dock)
        let bar = try XCTUnwrap(dock.accessory as? RelayAgentBrowserBar, "the bar is the page's accessory")
        XCTAssertTrue(bar.isDocked)
        XCTAssertTrue(task.dockedOn === dock)
        bar.showHandOver(reason: "Введи код с картинки и нажми Confirm", canDecline: true)
        XCTAssertTrue(bar.debugText.contains("Ваш ход"), bar.debugText)
        XCTAssertTrue(bar.debugText.contains("[Done]") && bar.debugText.contains("[I can't]"), bar.debugText)
        XCTAssertGreaterThan(bar.preferredHeight(width: 390.0), 120.0, "the request's text and buttons")
        XCTAssertGreaterThan(dock.layouts, 0, "the page is laid out again for the taller panel")
        self.session.removeBar(task)
        XCTAssertNil(dock.accessory)
    }

    func testALatinTitleDoesNotLatchEnglish() async throws {
        let (task, _) = await self.page("b")
        self.plugin.send("snapshot", id: "t1", task: "b", title: "RTX 5070")
        _ = try await self.must("t1")
        XCTAssertNil(task.language, "a brand in the title says nothing about the conversation")
        self.plugin.send("hand_over", id: "t2", args: ["message": "Please enter the code and tap Done"], task: "b")
        _ = try await self.must("t2")
        XCTAssertEqual(task.language, .en, "a sentence of the bot's does")
    }

    func testPersonHasPageSaysResume() {
        let bar = RelayAgentBrowserBar(name: "Виталик · Запись МИД", strings: AgentStrings(.ru))
        bar.showPersonHasPage(refused: 2)
        XCTAssertTrue(bar.debugText.contains("Страница у вас"), bar.debugText)
        XCTAssertTrue(bar.debugText.contains("Виталик ждёт, пока вы не продолжите · спрашивал 2 раза"), bar.debugText)
        XCTAssertTrue(bar.debugText.contains("[Give back]"))
    }

    func testStartPageListsLiveTasksNeedsYouFirst() async throws {
        let (a, _) = await self.page("a")
        let (b, _) = await self.page("b")
        _ = a
        b.handOver = (id: "h1", bot: "bot1", since: Date())
        b.handOverMessage = "Введи код"
        let tasks = self.session.startPageTasks()
        XCTAssertEqual(tasks.count, 2)
        let model = StartPageModel(live: tasks, background: [], favorites: [], recent: [])
        guard case let .live(live, _)? = model.sections.first else {
            return XCTFail("no live section")
        }
        XCTAssertEqual(live.first?.id, "bot1/b")
        XCTAssertEqual(live.first?.state, .needsYou)
        b.handOver = nil
    }

    // MARK: Phase 2: confirm and done (docs/relay-browser-v2.md, 2.2 and 2.4)

    func testAConfirmShowsTheSummaryAndAllowingTellsTheBot() async throws {
        AgentBrowserSession.languageOverride = .ru
        let (task, made) = await self.page("a")
        let dock = FakeDockPage(made)
        self.session.removeBar(task)
        self.session.showBar(task, on: dock)
        let confirm: [String: Any] = ["title": "Перейти к оформлению?", "rows": [["label": "Итого", "value": "89 998 ₽"]], "effect": "Нажму и остановлюсь перед оплатой.", "kind": "checkout"]
        self.plugin.send("hand_over", id: "h1", args: ["reason": "confirm", "message": "Перейти к оформлению?", "confirm": confirm], task: "a")
        await self.until(5.0) { task.handOverConfirm != nil }
        XCTAssertEqual(task.handOverConfirm?.title, "Перейти к оформлению?")
        // The hand-over shows the bar on the task's own page (here the fake one, so it floats).
        let bar = try XCTUnwrap(task.bar)
        XCTAssertTrue(bar.debugText.contains("confirm: Перейти к оформлению? Итого=89 998 ₽"), bar.debugText)
        XCTAssertTrue(bar.debugText.contains("[Allow Once]") && bar.debugText.contains("[Decline]"), bar.debugText)
        XCTAssertTrue(self.session.finishHandOver(task: "bot1/a"))
        XCTAssertNil(task.handOverConfirm)
        XCTAssertTrue(task.giveBack?.note.contains("allowed it once: Перейти к оформлению?") == true, "\(String(describing: task.giveBack))")
    }

    func testTheChatsFeedDrivesTheDockAndEndsInTheDonePanel() async throws {
        AgentBrowserSession.languageOverride = .ru
        let (task, made) = await self.page("a")
        let dock = FakeDockPage(made)
        self.session.removeBar(task)
        self.session.showBar(task, on: dock)
        let bar = try XCTUnwrap(dock.accessory as? RelayAgentBrowserBar)
        XCTAssertEqual(self.session.dockedTasks().map(\.id), ["bot1/a"])
        self.session.updateProgress(task: "bot1/a", AgentProgressFeed(running: true, failed: false, current: "💬 Ищу RTX 5070", steps: ["🌐 Открываю dns-shop.ru", "💬 Ищу RTX 5070"], summary: "", answer: ""))
        XCTAssertTrue(bar.debugText.contains("Ищу RTX 5070"), bar.debugText)
        self.session.updateProgress(task: "bot1/a", AgentProgressFeed(running: false, failed: false, current: nil, steps: [], summary: "✓ 9 шагов · 4 мин", answer: "Добавил RTX 5070 в корзину."))
        XCTAssertEqual(bar.mode, .done)
        XCTAssertTrue(bar.debugText.contains("✓ 9 шагов · 4 мин") && bar.debugText.contains("[To chat]"), bar.debugText)
    }

    func testTheDonePanelShowsTheAnswerWithoutMarkdown() {
        XCTAssertEqual(RelayAgentBrowserBar.plainMarkdown("MSI за **62 999 ₽** на [DNS](https://dns-shop.ru), `код`"), "MSI за 62 999 ₽ на DNS, код")
    }
}
