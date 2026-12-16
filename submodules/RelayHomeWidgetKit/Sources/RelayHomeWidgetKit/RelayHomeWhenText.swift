import Foundation

/// A note's «when» the way Telegram words a time (rc-2 QA HOME-009: the widget counted down in seconds, «01:01 · 21 мин
/// 5 с», and was cut off on the small widget): «через 21 мин» / «21 мин назад» within the hour, «в 14:30» today,
/// «завтра в 14:30», «15 дек. в 14:30». Minutes only, so the widget's timeline moves it once a minute
/// (`RelayHomeWhenText.moments`); the time follows the phone's 12/24-hour setting.
public enum RelayHomeWhenText {
    public static func text(when: Date, now: Date, lang: String, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let ru = lang.lowercased().hasPrefix("ru")
        let delta = when.timeIntervalSince(now)
        if abs(delta) < 60 {
            return ru ? "сейчас" : "now"
        }
        // Whole minutes with half a second of slack: a timeline entry drawn exactly at `when − k·60` reads k, never k−1
        // from floating point (review fix).
        if delta > 0 && delta < 3600 {
            let minutes = Int((delta + 0.5) / 60.0)
            return ru ? "через \(minutes) мин" : "in \(minutes) min"
        }
        if delta < 0 && delta > -3600 {
            let minutes = Int((-delta + 0.5) / 60.0)
            return ru ? "\(minutes) мин назад" : "\(minutes) min ago"
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let time = self.time(when, lang: lang, timeZone: timeZone, locale: locale)
        if calendar.isDate(when, inSameDayAs: now) {
            return ru ? "в \(time)" : "at \(time)"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(when, inSameDayAs: tomorrow) {
            return ru ? "завтра в \(time)" : "tomorrow at \(time)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(when, inSameDayAs: yesterday) {
            return ru ? "вчера в \(time)" : "yesterday at \(time)"
        }
        let day = DateFormatter()
        day.locale = Locale(identifier: ru ? "ru_RU" : "en_US")
        day.timeZone = timeZone
        day.setLocalizedDateFormatFromTemplate("dMMM")
        return ru ? "\(day.string(from: when)) в \(time)" : "\(day.string(from: when)) at \(time)"
    }

    /// When the text changes by itself: every minute in the hour before and after `when`, the hour's ends, and the
    /// midnights that turn «завтра» into «в …» (timeline entries).
    public static func moments(when: Date, now: Date, timeZone: TimeZone = .current) -> [Date] {
        var out: [Date] = []
        // Ticks at whole minutes from `when` (when − k·60 s), where the text's minute count changes, so it never lags.
        for k in -60 ... 60 {
            // Each tick from `when` directly (no running sum of 60 s steps).
            let tick = when.addingTimeInterval(Double(k * 60))
            if tick > now {
                out.append(tick)
            }
        }
        // «сейчас» ends a minute after `when` on either side.
        out.append(when.addingTimeInterval(-60))
        out.append(when.addingTimeInterval(60))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        if let midnight = calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime) {
            out.append(midnight)
        }
        return out.filter { $0 > now }
    }

    static func time(_ date: Date, lang: String, timeZone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: lang.lowercased().hasPrefix("ru") ? "ru_RU" : "en_US")
        formatter.timeZone = timeZone
        let system24 = !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "").contains("a")
        formatter.setLocalizedDateFormatFromTemplate(system24 ? "Hm" : "hma")
        return formatter.string(from: date)
    }
}
