import Foundation

/// "back …": when a hidden tile returns (SPEC §5, "When a hidden tile returns"; the same on Android, both tested against
/// vectors/returns.json). A verdict's `until` is when it is next re-checked, not a promise: the re-checks are followed
/// to the first instant the tile shows (`backAt`), and the text is left out when the reason already says when.
/// Same day "back at 09:00", 1 to 6 days on "back Tue 09:00", later "back Dec 10"; in Telegram's language
/// (`RelayAppsStrings`: "вернётся в 09:00", "вернётся вт, 09:00", "вернётся 10 дек."), the device's 12/24-hour setting.
public enum RelevanceReturn {
    /// At most this many re-checks are followed, and only this far ahead.
    public static let maxSteps = 12
    public static let maxAheadMs = 30.0 * 86_400_000.0

    private static let caseInsensitive = try! NSRegularExpression(pattern: [
        "\\b\\d{1,2}[:.]\\d{2}\\b",
        "\\b\\d{1,2}\\s?(am|pm|a\\.m\\.|p\\.m\\.)",
        "\\b(today|tonight|tomorrow|monday|tuesday|wednesday|thursday|friday|saturday|sunday|weekday|weekend|midnight|noon)\\b",
        "\\b(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\\.?\\s+\\d{1,2}\\b",
        "\\bin\\s+\\d+\\s*(min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days|week|weeks)\\b",
    ].joined(separator: "|"), options: [.caseInsensitive])
    /// Weekday abbreviations count only capitalized ("arriving Tue", not "sat down").
    private static let abbreviations = try! NSRegularExpression(pattern: "\\b(Mon|Tue|Tues|Wed|Thu|Thur|Thurs|Fri|Sat|Sun)\\b")

    /// The reason already names a time: the text is left out.
    public static func reasonCarriesTime(_ reason: String?) -> Bool {
        guard let reason, !reason.isEmpty else { return false }
        let range = NSRange(reason.startIndex..., in: reason)
        return self.caseInsensitive.firstMatch(in: reason, range: range) != nil || self.abbreviations.firstMatch(in: reason, range: range) != nil
    }

    /// The first instant from `until` at which the tile shows, following the re-checks: `verdictAt(t)` is the tile's
    /// verdict at t (show, its until). nil: no `until`, it has passed, or the tile does not show within 12 re-checks
    /// and 30 days.
    public static func backAt(until: Double?, now: Double, verdictAt: (Double) -> (show: Bool, until: Double?)) -> Double? {
        guard var t = until, t > now else { return nil }
        for _ in 0 ..< self.maxSteps {
            guard t <= now + self.maxAheadMs else { return nil }
            let v = verdictAt(t)
            if v.show {
                return t
            }
            guard let next = v.until, next > t else { return nil }
            t = next
        }
        return nil
    }

    /// The device's clock setting.
    public static var deviceUses24Hour: Bool {
        return !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "").contains("a")
    }

    /// "back at 09:00" (same local day), "back Tue 09:00" (1 to 6 days on), "back Dec 10" (later); nil when `at` is not
    /// after `now`. Days are local calendar days in `timeZone`.
    public static func text(at: Double, now: Double, timeZone: TimeZone, hour24: Bool, strings: RelayAppsStrings = .current) -> String? {
        guard at > now else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = Date(timeIntervalSince1970: at / 1000)
        let from = calendar.startOfDay(for: Date(timeIntervalSince1970: now / 1000))
        guard let days = calendar.dateComponents([.day], from: from, to: calendar.startOfDay(for: date)).day else {
            return nil
        }
        func format(_ pattern: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: strings.language == .ru ? "ru_RU" : "en_US_POSIX")
            formatter.calendar = calendar
            formatter.timeZone = timeZone
            formatter.dateFormat = pattern
            return formatter.string(from: date)
        }
        let time = format(hour24 ? "HH:mm" : "h:mm a")
        if days <= 0 {
            return strings.backAt(time)
        }
        if days <= 6 {
            return strings.backOn(format("EEE"), time)
        }
        return strings.back(format(strings.language == .ru ? "d MMM" : "MMM d"))
    }

    /// The whole rule: the text, or nil (reason names a time, or no return found).
    public static func label(until: Double?, reason: String?, now: Double, timeZone: TimeZone, hour24: Bool, verdictAt: (Double) -> (show: Bool, until: Double?)) -> String? {
        guard !self.reasonCarriesTime(reason), let at = self.backAt(until: until, now: now, verdictAt: verdictAt) else { return nil }
        return self.text(at: at, now: now, timeZone: timeZone, hour24: hour24)
    }
}

extension RelevanceEngine {
    /// The "back …" text for a hidden target (SPEC §5): each re-check is the whole surface evaluated at that instant
    /// (groups, scenes, the person's snoozes and Show Now then; nothing kept).
    public func returnLabel(_ target: RelevanceTarget, surface: RelevanceSurface, until: Double?, reason: String?, hour24: Bool = RelevanceReturn.deviceUses24Hour) -> String? {
        return RelevanceReturn.label(until: until, reason: reason, now: self.nowMs, timeZone: self.timeZone(), hour24: hour24) { t in
            let v = self.verdictsAt(Date(timeIntervalSince1970: t / 1000), surface: surface)[target] ?? self.person.state.apply(.noSpec, key: target.key, now: t)
            return (v.show, v.until)
        }
    }
}
