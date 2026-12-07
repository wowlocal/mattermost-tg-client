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
                let key = raw["key"] as? String ?? ""
                let kind = RelayAppsDrawerItem.Kind(rawValue: raw["kind"] as? String ?? "") ?? .app
                // A widget's size on the tab (S when the fixture does not say).
                var gridItem: RelayAppsGridItem?
                if kind == .widget {
                    let path = key.dropFirst("widget:".count).split(separator: "/").map(String.init)
                    gridItem = .widget(app: path.first ?? "", widget: path.last ?? "", size: RelayWidgetSize(rawValue: raw["size"] as? String ?? "s") ?? .s)
                }
                return RelayAppsDrawerItem(key: key, kind: kind, name: raw["name"] as? String ?? "", app: raw["app"] as? String, hiddenIcon: raw["hiddenIcon"] as? Bool ?? false, relevanceHidden: raw["relevanceHidden"] as? Bool ?? false, widgetOnly: raw["widgetOnly"] as? Bool ?? false, gridItem: gridItem)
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

    /// The drawer's only check on a picture: nothing (or next to nothing) painted. Any design passes, a bold black
    /// title over the top third included (Today's valid render, which the old band rule rejected).
    func testLooksNearlyBlank() {
        func image(top: UIColor, rest: UIColor, dot: Bool = false) -> UIImage {
            let size = CGSize(width: 180.0, height: 180.0)
            return UIGraphicsImageRenderer(size: size).image { context in
                rest.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                top.setFill()
                context.fill(CGRect(x: 0.0, y: 0.0, width: size.width, height: size.height / 3.0))
                if dot {
                    UIColor.black.setFill()
                    context.fill(CGRect(x: 90.0, y: 90.0, width: 2.0, height: 2.0))
                }
            }
        }
        XCTAssertTrue(RelaySnapshotSheet.looksNearlyBlank(nil))
        XCTAssertTrue(RelaySnapshotSheet.looksNearlyBlank(image(top: .clear, rest: .clear)))
        XCTAssertTrue(RelaySnapshotSheet.looksNearlyBlank(image(top: .white, rest: .white)))
        XCTAssertTrue(RelaySnapshotSheet.looksNearlyBlank(image(top: .clear, rest: .clear, dot: true)))
        XCTAssertFalse(RelaySnapshotSheet.looksNearlyBlank(image(top: .black, rest: .clear)))
        XCTAssertFalse(RelaySnapshotSheet.looksNearlyBlank(image(top: .black, rest: .white)))
    }

    /// Each widget section is its widgets packed on their own with the tab's packer and metrics (tile-geometry.json):
    /// the tab's sizes (an M is the tab's M, never an S square: TestFlight 32296), no holes where the tab has icons.
    @MainActor
    func testLayoutPacksWidgetsOnTheirOwnAtTheTabsSizes() {
        let width: CGFloat = 440.0
        let metrics = RelayAppsGridMetrics(width: width - RelayAppsGridMetrics.gutter * 2.0)
        let left = floor((width - metrics.spanWidth(metrics.columns)) / 2.0)
        // The owner's mix. Top: a wide M (DHL-like), an S (lights). More: an S the tab packs beside an M (an M list),
        // which packs tight here: the S, the next S beside it, then the M, an L.
        let top: [RelayWidgetSize] = [.m, .s]
        let more: [RelayWidgetSize] = [.s, .m, .s, .l]
        let sections: [RelayAppsDrawerLayout.Section] = [
            .init(header: 34.0, icons: 2, widgets: nil),
            .init(header: 0.0, icons: 0, widgets: RelayAppsDrawerLayout.packed(top, width: width)),
            .init(header: 0.0, icons: 0, widgets: nil),
            .init(header: 34.0, icons: 0, widgets: RelayAppsDrawerLayout.packed(more, width: width)),
        ]
        let laid = RelayAppsDrawerLayout.frames(sections, width: width)
        let t = laid.cells[1]
        let m = laid.cells[3]
        XCTAssertEqual(t.map(\.size), top.map { metrics.glassSize($0) })
        XCTAssertEqual(m.map(\.size), more.map { metrics.glassSize($0) })
        // Top: the M, then the S below it a row gap apart, at the grid's left edge; half runs through the M's band.
        XCTAssertEqual(t[0].minX, left, accuracy: 0.01)
        XCTAssertEqual(t[1].minX, left, accuracy: 0.01)
        XCTAssertEqual(t[1].minY - t[0].maxY, RelayAppsGridMetrics.rowGap, accuracy: 0.01)
        XCTAssertEqual(laid.firstBandBottom[1] ?? 0.0, t[0].maxY, accuracy: 0.01)
        XCTAssertNil(laid.firstBandBottom[0])
        XCTAssertNil(laid.headers[1])
        XCTAssertNil(laid.headers[2])
        // More: the two S side by side (the third backfills beside the first), then the M, then the L.
        XCTAssertEqual(m[0].minY, (laid.headers[3]?.maxY ?? 0.0) + RelayAppsDrawerLayout.widgetInsets.top, accuracy: 0.01)
        XCTAssertEqual(m[2].minY, m[0].minY, accuracy: 0.01)
        XCTAssertEqual(m[0].minX, left, accuracy: 0.01)
        XCTAssertEqual(m[2].minX, left + metrics.spanWidth(2) + RelayAppsGridMetrics.gutter, accuracy: 0.01)
        XCTAssertEqual(m[1].minY - m[0].maxY, RelayAppsGridMetrics.rowGap, accuracy: 0.01)
        XCTAssertEqual(m[3].minY - m[1].maxY, RelayAppsGridMetrics.rowGap, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(laid.height, m[3].maxY)
        // Corners: the tab's per size.
        XCTAssertEqual(RelayAppsGridMetrics.cornerRadius(.s), 22.0)
        XCTAssertEqual(RelayAppsGridMetrics.cornerRadius(.m), 24.0)
    }

    /// An L's rows stay together in one band; two S side by side are one band.
    @MainActor
    func testBands() {
        let s = CGSize(width: 190.0, height: 190.0)
        let l = CGSize(width: 400.0, height: 396.0)
        let tiles: [RelayAppsDrawerLayout.Tile] = [
            .init(frame: CGRect(origin: CGPoint(x: 20.0, y: 300.0), size: s), rows: 3 ..< 5),
            .init(frame: CGRect(origin: CGPoint(x: 230.0, y: 300.0), size: s), rows: 3 ..< 5),
            .init(frame: CGRect(origin: CGPoint(x: 20.0, y: 700.0), size: l), rows: 7 ..< 11),
        ]
        let laid = RelayAppsDrawerLayout.bands(tiles)
        XCTAssertEqual(laid.frames[0], CGRect(origin: CGPoint(x: 20.0, y: 0.0), size: s))
        XCTAssertEqual(laid.frames[1], CGRect(origin: CGPoint(x: 230.0, y: 0.0), size: s))
        XCTAssertEqual(laid.frames[2], CGRect(origin: CGPoint(x: 20.0, y: 190.0 + RelayAppsGridMetrics.rowGap), size: l))
        XCTAssertEqual(laid.bottoms, [190.0, 190.0 + RelayAppsGridMetrics.rowGap + 396.0])
    }

    /// A picture fits the tile's width, top-aligned: another shape loses only its bottom, never its sides.
    @MainActor
    func testPictureFitsWidthTopAligned() {
        let tile = CGRect(x: 0.0, y: 0.0, width: 190.0, height: 190.0)
        let wide = RelayFitWidthImageView.imageFrame(CGSize(width: 400.0, height: 190.0), in: tile)
        XCTAssertEqual(wide.minX, 0.0)
        XCTAssertEqual(wide.minY, 0.0)
        XCTAssertEqual(wide.width, 190.0)
        let same = RelayFitWidthImageView.imageFrame(CGSize(width: 400.0, height: 190.0), in: CGRect(x: 0.0, y: 0.0, width: 400.0, height: 190.0))
        XCTAssertEqual(same, CGRect(x: 0.0, y: 0.0, width: 400.0, height: 190.0))
        // Taller than the tile at its width: fit to the height, top-aligned, centred across (never cropped).
        let tall = RelayFitWidthImageView.fit(CGSize(width: 400.0, height: 396.0), in: CGRect(x: 0.0, y: 0.0, width: 400.0, height: 190.0))
        XCTAssertEqual(tall.fit, .height)
        XCTAssertEqual(tall.frame.minY, 0.0)
        XCTAssertEqual(tall.frame.height, 190.0)
        XCTAssertEqual(tall.frame.midX, 200.0, accuracy: 0.01)
        XCTAssertEqual(RelayFitWidthImageView.fit(CGSize(width: 400.0, height: 190.0), in: CGRect(x: 0.0, y: 0.0, width: 400.0, height: 190.0)).fit, .exact)
    }
}
