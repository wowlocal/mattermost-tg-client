import XCTest
@testable import MattermostSyncCore

final class BotTopicsTests: XCTestCase {
    func testWhichDMsAreForums() {
        XCTAssertTrue(BotTopics.isForum(override: .auto, perBot: nil, style: .thread, storedThreadEvidence: false))
        XCTAssertFalse(BotTopics.isForum(override: .auto, perBot: nil, style: .flat, storedThreadEvidence: true))
        // Unknown style: the stored DM decides, as thread follow does.
        XCTAssertTrue(BotTopics.isForum(override: .auto, perBot: nil, style: nil, storedThreadEvidence: true))
        XCTAssertFalse(BotTopics.isForum(override: .auto, perBot: nil, style: nil, storedThreadEvidence: false))
        // The debug override wins, a per-bot one over the global one.
        XCTAssertTrue(BotTopics.isForum(override: .on, perBot: nil, style: .flat, storedThreadEvidence: false))
        XCTAssertFalse(BotTopics.isForum(override: .off, perBot: nil, style: .thread, storedThreadEvidence: true))
        XCTAssertTrue(BotTopics.isForum(override: .off, perBot: .on, style: nil, storedThreadEvidence: false))
        XCTAssertFalse(BotTopics.isForum(override: .on, perBot: .off, style: .thread, storedThreadEvidence: true))
        XCTAssertTrue(BotTopics.isForum(override: .on, perBot: .auto, style: .thread, storedThreadEvidence: false))
    }

    func testTopicRootsAndThreadIds() {
        // The person's top-level post is a topic at once (user-managed: sending from "New Chat" creates one).
        XCTAssertTrue(BotTopics.isTopicRoot(isOwn: true, hasReplies: false, isSystem: false))
        // A bot's notification without replies stays in the feed; with replies it is a topic.
        XCTAssertFalse(BotTopics.isTopicRoot(isOwn: false, hasReplies: false, isSystem: false))
        XCTAssertTrue(BotTopics.isTopicRoot(isOwn: false, hasReplies: true, isSystem: false))
        XCTAssertFalse(BotTopics.isTopicRoot(isOwn: true, hasReplies: true, isSystem: true))
        // A slash command posted as text is no topic (unless someone answered in its thread).
        XCTAssertFalse(BotTopics.isTopicRoot(isOwn: true, hasReplies: false, isSystem: false, text: "/new"))
        XCTAssertTrue(BotTopics.isTopicRoot(isOwn: true, hasReplies: true, isSystem: false, text: "/approve always"))
        // Root: its own local id; reply: its root's; flat: none.
        XCTAssertEqual(BotTopics.threadId(rootLocalId: nil, ownLocalId: 1 << 30, isTopicRoot: true), Int64(1 << 30))
        XCTAssertEqual(BotTopics.threadId(rootLocalId: 1 << 30, ownLocalId: (1 << 30) + 16, isTopicRoot: false), Int64(1 << 30))
        XCTAssertNil(BotTopics.threadId(rootLocalId: nil, ownLocalId: 5, isTopicRoot: false))
    }

    func testTitles() {
        // Telegram's own placeholder: the first 16 characters (of the first line here).
        XCTAssertEqual(BotTopics.title(stored: nil, rootText: "Add Anna to App Store Connect", fileName: nil), "Add Anna to App ")
        XCTAssertEqual(BotTopics.title(stored: nil, rootText: "Hi\nplease look at this", fileName: nil), "Hi")
        XCTAssertEqual(BotTopics.title(stored: "  ", rootText: "Short", fileName: nil), "Short")
        XCTAssertEqual(BotTopics.title(stored: "Trip to Rome", rootText: "Plan a trip", fileName: nil), "Trip to Rome")
        XCTAssertEqual(BotTopics.title(stored: nil, rootText: "", fileName: "invoice-2026-11.pdf"), "invoice-2026-11.")
        XCTAssertEqual(BotTopics.title(stored: nil, rootText: "  ", fileName: nil), "New Thread")
    }

    func testIconColorIsStableAndTelegrams() {
        let a = BotTopics.iconColor(rootPostId: "es4rn9kjkjbqxb1inxembof1cc")
        XCTAssertEqual(a, BotTopics.iconColor(rootPostId: "es4rn9kjkjbqxb1inxembof1cc"))
        XCTAssertTrue(BotTopics.iconColors.contains(a))
        let spread = Set((0 ..< 60).map { BotTopics.iconColor(rootPostId: "post\($0)") })
        XCTAssertGreaterThan(spread.count, 3)
    }

    func testReadState() {
        let root = BotTopics.Message(localId: 100, createAt: 1000, isIncoming: false)
        let a1 = BotTopics.Message(localId: 116, createAt: 2000, isIncoming: true)
        let a2 = BotTopics.Message(localId: 132, createAt: 3000, isIncoming: true)
        let a2part = BotTopics.Message(localId: 133, createAt: 3000, isIncoming: true, isLaterPart: true)

        // Not followed: nothing unread, everything read.
        XCTAssertEqual(BotTopics.readState(messages: [root, a1], lastViewedAt: nil, serverUnread: nil),
                       BotTopics.ReadState(incomingUnreadCount: 0, maxIncomingReadId: 116, maxKnownMessageId: 116, maxOutgoingReadId: 116))
        // Viewed after the first answer: the second is unread (its later file part never counts), the view opens after a1.
        XCTAssertEqual(BotTopics.readState(messages: [root, a1, a2, a2part], lastViewedAt: 2500, serverUnread: nil),
                       BotTopics.ReadState(incomingUnreadCount: 1, maxIncomingReadId: 116, maxKnownMessageId: 133, maxOutgoingReadId: 133))
        // The server's count wins (replies not stored yet).
        XCTAssertEqual(BotTopics.readState(messages: [root, a1], lastViewedAt: 1500, serverUnread: 3).incomingUnreadCount, 3)
        // All read: the read id is the newest message.
        XCTAssertEqual(BotTopics.readState(messages: [root, a1, a2], lastViewedAt: 5000, serverUnread: 0).maxIncomingReadId, 132)
        // A bot's topic never viewed: the read id is its root (never ≤ 1, which would open the oldest message).
        let botRoot = BotTopics.Message(localId: 200, createAt: 4000, isIncoming: true)
        let botReply = BotTopics.Message(localId: 216, createAt: 4100, isIncoming: true)
        XCTAssertEqual(BotTopics.readState(messages: [botRoot, botReply], lastViewedAt: 0, serverUnread: nil),
                       BotTopics.ReadState(incomingUnreadCount: 2, maxIncomingReadId: 200, maxKnownMessageId: 216, maxOutgoingReadId: 216))
        // Own follow-up after the last view is not unread.
        let own = BotTopics.Message(localId: 148, createAt: 4000, isIncoming: false)
        XCTAssertEqual(BotTopics.readState(messages: [root, a1, own], lastViewedAt: 2500, serverUnread: nil).incomingUnreadCount, 0)
    }

    /// QA 2026-12-14: a sticky forum DM whose bot is seen answering flat leaves forum mode (its answers would land in
    /// "New Chat" while the person waits in the topic); the override still wins; an unknown or thread style keeps it.
    func testStickyForumEndsWhenTheBotAnswersFlat() {
        XCTAssertEqual(BotTopics.stickyDecision(effective: .auto, style: .flat, isSticky: true), false)
        XCTAssertEqual(BotTopics.stickyDecision(effective: .auto, style: nil, isSticky: true), true)
        XCTAssertEqual(BotTopics.stickyDecision(effective: .auto, style: .thread, isSticky: true), true)
        XCTAssertNil(BotTopics.stickyDecision(effective: .auto, style: nil, isSticky: false))
        XCTAssertNil(BotTopics.stickyDecision(effective: .auto, style: .thread, isSticky: false))
        XCTAssertEqual(BotTopics.stickyDecision(effective: .auto, style: .flat, isSticky: false), false)
        XCTAssertEqual(BotTopics.stickyDecision(effective: .on, style: .flat, isSticky: false), true)
        XCTAssertEqual(BotTopics.stickyDecision(effective: .off, style: .thread, isSticky: true), false)
    }

    func testCaptionlessVoiceRootIsCalledAVoiceMessage() {
        XCTAssertEqual(BotTopics.title(stored: nil, rootText: "", fileName: "Voice message 2026-12-14 22.31.05.ogg", mediaLabel: "Voice Message"), "Voice Message")
        XCTAssertEqual(BotTopics.title(stored: nil, rootText: "Привет", fileName: "x.ogg", mediaLabel: "Voice Message"), "Привет")
        XCTAssertEqual(BotTopics.title(stored: "Погода", rootText: "", fileName: "x.ogg", mediaLabel: "Voice Message"), "Погода")
        XCTAssertEqual(BotTopics.title(stored: nil, rootText: "", fileName: "report-2026.pdf"), "report-2026.pdf")
    }

    func testReplyStyleFromTheNewestAnsweredTurn() {
        let bot = "bot", me = "me"
        typealias P = BotTopics.StylePost
        // Newest first: a flat answer to the newest root wins over an old thread reply.
        let flat = [P(id: "a2", userId: bot, rootId: "", message: "answer"), P(id: "r2", userId: me, rootId: "", message: "question"),
                    P(id: "a1", userId: bot, rootId: "r1", message: "old thread answer"), P(id: "r1", userId: me, rootId: "", message: "old")]
        XCTAssertEqual(BotTopics.replyStyle(newestFirst: flat, botUserId: bot, ownUserId: me), .flat)
        let thread = [P(id: "a2", userId: bot, rootId: "r2", message: "answer"), P(id: "r2", userId: me, rootId: "", message: "question")]
        XCTAssertEqual(BotTopics.replyStyle(newestFirst: thread, botUserId: bot, ownUserId: me), .thread)
        // An unanswered newest root, commands and plugin notes decide nothing.
        let unanswered = [P(id: "n", userId: bot, rootId: "", message: "note", fromPlugin: true), P(id: "c", userId: me, rootId: "", message: "/stop"),
                          P(id: "r3", userId: me, rootId: "", message: "new question")]
        XCTAssertNil(BotTopics.replyStyle(newestFirst: unanswered, botUserId: bot, ownUserId: me))
        XCTAssertEqual(BotTopics.replyStyle(newestFirst: unanswered + thread, botUserId: bot, ownUserId: me), .thread)
        // A bot's own thread root (an app task) and a system post after the person's root are no flat answer.
        let task = [P(id: "t1r", userId: bot, rootId: "t1", message: "task step"), P(id: "t1", userId: bot, rootId: "", message: "Task"),
                    P(id: "s", userId: bot, rootId: "", message: "joined", isSystem: true)]
        XCTAssertEqual(BotTopics.replyStyle(newestFirst: task + thread, botUserId: bot, ownUserId: me), .thread)
        XCTAssertNil(BotTopics.replyStyle(newestFirst: task + [P(id: "r9", userId: me, rootId: "", message: "q")], botUserId: bot, ownUserId: me))
    }
}
