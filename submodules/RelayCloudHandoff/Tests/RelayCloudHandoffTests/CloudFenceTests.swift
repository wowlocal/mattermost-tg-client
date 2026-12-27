import XCTest
@testable import RelayCloudHandoff

final class CloudFenceTests: XCTestCase {
    func facts(_ change: (inout CloudFence.PageFacts) -> Void = { _ in }) -> CloudFence.PageFacts {
        var facts = CloudFence.PageFacts()
        facts.site = "github.com"
        facts.synced = true
        change(&facts)
        return facts
    }

    func testCommittable() {
        let now = Date()
        XCTAssertEqual(CloudFence.committability(self.facts(), now: now), .committable)
        XCTAssertFalse(CloudFence.committability(self.facts { $0.hasLivePage = false }).isCommittable)
        XCTAssertFalse(CloudFence.committability(self.facts { $0.site = nil }).isCommittable)
        XCTAssertFalse(CloudFence.committability(self.facts { $0.personHasPage = true }).isCommittable)
        XCTAssertFalse(CloudFence.committability(self.facts { $0.questionUp = true }).isCommittable)
        XCTAssertFalse(CloudFence.committability(self.facts { $0.inTransit = true }).isCommittable)
        XCTAssertFalse(CloudFence.committability(self.facts { $0.hasPopupStack = true }).isCommittable)
        XCTAssertFalse(CloudFence.committability(self.facts { $0.isAppOrWidget = true }).isCommittable)
        XCTAssertEqual(CloudFence.committability(self.facts { $0.keptOnPhone = true }), .kept("you keep github.com on the phone"))
        XCTAssertEqual(CloudFence.committability(self.facts { $0.overBudget = "too much page data (over 2 MB)" }), .kept("too much page data (over 2 MB)"))
        XCTAssertFalse(CloudFence.committability(self.facts { $0.synced = false }).isCommittable)
        // A refusal is remembered 24 hours.
        XCTAssertEqual(CloudFence.committability(self.facts { $0.refusedAt = now.addingTimeInterval(-3600) }, now: now), .kept("the site wouldn't continue in the cloud"))
        XCTAssertEqual(CloudFence.committability(self.facts { $0.refusedAt = now.addingTimeInterval(-25 * 3600) }, now: now), .committable)
    }

    func route(_ state: CloudRouteState, device: String = "ios-1", tasks: [CloudRouteTask] = [CloudRouteTask(bot: "b", task: "t", lastCommandAt: nil)], since: Int64? = nil) -> CloudRoute {
        return CloudRoute(site: "github.com", state: state, device: device, epoch: 3, since: since, tasks: tasks)
    }

    func testReturnAction() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        XCTAssertEqual(CloudFence.returnAction(route: nil, deviceId: "ios-1", now: now), .resumeHere)
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.phone), deviceId: "ios-1", now: now), .resumeHere)
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.phone, device: "ios-2"), deviceId: "ios-1", now: now), .elsewhere)
        // Back within 10 s (or no need yet): simply un-fenced.
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.committed), deviceId: "ios-1", now: now), .unfence)
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.committed, device: "ios-2"), deviceId: "ios-1", now: now), .elsewhere)
        // Moving: wait for it to land, unless the person asked.
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.moving, device: "cloud:reliable"), deviceId: "ios-1", now: now), .stay)
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.moving, device: "cloud:reliable"), deviceId: "ios-1", now: now, personAsked: true), .bringBack(.person))
        // In the cloud: a working agent stays there (opening Relay to answer a chat does not pull it back)…
        let working = [CloudRouteTask(bot: "b", task: "t", lastCommandAt: ms - 20_000)]
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.cloud, device: "cloud:reliable", tasks: working), deviceId: "ios-1", now: now), .stay)
        // …until Bring back, a hand-over, the task's end, or 180 s without a command.
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.cloud, device: "cloud:reliable", tasks: working), deviceId: "ios-1", now: now, personAsked: true), .bringBack(.person))
        let handover = [CloudRouteTask(bot: "b", task: "t", handover: CloudHandover(id: "h"), lastCommandAt: ms - 1000)]
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.cloud, device: "cloud:reliable", tasks: handover), deviceId: "ios-1", now: now), .bringBack(.handover))
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.cloud, device: "cloud:reliable", tasks: []), deviceId: "ios-1", now: now), .bringBack(.taskEnd))
        let idle = [CloudRouteTask(bot: "b", task: "t", lastCommandAt: ms - 181_000), CloudRouteTask(bot: "b", task: "u", lastCommandAt: ms - 200_000)]
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.cloud, device: "cloud:reliable", tasks: idle), deviceId: "ios-1", now: now), .bringBack(.idle))
        // The newest command of the site's tasks counts.
        let mixed = [CloudRouteTask(bot: "b", task: "t", lastCommandAt: ms - 179_000), CloudRouteTask(bot: "b", task: "u", lastCommandAt: ms - 500_000)]
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.cloud, device: "cloud:reliable", tasks: mixed), deviceId: "ios-1", now: now), .stay)
        // No command yet: the route's since counts.
        let fresh = [CloudRouteTask(bot: "b", task: "t")]
        XCTAssertEqual(CloudFence.returnAction(route: self.route(.cloud, device: "cloud:reliable", tasks: fresh, since: ms - 200_000), deviceId: "ios-1", now: now), .bringBack(.idle))
    }

    func testSocketFence() {
        let t0 = Date(timeIntervalSince1970: 100)
        // Up, or nothing synced: nothing.
        XCTAssertEqual(CloudFence.socketAction(socketDownSince: nil, now: t0, hasSyncedPages: true, fencedBySocket: false, routesChecked: false), .none)
        XCTAssertEqual(CloudFence.socketAction(socketDownSince: t0, now: t0.addingTimeInterval(5), hasSyncedPages: false, fencedBySocket: false, routesChecked: false), .none)
        // Down under 2 s: nothing; at 2 s: fence.
        XCTAssertEqual(CloudFence.socketAction(socketDownSince: t0, now: t0.addingTimeInterval(1.9), hasSyncedPages: true, fencedBySocket: false, routesChecked: false), .none)
        XCTAssertEqual(CloudFence.socketAction(socketDownSince: t0, now: t0.addingTimeInterval(2.0), hasSyncedPages: true, fencedBySocket: false, routesChecked: false), .fence)
        // Fenced: ask who holds the sites, once.
        XCTAssertEqual(CloudFence.socketAction(socketDownSince: t0, now: t0.addingTimeInterval(2.5), hasSyncedPages: true, fencedBySocket: true, routesChecked: false), .checkRoutes)
        XCTAssertEqual(CloudFence.socketAction(socketDownSince: t0, now: t0.addingTimeInterval(3), hasSyncedPages: true, fencedBySocket: true, routesChecked: true), .none)
        // Resumed after the plugin said the phone: no new fence until the socket is back and down again.
        XCTAssertEqual(CloudFence.socketAction(socketDownSince: t0, now: t0.addingTimeInterval(30), hasSyncedPages: true, fencedBySocket: false, routesChecked: true), .none)
    }

    func testRuleList() throws {
        let rules = try JSONSerialization.jsonObject(with: Data(CloudFence.blockEverythingRules.utf8)) as? [[String: Any]]
        XCTAssertEqual((rules?.first?["trigger"] as? [String: Any])?["url-filter"] as? String, ".*")
        XCTAssertEqual((rules?.first?["action"] as? [String: Any])?["type"] as? String, "block")
    }
}

final class CloudRoutesTests: XCTestCase {
    func route(_ site: String, _ state: CloudRouteState, epoch: Int64, device: String = "cloud:reliable", tasks: [CloudRouteTask] = [CloudRouteTask(bot: "b1", botName: "Vitalik", task: "flights", title: "flights")]) -> CloudRoute {
        return CloudRoute(site: site, state: state, device: device, epoch: epoch, since: epoch, tier: "reliable", tasks: tasks)
    }

    func testTable() {
        var table = CloudRouteTable()
        table.replaceAll([self.route("github.com", .cloud, epoch: 5), self.route("a.example", .phone, epoch: 2, device: "ios-1")])
        XCTAssertEqual(table.routes.count, 1, "a phone route is the same as none")
        XCTAssertNotNil(table.route(for: URL(string: "https://api.github.com/x")!))
        // An older event is ignored; a newer one replaces.
        XCTAssertFalse(table.apply(self.route("github.com", .moving, epoch: 4)))
        XCTAssertEqual(table.route(site: "github.com")?.state, .cloud)
        XCTAssertTrue(table.apply(self.route("github.com", .phone, epoch: 6, device: "ios-1")))
        XCTAssertNil(table.route(site: "github.com"))
        XCTAssertTrue(table.apply(self.route("b.example", .committed, epoch: 1, device: "ios-1")))
        XCTAssertTrue(table.remoteTasks().isEmpty, "committed here: the page is still on this phone (fenced)")
        XCTAssertNotNil(table.lease(site: "b.example", deviceId: "ios-1"), "a committed site waits")
        XCTAssertNil(table.lease(site: "c.example", deviceId: "ios-1"))
    }

    func testRemoteTasks() {
        var table = CloudRouteTable()
        table.replaceAll([
            self.route("github.com", .cloud, epoch: 2, tasks: [CloudRouteTask(bot: "b1", botName: "Vitalik", task: "pr", title: "review"), CloudRouteTask(bot: "b2", botName: "Ada", task: "")]),
            self.route("flights.example", .moving, epoch: 1),
            self.route("x.example", .committed, epoch: 1, device: "ios-1"),
        ])
        let remote = table.remoteTasks()
        XCTAssertEqual(remote.map { $0.key }, ["b1/flights", "b1/pr", "b2/"])
        XCTAssertEqual(remote.first?.label, "Vitalik · flights")
        XCTAssertEqual(remote.last?.label, "Ada")
        XCTAssertEqual(table.remoteTask(key: "b1/pr")?.site, "github.com")
        XCTAssertEqual(table.cloudSites, ["flights.example", "github.com"])
    }

    func testStatusLine() {
        XCTAssertEqual(CloudStatusLine.text(on: false, unreachable: false, cloudSites: []), "Off")
        XCTAssertEqual(CloudStatusLine.text(on: true, unreachable: false, cloudSites: []), "On · nothing in the cloud")
        XCTAssertEqual(CloudStatusLine.text(on: true, unreachable: false, cloudSites: ["github.com", "flights.example"]), "On · 2 pages in the cloud (github.com, flights.example)")
        XCTAssertEqual(CloudStatusLine.text(on: true, unreachable: true, cloudSites: []), "Cloud unreachable · pages stay on the phone")
        XCTAssertEqual(CloudStatusLine.text(on: true, unreachable: false, cloudSites: ["github.com", "flights.example"], russian: true), "Вкл. · в облаке 2 страницы (github.com, flights.example)")
        XCTAssertEqual(CloudStatusLine.text(on: false, unreachable: false, cloudSites: [], russian: true), "Выкл.")
        let board = CloudHandoffStatusBoard()
        var seen: [String] = []
        let observation = board.observe { _, status in seen.append(status.line) }
        board.set(.init(on: true), account: "1")
        board.set(.init(on: true), account: "1")
        board.set(.init(on: false), account: "1")
        XCTAssertEqual(seen, ["On · nothing in the cloud", "Off"])
        observation.cancel()
        board.set(.init(on: true), account: "1")
        XCTAssertEqual(seen.count, 2)
    }
}
