import XCTest
import WebKit
@testable import RelayAppsCore

/// Background tabs (`relay.background`, docs/relay-background-tabs.md): the manifest, the rules, the wire.
@MainActor
final class BackgroundTabsTests: XCTestCase {
    private func manifest(_ json: String) -> (RelayAppManifest, [String]) {
        let parsed = RelayAppManifest.parse(Data(json.utf8), files: ["index.html"])
        return (parsed.manifest, parsed.problems)
    }

    private func object(_ response: RelayAppPage.Response) -> [String: Any] {
        return (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
    }

    // MARK: relay.json

    func testManifestDeclaresCapabilities() {
        XCTAssertEqual(self.manifest("{}").0.background, [])
        XCTAssertEqual(self.manifest("{\"background\": [\"audio\"]}").0.background, ["audio"])
        XCTAssertEqual(self.manifest("{\"background\": [\"audio\", \"keepalive\"]}").0.background, ["audio", "keepalive"])
        XCTAssertEqual(self.manifest("{\"background\": []}").0.background, [])
    }

    func testBackgroundAudioIsAnAlias() {
        XCTAssertEqual(self.manifest("{\"background_audio\": true}").0.background, ["audio"])
        XCTAssertEqual(self.manifest("{\"background_audio\": false}").0.background, [])
        XCTAssertEqual(self.manifest("{\"background_audio\": true, \"background\": [\"keepalive\"]}").0.background, ["audio", "keepalive"])
    }

    func testUnknownOrMalformedCapabilitiesAreSkippedWithAProblem() {
        let (unknown, problems) = self.manifest("{\"background\": [\"audio\", \"location\"]}")
        XCTAssertEqual(unknown.background, ["audio"])
        XCTAssertTrue(problems.contains { $0.contains("location") })
        let (notList, listProblems) = self.manifest("{\"background\": \"audio\"}")
        XCTAssertEqual(notList.background, [])
        XCTAssertFalse(listProblems.isEmpty)
        let (badAlias, aliasProblems) = self.manifest("{\"background_audio\": \"yes\"}")
        XCTAssertEqual(badAlias.background, [])
        XCTAssertTrue(aliasProblems.contains { $0.contains("background_audio") })
    }

    // MARK: Rules

    func testOriginsDecideWhatACallMayDo() {
        for op in RelayAppBackgroundTabs.ops {
            XCTAssertTrue(RelayAppBackgroundTabs.allowed(op: op, origin: "app"), op)
            XCTAssertTrue(RelayAppBackgroundTabs.allowed(op: op, origin: "widget"), op)
            XCTAssertEqual(RelayAppBackgroundTabs.allowed(op: op, origin: "snapshot"), op == "status", op)
            // A live Hub card's run (origin "card" in that plan) reads and runs code in an open tab, nothing more.
            XCTAssertEqual(RelayAppBackgroundTabs.allowed(op: op, origin: "card"), op == "status" || op == "eval", op)
        }
    }

    func testLimits() {
        XCTAssertNil(RelayAppBackgroundTabs.limitProblem(appId: "a", alive: []))
        XCTAssertNil(RelayAppBackgroundTabs.limitProblem(appId: "a", alive: ["a"]))
        XCTAssertNotNil(RelayAppBackgroundTabs.limitProblem(appId: "a", alive: ["a", "a"]))
        XCTAssertNil(RelayAppBackgroundTabs.limitProblem(appId: "c", alive: ["a", "b", "b"]))
        XCTAssertNotNil(RelayAppBackgroundTabs.limitProblem(appId: "e", alive: ["a", "b", "c", "d"]))
    }

    func testTapRule() {
        XCTAssertTrue(RelayAppBackgroundTabs.needsTap(creating: true, audio: true, tapped: false))
        XCTAssertFalse(RelayAppBackgroundTabs.needsTap(creating: true, audio: true, tapped: true))
        // Older bridges send nothing: not refused.
        XCTAssertFalse(RelayAppBackgroundTabs.needsTap(creating: true, audio: true, tapped: nil))
        // Reattaching, or a silent tab: no tap needed.
        XCTAssertFalse(RelayAppBackgroundTabs.needsTap(creating: false, audio: true, tapped: false))
        XCTAssertFalse(RelayAppBackgroundTabs.needsTap(creating: true, audio: false, tapped: false))
    }

    func testIdleRule() {
        let now = Date()
        let old = now.addingTimeInterval(-1801.0)
        XCTAssertTrue(RelayAppBackgroundTabs.idleExpired(lastUsed: old, now: now, playing: false, keepalive: false, busy: false, limit: 1800.0))
        XCTAssertFalse(RelayAppBackgroundTabs.idleExpired(lastUsed: old, now: now, playing: true, keepalive: false, busy: false, limit: 1800.0))
        XCTAssertFalse(RelayAppBackgroundTabs.idleExpired(lastUsed: old, now: now, playing: false, keepalive: true, busy: false, limit: 1800.0))
        XCTAssertFalse(RelayAppBackgroundTabs.idleExpired(lastUsed: old, now: now, playing: false, keepalive: false, busy: true, limit: 1800.0))
        XCTAssertFalse(RelayAppBackgroundTabs.idleExpired(lastUsed: now.addingTimeInterval(-60.0), now: now, playing: false, keepalive: false, busy: false, limit: 1800.0))
    }

    func testKeepAliveWhilePlayingAndForTheTail() {
        let now = Date()
        XCTAssertFalse(RelayAppBackgroundTabs.keepAliveWanted(now: now, audioTabs: []))
        XCTAssertTrue(RelayAppBackgroundTabs.keepAliveWanted(now: now, audioTabs: [(playing: true, lastPlaying: nil)]))
        XCTAssertTrue(RelayAppBackgroundTabs.keepAliveWanted(now: now, audioTabs: [(playing: false, lastPlaying: now.addingTimeInterval(-10.0))]))
        XCTAssertFalse(RelayAppBackgroundTabs.keepAliveWanted(now: now, audioTabs: [(playing: false, lastPlaying: now.addingTimeInterval(-31.0))]))
        XCTAssertFalse(RelayAppBackgroundTabs.keepAliveWanted(now: now, audioTabs: [(playing: false, lastPlaying: nil)]))
    }

    func testStateFollowsWebKitsMediaState() {
        XCTAssertEqual(RelayAppBackgroundTabs.state(mediaState: 1, previous: "ready"), "playing")
        XCTAssertEqual(RelayAppBackgroundTabs.state(mediaState: 2, previous: "playing"), "paused")
        // Suspended by Relay (a call) reads as paused.
        XCTAssertEqual(RelayAppBackgroundTabs.state(mediaState: 3, previous: "playing"), "paused")
        XCTAssertEqual(RelayAppBackgroundTabs.state(mediaState: 0, previous: "paused"), "ready")
        XCTAssertEqual(RelayAppBackgroundTabs.state(mediaState: 0, previous: "loading"), "loading")
    }

    func testCapabilitiesAskedFor() {
        XCTAssertEqual(RelayAppBackgroundTabs.parseCapabilities(nil).0, [])
        XCTAssertEqual(RelayAppBackgroundTabs.parseCapabilities(["audio"]).0, ["audio"])
        XCTAssertNotNil(RelayAppBackgroundTabs.parseCapabilities(["refresh"]).1)
        XCTAssertNotNil(RelayAppBackgroundTabs.parseCapabilities("audio").1)
    }

    func testNames() {
        XCTAssertEqual(RelayAppBackgroundTabs.validName("player"), "player")
        XCTAssertEqual(RelayAppBackgroundTabs.validName(" player "), "player")
        XCTAssertNil(RelayAppBackgroundTabs.validName(""))
        XCTAssertNil(RelayAppBackgroundTabs.validName(String(repeating: "x", count: 65)))
        XCTAssertNil(RelayAppBackgroundTabs.validName(1))
    }

    // MARK: The wire

    func testValueIsSplicedUnparsed() {
        let body = Data("{\"ok\":true,\"status\":200,\"value\":{\"a\":[1,2]}}".utf8)
        XCTAssertEqual(RelayAppBackgroundTabs.value(of: body).flatMap { String(data: $0, encoding: .utf8) }, "{\"a\":[1,2]}")
        XCTAssertNil(RelayAppBackgroundTabs.value(of: Data("{\"ok\":false,\"error\":\"x\"}".utf8)))
        let answer = RelayAppBackgroundTabs.answer(["ok": true, "created": true], value: Data("[1,\"two\"]".utf8))
        let object = self.object(answer)
        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["created"] as? Bool, true)
        XCTAssertEqual((object["value"] as? [Any])?.count, 2)
        XCTAssertNil(self.object(RelayAppBackgroundTabs.answer(["ok": true], value: nil))["value"])
    }

    func testRoutesAreNativePathsAndSnapshotsOnlyRead() {
        for op in RelayAppBackgroundTabs.ops {
            let path = RelayAppBackgroundTabs.pathPrefix + op
            XCTAssertTrue(RelayAppSchemeHandler.nativePaths.contains(path), path)
            XCTAssertEqual(RelayAppSchemeHandler.refusedInSnapshot(path: path, body: nil, allowsBrowse: true), op != "status", path)
        }
        let refusal = self.object(RelayAppSchemeHandler.snapshotRefusal(RelayAppBackgroundTabs.pathPrefix + "open"))
        XCTAssertTrue((refusal["message"] as? String ?? "").contains("relay.background"))
    }

    func testRespondRefusesByOriginAndAnswersStatus() async {
        let tabs = RelayAppBackgroundTabs()
        let refused = self.object(await tabs.respond(appId: "a", op: "open", body: Data("{\"name\":\"p\",\"url\":\"https://example.com\"}".utf8), origin: "snapshot"))
        XCTAssertEqual(refused["error"] as? String, "snapshot")
        let none = self.object(await tabs.respond(appId: "a", op: "status", body: Data("{}".utf8), origin: "snapshot"))
        XCTAssertEqual(none["ok"] as? Bool, true)
        XCTAssertEqual((none["tabs"] as? [Any])?.count, 0)
        let one = self.object(await tabs.respond(appId: "a", op: "status", body: Data("{\"name\":\"p\"}".utf8), origin: "app"))
        XCTAssertTrue(one["tab"] is NSNull)
        let noTab = self.object(await tabs.respond(appId: "a", op: "eval", body: Data("{\"name\":\"p\",\"fn\":\"() => 1\"}".utf8), origin: "app"))
        XCTAssertEqual(noTab["error"] as? String, "no_tab")
        let closed = self.object(await tabs.respond(appId: "a", op: "close", body: nil, origin: "app"))
        XCTAssertEqual(closed["closed"] as? Int, 0)
    }

    func testOpenChecksTheManifestFirst() async {
        let tabs = RelayAppBackgroundTabs()
        tabs.declared = { _ in [] }
        let answer = self.object(await tabs.respond(appId: "a", op: "open", body: Data("{\"name\":\"p\",\"url\":\"https://example.com\",\"capabilities\":[\"audio\"],\"tapped\":true}".utf8), origin: "app"))
        XCTAssertEqual(answer["error"] as? String, "not_declared")
        XCTAssertTrue((answer["message"] as? String ?? "").contains("\"background\""))
        tabs.declared = { _ in ["audio"] }
        let untapped = self.object(await tabs.respond(appId: "a", op: "open", body: Data("{\"name\":\"p\",\"url\":\"https://example.com\",\"capabilities\":[\"audio\"],\"tapped\":false}".utf8), origin: "app"))
        XCTAssertEqual(untapped["error"] as? String, "needs_tap")
        let unknown = self.object(await tabs.respond(appId: "a", op: "open", body: Data("{\"name\":\"p\",\"url\":\"https://example.com\",\"capabilities\":[\"refresh\"]}".utf8), origin: "app"))
        XCTAssertEqual(unknown["error"] as? String, "bad_args")
        let nameless = self.object(await tabs.respond(appId: "a", op: "open", body: Data("{\"url\":\"https://example.com\"}".utf8), origin: "app"))
        XCTAssertEqual(nameless["error"] as? String, "bad_args")
    }

    // MARK: Scripts

    func testBridgeHasTheAPI() {
        let script = RelayAppPage.bridgeScript
        for name in ["relay.background = {", "open: async (name, url, opts)", "eval: async (name, fn, opts)", "media: async", "status: async", "close: async", "on: (fn)", "'/__relay/background/'", "RelayBackgroundError", "ua.isActive || ua.hasBeenActive"] {
            XCTAssertTrue(script.contains(name), name)
        }
    }

    func testTabScripts() {
        XCTAssertTrue(RelayAppBackgroundTabs.mediaScript.contains("window.__relayMediaAction"))
        XCTAssertTrue(RelayAppBackgroundTabs.mediaScript.contains("relayBackgroundMedia"))
        XCTAssertTrue(RelayAppBackgroundTabs.mediaScript.contains("setActionHandler"))
        XCTAssertTrue(RelayAppBackgroundTabs.tabScript.contains("relayBackgroundTab"))
        XCTAssertTrue(RelayAppBackgroundTabs.tabScript.contains("65536"))
        XCTAssertTrue(RelayAppBackgroundTabs.silenceScript.contains("AudioContext"))
    }

    func testIndicatorStateLine() {
        XCTAssertEqual(RelayBackgroundIndicatorOverlay.color("#ff8800").map { _ in true }, true)
        XCTAssertNil(RelayBackgroundIndicatorOverlay.color("nope"))
    }
}
