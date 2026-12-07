import XCTest
@testable import RelayCloudHandoff

final class CloudDeltaTests: XCTestCase {
    let origin = "https://app.example.com"

    func snapshot(ls: [String: String]? = [:], ss: [String: String]? = [:], cookies: [String: String] = [:], idb: [CloudJSON]? = nil, url: String = "https://app.example.com/home", scroll: Int = 0) -> CloudPageSnapshot {
        var encoded: [String: CloudJSON] = [:]
        for (name, value) in cookies {
            encoded[CloudSite.cookieKey(name: name, domain: ".example.com", path: "/")] = CloudJSON(any: ["name": name, "value": value, "domain": ".example.com", "path": "/"])
        }
        var misc: [String: CloudJSON] = ["hosts": .array([.string("app.example.com"), .string("api.example.com")])]
        if ls != nil {
            misc["pageState"] = .object(["scrollY": .number(Double(scroll))])
        }
        return CloudPageSnapshot(url: url, origin: self.origin, cookies: encoded, localStorage: ls, sessionStorage: ss, indexedDB: idb, misc: misc)
    }

    func part(_ result: CloudDeltaResult) -> CloudJSON? {
        return result.delta["origins"]?[self.origin]
    }

    func testFullThenIncremental() {
        let first = CloudDelta.compute(snapshot: self.snapshot(ls: ["a": "1", "b": "2"], ss: ["s": "x"], cookies: ["sid": "1"]), mirror: CloudShadowMirror(), full: true)
        XCTAssertEqual(self.part(first)?["localStorage_full"], .object(["a": .string("1"), "b": .string("2")]))
        XCTAssertEqual(self.part(first)?["sessionStorage_full"], .object(["s": .string("x")]))
        XCTAssertEqual(first.delta["cookies_up"]?.arrayValue?.count, 1)
        XCTAssertEqual(first.delta["cookies_up"]?.arrayValue?.first?["key"], .string("sid|example.com|/"))
        XCTAssertEqual(first.delta["url"], .string("https://app.example.com/home"))
        XCTAssertEqual(first.mirror.cookieValues["sid|example.com|/"], CloudMerge.hash("1"))
        XCTAssertEqual(first.mirror.localStorage[self.origin]?["a"], CloudMerge.hash("1"))
        XCTAssertTrue(first.mirror.hosts.contains("api.example.com"))

        // Nothing changed: an empty delta.
        let same = CloudDelta.compute(snapshot: self.snapshot(ls: ["a": "1", "b": "2"], ss: ["s": "x"], cookies: ["sid": "1"]), mirror: first.mirror, full: false)
        XCTAssertTrue(same.isEmpty)

        // a changed, b removed, c added; the cookie rotated; the scroll moved.
        let next = CloudDelta.compute(snapshot: self.snapshot(ls: ["a": "9", "c": "3"], ss: ["s": "x"], cookies: ["sid": "2"], scroll: 300), mirror: first.mirror, full: false)
        XCTAssertEqual(self.part(next)?["ls_set"], .object(["a": .string("9"), "c": .string("3")]))
        XCTAssertEqual(self.part(next)?["ls_del"], .array([.string("b")]))
        XCTAssertNil(self.part(next)?["ss_set"])
        XCTAssertNil(self.part(next)?["localStorage_full"])
        XCTAssertEqual(next.delta["cookies_up"]?.arrayValue?.first?["value"], .string("2"))
        XCTAssertNotNil(next.delta["pageState"])
        XCTAssertNil(next.delta["url"], "the address did not change")
        XCTAssertNil(next.delta["hosts"])
        XCTAssertEqual(next.mirror.cookieValues["sid|example.com|/"], CloudMerge.hash("2"))

        // The cookie is gone.
        let gone = CloudDelta.compute(snapshot: self.snapshot(ls: ["a": "9", "c": "3"], ss: ["s": "x"], scroll: 300), mirror: next.mirror, full: false)
        XCTAssertEqual(gone.delta["cookies_del"], .array([.string("sid|example.com|/")]))
        XCTAssertNil(gone.mirror.cookieValues["sid|example.com|/"])
    }

    func testCheapReadSendsCookiesAndAddressOnly() {
        let first = CloudDelta.compute(snapshot: self.snapshot(ls: ["a": "1"], cookies: ["sid": "1"]), mirror: CloudShadowMirror(), full: true)
        let cheap = CloudDelta.compute(snapshot: self.snapshot(ls: nil, ss: nil, cookies: ["sid": "2"], url: "https://app.example.com/next"), mirror: first.mirror, full: false)
        XCTAssertNil(cheap.delta["origins"], "no storage read: nothing of it is sent, nothing of it is dropped")
        XCTAssertEqual(cheap.delta["url"], .string("https://app.example.com/next"))
        XCTAssertNotNil(cheap.delta["cookies_up"])
        XCTAssertEqual(cheap.mirror.localStorage[self.origin], first.mirror.localStorage[self.origin])
    }

    func testIndexedDBOnlyWhenChanged() {
        let db = CloudJSON(any: ["name": "app", "version": 1, "stores": [["name": "s", "records": [["k": 1, "v": "x"]]]]])
        let first = CloudDelta.compute(snapshot: self.snapshot(idb: [db]), mirror: CloudShadowMirror(), full: true)
        XCTAssertNotNil(self.part(first)?["indexedDB"])
        XCTAssertNotNil(first.mirror.stores[self.origin]?[CloudMerge.storeKey(db: "app", store: "s")])
        let same = CloudDelta.compute(snapshot: self.snapshot(idb: [db]), mirror: first.mirror, full: false)
        XCTAssertNil(self.part(same)?["indexedDB"])
        let changed = CloudJSON(any: ["name": "app", "version": 1, "stores": [["name": "s", "records": [["k": 1, "v": "y"]]]]])
        let next = CloudDelta.compute(snapshot: self.snapshot(idb: [changed]), mirror: first.mirror, full: false)
        XCTAssertNotNil(self.part(next)?["indexedDB"])
    }

    func testSizesAndBytes() {
        let big = String(repeating: "x", count: 1000)
        let result = CloudDelta.compute(snapshot: self.snapshot(ls: ["k": big], ss: ["s": big]), mirror: CloudShadowMirror(), full: true)
        XCTAssertEqual(result.mirror.size(of: self.origin), 2002)
        XCTAssertGreaterThan(result.originBytes, 2000)
        XCTAssertGreaterThanOrEqual(result.bytes, result.originBytes)
    }
}

final class CloudBudgetTests: XCTestCase {
    func testRateAndSize() {
        var budget = CloudBudget()
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(budget.check(origin: "o", bytes: 200 * 1024, shadowSize: 0, now: t0), .ok)
        budget.record(origin: "o", bytes: 200 * 1024, now: t0)
        if case .overRate = budget.check(origin: "o", bytes: 100 * 1024, shadowSize: 0, now: t0.addingTimeInterval(30)) {
        } else {
            XCTFail("over 256 KB in a minute")
        }
        // Another origin has its own budget.
        XCTAssertEqual(budget.check(origin: "p", bytes: 100 * 1024, shadowSize: 0, now: t0.addingTimeInterval(30)), .ok)
        // A minute later the window is clear.
        XCTAssertEqual(budget.check(origin: "o", bytes: 100 * 1024, shadowSize: 0, now: t0.addingTimeInterval(61)), .ok)
        // The shadow's limit.
        XCTAssertEqual(budget.check(origin: "o", bytes: 1, shadowSize: 2 * 1024 * 1024 + 1, now: t0.addingTimeInterval(61)), .overSize(2 * 1024 * 1024 + 1))
        XCTAssertEqual(CloudBudget.Verdict.overSize(1).reason, "too much page data (over 2 MB)")
        XCTAssertNil(CloudBudget.Verdict.ok.reason)
    }

    /// The mirror is kept on disk across a process death (the merge base): its JSON round-trips and holds no cookie
    /// value, only hashes.
    func testMirrorPersistsWithoutValues() throws {
        var mirror = CloudShadowMirror()
        mirror.cookies["sid|example.com|/"] = CloudMerge.hash("{\"value\":\"secret-session\"}")
        mirror.cookieValues["sid|example.com|/"] = CloudMerge.hash("secret-session")
        mirror.localStorage["https://example.com"] = ["k": CloudMerge.hash("v")]
        mirror.sizes["https://example.com"] = CloudShadowMirror.OriginSize()
        mirror.hosts = ["example.com"]
        let data = try JSONEncoder().encode(mirror)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret-session"))
        XCTAssertEqual(try JSONDecoder().decode(CloudShadowMirror.self, from: data), mirror)
    }
}
