import Foundation
import Testing
@testable import RelayBrowserKit

/// The device says what the chat says (docs/relay-browser-v2.md, D2): every vector generated from the Hermes plugin's
/// `progress.phrase` (tools/hermes-relay-browser/tests/phrase_vectors.py) comes out of `AgentStepPhrase` unchanged.
/// swift-testing, not XCTest: the suite runs on Command Line Tools (tools/relay-browser-kit-test.sh), which have no XCTest.
struct PhraseVectorsTests {
    private struct Vector: Decodable {
        struct Device: Decodable {
            let action: String
            let label: String
            let value: String
            let title: String
        }

        struct Expect: Decodable {
            let icon: String
            let text: String
            let quiet: Bool
        }

        let tool: String
        let lang: String
        let device: Device
        let expect: Expect
    }

    @Test func everyVector() throws {
        let url = try #require(Bundle.module.url(forResource: "phrase_vectors", withExtension: "json"))
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
        #expect(vectors.count > 40)
        for vector in vectors {
            let language = try #require(AgentLanguage(rawValue: vector.lang))
            let step = AgentStepPhrase.step(AgentActivity(action: vector.device.action, label: vector.device.label, value: vector.device.value, title: vector.device.title), language: language)
            #expect(step.text == vector.expect.text, "\(vector.tool) \(vector.lang)")
            #expect(step.icon == vector.expect.icon, "\(vector.tool) \(vector.lang)")
            #expect(step.quiet == vector.expect.quiet, "\(vector.tool) \(vector.lang)")
        }
    }

    @Test func secretFieldsNeverShowTheText() {
        let step = AgentStepPhrase.step(AgentActivity(action: "type", label: "Код из SMS", value: "1234"), language: .ru)
        #expect(step.text == "Заполняю «Код из SMS»")
        #expect(!step.text.contains("1234"))
    }

    @Test func clipCountsCodePoints() {
        #expect(AgentStepPhrase.clip("  a   b  ", 10) == "a b")
        #expect(AgentStepPhrase.clip("abcdef", 4) == "abc…")
        #expect(AgentStepPhrase.clip("ab cdef", 4) == "ab…")
    }
}
