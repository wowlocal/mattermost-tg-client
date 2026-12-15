import Foundation
import Testing
@testable import RelayBrowserKit

struct TabOverviewModelTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    /// The lab's rec-tabs: two agent pages (МИД needs the person, opened from it; DNS waits), Roveband playing and DHL
    /// kept for 30 minutes, one minimized github.com.
    func lab() -> TabOverviewModel {
        let dns = StartPageModel.LiveTask(id: "vit/dns", bot: "Виталик", title: "DNS · корзина", site: "dns-shop.ru", state: .waiting, line: "")
        let mfa = StartPageModel.LiveTask(id: "vit/mfa", bot: "Виталик", title: "Запись МИД · Минск", site: "zapis.mfa.gov.by", state: .needsYou, line: "Введи код")
        let roveband = TabOverviewModel.BackgroundEntry(tab: StartPageModel.BackgroundTab(id: "rb/radio", app: "Roveband", label: "roveband.app", site: "roveband.app", state: .playing), since: now.addingTimeInterval(-600))
        let dhl = TabOverviewModel.BackgroundEntry(tab: StartPageModel.BackgroundTab(id: "dhl/track", app: "dhl", label: "DHL", site: "dhl.com", state: .keeping), since: now.addingTimeInterval(-1800))
        let github = TabOverviewModel.OwnTab(id: "b1", title: "wowlocal", url: "https://github.com/wowlocal")
        return TabOverviewModel(agent: [dns, mfa], currentAgent: "vit/mfa", background: [roveband, dhl], yours: [github])
    }

    @Test func groupsInTheLabsOrder() {
        let sections = self.lab().sections(AgentStrings(.ru), now: now)
        #expect(sections.map(\.title) == ["Задачи агента · 2", "Фоновые · 2", "Ваши · 1"])
        #expect(sections[0].stop == "Стоп")
        #expect(sections[1].stop == nil)
        // The page waiting on the person comes first.
        #expect(sections[0].cards.map(\.site) == ["zapis.mfa.gov.by", "dns-shop.ru"])
    }

    @Test func agentBadges() {
        let cards = self.lab().sections(AgentStrings(.ru), now: now)[0].cards
        #expect(cards[0].badgeLine == "✋ Нужны вы")
        #expect(cards[0].badgeStyle == .needsYou)
        // Opened from the МИД page: outlined as the current one.
        #expect(cards[0].accent == .current)
        #expect(cards[1].badgeLine == "Виталик · ждёт")
        #expect(cards[1].accent == .agent)
        #expect(cards[1].inCloud == false)
        let working = TabOverviewModel(agent: [StartPageModel.LiveTask(id: "a", bot: "Vitalik", title: "", site: "x.com", state: .working, line: "", inCloud: true)], background: [], yours: [])
        let card = working.sections(AgentStrings(.en))[0].cards[0]
        #expect(card.badgeLine == "● Vitalik · working")
        #expect(card.inCloud == true)
    }

    @Test func backgroundBadges() {
        let cards = self.lab().sections(AgentStrings(.ru), now: now)[1].cards
        #expect(cards.map(\.badgeLine) == ["▶ Roveband", "DHL · 30 мин"])
        #expect(cards[0].playable && cards[0].playing)
        #expect(!cards[1].playable)
        #expect(AgentStrings(.en).ageShort(7300) == "2 h")
        #expect(AgentStrings(.ru).ageShort(5) == "1 мин")
    }

    @Test func aBackgroundTabThatNeedsThePersonComesFirst() {
        var model = self.lab()
        model.background.append(TabOverviewModel.BackgroundEntry(tab: StartPageModel.BackgroundTab(id: "bank/s", app: "Банк", label: "", site: "bank.ru", state: .needsYou), since: now))
        let cards = model.sections(AgentStrings(.ru), now: now)[1].cards
        #expect(cards.first?.badgeLine == "✋ Нужны вы · Банк")
        #expect(cards.first?.accent == .needsYou)
    }

    @Test func footer() {
        #expect(self.lab().footer(AgentStrings(.ru)) == "Виталик · 2 · фон · 2")
        #expect(self.lab().footer(AgentStrings(.en)) == "Виталик · 2 · background · 2")
        var two = self.lab()
        two.agent.append(StartPageModel.LiveTask(id: "z/1", bot: "Зоя", title: "", site: "a.ru", state: .working, line: ""))
        // Bots in the grid's order: Виталик's needing page first, then Зоя's working one, then Виталик's idle one.
        #expect(two.footer(AgentStrings(.ru)) == "Виталик · 2 · Зоя · 1 · фон · 2")
        let mine = TabOverviewModel(agent: [], background: [], yours: [TabOverviewModel.OwnTab(id: "1", title: "", url: "https://a.ru")])
        #expect(mine.footer(AgentStrings(.ru)) == "1 вкладка")
        #expect(mine.footer(AgentStrings(.en)) == "1 tab")
        #expect(AgentStrings(.ru).tabsCount(2) == "2 вкладки")
        #expect(AgentStrings(.ru).tabsCount(5) == "5 вкладок")
        #expect(AgentStrings(.ru).tabsCount(21) == "21 вкладка")
        #expect(TabOverviewModel(agent: [], background: [], yours: []).footer(AgentStrings(.ru)) == "Вкладок нет")
        let backgroundOnly = TabOverviewModel(agent: [], background: [TabOverviewModel.BackgroundEntry(tab: StartPageModel.BackgroundTab(id: "rb", app: "Roveband", label: "", site: "roveband.app", state: .playing), since: now)], yours: [])
        #expect(backgroundOnly.footer(AgentStrings(.ru)) == "Фон · 1")
        #expect(TabOverviewModel(agent: [], background: [], yours: []).sections(AgentStrings(.ru)).isEmpty)
    }

    @Test func yoursCards() {
        let card = self.lab().sections(AgentStrings(.ru), now: now)[2].cards[0]
        #expect(card.site == "github.com")
        #expect(card.letter == "G")
        #expect(card.badge.isEmpty)
        #expect(card.accent == .none)
        #expect((0 ..< TabOverviewModel.colorCount).contains(card.colorIndex))
    }

    @Test func debugLines() {
        let lines = self.lab().debugLines(AgentStrings(.ru), now: now)
        #expect(lines["agent"] == ["zapis.mfa.gov.by [✋ Нужны вы] (current)", "dns-shop.ru [Виталик · ждёт]"])
        #expect(lines["background"] == ["roveband.app [▶ Roveband]", "dhl.com [DHL · 30 мин]"])
        #expect(lines["yours"] == ["github.com"])
    }
}
