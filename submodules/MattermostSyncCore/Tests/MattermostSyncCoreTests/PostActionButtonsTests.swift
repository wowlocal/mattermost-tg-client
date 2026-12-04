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
        let rows = prompt.rows(answered: nil)
        XCTAssertEqual(rows.map { $0.map(\.title) }, [["Allow Once", "Allow Session"], ["Always Allow", "Deny"]])
        XCTAssertEqual(rows.flatMap { $0 }.map(\.style), [.success, .plain, .plain, .danger])
        XCTAssertEqual(rows[1][0].kind, .reply(command: "/approve always", choice: .always))
        XCTAssertEqual(rows[1][1].kind, .reply(command: "/deny", choice: .deny))
    }

    func testChoicesFollowThePrompt() throws {
        let noPermanent = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt(always: false)))
        XCTAssertEqual(noPermanent.choices, [.once, .session, .deny])
        XCTAssertEqual(noPermanent.rows(answered: nil).map { $0.map(\.title) }, [["Allow Once", "Allow Session"], ["Deny"]])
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

    func testAnsweredPromptIsOneDisabledButton() throws {
        let prompt = try XCTUnwrap(AgentApprovalPrompt.parse(Self.hermesTextPrompt()))
        let rows = prompt.rows(answered: .always)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].map(\.title), ["✓ Always Allow"])
        XCTAssertTrue(rows[0][0].isDisabled)
        XCTAssertEqual(rows[0][0].kind, .answered)
    }

    func testChoiceRawValuesMatchHermes() {
        XCTAssertEqual(AgentApprovalChoice.allCases.map(\.rawValue), ["once", "session", "always", "deny"])
        XCTAssertEqual(AgentApprovalChoice(rawValue: "deny"), .deny)
    }
}
