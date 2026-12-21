import XCTest
import UIKit
@testable import RelayAppsCore

/// Data-conditional Hub cards (owner report 2026-12-21, rc-3): the agent's rain card, "show only while it rains", with
/// `otherwise: hide` over `data.now`. The exact spec, data and live binding the owner's agent posted. A hide verdict
/// hides on every Hub surface with Smart Hub on or off, and a shown card whose verdict turns to hide leaves an open
/// band or panel at once (relevance SPEC §4, "Smart Hub off, and what a hide means everywhere").
final class HubConditionalTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RelayAppsStrings.language = .en
    }

    static let rainSpec = #"{"v":1,"track":{},"lets":{},"rules":[{"id":"now","when":["==",["get",["var","data"],"now"],1],"do":"show","priority":88,"size":"m","reason":["Дождь идет сейчас"]}],"otherwise":{"id":"otherwise","do":"hide","reason":["Дождь не идет"]},"group":null}"#

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func rainFields(_ now: Int, title: String = "Дождь · 16:56") -> String {
        return #"{"soon":0,"wet":\#(now),"now":\#(now),"title":"\#(title)","value":"\#(now == 1 ? "идёт" : "нет")","caption":"Минск","tone":"neutral"}"#
    }

    /// The account's engine as the store's source, fed from the store's widgets on every ask (as `RelayAppsRelevance`
    /// is, by its early observer).
    @MainActor
    final class EngineSource: RelayHubRelevanceSource {
        let engine: RelevanceEngine
        weak var store: RelayHubStore?

        init(engine: RelevanceEngine) {
            self.engine = engine
        }

        func hubVerdicts(for ids: [String]) -> [String: RelevanceVerdict] {
            if let store = self.store {
                self.engine.setHubWidgets(store.widgets.map(RelayAppsRelevance.hubInput))
            }
            return self.engine.hubVerdicts(for: ids)
        }

        func hubScenes() -> [String: RelevanceActiveScene] { [:] }
        var hubPins: [String] { [] }
        func hubPin(_ id: String, at index: Int?) {}
        func hubUnpin(_ id: String) {}
        func hubSnooze(_ id: String, _ option: RelevancePerson.SnoozeOption) {}
        func hubEndSnooze(_ id: String) {}
        func hubShowLess(_ id: String) {}
        func hubShowNow(_ id: String) {}
    }

    @MainActor
    private func engine() -> RelevanceEngine {
        let at = self.t0
        return RelevanceEngine(device: RelevanceDevice(id: "phone-1", form: "phone"), directory: nil, clock: { at }, timeZone: { TimeZone(identifier: "Europe/Minsk")! })
    }

    // MARK: The engine: the exact spec and data

    @MainActor
    func testTheRainSpecHidesWithoutRainAndShowsWithIt() throws {
        let engine = self.engine()
        var rev = 0
        func verdict(_ fields: String) throws -> RelevanceVerdict {
            rev += 1
            engine.setHubWidgets([RelevanceHubWidget(id: "vitalik.rain", bot: "vitalik", slug: "rain", relevanceJSON: HubConditionalTests.rainSpec, data: try RelexValue(json: Data(fields.utf8)), dataEtag: "\(rev)")])
            return engine.hubVerdicts(for: ["vitalik.rain"])["vitalik.rain"]!
        }
        let dry = try verdict(HubConditionalTests.rainFields(0))
        XCTAssertFalse(dry.show)
        XCTAssertEqual(dry.by, .rule)
        XCTAssertEqual(dry.rule, "otherwise")
        XCTAssertEqual(dry.reason, "Дождь не идет")
        let wet = try verdict(HubConditionalTests.rainFields(1))
        XCTAssertTrue(wet.show)
        XCTAssertEqual(wet.rule, "now")
        XCTAssertEqual(wet.priority, 88)
        XCTAssertEqual(wet.size, "m")
        XCTAssertEqual(wet.reason, "Дождь идет сейчас")
        // A live source whose output has no `now` at all: null == 1 is false, so hidden (never fail open on data).
        XCTAssertFalse(try verdict(#"{"title":"Дождь","value":"?"}"#).show)
    }

    /// A live card's own check moves its data, not its `data_rev`: the engine's input etag must still change.
    func testALiveChecksDataMovesTheEnginesEtag() {
        var widget = RelayHubWidget(id: "vitalik.rain", bot: "vitalik", slug: "rain", template: "stat", data: HubConditionalTests.rainFields(1), dataRev: 7, relevance: HubConditionalTests.rainSpec, createdAt: self.t0, live: RelayHubLiveBinding(app: "rain", widget: "rain", every: 600), checkedAt: self.t0)
        let before = RelayAppsRelevance.hubInput(widget).dataEtag
        widget.data = HubConditionalTests.rainFields(0)
        widget.checkedAt = self.t0.addingTimeInterval(600)
        XCTAssertNotEqual(RelayAppsRelevance.hubInput(widget).dataEtag, before)
        XCTAssertTrue(RelayAppsRelevance.hubInput(widget).dataEtag.hasPrefix("7"), "still the server's data_rev first")
    }

    // MARK: The composition: Smart Hub on and off

    func testARuleHideHidesWithSmartHubOnAndOff() {
        let items = [RelevanceCompose.HubTile(id: "a", bot: "b1", slug: "a", sizes: ["s"], size: "s"), RelevanceCompose.HubTile(id: "rain", bot: "vitalik", slug: "rain", sizes: ["s", "m"], size: "s")]
        let dry = RelevanceVerdict(show: false, by: .rule, rule: "otherwise", priority: 50, reason: "Дождь не идет")
        for smart in [true, false] {
            let result = RelevanceCompose.hub(items, verdicts: ["rain": dry], options: .init(capacity: 6, smart: smart))
            XCTAssertEqual(result.tiles.map(\.id), ["a"], "smart \(smart)")
            XCTAssertEqual(result.hidden.map(\.key), ["rain"], "smart \(smart)")
            XCTAssertEqual(result.hidden.first?.reason, "Дождь не идет")
        }
        let wet = RelevanceVerdict(show: true, by: .rule, rule: "now", priority: 88, size: "m", reason: "Дождь идет сейчас")
        let on = RelevanceCompose.hub(items, verdicts: ["rain": wet], options: .init(capacity: 6, smart: true))
        XCTAssertEqual(on.tiles.map { "\($0.id):\($0.size)" }, ["rain:m", "a:s"], "on: ranked, at the rule's size")
        let off = RelevanceCompose.hub(items, verdicts: ["rain": wet], options: .init(capacity: 6, smart: false))
        XCTAssertEqual(off.tiles.map { "\($0.id):\($0.size)" }, ["a:s", "rain:s"], "off: the person's order and sizes")
        XCTAssertTrue(off.hidden.isEmpty)
    }

    // MARK: The store, the band and the panel with the live rain card

    @MainActor
    private func rainStore(smart: Bool = true) async throws -> RelayHubStore {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        let ms: Int64 = 1_799_999_000_000
        let plain: [String: Any] = ["bot": "bot1", "bot_display_name": "Bot", "channel_id": "dm", "slug": "notes", "title": "Notes", "size": "s", "sizes": ["s"], "template": "stat", "fields": ["title": "Notes", "value": 3], "data_rev": 1, "html_rev": 1, "created_at": ms, "updated_at": ms]
        let fields = try JSONSerialization.jsonObject(with: Data(HubConditionalTests.rainFields(0).utf8))
        let relevance = try JSONSerialization.jsonObject(with: Data(HubConditionalTests.rainSpec.utf8))
        let rain: [String: Any] = ["bot": "vitalik", "bot_display_name": "Виталик", "channel_id": "dm", "slug": "rain", "title": "Дождь", "size": "s", "sizes": ["s", "m"], "template": "stat", "fields": fields, "data": fields, "relevance": relevance, "live": ["app": "rain", "widget": "rain", "every": 600], "data_rev": 2, "html_rev": 1, "created_at": ms + 1, "updated_at": ms + 1]
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [plain, rain]])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-cond-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let at = self.t0
        let store = RelayHubStore(account: RelayAppsAccountKey("hub-cond-\(UUID().uuidString)"), transport: transport, directory: directory, now: { at }, observeApp: false)
        let source = EngineSource(engine: self.engine())
        source.store = store
        store.relevanceSource = source
        store.capacity = 6
        await store.pullNow(reason: "launch")
        store.smartHub = smart
        return store
    }

    /// The device's live check (the source app ran): the value the card, the composition and the engine read.
    @MainActor
    private func check(_ store: RelayHubStore, now: Int, at offset: TimeInterval) {
        store.recordLive("vitalik.rain", outcome: RelayHubLive.Outcome(status: .ok, fields: HubConditionalTests.rainFields(now, title: "Дождь · \(now)"), at: self.t0.addingTimeInterval(offset)))
    }

    @MainActor
    func testTheStoreHidesTheRainCardUntilItRainsWithSmartHubOnAndOff() async throws {
        for smart in [true, false] {
            let store = try await self.rainStore(smart: smart)
            XCTAssertEqual(store.compose().tiles.map(\.widget.slug), ["notes"], "smart \(smart): dry")
            XCTAssertEqual(store.compose().hidden.map(\.widget.slug), ["rain"])
            self.check(store, now: 1, at: -30)
            XCTAssertEqual(Set(store.compose().tiles.map(\.widget.slug)), ["notes", "rain"], "smart \(smart): raining")
            self.check(store, now: 0, at: -20)
            XCTAssertEqual(store.compose().tiles.map(\.widget.slug), ["notes"], "smart \(smart): dry again")
        }
    }

    /// The owner's case: the band stays open on the chat list; the card's data flips under it.
    @MainActor
    func testAnOpenBandDropsTheRainCardWhenItsRuleHidesItAgain() async throws {
        for smart in [true, false] {
            let store = try await self.rainStore(smart: smart)
            let band = RelayHubInlineView(store: store, theme: .system(dark: false))
            band.frame = CGRect(x: 0.0, y: 0.0, width: 402.0, height: 400.0)
            band.recomposeNow()
            band.setReveal(band.contentHeight(width: 402.0))
            XCTAssertEqual(band.tiles.map(\.widget.slug), ["notes"], "smart \(smart): hidden while dry")
            self.check(store, now: 1, at: -30)
            XCTAssertEqual(band.tiles.map(\.widget.slug), ["notes", "rain"], "smart \(smart): rain joins the open band at the end")
            self.check(store, now: 0, at: -20)
            XCTAssertEqual(band.tiles.map(\.widget.slug), ["notes"], "smart \(smart): it leaves the open band when the rain stops")
            // Folded and pulled again: still hidden.
            band.setReveal(0.0)
            band.setReveal(band.contentHeight(width: 402.0))
            XCTAssertEqual(band.tiles.map(\.widget.slug), ["notes"])
        }
    }

    @MainActor
    func testAnOpenPanelDropsTheRainCardWhenItsRuleHidesItAgain() async throws {
        let store = try await self.rainStore()
        self.check(store, now: 1, at: -30)
        let frame = CGRect(x: 0.0, y: 0.0, width: 402.0, height: 874.0)
        let panel = RelayHubPanel(store: store, theme: .system(dark: false), top: 180.0, column: frame, frame: frame)
        panel.open(animated: false)
        XCTAssertEqual(Set(panel.composed.tiles.map(\.widget.slug)), ["notes", "rain"])
        self.check(store, now: 0, at: -20)
        XCTAssertEqual(panel.composed.tiles.map(\.widget.slug), ["notes"], "the open panel lets it go")
        XCTAssertEqual(panel.composed.hidden.map(\.widget.slug), ["rain"], "to Hidden for now, with the bot's reason")
        XCTAssertEqual(panel.composed.hidden.first?.reason, "Дождь не идет")
        panel.close(animated: false)
    }
}
