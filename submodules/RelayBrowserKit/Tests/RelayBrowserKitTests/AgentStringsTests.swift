import Testing
@testable import RelayBrowserKit

struct AgentStringsTests {
    @Test func russianPlural() {
        #expect(AgentStrings(.ru).botWaits("Виталик", asked: 0) == "Виталик ждёт, пока вы не продолжите")
        #expect(AgentStrings(.ru).botWaits("Виталик", asked: 1) == "Виталик ждёт, пока вы не продолжите · спрашивал 1 раз")
        #expect(AgentStrings(.ru).botWaits("Виталик", asked: 3) == "Виталик ждёт, пока вы не продолжите · спрашивал 3 раза")
        #expect(AgentStrings(.ru).botWaits("Виталик", asked: 12) == "Виталик ждёт, пока вы не продолжите · спрашивал 12 раз")
        #expect(AgentStrings(.en).botWaits("Vitalik", asked: 1) == "Vitalik waits until you resume · asked 1 time")
    }

    @Test func keyTerms() {
        let ru = AgentStrings(.ru)
        #expect([ru.done, ru.cant, ru.stop, ru.takeOver, ru.resume, ru.youHaveThePage, ru.yourTurn, ru.needsYou] ==
                ["Готово", "Не могу", "Стоп", "Взять управление", "Продолжить", "Страница у вас", "Ваш ход", "Нужны вы"])
        let en = AgentStrings(.en)
        #expect([en.done, en.cant, en.stop] == ["Done", "I can't", "Stop"])
    }
}
