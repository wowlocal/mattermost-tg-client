import Foundation
import Testing
@testable import RelayHomeWidgetKit

/// HOME-009: a note's «when» in Telegram's words, minutes only, short enough for the small widget.
@Suite struct WhenTextTests {
    let tz = TimeZone(identifier: "Europe/Berlin")!
    let ru24 = Locale(identifier: "ru_RU")
    let us12 = Locale(identifier: "en_US")
    let now = Date(timeIntervalSince1970: 1_797_336_000) // 2026-12-15 13:00 Berlin

    @Test func withinTheHour() {
        let soon = self.now.addingTimeInterval(21 * 60 + 5)
        #expect(RelayHomeWhenText.text(when: soon, now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24) == "через 21 мин")
        #expect(RelayHomeWhenText.text(when: soon, now: self.now, lang: "en", timeZone: self.tz, locale: self.us12) == "in 21 min")
        let past = self.now.addingTimeInterval(-5 * 60 - 30)
        #expect(RelayHomeWhenText.text(when: past, now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24) == "5 мин назад")
        #expect(RelayHomeWhenText.text(when: self.now.addingTimeInterval(20), now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24) == "сейчас")
    }

    @Test func laterTodayTomorrowAndAnotherDay() {
        let later = self.now.addingTimeInterval(90 * 60) // 14:30
        #expect(RelayHomeWhenText.text(when: later, now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24) == "в 14:30")
        let tomorrow = self.now.addingTimeInterval(86400)
        #expect(RelayHomeWhenText.text(when: tomorrow, now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24) == "завтра в 13:00")
        let other = self.now.addingTimeInterval(3 * 86400)
        #expect(RelayHomeWhenText.text(when: other, now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24).hasSuffix("в 13:00"))
        for text in [RelayHomeWhenText.text(when: later, now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24),
                     RelayHomeWhenText.text(when: tomorrow, now: self.now, lang: "ru", timeZone: self.tz, locale: self.ru24)] {
            #expect(!text.hasSuffix(" с"), "no seconds: \(text)")
            #expect(text.count <= 16, "fits the small widget: \(text)")
        }
    }

    @Test func momentsEveryMinuteAroundIt() {
        let when = self.now.addingTimeInterval(10 * 60)
        let moments = RelayHomeWhenText.moments(when: when, now: self.now, timeZone: self.tz)
        #expect(moments.allSatisfy { $0 > self.now })
        #expect(moments.contains(when.addingTimeInterval(3600)))
        #expect(moments.filter { $0 <= when }.count >= 10)
        // Every minute tick is a whole number of minutes from `when` (the text changes exactly there).
        let aligned = moments.filter { abs(when.timeIntervalSince($0).truncatingRemainder(dividingBy: 60)) < 0.001 }
        #expect(aligned.count >= 70, "minute ticks counted from when: \(aligned.count)")
        #expect(moments.contains(when.addingTimeInterval(-60)))
        // Drawn at each tick, the minutes count down by one: no number skipped or repeated.
        var last = Int.max
        for tick in moments.filter({ $0 < when.addingTimeInterval(-60) }).sorted() {
            let text = RelayHomeWhenText.text(when: when, now: tick, lang: "en", timeZone: self.tz, locale: self.us12)
            let n = Int(text.split(separator: " ")[1])!
            #expect(last == Int.max || n == last - 1, "\(text) after \(last)")
            last = n
        }
    }
}
