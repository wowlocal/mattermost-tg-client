import XCTest
@testable import RelayAppsCore

/// Widget-only apps (docs/relay-agent-browser.md, "Widget-only apps"): `relay.json` `"page": false` and a widget's
/// `"opens": false`, parsed and laid out on the Apps tab.
final class WidgetOnlyManifestTests: XCTestCase {
    private func parse(_ json: String, files: Set<String>? = ["w.html", "v.html"]) -> (manifest: RelayAppManifest, problems: [String]) {
        return RelayAppManifest.parse(Data(json.utf8), files: files)
    }

    func testPageAbsentKeepsThePageAndWidgetsOpen() {
        let (manifest, problems) = self.parse(#"{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}"#)
        XCTAssertEqual(problems, [])
        XCTAssertTrue(manifest.page)
        XCTAssertNil(manifest.widgets[0].opens)
        XCTAssertTrue(manifest.widgets[0].opensApp)
    }

    func testPageFalseMakesEveryWidgetOpenNothing() {
        let (manifest, problems) = self.parse(#"{"page": false, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s", "m"], "open": "/#x"}, {"id": "b", "entry": "v.html", "sizes": ["s"], "interactive": true, "opens": true}]}"#)
        XCTAssertEqual(problems, [])
        XCTAssertFalse(manifest.page)
        XCTAssertEqual(manifest.widgets.map(\.id), ["a", "b"])
        // "opens": true cannot give a widget-only app a page.
        XCTAssertEqual(manifest.widgets.map(\.opensApp), [false, false])
        XCTAssertTrue(manifest.widgets[1].interactive)
    }

    func testPageTrueIsTheDefault() {
        let (manifest, problems) = self.parse(#"{"page": true, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}"#)
        XCTAssertEqual(problems, [])
        XCTAssertTrue(manifest.page)
        XCTAssertTrue(manifest.widgets[0].opensApp)
    }

    func testOpensFalseOnOneWidgetOfAnAppWithAPage() {
        let (manifest, problems) = self.parse(#"{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"], "opens": false}, {"id": "b", "entry": "v.html", "sizes": ["m"]}]}"#)
        XCTAssertEqual(problems, [])
        XCTAssertTrue(manifest.page)
        XCTAssertEqual(manifest.widgets.map(\.opensApp), [false, true])
    }

    func testNonBooleansAreProblemsAndKeepTheDefaults() {
        let (manifest, problems) = self.parse(#"{"page": "no", "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"], "opens": 0}, {"id": "b", "entry": "v.html", "sizes": ["s"], "opens": "false"}]}"#)
        XCTAssertTrue(manifest.page)
        XCTAssertEqual(manifest.widgets.map(\.opensApp), [true, true])
        XCTAssertEqual(problems, ["page must be true or false", "widgets[0].opens must be true or false", "widgets[1].opens must be true or false"])
    }

    func testPageFalseWithoutWidgetsIsAProblem() {
        XCTAssertEqual(self.parse(#"{"page": false}"#).problems, ["page: false needs at least one widget"])
        XCTAssertEqual(self.parse(#"{"page": false, "widgets": []}"#).problems, ["page: false needs at least one widget"])
        // Its only widget skipped (the entry is missing): still nothing to show.
        let (manifest, problems) = self.parse(#"{"page": false, "widgets": [{"id": "a", "entry": "gone.html", "sizes": ["s"]}]}"#)
        XCTAssertFalse(manifest.page)
        XCTAssertEqual(problems, ["widgets[0].entry gone.html is not in the files", "page: false needs at least one widget"])
    }

    func testAWidgetOnlySnapshotNeedsNoIndex() {
        let files: [String: Data] = [
            "relay.json": Data(#"{"page": false, "widgets": [{"id": "status", "entry": "w.html", "sizes": ["s"]}]}"#.utf8),
            "w.html": Data("<p>up</p>".utf8)
        ]
        let snapshot = RelayAppSnapshot(app: "pulse", version: "v1", files: files)
        XCTAssertFalse(snapshot.manifest.page)
        XCTAssertEqual(snapshot.manifest.widgets.map(\.id), ["status"])
        // No relay.json: an ordinary app.
        XCTAssertTrue(RelayAppSnapshot(app: "x", version: "v1", files: ["index.html": Data()]).manifest.page)
    }

    func testSpecWithoutOpensDecodesFromAnOlderLayoutFile() throws {
        // A widget spec as layout.json kept it before revision 3 (no "opens"), and an AppWidgets without "page".
        let json = #"{"version": "v2", "parser": 2, "widgets": [{"id": "a", "name": "A", "entry": "w.html", "sizes": ["s"], "defaultSize": "s", "open": "/", "interactive": false}]}"#
        let decoded = try JSONDecoder().decode(RelayAppsLayoutState.AppWidgets.self, from: Data(json.utf8))
        XCTAssertNil(decoded.page)
        XCTAssertNil(decoded.widgets[0].opens)
        XCTAssertTrue(decoded.widgets[0].opensApp)
        XCTAssertLessThan(decoded.parser ?? 1, RelayAppManifest.parserRevision)
    }

    func testOpensRoundTripsThroughTheLayoutFile() throws {
        var state = RelayAppsLayoutState()
        state.manifests["pulse"] = .init(version: "v1", widgets: [Self.spec("status", opens: false)], parser: RelayAppManifest.parserRevision, page: false)
        let decoded = try JSONDecoder().decode(RelayAppsLayoutState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.manifests["pulse"]?.page, false)
        XCTAssertEqual(decoded.manifests["pulse"]?.widgets.first?.opensApp, false)
    }

    static func spec(_ id: String, opens: Bool? = nil, sizes: [RelayWidgetSize] = [.s]) -> RelayWidgetSpec {
        return RelayWidgetSpec(id: id, name: id, entry: "\(id).html", sizes: sizes, defaultSize: sizes[0], open: "/", interactive: false, opens: opens)
    }
}

final class WidgetOnlyLayoutTests: XCTestCase {
    private func state(widgetOnly: Bool = true) -> RelayAppsLayoutState {
        var state = RelayAppsLayoutState()
        state.manifests["pulse"] = .init(version: "v1", widgets: [WidgetOnlyManifestTests.spec("status", opens: widgetOnly ? false : nil), WidgetOnlyManifestTests.spec("streak", opens: widgetOnly ? false : nil)], parser: RelayAppManifest.parserRevision, page: widgetOnly ? false : nil)
        state.manifests["notes"] = .init(version: "v3", widgets: [WidgetOnlyManifestTests.spec("today", opens: false)], parser: RelayAppManifest.parserRevision)
        state.reconcile(apps: [(id: "pulse", updatedAt: 2), (id: "notes", updatedAt: 1)])
        return state
    }

    private func names(_ state: RelayAppsLayoutState) -> [String] {
        return state.items.map(\.debugName)
    }

    func testAWidgetOnlyAppHasNoIcon() {
        let state = self.state()
        XCTAssertEqual(self.names(state), ["browser", "widget:pulse/status:s", "widget:pulse/streak:s", "widget:notes/today:s", "app:notes"])
        XCTAssertFalse(state.hasPage("pulse"))
        XCTAssertTrue(state.hasPage("notes"))
        // A widget with "opens": false in an app with a page: the app keeps its icon.
        XCTAssertTrue(state.items.contains(.app("notes")))
    }

    func testTheIconComesBackWhenEveryWidgetIsRemovedAndGoesWhenOneIsShown() {
        var state = self.state()
        state.removeWidget(app: "pulse", widget: "status")
        XCTAssertFalse(state.items.contains(.app("pulse")))
        state.removeWidget(app: "pulse", widget: "streak")
        // In the place of its last widget.
        XCTAssertEqual(self.names(state), ["browser", "app:pulse", "widget:notes/today:s", "app:notes"])
        XCTAssertTrue(state.showsIcon("pulse"))
        // A reconcile (the next sync) keeps it.
        state.reconcile(apps: [(id: "pulse", updatedAt: 2), (id: "notes", updatedAt: 1)])
        XCTAssertEqual(self.names(state), ["browser", "app:pulse", "widget:notes/today:s", "app:notes"])
        state.showWidget(app: "pulse", widget: "streak")
        XCTAssertEqual(self.names(state), ["browser", "widget:pulse/streak:s", "widget:notes/today:s", "app:notes"])
        XCTAssertEqual(state.removed, ["pulse/status"])
    }

    func testATapOnTheIconBringsEveryWidgetBackInItsPlace() {
        var state = self.state()
        state.removeWidget(app: "pulse", widget: "status")
        state.removeWidget(app: "pulse", widget: "streak")
        state.showAllWidgets(app: "pulse")
        XCTAssertEqual(self.names(state), ["browser", "widget:pulse/status:s", "widget:pulse/streak:s", "widget:notes/today:s", "app:notes"])
        XCTAssertTrue(state.removed.isEmpty)
    }

    func testAnAppThatDropsItsPageLosesItsIconAndGetsItBack() {
        var state = self.state(widgetOnly: false)
        XCTAssertTrue(state.items.contains(.app("pulse")))
        state.manifests["pulse"]?.page = false
        state.manifests["pulse"]?.version = "v2"
        state.reconcile(apps: [(id: "pulse", updatedAt: 3), (id: "notes", updatedAt: 1)])
        XCTAssertFalse(state.items.contains(.app("pulse")))
        XCTAssertEqual(state.items.filter { $0.appId == "pulse" }.count, 2)
        state.manifests["pulse"]?.page = nil
        state.reconcile(apps: [(id: "pulse", updatedAt: 4), (id: "notes", updatedAt: 1)])
        XCTAssertTrue(state.items.contains(.app("pulse")))
    }

    func testAWidgetOnlyAppWhoseWidgetsAllFailShowsItsIcon() {
        // Its head's widgets could not be used (none parsed): the icon is the only way to see it (and delete it).
        var state = RelayAppsLayoutState()
        state.manifests["empty"] = .init(version: "v1", widgets: [], parser: RelayAppManifest.parserRevision, page: false)
        state.reconcile(apps: [(id: "empty", updatedAt: 1)])
        XCTAssertEqual(self.names(state), ["browser", "app:empty"])
    }

    func testAHeadNotReadYetCountsAsAnAppWithAPage() {
        var state = RelayAppsLayoutState()
        state.reconcile(apps: [(id: "new", updatedAt: 1)])
        XCTAssertEqual(self.names(state), ["browser", "app:new"])
        XCTAssertTrue(state.hasPage("new"))
        // Its head arrives: widget-only, the icon goes.
        state.manifests["new"] = .init(version: "v1", widgets: [WidgetOnlyManifestTests.spec("w", opens: false)], parser: RelayAppManifest.parserRevision, page: false)
        state.reconcile(apps: [(id: "new", updatedAt: 2)])
        XCTAssertEqual(self.names(state), ["browser", "widget:new/w:s"])
    }

    func testDeletingAWidgetOnlyAppRemovesItsTiles() {
        var state = self.state()
        state.reconcile(apps: [(id: "notes", updatedAt: 1)])
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/today:s", "app:notes"])
        XCTAssertNil(state.manifests["pulse"])
    }
}
