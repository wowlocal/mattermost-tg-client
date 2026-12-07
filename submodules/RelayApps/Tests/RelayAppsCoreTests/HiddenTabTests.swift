import XCTest
import WebKit
@testable import RelayAppsCore

/// The hidden tab (`relay.browse`) and its debugging (docs/relay-agent-browser.md, "Native helpers" and "Debugging an
/// app's data refresh"): sessions, bot checks, the activity log, the debug report, and snapshots that may browse.
@MainActor
final class HiddenTabTests: XCTestCase {
    private func parse(_ extra: [String: Any]) -> RelayAppNative.ParsedBrowse {
        var descriptor: [String: Any] = ["url": "https://www.ozon.ru/product/x-5812004429/", "fn": "() => 1"]
        for (key, value) in extra {
            descriptor[key] = value
        }
        return RelayAppNative.parseBrowse(descriptor)
    }

    private func error(_ response: RelayAppPage.Response) -> [String: Any] {
        return (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
    }

    // MARK: Sessions

    func testSessionDefaultsToThePersonsBrowserSession() {
        guard case let .success(request) = self.parse([:]) else {
            return XCTFail("parse failed")
        }
        XCTAssertEqual(request.session, .shared)
        guard case let .success(null) = self.parse(["session": NSNull()]) else {
            return XCTFail("parse failed")
        }
        XCTAssertEqual(null.session, .shared)
    }

    func testIsolatedSessionIsTheOptOut() {
        guard case let .success(request) = self.parse(["session": "isolated"]) else {
            return XCTFail("parse failed")
        }
        XCTAssertEqual(request.session, .isolated)
    }

    func testAnUnknownSessionIsRefused() {
        for value: Any in ["private", "", 1, true] {
            guard case let .failure(response) = self.parse(["session": value]) else {
                return XCTFail("\(value) accepted")
            }
            XCTAssertEqual(self.error(response)["error"] as? String, "bad_args")
            XCTAssertTrue((self.error(response)["message"] as? String ?? "").contains("isolated"))
        }
    }

    func testWaitForFromADebugCommand() {
        XCTAssertEqual(RelayAppNative.waitForDescriptor("[data-widget=\"webMobPriceCompact\"]") as? [String: String], ["selector": "[data-widget=\"webMobPriceCompact\"]"])
        XCTAssertEqual(RelayAppNative.waitForDescriptor("() => !!document.querySelector('h1')") as? [String: String], ["fn": "() => !!document.querySelector('h1')"])
        XCTAssertEqual(RelayAppNative.waitForDescriptor("function readOffer(doc) { return 1 }")["fn"] as? String, "function readOffer(doc) { return 1 }")
        XCTAssertEqual(RelayAppNative.waitForDescriptor("async () => 1")["fn"] as? String, "async () => 1")
        XCTAssertEqual(RelayAppNative.waitForDescriptor("doc => 1")["fn"] as? String, "doc => 1")
        XCTAssertEqual(RelayAppNative.waitForDescriptor("h1.title")["selector"] as? String, "h1.title")
    }

    // MARK: Bot checks

    func testChallengeBlockers() {
        // Ozon's check while it runs: a 403 with a short page.
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 403, textLength: 120, wording: false, captchaFrames: 0), ["challenge"])
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 429, textLength: 0, wording: false, captchaFrames: 0), ["challenge"])
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 200, textLength: 400, wording: true, captchaFrames: 0), ["challenge"])
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 200, textLength: 40000, wording: false, captchaFrames: 1), ["challenge", "captcha"])
        // The product page itself: long, 200; a long page that mentions a captcha is content.
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 200, textLength: 40000, wording: false, captchaFrames: 0), [])
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 200, textLength: 40000, wording: true, captchaFrames: 0), [])
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 403, textLength: 40000, wording: false, captchaFrames: 0), [])
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: nil, textLength: 10, wording: false, captchaFrames: 0), [])
        XCTAssertEqual(RelayAppNative.challengeBlockers(status: 404, textLength: 10, wording: false, captchaFrames: 0), [])
        XCTAssertGreaterThanOrEqual(RelayAppNative.challengePersistence, 5.0)
    }

    // MARK: Activity log

    private func temporaryDirectory(apps: [String]) -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hidden-tab-tests-\(UUID().uuidString)", isDirectory: true)
        for app in apps {
            try? FileManager.default.createDirectory(at: directory.appendingPathComponent(app, isDirectory: true), withIntermediateDirectories: true)
        }
        return directory
    }

    func testTheLogNeverKeepsAQueryOrAFragment() {
        XCTAssertEqual(RelayAppActivityLog.redact("https://www.ozon.ru/product/x-5812004429/?sh=HujQObvLhQ&token=abc#price"), "https://www.ozon.ru/product/x-5812004429/")
        XCTAssertEqual(RelayAppActivityLog.redact("https://user:secret@example.com:8443/a/b?c=d"), "https://example.com:8443/a/b")
        XCTAssertEqual(RelayAppActivityLog.redact("not a url?x=1"), "not a url")
        let entry = RelayAppActivityLog.Entry(kind: "fetch", origin: "widget", url: "https://api.example.com/v1/me?access_token=SECRET", status: 401, code: "http_401")
        XCTAssertFalse("\(entry.json)".contains("SECRET"))
        XCTAssertEqual(entry.json["url"] as? String, "https://api.example.com/v1/me")
    }

    func testTheLogKeepsTheLastFiftyAndSurvivesARelaunch() {
        let directory = self.temporaryDirectory(apps: ["new-year"])
        let log = RelayAppActivityLog(directory: directory)
        for index in 0 ..< 60 {
            log.append(RelayAppActivityLog.Entry(at: Int64(index), kind: index % 2 == 0 ? "browse" : "fetch", origin: "app", url: "https://www.ozon.ru/p/\(index)", status: 403, code: index % 2 == 0 ? "wait_timeout" : "http_403", ms: index), app: "new-year")
        }
        XCTAssertEqual(log.entries(app: "new-year").count, RelayAppActivityLog.limit)
        XCTAssertEqual(log.entries(app: "new-year").first?.at, 10)
        XCTAssertEqual(log.entries(app: "new-year", last: 3).map(\.at), [57, 58, 59])
        XCTAssertEqual(log.entries(app: "new-year", since: 55).count, 5)
        let relaunched = RelayAppActivityLog(directory: directory)
        XCTAssertEqual(relaunched.entries(app: "new-year"), log.entries(app: "new-year"))
        relaunched.clear(app: "new-year")
        XCTAssertTrue(relaunched.entries(app: "new-year").isEmpty)
        XCTAssertTrue(RelayAppActivityLog(directory: directory).entries(app: "new-year").isEmpty)
    }

    func testAnAppWithoutAFolderIsLoggedInMemoryOnly() {
        let directory = self.temporaryDirectory(apps: [])
        let log = RelayAppActivityLog(directory: directory)
        log.append(RelayAppActivityLog.Entry(kind: "browse", origin: "debug", code: "ok"), app: "_debug")
        XCTAssertEqual(log.entries(app: "_debug").count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("_debug").path))
    }

    func testLogLinesAndFieldsAreCapped() {
        let entry = RelayAppActivityLog.Entry(kind: "log", origin: "app", code: "ok", title: String(repeating: "t", count: 300), message: String(repeating: "m", count: 900), text: String(repeating: "x", count: 2000), level: "warn")
        XCTAssertLessThanOrEqual((entry.title ?? "").count, 80)
        XCTAssertLessThanOrEqual((entry.message ?? "").count, 200)
        XCTAssertLessThanOrEqual((entry.text ?? "").count, 500)
    }

    // MARK: Answers and the debug report

    func testTheLogReadsAnAnswerWithoutItsValue() {
        var body = try! JSONSerialization.data(withJSONObject: ["ok": true, "url": "https://x.example/", "status": 200, "title": "X"])
        body.removeLast()
        body.append(Data(",\"value\":{\"secret\":\"in the value\"}}".utf8))
        let meta = (try? JSONSerialization.jsonObject(with: RelayAppNative.metaPrefix(body))) as? [String: Any]
        XCTAssertEqual(meta?["status"] as? Int, 200)
        XCTAssertNil(meta?["value"])
        let failure = RelayAppNative.failure(200, "wait_timeout", "no")
        XCTAssertEqual((try? JSONSerialization.jsonObject(with: RelayAppNative.metaPrefix(failure.body)) as? [String: Any])?["error"] as? String, "wait_timeout")
    }

    func testDebugReportOfTheElkaFailure() {
        let trace = RelayAppNative.BrowseTrace()
        trace.phase = "wait"
        trace.loadMs = 4100
        trace.settleMs = 900
        trace.waitMs = 15000
        trace.waitForMatched = false
        let answer: [String: Any] = ["ok": false, "error": "wait_timeout", "message": "waitFor never returned a truthy value within the timeout", "url": "https://www.ozon.ru/product/x-5812004429/?sh=HujQObvLhQ", "status": 200, "title": "Елка искусственная 150 см", "blockers": [String](), "session": "shared", "phase": "wait", "ms": 20000]
        let report = RelayAppNative.debugReport(answer: answer, trace: trace, requestURL: "https://www.ozon.ru/product/x-5812004429/", finalURL: nil, text: "Похожие 2 528 ₽", console: [["level": "error", "text": "uncaught: x"]], cookiesBefore: ["__Secure-ab", "abt_data"], cookiesAfter: ["__Secure-ab", "abt_data", "xcid"], totalMs: 20100)
        XCTAssertEqual(report["outcome"] as? String, "wait_timeout")
        XCTAssertEqual(report["status"] as? Int, 200)
        XCTAssertEqual(report["phase"] as? String, "wait")
        XCTAssertEqual(report["wait_for_matched"] as? Bool, false)
        XCTAssertEqual((report["timings"] as? [String: Any])?["load_ms"] as? Int, 4100)
        let cookies = report["cookies"] as? [String: Any]
        XCTAssertEqual(cookies?["host"] as? String, "www.ozon.ru")
        XCTAssertEqual((cookies?["before"] as? [String: Any])?["count"] as? Int, 2)
        XCTAssertEqual((cookies?["after"] as? [String: Any])?["names"] as? [String], ["__Secure-ab", "abt_data", "xcid"])
        XCTAssertNil(report["value"])
    }

    func testDebugReportOfASuccessKeepsTheValueShort() {
        let trace = RelayAppNative.BrowseTrace()
        trace.waitForMatched = true
        let answer: [String: Any] = ["ok": true, "url": "https://x.example/", "status": 200, "title": "X", "session": "isolated", "value": ["rub": 2528, "long": String(repeating: "y", count: 6000)]]
        let report = RelayAppNative.debugReport(answer: answer, trace: trace, requestURL: "https://x.example/", finalURL: nil, text: "", console: [], cookiesBefore: nil, cookiesAfter: [], totalMs: 10)
        XCTAssertEqual(report["outcome"] as? String, "ok")
        XCTAssertEqual(report["session"] as? String, "isolated")
        XCTAssertNil(report["message"])
        XCTAssertLessThanOrEqual((report["value"] as? String ?? "").count, 4001)
        XCTAssertTrue((report["value"] as? String ?? "").contains("\"rub\":2528"))
        XCTAssertEqual(((report["cookies"] as? [String: Any])?["before"] as? [String: Any])?["count"] as? Int, 0)
    }

    func testCookieNamesOnlyNeverValues() async {
        let store = WKWebsiteDataStore.nonPersistent()
        let cookie = HTTPCookie(properties: [.domain: ".ozon.ru", .path: "/", .name: "__Secure-access-token", .value: "VALUE-THAT-MUST-NOT-LEAK", .secure: "TRUE"])!
        await store.httpCookieStore.setCookie(cookie)
        let other = HTTPCookie(properties: [.domain: "example.com", .path: "/", .name: "elsewhere", .value: "x"])!
        await store.httpCookieStore.setCookie(other)
        let names = await RelayAppNative.cookieNames(store: store, url: URL(string: "https://www.ozon.ru/product/1/")!)
        XCTAssertEqual(names, ["__Secure-access-token"])
        XCTAssertFalse("\(RelayAppNative.cookieSummary(names))".contains("VALUE-THAT-MUST-NOT-LEAK"))
    }

    func testCookieValuesAreScrubbedFromWhatABotReads() async {
        let store = WKWebsiteDataStore.nonPersistent()
        await store.httpCookieStore.setCookie(HTTPCookie(properties: [.domain: ".ozon.ru", .path: "/", .name: "xcid", .value: "cb42ebecaeb0d91a565e5047a10dd29a"])!)
        await store.httpCookieStore.setCookie(HTTPCookie(properties: [.domain: ".ozon.ru", .path: "/", .name: "enc", .value: "a%3Db%3Dcdef"])!)
        await store.httpCookieStore.setCookie(HTTPCookie(properties: [.domain: ".ozon.ru", .path: "/", .name: "n", .value: "1"])!)
        let secrets = await RelayAppNative.cookieValues(store: store, urls: [URL(string: "https://www.ozon.ru/product/1/")!])
        XCTAssertEqual(Set(secrets), ["cb42ebecaeb0d91a565e5047a10dd29a", "a%3Db%3Dcdef", "a=b=cdef"])
        let trace = RelayAppNative.BrowseTrace()
        let answer: [String: Any] = ["ok": true, "url": "https://www.ozon.ru/?x=cb42ebecaeb0d91a565e5047a10dd29a", "title": "t", "status": 200, "value": ["seen": "a=b=cdef"]]
        let report = RelayAppNative.debugReport(answer: answer, trace: trace, requestURL: "https://www.ozon.ru/", finalURL: nil, text: "xcid=cb42ebecaeb0d91a565e5047a10dd29a",
                                                console: [["level": "log", "text": "--DEBUG_INFO-- {\"xcid\":\"cb42ebecaeb0d91a565e5047a10dd29a\"}"]], cookiesBefore: ["xcid"], cookiesAfter: ["xcid"], totalMs: 1, secrets: secrets)
        let raw = "\(report)"
        XCTAssertFalse(raw.contains("cb42ebecaeb0d91a565e5047a10dd29a"))
        XCTAssertFalse(raw.contains("a=b=cdef"))
        XCTAssertEqual(report["text"] as? String, "xcid=[cookie]")
        XCTAssertTrue((report["value"] as? String ?? "").contains("[cookie]"))
        // A short value ("1") is not scrubbed: it would blank out every digit 1 in the text.
        XCTAssertEqual(RelayAppNative.scrub("1 item", secrets: secrets), "1 item")
    }

    // MARK: Snapshots

    func testASnapshotMayBrowseOnlyWhenTheBotAsked() {
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/browse", body: nil))
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/browse", body: nil, allowsBrowse: true))
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/browse/close", body: nil, allowsBrowse: true))
        // relay.agent stays refused either way; relay.log is always fine.
        let tell = try! JSONSerialization.data(withJSONObject: ["op": "tell"])
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: tell, allowsBrowse: true))
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/log", body: nil))
        XCTAssertTrue(RelayAppSchemeHandler.nativePaths.contains("/__relay/log"))
    }

    func testRelayLogLinesGoToTheAppsLog() async {
        let native = RelayAppNative()
        var request = URLRequest(url: URL(string: "relayapp://new-year/__relay/log")!)
        request.httpMethod = "POST"
        request.httpBody = try! JSONSerialization.data(withJSONObject: ["level": "warn", "text": "Ozon: HTTP 403, trying the hidden tab"])
        let response = await native.respond(appId: "new-year", path: "/__relay/log", request: request, origin: "widget")
        XCTAssertEqual(response.status, 200)
        let entry = native.activity.entries(app: "new-year").last
        XCTAssertEqual(entry?.kind, "log")
        XCTAssertEqual(entry?.level, "warn")
        XCTAssertEqual(entry?.origin, "widget")
        XCTAssertEqual(entry?.text, "Ozon: HTTP 403, trying the hidden tab")
    }

    func testAnInvalidBrowseIsLoggedWithItsCode() async {
        let native = RelayAppNative()
        let response = await native.browse(appId: "new-year", descriptor: ["url": "https://x.example/", "fn": "() => 1", "session": "private"], origin: "app")
        XCTAssertEqual(self.error(response)["error"] as? String, "bad_args")
        XCTAssertEqual(native.activity.entries(app: "new-year").last?.code, "bad_args")
        XCTAssertEqual(native.activity.entries(app: "new-year").last?.kind, "browse")
    }
}
