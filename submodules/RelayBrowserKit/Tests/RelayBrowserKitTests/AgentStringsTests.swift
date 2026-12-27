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

/// The permission question as Telegram's alert (docs/relay-consent-alert.md, BROW-050): who asks, which sites, where,
/// the password promise, the strip, and the cloud only when it may continue.
struct ConsentAlertTextTests {
    @Test func russianOneSiteOnAnIPhone() {
        let ru = AgentStrings(.ru)
        #expect(ru.consentAlertTitle == "Разрешить доступ к\u{00A0}браузеру?")
        #expect(ru.consentAlertText(bot: "Agent Browser", sites: ["dns-shop.ru"], isPad: false, cloud: false) ==
                "**Agent Browser** хочет открыть dns-shop.ru в браузере Relay на этом iPhone: читать страницы, нажимать и вводить текст. То, что вы вводите в поля паролей, он не видит. Коснитесь полоски вверху экрана, чтобы смотреть или взять управление.")
        #expect([ru.allow, ru.alwaysAllow, ru.cancel] == ["Разрешить", "Разрешить всегда", "Отмена"])
    }

    @Test func englishSitesIPadAndCloud() {
        let en = AgentStrings(.en)
        #expect(en.consentAlertTitle == "Allow Browser Access?")
        let text = en.consentAlertText(bot: "Agent Browser", sites: ["a.com", "b.com", "c.com"], isPad: true, cloud: true)
        #expect(text == "**Agent Browser** wants to open a.com, b.com and c.com in Relay's browser on this iPad: read pages, tap and type. It doesn't see what you type in password fields. Tap the bar at the top of the screen to watch or take over. If you leave Relay, it can go on in the cloud browser.")
        #expect([en.allow, en.alwaysAllow, en.cancel] == ["Allow", "Always Allow", "Cancel"])
    }

    @Test func noSiteSaysWhatItDoes() {
        #expect(AgentStrings(.ru).consentAlertText(bot: "Бот", sites: [], isPad: false, cloud: true).hasPrefix(
            "**Бот** хочет пользоваться браузером Relay на этом iPhone: открывать и читать страницы, нажимать и вводить текст."))
        #expect(AgentStrings(.ru).consentAlertText(bot: "Бот", sites: [], isPad: false, cloud: true).hasSuffix(
            "Если вы выйдете из Relay, он сможет продолжить в облачном браузере."))
        #expect(AgentStrings(.en).consentAlertText(bot: "Bot", sites: [], isPad: false, cloud: false).hasPrefix(
            "**Bot** wants to use Relay's browser on this iPhone: open and read pages, tap and type."))
    }

    /// A bot named with Telegram's markdown markers cannot bold or link a part of the text.
    @Test func markersInANameAreDropped() {
        let text = AgentStrings(.en).consentAlertText(bot: "**Evil** [x](y)", sites: ["a_b.com"], isPad: false, cloud: false)
        #expect(text.hasPrefix("**Evil x(y)** wants to open a_b.com "))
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
