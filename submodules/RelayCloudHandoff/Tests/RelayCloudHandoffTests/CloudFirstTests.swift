import XCTest
@testable import RelayCloudHandoff

/// Cloud-first (docs/relay-cloud-first.md): the phone never pulls a cloud-first route back on its own, the page report,
/// done_url, the wire's new fields.
final class CloudFirstTests: XCTestCase {
    func testChoiceIsSeparateFromAHandOver() throws {
        let data = Data(#"{"site":"example.org","state":"cloud","epoch":7,"cloud_first":true,"tasks":[{"bot":"b","task":"t","choice":{"id":"ask-0001","message":"Mint?"}}]}"#.utf8)
        let route = try JSONDecoder().decode(CloudRoute.self, from: data)
        var routes = CloudRouteTable()
        routes.apply(route)
        XCTAssertTrue(CloudPageReport.features.contains("cloud_choice"))
        XCTAssertNil(routes.remoteTasks().first?.handover)
        XCTAssertEqual(routes.remoteTasks().first?.choice?.id, "ask-0001")
        XCTAssertFalse(CloudHandover(id: "../other", message: "x").isChoice)
        XCTAssertFalse(CloudHandover(id: "ask-0001", message: nil).isChoice)
        XCTAssertFalse(CloudHandover(id: "ask-0001", message: "x", doneURL: "*").isChoice)
    }

    func route(_ state: CloudRouteState, origin: String? = "start", cloudFirst: Bool = true, device: String = "", tasks: [CloudRouteTask] = [CloudRouteTask(bot: "b", task: "t")]) -> CloudRoute {
        return CloudRoute(site: "github.com", state: state, device: device, epoch: 3, tasks: tasks, cloudFirst: cloudFirst, origin: origin)
    }

    func testCommittedToTheCloudStays() {
        let now = Date()
        for origin in ["start", "return", "away"] {
            let r = self.route(.committed, origin: origin)
            XCTAssertTrue(r.committedToCloud)
            XCTAssertEqual(CloudFence.returnAction(route: r, deviceId: "ios-1", now: now), .stay, origin)
            XCTAssertEqual(CloudFence.returnAction(route: r, deviceId: "ios-1", now: now, personAsked: true), .bringBack(.person), origin)
            XCTAssertTrue(r.showsRemote)
        }
        // A hide commit of this phone is un-fenced as before (back within 10 s).
        let hide = self.route(.committed, origin: "hide", device: "ios-1")
        XCTAssertFalse(hide.committedToCloud)
        XCTAssertEqual(CloudFence.returnAction(route: hide, deviceId: "ios-1", now: now), .unfence)
        // Phone-first routes behave as before.
        let old = self.route(.committed, origin: "start", cloudFirst: false)
        XCTAssertEqual(CloudFence.returnAction(route: old, deviceId: "ios-1", now: now), .unfence)
    }

    func testNoIdleReturn() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let long = Int64(now.timeIntervalSince1970 * 1000) - 3_600_000
        let r = self.route(.cloud, tasks: [CloudRouteTask(bot: "b", task: "t", lastCommandAt: long)])
        XCTAssertEqual(CloudFence.returnAction(route: r, deviceId: "ios-1", now: now), .stay)
        let phoneFirst = self.route(.cloud, cloudFirst: false, tasks: [CloudRouteTask(bot: "b", task: "t", lastCommandAt: long)])
        XCTAssertEqual(CloudFence.returnAction(route: phoneFirst, deviceId: "ios-1", now: now), .bringBack(.idle))
        // A hand-over still brings the page back.
        let handover = self.route(.cloud, tasks: [CloudRouteTask(bot: "b", task: "t", handover: CloudHandover(id: "h"))])
        XCTAssertEqual(CloudFence.returnAction(route: handover, deviceId: "ios-1", now: now), .bringBack(.handover))
    }

    func testCommittedTasksAreRemote() {
        var table = CloudRouteTable()
        table.apply(self.route(.committed, origin: "start"))
        XCTAssertEqual(table.remoteTasks().map { $0.key }, ["b/t"])
        table.apply(CloudRoute(site: "github.com", state: .committed, device: "ios-1", epoch: 4, tasks: [CloudRouteTask(bot: "b", task: "t")], cloudFirst: true, origin: "hide"))
        XCTAssertEqual(table.remoteTasks().count, 0, "a hide commit's page is still here")
    }

    func testDecodesTheRoute() throws {
        let json = #"{"site":"github.com","state":"committed","device":"","epoch":5,"tasks":[],"cloud_first":true,"origin":"start","seed":true}"#
        let r = try JSONDecoder().decode(CloudRoute.self, from: Data(json.utf8))
        XCTAssertTrue(r.cloudFirst)
        XCTAssertTrue(r.seed)
        XCTAssertEqual(r.origin, "start")
        let old = try JSONDecoder().decode(CloudRoute.self, from: Data(#"{"site":"x.com","state":"cloud","epoch":1}"#.utf8))
        XCTAssertFalse(old.cloudFirst)
        XCTAssertNil(old.origin)
    }

    func testMailboxGenAndExtraSites() throws {
        let json = #"{"site":"shop.example","epoch":7,"gen":1765,"extra_sites":["idp.example"],"pages":[],"cookies":[],"origins":{},"hosts":[]}"#
        let m = try JSONDecoder().decode(CloudMailbox.self, from: Data(json.utf8))
        XCTAssertEqual(m.gen, 1765)
        XCTAssertEqual(m.filterSites("shop.example"), ["shop.example", "idp.example"])
        let f = CloudImportFilter(sites: m.filterSites("shop.example"))
        XCTAssertTrue(f.allows(cookieDomain: ".accounts.idp.example"))
        XCTAssertFalse(f.allows(cookieDomain: "ads.example"))
        let old = try JSONDecoder().decode(CloudMailbox.self, from: Data(#"{"site":"a.com","epoch":1}"#.utf8))
        XCTAssertEqual(old.gen, 0)
        XCTAssertEqual(old.filterSites("a.com"), ["a.com"])
        let suffix = try JSONDecoder().decode(CloudMailbox.self, from: Data(#"{"site":"a.com","epoch":1,"extra_sites":["github.io","co.uk"]}"#.utf8))
        XCTAssertEqual(suffix.filterSites("a.com"), ["a.com"], "a public suffix is never a cookie site")
    }

    func testReportAndRequests() throws {
        let report = CloudPageReport(pages: [CloudReportedPage(bot: "b2", task: "t", site: "z.com"), CloudReportedPage(bot: "b1", task: "t", site: "a.com"), CloudReportedPage(bot: "b1", task: "t", site: "a.com")], visibleSites: ["y.com", "", "y.com"])
        XCTAssertEqual(report.pages.map { $0.bot }, ["b1", "b2"])
        XCTAssertEqual(report.visibleSites, ["y.com"])
        XCTAssertTrue(report.features.contains("cloud_first"))
        let body = try XCTUnwrap(JSONEncoder.cloud(CloudAllowedBotsRequest(deviceId: "dev-12345678", bots: ["b1"], tasks: [], report: report)))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual((obj["pages"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(obj["visible_sites"] as? [String], ["y.com"])
        XCTAssertEqual((obj["features"] as? [String])?.contains("cloud_take_back"), true)
        let commit = try XCTUnwrap(JSONEncoder.cloud(CloudCommitRequest(deviceId: "dev-12345678", hideAt: 1, sites: [CloudCommitSite(site: "a.com", tasks: [CloudCommitTask(bot: "b1", task: "t", title: "", url: "https://a.com/", note: "The person had the page for 4s and tapped Done.")])], immediate: true, report: report)))
        let c = try XCTUnwrap(JSONSerialization.jsonObject(with: commit) as? [String: Any])
        XCTAssertEqual(c["immediate"] as? Bool, true)
        let task = ((c["sites"] as? [[String: Any]])?.first?["tasks"] as? [[String: Any]])?.first
        XCTAssertEqual(task?["note"] as? String, "The person had the page for 4s and tapped Done.")
        let seed = try XCTUnwrap(JSONEncoder.cloud(CloudSeedRequest(epoch: 3, cookies: [], appliedGen: 9)))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: seed) as? [String: Any])?["applied_gen"] as? Int, 9)
        XCTAssertNil((try JSONSerialization.jsonObject(with: seed) as? [String: Any])?["deviceProfile"])
        let mobile = CloudSeedRequest(epoch: 3, cookies: [], appliedGen: 9, deviceProfile: .object(["tz": .string("Europe/Amsterdam")]))
        let data = try XCTUnwrap(JSONEncoder.cloud(mobile))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((fields["deviceProfile"] as? [String: String])?["tz"], "Europe/Amsterdam")
        XCTAssertEqual(try JSONDecoder().decode(CloudSeedRequest.self, from: data), mobile)
    }

    func testDoneURL() {
        let u = URL(string: "https://github.com/settings/profile?tab=1")
        XCTAssertTrue(CloudDoneURL.matches("https://github.com/settings", url: u))
        XCTAssertTrue(CloudDoneURL.matches("https://github.com/settings/*", url: u))
        XCTAssertTrue(CloudDoneURL.matches("https://*.github.com/*", url: URL(string: "https://gist.github.com/x")))
        XCTAssertTrue(CloudDoneURL.matches("https://github.com/*/profile", url: u))
        XCTAssertFalse(CloudDoneURL.matches("https://github.com/login", url: u))
        XCTAssertFalse(CloudDoneURL.matches("*", url: u), "a bare * would end every hand-over")
        XCTAssertFalse(CloudDoneURL.matches("", url: u))
        XCTAssertFalse(CloudDoneURL.matches(nil, url: u))
        XCTAssertFalse(CloudDoneURL.matches("https://github.com/", url: URL(string: "about:blank")))
        XCTAssertFalse(CloudDoneURL.matches("https://evil.example/*github.com", url: u))
        // review 2, #16: no bare wildcard hosts, a prefix ends at a boundary
        XCTAssertFalse(CloudDoneURL.matches("https://*", url: u))
        XCTAssertFalse(CloudDoneURL.matches("http*", url: u))
        XCTAssertFalse(CloudDoneURL.matches("https://*/*", url: u))
        XCTAssertFalse(CloudDoneURL.matches("https://github.com", url: URL(string: "https://github.com.evil.example/settings/profile")))
        XCTAssertTrue(CloudDoneURL.matches("https://github.com", url: URL(string: "https://github.com/settings")))
        XCTAssertFalse(CloudDoneURL.matches("https://github.com/settings/prof", url: u))
        XCTAssertTrue(CloudDoneURL.matches("http://localhost:8080/done", url: URL(string: "http://localhost:8080/done?x=1")))
    }
}
