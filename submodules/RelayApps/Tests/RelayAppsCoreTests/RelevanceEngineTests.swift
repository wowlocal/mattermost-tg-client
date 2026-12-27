import XCTest
@testable import RelayAppsCore

private final class ManualScheduler: RelevanceScheduler {
    var at: Date?
    var fire: (() -> Void)?
    var schedules = 0

    func schedule(at date: Date, _ fire: @escaping () -> Void) {
        self.at = date
        self.fire = fire
        self.schedules += 1
    }

    func cancel() {
        self.at = nil
        self.fire = nil
    }
}

/// The engine (design §4): inputs, cache, the single timer, dependency order, groups, scenes, fail open.
final class RelevanceEngineTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RelayAppsStrings.language = .en
    }

    /// Sat 2026-12-05 09:00 at UTC+3 (the vectors' zone).
    private let start = 1_796_450_400_000.0
    private var clock = 1_796_450_400_000.0
    private let moscow = TimeZone(identifier: "Europe/Moscow")!
    private let scheduler = ManualScheduler()

    private func engine(directory: URL? = nil, zone: TimeZone? = nil) -> RelevanceEngine {
        let tz = zone ?? self.moscow
        return RelevanceEngine(device: RelevanceDevice(id: "phone-1", form: "phone"), directory: directory, clock: { [unowned self] in Date(timeIntervalSince1970: self.clock / 1000) }, timeZone: { tz }, scheduler: self.scheduler)
    }

    private func spec(_ scenario: String) throws -> RelexValue {
        return try RelevanceFixtures.load("vectors/scenarios.json")["specs"][scenario]
    }

    /// A lock as SPEC §7 writes it: each entry `{hash, spec}`.
    private func lock(_ widgets: [String: RelexValue], icon: RelexValue? = nil) -> Result<RelevanceLock, RelevanceSpec.Failure> {
        var map: [String: RelexValue] = ["v": .number(1), "ir": .number(1), "compiler": .string("relex-py/1.0.0"), "widgets": .map(widgets.mapValues { .map(["hash": .string(RelevanceSpec.hash(of: $0)), "spec": $0]) })]
        if let icon {
            map["icon"] = icon
        }
        return RelevanceLock.decode(.map(map))
    }

    private func rules(_ rules: [RelexValue], otherwise: RelexValue = .map(["do": .string("show")]), group: RelexValue = .null) -> RelexValue {
        return .map(["v": .number(1), "rules": .list(rules), "otherwise": otherwise, "group": group])
    }

    private func rule(_ id: String, _ when: RelexValue, hide: Bool = false, priority: RelexValue = .null, reason: String? = nil) -> RelexValue {
        var map: [String: RelexValue] = ["id": .string(id), "when": when, "do": .string(hide ? "hide" : "show"), "priority": priority]
        if let reason {
            map["reason"] = .list([.string(reason)])
        }
        return .map(map)
    }

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("relevance-engine-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: -

    func testCoffeeThroughTheEngine() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "coffee", widget: "buy")
        engine.setApp(RelevanceApp(id: "coffee", bot: "barista", widgets: [.init(id: "buy", name: "Buy beans")], lock: self.lock(["buy": try self.spec("coffee-restock")]), lockVersion: "v1"))
        XCTAssertEqual(engine.verdict(target, surface: .apps).rule, "otherwise")
        XCTAssertEqual(engine.verdict(target, surface: .apps).reason, "No purchase on record yet")
        var moved: [Set<RelevanceTarget>] = []
        engine.onChange = { moved.append($0) }
        // The task starts on this device: the tile says "Ordering…" at once (§4.1).
        let store = engine.store(app: "coffee")
        try store.append(type: "buy-beans.started", props: .map(["title": .string("Beans")]), at: self.clock)
        XCTAssertEqual(engine.verdict(target, surface: .apps).rule, "ordering")
        XCTAssertEqual(engine.verdict(target, surface: .apps).priority, 80)
        XCTAssertTrue(moved.last?.contains(target) == true)
        // Done with a delivery in three days: hidden in Apps ("Ordered…"), shown small in the Hub.
        let delivery = self.clock + 3 * Relex.dayMs
        self.clock += 120_000
        try store.append(type: "buy-beans.done", props: .map(["grams": .number(1000), "delivery_at": .number(delivery)]), at: self.clock)
        engine.setAppData(app: "coffee", data: .map(["order": .map(["id": .string("A1"), "delivery_at": .number(delivery)])]), updated: ["order": self.clock], etag: "e2")
        let apps = engine.verdict(target, surface: .apps)
        XCTAssertFalse(apps.show)
        XCTAssertEqual(apps.rule, "ordered")
        // `now < delivery` flips at the first whole millisecond after the crossing.
        XCTAssertEqual(apps.until, delivery + 1)
        let hub = engine.verdict(target, surface: .hub)
        XCTAssertTrue(hub.show)
        XCTAssertEqual(hub.rule, "in_transit")
        XCTAssertEqual(hub.size, "s")
    }

    func testOneTimerFlooredAndForegroundOnly() throws {
        let engine = self.engine()
        // Shown from 07:00 to 09:30 on weekdays; it is Saturday 09:00.
        engine.setApp(RelevanceApp(id: "commute", bot: "v", widgets: [.init(id: "w", name: "Commute")], lock: self.lock(["w": try self.spec("commute")])))
        XCTAssertNil(self.scheduler.at, "no timer in the background")
        engine.foreground = true
        let until = engine.verdict(.widget(app: "commute", widget: "w"), surface: .apps).until!
        XCTAssertEqual(self.scheduler.at, Date(timeIntervalSince1970: until / 1000))
        // A second app with an earlier horizon moves the one timer.
        engine.setApp(RelevanceApp(id: "soon", bot: "v", widgets: [.init(id: "w", name: "Soon")], lock: self.lock(["w": self.rules([self.rule("r", .list([.string("<"), .list([.string("var"), .string("now")]), .number(self.clock + 10_000)]))])])))
        // Before any fire, the earliest horizon itself.
        XCTAssertEqual(self.scheduler.at, Date(timeIntervalSince1970: (self.clock + 10_001) / 1000))
        // It fires: the verdict that moved is published, and the timer moves on.
        var moved = Set<RelevanceTarget>()
        engine.onChange = { moved.formUnion($0) }
        self.clock += 10_001
        let fired = self.clock
        self.scheduler.fire?()
        XCTAssertEqual(moved, [.widget(app: "soon", widget: "w")])
        XCTAssertEqual(self.scheduler.at, Date(timeIntervalSince1970: until / 1000))
        // Another horizon 40 s after the fire waits until a minute after it (§4.4), and a refresh meanwhile (another
        // bot's inputs, 30 s after the fire) does not push it to a minute after that refresh.
        engine.setApp(RelevanceApp(id: "again", bot: "x", widgets: [.init(id: "w", name: "W")], lock: self.lock(["w": self.rules([self.rule("r", .list([.string("<"), .list([.string("var"), .string("now")]), .number(fired + 40_000)]))])])))
        XCTAssertEqual(self.scheduler.at, Date(timeIntervalSince1970: (fired + 60_000) / 1000))
        self.clock += 30_000
        try engine.store(app: "commute").setState("k", .number(1), at: self.clock)
        XCTAssertEqual(self.scheduler.at, Date(timeIntervalSince1970: (fired + 60_000) / 1000))
        engine.foreground = false
        XCTAssertNil(self.scheduler.at)
    }

    func testTheCacheHoldsUntilAnInputOrTheHorizon() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "a", widget: "w")
        // Hidden for 90 minutes after a glass.
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "Water")], lock: self.lock(["w": try self.spec("water-cooldown")])))
        try engine.store(app: "a").append(type: "drank", at: self.clock - 60_000)
        let first = engine.verdict(target, surface: .apps)
        XCTAssertEqual(first.rule, "just_drank")
        XCTAssertEqual(first.until, self.clock - 60_000 + 90 * 60_000 + 1)
        self.clock = first.until! - 1
        XCTAssertEqual(engine.verdict(target, surface: .apps), first)
        self.clock = first.until!
        XCTAssertEqual(engine.verdict(target, surface: .apps).rule, "thirsty")
    }

    /// A clock that goes back (a manual change, the debug remote's set-now) never reads a verdict computed later.
    func testTheCacheFollowsAClockThatGoesBack() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "a", widget: "w")
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "W")], lock: self.lock(["w": self.rules([self.rule("later", .list([.string(">"), .list([.string("var"), .string("now")]), .number(self.clock + 3_600_000)]), hide: true, reason: "later")])])))
        XCTAssertTrue(engine.verdict(target, surface: .apps).show)
        self.clock += 2 * 3_600_000
        XCTAssertFalse(engine.verdict(target, surface: .apps).show)
        self.clock -= 2 * 3_600_000
        XCTAssertTrue(engine.verdict(target, surface: .apps).show)
    }

    /// A far horizon (a tiny rate, a far date) is reported at most ten years ahead.
    func testUntilIsClampedToTenYears() throws {
        let engine = self.engine()
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "W")], lock: self.lock(["w": self.rules([self.rule("far", .list([.string("<"), .list([.string("var"), .string("now")]), .number(1e300)]))])])))
        let v = engine.verdict(.widget(app: "a", widget: "w"), surface: .apps)
        XCTAssertEqual(v.until, self.clock + RelevanceEngine.maxHorizonMs)
        XCTAssertNoThrow(try JSONEncoder().encode(engine.report()))
    }

    func testFailOpen() throws {
        let engine = self.engine()
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "x", name: "X"), .init(id: "y", name: "Y")], lock: RelevanceLock.decode(json: Data("{\"v\": 2}".utf8))))
        for widget in ["x", "y"] {
            let v = engine.verdict(.widget(app: "a", widget: widget), surface: .apps)
            XCTAssertTrue(v.show)
            XCTAssertEqual(v.by, .error)
            XCTAssertNotNil(v.error)
        }
        // One bad spec in a good lock fails alone; a widget without a spec is "none".
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "x", name: "X"), .init(id: "y", name: "Y"), .init(id: "z", name: "Z")], lock: self.lock(["x": .map(["v": .number(1), "rules": .string("x")]), "y": self.rules([self.rule("h", .bool(true), hide: true, reason: "no")])])))
        XCTAssertEqual(engine.verdict(.widget(app: "a", widget: "x"), surface: .apps).by, .error)
        XCTAssertFalse(engine.verdict(.widget(app: "a", widget: "y"), surface: .apps).show)
        XCTAssertEqual(engine.verdict(.widget(app: "a", widget: "z"), surface: .apps).by, .none)
        // The person still applies to a spec that fails open.
        engine.person.hide(.widget(app: "a", widget: "x"))
        XCTAssertEqual(engine.verdict(.widget(app: "a", widget: "x"), surface: .apps).by, .person)
    }

    func testGroupsShowOneAtATime() throws {
        let engine = self.engine()
        func step(_ order: Int) -> RelexValue {
            return self.rules([], otherwise: .map(["do": .string("show"), "priority": .number(Double(80 - order))]), group: .map(["id": .string("setup"), "pick": .string("first"), "max": .number(1), "order": .number(Double(order))]))
        }
        engine.setApp(RelevanceApp(id: "setup", bot: "b", widgets: [.init(id: "s3", name: "Connect the bank"), .init(id: "s1", name: "Create the account"), .init(id: "s2", name: "Connect the calendar")], lock: self.lock(["s1": step(1), "s2": step(2), "s3": step(3)])))
        func v(_ id: String) -> RelevanceVerdict {
            return engine.verdict(.widget(app: "setup", widget: id), surface: .apps)
        }
        XCTAssertTrue(v("s1").show)
        XCTAssertFalse(v("s2").show)
        XCTAssertEqual(v("s2").by, .group)
        XCTAssertEqual(v("s2").reason, "After: Create the account")
        // A pinned member always stays and takes the group's room.
        engine.person.pin(.widget(app: "setup", widget: "s3"))
        XCTAssertTrue(v("s3").show)
        XCTAssertFalse(v("s1").show)
        XCTAssertEqual(v("s1").reason, "After: Connect the bank")
    }

    func testVisibleReadsWidgetsInDependencyOrder() throws {
        let engine = self.engine()
        // "running" is declared first and hides while "start" is visible; "start" hides on state.workout.active.
        let running = self.rules([self.rule("idle", .list([.string("visible"), .string("start")]), hide: true, reason: "Not running")])
        let start = self.rules([self.rule("busy", .list([.string("=="), .list([.string("get"), .list([.string("get"), .list([.string("var"), .string("state")]), .string("workout")]), .string("active")]), .bool(true)]), hide: true, reason: "Running")])
        engine.setApp(RelevanceApp(id: "gym", bot: "b", widgets: [.init(id: "running", name: "Running"), .init(id: "start", name: "Start")], lock: self.lock(["running": running, "start": start])))
        XCTAssertTrue(engine.verdict(.widget(app: "gym", widget: "start"), surface: .apps).show)
        XCTAssertFalse(engine.verdict(.widget(app: "gym", widget: "running"), surface: .apps).show)
        try engine.store(app: "gym").setState("workout", .map(["active": .bool(true)]), at: self.clock)
        XCTAssertFalse(engine.verdict(.widget(app: "gym", widget: "start"), surface: .apps).show)
        XCTAssertTrue(engine.verdict(.widget(app: "gym", widget: "running"), surface: .apps).show)
    }

    func testScenesAndHubWidgets() throws {
        let engine = self.engine()
        engine.setHubWidgets([
            RelevanceHubWidget(id: "v.weather", bot: "v", slug: "weather", relevanceJSON: nil, data: .map(["rain_3h": .number(0.7)])),
            RelevanceHubWidget(id: "v.flight", bot: "v", slug: "flight", relevanceJSON: "{\"v\":1,\"rules\":[{\"id\":\"no\",\"when\":true,\"do\":\"hide\",\"reason\":[\"No flight\"]}]}"),
        ])
        // "morning" while daypart is morning and it rains (the scene's data is each widget's data by slug).
        let when: RelexValue = .list([.string("&&"), .list([.string("=="), .list([.string("var"), .string("daypart")]), .string("morning")]), .list([.string(">"), .list([.string("get"), .list([.string("get"), .list([.string("var"), .string("data")]), .string("weather")]), .string("rain_3h")]), .number(0.5)])])
        engine.setHubScenes(bot: "v", scenes: .map(["v": .number(1), "scenes": .list([.map(["id": .string("morning"), "name": .string("Morning"), "when": when, "priority": .number(72), "slots": .list([.map(["widget": .string("weather"), "size": .string("m")])])])])]))
        let scene = engine.activeScenes()["v"]
        XCTAssertEqual(scene?.id, "morning")
        XCTAssertEqual(scene?.priority, 72)
        // Until noon local (the daypart's edge): 09:00 + 3 h.
        XCTAssertEqual(scene?.until, self.clock + 3 * 3_600_000)
        let verdicts = engine.hubVerdicts(for: ["v.weather", "v.flight"])
        XCTAssertEqual(verdicts["v.weather"]?.by, RelevanceVerdict.By.none)
        XCTAssertEqual(verdicts["v.flight"]?.show, false)
        let items = [RelevanceCompose.HubTile(id: "v.weather", bot: "v", slug: "weather", sizes: ["s", "m"], size: "s"), RelevanceCompose.HubTile(id: "v.flight", bot: "v", slug: "flight", sizes: ["s"], size: "s")]
        let result = RelevanceCompose.hub(items, verdicts: verdicts, options: .init(scenes: engine.activeScenes()))
        XCTAssertEqual(result.tiles.map(\.size), ["m"])
        XCTAssertEqual(result.hidden.map(\.reason), ["No flight"])
    }

    func testHubProvider() {
        let engine = self.engine()
        let provider = RelevanceHubProvider(engine: engine)
        let now = Date(timeIntervalSince1970: self.clock / 1000)
        // No spec: visible at 50 (SPEC §4).
        let plain = provider.answer(id: "b.x", bot: "b", relevance: nil, now: now)
        XCTAssertTrue(plain.visible)
        XCTAssertEqual(plain.score, 50)
        // A spec the engine was not given is evaluated from the record's text.
        let spec = "{\"v\":1,\"rules\":[{\"id\":\"hot\",\"when\":[\"<\",[\"var\",\"now\"],\(Int64(self.clock + 600_000))],\"priority\":93,\"reason\":[\"Boarding\"]}]}"
        let answer = provider.answer(id: "b.y", bot: "b", relevance: spec, now: now)
        XCTAssertTrue(answer.visible)
        XCTAssertEqual(answer.score, 90)
        XCTAssertEqual(answer.reason, "Boarding")
        XCTAssertEqual(answer.recheckAt, Date(timeIntervalSince1970: (self.clock + 600_001) / 1000))
        // An opaque 0.13.0 hint is no spec; a compiled one is read.
        XCTAssertEqual(provider.answer(id: "b.h", bot: "b", relevance: "{\"score\": 80}", now: now).score, 50)
        XCTAssertEqual(provider.answer(id: "b.h", bot: "b", relevance: "{\"score\": 80}", now: now).verdict.by, RelevanceVerdict.By.none)
        // Garbage fails open.
        XCTAssertTrue(provider.answer(id: "b.z", bot: "b", relevance: "{oops", now: now).visible)
        XCTAssertEqual(provider.answer(id: "b.z", bot: "b", relevance: "{oops", now: now).verdict.by, .error)
        // A snoozed Hub widget is hidden.
        engine.person.snooze(.hub(id: "b.x"), until: now.addingTimeInterval(3600), now: now)
        XCTAssertFalse(provider.answer(id: "b.x", bot: "b", relevance: nil, now: now).visible)
    }

    func testDaylightSavingCapsCalendarHorizons() throws {
        // Berlin, 2027-03-28 00:30 local: the clock jumps at 02:00 (01:00 UTC).
        self.clock = 1_806_191_400_000
        let engine = self.engine(zone: TimeZone(identifier: "Europe/Berlin")!)
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "W")], lock: self.lock(["w": self.rules([self.rule("late", .list([.string("time_between"), .string("02:30"), .string("03:30")]))])])))
        // Computed with today's offset the window opens at 02:30 +01:00; the offset changes first, at 01:00 UTC.
        XCTAssertEqual(engine.verdict(.widget(app: "a", widget: "w"), surface: .apps).until, 1_806_195_600_000)
    }

    func testPageSnoozeAndEndSnooze() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "meds", widget: "refill")
        engine.setApp(RelevanceApp(id: "meds", bot: "b", widgets: [.init(id: "refill", name: "Refill")], lock: self.lock(["refill": self.rules([])])))
        // relay.widget.snooze from the page: an event in the log.
        try engine.store(app: "meds").append(type: "snooze", widget: "refill", props: .map(["until": .number(self.clock + 3_600_000)]), at: self.clock)
        XCTAssertEqual(engine.verdict(target, surface: .apps).by, .snooze)
        XCTAssertEqual(engine.verdict(target, surface: .apps).until, self.clock + 3_600_000)
        engine.endSnooze(target)
        XCTAssertTrue(engine.verdict(target, surface: .apps).show)
        // The tile's ✕: a dismiss event that dismissed() reads.
        engine.dismiss(app: "meds", widget: "refill")
        XCTAssertEqual(engine.store(app: "meds").log.events.last?.type, "dismiss")
    }

    func testMirrorAndReport() throws {
        let directory = self.tempDirectory()
        let engine = self.engine(directory: directory)
        let target = RelevanceTarget.widget(app: "a", widget: "w")
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "W")], lock: self.lock(["w": self.rules([self.rule("h", .bool(true), hide: true, reason: "Hidden by rule")])])))
        engine.person.pin(.icon(app: "a"))
        engine.store(app: "a").noteSeen(widget: "w", at: self.clock)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("_relevance/verdicts.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("_relevance/person.json").path))
        // After a relaunch, before the manager has loaded the app, the last verdicts are there for the first frame.
        let relaunched = self.engine(directory: directory)
        XCTAssertEqual(relaunched.verdict(target, surface: .apps).reason, "Hidden by rule")
        XCTAssertEqual(relaunched.person.state.pins, ["app:a"])
        let report = engine.report(deviceName: "iPhone")
        XCTAssertEqual(report.engine.ir, 1)
        XCTAssertEqual(report.device.tz, "Europe/Moscow")
        XCTAssertEqual(report.pins, ["app:a"])
        XCTAssertEqual(report.verdicts[target.key]?.show, false)
        XCTAssertEqual(report.verdicts[target.key]?.rule, "h")
        XCTAssertEqual(report.verdicts["app:a"]?.by, "pin")
        XCTAssertEqual(report.counters[target.key]?.days["2026-12-05"]?.seen, 1)
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        XCTAssertTrue(json.contains("\"shown_now\""))
    }

    func testFlappingIsReported() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "a", widget: "w")
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "W")], lock: self.lock(["w": self.rules([self.rule("h", .list([.string("=="), .list([.string("get"), .list([.string("var"), .string("state")]), .string("off")]), .bool(true)]), hide: true, reason: "off")])])))
        for index in 0 ..< 8 {
            self.clock += 60_000
            try engine.store(app: "a").setState("off", .bool(index % 2 == 0), at: self.clock)
        }
        XCTAssertTrue(engine.isFlapping(target))
        self.clock += Relex.dayMs + 1
        engine.refresh()
        XCTAssertFalse(engine.isFlapping(target))
    }

    func testAppsTilesAndVerdictsFromTheGrid() throws {
        let engine = self.engine()
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "W")], lock: self.lock(["w": self.rules([self.rule("p", .bool(true), priority: .number(88))])])))
        engine.person.pin(.icon(app: "a"))
        let items: [RelayAppsGridItem] = [.browser, .app("a"), .widget(app: "a", widget: "w", size: .s)]
        let tiles = engine.appsTiles(items, layout: RelayAppsLayoutState())
        XCTAssertEqual(tiles.map(\.key), ["browser", "app:a", "widget:a/w"])
        XCTAssertTrue(tiles[0].fixed)
        XCTAssertTrue(tiles[1].pinned)
        let result = RelevanceCompose.apps(tiles, verdicts: engine.appsVerdicts(for: items))
        // The promoted widget goes after the Browser and the leading pinned icon.
        XCTAssertEqual(result.tiles.map(\.key), ["browser", "app:a", "widget:a/w"])
        XCTAssertTrue(result.tiles[2].promoted)
    }

    // MARK: A bot's look ahead (SPEC §8)

    func testVerdictsAtAnotherInstantWithHypotheticalInputs() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "coffee", widget: "buy")
        engine.setApp(RelevanceApp(id: "coffee", bot: "barista", widgets: [.init(id: "buy", name: "Buy beans")], lock: self.lock(["buy": try self.spec("coffee-restock")]), lockVersion: "v1"))
        let real = engine.verdict(target, surface: .apps)
        XCTAssertEqual(real.rule, "otherwise")
        // As if the task had started a minute ago: "Ordering…", and nothing of it is kept.
        let at = Date(timeIntervalSince1970: (self.clock + 60_000) / 1000)
        let overlay = RelevanceEngine.Overlay(events: ["coffee": [RelexEvent(id: "with-0", t: self.clock, type: "buy-beans.started", props: .map(["title": .string("Beans")]))]])
        let ahead = engine.verdictsAt(at, surface: .apps, overlay: overlay)
        XCTAssertEqual(ahead[target]?.rule, "ordering")
        XCTAssertEqual(engine.verdict(target, surface: .apps), real)
        XCTAssertTrue(engine.store(app: "coffee").events(widget: "buy", timeZone: self.moscow).isEmpty)
        // Without inputs, only the instant moves.
        XCTAssertEqual(engine.verdictsAt(at, surface: .apps)[target]?.rule, "otherwise")
    }

    func testExplainAsSpecEightWritesIt() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "a", widget: "w")
        engine.setApp(RelevanceApp(id: "a", bot: "b", widgets: [.init(id: "w", name: "Water")], lock: self.lock(["w": try self.spec("water-cooldown")])))
        try engine.store(app: "a").append(type: "drank", at: self.clock - 60_000)
        let now = engine.explain(target, surface: .apps)
        XCTAssertEqual(now["at"] as? Int64, Int64(self.clock))
        XCTAssertEqual((now["verdict"] as? [String: Any])?["rule"] as? String, "just_drank")
        let rules = now["rules"] as? [[String: Any]] ?? []
        // The trace stops at the rule that matched.
        XCTAssertEqual(rules.last?["rule"] as? String, "just_drank")
        XCTAssertEqual(rules.last?["matched"] as? Bool, true)
        XCTAssertNotNil((now["person"] as? [String: Any])?["pinned"])
        let inputs = now["inputs"] as? [String: Any] ?? [:]
        XCTAssertEqual(inputs["events"] as? Int, 1)
        XCTAssertEqual(inputs["tz"] as? String, "Europe/Moscow")
        XCTAssertEqual((inputs["last_events"] as? [[String: Any]])?.first?["type"] as? String, "drank")
        // Two hours later the cooldown is over.
        let later = engine.explain(target, surface: .apps, at: Date(timeIntervalSince1970: (self.clock + 2 * 3_600_000) / 1000))
        XCTAssertEqual((later["verdict"] as? [String: Any])?["rule"] as? String, "thirsty")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(later))
    }

    func testFaceVerdict() throws {
        let engine = self.engine()
        let target = RelevanceTarget.widget(app: "coffee", widget: "buy")
        engine.setApp(RelevanceApp(id: "coffee", bot: "barista", widgets: [.init(id: "buy", name: "Buy beans")], lock: self.lock(["buy": try self.spec("coffee-restock")]), lockVersion: "v1"))
        let face = engine.faceVerdict(target, face: "ordering")
        XCTAssertEqual(face?.rule, "ordering")
        XCTAssertEqual(face?.show, true)
        XCTAssertEqual(face?.priority, 80)
        XCTAssertNotNil(engine.faceVerdict(target, face: "otherwise"))
        XCTAssertNil(engine.faceVerdict(target, face: "no-such-face"))
    }
}

/// The Hub's `RelayWidgetRelevance` seam answers from the engine.
final class RelevanceHubSeamTests: XCTestCase {
    func testSeamMapsTheAnswer() {
        let engine = RelevanceEngine(device: RelevanceDevice(id: "d", form: "phone"), directory: nil, scheduler: RelevanceTimerScheduler())
        let provider: RelayWidgetRelevance = RelevanceHubProvider(engine: engine)
        let now = Date()
        let subject = RelayWidgetRelevanceSubject(surface: .hub, id: "b.x", bot: "b", title: "X", relevance: "{\"v\":1,\"rules\":[{\"id\":\"r\",\"when\":true,\"priority\":83,\"reason\":[\"Soon\"]}]}", createdAt: now, updatedAt: now)
        let verdict = provider.relevance(of: subject, now: now)
        XCTAssertTrue(verdict.visible)
        XCTAssertEqual(verdict.score, 80)
        XCTAssertEqual(verdict.reason, "Soon")
        var opaque = subject
        opaque.relevance = "{\"score\": 80}"
        // An opaque 0.13.0 hint is no spec: visible at 50.
        XCTAssertEqual(provider.relevance(of: opaque, now: now), RelayWidgetRelevanceVerdict(visible: true, score: 50))
    }
}
