import Foundation
import WebKit
import XCTest
@testable import RelayCloudHandoff

@MainActor
final class CloudReturnSnapshotTests: XCTestCase {
    let origin = "https://app.example.org"
    let page = "fixture/tab"
    let site = "example.org"
    let token = "fresh-attempt-01"

    private func waitFor(_ predicate: @escaping @MainActor () -> Bool) async throws {
        for _ in 0 ..< 150 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw ProbeError.timeout
    }
    private enum ProbeError: Error { case timeout }

    private func frames(_ socket: FakeSocket) -> [[String: Any]] {
        return socket.messages.filter { $0["t"] as? String == "sync" }
    }

    private func ack(_ socket: FakeSocket, seq: Int, token: String? = nil) throws {
        var reply: [String: Any] = ["t": "synced", "page": self.page, "seq": seq, "site": self.site]
        if let token { reply["return_snapshot"] = token }
        socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self))
    }

    func testFreshWebKitReturnSeparatesFullDatabaseFromWarmChanges() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: config)
        let store: [String: Any] = ["name": "st", "autoIncrement": false, "keyPath": NSNull(), "indexes": [],
            "records": [["k": 1, "v": String(repeating: "A", count: 282_148)]]]
        let payload = CloudJSON(any: ["localStorage": ["member": "guest"],
            "indexedDB": [["name": "data", "version": 1, "stores": [store]]],
            "sessionStorage": [:], "cacheStorage": []] as [String: Any])
        let applied = await CloudTransfer.applyOrigin(origin, data: payload, base: .init(), into: view,
            sessionStorage: true, cancelled: { false })
        XCTAssertTrue(applied.failed.isEmpty)
        XCTAssertEqual(applied.stores, 1)
        let source = CloudWebPage(webView: view)
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        sync.start()
        defer { sync.stop() }
        sync.register(page: page, site: site, source: source)
        try await waitFor { factory.sockets.first.map { self.frames($0).count == 1 } ?? false }
        let socket = try XCTUnwrap(factory.sockets.first)
        let sent = try XCTUnwrap(self.frames(socket).first)
        XCTAssertTrue(sent["full"] as? Bool == true)
        XCTAssertGreaterThan(try JSONSerialization.data(withJSONObject: sent).count, 262_144)
        try self.ack(socket, seq: 1)
        try await waitFor { sync.isSynced(page: self.page) }
        _ = try await view.evaluateJavaScript("localStorage.setItem('member','demo'); true")
        sync.pageChanged(page, kind: "storage")
        try await waitFor { self.frames(socket).count == 2 }
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: self.frames(socket)[1]).count, 8192)
        try self.ack(socket, seq: 2)
        let result = Task { await sync.syncStorage(page: page, within: 3, returnSnapshot: token) }
        try await waitFor { self.frames(socket).count == 3 }
        let final = self.frames(socket)[2]
        let d = try XCTUnwrap(final["d"] as? [String: Any])
        XCTAssertEqual(d["returnSnapshot"] as? String, token)
        XCTAssertEqual(final["full"] as? Bool, true)
        XCTAssertGreaterThan(try JSONSerialization.data(withJSONObject: d).count, 262_144)
        let origins = try XCTUnwrap(d["origins"] as? [String: [String: Any]])
        XCTAssertEqual((origins[origin]?["localStorage_full"] as? [String: String])?["member"], "demo")
        try self.ack(socket, seq: 3, token: token)
        let ok = await result.value
        XCTAssertTrue(ok)
        XCTAssertTrue(sync.isSynced(page: page))
        let verifiedURL = try XCTUnwrap(d["url"] as? String)
        XCTAssertTrue(sync.confirms(page: page, snapshot: token, url: verifiedURL))
        XCTAssertFalse(sync.confirms(page: page, snapshot: token, url: verifiedURL + "/other"))
        sync.pageChanged(page, kind: "navigation")
        XCTAssertFalse(sync.confirms(page: page, snapshot: token, url: verifiedURL))
        XCTAssertNil(sync.overBudget(page: page))
    }

    func testOnlyThePersonsChangesStopATransferAwaitingItsReceipt() async throws {
        for kind in ["storage", "big", "cache", "cookies", "state", "silent storage", "silent cookie", "input", "navigation"] {
            let factory = FakeFactory()
            let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
            let source = FakePage()
            sync.start()
            defer { sync.stop() }
            sync.register(page: page, site: site, source: source)
            try await waitFor { factory.sockets.first.map { self.frames($0).count == 1 } ?? false }
            let socket = try XCTUnwrap(factory.sockets.first)
            try self.ack(socket, seq: 1)
            try await waitFor { sync.isSynced(page: self.page) }
            let result = Task { await sync.syncStorage(page: page, within: 3, returnSnapshot: token) }
            try await waitFor { self.frames(socket).count == 2 }
            if kind == "silent storage" {
                source.ls["seen"] = "now"
            } else if kind == "silent cookie" {
                source.cookie = "2"
            } else {
                sync.pageChanged(page, kind: kind)
            }
            try self.ack(socket, seq: 2, token: token)
            let ok = await result.value
            let url = "https://app.example.com/"
            let expected: [String: CloudTransferDiagnostics.Code] = [
                "silent cookie": .changedCookies, "input": .changedInput, "navigation": .changedPage
            ]
            XCTAssertEqual(ok, expected[kind] == nil, kind)
            let failure = sync.returnFailure(page: page, snapshot: token)
            if kind == "navigation" {
                XCTAssertNotNil(failure, kind)
            } else {
                XCTAssertEqual(failure, expected[kind], kind)
            }
            XCTAssertNil(sync.returnFailure(page: page, snapshot: "unrelated"))
            XCTAssertEqual(sync.confirms(page: page, snapshot: token, url: url), expected[kind] == nil, kind)
            // A write between the check and the commit changes nothing; the person's own step does.
            sync.pageChanged(page, kind: "big")
            XCTAssertEqual(sync.confirms(page: page, snapshot: token, url: url), expected[kind] == nil, kind)
            sync.pageChanged(page, kind: "input")
            XCTAssertFalse(sync.confirms(page: page, snapshot: token, url: url))
        }
    }

    func testAConfirmedPageKeepsTheMergeBaseOfItsUploadUntilItIsReleased() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let source = FakePage()
        sync.start()
        defer { sync.stop() }
        sync.register(page: page, site: site, source: source)
        try await waitFor { factory.sockets.first.map { self.frames($0).count == 1 } ?? false }
        let socket = try XCTUnwrap(factory.sockets.first)
        try self.ack(socket, seq: 1)
        try await waitFor { sync.isSynced(page: self.page) }
        let result = Task { await sync.syncStorage(page: page, within: 3, returnSnapshot: token) }
        try await waitFor { self.frames(socket).count == 2 }
        // Written during the upload and again after the check, as a live page does.
        source.ls["a"] = "2"
        sync.pageChanged(page, kind: "storage")
        try self.ack(socket, seq: 2, token: token)
        let ok = await result.value
        XCTAssertTrue(ok)
        let base = sync.mirror(page: page)
        source.ls["a"] = "3"
        sync.pageChanged(page, kind: "big")
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(self.frames(socket).count, 2)
        XCTAssertEqual(sync.mirror(page: page), base)
        XCTAssertTrue(sync.confirms(page: page, snapshot: token, url: "https://app.example.com/"))
        // The cloud did not take the page: it goes on here, and the shadow gets all of it again.
        sync.releaseReturn(page: page)
        try await waitFor { self.frames(socket).count == 3 }
        XCTAssertEqual(self.frames(socket)[2]["full"] as? Bool, true)
        XCTAssertFalse(sync.confirms(page: page, snapshot: token, url: "https://app.example.com/"))
    }

    func testTabsOfOneOriginSendOneCopyOfTheirStores() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let sources = ["fixture/one": FakePage(), "fixture/two": FakePage()]
        let keys = sources.keys.sorted()
        sync.start()
        defer { sync.stop() }
        try await waitFor { sync.connected }
        let socket = try XCTUnwrap(factory.sockets.first)
        func reply(_ message: [String: Any], receipt: String?) throws {
            var body: [String: Any] = ["t": "synced", "page": message["page"] ?? "", "seq": message["seq"] ?? 0, "site": self.site]
            if let receipt { body["return_snapshot"] = receipt }
            socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        }
        for key in keys {
            sync.register(page: key, site: site, source: try XCTUnwrap(sources[key]))
        }
        try await waitFor { self.frames(socket).count == 2 }
        for message in self.frames(socket) {
            try reply(message, receipt: nil)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await waitFor { keys.allSatisfy { sync.isSynced(page: $0) } }
        for (attempt, expected) in [("attempt-aaaa-01", "1"), ("attempt-bbbb-02", "2")] {
            for (index, key) in keys.enumerated() {
                let count = self.frames(socket).count
                let result = Task { await sync.syncStorage(page: key, within: 3, returnSnapshot: attempt, returnTabs: 2) }
                try await waitFor { self.frames(socket).count == count + 1 }
                let sent = try XCTUnwrap(self.frames(socket).last)
                let origins = (sent["d"] as? [String: Any])?["origins"] as? [String: [String: Any]]
                let stores = origins?["https://app.example.com"]?["localStorage_full"] as? [String: String]
                XCTAssertEqual(stores?["a"], expected, "\(attempt) \(key)")
                try reply(sent, receipt: attempt)
                let ok = await result.value
                XCTAssertTrue(ok, key)
                // The page writes before the next tab is read. A new attempt reads everything again.
                if index == 0 { sources.values.forEach { $0.ls["a"] = "2" } }
            }
            XCTAssertTrue(keys.allSatisfy { sync.confirms(page: $0, snapshot: attempt, url: "https://app.example.com/") })
        }
    }

    func testNoTabIsReadUntilEveryTabHasFinishedItsRequests() async {
        let gate = CloudTabGate(tabs: 2)
        gate.arrive(0)
        let early = await gate.everyone(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(early)
        let waiting = Task { await gate.everyone(until: Date().addingTimeInterval(3)) }
        gate.arrive(1)
        let all = await waiting.value
        XCTAssertTrue(all)
    }

    func testRenewingACookiesLifetimeIsNotAnotherSignIn() {
        func page(_ value: String, expires: Double) -> CloudPageSnapshot {
            return CloudPageSnapshot(url: origin, origin: origin, cookies: ["sid": CloudJSON(any: ["value": value, "expires": expires] as [String: Any])])
        }
        XCTAssertNil(page("1", expires: 100).returnChange(to: page("1", expires: 200)))
        XCTAssertEqual(page("1", expires: 100).returnChange(to: page("2", expires: 100)), .changedCookies)
    }

    func testAddressCookiesAndDraftMustStillMatchButStoresAndScrollMayChange() {
        var before = CloudPageSnapshot(url: origin, origin: origin, localStorage: [:],
                                       sessionStorage: ["id": "1"], indexedDB: [.string("1")], cacheStorage: [])
        before.misc["pageState"] = CloudJSON(any: ["fields": ["text"], "scrollY": 0] as [String: Any])
        var after = before
        after.misc["pageState"] = CloudJSON(any: ["fields": ["text"], "scrollY": 20] as [String: Any])
        after.indexedDB = [.string("2")]
        after.cacheStorage = nil
        after.sessionStorage?["id"] = "2"
        XCTAssertNil(before.returnChange(to: after))
        after.cookies["sid"] = .string("2")
        XCTAssertEqual(before.returnChange(to: after), .changedCookies)
        after = before
        after.url += "/other"
        XCTAssertEqual(before.returnChange(to: after), .changedPage)
        after = before
        after.misc["pageState"] = CloudJSON(any: ["fields": ["edited"]])
        XCTAssertEqual(before.returnChange(to: after), .changedInput)
    }

    func testMissingOrStaleReceiptNeverCompletesAnExplicitTransfer() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let source = FakePage()
        sync.start()
        defer { sync.stop() }
        sync.register(page: page, site: site, source: source)
        try await waitFor { factory.sockets.first.map { self.frames($0).count == 1 } ?? false }
        let socket = try XCTUnwrap(factory.sockets.first)
        try self.ack(socket, seq: 1)
        try await waitFor { sync.isSynced(page: self.page) }
        for (i, response) in [nil, "stale-attempt"].enumerated() {
            let result = Task { await sync.syncStorage(page: page, within: 3, returnSnapshot: token) }
            try await waitFor { self.frames(socket).count == i + 2 }
            try self.ack(socket, seq: i + 2, token: response)
            let accepted = await result.value
            XCTAssertFalse(accepted)
            XCTAssertEqual(sync.returnFailure(page: page, snapshot: token), .wrongAttempt)
            XCTAssertFalse(sync.isSynced(page: page))
        }
    }

    func testTypingAtZeroPercentRecordsWhyAndKeepsSource() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let source = FakePage()
        sync.start()
        defer { sync.stop() }
        sync.register(page: page, site: site, source: source)
        try await waitFor { factory.sockets.first.map { self.frames($0).count == 1 } ?? false }
        let socket = try XCTUnwrap(factory.sockets.first)
        try self.ack(socket, seq: 1)
        try await waitFor { sync.isSynced(page: self.page) }
        source.ls["fixture"] = String(repeating: "a", count: 2_500_000)
        var received: [Int] = []
        sync.onUpload = { [weak sync] key, _, sent, _ in
            received.append(sent)
            sync?.pageChanged(key, kind: "input")
        }
        let accepted = await sync.syncStorage(page: page, within: 15, returnSnapshot: token)
        XCTAssertFalse(accepted)
        XCTAssertEqual(received, [0])
        XCTAssertEqual(sync.returnFailure(page: page, snapshot: token), .changedInput)
        XCTAssertFalse(sync.confirms(page: page, snapshot: token, url: "https://app.example.com/"))
        XCTAssertEqual(source.ls["fixture"]?.utf8.count, 2_500_000)
        XCTAssertFalse(socket.messages.contains { $0["t"] as? String == "sync_part" })
    }

    func testLargeReturnUsesConfirmedOffsetsAndOneFinalReceipt() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let source = FakePage()
        sync.start()
        defer { sync.stop() }
        sync.register(page: page, site: site, source: source)
        try await waitFor { factory.sockets.first.map { self.frames($0).count == 1 } ?? false }
        let socket = try XCTUnwrap(factory.sockets.first)
        try self.ack(socket, seq: 1)
        try await waitFor { sync.isSynced(page: self.page) }
        source.ls["fixture"] = String(repeating: "界", count: 740_000)
        var progress: [Int] = []
        sync.onUpload = { key, receipt, received, total in
            XCTAssertEqual(key, self.page)
            XCTAssertEqual(receipt, self.token)
            XCTAssertGreaterThan(total, CloudBudget.shadowLimit)
            progress.append(received)
        }
        let result = Task { await sync.syncStorage(page: page, within: 20, returnSnapshot: token) }
        func parts() -> [[String: Any]] { socket.messages.filter { $0["t"] as? String == "sync_part" } }
        var restored = Data()
        var offsets = [0]
        for i in 0 ..< 8 {
            try await waitFor { parts().count == i + 1 }
            let part = parts()[i]
            XCTAssertEqual(part["offset"] as? Int, restored.count)
            let bytes = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(part["chunk"] as? String)))
            restored.append(bytes)
            offsets.append(restored.count)
            if restored.count == part["total"] as? Int { break }
            var reply: [String: Any] = ["t": "synced_part", "seq": 2, "site": site,
                "page": page, "return_snapshot": token, "received": restored.count - 1]
            if i == 0 {
                socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self))
                try await Task.sleep(nanoseconds: 80_000_000)
                XCTAssertEqual(progress, [0])
                XCTAssertEqual(parts().count, 1)
            }
            reply["received"] = restored.count
            socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self))
        }
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: restored) as? [String: Any])
        let delta = try XCTUnwrap(payload["d"] as? [String: Any])
        XCTAssertEqual(delta["returnSnapshot"] as? String, token)
        XCTAssertLessThan(progress.last ?? 0, restored.count)
        XCTAssertFalse(sync.confirms(page: page, snapshot: token, url: "https://app.example.com/"))
        try ack(socket, seq: 2, token: token)
        let ok = await result.value
        XCTAssertTrue(ok)
        XCTAssertEqual(progress, offsets)
        XCTAssertTrue(sync.confirms(page: page, snapshot: token, url: "https://app.example.com/"))
    }

    func testOnlyWarmAndInitialSyncHaveShadowCeilings() {
        var budget = CloudBudget()
        let now = Date()
        for lane in [CloudBudget.Lane.initial, .warm] {
            XCTAssertFalse(budget.check(origin: origin, bytes: 0, shadowSize: CloudBudget.shadowLimit + 1, now: now, lane: lane).isOK)
        }
        budget.record(origin: origin, bytes: CloudBudget.bytesPerMinute, now: now)
        budget.record(origin: origin, bytes: CloudBudget.shadowLimit, now: now, lane: .initial)
        XCTAssertFalse(budget.check(origin: origin, bytes: 1, shadowSize: 1, now: now).isOK)
        XCTAssertFalse(budget.check(origin: origin, bytes: 300_000, shadowSize: 300_000, now: now, lane: .initial).isOK)
        XCTAssertTrue(budget.check(origin: origin, bytes: 300_000, shadowSize: 300_000, now: now, lane: .handback).isOK)
        budget.record(origin: origin, bytes: CloudBudget.shadowLimit * 2, now: now, lane: .handback)
        XCTAssertTrue(budget.check(origin: origin, bytes: 2_500_000, shadowSize: 2_500_000, now: now, lane: .handback).isOK)
        XCTAssertTrue(budget.check(origin: origin, bytes: 300_000, shadowSize: 300_000, now: now.addingTimeInterval(61), lane: .handback).isOK)
    }
    func testAutomaticReturnRequiresMatchingReceiptWithoutInventingAWait() throws {
        let data = Data(#"{"site":"example.org","state":"cloud","origin":"return","return_snapshot":"fresh-11","tasks":[{"bot":"fixture","task":"tab"}]}"#.utf8)
        let route = try JSONDecoder().decode(CloudRoute.self, from: data)
        XCTAssertTrue(route.confirmsReturn(key: page, wait: nil, snapshot: "fresh-11"))
        XCTAssertFalse(route.confirmsReturn(key: page, wait: nil, snapshot: "old-attempt"))
        XCTAssertFalse(route.confirmsReturn(key: page, wait: "someone-else", snapshot: "fresh-11"))
        XCTAssertFalse(route.confirmsReturn(key: "other/tab", wait: nil, snapshot: "fresh-11"))
    }

    func testOwnerAndReceiptMustBeFromTheSameAttempt() throws {
        let data = Data(#"{"site":"example.org","state":"cloud","origin":"return","return_wait":"wait","return_snapshot":"attempt-a","tasks":[{"bot":"fixture","task":"tab"}]}"#.utf8)
        let route = try JSONDecoder().decode(CloudRoute.self, from: data)
        XCTAssertTrue(route.confirmsReturn(key: page, wait: "wait", snapshot: "attempt-a"))
        XCTAssertFalse(route.confirmsReturn(key: page, wait: "wait", snapshot: "attempt-b"))
        XCTAssertFalse(route.confirmsReturn(key: "another/tab", wait: "wait", snapshot: "attempt-a"))
        XCTAssertFalse(route.confirmsReturn(key: page, wait: "wait", snapshot: nil))
        XCTAssertTrue(route.confirmsReturn(key: page, wait: nil, snapshot: nil))
        XCTAssertFalse(route.confirmsReturn(key: "fixture/other", wait: nil, snapshot: nil))
        XCTAssertFalse(route.confirmsReturn(key: "another/tab", wait: nil, snapshot: nil))
    }
    @MainActor
    private final class RedirectingPage: CloudPageSource {
        var oldRead: CheckedContinuation<CloudPageSnapshot?, Never>?
        var calls = 0

        func snapshot(storage: Bool, big: Bool) async -> CloudPageSnapshot? {
            calls += 1
            if calls == 1 { return await withCheckedContinuation { oldRead = $0 } }
            return CloudPageSnapshot(url: "https://app.example.org/new", origin: "https://app.example.org",
                localStorage: ["member": "demo"], sessionStorage: [:], indexedDB: [], cacheStorage: [])
        }
    }

    func testFreshReturnPreemptsReadFromAbandonedDocument() async throws {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios", plugin: FakePlugin(), factory: factory)
        let source = RedirectingPage()
        sync.start()
        defer { sync.stop() }
        sync.register(page: page, site: site, source: source)
        try await waitFor { source.oldRead != nil }
        let socket = try XCTUnwrap(factory.sockets.first)
        let result = Task { await sync.syncStorage(page: page, within: 3, returnSnapshot: token) }
        try await waitFor { self.frames(socket).count == 1 }
        try self.ack(socket, seq: 1, token: token)
        let applied = await result.value
        XCTAssertTrue(applied)
        source.oldRead?.resume(returning: CloudPageSnapshot(url: "https://app.example.org/old",
            origin: origin, localStorage: ["member": "guest"]))
        source.oldRead = nil
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(self.frames(socket).count, 1)
        XCTAssertEqual(sync.mirror(page: page)?.localStorage[origin]?["member"], CloudMerge.hash("demo"))
    }
    func testDelayedFormMountRestoresOnceAndMissingFieldsDoNotSubmit() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: config)
        let url = try XCTUnwrap(URL(string: origin + "/draft"))
        let html = """
        <!doctype html><body><script>
        window.changed = 0;
        document.addEventListener('change', () => changed++);
        setTimeout(() => {document.body.innerHTML='<textarea id="memo"></textarea>';}, 700);
        </script></body>
        """
        await CloudNavigationWaiter.load(w, until: url) { w.loadHTMLString(html, baseURL: url) }
        let fields = [["kind": "textarea", "sel": "#memo", "value": "client draft"]]
        let code = CloudScripts.transfer + "\nreturn await __relayT.restoreState(ps);"
        let report = try await w.callAsyncJavaScript(code, arguments: ["ps": ["url": url.absoluteString, "fields": fields] as [String: Any]], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(report?["fields"] as? Int, 1)
        XCTAssertEqual(report?["missing"] as? Int, 0)
        let count = try await w.evaluateJavaScript("window.changed")
        XCTAssertEqual(count as? Int, 1)
        let invalid = fields + [["kind": "input", "sel": "#no-such-control", "value": "missing"]]
        let failed = try await w.callAsyncJavaScript(code, arguments: ["ps": ["url": url.absoluteString, "fields": invalid] as [String: Any]], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(failed?["fields"] as? Int, 0)
        XCTAssertEqual(failed?["missing"] as? Int, 2)
        let after = try await w.evaluateJavaScript("window.changed")
        XCTAssertEqual(after as? Int, 1)
    }
}
