import XCTest
@testable import RelayAppsCore

/// The inline Hub's compact cards (docs/relay-nav-activity-hub.md §5.2, "Inline cards"): the value line from the
/// template fields (Android's `compactLine` has the same cases) and the two-column grid.
final class HubInlineTests: XCTestCase {
    private func line(_ template: String?, _ fields: String?, title: String = "Widget") -> RelayHubCardContent {
        return RelayHubCardContent.make(title: title, slug: "slug", template: template, fields: fields)
    }

    func testStatValueAndUnit() {
        XCTAssertEqual(self.line("stat", #"{"title":"Deploys","value":"3","unit":"green"}"#).value, "3 green")
        XCTAssertEqual(self.line("stat", #"{"title":"Build","value":42,"unit":"%"}"#).value, "42 %", "a unit is set apart, as on Android")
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
        XCTAssertEqual(self.line("progress", #"{"title":"Trip","steps":["Booked","Packed"],"current":0}"#).value, "Booked")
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
        // At most 8 cards; nothing to show: no band.
        XCTAssertEqual(metrics.frames(count: 11, footer: false).frames.count, 8)
        XCTAssertEqual(metrics.frames(count: 0, footer: true).height, 0.0)
        XCTAssertEqual(metrics.frames(count: 2, footer: true).height, 4.0 + 56.0 + 10.0 + 30.0)
    }

    /// Server numbers never trap (a bot's percent 1e20 crashed every launch): finite only, clamped, rounded.
    func testNumbersFromServerDataNeverTrap() {
        XCTAssertEqual(RelayHubCardContent.percentText(1e20), "100%")
        XCTAssertEqual(RelayHubCardContent.percentText(-1e20), "0%")
        XCTAssertNil(RelayHubCardContent.percentText(.nan))
        XCTAssertNil(RelayHubCardContent.percentText(.infinity))
        XCTAssertNil(RelayHubCardContent.percentText(-.infinity))
        XCTAssertEqual(RelayHubCardContent.percentText(49.6), "50%")
        XCTAssertNil(RelayHubCardContent.index(1e20, count: 3))
        XCTAssertNil(RelayHubCardContent.index(-1e20, count: 3))
        XCTAssertNil(RelayHubCardContent.index(.nan, count: 3))
        XCTAssertNil(RelayHubCardContent.index(.infinity, count: 3))
        XCTAssertEqual(RelayHubCardContent.index(2.7, count: 3), 2)
        XCTAssertNil(RelayHubCardContent.index(3, count: 3))
        // Through the JSON fields (1e999 parses as infinity).
        XCTAssertEqual(self.line("progress", #"{"title":"P","steps":["a","b"],"current":1e20,"percent":1e20}"#).value, "100%")
        XCTAssertEqual(self.line("progress", #"{"title":"P","steps":["a","b"],"current":-1e20,"percent":-1e20}"#).value, "0%")
        XCTAssertEqual(self.line("progress", #"{"title":"P","percent":1e999}"#).value, "")
        XCTAssertEqual(self.line("progress", #"{"title":"P","eta":"Thu"}"#).value, "Thu", "no step or percent: the eta, as on Android")
        XCTAssertEqual(self.line("stat", #"{"title":"S","value":1e20,"unit":"x"}"#).value, "1e+20 x")
        XCTAssertEqual(self.line("stat", #"{"title":"S","value":1e999}"#).value, "")
        XCTAssertEqual(self.line("stat", #"{"title":"S","value":2.5,"unit":"%"}"#).value, "2.5 %")
        XCTAssertEqual(self.line("list", #"{"title":"L","rows":[{"label":"a","value":1e20}]}"#).value, "a · 1e+20")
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
