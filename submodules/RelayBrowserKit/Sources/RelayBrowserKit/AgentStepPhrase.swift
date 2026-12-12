import Foundation

/// One step in plain words, as the chat's progress line says it (docs/relay-agent-progress.md, "Wording"): an icon, the
/// text, and whether it is housekeeping (never the headline while a better step exists).
public struct AgentStep: Hashable, Sendable {
    public var icon: String
    public var text: String
    public var quiet: Bool

    public init(icon: String, text: String, quiet: Bool = false) {
        self.icon = icon
        self.text = text
        self.quiet = quiet
    }

    /// «👆 Нажимаю «В корзину»».
    public var line: String {
        return self.icon.isEmpty ? self.text : "\(self.icon) \(self.text)"
    }
}

/// What a browser command does, in the fields the wording needs. The executor fills it; the session renders it in the
/// task's language.
public struct AgentActivity: Hashable, Sendable {
    /// The wire action: open, navigate, snapshot, click, tap_at, hover, type, select, set_checked, scroll, scroll_to,
    /// press, back, forward, reload, extract, page_text, screenshot, hand_over, close, eval, console.
    public var action: String
    /// The element's own text (its text, else placeholder, else hint), as the agent's observation shows it.
    public var label: String
    /// What is typed (type), chosen (select), the key (press), the address (open), the hand-over message, the eval's
    /// purpose.
    public var value: String
    /// The page's title (snapshot, extract).
    public var title: String

    public init(action: String, label: String = "", value: String = "", title: String = "") {
        self.action = action
        self.label = label
        self.value = value
        self.title = title
    }
}

/// A copy of the Hermes plugin's browser wording (`tools/hermes-relay-browser/relay_browser/progress.py`: `_W`,
/// `_ICONS`, `_QUIET`, `phrase()` for `client_browser_*`), so the dock, the cursor's label and the chip say exactly what
/// the chat's progress line says. `Tests/RelayBrowserKitTests/Resources/phrase_vectors.json` is generated from the
/// Python and checked by both suites.
public enum AgentStepPhrase {
    public static let textChars = 90

    static let words: [String: (ru: String, en: String)] = [
        "open": ("Открываю {site}", "Opening {site}"),
        "open_": ("Открываю страницу", "Opening a page"),
        "look": ("Смотрю на страницу", "Looking at the page"),
        "look_title": ("Смотрю страницу «{title}»", "Looking at “{title}”"),
        "tap": ("Нажимаю «{label}»", "Tapping “{label}”"),
        "tap_": ("Нажимаю на странице", "Tapping on the page"),
        "hover": ("Навожу на «{label}»", "Hovering over “{label}”"),
        "hover_": ("Навожу курсор на элемент", "Hovering over an element"),
        "type": ("Ввожу «{text}»", "Typing “{text}”"),
        "type_in": ("Заполняю «{label}»", "Filling in “{label}”"),
        "type_": ("Ввожу текст", "Typing"),
        "select": ("Выбираю «{value}»", "Choosing “{value}”"),
        "select_": ("Выбираю вариант", "Choosing an option"),
        "scroll": ("Листаю страницу", "Scrolling the page"),
        "press": ("Нажимаю {key}", "Pressing {key}"),
        "back": ("Возвращаюсь назад", "Going back"),
        "read": ("Читаю страницу", "Reading the page"),
        "read_title": ("Читаю «{title}»", "Reading “{title}”"),
        "shot": ("Смотрю на экран", "Looking at the screen"),
        "hand_over": ("Передаю страницу вам: {reason}", "Handing the page to you: {reason}"),
        "hand_over_": ("Передаю страницу вам", "Handing the page to you"),
        "close": ("Закрываю страницу", "Closing the page"),
        "eval": ("Проверяю: {purpose}", "Checking: {purpose}"),
        "eval_": ("Проверяю данные страницы", "Checking the page's data"),
        "console": ("Смотрю журнал приложения", "Reading the app's log"),
        "generic": ("Выполняю шаг", "Working on a step"),
    ]

    static let icons: [String: String] = [
        "open": "🌐", "look": "👀", "tap": "👆", "hover": "👆", "type": "⌨️", "select": "☑️", "scroll": "📜",
        "press": "⌨️", "back": "↩️", "read": "📖", "shot": "📸", "hand_over": "🤝", "close": "✖️", "eval": "🧪",
        "console": "🧾", "generic": "⚙️",
    ]

    static let quiet: Set<String> = ["look", "look_title", "scroll", "shot", "console"]

    /// The step for a browser command, in `language`. Mirrors `progress.phrase("client_browser_<action>", …)`.
    public static func step(_ activity: AgentActivity, language: AgentLanguage) -> AgentStep {
        func out(_ template: String, _ icon: String, _ fields: [String: String] = [:]) -> AgentStep {
            return AgentStep(icon: icons[icon] ?? "⚙️", text: clip(say(template, language, fields), textChars), quiet: quiet.contains(template))
        }
        let label = clip(activity.label.replacingOccurrences(of: #"[«»“”„"]"#, with: "", options: .regularExpression), 48)
        switch activity.action {
        case "open", "navigate":
            let site = siteOf(activity.value)
            return out(site.isEmpty ? "open_" : "open", "open", ["site": site])
        case "snapshot", "status":
            let title = clip(activity.title, 40)
            return out(title.isEmpty ? "look" : "look_title", "look", ["title": title])
        case "click", "tap_at", "set_checked", "scroll_to":
            // tap_at has no index (its label stays empty); set_checked and scroll_to read as a tap on the element, as
            // the plugin has no words of its own for them.
            if activity.action == "scroll_to" {
                return out("scroll", "scroll")
            }
            return out(label.isEmpty ? "tap_" : "tap", "tap", ["label": label])
        case "hover":
            return out(label.isEmpty ? "hover_" : "hover", "hover", ["label": label])
        case "type":
            let text = activity.value
            // The typed text only into a field known by its label that is no secret (an unlabelled field may be one).
            if !text.isEmpty, !label.isEmpty, !isSecret(label), text.count <= 60 {
                return out("type", "type", ["text": clip(text.replacingOccurrences(of: #"[«»“”„"]"#, with: "", options: .regularExpression), 40)])
            }
            return out(label.isEmpty ? "type_" : "type_in", "type", ["label": label])
        case "select":
            let value = clip(activity.value, 40)
            return out(value.isEmpty ? "select_" : "select", "select", ["value": value])
        case "scroll":
            return out("scroll", "scroll")
        case "press":
            return out("press", "press", ["key": clip(activity.value.isEmpty ? "Enter" : activity.value, 20)])
        case "back", "forward", "reload":
            return out("back", "back")
        case "extract", "page_text":
            let title = clip(activity.title, 40)
            return out(title.isEmpty ? "read" : "read_title", "read", ["title": title])
        case "screenshot":
            return out("shot", "shot")
        case "hand_over":
            let reason = clip(activity.value, 70)
            return out(reason.isEmpty ? "hand_over_" : "hand_over", "hand_over", ["reason": reason])
        case "close":
            return out("close", "close")
        case "eval":
            let purpose = clip(activity.value, 70)
            return out(purpose.isEmpty ? "eval_" : "eval", "eval", ["purpose": purpose])
        case "console":
            return out("console", "console")
        default:
            return out("generic", "generic")
        }
    }

    /// Whether a field's label names a secret (no typed text is ever shown for it).
    public static func isSecret(_ label: String) -> Bool {
        return label.range(of: #"парол|password|passcode|pin\b|код|code|cvv|cvc|card number|номер карты|otp|token|secret"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func say(_ template: String, _ language: AgentLanguage, _ fields: [String: String]) -> String {
        let pair = words[template] ?? words["generic"]!
        var text = language == .ru ? pair.ru : pair.en
        for (key, value) in fields {
            text = text.replacingOccurrences(of: "{\(key)}", with: value)
        }
        return text
    }

    /// Whitespace collapsed, trimmed, capped with "…" (`progress._clip`; lengths in code points, as Python counts).
    public static func clip(_ text: String, _ limit: Int) -> String {
        let collapsed = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = collapsed.unicodeScalars
        if scalars.count <= limit {
            return collapsed
        }
        var head = String(String.UnicodeScalarView(scalars.prefix(max(1, limit - 1))))
        while let last = head.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) {
            head.unicodeScalars.removeLast()
        }
        return head + "…"
    }

    /// "dns-shop.ru" from "https://www.dns-shop.ru/catalog/…"; "" when there is no host (`progress.site_of`).
    public static func siteOf(_ url: String) -> String {
        var raw = url.trimmingCharacters(in: .whitespaces)
        if raw.isEmpty {
            return ""
        }
        if !raw.contains("://") {
            raw = "https://" + raw
        }
        guard var host = URLComponents(string: raw)?.host?.lowercased(), !host.isEmpty else {
            return ""
        }
        // In order, without stopping, as the Python does ("www.m.example.com" loses both).
        for prefix in ["www.", "m.", "mobile."] where host.hasPrefix(prefix) && host.filter({ $0 == "." }).count > 1 {
            host = String(host.dropFirst(prefix.count))
        }
        return host
    }
}
