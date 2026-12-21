import XCTest
@testable import RelayAppsCore

/// The pure composition (design §2.4–§2.6): the precedence table, the Apps grid's promoted tiles, the Hub's slots,
/// stickiness and scenes, and the catalog's two composition scenarios (25, 26).
final class RelevanceComposeTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // The English words the assertions read (the interface's language is the device's otherwise).
        RelayAppsStrings.language = .en
    }

    private typealias V = RelevanceVerdict
    private typealias Tile = RelevanceCompose.AppsTile

    private func rule(_ show: Bool, _ priority: Int = 50, size: String? = nil, reason: String? = nil, until: Double? = nil) -> V {
        return V(show: show, by: .rule, rule: "r", priority: priority, size: size, reason: reason, until: until)
    }

    private func keys(_ result: RelevanceCompose.AppsResult) -> [String] {
        return result.tiles.map(\.key)
    }

    // MARK: - The precedence table (§2.4)

    func testPrecedenceTable() {
        let now = 1_000_000.0
        let hidden = self.rule(false, reason: "Not now", until: now + 3_600_000)
        let shown = self.rule(true, 80)
        typealias C = RelevancePersonState.Choice
        // Pin beats a hiding rule, a snooze and the person's own hide.
        XCTAssertEqual(RelevancePersonState.apply(C(pinned: true), to: hidden, now: now).by, .pin)
        XCTAssertTrue(RelevancePersonState.apply(C(pinned: true, snoozedUntil: now + 1), to: hidden, now: now).show)
        XCTAssertTrue(RelevancePersonState.apply(C(pinned: true, hidden: true), to: hidden, now: now).show)
        // A snooze beats the rules, and its end is the verdict's horizon.
        let snoozed = RelevancePersonState.apply(C(snoozedUntil: now + 60_000), to: shown, now: now)
        XCTAssertEqual(snoozed.show, false)
        XCTAssertEqual(snoozed.by, .snooze)
        XCTAssertEqual(snoozed.until, now + 60_000)
        XCTAssertEqual(snoozed.reason, "You asked to be reminded later")
        // An ended snooze does nothing.
        XCTAssertEqual(RelevancePersonState.apply(C(snoozedUntil: now - 1), to: shown, now: now), shown)
        // Hidden by the person beats a snooze.
        XCTAssertEqual(RelevancePersonState.apply(C(hidden: true, snoozedUntil: now + 1), to: shown, now: now).by, .person)
        // Show Now beats the rules' hide, until midnight.
        let now2 = RelevancePersonState.apply(C(shownNowUntil: now + 5000), to: hidden, now: now)
        XCTAssertTrue(now2.show)
        XCTAssertEqual(now2.by, .showNow)
        XCTAssertEqual(now2.until, now + 5000)
        // Show Less scales the rules' priority ×0.6 per level, at most three; a promoted tile stops being promoted.
        XCTAssertEqual(RelevancePersonState.apply(C(less: 1), to: shown, now: now).priority, 48)
        XCTAssertEqual(RelevancePersonState.apply(C(less: 2), to: shown, now: now).priority, 29)
        XCTAssertEqual(RelevancePersonState.apply(C(less: 9), to: shown, now: now).priority, 17)
        XCTAssertFalse(RelevancePersonState.apply(C(less: 1), to: shown, now: now).isPromoted)
        // Fail open and no spec: shown at 50.
        XCTAssertTrue(V.failOpen("x").show)
        XCTAssertEqual(V.failOpen("x").by, .error)
        XCTAssertEqual(V.noSpec.priority, 50)
    }

    // MARK: - The Apps tab (§2.5)

    private let layout: [Tile] = [
        Tile(key: "browser", fixed: true),
        Tile(key: "widget:a/one", size: "s", sizes: ["s", "m"]),
        Tile(key: "widget:a/two", size: "s", sizes: ["s", "m"]),
        Tile(key: "app:a"),
        Tile(key: "widget:b/three", size: "m", sizes: ["s", "m", "l"]),
        Tile(key: "widget:b/four", size: "s", sizes: ["s"]),
        Tile(key: "app:b"),
        Tile(key: "widget:c/five", size: "s", sizes: ["s"]),
    ]

    func testNoVerdictsKeepTheLayout() {
        let result = RelevanceCompose.apps(self.layout, verdicts: [:])
        XCTAssertEqual(self.keys(result), self.layout.map(\.key))
        XCTAssertTrue(result.hidden.isEmpty)
    }

    func testHiddenTilesLeaveAndAreListed() {
        let result = RelevanceCompose.apps(self.layout, verdicts: ["widget:a/two": self.rule(false, reason: "Ordered: arriving Tue", until: 42)])
        XCTAssertFalse(self.keys(result).contains("widget:a/two"))
        XCTAssertEqual(result.hidden, [RelevanceCompose.Hidden(key: "widget:a/two", reason: "Ordered: arriving Tue", until: 42, by: .rule)])
        // The grid closes the gap: everything else keeps its order.
        XCTAssertEqual(self.keys(result), ["browser", "widget:a/one", "app:a", "widget:b/three", "widget:b/four", "app:b", "widget:c/five"])
    }

    func testTwoPromotedTilesGoToTheFrontAfterTheBrowser() {
        let verdicts = ["widget:c/five": self.rule(true, 90), "widget:b/four": self.rule(true, 72), "widget:a/two": self.rule(true, 74)]
        let result = RelevanceCompose.apps(self.layout, verdicts: verdicts)
        // The best two (90, then 70-band ties in layout order: two before four); the third stays in place.
        XCTAssertEqual(self.keys(result), ["browser", "widget:c/five", "widget:a/two", "widget:a/one", "app:a", "widget:b/three", "widget:b/four", "app:b"])
        XCTAssertEqual(result.tiles.filter(\.promoted).map(\.key), ["widget:c/five", "widget:a/two"])
        // A tablet lifts four.
        let tablet = RelevanceCompose.apps(self.layout, verdicts: verdicts, options: .tablet)
        XCTAssertEqual(Array(self.keys(tablet).prefix(4)), ["browser", "widget:c/five", "widget:a/two", "widget:b/four"])
    }

    func testPromotedOrderUsesPriorityRoundedToFive() {
        // 74 and 71 are the same band: layout order decides, so a slowly climbing value does not reshuffle.
        let verdicts = ["widget:b/four": self.rule(true, 74), "widget:a/one": self.rule(true, 71)]
        XCTAssertEqual(Array(self.keys(RelevanceCompose.apps(self.layout, verdicts: verdicts)).prefix(3)), ["browser", "widget:a/one", "widget:b/four"])
    }

    func testPromotedTilesGoAfterALeadingRunOfPins() {
        var layout = self.layout
        layout[1].pinned = true
        let verdicts = ["widget:c/five": self.rule(true, 85), "widget:a/one": self.rule(false)]
        let result = RelevanceCompose.apps(layout, verdicts: verdicts)
        // The pinned tile is never hidden and never moved; the promoted one goes right after it.
        XCTAssertEqual(Array(self.keys(result).prefix(3)), ["browser", "widget:a/one", "widget:c/five"])
        XCTAssertTrue(result.tiles[1].pinned)
    }

    func testDemotedTilesGoLastInLayoutOrder() {
        let verdicts = ["widget:a/one": self.rule(true, 20), "widget:a/two": self.rule(true, 30), "widget:b/three": self.rule(true, 31)]
        let result = RelevanceCompose.apps(self.layout, verdicts: verdicts)
        XCTAssertEqual(Array(self.keys(result).suffix(2)), ["widget:a/one", "widget:a/two"])
        XCTAssertEqual(result.tiles.filter(\.demoted).count, 2)
    }

    func testSuggestionsOffOnlyHidesAndResizes() {
        let verdicts = ["widget:c/five": self.rule(true, 95), "widget:a/one": self.rule(true, 10, size: "m"), "widget:b/four": self.rule(false)]
        let result = RelevanceCompose.apps(self.layout, verdicts: verdicts, options: .init(promote: 2, suggestionsOnTop: false))
        XCTAssertEqual(self.keys(result), ["browser", "widget:a/one", "widget:a/two", "app:a", "widget:b/three", "app:b", "widget:c/five"])
        XCTAssertEqual(result.tiles[1].size, "m")
        XCTAssertEqual(result.hidden.map(\.key), ["widget:b/four"])
    }

    func testSizes() {
        var layout = self.layout
        layout[4].personSize = "s"
        let verdicts = ["widget:a/one": self.rule(true, size: "m"), "widget:b/four": self.rule(true, size: "l"), "widget:b/three": self.rule(true, size: "l")]
        let tiles = Dictionary(uniqueKeysWithValues: RelevanceCompose.apps(layout, verdicts: verdicts).tiles.map { ($0.key, $0.size) })
        XCTAssertEqual(tiles["widget:a/one"], "m") // the verdict's, declared
        XCTAssertEqual(tiles["widget:b/four"], "s") // "l" is not declared: the layout's
        XCTAssertEqual(tiles["widget:b/three"], "s") // the person's beats the verdict's
    }

    func testTheBrowserNeverMoves() {
        let result = RelevanceCompose.apps(self.layout, verdicts: ["browser": self.rule(false), "widget:c/five": self.rule(true, 99)])
        XCTAssertEqual(self.keys(result).first, "browser")
    }

    func testRankedForMenusAndPeeks() {
        let verdicts = ["b": self.rule(true, 80), "c": self.rule(false, 99), "d": self.rule(true, 52)]
        XCTAssertEqual(RelevanceCompose.ranked(["a", "b", "c", "d"], verdicts: verdicts), ["b", "a", "d"])
    }

    /// A pin survives a bot's new layout revision (owner decision 1): the stored order changes, the pin does not, and a
    /// pinned tile stays shown where the new layout puts it even when its rules hide it.
    func testPinSurvivesANewLayoutRevision() {
        var person = RelevancePersonState()
        person.pin("widget:b/four")
        let verdicts = ["widget:b/four": person.apply(self.rule(false, reason: "Stocked"), key: "widget:b/four", now: 0)]
        let revised = [self.layout[0], self.layout[5], self.layout[1], self.layout[2]].map { tile -> Tile in
            var t = tile
            t.pinned = person.isPinned(t.key)
            return t
        }
        let result = RelevanceCompose.apps(revised, verdicts: verdicts)
        XCTAssertEqual(self.keys(result), ["browser", "widget:b/four", "widget:a/one", "widget:a/two"])
        XCTAssertTrue(result.hidden.isEmpty)
    }

    // MARK: - The Hub (§2.6)

    private typealias Hub = RelevanceCompose.HubTile

    func testHubPinsFirstAndTheBudget() {
        let items = [
            Hub(id: "x", bot: "b1", slug: "x", sizes: ["s", "m"], size: "m"),
            Hub(id: "p", bot: "b2", slug: "p", sizes: ["s"], size: "s", pinned: true),
            Hub(id: "y", bot: "b1", slug: "y", sizes: ["s", "m"], size: "m"),
            Hub(id: "z", bot: "b3", slug: "z", sizes: ["m"], size: "m"),
            Hub(id: "gone", bot: "b3", slug: "gone", sizes: ["s"], size: "s", removed: true),
        ]
        let verdicts = ["x": self.rule(true, 60), "y": self.rule(true, 80), "z": self.rule(true, 55), "p": self.rule(false)]
        let result = RelevanceCompose.hub(items, verdicts: verdicts, options: .init(capacity: 6))
        // Pin first (shown although its rules hide it); y (80) m, x (60) m; z (m only) does not fit in the last unit.
        XCTAssertEqual(result.tiles.map(\.id), ["p", "y", "x"])
        XCTAssertEqual(result.tiles.map(\.size), ["s", "m", "m"])
        XCTAssertEqual(result.tiles.first?.section, .pinned)
        XCTAssertEqual(result.more.map(\.id), ["z"])
        XCTAssertEqual(result.units, 5)
        XCTAssertFalse(result.hidden.contains { $0.key == "gone" })
    }

    func testHubTileTriesItsSmallerSizesBeforeMore() {
        let items = [
            Hub(id: "a", bot: "b", slug: "a", sizes: ["m"], size: "m"),
            Hub(id: "b", bot: "b", slug: "b", sizes: ["s", "m", "l"], size: "l"),
        ]
        let result = RelevanceCompose.hub(items, verdicts: ["a": self.rule(true, 90)], options: .init(capacity: 4))
        XCTAssertEqual(result.tiles.map(\.size), ["m", "m"])
        let tight = RelevanceCompose.hub(items, verdicts: ["a": self.rule(true, 90)], options: .init(capacity: 3))
        XCTAssertEqual(tight.tiles.map(\.size), ["m", "s"])
        // The person's size is not shrunk: it waits under More.
        var pinnedSize = items
        pinnedSize[1].personSize = "l"
        XCTAssertEqual(RelevanceCompose.hub(pinnedSize, verdicts: ["a": self.rule(true, 90)], options: .init(capacity: 3)).more.map(\.id), ["b"])
    }

    func testPinsAreNeverSqueezedOut() {
        let items = (0 ..< 4).map { Hub(id: "p\($0)", bot: "b", slug: "p\($0)", sizes: ["m"], size: "m", pinned: true) } + [Hub(id: "c", bot: "b", slug: "c", sizes: ["s"], size: "s")]
        let result = RelevanceCompose.hub(items, verdicts: [:], options: .init(capacity: 6))
        XCTAssertEqual(result.tiles.map(\.id), ["p0", "p1", "p2", "p3"])
        XCTAssertEqual(result.units, 8)
        XCTAssertEqual(result.more.map(\.id), ["c"])
    }

    func testStickinessKeepsNearEqualWidgetsInPlace() {
        let items = [Hub(id: "a", bot: "b", slug: "a", sizes: ["s"], size: "s"), Hub(id: "b", bot: "b", slug: "b", sizes: ["s"], size: "s")]
        let verdicts = ["a": self.rule(true, 61), "b": self.rule(true, 66)]
        XCTAssertEqual(RelevanceCompose.hub(items, verdicts: verdicts).tiles.map(\.id), ["b", "a"])
        // "a" was shown last time (first), "b" climbed a band: +10 keeps "a" first.
        XCTAssertEqual(RelevanceCompose.hub(items, verdicts: verdicts, options: .init(previous: ["a"])).tiles.map(\.id), ["a", "b"])
        // A real jump still wins.
        let jump = ["a": self.rule(true, 61), "b": self.rule(true, 97)]
        XCTAssertEqual(RelevanceCompose.hub(items, verdicts: jump, options: .init(previous: ["a"])).tiles.map(\.id), ["b", "a"])
    }

    func testPositionBreaksTiesAndManualOrderAfter() {
        let items = [
            Hub(id: "a", bot: "b", slug: "a", sizes: ["s"], size: "s"),
            Hub(id: "b", bot: "b", slug: "b", sizes: ["s"], size: "s", position: .bottom),
            Hub(id: "c", bot: "b", slug: "c", sizes: ["s"], size: "s", position: .top),
        ]
        XCTAssertEqual(RelevanceCompose.hub(items, verdicts: [:]).tiles.map(\.id), ["c", "a", "b"])
    }

    /// Off is ranking off, not rules off (SPEC §4, "Smart Hub off"): the person's order and sizes; a hide still hides.
    func testSmartHubOffIsThePersonsOrderAndAHideStillHides() {
        let items = [Hub(id: "a", bot: "b", slug: "a", sizes: ["s", "m"], size: "m", personSize: "s"), Hub(id: "b", bot: "b", slug: "b", sizes: ["s"], size: "s"), Hub(id: "c", bot: "b", slug: "c", sizes: ["s", "m"], size: "s")]
        let result = RelevanceCompose.hub(items, verdicts: ["a": self.rule(false), "b": self.rule(true, 10), "c": self.rule(true, 90)], options: .init(smart: false))
        XCTAssertEqual(result.tiles.map(\.id), ["b", "c"])
        XCTAssertEqual(result.tiles.map(\.size), ["s", "s"])
        XCTAssertEqual(result.hidden.map(\.key), ["a"])
    }

    func testHintLabelAndBots() {
        let items = [
            Hub(id: "a", bot: "one", slug: "a", sizes: ["s"], size: "s"),
            Hub(id: "b", bot: "two", slug: "b", sizes: ["s"], size: "s"),
            Hub(id: "c", bot: "one", slug: "c", sizes: ["s"], size: "s"),
            Hub(id: "d", bot: "three", slug: "d", sizes: ["s"], size: "s"),
        ]
        let quiet = RelevanceCompose.hub(items, verdicts: [:])
        XCTAssertNil(quiet.hintLabel)
        XCTAssertEqual(quiet.hintBots, ["one", "two"])
        let urgent = RelevanceCompose.hub(items, verdicts: ["d": self.rule(true, 95, reason: "The order is waiting for your OK"), "b": self.rule(true, 91, reason: "less")])
        XCTAssertEqual(urgent.hintLabel, "The order is waiting for your OK")
        XCTAssertEqual(urgent.tiles.first?.id, "d")
    }

    // MARK: - Scenario 26: the bot composes the Hub with scenes

    func testScenesArrangeOneBotsWidgets() {
        let items = [
            Hub(id: "v.weather", bot: "v", slug: "weather", sizes: ["s", "m"], size: "s"),
            Hub(id: "v.commute", bot: "v", slug: "commute", sizes: ["s", "m"], size: "s"),
            Hub(id: "v.coffee", bot: "v", slug: "coffee", sizes: ["s"], size: "s"),
            Hub(id: "v.tasks", bot: "v", slug: "tasks", sizes: ["s", "m"], size: "m"),
            Hub(id: "v.order", bot: "v", slug: "order", sizes: ["s"], size: "s"),
            Hub(id: "v.notes", bot: "v", slug: "notes", sizes: ["s"], size: "s", pinned: true),
            Hub(id: "o.water", bot: "o", slug: "water", sizes: ["s"], size: "s"),
        ]
        let morning = RelevanceActiveScene(id: "morning", name: "Morning", priority: 72, slots: [
            .init(widget: "weather", size: "m"), .init(widget: "commute", size: "m"), .init(widget: "coffee", size: "s"),
        ], until: 99)
        let verdicts = [
            "v.coffee": V(show: false, by: .rule, rule: "stocked", reason: "Stocked"), // its own hide wins in the scene
            "v.order": self.rule(true, 95, reason: "The order needs you"), // 90 or more breaks through
            "o.water": self.rule(true, 74), // another bot interleaves by priority
        ]
        let result = RelevanceCompose.hub(items, verdicts: verdicts, options: .init(capacity: 10, scenes: ["v": morning]))
        // The scene's slots keep their order at the scene's priority (72); water (74) shares the 70 band and comes after
        // them in the person's order.
        XCTAssertEqual(result.tiles.map(\.id), ["v.notes", "v.order", "v.weather", "v.commute", "o.water"])
        XCTAssertEqual(result.tiles.map(\.size), ["s", "s", "m", "m", "s"])
        XCTAssertEqual(result.tiles[2].priority, 72)
        let hidden = Dictionary(uniqueKeysWithValues: result.hidden.map { ($0.key, $0) })
        XCTAssertEqual(hidden["v.tasks"]?.reason, "Not part of Morning")
        XCTAssertEqual(hidden["v.tasks"]?.by, .scene)
        XCTAssertEqual(hidden["v.tasks"]?.until, 99)
        XCTAssertEqual(hidden["v.coffee"]?.by, .rule)
        // No active scene: the bot's widgets compete as they are.
        XCTAssertEqual(RelevanceCompose.hub(items, verdicts: verdicts, options: .init(capacity: 10)).tiles.count, 6)
    }

    // MARK: - Scenario 25: one weekday in the Hub (catalog.json `hub_day`)

    /// Each widget's verdict at `t`, from its catalog scenario's inputs (or its own events) and its compiled spec.
    private func hubDayVerdicts(at t: Double, widgets: [RelexValue], catalog: [String: RelexValue], specs: [String: RelexValue]) -> [String: V] {
        var out: [String: V] = [:]
        for widget in widgets {
            guard let id = widget["id"].string, let specId = widget["spec_of"].string, case let .success(spec)? = specs[specId].map(RelevanceSpec.decode) else { continue }
            var base = RelexValue.map(["tzOffsetMin": .number(180)])
            var runEvents: [RelexValue] = []
            var runData: [RelexValue] = []
            if let scenario = widget["scenario"].string, let entry = catalog[scenario] {
                base = entry["base"]
                if case let .list(items) = entry["run"]["events"] {
                    runEvents = items
                }
                if case let .list(items) = entry["run"]["data"] {
                    runData = items
                }
            } else if case let .list(items) = widget["events"] {
                runEvents = items
            }
            guard case var .map(ctx) = base else { continue }
            var data: [String: RelexValue] = [:]
            if case let .map(m) = base["data"] {
                data = m
            }
            var updated: [String: RelexValue] = [:]
            if case let .map(m) = base["dataUpdated"] {
                updated = m
            }
            for change in runData where (change["t"].number ?? .infinity) <= t {
                if let key = change["key"].string {
                    data[key] = change["value"]
                    updated[key] = change["t"]
                }
            }
            var events: [RelexValue] = []
            if case let .list(items) = base["events"] {
                events = items
            }
            events += runEvents.filter { ($0["t"].number ?? .infinity) <= t }
            ctx["now"] = .number(t)
            ctx["surface"] = .string("hub")
            ctx["data"] = .map(data)
            ctx["dataUpdated"] = .map(updated)
            ctx["events"] = .list(events)
            let outcome = RelexEvaluator.evaluate(spec.program, RelexInputs(context: .map(ctx)))
            out[id] = RelevancePersonState.apply(.init(snoozedUntil: outcome.snoozeUntil), to: V(outcome: outcome), now: t)
        }
        return out
    }

    /// `["id", "size"]` → "id:size".
    private static func pairText(_ pair: RelexValue) -> String {
        guard case let .list(parts) = pair, parts.count == 2 else { return "?" }
        return "\(parts[0].string ?? ""):\(parts[1].string ?? "")"
    }

    /// vectors/compose-hub.json: back-fill and the shared Hub cases (Android reads the same file).
    func testComposeHubVectors() throws {
        let root = try RelevanceFixtures.load("vectors/compose-hub.json")
        guard case let .list(cases) = root["cases"], !cases.isEmpty else {
            return XCTFail("compose-hub.json has no cases")
        }
        for c in cases {
            let name = c["name"].string ?? "?"
            guard case let .list(rawItems) = c["items"] else {
                XCTFail("\(name): no items")
                continue
            }
            let items = rawItems.compactMap { w -> Hub? in
                guard let id = w["id"].string, let bot = w["bot"].string, case let .list(sizes) = w["sizes"], let size = w["size"].string else { return nil }
                return Hub(id: id, bot: bot, slug: id, sizes: sizes.compactMap(\.string), size: size, pinned: w["pinned"].isTrue, fresh: w["fresh"].isTrue)
            }
            var verdicts: [String: V] = [:]
            if case let .map(map) = c["verdicts"] {
                for (id, v) in map {
                    verdicts[id] = V(show: v["show"].isTrue, by: v["by"].string.flatMap(V.By.init(rawValue:)) ?? .rule, rule: "r", priority: Int(v["priority"].number ?? 50), size: v["size"].string, reason: v["reason"].string)
                }
            }
            let result = RelevanceCompose.hub(items, verdicts: verdicts, options: .init(capacity: Int(c["capacity"].number ?? 6), smart: c["smart"] != .bool(false)))
            let expect = c["expect"]
            var tiles: [String] = []
            if case let .list(list) = expect["tiles"] {
                tiles = list.map { pair in RelevanceComposeTests.pairText(pair) }
            }
            var more: [String] = []
            if case let .list(list) = expect["more"] {
                more = list.compactMap(\.string)
            }
            XCTAssertEqual(result.tiles.map { "\($0.id):\($0.size)" }, tiles, name)
            XCTAssertEqual(result.units, Int(expect["units"].number ?? -1), name)
            XCTAssertEqual(result.more.map(\.id), more, name)
            if case let .list(list) = expect["hidden"] {
                XCTAssertEqual(result.hidden.map(\.key), list.compactMap(\.string), name + " (hidden)")
            }
            if case let .list(list) = c["before_backfill"] {
                // Without back-fill the order is the plain priority order.
                let raw = RelevanceCompose.hub(items, verdicts: verdicts, options: .init(capacity: Int(c["capacity"].number ?? 6), smart: true, backfill: false))
                XCTAssertEqual(raw.tiles.map { "\($0.id):\($0.size)" }, list.map { pair in RelevanceComposeTests.pairText(pair) }, name + " (before back-fill)")
            }
        }
    }

    func testScenario25HubDay() throws {
        let catalogRoot = try RelevanceFixtures.load("catalog.json")
        let specsRoot = try RelevanceFixtures.load("vectors/scenarios.json")
        guard case let .list(scenarioList) = catalogRoot["scenarios"], case let .map(specs) = specsRoot["specs"] else {
            return XCTFail("catalog or specs missing")
        }
        var catalog: [String: RelexValue] = [:]
        for scenario in scenarioList {
            if let id = scenario["id"].string {
                catalog[id] = scenario
            }
        }
        let day = catalogRoot["hub_day"]
        guard case let .list(widgets) = day["widgets"], let from = day["from"].number, let to = day["to"].number else {
            return XCTFail("hub_day missing")
        }
        let items = widgets.compactMap { w -> Hub? in
            guard let id = w["id"].string, let bot = w["bot"].string, case let .list(sizes) = w["sizes"], let size = w["size"].string else { return nil }
            return Hub(id: id, bot: bot, slug: id, sizes: sizes.compactMap(\.string), size: size, pinned: w["pinned"].isTrue, fresh: w["fresh"].isTrue)
        }
        let capacity = Int(day["capacity"].number ?? 6)
        func local(_ hhmm: String) -> Double {
            let parts = hhmm.split(separator: ":").compactMap { Double($0) }
            // `from` is 06:00 local (UTC+3) on the day.
            return from + ((parts[0] - 6) * 60 + parts[1]) * 60_000
        }
        var previous: [String] = []
        var timeline: [(t: Double, result: RelevanceCompose.HubResult)] = []
        var lastLine = ""
        var t = from
        while t <= to {
            let result = RelevanceCompose.hub(items, verdicts: self.hubDayVerdicts(at: t, widgets: widgets, catalog: catalog, specs: specs), options: .init(capacity: capacity, previous: previous))
            let line = result.tiles.map { "\($0.id):\($0.size)" }.joined(separator: " ") + " | more " + result.more.map(\.id).joined(separator: ",")
            if line != lastLine {
                timeline.append((t, result))
                lastLine = line
            }
            previous = result.tiles.map(\.id)
            t += 5 * 60_000
        }
        func at(_ hhmm: String) -> RelevanceCompose.HubResult {
            let instant = local(hhmm)
            return timeline.last { $0.t <= instant }!.result
        }
        for entry in timeline {
            let minutes = Int((entry.t - from) / 60_000) + 6 * 60
            print(String(format: "hub day %02d:%02d", minutes / 60, minutes % 60), "[\(entry.result.units)/\(capacity)]", entry.result.tiles.map { "\($0.id):\($0.size)(\($0.priority))" }.joined(separator: " "), entry.result.more.isEmpty ? "" : "+more: " + entry.result.more.map(\.id).joined(separator: ","))
        }
        // The pin is always first.
        XCTAssertTrue(timeline.allSatisfy { $0.result.tiles.first?.id == "notes" })
        // 07:00: the commute enters at medium.
        XCTAssertNil(at("06:55").tiles.first { $0.id == "commute" })
        XCTAssertEqual(at("07:00").tiles.first { $0.id == "commute" }?.size, "m")
        // 10:55: the meeting grows to medium and takes the top row after the pin's, whose hole the pills fill
        // (back-fill).
        XCTAssertEqual(at("10:55").tiles.map(\.id).prefix(3), ["notes", "pills", "meeting"])
        XCTAssertEqual(at("10:55").tiles[2].size, "m")
        // 11:00: rain makes the weather medium; the water tile no longer fits and waits behind "1 more"
        // (vectors/compose-hub.json holds this case).
        XCTAssertEqual(at("11:00").tiles.map { "\($0.id):\($0.size)" }, ["notes:s", "pills:s", "meeting:m", "weather:m"])
        XCTAssertEqual(at("11:00").tiles.first { $0.id == "weather" }?.size, "m")
        XCTAssertEqual(at("11:00").more.map(\.id), ["water"])
        XCTAssertLessThanOrEqual(at("11:00").units, capacity)
        // 13:40: the research task needs the person and jumps above everything but the pin (and the pills beside
        // it, back-filled into the pin's row).
        XCTAssertEqual(at("13:40").tiles[2].id, "research")
        XCTAssertEqual(at("13:40").tiles[2].priority, 97)
        // 21:00: three small tiles, a panel one and a half rows tall.
        XCTAssertEqual(at("21:00").tiles.count, 3)
        XCTAssertTrue(at("21:00").tiles.allSatisfy { $0.size == "s" })
        XCTAssertEqual(at("21:00").units, 3)
    }
}
