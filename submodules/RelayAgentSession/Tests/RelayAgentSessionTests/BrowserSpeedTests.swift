import XCTest
import UIKit
import WebKit
@testable import RelayAgentBrowser

/// docs/relay-browser-speed.md: what the agent's step no longer does twice (the look before a read, the script check
/// before every call), and the settle wait that sleeps until the page's quiet window closes. The real executor on a
/// real WKWebView, as DrivingTapTests.
@MainActor
final class BrowserSpeedTests: XCTestCase {
    final class Host: AgentBrowserHost {
        let webView: WKWebView
        init(webView: WKWebView) { self.webView = webView }
        func agentWebView(open: Bool, url: URL?) async -> WKWebView? { self.webView }
        func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool { true }
        func agentCloseBrowser() {}
        func agentInterruption() -> String? { nil }
        func agentActivity(_ text: String) {}
        func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval { .denied }
    }

    private var window: UIWindow!
    private var webView: WKWebView!
    private var executor: AgentBrowserExecutor!
    private var host: Host!
    private var counter = 0

    override func setUp() async throws {
        self.window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        self.webView = WKWebView(frame: self.window.bounds)
        self.window.addSubview(self.webView)
        self.window.isHidden = false
        self.host = Host(webView: self.webView)
        self.executor = AgentBrowserExecutor(host: self.host)
    }

    override func tearDown() async throws {
        self.window.isHidden = true
        self.executor = nil
        self.host = nil
        self.webView = nil
        self.window = nil
    }

    private func load(_ body: String) async throws {
        let html = "<!doctype html><html><head><meta name=viewport content='width=device-width,initial-scale=1'><style>body{margin:0;font:16px -apple-system}</style></head><body>\(body)</body></html>"
        self.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/"))
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if !self.webView.isLoading, (try? await self.webView.evaluateJavaScript("document.readyState")) as? String == "complete" {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    @discardableResult
    private func run(_ action: String, _ args: [String: Any] = [:]) async -> AgentBrowserResult {
        self.counter += 1
        let command = AgentBrowserCommand(id: "s\(self.counter)", action: action, args: args.mapValues { AgentBrowserValue($0) }, botUserId: "bot1",
                                          botUsername: "bot", botDisplayName: "Bot", channelId: "ch", deadline: Date().addingTimeInterval(30),
                                          contractVersion: 2, evalAllowedSites: [])
        return await self.executor.execute(command)
    }

    /// Counts the page script's snapshots from now on, in its own content world (`forAgent` true and false apart).
    private func countSnapshots() async throws {
        // The scripts are in (a new document gets them with this call).
        _ = await AgentPage(webView: self.webView).call("settleLeft", [1])
        _ = try await self.webView.evaluateJavaScript("""
        (function () { var NS = window.__gepetto; if (NS.__counted) return true; NS.__counted = true; var base = NS.snapshot;
          window.__snaps = { agent: 0, own: 0 };
          NS.snapshot = function (o) { if (o && o.forAgent) window.__snaps.agent++; else window.__snaps.own++; return base(o); };
          return true; })()
        """, in: nil, contentWorld: AgentPage.contentWorld)
        _ = try await self.webView.evaluateJavaScript("window.__snaps = { agent: 0, own: 0 }; true", in: nil, contentWorld: AgentPage.contentWorld)
    }

    private func page(_ js: String) async throws -> Any? {
        return try await self.webView.evaluateJavaScript(js)
    }

    private func snapshots() async throws -> (agent: Int, own: Int) {
        let r = try await self.webView.evaluateJavaScript("[window.__snaps.agent, window.__snaps.own]", in: nil, contentWorld: AgentPage.contentWorld) as? [Int]
        let v = try XCTUnwrap(r)
        return (v[0], v[1])
    }

    // MARK: The look before acting

    func testAReadWalksThePageOnceAndAnActionTwice() async throws {
        try await self.load("<button onclick=\"this.textContent='Done'\">Go</button><p>Hello</p>")
        await self.run("snapshot")
        try await self.countSnapshots()

        let read = await self.run("snapshot")
        XCTAssertTrue(read.observation?.contains("Go") == true, read.observation ?? "")
        var n = try await self.snapshots()
        XCTAssertEqual(n.agent, 1)
        XCTAssertEqual(n.own, 0, "a read has no receipt, so no look before it")

        // The page changed since the agent's look (a DOM change of its own): the action looks before it, for its receipt.
        _ = try await self.webView.evaluateJavaScript("document.querySelector('p').textContent = 'Changed'; true")
        try await self.countSnapshots()
        let click = await self.run("click", ["index": 0])
        XCTAssertTrue(click.ok, click.outcome)
        n = try await self.snapshots()
        XCTAssertEqual(n.own, 1, "a page that changed is looked at before the action")
        XCTAssertEqual(n.agent, 1)

        for action in ["status", "screenshot", "extract"] {
            try await self.countSnapshots()
            let r = await self.run(action)
            XCTAssertTrue(r.ok, "\(action): \(r.outcome)")
            n = try await self.snapshots()
            XCTAssertEqual(n.own, action == "extract" ? 1 : 0, "\(action): only its own full read, no look before it")
        }
    }

    func testAnUnchangedPageIsNotWalkedAgainBeforeAnAction() async throws {
        try await self.load("<button onclick='window.n=(window.n||0)+1'>Count</button><button onclick=\"document.body.appendChild(document.createElement('hr'))\">Grow</button><p>Text</p>")
        await self.run("snapshot")
        try await self.countSnapshots()
        let click = await self.run("click", ["index": 0])
        XCTAssertTrue(click.ok, click.outcome)
        var n = try await self.snapshots()
        XCTAssertEqual(n.own, 0, "the agent's last look is the look before")
        XCTAssertEqual(n.agent, 1)
        XCTAssertTrue(click.outcome.contains("nothing visible changed"), click.outcome)
        // The click changed nothing the page counts: the next action reuses this observation too.
        try await self.countSnapshots()
        _ = await self.run("click", ["index": 0])
        n = try await self.snapshots()
        XCTAssertEqual(n.own, 0)
        let count = try await self.page("window.n") as? Int
        XCTAssertEqual(count, 2)
    }

    func testScrollingOrAnotherDocumentMeansALookBeforeTheAction() async throws {
        let rows = (0 ..< 60).map { "<p>Row \($0)</p>" }.joined()
        try await self.load("<button onclick='window.n=1'>Top</button>\(rows)")
        await self.run("snapshot")
        _ = try await self.webView.evaluateJavaScript("window.scrollTo(0, 400); true")
        try await self.countSnapshots()
        _ = await self.run("scroll", ["direction": "up"])
        var n = try await self.snapshots()
        XCTAssertEqual(n.own, 1, "the person scrolled since the agent's look")
        // A new document: the mark's document differs.
        try await self.load("<button>Other</button>")
        _ = await self.run("snapshot")
        try await self.load("<button>Third</button>")
        try await self.countSnapshots()
        _ = await self.run("click", ["index": 0])
        n = try await self.snapshots()
        XCTAssertEqual(n.own, 1, "another document is looked at before the action")
    }

    func testAClickStillReportsWhatItChanged() async throws {
        try await self.load("<button onclick=\"var b=document.createElement('button');b.textContent='New';document.body.appendChild(b)\">Add</button>")
        await self.run("snapshot")
        let click = await self.run("click", ["index": 0])
        XCTAssertTrue(click.outcome.contains("1 new element"), click.outcome)
        let again = await self.run("snapshot")
        XCTAssertFalse(again.outcome.contains("new element"), "a read has no receipt: \(again.outcome)")
    }

    func testAReadOfAStuckPageAnswersPageFrozen() async throws {
        // A read no longer looks before acting, so its observation must catch a stuck page itself.
        try await self.load("<button>Go</button>")
        await self.run("snapshot")
        _ = try? await self.webView.evaluateJavaScript("setTimeout(function () { var t = Date.now(); while (Date.now() - t < 15000) {} }, 50); true")
        try await Task.sleep(nanoseconds: 200_000_000)
        let read = await self.run("snapshot")
        XCTAssertFalse(read.ok)
        XCTAssertEqual(read.error, "page_frozen", read.outcome)
    }

    // MARK: One round trip per call

    func testACallInstallsTheScriptsInEachNewDocument() async throws {
        try await self.load("<p>One</p>")
        let page = AgentPage(webView: self.webView)
        let missing = try await self.webView.evaluateJavaScript("typeof window.__gepetto", in: nil, contentWorld: AgentPage.contentWorld) as? String
        XCTAssertEqual(missing, "undefined")
        let first = await page.call("settleLeft", [350]) as? NSNumber
        XCTAssertNotNil(first, "the call installed the scripts and ran")
        try await self.load("<p>Two</p>")
        let second = await page.call("settleLeft", [350]) as? NSNumber
        XCTAssertNotNil(second, "a new document gets them again")
        let snap = await page.observe(forAgent: true)
        XCTAssertTrue(snap.text.contains("Two"), snap.text)
    }

    // MARK: Settle

    func testSettleWaitsForTheQuietWindowAfterTheLastChange() async throws {
        // Six changes 100 ms apart: the page is quiet ~350 ms after the last one (~500 ms from now).
        try await self.load("<p id=t>0</p>")
        let page = AgentPage(webView: self.webView)
        _ = await page.call("settleLeft", [350])
        _ = try await self.webView.evaluateJavaScript("var n = 0; var t = setInterval(function () { document.getElementById('t').textContent = ++n; if (n >= 6) clearInterval(t); }, 100); true")
        let start = Date()
        let settled = await page.waitForSettle(quietMs: 350, timeout: 5.0)
        let took = Date().timeIntervalSince(start)
        XCTAssertTrue(settled)
        let text = try await self.webView.evaluateJavaScript("document.getElementById('t').textContent") as? String
        XCTAssertEqual(text, "6", "settled only after the last change")
        XCTAssertGreaterThan(took, 0.8)
        XCTAssertLessThan(took, 1.6, "no long overshoot past the quiet window")
    }

    func testAQuietPageSettlesAtTheFirstLook() async throws {
        try await self.load("<p>Still</p>")
        let page = AgentPage(webView: self.webView)
        _ = await page.call("settleLeft", [350])
        try await Task.sleep(nanoseconds: 400_000_000)
        let start = Date()
        let settled = await page.waitForSettle()
        XCTAssertTrue(settled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.35)
    }

    func testSettleLeftSaysHowLongUntilQuiet() async throws {
        try await self.load("<p id=t>0</p>")
        let page = AgentPage(webView: self.webView)
        _ = await page.call("settleLeft", [350])
        _ = try await self.webView.evaluateJavaScript("document.getElementById('t').textContent = 'x'; true")
        let leftAnswer = await page.call("settleLeft", [350]) as? NSNumber
        let left = try XCTUnwrap(leftAnswer).intValue
        XCTAssertGreaterThan(left, 200)
        XCTAssertLessThanOrEqual(left, 350)
        try await Task.sleep(nanoseconds: 400_000_000)
        let nowAnswer = await page.call("settleLeft", [350]) as? NSNumber
        let now = try XCTUnwrap(nowAnswer).intValue
        XCTAssertEqual(now, 0)
    }

    // MARK: A slow load

    /// Serves `relaytest://site/page` at once and `relaytest://site/slow.png` after `imageDelay` seconds: the page's load
    /// event waits for the picture.
    final class SlowSite: NSObject, WKURLSchemeHandler {
        var imageDelay: TimeInterval = 8.0
        /// The page's own HTML after this long (by last path component), so the page before stays in place meanwhile.
        var htmlDelay: [String: TimeInterval] = [:]
        private var stopped = Set<ObjectIdentifier>()

        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            let url = task.request.url!
            if url.path.hasSuffix(".png") {
                let id = ObjectIdentifier(task)
                DispatchQueue.main.asyncAfter(deadline: .now() + self.imageDelay) {
                    guard !self.stopped.contains(id) else { return }
                    // A 1×1 transparent PNG.
                    let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
                    task.didReceive(URLResponse(url: url, mimeType: "image/png", expectedContentLength: png.count, textEncodingName: nil))
                    task.didReceive(png)
                    task.didFinish()
                }
                return
            }
            let html = "<!doctype html><html><head><meta name=viewport content='width=device-width'></head><body><button>Buy</button><p>\(url.lastPathComponent)</p><img src='slow.png'></body></html>"
            let data = Data(html.utf8)
            let id = ObjectIdentifier(task)
            DispatchQueue.main.asyncAfter(deadline: .now() + (self.htmlDelay[url.lastPathComponent] ?? 0)) {
                guard !self.stopped.contains(id) else { return }
                task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
                task.didReceive(data)
                task.didFinish()
            }
        }

        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
            self.stopped.insert(ObjectIdentifier(task))
        }
    }

    private func slowSiteWebView(_ site: SlowSite) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(site, forURLScheme: "relaytest")
        let webView = WKWebView(frame: self.window.bounds, configuration: configuration)
        self.window.addSubview(webView)
        return webView
    }

    func testASlowLoadEndsOnceItsPageIsParsedAndQuiet() async throws {
        let site = SlowSite()
        let webView = self.slowSiteWebView(site)
        AgentPage.slowLoadAfter = 1.0
        defer { AgentPage.slowLoadAfter = 3.0 }
        let page = AgentPage(webView: webView)
        let start = Date()
        await page.load(URL(string: "relaytest://site/first")!)
        let took = Date().timeIntervalSince(start)
        XCTAssertTrue(webView.isLoading, "the picture is still loading")
        XCTAssertLessThan(took, 5.0, "did not wait for the load event (8 s)")
        XCTAssertGreaterThan(took, 1.0)
        let snap = await page.observe(forAgent: true)
        XCTAssertTrue(snap.text.contains("first"), snap.text)
        webView.stopLoading()
        webView.removeFromSuperview()
    }

    func testAFastLoadStillWaitsForItsLoadEvent() async throws {
        let site = SlowSite()
        site.imageDelay = 0.6
        let webView = self.slowSiteWebView(site)
        AgentPage.slowLoadAfter = 1.0
        defer { AgentPage.slowLoadAfter = 3.0 }
        let page = AgentPage(webView: webView)
        await page.load(URL(string: "relaytest://site/fast")!)
        XCTAssertFalse(webView.isLoading, "a load shorter than slowLoadAfter ends with its load event")
        webView.removeFromSuperview()
    }

    func testTheNextPageOfASlowSiteIsReadNotTheOneBeingLeft() async throws {
        // The second load: the first page stays parsed and quiet while the second is fetched, and must not end the wait.
        let site = SlowSite()
        site.imageDelay = 0.3
        let webView = self.slowSiteWebView(site)
        let page = AgentPage(webView: webView)
        await page.load(URL(string: "relaytest://site/one")!)
        XCTAssertFalse(webView.isLoading)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        // The next page's HTML comes 2 s late: the page being left stays parsed and quiet past slowLoadAfter meanwhile.
        site.imageDelay = 8.0
        site.htmlDelay["two"] = 2.0
        AgentPage.slowLoadAfter = 0.2
        defer { AgentPage.slowLoadAfter = 3.0 }
        let start = Date()
        await page.load(URL(string: "relaytest://site/two")!)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 2.0, "did not end on the page being left")
        let snap = await page.observe(forAgent: true)
        XCTAssertTrue(snap.text.contains("two"), "the new page, not the one left: \(snap.text)")
        webView.stopLoading()
        webView.removeFromSuperview()
    }
}
