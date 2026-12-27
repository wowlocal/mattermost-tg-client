import XCTest
@testable import RelayAppsCore

/// The shared relevance files (`infra/relay-browser/relevance/`: SPEC.md, library.json, catalog.json, vectors/),
/// read from the source tree by path, so there is no copy to keep in step.
enum RelevanceFixtures {
    static let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    static let repoRoot = testsDirectory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let shared = repoRoot.appendingPathComponent("infra/relay-browser/relevance", isDirectory: true)
    static let vectors = shared.appendingPathComponent("vectors", isDirectory: true)

    /// Files of the person's view, read by their own tests (RelevanceComposeTests, RelevanceReturnTests,
    /// AppsDrawerTests).
    static let composition: Set<String> = ["compose-hub.json", "returns.json", "apps-drawer.json", "tile-geometry.json"]

    static func vectorFiles() -> [URL] {
        return ((try? FileManager.default.contentsOfDirectory(at: vectors, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && !composition.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// A shared file (`catalog.json`, `vectors/scenarios.json`).
    static func load(_ path: String) throws -> RelexValue {
        return try RelexValue(json: try Data(contentsOf: shared.appendingPathComponent(path)))
    }
}

/// Every conformance vector (design §7.4): a compiled spec, a context, and the verdict the reference gives.
final class RelevanceVectorsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RelayAppsStrings.language = .en
    }

    private let fields = ["show", "by", "priority", "size", "rule", "reason", "until", "reason_until"]

    private func field(_ name: String, _ v: RelevanceVerdict) -> RelexValue {
        switch name {
        case "show": return .bool(v.show)
        case "by": return .string(v.by.rawValue)
        case "priority": return .number(Double(v.priority))
        case "size": return v.size.map { .string($0) } ?? .null
        case "rule": return v.rule.map { .string($0) } ?? .null
        case "reason": return v.reason.map { .string($0) } ?? .null
        case "until": return v.until.map { .number($0) } ?? .null
        case "reason_until": return v.reasonUntil.map { .number($0) } ?? .null
        default: return .null
        }
    }

    /// A verdict vector's spec and context → the verdict (fail open for a spec that does not decode; `ctx.person`
    /// applied as SPEC §4 step 5).
    private func verdict(_ spec: Result<RelevanceSpec, RelevanceSpec.Failure>, _ ctx: RelexValue) -> RelevanceVerdict {
        let inputs = RelexInputs(context: ctx)
        switch spec {
        case let .failure(failure):
            return .failOpen(failure.description)
        case let .success(spec):
            let outcome = RelexEvaluator.evaluate(spec.program, inputs)
            var choice = inputs.person ?? RelevancePersonState.Choice()
            // The evaluator's snooze already merges ctx.person.snoozed_until with the log's.
            choice.snoozedUntil = outcome.snoozeUntil
            return RelevancePersonState.apply(choice, to: RelevanceVerdict(outcome: outcome), now: inputs.now)
        }
    }

    private func compare(_ want: [String: RelexValue], _ got: RelevanceVerdict, _ label: String, _ mismatches: inout [String]) -> Bool {
        var ok = true
        for name in self.fields {
            guard let expected = want[name] else { continue }
            let have = self.field(name, got)
            if expected != have {
                ok = false
                mismatches.append("\(label) \(name): want \(Relex.text(expected)) got \(Relex.text(have))")
            }
        }
        return ok
    }

    func testAllVectors() throws {
        let files = RelevanceFixtures.vectorFiles()
        XCTAssertFalse(files.isEmpty, "no vector files in \(RelevanceFixtures.vectors.path)")
        var total = 0, failed = 0
        var mismatches: [String] = []
        for file in files {
            let name = file.lastPathComponent
            let root = try RelexValue(json: try Data(contentsOf: file))
            if let tick = root["tick_ms"].number {
                XCTAssertEqual(tick, Relex.tickMs, "\(name) was made with another tick")
            }
            var read = false
            // Scenario vectors: {specs: {id: compiled}, vectors: [{scenario, ctx, want}]}.
            if case let .map(specs) = root["specs"], case let .list(vectors) = root["vectors"] {
                read = true
                let compiled = specs.mapValues { RelevanceSpec.decode($0) }
                for (index, vector) in vectors.enumerated() {
                    total += 1
                    guard let id = vector["scenario"].string, let spec = compiled[id], case let .map(want) = vector["want"] else {
                        failed += 1
                        mismatches.append("\(name)#\(index): malformed")
                        continue
                    }
                    if !self.compare(want, self.verdict(spec, vector["ctx"]), "\(name)#\(index) \(id)", &mismatches) {
                        failed += 1
                    }
                }
            }
            // Expression vectors: {cases: [{id, ir, ctx, spec?: {lets, track}, want: {value, until} | {error}}]}.
            if case let .list(cases) = root["cases"] {
                read = true
                for item in cases {
                    total += 1
                    let id = item["id"].string ?? "?"
                    var lets: [String: RelexNode] = [:]
                    if case let .map(map) = item["spec"]["lets"] {
                        lets = map.mapValues { RelexNode(ir: $0) }
                    }
                    var track: [String: RelexValue] = [:]
                    if case let .map(map) = item["spec"]["track"] {
                        track = map
                    }
                    let result = RelexEvaluator.valueOrError(of: RelexNode(ir: item["ir"]), lets: lets, track: track, inputs: RelexInputs(context: item["ctx"]))
                    let want = item["want"]
                    var ok = true
                    switch result {
                    case let .success(got):
                        if let error = want["error"].string {
                            ok = false
                            mismatches.append("\(name) \(id): want error \(error) got \(Relex.text(got.value))")
                        } else {
                            if got.value != want["value"] {
                                ok = false
                                mismatches.append("\(name) \(id) value: want \(Relex.text(want["value"])) got \(Relex.text(got.value))")
                            }
                            let until = got.until.map { RelexValue.number($0) } ?? .null
                            if until != want["until"] {
                                ok = false
                                mismatches.append("\(name) \(id) until: want \(Relex.text(want["until"])) got \(Relex.text(until))")
                            }
                        }
                    case let .failure(error):
                        if want["error"].string != error.kind.rawValue {
                            ok = false
                            mismatches.append("\(name) \(id): want \(Relex.text(want["error"].isNull ? want["value"] : want["error"])) got error \(error.kind.rawValue): \(error.message)")
                        }
                    }
                    if !ok {
                        failed += 1
                    }
                }
            }
            // Verdict vectors in the operators file: {specs: [{id, compiled, ctx, want}]}.
            if case let .list(specs) = root["specs"] {
                read = true
                for item in specs {
                    total += 1
                    guard case let .map(want) = item["want"] else {
                        failed += 1
                        continue
                    }
                    if !self.compare(want, self.verdict(RelevanceSpec.decode(item["compiled"]), item["ctx"]), "\(name) \(item["id"].string ?? "?")", &mismatches) {
                        failed += 1
                    }
                }
            }
            XCTAssertTrue(read, "\(name): not a vector file this test reads")
        }
        XCTAssertGreaterThanOrEqual(total, 482)
        XCTAssertEqual(failed, 0, "\(failed) of \(total) vectors differ:\n" + mismatches.prefix(40).joined(separator: "\n"))
        print("relevance vectors: \(total - failed) of \(total) pass (\(files.map(\.lastPathComponent).joined(separator: ", ")))")
    }

    /// The step budget stops a runaway expression: the rule is skipped and the next one decides.
    func testStepBudgetSkipsTheRule() {
        var deep = RelexNode.literal(.number(1))
        for _ in 0 ..< 30 {
            deep = .call(.add, [deep, .literal(.number(1))])
        }
        let program = RelexProgram(rules: [
            RelexRule(id: "costly", when: .call(.gt, [deep, .literal(.number(0))]), hide: true),
            RelexRule(id: "cheap", when: .literal(.bool(true)), hide: false, priority: .fixed(60)),
        ])
        let outcome = RelexEvaluator.evaluate(program, RelexInputs(now: 0, maxSteps: 10))
        XCTAssertEqual(outcome.rule, "cheap")
        XCTAssertTrue(outcome.show)
        XCTAssertEqual(outcome.errors.count, 1)
    }

    /// §3.7: structural equality, scalar string order and length, absent = null, division by zero is null.
    func testPinnedSemantics() {
        func eval(_ ir: RelexValue) -> RelexValue? {
            return RelexEvaluator.value(of: RelexNode(ir: ir), inputs: RelexInputs(now: 0))?.value
        }
        let map: RelexValue = .list([.string("map"), .string("a"), .number(1)])
        XCTAssertEqual(eval(.list([.string("=="), map, map])), .bool(true))
        // "é" composed and decomposed are different strings in Relex.
        XCTAssertEqual(eval(.list([.string("=="), .string("\u{e9}"), .string("e\u{301}")])), .bool(false))
        XCTAssertEqual(eval(.list([.string("len"), .string("e\u{301}")])), .number(2))
        // U+FF5E sorts after U+1F600's UTF-16 surrogates in JavaScript; by scalar it sorts before.
        XCTAssertEqual(eval(.list([.string("<"), .string("\u{ff5e}"), .string("\u{1f600}")])), .bool(true))
        XCTAssertEqual(eval(.list([.string("/"), .number(1), .number(0)])), .null)
        XCTAssertEqual(eval(.list([.string("<"), .null, .number(1)])), .bool(false))
        XCTAssertEqual(eval(.list([.string("+"), .bool(true), .number(1)])), .null)
        XCTAssertEqual(eval(.list([.string("has")])), .bool(false))
        XCTAssertEqual(eval(.list([.string("round"), .number(2.5)])), .number(3))
        XCTAssertEqual(eval(.list([.string("round"), .number(-2.5)])), .number(-2))
        XCTAssertEqual(eval(.list([.string("round"), .number(0.49999999999999994)])), .number(0))
        XCTAssertEqual(eval(.list([.string("round"), .number(1.2345), .number(2)])), .number(1.23))
        XCTAssertEqual(Relex.reasonNumber(-0.01), "0")
        XCTAssertEqual(Relex.reasonNumber(2.25), "2.3")
        XCTAssertEqual(Relex.reasonNumber(1e22), "10000000000000000000000")
        // A function this device does not know fails its rule; `decay` is gone (§3.4).
        XCTAssertNil(eval(.list([.string("decay"), .number(1), .number(2)])))
    }

    /// Numbers a bot or the server sends never trap a conversion (the review's M1): one helper clamps them.
    func testHugeNumbersDoNotTrap() throws {
        XCTAssertEqual(Relex.int(1e300), Int(Relex.maxSafeInteger))
        XCTAssertEqual(Relex.int(-1e300), -Int(Relex.maxSafeInteger))
        XCTAssertNil(Relex.int(.nan))
        XCTAssertNil(Relex.int(.infinity))
        XCTAssertEqual(Relex.int64(.nan), 0)
        // A group max of 1e300, a slot priority of 1e300, a newer version of 1e300.
        guard case let .success(spec) = RelevanceSpec.decode(.map(["v": .number(1), "rules": .list([]), "group": .map(["id": .string("g"), "max": .number(1e300)])])) else {
            return XCTFail("decode")
        }
        XCTAssertEqual(spec.group?.max, 1000)
        guard case let .success(scenes) = RelevanceScenes.decode(.map(["scenes": .list([.map(["id": .string("s"), "when": .bool(true), "slots": .list([.map(["widget": .string("w"), "priority": .number(-1e300)])])])])])) else {
            return XCTFail("scenes")
        }
        XCTAssertEqual(scenes.scenes.first?.slots?.first?.priority, 0)
        guard case .failure(.newerVersion) = RelevanceLock.decode(.map(["v": .number(1e300)])) else {
            return XCTFail("a lock of version 1e300 fails open as newer")
        }
        // ctx.person.less of 1e300 reads as 3 levels.
        let inputs = RelexInputs(context: .map(["now": .number(0), "person": .map(["less": .number(1e300)])]))
        XCTAssertEqual(RelevancePersonState.apply(inputs.person!, to: RelevanceVerdict(show: true, by: .rule, priority: 100), now: 0).priority, 22)
        // Negative counters from another device.
        var engagement = RelevanceEngagement()
        engagement.mergeRemote(device: "x", ["w": .init(days: ["2026-12-05": .init(seen: -5, used: -1)])])
        XCTAssertTrue(engagement.events(widget: "w", timeZone: TimeZone(identifier: "UTC")!).isEmpty)
    }

    /// Relex reads JSON itself: strict, numbers from their text, escapes and surrogate pairs, errors with an offset.
    func testJSONReader() throws {
        let value = try RelexValue(json: Data(#"{"a": [1, 2.5e3, -0, true, null, "x\u00e9\ud83d\ude00\n"], "b": {}}"#.utf8))
        XCTAssertEqual(value["a"], .list([.number(1), .number(2500), .number(0), .bool(true), .null, .string("x\u{e9}\u{1f600}\n")]))
        XCTAssertEqual(value["b"], .emptyMap)
        XCTAssertEqual(try RelexValue(json: Data("0.1".utf8)), .number(0.1))
        for bad in ["{", "[1,]", "01", "{\"a\" 1}", "tru", "\"\u{01}\"", "1 2", "[1.]"] {
            XCTAssertThrowsError(try RelexValue(json: Data(bad.utf8)), bad)
        }
    }

    /// Events are ordered by (t, id) whatever order they arrive in: "last" is the greatest.
    func testEventOrder() {
        let events = [
            RelexEvent(id: "b", t: 10, type: "x", props: .map(["n": .number(2)])),
            RelexEvent(id: "a", t: 10, type: "x", props: .map(["n": .number(1)])),
            RelexEvent(id: "c", t: 5, type: "x", props: .map(["n": .number(0)])),
        ]
        let last = RelexEvaluator.value(of: RelexNode(ir: .list([.string("last"), .string("x")])), inputs: RelexInputs(now: 20, events: events))?.value
        XCTAssertEqual(last?["n"], .number(2))
    }

    /// A newer IR, a corrupt spec and one over the limits fail open.
    func testSpecsThatCannotRunFailOpen() {
        guard case .failure(.newerVersion(2)) = RelevanceSpec.decode(.map(["v": .number(2), "rules": .list([])])) else {
            return XCTFail("a newer IR runs")
        }
        guard case .failure(.corrupt) = RelevanceSpec.decode(.string("rules")) else {
            return XCTFail("a corrupt spec runs")
        }
        // `v` must be the integer 1.
        for version: RelexValue in [.null, .number(1.5), .string("1")] {
            guard case .failure = RelevanceSpec.decode(.map(["v": version, "rules": .list([])])) else {
                return XCTFail("v \(Relex.text(version)) runs")
            }
        }
        // An integer too large for a double is null.
        XCTAssertEqual(try RelexValue(json: Data("[1\(String(repeating: "0", count: 400))]".utf8)), .list([.null]))
        let rules = (0 ..< 13).map { RelexValue.map(["id": .string("r\($0)"), "when": .bool(false)]) }
        guard case .failure(.overLimit) = RelevanceSpec.decode(.map(["v": .number(1), "rules": .list(rules)])) else {
            return XCTFail("13 rules run")
        }
        var deep: RelexValue = .number(1)
        for _ in 0 ..< 20 {
            deep = .list([.string("+"), deep, .number(1)])
        }
        guard case .failure(.overLimit) = RelevanceSpec.decode(.map(["v": .number(1), "rules": .list([.map(["id": .string("x"), "when": deep])])])) else {
            return XCTFail("an expression 21 deep runs")
        }
        guard case .failure = RelevanceLock.decode(json: Data("{not json".utf8)) else {
            return XCTFail("a corrupt lock reads")
        }
        guard case let .success(lock) = RelevanceLock.decode(.map(["v": .number(1), "widgets": .map(["a": .map(["v": .number(9), "rules": .list([])]), "b": .map(["v": .number(1), "rules": .list([]), "otherwise": .map(["do": .string("hide")])])])])) else {
            return XCTFail("a lock with one bad spec does not read")
        }
        guard case .failure = lock.widgets["a"], case .success = lock.widgets["b"] else {
            return XCTFail("a bad spec in a lock should fail alone")
        }
        // SPEC §7's lock entry: `{hash, spec}`.
        guard case let .success(entry) = RelevanceSpec.decode(.map(["hash": .string("abc"), "spec": .map(["v": .number(1), "rules": .list([])])])) else {
            return XCTFail("a lock entry does not read")
        }
        XCTAssertEqual(entry.hash, "abc")
        // A Hub widget's opaque hint is no spec; a compiled spec reads; text that is not an object fails open.
        XCTAssertNil(RelevanceSpec.decodeHub(json: "{\"score\": 80}"))
        XCTAssertNil(RelevanceSpec.decodeHub(json: nil))
        guard case .success? = RelevanceSpec.decodeHub(json: "{\"v\": 1, \"rules\": []}"), case .failure? = RelevanceSpec.decodeHub(json: "[1]") else {
            return XCTFail("Hub relevance decoding")
        }
    }
}
