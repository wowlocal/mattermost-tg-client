import UIKit
import XCTest
@testable import RelayAppsCore

/// Live Hub cards (docs/relay-hub-live.md): the shared due and outcome vectors (Android's `HubLive` runs the same
/// file), the card's texts, and the store's local state of a live card (applied over the server's record without
/// touching `dataRev`, keyed by the widget's creation, device checks that carry no `rev`, the PUT).
final class HubLiveTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // The English words the assertions read (the interface's language is the device's otherwise).
        RelayAppsStrings.language = .en
    }

    private typealias FakeTransport = HubTests.FakeTransport

    private static let vectorsURL = RelevanceFixtures.repoRoot.appendingPathComponent("infra/relay-browser/hub/live-vectors.json")

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: HubLiveTests.vectorsURL)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func date(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber else {
            return nil
        }
        return Date(timeIntervalSince1970: number.doubleValue / 1000.0)
    }

    // MARK: Vectors

    func testDueVectors() throws {
        let cases = try XCTUnwrap(self.vectors()["due"] as? [[String: Any]])
        XCTAssertGreaterThan(cases.count, 15)
        for item in cases {
            let name = item["name"] as? String ?? "?"
            let due = RelayHubLive.isDue(
                now: try XCTUnwrap(self.date(item["now"])),
                every: (item["every"] as? NSNumber)?.doubleValue ?? 900,
                lastGood: self.date(item["lastGood"]),
                lastAttempt: self.date(item["lastAttempt"]),
                status: RelayHubLiveStatus(rawValue: item["status"] as? String ?? "none") ?? .none,
                failures: (item["failures"] as? NSNumber)?.intValue ?? 0,
                trigger: try XCTUnwrap(RelayHubLiveTrigger(rawValue: item["trigger"] as? String ?? ""), name),
                excluded: item["excluded"] as? Bool ?? false
            )
            XCTAssertEqual(due, item["due"] as? Bool, name)
        }
    }

    func testOutcomeVectors() throws {
        let cases = try XCTUnwrap(self.vectors()["outcome"] as? [[String: Any]])
        for item in cases {
            let name = item["name"] as? String ?? "?"
            let cards = (item["cards"] as? [[String: Any]] ?? []).map { card in
                RelayHubLive.CardCall(fields: RelayHubLive.fieldsText(card["fields"]) ?? "{}", calledAt: self.date(card["calledAt"])!, at: self.date(card["at"]))
            }
            let needs = (item["needsPerson"] as? [[String: Any]] ?? []).map { RelayHubLive.NeedsCall(blocker: $0["blocker"] as? String, url: $0["url"] as? String) }
            let helpers = (item["helpers"] as? [[String: Any]] ?? []).map { RelayHubLive.Helper(kind: $0["kind"] as? String ?? "", code: $0["code"] as? String ?? "", blockers: $0["blockers"] as? [String] ?? [], url: $0["url"] as? String) }
            let outcome = RelayHubLive.outcome(cards: cards, needs: needs, helpers: helpers, timedOut: item["timedOut"] as? Bool ?? false)
            let want = try XCTUnwrap(item["want"] as? [String: Any], name)
            XCTAssertEqual(outcome.status.rawValue, want["status"] as? String, name)
            XCTAssertEqual(outcome.fields, want["fields"].flatMap(RelayHubLive.fieldsText), name)
            XCTAssertEqual(outcome.at, self.date(want["at"]), name)
            XCTAssertEqual(outcome.blockers, want["blockers"] as? [String] ?? [], name)
            XCTAssertEqual(outcome.url, want["url"] as? String, name)
            XCTAssertEqual(outcome.reason, want["reason"] as? String, name)
        }
    }

    // MARK: Texts

    func testStampAndNeedsTexts() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let locale = Locale(identifier: "en_GB")
        let now = Date(timeIntervalSince1970: 1_800_000_000) // Fri 15 Jan 2027, 09:00 in Berlin
        let today = now.addingTimeInterval(-3600)
        XCTAssertEqual(RelayHubLive.stampText(checked: today, now: now, wide: false, calendar: calendar, locale: locale), "08:00")
        XCTAssertEqual(RelayHubLive.stampText(checked: today, now: now, wide: true, calendar: calendar, locale: locale), "checked 08:00")
        // A 12-hour locale: a half card drops the day period (QA 2026-12-14), a full card keeps it.
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(RelayHubLive.stampText(checked: today, now: now, wide: false, calendar: calendar, locale: us), "8:00")
        XCTAssertEqual(RelayHubLive.stampText(checked: today, now: now, wide: true, calendar: calendar, locale: us).replacingOccurrences(of: "\u{202F}", with: " "), "checked 8:00 AM")
        XCTAssertEqual(RelayHubLive.stampText(checked: now.addingTimeInterval(-2 * 86400), now: now, wide: false, calendar: calendar, locale: locale), "Wed")
        XCTAssertEqual(RelayHubLive.stampText(checked: now.addingTimeInterval(-20 * 86400), now: now, wide: false, calendar: calendar, locale: locale), "26 Dec")
        XCTAssertEqual(RelayHubLive.needsLabel(blockers: ["login"]), "sign in")
        XCTAssertEqual(RelayHubLive.needsLabel(blockers: ["two_factor"]), "code")
        XCTAssertEqual(RelayHubLive.needsLabel(blockers: ["challenge", "captcha"]), "check")
        XCTAssertEqual(RelayHubLive.needsLabel(blockers: []), "needs you")
    }

    func testFieldsTextAndTimes() {
        XCTAssertEqual(RelayHubLive.fieldsText(["value": 14, "unit": "бар"]), #"{"unit":"бар","value":14}"#)
        XCTAssertEqual(RelayHubCardContent.make(title: "P", slug: "p", template: "stat", fields: RelayHubLive.fieldsText(["value": 1.4, "unit": "бар"])).value, "1.4 бар", "a fraction reads back as written")
        XCTAssertNil(RelayHubLive.fieldsText("1.4"), "fields are an object")
        XCTAssertNil(RelayHubLive.fieldsText(["value": String(repeating: "x", count: 2000)]), "at most 1024 bytes")
        XCTAssertEqual(RelayHubLive.pageTime(NSNumber(value: 1_800_000_000_000.0)), Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(RelayHubLive.pageTime(NSNumber(value: true)))
        XCTAssertEqual(RelayHubLive.merged(fields: #"{"value":2}"#, keepingTitleOf: #"{"title":"Давление","value":1}"#), #"{"title":"Давление","value":2}"#)
        XCTAssertEqual(RelayHubLive.merged(fields: #"{"title":"P","value":2}"#, keepingTitleOf: #"{"title":"Давление"}"#), #"{"title":"P","value":2}"#)
    }

    func testBindingFromTheList() {
        XCTAssertEqual(RelayHubLiveBinding(json: ["app": "Zont", "widget": "pressure", "every": 600]), RelayHubLiveBinding(app: "zont", widget: "pressure", every: 600))
        XCTAssertEqual(RelayHubLiveBinding(json: ["app": "zont", "widget": "pressure"])?.every, 900)
        XCTAssertEqual(RelayHubLiveBinding(json: ["app": "zont", "widget": "pressure", "every": 5])?.every, 300, "clamped")
        XCTAssertNil(RelayHubLiveBinding(json: ["app": "zont"]))
        XCTAssertNil(RelayHubLiveBinding(json: nil))
    }

    // MARK: The widget runtime and the helpers

    @MainActor
    func testWidgetScriptHasTheCardAPI() {
        let spec = RelayWidgetSpec(id: "pressure", name: "Pressure", entry: "w.html", sizes: [.s], defaultSize: .s, open: "/", interactive: false)
        let script = RelayAppPage.widgetScript(spec: spec, size: .s, theme: nil)
        XCTAssertTrue(script.contains("card: (fields, opts)"))
        XCTAssertTrue(script.contains("type: 'widget-card'"))
        XCTAssertTrue(script.contains("type: 'widget-needs-person'"))
        XCTAssertFalse(script.components(separatedBy: "card: (fields, opts)")[1].prefix(400).contains("requestAnimationFrame"), "card() posts at once")
    }

    func testCardRunsMayBrowseNeverShown() {
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/browse", body: nil, allowsBrowse: true))
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: RelayAppSchemeHandler.agentPath, body: Data(#"{"op":"call"}"#.utf8), allowsBrowse: true), "relay.agent never runs in a card run")
    }

    /// A card run reads and evals an open background tab (a kept-warm session feeds the card); it never opens, plays
    /// or closes one (docs/relay-background-tabs.md §4). A bot's plain snapshot only reads.
    @MainActor
    func testCardRunsMayReadAndEvalBackgroundTabs() {
        for op in RelayAppBackgroundTabs.ops {
            let path = RelayAppBackgroundTabs.pathPrefix + op
            XCTAssertEqual(RelayAppSchemeHandler.refusedInSnapshot(path: path, body: nil, allowsBrowse: true, cardRun: true), !(op == "status" || op == "eval"), path)
            XCTAssertEqual(RelayAppSchemeHandler.refusedInSnapshot(path: path, body: nil, allowsBrowse: true, cardRun: false), op != "status", path)
            XCTAssertEqual(RelayAppBackgroundTabs.allowed(op: op, origin: RelayHubCardRun.origin), op == "status" || op == "eval", op)
            XCTAssertEqual(RelayAppBackgroundTabs.allowed(op: op, origin: RelayHubCardRun.tapOrigin), op == "status" || op == "eval", op)
        }
        // An eval a card run gave up on never closes the person's tab; the app's own one still does.
        XCTAssertFalse(RelayAppBackgroundTabs.closesOnFrozenEval(origin: RelayHubCardRun.origin))
        XCTAssertFalse(RelayAppBackgroundTabs.closesOnFrozenEval(origin: RelayHubCardRun.tapOrigin))
        XCTAssertTrue(RelayAppBackgroundTabs.closesOnFrozenEval(origin: "app"))
        XCTAssertTrue(RelayAppBackgroundTabs.closesOnFrozenEval(origin: "widget"))
    }

    @MainActor
    func testCardRunClampsABackgroundEvalTimeout() throws {
        let run = RelayHubCardRun(deadline: Date().addingTimeInterval(5.0), interactive: false)
        let path = RelayAppBackgroundTabs.pathPrefix + "eval"
        var request = URLRequest(url: URL(string: "relayapp://music" + path)!)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["name": "player", "fn": "() => 1"])
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(run.prepare(request, path: path).httpBody)) as? [String: Any])
        XCTAssertLessThanOrEqual((descriptor["timeout"] as? NSNumber)?.doubleValue ?? 0, 5000.0)
        let status = RelayAppBackgroundTabs.pathPrefix + "status"
        XCTAssertEqual(run.prepare(request, path: status).httpBody, request.httpBody, "only browse and eval are clamped")
    }

    @MainActor
    func testCardRunClampsTheBrowseTimeoutAndReadsAnswers() throws {
        let run = RelayHubCardRun(deadline: Date().addingTimeInterval(5.0), interactive: false)
        var request = URLRequest(url: URL(string: "relayapp://zont/__relay/browse")!)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["url": "https://my.zont.online/", "fn": "() => 1", "timeout": 30000])
        let sent = run.prepare(request, path: "/__relay/browse")
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(sent.httpBody)) as? [String: Any])
        XCTAssertLessThanOrEqual((descriptor["timeout"] as? NSNumber)?.doubleValue ?? 0, 5000.0)
        let tap = RelayHubCardRun(deadline: Date().addingTimeInterval(5.0), interactive: true)
        XCTAssertEqual(tap.prepare(request, path: "/__relay/browse").httpBody, request.httpBody, "the person's run keeps its own timeout")
        let answer = try JSONSerialization.data(withJSONObject: ["ok": false, "error": "needs_person", "blockers": ["login"], "url": "https://my.zont.online/login?next=%2F"])
        run.answered(path: "/__relay/browse", response: RelayAppPage.Response(status: 200, headers: [:], body: answer))
        run.answered(path: "/__relay/fetch", response: RelayAppPage.Response(status: 200, headers: [:], body: Data()))
        XCTAssertEqual(run.browses, [RelayHubLive.Helper(kind: "browse", code: "needs_person", blockers: ["login"], url: "https://my.zont.online/login?next=%2F")])
    }

    // MARK: The store

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let createdMs: Int64 = 1_799_990_000_000

    private func liveMeta(checkedAt: Int64? = nil, fields: [String: Any] = ["title": "Давление", "value": 1.2, "unit": "бар"], createdMs: Int64? = nil, dataRev: Int = 3) -> [String: Any] {
        var out: [String: Any] = ["id": "bot1.pressure", "bot": "bot1", "bot_username": "vitalik", "channel_id": "dm", "slug": "pressure", "title": "Давление", "size": "s", "sizes": ["s"], "link": ["chat": true], "template": "stat", "fields": fields, "data": fields, "data_rev": dataRev, "html_rev": 7, "created_at": createdMs ?? self.createdMs, "updated_at": createdMs ?? self.createdMs, "live": ["app": "zont", "widget": "pressure", "every": 900]]
        if let checkedAt {
            out["checked_at"] = checkedAt
        }
        return out
    }

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hub-live-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    @MainActor
    private func makeStore(_ transport: FakeTransport, directory: URL? = nil) async -> RelayHubStore {
        let at = self.t0
        let store = RelayHubStore(account: RelayAppsAccountKey("live-test"), transport: transport, directory: directory ?? self.tempDirectory(), now: { at }, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        await store.pullNow(reason: "test")
        return store
    }

    @MainActor
    func testALocalValueGoesOnTheCardAndToTheServer() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub", "hub_live"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta(checkedAt: 1_799_999_000_000)]])
        transport.set("GET", "v1/hub/widgets/bot1/pressure/html", text: "<div></div>")
        transport.set("PUT", "v1/hub/widgets/bot1/pressure/live", json: ["ok": true, "checked_at": 1_799_999_990_000, "data_rev": 9, "changed": true])
        let store = await self.makeStore(transport)
        XCTAssertTrue(store.liveFeature)
        let before = try XCTUnwrap(store.widget("bot1.pressure"))
        XCTAssertEqual(before.live?.app, "zont")
        XCTAssertEqual(RelayHubCardContent.make(before).value, "1.2 бар")

        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .ok, fields: #"{"unit":"бар","value":1.4}"#, at: self.t0.addingTimeInterval(-10)))
        let after = try XCTUnwrap(store.widget("bot1.pressure"))
        XCTAssertEqual(RelayHubCardContent.make(after).value, "1.4 бар")
        XCTAssertEqual(RelayHubCardContent.make(after).title, "Давление", "the stored title is kept")
        XCTAssertEqual(after.dataRev, 3, "dataRev stays the server's")
        XCTAssertEqual(after.checkedAt, self.t0.addingTimeInterval(-10))
        XCTAssertNotEqual(after.pictureRev, before.pictureRev, "pictures key on the check too")
        XCTAssertGreaterThanOrEqual(after.updatedAt, self.t0.addingTimeInterval(-10), "a card kept current does not dim")
        XCTAssertEqual(store.records.first?.fields.flatMap { $0.contains("1.2") }, true, "the server's record is untouched")

        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.count("PUT", "v1/hub/widgets/bot1/pressure/live"), 1)
        let put = try XCTUnwrap(transport.requests.last { $0.method == "PUT" })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(put.body)) as? [String: Any])
        XCTAssertEqual(body["age_ms"] as? Int, 10000)
        XCTAssertEqual((body["fields"] as? [String: Any])?["value"] as? Double, 1.4)
        XCTAssertEqual(store.liveState("bot1.pressure")?.pending, false)
    }

    @MainActor
    func testNeedsPersonKeepsTheValueAndStaysOnThisDevice() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub", "hub_live"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta(checkedAt: 1_799_999_000_000)]])
        let store = await self.makeStore(transport)
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .needsPerson, blockers: ["login"], url: "https://my.zont.online/login"))
        let widget = try XCTUnwrap(store.widget("bot1.pressure"))
        XCTAssertEqual(RelayHubCardContent.make(widget).value, "1.2 бар", "the last good value stays")
        XCTAssertEqual(widget.liveCard, RelayHubLiveCard(status: .needsPerson, blockers: ["login"]))
        XCTAssertEqual(store.liveState("bot1.pressure")?.failures, 1)
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .needsPerson, blockers: ["login"]))
        XCTAssertEqual(store.liveState("bot1.pressure")?.failures, 2)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.count("PUT", "v1/hub/widgets/bot1/pressure/live"), 0, "needs-person never reaches the server")
    }

    @MainActor
    func testALocalValueOlderThanTheServersCheckIsNotShown() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta(checkedAt: 1_799_999_990_000, fields: ["title": "Давление", "value": 1.5, "unit": "бар"])]])
        let store = await self.makeStore(transport)
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .ok, fields: #"{"unit":"бар","value":1.3}"#, at: self.t0.addingTimeInterval(-100)))
        XCTAssertEqual(RelayHubCardContent.make(try XCTUnwrap(store.widget("bot1.pressure"))).value, "1.5 бар", "another device's newer check wins")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.count("PUT", "v1/hub/widgets/bot1/pressure/live"), 0, "no PUT without the hub_live feature")
    }

    @MainActor
    func testARepostStartsClean() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta()]])
        let store = await self.makeStore(transport)
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .needsPerson, blockers: ["captcha"]))
        XCTAssertNotNil(store.liveState("bot1.pressure"))
        transport.set("GET", "v1/hub", json: ["rev": 5, "widgets": [self.liveMeta(createdMs: self.createdMs + 5000)]])
        await store.pullNow(reason: "test")
        XCTAssertNil(store.liveState("bot1.pressure"), "removed and posted again: a new card")
        XCTAssertNil(store.widget("bot1.pressure")?.liveCard)
    }

    @MainActor
    func testADeviceCheckEventMovesNoRevAndNeedsNoPull() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta(checkedAt: 1_799_999_000_000)]])
        let store = await self.makeStore(transport)
        store.markSeen()
        let event = try JSONSerialization.data(withJSONObject: ["bot": "bot1", "slug": "pressure", "kind": "update", "data_rev": 11, "checked_at": 1_799_999_995_000, "fields": ["title": "Давление", "value": 1.6, "unit": "бар"], "data": ["title": "Давление", "value": 1.6, "unit": "бар"]])
        let change = try XCTUnwrap(RelayHubChange.decode(event))
        XCTAssertNil(change.rev)
        XCTAssertFalse(store.apply(change), "no pull")
        XCTAssertFalse(store.hasUnseenChanges, "a live check never lights the dot")
        let widget = try XCTUnwrap(store.widget("bot1.pressure"))
        XCTAssertEqual(RelayHubCardContent.make(widget).value, "1.6 бар")
        XCTAssertEqual(widget.checkedAt, Date(timeIntervalSince1970: 1_799_999_995))
        // A check with the same fields: only the time.
        let timeOnly = try XCTUnwrap(RelayHubChange.decode(try JSONSerialization.data(withJSONObject: ["bot": "bot1", "slug": "pressure", "kind": "update", "data_rev": 11, "checked_at": 1_799_999_999_000])))
        XCTAssertFalse(store.apply(timeOnly))
        XCTAssertEqual(store.widget("bot1.pressure")?.checkedAt, Date(timeIntervalSince1970: 1_799_999_999))
    }

    @MainActor
    func testATileUpdatesItsCardsAtMostOnceAMinute() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta()]])
        let store = await self.makeStore(transport)
        store.tileCard(app: "zont", widget: "pressure", fields: #"{"value":1.7}"#, at: nil)
        XCTAssertEqual(RelayHubCardContent.make(try XCTUnwrap(store.widget("bot1.pressure"))).value, "1.7")
        store.tileCard(app: "zont", widget: "pressure", fields: #"{"value":1.8}"#, at: nil)
        XCTAssertEqual(RelayHubCardContent.make(try XCTUnwrap(store.widget("bot1.pressure"))).value, "1.7", "within a minute: ignored")
        store.tileCard(app: "other", widget: "pressure", fields: #"{"value":9}"#, at: nil)
        XCTAssertEqual(RelayHubCardContent.make(try XCTUnwrap(store.widget("bot1.pressure"))).value, "1.7", "another app's widget")
    }

    @MainActor
    func testATileNeverClearsANeedsYou() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta()]])
        let store = await self.makeStore(transport)
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .needsPerson, blockers: ["login"]))
        store.tileCard(app: "zont", widget: "pressure", fields: #"{"value":1.9}"#, at: nil)
        let widget = try XCTUnwrap(store.widget("bot1.pressure"))
        XCTAssertEqual(widget.liveCard?.status, .needsPerson, "only a run clears it")
        XCTAssertEqual(RelayHubCardContent.make(widget).value, "1.2 бар")
        // An error is not cleared by a tile either, but its value is taken.
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .error, reason: "network"))
        store.tileCard(app: "zont", widget: "pressure", fields: #"{"value":2.1}"#, at: nil)
        let after = try XCTUnwrap(store.widget("bot1.pressure"))
        XCTAssertEqual(RelayHubCardContent.make(after).value, "2.1")
        XCTAssertEqual(after.liveCard?.status, .error)
        XCTAssertEqual(store.liveState("bot1.pressure")?.failures, 1)
    }

    @MainActor
    func testANewSourceOrAClearedCheckDropsTheLocalValue() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta(checkedAt: 1_799_999_000_000)]])
        let store = await self.makeStore(transport)
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .ok, fields: #"{"value":1.4}"#, at: self.t0.addingTimeInterval(-5)))
        XCTAssertEqual(RelayHubCardContent.make(try XCTUnwrap(store.widget("bot1.pressure"))).value, "1.4")
        // The bot re-posts the card (the server clears checked_at; created_at is kept).
        transport.set("GET", "v1/hub", json: ["rev": 5, "widgets": [self.liveMeta(fields: ["title": "Давление", "value": "—"])]])
        await store.pullNow(reason: "test")
        XCTAssertNil(store.liveState("bot1.pressure"))
        let widget = try XCTUnwrap(store.widget("bot1.pressure"))
        XCTAssertEqual(RelayHubCardContent.make(widget).value, "—")
        XCTAssertNil(widget.checkedAt)
        // Another source.
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .needsPerson, blockers: ["captcha"]))
        var other = self.liveMeta(fields: ["title": "Давление", "value": "—"])
        other["live"] = ["app": "zont", "widget": "temperature", "every": 900]
        transport.set("GET", "v1/hub", json: ["rev": 6, "widgets": [other]])
        await store.pullNow(reason: "test")
        XCTAssertNil(store.liveState("bot1.pressure"))
        XCTAssertNil(store.widget("bot1.pressure")?.liveCard)
    }

    @MainActor
    func testARefusedValueIsDropped() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub", "hub_live"]])
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.liveMeta(checkedAt: 1_799_999_000_000)]])
        transport.set("PUT", "v1/hub/widgets/bot1/pressure/live", status: 400, json: ["ok": false, "error": "bad_fields", "detail": "fields.value is required"])
        let store = await self.makeStore(transport)
        var refused: String?
        store.liveRejected = { _, detail in refused = detail }
        store.recordLive("bot1.pressure", outcome: RelayHubLive.Outcome(status: .ok, fields: #"{"unit":"бар"}"#, at: self.t0))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(refused, "fields.value is required")
        XCTAssertEqual(RelayHubCardContent.make(try XCTUnwrap(store.widget("bot1.pressure"))).value, "1.2 бар", "the server's value again")
    }
}
