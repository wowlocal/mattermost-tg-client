import XCTest
@testable import MattermostSyncCore

final class RelayWidgetPropsTests: XCTestCase {
    func testParsesAnObjectAndAJSONString() throws {
        let object: [String: Any] = ["v": 1, "html": "<b>hi</b>", "width": 0, "height": 240, "public_data": "{\"n\":1}", "chat_data": "x", "allow_queries": true]
        let widget = try XCTUnwrap(RelayWidgetProps(propsValue: object))
        XCTAssertEqual(widget.html, "<b>hi</b>")
        XCTAssertEqual(widget.height, 240)
        XCTAssertEqual(widget.publicData, "{\"n\":1}")
        XCTAssertEqual(widget.chatData, "x")
        XCTAssertTrue(widget.allowQueries)
        XCTAssertFalse(widget.captionAbove)

        let json = String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
        XCTAssertEqual(RelayWidgetProps(propsValue: json), widget)
    }

    func testMarkdownAboveDoesNotConsumeWidgetState() throws {
        let object: [String: Any] = ["html": "<b>Vote</b>", "caption_above": true, "public_data": String(repeating: "я", count: 512)]
        let widget = try XCTUnwrap(RelayWidgetProps(propsValue: object))
        XCTAssertTrue(widget.captionAbove)
        XCTAssertEqual(widget.publicData?.utf8.count, 1024)
        let json = String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
        XCTAssertEqual(RelayWidgetProps(propsValue: json), widget)
    }

    func testRefusesMissingEmptyOversizedOrNULHTML() {
        XCTAssertNil(RelayWidgetProps(propsValue: nil))
        XCTAssertNil(RelayWidgetProps(propsValue: ["html": ""]))
        XCTAssertNil(RelayWidgetProps(propsValue: ["html": "   \n"]))
        XCTAssertNil(RelayWidgetProps(propsValue: ["html": String(repeating: "a", count: 32 * 1024 + 1)]))
        XCTAssertNotNil(RelayWidgetProps(propsValue: ["html": String(repeating: "a", count: 32 * 1024)]))
        XCTAssertNil(RelayWidgetProps(propsValue: ["html": "<b>\u{0}</b>"]))
        XCTAssertNil(RelayWidgetProps(propsValue: ["width": 10]))
    }

    func testStateOverItsLimitOrEmptyIsNull() throws {
        let widget = try XCTUnwrap(RelayWidgetProps(propsValue: ["html": "<p>", "public_data": String(repeating: "é", count: 513), "chat_data": ""]))
        XCTAssertNil(widget.publicData, "1026 bytes")
        XCTAssertNil(widget.chatData, "the empty string clears")
        let ok = try XCTUnwrap(RelayWidgetProps(propsValue: ["html": "<p>", "public_data": String(repeating: "é", count: 512)]))
        XCTAssertEqual(ok.publicData?.utf8.count, 1024)
    }

    func testNegativeAnchorsAreAuto() throws {
        let widget = try XCTUnwrap(RelayWidgetProps(propsValue: ["html": "<p>", "width": -5, "height": "120"]))
        XCTAssertEqual(widget.width, 0)
        XCTAssertEqual(widget.height, 120)
    }

    func testOnlyABotsPostAsksAndNeverInTheBackground() {
        let widget = RelayWidgetProps(html: "<p>", allowQueries: true)
        XCTAssertEqual(widget.flags(authorIsBot: true, channel: .direct(withAuthor: true), isForward: false),
                       .init(isCopy: false, canQuery: true, backgroundQuery: false, chatType: "private"))
        XCTAssertEqual(widget.flags(authorIsBot: true, channel: .group, isForward: false),
                       .init(isCopy: false, canQuery: true, backgroundQuery: false, chatType: "group"))
        XCTAssertEqual(widget.flags(authorIsBot: true, channel: .channel, isForward: false),
                       .init(isCopy: false, canQuery: true, backgroundQuery: false, chatType: "supergroup"))
        XCTAssertEqual(widget.flags(authorIsBot: false, channel: .direct(withAuthor: true), isForward: false),
                       .init(isCopy: false, canQuery: false, backgroundQuery: false, chatType: "private"))
        XCTAssertEqual(widget.flags(authorIsBot: true, channel: .direct(withAuthor: true), isForward: true),
                       .init(isCopy: true, canQuery: false, backgroundQuery: false, chatType: nil))
        XCTAssertFalse(RelayWidgetProps(html: "<p>").flags(authorIsBot: true, channel: .direct(withAuthor: true), isForward: false).canQuery)
    }

    func testViewerIdIsStableAndInTheSDKsRange() {
        // The same value the plugin computes (infra/relay-browser/server: tgViewerID), pinned.
        let id = RelayWidgetProps.viewerId(userId: "nuipssyk1bdmibtbi9wo8ifwie")
        XCTAssertEqual(id, RelayWidgetProps.viewerId(userId: "nuipssyk1bdmibtbi9wo8ifwie"))
        XCTAssertGreaterThanOrEqual(id, 1)
        XCTAssertLessThanOrEqual(id, (Int64(1) << 53) - 1)
        XCTAssertNotEqual(id, RelayWidgetProps.viewerId(userId: "mejmkd65opf3bqdte6zgka6hyo"))
        XCTAssertEqual(id, 6_233_396_936_116_464)
        XCTAssertEqual(RelayWidgetProps.viewerId(userId: "mejmkd65opf3bqdte6zgka6hyo"), 3_629_471_042_912_807)
        XCTAssertEqual(RelayWidgetProps.viewerId(userId: ""), 4_719_389_940_917_042)
    }
}
