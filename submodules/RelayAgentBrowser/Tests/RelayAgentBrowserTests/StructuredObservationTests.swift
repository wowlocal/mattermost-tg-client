import Foundation
import WebKit
import XCTest
@testable import RelayAgentBrowser

final class StructuredObservationTests: XCTestCase {
    func testScreenshotDeliveryMatchesTheWireFormat() async throws {
        var result = AgentBrowserResult(ok: true, outcome: "viewport")
        result.extra = ["task": "fixture-tab", "flag": true]
        result.imageJPEG = Data(repeating: 173, count: 300_000)
        result.imageMIME = "image/png"
        let delivered = await result.deliveryBody()
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: delivered) as? NSDictionary)
        let sync = try XCTUnwrap(JSONSerialization.jsonObject(with: result.json()) as? NSDictionary)
        XCTAssertEqual(encoded, sync)
    }

    func testFieldsAndLimits() throws {
        let input: [[String: Any]] = [
            ["index": 0, "ref": "old", "kind": "input", "inputType": "password", "value": "fixture-value",
             "context": ["title": "not for output", "text": "not for output"]],
            ["index": 1, "ref": "new", "kind": "checkbox", "text": "Gift", "checked": false],
            ["index": 2, "ref": "link", "kind": "link", "href": "https://shop.example/tea", "text": "Tea"],
            ["index": 3, "ref": "card", "kind": "button", "text": "В корзину",
             "context": ["title": "Чай", "text": "Чай 90 ₽", "unexpected": "omit me"]]
        ]
        let snap = try XCTUnwrap(PageSnapshot.from(json: [
            "url": "https://shop.example/", "elements": input, "readyState": "interactive",
            "text": String(repeating: "a", count: 1600)
        ]))
        let page = snap.modelData(full: false, previousRefs: ["old"], sideways: "row")
        let rows = try XCTUnwrap(page["elements"] as? [[String: Any]])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(page))
        XCTAssertEqual((page["visible_text"] as? String)?.count, 1500)
        XCTAssertEqual(page["sideways"] as? String, "row")
        XCTAssertEqual(page["loading"] as? Bool, true)
        XCTAssertEqual(rows[0]["secret"] as? Bool, true)
        XCTAssertEqual(rows[0]["filled"] as? Bool, true)
        XCTAssertNil(rows[0]["new"])
        XCTAssertNil(rows[0]["context"])
        XCTAssertNil(rows[0]["value"])
        XCTAssertEqual(rows[1]["new"] as? Bool, true)
        XCTAssertEqual(rows[1]["checked"] as? Bool, false)
        XCTAssertEqual(rows[2]["href"] as? String, "/tea")
        XCTAssertEqual(rows[3]["context"] as? [String: String], ["title": "Чай", "text": "Чай 90 ₽"])
        let many = PageSnapshot(url: "", title: "", elements: Array(repeating: snap.elements[1], count: 100))
        let short = many.modelData(full: false, previousRefs: nil, sideways: nil)
        XCTAssertEqual((short["elements"] as? [[String: Any]])?.count, 60)
        XCTAssertEqual(short["more_elements"] as? Bool, true)
        let full = many.modelData(full: true, previousRefs: nil, sideways: nil)
        XCTAssertEqual((full["elements"] as? [[String: Any]])?.count, 100)
        XCTAssertEqual(full["more_elements"] as? Bool, false)
    }

    @MainActor
    private final class Host: NSObject, AgentBrowserHost, WKNavigationDelegate {
        let web: WKWebView
        let loaded: XCTestExpectation
        var stopOnStep = false
        var stopped = false
        var navigationStarted = false
        var duplicateLoads = 0

        init(loaded: XCTestExpectation) {
            self.loaded = loaded
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            self.web = WKWebView(frame: CGRect(x: 0, y: 0, width: 420, height: 860), configuration: config)
            super.init()
            self.web.navigationDelegate = self
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            self.loaded.fulfill()
        }
        func agentWebView(open: Bool, url: URL?) async -> WKWebView? { self.web }
        func agentPageTarget(open: Bool, url: URL?) async -> AgentBrowserTarget? {
            return (self.web, self.navigationStarted)
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.request.url?.path == "/once" {
                self.duplicateLoads += 1
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
        func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool { false }
        func agentCloseBrowser() {}
        func agentInterruption() -> String? { self.stopped ? "the person stopped you" : nil }
        func agentActivity(_ text: String) {
            if self.stopOnStep && !text.isEmpty { self.stopped = true }
        }
        func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval { .denied }
    }

    @MainActor
    func testFastRedirectDoesNotRepeatTheOriginalNavigation() async {
        let host = Host(loaded: self.expectation(description: "redirect already finished"))
        let executor = AgentBrowserExecutor(host: host)
        host.web.loadHTMLString("<title>Accepted</title>", baseURL: URL(string: "https://shop.example/accepted"))
        await self.fulfillment(of: [host.loaded], timeout: 10)
        host.navigationStarted = true
        for action in ["open", "navigate"] {
            let command = AgentBrowserCommand(id: UUID().uuidString, action: action,
                args: ["url": .string("https://shop.example/once")], botUserId: "test", botUsername: "test",
                botDisplayName: "Test", channelId: "demo", deadline: Date().addingTimeInterval(30),
                contractVersion: 2, evalAllowedSites: [])
            let result = await executor.execute(command)
            XCTAssertTrue(result.ok)
            XCTAssertEqual(host.web.url?.path, "/accepted")
            XCTAssertEqual(host.duplicateLoads, 0)
        }
    }

    @MainActor
    func testCartContextSurvivesOnlyAnUnchangedVisibleProduct() async throws {
        let host = Host(loaded: self.expectation(description: "fixture loaded"))
        let executor = AgentBrowserExecutor(host: host)
        host.web.loadHTMLString("""
            <!doctype html><meta name="viewport" content="width=device-width">
            <style>button { width:160px;height:40px }</style>
            <article><h2 id="name">Mint</h2><button onclick="hits++">Add to cart</button></article>
            <article><h2>Чай</h2><button>В корзину</button></article>
            <script>window.hits=0</script>
            """, baseURL: nil)
        await self.fulfillment(of: [host.loaded], timeout: 10)
        func run(_ action: String, _ index: Int? = nil, structured: Bool = true) async -> AgentBrowserResult {
            var args: [String: AgentBrowserValue] = ["structured": .bool(structured)]
            if let index { args["index"] = .number(Double(index)) }
            let command = AgentBrowserCommand(id: UUID().uuidString, action: action, args: args,
                                             botUserId: "test", botUsername: "test", botDisplayName: "Test", channelId: "demo",
                                             deadline: Date().addingTimeInterval(30), contractVersion: 2, evalAllowedSites: [])
            return await executor.execute(command)
        }
        func mintIndex(_ result: AgentBrowserResult) throws -> Int {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.json()) as? [String: Any])
            let page = try XCTUnwrap(json["observation_data"] as? [String: Any])
            let elements = try XCTUnwrap(page["elements"] as? [[String: Any]])
            XCTAssertEqual(Set(elements.compactMap { ($0["context"] as? [String: String])?["title"] }), ["Mint", "Чай"])
            let mint = elements.first { ($0["context"] as? [String: String])?["title"] == "Mint" }
            return try XCTUnwrap(mint?["index"] as? Int)
        }

        let plain = await run("snapshot", structured: false)
        XCTAssertNotNil(plain.observation)
        XCTAssertNil(plain.extra["observation_data"])
        let original = try mintIndex(await run("snapshot"))
        _ = try await host.web.evaluateJavaScript("document.getElementById('name').textContent='Another product'")
        let changed = await run("click", original)
        XCTAssertFalse(changed.ok)
        XCTAssertNotNil(changed.extra["observation_data"])
        _ = try await host.web.evaluateJavaScript("document.getElementById('name').textContent='Mint'")
        let refreshed = try mintIndex(await run("snapshot"))
        _ = try await host.web.evaluateJavaScript("const cover=document.createElement('div');cover.style.cssText='position:fixed;inset:0;background:white;z-index:9999';document.body.appendChild(cover);true")
        let covered = await run("click", refreshed)
        XCTAssertFalse(covered.ok)
        _ = try await host.web.evaluateJavaScript("cover.remove();true")
        let current = try mintIndex(await run("snapshot"))
        host.stopOnStep = true
        let stopped = await run("click", current)
        XCTAssertEqual(stopped.error, "stopped")
        host.stopOnStep = false
        host.stopped = false
        let count = try await host.web.evaluateJavaScript("hits") as? Int
        XCTAssertEqual(count, 0)
        let clicked = await run("click", current)
        XCTAssertTrue(clicked.ok, clicked.outcome)
        let finalCount = try await host.web.evaluateJavaScript("hits") as? Int
        XCTAssertEqual(finalCount, 1)
    }
}
