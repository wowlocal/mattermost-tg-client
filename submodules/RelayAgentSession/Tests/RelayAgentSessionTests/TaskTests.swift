import XCTest
import UIKit
import WebKit
@testable import RelayAgentBrowser
import RelayAppsCore
@testable import RelayAgentSession

// Parallel agent tasks (docs/relay-agent-tasks.md, "Unit and Go tests"): the real `AgentBrowserSession` with the
// offscreen fakes (`FakePlugin`, `FakeHost`), commands sent as the plugin sends them, with `task` and `task_title`.

@MainActor
final class TaskTests: XCTestCase {
    private var session: AgentBrowserSession!
    private var host: FakeHost!
    private var plugin: FakePlugin!

    override func setUp() async throws {
        // These pin the Phase 1–2 chip, its stack and the "more" pill (the island's off switch); IslandTests the island.
        AgentBrowserSession.usesIsland = false
        AgentBrowserSession.applicationState = { .active }
        AgentKeepAwake.shared.systemHold = { return {} }
        let account = RelayAppsAccountKey("tasks-\(UUID().uuidString.prefix(8))")
        self.plugin = FakePlugin()
        let apps = RelayAppsManager.manager(account: account, transport: self.plugin)
        self.session = AgentBrowserSession(account: account, apps: apps, plugin: self.plugin)
        self.host = FakeHost()
        self.host.permissions = RelayAgentBrowserPermissions(alwaysAllowed: ["bot1", "bot3"])
        self.session.start(screens: self.host, presentation: self.host, permissions: self.host, offscreen: self.host, presence: self.host)
    }

    override func tearDown() async throws {
        self.session.stopEvents()
        self.session = nil
        self.host = nil
    }

    // MARK: Helpers

    /// A task's page on the stage (as its first `open` makes it), without the network.
    @discardableResult
    private func page(_ bot: String, _ task: String) async -> (AgentTask, FakePage) {
        let record = self.session.ensureTask(bot: bot, task: task)
        _ = await self.session.agentWebView(task: record, open: true, url: URL(string: "https://\(task.isEmpty ? "default" : task).example.com/")!)
        return (record, self.host.made.last!)
    }

    private func until(_ timeout: TimeInterval = 10.0, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func result(_ id: String, timeout: TimeInterval = 10.0) async -> [String: Any]? {
        await self.until(timeout) { !self.plugin.results(id).isEmpty }
        return self.plugin.results(id).first
    }

    /// The command's result, failing the test when none came.
    private func must(_ id: String, timeout: TimeInterval = 10.0) async throws -> [String: Any] {
        let found = await self.result(id, timeout: timeout)
        return try XCTUnwrap(found, "no result for \(id)")
    }

    private func task(_ id: String) -> AgentTask? {
        return self.session.task(id: id)
    }

    // MARK: Concurrency

    func testTwoTasksRunConcurrentlyAndALongWaitDoesNotBlockTheOther() async throws {
        await self.page("bot1", "a")
        await self.page("bot1", "b")
        self.plugin.send("wait", id: "wa", args: ["seconds": 4], task: "a")
        await self.until { self.task("bot1/a")?.executing == true }
        let started = Date()
        for index in 0 ..< 3 {
            self.plugin.send("status", id: "sb\(index)", task: "b")
            let answer = try await self.must("sb\(index)", timeout: 3.0)
            XCTAssertEqual(answer["ok"] as? Bool, true)
            XCTAssertEqual(answer["task"] as? String, "b")
            XCTAssertTrue((answer["url"] as? String ?? "").contains("b.example.com"), "b acts on its own page")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0)
        XCTAssertTrue(self.plugin.results("wa").isEmpty, "a's wait is still running: \(self.plugin.results("wa"))")
        let wait = try await self.must("wa")
        XCTAssertEqual(wait["ok"] as? Bool, true)
        XCTAssertEqual(wait["task"] as? String, "a")
        XCTAssertTrue((wait["url"] as? String ?? "").contains("a.example.com"))
    }

    func testTheDefaultTaskIsItsOwnPageAndItsResultsNameNoTask() async throws {
        await self.page("bot1", "a")
        await self.page("bot1", "")
        self.plugin.send("status", id: "s0")
        let answer = try await self.must("s0")
        XCTAssertNil(answer["task"], "the default task's results carry no task")
        XCTAssertTrue((answer["url"] as? String ?? "").contains("default.example.com"), "not a's page")
        XCTAssertNotNil(self.session.tasks[AgentTaskKey(bot: "bot1", task: "")])
    }

    func testPageTextAndStatusAreClaimedWithoutTheDelay() async throws {
        // A task command without the task's page waits 500 ms before its claim (the device holding the page wins);
        // page_text and status need no page and are claimed at once.
        for (action, id) in [("page_text", "p1"), ("status", "p2")] {
            let sent = Date()
            self.plugin.send(action, id: id, task: "nopage")
            await self.until(2.0) { self.plugin.requested("commands/\(id)/ack") }
            XCTAssertLessThan(Date().timeIntervalSince(sent), 0.4, "\(action) claimed at once")
        }
        let sent = Date()
        self.plugin.send("snapshot", id: "p3", task: "nopage")
        await self.until(2.0) { self.plugin.requested("commands/p3/ack") }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(sent), 0.45, "a page command still waits for the page's holder")
    }

    func testTheClaimSaysTheDeviceRunsTasks() async throws {
        self.plugin.send("status", id: "c1", task: "a")
        _ = await self.result("c1")
        let ack = try XCTUnwrap(self.plugin.bodies("commands/c1/ack").first)
        // The snapshot verbs (widget_snapshot, app_snapshot, …) follow: this test is about tasks and tap_at.
        XCTAssertEqual(ack["features"] as? [String], ["tasks", "tap_at"] + self.session.snapshotFeatures + ["cloud_take_back"])
        self.session.offscreenEnabled = false
        self.plugin.send("status", id: "c2", task: "a")
        _ = await self.result("c2")
        XCTAssertEqual(self.plugin.bodies("commands/c2/ack").first?["features"] as? [String], ["tap_at"] + self.session.snapshotFeatures + ["cloud_take_back"], "offscreen off: one page, no tasks")
    }

    func testOffscreenOffEveryCommandSharesTheAccountTask() async throws {
        self.session.offscreenEnabled = false
        let a = self.session.task(for: AgentBrowserCommand(id: "x", action: "status", args: [:], botUserId: "bot1", botUsername: "b", botDisplayName: "B", channelId: "c", deadline: .distantFuture, contractVersion: 2, evalAllowedSites: [], task: "a"))
        let b = self.session.task(for: AgentBrowserCommand(id: "y", action: "status", args: [:], botUserId: "bot2", botUsername: "b", botDisplayName: "B", channelId: "c", deadline: .distantFuture, contractVersion: 2, evalAllowedSites: [], task: "b"))
        XCTAssertTrue(a === b, "the visible browser is the only page: one queue, as before tasks")
    }

    // MARK: Stop

    func testStopOnOneTaskLeavesTheOtherAndMarksTheBot() async throws {
        await self.page("bot1", "a")
        await self.page("bot1", "b")
        self.plugin.send("wait", id: "wa", args: ["seconds": 6], task: "a")
        self.plugin.send("wait", id: "wb", args: ["seconds": 2], task: "b")
        await self.until { self.task("bot1/a")?.executing == true && self.task("bot1/b")?.executing == true }
        self.plugin.send("snapshot", id: "qa", task: "a")
        await self.until { self.task("bot1/a")?.queue.count == 1 }

        XCTAssertTrue(self.session.stop(task: "bot1/a"))

        let stopped = try await self.must("wa")
        XCTAssertEqual(stopped["error"] as? String, "stopped")
        let r1 = try await self.must("qa")
        XCTAssertEqual(r1["error"] as? String, "stopped", "a's queued command too")
        let other = try await self.must("wb")
        XCTAssertEqual(other["ok"] as? Bool, true, "b goes on")
        XCTAssertTrue(self.session.stopMarked.contains("bot1"), "the bot is marked: a new page asks again")
        XCTAssertFalse(self.session.isTrusted("bot1"), "its code is not trusted while marked")
        XCTAssertTrue(self.session.permissions.askNextTime.contains("bot1"), "saved at once: a relaunch loses the mark, not the saved permission")

        // A new task name of the same bot asks again (always allowed or not).
        self.plugin.send("open", id: "oc", args: ["url": "https://c.example.com/"], task: "c")
        await self.until { !self.session.consentPrompts.isEmpty }
        XCTAssertNotNil(self.session.consentPrompts["bot1"], "the marked bot is asked before a new page")
        XCTAssertTrue(self.session.answerConsent(.allow))
        let opened = try await self.must("oc")
        XCTAssertEqual(opened["ok"] as? Bool, true)
        XCTAssertFalse(self.session.stopMarked.contains("bot1"), "the person's Allow clears the mark")
    }

    func testStopOfTheLastTaskSavesAskNextTime() async throws {
        await self.page("bot1", "a")
        XCTAssertTrue(self.session.stop(task: "bot1/a"))
        XCTAssertTrue(self.session.permissions.askNextTime.contains("bot1"))
        XCTAssertFalse(self.session.stopMarked.contains("bot1"))
        XCTAssertNil(self.task("bot1/a"), "nothing left of the task")
    }

    // MARK: The cap and eviction

    func testEvictionPicksTheOldestEvictableAndKeepsThePermission() async throws {
        self.session.maxLivePagesOverride = 2
        self.session.evictableAfter = 0.0
        self.host.permissions = RelayAgentBrowserPermissions(alwaysAllowed: ["bot1", "bot2", "bot3"])
        let (a, _) = await self.page("bot1", "a")
        let (b, bPage) = await self.page("bot2", "b")
        self.session.allowedBots.insert("bot2")
        // a busy: a long wait.
        self.plugin.send("wait", id: "wa", args: ["seconds": 5], task: "a")
        await self.until { a.executing }

        self.plugin.send("open", id: "oc", bot: "bot3", args: ["url": "https://c.example.com/"], task: "c")
        let opened = try await self.must("oc")
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        XCTAssertTrue(self.host.closed.contains { $0 === bPage }, "b (idle) was evicted, not a (busy)")
        XCTAssertNotNil(a.browser, "a untouched")
        XCTAssertNil(b.browser)
        XCTAssertTrue(self.session.allowedBots.contains("bot2"), "an eviction keeps the permission")

        self.plugin.send("snapshot", id: "sb", bot: "bot2", task: "b")
        let closed = try await self.must("sb")
        XCTAssertEqual(closed["error"] as? String, "no_browser")
        XCTAssertEqual(closed["task_closed"] as? String, "evicted")
        XCTAssertEqual(closed["last_url"] as? String, "https://b.example.com/")
    }

    func testEvictionPrefersTheRequestersOwnTasks() async throws {
        self.session.maxLivePagesOverride = 3
        self.session.evictableAfter = 0.0
        let (x, _) = await self.page("bot2", "x")
        x.lastActivity = Date().addingTimeInterval(-100.0)
        let (a, _) = await self.page("bot1", "a")
        a.lastActivity = Date().addingTimeInterval(-50.0)
        let (b, _) = await self.page("bot1", "b")
        b.lastActivity = Date().addingTimeInterval(-10.0)
        let c = self.session.ensureTask(bot: "bot1", task: "c")
        let refusalC = await self.session.makeRoom(for: c)
        XCTAssertNil(refusalC)
        XCTAssertNil(a.browser, "the bot's own oldest goes")
        XCTAssertNotNil(x.browser, "another bot's older task stays")
        XCTAssertNotNil(b.browser)
    }

    func testThePerBotCapAnswersBotLimitWhileAnotherBotBrowses() async throws {
        self.session.maxLivePagesOverride = 3
        self.session.evictableAfter = 0.0
        let (x, _) = await self.page("bot2", "x")
        let (a, _) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        self.plugin.send("wait", id: "wa", args: ["seconds": 4], task: "a")
        self.plugin.send("wait", id: "wb", args: ["seconds": 4], task: "b")
        await self.until { a.executing && b.executing }
        XCTAssertTrue(self.session.isEvictable(x), "bot 2's page could be evicted, but it is not bot 1's to take")
        self.plugin.send("open", id: "oc", args: ["url": "https://c.example.com/"], task: "c")
        let busy = try await self.must("oc")
        XCTAssertEqual(busy["error"] as? String, "busy", "N − 1 per bot while another bot has a page")
        XCTAssertEqual(busy["reason"] as? String, "bot_limit")
        XCTAssertEqual(busy["your_pages"] as? Int, 2)
        XCTAssertTrue((busy["outcome"] as? String ?? "").contains("while another bot is browsing there"), "\(busy)")
        XCTAssertNil(busy["retry_after_s"], "bot_limit: finish or close your own, not retry")
        XCTAssertNotNil(x.browser, "bot 2's page stays")
    }

    func testABotAloneMayUseAllNThenItsOwnLimit() async throws {
        self.session.maxLivePagesOverride = 3
        self.session.evictableAfter = 600.0
        await self.page("bot1", "a")
        await self.page("bot1", "b")
        self.plugin.send("open", id: "oc", args: ["url": "https://c.example.com/"], task: "c")
        let opened = try await self.must("oc")
        XCTAssertEqual(opened["ok"] as? Bool, true, "a bot alone may use all N: \(opened)")
        self.plugin.send("open", id: "od", args: ["url": "https://d.example.com/"], task: "d")
        let busy = try await self.must("od")
        XCTAssertEqual(busy["error"] as? String, "busy")
        XCTAssertEqual(busy["reason"] as? String, "bot_limit", "the bot holds every page: only its own jobs can free one")
        XCTAssertEqual(busy["your_pages"] as? Int, 3)
        let text = busy["outcome"] as? String ?? ""
        XCTAssertTrue(text.contains("as many as the phone allows (3)") && !text.contains("another bot"), "alone: \(text)")
    }

    func testAFullPhoneEvictsFromTheBotHoldingTheMost() async throws {
        self.session.maxLivePagesOverride = 3
        self.session.evictableAfter = 0.0
        let (x, _) = await self.page("bot2", "x")
        x.lastActivity = Date().addingTimeInterval(-300.0)
        let (a, _) = await self.page("bot1", "a")
        a.lastActivity = Date().addingTimeInterval(-60.0)
        let (b, _) = await self.page("bot1", "b")
        b.lastActivity = Date().addingTimeInterval(-30.0)
        let y = self.session.ensureTask(bot: "bot3", task: "y")
        let refusalY = await self.session.makeRoom(for: y)
        XCTAssertNil(refusalY)
        XCTAssertNil(a.browser, "bot1 holds the most pages: its oldest evictable one goes")
        XCTAssertNotNil(x.browser, "bot2's older page stays")
        XCTAssertNotNil(b.browser)
    }

    func testALoneBotOverItsShareGivesUpItsLeastRecentPageWhenAnotherBotNeedsOne() async throws {
        self.session.maxLivePagesOverride = 3
        let (a, _) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        let (c, _) = await self.page("bot1", "c")
        a.lastActivity = Date().addingTimeInterval(-20.0)
        b.lastActivity = Date().addingTimeInterval(-10.0)
        c.lastActivity = Date()
        XCTAssertFalse(self.session.isEvictable(a), "used just now: not evictable by the idle rule")
        self.plugin.send("open", id: "ox", bot: "bot3", args: ["url": "https://x.example.com/"], task: "x")
        let opened = try await self.must("ox")
        XCTAssertEqual(opened["ok"] as? Bool, true, "the second bot gets a page: \(opened)")
        XCTAssertNil(a.browser, "bot1's least recently used page goes")
        XCTAssertNotNil(b.browser)
        XCTAssertNotNil(c.browser)
        self.plugin.send("snapshot", id: "sa", task: "a")
        let closed = try await self.must("sa")
        XCTAssertEqual(closed["error"] as? String, "no_browser")
        XCTAssertEqual(closed["task_closed"] as? String, "evicted")
        XCTAssertEqual(closed["last_url"] as? String, "https://a.example.com/")
    }

    func testOverShareWaitsForTheRunningCommandThenEvictsKeepingTheQueue() async throws {
        self.session.maxLivePagesOverride = 3
        let (a, _) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        let (c, _) = await self.page("bot1", "c")
        self.plugin.send("wait", id: "wa", args: ["seconds": 1.5], task: "a")
        await self.until { a.executing }
        self.plugin.send("snapshot", id: "sa", task: "a")
        await self.until { !a.queue.isEmpty }
        a.lastActivity = Date().addingTimeInterval(-20.0)
        b.lastActivity = Date()
        c.lastActivity = Date()
        let sent = Date()
        self.plugin.send("open", id: "ox", bot: "bot3", args: ["url": "https://x.example.com/"], task: "x")
        let opened = try await self.must("ox")
        let took = Date().timeIntervalSince(sent)
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        XCTAssertGreaterThan(took, 0.8, "waited for a's running wait")
        XCTAssertLessThan(took, 5.0)
        let waited = try await self.must("wa")
        XCTAssertEqual(waited["ok"] as? Bool, true, "a's running command finished: \(waited)")
        let queued = try await self.must("sa")
        XCTAssertEqual(queued["error"] as? String, "no_browser", "its queue stayed and heard the eviction")
        XCTAssertEqual(queued["task_closed"] as? String, "evicted")
        XCTAssertNil(a.browser)
        XCTAssertNotNil(b.browser)
        XCTAssertNotNil(c.browser)
    }

    func testASlotFreedDuringTheWaitIsTakenOnceNeverNPlusOne() async throws {
        self.session.maxLivePagesOverride = 3
        self.host.permissions = RelayAgentBrowserPermissions(alwaysAllowed: ["bot1", "bot2", "bot3"])
        self.session.allowedBots.insert("bot2")
        let (a, _) = await self.page("bot1", "a")
        await self.page("bot1", "b")
        await self.page("bot1", "c")
        self.plugin.send("wait", id: "wa", args: ["seconds": 1.5], task: "a")
        await self.until { a.executing }
        a.lastActivity = Date().addingTimeInterval(-20.0)
        // bot3 waits for a's command; meanwhile bot2 wants a page too.
        self.plugin.send("open", id: "ox", bot: "bot3", args: ["url": "https://x.example.com/"], task: "x")
        await self.until { a.evictAfterCommand }
        self.plugin.send("open", id: "oy", bot: "bot2", args: ["url": "https://y.example.com/"], task: "y")
        var most = 0
        let end = Date().addingTimeInterval(8.0)
        while Date() < end, self.plugin.results("ox").isEmpty || self.plugin.results("oy").isEmpty {
            if self.session.consentPrompts["bot2"] != nil {
                _ = self.session.answerConsent(.allow)
            }
            most = max(most, self.session.liveTasks().count)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        most = max(most, self.session.liveTasks().count)
        let rx = try await self.must("ox"), ry = try await self.must("oy")
        XCTAssertLessThanOrEqual(most, 3, "never N + 1 live pages")
        let oks = [rx, ry].filter { $0["ok"] as? Bool == true }
        let busy = [rx, ry].filter { $0["error"] as? String == "busy" }
        XCTAssertEqual(oks.count, 1, "the freed slot is taken once: \(rx) \(ry)")
        XCTAssertEqual(busy.first?["reason"] as? String, "device_full")
        XCTAssertNil(a.browser)
    }

    func testOverShareWaitsAtMostTheLimit() async throws {
        self.session.maxLivePagesOverride = 3
        self.session.overShareWait = 1.0
        let (a, _) = await self.page("bot1", "a")
        await self.page("bot1", "b")
        await self.page("bot1", "c")
        self.plugin.send("wait", id: "wa", args: ["seconds": 6], task: "a")
        await self.until { a.executing }
        a.lastActivity = Date().addingTimeInterval(-20.0)
        let sent = Date()
        self.plugin.send("open", id: "ox", bot: "bot3", args: ["url": "https://x.example.com/"], task: "x")
        let opened = try await self.must("ox")
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        // The fake page's open itself takes about 2 s; the running wait had 6 s left.
        XCTAssertLessThan(Date().timeIntervalSince(sent), 4.5, "evicted after the limit, not after the 6 s wait")
        XCTAssertNil(a.browser)
    }

    func testOverShareNeverTakesAPersonHeldPage() async throws {
        self.session.maxLivePagesOverride = 3
        var held: [AgentTask] = []
        for name in ["a", "b", "c"] {
            let (t, _) = await self.page("bot1", name)
            self.plugin.send("hand_over", id: "h" + name, args: ["reason": "sign in", "message": "Please sign in"], task: name)
            await self.until { t.handOver != nil }
            held.append(t)
        }
        self.plugin.send("open", id: "ox", bot: "bot3", args: ["url": "https://x.example.com/"], task: "x")
        let busy = try await self.must("ox")
        XCTAssertEqual(busy["error"] as? String, "busy")
        XCTAssertEqual(busy["reason"] as? String, "device_full")
        XCTAssertTrue(held.allSatisfy { $0.browser != nil }, "person-held pages stay")
    }

    func testAStopWhileACommandWaitsForThePageLockStopsIt() async throws {
        let (a, page) = await self.page("bot1", "a")
        await self.session.pageLocks.acquire(page)
        self.plugin.send("snapshot", id: "sa", task: "a")
        await self.until { a.runningCommand != nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(self.session.stop(task: "bot1/a"))
        self.session.pageLocks.release(page)
        let result = try await self.must("sa")
        XCTAssertEqual(result["error"] as? String, "stopped", "stopped while it waited for the page")
    }

    func testAStopSurvivesAnAccountSwitch() async throws {
        await self.page("bot1", "a")
        await self.page("bot1", "b")
        XCTAssertTrue(self.session.stop(task: "bot1/a"))
        self.session.suspendOffscreen(reason: "another account is active")
        self.session.resumeOffscreen()
        XCTAssertTrue(self.session.stopMarked.isEmpty, "the mark in memory is gone with the switch")
        self.plugin.send("open", id: "oc", args: ["url": "https://c.example.com/"], task: "c")
        await self.until { self.session.consentPrompts["bot1"] != nil }
        XCTAssertNotNil(self.session.consentPrompts["bot1"], "the saved askNextTime makes the next page ask")
        XCTAssertTrue(self.session.answerConsent(.deny))
    }

    func testBusyWhenNothingIsEvictableAndItNamesNoOtherBot() async throws {
        self.session.maxLivePagesOverride = 2
        self.session.evictableAfter = 0.0
        self.host.permissions = RelayAgentBrowserPermissions(alwaysAllowed: ["bot1", "bot2", "bot3"])
        // a: the person has its page (a hand-over); b: watched.
        let (a, _) = await self.page("bot1", "a")
        self.plugin.send("hand_over", id: "ha", args: ["reason": "sign in", "message": "Please sign in"], task: "a")
        await self.until { a.handOver != nil }
        let (b, _) = await self.page("bot2", "b")
        XCTAssertTrue(self.session.watchAgentPage(task: "bot2/b"))
        await self.until { self.session.watchedTask() === b }
        XCTAssertFalse(self.session.isEvictable(a), "person-held")
        XCTAssertFalse(self.session.isEvictable(b), "watched")

        self.plugin.send("open", id: "oc", bot: "bot3", args: ["url": "https://c.example.com/"], task: "c")
        let busy = try await self.must("oc")
        XCTAssertEqual(busy["error"] as? String, "busy")
        XCTAssertEqual(busy["reason"] as? String, "device_full")
        let text = String(data: try JSONSerialization.data(withJSONObject: busy), encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("bot1") || text.contains("bot2") || text.contains("example.com") || text.contains("Test Bot"), "counts only: \(text)")
    }

    func testAQuestionedTaskIsNotEvictable() async throws {
        self.session.evictableAfter = 0.0
        let (x, _) = await self.page("bot2", "x")
        XCTAssertTrue(self.session.isEvictable(x))
        // bot2 is asked (not always allowed) for a command of x.
        self.session.allowedBots.remove("bot2")
        self.session.stopMarked.insert("bot2")
        self.plugin.send("open", id: "ox", bot: "bot2", args: ["url": "https://x2.example.com/"], task: "x")
        await self.until { x.runningCommand != nil }
        XCTAssertFalse(self.session.isEvictable(x), "a command runs (or waits for the person)")
    }

    func testAMemoryWarningEvictsIdlePagesAndLowersN() async throws {
        self.session.evictableAfter = 0.0
        let (a, _) = await self.page("bot1", "a")
        XCTAssertEqual(self.session.effectiveMaxLivePages, AgentBrowserSession.maxLivePages)
        self.session.handleMemoryWarning()
        XCTAssertNil(a.browser)
        XCTAssertEqual(self.session.effectiveMaxLivePages, AgentBrowserSession.maxLivePages - 1)
    }

    // MARK: Keep-awake

    func testEachWorkingTaskHoldsTheKeepAwake() async throws {
        self.session.keepAwakeGap = 1.0
        let (a, _) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        self.plugin.send("wait", id: "wa", args: ["seconds": 3], task: "a")
        self.plugin.send("wait", id: "wb", args: ["seconds": 3], task: "b")
        await self.until { a.keepAwake != nil && b.keepAwake != nil }
        XCTAssertEqual(self.session.orderedTasks.filter { $0.keepAwake != nil }.count, 2)
        XCTAssertEqual((AgentKeepAwake.shared.debugState["holds"] as? [String])?.count, 2)
        self.session.stop(task: "bot1/a")
        XCTAssertNil(a.keepAwake)
        XCTAssertTrue(AgentKeepAwake.shared.isHeld, "b still holds")
        _ = await self.result("wb")
        await self.until(4.0) { !AgentKeepAwake.shared.isHeld }
        XCTAssertFalse(AgentKeepAwake.shared.isHeld, "released after b's gap")
    }

    // MARK: Prompts

    func testConsentIsCoalescedPerBotAndOneWaitersCancelLeavesTheOthers() async throws {
        self.plugin.send("open", id: "ox", bot: "bot2", args: ["url": "https://x.example.com/"], task: "x")
        self.plugin.send("open", id: "oy", bot: "bot2", args: ["url": "https://y.example.com/"], task: "y")
        await self.until { (self.session.consentPrompts["bot2"]?.waiters.count ?? 0) == 2 }
        let prompt = try XCTUnwrap(self.session.consentPrompts["bot2"])
        XCTAssertEqual(self.host.openAlerts.count, 1, "one alert for the bot")
        let alertText = prompt.alert?.text ?? ""
        XCTAssertTrue(alertText.contains("x.example.com and y.example.com") || alertText.contains("y.example.com and x.example.com"), alertText)

        self.plugin.cancelEvent("ox")
        let r2 = try await self.must("ox")
        XCTAssertEqual(r2["error"] as? String, "cancelled")
        XCTAssertEqual(self.session.consentPrompts["bot2"]?.waiters.map { $0.id }, ["oy"], "the other waiter stays")
        XCTAssertFalse(prompt.alert?.isClosed ?? true, "the alert stays up")
        XCTAssertFalse(prompt.alert?.text.contains("x.example.com") ?? true, "it names only the sites still asked for")
        XCTAssertEqual(self.host.alerts.count, 1, "the same alert")

        XCTAssertTrue(self.session.answerConsent(.allow))
        let r3 = try await self.must("oy")
        XCTAssertEqual(r3["ok"] as? Bool, true)
    }

    func testAWaitersDeadlineDoesNotDenyTheOthers() async throws {
        self.plugin.remainingMs = 1500
        self.plugin.send("open", id: "ox", bot: "bot2", args: ["url": "https://x.example.com/"], task: "x")
        await self.until { self.session.consentPrompts["bot2"] != nil }
        self.plugin.remainingMs = 60000
        self.plugin.send("open", id: "oy", bot: "bot2", args: ["url": "https://y.example.com/"], task: "y")
        await self.until { (self.session.consentPrompts["bot2"]?.waiters.count ?? 0) == 2 }
        let r4 = try await self.must("ox")
        XCTAssertEqual(r4["error"] as? String, "denied", "x's deadline")
        XCTAssertEqual(self.session.consentPrompts["bot2"]?.waiters.map { $0.id }, ["oy"])
        XCTAssertTrue(self.session.answerConsent(.allow))
        let r5 = try await self.must("oy")
        XCTAssertEqual(r5["ok"] as? Bool, true)
    }

    func testCodePromptsAreQueuedOneAtATime() async throws {
        let (a, _) = await self.page("bot2", "a")
        let (b, _) = await self.page("bot2", "b")
        let theme = AgentSheetTheme.system
        let ra = AgentEvalRequest(commandId: "ea", botUserId: "bot2", botName: "Bot", origin: "https://a.example.com", purpose: "read", code: "1", world: "isolated", deadline: Date().addingTimeInterval(30))
        let rb = AgentEvalRequest(commandId: "eb", botUserId: "bot2", botName: "Bot", origin: "https://b.example.com", purpose: "read", code: "2", world: "isolated", deadline: Date().addingTimeInterval(30))
        var answers: [String: RelayAgentEvalAnswer] = [:]
        let session = self.session!
        Task { @MainActor in answers["a"] = await session.askEval(a, ra, theme: theme) }
        Task { @MainActor in answers["b"] = await session.askEval(b, rb, theme: theme) }
        await self.until { self.session.evalPrompts.count == 2 }
        XCTAssertEqual(self.host.overlay?.visibleCards.count, 1, "one code question at a time")
        XCTAssertTrue(self.host.overlay?.visibleCards.first?.debugText.contains("a.example.com") ?? false)
        XCTAssertTrue(self.session.answerEval(.once))
        await self.until { answers["a"] != nil }
        XCTAssertEqual(answers["a"], .once)
        await self.until { self.host.overlay?.visibleCards.first?.debugText.contains("b.example.com") ?? false }
        XCTAssertTrue(self.host.overlay?.visibleCards.first?.debugText.contains("b.example.com") ?? false, "the next comes up")
        XCTAssertTrue(self.session.answerEval(.deny))
        await self.until { answers["b"] != nil }
        XCTAssertEqual(answers["b"], .deny)
    }

    // MARK: The person has a task's page

    func testAHandOverRefusesOnlyItsTask() async throws {
        let (a, _) = await self.page("bot1", "a")
        await self.page("bot1", "b")
        self.plugin.send("hand_over", id: "ha", args: ["reason": "sign in"], task: "a")
        await self.until { a.handOver != nil }
        self.plugin.send("snapshot", id: "sa", task: "a")
        self.plugin.send("snapshot", id: "sb", task: "b")
        let r6 = try await self.must("sa")
        XCTAssertEqual(r6["error"] as? String, "person_in_control")
        let r7 = try await self.must("sb")
        XCTAssertEqual(r7["ok"] as? Bool, true, "b runs")
    }

    func testDoneOnOneOfTwoHandOversEndsOnlyItsWait() async throws {
        let (a, _) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        self.plugin.send("hand_over", id: "ha", args: ["reason": "sign in"], task: "a")
        await self.until { a.handOver != nil }
        self.plugin.send("hand_over", id: "hb", args: ["reason": "pay"], task: "b")
        await self.until { a.handOver != nil && b.handOver != nil }
        XCTAssertEqual(Set(self.session.store.personWaits.keys), ["ha", "hb"])
        XCTAssertTrue(self.session.frontTask() === a, "the older request is in front")
        XCTAssertTrue(self.session.finishHandOver(task: "bot1/a"))
        XCTAssertEqual(Set(self.session.store.personWaits.keys), ["hb"], "b's person-wait stays")
        await self.until { self.plugin.requested("handovers/ha/end") }
        XCTAssertTrue(self.plugin.requested("handovers/ha/end"))
        XCTAssertFalse(self.plugin.requested("handovers/hb/end"))
        XCTAssertNotNil(b.handOver)
        XCTAssertTrue(self.session.stop(task: "bot1/b"))
        await self.until { !self.plugin.bodies("handovers/hb/end").isEmpty }
        XCTAssertEqual(self.plugin.bodies("handovers/hb/end").first?["state"] as? String, "stopped")
    }

    func testAForgottenHandOverEndsAfterTheLimit() async throws {
        self.session.personHeldLimit = 1.0
        let (a, aPage) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        self.plugin.send("hand_over", id: "ha", args: ["reason": "sign in"], task: "a")
        await self.until { a.handOver != nil }
        await self.until(6.0) { self.host.closed.contains { $0 === aPage } }
        XCTAssertTrue(self.host.closed.contains { $0 === aPage }, "a person-held page nobody watched is closed")
        await self.until { !self.plugin.bodies("handovers/ha/end").isEmpty }
        XCTAssertEqual(self.plugin.bodies("handovers/ha/end").first?["state"] as? String, "browser_closed")
        XCTAssertNotNil(b.browser, "the other task stays")
    }

    func testStopAllAfterThePagesClosedStillMarksTheBot() async throws {
        await self.page("bot1", "a")
        self.plugin.send("close", id: "c1", task: "a")
        _ = await self.result("c1")
        await self.until { self.session.tasks.isEmpty }
        self.session.stop(forget: true)
        XCTAssertFalse(self.session.permissions.alwaysAllowed.contains("bot1"), "forget reaches a bot whose pages closed")
    }

    func testTakeOverRefusesOnlyItsTask() async throws {
        let (a, _) = await self.page("bot1", "a")
        await self.page("bot1", "b")
        XCTAssertTrue(self.session.takeOver(task: "bot1/a"))
        XCTAssertNotNil(a.takenOverSince)
        self.plugin.send("snapshot", id: "sa", task: "a")
        self.plugin.send("snapshot", id: "sb", task: "b")
        let r8 = try await self.must("sa")
        XCTAssertEqual(r8["error"] as? String, "person_in_control")
        let r9 = try await self.must("sb")
        XCTAssertEqual(r9["ok"] as? Bool, true)
    }

    func testTapAtAfterGiveBackIsStaleAndTakeOverForgetsTheScreenshot() async throws {
        // docs/relay-agent-driving.md, second review #2: a screenshot from before the person had the page is never
        // tapped from (a dialog they opened could take the bot's old-coordinate tap).
        let (a, _) = await self.page("bot1", "a")
        self.plugin.send("screenshot", id: "s1", task: "a")
        let shot = try await self.must("s1")
        XCTAssertEqual(shot["ok"] as? Bool, true, "\(shot)")
        XCTAssertNotNil(a.executor.lastScreenshot)
        XCTAssertTrue(self.session.takeOver(task: "bot1/a"))
        XCTAssertNil(a.executor.lastScreenshot, "Take over forgets the screenshot")
        XCTAssertTrue(self.session.giveBackPage(task: "bot1/a"))
        self.plugin.send("tap_at", id: "t1", args: ["x": 20, "y": 20], task: "a")
        let tap = try await self.must("t1")
        XCTAssertEqual(tap["error"] as? String, "stale_screenshot", "\(tap)")
    }

    // MARK: close {all}, status, unknown tasks

    func testCloseAllClosesEveryTaskOfTheBot() async throws {
        let (a, aPage) = await self.page("bot1", "a")
        let (b, bPage) = await self.page("bot1", "b")
        let (x, _) = await self.page("bot3", "x")
        self.plugin.send("wait", id: "wb", args: ["seconds": 6], task: "b")
        await self.until { b.executing }
        self.plugin.send("snapshot", id: "qb", task: "b")
        await self.until { b.queue.count == 1 }
        self.plugin.send("close", id: "ca", args: ["all": true], task: "a")
        let closed = try await self.must("ca")
        XCTAssertEqual(closed["ok"] as? Bool, true, "\(closed)")
        let running = try await self.must("wb")
        XCTAssertEqual(running["error"] as? String, "no_browser")
        XCTAssertEqual(running["task_closed"] as? String, "closed")
        let queued = try await self.must("qb")
        XCTAssertEqual(queued["task_closed"] as? String, "closed")
        XCTAssertTrue(self.host.closed.contains { $0 === aPage } && self.host.closed.contains { $0 === bPage })
        XCTAssertNil(a.browser)
        XCTAssertNotNil(x.browser, "another bot's task stays")
        XCTAssertEqual(closed["channel_pages"] as? Int, 0)
    }

    func testStatusListsOnlyThisBotsTasksAndNeverWatched() async throws {
        await self.page("bot1", "a")
        await self.page("bot3", "x")
        XCTAssertTrue(self.session.watchAgentPage(task: "bot1/a"))
        self.plugin.send("status", id: "st", task: "a")
        let status = try await self.must("st")
        let tasks = try XCTUnwrap(status["tasks"] as? [[String: Any]])
        XCTAssertEqual(tasks.map { $0["task"] as? String }, ["a"])
        XCTAssertNil(tasks.first?["watched"])
        XCTAssertFalse(["working", "idle", "person", "closed"].contains("watched"))
    }

    func testUnknownTaskAnswersNoBrowserAndStatusAndCloseAnswerOk() async throws {
        self.plugin.send("snapshot", id: "s1", task: "never")
        let r10 = try await self.must("s1")
        XCTAssertEqual(r10["error"] as? String, "no_browser")
        self.plugin.send("status", id: "s2", task: "never")
        let r11 = try await self.must("s2")
        XCTAssertEqual(r11["ok"] as? Bool, true)
        self.plugin.send("close", id: "s3", task: "never")
        let r12 = try await self.must("s3")
        XCTAssertEqual(r12["ok"] as? Bool, true)
        await self.until { self.session.tasks.isEmpty }
        XCTAssertTrue(self.session.tasks.isEmpty, "records go with their last command")
    }

    func testCancelOfAQueuedCommandLeavesTheOtherTasksQueue() async throws {
        let (a, _) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        self.plugin.send("wait", id: "wa", args: ["seconds": 2], task: "a")
        self.plugin.send("wait", id: "wb", args: ["seconds": 2], task: "b")
        await self.until { a.executing && b.executing }
        self.plugin.send("snapshot", id: "qa", task: "a")
        self.plugin.send("snapshot", id: "qb", task: "b")
        await self.until { a.queue.count == 1 && b.queue.count == 1 }
        self.plugin.cancelEvent("qb")
        let r13 = try await self.must("qb")
        XCTAssertEqual(r13["error"] as? String, "cancelled")
        XCTAssertEqual(a.queue.map { $0.id }, ["qa"])
        let r14 = try await self.must("qa")
        XCTAssertEqual(r14["ok"] as? Bool, true)
    }

    // MARK: Titles, keys, popups, the lock

    func testTaskTitlesAreCleanedAndKeysParse() {
        XCTAssertEqual(AgentBrowserCommand.cleanTitle("  flights\n\u{202E}to   Rome\u{0007} "), "flights to Rome")
        XCTAssertEqual(AgentBrowserCommand.cleanTitle(String(repeating: "x", count: 60))?.count, 40)
        XCTAssertNil(AgentBrowserCommand.cleanTitle(" \u{200B}\u{0001} "))
        XCTAssertEqual(AgentBrowserCommand.cleanTask("s.abc/x"), "")
        XCTAssertEqual(AgentBrowserCommand.cleanTask("s.abc:1-2_x"), "s.abc:1-2_x")
        XCTAssertEqual(AgentBrowserCommand.cleanTask("s.abc:1-2.x"), "s.abc:1-2.x")
        XCTAssertEqual(AgentBrowserCommand.cleanTask(String(repeating: "a", count: 65)), "")
        let key = try? XCTUnwrap(AgentTaskKey(id: "bot1/s.flights"))
        XCTAssertEqual(key?.bot, "bot1")
        XCTAssertEqual(key?.task, "s.flights")
        XCTAssertEqual(AgentTaskKey(id: "bot1/")?.task, "")
    }

    func testAPopupStaysInItsTaskAndClosingTheTaskClosesBoth() async throws {
        let (a, aPage) = await self.page("bot1", "a")
        let (b, bPage) = await self.page("bot1", "b")
        let popup = self.host.openPopup(over: aPage, session: self.session)
        XCTAssertTrue(a.browser === popup)
        XCTAssertTrue(b.browser === bPage, "the other task is untouched")
        XCTAssertTrue(self.session.owner(of: popup) === a)
        self.session.agentCloseBrowser(task: a)
        XCTAssertTrue(self.host.closed.contains { $0 === popup } && self.host.closed.contains { $0 === aPage })
        XCTAssertFalse(self.host.closed.contains { $0 === bPage })
        XCTAssertTrue(self.session.canOpenPopup(over: bPage))
    }

    func testAStackIsAtMostThreeDeep() async throws {
        let (_, page) = await self.page("bot1", "a")
        let first = self.host.openPopup(over: page, session: self.session)
        XCTAssertTrue(self.session.canOpenPopup(over: first))
        let second = self.host.openPopup(over: first, session: self.session)
        XCTAssertFalse(self.session.canOpenPopup(over: second), "a 4th window is refused")
    }

    func testThePageLockTakesTurns() async throws {
        let locks = AgentPageLocks()
        let page = FakePage("app")
        var order: [String] = []
        await locks.acquire(page)
        Task { @MainActor in
            await locks.acquire(page)
            order.append("second")
            locks.release(page)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(order.isEmpty, "the second waits")
        order.append("first")
        locks.release(page)
        await self.until(2.0) { order.count == 2 }
        XCTAssertEqual(order, ["first", "second"])
        XCTAssertFalse(locks.isHeld(page))
    }

    // MARK: Watching and the list

    func testSwitchingWatchedTasksPutsTheOtherBack() async throws {
        let (a, aPage) = await self.page("bot1", "a")
        let (b, bPage) = await self.page("bot1", "b")
        XCTAssertTrue(self.session.watchAgentPage(task: "bot1/a"))
        XCTAssertTrue(self.host.isWatched(aPage))
        XCTAssertEqual(self.host.overlay?.morePillText, "1 more agent task")
        XCTAssertTrue(self.session.watchAgentPage(task: "bot1/b"))
        XCTAssertTrue(self.host.isInTransit(aPage), "a goes back first")
        self.host.finishTransit(aPage)
        await self.until { self.host.isWatched(bPage) }
        XCTAssertTrue(self.host.isWatched(bPage))
        XCTAssertTrue(self.session.stage.contains(aPage.container), "a back on the stage, never reloaded")
        XCTAssertTrue(self.session.watchedTask() === b)
        XCTAssertNotNil(a.browser)
    }

    func testTheChipStacksAndTheListShowsEveryTask() async throws {
        await self.page("bot1", "a")
        let (b, _) = await self.page("bot3", "b")
        b.title = "flights"
        self.session.updatePresence()
        let overlay = try XCTUnwrap(self.host.overlay)
        XCTAssertEqual(overlay.chip.stackCount, 2)
        XCTAssertTrue(overlay.chip.accessibilityLabel?.hasPrefix("2 agent tasks:") ?? false, overlay.chip.accessibilityLabel ?? "")
        // The chip's tap with two tasks: the list.
        overlay.chip.onTap?()
        XCTAssertTrue(overlay.isListShown)
        XCTAssertTrue(overlay.listDebugText.contains("Agent · flights"), overlay.listDebugText)
        XCTAssertFalse(overlay.chipVisible, "the list replaces the chip while open")
        self.session.hideList()
        XCTAssertFalse(overlay.isListShown)
    }

    func testAttentionIsAnOrOverTasks() async throws {
        let (a, _) = await self.page("bot1", "a")
        let (b, _) = await self.page("bot1", "b")
        self.plugin.send("hand_over", id: "ha", args: ["reason": "a"], task: "a")
        self.plugin.send("hand_over", id: "hb", args: ["reason": "b"], task: "b")
        await self.until { a.attentionPending && b.attentionPending }
        self.session.stopAttention(a)
        XCTAssertTrue(self.session.orderedTasks.contains { $0.attentionPending }, "b still needs the person")
        XCTAssertTrue(self.host.overlay?.attentionShown ?? false, "the glow stays while another task needs the person")
    }
}
