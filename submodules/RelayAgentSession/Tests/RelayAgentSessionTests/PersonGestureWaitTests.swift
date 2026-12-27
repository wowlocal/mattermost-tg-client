import XCTest
import UIKit
import WebKit
@testable import RelayAgentBrowser
@testable import RelayAgentSession

/// rc-3 BROW-073: while the person's finger is on the browser (a drag of the sheet, a scroll of their own), the agent's
/// page-moving commands wait for it to lift; reads do not wait. The real executor on a real WKWebView.
@MainActor
final class PersonGestureWaitTests: XCTestCase {
    final class Host: AgentBrowserHost {
        let webView: WKWebView
        /// The person's finger: down until `lift()`.
        var touching = false
        var waits: [String] = []
        var scrollYWhileTouching: [Double] = []
        init(webView: WKWebView) { self.webView = webView }
        func agentWebView(open: Bool, url: URL?) async -> WKWebView? { self.webView }
        func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool { true }
        func agentCloseBrowser() {}
        /// Set by a test: the person stopped the agent (or closed the page) meanwhile.
        var interruption: String?
        func agentInterruption() -> String? { self.interruption }
        func agentActivity(_ text: String) {}
        func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval { .denied }
        func agentWaitForPersonGesture() async -> Bool {
            self.waits.append("wait")
            var waited = false
            while self.touching {
                waited = true
                if let y = try? await self.webView.evaluateJavaScript("window.scrollY") as? Double {
                    self.scrollYWhileTouching.append(y)
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return waited
        }
        /// The parked page's wake (PERF-002's guard): recorded, so the order with the finger's wait shows.
        var parked = false
        func agentWakeParkedPage() async -> Bool {
            self.waits.append("wake")
            let was = self.parked
            self.parked = false
            return was
        }
    }

    private var window: UIWindow!
    private var webView: WKWebView!
    private var host: Host!
    private var executor: AgentBrowserExecutor!
    private var counter = 0

    override func setUp() async throws {
        self.window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        self.webView = WKWebView(frame: self.window.bounds)
        self.window.addSubview(self.webView)
        self.window.isHidden = false
        self.host = Host(webView: self.webView)
        self.executor = AgentBrowserExecutor(host: self.host)
        let rows = (1 ... 80).map { "<p style='height:60px'>Row \($0)</p>" }.joined()
        self.webView.loadHTMLString("<!doctype html><html><head><meta name=viewport content='width=device-width,initial-scale=1'></head><body>\(rows)</body></html>", baseURL: URL(string: "https://example.com/"))
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if !self.webView.isLoading, (try? await self.webView.evaluateJavaScript("document.readyState")) as? String == "complete" {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    override func tearDown() async throws {
        self.window.isHidden = true
        self.executor = nil
        self.host = nil
        self.webView = nil
        self.window = nil
    }

    private func command(_ action: String, _ args: [String: Any] = [:]) -> AgentBrowserCommand {
        self.counter += 1
        return AgentBrowserCommand(id: "g\(self.counter)", action: action, args: args.mapValues { AgentBrowserValue($0) }, botUserId: "bot1",
                                   botUsername: "bot", botDisplayName: "Bot", channelId: "ch", deadline: Date().addingTimeInterval(30),
                                   contractVersion: 2, evalAllowedSites: [])
    }

    /// The agent's scroll comes while the finger is down: the page does not move until it lifts, then it scrolls.
    func testScrollWaitsForTheFinger() async throws {
        self.host.touching = true
        let command = self.command("scroll", ["direction": "down"])
        let executor = self.executor!
        let run = Task { @MainActor in await executor.execute(command) }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(self.host.waits, ["wait"], "the scroll asked for the person's gesture first")
        XCTAssertFalse(self.host.scrollYWhileTouching.isEmpty)
        XCTAssertTrue(self.host.scrollYWhileTouching.allSatisfy { $0 == 0.0 }, "the page did not move under the finger: \(self.host.scrollYWhileTouching)")
        self.host.touching = false
        let result = await run.value
        XCTAssertTrue(result.ok, result.outcome)
        let y = try await self.webView.evaluateJavaScript("window.scrollY") as? Double ?? 0.0
        XCTAssertGreaterThan(y, 0.0, "the page scrolled once the finger lifted")
    }

    /// Reads never wait for the finger.
    func testReadsDoNotWait() async throws {
        self.host.touching = true
        for action in ["snapshot", "status", "extract"] {
            _ = await self.executor.execute(self.command(action))
        }
        XCTAssertFalse(self.host.waits.contains("wait"), "reads do not wait for the person's gesture")
        self.host.touching = false
    }

    /// The session's wait: it ends when the finger lifts, when the agent is stopped, at its limit, and never starts
    /// without a finger.
    func testSessionWaitEnds() async {
        var polls = 0
        let none = await AgentBrowserSession.waitWhilePersonTouches(limit: 5.0, touching: { false }, stop: { false })
        XCTAssertEqual(none, 0.0, "no finger: no wait")

        let lifted = await AgentBrowserSession.waitWhilePersonTouches(limit: 5.0, touching: {
            polls += 1
            return polls < 4
        }, stop: { false })
        XCTAssertGreaterThan(lifted, 0.0)
        XCTAssertLessThan(lifted, 1.0, "the wait ends once the finger lifts")

        var stopPolls = 0
        let stopped = await AgentBrowserSession.waitWhilePersonTouches(limit: 5.0, touching: { true }, stop: {
            stopPolls += 1
            return stopPolls > 3
        })
        XCTAssertLessThan(stopped, 1.0, "the person's stop ends the wait")

        let capped = await AgentBrowserSession.waitWhilePersonTouches(limit: 0.3, touching: { true }, stop: { false })
        XCTAssertGreaterThanOrEqual(capped, 0.3)
        XCTAssertLessThan(capped, 1.0, "a finger left resting never stalls the agent past the limit")

        let cancelled = Task { @MainActor in
            await AgentBrowserSession.waitWhilePersonTouches(limit: 5.0, touching: { true }, stop: { false })
        }
        cancelled.cancel()
        let waitedCancelled = await cancelled.value
        XCTAssertLessThan(waitedCancelled, 1.0, "a cancelled task does not spin for the whole limit")
    }

    /// The finger's wait first, then the parked page's wake, then the action (the two guards compose).
    func testTheFingerWaitComesBeforeTheWake() async throws {
        self.host.touching = true
        self.host.parked = true
        let command = self.command("scroll", ["direction": "down"])
        let executor = self.executor!
        let run = Task { @MainActor in await executor.execute(command) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(self.host.waits, ["wait"], "no wake while the finger is down")
        self.host.touching = false
        let result = await run.value
        XCTAssertTrue(result.ok, result.outcome)
        XCTAssertEqual(self.host.waits, ["wait", "wake"])
    }

    /// A Stop (or a close) during the finger's wait: the command does nothing on the page.
    func testAStopDuringTheWaitIsNotSwallowed() async throws {
        self.host.touching = true
        let command = self.command("scroll", ["direction": "down"])
        let executor = self.executor!
        let run = Task { @MainActor in await executor.execute(command) }
        try await Task.sleep(nanoseconds: 300_000_000)
        self.host.interruption = "the person stopped you"
        self.host.touching = false
        let result = await run.value
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error, "stopped", result.outcome)
        let y = try await self.webView.evaluateJavaScript("window.scrollY") as? Double ?? -1.0
        XCTAssertEqual(y, 0.0, "the page did not move after the Stop")
    }

    /// A Stop during the parked page's wake: nothing is done either.
    func testAStopDuringTheWakeIsNotSwallowed() async throws {
        self.host.parked = true
        self.host.interruption = "the page was closed"
        let result = await self.executor.execute(self.command("snapshot"))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error, "stopped", result.outcome)
    }

    func testPageMovingActionsWait() {
        for action in ["scroll", "scroll_to", "click", "tap_at", "type", "open", "navigate", "back", "reload", "press"] {
            XCTAssertTrue(AgentBrowserExecutor.actionsAfterPersonGesture.contains(action), action)
        }
        for action in ["snapshot", "status", "screenshot", "extract", "wait", "hand_over", "close", "console"] {
            XCTAssertFalse(AgentBrowserExecutor.actionsAfterPersonGesture.contains(action), action)
        }
    }
}
