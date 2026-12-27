import XCTest
@testable import NewTopicSlots

/// The new-topic slot of a bot forum's "New Chat" (bot topics, docs/relay-bot-topics.md): which message becomes the
/// topic's root and which ones wait for it, across delivery, failure, removal and the removal that delivery itself
/// causes (the Local → Cloud rewrite).
final class MattermostNewTopicSlotsTests: XCTestCase {
    typealias Slots = MattermostNewTopicSlots<Int, String>

    func testFirstSendIsTheRootOthersWait() {
        var slots = Slots()
        XCTAssertEqual(slots.begin(chat: "dm", message: 1, groupingKey: nil), .root)
        XCTAssertEqual(slots.begin(chat: "dm", message: 2, groupingKey: nil), .waiting)
        XCTAssertEqual(slots.begin(chat: "dm", message: 3, groupingKey: nil), .waiting)
        // Another chat has its own slot.
        XCTAssertEqual(slots.begin(chat: "other", message: 4, groupingKey: nil), .root)
    }

    func testAlbumIsOnePostWithItsRoot() {
        var slots = Slots()
        XCTAssertEqual(slots.begin(chat: "dm", message: 1, groupingKey: 77), .root)
        XCTAssertEqual(slots.begin(chat: "dm", message: 2, groupingKey: 77), .rootPart)
        XCTAssertEqual(slots.begin(chat: "dm", message: 3, groupingKey: 78), .waiting)
        XCTAssertEqual(slots.begin(chat: "dm", message: 4, groupingKey: nil), .waiting)
    }

    func testARetriedRootNeverWaitsForItself() {
        var slots = Slots()
        XCTAssertEqual(slots.begin(chat: "dm", message: 1, groupingKey: nil), .root)
        XCTAssertEqual(slots.begin(chat: "dm", message: 1, groupingKey: nil), .root)
    }

    func testDeliveryWinsOverTheRewriteRemoval() {
        var slots = Slots()
        _ = slots.begin(chat: "dm", message: 1, groupingKey: nil)
        _ = slots.begin(chat: "dm", message: 2, groupingKey: nil)
        XCTAssertTrue(slots.delivered(chat: "dm", roots: [1]))
        // The rewrite removes the Local root from the pending set: that is no "root gone".
        XCTAssertFalse(slots.rootGone(chat: "dm", root: 1))
        // A send made before the waiting ones moved still waits (it joins the move), never a second root.
        XCTAssertEqual(slots.begin(chat: "dm", message: 3, groupingKey: nil), .waiting)
        slots.finished(chat: "dm", root: 1)
        XCTAssertNil(slots.slot("dm"))
        // Afterwards "New Chat" starts the next topic.
        XCTAssertEqual(slots.begin(chat: "dm", message: 4, groupingKey: nil), .root)
    }

    func testFinishingAnOlderRootLeavesANewerSlot() {
        var slots = Slots()
        _ = slots.begin(chat: "dm", message: 1, groupingKey: nil)
        XCTAssertTrue(slots.delivered(chat: "dm", roots: [1]))
        slots.finished(chat: "dm", root: 1)
        XCTAssertEqual(slots.begin(chat: "dm", message: 5, groupingKey: nil), .root)
        // A late completion of root 1 must not free root 5's slot.
        slots.finished(chat: "dm", root: 1)
        XCTAssertEqual(slots.slot("dm")?.root, 5)
    }

    func testRootGoneBeforeDeliveryFreesTheSlot() {
        var slots = Slots()
        _ = slots.begin(chat: "dm", message: 1, groupingKey: nil)
        _ = slots.begin(chat: "dm", message: 2, groupingKey: nil)
        XCTAssertTrue(slots.rootGone(chat: "dm", root: 1))
        // The oldest waiting message is sent again and takes the slot.
        XCTAssertEqual(slots.begin(chat: "dm", message: 2, groupingKey: nil), .root)
        // A stale "gone" of the old root changes nothing.
        XCTAssertFalse(slots.rootGone(chat: "dm", root: 1))
        XCTAssertEqual(slots.slot("dm")?.root, 2)
    }

    func testFailure() {
        var slots = Slots()
        _ = slots.begin(chat: "dm", message: 1, groupingKey: nil)
        XCTAssertFalse(slots.failed(chat: "dm", roots: [9]))
        XCTAssertTrue(slots.failed(chat: "dm", roots: [1]))
        XCTAssertNil(slots.slot("dm"))
        // A delivered root no longer fails its slot (a late error of another request).
        _ = slots.begin(chat: "dm", message: 2, groupingKey: nil)
        XCTAssertTrue(slots.delivered(chat: "dm", roots: [2]))
        XCTAssertFalse(slots.failed(chat: "dm", roots: [2]))
    }
}
