import Foundation
import WebKit
import XCTest
@testable import RelayCloudHandoff

/// Real pages do not go quiet for a transfer: open sockets, workers and timers keep writing to Cache Storage,
/// IndexedDB and localStorage after the network fence. Such a page must still move.
@MainActor
final class CloudLivePageTests: XCTestCase {
    private let origin = "https://live.example.org"
    private let site = "example.org"
    private let page = "fixture/live"
    private let token = "live-attempt-01"

    private struct Transfer {
        var ok: Bool
        var failure: CloudTransferDiagnostics.Code?
        var confirmed: Bool
        var parts: Int
        var frame: [String: Any]
        var writesBefore: Int
        var writesAfter: Int
    }

    private static let html = """
    <!doctype html><title>Live</title><input id="draft"><script>
    window.writes = 0; window.ready = false; window.failure = '';
    (async () => {
      const db = await new Promise((res, rej) => {
        const r = indexedDB.open('state', 1);
        r.onupgradeneeded = () => r.result.createObjectStore('kv');
        r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error);
      });
      const put = (k, v) => new Promise((res, rej) => {
        const tx = db.transaction('kv', 'readwrite'); tx.objectStore('kv').put(v, k);
        tx.oncomplete = res; tx.onerror = () => rej(tx.error);
      });
      await put('history', 'h'.repeat(1500000));
      await put('account', 'guest-7');
      localStorage.setItem('session', 'signed-in');
      const media = await caches.open('media');
      window.live = async () => {
        const n = ++window.writes;
        await media.put(new Request('/media/' + n), new Response('m'.repeat(2000)));
        await put('tick', n);
        localStorage.setItem('tick', String(n));
        setTimeout(window.live, 30);
      };
      await window.live();
      window.ready = true;
    })().catch(e => { window.failure = String(e); });
    </script>
    """

    /// Moves a page that never stops writing; `during` runs once, after the first confirmed part.
    private func transfer(during: (@MainActor (WKWebView, CloudSync) async -> Void)? = nil) async throws -> Transfer {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: config)
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let handler = CloudSyncMessageHandler()
        handler.onMessage = { [weak sync] _, kind in sync?.pageChanged(self.page, kind: kind) }
        CloudTransfer.installSyncHooks(on: view, handler: handler)
        let url = try XCTUnwrap(URL(string: self.origin + "/"))
        await CloudNavigationWaiter.load(view, until: url) { view.loadHTMLString(Self.html, baseURL: url) }
        for _ in 0 ..< 200 {
            if try await view.evaluateJavaScript("window.ready") as? Bool == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let failure = try await view.evaluateJavaScript("window.failure") as? String
        XCTAssertEqual(failure, "")
        sync.start()
        defer { sync.stop() }
        let source = CloudWebPage(webView: view)
        sync.register(page: self.page, site: self.site, source: source)
        for _ in 0 ..< 200 where !sync.connected {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let socket = try XCTUnwrap(factory.sockets.first)
        let peer = Task { @MainActor in
            var seen = 0
            var interfered = false
            while !Task.isCancelled {
                let messages = socket.messages
                while seen < messages.count {
                    let m = messages[seen]
                    seen += 1
                    let kind = m["t"] as? String
                    guard kind == "sync" || kind == "sync_part" else { continue }
                    // A phone's round trip: the page writes several times between two parts.
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    var reply: [String: Any] = ["t": "synced", "page": m["page"] ?? "", "site": m["site"] ?? "", "seq": m["seq"] ?? 0]
                    if kind == "sync_part" {
                        let end = (m["offset"] as? Int ?? 0) + (Data(base64Encoded: m["chunk"] as? String ?? "")?.count ?? 0)
                        reply["return_snapshot"] = m["return_snapshot"]
                        if end < m["total"] as? Int ?? 0 {
                            reply["t"] = "synced_part"
                            reply["received"] = end
                        }
                        if !interfered, let during {
                            interfered = true
                            await during(view, sync)
                        }
                    } else if let receipt = (m["d"] as? [String: Any])?["returnSnapshot"] {
                        reply["return_snapshot"] = receipt
                    }
                    if let data = try? JSONSerialization.data(withJSONObject: reply) {
                        socket.deliver(String(decoding: data, as: UTF8.self))
                    }
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        defer { peer.cancel() }
        let awake = await CloudTransfer.pause(view, true, within: 1)
        XCTAssertTrue(awake)
        let before = try await view.evaluateJavaScript("window.writes") as? Int ?? 0
        let ok = await sync.syncStorage(page: self.page, within: 30, returnSnapshot: self.token)
        // The commit saves its merge base before it asks again whether this attempt is confirmed.
        try await Task.sleep(nanoseconds: 150_000_000)
        let after = try await view.evaluateJavaScript("window.writes") as? Int ?? 0
        let parts = socket.messages.filter { $0["t"] as? String == "sync_part" && $0["return_snapshot"] as? String == self.token }
        var bytes = Data()
        for part in parts {
            bytes.append(Data(base64Encoded: part["chunk"] as? String ?? "") ?? Data())
        }
        let frame = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] ?? [:]
        return Transfer(ok: ok, failure: sync.returnFailure(page: self.page, snapshot: self.token),
            confirmed: sync.confirms(page: self.page, snapshot: self.token, url: url.absoluteString),
            parts: parts.count, frame: frame, writesBefore: before, writesAfter: after)
    }

    func testAPageThatNeverStopsWritingStillMoves() async throws {
        let result = try await self.transfer()
        XCTAssertTrue(result.ok, "\(String(describing: result.failure))")
        XCTAssertNil(result.failure)
        XCTAssertTrue(result.confirmed)
        XCTAssertGreaterThan(result.parts, 1)
        // The page really was writing during the transfer.
        XCTAssertGreaterThan(result.writesAfter, result.writesBefore + 3)
        // What the cloud got is one whole copy: the sign-in, the account and the media.
        let d = try XCTUnwrap(result.frame["d"] as? [String: Any])
        let data = try XCTUnwrap((d["origins"] as? [String: [String: Any]])?[self.origin])
        XCTAssertEqual((data["localStorage_full"] as? [String: String])?["session"], "signed-in")
        let databases = String(decoding: try JSONSerialization.data(withJSONObject: data["indexedDB"] ?? []), as: UTF8.self)
        XCTAssertTrue(databases.contains("guest-7"))
        XCTAssertFalse((data["cacheStorage"] as? [Any] ?? []).isEmpty)
    }

    func testAMediaCacheOverTheLimitIsCutInsteadOfRefused() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: config)
        let url = try XCTUnwrap(URL(string: self.origin + "/"))
        await CloudNavigationWaiter.load(view, until: url) { view.loadHTMLString("<!doctype html><title>Media</title>", baseURL: url) }
        // 45 MB of media; every byte 0xFF is "/" in base64, the worst case for the frame's escaping.
        _ = try await view.callAsyncJavaScript("""
        localStorage.setItem('session', 'вход');
        const media = await caches.open('media');
        const body = new Uint8Array(900000).fill(255);
        for (let i = 0; i < 50; i++) await media.put(new Request('/media/' + i), new Response(body));
        return true;
        """, arguments: [:], in: nil, contentWorld: .page)
        let read = await CloudWebPage(webView: view).snapshotForReturn(tabs: 1)
        let snapshot = try XCTUnwrap(read)
        XCTAssertNil(snapshot.misc["storageTooLarge"])
        XCTAssertEqual(snapshot.misc["storageIncomplete"], .bool(false))
        XCTAssertEqual(snapshot.localStorage?["session"], "вход")
        let kept = snapshot.cacheStorage?.first?["entries"]?.arrayValue?.count ?? 0
        XCTAssertGreaterThan(kept, 5)
        XCTAssertLessThan(kept, 50)
        let frame = await CloudPreparedFrame.prepare(snapshot, mirror: .init(), budget: .init(), site: self.site,
            key: self.page, base: 0, full: true, receipt: self.token)
        XCTAssertTrue(frame.verdict.isOK)
        XCTAssertLessThanOrEqual(try XCTUnwrap(frame.upload).bytes.count, CloudReturnUpload.maximumBytes)
    }

    func testStorageThatChangesDuringEveryReadIsStillCaptured() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: config)
        let url = try XCTUnwrap(URL(string: self.origin + "/"))
        await CloudNavigationWaiter.load(view, until: url) { view.loadHTMLString("<!doctype html><title>Busy</title>", baseURL: url) }
        // The page writes each time the read reaches its media, so no pass finds the storage as it began.
        _ = try await view.callAsyncJavaScript("""
        localStorage.setItem('session', 'signed-in');
        const media = await caches.open('media');
        const body = new Uint8Array(900000).fill(7);
        for (let i = 0; i < 4; i++) await media.put(new Request('/media/' + i), new Response(body));
        window.writes = 0;
        const match = Cache.prototype.match;
        Cache.prototype.match = function (...args) {
          localStorage.setItem('tick', String(++window.writes));
          return match.apply(this, args);
        };
        return true;
        """, arguments: [:], in: nil, contentWorld: .page)
        let read = await CloudWebPage(webView: view).snapshotForReturn(tabs: 1)
        let writes = try await view.evaluateJavaScript("window.writes") as? Int ?? 0
        XCTAssertGreaterThan(writes, 4)
        let snapshot = try XCTUnwrap(read)
        XCTAssertEqual(snapshot.misc["storageIncomplete"], .bool(false))
        XCTAssertEqual(snapshot.localStorage?["session"], "signed-in")
        XCTAssertEqual(snapshot.localStorage?["tick"], String(writes))
    }

    func testTabsOfOneReturnShareTheServiceLimit() {
        let mebibyte = 1024 * 1024
        XCTAssertEqual(CloudReturnUpload.storageRoom(tabs: 1), 30 * mebibyte)
        XCTAssertEqual(CloudReturnUpload.storageRoom(tabs: 2), 19 * mebibyte)
        XCTAssertEqual(CloudReturnUpload.storageRoom(tabs: 0), 30 * mebibyte)
    }

    func testTypingDuringTheTransferKeepsTheTab() async throws {
        let result = try await self.transfer { view, _ in
            _ = try? await view.evaluateJavaScript("const f = document.getElementById('draft'); f.value = 'new'; f.dispatchEvent(new Event('input', {bubbles: true})); true")
        }
        XCTAssertFalse(result.ok)
        XCTAssertFalse(result.confirmed)
        XCTAssertEqual(result.failure, .changedInput)
    }

    func testAnotherSitesCookieDoesNotStopTheTransferButThisSitesDoes() async throws {
        for (domain, moves) in [("elsewhere.test", true), ("live.example.org", false)] {
            let result = try await self.transfer { view, sync in
                if let cookie = HTTPCookie(properties: [.name: "sid", .value: "2", .domain: domain, .path: "/", .secure: "TRUE"]) {
                    await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
                }
                sync.allPagesChanged(kind: "cookies")
            }
            XCTAssertEqual(result.ok, moves, domain)
            XCTAssertEqual(result.confirmed, moves, domain)
            XCTAssertEqual(result.failure, moves ? nil : .changedCookies, domain)
        }
    }
}
