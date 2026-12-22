import XCTest
#if canImport(WebKit)
import WebKit
#endif
@testable import RelayCloudHandoff

/// The independent review of the iOS client (2026-12-06): each finding's rule, as the package states it.
final class CloudReviewFixTests: XCTestCase {
    func json(_ data: Data?) -> [String: Any] {
        return (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    func route(_ site: String, _ state: CloudRouteState, epoch: Int64, device: String = "cloud:standard", tasks: [CloudRouteTask] = [CloudRouteTask(bot: "b1", botName: "Vitalik", task: "t1")]) -> CloudRoute {
        return CloudRoute(site: site, state: state, device: device, epoch: epoch, since: 1, tier: "standard", tasks: tasks)
    }

    // MARK: 1. One holder per site

    func testSiteMovesOnlyWhenEveryTaskOnItIsCommittable() {
        let decision = CloudFence.commitBySite([
            .init(key: "b1/a", site: "github.com", verdict: .committable),
            .init(key: "b1/b", site: "github.com", verdict: .kept("you have the page")),
            .init(key: "b2/c", site: "flights.example", verdict: .committable),
            .init(key: "b2/d", site: "flights.example", verdict: .committable),
            .init(key: "b3/e", site: nil, verdict: .kept("no page")),
            .init(key: "b3/f", site: "bank.example", verdict: .kept("you keep bank.example on the phone")),
        ])
        XCTAssertEqual(decision.commit, ["flights.example": ["b2/c", "b2/d"]])
        XCTAssertEqual(decision.committedKeys, ["b2/c", "b2/d"])
        XCTAssertEqual(decision.kept["b1/b"], "you have the page")
        XCTAssertEqual(decision.kept["b1/a"], "another task on github.com stays on the phone (you have the page)")
        XCTAssertEqual(decision.kept["b3/e"], "no page")
        XCTAssertEqual(decision.kept["b3/f"], "you keep bank.example on the phone")
        XCTAssertNil(decision.kept["b2/c"])
    }

    // MARK: 4. No cleartext to the service

    func testServiceSchemes() {
        func ticket(_ url: String) -> CloudTicket {
            return CloudTicket(ticket: "v1.u.d.1.s+g", expiresAt: 0, serviceURL: url, tier: "standard")
        }
        // https and wss: always secure.
        XCTAssertEqual(ticket("https://cloud.example").socketURL?.absoluteString, "wss://cloud.example/v1/devices/ws?ticket=v1.u.d.1.s%2Bg")
        XCTAssertEqual(ticket("wss://cloud.example/").socketURL?.scheme, "wss", "a wss service is never downgraded to ws")
        XCTAssertEqual(ticket("wss://cloud.example/").serviceURL(path: "v1/mailbox/github.com")?.absoluteString, "https://cloud.example/v1/mailbox/github.com")
        XCTAssertEqual(ticket("https://cloud.example/base/").socketURL?.absoluteString, "wss://cloud.example/base/v1/devices/ws?ticket=v1.u.d.1.s%2Bg")
        XCTAssertEqual(ticket("https://cloud.example/base/").serviceURL(path: "v1/frames/a/b/c")?.absoluteString, "https://cloud.example/base/v1/frames/a/b/c")
        // Plain schemes: only on this device (the dev services).
        XCTAssertEqual(ticket("http://127.0.0.1:8975").socketURL?.absoluteString, "ws://127.0.0.1:8975/v1/devices/ws?ticket=v1.u.d.1.s%2Bg")
        XCTAssertEqual(ticket("http://127.0.0.1:8976/").serviceURL(path: "v1/mailbox/x")?.absoluteString, "http://127.0.0.1:8976/v1/mailbox/x")
        XCTAssertEqual(ticket("http://localhost:8976").socketURL?.scheme, "ws")
        XCTAssertEqual(ticket("ws://127.0.0.1:8976").serviceURL(path: "v1/x")?.scheme, "http")
        XCTAssertNil(ticket("http://cloud.example").socketURL)
        XCTAssertNil(ticket("http://cloud.example").serviceURL(path: "v1/mailbox/x"))
        XCTAssertNil(ticket("ws://10.0.0.5:8976").socketURL)
        XCTAssertNil(ticket("http://127.0.0.1.sslip.io:8976").socketURL, "a name that resolves to loopback is still a name")
        XCTAssertNil(ticket("ftp://cloud.example").socketURL)
        XCTAssertNil(ticket("cloud.example").socketURL)
        XCTAssertNil(ticket("").serviceURL(path: "v1/x"))
    }

    // MARK: 5. The merge base on disk holds hashes only

    func testMiscIsHashedInTheMirror() throws {
        let typed = "my-typed-secret-answer"
        let snapshot = CloudPageSnapshot(url: "https://app.example.com/form", origin: "https://app.example.com", localStorage: [:], sessionStorage: [:], misc: [
            "pageState": .object(["fields": .array([.object(["sel": .string("#q"), "value": .string(typed)])])]),
            "hosts": .array([.string("app.example.com")]),
        ])
        let first = CloudDelta.compute(snapshot: snapshot, mirror: CloudShadowMirror(), full: true)
        XCTAssertNotNil(first.delta["pageState"], "the wire still carries the page's state")
        let data = try JSONEncoder().encode(first.mirror)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(typed), "no typed value in the saved mirror")
        XCTAssertTrue(first.mirror.misc.values.allSatisfy { CloudMerge.isHash($0) })
        // Unchanged: nothing is sent again.
        let second = CloudDelta.compute(snapshot: snapshot, mirror: first.mirror, full: false)
        XCTAssertNil(second.delta["pageState"])
        XCTAssertTrue(second.isEmpty)
    }

    func testOldMirrorWithJSONInMiscIsHashedOnLoad() throws {
        let old = #"{"cookies": {}, "cookieValues": {}, "localStorage": {}, "sessionStorage": {}, "stores": {}, "caches": {}, "misc": {"pageState": "{\"fields\":[{\"value\":\"typed-secret\"}]}", "url": "\"https://a.example/\""}, "sizes": {}, "hosts": ["a.example"]}"#
        let mirror = try JSONDecoder().decode(CloudShadowMirror.self, from: Data(old.utf8))
        XCTAssertEqual(mirror.misc["pageState"], CloudMerge.hash(#"{"fields":[{"value":"typed-secret"}]}"#))
        XCTAssertEqual(mirror.misc["url"], CloudMerge.hash(#""https://a.example/""#))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(mirror), as: UTF8.self).contains("typed-secret"))
        XCTAssertEqual(mirror.hosts, ["a.example"])
        // A hash stays a hash.
        XCTAssertEqual(try JSONDecoder().decode(CloudShadowMirror.self, from: JSONEncoder().encode(mirror)), mirror)
        XCTAssertTrue(CloudMerge.isHash(CloudMerge.hash("x")))
        XCTAssertTrue(CloudMerge.isHash(CloudMerge.absent))
        XCTAssertFalse(CloudMerge.isHash("\"x\""))
    }

    func testMirrorHostsAreReplacedNotGrown() {
        func snapshot(_ hosts: [String]) -> CloudPageSnapshot {
            return CloudPageSnapshot(url: "https://app.example.com/", origin: "https://app.example.com", misc: ["hosts": .array(hosts.map { .string($0) })])
        }
        let first = CloudDelta.compute(snapshot: snapshot(["app.example.com", "accounts.google.com"]), mirror: CloudShadowMirror(), full: true)
        XCTAssertEqual(first.mirror.hosts, ["app.example.com", "accounts.google.com"])
        let second = CloudDelta.compute(snapshot: snapshot(["app.example.com"]), mirror: first.mirror, full: false)
        XCTAssertEqual(second.mirror.hosts, ["app.example.com"])
        XCTAssertEqual(second.delta["hosts"], .array([.string("app.example.com")]))
    }

    // MARK: 10. Epochs survive

    func testSlowerTakeBackCannotConsumeTheNextHandOver() {
        let site = "shop.example", device = "phone"
        var table = CloudRouteTable()
        var pending = CloudPendingTakeBacks()
        let old = CloudRoute(site: site, state: .phone, device: device, epoch: 32, pendingTakeback: true)
        table.apply(old)
        pending.note(old, deviceId: device, now: 100)
        XCTAssertTrue(table.ownsReturn(site: site, epoch: 32, deviceId: device))
        // A pageless restore is waiting for the cookie store. Another task opens on the same
        // site and the cloud gives it to the person before the first restore returns.
        let task = CloudRouteTask(bot: "b2", botName: "Agent", task: "new")
        for route in [self.route(site, .cloud, epoch: 35, tasks: [task]),
                      CloudRoute(site: site, state: .phone, device: device, epoch: 36, tasks: [task], pendingTakeback: true)] {
            table.apply(route)
            pending.note(route, deviceId: device, now: 200)
            XCTAssertFalse(table.ownsReturn(site: site, epoch: 32, deviceId: device))
        }
        XCTAssertTrue(table.ownsReturn(site: site, epoch: 36, deviceId: device))
        XCTAssertFalse(table.ownsReturn(site: site, epoch: 36, deviceId: "other"))
        XCTAssertEqual(pending.entry(site: site)?.adopt, 36)
        XCTAssertEqual(pending.entry(site: site)?.tasks.map(\.key), ["b2/new"])
        XCTAssertEqual(pending.due(in: table, deviceId: device), [site])
    }

    func testStaleAnswerCannotResurrectACloudRoute() {
        var table = CloudRouteTable()
        let asked = Date()
        table.apply(self.route("github.com", .cloud, epoch: 5), at: asked.addingTimeInterval(-10))
        // The site comes back (an event, after the request went out).
        XCTAssertTrue(table.apply(self.route("github.com", .phone, epoch: 7, device: "ios-1"), at: asked.addingTimeInterval(1)))
        XCTAssertNil(table.route(site: "github.com"))
        XCTAssertEqual(table.epochs["github.com"], 7)
        // The answer to the earlier request still lists it in the cloud: ignored.
        table.replaceAll([self.route("github.com", .cloud, epoch: 5)], requestedAt: asked)
        XCTAssertNil(table.route(site: "github.com"), "an older epoch never replaces a newer one")
        // Nor an event of that epoch.
        XCTAssertFalse(table.apply(self.route("github.com", .moving, epoch: 6)))
        XCTAssertNil(table.route(site: "github.com"))
        // A newer one does.
        table.replaceAll([self.route("github.com", .committed, epoch: 8, device: "ios-1")])
        XCTAssertEqual(table.route(site: "github.com")?.state, .committed)
        // The same epoch (a task-list change) still applies.
        XCTAssertTrue(table.apply(self.route("github.com", .committed, epoch: 8, device: "ios-1", tasks: [])))
        XCTAssertEqual(table.route(site: "github.com")?.tasks, [])
    }

    func testFullListDoesNotUndoANewerChange() {
        var table = CloudRouteTable()
        let asked = Date()
        // The commit's answer lands while the routes request is out.
        table.apply(self.route("flights.example", .committed, epoch: 3, device: "ios-1"), at: asked.addingTimeInterval(0.5))
        table.replaceAll([], requestedAt: asked)
        XCTAssertEqual(table.route(site: "flights.example")?.state, .committed, "the answer is older than the commit")
        // A later list without it: the phone's.
        table.replaceAll([], requestedAt: asked.addingTimeInterval(1))
        XCTAssertNil(table.route(site: "flights.example"))
        XCTAssertEqual(table.epochs["flights.example"], 3)
        // Listed phone routes count as epochs too.
        table.replaceAll([self.route("flights.example", .phone, epoch: 4, device: "ios-1")])
        XCTAssertFalse(table.apply(self.route("flights.example", .cloud, epoch: 3)))
    }

    // MARK: 11. The bots the person allowed

    func testAllowedBotsRule() {
        let bots = CloudAllowedBots.bots(allowedThisSession: ["b-session", "b-stopped", "b-ask", ""], alwaysAllowed: ["b-always", "b-ask", "b-stopped", "b-always-ask"], askNextTime: ["b-ask", "b-always-ask"], stopped: ["b-stopped"])
        XCTAssertEqual(bots, ["b-always", "b-session"])
        XCTAssertEqual(CloudAllowedBots.bots(allowedThisSession: [], alwaysAllowed: [], askNextTime: [], stopped: []), [])
        // A live task never allows its bot: it goes on through `tasks`, the bot stays out of `bots`.
        XCTAssertEqual(CloudAllowedBots.tasks(phone: ["b-stopped/a", "b1/"], cloud: ["b-stopped/b", "b1/", "", "/x"]), ["b-stopped/a", "b-stopped/b", "b1/"])
        XCTAssertEqual(CloudAllowedBots.tasks(phone: [], cloud: []), [])
    }

    func testSessionGrantTracksAllRemoteAndReturningTasks() {
        let ended = CloudAllowedBots.endedSessions(previous: ["done", "other-tab", "restore"],
                                                  current: ["other-tab", "new"], returning: ["restore"])
        XCTAssertEqual(ended, ["done"])
        XCTAssertEqual(CloudAllowedBots.bots(allowedThisSession: ["other-tab", "restore"],
                                            alwaysAllowed: ["done"], askNextTime: [], stopped: []),
                       ["done", "other-tab", "restore"])
    }

    func testAllowedBotsOnTheWire() throws {
        let commit = CloudCommitRequest(deviceId: "ios-1", hideAt: 1, sites: [], allowedBots: ["b1", "b2"])
        let object = self.json(JSONEncoder.cloud(commit))
        XCTAssertEqual(object["allowed_bots"] as? [String], ["b1", "b2"])
        XCTAssertEqual(try JSONDecoder().decode(CloudCommitRequest.self, from: JSONEncoder.cloud(commit)!), commit)
        XCTAssertEqual(try JSONDecoder().decode(CloudCommitRequest.self, from: Data(#"{"device_id": "d", "hide_at": 2}"#.utf8)).allowedBots, [])
        let update = self.json(JSONEncoder.cloud(CloudAllowedBotsRequest(deviceId: "ios-1", bots: ["b1"], tasks: ["b1/t", "b2/"])))
        XCTAssertEqual(update["device_id"] as? String, "ios-1")
        XCTAssertEqual(update["bots"] as? [String], ["b1"])
        XCTAssertEqual(update["tasks"] as? [String], ["b1/t", "b2/"])
        let withTasks = CloudCommitRequest(deviceId: "ios-1", hideAt: 1, sites: [], allowedBots: ["b1"], continueTasks: ["b2/t"])
        XCTAssertEqual(self.json(JSONEncoder.cloud(withTasks))["continue_tasks"] as? [String], ["b2/t"])
        XCTAssertEqual(try JSONDecoder().decode(CloudCommitRequest.self, from: JSONEncoder.cloud(withTasks)!), withTasks)
        XCTAssertEqual(CloudConsent(bots: ["b1"], tasks: []), CloudConsent(bots: ["b1"], tasks: []))
        XCTAssertNotEqual(CloudConsent(bots: ["b1"], tasks: []), CloudConsent(bots: ["b1"], tasks: ["b1/t"]))
        XCTAssertEqual(CloudPaths.allowedBots, "v2/cloud/allowed-bots")
    }

    // MARK: 6, 7. Pending take-backs (mailbox on launch, and when the setting goes off)

    func testPendingTakeBacks() throws {
        var pending = CloudPendingTakeBacks()
        let device = "ios-1"
        // Committed here: pending with the commit's tasks.
        pending.noteCommitted(site: "github.com", tasks: [CloudRouteTask(bot: "b1", task: "a"), CloudRouteTask(bot: "b1", task: "b")], epoch: 2, now: 100)
        var table = CloudRouteTable()
        table.apply(self.route("github.com", .committed, epoch: 2, device: device, tasks: []))
        XCTAssertEqual(pending.due(in: table, deviceId: device), [], "still committed")
        // The cloud took it over; Stop took one task off the route.
        XCTAssertTrue(pending.note(self.route("github.com", .cloud, epoch: 4, tasks: [CloudRouteTask(bot: "b1", task: "a")]), deviceId: device, now: 200))
        XCTAssertEqual(pending.entry(site: "github.com")?.tasks.map { $0.key }, ["b1/a"])
        XCTAssertEqual(pending.entry(site: "github.com")?.since, 100)
        XCTAssertEqual(pending.entry(site: "github.com")?.epoch, 2, "the hand-off's first epoch")
        // A mailbox older than the hand-off is an earlier one's.
        XCTAssertFalse(pending.entry(site: "github.com")!.accepts(mailboxEpoch: 1))
        XCTAssertTrue(pending.entry(site: "github.com")!.accepts(mailboxEpoch: 6))
        // Seen in the cloud first (an away commit): that route's epoch.
        var away = CloudPendingTakeBacks()
        away.note(self.route("x.example", .cloud, epoch: 9), deviceId: device, now: 1)
        away.note(self.route("x.example", .cloud, epoch: 11), deviceId: device, now: 2)
        XCTAssertEqual(away.entry(site: "x.example")?.epoch, 9)
        // An entry saved before epochs were kept reads 0 (accepts any mailbox).
        let legacy = try JSONDecoder().decode(CloudPendingTakeBacks.Entry.self, from: Data(#"{"tasks": [], "since": 5}"#.utf8))
        XCTAssertEqual(legacy.epoch, 0)
        // Committed by another device: not this one's.
        XCTAssertFalse(pending.note(self.route("other.example", .committed, epoch: 1, device: "android-1"), deviceId: device, now: 1))
        XCTAssertNil(pending.entry(site: "other.example"))
        // A phone route changes nothing here, but makes the site due.
        XCTAssertFalse(pending.note(self.route("github.com", .phone, epoch: 6, device: device), deviceId: device, now: 300))
        table.apply(self.route("github.com", .phone, epoch: 6, device: device))
        XCTAssertEqual(pending.due(in: table, deviceId: device), ["github.com"])
        // Held by another device: not due here.
        var elsewhere = CloudRouteTable()
        elsewhere.apply(self.route("github.com", .phone, epoch: 7, device: "android-1"))
        XCTAssertEqual(pending.due(in: elsewhere, deviceId: device), [])
        XCTAssertEqual(pending.heldElsewhere(in: elsewhere, deviceId: device), ["github.com"])
        XCTAssertEqual(pending.heldElsewhere(in: table, deviceId: device), [])
        // Back in the cloud (a newer epoch): neither.
        elsewhere.apply(self.route("github.com", .cloud, epoch: 8))
        XCTAssertEqual(pending.due(in: elsewhere, deviceId: device), [])
        XCTAssertEqual(pending.heldElsewhere(in: elsewhere, deviceId: device), [])
        // A partial restore keeps the rest; nothing left: gone.
        pending.keep(site: "github.com", tasks: [CloudRouteTask(bot: "b1", task: "a")])
        XCTAssertEqual(pending.entry(site: "github.com")?.tasks.count, 1)
        // It survives a process death.
        let decoded = try JSONDecoder().decode(CloudPendingTakeBacks.self, from: JSONEncoder().encode(pending))
        XCTAssertEqual(decoded, pending)
        pending.keep(site: "github.com", tasks: [])
        XCTAssertTrue(pending.isEmpty)
    }

    // MARK: 6. The restoring gate

    @MainActor
    func testRestoreGate() async {
        let gate = CloudRestoreGate()
        let free = await gate.wait("b1/a", timeout: 0.1)
        XCTAssertTrue(free, "no restore: no wait")
        gate.begin(["b1/a", "b1/b"])
        XCTAssertTrue(gate.isRestoring("b1/a"))
        let waiting = Task { @MainActor in await gate.wait("b1/a", timeout: 5.0) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        gate.end(["b1/a"])
        let ended = await waiting.value
        XCTAssertTrue(ended)
        XCTAssertFalse(gate.isRestoring("b1/a"))
        // Bounded: the wait runs out.
        let started = Date()
        let timedOut = await gate.wait("b1/b", timeout: 0.2)
        XCTAssertFalse(timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        // Counted: two restores of one task need two ends.
        gate.begin(["b1/b"])
        gate.end(["b1/b"])
        XCTAssertTrue(gate.isRestoring("b1/b"))
        gate.end(["b1/b"])
        XCTAssertFalse(gate.isRestoring("b1/b"))
        gate.end(["never-began"])
        XCTAssertEqual(gate.keys, [])
    }

    // MARK: cloud → phone → cloud: a give-back no device took

    func testPendingTakebackRouteFromTheWire() throws {
        let body = Data(#"{"routes": [{"site": "flights.example", "state": "phone", "device": "", "epoch": 12, "pending_takeback": true, "tasks": [{"bot": "b1", "bot_name": "Vitalik", "task": "new", "url": "https://flights.example/pay", "handover": {"id": "h1", "message": "Please pay", "index": 4}}]}, {"site": "github.com", "state": "cloud", "device": "cloud:standard", "epoch": 3}]}"#.utf8)
        let routes = try JSONDecoder().decode(CloudRoutesResponse.self, from: body).routes
        XCTAssertTrue(routes[0].pendingTakeback)
        XCTAssertEqual(routes[0].tasks.first?.handover?.id, "h1")
        XCTAssertFalse(routes[1].pendingTakeback, "absent: false")
        XCTAssertTrue(routes[0].awaitsTakeback(by: "ios-1"))
        var named = routes[0]
        named.device = "ios-1"
        XCTAssertTrue(named.awaitsTakeback(by: "ios-1"))
        XCTAssertFalse(named.awaitsTakeback(by: "android-1"), "given back to another device")
        XCTAssertFalse(routes[1].awaitsTakeback(by: "ios-1"))
        var adopted = routes[0]
        adopted.pendingTakeback = false
        XCTAssertFalse(adopted.awaitsTakeback(by: "ios-1"), "already adopted")
        // The event carries it too.
        let event = try JSONDecoder().decode(CloudRouteEnvelope.self, from: Data(#"{"route": {"site": "a.example", "state": "phone", "epoch": 2, "pending_takeback": true}}"#.utf8))
        XCTAssertTrue(event.route.pendingTakeback)
        let object = self.json(JSONEncoder.cloud(CloudAdoptedRequest(deviceId: "ios-1", site: "flights.example", epoch: 12)))
        XCTAssertEqual(object["device_id"] as? String, "ios-1")
        XCTAssertEqual(object["site"] as? String, "flights.example")
        XCTAssertEqual(object["epoch"] as? Int64, 12)
        XCTAssertEqual(CloudPaths.adopted, "v2/cloud/adopted")
    }

    func testPendingTakebackBecomesDueAndAdoptable() throws {
        let device = "ios-1"
        var pending = CloudPendingTakeBacks()
        let handover = CloudRouteTask(bot: "b1", botName: "Vitalik", task: "new", url: "https://flights.example/pay", handover: CloudHandover(id: "h1", message: "Please pay"))
        let given = CloudRoute(site: "flights.example", state: .phone, epoch: 12, tasks: [handover], pendingTakeback: true)
        XCTAssertTrue(pending.note(given, deviceId: device, now: 50))
        let entry = try XCTUnwrap(pending.entry(site: "flights.example"))
        XCTAssertEqual(entry.adopt, 12)
        XCTAssertEqual(entry.epoch, 0, "the site never left this device: any mailbox of it is this give-back's")
        XCTAssertTrue(entry.accepts(mailboxEpoch: 11))
        XCTAssertEqual(entry.tasks.first?.handover?.id, "h1")
        var table = CloudRouteTable()
        table.replaceAll([given])
        XCTAssertEqual(pending.due(in: table, deviceId: device), ["flights.example"])
        // Given back to another device: not this one's to take.
        var other = CloudPendingTakeBacks()
        var elsewhere = given
        elsewhere.device = "android-1"
        XCTAssertFalse(other.note(elsewhere, deviceId: device, now: 50))
        XCTAssertTrue(other.isEmpty)
        // An ordinary phone route adds nothing.
        XCTAssertFalse(other.note(CloudRoute(site: "x.example", state: .phone, device: device, epoch: 3), deviceId: device, now: 50))
        // A site this device committed and the cloud gave back while Relay was closed: its own epoch floor stays.
        var own = CloudPendingTakeBacks()
        own.noteCommitted(site: "flights.example", tasks: [handover], epoch: 7, now: 1)
        own.note(given, deviceId: device, now: 60)
        XCTAssertEqual(own.entry(site: "flights.example")?.epoch, 7)
        XCTAssertEqual(own.entry(site: "flights.example")?.adopt, 12)
        XCTAssertEqual(own.entry(site: "flights.example")?.since, 1)
        // Kept across a process death.
        XCTAssertEqual(try JSONDecoder().decode(CloudPendingTakeBacks.self, from: JSONEncoder().encode(own)), own)
        // Taken back, the adoption not delivered: owed, and the route listed again restores nothing again.
        own.owesAdoption(site: "flights.example", epoch: 12)
        XCTAssertFalse(own.note(given, deviceId: device, now: 70))
        XCTAssertEqual(own.entry(site: "flights.example")?.tasks, [])
        XCTAssertEqual(own.entry(site: "flights.example")?.adopt, 12)
        // A newer give-back (another epoch) is a new take-back.
        var newer = given
        newer.epoch = 15
        XCTAssertTrue(own.note(newer, deviceId: device, now: 80))
        XCTAssertEqual(own.entry(site: "flights.example")?.tasks.count, 1)
    }

    // MARK: Second review: a commit with no answer

    func testCommitOutcomeFromTheRoutes() {
        let me = "ios-1"
        XCTAssertEqual(CloudFence.commitOutcome(route: nil, deviceId: me), .notLanded)
        XCTAssertEqual(CloudFence.commitOutcome(route: self.route("a.example", .phone, epoch: 3, device: me), deviceId: me), .notLanded)
        XCTAssertEqual(CloudFence.commitOutcome(route: self.route("a.example", .committed, epoch: 4, device: me), deviceId: me), .landed)
        XCTAssertEqual(CloudFence.commitOutcome(route: self.route("a.example", .committed, epoch: 4, device: "android-1"), deviceId: me), .notLanded, "another device's commit")
        XCTAssertEqual(CloudFence.commitOutcome(route: self.route("a.example", .moving, epoch: 5), deviceId: me), .landed, "taken over since")
        XCTAssertEqual(CloudFence.commitOutcome(route: self.route("a.example", .cloud, epoch: 6), deviceId: me), .landed)
    }

    // MARK: The commit's time budget

    func testCommitBudget() {
        let hide = Date(timeIntervalSince1970: 1000)
        let budget = CloudCommitBudget(hide: hide)
        XCTAssertEqual(budget.graceEnd, hide.addingTimeInterval(1.5))
        XCTAssertEqual(budget.pagesEnd, hide.addingTimeInterval(3.5))
        XCTAssertLessThanOrEqual(CloudCommitBudget.pages, CloudCommitBudget.request)
        XCTAssertLessThanOrEqual(CloudCommitBudget.request, 4.0, "the request leaves within about 4 s of the hide")
        // Right after the grace: a full second for the settle; near the end, none.
        XCTAssertEqual(budget.settleLimit(now: hide.addingTimeInterval(1.6)), 1.0, accuracy: 0.001)
        XCTAssertEqual(budget.settleLimit(now: hide.addingTimeInterval(2.4)), 0.3, accuracy: 0.001)
        XCTAssertEqual(budget.settleLimit(now: hide.addingTimeInterval(3.3)), 0.0)
        XCTAssertEqual(budget.left(until: budget.pagesEnd, now: hide.addingTimeInterval(3.0)), 0.5, accuracy: 0.001)
        XCTAssertEqual(budget.left(until: budget.pagesEnd, now: hide.addingTimeInterval(9.0)), 0.05, accuracy: 0.001, "never below the floor")
    }

    /// The bot ended its task in the cloud: the give-back's route names no task. The take-back reopens exactly the
    /// route's tasks (none), never the tasks this device committed earlier (an orphan page would keep the site here).
    func testPendingTakebackWithNoTaskReopensNone() throws {
        let device = "ios-1"
        var pending = CloudPendingTakeBacks()
        pending.noteCommitted(site: "127.0.0.1.sslip.io", tasks: [CloudRouteTask(bot: "b1", task: "c-cookie")], epoch: 10, now: 1)
        let ended = CloudRoute(site: "127.0.0.1.sslip.io", state: .phone, epoch: 14, tasks: [], pendingTakeback: true)
        XCTAssertTrue(pending.note(ended, deviceId: device, now: 2))
        let entry = try XCTUnwrap(pending.entry(site: "127.0.0.1.sslip.io"))
        XCTAssertEqual(entry.tasks, [], "exactly the route's tasks")
        XCTAssertEqual(entry.adopt, 14)
        XCTAssertFalse(entry.owed, "the mailbox's cookies are still to apply")
        XCTAssertEqual(entry.epoch, 10, "the hand-off's floor stays")
        // A route with tasks: exactly those.
        let some = CloudRoute(site: "127.0.0.1.sslip.io", state: .phone, epoch: 15, tasks: [CloudRouteTask(bot: "b2", task: "other")], pendingTakeback: true)
        pending.note(some, deviceId: device, now: 3)
        XCTAssertEqual(pending.entry(site: "127.0.0.1.sslip.io")?.tasks.map { $0.key }, ["b2/other"])
        // Owed adoption is marked as such, and the same route does not reopen anything.
        pending.owesAdoption(site: "127.0.0.1.sslip.io", epoch: 15)
        XCTAssertEqual(pending.entry(site: "127.0.0.1.sslip.io")?.owed, true)
        XCTAssertFalse(pending.note(some, deviceId: device, now: 4))
        XCTAssertEqual(pending.entry(site: "127.0.0.1.sslip.io")?.tasks, [])
        // An entry saved before `owed` existed reads false.
        XCTAssertEqual(try JSONDecoder().decode(CloudPendingTakeBacks.Entry.self, from: Data(#"{"tasks": [], "since": 1, "adopt": 3}"#.utf8)).owed, false)
    }

    /// A take-back with no task gives the mailbox's cookies to the site's data store, filtered as ever.
    @MainActor
    func testCookiesOnlyTakeBack() async throws {
        #if canImport(WebKit)
        let store = WKWebsiteDataStore.nonPersistent()
        let mailbox = CloudMailbox(site: "127.0.0.1.sslip.io", epoch: 14, cookies: [
            CloudJSON(any: ["name": "sid", "value": "cloud", "domain": ".127.0.0.1.sslip.io", "path": "/"]),
            CloudJSON(any: ["name": "evil", "value": "x", "domain": ".sslip.io", "path": "/"]),
        ])
        let applied = await CloudTransfer.applyCookies(mailbox, mirror: nil, filter: CloudImportFilter(sites: ["127.0.0.1.sslip.io"], hosts: ["127.0.0.1.sslip.io"]), to: store.httpCookieStore)
        XCTAssertEqual(applied.cookiesSet, 1)
        XCTAssertEqual(applied.filtered, 1, "a public suffix's cookie never lands")
        let names = await store.httpCookieStore.allCookies().map { $0.name }
        XCTAssertEqual(names, ["sid"])
        #endif
    }
}
