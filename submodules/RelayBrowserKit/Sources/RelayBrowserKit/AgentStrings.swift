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
    /// The same on an iPad (pipeline BROW-047: an iPad's task said «on your phone»).
    public var onIPad: String { t("на iPad", "on iPad") }
    /// Where a task on this device runs: the phone's or the iPad's word.
    public func onThisDevice(isPad: Bool) -> String {
        return isPad ? self.onIPad : self.onPhone
    }
    public var inCloud: String { t("в облаке", "in the cloud") }

    // MARK: Cloud-first (docs/relay-cloud-first.md)

    /// The toast when a page goes back to the cloud after the person's part: «Виталик продолжает в облаке».
    public func continuesInCloud(_ bot: String) -> String { t("\(bot) продолжает в облаке", "\(bot) continues in the cloud") }
    /// The toast when the agent took the page back (take_back).
    public func takenToCloud(_ bot: String) -> String { t("\(bot) забрал страницу в облако", "\(bot) took the page back to the cloud") }
    /// The cloud task's menu: keep this site's agent pages on the phone from now on.
    public func keepOnPhone(_ site: String) -> String {
        return site.isEmpty ? t("Оставлять на телефоне", "Keep on Phone") : t("Оставлять \(site) на телефоне", "Keep \(site) on Phone")
    }
    /// A task row's second line when its page runs on the phone although the cloud browser is on.
    public func cloudFallback(_ code: String) -> String {
        switch code {
        case "login_required":
            return t("в облаке нужен вход · на телефоне", "sign-in needed in the cloud · on your phone")
        case "snapshot_size":
            return t("слишком много данных · на телефоне", "page too large · on your phone")
        case "snapshot_rate":
            return t("пауза синхронизации · на телефоне", "sync paused · on your phone")
        case "refused":
            return t("сайт не работает в облаке · на телефоне", "the site won't run in the cloud · on your phone")
        case "kept_on_phone":
            return t("оставлено на телефоне", "kept on your phone")
        case "site_on_phone":
            return t("сайт открыт на телефоне", "the site is open on your phone")
        case "cloud_full":
            return t("облако занято · на телефоне", "the cloud is full · on your phone")
        default:
            return t("облако недоступно · на телефоне", "the cloud is unreachable · on your phone")
        }
    }

    // MARK: The dock (Phase 1: the bar and the request card, docked under the page)

    /// The headline while a command runs and no step is known yet.
    public var working: String { t("Работаю на странице", "Working on the page") }
    /// Between commands.
    public var thinking: String { t("Думаю над следующим шагом", "Thinking about the next step") }
    public var takeOver: String { t("Взять управление", "Take Over") }
    public var stop: String { t("Стоп", "Stop") }
    public var stopAndForget: String { t("Остановить и забыть разрешение", "Stop and Forget Permission") }
    public var hidePage: String { t("Скрыть страницу; агент продолжит", "Hide the page; the agent goes on") }
    public var yourTurn: String { t("Ваш ход", "Your turn") }
    public var done: String { t("Готово", "Done") }
    public var continueCloud: String { t("Продолжить в облаке", "Continue in cloud") }
    public var returnCloudPending: String { t("Передаём управление…", "Transferring control…") }
    public var transferCloud: String { t("Передача в облако", "Moving to cloud") }
    public var preparingCloud: String { t("Подготовка вкладки…", "Preparing tab…") }
    public var verifyingCloud: String { t("Проверка сессии…", "Verifying session…") }
    public func uploadingCloud(_ percent: Int) -> String {
        t("Выгрузка · \(percent)%", "Uploading · \(percent)%")
    }
    public var returnCloudFailed: String { t("Агент ждёт", "Agent paused") }
    public var retryCloud: String { t("Повторить", "Retry") }
    public var allowHere: String { t("Разрешить здесь", "Allow here") }
    public var localUnconfirmed: String {
        t("Не удалось подтвердить это устройство. Вкладка у вас. Ещё раз нажмите «Разрешить здесь».",
          "Couldn’t confirm this device. You still have the tab. Tap Allow here again.")
    }
    public var returnCloudSize: String {
        t("Не удалось передать все данные сайта. Вкладка осталась здесь. Агент ждёт вашего разрешения.",
          "Couldn’t transfer all site data. You still have the tab. The agent is waiting for your permission.")
    }
    public var returnCloudRate: String {
        t("Превышен лимит передачи. Вкладка осталась здесь. Повторите через минуту.",
          "Transfer limit reached. The tab stayed here. Retry in a minute.")
    }
    public var returnCloudChanged: String {
        t("Данные страницы изменились во время переноса. Вкладка осталась у вас. Повторите, когда она обновится.",
          "Page data changed during transfer. The tab stayed here. Retry when the page settles.")
    }
    public var returnCloudConnection: String {
        t("Нет связи с облаком. Вкладка осталась у вас. Проверьте соединение и повторите.",
          "Cloud connection lost. The tab stayed here. Check your connection and retry.")
    }
    public var returnCloudIncomplete: String {
        t("Не удалось скопировать все данные сайта. Вкладка осталась у вас.",
          "Some site data could not be copied. The tab stayed here.")
    }
    public var returnCloudBusy: String {
        t("Не дождались подтверждения переноса. Вкладка осталась у вас. Попробуйте ещё раз.",
          "Transfer confirmation took too long. The tab stayed here. Please retry.")
    }
    public func returnCloudWhy(_ auth: Bool) -> String {
        if auth {
            return t("Не удалось подтвердить вход в облаке. Повторите перенос или разрешите агенту работать на этом устройстве.",
                     "Couldn’t verify sign-in in the cloud. Retry or allow the agent to use this device.")
        }
        return t("Не удалось вернуть вкладку в облако. Повторите перенос или разрешите агенту работать на этом устройстве.",
                 "Couldn’t return the tab to the cloud. Retry or allow the agent to use this device.")
    }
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

    /// The same before the server said which sites (QA B33: the dock's menu said it in English in a Russian task).
    public var codeGrantAllowedSites: String {
        return t("Может выполнять свой код на разрешённых сайтах без вопросов", "Always allowed to run code on allowed sites")
    }

    /// A one-site grant («Разрешить на этом сайте»).
    public func siteCodeGrant(_ site: String) -> String {
        return t("Может выполнять свой код на \(site) без вопросов", "Can run its own code on \(site) without asking")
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
    /// The status bar strip while an agent works (docs/relay-agent-status-strip.md): «Агент работает · DNS · корзина».
    public var agentWorking: String { t("Агент работает", "Agent working") }
    /// VoiceOver's hint on the strip.
    public var stripHint: String { t("Открывает задачу агента", "Opens the agent's task") }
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

    // The permission question is Telegram's alert (docs/relay-consent-alert.md, BROW-050): Telegram's title form
    // («Разрешить отправку сообщений?»), the bot in bold, what it wants and where, the password promise, the strip.
    public var consentAlertTitle: String { t("Разрешить доступ к\u{00A0}браузеру?", "Allow Browser Access?") }
    /// The alert's text, Telegram's markdown (`**bot**`). `sites`: the sites the waiting commands open (none: what it
    /// does); `isPad`: this iPad, else this iPhone; `cloud`: the cloud browser may continue the task.
    public func consentAlertText(bot: String, sites: [String], isPad: Bool, cloud: Bool) -> String {
        let name = "**" + AgentStrings.markdownSafe(bot) + "**"
        let device = isPad ? "iPad" : "iPhone"
        var text: String
        if sites.isEmpty {
            text = t("\(name) хочет пользоваться браузером Relay на этом \(device): открывать и читать страницы, нажимать и вводить текст.",
                     "\(name) wants to use Relay's browser on this \(device): open and read pages, tap and type.")
        } else {
            let where_ = self.list(sites.map(AgentStrings.markdownSafe))
            text = t("\(name) хочет открыть \(where_) в браузере Relay на этом \(device): читать страницы, нажимать и вводить текст.",
                     "\(name) wants to open \(where_) in Relay's browser on this \(device): read pages, tap and type.")
        }
        // The agent's state is the strip at the top (Telegram's call bar); the card said «коснитесь островка» after the
        // island went (rc-1 QA BROW-060).
        text += " " + t("То, что вы вводите в поля паролей, он не видит. Коснитесь полоски вверху экрана, чтобы смотреть или взять управление.",
                        "It doesn't see what you type in password fields. Tap the bar at the top of the screen to watch or take over.")
        if cloud {
            text += " " + t("Если вы выйдете из Relay, он сможет продолжить в облачном браузере.", "If you leave Relay, it can go on in the cloud browser.")
        }
        return text
    }
    /// A name or site inside the alert's markdown: Telegram's parser starts bold at `**` and a link at `[`.
    static func markdownSafe(_ text: String) -> String {
        return String(text.filter { $0 != "*" && $0 != "[" && $0 != "]" })
    }
    public var allow: String { t("Разрешить", "Allow") }
    public var alwaysAllow: String { t("Разрешить всегда", "Always Allow") }
    public var dontAllow: String { t("Не разрешать", "Don't Allow") }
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
    /// The iPad top bar's › (pipeline BROW-046); Telegram's «Forward» is a message's («Переслать»).
    public var goForward: String { t("Вперёд", "Forward") }
    public var addressBar: String { t("Адрес", "Address") }
    public var showBar: String { t("Показать панель", "Show the toolbar") }
    /// The rest of the ⋯ menu in the same language as Relay's items (QA B16: «Свернуть в чат» sat over "Close",
    /// "Search", "Reload"… in English). Telegram's Russian words where Telegram has them.
    public var menuClose: String { t("Закрыть", "Close") }
    public var findOnPage: String { t("Найти на странице", "Find on Page") }
    public var showInstantView: String { t("Быстрый просмотр", "Show Instant View") }
    public var reload: String { t("Обновить", "Reload") }
    public var share: String { t("Поделиться", "Share") }
    public func openIn(_ browser: String) -> String { t("Открыть в \(browser)", "Open in \(browser)") }
    public var saveToFiles: String { t("Сохранить в Файлы", "Save to Files") }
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
    /// A chat link's menu on the start page (pipeline BROW-052), as Telegram's link menus say it.
    public var copyLink: String { t("Копировать ссылку", "Copy Link") }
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
    public var overviewBackgroundShort: String { t("фон", "background") }
    public var newTab: String { t("Новая вкладка", "New Tab") }
    public var closeTab: String { t("Закрыть вкладку", "Close Tab") }
    /// ⧉ held (browser UI v4, UI4-4): the tab closed last comes back (Samsung Internet, Chrome).
    public var reopenClosedTab: String { t("Открыть закрытую вкладку", "Reopen Closed Tab") }
    /// «+» for VoiceOver, distinct from a blank tab's card (pipeline BROW-021).
    public var openNewTab: String { t("Открыть новую вкладку", "Open a New Tab") }
    /// The card of the page the overview was opened from, for VoiceOver.
    public var currentTab: String { t("текущая", "current") }
    /// The overview's footer with only the person's own pages (Safari's «2 вкладки»; QA B3: it repeated the header).
    public func tabsCount(_ n: Int) -> String { t("\(n) \(AgentStrings.ruPlainTabs(n))", "\(n) tab\(n == 1 ? "" : "s")") }
    public var noTabs: String { t("Вкладок нет", "No tabs") }
    public var opening: String { t("открывается", "opening") }
    /// ✕ on a live agent card in the tab overview (QA B10: it stopped the task without asking).
    public func stopTaskTitle(_ label: String) -> String { t("Остановить «\(label)»?", "Stop “\(label)”?") }
    public var stopTaskText: String { t("Бот прекратит работу и закроет страницу.", "The bot stops working and closes its page.") }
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

    // MARK: The Live Activity (docs/relay-live-activity.md): the lock screen and the Dynamic Island

    /// The generic lines (the lock screen's default tier: no title, site or request).
    public func activityWorking(_ bot: String) -> String { t("\(bot) работает", "\(bot) is working") }
    public func activityPaused(_ bot: String) -> String { t("\(bot) ждёт, пока вы вернётесь", "\(bot) waits until you're back") }
    public func activityInCloud(_ bot: String) -> String { t("☁ \(bot) продолжает в облаке", "☁ \(bot) goes on in the cloud") }
    /// «Виталику нужны вы» (also the alert's title: generic on purpose).
    public func activityNeedsYou(_ bot: String) -> String {
        let dative = AgentStrings.ruDative(bot)
        return t(dative == bot ? "\(bot): нужны вы" : "\(dative) нужны вы", "\(bot) needs you")
    }
    public func activityAsks(_ bot: String) -> String { t("\(bot) спрашивает", "\(bot) asks") }
    /// «Виталик спрашивает · dns-shop.ru».
    public func activityAsks(_ bot: String, site: String) -> String {
        return site.isEmpty ? self.activityAsks(bot) : "\(self.activityAsks(bot)) · \(site)"
    }
    /// «и ещё 2» under the front task.
    public func activityMore(_ n: Int) -> String { t("и ещё \(n)", "and \(n) more") }
    /// «9 шагов».
    public func activitySteps(_ n: Int) -> String {
        let n10 = n % 10, n100 = n % 100
        let word = (n10 == 1 && n100 != 11) ? "шаг" : ((2 ... 4).contains(n10) && !(12 ... 14).contains(n100)) ? "шага" : "шагов"
        return t("\(n) \(word)", "\(n) step\(n == 1 ? "" : "s")")
    }
    /// The alert's body and the generic needs-you line.
    public var activityOpenRelay: String { t("Откройте Relay", "Open Relay") }
    /// The activity went stale (Relay stopped updating it while the agent worked).
    public var activityStale: String { t("Relay не отвечает", "Relay isn't responding") }
    /// «Roveband · играет».
    public var activityPlaying: String { t("играет", "playing") }
    /// The setting: the lock screen shows the task's title, step and request too.
    public var lockScreenDetails: String { t("Подробности на заблокированном экране", "Details on the Lock Screen") }

    // MARK: The Relay hub (docs/relay-browser-v2.md, 3.3; the lab's `start-relay-*`)

    /// «Все · 4» beside «Сейчас идёт».
    public func allCount(_ n: Int) -> String { t("Все · \(n)", "All · \(n)") }
    public var all: String { t("Все", "All") }
    public var edit: String { t("Изменить", "Edit") }
    public var fromYourChats: String { t("Из ваших чатов", "From your chats") }
    /// The title of «Все»'s list (Telegram's screen titles are Title Case in English; BROW-049).
    public var fromYourChatsTitle: String { t("Из ваших чатов", "From Your Chats") }
    public var apps: String { t("Приложения", "Apps") }
    public var sites: String { t("Сайты", "Sites") }
    public var search: String { t("Поиск", "Search") }
    public var searchDuckDuckGo: String { t("Искать в DuckDuckGo", "Search DuckDuckGo") }
    /// The typed text is an address (dns-shop.ru): the row opens it.
    public var openAddress: String { t("Открыть", "Open") }
    /// A background tab's card («Фон»).
    public var background: String { t("Фон", "Background") }
    public var remove: String { t("Убрать", "Remove") }
    public var favorite: String { t("Избранное", "Favorite") }
    /// The typing sheet with nothing to suggest yet (no sites, no links; BROW-043).
    public var typingHint: String { t("Введите адрес сайта или то, что нужно найти.", "Type a site's address or what to search for.") }
    public var noChatLinks: String { t("В ваших чатах пока нет ссылок.", "No links in your chats yet.") }

    /// «Попросить Виталика» (the bot's name in the accusative in Russian).
    public func askBot(_ bot: String) -> String {
        return t("Попросить \(AgentStrings.ruAccusative(bot))", "Ask \(bot)")
    }

    /// A chip: «Собрать корзину» (in a section that names the site) or «Собрать корзину · DNS».
    public func askChipLabel(_ chip: StartAsk.Chip, withSite: Bool) -> String {
        let label: String
        switch chip.action {
        case .cart:
            label = t("Собрать корзину", "Fill a cart")
        case .cheaper:
            label = t("Найти дешевле", "Find it cheaper")
        case .orderStatus:
            label = t("Проверить статус заказа", "Check the order status")
        case .whatsNew:
            // The site's short name like the other chips («Что нового · МИД»), not its host (QA B4).
            label = t("Что нового", "What's new")
        }
        return withSite ? "\(label) · \(chip.name)" : label
    }

    /// What the chip types into the bot's chat (not sent): the person finishes the sentence.
    public func askRequest(_ chip: StartAsk.Chip) -> String {
        switch chip.action {
        case .cart:
            return t("Собери корзину на \(chip.site): ", "Fill a cart on \(chip.site): ")
        case .cheaper:
            return t("Найди дешевле на \(chip.site): ", "Find a cheaper price on \(chip.site) for ")
        case .orderStatus:
            return t("Проверь статус заказа на \(chip.site)", "Check my order status on \(chip.site)")
        case .whatsNew:
            return t("Что нового на \(chip.site)?", "What's new on \(chip.site)?")
        }
    }

    /// «2 ч», «вчера»: how long ago, short.
    public func ago(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        if s < 60 {
            return t("сейчас", "now")
        }
        if s < 3600 {
            return t("\(s / 60) мин", "\(s / 60) min")
        }
        if s < 86400 {
            return t("\(s / 3600) ч", "\(s / 3600) h")
        }
        if s < 2 * 86400 {
            return t("вчера", "yesterday")
        }
        if s < 7 * 86400 {
            return t("\(s / 86400) дн", "\(s / 86400) d")
        }
        return t("\(s / (7 * 86400)) нед", "\(s / (7 * 86400)) wk")
    }

    /// «сегодня», «вчера», «3 дн назад»: the day of a visit.
    public func day(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        if s < 86400 {
            return t("сегодня", "today")
        }
        if s < 2 * 86400 {
            return t("вчера", "yesterday")
        }
        return t("\(s / 86400) дн назад", "\(s / 86400) days ago")
    }

    /// «14 раз за неделю».
    public func timesThisWeek(_ n: Int) -> String {
        return t("\(n) \(AgentStrings.ruTimes(n)) за неделю", "\(n) time\(n == 1 ? "" : "s") this week")
    }

    /// A typed site's second line: «Избранное · 14 раз за неделю», «Корзина · вчера».
    public func siteDetail(_ row: StartSuggestions.SiteRow, now: Double) -> String {
        var parts: [String] = []
        if row.isFavorite {
            parts.append(self.favorite)
            if row.visitsThisWeek > 0 {
                parts.append(self.timesThisWeek(row.visitsThisWeek))
            }
        } else {
            if !row.title.isEmpty {
                parts.append(row.title)
            }
            if let lastAt = row.lastAt {
                parts.append(self.day(now - lastAt))
            }
        }
        return parts.joined(separator: " · ")
    }

    /// A chat link's second line: «music.apple.com · Аня · «Семья» · 2 ч» (no chat for a direct chat, no time when
    /// `now` is nil).
    public func chatLinkDetail(_ link: StartPageModel.ChatLink, now: Double?) -> String {
        var parts = [link.site]
        if !link.sender.isEmpty {
            parts.append(link.sender)
        }
        if !link.chat.isEmpty, link.chat != link.sender {
            parts.append(t("«\(link.chat)»", "“\(link.chat)”"))
        }
        if let now {
            // A number and its unit never part at a line break (BROW-067: «4» ending one line, «мин» alone on the next).
            parts.append(self.ago(now - link.date).replacingOccurrences(of: " ", with: "\u{00A0}"))
        }
        return parts.joined(separator: " · ")
    }

    /// The row in one line (the debug remote): «title — detail».
    public func chatLinkRow(_ link: StartPageModel.ChatLink, now: Double?) -> String {
        return "\(link.title) — \(self.chatLinkDetail(link, now: now))"
    }

    /// A Russian name in the accusative for «Попросить …»: «Виталик» → «Виталика», «Андрей» → «Андрея», «Маша» →
    /// «Машу». Latin names, several words and names it cannot tell stay as written.
    static func ruAccusative(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" "), let last = trimmed.last,
              trimmed.unicodeScalars.allSatisfy({ (0x0400 ... 0x04FF).contains($0.value) || $0 == "-" }) else {
            return trimmed
        }
        // Names whose vowel drops or changes, and feminine names on -ь (unchanged): review 8.
        let irregular: [String: String] = ["Павел": "Павла", "Пётр": "Петра", "Петр": "Петра", "Лев": "Льва",
                                           "Любовь": "Любовь", "Нинель": "Нинель", "Адель": "Адель"]
        if let form = irregular[trimmed] {
            return form
        }
        let stem = String(trimmed.dropLast())
        switch last {
        case "й", "ь":
            return stem + "я"
        case "а":
            return stem + "у"
        case "я":
            return stem + "ю"
        case "о", "е", "и", "ы", "у", "ю", "э", "ё":
            return trimmed
        default:
            return trimmed + "а"
        }
    }

    /// A Russian name in the dative for «Виталику нужны вы»: «Виталик» → «Виталику», «Андрей» → «Андрею», «Маша» →
    /// «Маше», «Мария» → «Марии». Latin names, several words and names it cannot tell stay as written.
    static func ruDative(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" "), let last = trimmed.last,
              trimmed.unicodeScalars.allSatisfy({ (0x0400 ... 0x04FF).contains($0.value) || $0 == "-" }) else {
            return trimmed
        }
        let irregular: [String: String] = ["Павел": "Павлу", "Пётр": "Петру", "Петр": "Петру", "Лев": "Льву",
                                           "Любовь": "Любови", "Нинель": "Нинель", "Адель": "Адель"]
        if let form = irregular[trimmed] {
            return form
        }
        let stem = String(trimmed.dropLast())
        switch last {
        case "й", "ь":
            return stem + "ю"
        case "а":
            return stem + "е"
        case "я":
            return stem.hasSuffix("и") ? stem + "и" : stem + "е"
        case "о", "е", "и", "ы", "у", "ю", "э", "ё":
            return trimmed
        default:
            return trimmed + "у"
        }
    }

    /// «1 вкладка», «2 вкладки», «5 вкладок».
    static func ruPlainTabs(_ n: Int) -> String {
        let mod10 = n % 10
        let mod100 = n % 100
        if mod10 == 1 && mod100 != 11 {
            return "вкладка"
        }
        if (2 ... 4).contains(mod10) && !(12 ... 14).contains(mod100) {
            return "вкладки"
        }
        return "вкладок"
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

    // MARK: Local notifications (QA 2026-12-14: they were English in every conversation)

    /// "a", "a и b", "a, b и c".
    public func list(_ items: [String]) -> String {
        guard items.count > 1 else {
            return items.first ?? ""
        }
        return items.dropLast().joined(separator: ", ") + t(" и ", " and ") + items.last!
    }

    public func notifyNeedsYouTitle(_ label: String) -> String { t("\(label): нужны вы", "\(label) needs you") }
    public var notifyNeedsYouBody: String { t("Откройте Relay, чтобы закончить на странице.", "Open Relay to finish something on the page.") }
    public func notifyPausedTitle(_ label: String) -> String { t("\(label): на паузе", "\(label) paused") }
    public func notifyPausedBody(site: String?) -> String {
        t("Relay в фоне, поэтому задача на \(site ?? "странице") на паузе. Откройте Relay, чтобы она продолжилась.",
          "Relay is in the background, so the task on \(site ?? "the page") is paused. Open Relay to let it continue.")
    }
    public func notifyPausedManyTitle(_ count: Int) -> String { t("Задачи агентов на паузе: \(count)", "\(count) agent tasks paused") }
    public func notifyPausedManyBody(_ names: [String]) -> String {
        t("Relay в фоне, поэтому эти задачи на паузе: \(self.list(names)). Откройте Relay, чтобы они продолжились.",
          "Relay is in the background, so these tasks are paused: \(self.list(names)). Open Relay to let them continue.")
    }
    public func notifyCloudFailedBody(_ names: [String]) -> String {
        if names.count == 1 {
            return t("Relay в фоне, а облачный браузер не смог подхватить задачу, поэтому «\(names[0])» на паузе. Откройте Relay, чтобы она продолжилась.",
                     "Relay is in the background and the cloud browser could not take over, so \(names[0]) is paused. Open Relay to let it continue.")
        }
        return t("Relay в фоне, а облачный браузер не смог их подхватить, поэтому на паузе: \(self.list(names)). Откройте Relay, чтобы они продолжились.",
                 "Relay is in the background and the cloud browser could not take over, so \(self.list(names)) are paused. Open Relay to let them continue.")
    }
    public func notifyCloudTitle(_ label: String) -> String { t("\(label): продолжается в облаке", "\(label) continues in the cloud") }
    public func notifyCloudBody(bot: String, site: String) -> String {
        t("\(bot) продолжает в облаке: \(site). Остановить можно в Relay или командой /stop.", "\(bot) continues in the cloud: \(site). Stop it in Relay, or send /stop.")
    }
    public func notifyCloudManyTitle(_ count: Int) -> String { t("Задачи агентов в облаке: \(count)", "\(count) agent tasks continue in the cloud") }
    public func notifyCloudManyBody(_ names: [String]) -> String {
        t("Продолжаются в облаке: \(self.list(names)). Остановить можно в Relay или командой /stop.", "They continue in the cloud: \(self.list(names)). Stop them in Relay, or send /stop.")
    }

    // MARK: The chip, the task list and the more pill (VoiceOver)

    /// After the task's label: " is browsing github.com".
    public func spokenBrowsing(_ site: String) -> String { t(" · просматривает \(site)", " is browsing \(site)") }
    public func spokenInCloud(_ site: String) -> String { t(" · работает с \(site) в облаке", " is using \(site) in the cloud") }
    public func spokenYouHave(_ site: String) -> String { t(" · страница \(site) у вас", " · you have \(site)") }
    public var spokenKeepingAwake: String { t(" · не даёт телефону уснуть", " · keeping awake") }
    public var spokenQuestionWaiting: String { t(" · ждёт ответа на вопрос", " · question waiting") }
    public var chipHint: String { t("Дважды коснитесь, чтобы смотреть страницу.", "Double-tap to watch the page.") }
    public func agentTasksSpoken(_ n: Int) -> String { t("Задачи агентов (\(n)): ", "\(n) agent tasks: ") }
    public var showThemHint: String { t("Дважды коснитесь, чтобы показать их.", "Double-tap to show them.") }
    public var watchingSuffix: String { t(" (вы смотрите)", " (watching)") }
    public func moreTasksSpoken(_ n: Int, needsYou: Bool) -> String {
        let ru = "ещё \(n) " + AgentStrings.ruPlural(n, "задача агента", "задачи агентов", "задач агентов") + (needsYou ? ", одной нужны вы" : "")
        return t(ru, "\(n) more agent task\(n == 1 ? "" : "s")\(needsYou ? ", one needs you" : "")")
    }
    public var morePillHint: String { t("Дважды коснитесь, чтобы показать остальные задачи агентов.", "Double-tap to show the other agent tasks.") }
    /// Under a code preview: "… 2 more lines".
    public func moreCodeLines(_ n: Int) -> String {
        t("… ещё \(n) " + AgentStrings.ruPlural(n, "строка", "строки", "строк"), "… \(n) more line\(n == 1 ? "" : "s")")
    }

    // MARK: The offscreen prompt card and the chip's notes

    public func evalCardTitle(_ bot: String, site: String) -> String { t("\(bot) хочет выполнить код на \(site)", "\(bot) wants to run code on \(site)") }
    public var review: String { t("Посмотреть…", "Review…") }
    public var waitingForAnswer: String { t("Ждёт вашего ответа: коснитесь, чтобы увидеть вопрос", "Waiting for your answer: tap to see the question") }
    public func closedToMakeRoom(_ label: String) -> String { t("\(label): закрыто, чтобы освободить место", "Closed \(label) to make room") }

    // MARK: The cloud browser (remote tasks, Watch, the person's browser held by the cloud)

    public var agent: String { t("Агент", "Agent") }
    public var anAgent: String { t("Агент", "An agent") }
    public var movingToCloud: String { t("Переносится в облако…", "Moving to the cloud…") }
    public var inTheCloud: String { t("В облаке", "In the cloud") }
    public var cloudReadOnly: String { t("В облаке · только просмотр", "In the cloud · read-only") }
    public var noCloudPicture: String { t("Из облака пока нет изображения", "No picture from the cloud yet") }
    public var bringBackToPhone: String { t("Вернуть на телефон", "Bring Back to Phone") }
    public var useHere: String { t("Открыть здесь", "Use here") }
    public func cloudHolds(_ holder: String, site: String) -> String { t("\(holder) работает с \(site) в облаке", "\(holder) is using \(site) in the cloud") }
    public func cloudStillHolds(_ holder: String, site: String) -> String { t("\(holder) всё ещё работает с \(site) в облаке", "\(holder) is still using \(site) in the cloud") }
    public func bringingBack(_ site: String) -> String { t("Возвращаем \(site) на телефон…", "Bringing \(site) back to the phone…") }

    /// Russian plural: 1 строка, 2 строки, 5 строк.
    static func ruPlural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let mod10 = abs(n) % 10
        let mod100 = abs(n) % 100
        if mod10 == 1 && mod100 != 11 {
            return one
        }
        if (2 ... 4).contains(mod10) && !(12 ... 14).contains(mod100) {
            return few
        }
        return many
    }
}
