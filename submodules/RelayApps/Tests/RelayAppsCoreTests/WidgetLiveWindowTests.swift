import XCTest
@testable import RelayAppsCore

/// The widget host's live window (RelayWidgetHost.liveCap / liveOrder): a tile past the cap with no picture showed its
/// fallback for good on the iPad dashboard (12 widgets visible, 8 pages; 2026-12-06).
final class WidgetLiveWindowTests: XCTestCase {
    private func key(_ app: String) -> RelayWidgetHost.Key {
        return RelayWidgetHost.Key(app: app, widget: "w", size: .s)
    }

    func testLiveCap() {
        // A phone keeps 8 whatever is visible.
        XCTAssertEqual(RelayWidgetHost.liveCap(visible: 4, regular: false), 8)
        XCTAssertEqual(RelayWidgetHost.liveCap(visible: 12, regular: false), 8)
        // A regular-width screen keeps every visible widget, at least 8, at most 12.
        XCTAssertEqual(RelayWidgetHost.liveCap(visible: 5, regular: true), 8)
        XCTAssertEqual(RelayWidgetHost.liveCap(visible: 12, regular: true), 12)
        XCTAssertEqual(RelayWidgetHost.liveCap(visible: 20, regular: true), 12)
    }

    func testLiveOrder() {
        let keys = ["a", "b", "c", "d", "e"].map(self.key)
        // No picture (2) first, then stale (1), then the rest; each in the window's order.
        let needs: [String: Int] = ["a": 0, "b": 1, "c": 2, "d": 0, "e": 2]
        let order = RelayWidgetHost.liveOrder(keys, promoted: nil, needsPicture: { needs[$0.app] ?? 0 })
        XCTAssertEqual(order.map(\.app), ["c", "e", "b", "a", "d"])
        // The key touched last comes before everything.
        let promoted = RelayWidgetHost.liveOrder(keys, promoted: self.key("d"), needsPicture: { needs[$0.app] ?? 0 })
        XCTAssertEqual(promoted.map(\.app), ["d", "c", "e", "b", "a"])
        // Nothing missing: the window's order (nearest first) is kept.
        XCTAssertEqual(RelayWidgetHost.liveOrder(keys, promoted: nil, needsPicture: { _ in 0 }).map(\.app), ["a", "b", "c", "d", "e"])
    }

    /// The iPad dashboard as it was on the 11-inch (portrait, 834 × 1194; grid 794) and the 13-inch (landscape,
    /// 1366 × 1024; grid 1326): every widget visible at once is live, so none is left to a fallback.
    func testDashboardKeepsVisibleWidgetsLive() {
        // The layout of the run (dave's tab): S/M widgets among icons.
        let spans: [(Int, Int)] = [(1, 1), (2, 2), (2, 2), (2, 2), (1, 1), (4, 2), (1, 1), (2, 2), (1, 1), (2, 2), (2, 2), (2, 2), (1, 1), (4, 2), (1, 1), (2, 2), (1, 1), (1, 1), (1, 1), (2, 2), (1, 1), (4, 2), (1, 1)]
        for (width, height) in [(794.0, 1194.0), (1326.0, 1024.0)] as [(CGFloat, CGFloat)] {
            let metrics = RelayAppsGridMetrics(width: width)
            let placements = RelayAppsGridPacker.pack(spans.map { (columns: $0.0, rows: $0.1) }, columns: metrics.columns)
            let frames = metrics.frames(placements, left: 0.0)
            // The visible area under the title bar and above the floating tab bar.
            let visible = CGRect(x: 0.0, y: 0.0, width: width, height: height - 74.0 - 90.0)
            let widgets = spans.enumerated().filter { $0.element.1 > 1 }.map(\.offset)
            let shown = widgets.filter { frames[$0].intersects(visible) }.count
            let cap = RelayWidgetHost.liveCap(visible: shown, regular: true)
            XCTAssertGreaterThanOrEqual(shown, 9, "\(width): more than a phone's 8 visible")
            XCTAssertGreaterThanOrEqual(cap, min(shown, RelayWidgetHost.maxLiveRegular), "\(width)")
            XCTAssertLessThanOrEqual(shown, RelayWidgetHost.maxLiveRegular, "\(width): all 12 visible fit the cap")
        }
    }
}
