import XCTest
@testable import MattermostSyncCore

final class AgentProgressTextTests: XCTestCase {
    func testHermesProgressPostsAreProgress() {
        XCTAssertEqual(AgentProgressText.kind(of: "📖 client_browser_page_text..."), .progress)
        XCTAssertEqual(AgentProgressText.kind(of: "📖 client_browser_page_text...\n🐍 Running code import re from decimal import Decimal..."), .progress)
        XCTAssertEqual(AgentProgressText.kind(of: "🔍 Searching the web"), .progress)
        XCTAssertEqual(AgentProgressText.kind(of: "🔍 web_search: \"flights to Lisbon\" (×2)"), .progress)
        XCTAssertEqual(AgentProgressText.kind(of: "💻 terminal\n```\nls -la\n```"), .progress)
        XCTAssertEqual(AgentProgressText.kind(of: "⚙️ execute_code([\"code\"])\nprint(1)"), .progress)
        XCTAssertEqual(AgentProgressText.kind(of: "🧠 Self-improvement review: saved a skill"), .progress)
    }

    func testAnswersAreAnswers() {
        XCTAssertEqual(AgentProgressText.kind(of: "The kettle you selected costs **$41**."), .answer)
        XCTAssertEqual(AgentProgressText.kind(of: "✅ Готово"), .answer)
        XCTAssertEqual(AgentProgressText.kind(of: "👍"), .answer)
        XCTAssertEqual(AgentProgressText.kind(of: "🍎 apples\n🍌 bananas"), .answer)
        XCTAssertEqual(AgentProgressText.kind(of: "📖 client_browser_page_text...\nHere is what I found"), .answer)
        XCTAssertEqual(AgentProgressText.kind(of: ""), .answer)
        XCTAssertEqual(AgentProgressText.kind(of: "💻 terminal"), .answer)  // a bare identifier only counts before a code block
    }

    func testTranscriptEcho() {
        XCTAssertEqual(AgentProgressText.kind(of: "🎙️ \"what is the weather\""), .transcript)
        XCTAssertEqual(AgentProgressText.kind(of: "🎙 \"hi\""), .transcript)
    }
}

final class AgentTurnsTests: XCTestCase {
    let dm = "dm1", bot = "bot1"
    let t0: Int64 = 1_000_000

    private func threadBot() -> AgentTurns {
        return AgentTurns(styles: ["bot1": .thread])
    }

    func testKnownThreadBotOpensRightAfterSend() {
        var turns = threadBot()
        let effects = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "find flights", at: t0, sendElapsedMs: 300)
        XCTAssertEqual(effects, [.openThread(channelId: dm, rootPostId: "r1", trigger: .sent)])
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 1_000), .waiting)
        // The first reply doesn't open it again.
        let reply = turns.botPosted(channelId: dm, botUserId: bot, postId: "p1", rootId: "r1", message: "🔍 Searching the web", at: t0 + 2_000)
        XCTAssertEqual(reply, [])
    }

    func testSlowConfirmationOrFilesWaitForTheFirstReply() {
        for (elapsed, files) in [(Double?.some(2_000), false), (Double?.some(200), true)] {
            var turns = threadBot()
            XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: elapsed, hasFiles: files), [])
            XCTAssertEqual(turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Hello!", at: t0 + 3_000), [.openThread(channelId: dm, rootPostId: "r1", trigger: .firstReply)])
        }
    }

    func testFirstReplyOpensOnlyWithin90sAndNeverForAnotherDevice() {
        var late = AgentTurns()
        _ = late.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 200)
        XCTAssertEqual(late.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Hello!", at: t0 + 91_000), [.styleLearned(botUserId: bot, style: .thread)])
        var onTime = AgentTurns()
        _ = onTime.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 200)
        XCTAssertEqual(onTime.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Hello!", at: t0 + 89_000), [.styleLearned(botUserId: bot, style: .thread), .openThread(channelId: dm, rootPostId: "r1", trigger: .firstReply)])
        var elsewhere = threadBot()
        _ = elsewhere.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: nil)
        XCTAssertEqual(elsewhere.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Hello!", at: t0 + 3_000), [])
    }

    func testFollowUpInAThreadBecomesTheTurnWithoutOpening() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r2", message: "new", at: t0, sendElapsedMs: 100)
        // The person goes back to an older thread and replies there.
        turns.ownReplyPosted(channelId: dm, botUserId: bot, postId: "f1", rootId: "r1", at: t0 + 5_000)
        XCTAssertEqual(turns.turn(channelId: dm)?.rootPostId, "r1")
        XCTAssertEqual(turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 5_500), "r1")
        // The reply's echo doesn't start the turn again.
        turns.ownReplyPosted(channelId: dm, botUserId: bot, postId: "f1", rootId: "r1", at: t0 + 5_600)
        XCTAssertEqual(turns.turn(channelId: dm)?.startedAt, t0 + 5_000)
        XCTAssertEqual(turns.footer(of: turns.turn(channelId: dm)!, at: t0 + 6_000), .replying)
        XCTAssertEqual(turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Sure.", at: t0 + 8_000), [])
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 12_000), .answered)
        // A silent follow-up never reads "No reply yet", and a flat post during it teaches nothing.
        turns.ownReplyPosted(channelId: dm, botUserId: bot, postId: "f2", rootId: "r1", at: t0 + 20_000)
        XCTAssertEqual(turns.botPosted(channelId: dm, botUserId: bot, postId: "x", rootId: "", message: "Unrelated.", at: t0 + 21_000), [])
        XCTAssertNil(turns.footer(of: turns.turn(channelId: dm)!, at: t0 + 90_000))
        XCTAssertEqual(turns.settle(at: t0 + 200_000), [])
    }

    func testFlatIsLearnedOnlyWhenTheTurnEndsWithoutAThreadReply() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        XCTAssertEqual(turns.botPosted(channelId: dm, botUserId: bot, postId: "n1", rootId: "", message: "Heads up: maintenance tonight.", at: t0 + 1_000), [.answeredFlat(channelId: dm, rootPostId: "r1", answerPostId: "n1")])
        XCTAssertEqual(turns.style(botUserId: bot), .thread)
        // The real answer comes in the thread: nothing flat is learned.
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "p1", rootId: "r1", message: "🔍 Searching the web", at: t0 + 2_000)
        XCTAssertEqual(turns.footer(of: turns.turn(channelId: dm)!, at: t0 + 2_500), .replying)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Here.", at: t0 + 4_000)
        XCTAssertEqual(turns.settle(at: t0 + 60_000), [])
        XCTAssertEqual(turns.style(botUserId: bot), .thread)
        // A turn that ends flat: learned once the silence window has passed.
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r2", message: "again", at: t0 + 100_000, sendElapsedMs: 100)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "a2", rootId: "", message: "Flat answer.", at: t0 + 103_000)
        XCTAssertEqual(turns.settle(at: t0 + 120_000), [])
        XCTAssertEqual(turns.settle(at: t0 + 134_000), [.styleLearned(botUserId: bot, style: .flat)])
        XCTAssertEqual(turns.settle(at: t0 + 140_000), [])
    }

    func testUnknownBotLearnsThreadsOnTheFirstReplyAndOpensThen() {
        var turns = AgentTurns()
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 200), [])
        let effects = turns.botPosted(channelId: dm, botUserId: bot, postId: "p1", rootId: "r1", message: "🐍 Running code", at: t0 + 1_500)
        XCTAssertEqual(effects, [.styleLearned(botUserId: bot, style: .thread), .openThread(channelId: dm, rootPostId: "r1", trigger: .firstReply)])
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 2_000), .working)
        // The next send opens at once.
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r2", message: "more", at: t0 + 60_000, sendElapsedMs: 250), [.openThread(channelId: dm, rootPostId: "r2", trigger: .sent)])
    }

    func testFlatBotNeverOpensAndLearnsFlat() {
        var turns = AgentTurns()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 200)
        // Style unknown yet: the typing may belong to a thread, so it is mirrored (unseen unless the thread is open).
        XCTAssertEqual(turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 500), "r1")
        let progress = turns.botPosted(channelId: dm, botUserId: bot, postId: "p1", rootId: "", message: "📖 client_browser_page_text...", at: t0 + 1_000)
        XCTAssertEqual(progress, [])
        let answer = turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "", message: "It costs $41.", at: t0 + 4_000)
        XCTAssertEqual(answer, [.answeredFlat(channelId: dm, rootPostId: "r1", answerPostId: "a1")])
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 5_000), .answered)
        XCTAssertEqual(turns.settle(at: t0 + 35_000), [.styleLearned(botUserId: bot, style: .flat)])
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r2", message: "and?", at: t0 + 60_000, sendElapsedMs: 200), [])
        // Known flat: its typing stays in the DM.
        XCTAssertNil(turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 61_000))
    }

    func testThreadEvidenceWinsBackAfterAFlatTurn() {
        var turns = AgentTurns(styles: ["bot1": .flat])
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 200)
        let effects = turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Hello", at: t0 + 2_000)
        XCTAssertEqual(effects, [.styleLearned(botUserId: bot, style: .thread), .openThread(channelId: dm, rootPostId: "r1", trigger: .firstReply)])
    }

    func testTheEchoBeforeTheSendersConfirmationStillOpensOnce() {
        var turns = threadBot()
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: nil), [])
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0 + 50, sendElapsedMs: 300), [.openThread(channelId: dm, rootPostId: "r1", trigger: .sent)])
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0 + 90, sendElapsedMs: 300), [])
        XCTAssertEqual(turns.turn(channelId: dm)?.startedAt, t0)
    }

    func testSlashCommandsAreNoTurnAndEndThePreviousOne() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r0", message: "hi", at: t0, sendElapsedMs: 100)
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "/new", at: t0 + 1_000, sendElapsedMs: 100), [])
        XCTAssertNil(turns.turn(channelId: dm))
        XCTAssertNil(turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 1_500))
    }

    func testALateEchoOfAnOlderPostKeepsTheNewerTurn() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "a", message: "one", at: t0, sendElapsedMs: 100)
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "b", message: "two", at: t0 + 500, sendElapsedMs: 100)
        XCTAssertEqual(turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "a", message: "one", at: t0 + 900, sendElapsedMs: nil), [])
        XCTAssertEqual(turns.turn(channelId: dm)?.rootPostId, "b")
    }

    func testAProgressFlushAfterTheAnswerIsNotWork() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "p1", rootId: "r1", message: "🐍 Running code", at: t0 + 1_000)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Done.", at: t0 + 5_000)
        turns.botEdited(channelId: dm, postId: "p1", message: "🐍 Running code\n📖 client_browser_page_text...", at: t0 + 5_500)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 6_000), .answered)
    }

    func testFooter() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        var turn = turns.turn(channelId: dm)!
        XCTAssertEqual(turns.footer(of: turn, at: t0 + 1_000), .replying)
        XCTAssertEqual(turns.footer(of: turn, at: t0 + 40_000), .noReply)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Done.", at: t0 + 2_000)
        turn = turns.turn(channelId: dm)!
        XCTAssertNil(turns.footer(of: turn, at: t0 + 3_000))
        // A bot not known yet shows nothing until it shows a sign of life; one that never answers leaves no trace.
        var unknown = AgentTurns()
        _ = unknown.ownRootPosted(channelId: dm, botUserId: bot, postId: "r2", message: "hi", at: t0, sendElapsedMs: 100)
        XCTAssertNil(unknown.footer(of: unknown.turn(channelId: dm)!, at: t0 + 1_000))
        XCTAssertNil(unknown.footer(of: unknown.turn(channelId: dm)!, at: t0 + 40_000))
        _ = unknown.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 41_000)
        XCTAssertEqual(unknown.footer(of: unknown.turn(channelId: dm)!, at: t0 + 42_000), .replying)
        // A flat bot never shows it.
        var flat = AgentTurns(styles: ["bot1": .flat])
        _ = flat.ownRootPosted(channelId: dm, botUserId: bot, postId: "r3", message: "hi", at: t0, sendElapsedMs: 100)
        _ = flat.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 500)
        XCTAssertNil(flat.footer(of: flat.turn(channelId: dm)!, at: t0 + 1_000))
    }

    func testTypingIsMirroredIntoTheThreadUntilTheAnswer() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        XCTAssertEqual(turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 500), "r1")
        XCTAssertNil(turns.botTyping(channelId: dm, botUserId: bot, parentId: "r1", at: t0 + 700))  // already in the thread
        XCTAssertNil(turns.botTyping(channelId: dm, botUserId: "other", parentId: "", at: t0 + 800))
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 2_000), .working)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Done: 3 flights.", at: t0 + 10_000)
        // The typing loop's last tick after the answer is not a new activity.
        XCTAssertNil(turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 11_500))
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 12_000), .answered)
    }

    func testWorkingAfterAnInterimAnswer() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "Let me check.", at: t0 + 2_000)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 2_500), .answered)
        XCTAssertEqual(turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 6_000), "r1")
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 7_000), .working)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 15_000), .answered)
    }

    func testProgressEditsKeepItWorkingAndSilenceEndsIt() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "p1", rootId: "r1", message: "📖 client_browser_page_text...", at: t0 + 1_000)
        turns.botEdited(channelId: dm, postId: "p1", message: "📖 client_browser_page_text...\n🐍 Running code", at: t0 + 25_000)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 50_000), .working)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 56_000), .silent)
        XCTAssertNil(turns.turn(channelId: dm)?.answeredAt)
    }

    func testNoSignOfLifeGoesSilentAfterTheGrace() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 29_000), .waiting)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 31_000), .silent)
    }

    func testConnectionLossShowsNothingUntilFreshEvidence() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        _ = turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 500)
        turns.connectionLost()
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 1_000), .unknown)
        _ = turns.botTyping(channelId: dm, botUserId: bot, parentId: "", at: t0 + 9_000)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 9_500), .working)
    }

    func testTranscriptEchoIsNotTheAnswer() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "", at: t0, sendElapsedMs: nil, hasFiles: true)
        _ = turns.botPosted(channelId: dm, botUserId: bot, postId: "e1", rootId: "r1", message: "🎙️ \"book a table\"", at: t0 + 3_000)
        XCTAssertEqual(turns.phase(channelId: dm, at: t0 + 4_000), .working)
        XCTAssertNil(turns.turn(channelId: dm)?.answeredAt)
    }

    func testANewRootReplacesTheTurnAndOlderRootsStillTeachThreads() {
        var turns = AgentTurns()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "one", at: t0, sendElapsedMs: nil)
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r2", message: "two", at: t0 + 500, sendElapsedMs: nil)
        XCTAssertEqual(turns.turn(channelId: dm)?.rootPostId, "r2")
        // An answer under the older root: thread evidence, no open (it isn't the newest turn).
        XCTAssertEqual(turns.botPosted(channelId: dm, botUserId: bot, postId: "a1", rootId: "r1", message: "One!", at: t0 + 2_000), [.styleLearned(botUserId: bot, style: .thread)])
        // A reply under someone else's root teaches nothing.
        XCTAssertEqual(turns.botPosted(channelId: dm, botUserId: bot, postId: "a2", rootId: "x", message: "?", at: t0 + 2_500), [])
    }

    func testDeletedRootEndsTheTurn() {
        var turns = threadBot()
        _ = turns.ownRootPosted(channelId: dm, botUserId: bot, postId: "r1", message: "hi", at: t0, sendElapsedMs: 100)
        turns.postDeleted(channelId: dm, postId: "r1")
        XCTAssertNil(turns.turn(channelId: dm))
    }
}
