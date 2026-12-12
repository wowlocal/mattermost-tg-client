import Testing
@testable import RelayBrowserKit

struct AgentConfirmTests {
    @Test func parsesAndCleans() throws {
        let json = #"{"title":"Перейти к оформлению?","rows":[{"label":"Сайт","value":"dns-shop.ru"},{"label":"Итого","value":89998},{"label":"","value":""}],"effect":"Виталик нажмёт «Перейти к оформлению» и остановится перед оплатой.","kind":"checkout"}"#
        let confirm = try #require(AgentConfirm.parse(json: json))
        #expect(confirm.title == "Перейти к оформлению?")
        #expect(confirm.rows.count == 2)
        #expect(confirm.rows[1].value == "89998")
        #expect(confirm.kind == "checkout")
        #expect(AgentConfirm.parse(json: #"{"rows":[]}"#) == nil)
        #expect(AgentConfirm.parse(json: "not json") == nil)
        #expect(AgentConfirm.parse(json: #"{"title":"x‮evil","kind":"pay"}"#)?.title == "xevil")
        #expect(AgentConfirm.parse(json: #"{"title":"x","kind":"pay"}"#)?.kind == "other")
    }
}
