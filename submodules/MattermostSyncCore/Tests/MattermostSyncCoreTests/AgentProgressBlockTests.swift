import XCTest
@testable import MattermostSyncCore

final class AgentProgressBlockTests: XCTestCase {
    private func sample(state: String = "running", after: String = "collapse", reasoning: Bool = false) -> [String: Any] {
        var object: [String: Any] = [
            "v": 1, "id": "t1", "seg": 1, "state": state, "lang": "ru", "after": after, "started": 1_000_000,
            "current": ["icon": "👆", "text": "Нажимаю «В корзину»"],
            "steps": [
                ["icon": "🌐", "text": "Открываю dns-shop.ru", "detail": "client_browser_open: dns-shop.ru", "kind": "tool", "t": 0.4, "dur": 3.1],
                ["icon": "💬", "text": "Ищу iPhone 18 Pro в каталоге DNS", "kind": "note", "t": 5.0],
                ["icon": "👀", "text": "Смотрю на страницу", "detail": "client_browser_snapshot", "kind": "tool", "quiet": true, "t": 6.2, "err": true],
                ["icon": "👆", "text": "Нажимаю «В корзину»", "detail": "client_browser_click: 7", "kind": "tool", "t": 9.0],
            ],
        ]
        if state != "running" {
            object["finished"] = 1_000_000 + 125_000
            object["summary"] = "✓ 3 шага · 2 мин"
        }
        if reasoning {
            object["reasoning"] = [["t": 4.8, "text": "The results list has two models"]]
        }
        return object
    }

    func testTimelineMinutesAndUnicode() throws {
        let props = RelayProgressProps(lang: "ru", current: ("🔎", "Проверяю…"),
            steps: [.init(icon: "🤖", text: "Запрос №2", detail: "тест", t: 65.8, count: 2)])
        let block = AgentProgressBlock.render(props)
        XCTAssertEqual(block.text.components(separatedBy: "\n"), ["●  Проверяю…", "1:05  Запрос №2 ×2", "тест"])
        XCTAssertEqual(block.entities.first?.range.upperBound, block.text.utf16.count)
    }

    func testParsesObjectAndJSONString() throws {
        let props = try XCTUnwrap(RelayProgressProps(propsValue: sample()))
        XCTAssertEqual(props.state, .running)
        XCTAssertEqual(props.steps.count, 4)
        XCTAssertTrue(props.steps[1].isNote)
        XCTAssertTrue(props.steps[2].isQuiet)
        XCTAssertTrue(props.steps[2].isError)
        XCTAssertEqual(props.current?.text, "Нажимаю «В корзину»")
        let json = String(data: try JSONSerialization.data(withJSONObject: sample()), encoding: .utf8)!
        XCTAssertEqual(RelayProgressProps(propsValue: json), props)
    }

    func testRefusesEmptyOrNewerVersions() {
        XCTAssertNil(RelayProgressProps(propsValue: nil))
        XCTAssertNil(RelayProgressProps(propsValue: ["v": 1, "steps": []]))
        XCTAssertNil(RelayProgressProps(propsValue: ["v": 2, "steps": [["text": "x"]]]))
        XCTAssertNil(RelayProgressProps(propsValue: "not json"))
    }

    func testRunningRendersTheCurrentStepFirstInOneCollapsedQuote() throws {
        let props = try XCTUnwrap(RelayProgressProps(propsValue: sample()))
        let rendered = AgentProgressBlock.render(props)
        let lines = rendered.text.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "●  Нажимаю «В корзину»…")
        XCTAssertEqual(lines[1], "0:00  Открываю dns-shop.ru")
        XCTAssertEqual(lines[2], "client_browser_open: dns-shop.ru")
        XCTAssertEqual(lines[3], "0:05  Ищу iPhone 18 Pro в каталоге DNS")
        XCTAssertEqual(lines[4], "0:06  Смотрю на страницу · Ошибка")
        XCTAssertFalse(rendered.hidden)
        let quote = rendered.entities[0]
        XCTAssertEqual(quote.type, .collapsedQuote(lines: 1))
        XCTAssertEqual(quote.range, 0 ..< (rendered.text as NSString).length)
        let secondary = rendered.entities.filter { $0.type == .secondary }
        XCTAssertEqual(secondary.count, 3)
        XCTAssertEqual((rendered.text as NSString).substring(with: NSRange(location: secondary[0].range.lowerBound, length: secondary[0].range.count)), "client_browser_open: dns-shop.ru")
    }

    func testFinishedShowsTheSummary() throws {
        let props = try XCTUnwrap(RelayProgressProps(propsValue: sample(state: "done")))
        XCTAssertEqual(AgentProgressBlock.render(props).text.components(separatedBy: "\n")[0], "✓ 3 шага · 2 мин")
        var noSummary = sample(state: "failed")
        noSummary["summary"] = nil
        let failed = try XCTUnwrap(RelayProgressProps(propsValue: noSummary))
        XCTAssertEqual(AgentProgressBlock.header(failed), "!  Ошибка · 3 шага · 2 мин")
    }

    func testTheSummaryFollowsTelegramsLanguage() throws {
        // rc-1 QA CHAT-024: the plugin's English `summary` showed in a Russian interface.
        defer { RelayProgressProps.uiLanguage = nil }
        var english = sample(state: "done")
        english["lang"] = "en"
        english["summary"] = "✓ 3 steps · 2 min"
        RelayProgressProps.uiLanguage = "ru"
        let ru = try XCTUnwrap(RelayProgressProps(propsValue: english))
        XCTAssertEqual(AgentProgressBlock.header(ru), "✓ 3 шага · 2 мин")
        RelayProgressProps.uiLanguage = nil
        let plain = try XCTUnwrap(RelayProgressProps(propsValue: english))
        XCTAssertEqual(AgentProgressBlock.header(plain), "✓ 3 steps · 2 min", "without the app's language, the plugin's words")
    }

    func testSummaryPlurals() {
        XCTAssertEqual(AgentProgressBlock.summaryText(steps: 1, seconds: 30, lang: "ru", state: .done), "✓ 1 шаг · 30 с")
        XCTAssertEqual(AgentProgressBlock.summaryText(steps: 14, seconds: 125, lang: "ru", state: .done), "✓ 14 шагов · 2 мин")
        XCTAssertEqual(AgentProgressBlock.summaryText(steps: 22, seconds: 125, lang: "ru", state: .done), "✓ 22 шага · 2 мин")
        XCTAssertEqual(AgentProgressBlock.summaryText(steps: 1, seconds: 5, lang: "en", state: .stopped), "■  Stopped · 1 step · 5 s")
    }

    func testReasoningOnlyWhenWanted() throws {
        let props = try XCTUnwrap(RelayProgressProps(propsValue: sample(reasoning: true)))
        XCTAssertFalse(AgentProgressBlock.render(props).text.contains("The results list has two models"))
        let shown = AgentProgressBlock.render(props, settings: AgentProgressSettings(showReasoning: true)).text.components(separatedBy: "\n")
        // Between the note (t 5.0)'s predecessor and the note: reasoning at t 4.8 precedes it.
        XCTAssertEqual(shown[3], "0:04  The results list has two models")
        XCTAssertEqual(shown[4], "0:05  Ищу iPhone 18 Pro в каталоге DNS")
    }

    func testSummariesAndDetailsFollowTheSettings() throws {
        var object = sample()
        object["summaries"] = [["t": 4.9, "text": "Сравниваю варианты", "icon": "💭", "src": "rules"]]
        let props = try XCTUnwrap(RelayProgressProps(propsValue: object))
        XCTAssertEqual(props.summaries.count, 1)
        XCTAssertFalse(AgentProgressBlock.render(props).text.contains("Сравниваю варианты"))
        let shown = AgentProgressBlock.render(props, settings: AgentProgressSettings(showSummaries: true)).text
        XCTAssertTrue(shown.contains("0:04  Сравниваю варианты"))
        let withDetails = AgentProgressBlock.render(props).text
        let noDetails = AgentProgressBlock.render(props, settings: AgentProgressSettings(showDetails: false)).text
        XCTAssertLessThan(noDetails.count, withDetails.count)
        XCTAssertFalse(noDetails.contains("client_browser"))
    }

    func testHiddenAfterTheAnswer() throws {
        let kept = try XCTUnwrap(RelayProgressProps(propsValue: sample(state: "done")))
        XCTAssertFalse(AgentProgressBlock.render(kept).hidden)
        XCTAssertTrue(AgentProgressBlock.render(kept, settings: AgentProgressSettings(keepAfterAnswer: false)).hidden)
        let botRemoves = try XCTUnwrap(RelayProgressProps(propsValue: sample(state: "done", after: "remove")))
        XCTAssertTrue(AgentProgressBlock.render(botRemoves).hidden)
        XCTAssertFalse(AgentProgressBlock.render(botRemoves, settings: AgentProgressSettings(keepAfterAnswer: true)).hidden)
        let running = try XCTUnwrap(RelayProgressProps(propsValue: sample(after: "remove")))
        XCTAssertFalse(AgentProgressBlock.render(running, settings: AgentProgressSettings(keepAfterAnswer: false)).hidden)
    }

    func testRunningShowsMinutesAndRepeats() throws {
        var object = sample()
        object["updated"] = 1_000_000 + 185_000
        var steps = object["steps"] as! [[String: Any]]
        steps[0]["n"] = 3
        object["steps"] = steps
        let props = try XCTUnwrap(RelayProgressProps(propsValue: object))
        let lines = AgentProgressBlock.render(props).text.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "●  Нажимаю «В корзину»… · 3 мин")
        XCTAssertEqual(lines[1], "0:00  Открываю dns-shop.ru ×3")
        var done = sample(state: "done")
        done["summary"] = nil
        done["steps"] = steps
        XCTAssertEqual(AgentProgressBlock.header(try XCTUnwrap(RelayProgressProps(propsValue: done))), "✓ 5 шагов · 2 мин")
    }

    func testMalformedNumbersNeverTrap() throws {
        var object = sample(state: "done")
        object["seg"] = "nan"
        object["started"] = 1e300
        object["finished"] = -1e300
        object["updated"] = Double.infinity
        object["dropped"] = "inf"
        var steps = object["steps"] as! [[String: Any]]
        steps[0]["n"] = 1e300
        steps[1]["t"] = "nan"
        object["steps"] = steps
        object["summary"] = nil
        let props = try XCTUnwrap(RelayProgressProps(propsValue: object))
        XCTAssertEqual(props.seg, 1)
        XCTAssertEqual(props.steps[0].count, 9999)
        XCTAssertFalse(AgentProgressBlock.render(props).text.isEmpty)
    }

    func testCustomEntityCodes() {
        XCTAssertEqual(MattermostCustomEntity.collapsedLineCount(MattermostCustomEntity.collapsedLines(1)), 1)
        XCTAssertNil(MattermostCustomEntity.collapsedLineCount(MattermostCustomEntity.secondary))
        XCTAssertNil(MattermostCustomEntity.collapsedLineCount(MattermostCustomEntity.heading(level: 1)))
        XCTAssertNil(MattermostCustomEntity.headingLevel(MattermostCustomEntity.collapsedLines(2)))
        XCTAssertNil(MattermostCustomEntity.quoteColorRGB(MattermostCustomEntity.secondary))
    }
}
