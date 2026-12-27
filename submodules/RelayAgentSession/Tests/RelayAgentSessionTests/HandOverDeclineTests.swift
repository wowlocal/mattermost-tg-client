import XCTest
import RelayAgentBrowser
@testable import RelayAgentSession

/// "I can't" on the request card (docs/relay-agent-offscreen.md, "The protocol"): what the plugin supports travels with
/// the command and the hand-over, and the `declined` → `done` fallback is only for a plugin that refuses the state.
final class HandOverDeclineTests: XCTestCase {
    func testFallbackOnlyOnBadRequestForDeclined() {
        XCTAssertEqual(RelayAgentBrowserStore.fallbackEndState(sent: "declined", status: 400), "done")
        for status in [200, 401, 403, 404, 409, 429, 500, 503] {
            XCTAssertNil(RelayAgentBrowserStore.fallbackEndState(sent: "declined", status: status), "status \(status)")
        }
        for state in ["done", "stopped", "browser_closed", "app_lost"] {
            XCTAssertNil(RelayAgentBrowserStore.fallbackEndState(sent: state, status: 400), state)
        }
    }

    func testCommandEventFeaturesAreDecoded() throws {
        let event: [String: Any] = ["id": "c1", "action": "hand_over", "args": "{\"reason\":\"sign-in\",\"message\":\"Please sign in\"}",
                                    "bot_user_id": "bot", "channel_id": "ch", "contract_version": 2, "features": ["handover_declined"]]
        let command = try XCTUnwrap(AgentBrowserCommand.decode(data: JSONSerialization.data(withJSONObject: event)))
        XCTAssertEqual(command.features, ["handover_declined"])
        XCTAssertEqual(command.string("message"), "Please sign in")
        var old = event
        old.removeValue(forKey: "features")
        XCTAssertEqual(try XCTUnwrap(AgentBrowserCommand.decode(data: JSONSerialization.data(withJSONObject: old))).features, [])
    }

    func testHandOverKeepsFeaturesAcrossSaving() throws {
        let wait = RelayAgentBrowserStore.PersonWait(id: "h1", kind: "hand_over", bot: "bot", channel: "ch", features: ["handover_declined"])
        let decoded = try JSONDecoder().decode(RelayAgentBrowserStore.PersonWait.self, from: JSONEncoder().encode(wait))
        XCTAssertTrue(decoded.canDecline)
        // An entry saved before 0.8.2 (no features) decodes and cannot decline.
        let legacy = try JSONDecoder().decode(RelayAgentBrowserStore.PersonWait.self, from: Data(#"{"id":"h0","kind":"hand_over","bot":"b","channel":"c"}"#.utf8))
        XCTAssertFalse(legacy.canDecline)
    }

    func testPendingCommandKeepsFeaturesForTheRelaunchReport() throws {
        let pending = RelayAgentBrowserStore.Pending(id: "c1", phase: .executing, deadline: 1_900_000_000, action: "hand_over", bot: "bot", botUsername: "bot", channel: "ch", contractVersion: 2, features: ["handover_declined"])
        let decoded = try JSONDecoder().decode(RelayAgentBrowserStore.Pending.self, from: JSONEncoder().encode(pending))
        XCTAssertEqual(decoded.command.features, ["handover_declined"])
    }
}
