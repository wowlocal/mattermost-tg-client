import Foundation

/// The language of the agent's chrome (docs/relay-browser-v2.md, D1): the conversation's, not the system's.
public enum AgentLanguage: String, Hashable, Sendable, CaseIterable {
    case ru
    case en

    /// "ru" or "en" from the letters of a text, nil when it has too few to tell. The same rule as the Hermes plugin's
    /// `progress.detect_lang`: brand and site names are Latin in any language, so three Cyrillic letters decide.
    public static func detect(_ text: String?) -> AgentLanguage? {
        guard var body = text, !body.isEmpty else {
            return nil
        }
        if body.range(of: #"^\s*\[(relay_browser|relay_widget|relay_task|relay_app|relay_hub|relay_agent)\]"#, options: .regularExpression) != nil {
            return nil
        }
        body = body.replacingOccurrences(of: #"https?://\S+|`[^`]*`"#, with: " ", options: .regularExpression)
        var cyrillic = 0
        var latin = 0
        for scalar in body.unicodeScalars {
            switch scalar.value {
            case 0x0410 ... 0x044F, 0x0401, 0x0451, 0x0406, 0x0456, 0x0407, 0x0457, 0x0404, 0x0454, 0x0490, 0x0491:
                cyrillic += 1
            case 0x41 ... 0x5A, 0x61 ... 0x7A:
                latin += 1
            default:
                break
            }
        }
        if cyrillic >= 3 {
            return .ru
        }
        return latin >= 3 ? .en : nil
    }

    /// A name (a task's title: "RTX 5070", "DNS · корзина") tells Russian by its Cyrillic letters, never English:
    /// brands and sites are Latin in any language.
    public static func detectName(_ text: String?) -> AgentLanguage? {
        return AgentLanguage.detect(text) == .ru ? .ru : nil
    }

    /// The first that answers: the bot's own `relay_progress.lang`, the letters of the task's texts (the hand-over
    /// message first), the person's last conversation language, the device's first preferred language.
    public static func resolve(progressLang: String?, texts: [String?], remembered: AgentLanguage?, preferredLanguages: [String]) -> AgentLanguage {
        if let progressLang, let language = AgentLanguage(rawValue: progressLang) {
            return language
        }
        for text in texts {
            if let language = AgentLanguage.detect(text) {
                return language
            }
        }
        if let remembered {
            return remembered
        }
        return AgentLanguage.device(preferredLanguages)
    }

    /// ru when the device's first preferred language is Russian, else en.
    public static func device(_ preferredLanguages: [String]) -> AgentLanguage {
        guard let first = preferredLanguages.first?.lowercased() else {
            return .en
        }
        for prefix in ["ru"] where first == prefix || first.hasPrefix(prefix + "-") || first.hasPrefix(prefix + "_") {
            return .ru
        }
        return .en
    }
}
