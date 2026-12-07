import XCTest
@testable import RelayAppsCore

/// The Apps grid's tile geometry against the shared fixture (infra/relay-browser/relevance/vectors/tile-geometry.json,
/// written by tools/relay-tile-geometry-vectors.py; Android's GridPacker reads the same file): S square, M about 2.1:1,
/// L two S and a row gap high, rows sized to their content.
final class TileGeometryTests: XCTestCase {
    private func fixture() throws -> [String: Any] {
        let url = RelevanceFixtures.vectors.appendingPathComponent("tile-geometry.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func number(_ value: Any?) -> CGFloat {
        return CGFloat((value as? NSNumber)?.doubleValue ?? .nan)
    }

    private func size(_ value: Any?) -> CGSize {
        let pair = value as? [Any] ?? []
        return CGSize(width: self.number(pair.first), height: self.number(pair.last))
    }

    private func rect(_ value: Any?) -> CGRect {
        let v = (value as? [Any] ?? []).map { self.number($0) }
        return v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : .null
    }

    func testSizes() throws {
        let sizes = try XCTUnwrap(self.fixture()["sizes"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(sizes.count, 5)
        for entry in sizes {
            let device = entry["device"] as? String ?? "?"
            let metrics = RelayAppsGridMetrics(width: self.number(entry["content_width"]))
            XCTAssertEqual(metrics.columns, (entry["columns"] as? NSNumber)?.intValue, device)
            XCTAssertEqual(metrics.columnWidth, self.number(entry["column_width"]), device)
            XCTAssertEqual(metrics.unit, self.number(entry["unit"]), device)
            XCTAssertEqual(metrics.widgetRowHeight, self.number(entry["widget_row_height"]), device)
            XCTAssertEqual(metrics.glassSize(.s), self.size(entry["s"]), device)
            XCTAssertEqual(metrics.glassSize(.m), self.size(entry["m"]), device)
            XCTAssertEqual(metrics.glassSize(.l), self.size(entry["l"]), device)
        }
    }

    /// The proportions themselves, at every width: S 1:1, M about 2.1:1, L as tall as two S and a row gap.
    func testProportions() {
        for width: CGFloat in [335.0, 362.0, 400.0, 704.0, 794.0, 1000.0, 1326.0] {
            let metrics = RelayAppsGridMetrics(width: width)
            let s = metrics.glassSize(.s)
            let m = metrics.glassSize(.m)
            let l = metrics.glassSize(.l)
            XCTAssertEqual(s.width, s.height, "\(width)")
            XCTAssertEqual(m.height, s.height, "\(width)")
            XCTAssertEqual(m.width, s.width * 2.0 + RelayAppsGridMetrics.gutter, "\(width)")
            XCTAssertEqual(m.width / m.height, 2.1, accuracy: 0.06, "\(width)")
            XCTAssertEqual(l.width, m.width, "\(width)")
            XCTAssertEqual(l.height, s.height * 2.0 + RelayAppsGridMetrics.rowGap, "\(width)")
        }
        // The 402 pt phone: the numbers the docs and Hermes quote.
        let phone = RelayAppsGridMetrics(width: 362.0)
        XCTAssertEqual(phone.glassSize(.s), CGSize(width: 171.0, height: 171.0))
        XCTAssertEqual(phone.glassSize(.m), CGSize(width: 362.0, height: 171.0))
        XCTAssertEqual(phone.glassSize(.l), CGSize(width: 362.0, height: 358.0))
    }

    func testPacking() throws {
        let cases = try XCTUnwrap(self.fixture()["packing"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 4)
        let spans: [String: (columns: Int, rows: Int)] = ["icon": (1, 1), "s": (2, 2), "m": (4, 2), "l": (4, 4)]
        for entry in cases {
            let name = entry["name"] as? String ?? "?"
            let metrics = RelayAppsGridMetrics(width: self.number(entry["content_width"]))
            let items = try XCTUnwrap(entry["items"] as? [String], name)
            let placements = RelayAppsGridPacker.pack(items.compactMap { spans[$0] }, columns: metrics.columns)
            let rows = metrics.rows(placements)
            XCTAssertEqual(rows.heights, (entry["row_heights"] as? [Any] ?? []).map { self.number($0) }, name)
            XCTAssertEqual(rows.tops, (entry["row_tops"] as? [Any] ?? []).map { self.number($0) }, name)
            let frames = metrics.frames(placements, left: 0.0)
            XCTAssertEqual(frames.map(\.maxY).max() ?? 0.0, self.number(entry["content_height"]), name)
            let tiles = try XCTUnwrap(entry["tiles"] as? [[String: Any]], name)
            XCTAssertEqual(tiles.count, frames.count, name)
            for (index, tile) in tiles.enumerated() where index < frames.count {
                XCTAssertEqual(frames[index], self.rect(tile["slot"]), "\(name) #\(index)")
                if let item = tile["item"] as? String, let size = RelayWidgetSize(rawValue: item) {
                    let glass = CGRect(origin: frames[index].origin, size: metrics.glassSize(size))
                    XCTAssertEqual(glass, self.rect(tile["glass"]), "\(name) #\(index)")
                    // A glass never overflows its slot (a widget beside icons sits at the top of a taller slot).
                    XCTAssertLessThanOrEqual(glass.height, frames[index].height, "\(name) #\(index)")
                }
            }
        }
    }
}
