import Foundation
import Testing
@testable import RelayBrowserKit

/// The status bar strip's words and tint (docs/relay-agent-status-strip.md, STRIP-F1…F4).
struct RelayAgentStripTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let mfa = RelayIslandModel.Task(id: "vit/mfa", bot: "Виталик", title: "Запись МИД · Минск", site: "zapis.mfa.gov.by", state: .needsYou, icon: "👆", message: "Введи код")
    let dns = RelayIslandModel.Task(id: "vit/dns", bot: "Виталик", title: "DNS · корзина", site: "dns-shop.ru", state: .working, icon: "⌨️")

    func finished(_ at: Date) -> RelayIslandModel.Task {
        return RelayIslandModel.Task(id: "vit/dns", bot: "Виталик", title: "DNS · корзина", site: "dns-shop.ru", state: .waiting, icon: "✓", finishedAt: at)
    }

    @Test func hiddenWithNothing() {
        #expect(RelayAgentStrip.make(RelayIslandModel(tasks: []), strings: AgentStrings(.ru), now: t0) == nil)
        #expect(RelayAgentStrip.nextChange(RelayIslandModel(tasks: []), now: t0) == nil)
    }

    @Test func working() {
        let ru = RelayAgentStrip.make(RelayIslandModel(tasks: [dns]), strings: AgentStrings(.ru), now: t0)
        #expect(ru == RelayAgentStrip(kind: .working, text: "Агент работает · DNS · корзина", taskId: "vit/dns"))
        #expect(ru?.tint == .agent)
        let en = RelayAgentStrip.make(RelayIslandModel(tasks: [dns]), strings: AgentStrings(.en), now: t0)
        #expect(en?.text == "Agent working · DNS · корзина")
    }

    /// The request comes first and turns the strip orange, whatever order the tasks are in.
    @Test func needsYouFirst() {
        let strip = RelayAgentStrip.make(RelayIslandModel(tasks: [dns, mfa]), strings: AgentStrings(.ru), now: t0)
        #expect(strip?.kind == .needsYou)
        #expect(strip?.tint == .attention)
        #expect(strip?.text == "Нужны вы · Запись МИД · Минск +1")
        #expect(strip?.taskId == "vit/mfa")
        #expect(RelayAgentStrip.make(RelayIslandModel(tasks: [mfa]), strings: AgentStrings(.en), now: t0)?.text == "Needs you · Запись МИД · Минск")
    }

    /// A task without a title is named by its site, then by its bot.
    @Test func names() {
        var task = dns
        task.title = ""
        #expect(RelayAgentStrip.make(RelayIslandModel(tasks: [task]), strings: AgentStrings(.ru), now: t0)?.text == "Агент работает · dns-shop.ru")
        task.site = ""
        #expect(RelayAgentStrip.make(RelayIslandModel(tasks: [task]), strings: AgentStrings(.ru), now: t0)?.text == "Агент работает · Виталик")
    }

    /// A waiting task that has not finished is still in the bot's turn; the person's page says so.
    @Test func waitingAndPersonHasPage() {
        var waiting = dns
        waiting.state = .waiting
        #expect(RelayAgentStrip.make(RelayIslandModel(tasks: [waiting]), strings: AgentStrings(.ru), now: t0)?.kind == .working)
        var mine = dns
        mine.state = .personHasPage
        #expect(RelayAgentStrip.make(RelayIslandModel(tasks: [mine]), strings: AgentStrings(.ru), now: t0)?.text == "Страница у вас · DNS · корзина")
    }

    /// ✓ for `doneLinger` seconds, then the strip leaves; the app is told when to draw it again.
    @Test func doneThenLeaves() {
        let model = RelayIslandModel(tasks: [finished(t0)])
        let done = RelayAgentStrip.make(model, strings: AgentStrings(.ru), now: t0.addingTimeInterval(1))
        #expect(done == RelayAgentStrip(kind: .done, text: "✓ Готово · DNS · корзина", taskId: "vit/dns"))
        #expect(done?.tint == .agent)
        #expect(RelayAgentStrip.make(model, strings: AgentStrings(.en), now: t0)?.text == "✓ Done · DNS · корзина")
        #expect(RelayAgentStrip.nextChange(model, now: t0.addingTimeInterval(1)) == t0.addingTimeInterval(RelayAgentStrip.doneLinger))
        #expect(RelayAgentStrip.make(model, strings: AgentStrings(.ru), now: t0.addingTimeInterval(RelayAgentStrip.doneLinger)) == nil)
        #expect(RelayAgentStrip.nextChange(model, now: t0.addingTimeInterval(RelayAgentStrip.doneLinger)) == nil)
    }

    /// While another task works, the finished one does not take the strip (nor schedule a change).
    @Test func doneYieldsToWork() {
        let other = RelayIslandModel.Task(id: "vit/mfa", bot: "Виталик", title: "МИД", site: "", state: .working)
        let model = RelayIslandModel(tasks: [finished(t0), other])
        #expect(RelayAgentStrip.make(model, strings: AgentStrings(.ru), now: t0)?.text == "Агент работает · МИД")
        #expect(RelayAgentStrip.nextChange(model, now: t0) == nil)
    }

    @Test func backgroundTabsAlone() {
        let model = RelayIslandModel(tasks: [], backgroundCount: 2, backgroundIcon: "📻")
        let strip = RelayAgentStrip.make(model, strings: AgentStrings(.ru), now: t0)
        #expect(strip?.kind == .background)
        #expect(strip?.text == "📻 " + AgentStrings(.ru).backgroundTabsCount(2))
        #expect(strip?.taskId == nil)
        // After «✓ Готово» the background tabs keep the strip.
        let after = RelayIslandModel(tasks: [finished(t0)], backgroundCount: 1)
        #expect(RelayAgentStrip.make(after, strings: AgentStrings(.en), now: t0.addingTimeInterval(10))?.text == "🌐 1 background tab")
    }

    /// A question put away keeps the strip orange (its tap brings the card back).
    @Test func pendingQuestion() {
        let strip = RelayAgentStrip.make(RelayIslandModel(tasks: [], pendingQuestion: true), strings: AgentStrings(.ru), now: t0)
        #expect(strip == RelayAgentStrip(kind: .needsYou, text: "Нужны вы", taskId: nil))
    }
}
