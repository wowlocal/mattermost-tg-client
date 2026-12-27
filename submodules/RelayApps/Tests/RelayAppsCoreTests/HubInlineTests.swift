import UIKit
import XCTest
@testable import RelayAppsCore

/// The inline Hub's compact cards (docs/relay-nav-activity-hub.md §5.2, "Inline cards"): the value line from the
/// template fields (Android's `compactLine` has the same cases) and the two-column grid.
final class HubInlineTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // The English words the assertions read (the interface's language is the device's otherwise).
        RelayAppsStrings.language = .en
    }

    private func line(_ template: String?, _ fields: String?, title: String = "Widget") -> RelayHubCardContent {
        return RelayHubCardContent.make(title: title, slug: "slug", template: template, fields: fields)
    }

    func testStatValueAndUnit() {
        XCTAssertEqual(self.line("stat", #"{"title":"Deploys","value":"3","unit":"green"}"#).value, "3 green")
        XCTAssertEqual(self.line("stat", #"{"title":"Build","value":42,"unit":"%"}"#).value, "42%", "% is written against the number")
        XCTAssertEqual(self.line("stat", #"{"title":"Load","value":"64%"}"#).value, "64%")
        XCTAssertEqual(self.line("stat", #"{"title":"Deploys","value":"3","unit":"green"}"#).title, "Deploys")
    }

    func testStatValueAndCaptionWithoutUnit() {
        XCTAssertEqual(self.line("stat", #"{"title":"Budget","value":"€1240","caption":"left"}"#).value, "€1240 left")
        XCTAssertEqual(self.line("stat", #"{"title":"Budget","value":"€1240"}"#).value, "€1240")
    }

    func testProgressStepAndPercent() {
        XCTAssertEqual(self.line("progress", #"{"title":"Parcel","steps":["Packed","Shipped","Delivered"],"current":1,"percent":50}"#).value, "Shipped · 50%")
        XCTAssertEqual(self.line("progress", #"{"title":"Upload","percent":33.4}"#).value, "33%")
        XCTAssertEqual(self.line("progress", #"{"title":"Trip","steps":["Booked","Packed"],"current":0}"#).value, "Booked · 0%", "the percent from the step")
    }

    func testListFirstLabelValueAndCount() {
        XCTAssertEqual(self.line("list", #"{"title":"Builds","rows":[{"label":"Staging","value":"412","state":"ok"},{"label":"Prod","value":"409"},{"label":"TF"}]}"#).value, "Staging · 412 +2")
        XCTAssertEqual(self.line("list", #"{"title":"Builds","rows":[{"label":"Staging"}]}"#).value, "Staging")
        XCTAssertEqual(self.line("list", #"{"title":"Builds","rows":[]}"#).value, "")
    }

    func testTitleOnlyAndCustomHtmlHaveNoValueLine() {
        let custom = self.line(nil, nil, title: "Count")
        XCTAssertEqual(custom.title, "Count")
        XCTAssertEqual(custom.value, "")
        let untitled = RelayHubCardContent.make(title: "", slug: "smoke-count", template: nil, fields: nil)
        XCTAssertEqual(untitled.title, "smoke-count")
        XCTAssertEqual(self.line("stat", #"{"title":"Only"}"#).value, "")
    }

    func testGridTwoColumnsOddLastSpans() {
        let metrics = RelayHubInlineMetrics(width: 440.0)
        let three = metrics.frames(count: 3, footer: false)
        XCTAssertEqual(three.frames.count, 3)
        XCTAssertEqual(three.frames[0].minY, three.frames[1].minY)
        XCTAssertEqual(three.frames[0].width, three.frames[1].width)
        XCTAssertEqual(three.frames[0].minX, 12.0)
        XCTAssertEqual(three.frames[1].maxX, 440.0 - 12.0, accuracy: 0.5)
        XCTAssertEqual(three.frames[1].minX - three.frames[0].maxX, 8.0, accuracy: 0.5)
        // The odd last card spans the row: never a lone tile at the left.
        XCTAssertEqual(three.frames[2].width, 440.0 - 24.0)
        XCTAssertEqual(three.frames[2].height, 56.0)
        XCTAssertEqual(three.height, 4.0 + 56.0 * 2 + 8.0 + 10.0)
        XCTAssertEqual(metrics.frames(count: 1, footer: false).frames[0].width, 416.0)
        // The metrics lay out what they are given (the band gives the first 8, or all once "N more" was tapped);
        // nothing to show: no band.
        XCTAssertEqual(metrics.frames(count: 11, footer: false).frames.count, 11)
        XCTAssertEqual(metrics.frames(count: 0, footer: false).height, 0.0)
        // No card but a footer (a muted bot's Unmute, QA 2026-12-14): the footer alone.
        XCTAssertEqual(metrics.frames(count: 0, footer: true).height, 4.0 + 30.0 + 10.0)
        XCTAssertEqual(metrics.frames(count: 2, footer: true).height, 4.0 + 56.0 + 10.0 + 30.0)
    }

    /// Server numbers never trap (a bot's percent 1e20 crashed every launch): finite only, clamped, rounded.
    func testNumbersFromServerDataNeverTrap() {
        XCTAssertEqual(RelayHubCardContent.percentText(1e20), "100%")
        XCTAssertEqual(RelayHubCardContent.percentText(-1e20), "0%")
        XCTAssertNil(RelayHubCardContent.percentText(.nan))
        XCTAssertNil(RelayHubCardContent.percentText(.infinity))
        XCTAssertNil(RelayHubCardContent.text(Double.nan as NSNumber))
        XCTAssertNil(RelayHubCardContent.text(Double.infinity as NSNumber))
        XCTAssertEqual(RelayHubCardContent.numberText(1e20), "100000000000000000000")
        XCTAssertEqual(RelayHubCardContent.numberText(-1e20), "-100000000000000000000")
        XCTAssertEqual(RelayHubCardContent.numberText(1.0 / 3.0), "0.3333333333333333")
        // Through the JSON fields (1e999 parses as infinity, or not at all: either way no trap).
        XCTAssertEqual(self.line("progress", #"{"title":"P","steps":["a","b"],"current":1e20,"percent":1e20}"#).value, "b · 100%")
        XCTAssertEqual(self.line("progress", #"{"title":"P","steps":["a","b"],"current":-1e20,"percent":-1e20}"#).value, "a · 0%")
        XCTAssertTrue(["", "100%"].contains(self.line("progress", #"{"title":"P","percent":1e999}"#).value))
        XCTAssertEqual(self.line("stat", #"{"title":"S","value":1e999}"#).value, "")
    }

    /// The shared vectors (infra/relay-browser/hub/compact-lines.json): Android tests the same file.
    func testSharedCompactLines() throws {
        let url = RelevanceFixtures.repoRoot.appendingPathComponent("infra/relay-browser/hub/compact-lines.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertGreaterThan(cases.count, 30)
        let json: (Any?) -> String? = { value in
            guard let value, !(value is NSNull), let data = try? JSONSerialization.data(withJSONObject: value) else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }
        for item in cases {
            let name = item["name"] as? String ?? "?"
            let widget = try XCTUnwrap(item["widget"] as? [String: Any], name)
            let expect = try XCTUnwrap(item["expect"] as? [String: Any], name)
            let content = RelayHubCardContent.make(title: widget["title"] as? String ?? "", slug: widget["slug"] as? String ?? "", template: widget["template"] as? String, fields: json(widget["fields"]), data: json(widget["data"]), visual: json(widget["visual"]))
            XCTAssertEqual(content.title, expect["title"] as? String, "\(name): title")
            XCTAssertEqual(content.value, expect["line"] as? String, "\(name): line")
            XCTAssertEqual(RelayHubCardFit.units(content.headline), expect["units"] as? Int, "\(name): units")
            XCTAssertEqual(RelayHubCardFit.span(content, grid: 378.0).rawValue, expect["span_402"] as? String, "\(name): span")
            Self.assertVisual(content.visual, expect["visual"], name)
        }
    }

    private static func assertVisual(_ visual: RelayHubCardVisual?, _ expected: Any?, _ name: String) {
        guard let expected = expected as? [String: Any] else {
            XCTAssertNil(visual, "\(name): no visual")
            return
        }
        XCTAssertEqual(visual?.kind, expected["kind"] as? String, "\(name): visual kind")
        let close: ([Double], [Double]) -> Bool = { a, b in a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.001 } }
        switch visual {
        case let .icon(text):
            XCTAssertEqual(text, expected["text"] as? String, "\(name): icon")
        case let .spark(values), let .bars(values):
            let want = (expected["values"] as? [NSNumber] ?? []).map(\.doubleValue)
            XCTAssertTrue(close(values, want), "\(name): \(values) vs \(want)")
        case let .ring(value):
            XCTAssertEqual(value, (expected["value"] as? NSNumber)?.doubleValue ?? -1.0, accuracy: 0.001, "\(name): ring")
        case .none:
            break
        }
    }

    private func vectors() throws -> [String: Any] {
        let url = RelevanceFixtures.repoRoot.appendingPathComponent("infra/relay-browser/hub/compact-lines.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// Option B's half/full decision and the rows (compact-lines.json `fit`, `grid`; Android tests the same file), and
    /// the width table is the vectors' one.
    func testSharedFitGridAndTable() throws {
        let root = try self.vectors()
        let widths = try XCTUnwrap(root["widths"] as? [String: Any])
        let chars = Array(try XCTUnwrap(widths["chars"] as? String).unicodeScalars)
        let em = try XCTUnwrap(widths["em"] as? [Int])
        XCTAssertEqual(chars.count, em.count)
        XCTAssertEqual(RelayHubCardFit.table.count, chars.count, "the table has the vectors' characters")
        for (scalar, units) in zip(chars, em) {
            XCTAssertEqual(RelayHubCardFit.table[scalar.value], units, "U+\(String(scalar.value, radix: 16))")
        }
        let fit = try XCTUnwrap(root["fit"] as? [[String: Any]])
        XCTAssertGreaterThan(fit.count, 15)
        for item in fit {
            let name = item["name"] as? String ?? "?"
            let text = try XCTUnwrap(item["text"] as? String)
            let grid = CGFloat((item["grid"] as? NSNumber)?.doubleValue ?? 0.0)
            let visual = item["visual"] as? Bool ?? false
            XCTAssertEqual(RelayHubCardFit.units(text), item["units"] as? Int, "\(name): units")
            XCTAssertEqual(RelayHubCardFit.halfTextWidth(grid: grid, visual: visual), item["half_text"] as? Int, "\(name): half text")
            XCTAssertEqual(RelayHubCardFit.fitsHalf(text, grid: grid, visual: visual) ? "half" : "full", item["span"] as? String, "\(name): span")
        }
        let grids = try XCTUnwrap(root["grid"] as? [[String: Any]])
        for item in grids {
            let name = item["name"] as? String ?? "?"
            let spans = (item["spans"] as? [String] ?? []).compactMap(RelayHubCardSpan.init(rawValue:))
            let grid = CGFloat((item["grid"] as? NSNumber)?.doubleValue ?? 0.0)
            let laid = RelayHubInlineMetrics.gridFrames(spans: spans, grid: grid)
            let want = (item["frames"] as? [[NSNumber]] ?? []).map { CGRect(x: $0[0].doubleValue, y: $0[1].doubleValue, width: $0[2].doubleValue, height: $0[3].doubleValue) }
            XCTAssertEqual(laid.frames, want, name)
            XCTAssertEqual(laid.height, CGFloat((item["height"] as? NSNumber)?.doubleValue ?? -1.0), name)
        }
    }

    /// The table never says "fits" for a text SF Pro Bold 15 draws wider than the estimate: a half card never
    /// ellipsizes a headline the fit test let through.
    func testEstimateIsNeverNarrowerThanTheFont() throws {
        let root = try self.vectors()
        var texts = (root["fit"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        for item in root["cases"] as? [[String: Any]] ?? [] {
            if let expect = item["expect"] as? [String: Any], let line = expect["line"] as? String, let title = expect["title"] as? String {
                texts.append(line.isEmpty ? title : line)
            }
        }
        let font = UIFont.systemFont(ofSize: CGFloat(RelayHubCardFit.fontSize), weight: .bold)
        for text in texts {
            let real = (text as NSString).size(withAttributes: [.font: font]).width
            let estimate = CGFloat(RelayHubCardFit.units(text) * RelayHubCardFit.fontSize) / 1000.0
            XCTAssertGreaterThanOrEqual(estimate + 0.5, real, "\(text): estimate \(estimate) < SF \(real)")
        }
    }

    /// Option B in the band: a long value takes the row, short ones stay two to a row, order kept; the visual's
    /// slot only when the bot gave one.
    @MainActor
    func testBandLongValueTakesTheRow() async throws {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub", "hub_visual"]])
        let ms: Int64 = 1_800_000_000_000
        func meta(_ slug: String, _ fields: [String: Any], template: String, visual: [String: Any]?, offset: Int64) -> [String: Any] {
            var out: [String: Any] = ["bot": "bot1", "bot_display_name": "Vitalik", "channel_id": "dm", "slug": slug, "title": slug, "size": "s", "sizes": ["s", "m"], "template": template, "fields": fields, "data_rev": 1, "html_rev": 1, "created_at": ms + offset, "updated_at": ms + offset]
            if let visual {
                out["visual"] = visual
            }
            return out
        }
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [
            meta("a", ["title": "Загрузка", "percent": 78], template: "progress", visual: ["chart": "ring"], offset: 4),
            meta("b", ["title": "Посылка DHL 8083", "rows": [["label": "Посылка прибыла в пункт выдачи"]]], template: "list", visual: ["icon": "📦"], offset: 3),
            meta("c", ["title": "Тренд", "value": 128, "unit": "мс", "spark": [140, 131, 128]], template: "stat", visual: ["chart": "spark"], offset: 2),
            meta("d", ["title": "Deploys", "value": "3", "unit": "green"], template: "stat", visual: nil, offset: 1),
        ]])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-wide-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = RelayHubStore(account: RelayAppsAccountKey("wide"), transport: transport, directory: directory, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        store.capacity = 12
        await store.pullNow(reason: "launch")
        let band = RelayHubInlineView(store: store, theme: .system(dark: false))
        band.frame = CGRect(x: 0.0, y: 0.0, width: 402.0, height: 400.0)
        band.recomposeNow()
        band.layoutIfNeeded()
        let order = band.tiles.map(\.widget.slug)
        XCTAssertEqual(order.count, 4)
        let spans = band.spans(width: 402.0)
        let bySlug = Dictionary(uniqueKeysWithValues: zip(order, spans))
        XCTAssertEqual(bySlug["b"], .full, "the long Russian value takes the row")
        XCTAssertEqual(bySlug["a"], .half)
        XCTAssertEqual(bySlug["d"], .half)
        let laid = RelayHubInlineMetrics(width: 402.0).frames(spans: spans, footer: false)
        let wide = laid.frames[order.firstIndex(of: "b")!]
        XCTAssertEqual(wide.width, 378.0)
        XCTAssertTrue(laid.frames.allSatisfy { $0.height == 56.0 })
        XCTAssertEqual(band.contentHeight(width: 402.0), laid.height)
        let content = Dictionary(uniqueKeysWithValues: band.tiles.map { ($0.widget.slug, RelayHubCardContent.make($0.widget)) })
        XCTAssertEqual(content["a"]?.visual, .ring(0.78))
        XCTAssertEqual(content["b"]?.visual, .icon("📦"))
        XCTAssertEqual(content["c"]?.visual?.kind, "spark")
        XCTAssertNil(content["d"]?.visual, "no visual: no slot")
        // Review: a spark over huge numbers stays finite; a blank unit is not "no unit".
        let huge = RelayHubCardContent.make(title: "T", slug: "t", template: "stat", fields: #"{"value":1,"spark":[-1e308,1e308,0]}"#, visual: #"{"chart":"spark"}"#)
        if case let .spark(values) = huge.visual {
            XCTAssertTrue(values.allSatisfy { $0.isFinite }, "\(values)")
        } else {
            XCTFail("spark")
        }
        XCTAssertNil(RelayHubCardContent.make(title: "T", slug: "t", template: "stat", fields: #"{"value":"42%","unit":" "}"#, visual: #"{"chart":"ring"}"#).visual)
        // The menu's header says whose card it is (no avatar on the card).
        let tile = try XCTUnwrap(band.tiles.first)
        XCTAssertTrue(band.menu(for: tile).title.contains("from Vitalik"), band.menu(for: tile).title)
    }

    /// QA 2026-12-14: a card a bot posts while the band shows joins it (at the end, nothing moves), or, with the
    /// budget full, the footer counts it ("1 more"); before, it stayed out of the band and the footer until the band
    /// was folded and pulled again.
    @MainActor
    func testBandShowsACardPostedWhileItShows() async throws {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        let ms: Int64 = 1_800_000_000_000
        func meta(_ slug: String, size: String, offset: Int64) -> [String: Any] {
            return ["bot": "bot1", "bot_display_name": "Bot", "channel_id": "dm", "slug": slug, "title": slug, "size": size, "sizes": [size], "template": "stat", "fields": ["title": slug, "value": 1], "data_rev": 1, "html_rev": 1, "created_at": ms + offset, "updated_at": ms + offset]
        }
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [meta("a", size: "m", offset: 2), meta("b", size: "s", offset: 1)]])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-band-new-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = RelayHubStore(account: RelayAppsAccountKey("band-new"), transport: transport, directory: directory, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        store.capacity = 4
        await store.pullNow(reason: "launch")
        let band = RelayHubInlineView(store: store, theme: .system(dark: false))
        band.frame = CGRect(x: 0.0, y: 0.0, width: 402.0, height: 400.0)
        band.recomposeNow()
        band.setReveal(band.contentHeight(width: 402.0))
        XCTAssertEqual(band.tiles.map(\.widget.slug), ["a", "b"])
        // Posted while the band shows: it fits (3 of 4 units), so it joins at the end.
        transport.set("GET", "v1/hub", json: ["rev": 2, "widgets": [meta("c", size: "s", offset: 3), meta("a", size: "m", offset: 2), meta("b", size: "s", offset: 1)]])
        await store.pullNow(reason: "event post")
        XCTAssertEqual(band.tiles.map(\.widget.slug), ["a", "b", "c"], "the new card joins the band at the end")
        // The static Hub (no relevance engine) has no budget: the next one joins too.
        transport.set("GET", "v1/hub", json: ["rev": 3, "widgets": [meta("d", size: "s", offset: 4), meta("c", size: "s", offset: 3), meta("a", size: "m", offset: 2), meta("b", size: "s", offset: 1)]])
        await store.pullNow(reason: "event post")
        XCTAssertEqual(band.tiles.map(\.widget.slug), ["a", "b", "c", "d"])
    }

    /// QA 2026-12-14: muting the only bot left no way back: no card, so no band, no pull, no panel, and the footer's
    /// Unmute (the only Unmute there is) unreachable. A muted bot keeps the Hub reachable with the footer alone.
    @MainActor
    func testMutedOnlyBotKeepsTheFooterReachable() async throws {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        transport.set("GET", "v1/hub", json: ["rev": 2, "widgets": [], "muted_bots": [["id": "bot1", "display_name": "Bot"]]])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-muted-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = RelayHubStore(account: RelayAppsAccountKey("muted-only"), transport: transport, directory: directory, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.mutedBots.map(\.bot), ["bot1"])
        XCTAssertTrue(store.isAvailable, "the pull and the menu row stay while a bot is muted")
        XCTAssertTrue(store.hintBotIds.isEmpty, "no card: no hint")
        let band = RelayHubInlineView(store: store, theme: .system(dark: false))
        band.frame = CGRect(x: 0.0, y: 0.0, width: 402.0, height: 400.0)
        band.recomposeNow()
        XCTAssertTrue(band.hasContent)
        XCTAssertGreaterThan(band.contentHeight(width: 402.0), 0.0, "the footer alone is a band")
    }

    /// SPEC §4 "new cards": the device's first list is not news; a card the bot posts or changes is new until the
    /// person has seen it; a live card's own checks are not news.
    @MainActor
    func testNewCardsUntilSeen() async throws {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub", "hub_live"]])
        let ms: Int64 = 1_800_000_000_000
        func meta(_ slug: String, dataRev: Int, live: Bool = false, offset: Int64) -> [String: Any] {
            var out: [String: Any] = ["bot": "bot1", "bot_display_name": "Bot", "channel_id": "dm", "slug": slug, "title": slug, "size": "s", "sizes": ["s"], "template": "stat", "fields": ["title": slug, "value": dataRev], "data_rev": dataRev, "html_rev": 1, "created_at": ms + offset, "updated_at": ms + offset]
            if live {
                out["live"] = ["app": "app1", "widget": "w", "every": 900]
            }
            return out
        }
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": [meta("a", dataRev: 1, offset: 1), meta("p", dataRev: 1, live: true, offset: 2)]])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-new-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = RelayHubStore(account: RelayAppsAccountKey("new-cards"), transport: transport, directory: directory, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.freshIds, [], "the first list is not news")
        transport.set("GET", "v1/hub", json: ["rev": 2, "widgets": [meta("a", dataRev: 1, offset: 1), meta("p", dataRev: 1, live: true, offset: 2), meta("n", dataRev: 1, offset: 3)]])
        await store.pullNow(reason: "event post")
        XCTAssertEqual(store.freshIds, ["bot1.n"], "a posted card is new")
        store.markCardsSeen(["bot1.n"])
        XCTAssertEqual(store.freshIds, [])
        transport.set("GET", "v1/hub", json: ["rev": 3, "widgets": [meta("a", dataRev: 2, offset: 1), meta("p", dataRev: 5, live: true, offset: 2), meta("n", dataRev: 1, offset: 3)]])
        await store.pullNow(reason: "event update")
        XCTAssertEqual(store.freshIds, ["bot1.a"], "the bot's change is new; the live card's own check is not")
    }

    /// The panel stays open through its own store's changes (a Show Less, a data update): only its last card going
    /// closes it (review blocker: every notify closed it).
    @MainActor
    func testPanelStaysOpenThroughStoreChanges() async throws {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        let ms: Int64 = 1_800_000_000_000
        let metas: [[String: Any]] = ["a", "b"].enumerated().map { index, slug in
            ["bot": "bot1", "bot_display_name": "Bot", "channel_id": "dm", "slug": slug, "title": slug, "size": "s", "sizes": ["s", "m"], "template": "stat", "fields": ["title": slug, "value": 1], "data_rev": 1, "html_rev": 1, "created_at": ms + Int64(index), "updated_at": ms + Int64(index)]
        }
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": metas])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-panel-open-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = RelayHubStore(account: RelayAppsAccountKey("panel-open"), transport: transport, directory: directory, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        await store.pullNow(reason: "launch")
        let frame = CGRect(x: 0.0, y: 0.0, width: 402.0, height: 874.0)
        let panel = RelayHubPanel(store: store, theme: .system(dark: false), top: 180.0, column: frame, frame: frame)
        panel.open(animated: false)
        XCTAssertEqual(panel.phase, .open)
        store.showLess("bot1.a")
        XCTAssertEqual(panel.phase, .open, "Show Less keeps the panel")
        _ = store.apply(RelayHubChange(bot: "bot1", slug: "a", kind: .update, rev: 2, dataRev: 2, fields: .some("{\"title\":\"a\",\"value\":2}")))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(panel.phase, .open, "a data update keeps the panel")
        panel.layoutIfNeeded()
        XCTAssertEqual(panel.debugTiles().count, 2)
        panel.close(animated: false)
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertTrue(panel.debugTiles().isEmpty, "a closed panel reports no cards")
    }

    /// The owner's demo bot's widgets (TestFlight 32309: the panel on a folder tab drew them as 96 pt pictures, wide
    /// ones full width): the panel now draws the band's compact cards, two to a row, whatever the widget's size.
    @MainActor
    func testPanelDrawsCompactCardsForTheDemoWidgets() async throws {
        let transport = HubTests.FakeTransport()
        transport.set("GET", "v2/config", json: ["features": ["hub"]])
        let ms: Int64 = 1_800_000_000_000
        func meta(_ slug: String, _ title: String, size: String, template: String?, fields: [String: Any]?, offset: Int64) -> [String: Any] {
            var out: [String: Any] = ["bot": "demo", "bot_display_name": "Demo", "channel_id": "dm", "slug": slug, "title": title, "size": size, "sizes": ["s", "m"], "data_rev": 1, "html_rev": 1, "created_at": ms + offset, "updated_at": ms + offset]
            if let template {
                out["template"] = template
            }
            if let fields {
                out["fields"] = fields
            } else {
                out["data"] = ["n": 1]
            }
            return out
        }
        let widgets: [[String: Any]] = [
            meta("storage", "Демо · Состав хранилища", size: "m", template: "list", fields: ["title": "Состав хранилища", "rows": [["label": "Фото", "value": "54%"], ["label": "Видео", "value": "31%"], ["label": "Другое", "value": "15%"]]], offset: 6),
            meta("services", "Демо · Состояние сервисов", size: "m", template: "list", fields: ["title": "Демо · Состояние сервисов", "rows": [["label": "API", "value": "В норме", "state": "ok"], ["label": "Очередь", "value": "Задержка", "state": "warn"], ["label": "Экспорт", "value": "Ошибка", "state": "bad"], ["label": "Бэкап", "value": "В очереди"]]], offset: 5),
            meta("build", "Демо · Этапы сборки", size: "m", template: "progress", fields: ["title": "Демо · Этапы сборки", "steps": ["Сборка", "Тесты", "Выкладка"], "current": 1, "percent": 33, "eta": "≈ 4 мин"], offset: 4),
            meta("load", "Демо · Загрузка", size: "s", template: "progress", fields: ["title": "Демо · Загрузка", "percent": 64], offset: 3),
            meta("latency", "Демо · Задержка", size: "s", template: "stat", fields: ["title": "Тренд", "value": 128, "unit": "мс", "delta": "−12 мс", "spark": [140, 135, 131, 128]], offset: 2),
            meta("test", "Тестовый виджет", size: "s", template: nil, fields: nil, offset: 1),
        ]
        transport.set("GET", "v1/hub", json: ["rev": 1, "widgets": widgets])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-inline-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = RelayHubStore(account: RelayAppsAccountKey("panel-cards"), transport: transport, directory: directory, observeApp: false)
        store.relevance = RelayDefaultWidgetRelevance()
        store.capacity = 12
        await store.pullNow(reason: "launch")
        XCTAssertEqual(store.compose().tiles.count, 6)

        let frame = CGRect(x: 0.0, y: 0.0, width: 402.0, height: 874.0)
        let panel = RelayHubPanel(store: store, theme: .system(dark: true), top: 180.0, column: frame, frame: frame)
        panel.open(animated: false)
        panel.layoutIfNeeded()
        let tiles = panel.debugTiles()
        XCTAssertEqual(tiles.count, 6)
        let frames = tiles.compactMap { $0["frame"] as? [String: CGFloat] }
        XCTAssertEqual(frames.count, 6)
        // Compact cards: 56 pt, two to a row whatever the widget's size (an M is not full width).
        XCTAssertTrue(frames.allSatisfy { $0["height"] == 56.0 })
        let half = floor((402.0 - 24.0 - 8.0) / 2.0)
        XCTAssertTrue(frames.allSatisfy { $0["width"] == half }, "\(frames.map { $0["width"] ?? 0 })")
        let lines = Dictionary(uniqueKeysWithValues: tiles.compactMap { tile -> (String, String)? in
            guard let id = tile["id"] as? String, let value = tile["card_value"] as? String else {
                return nil
            }
            return (id, value)
        })
        XCTAssertEqual(lines["demo.services"], "API · В норме +3")
        XCTAssertEqual(lines["demo.build"], "Тесты · 33%")
        XCTAssertEqual(lines["demo.load"], "64%")
        XCTAssertEqual(lines["demo.latency"], "128 мс")
        XCTAssertEqual(lines["demo.storage"], "Фото · 54% +2")
        XCTAssertEqual(lines["demo.test"], "", "custom html: the title alone")
        panel.close(animated: false)
    }
}
