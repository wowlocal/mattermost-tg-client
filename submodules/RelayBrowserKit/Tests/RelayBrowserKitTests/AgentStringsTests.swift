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

    /// The lab's ⋯ menu words (rec-menu) for Relay's own items.
    @Test func bottomBarMenu() {
        let ru = AgentStrings(.ru)
        #expect([ru.minimizeToChat, ru.addToFavorites, ru.removeFromFavorites, ru.clearBrowsingHistory] ==
                ["Свернуть в чат", "В избранное", "Убрать из избранного", "Очистить историю"])
        // English keeps the item Relay shipped before Phase 2.
        #expect(AgentStrings(.en).clearBrowsingHistory == "Clear Browsing History")
    }
}

struct AskBotNameTests {
    @Test func russianNamesInTheAccusative() {
        let ru = AgentStrings(.ru)
        #expect(ru.askBot("Виталик") == "Попросить Виталика")
        #expect(ru.askBot("Павел") == "Попросить Павла")
        #expect(ru.askBot("Лев") == "Попросить Льва")
        #expect(ru.askBot("Любовь") == "Попросить Любовь")
        #expect(ru.askBot("Маша") == "Попросить Машу")
        #expect(ru.askBot("Agent Browser") == "Попросить Agent Browser")
    }

    /// QA 2026-12-14: the local notifications (needs you, paused, cloud) speak the conversation's language too.
    @Test func notifications() {
        let ru = AgentStrings(.ru)
        #expect(ru.notifyNeedsYouTitle("Запись на приём") == "Запись на приём: нужны вы")
        #expect(ru.notifyPausedTitle("Запись на приём") == "Запись на приём: на паузе")
        #expect(ru.notifyPausedBody(site: "zapis.mfa.gov.by") == "Relay в фоне, поэтому задача на zapis.mfa.gov.by на паузе. Откройте Relay, чтобы она продолжилась.")
        #expect(ru.list(["a", "b", "c"]) == "a, b и c")
        #expect(ru.notifyPausedManyTitle(2) == "Задачи агентов на паузе: 2")
        let en = AgentStrings(.en)
        #expect(en.notifyNeedsYouTitle("MFA") == "MFA needs you")
        #expect(en.notifyPausedBody(site: nil) == "Relay is in the background, so the task on the page is paused. Open Relay to let it continue.")
        #expect(en.notifyCloudFailedBody(["A", "B"]) == "Relay is in the background and the cloud browser could not take over, so A and B are paused. Open Relay to let them continue.")
    }
}

/// The Russian-locale pass: the chip, the task list, the request card and the cloud's words were English in a Russian
/// Telegram. English stays as it was (the QA runner reads some of it).
struct AgentChromeWordsTests {
    @Test func russianPluralsAndEnglishAsBefore() {
        let ru = AgentStrings(.ru)
        #expect(ru.moreTasksSpoken(1, needsYou: false) == "ещё 1 задача агента")
        #expect(ru.moreTasksSpoken(3, needsYou: true) == "ещё 3 задачи агентов, одной нужны вы")
        #expect(ru.moreTasksSpoken(5, needsYou: false) == "ещё 5 задач агентов")
        #expect(ru.moreCodeLines(2) == "… ещё 2 строки")
        #expect(ru.moreCodeLines(11) == "… ещё 11 строк")
        #expect(ru.cloudHolds("Виталик", site: "github.com") == "Виталик работает с github.com в облаке")
        let en = AgentStrings(.en)
        #expect(en.moreTasksSpoken(1, needsYou: false) == "1 more agent task")
        #expect(en.moreTasksSpoken(2, needsYou: true) == "2 more agent tasks, one needs you")
        #expect(en.moreCodeLines(1) == "… 1 more line")
        #expect(en.evalCardTitle("Vitalik", site: "github.com") == "Vitalik wants to run code on github.com")
        #expect(en.bringingBack("github.com") == "Bringing github.com back to the phone…")
    }
}
