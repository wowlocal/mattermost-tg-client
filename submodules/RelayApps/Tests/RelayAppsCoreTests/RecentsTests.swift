import XCTest
@testable import RelayAppsCore

/// The launcher menu's recents (docs/relay-nav-activity-hub.md §3).
final class RecentsTests: XCTestCase {
    private typealias W = RelayAppsRecentsState.Widget

    func testAppsMoveToTheFrontAndKeepEight() {
        var state = RelayAppsRecentsState()
        for index in 0 ..< 10 {
            state.noteApp("a\(index)")
        }
        XCTAssertEqual(state.apps.count, RelayAppsRecentsState.maxApps)
        XCTAssertEqual(state.apps.first, "a9")
        XCTAssertEqual(state.apps.last, "a2")
        state.noteApp("a5")
        XCTAssertEqual(state.apps.prefix(2), ["a5", "a9"])
        XCTAssertEqual(state.apps.count, 8)
        XCTAssertEqual(state.apps.filter { $0 == "a5" }.count, 1)
    }

    func testWidgetsKeepFour() {
        var state = RelayAppsRecentsState()
        for index in 0 ..< 6 {
            state.noteWidget(app: "a", widget: "w\(index)")
        }
        XCTAssertEqual(state.widgets.map(\.widget), ["w5", "w4", "w3", "w2"])
        state.noteWidget(app: "a", widget: "w3")
        XCTAssertEqual(state.widgets.map(\.widget), ["w3", "w5", "w4", "w2"])
    }

    func testPruneDropsGoneAppsAndWidgets() {
        var state = RelayAppsRecentsState(apps: ["a", "b", "c"], widgets: [W(app: "a", widget: "x"), W(app: "b", widget: "y"), W(app: "a", widget: "gone")])
        state.prune(apps: ["a", "c"], widgets: [W(app: "a", widget: "x"), W(app: "b", widget: "y")])
        XCTAssertEqual(state.apps, ["a", "c"])
        XCTAssertEqual(state.widgets, [W(app: "a", widget: "x")])
    }

    func testCodableRoundTrip() throws {
        let state = RelayAppsRecentsState(apps: ["a"], widgets: [W(app: "a", widget: "x")])
        let decoded = try JSONDecoder().decode(RelayAppsRecentsState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)
    }

    func testLauncherRecentsFirstThenNewest() {
        let recents = RelayAppsRecentsState(apps: ["c", "gone"], widgets: [W(app: "b", widget: "w2")])
        let model = RelayAppsLauncherModel.make(recents: recents, available: [(id: "a", updatedAt: 10), (id: "b", updatedAt: 30), (id: "c", updatedAt: 5), (id: "d", updatedAt: 20), (id: "e", updatedAt: 1)], widgets: [W(app: "a", widget: "w1"), W(app: "b", widget: "w2"), W(app: "b", widget: "w3")])
        XCTAssertEqual(model.apps, ["c", "b", "d", "a"])
        XCTAssertEqual(model.widgetPeeks, [W(app: "b", widget: "w2"), W(app: "a", widget: "w1")])
    }

    func testLauncherEmptyRecentsNewestFirst() {
        let model = RelayAppsLauncherModel.make(recents: RelayAppsRecentsState(), available: [(id: "old", updatedAt: 1), (id: "new", updatedAt: 9)], widgets: [])
        XCTAssertEqual(model.apps, ["new", "old"])
        XCTAssertEqual(model.widgetPeeks, [])
    }

    func testLauncherDropsWidgetsThatAreGone() {
        let recents = RelayAppsRecentsState(apps: [], widgets: [W(app: "a", widget: "gone"), W(app: "a", widget: "w")])
        let model = RelayAppsLauncherModel.make(recents: recents, available: [], widgets: [W(app: "a", widget: "w")], maxPeeks: 2)
        XCTAssertEqual(model.widgetPeeks, [W(app: "a", widget: "w")])
    }
}
