import Foundation
import XCTest
@testable import RelayAgentBrowser

final class CommandTopicTests: XCTestCase {
    func testMainChatIsExplicitAndIndependentOfTopics() throws {
        func scope(_ root: Any?, bot: String = "bot", channel: String = "dm") throws -> AgentBrowserCommand.Conversation? {
            var json: [String: Any] = ["id": "test", "action": "open", "bot_user_id": bot, "channel_id": channel]
            json["root_id"] = root
            let data = try JSONSerialization.data(withJSONObject: json)
            return try XCTUnwrap(AgentBrowserCommand.decode(data: data)).conversation
        }
        XCTAssertNil(try scope(nil))
        XCTAssertNil(try scope(42))
        XCTAssertNil(try scope("", channel: ""))
        let topic = try XCTUnwrap(scope("one"))
        XCTAssertEqual(topic, try scope("one"))
        XCTAssertNotNil(try scope(""))
        XCTAssertNotEqual(topic, try scope(""))
        XCTAssertNotEqual(topic, try scope("two"))
        XCTAssertNotEqual(topic, try scope("one", bot: "other"))
        XCTAssertNotEqual(topic, try scope("one", channel: "other"))
    }
}
