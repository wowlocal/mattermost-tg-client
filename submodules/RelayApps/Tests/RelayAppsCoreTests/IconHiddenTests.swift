import XCTest
@testable import RelayAppsCore

/// Hidden app icons (docs/relay-agent-browser.md, "Hidden app icons"): `relay.json` `"show_icon": false`, the bot's
/// `show_icon` on the app's record and the person's Hide Icon / Show Icon; the app keeps its page.
final class IconHiddenManifestTests: XCTestCase {
    private func parse(_ json: String) -> (manifest: RelayAppManifest, problems: [String]) {
        return RelayAppManifest.parse(Data(json.utf8), files: ["w.html"])
    }

    func testShowIconAbsentOrTrueKeepsTheIcon() {
        XCTAssertTrue(self.parse(#"{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}"#).manifest.showIcon)
        let (manifest, problems) = self.parse(#"{"show_icon": true, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}"#)
        XCTAssertTrue(manifest.showIcon)
        XCTAssertEqual(problems, [])
    }

    func testShowIconFalseKeepsThePageAndTheWidgetsOpen() {
        let (manifest, problems) = self.parse(#"{"show_icon": false, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"], "open": "/#a"}]}"#)
        XCTAssertEqual(problems, [])
        XCTAssertFalse(manifest.showIcon)
        XCTAssertTrue(manifest.page)
        XCTAssertTrue(manifest.widgets[0].opensApp)
        XCTAssertEqual(manifest.widgets[0].open, "/#a")
    }

    func testBadValuesAndNoWidgetsAreProblems() {
        let bad = self.parse(#"{"show_icon": "no", "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}"#)
        XCTAssertTrue(bad.manifest.showIcon)
        XCTAssertEqual(bad.problems, ["show_icon must be true or false"])
        XCTAssertEqual(self.parse(#"{"show_icon": false}"#).problems, ["show_icon: false needs at least one widget"])
        XCTAssertEqual(self.parse(#"{"show_icon": false, "widgets": []}"#).problems, ["show_icon: false needs at least one widget"])
    }

    func testTheSummaryCarriesTheBotsSetting() throws {
        let list = Data(#"{"apps": [{"id": "a", "name": "A", "bot_user_id": "b", "channel_id": "c", "created_at": 1, "updated_at": 2, "show_icon": false}, {"id": "b", "name": "B", "bot_user_id": "b", "channel_id": "c", "created_at": 1, "updated_at": 2}]}"#.utf8)
        let apps = try XCTUnwrap(RelayAppSummary.decodeList(list))
        XCTAssertEqual(apps.map(\.showIcon), [false, nil])
    }
}

final class IconHiddenLayoutTests: XCTestCase {
    private func spec(_ id: String) -> RelayWidgetSpec {
        return RelayWidgetSpec(id: id, name: id, entry: "\(id).html", sizes: [.s], defaultSize: .s, open: "/", interactive: false)
    }

    /// notes (a page, two widgets) and plain (a page, one widget), newest first.
    private func state(manifestShowsIcon: Bool = true) -> RelayAppsLayoutState {
        var state = RelayAppsLayoutState()
        state.manifests["notes"] = .init(version: "v1", widgets: [self.spec("today"), self.spec("count")], parser: RelayAppManifest.parserRevision, showIcon: manifestShowsIcon ? nil : false)
        state.manifests["plain"] = .init(version: "v1", widgets: [self.spec("w")], parser: RelayAppManifest.parserRevision)
        state.reconcile(apps: [(id: "notes", updatedAt: 2), (id: "plain", updatedAt: 1)])
        return state
    }

    private func names(_ state: RelayAppsLayoutState) -> [String] {
        return state.items.map(\.debugName)
    }

    func testTheManifestHidesTheIconAndKeepsThePage() {
        let state = self.state(manifestShowsIcon: false)
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/today:s", "widget:notes/count:s", "widget:plain/w:s", "app:plain"])
        XCTAssertTrue(state.iconHidden("notes"))
        XCTAssertTrue(state.hasPage("notes"))
        XCTAssertFalse(state.iconHidden("plain"))
    }

    func testThePersonsShowIconBringsItRightAfterTheAppsWidgets() {
        var state = self.state(manifestShowsIcon: false)
        state.setIconChoice(app: "notes", shown: true)
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/today:s", "widget:notes/count:s", "app:notes", "widget:plain/w:s", "app:plain"])
        // Hide Icon again, then back to the manifest's choice.
        state.setIconChoice(app: "notes", shown: false)
        XCTAssertFalse(state.items.contains(.app("notes")))
        state.setIconChoice(app: "notes", shown: nil)
        XCTAssertTrue(state.iconHidden("notes"))
        XCTAssertNil(state.iconChoice)
    }

    func testThePersonCanHideAnIconTheManifestShows() {
        var state = self.state()
        state.setIconChoice(app: "plain", shown: false)
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/today:s", "widget:notes/count:s", "app:notes", "widget:plain/w:s"])
        // A sync keeps it hidden.
        state.reconcile(apps: [(id: "notes", updatedAt: 3), (id: "plain", updatedAt: 1)])
        XCTAssertFalse(state.items.contains(.app("plain")))
    }

    func testTheBotsSettingBeatsTheManifestAndThePersonBeatsTheBot() {
        var state = self.state(manifestShowsIcon: false)
        // The bot shows it (show_icon true on the record) although the manifest hides it.
        state.setBotShowIcon(["notes": true])
        state.reconcile(apps: [(id: "notes", updatedAt: 2), (id: "plain", updatedAt: 1)])
        XCTAssertTrue(state.items.contains(.app("notes")))
        // The bot hides plain; the person shows it again on this device.
        state.setBotShowIcon(["notes": true, "plain": false])
        state.reconcile(apps: [(id: "notes", updatedAt: 2), (id: "plain", updatedAt: 1)])
        XCTAssertFalse(state.items.contains(.app("plain")))
        state.setIconChoice(app: "plain", shown: true)
        XCTAssertTrue(state.items.contains(.app("plain")))
        // The bot clears its setting: the manifest decides again.
        state.setBotShowIcon([:])
        state.reconcile(apps: [(id: "notes", updatedAt: 2), (id: "plain", updatedAt: 1)])
        XCTAssertNil(state.botShowIcon)
        XCTAssertFalse(state.items.contains(.app("notes")))
    }

    func testRemovingEveryWidgetBringsTheIconBackInTheirPlace() {
        var state = self.state(manifestShowsIcon: false)
        state.removeWidget(app: "notes", widget: "today")
        XCTAssertFalse(state.items.contains(.app("notes")))
        state.removeWidget(app: "notes", widget: "count")
        XCTAssertEqual(self.names(state), ["browser", "app:notes", "widget:plain/w:s", "app:plain"])
        // It is the app's own icon (the app has a page): Show Widget puts the widget back in its place.
        XCTAssertTrue(state.hasPage("notes"))
        state.showWidget(app: "notes", widget: "count")
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/count:s", "widget:plain/w:s", "app:plain"])
    }

    func testANewVersionWithoutWidgetsBringsTheHiddenIconBack() {
        // Hidden three ways at once (the person, the bot, the manifest); the next head declares no widget.
        var state = self.state(manifestShowsIcon: false)
        state.setBotShowIcon(["notes": false])
        state.setIconChoice(app: "notes", shown: false)
        XCTAssertFalse(state.items.contains(.app("notes")))
        state.manifests["notes"] = .init(version: "v2", widgets: [], parser: RelayAppManifest.parserRevision, showIcon: false)
        state.reconcile(apps: [(id: "notes", updatedAt: 3), (id: "plain", updatedAt: 1)])
        // Its widgets are gone and its icon is back: the app stays reachable.
        XCTAssertFalse(state.items.contains { $0.appId == "notes" && $0.widgetKey != nil })
        XCTAssertTrue(state.items.contains(.app("notes")))
        XCTAssertTrue(state.iconHidden("notes"))
        // A later version with a widget again: the widget comes in and the icon goes, as the choices still say.
        state.manifests["notes"] = .init(version: "v3", widgets: [self.spec("today")], parser: RelayAppManifest.parserRevision, showIcon: false)
        state.reconcile(apps: [(id: "notes", updatedAt: 4), (id: "plain", updatedAt: 1)])
        XCTAssertTrue(state.items.contains(.widget(app: "notes", widget: "today", size: .s)))
        XCTAssertFalse(state.items.contains(.app("notes")))
    }

    func testOnlyAWidgetThatOpensTheAppKeepsTheIconAway() {
        // a opens the app, quiet says "opens": false; the manifest hides the icon.
        var quiet = self.spec("quiet")
        quiet.opens = false
        var state = RelayAppsLayoutState()
        state.manifests["notes"] = .init(version: "v1", widgets: [self.spec("a"), quiet], parser: RelayAppManifest.parserRevision, showIcon: false)
        state.reconcile(apps: [(id: "notes", updatedAt: 1)])
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/a:s", "widget:notes/quiet:s"])
        XCTAssertTrue(state.hasIconStandIn("notes"))
        // The opening widget removed: the one left opens nothing, so the icon comes back in a's place.
        state.removeWidget(app: "notes", widget: "a")
        XCTAssertEqual(self.names(state), ["browser", "app:notes", "widget:notes/quiet:s"])
        XCTAssertFalse(state.hasIconStandIn("notes"))
        XCTAssertTrue(state.iconHidden("notes"))
        // Hide Icon would do nothing now: the person's choice cannot take it away either.
        state.setIconChoice(app: "notes", shown: false)
        XCTAssertTrue(state.items.contains(.app("notes")))
        // Show Widget brings a back where the icon was, and the icon goes again.
        state.showWidget(app: "notes", widget: "a")
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/a:s", "widget:notes/quiet:s"])
    }

    func testANewVersionWhoseWidgetsStopOpeningTheAppShowsTheIcon() {
        var state = self.state(manifestShowsIcon: false)
        XCTAssertFalse(state.items.contains(.app("notes")))
        var today = self.spec("today"), count = self.spec("count")
        today.opens = false
        count.opens = false
        state.manifests["notes"] = .init(version: "v2", widgets: [today, count], parser: RelayAppManifest.parserRevision, showIcon: false)
        state.reconcile(apps: [(id: "notes", updatedAt: 3), (id: "plain", updatedAt: 1)])
        // Both widgets stay on the tab, and the icon is back after them.
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/today:s", "widget:notes/count:s", "app:notes", "widget:plain/w:s", "app:plain"])
    }

    func testAWidgetOnlyAppsWidgetsStillKeepItsIconAway() {
        // A widget-only app's widgets open nothing, but they are the app: its icon stays away while one is on the tab.
        var state = RelayAppsLayoutState()
        var s = self.spec("s")
        s.opens = false
        state.manifests["pulse"] = .init(version: "v1", widgets: [s], parser: RelayAppManifest.parserRevision, page: false)
        state.reconcile(apps: [(id: "pulse", updatedAt: 1)])
        XCTAssertEqual(self.names(state), ["browser", "widget:pulse/s:s"])
        XCTAssertTrue(state.hasIconStandIn("pulse"))
    }

    func testAWidgetOnlyAppIgnoresThePersonsShowIcon() {
        var state = RelayAppsLayoutState()
        state.manifests["pulse"] = .init(version: "v1", widgets: [self.spec("s")], parser: RelayAppManifest.parserRevision, page: false)
        state.reconcile(apps: [(id: "pulse", updatedAt: 1)])
        state.setIconChoice(app: "pulse", shown: true)
        XCTAssertTrue(state.iconHidden("pulse"))
        XCTAssertFalse(state.items.contains(.app("pulse")))
    }

    func testADeletedAppForgetsThePersonsChoice() {
        var state = self.state()
        state.setIconChoice(app: "plain", shown: false)
        state.reconcile(apps: [(id: "notes", updatedAt: 2)])
        XCTAssertNil(state.iconChoice)
    }

    func testALayoutFileFromBeforeDecodes() throws {
        // The fields as a revision-3 layout.json had them: no iconChoice, botShowIcon or showIcon.
        let json = #"{"version": 1, "items": [{"browser": {}}], "removed": [], "fresh": [], "manifests": {"a": {"version": "v1", "parser": 3, "widgets": []}}}"#
        let state = try JSONDecoder().decode(RelayAppsLayoutState.self, from: Data(json.utf8))
        XCTAssertNil(state.iconChoice)
        XCTAssertNil(state.botShowIcon)
        XCTAssertNil(state.manifests["a"]?.showIcon)
        XCTAssertFalse(state.iconHidden("a"))
        XCTAssertLessThan(state.manifests["a"]?.parser ?? 0, RelayAppManifest.parserRevision)
    }
}
