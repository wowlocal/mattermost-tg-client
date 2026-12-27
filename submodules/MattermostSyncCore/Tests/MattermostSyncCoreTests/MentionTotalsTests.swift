import XCTest
@testable import MattermostSyncCore

final class MentionTotalsTests: XCTestCase {
    func testOnlyChannelsCount() {
        XCTAssertTrue(MentionTotals.showsMentionBadge(isChannel: true, isGroupMessage: false))
        // DMs and GMs: Mattermost counts every message as a mention.
        XCTAssertFalse(MentionTotals.showsMentionBadge(isChannel: false, isGroupMessage: false))
        XCTAssertFalse(MentionTotals.showsMentionBadge(isChannel: true, isGroupMessage: true))
    }

    func testTotalSumsBadgeChannels() {
        let channels = [
            MentionTotals.Channel(showsMentionBadge: true, mentionCount: 2),
            MentionTotals.Channel(showsMentionBadge: false, mentionCount: 7),
            MentionTotals.Channel(showsMentionBadge: true, mentionCount: 0),
            MentionTotals.Channel(showsMentionBadge: true, mentionCount: 1),
        ]
        XCTAssertEqual(MentionTotals.total(channels), 3)
        XCTAssertEqual(MentionTotals.total([]), 0)
    }

    func testNegativeCountsAreNone() {
        XCTAssertEqual(MentionTotals.total([MentionTotals.Channel(showsMentionBadge: true, mentionCount: -3), MentionTotals.Channel(showsMentionBadge: true, mentionCount: 4)]), 4)
    }

    func testReadOnAnotherDeviceClears() {
        // The server's member counter goes to 0 when the channel is viewed anywhere: the channel adds nothing.
        var channels = [MentionTotals.Channel(showsMentionBadge: true, mentionCount: 3)]
        XCTAssertEqual(MentionTotals.total(channels), 3)
        channels[0].mentionCount = 0
        XCTAssertEqual(MentionTotals.total(channels), 0)
    }

    func testUnreadAgainstLastViewed() {
        XCTAssertTrue(MentionTotals.isUnread(createAt: 1001, lastViewedAt: 1000))
        XCTAssertFalse(MentionTotals.isUnread(createAt: 1000, lastViewedAt: 1000))
        XCTAssertFalse(MentionTotals.isUnread(createAt: 900, lastViewedAt: 1000))
    }

    func testUnreadFirstKeepsOrder() {
        let items = [(id: "a", unread: false), (id: "b", unread: true), (id: "c", unread: false), (id: "d", unread: true)]
        XCTAssertEqual(MentionTotals.unreadFirst(items, isUnread: { $0.unread }).map(\.id), ["b", "d", "a", "c"])
        XCTAssertEqual(MentionTotals.unreadFirst([Int](), isUnread: { _ in true }), [])
    }

    func testActivityBadge() {
        XCTAssertNil(MentionTotals.activityBadge(unreadThreads: 0, threadMentions: 0, mentions: 0))
        XCTAssertEqual(MentionTotals.activityBadge(unreadThreads: 2, threadMentions: 0, mentions: 0)?.text, "2")
        XCTAssertEqual(MentionTotals.activityBadge(unreadThreads: 2, threadMentions: 0, mentions: 0)?.isAccent, false)
        XCTAssertEqual(MentionTotals.activityBadge(unreadThreads: 2, threadMentions: 0, mentions: 1)?.text, "@3")
        XCTAssertEqual(MentionTotals.activityBadge(unreadThreads: 1, threadMentions: 1, mentions: 0)?.text, "@1")
        XCTAssertEqual(MentionTotals.activityBadge(unreadThreads: 0, threadMentions: 0, mentions: 4)?.isAccent, true)
    }
}
