import XCTest
@testable import RelayAppsCore

/// The replicated inputs (design §3.6, §4.7): the event log (ring, merge by id, clamped clocks, outbox replay), the
/// state (last write wins, limits) and the engagement counters.
final class RelevanceStoreTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // The English words the assertions read (the interface's language is the device's otherwise).
        RelayAppsStrings.language = .en
    }

    private let day = Relex.dayMs
    private let now = 1_796_450_400_000.0

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("relevance-store-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testAppendAssignsIdsAndKeepsLogOrder() throws {
        var log = RelevanceEventLog()
        try log.append(RelexEvent(t: now, type: "b"), now: now)
        try log.append(RelexEvent(t: now - 1000, type: "a"), now: now)
        XCTAssertEqual(log.events.map(\.type), ["a", "b"])
        XCTAssertTrue(log.events.allSatisfy { $0.id?.isEmpty == false })
        // A device's ids: `<device>:<time-ordered>` (SPEC §7), so this device's writes of one millisecond keep their order.
        try log.append(RelexEvent(t: now, type: "c", device: "phone-1"), now: now)
        try log.append(RelexEvent(t: now, type: "d", device: "phone-1"), now: now)
        XCTAssertEqual(log.events.suffix(2).map(\.type), ["c", "d"])
        XCTAssertTrue(log.events.last?.id?.hasPrefix("phone-1:") == true)
        XCTAssertEqual(log.pending().count, 4)
    }

    func testPropsOverTheLimitAreRefused() {
        var log = RelevanceEventLog()
        let big = RelexValue.map(["text": .string(String(repeating: "x", count: 300))])
        XCTAssertThrowsError(try log.append(RelexEvent(t: now, type: "a", props: big), now: now)) { error in
            XCTAssertEqual(error as? RelevanceStoreError, .tooLarge)
        }
        XCTAssertThrowsError(try log.append(RelexEvent(t: now, type: ""), now: now))
        XCTAssertThrowsError(try log.append(RelexEvent(t: now, type: "tap", widget: "w"), now: now))
    }

    func testMergeIsAUnionById() throws {
        var log = RelevanceEventLog()
        try log.append(RelexEvent(id: "local", t: now - 10, type: "x"), now: now)
        let remote = [RelexEvent(id: "r1", t: now - 20, type: "y"), RelexEvent(id: "local", t: now - 10, type: "x"), RelexEvent(id: "r2", t: now - 5, type: "z")]
        XCTAssertTrue(log.merge(remote, seq: 7, now: now))
        XCTAssertEqual(log.events.map(\.id), ["r1", "local", "r2"])
        XCTAssertEqual(log.serverSeq, 7)
        // Merging the same again changes nothing.
        XCTAssertFalse(log.merge(remote, seq: 7, now: now))
        // An event without an id from the server is not merged (ids are the merge key).
        XCTAssertFalse(log.merge([RelexEvent(t: now, type: "anon")], now: now))
    }

    func testClocksAreClamped() throws {
        var log = RelevanceEventLog()
        // A remote event "from the future" is clamped to the server's time; one within five minutes is kept.
        log.merge([RelexEvent(id: "f", t: now + 30 * day, type: "bought"), RelexEvent(id: "ok", t: now + 60_000, type: "x")], now: now, serverNow: now)
        XCTAssertEqual(log.events.first { $0.id == "f" }?.t, now)
        XCTAssertEqual(log.events.first { $0.id == "ok" }?.t, now + 60_000)
        // A local event ahead of the device's clock is written at now.
        try log.append(RelexEvent(id: "l", t: now + day, type: "y"), now: now)
        XCTAssertEqual(log.events.first { $0.id == "l" }?.t, now)
    }

    func testTheRingKeeps500EventsAnd90Days() throws {
        var log = RelevanceEventLog()
        let old = (0 ..< 10).map { RelexEvent(id: "old\($0)", t: now - 100 * day + Double($0), type: "x") }
        let recent = (0 ..< 600).map { RelexEvent(id: String(format: "r%04d", $0), t: now - Double(600 - $0) * 1000, type: "x") }
        log.merge(old + recent, now: now)
        XCTAssertEqual(log.events.count, RelevanceLimits.eventsPerApp)
        XCTAssertFalse(log.events.contains { $0.id?.hasPrefix("old") == true })
        XCTAssertEqual(log.events.last?.id, "r0599")
        XCTAssertEqual(log.events.first?.id, "r0100")
    }

    func testUnsentEventsSurviveTheRing() throws {
        var log = RelevanceEventLog()
        try log.append(RelexEvent(id: "mine", t: now - 91 * day, type: "x"), now: now - 91 * day)
        log.merge((0 ..< 600).map { RelexEvent(id: "r\($0)", t: now - Double($0), type: "x") }, now: now)
        XCTAssertTrue(log.events.contains { $0.id == "mine" })
        log.acknowledge(["mine"], seq: 3)
        log.merge([RelexEvent(id: "one-more", t: now, type: "x")], now: now)
        XCTAssertFalse(log.events.contains { $0.id == "mine" })
    }

    func testOutboxIsReplayedAfterARelaunch() throws {
        let directory = self.tempDirectory()
        let store = RelevanceStore(app: "coffee", device: "phone", directory: directory)
        try store.append(type: "buy-beans.started", props: .map(["title": .string("Beans")]), at: now)
        try store.append(type: "brewed", widget: "buy", at: now + 1000)
        try store.setState("list_count", .number(3), at: now)
        let relaunched = RelevanceStore(app: "coffee", device: "phone", directory: directory)
        XCTAssertEqual(relaunched.pendingEvents().map(\.type), ["buy-beans.started", "brewed"])
        XCTAssertEqual(relaunched.pendingEvents().first?.props["title"], .string("Beans"))
        XCTAssertEqual(relaunched.pendingState().keys.sorted(), ["list_count"])
        relaunched.acknowledgeEvents(relaunched.pendingEvents().compactMap(\.id), seq: 12)
        relaunched.acknowledgeState(relaunched.pendingState())
        let third = RelevanceStore(app: "coffee", device: "phone", directory: directory)
        XCTAssertTrue(third.pendingEvents().isEmpty)
        XCTAssertTrue(third.pendingState().isEmpty)
        XCTAssertEqual(third.log.serverSeq, 12)
        XCTAssertEqual(third.log.events.count, 2)
        XCTAssertEqual(third.state.value["list_count"], .number(3))
    }

    func testStateIsLastWriteWins() throws {
        var state = RelevanceAppState()
        try state.set("workout", .map(["active": .bool(true)]), t: 100, device: "phone")
        // An older write from another device loses; a newer one wins; equal times go to the greater device id.
        state.merge(["workout": .init(value: .map(["active": .bool(false)]), t: 50, device: "ipad")])
        XCTAssertEqual(state.value["workout"]["active"], .bool(true))
        state.merge(["workout": .init(value: .map(["active": .bool(false)]), t: 200, device: "ipad")])
        XCTAssertEqual(state.value["workout"]["active"], .bool(false))
        state.merge(["workout": .init(value: .number(1), t: 200, device: "aaa")])
        XCTAssertEqual(state.value["workout"]["active"], .bool(false))
        state.merge(["workout": .init(value: .number(2), t: 200, device: "zzz")])
        XCTAssertEqual(state.value["workout"], .number(2))
        // A delete is a null that wins like any write, and reads as absent.
        try state.set("workout", .null, t: 300, device: "phone")
        XCTAssertEqual(state.value["workout"], .null)
        state.merge(["workout": .init(value: .number(9), t: 250, device: "ipad")])
        XCTAssertEqual(state.value["workout"], .null)
    }

    func testStateLimits() throws {
        var state = RelevanceAppState()
        XCTAssertThrowsError(try state.set("big", .string(String(repeating: "x", count: 5000)), t: 1, device: "d"))
        for index in 0 ..< 8 {
            try state.set("k\(index)", .string(String(repeating: "x", count: 3900)), t: 1, device: "d")
        }
        XCTAssertThrowsError(try state.set("k9", .string(String(repeating: "x", count: 3900)), t: 1, device: "d")) { error in
            XCTAssertEqual(error as? RelevanceStoreError, .tooLarge)
        }
    }

    func testEngagementCountersFeedTheEvaluator() {
        var engagement = RelevanceEngagement()
        for index in 0 ..< 3 {
            engagement.noteSeen(widget: "buy", at: now - Double(index) * 3_600_000)
        }
        engagement.noteUsed(widget: "buy", .tap, at: now - 7_200_000 + 1)
        engagement.noteSeen(widget: "other", at: now)
        let moscow = TimeZone(identifier: "Europe/Moscow")!
        // `now` is 09:00 in Moscow: the three impressions are all on 2026-12-05 there.
        let daily = engagement.dailyAggregates(timeZone: moscow)
        XCTAssertEqual(daily["buy"]?.days, ["2026-12-05": .init(seen: 3, used: 1)])
        XCTAssertEqual(daily["buy"]?.lastSeen, now)
        // Another device's counters count too (seen_count reads the sum over devices): today's at its last impression,
        // an earlier day's at that day's last instant.
        engagement.mergeRemote(device: "ipad", ["buy": .init(days: ["2026-12-05": .init(seen: 2), "2026-12-01": .init(seen: 1, used: 1)], lastSeen: now - 3 * 3_600_000, lastUsed: now - 4 * day)])
        let events = engagement.events(widget: "buy", timeZone: moscow)
        XCTAssertEqual(events.filter { $0.type == "shown" && $0.t == now - 3 * 3_600_000 }.count, 2)
        XCTAssertEqual(events.filter { $0.type == "tap" && $0.t == now - 4 * day }.count, 1)
        let inputs = RelexInputs(now: now, events: events, widget: "buy")
        func value(_ ir: RelexValue) -> RelexValue? {
            return RelexEvaluator.value(of: RelexNode(ir: ir), inputs: inputs)?.value
        }
        XCTAssertEqual(value(.list([.string("seen_count")])), .number(6))
        XCTAssertEqual(value(.list([.string("used_count")])), .number(2))
        // Shown after the last use (here, 2 h ago): this device's two since then and the iPad's two of 06:00 are not.
        XCTAssertEqual(value(.list([.string("ignored_count")])), .number(2))
        // The wire shape (SPEC §7).
        let json = String(decoding: try! JSONEncoder().encode(daily["buy"]!), as: UTF8.self)
        XCTAssertTrue(json.contains("\"last_seen\"") && json.contains("\"2026-12-05\""))
    }

    /// The server's `reset: true`: its events replace the copy; this device's unsent ones stay.
    func testReplaceKeepsUnsentEvents() throws {
        var log = RelevanceEventLog()
        log.merge([RelexEvent(id: "old", t: now - 10, type: "x")], seq: 40, now: now)
        try log.append(RelexEvent(id: "mine", t: now - 5, type: "y"), now: now)
        log.replace(with: [RelexEvent(id: "s1", t: now - 20, type: "z")], seq: 3, now: now)
        XCTAssertEqual(log.events.map(\.id), ["s1", "mine"])
        XCTAssertEqual(log.serverSeq, 3)
        XCTAssertEqual(log.pending().map(\.id), ["mine"])
    }

    /// A file missing a key keeps what it has (no reset of the whole log or state).
    func testFilesDecodeWithMissingKeys() throws {
        let log = try JSONDecoder().decode(RelevanceEventLog.self, from: Data(#"{"events":[{"id":"a","t":1,"type":"x"}]}"#.utf8))
        XCTAssertEqual(log.events.map(\.id), ["a"])
        XCTAssertEqual(log.serverSeq, 0)
        let state = try JSONDecoder().decode(RelevanceAppState.self, from: Data(#"{"entries":{"k":{"value":1,"t":2,"device":"d"}}}"#.utf8))
        XCTAssertEqual(state.value["k"], .number(1))
        XCTAssertNoThrow(try JSONDecoder().decode(RelevanceEngagement.self, from: Data("{}".utf8)))
        let person = try JSONDecoder().decode(RelevancePersonState.self, from: Data(#"{"pins":["app:a"]}"#.utf8))
        XCTAssertEqual(person.pins, ["app:a"])
    }

    func testResetClearsLogStateAndCounters() throws {
        let store = RelevanceStore(app: "a", device: "d", directory: nil)
        try store.append(type: "x", at: now)
        try store.setState("k", .bool(true), at: now)
        store.noteSeen(widget: "w", at: now)
        store.reset()
        XCTAssertTrue(store.log.events.isEmpty)
        XCTAssertEqual(store.state.value, .emptyMap)
        XCTAssertTrue(store.engagement.local.isEmpty)
    }

    func testChangesNotify() throws {
        let store = RelevanceStore(app: "a", device: "d", directory: nil)
        var count = 0
        store.onChange = { count += 1 }
        try store.append(type: "x", at: now)
        try store.setState("k", .bool(true), at: now)
        store.noteUsed(widget: "w", .open, at: now)
        store.mergeEvents([RelexEvent(id: "r", t: now, type: "y")], seq: 1, now: now)
        store.mergeEvents([RelexEvent(id: "r", t: now, type: "y")], seq: 1, now: now) // nothing new
        XCTAssertEqual(count, 4)
    }
}
