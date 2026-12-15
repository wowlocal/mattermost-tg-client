import XCTest
@testable import RelayAppsCore

/// "back …" (SPEC §5): vectors/returns.json, shared with Android, and the engine's walk over its own re-checks.
final class RelevanceReturnTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RelayAppsStrings.language = .en
    }

    func testFormatVectors() throws {
        let root = try RelevanceFixtures.load("vectors/returns.json")
        guard case let .list(cases) = root["format"], let tz = root["tz"].string.flatMap(TimeZone.init(identifier:)) else {
            return XCTFail("returns.json format missing")
        }
        for c in cases {
            let name = c["name"].string ?? "?"
            let now = c["now"].number ?? 0
            let at = c["at"].number ?? 0
            XCTAssertEqual(RelevanceReturn.text(at: at, now: now, timeZone: tz, hour24: true), c["h24"].string, name + " (24 h)")
            XCTAssertEqual(RelevanceReturn.text(at: at, now: now, timeZone: tz, hour24: false), c["h12"].string, name + " (12 h)")
        }
    }

    func testReasonVectors() throws {
        let root = try RelevanceFixtures.load("vectors/returns.json")
        guard case let .list(cases) = root["reasons"] else {
            return XCTFail("returns.json reasons missing")
        }
        for c in cases {
            guard case let .list(pair) = c, pair.count == 2 else { continue }
            XCTAssertEqual(RelevanceReturn.reasonCarriesTime(pair[0].string), pair[1].isTrue, pair[0].string ?? "null")
        }
    }

    func testBackAtVectors() throws {
        let root = try RelevanceFixtures.load("vectors/returns.json")
        guard case let .list(cases) = root["back_at"] else {
            return XCTFail("returns.json back_at missing")
        }
        for c in cases {
            guard case let .list(timeline) = c["timeline"] else { continue }
            let got = RelevanceReturn.backAt(until: c["until"].number, now: c["now"].number ?? 0) { t in
                let entry = timeline.last { ($0["from"].number ?? .infinity) <= t }
                return (entry?["show"].isTrue ?? true, entry?["until"].number)
            }
            XCTAssertEqual(got, c["expect"].number, c["name"].string ?? "?")
        }
    }

    func testTheEngineFollowsItsReChecks() throws {
        let start = 1_796_450_400_000.0
        let engine = RelevanceEngine(device: RelevanceDevice(id: "phone-1", form: "phone"), directory: nil, clock: { Date(timeIntervalSince1970: start / 1000) }, timeZone: { TimeZone(identifier: "Europe/Moscow")! })
        func rule(_ id: String, before hours: Double) -> RelexValue {
            return .map(["id": .string(id), "when": .list([.string("<"), .list([.string("var"), .string("now")]), .number(start + hours * 3_600_000)]), "do": .string("hide")])
        }
        // Hidden until 11:00, then shown: "back at 11:00".
        let returns = RelexValue.map(["v": .number(1), "rules": .list([rule("later", before: 2)]), "otherwise": .map(["do": .string("show")])])
        // Hidden until 11:00 by one rule, then until 12:00 by the next: "back at 12:00", not 11:00.
        let chained = RelexValue.map(["v": .number(1), "rules": .list([rule("first", before: 2), rule("second", before: 3)]), "otherwise": .map(["do": .string("show")])])
        // Hidden for good: no text.
        let never = RelexValue.map(["v": .number(1), "rules": .list([.map(["id": .string("off"), "when": .bool(true), "do": .string("hide")])]), "otherwise": .map(["do": .string("show")])])
        func entry(_ spec: RelexValue) -> RelexValue {
            return .map(["hash": .string(RelevanceSpec.hash(of: spec)), "spec": spec])
        }
        let lock = RelevanceLock.decode(.map(["v": .number(1), "ir": .number(1), "compiler": .string("t"), "widgets": .map(["a": entry(returns), "b": entry(chained), "c": entry(never)])]))
        engine.setApp(RelevanceApp(id: "x", bot: "bot", widgets: [.init(id: "a", name: "A"), .init(id: "b", name: "B"), .init(id: "c", name: "C")], lock: lock))
        func label(_ widget: String) -> String? {
            let target = RelevanceTarget.widget(app: "x", widget: widget)
            let v = engine.verdict(target, surface: .apps)
            XCTAssertFalse(v.show, widget)
            return engine.returnLabel(target, surface: .apps, until: v.until, reason: v.reason, hour24: true)
        }
        XCTAssertEqual(label("a"), "back at 11:00")
        XCTAssertEqual(label("b"), "back at 12:00")
        XCTAssertNil(label("c"))
    }
}
