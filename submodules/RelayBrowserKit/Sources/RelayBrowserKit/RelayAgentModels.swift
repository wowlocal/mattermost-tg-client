import Foundation

// The agent's model and provider (docs/relay-agent-models.md): what the bot's Hermes reports for Settings › Агент ›
// Модель агента (POST /v2/agent-settings op get, server plugin 0.27.0, Hermes relay_browser 0.37.0), and the words the
// page shows for it. Foundation only: the same JSON and words on Android (org.telegram.relay.agent.RelayAgentModels).

public struct RelayAgentModelRoute: Equatable {
    public let provider: String
    public let model: String
    public let providerName: String

    public init(provider: String, model: String, providerName: String = "") {
        self.provider = provider
        self.model = model
        self.providerName = providerName
    }

    public init?(_ object: Any?) {
        guard let dict = object as? [String: Any], let model = dict["model"] as? String, !model.isEmpty else {
            return nil
        }
        self.provider = dict["provider"] as? String ?? ""
        self.model = model
        self.providerName = dict["provider_name"] as? String ?? ""
    }

    /// The body's `value` for a set.
    public var json: [String: Any] {
        return ["provider": self.provider, "model": self.model]
    }

    public func same(_ other: RelayAgentModelRoute?) -> Bool {
        guard let other else {
            return false
        }
        return self.model == other.model && (self.provider.isEmpty || other.provider.isEmpty || self.provider == other.provider)
    }
}

public struct RelayAgentModel: Equatable {
    public enum Price: String {
        case free
        case low = "$"
        case medium = "$$"
        case high = "$$$"
    }

    public let id: String
    public let title: String?
    public let context: Int?
    /// nil: unknown.
    public let tools: Bool?
    public let reasoning: Bool
    public let vision: Bool
    public let price: Price?

    public init(id: String, title: String? = nil, context: Int? = nil, tools: Bool? = nil, reasoning: Bool = false, vision: Bool = false, price: Price? = nil) {
        self.id = id
        self.title = title
        self.context = context
        self.tools = tools
        self.reasoning = reasoning
        self.vision = vision
        self.price = price
    }

    public init?(_ object: Any?) {
        guard let dict = object as? [String: Any], let id = dict["id"] as? String, !id.isEmpty else {
            return nil
        }
        self.id = id
        self.title = (dict["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.context = (dict["context"] as? NSNumber)?.intValue
        self.tools = dict["tools"] as? Bool
        self.reasoning = dict["reasoning"] as? Bool ?? false
        self.vision = dict["vision"] as? Bool ?? false
        self.price = (dict["price"] as? String).flatMap(Price.init(rawValue:))
    }

    /// The row's title: the catalog's name, else the id without its vendor («GigaChat/GigaChat-4-708B-A41» →
    /// «GigaChat-4-708B-A41»).
    public var displayTitle: String {
        if let title {
            return title
        }
        if let slash = self.id.lastIndex(of: "/"), self.id.index(after: slash) < self.id.endIndex {
            return String(self.id[self.id.index(after: slash)...])
        }
        return self.id
    }

    /// «1M контекст · инструменты · бесплатно»; «200K context · no tools · $$».
    public func subtitle(russian: Bool) -> String {
        var parts: [String] = []
        if let context, context > 0 {
            parts.append(RelayAgentModel.contextLabel(context) + (russian ? " контекст" : " context"))
        }
        switch self.tools {
        case true?:
            parts.append(russian ? "инструменты" : "tools")
        case false?:
            parts.append(russian ? "без инструментов" : "no tools")
        case nil:
            break
        }
        // The price before the capabilities: a narrow row cuts the end off.
        if let price {
            switch price {
            case .free:
                parts.append(russian ? "бесплатно" : "free")
            default:
                parts.append(price.rawValue)
            }
        }
        if self.reasoning {
            parts.append(russian ? "рассуждения" : "reasoning")
        }
        if self.vision {
            parts.append(russian ? "изображения" : "vision")
        }
        return parts.joined(separator: " · ")
    }

    /// 1000000 → «1M», 262144 → «262K», 131072 → «131K», 8192 → «8K».
    public static func contextLabel(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let value = Double(tokens) / 1_000_000.0
            let rounded = (value * 10.0).rounded() / 10.0
            return (rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)) + "M"
        }
        return String(max(1, Int((Double(tokens) / 1000.0).rounded()))) + "K"
    }
}

public struct RelayAgentModelProvider: Equatable {
    public let id: String
    public let name: String
    public let models: [RelayAgentModel]
    public let total: Int

    public init?(_ object: Any?) {
        guard let dict = object as? [String: Any], let id = dict["id"] as? String, !id.isEmpty else {
            return nil
        }
        self.id = id
        self.name = (dict["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        self.models = (dict["models"] as? [Any] ?? []).compactMap(RelayAgentModel.init)
        self.total = (dict["total"] as? NSNumber)?.intValue ?? self.models.count
    }
}

/// The agent's `agent.model` setting as its Hermes reports it.
public struct RelayAgentModelSetting: Equatable {
    public enum Scope: String {
        case defaultScope = "default"
        case chat
    }

    public let defaultRoute: RelayAgentModelRoute?
    /// This chat's own model (nil: it follows the default).
    public let chatRoute: RelayAgentModelRoute?
    public let chatAvailable: Bool
    public let providers: [RelayAgentModelProvider]
    /// The model the chat's live agent runs on right now (may differ until the next message).
    public let running: String?
    /// Opened from a chat the agent has no conversation in yet (`no_session`): «Для этого чата» is shown disabled.
    public let chatUnavailable: String?

    public init(defaultRoute: RelayAgentModelRoute?, chatRoute: RelayAgentModelRoute?, chatAvailable: Bool, providers: [RelayAgentModelProvider], running: String? = nil, chatUnavailable: String? = nil) {
        self.defaultRoute = defaultRoute
        self.chatRoute = chatRoute
        self.chatAvailable = chatAvailable
        self.providers = providers
        self.running = running
        self.chatUnavailable = chatUnavailable
    }

    public func with(defaultRoute: RelayAgentModelRoute?) -> RelayAgentModelSetting {
        return RelayAgentModelSetting(defaultRoute: defaultRoute, chatRoute: self.chatRoute, chatAvailable: self.chatAvailable, providers: self.providers, running: self.running, chatUnavailable: self.chatUnavailable)
    }

    public func with(chatRoute: RelayAgentModelRoute?) -> RelayAgentModelSetting {
        return RelayAgentModelSetting(defaultRoute: self.defaultRoute, chatRoute: chatRoute, chatAvailable: self.chatAvailable, providers: self.providers, running: self.running, chatUnavailable: self.chatUnavailable)
    }

    /// From the `get` answer: `{ok, settings: [{id: "agent.model", ...}]}` (also accepts the setting itself).
    public init?(answer: [String: Any]) {
        let settings = answer["settings"] as? [Any] ?? [answer]
        guard let setting = settings.compactMap({ $0 as? [String: Any] }).first(where: { ($0["id"] as? String) == "agent.model" }) else {
            return nil
        }
        self.defaultRoute = RelayAgentModelRoute(setting["default"])
        self.chatRoute = RelayAgentModelRoute(setting["chat"])
        self.chatAvailable = setting["chat_available"] as? Bool ?? false
        self.providers = (setting["providers"] as? [Any] ?? []).compactMap(RelayAgentModelProvider.init)
        self.running = (setting["running"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.chatUnavailable = (setting["chat_unavailable"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The model this chat runs on: its own, else the default.
    public var effective: RelayAgentModelRoute? {
        return self.chatRoute ?? self.defaultRoute
    }

    /// The route the checkmark is on in a scope.
    public func checked(scope: Scope) -> RelayAgentModelRoute? {
        switch scope {
        case .defaultScope:
            return self.defaultRoute
        case .chat:
            return self.effective
        }
    }

    public func model(_ route: RelayAgentModelRoute?) -> RelayAgentModel? {
        guard let route else {
            return nil
        }
        let providers = self.providers.filter { route.provider.isEmpty || $0.id == route.provider }
        return providers.lazy.compactMap({ $0.models.first(where: { $0.id == route.model }) }).first
    }

    public func providerName(_ id: String) -> String {
        return self.providers.first(where: { $0.id == id })?.name ?? id
    }

    /// «GigaChat-4-708B-A41 · Cloud.ru»: the row label and the toast's text.
    public func label(_ route: RelayAgentModelRoute?) -> String {
        guard let route else {
            return ""
        }
        let title = self.model(route)?.displayTitle ?? RelayAgentModel(id: route.model).displayTitle
        let provider = !route.providerName.isEmpty ? route.providerName : self.providerName(route.provider)
        return provider.isEmpty ? title : title + " · " + provider
    }
}

/// The page's and toast's words.
public enum RelayAgentModelTexts {
    public static func title(russian: Bool) -> String { russian ? "Модель агента" : "Agent Model" }
    public static func scopeHeader(russian: Bool) -> String { russian ? "ПРИМЕНИТЬ" : "APPLY TO" }
    public static func scopeDefault(russian: Bool) -> String { russian ? "По умолчанию" : "Default" }
    public static func scopeDefaultSubtitle(russian: Bool) -> String { russian ? "Во всех чатах с агентом" : "Every chat with the agent" }
    public static func scopeChat(russian: Bool) -> String { russian ? "Для этого чата" : "This Chat" }
    public static func scopeChatSubtitle(russian: Bool) -> String { russian ? "Только в этой теме" : "Only in this topic" }
    public static func resetChat(russian: Bool) -> String { russian ? "Как по умолчанию" : "Use Default" }
    public static func chatUnavailable(russian: Bool) -> String {
        russian ? "Чтобы выбрать модель только для этого чата, сначала напишите агенту здесь." : "To pick a model for this chat only, write to the agent here first."
    }
    public static func footer(russian: Bool) -> String {
        russian ? "Агент переключится на выбранную модель со следующего сообщения. Список — из провайдеров, настроенных у агента."
            : "The agent switches to the chosen model from your next message. The list comes from the providers set up for the agent."
    }
    public static func chatFooter(russian: Bool, defaultLabel: String) -> String {
        russian ? "В остальных чатах — модель по умолчанию: \(defaultLabel)." : "Other chats use the default: \(defaultLabel)."
    }
    public static func loading(russian: Bool) -> String { russian ? "Загрузка…" : "Loading…" }
    public static func unavailable(russian: Bool) -> String {
        russian ? "Агент сейчас недоступен: его компьютер выключен или спит. Попробуйте позже." : "The agent is not reachable right now: its computer is off or asleep. Try again later."
    }
    public static func forbidden(russian: Bool) -> String {
        russian ? "Менять модель этого агента может только его владелец." : "Only the agent's owner can change its model."
    }
    public static func oldServer(russian: Bool) -> String {
        russian ? "Сервер ещё не умеет менять модель агента: нужен плагин Relay 0.27 или новее." : "The server cannot change the agent's model yet: it needs the Relay plugin 0.27 or later."
    }
    public static func failed(russian: Bool) -> String { russian ? "Не удалось сменить модель" : "Could not change the model" }
    public static func pending(russian: Bool) -> String {
        russian ? "Агент ещё не ответил: модель может смениться чуть позже." : "The agent has not answered yet: the model may still change in a moment."
    }
    public static func toast(russian: Bool, label: String, chat: Bool) -> String {
        russian ? (chat ? "Модель в этом чате: \(label)" : "Модель агента: \(label)") : (chat ? "Model in this chat: \(label)" : "Agent model: \(label)")
    }
    public static func toastReset(russian: Bool, label: String) -> String {
        russian ? "Этот чат снова на модели по умолчанию: \(label)" : "This chat is back on the default: \(label)"
    }
    public static func undo(russian: Bool) -> String { russian ? "Отменить" : "Undo" }
    public static func more(russian: Bool, count: Int) -> String { russian ? "и ещё \(count)" : "and \(count) more" }
}
