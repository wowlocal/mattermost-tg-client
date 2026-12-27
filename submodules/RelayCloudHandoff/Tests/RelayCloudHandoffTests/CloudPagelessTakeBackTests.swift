import XCTest
import WebKit
@testable import RelayCloudHandoff

/// A give-back whose route names no task (the bot ended it in the cloud): no page reopens, but the site's storage
/// still comes back (a refresh token the cloud rotated must not stay stale on the phone, or reusing it revokes the
/// session), written from a short-lived hidden web view on a blank document of each origin.
@MainActor
final class CloudPagelessTakeBackTests: XCTestCase {
    func testNewLeaseReleasesAStalledWriteBeforeTheLateCallback() async {
        let pending = CloudTransfer.PendingWrite(epoch: 7)
        var late: CheckedContinuation<Void, Never>?
        var finished = false
        var wrote = false
        let result = Task { @MainActor in
            await pending.run {
                await withCheckedContinuation { late = $0 }
                wrote = !Task.isCancelled
                finished = true
                return CloudTransfer.Applied()
            }
        }
        while late == nil { await Task.yield() }
        pending.cancel()
        let outcome = await result.value
        XCTAssertNil(outcome)
        XCTAssertFalse(finished)
        late?.resume()
        while !finished { await Task.yield() }
        XCTAssertFalse(wrote)
        pending.cancel()
    }

    func testCancelledMailboxNeverStartsAStorageWrite() async {
        let pending = CloudTransfer.PendingWrite(epoch: 8)
        pending.cancel()
        let outcome = await pending.run {
            XCTFail("the cancelled generation started")
            return CloudTransfer.Applied()
        }
        XCTAssertNil(outcome)
    }

    func testWhichOriginsAndWhichBase() {
        let mailbox = CloudMailbox(site: "127.0.0.1.sslip.io", epoch: 3, origins: [
            "https://kc.127.0.0.1.sslip.io": .object(["localStorage": .object(["rt": .string("new")])]),
            "https://app.127.0.0.1.sslip.io:8443": .object(["localStorage": .object([:])]),
            "https://broken.127.0.0.1.sslip.io": .object(["error": .string("SecurityError")]),
            "https://tracker.example": .object(["localStorage": .object(["x": .string("1")])]),
            "about:blank": .object([:]),
        ])
        let filter = CloudImportFilter(sites: ["127.0.0.1.sslip.io"], hosts: ["127.0.0.1.sslip.io"])
        XCTAssertEqual(CloudTransfer.storageOrigins(mailbox, filter: filter), ["https://app.127.0.0.1.sslip.io:8443", "https://kc.127.0.0.1.sslip.io"])
        var a = CloudShadowMirror()
        a.localStorage["https://other.example"] = ["k": "h"]
        var b = CloudShadowMirror()
        b.localStorage["https://kc.127.0.0.1.sslip.io"] = ["rt": CloudMerge.hash("old")]
        var c = CloudShadowMirror()
        c.stores["https://kc.127.0.0.1.sslip.io"] = ["db\u{1}s": "h"]
        XCTAssertEqual(CloudTransfer.base(for: "https://kc.127.0.0.1.sslip.io", in: ["b1/a": a, "b1/b": b, "b1/c": c]), b, "the first by key that holds the origin")
        XCTAssertNil(CloudTransfer.base(for: "https://nobody.example", in: ["b1/a": a]))
    }

    /// The real thing on the Mac's WebKit: a blank document of the origin takes localStorage writes, the per-key merge
    /// keeps the phone's own edit, and a page of that origin reads the result afterwards.
    func testWritesLocalStorageWithoutAPage() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let origin = "https://kc.127.0.0.1.sslip.io"
        // The phone's state before: the old refresh token, and a key the person changed since the last sync.
        let seedView = WKWebView(frame: .zero, configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = store; return c }())
        await CloudNavigationWaiter.load(seedView, until: URL(string: origin + "/seed")) {
            seedView.loadHTMLString("<!doctype html><title>seed</title>", baseURL: URL(string: origin + "/seed")!)
        }
        _ = try await seedView.evaluateJavaScript("localStorage.setItem('rt', 'old'); localStorage.setItem('theme', 'dark-phone'); true")
        var base = CloudShadowMirror()
        base.localStorage[origin] = ["rt": CloudMerge.hash("old"), "theme": CloudMerge.hash("light")]
        let mailbox = CloudMailbox(site: "127.0.0.1.sslip.io", epoch: 4, cookies: [
            CloudJSON(any: ["name": "KEYCLOAK_SESSION", "value": "cloud", "domain": "kc.127.0.0.1.sslip.io", "path": "/"]),
        ], origins: [
            origin: .object(["localStorage": .object(["rt": .string("rotated"), "theme": .string("light")])]),
        ])
        var attached = 0
        let applied = await CloudTransfer.applyWithoutPage(mailbox, mirrors: ["b1/old": base], filter: CloudImportFilter(sites: ["127.0.0.1.sslip.io"], hosts: ["127.0.0.1.sslip.io"]), dataStore: store, attach: { _ in attached += 1 })
        XCTAssertEqual(attached, 1)
        XCTAssertEqual(applied.origins, 1)
        XCTAssertEqual(applied.failed, [])
        XCTAssertEqual(applied.cookiesSet, 1)
        // Read back from a fresh view of the origin.
        let reader = WKWebView(frame: .zero, configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = store; return c }())
        await CloudNavigationWaiter.load(reader, until: URL(string: origin + "/read")) {
            reader.loadHTMLString("<!doctype html><title>read</title>", baseURL: URL(string: origin + "/read")!)
        }
        let rt = try await reader.evaluateJavaScript("localStorage.getItem('rt')") as? String
        let theme = try await reader.evaluateJavaScript("localStorage.getItem('theme')") as? String
        XCTAssertEqual(rt, "rotated", "the cloud's rotated token")
        XCTAssertEqual(theme, "dark-phone", "the phone's own edit since the base stays")
        let cookies = await store.httpCookieStore.allCookies().map { $0.name }
        XCTAssertEqual(cookies, ["KEYCLOAK_SESSION"])
    }

    /// The online task-end give-back: the bundle carries the closed page marked `ended`; it is never reopened, and with
    /// nothing left to reopen the bundle is applied without a page.
    func testEndedPagesAreNeverReopened() throws {
        let body = Data(#"{"site": "127.0.0.1.sslip.io", "epoch": 9, "pages": [{"bot": "b1", "task": "kc", "url": "https://kc.127.0.0.1.sslip.io/app", "ended": true}, {"bot": "b1", "task": "live"}], "cookies": [], "origins": {"https://kc.127.0.0.1.sslip.io": {"localStorage": {"rt": "rotated"}}}}"#.utf8)
        let mailbox = try JSONDecoder().decode(CloudMailbox.self, from: body)
        XCTAssertEqual(mailbox.page(bot: "b1", task: "kc")?.ended, true)
        XCTAssertEqual(mailbox.page(bot: "b1", task: "live")?.ended, false, "absent: not ended")
        let ended = CloudRouteTask(bot: "b1", task: "kc")
        let live = CloudRouteTask(bot: "b1", task: "live")
        let other = CloudRouteTask(bot: "b2", task: "x")
        XCTAssertEqual(mailbox.reopening([ended, live, other]).map { $0.key }, ["b1/live", "b2/x"], "a task the bundle has no page of still reopens")
        XCTAssertEqual(mailbox.reopening([ended]), [], "nothing reopens: applied without a page")
        XCTAssertEqual(mailbox.reopening([]), [])
        XCTAssertEqual(CloudTransfer.storageOrigins(mailbox, filter: CloudImportFilter(sites: ["127.0.0.1.sslip.io"])), ["https://kc.127.0.0.1.sslip.io"])
    }
}
