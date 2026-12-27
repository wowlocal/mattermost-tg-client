import Foundation
import Testing
@testable import RelayBrowserKit

/// The Live Activity's model and content (docs/relay-live-activity.md, "Review and decisions" 4, 9, 10).
struct RelayActivityModelTests {
    private let t0 = Date(timeIntervalSince1970: 1_765_630_800)

    private func task(_ id: String, _ phase: RelayActivityModel.Task.Phase = .working, bot: String = "Виталик", title: String = "", site: String = "", active: TimeInterval = 0, finished: RelayActivityModel.Task.Finished? = nil, inCloud: Bool = false, paused: Bool = false, message: String = "", step: String = "", since: TimeInterval? = nil) -> RelayActivityModel.Task {
        return RelayActivityModel.Task(id: id, bot: bot, title: title, site: site, phase: phase, inCloud: inCloud, paused: paused, icon: "👆", step: step, message: message, started: t0, stateSince: since.map { t0.addingTimeInterval($0) }, steps: 3, lastActivity: t0.addingTimeInterval(active), finished: finished)
    }

    private func content(_ tasks: [RelayActivityModel.Task], background: RelayActivityModel.Background = .init(), lang: AgentLanguage = .ru, lockDetails: Bool = false) -> RelayActivityContent? {
        return RelayActivityModel.content(RelayActivityModel.Input(account: "7", tasks: tasks, background: background, language: lang, lockDetails: lockDetails, now: t0.addingTimeInterval(60)))
    }

    // MARK: States

    @Test func nothingLiveEndsTheActivity() {
        #expect(content([]) == nil)
    }

    @Test func working() throws {
        let c = try #require(content([task("bot1/dns", title: "DNS · корзина", step: "👆 Нажимаю «В корзину»")]))
        #expect(c.state == .working)
        #expect(c.task == "bot1/dns")
        #expect(c.started == 1_765_630_800)
        #expect(c.stopped == 0)
        #expect(c.timerRuns)
        #expect(c.compactTrailing == "👆")
        #expect(c.debugText(lockScreen: true) == "working: Виталик работает — 3 шага")
        #expect(c.debugText(lockScreen: false) == "working: 👆 Нажимаю «В корзину» — Виталик · DNS · корзина")
    }

    @Test func waitingAndThePersonsPageStayWorking() throws {
        #expect(try #require(content([task("a", .waiting)])).state == .working)
        let held = try #require(content([task("a", .personHasPage, since: 30)]))
        #expect(held.state == .working)
        #expect(held.icon == "✋")
        #expect(held.step == "✋ Страница у вас")
        // The agent does not work while the person has the page: the timer stops.
        #expect(held.stopped == 1_765_630_830)
        #expect(!held.timerRuns)
    }

    @Test func pausedAtTheHide() throws {
        let c = try #require(content([task("a", paused: true, since: 50)]))
        #expect(c.state == .paused)
        #expect(c.stopped == 1_765_630_850)
        #expect(!c.timerRuns)
        #expect(c.headline(details: false) == "Виталик ждёт, пока вы вернётесь")
        #expect(c.compactTrailing == "⏸")
    }

    @Test func inTheCloud() throws {
        let c = try #require(content([task("a", inCloud: true, paused: true)]))
        #expect(c.state == .inCloud)
        #expect(c.timerRuns)
        #expect(c.headline(details: false) == "☁ Виталик продолжает в облаке")
        #expect(RelayActivityModel.staleDate(c, now: t0) == nil)
    }

    @Test func needsYouWinsOverAMoreRecentWorkingTask() throws {
        let c = try #require(content([task("work", active: 50), task("mid", .needsYou, title: "Запись МИД · Минск", active: 10, message: "Введи код с картинки", since: 10)]))
        #expect(c.state == .needsYou)
        #expect(c.task == "mid")
        #expect(c.more == 1)
        #expect(c.moreText == "и ещё 1")
        #expect(c.wantsPerson)
        #expect(c.compactTrailing == "✋")
        // The lock screen's default: no title, site or request.
        #expect(c.debugText(lockScreen: true) == "needs: Виталику нужны вы — Откройте Relay (+1)")
        #expect(c.debugText(lockScreen: false) == "needs: Нужны вы · Запись МИД · Минск — Введи код с картинки (+1)")
        #expect(RelayActivityModel.staleDate(c, now: t0) == nil)
    }

    @Test func aRequestStaysWhileRelayIsHidden() throws {
        let c = try #require(content([task("mid", .needsYou, paused: true, message: "Код")]))
        #expect(c.state == .needsYou)
    }

    @Test func theOldestRequestComesFirst() throws {
        let c = try #require(content([task("late", .needsYou, active: 40, since: 40), task("early", .confirm, active: 20, since: 20)]))
        #expect(c.task == "early")
        #expect(c.state == .confirm)
    }

    @Test func confirm() throws {
        let c = try #require(content([task("dns", .confirm, title: "DNS", site: "dns-shop.ru", message: "Перейти к оформлению?")]))
        #expect(c.state == .confirm)
        #expect(c.compactTrailing == "?")
        #expect(c.headline(details: true) == "Виталик спрашивает · dns-shop.ru")
        #expect(c.headline(details: false) == "Виталик спрашивает")
        #expect(c.detail(details: true) == "Перейти к оформлению?")
        #expect(c.detail(details: false) == "Откройте Relay")
    }

    @Test func doneWhenEveryTaskFinished() throws {
        let finished = RelayActivityModel.Task.Finished(summary: "✓ 9 шагов · 4 мин", answer: "\nДобавил RTX 5070 в корзину.\nИтого 64 999 ₽", at: t0.addingTimeInterval(240))
        let c = try #require(content([task("dns", finished: finished)]))
        #expect(c.state == .done)
        #expect(c.summary == "✓ 9 шагов · 4 мин")
        #expect(c.message == "Добавил RTX 5070 в корзину.")
        #expect(c.stopped == 1_765_631_040)
        #expect(c.more == 0)
        #expect(c.compactTrailing == "✓")
        #expect(c.debugText(lockScreen: true) == "done: ✓ 9 шагов · 4 мин — Виталик")
    }

    @Test func aFinishedTaskGivesWayToALiveOne() throws {
        let finished = RelayActivityModel.Task.Finished(summary: "✓", answer: "", at: t0.addingTimeInterval(100))
        let c = try #require(content([task("done", active: 90, finished: finished), task("live", active: 10)]))
        #expect(c.state == .working)
        #expect(c.task == "live")
        #expect(c.more == 0)
    }

    @Test func backgroundTabsOnly() throws {
        let c = try #require(content([], background: .init(count: 2, playing: true, label: "Roveband")))
        #expect(c.state == .backgroundOnly)
        #expect(c.task == "")
        #expect(c.compactTrailing == "▶2")
        #expect(c.minimal == "▶")
        #expect(c.headline(details: true) == "Roveband · играет")
        #expect(c.headline(details: false) == "2 фоновые вкладки")
    }

    @Test func backgroundTabsBesideATask() throws {
        let c = try #require(content([task("a")], background: .init(count: 1)))
        #expect(c.state == .working)
        #expect(c.backgroundTabs == 1)
    }

    @Test func lockScreenDetailsSetting() throws {
        let c = try #require(content([task("mid", .needsYou, title: "МИД", message: "Код")], lockDetails: true))
        #expect(c.showsDetails(lockScreen: true))
        #expect(c.debugText(lockScreen: true) == "needs: Нужны вы · МИД — Код")
    }

    @Test func english() throws {
        let c = try #require(content([task("a", .needsYou, bot: "Vitalik")], lang: .en))
        #expect(c.lang == "en")
        #expect(c.headline(details: false) == "Vitalik needs you")
        #expect(c.detail(details: false) == "Open Relay")
    }

    // MARK: Updates

    @Test func transitions() throws {
        let working = try #require(content([task("a")]))
        var later = working
        later.steps = 4
        later.updated += 5
        #expect(!RelayActivityModel.isTransition(from: working, to: later))
        #expect(RelayActivityModel.differs(working, later))
        var touched = working
        touched.updated += 5
        #expect(!RelayActivityModel.differs(working, touched))
        let needs = try #require(content([task("a", .needsYou)]))
        #expect(RelayActivityModel.isTransition(from: working, to: needs))
        #expect(RelayActivityModel.isTransition(from: nil, to: working))
        #expect(RelayActivityModel.isTransition(from: working, to: nil))
        #expect(RelayActivityModel.staleDate(working, now: t0) == t0.addingTimeInterval(600))
    }

    // MARK: Size, truncation, JSON

    @Test func truncatesByBytesOnCharacterBoundaries() {
        #expect(RelayActivityContent.truncate("short", bytes: 10) == "short")
        let cyrillic = String(repeating: "ж", count: 100)
        let cut = RelayActivityContent.truncate(cyrillic, bytes: 21)
        #expect(cut.utf8.count <= 21)
        #expect(cut.hasSuffix("…"))
        #expect(cut == String(repeating: "ж", count: 9) + "…")
        let emoji = RelayActivityContent.truncate("👆👆👆👆", bytes: 10)
        #expect(emoji == "👆…")
    }

    @Test func worstCaseStaysUnder4KB() throws {
        let long = String(repeating: "Щ", count: 2000)
        let c = RelayActivityContent(state: .needsYou, account: long, task: long, bot: long, icon: long, steps: Int.max, started: Int.max, stopped: Int.max, more: 99, backgroundTabs: 99, playing: true, lang: "ru", lockDetails: true, updated: Int.max, title: long, site: long, step: long, message: long, summary: long)
        let data = try JSONEncoder().encode(c)
        // The attributes are one short string (RelayLiveActivityKit); leave them 512 bytes.
        #expect(data.count + 512 < RelayActivityContent.Limit.payload, "\(data.count)")
        let back = try JSONDecoder().decode(RelayActivityContent.self, from: data)
        #expect(back == c)
    }

    @Test func epochSecondsAreIntegers() throws {
        let c = try #require(content([task("a")]))
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
        #expect(object["st"] as? Int == 1_765_630_800)
        #expect(object["u"] as? Int == 1_765_630_860)
        #expect(object["s"] as? String == "working")
    }

    private struct Vector: Decodable {
        let name: String
        let content: RelayActivityContent
        let lock: String
        let island: String
        let url: String
    }

    /// The shared vectors (a server push in phase B carries the same JSON): decoded with a plain `JSONDecoder`, as the
    /// system decodes a push's `content-state`.
    @Test func vectors() throws {
        let url = try #require(Bundle.module.url(forResource: "activity_vectors", withExtension: "json"))
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
        #expect(vectors.count >= 4)
        for vector in vectors {
            #expect(vector.content.debugText(lockScreen: true) == vector.lock, "\(vector.name)")
            #expect(vector.content.debugText(lockScreen: false) == vector.island, "\(vector.name)")
            #expect(vector.content.url?.absoluteString == vector.url, "\(vector.name)")
        }
        let first = try #require(vectors.first?.content)
        #expect(first.started == 1_765_630_800)
        #expect(first.stopped == 1_765_631_040)
    }

    // MARK: The link and the strings

    @Test func link() throws {
        let link = RelayActivityLink(account: "7", task: "bot1/mid")
        let url = try #require(link.url)
        #expect(url.absoluteString == "relay://agent?account=7&task=bot1/mid")
        #expect(RelayActivityLink(url: url) == link)
        #expect(RelayActivityLink(url: URL(string: "relay://other?task=1")!) == nil)
        #expect(RelayActivityLink(url: URL(string: "https://agent/?task=1")!) == nil)
        #expect(RelayActivityLink(url: URL(string: "RELAY://Agent")!) == RelayActivityLink(account: "", task: ""))
    }

    @Test func dative() {
        #expect(AgentStrings.ruDative("Виталик") == "Виталику")
        #expect(AgentStrings.ruDative("Андрей") == "Андрею")
        #expect(AgentStrings.ruDative("Игорь") == "Игорю")
        #expect(AgentStrings.ruDative("Маша") == "Маше")
        #expect(AgentStrings.ruDative("Аня") == "Ане")
        #expect(AgentStrings.ruDative("Мария") == "Марии")
        #expect(AgentStrings.ruDative("Павел") == "Павлу")
        #expect(AgentStrings.ruDative("Hermes") == "Hermes")
        #expect(AgentStrings(.ru).activityNeedsYou("Hermes") == "Hermes: нужны вы")
        #expect(AgentStrings(.ru).activitySteps(1) == "1 шаг")
        #expect(AgentStrings(.ru).activitySteps(22) == "22 шага")
        #expect(AgentStrings(.ru).activitySteps(11) == "11 шагов")
        #expect(AgentStrings(.en).activitySteps(1) == "1 step")
        #expect(AgentStrings(.ru).lockScreenDetails == "Подробности на заблокированном экране")
    }
}
