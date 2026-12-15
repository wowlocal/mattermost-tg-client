import XCTest
import UIKit
import WebKit
@testable import RelayAgentBrowser
import RelayAppsCore
import RelayBrowserKit
@testable import RelayAgentSession

// The one indicator (docs/relay-browser-v2.md, 3.2): the island replaces the chip, its stack and the "more" pill; it
// expands for a request, its tap opens the page, a swiped-away question keeps it, and the tab overview's API (3.1).

@MainActor
final class IslandTests: XCTestCase {
    private var session: AgentBrowserSession!
    private var host: FakeHost!
    private var plugin: FakePlugin!

    override func setUp() async throws {
        AgentBrowserSession.usesIsland = true
        AgentBrowserSession.applicationState = { .active }
        AgentKeepAwake.shared.systemHold = { return {} }
        let account = RelayAppsAccountKey("island-\(UUID().uuidString.prefix(8))")
        self.plugin = FakePlugin()
        let apps = RelayAppsManager.manager(account: account, transport: self.plugin)
        self.session = AgentBrowserSession(account: account, apps: apps, plugin: self.plugin)
        self.host = FakeHost()
        self.host.permissions = RelayAgentBrowserPermissions(alwaysAllowed: ["bot1"])
        self.session.start(screens: self.host, presentation: self.host, permissions: self.host, offscreen: self.host, presence: self.host)
    }

    override func tearDown() async throws {
        AgentBrowserSession.islandBackground = nil
        AgentBrowserSession.showOverview = nil
        self.session.stopEvents()
        self.session = nil
        self.host = nil
    }

    @discardableResult
    private func page(_ bot: String, _ task: String) async -> (AgentTask, FakePage) {
        let record = self.session.ensureTask(bot: bot, task: task)
        _ = await self.session.agentWebView(task: record, open: true, url: URL(string: "https://\(task).example.com/")!)
        return (record, self.host.made.last!)
    }

    private func until(_ timeout: TimeInterval = 10.0, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testTheIslandReplacesTheChipAndThePill() async throws {
        let (a, aPage) = await self.page("bot1", "a")
        await self.page("bot1", "b")
        a.title = "Запись МИД · Минск"
        self.session.updatePresence()
        let overlay = try XCTUnwrap(self.host.overlay)
        XCTAssertFalse(overlay.chipVisible)
        XCTAssertTrue(overlay.islandVisible)
        XCTAssertEqual(overlay.island.model.mode, .compact)
        XCTAssertEqual(overlay.island.model.tasks.count, 2)
        // Watching one: the island speaks for the other; no "more" pill.
        XCTAssertTrue(self.session.watchAgentPage(task: "bot1/a"))
        XCTAssertTrue(self.host.isWatched(aPage))
        XCTAssertEqual(overlay.morePillText, "")
        XCTAssertEqual(overlay.island.model.tasks.map(\.id), ["bot1/b"])
    }

    func testARequestExpandsTheIslandAndItsTapOpensThePage() async throws {
        let (a, aPage) = await self.page("bot1", "a")
        a.title = "Запись МИД · Минск"
        self.plugin.send("hand_over", id: "h1", args: ["message": "Введи код"], task: "a")
        await self.until { a.handOver != nil }
        let overlay = try XCTUnwrap(self.host.overlay)
        XCTAssertEqual(overlay.island.model.mode, .expanded)
        XCTAssertEqual(overlay.island.model.message, "Введи код")
        // Swiped up: compact, still ✋.
        overlay.island.onCollapse?()
        XCTAssertEqual(overlay.island.model.mode, .compact)
        XCTAssertEqual(overlay.island.model.icon, "✋")
        overlay.island.onTap?()
        XCTAssertTrue(self.host.isWatched(aPage), "the island's tap opens the page that needs the person")
        XCTAssertFalse(overlay.islandVisible, "nothing else to show")
    }

    func testTwoTasksTapOpensTheOverviewElseTheList() async throws {
        await self.page("bot1", "a")
        await self.page("bot1", "b")
        self.session.updatePresence()
        let overlay = try XCTUnwrap(self.host.overlay)
        var opened = 0
        AgentBrowserSession.showOverview = { _ in
            opened += 1
            return true
        }
        overlay.island.onTap?()
        XCTAssertEqual(opened, 1)
        XCTAssertFalse(overlay.isListShown)
        AgentBrowserSession.showOverview = nil
        overlay.island.onTap?()
        XCTAssertTrue(overlay.isListShown, "without the overview: the task list (the fallback)")
        self.session.hideList()
    }

    func testBackgroundTabsAloneShowTheIsland() async throws {
        AgentBrowserSession.islandBackground = { _ in (2, "📻") }
        self.session.refreshIsland()
        let overlay = try XCTUnwrap(self.host.overlay)
        XCTAssertTrue(self.host.presenceShown)
        XCTAssertEqual(overlay.island.debugText, "compact: 📻 ▶2")
        AgentBrowserSession.islandBackground = nil
        self.session.refreshIsland()
        XCTAssertFalse(self.host.presenceShown)
    }

    /// While the permission alert waits the strip says «Нужны вы» (docs/relay-consent-alert.md, CONSENT-F9).
    func testAPermissionAlertKeepsTheStripOnNeedsYou() async throws {
        var models: [RelayIslandModel] = []
        AgentBrowserSession.islandStatusBar = { _, model, _ in
            models.append(model)
            return true
        }
        defer { AgentBrowserSession.islandStatusBar = nil }
        self.plugin.send("open", id: "o1", bot: "bot2", args: ["url": "https://example.com/"])
        await self.until { !self.host.alerts.isEmpty }
        let alert = try XCTUnwrap(self.host.alerts.first)
        let waiting = try XCTUnwrap(models.last)
        XCTAssertTrue(waiting.pendingQuestion)
        XCTAssertEqual(RelayAgentStrip.make(waiting, strings: AgentStrings(.ru), now: Date())?.kind, .needsYou)
        XCTAssertEqual(RelayAgentStrip.make(waiting, strings: AgentStrings(.ru), now: Date())?.text, "Нужны вы")
        alert.answer(.deny)
        await self.until { !(models.last?.pendingQuestion ?? true) }
        XCTAssertFalse(models.last?.pendingQuestion ?? true, "answered: the strip lets go")
        XCTAssertNotEqual(RelayAgentStrip.make(try XCTUnwrap(models.last), strings: AgentStrings(.ru), now: Date())?.kind, .needsYou)
    }

    func testTheOverviewsTasks() async throws {
        let (a, aPage) = await self.page("bot1", "a")
        await self.page("bot1", "b")
        a.title = "DNS · корзина"
        let tasks = self.session.overviewTasks()
        XCTAssertEqual(tasks.map(\.id), ["bot1/a", "bot1/b"])
        XCTAssertEqual(self.session.taskId(owning: aPage), "bot1/a")
        XCTAssertTrue(self.session.openOverviewTask(id: "bot1/a"))
        XCTAssertTrue(self.host.isWatched(aPage))
        self.session.stopOverviewTask(id: "bot1/b")
        await self.until { self.session.overviewTasks().count == 1 }
        XCTAssertEqual(self.session.overviewTasks().map(\.id), ["bot1/a"])
    }
}
