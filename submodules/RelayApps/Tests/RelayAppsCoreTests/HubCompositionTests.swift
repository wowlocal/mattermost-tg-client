import XCTest
import UIKit
@testable import RelayAppsCore

/// The Hub composed by relevance (relevance design §2.6, P4): `RelayHubComposer` over the engine's verdicts, and the
/// store with a relevance source (pins, the person's choices, Smart Hub, stickiness).
final class HubCompositionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // The English words the assertions read (the interface's language is the device's otherwise).
        RelayAppsStrings.language = .en
    }

    @MainActor
    final class FakeSource: RelayHubRelevanceSource {
        var verdicts: [String: RelevanceVerdict] = [:]
        var scenes: [String: RelevanceActiveScene] = [:]
        var pins: [String] = []
        var calls: [String] = []

        func hubVerdicts(for ids: [String]) -> [String: RelevanceVerdict] {
            return self.verdicts.filter { ids.contains($0.key) }
        }

        func hubScenes() -> [String: RelevanceActiveScene] {
            return self.scenes
        }

        var hubPins: [String] {
            return self.pins
        }

        func hubPin(_ id: String, at index: Int?) {
            self.pins.removeAll { $0 == id }
            self.pins.insert(id, at: min(index ?? self.pins.count, self.pins.count))
            self.calls.append("pin \(id) \(index.map { "\($0)" } ?? "end")")
        }

        func hubUnpin(_ id: String) {
            self.pins.removeAll { $0 == id }
            self.calls.append("unpin \(id)")
        }

        func hubSnooze(_ id: String, _ option: RelevancePerson.SnoozeOption) {
            self.calls.append("snooze \(id) \(option.rawValue)")
            self.verdicts[id] = RelevanceVerdict(show: false, by: .snooze, reason: "You asked to be reminded later", until: 1_800_000_000_000)
        }

        func hubEndSnooze(_ id: String) {
            self.calls.append("end-snooze \(id)")
        }

        func hubShowLess(_ id: String) {
            self.calls.append("show-less \(id)")
        }

        func hubShowNow(_ id: String) {
            self.calls.append("show-now \(id)")
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func widget(_ slug: String, bot: String = "bot1", created: TimeInterval, size: RelayHubSize = .s, sizes: [RelayHubSize]? = nil) -> RelayHubWidget {
        return RelayHubWidget(id: "\(bot).\(slug)", bot: bot, botUsername: bot, slug: slug, title: slug, size: size, sizes: sizes, htmlRev: "1", createdAt: self.t0.addingTimeInterval(created))
    }

    private func shown(_ priority: Int, size: String? = nil, reason: String? = nil) -> RelevanceVerdict {
        return RelevanceVerdict(show: true, by: .rule, rule: "r", priority: priority, size: size, reason: reason)
    }

    private func ids(_ tiles: [RelayHubTile]) -> [String] {
        return tiles.map { $0.widget.slug }
    }

    private func compose(_ widgets: [RelayHubWidget], pins: [String] = [], verdicts: [String: RelevanceVerdict], scenes: [String: RelevanceActiveScene] = [:], capacity: Int = 6, smart: Bool = true, previous: [String] = [], layout: RelayHubLayoutState = RelayHubLayoutState()) -> RelayHubComposed {
        return RelayHubComposer.compose(widgets: widgets, layout: layout, pins: pins, verdicts: verdicts, scenes: scenes, capacity: capacity, smart: smart, previous: previous, now: self.t0.addingTimeInterval(100))
    }

    // MARK: The composition

    func testPinsFirstThenPriorityIntoTheBudget() {
        let widgets = [self.widget("notes", created: 1), self.widget("weather", created: 2, sizes: [.s, .m]), self.widget("meeting", created: 3, sizes: [.s, .m]), self.widget("water", created: 4), self.widget("extra", created: 5)]
        let verdicts: [String: RelevanceVerdict] = [
            "bot1.weather": self.shown(84, size: "m", reason: "Rain is likely within three hours"),
            "bot1.meeting": self.shown(93, size: "m", reason: "Design review"),
            "bot1.water": self.shown(80, reason: "Time for a glass of water"),
        ]
        let result = self.compose(widgets, pins: ["bot1.notes"], verdicts: verdicts)
        // The pin first; then meeting (93 → 90, m), then water and weather (80 each; the person's order, newest first,
        // breaks the tie): 1 + 2 + 1 + 2 = 6 units; the spec-less extra (50) waits behind "1 more". Back-fill (SPEC §4):
        // the small water moves up into the half-row hole the pin leaves before the wide meeting.
        XCTAssertEqual(self.ids(result.tiles), ["notes", "water", "meeting", "weather"])
        XCTAssertEqual(result.tiles.map(\.size), [.s, .s, .m, .m])
        XCTAssertEqual(result.units, 6)
        XCTAssertEqual(self.ids(result.more), ["extra"])
        XCTAssertTrue(result.tiles[0].pinned)
        XCTAssertEqual(result.tiles[0].section, "pinned")
        XCTAssertEqual(result.tiles[1].section, "smart")
        XCTAssertEqual(result.tiles.first { $0.widget.slug == "meeting" }?.reason, "Design review", "a rule placed it: the menu's title line")
        XCTAssertEqual(result.hintLabel, "Design review", "priority 90 or more: the hint's label")
        XCTAssertEqual(result.hintBots, ["bot1"])
        XCTAssertTrue(result.smart)
    }

    func testHiddenWithReasonsAndATileThatShrinksToFit() {
        let widgets = [self.widget("a", created: 1, size: .m, sizes: [.s, .m]), self.widget("b", created: 2, size: .m, sizes: [.s, .m]), self.widget("c", created: 3, size: .m, sizes: [.s, .m]), self.widget("gone", created: 4)]
        let verdicts: [String: RelevanceVerdict] = [
            "bot1.a": self.shown(70),
            "bot1.b": self.shown(60),
            "bot1.c": self.shown(55),
            "bot1.gone": RelevanceVerdict(show: false, by: .rule, reason: "No parcel on the way"),
        ]
        let result = self.compose(widgets, verdicts: verdicts, capacity: 5)
        // a m (2), b m (2), then c does not fit at m and tries s (1): 5 units.
        XCTAssertEqual(self.ids(result.tiles), ["a", "b", "c"])
        XCTAssertEqual(result.tiles.map(\.size), [.m, .m, .s])
        XCTAssertEqual(result.hidden.map(\.widget.slug), ["gone"])
        XCTAssertEqual(result.hidden.first?.reason, "No parcel on the way")
        XCTAssertNil(result.hintLabel)
    }

    /// Off is ranking off, not rules off (owner report 2026-12-21): the bot's hide still hides (SPEC §4, "Smart Hub off").
    func testSmartHubOffIsThePersonsOrderAndABotsHideStillHides() {
        let widgets = [self.widget("a", created: 1), self.widget("b", created: 2), self.widget("c", created: 3), self.widget("d", created: 4)]
        let verdicts: [String: RelevanceVerdict] = ["bot1.a": self.shown(99, reason: "Needs you"), "bot1.b": RelevanceVerdict(show: false, by: .rule, reason: "x"), "bot1.d": self.shown(10)]
        var layout = RelayHubLayoutState()
        layout.moveToTop("bot1.a", now: self.t0.addingTimeInterval(50))
        let result = self.compose(widgets, verdicts: verdicts, capacity: 1, smart: false, layout: layout)
        XCTAssertEqual(self.ids(result.tiles), ["a", "d", "c"], "the static order: the move, then newest; b's rule hides it")
        XCTAssertTrue(result.more.isEmpty, "no budget when off")
        XCTAssertEqual(result.hidden.map(\.widget.slug), ["b"])
        XCTAssertEqual(result.hidden.first?.reason, "x")
        XCTAssertNil(result.hintLabel)
        XCTAssertFalse(result.smart)
        XCTAssertEqual(result.tiles.first?.section, "manual")
    }

    func testStickinessKeepsTheLastShownAheadOfANearEqual() {
        let widgets = [self.widget("a", created: 1), self.widget("b", created: 2)]
        let verdicts: [String: RelevanceVerdict] = ["bot1.a": self.shown(60), "bot1.b": self.shown(65)]
        XCTAssertEqual(self.ids(self.compose(widgets, verdicts: verdicts).tiles), ["b", "a"])
        // a was shown at the last appearance: +10 beats b's 5 more.
        XCTAssertEqual(self.ids(self.compose(widgets, verdicts: verdicts, previous: ["bot1.a"]).tiles), ["a", "b"])
    }

    func testAScenesSlotsAndWhatItLeavesOut() {
        let widgets = [self.widget("weather", created: 1, sizes: [.s, .m]), self.widget("commute", created: 2, sizes: [.s, .m]), self.widget("tasks", created: 3), self.widget("urgent", created: 4), self.widget("other", bot: "bot2", created: 5)]
        let scene = RelevanceActiveScene(id: "morning", name: "Morning", priority: 72, slots: [.init(widget: "commute", size: "m"), .init(widget: "weather", size: "m")])
        let verdicts: [String: RelevanceVerdict] = ["bot1.urgent": self.shown(95, reason: "Order waiting for your OK")]
        let result = self.compose(widgets, verdicts: verdicts, scenes: ["bot1": scene], capacity: 10)
        // urgent (95) breaks through the scene; the scene's slots in its order and sizes at 72; bot2's widget (50)
        // is not the scene's business; tasks is not part of Morning. Back-fill: bot2's small tile fills the half row
        // after the small urgent one, before the scene's wide slots.
        XCTAssertEqual(self.ids(result.tiles), ["urgent", "other", "commute", "weather"])
        XCTAssertEqual(result.tiles.first { $0.widget.slug == "commute" }?.size, .m)
        XCTAssertEqual(result.hidden.map(\.widget.slug), ["tasks"])
        XCTAssertEqual(result.hidden.first?.reason, "Not part of Morning")
        XCTAssertEqual(result.hidden.first?.by, "scene")
        XCTAssertEqual(result.scenes, ["bot1": "Morning"])
        XCTAssertEqual(result.hintLabel, "Order waiting for your OK")
    }

    func testMutedAndExpiredAreNotCandidates() {
        var muted = self.widget("m", created: 1)
        muted.muted = true
        var expired = self.widget("e", created: 2)
        expired.expiresAt = self.t0
        let result = self.compose([muted, expired, self.widget("ok", created: 3)], verdicts: [:])
        XCTAssertEqual(self.ids(result.tiles), ["ok"])
        XCTAssertTrue(result.hidden.isEmpty)
    }

    // MARK: The store with a source

    @MainActor
    private func store(_ widgets: [[String: Any]]) async throws -> (RelayHubStore, FakeSource) {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": widgets])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-compose-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let at = self.t0.addingTimeInterval(60)
        let store = RelayHubStore(account: RelayAppsAccountKey("compose"), transport: transport, directory: directory, now: { at }, observeApp: false)
        let source = FakeSource()
        store.relevanceSource = source
        store.capacity = 6
        await store.pullNow(reason: "launch")
        return (store, source)
    }

    private func meta(_ slug: String, createdMs: Int64, size: String = "s", sizes: [String] = ["s", "m"]) -> [String: Any] {
        return ["bot": "bot1", "bot_display_name": "Bot", "channel_id": "dm", "slug": slug, "title": slug, "size": size, "sizes": sizes, "data": ["v": 1], "data_rev": 1, "html_rev": 1, "created_at": createdMs, "updated_at": createdMs]
    }

    @MainActor
    func testStoreComposesWithItsSourceAndForwardsThePersonsChoices() async throws {
        let (store, source) = try await self.store([self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", createdMs: 1_800_000_010_000), self.meta("c", createdMs: 1_800_000_020_000)])
        source.verdicts = ["bot1.a": self.shown(92, reason: "Needs you")]
        XCTAssertEqual(store.tiles().map(\.widget.slug), ["a", "c", "b"])
        XCTAssertEqual(store.hintLabel, "Needs you")
        XCTAssertTrue(store.hasRelevance)

        // Move to Top is "pin at the top".
        store.moveToTop("bot1.b")
        XCTAssertEqual(source.pins, ["bot1.b"])
        XCTAssertEqual(store.tiles().first?.widget.slug, "b")
        XCTAssertTrue(store.tiles().first?.pinned ?? false)
        // Always Show pins at the end; Stop Always Showing unpins (and leaves the manual order).
        store.setAlwaysShow("bot1.c", true)
        XCTAssertEqual(source.pins, ["bot1.b", "bot1.c"])
        XCTAssertEqual(store.tiles().map(\.widget.slug), ["b", "c", "a"])
        store.setAlwaysShow("bot1.b", false)
        XCTAssertEqual(source.pins, ["bot1.c"])
        XCTAssertFalse(store.layout.order.contains("bot1.b"))
        // Hide for Now: hidden with the reason; Show Less, Show Now, End Snooze reach the engine.
        store.hideForNow("bot1.a", .tomorrow)
        XCTAssertFalse(store.tiles().contains { $0.widget.slug == "a" })
        XCTAssertEqual(store.compose().hidden.first?.reason, "You asked to be reminded later")
        XCTAssertTrue(store.compose().hidden.first?.snoozed ?? false)
        store.showLess("bot1.c")
        store.showNow("bot1.a")
        store.endSnooze("bot1.a")
        XCTAssertEqual(source.calls.suffix(4), ["snooze bot1.a tomorrow", "show-less bot1.c", "show-now bot1.a", "end-snooze bot1.a"])
    }

    @MainActor
    func testSmartHubSwitchAndStickinessAreKeptPerDevice() async throws {
        let (store, source) = try await self.store([self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", createdMs: 1_800_000_010_000)])
        source.verdicts = ["bot1.a": self.shown(60), "bot1.b": self.shown(65)]
        XCTAssertEqual(store.tiles().map(\.widget.slug), ["b", "a"])
        store.noteShown(["bot1.a"])
        XCTAssertEqual(store.tiles().map(\.widget.slug), ["a", "b"], "the last shown keeps its place")
        XCTAssertTrue(store.smartHub)
        store.smartHub = false
        XCTAssertFalse(store.compose().smart)
        XCTAssertEqual(store.tiles().map(\.widget.slug), ["b", "a"], "off: newest first, as the static Hub")
        let reopened = RelayHubStore(account: RelayAppsAccountKey("compose"), transport: HubTests.FakeTransport(), directory: store.directory, observeApp: false)
        XCTAssertEqual(reopened.layout.smart, false)
        XCTAssertEqual(reopened.layout.lastShown, ["bot1.a"])
    }

    @MainActor
    func testWithoutAnEngineTheStaticHub() async throws {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [self.meta("a", createdMs: 1_800_000_000_000), self.meta("b", createdMs: 1_800_000_010_000)]])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-static-\(UUID().uuidString)", isDirectory: true)
        let store = RelayHubStore(account: RelayAppsAccountKey("static-\(UUID().uuidString)"), transport: transport, directory: directory, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        await store.pullNow(reason: "launch")
        XCTAssertFalse(store.hasRelevance)
        let composed = store.compose()
        XCTAssertEqual(composed.tiles.map(\.widget.slug), ["b", "a"])
        XCTAssertEqual(composed.capacity, 0, "no budget")
        XCTAssertEqual(composed.tiles.first?.section, "static")
        try? FileManager.default.removeItem(at: directory)
    }
}
