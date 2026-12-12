import Foundation

/// Relay's own words around the agent (docs/relay-browser-v2.md, D1), in the conversation's language: the dock, the
/// request card, the cover, the chip and the task list, the sheets, the start page. The bot's own texts (its hand-over
/// message, its task title) are shown as written.
public struct AgentStrings: Hashable, Sendable {
    public let language: AgentLanguage

    public init(_ language: AgentLanguage) {
        self.language = language
    }

    private func t(_ ru: String, _ en: String) -> String {
        return self.language == .ru ? ru : en
    }

    // MARK: Where the page runs

    public var onPhone: String { t("на телефоне", "on your phone") }
    public var inCloud: String { t("в облаке", "in the cloud") }

    // MARK: The dock (Phase 1: the bar and the request card, docked under the page)

    /// The headline while a command runs and no step is known yet.
    public var working: String { t("Работаю на странице", "Working on the page") }
    /// Between commands.
    public var thinking: String { t("Думаю над следующим шагом", "Thinking about the next step") }
    public var takeOver: String { t("Взять управление", "Take over") }
    public var stop: String { t("Стоп", "Stop") }
    public var stopAndForget: String { t("Остановить и забыть разрешение", "Stop and Forget Permission") }
    public var hidePage: String { t("Скрыть страницу; агент продолжит", "Hide the page; the agent goes on") }
    public var yourTurn: String { t("Ваш ход", "Your turn") }
    public var done: String { t("Готово", "Done") }
    public var cant: String { t("Не могу", "I can't") }
    public var youHaveThePage: String { t("Страница у вас", "You have the page") }
    public var resume: String { t("Продолжить", "Resume") }
    public var giveBack: String { t("Вернуть", "Give back") }
    public var collapse: String { t("Свернуть", "Collapse") }
    public var expand: String { t("Развернуть", "Expand") }

    /// «Виталик ждёт, пока вы не продолжите · спрашивал 2 раза».
    public func botWaits(_ bot: String, asked: Int) -> String {
        let base = t("\(bot) ждёт, пока вы не продолжите", "\(bot) waits until you resume")
        guard asked > 0 else {
            return base
        }
        return base + " · " + t("спрашивал \(asked) \(AgentStrings.ruTimes(asked))", "asked \(asked) time\(asked == 1 ? "" : "s")")
    }

    /// «на dns-shop.ru» beside the bot's name.
    public func onSite(_ site: String) -> String {
        return t("на \(site)", "on \(site)")
    }

    /// The long-press line: the bot may run its own code here without asking (a permission, not a status).
    public func codeGrant(_ site: String) -> String {
        return t("Может выполнять свой код на \(site) без вопросов", "Always allowed to run code on \(site)")
    }

    /// The cover's spoken label and hint (VoiceOver).
    public func coverLabel(_ bot: String) -> String {
        return t("\(bot) работает на этой странице", "\(bot) is working on this page")
    }

    public var coverHint: String { t("Коснитесь страницы, чтобы взять управление.", "Touch the page to take over.") }

    // MARK: The chip and the task list

    public var needsYou: String { t("Нужны вы", "Needs you") }
    public func needsYou(_ what: String) -> String { t("Нужны вы: \(what)", "Needs you: \(what)") }
    public var stateWorking: String { t("работает", "working") }
    public var stateWaiting: String { t("ждёт", "waiting") }
    public var stateIdle: String { t("ждёт", "idle") }
    public var stateNeedsYou: String { t("нужны вы", "needs you") }
    public var stateYouHavePage: String { t("страница у вас", "you have the page") }
    public var stateInCloud: String { t("в облаке", "in the cloud") }
    public var workingEllipsis: String { t("Работаю…", "Working…") }
    public var idle: String { t("Ждёт", "Idle") }
    public var watch: String { t("Смотреть", "Watch") }
    public var bringBack: String { t("На телефон", "Bring back to phone") }
    public var stopAll: String { t("Остановить все", "Stop all") }
    public var more: String { t("Ещё", "More") }
    public func moreTasks(_ count: Int) -> String { t("ещё \(count)", "\(count) more") }
    public var doubleTapToWatch: String { t("Дважды коснитесь, чтобы смотреть.", "Double-tap to watch.") }
    public func stopAllOf(_ bot: String) -> String { t("Остановить все задачи \(bot) и забыть", "Stop all of \(bot)'s tasks and forget") }

    // MARK: Permission and code questions

    public func consentTitle(_ bot: String) -> String { t("Разрешить \(bot) пользоваться вашим браузером?", "Let \(bot) use your browser?") }
    public func wantsBrowser(_ bot: String) -> String { t("\(bot) хочет пользоваться вашим браузером", "\(bot) wants to use your browser") }
    public var consentDetail: String {
        t("Он будет открывать страницы, читать их, нажимать и вводить текст в браузере Relay. То, что вы вводите в поля паролей, он не видит. Вы можете взять страницу на себя или остановить его в любой момент.",
          "It will open pages, read them and tap and type on them in Relay's browser. Its page reads leave out what you type into password fields. You can take the page over or stop it at any time.")
    }
    public var consentCardDetail: String {
        t("Он работает в фоне на своей странице, пока она открыта; коснитесь его значка, чтобы смотреть или взять управление. То, что вы вводите в поля паролей, он не видит.",
          "It works in the background in its own page, while it has a page open; tap its chip to watch or take over. Its page reads leave out what you type into password fields.")
    }
    public func wantsToOpen(_ sites: [String]) -> String {
        guard !sites.isEmpty else { return "" }
        let list: String
        if sites.count == 1 {
            list = sites[0]
        } else {
            list = sites.dropLast().joined(separator: ", ") + t(" и ", " and ") + sites.last!
        }
        return t("Он хочет открыть \(list).", "It wants to open \(list).")
    }
    public var consentHint: String { t("Удерживайте «Разрешить», чтобы разрешить этому боту всегда.", "Touch and hold Allow to always allow this bot.") }
    public var allow: String { t("Разрешить", "Allow") }
    public var dontAllow: String { t("Не разрешать", "Don't Allow") }
    public func alwaysAllow(_ bot: String) -> String { t("Всегда разрешать \(bot)", "Always Allow \(bot)") }
    public func evalTitle(_ bot: String) -> String { t("Разрешить \(bot) выполнить код на этой странице?", "Let \(bot) run code on this page?") }
    public var withSiteScripts: String { t(" · с доступом к скриптам сайта", " · with access to the site's own scripts") }
    public var botSays: String { t("Бот говорит: ", "The bot says: ") }
    public func codeLines(_ n: Int) -> String {
        if self.language == .ru {
            let mod10 = n % 10, mod100 = n % 100
            let word = mod10 == 1 && mod100 != 11 ? "СТРОКА" : ((2 ... 4).contains(mod10) && !(12 ... 14).contains(mod100) ? "СТРОКИ" : "СТРОК")
            return "JAVASCRIPT · \(n) \(word)"
        }
        return "JAVASCRIPT · \(n) LINE\(n == 1 ? "" : "S")"
    }
    public var evalWarning: String {
        t("Этот код может прочитать всё на этой странице, включая то, что вы ввели, и действовать от вашего имени на этом сайте.",
          "This code can read everything on this page, including what you typed, and act as you on this site.")
    }
    public var runOnce: String { t("Выполнить один раз", "Run Once") }
    public var allowOnSite: String { t("Разрешить на этом сайте до закрытия браузера", "Allow on This Site Until I Close the Browser") }

    // MARK: Confirming a consequential step (docs/relay-browser-v2.md, 2.4)

    /// «Виталик спрашивает · dns-shop.ru».
    public func asks(_ bot: String, site: String) -> String {
        let who = t("\(bot) спрашивает", "\(bot) asks")
        return site.isEmpty ? who : "\(who) · \(site)"
    }
    public var whatHappens: String { t("Что произойдёт: ", "What happens: ") }
    public var allowOnce: String { t("Разрешить один раз", "Allow Once") }
    public var decline: String { t("Отклонить", "Decline") }

    // MARK: The done panel (2.2)

    public var toChat: String { t("В чат", "To Chat") }
    public var closePage: String { t("Закрыть", "Close") }

    // MARK: Closing an agent's page (docs/relay-browser-v2.md, review 14)

    public func closeAgentPageTitle(_ label: String) -> String { t("\(label) работает на этой странице", "\(label) is working on this page") }
    public var closeAgentPageText: String { t("Свернуть страницу — задача продолжится. Остановить — бот прекратит работу.", "Minimize the page and the task goes on, or stop the bot.") }
    public var minimize: String { t("Свернуть", "Minimize") }
    public var stopTask: String { t("Остановить задачу", "Stop the Task") }
    public var cancel: String { t("Отмена", "Cancel") }

    // MARK: The bottom bar and its ⋯ menu (Phase 2, 2.1; Telegram's own items keep Telegram's strings)

    public var minimizeToChat: String { t("Свернуть в чат", "Minimize to Chat") }
    public var tabs: String { t("Вкладки", "Tabs") }
    public var menu: String { t("Меню", "Menu") }
    public var addressBar: String { t("Адрес", "Address") }
    public var showBar: String { t("Показать панель", "Show the toolbar") }
    public var clearBrowsingHistory: String { t("Очистить историю", "Clear Browsing History") }
    public var browsingHistoryCleared: String { t("История очищена. Боты больше не видят страницы, которые вы открывали.", "Browsing history cleared. Bots no longer see the pages you visited.") }
    public var noOtherTabs: String { t("Других вкладок пока нет", "No other tabs yet") }
    public var noOtherTabsText: String { t("Здесь появятся страницы, которые открывают боты.", "Pages that bots open will appear here.") }
    public var ok: String { t("ОК", "OK") }

    // MARK: The start page

    public var happeningNow: String { t("Сейчас идёт", "Happening now") }
    public var favorites: String { t("Избранное", "Favorites") }
    public var recent: String { t("Недавние", "Recent") }
    public var searchOrAddress: String { t("Поиск или адрес", "Search or address") }
    public var open: String { t("Открыть", "Open") }
    public var backgroundTab: String { t("Фоновая вкладка", "Background tab") }
    public var playing: String { t("Играет", "Playing") }
    public var paused: String { t("На паузе", "Paused") }
    public var addToFavorites: String { t("В избранное", "Add to Favorites") }
    public var removeFromFavorites: String { t("Убрать из избранного", "Remove from Favorites") }
    public var startEmpty: String { t("Откройте сайт или попросите бота в чате что-нибудь сделать в браузере.", "Open a site, or ask a bot in a chat to do something in the browser.") }

    // MARK: The tab overview (Phase 3, 3.1)

    public var overviewAgentTasks: String { t("Задачи агента", "Agent tasks") }
    public var overviewBackground: String { t("Фоновые", "Background") }
    public var overviewYours: String { t("Ваши", "Yours") }
    /// The footer's short word for background tabs: «Виталик · 2 · фон · 2».
    public var overviewBackgroundShort: String { t("фон", "bg") }
    public var newTab: String { t("Новая вкладка", "New Tab") }
    public var closeTab: String { t("Закрыть вкладку", "Close Tab") }
    public var noTabs: String { t("Вкладок нет", "No tabs") }
    public var opening: String { t("открывается", "opening") }
    public var stopAllAgentTasksTitle: String { t("Остановить все задачи агента?", "Stop all agent tasks?") }
    public var stopAllAgentTasksText: String { t("Боты закроют свои страницы и спросят разрешения снова.", "The bots close their pages and ask for permission again.") }

    /// «Виталик · ждёт», «Виталик · работает».
    public func botState(_ bot: String, _ state: String) -> String {
        return bot.isEmpty ? state : "\(bot) · \(state)"
    }

    /// How long a background tab has been open: «30 мин», «2 ч» (at least a minute).
    public func ageShort(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(seconds / 60.0))
        if minutes < 60 {
            return t("\(minutes) мин", "\(minutes) min")
        }
        return t("\(minutes / 60) ч", "\(minutes / 60) h")
    }

    // MARK: The island (Phase 3, 3.2) and its long-press menu

    public var allTabs: String { t("Все вкладки", "All Tabs") }
    public var showPage: String { t("Показать страницу", "Show Page") }
    public var play: String { t("Играть", "Play") }
    public var pause: String { t("Пауза", "Pause") }
    public var stopBackgroundTab: String { t("Остановить фоновую вкладку", "Stop Background Tab") }
    public var stopAllBackgroundTabs: String { t("Остановить все фоновые", "Stop All Background Tabs") }
    /// The island's VoiceOver hint.
    public var islandHint: String { t("Коснитесь, чтобы открыть. Удерживайте для меню.", "Tap to open. Touch and hold for the menu.") }
    /// «2 фоновые вкладки» for VoiceOver.
    public func backgroundTabsCount(_ n: Int) -> String {
        return t("\(n) \(AgentStrings.ruTabs(n))", "\(n) background tab\(n == 1 ? "" : "s")")
    }

    /// «1 раз», «2 раза», «5 раз».
    static func ruTimes(_ n: Int) -> String {
        let mod10 = n % 10
        let mod100 = n % 100
        if (2 ... 4).contains(mod10) && !(12 ... 14).contains(mod100) {
            return "раза"
        }
        return "раз"
    }

    /// «1 фоновая вкладка», «2 фоновые вкладки», «5 фоновых вкладок».
    static func ruTabs(_ n: Int) -> String {
        let mod10 = n % 10
        let mod100 = n % 100
        if mod10 == 1 && mod100 != 11 {
            return "фоновая вкладка"
        }
        if (2 ... 4).contains(mod10) && !(12 ... 14).contains(mod100) {
            return "фоновые вкладки"
        }
        return "фоновых вкладок"
    }
}
