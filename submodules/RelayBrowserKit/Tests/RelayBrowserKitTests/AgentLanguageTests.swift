import Testing
@testable import RelayBrowserKit

struct AgentLanguageTests {
    @Test func detect() {
        #expect(AgentLanguage.detect("Введи код с картинки и нажми Confirm") == .ru)
        #expect(AgentLanguage.detect("Enter the code and tap Confirm") == .en)
        #expect(AgentLanguage.detect("ok") == nil)
        #expect(AgentLanguage.detect(nil) == nil)
        // Site names are Latin in any language; links and code do not count.
        #expect(AgentLanguage.detect("Открой https://dns-shop.ru/very/long/english/path") == .ru)
        #expect(AgentLanguage.detect("https://example.com/path `code`") == nil)
        // Synthetic turns say nothing about the person.
        #expect(AgentLanguage.detect("[relay_browser] the person gave the page back") == nil)
    }

    @Test func namesOnlyTellRussian() {
        #expect(AgentLanguage.detectName("RTX 5070") == nil)
        #expect(AgentLanguage.detectName("flights") == nil)
        #expect(AgentLanguage.detectName("DNS · корзина") == .ru)
    }

    @Test func resolveOrder() {
        #expect(AgentLanguage.resolve(progressLang: "en", texts: ["Привет, это русский"], remembered: .ru, preferredLanguages: ["ru-RU"]) == .en)
        #expect(AgentLanguage.resolve(progressLang: nil, texts: [nil, "Привет, это русский"], remembered: .en, preferredLanguages: ["en-US"]) == .ru)
        #expect(AgentLanguage.resolve(progressLang: "xx", texts: ["ok"], remembered: .ru, preferredLanguages: ["en-US"]) == .ru)
        #expect(AgentLanguage.resolve(progressLang: nil, texts: [], remembered: nil, preferredLanguages: ["ru-BY", "en"]) == .ru)
        #expect(AgentLanguage.resolve(progressLang: nil, texts: [], remembered: nil, preferredLanguages: ["uk-UA"]) == .en)
        #expect(AgentLanguage.resolve(progressLang: nil, texts: [], remembered: nil, preferredLanguages: []) == .en)
    }
}
