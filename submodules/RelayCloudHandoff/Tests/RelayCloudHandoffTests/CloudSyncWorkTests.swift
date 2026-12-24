import Foundation
import WebKit
import XCTest
@testable import RelayCloudHandoff

@MainActor
final class CloudSyncWorkTests: XCTestCase {
    private final class Source: CloudPageSource {
        var large = true
        var reads = 0
        var marks: (() -> Void)?

        func snapshot(storage: Bool, big: Bool) async -> CloudPageSnapshot? {
            self.reads += 1
            if self.reads == 1 { self.marks?() }
            let value = self.large ? String(repeating: "x", count: CloudBudget.shadowLimit + 1) : "ok"
            return CloudPageSnapshot(url: "https://app.example.org/home", origin: "https://app.example.org",
                localStorage: ["member": value], sessionStorage: [:], indexedDB: [], cacheStorage: [])
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 150 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "CloudSyncWorkTests", code: 1)
    }

    func testOversizeChangesCoalesceAndExplicitRetryDoesNotWaitForCooldown() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let source = Source()
        let key = "test/tab"
        source.marks = { [weak sync] in sync?.pageChanged(key, kind: "big") }
        sync.start()
        defer { sync.stop() }
        sync.register(page: key, site: "example.org", source: source)
        try await wait { sync.overBudget(page: key) != nil }
        for kind in ["storage", "big", "cookies", "state", "navigation"] {
            sync.pageChanged(key, kind: kind)
        }
        try await Task.sleep(nanoseconds: 520_000_000)
        XCTAssertEqual(source.reads, 1)
        let socket = try XCTUnwrap(factory.sockets.first)
        XCTAssertFalse(socket.messages.contains { $0["t"] as? String == "sync" })
        source.large = false
        let fresh = Task { await sync.syncStorage(page: key, within: 3, returnSnapshot: "test-pass") }
        try await wait { socket.messages.contains { $0["t"] as? String == "sync" } }
        socket.deliver(#"{"t":"synced","site":"example.org","page":"test/tab","seq":1,"return_snapshot":"test-pass"}"#)
        let ok = await fresh.value
        XCTAssertTrue(ok)
        XCTAssertTrue(sync.confirms(page: key, snapshot: "test-pass", url: "https://app.example.org/home"))
        XCTAssertNil(sync.overBudget(page: key))
    }

    func testSuspendedPageDoesNoWarmWorkAndResumesWithAFullFrame() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let source = Source()
        source.large = false
        sync.start()
        defer { sync.stop() }
        sync.register(page: "test/tab", site: "example.org", source: source)
        sync.pauseWarmSync(page: "test/tab", paused: true)
        try await wait { sync.connected }
        for _ in 0 ..< 20 { sync.pageChanged("test/tab", kind: "storage") }
        try await Task.sleep(nanoseconds: 460_000_000)
        let flushed = await sync.syncStorage(page: "test/tab")
        let cookies = await sync.syncCookies(page: "test/tab")
        XCTAssertFalse(flushed)
        XCTAssertFalse(cookies)
        XCTAssertEqual(source.reads, 0)
        sync.pauseWarmSync(page: "test/tab", paused: false)
        let socket = try XCTUnwrap(factory.sockets.first)
        try await wait { socket.messages.contains { $0["full"] as? Bool == true } }
        XCTAssertEqual(source.reads, 1)
    }

    func testSerializedCaptureRejectsMalformedStorageAndWrongAddress() async throws {
        let origin = "https://app.example.org"
        let url = origin + "/home"
        let invalid = await CloudStorageCodec.capture("{}", url: url, origin: origin, big: true)
        let moved = await CloudStorageCodec.capture(#"{"pageState":{"url":"https://other.invalid"},"localStorage":{},"sessionStorage":{}}"#, url: url, origin: origin, big: true)
        XCTAssertNil(invalid)
        XCTAssertNil(moved)
        let partial = await CloudStorageCodec.capture(#"{"localStorage":{},"sessionStorage":{},"idbSkipped":[]}"#, url: url, origin: origin, big: true)
        XCTAssertEqual(partial?.snapshot.misc["storageIncomplete"], .bool(true))
    }

    func testWebKitDoesNotBridgeAnOversizedDatabaseOrLoseTheNextSmallCapture() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: config)
        let url = try XCTUnwrap(URL(string: "https://app.example.org/test"))
        await CloudNavigationWaiter.load(view, until: url) { view.loadHTMLString("<!doctype html>", baseURL: url) }
        let source = CloudWebPage(webView: view)
        _ = try await view.evaluateJavaScript("localStorage.setItem('test','a'.repeat(2200000)); true")
        let over = await source.snapshot(storage: true, big: true)
        XCTAssertEqual(over?.misc["storageTooLarge"], .bool(true))
        XCTAssertNil(over?.localStorage)
        _ = try await view.evaluateJavaScript("localStorage.setItem('test','ok'); true")
        let small = await source.snapshot(storage: true, big: true)
        XCTAssertEqual(small?.localStorage?["test"], "ok")
    }
}
