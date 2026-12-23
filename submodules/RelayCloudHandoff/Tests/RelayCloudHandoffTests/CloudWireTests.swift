import XCTest
@testable import RelayCloudHandoff

final class CloudWireTests: XCTestCase {
    func json(_ data: Data?) -> [String: Any] {
        return (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    func testConfigFromV2Config() {
        let body = Data(#"{"version": "0.16.0", "features": ["tasks", "cloud_handoff"], "cloud": {"available": true, "allowed": true, "auto_on": false, "tiers": ["standard", "reliable"], "standard_runs_commands": false}}"#.utf8)
        let config = CloudConfig.decode(configBody: body)
        XCTAssertEqual(config, CloudConfig(available: true, allowed: true, autoOn: false, tiers: ["standard", "reliable"], standardRunsCommands: false))
        // A plugin before 0.16.0: no cloud.
        XCTAssertNil(CloudConfig.decode(configBody: Data(#"{"version": "0.15.0"}"#.utf8)))
    }

    func testSettingsRoundTrip() throws {
        let body = Data(#"{"enabled": false, "tier": "auto", "kept_on_phone": ["bank.example"], "admin_on": false, "set_by_person": false}"#.utf8)
        var settings = try JSONDecoder().decode(CloudSettings.self, from: body)
        XCTAssertEqual(settings.keptOnPhone, ["bank.example"])
        XCTAssertEqual(settings.tier, .auto)
        settings.tier = .reliable
        let again = try JSONDecoder().decode(CloudSettings.self, from: JSONEncoder.cloud(settings)!)
        XCTAssertEqual(again, settings)
        // Unknown tier, missing keys: defaults.
        let lenient = try JSONDecoder().decode(CloudSettings.self, from: Data(#"{"tier": "turbo"}"#.utf8))
        XCTAssertEqual(lenient, CloudSettings())
        // PUT leaves out what it does not change.
        let put = self.json(JSONEncoder.cloud(CloudSettingsUpdate(enabled: true)))
        XCTAssertEqual(put.count, 1)
        XCTAssertEqual(put["enabled"] as? Bool, true)
        let put2 = self.json(JSONEncoder.cloud(CloudSettingsUpdate(tier: .standard, keptOnPhone: ["a.example"])))
        XCTAssertEqual(put2["tier"] as? String, "standard")
        XCTAssertEqual(put2["kept_on_phone"] as? [String], ["a.example"])
    }

    func testEngineFromSettingsSurvivesAutoCache() throws {
        let settings = try JSONDecoder().decode(CloudSettings.self, from: Data(#"{"tier":"auto","resolved_tier":"standard"}"#.utf8))
        XCTAssertEqual(settings.tier, .auto)
        XCTAssertEqual(settings.effectiveTier, .standard)
        let cache = CloudSettingsCache(settings: settings)
        let stored = try JSONDecoder().decode(CloudSettingsCache.self, from: JSONEncoder().encode(cache))
        XCTAssertEqual(stored.settings.effectiveTier, .standard)
        XCTAssertEqual(CloudSettings(tier: .reliable).effectiveTier, .reliable)
    }

    func testSettingsCache() throws {
        var cache = CloudSettingsCache(settings: CloudSettings(enabled: true), config: CloudConfig(available: true, allowed: true), savedAt: 1)
        XCTAssertTrue(cache.isOn)
        cache.config?.allowed = false
        XCTAssertFalse(cache.isOn)
        cache.config = nil
        XCTAssertFalse(cache.isOn)
        let decoded = try JSONDecoder().decode(CloudSettingsCache.self, from: JSONEncoder().encode(cache))
        XCTAssertEqual(decoded, cache)
        XCTAssertEqual(try JSONDecoder().decode(CloudSettingsCache.self, from: Data("{}".utf8)), CloudSettingsCache())
    }

    func testTicket() throws {
        let body = Data(#"{"ticket": "v1.u1.ios-abc.1796500600000.c2lnbmF0dXJl", "expires_at": 1796500600000, "service_url": "http://127.0.0.1:8976/", "tier": "reliable"}"#.utf8)
        let ticket = try JSONDecoder().decode(CloudTicket.self, from: body)
        XCTAssertEqual(ticket.socketURL?.absoluteString, "ws://127.0.0.1:8976/v1/devices/ws?ticket=v1.u1.ios-abc.1796500600000.c2lnbmF0dXJl")
        XCTAssertEqual(ticket.renewAt().timeIntervalSince1970, 1796500600.0 - 120.0, accuracy: 0.001)
        XCTAssertEqual(ticket.serviceURL(path: "v1/mailbox/github.com")?.absoluteString, "http://127.0.0.1:8976/v1/mailbox/github.com")
        let secure = CloudTicket(ticket: "t", expiresAt: 0, serviceURL: "https://cloud.example", tier: "standard")
        XCTAssertEqual(secure.socketURL?.scheme, "wss")
        XCTAssertEqual(self.json(JSONEncoder.cloud(CloudTicketRequest(deviceId: "ios-1")))["device_id"] as? String, "ios-1")
    }

    func testReturnOwnerRequiresAnAuthoritativeResponse() throws {
        for raw in ["{}", #"{"routes":null}"#, #"{"routes":"not a list"}"#,
                    #"{"routes":[{}]}"#, #"{"routes":[{"site":"a.com","state":"cloud","epoch":null}]}"#,
                    #"{"routes":[{"site":"a.com","state":"invalid","epoch":1}]}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(CloudRoutesResponse.self, from: Data(raw.utf8)))
        }
        let raw = #"{"routes":[{"site":"example.org","state":"cloud","epoch":6,"return_wait":"pc-person-1"}]}"#
        let routes = try JSONDecoder().decode(CloudRoutesResponse.self, from: Data(raw.utf8))
        XCTAssertEqual(routes.routes.first?.returnWait, "pc-person-1")
        var request = CloudCommitRequest(deviceId: "ios-1", hideAt: 0, sites: [], immediate: true)
        request.requireCloud = true
        request.returnWait = "pc-person-1"
        let data = try XCTUnwrap(JSONEncoder.cloud(request))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(encoded["require_cloud"] as? Bool, true)
        XCTAssertEqual(encoded["return_wait"] as? String, "pc-person-1")
        XCTAssertEqual(try JSONDecoder().decode(CloudCommitRequest.self, from: data), request)
    }

    func testRouteFromWire() throws {
        let body = Data(#"""
        {"routes": [{"site": "github.com", "state": "cloud", "device": "cloud:reliable", "epoch": 7, "since": 1796500000000,
          "hide_at": 1796500000000, "tier": "reliable",
          "tasks": [{"bot": "b1", "bot_name": "Vitalik", "task": "flights", "title": "flights", "channel": "c1", "root": "",
                     "url": "https://github.com/x", "handover": {"id": "h1", "message": "Sign in", "index": 4}, "last_command_at": 1796500001000}]},
          {"site": "bank.example", "state": "phone", "device": "ios-1", "epoch": 3, "tasks": [], "refused": "kept_on_phone"}]}
        """#.utf8)
        let routes = try JSONDecoder().decode(CloudRoutesResponse.self, from: body).routes
        XCTAssertEqual(routes.count, 2)
        let github = routes[0]
        XCTAssertEqual(github.state, .cloud)
        XCTAssertEqual(github.epoch, 7)
        XCTAssertEqual(github.hideAt, 1796500000000)
        XCTAssertTrue(github.inCloud)
        XCTAssertFalse(github.heldBy(device: "ios-1"))
        XCTAssertEqual(github.tasks.first?.key, "b1/flights")
        XCTAssertEqual(github.tasks.first?.handover, CloudHandover(id: "h1", message: "Sign in", index: 4))
        XCTAssertEqual(github.tasks.first?.lastCommandAt, 1796500001000)
        XCTAssertEqual(routes[1].refused, "kept_on_phone")
        XCTAssertFalse(routes[1].siteRefusedCloud)
        XCTAssertTrue(routes[1].heldBy(device: "ios-1"))
        // Round trip.
        let again = try JSONDecoder().decode(CloudRoutesResponse.self, from: JSONEncoder.cloud(CloudRoutesResponse(routes: routes))!)
        XCTAssertEqual(again.routes, routes)
        // The event.
        let event = try JSONDecoder().decode(CloudRouteEnvelope.self, from: Data(#"{"route": {"site": "x.example", "state": "moving", "device": "cloud:standard", "epoch": 2, "tasks": []}}"#.utf8))
        XCTAssertEqual(event.route.state, .moving)
    }

    /// A `cloud_route` event after the service ended a move: `failed` says why; only `refused` is remembered.
    func testRouteFailedCode() throws {
        let refused = try JSONDecoder().decode(CloudRoute.self, from: Data(#"{"site": "x.com", "state": "phone", "device": "ios-1", "epoch": 9, "tasks": [], "reason": "refused", "failed": "refused"}"#.utf8))
        XCTAssertEqual(refused.reason, "refused")
        XCTAssertTrue(refused.siteRefusedCloud)
        let full = try JSONDecoder().decode(CloudRoute.self, from: Data(#"{"site": "x.com", "state": "phone", "epoch": 9, "tasks": [], "failed": "cloud_full"}"#.utf8))
        XCTAssertFalse(full.siteRefusedCloud)
        let back = try JSONDecoder().decode(CloudRoute.self, from: Data(#"{"site": "x.com", "state": "phone", "epoch": 9, "tasks": [], "reason": "person"}"#.utf8))
        XCTAssertNil(back.failed)
        XCTAssertFalse(back.siteRefusedCloud)
    }

    func testCommitAndFriends() {
        let commit = CloudCommitRequest(deviceId: "ios-1", hideAt: 1796500000000, sites: [CloudCommitSite(site: "github.com", tasks: [CloudCommitTask(bot: "b1", task: "t", title: "T", url: "https://github.com/")])], interrupted: [CloudInterrupted(id: "c1", phase: .executing)], released: ["c2"])
        let object = self.json(JSONEncoder.cloud(commit))
        XCTAssertEqual(object["device_id"] as? String, "ios-1")
        XCTAssertEqual(object["hide_at"] as? Int64, 1796500000000)
        XCTAssertEqual((object["sites"] as? [[String: Any]])?.first?["site"] as? String, "github.com")
        XCTAssertEqual((object["interrupted"] as? [[String: Any]])?.first?["phase"] as? String, "executing")
        XCTAssertEqual(object["released"] as? [String], ["c2"])
        XCTAssertEqual(self.json(JSONEncoder.cloud(CloudUnfenceRequest(deviceId: "d", sites: ["a.example"])))["sites"] as? [String], ["a.example"])
        let bring = self.json(JSONEncoder.cloud(CloudBringBackRequest(deviceId: "d", site: "a.example", reason: .taskEnd)))
        XCTAssertEqual(bring["reason"] as? String, "task_end")
        XCTAssertEqual(bring["device_id"] as? String, "d")
        XCTAssertEqual(self.json(JSONEncoder.cloud(CloudStopRequest(bot: "b", task: "t")))["task"] as? String, "t")
        XCTAssertEqual(CloudPaths.routes(deviceId: "ios-1"), "v2/cloud/routes?device_id=ios-1")
    }

    func testSocketMessages() {
        let hello = self.json(Data(CloudSocketOutgoing.hello(deviceId: "ios-1").encoded().utf8))
        XCTAssertEqual(hello["t"] as? String, "hello")
        XCTAssertEqual(hello["device_id"] as? String, "ios-1")
        let hb = self.json(Data(CloudSocketOutgoing.heartbeat(.inactive).encoded().utf8))
        XCTAssertEqual(hb["state"] as? String, "inactive")
        let full = self.json(Data(CloudSocketOutgoing.sync(site: "s", page: "b/t", seq: 1, base: nil, full: true, delta: .object(["url": .string("https://s/")])).encoded().utf8))
        XCTAssertTrue(full["base"] is NSNull, "a full sync names no base")
        XCTAssertEqual(full["full"] as? Bool, true)
        XCTAssertEqual((full["d"] as? [String: Any])?["url"] as? String, "https://s/")
        let delta = self.json(Data(CloudSocketOutgoing.sync(site: "s", page: "b/t", seq: 5, base: 4, full: false, delta: .object([:])).encoded().utf8))
        XCTAssertEqual(delta["base"] as? Int, 4)
        XCTAssertEqual(CloudSocketIncoming.decode(#"{"t": "synced", "site": "s", "page": "b/t", "seq": 5}"#)?.kind, .synced)
        XCTAssertEqual(CloudSocketIncoming.decode(#"{"t": "need_full", "site": "s", "page": "b/t"}"#)?.kind, .needFull)
        let over = CloudSocketIncoming.decode(#"{"t": "over_budget", "site": "s", "page": "b/t", "detail": {"origin": "https://s", "bytes": 3000000}}"#)
        XCTAssertEqual(over?.kind, .overBudget)
        XCTAssertTrue(over?.detail?.contains("3000000") ?? false)
        XCTAssertNil(CloudSocketIncoming.decode(#"{"t": "later_kind"}"#)?.kind)
    }

    func testMailbox() throws {
        let body = Data(#"""
        {"site": "github.com", "epoch": 9, "url": "https://github.com/a",
         "pages": [{"bot": "b1", "task": "t", "url": "https://github.com/a#x", "pageState": {"scrollY": 120, "fields": []}}],
         "cookies": [{"name": "sid", "value": "v", "domain": ".github.com", "path": "/", "httpOnly": true}],
         "deleted": [], "origins": {"https://github.com": {"localStorage": {"k": "v"}, "sessionStorage": {}, "indexedDB": []}},
         "hosts": ["github.com", "api.github.com"]}
        """#.utf8)
        let mailbox = try JSONDecoder().decode(CloudMailbox.self, from: body)
        XCTAssertEqual(mailbox.epoch, 9)
        XCTAssertEqual(mailbox.page(bot: "b1", task: "t")?.url, "https://github.com/a#x")
        XCTAssertEqual(mailbox.page(bot: "b1", task: "t")?.pageState?["scrollY"], .number(120))
        XCTAssertEqual(mailbox.cookies.first?["httpOnly"], .bool(true))
        XCTAssertEqual(mailbox.origins["https://github.com"]?["localStorage"]?["k"], .string("v"))
        XCTAssertEqual(mailbox.hosts, ["github.com", "api.github.com"])
        let again = try JSONDecoder().decode(CloudMailbox.self, from: JSONEncoder().encode(mailbox))
        XCTAssertEqual(again, mailbox)
    }

    func testJSONValues() {
        let value: [String: Any] = ["b": true, "n": 3, "f": 1.5, "s": "x", "a": [1, "y", NSNull()], "o": ["k": false]]
        let json = CloudJSON(any: value)
        XCTAssertEqual(json["b"], .bool(true))
        XCTAssertEqual(json["n"], .number(3))
        XCTAssertEqual(json["a"]?.arrayValue?.last, .null)
        XCTAssertEqual(CloudJSON.canonicalString(json.any), CloudJSON.canonicalString(value))
        // 1 and true stay apart.
        XCTAssertEqual(CloudJSON(any: NSNumber(value: 1)), .number(1))
        XCTAssertEqual(CloudJSON(any: NSNumber(value: true)), .bool(true))
    }
}
