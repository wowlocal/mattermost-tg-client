import XCTest
@testable import RelayAppsCore

/// The Apps tab's layout (docs/relay-apps-layout.md): the manifest's `open_mode`, `card_height` and a widget's
/// `expanded`; the open-mode precedence; the bot's layout revisions applied once into the person's state (last writer
/// wins); the person's drag.
final class AppsLayoutManifestTests: XCTestCase {
    private func parse(_ json: String) -> (manifest: RelayAppManifest, problems: [String]) {
        return RelayAppManifest.parse(Data(json.utf8), files: ["w.html"])
    }

    func testOpenModeAbsentIsByTheTile() {
        let (manifest, problems) = self.parse(#"{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}"#)
        XCTAssertNil(manifest.openMode)
        XCTAssertNil(manifest.cardHeight)
        XCTAssertEqual(problems, [])
    }

    func testOpenModeAndCardHeight() {
        let (manifest, problems) = self.parse(#"{"open_mode": "fullscreen", "card_height": 520, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}"#)
        XCTAssertEqual(problems, [])
        XCTAssertEqual(manifest.openMode, .fullscreen)
        XCTAssertEqual(manifest.cardHeight, 520)
        // An explicit "expand" is kept: it makes the icon expand too.
        XCTAssertEqual(self.parse(#"{"open_mode": "expand"}"#).manifest.openMode, .expand)
    }

    func testBadValuesAreProblemsAndIgnored() {
        let (manifest, problems) = self.parse(#"{"open_mode": "modal", "card_height": 2000}"#)
        XCTAssertNil(manifest.openMode)
        XCTAssertNil(manifest.cardHeight)
        XCTAssertEqual(problems, ["open_mode must be \"expand\" or \"fullscreen\"", "card_height must be a number of points from 240 to 900"])
        XCTAssertEqual(self.parse(#"{"card_height": true}"#).problems, ["card_height must be a number of points from 240 to 900"])
    }

    func testTheListCarriesTheBotsLayoutsAndOpenMode() throws {
        let raw = Data(#"{"apps": [{"id": "a", "name": "A", "bot_user_id": "b", "channel_id": "c", "created_at": 1, "updated_at": 2, "open_mode": "expand"}], "layouts": [{"rev": 3, "bot": "b", "set_at": 9, "tiles": [{"tile": "widget", "app": "a", "widget": "w", "size": "m"}, {"tile": "browser"}], "hidden": [{"tile": "app", "app": "a"}], "apps": ["a"]}]}"#.utf8)
        let decoded = try XCTUnwrap(RelayAppSummary.decodeListAndLayout(raw))
        XCTAssertEqual(decoded.apps.map(\.id), ["a"])
        XCTAssertEqual(decoded.apps[0].openMode, "expand")
        let layout = try XCTUnwrap(decoded.layouts.first)
        XCTAssertEqual(layout.rev, 3)
        XCTAssertEqual(layout.bot, "b")
        XCTAssertEqual(layout.setAt, 9)
        XCTAssertEqual(layout.tiles, [.init(tile: "widget", app: "a", widget: "w", size: "m"), .init(tile: "browser")])
        XCTAssertEqual(layout.hidden, [.init(tile: "app", app: "a")])
        // An old plugin: no layouts; layouts this build cannot read leave the list.
        XCTAssertEqual(try XCTUnwrap(RelayAppSummary.decodeListAndLayout(Data(#"{"apps": []}"#.utf8))).layouts, [])
        XCTAssertEqual(RelayAppSummary.decodeListAndLayout(Data(#"{"apps": [], "layouts": [{"rev": "x"}]}"#.utf8))?.apps.count, 0)
    }
}

final class AppsLayoutStateTests: XCTestCase {
    private func spec(_ id: String, sizes: [RelayWidgetSize] = [.s, .m]) -> RelayWidgetSpec {
        return RelayWidgetSpec(id: id, name: id, entry: "\(id).html", sizes: sizes, defaultSize: sizes[0], open: "/", interactive: false)
    }

    /// Three apps, newest first: notes (bot b1: widgets today, count), water (b1: widget glass), other (bot b2: widget
    /// x). The tab as reconcile lays it out.
    private func state(notesMode: RelayAppOpenMode? = nil) -> RelayAppsLayoutState {
        var state = RelayAppsLayoutState()
        state.manifests["notes"] = .init(version: "v1", widgets: [self.spec("today"), self.spec("count")], parser: RelayAppManifest.parserRevision, openMode: notesMode)
        state.manifests["water"] = .init(version: "v2", widgets: [self.spec("glass")], parser: RelayAppManifest.parserRevision)
        state.manifests["other"] = .init(version: "v1", widgets: [self.spec("x")], parser: RelayAppManifest.parserRevision)
        state.reconcile(apps: [(id: "notes", updatedAt: 3), (id: "water", updatedAt: 2), (id: "other", updatedAt: 1)])
        return state
    }

    private let apps: Set<String> = ["notes", "water", "other"]

    private func names(_ state: RelayAppsLayoutState) -> [String] {
        return state.items.map(\.debugName)
    }

    private typealias Tile = RelayAppsBotLayout.Tile

    private func layout(_ rev: Int, _ tiles: [Tile], hidden: [Tile] = [], bot: String = "b1", at: Int64 = 1) -> RelayAppsBotLayout {
        return RelayAppsBotLayout(rev: rev, bot: bot, setAt: at, tiles: tiles, hidden: hidden, apps: bot == "b1" ? ["notes", "water"] : ["other"])
    }

    func testOpenModePrecedence() {
        // By the tile: widgets expand, icons open full screen.
        var state = self.state()
        XCTAssertEqual(state.openMode("notes", icon: false), .expand)
        XCTAssertEqual(state.openMode("notes", icon: true), .fullscreen)
        // The manifest's applies to both.
        state = self.state(notesMode: .expand)
        XCTAssertEqual(state.openMode("notes", icon: true), .expand)
        // The bot's record over the manifest; the person over both.
        state.setBotOpenMode(["notes": "fullscreen"])
        XCTAssertEqual(state.openMode("notes", icon: false), .fullscreen)
        state.setOpenModeChoice(app: "notes", mode: .expand)
        XCTAssertEqual(state.openMode("notes", icon: false), .expand)
        // The same bot value again keeps the person's choice; a changed one is the bot's newer instruction.
        state.setBotOpenMode(["notes": "fullscreen"])
        XCTAssertEqual(state.openMode("notes", icon: false), .expand)
        state.setBotOpenMode(["notes": "expand", "water": "fullscreen"])
        XCTAssertNil(state.openModeChoice)
        XCTAssertEqual(state.openMode("water", icon: false), .fullscreen)
        // Cleared on the record: the manifest's again.
        state.setBotOpenMode([:])
        XCTAssertEqual(state.openMode("notes", icon: true), .expand)
        XCTAssertEqual(state.openMode("water", icon: false), .expand)
    }

    func testABotsShowIconChangeDropsTheChoiceOnThisDevice() {
        var state = self.state()
        state.setIconChoice(app: "notes", shown: false)
        state.setBotShowIcon(["notes": false])
        XCTAssertNil(state.iconChoice)
        state.setIconChoice(app: "notes", shown: true)
        state.setBotShowIcon(["notes": false])
        XCTAssertEqual(state.iconChoice?["notes"], true)
    }

    func testTheBotsLayoutOrdersItsTilesAndKeepsTheOtherBotsAfterThem() {
        var state = self.state()
        XCTAssertEqual(self.names(state), ["browser", "widget:notes/today:s", "widget:notes/count:s", "app:notes", "widget:water/glass:s", "app:water", "widget:other/x:s", "app:other"])
        state.apply(self.layout(1, [
            Tile(tile: "widget", app: "water", widget: "glass", size: "m"),
            Tile(tile: "widget", app: "notes", widget: "today"),
            Tile(tile: "app", app: "notes"),
            Tile(tile: "app", app: "water")
        ], hidden: [Tile(tile: "widget", app: "notes", widget: "count")]), apps: self.apps)
        // Browser first (not placed), the bot's tiles in its order and sizes, notes/count removed, other's tiles after.
        XCTAssertEqual(self.names(state), ["browser", "widget:water/glass:m", "widget:notes/today:s", "app:notes", "app:water", "widget:other/x:s", "app:other"])
        XCTAssertTrue(state.removed.contains("notes/count"))
        XCTAssertEqual(state.appliedLayoutRevs, ["b1": 1])
        XCTAssertEqual(state.changedSinceLayouts, ["b1": false])
        state.personChanged()
        XCTAssertEqual(state.changedSinceLayouts, ["b1": true])
        XCTAssertTrue(state.changedSinceLayout)
        // Another bot's revision resets only its own flag.
        state.apply(self.layout(1, [Tile(tile: "widget", app: "other", widget: "x")], bot: "b2"), apps: self.apps)
        XCTAssertEqual(state.changedSinceLayouts, ["b1": true, "b2": false])
    }

    func testHiddenIconsGoButAnUnreachableAppKeepsItsIcon() {
        var state = self.state()
        // water's icon hidden, its widget shown: gone. notes: everything hidden: its icon stays (no way in), after the
        // named tiles.
        state.apply(self.layout(1, [Tile(tile: "widget", app: "water", widget: "glass"), Tile(tile: "browser")], hidden: [
            Tile(tile: "app", app: "water"), Tile(tile: "app", app: "notes"),
            Tile(tile: "widget", app: "notes", widget: "today"), Tile(tile: "widget", app: "notes", widget: "count")
        ]), apps: self.apps)
        XCTAssertEqual(Array(self.names(state).prefix(3)), ["widget:water/glass:s", "browser", "app:notes"])
        XCTAssertFalse(state.items.contains(.app("water")))
        XCTAssertTrue(state.iconHidden("water"))
    }

    func testATileNamedInNeitherListStaysWhereItIs() {
        var state = self.state()
        // A widget added after the revision was written: neither shown nor hidden by it.
        state.apply(self.layout(1, [Tile(tile: "app", app: "notes")], hidden: [Tile(tile: "widget", app: "notes", widget: "today")]), apps: self.apps)
        XCTAssertTrue(state.items.contains { $0.widgetKey == "notes/count" })
        XCTAssertTrue(state.items.contains { $0.widgetKey == "water/glass" })
        XCTAssertEqual(Array(self.names(state).prefix(2)), ["browser", "app:notes"])
    }

    func testRevisionsApplyOncePerBotOldestFirst() {
        var state = self.state()
        let mine = self.layout(2, [Tile(tile: "app", app: "notes")], at: 10)
        let theirs = self.layout(1, [Tile(tile: "widget", app: "other", widget: "x")], bot: "b2", at: 5)
        let ready = state.applicable([mine, theirs], heads: [:])
        XCTAssertEqual(ready.map(\.bot), ["b2", "b1"])
        for layout in ready {
            state.apply(layout, apps: self.apps)
        }
        // The later one (mine) is first on the tab; theirs follows.
        XCTAssertEqual(Array(self.names(state).prefix(3)), ["browser", "app:notes", "widget:other/x:s"])
        XCTAssertEqual(state.appliedLayoutRevs, ["b1": 2, "b2": 1])
        XCTAssertEqual(state.applicable([mine, theirs], heads: [:]), [])
        XCTAssertEqual(state.applicable([self.layout(3, [], at: 11)], heads: [:]).count, 1)
        // A head this device has not read yet: wait.
        XCTAssertEqual(state.applicable([self.layout(3, [], at: 11)], heads: ["notes": "v2"]), [])
    }

    func testThePersonsChangeStaysUntilTheNextRevision() {
        var state = self.state()
        state.apply(self.layout(1, [Tile(tile: "widget", app: "notes", widget: "today"), Tile(tile: "app", app: "notes")], hidden: [Tile(tile: "widget", app: "notes", widget: "count")]), apps: self.apps)
        // The person moves a tile, shows a widget back: kept, also through a pull's reconcile.
        state.showWidget(app: "notes", widget: "count")
        let from = state.items.firstIndex(of: .app("notes"))!
        state.move(from: from, to: 0)
        state.reconcile(apps: [(id: "notes", updatedAt: 3), (id: "water", updatedAt: 2), (id: "other", updatedAt: 1)])
        XCTAssertEqual(state.items.first, .app("notes"))
        XCTAssertFalse(state.removed.contains("notes/count"))
        // The bot's next revision wins again over what it names.
        state.apply(self.layout(2, [Tile(tile: "browser"), Tile(tile: "widget", app: "notes", widget: "today")], hidden: [Tile(tile: "widget", app: "notes", widget: "count"), Tile(tile: "app", app: "notes")]), apps: self.apps)
        XCTAssertEqual(Array(self.names(state).prefix(2)), ["browser", "widget:notes/today:s"])
        XCTAssertTrue(state.removed.contains("notes/count"))
        XCTAssertFalse(state.items.contains(.app("notes")))
    }

    func testTilesNotOnThisDeviceAreSkipped() {
        var state = self.state()
        state.apply(self.layout(1, [
            Tile(tile: "app", app: "gone"),
            Tile(tile: "widget", app: "notes", widget: "nope"),
            Tile(tile: "widget", app: "notes", widget: "today", size: "l"),
            Tile(tile: "widget", app: "notes", widget: "today"),
            Tile(tile: "app", app: "notes")
        ]), apps: self.apps)
        XCTAssertEqual(Array(self.names(state).prefix(3)), ["browser", "widget:notes/today:s", "app:notes"])
        XCTAssertEqual(state.items.filter { $0.widgetKey == "notes/today" }.count, 1)
    }

    func testTheReportListsTheTab() {
        let tiles = self.state().reportTiles()
        XCTAssertEqual(tiles.first, Tile(tile: "browser"))
        XCTAssertEqual(tiles[1], Tile(tile: "widget", app: "notes", widget: "today", size: "s"))
        XCTAssertEqual(tiles[3], Tile(tile: "app", app: "notes"))
    }

    func testNewTilesGoToTheTopWhenABotPlacedTheBrowserLower() {
        var state = self.state()
        state.apply(self.layout(1, [Tile(tile: "widget", app: "notes", widget: "today"), Tile(tile: "browser")]), apps: self.apps)
        XCTAssertEqual(state.topIndex, 0)
        state.manifests["fresh"] = .init(version: "v1", widgets: [self.spec("w")], parser: RelayAppManifest.parserRevision)
        state.reconcile(apps: [(id: "fresh", updatedAt: 9), (id: "notes", updatedAt: 3), (id: "water", updatedAt: 2), (id: "other", updatedAt: 1)])
        XCTAssertEqual(Array(self.names(state).prefix(3)), ["widget:fresh/w:s", "app:fresh", "widget:notes/today:s"])
    }

    func testMove() {
        var state = self.state()
        let before = state.items
        state.move(from: 1, to: 4)
        XCTAssertEqual(state.items[4], before[1])
        XCTAssertEqual(state.items.count, before.count)
        state.move(from: 99, to: 0)
        XCTAssertEqual(state.items.count, before.count)
    }

    func testAnOldLayoutFileDecodes() throws {
        let raw = Data(#"{"version": 1, "items": [], "removed": [], "fresh": [], "manifests": {}}"#.utf8)
        let state = try JSONDecoder().decode(RelayAppsLayoutState.self, from: raw)
        XCTAssertNil(state.openModeChoice)
        XCTAssertNil(state.appliedLayoutRevs)
        XCTAssertEqual(state.openMode("x", icon: false), .expand)
    }

    func testTheCardRestsAboveTheTabBarAtTheGridsWidth() {
        let bounds = CGRect(x: 0, y: 0, width: 402, height: 874)
        let rect = RelayAppCardGeometry.restRect(bounds: bounds, top: 116, bottom: 83, sideInset: 20, cardHeight: nil)
        XCTAssertEqual(rect.width, 362)
        XCTAssertEqual(rect.minX, 20)
        XCTAssertEqual(rect.maxY, 874 - 83 - 12)
        XCTAssertEqual(rect.height, ((874 - 83 - 12 - 116 - 12) * 0.72).rounded())
        // card_height, clamped to the space; never under the navigation bar.
        XCTAssertEqual(RelayAppCardGeometry.restRect(bounds: bounds, top: 116, bottom: 83, sideInset: 20, cardHeight: 300).height, 300)
        XCTAssertEqual(RelayAppCardGeometry.restRect(bounds: bounds, top: 116, bottom: 83, sideInset: 20, cardHeight: 900).minY, 116 + 12)
        // Wide: at most 560, centred.
        let wide = RelayAppCardGeometry.restRect(bounds: CGRect(x: 0, y: 0, width: 1024, height: 768), top: 70, bottom: 60, sideInset: 20, cardHeight: nil)
        XCTAssertEqual(wide.width, 560)
        XCTAssertEqual(wide.midX, 512)
        // iPad landscape (13"): 640 wide, centred both ways when the space is tall enough, capped at 800.
        let pad = RelayAppCardGeometry.restRect(bounds: CGRect(x: 0, y: 0, width: 1376, height: 1032), top: 74, bottom: 80, sideInset: 20, cardHeight: nil)
        XCTAssertEqual(pad.width, 640)
        XCTAssertEqual(pad.midX, 688)
        let space: CGFloat = 1032 - 80 - 12 - 74 - 12
        XCTAssertEqual(pad.height, (space * 0.72).rounded())
        XCTAssertEqual(pad.minY, 74 + 12 + floor((space - pad.height) / 2))
        XCTAssertEqual(RelayAppCardGeometry.restRect(bounds: CGRect(x: 0, y: 0, width: 1376, height: 1600), top: 74, bottom: 80, sideInset: 20, cardHeight: 900).height, 800)
    }

    func testWideGridsAreBlocksOfFourColumnsCappedAndCentred() {
        XCTAssertEqual(RelayAppsGridMetrics(width: 362).columns, 4)
        XCTAssertEqual(RelayAppsGridMetrics(width: 362).columnWidth, 75.5)
        XCTAssertEqual(RelayAppsGridMetrics(width: 699).columns, 4)
        XCTAssertEqual(RelayAppsGridMetrics(width: 700).columns, 8)
        XCTAssertEqual(RelayAppsGridMetrics(width: 1059).columns, 8)
        XCTAssertEqual(RelayAppsGridMetrics(width: 1060).columns, 12)
        XCTAssertEqual(RelayAppsGridMetrics(width: 1420).columns, 16)
        XCTAssertEqual(RelayAppsGridMetrics(width: 3000).columns, 16)
        // The dashboard grid: a 4-column block grows to 600 wide, then the grid is capped and centred.
        let wide = RelayAppsGridMetrics(width: 3000)
        XCTAssertEqual(wide.width, 4 * 600 + 3 * 20)
        XCTAssertLessThanOrEqual(wide.spanWidth(2), 290)
        // iPad 13" portrait (992 of content) and landscape (1336) fill the width.
        XCTAssertEqual(RelayAppsGridMetrics(width: 992).width, 992)
        XCTAssertEqual(RelayAppsGridMetrics(width: 1336).width, 1336)
        XCTAssertGreaterThanOrEqual(RelayAppsGridMetrics(width: 1060).spanWidth(2), 160)
    }

    // MARK: A screen per device (docs/relay-apps-layout.md "2b")

    func testTheMostSpecificRevisionForThisDevice() {
        let all = RelayAppsBotLayout(rev: 1, bot: "b1", target: "all", tiles: [], apps: [])
        let tablet = RelayAppsBotLayout(rev: 2, bot: "b1", target: "tablet", tiles: [], apps: [])
        let mine = RelayAppsBotLayout(rev: 3, bot: "b1", target: "device:ipad", tiles: [], apps: [])
        let theirs = RelayAppsBotLayout(rev: 4, bot: "b1", target: "device:other", tiles: [], apps: [])
        let legacy = RelayAppsBotLayout(rev: 5, bot: "b2", tiles: [], apps: [])
        func pick(_ layouts: [RelayAppsBotLayout], _ device: String, _ form: String) -> [String] {
            return RelayAppsLayoutState.effective(layouts, device: device, form: form).map { "\($0.bot)@\($0.rev)" }.sorted()
        }
        XCTAssertEqual(pick([all, tablet, mine, theirs, legacy], "ipad", "tablet"), ["b1@3", "b2@5"])
        XCTAssertEqual(pick([all, tablet, theirs], "ipad", "tablet"), ["b1@2"])
        XCTAssertEqual(pick([all, tablet, mine, theirs], "phone-1", "phone"), ["b1@1"])
        XCTAssertEqual(pick([tablet, theirs], "phone-1", "phone"), [])
        // applicable: the effective one, once.
        var state = self.state()
        XCTAssertEqual(state.applicable([all, tablet], heads: [:], device: "ipad", form: "tablet").map(\.rev), [2])
        state.appliedLayoutRevs = ["b1": 2]
        XCTAssertTrue(state.applicable([all, tablet], heads: [:], device: "ipad", form: "tablet").isEmpty)
    }

    func testARevisionsOpenModesAndWidgetsFirst() {
        var state = self.state()
        // The record says full screen; the revision for this device says expand; the person's choice over both.
        state.setBotOpenMode(["notes": "fullscreen"])
        state.apply(RelayAppsBotLayout(rev: 1, bot: "b1", target: "tablet", tiles: [Tile(tile: "widget", app: "notes", widget: "today", size: "m")], apps: ["notes", "water"], openModes: ["notes": "expand", "water": "fullscreen"], widgetsFirst: true), apps: self.apps)
        XCTAssertEqual(state.openMode("notes", icon: false), .expand)
        XCTAssertEqual(state.openMode("water", icon: false), .fullscreen)
        XCTAssertEqual(state.widgetsFirst, true)
        state.setOpenModeChoice(app: "water", mode: .expand)
        XCTAssertEqual(state.openMode("water", icon: false), .expand)
        // An open-modes-only revision keeps the arrangement; a changed mode drops the person's choice.
        let before = self.names(state)
        state.apply(RelayAppsBotLayout(rev: 2, bot: "b1", target: "tablet", tiles: [], apps: ["notes", "water"], openModes: ["water": "expand", "notes": "expand"], tilesKept: true), apps: self.apps)
        XCTAssertEqual(self.names(state), before)
        XCTAssertNil(state.openModeChoice?["water"])
        XCTAssertEqual(state.appliedLayoutRevs?["b1"], 2)
        XCTAssertEqual(state.widgetsFirst, true)
        // A modes-only revision that carries tiles this device has not applied (base_rev above its rev) applies them.
        var fresh = self.state()
        fresh.apply(RelayAppsBotLayout(rev: 9, bot: "b1", target: "tablet", tiles: [Tile(tile: "widget", app: "water", widget: "glass", size: "m")], apps: ["notes", "water"], openModes: ["water": "expand"], tilesKept: true, baseRev: 8), apps: self.apps)
        XCTAssertEqual(self.names(fresh).prefix(2), ["browser", "widget:water/glass:m"])
        XCTAssertEqual(fresh.appliedLayoutRevs?["b1"], 9)
        // A revision without open modes for the bot's apps: the record's again.
        state.apply(RelayAppsBotLayout(rev: 3, bot: "b1", tiles: [], apps: ["notes", "water"], widgetsFirst: false), apps: self.apps)
        XCTAssertNil(state.layoutOpenMode)
        XCTAssertEqual(state.openMode("notes", icon: false), .fullscreen)
        XCTAssertEqual(state.widgetsFirst, false)
        // A revision decodes from the plugin's JSON (snake case).
        let json = #"{"rev":4,"bot":"b1","set_at":1,"target":"device:x","tiles":[],"hidden":[],"apps":["notes"],"open_modes":{"notes":"fullscreen"},"widgets_first":true,"generated":true,"tiles_kept":false}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try? decoder.decode(RelayAppsBotLayout.self, from: Data(json.utf8))
        XCTAssertEqual(decoded?.target, "device:x")
        XCTAssertEqual(decoded?.openModes?["notes"], "fullscreen")
        XCTAssertEqual(decoded?.widgetsFirst, true)
        XCTAssertEqual(decoded?.generated, true)
    }
}
