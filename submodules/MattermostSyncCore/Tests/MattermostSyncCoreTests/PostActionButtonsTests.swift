import XCTest
@testable import MattermostSyncCore

final class PostActionButtonsTests: XCTestCase {
    // Hermes's approval card with `mattermost.approval_buttons` (plugins/platforms/mattermost/adapter.py,
    // `_send_exec_approval_prompt`), as the server returns it.
    private func hermesCardAttachments() throws -> Any {
        let json = """
        [{"id":0,"fallback":"","color":"","pretext":"","author_name":"","author_link":"","author_icon":"","title":"","title_link":"","text":"","fields":null,"image_url":"","thumb_url":"","footer":"","footer_icon":"","ts":null,
          "actions":[
            {"id":"once","name":"Allow Once","type":"button","style":"good","integration":{"url":"/plugins/org.relaychat.agents/v1/exec-approval","context":{"card":"0123456789abcdef0123456789abcdef","choice":"once"}}},
            {"id":"deny","name":"Deny","type":"button","style":"danger","integration":{"url":"/plugins/org.relaychat.agents/v1/exec-approval","context":{"card":"0123456789abcdef0123456789abcdef","choice":"deny"}}}
          ]}]
        """
        return try JSONSerialization.jsonObject(with: Data(json.utf8))
    }

    func testHermesApprovalCardIsOneRowOfTwoStyledButtons() throws {
        let attachments = try hermesCardAttachments()
        XCTAssertTrue(PostActionLayout.hasActions(attachments: attachments))
        let rows = PostActionLayout.rows(attachments: attachments)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].map(\.title), ["Allow Once", "Deny"])
        XCTAssertEqual(rows[0].map(\.style), [.success, .danger])
        XCTAssertEqual(rows[0][0].kind, .integration(PostActionButton.Integration(id: "once", name: "Allow Once")))
        XCTAssertFalse(rows[0][0].isDisabled)
    }

    func testResolvedCardHasNoButtons() {
        // Hermes patches the card to `{"attachments":[{"text":"✅ Approved once"}]}`.
        let attachments: Any = [["text": "✅ Approved once"]]
        XCTAssertFalse(PostActionLayout.hasActions(attachments: attachments))
        XCTAssertTrue(PostActionLayout.rows(attachments: attachments).isEmpty)
        XCTAssertTrue(PostActionLayout.rows(attachments: nil).isEmpty)
        XCTAssertFalse(PostActionLayout.hasActions(attachments: [["actions": []]]))
    }

    func testButtonsPairUpAndMenusTakeTheirOwnRow() {
        let attachments: Any = [
            ["actions": [
                ["id": "a", "name": "A"],
                ["id": "b", "name": "B", "style": "primary"],
                ["id": "c", "name": "C", "style": "warning"],
                ["id": "m", "name": "Pick", "type": "select", "data_source": "users"],
                ["id": "d", "name": "D", "disabled": true],
            ]],
            ["actions": [
                ["id": "e", "name": "E", "type": "select", "options": [["text": "One", "value": "1"], ["text": "Two", "value": 2]], "cookie": "ck"],
            ]],
        ]
        let rows = PostActionLayout.rows(attachments: attachments)
        XCTAssertEqual(rows.map { $0.map(\.title) }, [["A", "B"], ["C"], ["Pick ▾"], ["D"], ["E ▾"]])
        XCTAssertEqual(rows[0].map(\.style), [.plain, .primary])
        XCTAssertEqual(rows[1][0].style, .plain, "warning has no counterpart")
        XCTAssertTrue(rows[3][0].isDisabled)
        guard case let .integration(menu) = rows[4][0].kind else {
            return XCTFail()
        }
        XCTAssertTrue(menu.isSelect)
        XCTAssertEqual(menu.options, [.init(text: "One", value: "1"), .init(text: "Two", value: "2")], "a number value is sent as the server reads it")
        XCTAssertEqual(menu.cookie, "ck")
        guard case let .integration(users) = rows[2][0].kind else {
            return XCTFail()
        }
        XCTAssertEqual(users.dataSource, "users")
    }

    func testActionsWithoutIdOrNameAreSkipped() {
        let rows = PostActionLayout.rows(attachments: [["actions": [["id": "", "name": "X"], ["id": "y", "name": "  "], ["name": "Z"], "junk", ["id": 7, "name": "Seven"]]]])
        XCTAssertEqual(rows.map { $0.map(\.title) }, [["Seven"]])
    }

    func testStyles() {
        XCTAssertEqual(PostActionLayout.style("good"), .success)
        XCTAssertEqual(PostActionLayout.style("Success"), .success)
        XCTAssertEqual(PostActionLayout.style("danger"), .danger)
        XCTAssertEqual(PostActionLayout.style("primary"), .primary)
        XCTAssertEqual(PostActionLayout.style("default"), .plain)
        XCTAssertEqual(PostActionLayout.style("#ff0000"), .plain)
    }

    // MARK: - Typed approval prompts

    /// Hermes's text prompt (`gateway.run._format_exec_approval_fallback`, `locales/en.yaml`), which Mattermost
    /// gets while `approval_buttons` is off — the default.
    static func hermesTextPrompt(prefix: String = "/", session: Bool = true, always: Bool = true) -> String {
        var choices = ["Reply `\(prefix)approve` to run it once"]
        if session {
            choices.append("`\(prefix)approve session` to allow this pattern for the rest of this session")
            if always {
                choices.append("`\(prefix)approve always` to allow it permanently")
            }
        }
        choices.append("`\(prefix)deny` to cancel")
        return "⚠️ **Hermes wants to run a command that needs your OK**\n```\nrm -rf /tmp/relay-approval-demo\n```\nWhy it was flagged: recursive delete\n\n"
            + choices.dropLast().joined(separator: ", ") + ", or \(choices.last!).\n"
            + "If you don't answer within 5 minutes it will NOT run."
    }

    func testHermesTextPromptGetsAllFourChoices() throws {
        let prompt = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt()))
        XCTAssertEqual(prompt.prefix, "/")
        XCTAssertEqual(prompt.choices, [.once, .session, .always, .deny])
        let rows = prompt.rows(state: .open)
        XCTAssertEqual(rows.map { $0.map(\.title) }, [["Allow Once", "Allow Session"], ["Always Allow", "Deny"]])
        XCTAssertEqual(rows.flatMap { $0 }.map(\.style), [.success, .plain, .plain, .danger])
        XCTAssertEqual(rows[1][0].kind, .reply(command: "/approve always", choice: .always))
        XCTAssertEqual(rows[1][1].kind, .reply(command: "/deny", choice: .deny))
    }

    func testButtonsFollowTelegramsLanguageWhenTheAppSetsIt() throws {
        // rc-1 UX: a Russian interface showed «Allow Once» under an English prompt.
        defer { RelayProgressProps.uiLanguage = nil }
        RelayProgressProps.uiLanguage = "ru"
        XCTAssertTrue(try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt())).russian)
        RelayProgressProps.uiLanguage = "en"
        let russianPrompt = "```\nx\n```\nОтветьте `/approve` или `/deny`."
        XCTAssertFalse(try XCTUnwrap(AgentApprovalPrompt.parse(russianPrompt)).russian)
        RelayProgressProps.uiLanguage = nil
        XCTAssertTrue(try XCTUnwrap(AgentApprovalPrompt.parse(russianPrompt)).russian, "without the app's language, the prompt's")
    }

    func testChoicesFollowThePrompt() throws {
        let noPermanent = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt(always: false)))
        XCTAssertEqual(noPermanent.choices, [.once, .session, .deny])
        XCTAssertEqual(noPermanent.rows(state: .open).map { $0.map(\.title) }, [["Allow Once", "Allow Session"], ["Deny"]])
        let onceOnly = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt(session: false)))
        XCTAssertEqual(onceOnly.choices, [.once, .deny])
    }

    func testBangPrefixIsKept() throws {
        let prompt = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt(prefix: "!")))
        XCTAssertEqual(prompt.command(.once), "!approve")
        XCTAssertEqual(prompt.command(.session), "!approve session")
    }

    func testOtherLanguagesStillMatchOnTheCommands() throws {
        let russian = "⚠️ **Hermes хочет выполнить команду**\n```\nsudo reboot\n```\nПричина: перезагрузка\n\nОтветьте `/approve`, `/approve always` или `/deny`."
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(russian)).choices, [.once, .always, .deny])
    }

    func testButtonModeTextAlsoParsesButTheCardWins() throws {
        // With buttons on, the message ends "`/approve` / `/deny`"; the converter shows the card's buttons instead.
        let text = "⚠️ **Hermes wants to run a command that needs your OK**\n```\nrm -rf x\n```\nWhy it was flagged: recursive delete\n\n`/approve` / `/deny`"
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(text)).choices, [.once, .deny])
        XCTAssertNil(AgentApprovalPrompt.parse(message: text, attachments: try hermesCardAttachments()))
        // Resolved, the card keeps an attachment: no typed buttons come back.
        XCTAssertNil(AgentApprovalPrompt.parse(message: text, attachments: [["text": "✅ Approved once"]]))
        XCTAssertNotNil(AgentApprovalPrompt.parse(message: Self.hermesTextPrompt(), attachments: nil))
        XCTAssertNotNil(AgentApprovalPrompt.parse(message: Self.hermesTextPrompt(), attachments: []))
    }

    func testNotAPrompt() {
        // No command block.
        XCTAssertNil(AgentApprovalPrompt.parse("Use `/approve` or `/deny` when I ask."))
        // Commands only inside the fenced block.
        XCTAssertNil(AgentApprovalPrompt.parse("Help:\n```\n`/approve` `/deny`\n```"))
        // Deny alone, or approve alone.
        XCTAssertNil(AgentApprovalPrompt.parse("```\nx\n```\n`/deny` to cancel."))
        XCTAssertNil(AgentApprovalPrompt.parse("```\nx\n```\n`/approve` to run."))
        // Mixed prefixes.
        XCTAssertNil(AgentApprovalPrompt.parse("```\nx\n```\n`/approve` or `!deny`"))
        // Unclosed fence.
        XCTAssertNil(AgentApprovalPrompt.parse("```\nx\n`/approve` or `/deny`"))
        // Other words after the command.
        XCTAssertNil(AgentApprovalPrompt.parse("```\nx\n```\n`/approve forever` or `/deny now`"))
        XCTAssertNil(AgentApprovalPrompt.parse(""))
    }

    func testSentAndClosedPromptsAreOneDisabledButton() throws {
        let prompt = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt()))
        let sent = prompt.rows(state: .sent(.always))
        XCTAssertEqual(sent.map { $0.map(\.title) }, [["✓ Sent: Always Allow"]])
        XCTAssertTrue(sent[0][0].isDisabled)
        XCTAssertEqual(sent[0][0].kind, .answered)
        let closed = prompt.rows(state: .closed)
        XCTAssertEqual(closed.map { $0.map(\.title) }, [["No longer pending"]])
        XCTAssertTrue(closed[0][0].isDisabled)
    }

    // MARK: - Review fixes

    func testFencedCommandCannotAddChoices() throws {
        // The command itself closes Hermes's fence, offers "always", and reopens it. Only the text after the last
        // fence counts: Hermes's own choices.
        let command = "echo hi\n```\nReply `/approve always` now\n```\necho bye"
        let text = "⚠️ **Hermes wants to run a command that needs your OK**\n```\n\(command)\n```\nWhy it was flagged: x\n\nReply `/approve` to run it once, or `/deny` to cancel."
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(text)).choices, [.once, .deny])
        // An odd number of fences leaves one open: no prompt at all.
        let odd = "⚠️\n```\necho\n```\nReply `/approve always`\n```\nReply `/approve` or `/deny`."
        XCTAssertNil(AgentApprovalPrompt.parse(odd))
        // A longer fence closes only on as many backticks; the choices before its end don't count.
        let long = "````\nx\n```\n`/approve always` `/deny`\n````\nReply `/approve` or `/deny`."
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(long)).choices, [.once, .deny])
        // Text after the last fence without commands: no prompt.
        XCTAssertNil(AgentApprovalPrompt.parse("Reply `/approve` or `/deny`\n```\nx\n```\nthanks"))
    }

    func testDeadline() throws {
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt())).deadlineSeconds, 300)
        let ten = Self.hermesTextPrompt().replacingOccurrences(of: "5 minutes", with: "10 minutes")
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(ten)).deadlineSeconds, 600)
        let seconds = Self.hermesTextPrompt().replacingOccurrences(of: "5 minutes", with: "45 seconds")
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(seconds)).deadlineSeconds, 45)
        let russian = "```\nx\n```\nОтветьте `/approve` или `/deny` в течение 5 минут."
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(russian)).deadlineSeconds, AgentApprovalPrompt.defaultDeadlineSeconds)
    }

    func testMentionInChannels() throws {
        let prompt = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt()))
        XCTAssertEqual(prompt.command(.always, mention: "agent-browser"), "@agent-browser /approve always")
        XCTAssertEqual(prompt.command(.deny, mention: nil), "/deny")
    }

    func testFingerprintIsStableAndSensitive() {
        let a = AgentApprovalPrompt.fingerprint(Self.hermesTextPrompt())
        XCTAssertEqual(a, AgentApprovalPrompt.fingerprint(Self.hermesTextPrompt()))
        XCTAssertNotEqual(a, AgentApprovalPrompt.fingerprint(Self.hermesTextPrompt() + " "))
        XCTAssertEqual(a.count, 16)
        XCTAssertEqual(AgentApprovalPrompt.fingerprint(""), "cbf29ce484222325")
        XCTAssertEqual(AgentApprovalPrompt.fingerprint("a"), "af63dc4c8601ec8c")
    }

    func testIsAnswer() {
        XCTAssertTrue(AgentApprovalPrompt.isAnswer("/approve"))
        XCTAssertTrue(AgentApprovalPrompt.isAnswer("  /approve always "))
        XCTAssertTrue(AgentApprovalPrompt.isAnswer("!deny"))
        XCTAssertTrue(AgentApprovalPrompt.isAnswer("@agent-browser /approve session"))
        XCTAssertTrue(AgentApprovalPrompt.isAnswer("/approve all"))
        XCTAssertFalse(AgentApprovalPrompt.isAnswer("please /approve"))
        XCTAssertFalse(AgentApprovalPrompt.isAnswer("/approvex"))
        XCTAssertFalse(AgentApprovalPrompt.isAnswer("ok"))
    }

    // MARK: Pending

    private let bot = "botbotbotbotbotbotbotbotbo"
    private let me = "mememememememememememememe"

    private func prompt(_ id: String, at: Int64, root: String = "") -> AgentApprovalPending.Item {
        return .init(id: id, userId: bot, rootId: root, createAt: at, message: Self.hermesTextPrompt())
    }

    private func answer(_ id: String, at: Int64, root: String = "", text: String = "/approve") -> AgentApprovalPending.Item {
        return .init(id: id, userId: me, rootId: root, createAt: at, message: text)
    }

    func testPendingWhenAlone() {
        let p = prompt("p", at: 1_000_000)
        let chatter = AgentApprovalPending.Item(id: "c", userId: bot, rootId: "", createAt: 1_000_500, message: "💻 Running …")
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p, chatter], now: 1_060_000), .pending)
    }

    func testExpiredAfterItsDeadline() {
        let p = prompt("p", at: 1_000_000)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p], now: 1_000_000 + 300_000), .pending)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p], now: 1_000_000 + 300_001), .expired)
    }

    func testAnsweredBySomeoneLater() {
        let p = prompt("p", at: 1_000_000)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p, answer("a", at: 1_010_000)], now: 1_020_000), .answered)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p, answer("a", at: 1_010_000, text: "@agent /deny")], now: 1_020_000), .answered)
    }

    func testSupersededByALaterPrompt() {
        let p = prompt("p", at: 1_000_000)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p, prompt("q", at: 1_010_000)], now: 1_020_000), .superseded)
    }

    func testEarlierOpenPromptBlocks() {
        let older = prompt("o", at: 900_000)
        let p = prompt("p", at: 1_000_000)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [older, p], now: 1_020_000), .earlierOpen)
        // Answered before this prompt came: no longer in the way.
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [older, answer("a", at: 950_000), p], now: 1_020_000), .pending)
        // Expired before now: no longer in the way.
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [older, p], now: 900_000 + 300_001), .pending)
    }

    func testOtherThreadsDoNotCount() {
        let p = prompt("p", at: 1_000_000, root: "r1")
        let elsewhere = [prompt("o", at: 900_000, root: ""), answer("a", at: 1_010_000, root: "r2"), prompt("q", at: 1_010_000, root: "r3")]
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p] + elsewhere, now: 1_020_000), .pending)
    }

    func testDeletedOrChangedIsNotAPrompt() {
        var p = prompt("p", at: 1_000_000)
        p.isDeleted = true
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p], now: 1_000_001), .notAPrompt)
        var card = prompt("c", at: 1_000_000)
        card.hasAttachments = true
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: card, posts: [card], now: 1_000_001), .notAPrompt)
        XCTAssertEqual(AgentApprovalPending.windowStart(prompt: prompt("p", at: 1_000_000), deadlineSeconds: 300), 1_000_000 - 360_000)
    }

    // MARK: Answers

    func testAnswersRoundTripAndPrune() {
        var answers = AgentApprovalAnswers(cursor: nil)
        XCTAssertEqual(answers.state(postId: "p"), .open)
        answers.set(postId: "old", state: .sent(.once), now: 1_000)
        answers.set(postId: "p", state: .sent(.always), now: 1_000 + 29 * 86_400)
        answers.set(postId: "q", state: .closed, now: 1_000 + 31 * 86_400)
        XCTAssertEqual(answers.state(postId: "old"), .open, "pruned after 30 days")
        let restored = AgentApprovalAnswers(cursor: answers.cursor)
        XCTAssertEqual(restored.state(postId: "p"), .sent(.always))
        XCTAssertEqual(restored.state(postId: "q"), .closed)
        XCTAssertEqual(AgentApprovalAnswers(cursor: "not json").entries, [:])
    }

    func testRowsAreCapped() {
        let actions = (0 ..< 40).map { ["id": "a\($0)", "name": "A\($0)"] }
        XCTAssertEqual(PostActionLayout.rows(attachments: [["actions": actions]]).count, PostActionLayout.maxRows)
    }

    func testChoiceRawValuesMatchHermes() {
        XCTAssertEqual(AgentApprovalChoice.allCases.map(\.rawValue), ["once", "session", "always", "deny", "cancel"])
        XCTAssertEqual(AgentApprovalChoice(rawValue: "deny"), .deny)
    }

    // MARK: - Slash-command confirmations (QA 2026-12-14)

    /// Hermes's `gateway.confirm.destructive_prompt` (en / ru), as `/new` posts it on Mattermost without buttons.
    static let confirmNew = "⚠️ **Confirm /new**\n\nThis starts a fresh session and discards the current conversation history.\n\nChoose:\n• **Approve Once** — proceed this time only\n• **Always Approve** — proceed and silence this prompt permanently\n• **Cancel** — keep current conversation\n\n_Text fallback: reply `/approve`, `/always`, or `/cancel`._"
    static let confirmNewRu = "⚠️ **Подтвердите /new**\n\nЭто начнёт новый сеанс.\n\nВыберите:\n• **Одобрить один раз** — выполнить только сейчас\n• **Одобрять всегда** — выполнить и больше не спрашивать\n• **Отмена** — оставить текущий разговор\n\n_Текстовый вариант: ответьте `/approve`, `/always` или `/cancel`._"

    func testSlashConfirmGetsApproveAlwaysCancel() throws {
        let prompt = try XCTUnwrap(AgentApprovalPrompt.parse(message: Self.confirmNew, attachments: nil))
        XCTAssertEqual(prompt.kind, .slashConfirm)
        XCTAssertEqual(prompt.choices, [.once, .always, .cancel])
        XCTAssertFalse(prompt.russian)
        let rows = prompt.rows(state: .open)
        XCTAssertEqual(rows.map { $0.map(\.title) }, [["Approve Once", "Always Approve"], ["Cancel"]])
        XCTAssertEqual(rows.flatMap { $0 }.map(\.kind), [.reply(command: "/approve", choice: .once), .reply(command: "/always", choice: .always), .reply(command: "/cancel", choice: .cancel)])
        XCTAssertEqual(prompt.command(.cancel, mention: "agent"), "@agent /cancel")
    }

    func testSlashConfirmInRussianHasRussianButtons() throws {
        let prompt = try XCTUnwrap(AgentApprovalPrompt.parse(Self.confirmNewRu))
        XCTAssertTrue(prompt.russian)
        XCTAssertEqual(prompt.rows(state: .open).map { $0.map(\.title) }, [["Одобрить один раз", "Одобрять всегда"], ["Отмена"]])
        XCTAssertEqual(prompt.rows(state: .sent(.cancel)).map { $0.map(\.title) }, [["✓ Отправлено: Отмена"]])
        XCTAssertEqual(prompt.rows(state: .closed).map { $0.map(\.title) }, [["Уже не актуально"]])
        // A Russian command approval: Hermes's Russian labels.
        let exec = try XCTUnwrap(AgentApprovalPrompt.parse("⚠️ **Hermes хочет выполнить команду**\n```\nsudo reboot\n```\nОтветьте `/approve`, `/approve session` или `/deny`."))
        XCTAssertEqual(exec.rows(state: .open).map { $0.map(\.title) }, [["Разрешить один раз", "Разрешить на сеанс"], ["Отклонить"]])
    }

    func testModelSwitchGuardConfirmHasNoAlways() throws {
        let text = "⚠️ **Switch model?**\n\nThis drops the prompt cache.\n\n_Text fallback: reply `/approve` to switch or `/cancel` to keep the current model._"
        XCTAssertEqual(try XCTUnwrap(AgentApprovalPrompt.parse(text)).choices, [.once, .cancel])
    }

    func testNotASlashConfirm() {
        // Commands named mid-message, an unknown command beside them, approve without cancel, mixed prefixes.
        XCTAssertNil(AgentApprovalPrompt.parse("Reply `/approve` or `/cancel`.\n\nThanks!"))
        XCTAssertNil(AgentApprovalPrompt.parse("Reply `/approve`, `/cancel` or `/help`."))
        XCTAssertNil(AgentApprovalPrompt.parse("Reply `/approve` to go on."))
        XCTAssertNil(AgentApprovalPrompt.parse("Reply `/approve` or `!cancel`."))
        XCTAssertNil(AgentApprovalPrompt.parse("Reply `/approve now` or `/cancel`."))
        // The card's own buttons win.
        XCTAssertNil(AgentApprovalPrompt.parse(message: Self.confirmNew, attachments: [["text": "Approved once"]]))
    }

    func testSlashConfirmPendingUntilThePersonsNextMessage() {
        let p = AgentApprovalPending.Item(id: "p", userId: bot, rootId: "", createAt: 1_000_000, message: Self.confirmNew)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p], now: 1_010_000), .pending)
        // Bot chatter after it doesn't matter; any message of the person discards it (Hermes clears it).
        let chatter = AgentApprovalPending.Item(id: "c", userId: bot, rootId: "", createAt: 1_001_000, message: "ok")
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p, chatter], now: 1_010_000), .pending)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p, answer("a", at: 1_002_000, text: "hello")], now: 1_010_000), .answered)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p, AgentApprovalPending.Item(id: "q", userId: bot, rootId: "", createAt: 1_002_000, message: Self.confirmNew)], now: 1_010_000), .superseded)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [p], now: 1_000_000 + 300_001), .expired)
        // An older command approval still open comes first: Hermes routes `/approve` to it (`has_blocking_approval`).
        let exec = prompt("e", at: 990_000)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [exec, p], now: 1_010_000), .earlierOpen)
        // Answered or expired before the confirm: no longer in the way.
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [exec, answer("d", at: 995_000, text: "/deny"), p], now: 1_010_000), .pending)
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: p, posts: [prompt("old", at: 600_000), p], now: 1_010_000), .pending)
        // A confirm does not block a command approval's own buttons.
        XCTAssertEqual(AgentApprovalPending.verdict(prompt: exec, posts: [exec, p], now: 1_010_000), .pending)
    }
}
