import XCTest
@testable import RelayAppsCore

/// The Apps drawer's pure parts against the shared fixture (infra/relay-browser/relevance/vectors/apps-drawer.json,
/// written by tools/relay-apps-drawer-vectors.py; Android's AppsDrawerModel / AppsDrawerDetents read the same file).
final class AppsDrawerTests: XCTestCase {
    private func fixture() throws -> [String: Any] {
        let url = RelevanceFixtures.vectors.appendingPathComponent("apps-drawer.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func number(_ value: Any?) -> CGFloat? {
        return (value as? NSNumber).map { CGFloat($0.doubleValue) }
    }

    func testSections() throws {
        let sections = try XCTUnwrap(self.fixture()["sections"] as? [[String: Any]])
        XCTAssertFalse(sections.isEmpty)
        for section in sections {
            let name = section["name"] as? String ?? "?"
            let items = (section["items"] as? [[String: Any]] ?? []).map { raw -> RelayAppsDrawerItem in
                return RelayAppsDrawerItem(key: raw["key"] as? String ?? "", kind: RelayAppsDrawerItem.Kind(rawValue: raw["kind"] as? String ?? "") ?? .app, name: raw["name"] as? String ?? "", app: raw["app"] as? String, hiddenIcon: raw["hiddenIcon"] as? Bool ?? false, relevanceHidden: raw["relevanceHidden"] as? Bool ?? false, widgetOnly: raw["widgetOnly"] as? Bool ?? false)
            }
            let got = RelayAppsDrawerModel.sections(items, query: section["query"] as? String)
            let expect = try XCTUnwrap(section["expect"] as? [String: Any], name)
            XCTAssertEqual(got.suggested.map(\.key), expect["suggested"] as? [String], "\(name) suggested")
            XCTAssertEqual(got.topWidgets.map(\.key), expect["topWidgets"] as? [String], "\(name) topWidgets")
            XCTAssertEqual(got.allApps.map(\.key), expect["allApps"] as? [String], "\(name) allApps")
            XCTAssertEqual(got.moreWidgets.map(\.key), expect["moreWidgets"] as? [String], "\(name) moreWidgets")
            XCTAssertEqual(got.appCount, expect["appCount"] as? Int, "\(name) appCount")
            XCTAssertEqual(got.widgetCount, expect["widgetCount"] as? Int, "\(name) widgetCount")
            XCTAssertEqual(got.hint, expect["hint"] as? String, "\(name) hint")
            XCTAssertEqual(got.singleDetent, expect["singleDetent"] as? Bool, "\(name) singleDetent")
            XCTAssertEqual(got.empty, expect["empty"] as? Bool, "\(name) empty")
            XCTAssertEqual(got.searchable, expect["searchable"] as? Bool, "\(name) searchable")
        }
    }

    func testSearchThresholdIsShared() throws {
        XCTAssertEqual(try self.fixture()["search_min_apps"] as? Int, RelayAppsDrawerModel.searchMinApps)
    }

    func testSnaps() throws {
        let snaps = try XCTUnwrap(self.fixture()["snaps"] as? [[String: Any]])
        XCTAssertFalse(snaps.isEmpty)
        var cases = 0
        for snap in snaps {
            let name = snap["name"] as? String ?? "?"
            let detents = RelayAppsDrawerDetents(height: try XCTUnwrap(self.number(snap["height"])), safeTop: try XCTUnwrap(self.number(snap["safeTop"])), safeBottom: try XCTUnwrap(self.number(snap["safeBottom"])), contentHalf: self.number(snap["contentHalf"]), compactHeight: snap["compactHeight"] as? Bool ?? false, singleDetent: snap["singleDetent"] as? Bool ?? false)
            let expect = try XCTUnwrap(snap["expect"] as? [String: Any], name)
            for (key, value) in [("full", detents.fullY), ("half", detents.halfY), ("closed", Optional(detents.height))] {
                if let want = self.number(expect[key]) {
                    XCTAssertEqual(try XCTUnwrap(value, "\(name) \(key)"), want, accuracy: 0.01, "\(name) \(key)")
                } else {
                    XCTAssertNil(value, "\(name) \(key) should be absent")
                }
            }
            for item in snap["cases"] as? [[String: Any]] ?? [] {
                cases += 1
                let from = try XCTUnwrap(RelayAppsDrawerDetents.Detent(rawValue: item["from"] as? String ?? ""))
                let y = try XCTUnwrap(self.number(item["y"]))
                let velocity = try XCTUnwrap(self.number(item["velocity"]))
                XCTAssertEqual(detents.target(from: from, y: y, velocity: velocity).rawValue, item["target"] as? String, "\(name) from \(from) y \(y) v \(velocity)")
            }
            for item in snap["rubber"] as? [[String: Any]] ?? [] {
                let y = try XCTUnwrap(self.number(item["y"]))
                XCTAssertEqual(detents.rubber(y), try XCTUnwrap(self.number(item["expect"])), accuracy: 0.01, "\(name) rubber \(y)")
            }
        }
        XCTAssertGreaterThan(cases, 20)
    }

    func testOrderedFiltersAndWidgetsFirst() {
        var layout = RelayAppsLayoutState()
        layout.items = [.app("a"), .widget(app: "a", widget: "w", size: .s), .browser, .app("gone"), .widget(app: "a", widget: "missing", size: .s)]
        layout.manifests["a"] = RelayAppsLayoutState.AppWidgets(version: "1", widgets: [RelayWidgetSpec(id: "w", name: "W", entry: "w.html", sizes: [.s], defaultSize: .s, open: "/", interactive: false)], parser: nil)
        XCTAssertEqual(RelayAppsComposition.ordered(layout, appExists: { $0 == "a" }), [.app("a"), .widget(app: "a", widget: "w", size: .s), .browser])
        layout.widgetsFirst = true
        XCTAssertEqual(RelayAppsComposition.ordered(layout, appExists: { $0 == "a" }), [.widget(app: "a", widget: "w", size: .s), .app("a"), .browser])
    }

    /// A picture taken mid-paint (the top third black over drawn rows) is never shown or kept; whole pictures are.
    func testLooksPartial() {
        func image(top: UIColor, rest: UIColor) -> UIImage {
            let size = CGSize(width: 180.0, height: 180.0)
            return UIGraphicsImageRenderer(size: size).image { context in
                rest.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                top.setFill()
                context.fill(CGRect(x: 0.0, y: 0.0, width: size.width, height: size.height / 3.0))
            }
        }
        XCTAssertTrue(RelayAppsDrawerPictures.looksPartial(image(top: .black, rest: .white), dark: false))
        XCTAssertFalse(RelayAppsDrawerPictures.looksPartial(image(top: .white, rest: .white), dark: false))
        XCTAssertFalse(RelayAppsDrawerPictures.looksPartial(image(top: .clear, rest: .white), dark: false))
        XCTAssertFalse(RelayAppsDrawerPictures.looksPartial(image(top: UIColor(white: 0.12, alpha: 1.0), rest: UIColor(white: 0.12, alpha: 1.0)), dark: true))
        XCTAssertTrue(RelayAppsDrawerPictures.looksPartial(image(top: .black, rest: UIColor(white: 0.35, alpha: 1.0)), dark: true))
        // A glass widget's picture with an opaque plate over its top third and nothing below (the dark capture).
        XCTAssertTrue(RelayAppsDrawerPictures.looksPartial(image(top: UIColor(white: 0.3, alpha: 1.0), rest: .clear), dark: true))
        XCTAssertFalse(RelayAppsDrawerPictures.looksPartial(image(top: .clear, rest: .clear), dark: true))
    }
}
