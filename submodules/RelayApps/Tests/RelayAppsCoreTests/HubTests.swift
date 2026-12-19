import XCTest
import UIKit
@testable import RelayAppsCore

/// The Hub (docs/relay-nav-activity-hub.md §5): the records, the arrangement (order, new on top, relevance for unmoved
/// widgets, sizes, expiry, stale), the panel's geometry, the store against a fake plugin (feature gating, the
/// `hub_changed` merge with inline data, the person's controls, what is kept on disk) and the pull's threshold.
final class HubTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // The English words the assertions read (the interface's language is the device's otherwise).
        RelayAppsStrings.language = .en
    }

    // MARK: Fixtures

    final class FakeTransport: RelayPluginTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String: (Int, Data)] = [:]
        private(set) var requests: [(method: String, path: String, body: Data?)] = []
        /// No network: every request fails to be made.
        var offline = false

        func set(_ method: String, _ path: String, status: Int = 200, json: Any) {
            self.lock.lock()
            self.routes["\(method) \(path)"] = (status, try! JSONSerialization.data(withJSONObject: json))
            self.lock.unlock()
        }

        func set(_ method: String, _ path: String, status: Int = 200, text: String) {
            self.lock.lock()
            self.routes["\(method) \(path)"] = (status, Data(text.utf8))
            self.lock.unlock()
        }

        func count(_ method: String, _ path: String) -> Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.requests.filter { $0.method == method && $0.path == path }.count
        }

        func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
            return self.answer(method: method, path: path, body: body)
        }

        private func answer(method: String, path: String, body: Data?) -> (status: Int, body: Data)? {
            self.lock.lock()
            defer { self.lock.unlock() }
            self.requests.append((method, path, body))
            if self.offline {
                return nil
            }
            guard let route = self.routes["\(method) \(path)"] else {
                return (404, Data("{\"error\":\"not_found\"}".utf8))
            }
            return route
        }
    }

    struct ScoreRelevance: RelayWidgetRelevance {
        var scores: [String: Double] = [:]
        var hidden: Set<String> = []
        var recheck: Date?

        func relevance(of subject: RelayWidgetRelevanceSubject, now: Date) -> RelayWidgetRelevanceVerdict {
            return RelayWidgetRelevanceVerdict(visible: !self.hidden.contains(subject.id), score: self.scores[subject.id], recheckAt: self.recheck)
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func widget(_ slug: String, bot: String = "bot1", created: TimeInterval, size: RelayHubSize = .s, sizes: [RelayHubSize]? = nil) -> RelayHubWidget {
        return RelayHubWidget(id: "\(bot).\(slug)", bot: bot, botUsername: bot, slug: slug, title: slug, size: size, sizes: sizes, htmlRev: "1", createdAt: self.t0.addingTimeInterval(created))
    }

    private func ids(_ tiles: [RelayHubTile]) -> [String] {
        return tiles.map { $0.widget.slug }
    }

    private func meta(_ slug: String, bot: String = "bot1", createdMs: Int64, dataRev: Int = 1, data: Any = ["v": 1], extra: [String: Any] = [:]) -> [String: Any] {
        var out: [String: Any] = ["id": "\(bot).\(slug)", "bot": bot, "bot_username": "\(bot)name", "bot_display_name": "Bot \(bot)", "channel_id": "dm-\(bot)", "slug": slug, "title": "T \(slug)", "size": "s", "sizes": ["s", "m"], "link": ["chat": true], "data": data, "data_rev": dataRev, "html_rev": 7, "created_at": createdMs, "updated_at": createdMs]
        for (key, value) in extra {
            out[key] = value
        }
        return out
    }

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hub-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    // MARK: Records

    func testDecodesTheListsMeta() throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "rev": 12,
            "widgets": [
                self.meta("weather", createdMs: 1_800_000_000_000, data: ["temp": 21, "city": "Bern"], extra: ["template": "stat", "fields": ["title": "Bern", "value": "21"], "stale_after": 900, "expires_at": 1_800_003_600_000, "link": ["app": "Trips", "path": "/today"], "relevance": ["kind": "weather"]]),
                self.meta("muted", bot: "bot2", createdMs: 1_800_000_000_000, extra: ["muted": true]),
                ["slug": "no-bot"],
            ],
            "muted_bots": ["bot2"],
        ])
        let list = try XCTUnwrap(RelayHubList.decode(body))
        XCTAssertEqual(list.rev, 12)
        XCTAssertEqual(list.widgets.count, 2)
        let weather = list.widgets[0]
        XCTAssertEqual(weather.id, "bot1.weather")
        XCTAssertEqual(weather.htmlRev, "7")
        XCTAssertEqual(weather.dataRev, 1)
        XCTAssertEqual(weather.data, "{\"city\":\"Bern\",\"temp\":21}")
        XCTAssertEqual(weather.template, "stat")
        XCTAssertEqual(weather.publicData, weather.data, "publicData is the data (a template's data mirrors its fields)")
        var fieldsOnly = weather
        fieldsOnly.data = nil
        XCTAssertEqual(fieldsOnly.publicData, "{\"title\":\"Bern\",\"value\":\"21\"}", "a template widget without data: its fields")
        XCTAssertEqual(weather.sizes, [.s, .m])
        XCTAssertEqual(weather.link, .app("trips", path: "/today"))
        XCTAssertEqual(weather.staleAfter, 900)
        XCTAssertEqual(weather.expiresAt, Date(timeIntervalSince1970: 1_800_003_600))
        XCTAssertEqual(weather.createdAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(weather.relevance, "{\"kind\":\"weather\"}")
        XCTAssertEqual(weather.botName, "Bot bot1")
        XCTAssertTrue(list.widgets[1].muted)
        XCTAssertEqual(list.mutedBots, [RelayHubMutedBot(bot: "bot2", name: "Bot bot2")])
    }

    func testLinksAndPublicDataLimit() {
        XCTAssertEqual(RelayHubLink(json: nil), .chat)
        XCTAssertEqual(RelayHubLink(json: ["chat": true]), .chat)
        XCTAssertEqual(RelayHubLink(json: ["post": "p1"]), .post("p1"))
        XCTAssertEqual(RelayHubLink(json: ["url": "https://example.com"]), .url("https://example.com"))
        var widget = self.widget("a", created: 0)
        widget.data = "\"" + String(repeating: "x", count: 1100) + "\""
        XCTAssertNil(widget.publicData, "over 1024 bytes the runtime gets null")
        widget.data = "{\"a\":1}"
        XCTAssertEqual(widget.publicData, "{\"a\":1}")
    }

    func testDecodesTheEventWithInlineData() throws {
        let event = try XCTUnwrap(RelayHubChange.decode(try JSONSerialization.data(withJSONObject: ["bot": "bot1", "slug": "a", "id": "bot1.a", "kind": "update", "rev": 4, "data_rev": 9, "data": ["n": 2], "html_rev": "\"8\"", "meta": true])))
        XCTAssertTrue(event.meta)
        XCTAssertEqual(event.id, "bot1.a")
        XCTAssertEqual(event.kind, .update)
        XCTAssertEqual(event.dataRev, 9)
        XCTAssertEqual(event.data, .some("{\"n\":2}"))
        XCTAssertNil(event.fields ?? nil)
        XCTAssertEqual(event.htmlRev, "8")
        let cleared = try XCTUnwrap(RelayHubChange.decode(try JSONSerialization.data(withJSONObject: ["bot": "bot1", "slug": "a", "kind": "update", "data": NSNull()])))
        XCTAssertEqual(cleared.data, .some(nil), "a null clears the data")
    }

    // MARK: Arrangement

    func testNewestFirstWithoutMoves() {
        let widgets = [self.widget("a", created: 1), self.widget("b", created: 2), self.widget("c", created: 3)]
        let tiles = RelayHubArrangement.tiles(widgets: widgets, layout: RelayHubLayoutState(), relevance: RelayDefaultWidgetRelevance(), now: self.t0.addingTimeInterval(10))
        XCTAssertEqual(self.ids(tiles), ["c", "b", "a"])
    }

    func testMoveToTopAndNewOnTop() {
        var widgets = [self.widget("a", created: 1), self.widget("b", created: 2), self.widget("c", created: 3)]
        var layout = RelayHubLayoutState()
        layout.moveToTop("bot1.a", now: self.t0.addingTimeInterval(10))
        let now = self.t0.addingTimeInterval(20)
        XCTAssertEqual(self.ids(RelayHubArrangement.tiles(widgets: widgets, layout: layout, relevance: RelayDefaultWidgetRelevance(), now: now)), ["a", "c", "b"])
        // A widget placed after the person's last move goes on top of the moved ones.
        widgets.append(self.widget("d", created: 11))
        XCTAssertEqual(self.ids(RelayHubArrangement.tiles(widgets: widgets, layout: layout, relevance: RelayDefaultWidgetRelevance(), now: now)), ["d", "a", "c", "b"])
        // Moving again puts that one first, and the earlier move after it.
        layout.moveToTop("bot1.b", now: self.t0.addingTimeInterval(30))
        let tiles = RelayHubArrangement.tiles(widgets: widgets, layout: layout, relevance: RelayDefaultWidgetRelevance(), now: now)
        XCTAssertEqual(self.ids(tiles), ["b", "a", "d", "c"])
        XCTAssertEqual(tiles.map(\.moved), [true, true, false, false])
        // A bot's replace keeps the id: the place stays.
        widgets[1].title = "B again"
        XCTAssertEqual(self.ids(RelayHubArrangement.tiles(widgets: widgets, layout: layout, relevance: RelayDefaultWidgetRelevance(), now: now)).first, "b")
    }

    func testRelevanceOrdersOnlyUnmovedWidgets() {
        let widgets = [self.widget("a", created: 1), self.widget("b", created: 2), self.widget("c", created: 3), self.widget("d", created: 4)]
        var layout = RelayHubLayoutState()
        layout.moveToTop("bot1.a", now: self.t0.addingTimeInterval(10))
        let relevance = ScoreRelevance(scores: ["bot1.a": 0.0, "bot1.b": 5.0, "bot1.c": 1.0], hidden: ["bot1.d"])
        let tiles = RelayHubArrangement.tiles(widgets: widgets, layout: layout, relevance: relevance, now: self.t0.addingTimeInterval(20))
        // a is the person's (its low score does not move it); b outranks the newer c; d is hidden.
        XCTAssertEqual(self.ids(tiles), ["a", "b", "c"])
        XCTAssertEqual(tiles[1].verdict.score, 5.0)
        // Unscored widgets rank as 50 (the spec's default priority), newest first among equals.
        let high = ScoreRelevance(scores: ["bot1.b": 60.0])
        XCTAssertEqual(self.ids(RelayHubArrangement.tiles(widgets: widgets, layout: RelayHubLayoutState(), relevance: high, now: self.t0)), ["b", "d", "c", "a"])
        let low = ScoreRelevance(scores: ["bot1.b": 1.0])
        XCTAssertEqual(self.ids(RelayHubArrangement.tiles(widgets: widgets, layout: RelayHubLayoutState(), relevance: low, now: self.t0)), ["d", "c", "a", "b"])
    }

    func testSizeOverrides() {
        let both = self.widget("a", created: 1, size: .s, sizes: [.s, .m])
        let small = self.widget("b", created: 2, size: .s)
        var layout = RelayHubLayoutState()
        layout.setSize(.m, for: both.id)
        layout.setSize(.m, for: small.id)
        XCTAssertEqual(RelayHubArrangement.size(of: both, layout: layout), .m)
        XCTAssertEqual(RelayHubArrangement.size(of: small, layout: layout), .s, "only a size the bot allows")
        layout.setSize(nil, for: both.id)
        XCTAssertEqual(RelayHubArrangement.size(of: both, layout: layout), .s)
        XCTAssertTrue(both.canResize)
        XCTAssertFalse(small.canResize)
    }

    func testExpiryStaleAndMuted() {
        var expired = self.widget("a", created: 0)
        expired.expiresAt = self.t0.addingTimeInterval(50)
        var stale = self.widget("b", created: 0)
        stale.staleAfter = 60
        stale.updatedAt = self.t0
        var muted = self.widget("c", created: 0)
        muted.muted = true
        let fresh = self.widget("d", created: 0)
        let now = self.t0.addingTimeInterval(100)
        let tiles = RelayHubArrangement.tiles(widgets: [expired, stale, muted, fresh], layout: RelayHubLayoutState(), relevance: RelayDefaultWidgetRelevance(), now: now)
        XCTAssertEqual(Set(self.ids(tiles)), ["b", "d"])
        XCTAssertTrue(tiles.first { $0.widget.slug == "b" }!.stale)
        XCTAssertFalse(tiles.first { $0.widget.slug == "d" }!.stale)
        // Before then: the clock's next change is the expiry, then the staleness.
        let early = self.t0.addingTimeInterval(10)
        XCTAssertEqual(RelayHubArrangement.nextChange(widgets: [expired, stale, fresh], relevance: RelayDefaultWidgetRelevance(), now: early), self.t0.addingTimeInterval(50))
        XCTAssertEqual(RelayHubArrangement.nextChange(widgets: [stale, fresh], relevance: RelayDefaultWidgetRelevance(), now: early), self.t0.addingTimeInterval(60))
        XCTAssertEqual(RelayHubArrangement.nextChange(widgets: [fresh], relevance: ScoreRelevance(recheck: self.t0.addingTimeInterval(30)), now: early), self.t0.addingTimeInterval(30))
    }

    func testPanelGeometry() {
        let metrics = RelayHubMetrics(width: 402)
        XCTAssertEqual(metrics.tileSize(.s), CGSize(width: 171, height: 96))
        XCTAssertEqual(metrics.tileSize(.m), CGSize(width: 362, height: 96))
        let flow = metrics.frames([.s, .s, .m, .s, .m])
        XCTAssertEqual(flow.frames.map(\.minX), [20, 211, 20, 20, 20])
        XCTAssertEqual(flow.frames.map(\.minY), [0, 0, 108, 216, 324])
        XCTAssertEqual(flow.height, 420)
    }

    // MARK: The store

    @MainActor
    private func makeStore(_ transport: FakeTransport, directory: URL? = nil, now: Date? = nil) -> RelayHubStore {
        let at = now ?? self.t0.addingTimeInterval(60)
        let store = RelayHubStore(account: RelayAppsAccountKey("test"), transport: transport, directory: directory ?? self.tempDirectory(), now: { at }, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        return store
    }

    @MainActor
    func testNoHubWithoutTheFeature() async {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["apps", "widgets"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("a", createdMs: 1_800_000_000_000)]])
        let store = self.makeStore(transport)
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.featureEnabled, false)
        XCTAssertEqual(transport.count("GET", "v1/hub"), 0, "no hub route is asked without the feature")
        XCTAssertFalse(store.isAvailable)
        XCTAssertTrue(store.tiles().isEmpty)
        XCTAssertTrue(store.hintBotIds.isEmpty)
        XCTAssertEqual(store.hintState, .none, "the title hint's one-composition state says no Hub too")
        // An old plugin without a config route: no Hub either.
        let old = FakeTransport()
        let oldStore = self.makeStore(old)
        await oldStore.pullNow(reason: "launch")
        XCTAssertNil(oldStore.featureEnabled)
        XCTAssertFalse(oldStore.isAvailable)
        XCTAssertEqual(old.count("GET", "v1/hub"), 0)
    }

    @MainActor
    func testPullFetchesHtmlAndGates() async {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub", "hub_snapshot"]])
        transport.set("GET", "v1/hub", json: ["rev": 3, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", bot: "bot2", createdMs: 1_800_000_010_000)], "muted_bots": []])
        transport.set("GET", "v1/hub/widgets/bot1/a/html", text: "<div>a</div>")
        transport.set("GET", "v1/hub/widgets/bot2/b/html", text: "<div>b</div>")
        let directory = self.tempDirectory()
        let store = self.makeStore(transport, directory: directory)
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.featureEnabled, true)
        XCTAssertTrue(store.isAvailable)
        XCTAssertEqual(store.tiles().map(\.id), ["bot2.b", "bot1.a"])
        XCTAssertEqual(store.hintBotIds, ["bot2", "bot1"])
        XCTAssertFalse(store.hasUnseenChanges, "the first list is not news")
        XCTAssertEqual(store.hintState, RelayHubHintState(isAvailable: true, botIds: ["bot2", "bot1"], hasUnseenChanges: false, label: store.hintLabel))
        XCTAssertEqual(store.html(for: store.widget("bot1.a")!), "<div>a</div>")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("hub.json").path))
        // A second pull at the same html_rev fetches nothing again.
        await store.pullNow(reason: "panel")
        XCTAssertEqual(transport.count("GET", "v1/hub/widgets/bot1/a/html"), 1)
        // A newer revision: the hint's dot.
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", bot: "bot2", createdMs: 1_800_000_010_000)]])
        await store.pullNow(reason: "event post")
        XCTAssertTrue(store.hasUnseenChanges)
        XCTAssertTrue(store.hintState.hasUnseenChanges, "the title hint's state has the dot as hasUnseenChanges does")
        store.markSeen()
        XCTAssertFalse(store.hasUnseenChanges)
        XCTAssertFalse(store.hintState.hasUnseenChanges)
        // The disk copy starts the next launch (offline: the config does not answer).
        let offline = FakeTransport()
        offline.offline = true
        let again = self.makeStore(offline, directory: directory)
        XCTAssertEqual(again.featureEnabled, true)
        XCTAssertEqual(again.tiles().map(\.id), ["bot2.b", "bot1.a"])
        XCTAssertEqual(again.seenRev, 4)
        await again.pullNow(reason: "launch")
        XCTAssertEqual(again.featureEnabled, true, "no answer keeps the last one")
        XCTAssertTrue(again.lastSyncFailed)
    }

    @MainActor
    func testHubChangedMergesInlineData() async {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 5, "widgets": [self.meta("a", createdMs: 1_800_000_000_000, dataRev: 3, data: ["n": 1])]])
        transport.set("GET", "v1/hub/widgets/bot1/a/html", text: "<div>a</div>")
        let store = self.makeStore(transport)
        await store.pullNow(reason: "launch")
        var notified = 0
        _ = store.addObserver {
            notified += 1
        }
        // A data tick with the data inline: applied, no pull (the index's revision did not move).
        XCTAssertFalse(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 5, dataRev: 4, data: .some("{\"n\":2}"))))
        XCTAssertEqual(store.widget("bot1.a")?.data, "{\"n\":2}")
        XCTAssertEqual(store.widget("bot1.a")?.dataRev, 4)
        XCTAssertEqual(store.widget("bot1.a")?.publicData, "{\"n\":2}")
        XCTAssertEqual(notified, 1)
        // An older tick arriving late changes nothing.
        XCTAssertFalse(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 5, dataRev: 3, data: .some("{\"n\":0}"))))
        XCTAssertEqual(store.widget("bot1.a")?.data, "{\"n\":2}")
        // Template fields inline.
        XCTAssertFalse(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 5, dataRev: 5, fields: .some("{\"value\":\"9\"}"))))
        XCTAssertEqual(store.widget("bot1.a")?.fields, "{\"value\":\"9\"}")
        // A list read before the tick does not roll it back.
        store.apply(RelayHubList(widgets: [RelayHubWidget.decode(self.meta("a", createdMs: 1_800_000_000_000, dataRev: 3, data: ["n": 1]))!], mutedBots: [], rev: 5))
        XCTAssertEqual(store.widget("bot1.a")?.dataRev, 5)
        XCTAssertEqual(store.widget("bot1.a")?.data, "{\"n\":2}")
        // The next revision applies and moves the device's rev (data ticks move it too).
        XCTAssertFalse(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 6, dataRev: 6, data: .some("{\"n\":3}"))))
        XCTAssertEqual(store.rev, 6)
        XCTAssertTrue(store.hasUnseenChanges)
        // A gap (a missed event), meta, an unknown widget, a post, a remove or a mute: a pull.
        XCTAssertTrue(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 8, dataRev: 7, data: .some("{}"))))
        XCTAssertTrue(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 6, dataRev: 7, htmlRev: "7", meta: true)))
        XCTAssertTrue(store.apply(RelayHubChange(bot: "bot1", slug: "zz", kind: .update, rev: 5, dataRev: 1, data: .some("{}"))))
        XCTAssertTrue(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .post, rev: 6)))
        XCTAssertTrue(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .remove, rev: 6)))
        XCTAssertTrue(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .mute, rev: 6)))
        XCTAssertTrue(store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 5)), "an update that carries nothing pulls")
    }

    @MainActor
    func testPersonsControls() async throws {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", createdMs: 1_800_000_010_000), self.meta("c", bot: "bot2", createdMs: 1_800_000_020_000)]])
        transport.set("DELETE", "v1/hub/widgets/bot1/b", json: ["ok": true])
        transport.set("PUT", "v1/hub/mute", json: ["ok": true])
        let directory = self.tempDirectory()
        let store = self.makeStore(transport, directory: directory)
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.tiles().map(\.id), ["bot2.c", "bot1.b", "bot1.a"])
        store.moveToTop("bot1.a")
        store.setSize(.m, for: "bot1.a")
        XCTAssertEqual(store.tiles().map(\.id), ["bot1.a", "bot2.c", "bot1.b"])
        XCTAssertEqual(store.tiles().first?.size, .m)
        // Local to the device, kept on disk.
        let reopened = self.makeStore(FakeTransport(), directory: directory)
        XCTAssertEqual(reopened.layout.order, ["bot1.a"])
        XCTAssertEqual(reopened.layout.sizes["bot1.a"], .m)
        // The bot's own size again clears the override.
        store.setSize(.s, for: "bot1.a")
        XCTAssertNil(store.layout.sizes["bot1.a"])

        // Remove: gone at once, the server told.
        let ok = await store.remove("bot1.b")
        XCTAssertTrue(ok)
        XCTAssertEqual(transport.count("DELETE", "v1/hub/widgets/bot1/b"), 1)
        XCTAssertNil(store.widget("bot1.b"))

        // Mute: the bot's widgets hide, the footer lists it; the server is told.
        transport.set("GET", "v1/hub", json: ["rev": 2, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("c", bot: "bot2", createdMs: 1_800_000_020_000, extra: ["muted": true])], "muted_bots": [["id": "bot2", "display_name": "Weather"]]])
        await store.setMuted(bot: "bot2", muted: true)
        let put = try XCTUnwrap(transport.requests.last { $0.method == "PUT" })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: put.body ?? Data()) as? [String: Any])
        XCTAssertEqual(body["bot"] as? String, "bot2")
        XCTAssertEqual(body["muted"] as? Bool, true)
        XCTAssertEqual(store.tiles().map(\.id), ["bot1.a"])
        XCTAssertEqual(store.mutedBots, [RelayHubMutedBot(bot: "bot2", name: "Weather")])
        // Unmute.
        transport.set("GET", "v1/hub", json: ["rev": 3, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("c", bot: "bot2", createdMs: 1_800_000_020_000)], "muted_bots": []])
        await store.setMuted(bot: "bot2", muted: false)
        XCTAssertEqual(Set(store.tiles().map(\.id)), ["bot1.a", "bot2.c"])
        XCTAssertTrue(store.mutedBots.isEmpty)

        // A refused remove comes back with the next pull.
        transport.set("DELETE", "v1/hub/widgets/bot1/a", status: 500, json: ["error": "x"])
        let refused = await store.remove("bot1.a")
        XCTAssertFalse(refused)
        XCTAssertNotNil(store.widget("bot1.a"))
    }

    @MainActor
    func testRepostAfterRemovalIsANewWidget() async {
        // The server starts html_rev and data_rev over for a slug posted again after a removal; created_at tells.
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("a", createdMs: 1_800_000_000_000, dataRev: 5, data: ["n": 5])]])
        transport.set("GET", "v1/hub/widgets/bot1/a/html", text: "<div>old</div>")
        let store = self.makeStore(transport)
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.html(for: store.widget("bot1.a")!), "<div>old</div>")
        transport.set("GET", "v1/hub", json: ["rev": 3, "widgets": [self.meta("a", createdMs: 1_800_000_050_000, dataRev: 1, data: ["n": 1])]])
        transport.set("GET", "v1/hub/widgets/bot1/a/html", text: "<div>new</div>")
        await store.pullNow(reason: "event post")
        let again = store.widget("bot1.a")!
        XCTAssertEqual(again.htmlRev, "7", "the same html_rev as before")
        XCTAssertEqual(store.html(for: again), "<div>new</div>", "not the old incarnation's cached html")
        XCTAssertEqual(again.dataRev, 1)
        XCTAssertEqual(again.data, "{\"n\":1}", "not the old incarnation's newer data_rev")
        XCTAssertEqual(transport.count("GET", "v1/hub/widgets/bot1/a/html"), 2)
    }

    @MainActor
    func testHtmlCacheOfOneSlugLeavesAnotherThatStartsWithIt() async {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("foo", createdMs: 1_800_000_000_000), self.meta("foo-bar", createdMs: 1_800_000_000_000)]])
        transport.set("GET", "v1/hub/widgets/bot1/foo/html", text: "<div>foo</div>")
        transport.set("GET", "v1/hub/widgets/bot1/foo-bar/html", text: "<div>foo-bar</div>")
        let store = self.makeStore(transport)
        await store.pullNow(reason: "launch")
        // A new html revision of foo is fetched; foo-bar's file stays.
        transport.set("GET", "v1/hub", json: ["rev": 2, "widgets": [self.meta("foo", createdMs: 1_800_000_000_000, extra: ["html_rev": 8]), self.meta("foo-bar", createdMs: 1_800_000_000_000)]])
        transport.set("GET", "v1/hub/widgets/bot1/foo/html", text: "<div>foo 8</div>")
        await store.pullNow(reason: "event update")
        XCTAssertEqual(store.html(for: store.widget("bot1.foo")!), "<div>foo 8</div>")
        XCTAssertEqual(store.html(for: store.widget("bot1.foo-bar")!), "<div>foo-bar</div>")
        XCTAssertEqual(transport.count("GET", "v1/hub/widgets/bot1/foo-bar/html"), 1)
    }

    @MainActor
    func testRemoveIsNotUndoneByAListReadBeforeIt() async {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", createdMs: 1_800_000_010_000)]])
        transport.set("DELETE", "v1/hub/widgets/bot1/a", json: ["ok": true])
        let store = self.makeStore(transport)
        await store.pullNow(reason: "launch")
        _ = await store.remove("bot1.a")
        // A list read before the DELETE landed still has it: the tile stays away.
        await store.pullNow(reason: "event update")
        XCTAssertNil(store.widget("bot1.a"))
        // The bot posts it again after the removal (after_removal): a new widget shows.
        transport.set("GET", "v1/hub", json: ["rev": 3, "widgets": [self.meta("a", createdMs: 1_800_000_090_000), self.meta("b", createdMs: 1_800_000_010_000)]])
        await store.pullNow(reason: "event post")
        XCTAssertNotNil(store.widget("bot1.a"))
    }

    /// QA 2026-12-14: Remove without a connection took the card away and the next pull brought it back; the server
    /// never heard of it. Now the remove waits (on disk too) and goes when the server answers.
    @MainActor
    func testRemoveOfflineIsSentWhenBack() async {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", createdMs: 1_800_000_010_000)]])
        transport.set("DELETE", "v1/hub/widgets/bot1/a", json: ["ok": true])
        let directory = self.tempDirectory()
        let store = self.makeStore(transport, directory: directory)
        await store.pullNow(reason: "launch")
        transport.offline = true
        let removed = await store.remove("bot1.a")
        XCTAssertTrue(removed, "queued, not refused")
        XCTAssertNil(store.widget("bot1.a"))
        // Relaunched while still offline: still gone.
        let relaunched = self.makeStore(transport, directory: directory)
        XCTAssertNil(relaunched.widget("bot1.a"))
        // Back online but the server fails (503): not a refusal, the remove stays queued and the card away.
        transport.offline = false
        transport.set("DELETE", "v1/hub/widgets/bot1/a", status: 503, json: ["error": "unavailable"])
        await relaunched.pullNow(reason: "connected")
        XCTAssertNil(relaunched.widget("bot1.a"))
        XCTAssertEqual(relaunched.pendingRemoves.count, 1)
        // The server answers: the queued remove goes, the card stays away.
        transport.set("DELETE", "v1/hub/widgets/bot1/a", json: ["ok": true])
        await relaunched.pullNow(reason: "connected")
        XCTAssertNil(relaunched.widget("bot1.a"))
        XCTAssertEqual(transport.count("DELETE", "v1/hub/widgets/bot1/a"), 3)
        XCTAssertTrue(relaunched.pendingRemoves.isEmpty)
        // The bot posts it again later: a new card, shown.
        transport.set("GET", "v1/hub", json: ["rev": 4, "widgets": [self.meta("a", createdMs: 1_800_000_050_000), self.meta("b", createdMs: 1_800_000_010_000)]])
        await relaunched.pullNow(reason: "event post")
        XCTAssertNotNil(relaunched.widget("bot1.a"))
    }

    @MainActor
    func testExpiredWidgetsHideByTheClock() async {
        let transport = FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("a", createdMs: 1_800_000_000_000, extra: ["expires_at": 1_800_000_030_000]), self.meta("b", createdMs: 1_800_000_000_000)]])
        let store = self.makeStore(transport, now: self.t0.addingTimeInterval(60))
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.tiles().map(\.id), ["bot1.b"])
        XCTAssertEqual(transport.count("GET", "v1/hub/widgets/bot1/a/html"), 0, "an expired widget's html is not fetched")
    }

    // MARK: The pull

    @MainActor
    func testPullThresholdLocksOnceAndOpens() {
        var events: [RelayHubPullController.Event] = []
        var available = true
        let pull = RelayHubPullController(source: nil, isAvailable: { available }, geometry: { nil })
        pull.playsHaptic = false
        pull.onEvent = { events.append($0) }
        pull.dragBegan()
        pull.dragChanged(distance: 30)
        pull.dragChanged(distance: 69)
        XCTAssertFalse(pull.locked)
        pull.dragChanged(distance: 71)
        pull.dragChanged(distance: 90)
        XCTAssertTrue(pull.locked)
        XCTAssertEqual(events.filter { $0 == .locked }.count, 1, "one haptic, once")
        // Back a little: still locked (hysteresis); back past it: unlocked.
        pull.dragChanged(distance: 55)
        XCTAssertTrue(pull.locked)
        pull.dragChanged(distance: 45)
        XCTAssertFalse(pull.locked)
        pull.dragChanged(distance: 80)
        XCTAssertTrue(pull.dragEnded())
        XCTAssertEqual(events.last, .ended(open: true))

        // Released before the threshold: springs back.
        events.removeAll()
        pull.dragBegan()
        pull.dragChanged(distance: 50)
        XCTAssertFalse(pull.dragEnded())
        XCTAssertEqual(events.last, .ended(open: false))

        // No Hub: nothing at all.
        available = false
        events.removeAll()
        pull.dragBegan()
        pull.dragChanged(distance: 120)
        XCTAssertFalse(pull.dragEnded())
        XCTAssertFalse(events.contains(.locked))
    }
}
