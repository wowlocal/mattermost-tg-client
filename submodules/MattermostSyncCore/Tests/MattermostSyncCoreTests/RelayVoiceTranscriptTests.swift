import XCTest
@testable import MattermostSyncCore

final class RelayVoiceTranscriptTests: XCTestCase {
    private func sample(version: Any = 1) -> [String: Any] {
        return [
            "v": version, "call_id": "c1", "record_post_id": "p1", "duration_ms": 123_000, "agent_name": "Agent Browser",
            "lines": [
                ["role": "user", "text": "Привет, найди билеты"],
                ["role": "agent", "text": "Ищу.\nНашёл два рейса"],
                ["role": "user", "text": "   "],
                ["role": "robot", "text": "ignored"],
                ["role": "user", "text": "Спасибо"],
            ],
        ]
    }

    private func substring(_ text: String, _ range: Range<Int>) -> String {
        return (text as NSString).substring(with: NSRange(location: range.lowerBound, length: range.count))
    }

    func testParsesObjectAndJSONString() throws {
        let transcript = try XCTUnwrap(RelayVoiceTranscript(propsValue: sample()))
        XCTAssertEqual(transcript.callId, "c1")
        XCTAssertEqual(transcript.recordPostId, "p1")
        XCTAssertEqual(transcript.durationMs, 123_000)
        XCTAssertEqual(transcript.agentName, "Agent Browser")
        // Empty and unknown-role lines are dropped; a turn's line breaks become spaces.
        XCTAssertEqual(transcript.lines, [
            .init(role: .user, text: "Привет, найди билеты"),
            .init(role: .agent, text: "Ищу. Нашёл два рейса"),
            .init(role: .user, text: "Спасибо"),
        ])
        let json = String(data: try JSONSerialization.data(withJSONObject: sample()), encoding: .utf8)!
        XCTAssertEqual(RelayVoiceTranscript(propsValue: json), transcript)
    }

    func testUnknownVersionOrNoLinesFallsBackToTheMessage() {
        XCTAssertNil(RelayVoiceTranscript(propsValue: sample(version: 2)))
        XCTAssertNil(RelayVoiceTranscript(propsValue: sample(version: "x")))
        XCTAssertNil(RelayVoiceTranscript(propsValue: ["v": 1, "lines": []]))
        XCTAssertNil(RelayVoiceTranscript(propsValue: ["lines": [["role": "user", "text": "a"]]]))
        XCTAssertNil(RelayVoiceTranscript(propsValue: "not json"))
        XCTAssertNil(RelayVoiceTranscript(propsValue: nil))
        // A malformed duration never traps.
        XCTAssertEqual(RelayVoiceTranscript(propsValue: ["v": 1, "duration_ms": Double.infinity, "lines": [["role": "user", "text": "a"]]])?.durationMs, 0)
    }

    func testRendersTitleThenACollapsedQuoteWithBoldSpeakers() throws {
        let transcript = try XCTUnwrap(RelayVoiceTranscript(propsValue: sample()))
        let rendered = RelayVoiceTranscriptBlock.render(transcript, russian: true)
        let lines = rendered.text.components(separatedBy: "\n")
        XCTAssertEqual(lines, [
            "Расшифровка звонка · 2 мин",
            "Вы: Привет, найди билеты",
            "Agent Browser: Ищу. Нашёл два рейса",
            "Вы: Спасибо",
        ])
        XCTAssertEqual(rendered.entities[0], TextEntity(range: 0 ..< ("Расшифровка звонка" as NSString).length, type: .bold))
        let quote = try XCTUnwrap(rendered.entities.first { if case .collapsedQuote = $0.type { return true } else { return false } })
        XCTAssertEqual(quote.type, .collapsedQuote(lines: RelayVoiceTranscriptBlock.collapsedLines))
        XCTAssertEqual(substring(rendered.text, quote.range), lines[1...].joined(separator: "\n"))
        let speakers = rendered.entities.dropFirst().filter { $0.type == .bold }.map { substring(rendered.text, $0.range) }
        XCTAssertEqual(speakers, ["Вы:", "Agent Browser:", "Вы:"])
    }

    func testEnglishAndShortCalls() throws {
        var object = sample()
        object["duration_ms"] = 45_400
        object["agent_name"] = ""
        let transcript = try XCTUnwrap(RelayVoiceTranscript(propsValue: object))
        let rendered = RelayVoiceTranscriptBlock.render(transcript, russian: false)
        let lines = rendered.text.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "Call transcript · 45 s")
        XCTAssertEqual(lines[1], "You: Привет, найди билеты")
        XCTAssertEqual(lines[2], "Agent: Ищу. Нашёл два рейса")
        XCTAssertEqual(RelayVoiceTranscriptBlock.durationText(milliseconds: 150_000, russian: false), "3 min")
        XCTAssertEqual(RelayVoiceTranscriptBlock.durationText(milliseconds: 0, russian: true), "0 с")
        // No duration: the title alone.
        object["duration_ms"] = 0
        let untimed = RelayVoiceTranscriptBlock.render(try XCTUnwrap(RelayVoiceTranscript(propsValue: object)), russian: false)
        XCTAssertEqual(untimed.text.components(separatedBy: "\n")[0], "Call transcript")
    }
}
