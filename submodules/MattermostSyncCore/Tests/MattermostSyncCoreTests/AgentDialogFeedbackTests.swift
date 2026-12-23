import Foundation
import XCTest
@testable import MattermostSyncCore

final class AgentDialogFeedbackTests: XCTestCase {
    private let id = UUID()

    func testBlankCommentAndPlainDMDoNotIncludeExtraFields() throws {
        let report = try XCTUnwrap(AgentDialogFeedback(id: id, channelId: "dm", threadId: nil, comment: "  \n ") { _ in
            XCTFail("No message lookup in a flat conversation")
            return nil
        })
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report))
        XCTAssertEqual(json as? [String: String], ["kind": "problem", "id": id.uuidString.lowercased(), "channel_id": "dm"])
    }

    func testTopicUsesItsServerPostAndPreservesUnicode() throws {
        let report = try XCTUnwrap(AgentDialogFeedback(id: id, channelId: "dm", threadId: 23, kind: .positive, comment: "  Пример 🐞 \n") { localId in
            XCTAssertEqual(localId, 23)
            return "root"
        })
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report))
        XCTAssertEqual(json as? [String: String], ["kind": "positive", "id": id.uuidString.lowercased(), "channel_id": "dm", "root_id": "root", "comment": "Пример 🐞"])
    }

    func testNeverFallBackToTheChannel() {
        for threadId: Int64 in [0, -1, Int64.max, Int64(Int32.max) + 1] {
            XCTAssertNil(AgentDialogFeedback(id: id, channelId: "dm", threadId: threadId, comment: "") { _ in "wrong" })
        }
        XCTAssertNil(AgentDialogFeedback(id: id, channelId: "dm", threadId: 42, comment: "") { _ in nil })
        XCTAssertNil(AgentDialogFeedback(id: id, channelId: "", threadId: nil, comment: "") { _ in nil })
    }

    func testCommentLimitCountsUnicodeScalarsAndRequiresAReceipt() {
        func valid(_ text: String) -> Bool {
            AgentDialogFeedback(id: id, channelId: "dm", threadId: nil, comment: text, postId: { _ in nil })?.validComment == true
        }
        XCTAssertTrue(valid(String(repeating: "🐞", count: 1000)))
        XCTAssertFalse(valid(String(repeating: "а", count: 1001)))
        XCTAssertFalse(valid("abc\0def"))
        let ok = Data(#"{"ok":true}"#.utf8)
        XCTAssertTrue(AgentDialogFeedback.acknowledged(status: 201, body: ok))
        XCTAssertTrue(AgentDialogFeedback.acknowledged(status: 200, body: ok))
        XCTAssertFalse(AgentDialogFeedback.acknowledged(status: 503, body: ok))
        XCTAssertFalse(AgentDialogFeedback.acknowledged(status: 200, body: Data(#"{"ok":false}"#.utf8)))
        XCTAssertFalse(AgentDialogFeedback.acknowledged(status: 200, body: Data("<html>".utf8)))
    }
}
