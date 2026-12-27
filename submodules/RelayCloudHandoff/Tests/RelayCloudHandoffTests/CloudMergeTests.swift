import XCTest
@testable import RelayCloudHandoff

final class CloudMergeTests: XCTestCase {
    func cookie(_ name: String, _ value: String, domain: String = ".github.com") -> CloudJSON {
        return CloudJSON(any: ["name": name, "value": value, "domain": domain, "path": "/"])
    }

    func key(_ name: String, domain: String = ".github.com") -> String {
        return CloudSite.cookieKey(name: name, domain: domain, path: "/")
    }

    func testCookiesThreeWay() {
        let base = [self.key("sid"): CloudMerge.hash("s0"), self.key("pref"): CloudMerge.hash("p0"), self.key("csrf"): CloudMerge.hash("c0")]
        // sid: the cloud rotated it (cloud wins). pref: only the phone changed it offline (phone kept).
        // csrf: both changed (cloud wins). new: only the cloud has it.
        let phone = [self.key("sid"): "s0", self.key("pref"): "p-phone", self.key("csrf"): "c-phone"]
        let cloud = [self.cookie("sid", "s-cloud"), self.cookie("pref", "p0"), self.cookie("csrf", "c-cloud"), self.cookie("new", "n")]
        let outcome = CloudMerge.cookies(cloud: cloud, deleted: [], phone: phone, base: base, filter: nil)
        let written = Dictionary(uniqueKeysWithValues: outcome.set.map { ($0["name"]!.stringValue!, $0["value"]!.stringValue!) })
        XCTAssertEqual(written["sid"], "s-cloud")
        XCTAssertNil(written["pref"], "an offline edit on the phone is kept")
        XCTAssertEqual(written["csrf"], "c-cloud")
        XCTAssertEqual(written["new"], "n")
        XCTAssertEqual(outcome.keptPhone, [self.key("pref")])
    }

    func testCookieDeletions() {
        let base = [self.key("a"): CloudMerge.hash("1"), self.key("b"): CloudMerge.hash("1")]
        let phone = [self.key("a"): "1", self.key("b"): "2", self.key("c"): "x"]
        let deleted = [self.cookie("a", ""), self.cookie("b", ""), self.cookie("c", ""), self.cookie("gone", "")]
        let outcome = CloudMerge.cookies(cloud: [], deleted: deleted, phone: phone, base: base, filter: nil)
        // a: unchanged on the phone → deleted. b: the phone changed it → stays. c: no base (never synced) → deleted.
        // gone: the phone has none → nothing.
        XCTAssertEqual(Set(outcome.delete), [self.key("a"), self.key("c")])
        XCTAssertEqual(outcome.keptPhone, [self.key("b")])
    }

    func testCookieImportFilter() {
        let filter = CloudImportFilter(sites: ["github.com"])
        let outcome = CloudMerge.cookies(cloud: [self.cookie("sid", "1"), self.cookie("bank", "1", domain: ".bank.example")], deleted: [self.cookie("x", "", domain: ".bank.example")], phone: [self.key("x", domain: ".bank.example"): "1"], base: [:], filter: filter)
        XCTAssertEqual(outcome.set.count, 1)
        XCTAssertEqual(outcome.filtered, 2)
        XCTAssertTrue(outcome.delete.isEmpty)
    }

    func hashes(_ values: [String: String]) -> [String: String] {
        return values.mapValues { CloudMerge.hash($0) }
    }

    func testStoragePerKeyOfflineGap() {
        // What the phone last synced.
        let base = self.hashes(["token": "t0", "draft": "d0", "theme": "light", "old": "o", "both": "b0"])
        // Offline on the phone: draft edited, a key added, "old" removed, "both" edited.
        let phone = ["token": "t0", "draft": "d-phone", "theme": "light", "offlineNew": "n", "both": "b-phone"]
        // In the cloud: token refreshed, theme removed, "both" edited, a key added.
        let cloud = ["token": "t-cloud", "draft": "d0", "old": "o", "cloudNew": "c", "both": "b-cloud"]
        let outcome = CloudMerge.storage(phone: phone, cloud: cloud, base: base)
        XCTAssertEqual(outcome.merged["token"], "t-cloud", "changed only in the cloud: the cloud's")
        XCTAssertEqual(outcome.merged["draft"], "d-phone", "changed only on the phone: the phone's (the offline gap)")
        XCTAssertEqual(outcome.merged["offlineNew"], "n", "added only on the phone: kept")
        XCTAssertNil(outcome.merged["old"], "removed only on the phone: stays removed")
        XCTAssertNil(outcome.merged["theme"], "removed only in the cloud: removed")
        XCTAssertEqual(outcome.merged["cloudNew"], "c")
        XCTAssertEqual(outcome.merged["both"], "b-cloud", "changed on both: the cloud's")
        XCTAssertEqual(outcome.conflicts, ["both"])
        XCTAssertEqual(Set(outcome.keptPhone), ["draft", "offlineNew", "old"])
        XCTAssertEqual(Set(outcome.tookCloud), ["token", "theme", "cloudNew"])
    }

    func testStorageNothingChanged() {
        let values = ["a": "1", "b": "2"]
        let outcome = CloudMerge.storage(phone: values, cloud: values, base: self.hashes(values))
        XCTAssertTrue(outcome.isSame(as: values))
        XCTAssertTrue(outcome.conflicts.isEmpty)
        // The same edit on both sides is no conflict.
        let both = CloudMerge.storage(phone: ["a": "2"], cloud: ["a": "2"], base: self.hashes(["a": "1"]))
        XCTAssertEqual(both.merged, ["a": "2"])
        XCTAssertTrue(both.conflicts.isEmpty)
    }

    func testStorageWithoutBase() {
        // After a relaunch the mirror is gone: what only one side has is kept; a disagreement goes to the cloud.
        let outcome = CloudMerge.storage(phone: ["p": "1", "x": "phone"], cloud: ["c": "1", "x": "cloud"], base: [:])
        XCTAssertEqual(outcome.merged, ["p": "1", "c": "1", "x": "cloud"])
    }

    func db(_ name: String, stores: [(String, [Int])]) -> CloudJSON {
        return CloudJSON(any: ["name": name, "version": 1, "stores": stores.map { store in
            ["name": store.0, "keyPath": "id", "autoIncrement": false, "indexes": [Any](), "records": store.1.map { ["k": $0, "v": ["id": $0]] }] as [String: Any]
        }])
    }

    func testIndexedDBPerStore() {
        let synced = [self.db("app", stores: [("todos", [1, 2]), ("settings", [1])])]
        let base = CloudMerge.storeHashes(synced.map { $0 })
        XCTAssertEqual(base.count, 2)
        // The cloud changed todos only.
        let cloud = [self.db("app", stores: [("todos", [1, 2, 3]), ("settings", [1])])]
        let outcome = CloudMerge.indexedDB(cloud: cloud, base: base)
        XCTAssertEqual(outcome.tookCloud, [CloudMerge.storeKey(db: "app", store: "todos")])
        XCTAssertEqual(outcome.keptPhone, [CloudMerge.storeKey(db: "app", store: "settings")])
        XCTAssertEqual(outcome.write.count, 1)
        XCTAssertEqual(outcome.write.first?["stores"]?.arrayValue?.count, 1)
        XCTAssertEqual(outcome.write.first?["stores"]?.arrayValue?.first?["name"], .string("todos"))
        // Nothing changed: nothing written.
        XCTAssertTrue(CloudMerge.indexedDB(cloud: synced, base: base).write.isEmpty)
        // A new database in the cloud is written whole.
        XCTAssertEqual(CloudMerge.indexedDB(cloud: [self.db("new", stores: [("s", [1])])], base: base).write.count, 1)
    }

    func testCookieCodec() {
        let encoded: [String: Any] = ["name": "__Host-sid", "value": "v", "domain": ".github.com", "path": "/", "secure": false, "httpOnly": true, "session": false, "expires": Date().timeIntervalSince1970.rounded() + 86400.0 * 30, "sameSite": "lax", "partition": "https://top.example"]
        let cookie = CloudCookieCodec.decode(encoded)!
        XCTAssertEqual(cookie.domain, "github.com", "__Host- is host-only")
        XCTAssertTrue(cookie.isSecure, "__Host- is secure")
        XCTAssertTrue(cookie.isHTTPOnly)
        XCTAssertEqual(cookie.sameSitePolicy, .sameSiteLax)
        XCTAssertEqual(cookie.expiresDate?.timeIntervalSince1970 ?? 0, (encoded["expires"] as? Double) ?? 0, accuracy: 1.0)
        let again = CloudCookieCodec.encode(cookie)
        XCTAssertEqual(again["httpOnly"] as? Bool, true)
        XCTAssertEqual(again["value"] as? String, "v")
        XCTAssertEqual(again["hostOnly"] as? Bool, true)
        let session = CloudCookieCodec.decode(["name": "s", "value": "1", "domain": "a.example", "session": true, "expires": 1.0])!
        XCTAssertTrue(session.isSessionOnly)
        XCTAssertNil(CloudCookieCodec.decode(["name": "s"]))
    }
}
