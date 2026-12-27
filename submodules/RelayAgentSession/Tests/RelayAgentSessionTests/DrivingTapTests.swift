import XCTest
import UIKit
import WebKit
@testable import RelayAgentBrowser

/// tap_at and the snapshot after the independent review of docs/relay-agent-driving.md: the real executor on a real
/// WKWebView (in a window, so screenshots work), commands as the session runs them.
@MainActor
final class DrivingTapTests: XCTestCase {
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
    }

    override func tearDown() async throws {
        AgentBrowserExecutor.screenshotMaxAge = 60.0
        self.window.isHidden = true
        self.executor = nil
        self.host = nil
        self.webView = nil
        self.window = nil
    }

    // MARK: Helpers

    private func load(_ body: String, head: String = "") async throws {
        let html = "<!doctype html><html><head><meta name=viewport content='width=device-width,initial-scale=1'><style>body{margin:0;font:16px -apple-system}</style>\(head)</head><body>\(body)</body></html>"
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
        let command = AgentBrowserCommand(id: "c\(self.counter)", action: action, args: args.mapValues { AgentBrowserValue($0) }, botUserId: "bot1",
                                          botUsername: "bot", botDisplayName: "Bot", channelId: "ch", deadline: Date().addingTimeInterval(30),
                                          contractVersion: 2, evalAllowedSites: [])
        return await self.executor.execute(command)
    }

    /// The centre of the element `selector` in client CSS pixels (= screenshot pixels: no zoom, scale 1 image).
    private func centre(_ selector: String) async throws -> CGPoint {
        let r = try await self.webView.evaluateJavaScript("(function(){var b=document.querySelector(\(self.quoted(selector))).getBoundingClientRect();return [b.left+b.width/2,b.top+b.height/2];})()") as? [Double]
        let p = try XCTUnwrap(r)
        return CGPoint(x: p[0], y: p[1])
    }

    private func page(_ js: String) async throws -> Any? {
        return try await self.webView.evaluateJavaScript(js)
    }

    private func quoted(_ s: String) -> String {
        return String(data: try! JSONSerialization.data(withJSONObject: [s]), encoding: .utf8)!.dropFirst().dropLast().description
    }

    private func index(in outcome: String, after marker: String) -> Int? {
        guard let range = outcome.range(of: marker) else { return nil }
        let digits = outcome[range.upperBound...].prefix { $0.isNumber }
        return Int(digits)
    }

    // MARK: Item 1, 8: the index reported is the next observation's

    func testTapAtReportsTheFieldsIndexInTheObservationAfterTheTap() async throws {
        // Focusing the field puts three buttons above it: every index after them moves by three.
        try await self.load("""
        <div id=top></div><button>One</button><div style='height:40px'></div>
        <input id=f placeholder='Your name' style='width:200px;height:40px'>
        <script>
        var done = false;
        document.getElementById('f').addEventListener('focus', function () {
          if (done) return; done = true;
          var top = document.getElementById('top');
          ['A', 'B', 'C'].forEach(function (t) { var b = document.createElement('button'); b.textContent = 'New ' + t; top.appendChild(b); });
        });
        </script>
        """)
        await self.run("snapshot")
        let shot = await self.run("screenshot")
        XCTAssertTrue(shot.ok)
        let p = try await self.centre("#f")
        let tap = await self.run("tap_at", ["x": p.x, "y": p.y])
        XCTAssertTrue(tap.ok, tap.outcome)
        let index = try XCTUnwrap(self.index(in: tap.outcome, after: "client_browser_type with index "), tap.outcome)
        XCTAssertTrue(tap.observation?.contains("[\(index)]<input") == true, "the observation lists the field at [\(index)]: \(tap.observation ?? "")")
        let typed = await self.run("type", ["index": index, "text": "Ada"])
        XCTAssertTrue(typed.ok, typed.outcome)
        let value = try await self.page("document.getElementById('f').value") as? String
        XCTAssertEqual(value, "Ada")
    }

    func testUseSelectNamesTheDropdownsIndexInTheFailureAndKeepsItListed() async throws {
        try await self.load("""
        <button>Before</button>
        <select id=s style='width:200px;height:40px'><option>Small</option><option>Large</option></select>
        """)
        await self.run("snapshot")
        await self.run("screenshot")
        let p = try await self.centre("#s")
        let tap = await self.run("tap_at", ["x": p.x, "y": p.y])
        XCTAssertEqual(tap.error, "use_select")
        let index = try XCTUnwrap(self.index(in: tap.outcome, after: "and index ["), tap.outcome)
        XCTAssertTrue(tap.observation?.contains("[\(index)]<select") == true, tap.observation ?? "")
        let chosen = await self.run("select", ["index": index, "value": "Large"])
        XCTAssertTrue(chosen.ok, chosen.outcome)
    }

    func testAFieldTheSnapshotDoesNotListIsKeptListedAfterTheTap() async throws {
        // Sixty buttons first: the field would be past what the observation shows.
        let buttons = (0 ..< 70).map { "<button style='display:block;height:8px;font-size:6px'>b\($0)</button>" }.joined()
        try await self.load("\(buttons)<div contenteditable id=ed style='width:200px;height:30px;border:1px solid'></div>")
        await self.run("snapshot")
        await self.run("screenshot")
        let p = try await self.centre("#ed")
        let tap = await self.run("tap_at", ["x": p.x, "y": p.y])
        XCTAssertTrue(tap.ok, tap.outcome)
        let index = try XCTUnwrap(self.index(in: tap.outcome, after: "client_browser_type with index "), tap.outcome)
        XCTAssertTrue(tap.observation?.contains("[\(index)]<") == true, "listed although past the first 60: \(tap.observation ?? "")")
    }

    // MARK: Items 3, 9: staleness

    func testEvalMakesTheScreenshotStale() async throws {
        try await self.load("<button onclick='window.n=(window.n||0)+1' style='width:100px;height:40px'>Go</button>")
        await self.run("snapshot")
        await self.run("screenshot")
        XCTAssertNotNil(self.executor.lastScreenshot)
        _ = await self.run("eval", [:])
        XCTAssertNil(self.executor.lastScreenshot)
        let tap = await self.run("tap_at", ["x": 50, "y": 20])
        XCTAssertEqual(tap.error, "no_screenshot")
    }

    func testAnActionTheExecutorDidNotSeeMakesTheScreenshotStaleInTheTapCall() async throws {
        try await self.load("<button id=b onclick='window.n=(window.n||0)+1' style='width:100px;height:40px'>Go</button>")
        await self.run("snapshot")
        await self.run("screenshot")
        // Another caller of the page script acts on the page (the page counts it): the screenshot no longer holds.
        _ = await AgentPage(webView: self.webView).click(0)
        let p = try await self.centre("#b")
        let tap = await self.run("tap_at", ["x": p.x, "y": p.y])
        XCTAssertEqual(tap.error, "stale_screenshot", tap.outcome)
        let n = try await self.page("window.n") as? Int
        XCTAssertEqual(n, 1, "only the click ran")
    }

    func testAnOldScreenshotIsStale() async throws {
        try await self.load("<button id=b style='width:100px;height:40px'>Go</button>")
        await self.run("screenshot")
        AgentBrowserExecutor.screenshotMaxAge = 0
        try await Task.sleep(nanoseconds: 20_000_000)
        let tap = await self.run("tap_at", ["x": 20, "y": 20])
        XCTAssertEqual(tap.error, "stale_screenshot")
    }

    func testForgetPageDropsTheScreenshot() async throws {
        try await self.load("<button>Go</button>")
        await self.run("screenshot")
        XCTAssertNotNil(self.executor.lastScreenshot)
        self.executor.forgetPage()
        XCTAssertNil(self.executor.lastScreenshot)
    }

    // MARK: Item 4: one mapping for marks and taps

    func testTapAtMapsWithTheScreenshotsOwnScales() async throws {
        // A screenshot whose image is half as tall as the page (a different y scale than x): the point is mapped back
        // with the scales recorded at capture, not the web view's size.
        try await self.load("""
        <div style='height:300px'></div>
        <button id=b onclick='window.hit=1' style='width:120px;height:60px'>Target</button>
        <button id=o onclick='window.other=1' style='width:120px;height:60px;margin-top:4px'>Other</button>
        """)
        let page = AgentPage(webView: self.webView)
        _ = await page.observe(forAgent: true)
        let current = await page.viewState()
        let state = try XCTUnwrap(current)
        let shot = AgentPage.ScreenshotBinding(width: 390, height: 422, origin: .zero, scaleX: 1.0, scaleY: 0.5, state: state)
        let p = try await self.centre("#b")
        let r = await page.tapAt(x: Double(p.x), y: Double(p.y) * 0.5, shot: shot)
        XCTAssertTrue(r.ok, r.error ?? "")
        let hit = try await self.page("window.hit") as? Int
        XCTAssertEqual(hit, 1)
        let other = try await self.page("window.other === undefined")
        XCTAssertEqual(other as? Bool, true)
    }

    // MARK: Item 7: snapping

    func testAPointOnSomethingDrawnIsNotMovedOntoAControlNearby() async throws {
        try await self.load("""
        <div style='display:flex;gap:6px;padding:20px'>
          <div id=pic style='width:40px;height:40px;background:#c33'></div>
          <button id=b onclick='window.n=1' style='width:80px;height:40px'>Open</button>
        </div>
        """)
        await self.run("snapshot")
        await self.run("screenshot")
        let pic = try await self.centre("#pic")
        // The picture's right edge, within 12 px of the button.
        let tap = await self.run("tap_at", ["x": pic.x + 17, "y": pic.y])
        XCTAssertFalse(tap.outcome.contains("moved"), tap.outcome)
        let n = try await self.page("window.n === undefined")
        XCTAssertEqual(n as? Bool, true, "the button was not tapped")
    }

    func testAPointIsNeverMovedOntoADeleteButton() async throws {
        try await self.load("""
        <div style='padding:30px'><button id=d onclick='window.deleted=1' style='width:90px;height:40px'>Delete</button></div>
        """)
        await self.run("snapshot")
        await self.run("screenshot")
        let d = try await self.centre("#d")
        // 8 px left of the button, on the bare padding.
        let tap = await self.run("tap_at", ["x": d.x - 45 - 8, "y": d.y])
        XCTAssertFalse(tap.outcome.contains("moved"), tap.outcome)
        let deleted = try await self.page("window.deleted === undefined")
        XCTAssertEqual(deleted as? Bool, true, "Delete was not tapped")
    }

    func testABarePointOnALandmarkRootIsNothingThereWithTheNearestListed() async throws {
        try await self.load("""
        <main role=main tabindex=-1 style='display:block;min-height:844px'>
          <button id=b style='width:90px;height:40px;margin:20px'>Save</button>
        </main>
        """)
        await self.run("snapshot")
        await self.run("screenshot")
        let tap = await self.run("tap_at", ["x": 200, "y": 600])
        XCTAssertEqual(tap.error, "nothing_there", tap.outcome)
        let index = try XCTUnwrap(self.index(in: tap.outcome, after: "nearest listed: ["), tap.outcome)
        XCTAssertTrue(tap.observation?.contains("[\(index)]<button>Save") == true, tap.observation ?? "")
    }

    // MARK: Re-check: disabled insides, brake icons and words, drawn pages, the listed control reported

    func testTapAtInsideADisabledButtonIsRefused() async throws {
        try await self.load("""
        <div style='padding:30px'><button disabled id=b onclick='window.n=1' style='width:160px;height:50px;display:flex;align-items:center;gap:8px'>
          <svg id=ic width=24 height=24><rect width=24 height=24 fill=#333></rect></svg><span id=sp>Next</span></button></div>
        <script>document.getElementById('b').addEventListener('click', function () { window.n = 1; }, true);</script>
        """)
        await self.run("snapshot")
        for selector in ["#ic", "#sp"] {
            await self.run("screenshot")
            let p = try await self.centre(selector)
            let tap = await self.run("tap_at", ["x": p.x, "y": p.y])
            XCTAssertEqual(tap.error, "disabled", "\(selector): \(tap.outcome)")
        }
        let n = try await self.page("window.n === undefined") as? Bool
        XCTAssertEqual(n, true, "the disabled button got nothing")
    }

    func testSnappingNeverLandsOnAnUnlabelledTrashIconOrARussianDelete() async throws {
        try await self.load("""
        <svg style='display:none'><symbol id=icon-trash viewBox='0 0 24 24'><rect width=24 height=24></rect></symbol></svg>
        <div style='padding:30px'><button id=t onclick='window.trash=1' style='width:40px;height:40px'><svg width=20 height=20><use href='#icon-trash'></use></svg></button></div>
        <div style='padding:30px'><button id=r onclick='window.ru=1' style='width:110px;height:40px'>Удалить</button></div>
        """)
        await self.run("snapshot")
        for selector in ["#t", "#r"] {
            await self.run("screenshot")
            let rect = try await self.page("(function(){var b=document.querySelector('\(selector)').getBoundingClientRect();return [b.left, b.top + b.height/2];})()") as? [Double]
            let r = try XCTUnwrap(rect)
            // 8 px left of the control, on the bare padding.
            let tap = await self.run("tap_at", ["x": r[0] - 8, "y": r[1]])
            XCTAssertFalse(tap.outcome.contains("moved"), "\(selector): \(tap.outcome)")
        }
        let untouched = try await self.page("window.trash === undefined && window.ru === undefined") as? Bool
        XCTAssertEqual(untouched, true)
    }

    func testAPageSizedCanvasIsTappedNotNothingThere() async throws {
        try await self.load("""
        <canvas id=c width=390 height=844 style='display:block;width:390px;height:844px;background:#eef'></canvas>
        <script>document.getElementById('c').addEventListener('click', function (e) { window.at = [e.clientX, e.clientY]; });</script>
        """)
        await self.run("snapshot")
        await self.run("screenshot")
        let tap = await self.run("tap_at", ["x": 200, "y": 400])
        XCTAssertTrue(tap.ok, tap.outcome)
        XCTAssertTrue(tap.outcome.contains("canvas"), tap.outcome)
        let at = try await self.page("window.at") as? [Double]
        XCTAssertEqual(at?.map { Int($0.rounded()) }, [200, 400])
    }

    func testATapInsideAListedControlReportsTheControl() async throws {
        try await self.load("""
        <div style='padding:30px'><button id=s onclick='window.saved=1' style='width:140px;height:44px'><span id=in>Save draft</span></button></div>
        """)
        await self.run("snapshot")
        await self.run("screenshot")
        let p = try await self.centre("#in")
        let tap = await self.run("tap_at", ["x": p.x, "y": p.y])
        XCTAssertTrue(tap.ok, tap.outcome)
        XCTAssertTrue(tap.outcome.hasPrefix("tapped <button> “Save draft”"), tap.outcome)
        let index = try XCTUnwrap(self.index(in: tap.outcome, after: "= ["), tap.outcome)
        XCTAssertTrue(tap.observation?.contains("[\(index)]<button>Save draft") == true, tap.observation ?? "")
        let saved = try await self.page("window.saved") as? Int
        XCTAssertEqual(saved, 1)
    }

    // MARK: Item 6: the icon budget counts listed icons only

    func testCoveredIconsDoNotUseUpTheIconBudget() async throws {
        func region(_ i: Int, _ title: String) -> String {
            return "<div onclick='' style='cursor:pointer;display:flex;align-items:center;gap:8px;padding:4px;height:32px'><span>Row \(i) heading</span><span title='\(title)' style='display:inline-block;width:24px;height:24px'><svg width=24 height=24><rect width=24 height=24 fill=#888></rect></svg></span></div>"
        }
        let covered = (0 ..< 14).map { region($0, "covered \($0)") }.joined()
        let shown = (0 ..< 2).map { region(20 + $0, "Shown add \($0)") }.joined()
        try await self.load("""
        <div style='position:relative'>\(covered)<div style='position:absolute;inset:0;background:#fff;z-index:5'></div></div>
        \(shown)
        """)
        let result = await self.run("snapshot")
        let observation = result.observation ?? ""
        XCTAssertTrue(observation.contains("Shown add 0") && observation.contains("Shown add 1"), observation)
        XCTAssertFalse(observation.contains("covered 0"), observation)
    }

    // MARK: Item 10: the snapshot's time budget

    func testPastItsTimeBudgetTheSnapshotDegradesAndStillLists() async throws {
        let cells = (0 ..< 400).map { "<div style='cursor:pointer;padding:2px'><span>cell \($0)</span> <i style='display:inline-block;width:20px;height:20px'></i></div>" }.joined()
        try await self.load(cells)
        let page = AgentPage(webView: self.webView)
        let answer = await page.call("snapshot", [["viewportOnly": true, "maxElements": 80, "includeText": true, "budgetMs": 1]])
        let raw = try XCTUnwrap(answer as? [String: Any])
        XCTAssertEqual(raw["degraded"] as? Bool, true)
        XCTAssertFalse((raw["elements"] as? [Any] ?? []).isEmpty)
    }

    func testAPointerEverywherePageSnapshotsWellWithinTheWatchdog() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../tools/relay-agent-driving-eval/fixtures/pointer-everywhere.html").standardized
        let html = try String(contentsOf: url, encoding: .utf8)
        self.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/"))
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            let ready = (try? await self.webView.evaluateJavaScript("document.readyState")) as? String
            if !self.webView.isLoading, ready == "complete" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let started = Date()
        let result = await self.run("snapshot")
        let seconds = Date().timeIntervalSince(started)
        XCTAssertTrue(result.ok, result.outcome)
        XCTAssertNotEqual(result.error, "page_frozen")
        XCTAssertLessThan(seconds, 5.0, "the snapshot took \(seconds) s")
        // For the record (docs/relay-agent-driving.md): the page script's own time with and without the budget.
        let page = AgentPage(webView: self.webView)
        for budget in [1500, 1_000_000] {
            let t0 = Date()
            let raw = await page.call("snapshot", [["viewportOnly": true, "maxElements": 80, "includeText": true, "budgetMs": budget]]) as? [String: Any]
            print("pointer-everywhere: budget \(budget) ms: \(String(format: "%.2f", Date().timeIntervalSince(t0))) s, degraded \(raw?["degraded"] as? Bool ?? false), \((raw?["elements"] as? [Any])?.count ?? -1) elements")
        }
    }

    // MARK: Nits

    func testClickTapsAnAriaDisabledControlButNotADisabledOne() async throws {
        try await self.load("""
        <button aria-disabled=true onclick='window.a=1'>Continue</button>
        <button disabled onclick='window.b=1'>Next</button>
        """)
        let snap = await self.run("snapshot")
        let obs = snap.observation ?? ""
        func line(_ name: String) -> Int? {
            return obs.components(separatedBy: "\n").first(where: { $0.contains(">\(name)<") }).flatMap { self.index(in: $0, after: "[") }
        }
        let explain = try XCTUnwrap(line("Continue"), obs)
        let first = await self.run("click", ["index": explain])
        XCTAssertTrue(first.ok, first.outcome)
        let a = try await self.page("window.a") as? Int
        XCTAssertEqual(a, 1)
        guard let next = line("Next") else {
            return XCTFail("Next not listed: \(obs)")
        }
        let second = await self.run("click", ["index": next])
        XCTAssertFalse(second.ok)
        let b = try await self.page("window.b === undefined") as? Bool
        XCTAssertEqual(b, true)
    }

    func testAFailedScreenshotBindsNothing() async throws {
        try await self.load("<button>Go</button>")
        await self.run("screenshot")
        XCTAssertNotNil(self.executor.lastScreenshot)
        // No size, no picture.
        self.webView.frame = .zero
        let shot = await self.run("screenshot")
        XCTAssertFalse(shot.ok)
        XCTAssertNil(self.executor.lastScreenshot)
    }
}
