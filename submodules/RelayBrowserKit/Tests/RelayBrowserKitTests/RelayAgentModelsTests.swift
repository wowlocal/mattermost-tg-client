import Foundation
import Testing
@testable import RelayBrowserKit

/// The agent's model setting as Hermes reports it (docs/relay-agent-models.md) and the page's words.
struct RelayAgentModelsTests {
    static let answer = """
    {"ok": true, "settings": [{"id": "agent.model", "type": "model", "scopes": ["default", "chat"],
      "default": {"provider": "openai-codex", "model": "gpt-6.2-sol", "provider_name": "ChatGPT"},
      "chat": {"provider": "custom:cloudru", "model": "GigaChat/GigaChat-4-708B-A41", "provider_name": "Cloud.ru"},
      "chat_available": true, "running": "gpt-6.2-sol",
      "providers": [
        {"id": "openai-codex", "name": "ChatGPT", "current": true, "total": 2,
         "models": [{"id": "gpt-6.2-sol", "title": "GPT-6.2 Sol", "context": 400000, "tools": true, "reasoning": true, "price": "$$$"},
                    {"id": "gpt-6-luna", "tools": null}]},
        {"id": "custom:cloudru", "name": "Cloud.ru", "current": false, "total": 3,
         "models": [{"id": "GigaChat/GigaChat-4-708B-A41", "context": 1000000, "tools": true, "price": "free"},
                    {"id": "GigaChat/GigaChat-4-37B-A3", "context": 262144, "tools": true, "reasoning": true, "price": "$$"},
                    {"id": "openai/gpt-oss-120b", "context": 131072, "tools": false, "vision": true, "price": "weird"}]}]}]}
    """

    func setting() throws -> RelayAgentModelSetting {
        let object = try JSONSerialization.jsonObject(with: Data(Self.answer.utf8)) as! [String: Any]
        return try #require(RelayAgentModelSetting(answer: object))
    }

    @Test func testDecode() throws {
        let s = try setting()
        #expect(s.defaultRoute == RelayAgentModelRoute(provider: "openai-codex", model: "gpt-6.2-sol", providerName: "ChatGPT"))
        #expect(s.chatRoute?.model == "GigaChat/GigaChat-4-708B-A41")
        #expect(s.chatAvailable)
        #expect(s.running == "gpt-6.2-sol")
        #expect(s.providers.map(\.id) == ["openai-codex", "custom:cloudru"])
        #expect(s.providers[1].total == 3)
        let oss = s.providers[1].models[2]
        #expect(oss.tools == false)
        #expect(oss.price == nil)  // an unknown tier is left out, not guessed
        #expect(s.providers[0].models[1].tools == nil)
    }

    @Test func testCheckedPerScope() throws {
        let s = try setting()
        #expect(s.checked(scope: .defaultScope)?.model == "gpt-6.2-sol")
        #expect(s.checked(scope: .chat)?.model == "GigaChat/GigaChat-4-708B-A41")
        let followsDefault = RelayAgentModelSetting(defaultRoute: s.defaultRoute, chatRoute: nil, chatAvailable: true, providers: s.providers)
        #expect(followsDefault.checked(scope: .chat)?.model == "gpt-6.2-sol")
        #expect(RelayAgentModelRoute(provider: "", model: "gpt-6.2-sol").same(s.defaultRoute))
        #expect(!(RelayAgentModelRoute(provider: "nous", model: "gpt-6.2-sol").same(s.defaultRoute)))
    }

    @Test func testWords() throws {
        let s = try setting()
        let giga = s.providers[1].models[0]
        #expect(giga.displayTitle == "GigaChat-4-708B-A41")
        #expect(giga.subtitle(russian: true) == "1M контекст · инструменты · бесплатно")
        #expect(giga.subtitle(russian: false) == "1M context · tools · free")
        #expect(s.providers[1].models[1].subtitle(russian: true) == "262K контекст · инструменты · $$ · рассуждения")
        #expect(s.providers[1].models[2].subtitle(russian: false) == "131K context · no tools · vision")
        #expect(s.providers[0].models[0].displayTitle == "GPT-6.2 Sol")
        #expect(s.providers[0].models[1].subtitle(russian: true) == "")
        #expect(s.label(s.chatRoute) == "GigaChat-4-708B-A41 · Cloud.ru")
        #expect(s.label(RelayAgentModelRoute(provider: "custom:cloudru", model: "GigaChat/GigaChat-4-37B-A3")) == "GigaChat-4-37B-A3 · Cloud.ru")
        #expect(RelayAgentModel.contextLabel(1_500_000) == "1.5M")
        #expect(RelayAgentModel.contextLabel(8192) == "8K")
        #expect(RelayAgentModelTexts.toast(russian: true, label: "X", chat: false) == "Модель агента: X")
        #expect(RelayAgentModelTexts.toast(russian: false, label: "X", chat: true) == "Model in this chat: X")
    }

    @Test func testChatUnavailableAndCopies() throws {
        let object: [String: Any] = ["ok": true, "settings": [["id": "agent.model", "default": ["provider": "p", "model": "m"], "chat_available": false, "chat_unavailable": "no_session", "providers": []]]]
        let s = try #require(RelayAgentModelSetting(answer: object))
        #expect(s.chatUnavailable == "no_session")
        #expect(!s.chatAvailable)
        let moved = s.with(chatRoute: RelayAgentModelRoute(provider: "p", model: "x"))
        #expect(moved.chatRoute?.model == "x")
        #expect(moved.chatUnavailable == "no_session")
        #expect(moved.with(defaultRoute: nil).defaultRoute == nil)
    }

    @Test func testRejectsOtherAnswers() {
        #expect(RelayAgentModelSetting(answer: ["ok": true, "settings": [["id": "agent.voice"]]]) == nil)
        #expect(RelayAgentModelSetting(answer: ["ok": false, "error": "forbidden"]) == nil)
    }
}
