import Foundation

/// Relay's own words in the Hub, the Apps tab, the drawer and the app screen, in the language Telegram's interface uses
/// (Russian or English), as the agent browser's `AgentStrings` do. Bots' own texts (titles, values, app names) are shown
/// as written. Relay's adapter sets `language` from Telegram's strings; until then the device's first language decides.
public struct RelayAppsStrings: Hashable, Sendable {
    public enum Language: String, Sendable {
        case ru
        case en
    }

    public let language: Language

    public init(_ language: Language) {
        self.language = language
    }

    /// The interface's language (Relay: Telegram's; set on launch and when the person changes it).
    public static var language: Language = RelayAppsStrings.device(Locale.preferredLanguages)

    public static var current: RelayAppsStrings {
        return RelayAppsStrings(self.language)
    }

    /// ru for a Russian language code ("ru", "ru-RU", "ru_RU"), else en.
    public static func language(code: String?) -> Language {
        guard let code = code?.lowercased(), !code.isEmpty else {
            return .en
        }
        return code == "ru" || code.hasPrefix("ru-") || code.hasPrefix("ru_") ? .ru : .en
    }

    static func device(_ preferred: [String]) -> Language {
        return self.language(code: preferred.first)
    }

    private func t(_ ru: String, _ en: String) -> String {
        return self.language == .ru ? ru : en
    }

    /// Russian plural: 1 карточка, 2 карточки, 5 карточек.
    static func ruPlural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let n100 = abs(n) % 100
        let n10 = abs(n) % 10
        if n100 >= 11 && n100 <= 14 {
            return many
        }
        if n10 == 1 {
            return one
        }
        if n10 >= 2 && n10 <= 4 {
            return few
        }
        return many
    }

    // MARK: Common

    public var cancel: String { t("Отмена", "Cancel") }
    public var actions: String { t("Действия", "Actions") }
    public var open: String { t("Открыть", "Open") }
    public var remove: String { t("Удалить", "Remove") }
    public var on: String { t("Вкл.", "On") }
    public var off: String { t("Выкл.", "Off") }

    // MARK: The Hub's card menu (band, panel)

    public var alwaysShow: String { t("Всегда показывать", "Always Show") }
    public var stopAlwaysShowing: String { t("Не закреплять", "Stop Always Showing") }
    public var moveToTop: String { t("Наверх", "Move to Top") }
    public func openChat(with bot: String) -> String { t("Открыть чат с \(bot)", "Open Chat with \(bot)") }
    public var hideForNow: String { t("Скрыть на время", "Hide for Now") }
    public var oneHour: String { t("На 1 час", "1 Hour") }
    public var untilTomorrow: String { t("До завтра", "Until Tomorrow") }
    public var aWeek: String { t("На неделю", "A Week") }
    public var showLess: String { t("Показывать реже", "Show Less Like This") }
    public func mute(_ bot: String) -> String { t("Заглушить \(bot)", "Mute \(bot)") }
    public func unmute(_ bot: String) -> String { t("Включить \(bot)", "Unmute \(bot)") }
    public var unmute: String { t("Включить", "Unmute") }
    public var unmuteAll: String { t("Включить всех", "Unmute All") }
    public var smartHub: String { t("Умный Hub", "Smart Hub") }
    public var size: String { t("Размер", "Size") }
    public var small: String { t("Маленький", "Small") }
    public var wide: String { t("Широкий", "Wide") }
    /// The menu's header line: whose card it is.
    public func from(_ bot: String) -> String { t("от \(bot)", "from \(bot)") }
    /// Why a rule shows it.
    public func shown(_ reason: String) -> String { t("Показано: \(reason)", "Shown: \(reason)") }

    // MARK: The Hub's footer and sheets

    public func showMore(_ n: Int) -> String { t("Показать ещё \(n)", "Show \(n) More") }
    public func more(_ n: Int) -> String { t("ещё \(n)", "\(n) more") }
    public func hiddenForNowCount(_ n: Int) -> String {
        t("\(n) \(RelayAppsStrings.ruPlural(n, "скрыта", "скрыты", "скрыто")) на время", "\(n) hidden for now")
    }
    public func botsMuted(_ n: Int) -> String {
        t("\(n) \(RelayAppsStrings.ruPlural(n, "бот заглушён", "бота заглушены", "ботов заглушены"))", "\(n) bot\(n == 1 ? "" : "s") muted")
    }
    public var hiddenForNow: String { t("Скрытые на время…", "Hidden for Now…") }
    public var hiddenForNowTitle: String { t("Скрытые на время", "Hidden for Now") }
    public var endSnooze: String { t("Вернуть сейчас", "End Snooze") }
    public var showNow: String { t("Показать сейчас", "Show Now") }
    public var closeHub: String { t("Закрыть Hub", "Close Hub") }
    public var alwaysShown: String { t("Закреплено", "Always shown") }

    // MARK: Live cards (docs/relay-hub-live.md §6)

    public func checked(_ time: String) -> String { t("проверено \(time)", "checked \(time)") }
    public var signIn: String { t("войдите", "sign in") }
    public var code: String { t("код", "code") }
    public var check: String { t("проверка", "check") }
    public var needsYou: String { t("нужны вы", "needs you") }

    // MARK: The Apps tab and the drawer

    public var apps: String { t("Приложения", "Apps") }
    public var browser: String { t("Браузер", "Browser") }
    /// The manager's badge keys ("New", "Updated") as a tile shows them: the badge (caps) and VoiceOver's value.
    public func badge(_ key: String) -> String {
        switch key {
        case "New":
            return t("Новое", "New")
        case "Updated":
            return t("Обновлено", "Updated")
        default:
            return key
        }
    }
    /// A drawer widget for VoiceOver: "Temperature, Weather widget" / "Temperature, виджет Weather".
    public func widgetLabel(_ name: String, app: String) -> String {
        return app.isEmpty ? name : t("\(name), виджет \(app)", "\(name), \(app) widget")
    }
    public var fullHeight: String { t("на весь экран", "full height") }
    public var halfHeight: String { t("на пол-экрана", "half height") }
    public var widgetsHidden: String { t("виджеты скрыты", "widgets hidden") }
    public var showsWidgetsAgainHint: String { t("Снова показывает виджеты приложения", "Shows the app's widgets again") }
    public var close: String { t("Закрыть", "Close") }
    public func pullUpHint(apps: Int, widgets: Int) -> String {
        t("Потяните вверх: \(apps) \(RelayAppsStrings.ruPlural(apps, "приложение", "приложения", "приложений")) и \(widgets) \(RelayAppsStrings.ruPlural(widgets, "виджет", "виджета", "виджетов"))",
          "Pull up for all \(apps) apps and \(widgets) widgets")
    }
    public func searchApps(_ n: Int) -> String {
        t("Поиск среди \(n) \(RelayAppsStrings.ruPlural(n, "приложения", "приложений", "приложений"))", "Search \(n) apps")
    }
    public var noAppsYet: String { t("Приложений пока нет.\nБоты создают их для вас в чатах с ними.", "No apps yet.\nBots make apps for you in your chats with them.") }
    public func nothingMatches(_ query: String) -> String { t("Ничего не найдено по «\(query)»", "Nothing matches “\(query)”") }
    public func appsCount(_ n: Int) -> String { t("Приложения · \(n)", "Apps · \(n)") }
    public func widgetsCount(_ n: Int) -> String { t("Виджеты · \(n)", "Widgets · \(n)") }
    public var suggested: String { t("Предложенные", "Suggested") }
    public func allApps(_ n: Int) -> String { t("Все приложения · \(n)", "All apps · \(n)") }
    public func moreApps(_ n: Int) -> String { t("Ещё приложения · \(n)", "More apps · \(n)") }
    public var moreWidgets: String { t("Ещё виджеты", "More widgets") }
    public var changeHeightHint: String { t("Смахните вверх или вниз, чтобы изменить высоту", "Swipe up or down to change the height") }

    // MARK: The Apps tab's menus and the app screen's

    public func ask(_ bot: String) -> String { t("Спросить \(bot)", "Ask \(bot)") }
    public var resetData: String { t("Сбросить данные", "Reset Data") }
    public func resetTitle(_ app: String) -> String { t("Сбросить «\(app)»?", "Reset \(app)?") }
    public var resetMessage: String { t("Удалит то, что приложение сохранило на этом устройстве (его локальное хранилище и базы данных). Само приложение останется.", "Clears what the app saved on this device (its local storage and databases). The app itself stays.") }
    public var delete: String { t("Удалить", "Delete") }
    public var deleteApp: String { t("Удалить приложение", "Delete App") }
    public func deleteTitle(_ app: String) -> String { t("Удалить «\(app)»?", "Delete \(app)?") }
    public var deleteMessage: String { t("Удалит приложение, его виджеты и версии для вас на всех устройствах, а также то, что оно сохранило здесь.", "Deletes the app, its widgets and its versions for you, on every device, and what it saved here.") }
    public var deleteAppMessage: String { t("Удалит приложение и его версии для вас на всех устройствах, а также то, что оно сохранило здесь.", "Deletes the app and its versions for you, on every device, and what it saved here.") }
    public var reload: String { t("Обновить", "Reload") }
    public var showWidget: String { t("Показать виджет", "Show Widget") }
    public var hideIcon: String { t("Скрыть значок", "Hide Icon") }
    public var showIcon: String { t("Показать значок", "Show Icon") }
    public var tapOpens: String { t("По нажатию", "Tap Opens") }
    public var card: String { t("Карточка", "Card") }
    public var fullScreen: String { t("На весь экран", "Full Screen") }
    public func openApp(_ app: String) -> String { t("Открыть «\(app)»", "Open \(app)") }
    public var renderWithWeb: String { t("Отрисовать как веб", "Render with Web") }
    public var renderWithTelegram: String { t("Отрисовать как Telegram", "Render with Telegram") }
    public var removeWidget: String { t("Убрать виджет", "Remove Widget") }
    public var automaticPurchases: String { t("Автоматические покупки", "Automatic Purchases") }
    public var tasksPayWithoutAsking: String { t("Задачи платят без вопросов", "Tasks pay without asking") }
    public var tasksStopBeforePaying: String { t("Задачи останавливаются перед оплатой", "Tasks stop before paying") }
    public func by(_ bot: String) -> String { t("от \(bot)", "by \(bot)") }
    public var medium: String { t("Средний", "Medium") }
    public var large: String { t("Большой", "Large") }

    // MARK: Ages ("4m", "updated 8d ago")

    /// The short age: "now" / "сейчас", "4m" / "4 мин", "3h" / "3 ч", "8d" / "8 дн.".
    public func age(sinceMs: Int64, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince1970 - Double(sinceMs) / 1000.0)
        if seconds < 45 {
            return t("сейчас", "now")
        } else if seconds < 3600 {
            let n = max(1, Int((seconds / 60.0).rounded()))
            return t("\(n) мин", "\(n)m")
        } else if seconds < 86400 {
            let n = Int(seconds / 3600.0)
            return t("\(n) ч", "\(n)h")
        } else {
            let n = Int(seconds / 86400.0)
            return t("\(n) дн.", "\(n)d")
        }
    }

    private static func isNow(_ sinceMs: Int64, _ now: Date) -> Bool {
        return now.timeIntervalSince1970 - Double(sinceMs) / 1000.0 < 45
    }

    /// A tile's status line: "updated 8d" / "обновлено 8 дн.".
    public func updatedShort(sinceMs: Int64, now: Date = Date()) -> String {
        return t("обновлено \(self.age(sinceMs: sinceMs, now: now))", "updated \(self.age(sinceMs: sinceMs, now: now))")
    }

    /// "● data 8d" / "● данные 8 дн.".
    public func dataAge(sinceMs: Int64, now: Date = Date()) -> String {
        return t("● данные \(self.age(sinceMs: sinceMs, now: now))", "● data \(self.age(sinceMs: sinceMs, now: now))")
    }

    public var noVersionYet: String { t("версии пока нет", "no version yet") }

    /// "updated 8d ago" / "обновлено 8 дн. назад"; "updated just now" / "обновлено только что".
    public func updatedAgo(sinceMs: Int64, now: Date = Date()) -> String {
        if RelayAppsStrings.isNow(sinceMs, now) {
            return t("обновлено только что", "updated just now")
        }
        return t("обновлено \(self.age(sinceMs: sinceMs, now: now)) назад", "updated \(self.age(sinceMs: sinceMs, now: now)) ago")
    }

    /// "8d ago" / "8 дн. назад"; "just now" / "только что".
    public func ago(sinceMs: Int64, now: Date = Date()) -> String {
        if RelayAppsStrings.isNow(sinceMs, now) {
            return t("только что", "just now")
        }
        return t("\(self.age(sinceMs: sinceMs, now: now)) назад", "\(self.age(sinceMs: sinceMs, now: now)) ago")
    }

    /// "· data 8d" in the app screen's menu title.
    public func dataShort(sinceMs: Int64) -> String { t("данные \(self.age(sinceMs: sinceMs))", "data \(self.age(sinceMs: sinceMs))") }

    // MARK: The launcher

    public var hub: String { "Hub" }
    public var allApps: String { t("Все приложения", "All Apps") }
}
