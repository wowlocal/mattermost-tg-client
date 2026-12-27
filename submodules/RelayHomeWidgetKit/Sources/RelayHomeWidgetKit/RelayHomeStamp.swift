import Foundation

/// The widget's footer (docs/relay-home-widgets.md, D5): the data's own time in Telegram's widget wording
/// («Обновлено в 14:05» today, «Обновлено 12.12.26» before), and whether it is stale. Pure.
public struct RelayHomeStamp: Equatable {
    public var text: String
    public var stale: Bool

    /// Pictures older than this are stale whatever their source.
    public static let pictureStaleAfter: TimeInterval = 2 * 3600

    /// `dataTime`: ms since 1970 (0: never: no stamp). `staleAfter`: seconds (nil: never stale).
    public static func make(dataTime: Int64, staleAfter: Int?, now: Date, lang: String, timeZone: TimeZone = .current, locale: Locale = .current) -> RelayHomeStamp? {
        guard dataTime > 0 else {
            return nil
        }
        let date = Date(timeIntervalSince1970: Double(dataTime) / 1000.0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let strings = RelayHomeStrings(lang: lang)
        let text: String
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.locale = locale
        // Telegram's relative day (rc-2 QA: «Обновлено 15.12.2026» read as a form's date): «Обновлено в 14:30» today,
        // «Обновлено вчера в 14:30», «Обновлено 15 дек.» this year, «Обновлено 15 дек. 2025» before it. The words in the
        // widget's language, the time in the phone's 12/24-hour style.
        let ru = lang.lowercased().hasPrefix("ru")
        formatter.locale = Locale(identifier: ru ? "ru_RU" : "en_US")
        let system24 = !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "").contains("a")
        formatter.setLocalizedDateFormatFromTemplate(system24 ? "Hm" : "hma")
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) {
            text = strings.updatedTodayAt(time)
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            text = strings.updatedAt(ru ? "вчера в \(time)" : "yesterday at \(time)")
        } else {
            formatter.setLocalizedDateFormatFromTemplate(calendar.component(.year, from: date) == calendar.component(.year, from: now) ? "dMMM" : "dMMMy")
            text = strings.updatedAt(formatter.string(from: date))
        }
        var stale = false
        if let staleAfter, staleAfter > 0 {
            stale = now.timeIntervalSince(date) > Double(staleAfter)
        }
        return RelayHomeStamp(text: text, stale: stale)
    }

    /// The stamp of a catalog item: a live card is stale after its `stale_after` (the app writes 2 × every when the bot
    /// gave none), a picture after 2 h.
    public static func make(item: RelayHomeItem, pictureTime: Int64? = nil, now: Date, lang: String, timeZone: TimeZone = .current, locale: Locale = .current) -> RelayHomeStamp? {
        if item.kind == .app || item.template == "snapshot" {
            return self.make(dataTime: pictureTime ?? 0, staleAfter: Int(self.pictureStaleAfter), now: now, lang: lang, timeZone: timeZone, locale: locale)
        }
        return self.make(dataTime: item.dataTime, staleAfter: item.staleAfter, now: now, lang: lang, timeZone: timeZone, locale: locale)
    }

    /// When the stamp's text or staleness next changes on its own (midnight, the stale moment): a timeline entry.
    public static func nextChange(dataTime: Int64, staleAfter: Int?, now: Date, timeZone: TimeZone = .current) -> Date? {
        guard dataTime > 0 else {
            return nil
        }
        let date = Date(timeIntervalSince1970: Double(dataTime) / 1000.0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var candidates: [Date] = []
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        if calendar.isDate(date, inSameDayAs: now) || yesterday.map({ calendar.isDate(date, inSameDayAs: $0) }) == true, let midnight = calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime) {
            candidates.append(midnight)
        }
        if let staleAfter, staleAfter > 0 {
            let staleAt = date.addingTimeInterval(Double(staleAfter))
            if staleAt > now {
                candidates.append(staleAt)
            }
        }
        return candidates.min()
    }
}

/// The extension's own words (everything else comes from the bots, already in the person's language). Russian or
/// English by Relay's interface language (the catalog's `lang`); the wording follows Telegram's widget strings.
public struct RelayHomeStrings {
    public let russian: Bool

    public init(lang: String) {
        self.russian = lang.lowercased().hasPrefix("ru")
    }

    public func updatedTodayAt(_ time: String) -> String {
        return self.russian ? "Обновлено в \(time)" : "Updated at \(time)"
    }

    public func updatedAt(_ date: String) -> String {
        return self.russian ? "Обновлено \(date)" : "Updated \(date)"
    }

    public var askBot: String {
        return self.russian ? "Попросите бота сделать виджет" : "Ask a bot to make a widget"
    }

    public var longPressToEdit: String {
        return self.russian ? "Удерживайте, чтобы изменить" : "Long-press to edit"
    }

    public var choose: String {
        return self.russian ? "Удерживайте виджет и выберите «Изменить виджет»" : "Touch and hold, then choose Edit Widget"
    }

    /// The Lock Screen's: its widgets are edited by a tap while the Lock Screen is customized, and its rectangle
    /// has two short lines (rc-2 QA: «Удерживайте виджет и выберите «Измени…» was cut and wrong there).
    public var chooseLock: String {
        return self.russian ? "Нажмите на виджет в настройке" : "Tap it while customizing"
    }

    public var removed: String {
        return self.russian ? "Виджет удалён" : "Widget removed"
    }

    public var signedOut: String {
        return self.russian ? "Нет доступа · Войдите в Relay" : "No access · Sign in to Relay"
    }

    public var openRelay: String {
        return self.russian ? "Откройте Relay" : "Open Relay"
    }

    public var locked: String {
        return self.russian ? "Разблокируйте Relay, чтобы увидеть виджет" : "Unlock Relay to see this widget"
    }

    public var noPicture: String {
        return self.russian ? "Откройте Relay, чтобы нарисовать виджет" : "Open Relay to draw this widget"
    }
}
