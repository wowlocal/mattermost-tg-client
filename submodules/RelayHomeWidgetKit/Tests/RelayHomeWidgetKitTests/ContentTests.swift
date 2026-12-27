import Foundation
import Testing
@testable import RelayHomeWidgetKit

@Suite struct ContentTests {
    func content(_ template: String?, _ fields: String, visual: String? = nil, home: Bool = true) -> RelayHomeContent {
        return RelayHomeContent.make(title: "Card", template: template, fields: fields, visual: visual, home: home)
    }

    @Test func statLines() {
        #expect(self.content("stat", "{\"value\":42,\"unit\":\"%\"}").line == "42%")
        #expect(self.content("stat", "{\"value\":128,\"unit\":\"мс\"}").line == "128 мс")
        #expect(self.content("stat", "{\"value\":\"€1240\",\"caption\":\"left\"}").line == "€1240 left")
        #expect(self.content("stat", "{\"value\":2.5}").line == "2.5")
        #expect(self.content("stat", "{\"unit\":\"%\"}").body == .titleOnly)
        #expect(self.content("stat", "{\"value\":true}").body == .titleOnly)
        #expect(self.content("stat", "{\"value\":64,\"unit\":\"%\"}").fraction == 0.64)
    }

    @Test func titleFromFieldsWins() {
        #expect(self.content("stat", "{\"title\":\"Котёл\",\"value\":1}").title == "Котёл")
        #expect(self.content("stat", "{\"title\":\"  \",\"value\":1}").title == "Card")
    }

    @Test func progress() {
        let c = self.content("progress", "{\"steps\":[\"Отправлена\",\"Сортировка\",\"В пути\",\"Доставлена\"],\"current\":2}")
        #expect(c.line == "В пути · 67%")
        #expect(c.fraction! > 0.66 && c.fraction! < 0.67)
        #expect(self.content("progress", "{\"steps\":[\"a\",\"b\"],\"current\":9}").line == "b · 100%")
        #expect(self.content("progress", "{\"percent\":150}").line == "100%")
        #expect(self.content("progress", "{\"eta\":\"Thu\"}").line == "Thu")
        #expect(self.content("progress", "{}").body == .titleOnly)
    }

    @Test func listRowsLimitByPlacement() {
        let rows = (1...10).map { "{\"label\":\"r\($0)\",\"value\":\"\($0)\"}" }.joined(separator: ",")
        let home = self.content("list", "{\"rows\":[\(rows)]}", home: true)
        let hub = self.content("list", "{\"rows\":[\(rows)]}", home: false)
        guard case let .list(homeRows) = home.body, case let .list(hubRows) = hub.body else {
            Issue.record("not a list")
            return
        }
        #expect(homeRows.count == 8)
        #expect(hubRows.count == 4)
        #expect(home.line == "r1 · 1 +7")
        #expect(self.content("list", "{\"rows\":[{\"value\":\"x\"}]}").body == .titleOnly)
    }

    @Test func chart() {
        let c = self.content("chart", "{\"kind\":\"bars\",\"points\":[1,2,3.5],\"unit\":\"%\"}")
        guard case let .chart(kind, points, _, value, _, _) = c.body else {
            Issue.record("not a chart")
            return
        }
        #expect(kind == "bars")
        #expect(points == [1, 2, 3.5])
        #expect(value == "3.5")
        #expect(c.line == "3.5%")
        #expect(self.content("chart", "{\"kind\":\"pie\",\"points\":[1]}").line == "1")
        #expect(self.content("chart", "{}").body == .titleOnly)
    }

    @Test func note() {
        let c = self.content("note", "{\"text\":\"\\n• Бюджет\\n• Сроки\\n\\n\",\"when\":\"2026-12-15T10:00:00+01:00\"}")
        guard case let .note(lines, when, _) = c.body else {
            Issue.record("not a note")
            return
        }
        #expect(lines == ["• Бюджет", "• Сроки"])
        #expect(when == Date(timeIntervalSince1970: 1_797_325_200))
        #expect(c.line == "• Бюджет")
        #expect(self.content("note", "{\"text\":\"\"}").body == .titleOnly)
        let long = String(repeating: "я", count: 900)
        guard case let .note(longLines, _, _) = self.content("note", "{\"text\":\"\(long)\"}").body else {
            Issue.record("not a note")
            return
        }
        #expect(longLines[0].count == 600)
    }

    @Test func scoreboard() {
        let c = self.content("scoreboard", "{\"sides\":[{\"name\":\"Мы\",\"score\":7},{\"name\":\"Они\",\"score\":-2}],\"serving\":1,\"step\":0}")
        guard case let .scoreboard(sides, _, serving, step) = c.body else {
            Issue.record("not a scoreboard")
            return
        }
        #expect(sides == [RelayHomeContent.Side(name: "Мы", score: 7), RelayHomeContent.Side(name: "Они", score: 0)])
        #expect(serving == 1)
        #expect(step == 1)
        #expect(c.line == "Мы 7 : 0 Они")
        #expect(self.content("scoreboard", "{\"sides\":[{\"name\":\"A\"}]}").body == .titleOnly)
    }

    @Test func visuals() {
        #expect(self.content("stat", "{\"value\":1}", visual: "{\"icon\":\"📦\"}").visual == .icon("📦"))
        #expect(self.content("stat", "{\"value\":1}", visual: "{\"chart\":\"spark\"}").visual == .chart("spark"))
        #expect(self.content("stat", "{\"value\":1}", visual: "{\"icon\":\"too long text\"}").visual == nil)
        #expect(self.content("stat", "{\"value\":1}", visual: "{\"chart\":\"pie\"}").visual == nil)
    }

    @Test func appItemsArePictures() {
        let item = RelayHomeItem(key: "7|app|a/w", account: "7", kind: .app, bot: "b", botName: "B", title: "T", updatedAt: 0)
        #expect(RelayHomeContent.make(item).body == .picture)
        #expect(self.content("snapshot", "{\"app\":\"a\",\"widget\":\"w\"}").body == .picture)
        #expect(self.content(nil, "{}").body == .titleOnly)
    }
}

@Suite struct StampTests {
    let tz = TimeZone(identifier: "Europe/Berlin")!
    let locale = Locale(identifier: "ru_RU")

    @Test func todayAndBefore() {
        let now = Date(timeIntervalSince1970: 1_797_336_000) // 2026-12-15 13:00 Berlin
        let today = RelayHomeStamp.make(dataTime: Int64((now.timeIntervalSince1970 - 3600) * 1000), staleAfter: nil, now: now, lang: "ru", timeZone: self.tz, locale: self.locale)
        #expect(today?.text == "Обновлено в 12:00")
        #expect(today?.stale == false)
        let before = RelayHomeStamp.make(dataTime: Int64((now.timeIntervalSince1970 - 2 * 86400) * 1000), staleAfter: 3600, now: now, lang: "en", timeZone: self.tz, locale: Locale(identifier: "en_GB"))
        #expect(before?.text == "Updated Dec 13")
        let yesterday = RelayHomeStamp.make(dataTime: Int64((now.timeIntervalSince1970 - 86400) * 1000), staleAfter: nil, now: now, lang: "ru", timeZone: self.tz, locale: self.locale)
        #expect(yesterday?.text == "Обновлено вчера в 13:00")
        let lastYear = RelayHomeStamp.make(dataTime: Int64((now.timeIntervalSince1970 - 400 * 86400) * 1000), staleAfter: nil, now: now, lang: "ru", timeZone: self.tz, locale: self.locale)
        #expect(lastYear?.text.hasSuffix("2025 г.") == true || lastYear?.text.contains("2025") == true)
        #expect(before?.stale == true)
        #expect(RelayHomeStamp.make(dataTime: 0, staleAfter: nil, now: now, lang: "ru") == nil)
    }

    @Test func nextChange() {
        let now = Date(timeIntervalSince1970: 1_797_336_000)
        let data = Int64((now.timeIntervalSince1970 - 60) * 1000)
        let next = RelayHomeStamp.nextChange(dataTime: data, staleAfter: 600, now: now, timeZone: self.tz)
        #expect(next == Date(timeIntervalSince1970: now.timeIntervalSince1970 - 60 + 600))
        let midnight = RelayHomeStamp.nextChange(dataTime: data, staleAfter: nil, now: now, timeZone: self.tz)
        #expect(midnight == Date(timeIntervalSince1970: 1_797_375_600)) // 2026-12-16 00:00 Berlin
    }

    @Test func pictureStamp() {
        let now = Date(timeIntervalSince1970: 1_797_336_000)
        let item = RelayHomeItem(key: "7|app|a/w", account: "7", kind: .app, bot: "b", botName: "B", title: "T", updatedAt: 0)
        #expect(RelayHomeStamp.make(item: item, pictureTime: nil, now: now, lang: "ru") == nil)
        let stale = RelayHomeStamp.make(item: item, pictureTime: Int64((now.timeIntervalSince1970 - 3 * 3600) * 1000), now: now, lang: "ru", timeZone: self.tz, locale: self.locale)
        #expect(stale?.stale == true)
    }
}
