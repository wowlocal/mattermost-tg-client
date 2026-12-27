import Foundation

/// The settings an agent can read and change (docs/relay-agent-control.md, "(a) Settings control"): ids, titles in
/// Russian and English, types, allowed values, the screen each lives on. Pure: what reads and writes each one lives in
/// TelegramUI (RelaySettingsRegistry), keyed by these ids; Android carries the same catalog
/// (Tests/RelayBrowserKitTests/Resources/settings_catalog.json is the shared copy both platforms test against).
public enum RelaySettingKind: String {
    case bool, enumeration = "enum", int, string, action, page
}

public enum RelaySettingScope: String {
    case device, account, server
}

public struct RelaySettingOption: Equatable {
    public let value: String
    public let ru: String
    public let en: String
    public init(_ value: String, _ ru: String, _ en: String) {
        self.value = value
        self.ru = ru
        self.en = en
    }
    public func title(_ lang: String) -> String { lang == "ru" ? self.ru : self.en }
}

public struct RelaySettingDescriptor: Equatable {
    public let id: String
    public let section: String
    public let ru: String
    public let en: String
    public let kind: RelaySettingKind
    public let options: [RelaySettingOption]
    public let range: ClosedRange<Int>?
    public let scope: RelaySettingScope
    public let settable: Bool
    public let destructive: Bool
    public let perChat: Bool
    /// The settings page it lives on (a RelayRoute settings page id) and its row (a Settings search path).
    public let page: String
    public let row: String
    /// Extra words the list query matches (both languages).
    public let synonyms: [String]

    public init(_ id: String, section: String, ru: String, en: String, kind: RelaySettingKind,
                options: [RelaySettingOption] = [], range: ClosedRange<Int>? = nil, scope: RelaySettingScope = .device,
                settable: Bool = true, destructive: Bool = false, perChat: Bool = false, page: String, row: String = "",
                synonyms: [String] = []) {
        self.id = id
        self.section = section
        self.ru = ru
        self.en = en
        self.kind = kind
        self.options = options
        self.range = range
        self.scope = scope
        self.settable = settable
        self.destructive = destructive
        self.perChat = perChat
        self.page = page
        self.row = row
        self.synonyms = synonyms
    }

    public func title(_ lang: String) -> String { lang == "ru" ? self.ru : self.en }

    public func option(_ value: String) -> RelaySettingOption? {
        return self.options.first(where: { $0.value == value })
    }
}

/// A value the agent sent, checked against a descriptor.
public enum RelaySettingInput: Equatable {
    case bool(Bool)
    case option(String)
    case int(Int)
    case string(String)
    case run

    /// The value as it goes back in results (JSON-able).
    public var json: Any {
        switch self {
        case let .bool(b): return b
        case let .option(s): return s
        case let .int(i): return i
        case let .string(s): return s
        case .run: return "run"
        }
    }
}

public enum RelaySettingCoerceError: Error, Equatable {
    case badValue(String)
    case notSettable
}

public extension RelaySettingDescriptor {
    /// Reads `raw` (a JSON value) as this setting's type: "true"/"on"/"вкл"/1 for bools, an option's value or its
    /// title in either language, digits for ints.
    func coerce(_ raw: Any?) -> Result<RelaySettingInput, RelaySettingCoerceError> {
        guard self.settable else { return .failure(.notSettable) }
        switch self.kind {
        case .bool:
            if let b = raw as? Bool { return .success(.bool(b)) }
            if let n = raw as? NSNumber { return .success(.bool(n.intValue != 0)) }
            if let s = (raw as? String)?.lowercased().trimmingCharacters(in: .whitespaces) {
                if ["true", "on", "yes", "1", "вкл", "вкл.", "да", "включить", "enable", "enabled"].contains(s) { return .success(.bool(true)) }
                if ["false", "off", "no", "0", "выкл", "выкл.", "нет", "выключить", "disable", "disabled"].contains(s) { return .success(.bool(false)) }
            }
            return .failure(.badValue("true or false"))
        case .enumeration:
            let text: String
            if let s = raw as? String { text = s } else if let n = raw as? NSNumber { text = n.stringValue } else {
                return .failure(.badValue(self.options.map(\.value).joined(separator: ", ")))
            }
            let key = text.trimmingCharacters(in: .whitespaces)
            if let o = self.options.first(where: { $0.value == key }) ??
                self.options.first(where: { $0.value.lowercased() == key.lowercased() || $0.ru.lowercased() == key.lowercased() || $0.en.lowercased() == key.lowercased() }) {
                return .success(.option(o.value))
            }
            return .failure(.badValue(self.options.map(\.value).joined(separator: ", ")))
        case .int:
            var value: Int?
            if let n = raw as? NSNumber { value = n.intValue } else if let s = raw as? String { value = Int(s.trimmingCharacters(in: .whitespaces)) }
            guard let v = value, self.range.map({ $0.contains(v) }) ?? true else {
                return .failure(.badValue(self.range.map { "\($0.lowerBound)…\($0.upperBound)" } ?? "an integer"))
            }
            return .success(.int(v))
        case .string:
            if let s = raw as? String { return .success(.string(s)) }
            return .failure(.badValue("a string"))
        case .action:
            if let s = raw as? String, s == "run" { return .success(.run) }
            if let b = raw as? Bool, b { return .success(.run) }
            return .failure(.badValue("\"run\""))
        case .page:
            return .failure(.notSettable)
        }
    }

    /// How a value reads in the person's language (the toast and the change card).
    func valueTitle(_ value: Any?, lang: String) -> String {
        let ru = lang == "ru"
        switch value {
        case let b as Bool: return b ? (ru ? "Вкл" : "On") : (ru ? "Выкл" : "Off")
        case let s as String:
            if let o = self.option(s) { return o.title(lang) }
            if s.isEmpty { return ru ? "—" : "—" }
            if s.hasPrefix("until "), let date = ISO8601DateFormatter().date(from: String(s.dropFirst(6))) {
                // A timed value's read-back: «до 13:18» (a later day: «до 16 дек. 13:18»).
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: ru ? "ru_RU" : "en_US")
                // The phone's 12/24-hour choice, as Telegram's own times (rc-2 UX AGEN-007: «until 22:14» beside «10:12 PM»).
                let system24 = !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: Locale.current) ?? "").contains("a")
                let hours = system24 ? "Hm" : "hma"
                formatter.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(date) ? hours : "dMMM" + hours)
                return (ru ? "до " : "until ") + formatter.string(from: date)
            }
            return s
        case let n as NSNumber: return n.stringValue
        case let i as Int: return String(i)
        default: return "—"
        }
    }

    /// Whether the list query matches this setting (any word of the query in an id, title, section or synonym).
    func matches(_ query: String) -> Bool {
        let hay = ([self.id, self.ru, self.en, self.section, RelaySettingsCatalog.sectionTitle(self.section, "ru"),
                    RelaySettingsCatalog.sectionTitle(self.section, "en")] + self.synonyms + self.options.flatMap { [$0.ru, $0.en] })
            .joined(separator: " ").lowercased().replacingOccurrences(of: "ё", with: "е")
        let words = query.lowercased().replacingOccurrences(of: "ё", with: "е")
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 }
        if words.isEmpty { return true }
        return words.contains(where: { word in
            // A word matches by its stem (the first 4 letters of a longer word: «тёмную» finds «тёмная»).
            let stem = word.count > 5 ? String(word.prefix(word.count - 2)) : word
            return hay.contains(stem)
        })
    }
}

public enum RelaySettingsCatalog {
    public static let sections: [(id: String, ru: String, en: String)] = [
        ("appearance", "Оформление", "Appearance"), ("notifications", "Уведомления", "Notifications"),
        ("chat", "Чат", "Chat"), ("data", "Данные и память", "Data and Storage"), ("power", "Энергосбережение", "Power Saving"),
        ("language", "Язык", "Language"), ("privacy", "Конфиденциальность", "Privacy and Security"),
        ("account", "Аккаунт", "Account"), ("relay", "Relay", "Relay"), ("pages", "Разделы", "Pages"),
    ]

    public static func sectionTitle(_ id: String, _ lang: String) -> String {
        guard let s = sections.first(where: { $0.id == id }) else { return id }
        return lang == "ru" ? s.ru : s.en
    }


    public static let all: [RelaySettingDescriptor] = [
        // Appearance
        .init("appearance.theme", section: "appearance", ru: "Цветовая тема", en: "Color Theme", kind: .enumeration,
              options: [.init("day_classic", "Классическая", "Classic"), .init("day", "Дневная", "Day"),
                        .init("night", "Ночная", "Night"), .init("night_tinted", "Тёмно-синяя", "Tinted")],
              page: "appearance", row: "appearance/themes", synonyms: ["тема", "theme", "цвет", "color"]),
        .init("appearance.night_mode", section: "appearance", ru: "Ночной режим", en: "Night Mode", kind: .bool,
              page: "appearance", row: "appearance/night-mode",
              synonyms: ["темная тема", "тёмная тема", "dark mode", "dark theme", "темный режим", "ночная"]),
        .init("appearance.auto_night", section: "appearance", ru: "Автоматическая ночная тема", en: "Auto-Night Mode", kind: .enumeration,
              options: [.init("system", "Как в системе", "System"), .init("off", "Выкл", "Disabled"),
                        .init("scheduled", "По расписанию", "Scheduled"), .init("brightness", "По яркости", "Brightness")],
              page: "auto_night", row: "appearance/auto-night-mode", synonyms: ["автоночь", "auto night", "расписание"]),
        .init("appearance.text_size", section: "appearance", ru: "Размер текста", en: "Text Size", kind: .enumeration,
              options: [.init("system", "Как в системе", "System"), .init("xsmall", "Очень мелкий", "Extra Small"),
                        .init("small", "Мелкий", "Small"), .init("medium", "Средний", "Medium"),
                        .init("regular", "Обычный", "Regular"), .init("large", "Крупный", "Large"),
                        .init("xlarge", "Очень крупный", "Extra Large"), .init("xxlarge", "Огромный", "Huge")],
              page: "text_size", row: "appearance/text-size", synonyms: ["шрифт", "font", "крупнее", "мельче", "bigger"]),
        .init("appearance.message_corners", section: "appearance", ru: "Углы блоков с сообщениями", en: "Message Corners", kind: .int,
              range: 8...16, page: "appearance", row: "appearance/message-corners", synonyms: ["скругление", "radius", "bubble"]),
        .init("appearance.next_media_on_tap", section: "appearance", ru: "Листать медиа по нажатию", en: "Show Next Media on Tap", kind: .bool,
              page: "appearance", row: "appearance/tap-for-next-media"),
        // Notifications (Mattermost, server)
        .init("notifications.push", section: "notifications", ru: "Push-уведомления", en: "Push Notifications", kind: .enumeration,
              options: [.init("all", "Обо всём", "All Activity"), .init("mention", "Упоминания и личные", "Mentions, Direct and Group Messages"),
                        .init("none", "Ничего", "Nothing")],
              scope: .server, page: "push", row: "notifications",
              synonyms: ["уведомления", "notifications", "пуши", "push"]),
        .init("notifications.push_when", section: "notifications", ru: "Отправлять, когда я", en: "Send When I Am", kind: .enumeration,
              options: [.init("online", "В сети, отошёл или не в сети", "Online, Away or Offline"),
                        .init("away", "Отошёл или не в сети", "Away or Offline"), .init("offline", "Не в сети", "Offline")],
              scope: .server, page: "push", row: "notifications"),
        .init("notifications.thread_replies", section: "notifications", ru: "Ответы в тредах, на которые я подписан", en: "Replies to Threads I Follow", kind: .bool,
              scope: .server, page: "push", row: "notifications", synonyms: ["треды", "threads"]),
        .init("notifications.mention_first_name", section: "notifications", ru: "Упоминание моего имени", en: "My First Name", kind: .bool,
              scope: .server, page: "push", row: "notifications"),
        .init("notifications.mention_channel", section: "notifications", ru: "@channel, @all и @here", en: "@channel, @all and @here", kind: .bool,
              scope: .server, page: "push", row: "notifications"),
        .init("notifications.keywords", section: "notifications", ru: "Ключевые слова", en: "Keywords", kind: .string,
              scope: .server, page: "push", row: "notifications", synonyms: ["keywords", "слова"]),
        .init("notifications.in_app_sounds", section: "notifications", ru: "Звук в приложении", en: "In-App Sounds", kind: .bool,
              page: "notifications", row: "notifications/in-app-sounds", synonyms: ["звук", "sound"]),
        .init("notifications.in_app_vibrate", section: "notifications", ru: "Вибрация в приложении", en: "In-App Vibrate", kind: .bool,
              page: "notifications", row: "notifications/in-app-vibrate", synonyms: ["вибрация", "vibrate"]),
        .init("notifications.in_app_preview", section: "notifications", ru: "Показывать текст", en: "In-App Preview", kind: .bool,
              page: "notifications", row: "notifications/in-app-preview"),
        .init("notifications.badge_messages", section: "notifications", ru: "Число сообщений на значке", en: "Count Unread Messages", kind: .bool,
              page: "notifications", row: "notifications/count-unread-messages", synonyms: ["значок", "badge"]),
        .init("notifications.reset", section: "notifications", ru: "Сбросить настройки уведомлений", en: "Reset All Notifications", kind: .action,
              destructive: true, page: "notifications", row: "notifications/reset"),
        // Per chat
        .init("chat.mute", section: "chat", ru: "Уведомления чата", en: "Mute", kind: .enumeration,
              options: [.init("1h", "Без звука на 1 час", "Muted for 1 hour"), .init("8h", "Без звука на 8 часов", "Muted for 8 hours"),
                        .init("1d", "Без звука на 1 день", "Muted for 1 day"), .init("7d", "Без звука на 7 дней", "Muted for 7 days"),
                        .init("forever", "Без звука", "Muted"), .init("off", "Со звуком", "Unmuted")],
              scope: .server, perChat: true, page: "chats", synonyms: ["выключи уведомления", "заглушить", "mute", "без звука"]),
        .init("chat.notifications", section: "chat", ru: "Push-уведомления чата", en: "Chat Push Notifications", kind: .enumeration,
              options: [.init("default", "По умолчанию", "Default"), .init("all", "Обо всём", "All"),
                        .init("mention", "Только упоминания", "Mentions"), .init("none", "Ничего", "Nothing")],
              scope: .server, perChat: true, page: "chats"),
        .init("chat.pin", section: "chat", ru: "Закрепить чат", en: "Pin Chat", kind: .bool, scope: .server, perChat: true,
              page: "chats", synonyms: ["закрепить", "pin", "избранное"]),
        // Data and storage
        .init("data.autodownload_cellular", section: "data", ru: "Автозагрузка через мобильную сеть", en: "Auto-Download Using Cellular", kind: .bool,
              page: "data", row: "data/auto-download/mobile", synonyms: ["автозагрузка", "auto-download"]),
        .init("data.autodownload_wifi", section: "data", ru: "Автозагрузка через Wi-Fi", en: "Auto-Download Using Wi-Fi", kind: .bool,
              page: "data", row: "data/auto-download/wifi", synonyms: ["автозагрузка", "auto-download"]),
        .init("data.autodownload_reset", section: "data", ru: "Сбросить настройки автозагрузки", en: "Reset Auto-Download Settings", kind: .action,
              destructive: true, page: "data", row: "data/auto-download/reset"),
        .init("data.save_edited_photos", section: "data", ru: "Сохранять отред. фото", en: "Save Edited Photos", kind: .bool,
              page: "data", row: "data/save-edited-photos"),
        .init("data.pause_music_on_recording", section: "data", ru: "Пауза музыки при записи", en: "Pause Music While Recording", kind: .bool,
              page: "data", row: "data/pause-music"),
        .init("data.raise_to_listen", section: "data", ru: "Поднести к уху, чтобы слушать", en: "Raise to Listen", kind: .bool,
              page: "data", row: "data/raise-to-listen"),
        .init("storage.keep_media", section: "data", ru: "Хранить медиа", en: "Keep Media", kind: .enumeration,
              options: [.init("forever", "Всегда", "Forever"), .init("1m", "1 месяц", "1 Month"), .init("1w", "1 неделю", "1 Week"),
                        .init("1d", "1 день", "1 Day")],
              page: "storage", row: "data/storage/auto-remove", synonyms: ["кэш", "cache", "память", "storage"]),
        .init("storage.max_cache", section: "data", ru: "Максимальный размер кэша", en: "Maximum Cache Size", kind: .enumeration,
              options: [.init("5gb", "5 ГБ", "5 GB"), .init("16gb", "16 ГБ", "16 GB"), .init("32gb", "32 ГБ", "32 GB"),
                        .init("unlimited", "Без ограничений", "No Limit")],
              page: "storage", row: "data/storage/max-cache", synonyms: ["кэш", "cache"]),
        .init("storage.clear_cache", section: "data", ru: "Очистить кэш", en: "Clear Cache", kind: .action,
              destructive: true, page: "storage", row: "data/storage/clear-cache", synonyms: ["кэш", "cache", "очистить"]),
        // Power saving
        .init("power.mode", section: "power", ru: "Энергосбережение", en: "Power Saving", kind: .enumeration,
              options: [.init("off", "Выкл", "Off"), .init("auto", "При низком заряде", "When Low"), .init("always", "Всегда", "Always")],
              page: "power", row: "power-saving", synonyms: ["батарея", "battery", "энергия"]),
        .init("power.autoplay_video", section: "power", ru: "Автовоспроизведение видео", en: "Autoplay Videos", kind: .bool,
              page: "power", row: "power-saving/videos"),
        .init("power.autoplay_gif", section: "power", ru: "Автовоспроизведение GIF", en: "Autoplay GIFs", kind: .bool,
              page: "power", row: "power-saving/gifs"),
        .init("power.animated_stickers", section: "power", ru: "Анимация стикеров", en: "Sticker Animations", kind: .bool,
              page: "power", row: "power-saving/stickers"),
        .init("power.animated_emoji", section: "power", ru: "Анимация эмодзи", en: "Emoji Animations", kind: .bool,
              page: "power", row: "power-saving/emoji"),
        .init("power.interface_effects", section: "power", ru: "Эффекты интерфейса", en: "Interface Effects", kind: .bool,
              page: "power", row: "power-saving/effects", synonyms: ["прозрачность", "translucency", "blur"]),
        .init("power.background_updates", section: "power", ru: "Обновление в фоне", en: "Background Updates", kind: .bool,
              page: "power", row: "power-saving/background"),
        // Language
        .init("language.app", section: "language", ru: "Язык", en: "Language", kind: .enumeration,
              options: [.init("en", "English", "English"), .init("ru", "Русский", "Russian")],
              page: "language", row: "language", synonyms: ["язык", "language", "русский", "english", "английский"]),
        // Privacy and security
        .init("privacy.open_links_in", section: "privacy", ru: "Открывать ссылки в", en: "Open Links in", kind: .enumeration,
              options: [.init("in_app", "Встроенный браузер", "In-App Browser"), .init("safari", "Safari", "Safari")],
              page: "privacy", row: "privacy/open-links", synonyms: ["браузер", "browser", "ссылки", "links"]),
        .init("privacy.clear_cookies", section: "privacy", ru: "Удалить файлы cookie", en: "Clear Cookies", kind: .action,
              destructive: true, page: "privacy", row: "privacy/open-links", synonyms: ["cookie", "куки"]),
        .init("privacy.passcode", section: "privacy", ru: "Код-пароль", en: "Passcode Lock", kind: .page, settable: false,
              page: "passcode", row: "privacy/passcode", synonyms: ["пароль", "passcode", "face id", "блокировка"]),
        // Account
        .init("account.status", section: "account", ru: "Статус", en: "Status", kind: .enumeration,
              options: [.init("online", "В сети", "Online"), .init("away", "Отошёл", "Away"),
                        .init("dnd", "Не беспокоить", "Do Not Disturb")],
              scope: .server, page: "status", row: "mattermost-status", synonyms: ["статус", "status", "онлайн"]),
        .init("account.dnd", section: "account", ru: "Не беспокоить", en: "Do Not Disturb", kind: .enumeration,
              options: [.init("off", "Выкл", "Off"), .init("30m", "30 минут", "30 minutes"), .init("1h", "1 час", "1 hour"),
                        .init("2h", "2 часа", "2 hours"), .init("tomorrow", "До завтра", "Until tomorrow")],
              scope: .server, page: "status", row: "mattermost-status", synonyms: ["dnd", "не беспокоить"]),
        .init("account.custom_status", section: "account", ru: "Свой статус", en: "Custom Status", kind: .string,
              scope: .server, page: "custom_status", row: "mattermost-custom-status", synonyms: ["статус", "status"]),
        .init("account.logout", section: "account", ru: "Выйти", en: "Log Out", kind: .action, scope: .server,
              destructive: true, page: "edit_profile", row: "edit/log-out", synonyms: ["выход", "logout", "sign out"]),
        .init("devices.terminate_others", section: "account", ru: "Завершить другие сеансы", en: "Terminate All Other Sessions", kind: .action,
              scope: .server, destructive: true, page: "devices", row: "devices", synonyms: ["сеансы", "sessions", "устройства"]),
        // Relay
        .init("relay.cloud_browser", section: "relay", ru: "Облачный браузер", en: "Cloud Browser", kind: .bool, scope: .server,
              page: "cloud_browser", row: "relay/cloud-browser"),
        .init("relay.cloud_browser.engine", section: "relay", ru: "Движок облачного браузера", en: "Cloud Browser Engine", kind: .enumeration,
              options: [.init("auto", "Автоматически", "Automatic"), .init("standard", "Стандартный", "Standard"),
                        .init("reliable", "Надёжный", "Reliable")],
              scope: .server, page: "cloud_browser", row: "relay/cloud-browser"),
        .init("relay.agent_progress.summary", section: "relay", ru: "Сводка хода работы", en: "Live Summary", kind: .enumeration,
              options: [.init("off", "Выкл", "Off"), .init("rules", "По правилам", "Rules"), .init("llm", "Нейросетью", "Model")],
              scope: .account, page: "agent_progress", row: "relay/agent-progress"),
        .init("relay.agent_progress.cadence", section: "relay", ru: "Частота сводки", en: "Summary Cadence", kind: .enumeration,
              options: [.init("5", "5 с", "5 s"), .init("10", "10 с", "10 s")], scope: .account, page: "agent_progress",
              row: "relay/agent-progress"),
        .init("relay.agent_progress.reasoning", section: "relay", ru: "Ход рассуждений", en: "Reasoning", kind: .enumeration,
              options: [.init("hidden", "Скрыт", "Hidden"), .init("short", "Кратко", "Short"), .init("full", "Полностью", "Full")],
              scope: .account, page: "agent_progress", row: "relay/agent-progress"),
        .init("relay.agent_progress.after_answer", section: "relay", ru: "После ответа", en: "After the Answer", kind: .enumeration,
              options: [.init("collapse", "Свернуть", "Collapse"), .init("remove", "Убрать", "Remove")],
              scope: .account, page: "agent_progress", row: "relay/agent-progress"),
        .init("relay.agent_progress.details", section: "relay", ru: "Технические подробности", en: "Technical Details", kind: .bool,
              scope: .account, page: "agent_progress", row: "relay/agent-progress"),
        .init("relay.status_strip", section: "relay", ru: "Строка агента", en: "Agent Status Strip", kind: .bool,
              page: "agent", row: "relay/agent/status-strip", synonyms: ["строка", "strip", "полоса"]),
        // The floating otter (docs/relay-otter.md, decision 10): the agent's face in a PiP-style window on every screen.
        .init("relay.otter", section: "relay", ru: "Плавающая выдра", en: "Floating Otter", kind: .bool,
              page: "agent", row: "relay/agent/otter", synonyms: ["выдра", "выдру", "otter", "маскот", "mascot", "виталик в окне", "плавающ"]),
        .init("relay.live_activity", section: "relay", ru: "Live Activity", en: "Live Activity", kind: .bool,
              page: "agent", row: "relay/agent/live-activity", synonyms: ["dynamic island", "экран блокировки"]),
        .init("relay.live_activity.lock_details", section: "relay", ru: "Подробности на экране блокировки", en: "Details on Lock Screen", kind: .bool,
              page: "agent", row: "relay/agent/live-activity"),
        .init("relay.hub.suggestions_on_top", section: "relay", ru: "Подсказки хаба сверху", en: "Hub Suggestions on Top", kind: .bool,
              page: "agent", row: "relay/agent/hub", synonyms: ["хаб", "hub"]),
        .init("relay.agent.bot", section: "relay", ru: "Агент", en: "Agent", kind: .enumeration,
              page: "agent", row: "relay/agent/bot", synonyms: ["виталик", "бот", "bot", "агент"]),
        // The agent's own model and provider (docs/relay-agent-models.md): picked on its page.
        .init("relay.agent.model", section: "relay", ru: "Модель агента", en: "Agent Model", kind: .page, scope: .server, settable: false,
              page: "agent_model", row: "relay/agent-model", synonyms: ["модель", "model", "провайдер", "provider", "gigachat", "cloud.ru", "llm"]),
        .init("account.server", section: "account", ru: "Сервер", en: "Server", kind: .string, scope: .server, settable: false,
              page: "settings", row: "mattermost-server"),
    ]

    /// Pages a route can open (settings page ids → Settings search paths, or a Relay page).
    public static let pages: [(id: String, ru: String, en: String, path: String)] = [
        ("settings", "Настройки", "Settings", ""), ("notifications", "Уведомления и звуки", "Notifications and Sounds", "notifications"),
        ("appearance", "Оформление", "Appearance", "appearance"), ("text_size", "Размер текста", "Text Size", "appearance/text-size"),
        ("auto_night", "Ночная тема", "Auto-Night Theme", "appearance/auto-night-mode"),
        ("data", "Данные и память", "Data and Storage", "data"), ("storage", "Память", "Storage Usage", "data/storage"),
        ("power", "Энергосбережение", "Power Saving", "power-saving"), ("language", "Язык", "Language", "language"),
        ("privacy", "Конфиденциальность", "Privacy and Security", "privacy"), ("passcode", "Код-пароль", "Passcode", "privacy/passcode"),
        ("folders", "Папки с чатами", "Chat Folders", "folders"), ("edit_profile", "Изменить профиль", "Edit Profile", "edit"),
        // Relay's own pages (opened by the app directly; no Settings search item).
        ("devices", "Устройства", "Devices", "relay:devices"), ("cloud_browser", "Облачный браузер", "Cloud Browser", "relay:cloud-browser"),
        ("agent_progress", "Ход работы агентов", "Agent Progress", "relay:agent-progress"),
        ("agent", "Агент", "Agent", "relay:agent"), ("agent_model", "Модель агента", "Agent Model", "relay:agent-model"),
        ("status", "Статус", "Status", "relay:status"),
        ("custom_status", "Свой статус", "Custom Status", "relay:custom-status"),
        ("push", "Push-уведомления и упоминания", "Push and Mentions", "relay:push"),
        ("saved_posts", "Сохранённые", "Saved Posts", "relay:saved-posts"), ("about", "О Relay", "About Relay", "relay:about"),
    ]

    public static func descriptor(_ id: String) -> RelaySettingDescriptor? {
        return all.first(where: { $0.id == id })
    }

    /// Pages reached through another Relay page (not from Settings' own list).
    static let parentPage: [String: String] = ["agent": "agent_progress", "agent_model": "agent"]

    public static func page(_ id: String) -> (id: String, ru: String, en: String, path: String)? {
        return pages.first(where: { $0.id == id })
    }

    /// «Настройки › Оформление › Ночной режим».
    public static func path(_ d: RelaySettingDescriptor, lang: String) -> String {
        let root = lang == "ru" ? "Настройки" : "Settings"
        if d.perChat { return d.title(lang) }
        let page = self.page(d.page).map { lang == "ru" ? $0.ru : $0.en } ?? sectionTitle(d.section, lang)
        // Relay's Agent page lives under «Ход работы агентов» (rc-3: the toasts named «Настройки › Агент», a path that
        // does not exist; OTTE-009's agent-toast twin).
        var names = [page]
        var id = d.page
        while let parent = self.parentPage[id], let p = self.page(parent) {
            names.insert(lang == "ru" ? p.ru : p.en, at: 0)
            id = parent
        }
        // A setting that is a page of its own is named once.
        if d.title(lang) != page {
            names.append(d.title(lang))
        }
        return ([root] + names).joined(separator: " › ")
    }

    /// The catalog as the shared JSON (the vectors file Android tests against).
    public static func json() -> [[String: Any]] {
        return all.map { d in
            var o: [String: Any] = ["id": d.id, "section": d.section, "ru": d.ru, "en": d.en, "type": d.kind.rawValue,
                                    "scope": d.scope.rawValue, "settable": d.settable, "destructive": d.destructive,
                                    "per_chat": d.perChat, "page": d.page]
            if !d.options.isEmpty {
                o["values"] = d.options.map { ["value": $0.value, "ru": $0.ru, "en": $0.en] }
            }
            if let r = d.range {
                o["range"] = ["min": r.lowerBound, "max": r.upperBound]
            }
            return o
        }
    }
}
