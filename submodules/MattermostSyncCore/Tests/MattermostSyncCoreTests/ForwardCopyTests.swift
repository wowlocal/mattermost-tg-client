import XCTest
@testable import MattermostSyncCore

final class ForwardCopyTests: XCTestCase {
    private let a = String(repeating: "a", count: 26)
    private let b = String(repeating: "b", count: 26)

    func testRouteChoice() {
        // Public posts and forwards within the source's own channel stay Mattermost's forward.
        XCTAssertEqual(ForwardRoute.choose(sourceChannelType: "O", sourceChannelId: "s", targetChannelId: "t", serverCopyAvailable: true), .permalink)
        XCTAssertEqual(ForwardRoute.choose(sourceChannelType: "D", sourceChannelId: "s", targetChannelId: "s", serverCopyAvailable: true), .permalink)
        XCTAssertEqual(ForwardRoute.choose(sourceChannelType: "P", sourceChannelId: "s", targetChannelId: "s", serverCopyAvailable: false), .permalink)
        // DMs, GMs and private channels into another chat: the server's copy, else one made here.
        for type in ["D", "G", "P"] {
            XCTAssertEqual(ForwardRoute.choose(sourceChannelType: type, sourceChannelId: "s", targetChannelId: "t", serverCopyAvailable: true), .serverCopy, type)
            XCTAssertEqual(ForwardRoute.choose(sourceChannelType: type, sourceChannelId: "s", targetChannelId: "t", serverCopyAvailable: false), .copy, type)
        }
    }

    func testFeatureRequestAndAnswer() throws {
        XCTAssertTrue(RelayForwardCopy.isAvailable(configResponse: ["features": ["hub", "forward_copy"]]))
        XCTAssertFalse(RelayForwardCopy.isAvailable(configResponse: ["features": ["hub"]]))
        XCTAssertFalse(RelayForwardCopy.isAvailable(configResponse: [:]))
        let all = RelayForwardCopy.requestBody(postId: a, targetChannelId: b, fileIds: nil)
        XCTAssertEqual(all["post_id"] as? String, a)
        XCTAssertEqual(all["target_channel_id"] as? String, b)
        XCTAssertNil(all["file_ids"])
        XCTAssertEqual(RelayForwardCopy.requestBody(postId: a, targetChannelId: b, fileIds: [])["file_ids"] as? [String], [])
        XCTAssertEqual(RelayForwardCopy.requestBody(postId: a, targetChannelId: b, fileIds: ["f"])["file_ids"] as? [String], ["f"])

        let answer = #"{"ok":true,"source_post_id":"\#(a)","files":[],"file_id_map":{"old":"new"},"message":"hi","props":{"relay_voice":{"v":1}},"relay_forward":{"v":1,"from_user_id":"\#(b)","original_post_id":"\#(a)"}}"#
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any])
        let copy = try XCTUnwrap(RelayForwardCopy.Copy(json: object))
        XCTAssertEqual(copy.sourcePostId, a)
        XCTAssertEqual(copy.fileIdMap, ["old": "new"])
        XCTAssertEqual(copy.message, "hi")
        XCTAssertNotNil(copy.props["relay_voice"])
        XCTAssertEqual(RelayForwardMarker(propsValue: copy.marker)?.fromUserId, b)
        XCTAssertNil(RelayForwardCopy.Copy(json: ["source_post_id": a, "relay_forward": ["from_user_id": "x"]]))
    }

    func testUnsupportedAnswers() {
        func json(_ s: String) -> Data { return s.data(using: .utf8)! }
        // An older plugin's unknown route, the route off, the plugin missing (Mattermost's own 404), plugins off.
        XCTAssertTrue(RelayForwardCopy.isUnsupported(status: 404, body: json(#"{"ok":false,"error":"not_found","detail":"unknown route"}"#)))
        XCTAssertTrue(RelayForwardCopy.isUnsupported(status: 404, body: json(#"{"ok":false,"error":"forward_disabled"}"#)))
        XCTAssertTrue(RelayForwardCopy.isUnsupported(status: 404, body: json(#"{"id":"api.plugin.not_found","message":"…","status_code":404}"#)))
        XCTAssertTrue(RelayForwardCopy.isUnsupported(status: 404, body: json("404 page not found")))
        XCTAssertTrue(RelayForwardCopy.isUnsupported(status: 501, body: json("")))
        // Refusals of this forward are answers.
        XCTAssertFalse(RelayForwardCopy.isUnsupported(status: 404, body: json(#"{"ok":false,"error":"source_not_found"}"#)))
        XCTAssertFalse(RelayForwardCopy.isUnsupported(status: 404, body: json(#"{"ok":false,"error":"no_channel"}"#)))
        XCTAssertFalse(RelayForwardCopy.isUnsupported(status: 403, body: json(#"{"ok":false,"error":"cannot_post"}"#)))
        XCTAssertFalse(RelayForwardCopy.isUnsupported(status: 500, body: json("")))
    }

    func testChannelMentionsAreQuieted() {
        let wj = "\u{2060}"
        XCTAssertEqual(RelayForwardCopy.quietingChannelMentions("@channel look"), "@\(wj)channel look")
        XCTAssertEqual(RelayForwardCopy.quietingChannelMentions("hi @all, and @HERE."), "hi @\(wj)all, and @\(wj)HERE.")
        // Not channel-wide mentions: users, emails, longer words.
        for text in ["@carol", "mail me@all.com", "@channels", "@all-hands", "@here_now", "no mentions"] {
            XCTAssertEqual(RelayForwardCopy.quietingChannelMentions(text), text, text)
        }
    }

    func testMarker() throws {
        let value: [String: Any] = ["v": 1, "from_user_id": a, "from_display_name": " Виталик ", "from_username": "agent-vitalik",
                                    "from_channel_id": b, "original_post_id": b, "original_create_at": NSNumber(value: 1796643029023 as Int64)]
        let marker = try XCTUnwrap(RelayForwardMarker(propsValue: value))
        XCTAssertEqual(marker, RelayForwardMarker(fromUserId: a, fromDisplayName: "Виталик", fromUsername: "agent-vitalik", fromChannelId: b, originalPostId: b, originalCreateAt: 1796643029023))
        XCTAssertEqual(marker.displayName, "Виталик")
        // As the server's JSON decodes it (and as a JSON string).
        let data = try JSONSerialization.data(withJSONObject: value)
        XCTAssertEqual(RelayForwardMarker(propsValue: try JSONSerialization.jsonObject(with: data)), marker)
        XCTAssertEqual(RelayForwardMarker(propsValue: String(data: data, encoding: .utf8)), marker)
        // Without a name: @username; without a date: 0; a bad channel id is dropped.
        let bare = try XCTUnwrap(RelayForwardMarker(propsValue: ["from_user_id": a, "original_post_id": b, "from_username": "dave", "from_channel_id": "x", "original_create_at": true]))
        XCTAssertEqual(bare.displayName, "@dave")
        XCTAssertEqual(bare.originalCreateAt, 0)
        XCTAssertEqual(bare.fromChannelId, "")
        // Not a marker.
        XCTAssertNil(RelayForwardMarker(propsValue: nil))
        XCTAssertNil(RelayForwardMarker(propsValue: ["from_user_id": "short", "original_post_id": b]))
        XCTAssertNil(RelayForwardMarker(propsValue: ["from_user_id": a]))
        XCTAssertNil(RelayForwardMarker(propsValue: "not json"))
        // A webhook's override name.
        XCTAssertEqual(RelayForwardMarker(propsValue: ["from_user_id": a, "original_post_id": b, "from_display_name": "Build Bot", "from_override": true])?.fromOverride, true)
        XCTAssertEqual(RelayForwardMarker(propsValue: ["from_user_id": a, "original_post_id": b, "from_override": true])?.fromOverride, false)
        XCTAssertEqual(marker.fromOverride, false)
        // Long names are cut.
        let long = try XCTUnwrap(RelayForwardMarker(propsValue: ["from_user_id": a, "original_post_id": b, "from_display_name": String(repeating: "x", count: 500)]))
        XCTAssertEqual(long.fromDisplayName.count, RelayForwardMarker.maxNameLength)
    }
}
