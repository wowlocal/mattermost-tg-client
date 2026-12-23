import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext

// MATTERMOST: Settings › Agent progress (experimental; docs/relay-agent-progress.md §5 and "0.25.4"). An agent's
// progress post is one line (the current step; after the answer the summary «✓ 14 шагов · 2 мин») that expands into
// every step. The person chooses, for a playtest: a live summary (off, rules only, rules + the model) and its cadence,
// the reasoning (hidden, short, full), what happens after the answer and whether the expanded view shows technical
// details. Kept in the account's preferences (`RelayAgentProgressPreferences`): MattermostSync re-renders the chats
// when they change, and the options the plugin reads ride on the person's next post to a bot.

private final class RelayAgentProgressArguments {
    let update: (@escaping (inout RelayAgentProgressPreferences) -> Void) -> Void
    let openAgent: () -> Void

    init(update: @escaping (@escaping (inout RelayAgentProgressPreferences) -> Void) -> Void, openAgent: @escaping () -> Void) {
        self.update = update
        self.openAgent = openAgent
    }
}

/// The «Агент» page (which bot is the agent, the floating otter, the strip, Live Activity; TelegramUI's
/// `relayAgentSettingsController`), set by TelegramUI: SettingsUI cannot reach it directly (docs/relay-otter.md).
public var relayAgentSettingsPageFactory: ((AccountContext) -> ViewController?)?

/// The settings home and search use the same selected agent as the floating sheet.
public enum RelayAgentDestination {
    case agent, models, memory, skills
}

public var relaySelectedAgent: ((AccountContext) -> (id: String, title: String)?)?
public var relayAgentDestinationPage: ((AccountContext, RelayAgentDestination, String?) -> ViewController?)?


/// «Модель агента» (TelegramUI's `relayAgentModelController`), for Settings search; set by TelegramUI as above.
public struct RelayAgentModelPage {
    let isAvailable: (AccountContext) -> Bool
    let make: (AccountContext) -> ViewController?

    public init(isAvailable: @escaping (AccountContext) -> Bool, make: @escaping (AccountContext) -> ViewController?) {
        self.isAvailable = isAvailable
        self.make = make
    }
}
public var relayAgentModelPage: RelayAgentModelPage?

private struct RelayAgentProgressTexts {
    let title: String
    let summaryHeader: String
    let summaryOff: String
    let summaryRules: String
    let summaryModel: String
    let summaryInfo: String
    let cadenceHeader: String
    let cadence5: String
    let cadence10: String
    let reasoningHeader: String
    let reasoningHidden: String
    let reasoningShort: String
    let reasoningFull: String
    let reasoningInfo: String
    let afterHeader: String
    let afterCollapse: String
    let afterRemove: String
    let afterInfo: String
    let details: String
    let detailsInfo: String

    init(russian: Bool) {
        if russian {
            self.title = "Ход работы агентов"
            self.summaryHeader = "КРАТКАЯ СВОДКА НА ХОДУ"
            self.summaryOff = "Выключена"
            self.summaryRules = "Только правила"
            self.summaryModel = "Правила + модель"
            self.summaryInfo = "Каждые несколько секунд строка агента говорит простыми словами, что он делает сейчас. «Правила» бесплатны и мгновенны; «Правила + модель» спрашивают модель бота, когда правила не уверены. Меняется со следующего сообщения боту."
            self.cadenceHeader = "КАК ЧАСТО"
            self.cadence5 = "Каждые 5 с"
            self.cadence10 = "Каждые 10 с"
            self.reasoningHeader = "РАССУЖДЕНИЯ"
            self.reasoningHidden = "Скрыты"
            self.reasoningShort = "Кратко"
            self.reasoningFull = "Полностью"
            self.reasoningInfo = "Рассуждения модели в развёрнутом списке шагов, если бот их присылает: по одной фразе или целиком."
            self.afterHeader = "ПОСЛЕ ОТВЕТА"
            self.afterCollapse = "Свернуть в «✓ N шагов · M мин»"
            self.afterRemove = "Убрать"
            self.afterInfo = "Пока агент работает, в чате видна одна строка; нажмите на неё, чтобы увидеть все шаги."
            self.details = "Технические детали"
            self.detailsInfo = "Под каждым шагом в развёрнутом списке — инструмент и его параметры."
        } else {
            self.title = "Agent Progress"
            self.summaryHeader = "LIVE SUMMARY"
            self.summaryOff = "Off"
            self.summaryRules = "Rules Only"
            self.summaryModel = "Rules + LLM Fallback"
            self.summaryInfo = "Every few seconds the agent's line says in plain words what it is doing. Rules are free and instant; Rules + LLM asks the bot's model when the rules are unsure. Applies from your next message to a bot."
            self.cadenceHeader = "SUMMARY CADENCE"
            self.cadence5 = "Every 5 s"
            self.cadence10 = "Every 10 s"
            self.reasoningHeader = "REASONING"
            self.reasoningHidden = "Hidden"
            self.reasoningShort = "Short"
            self.reasoningFull = "Full"
            self.reasoningInfo = "The model's reasoning in the expanded list of steps, when the bot sends it: a sentence each, or all of it."
            self.afterHeader = "AFTER THE ANSWER"
            self.afterCollapse = "Collapse to “✓ N steps · M min”"
            self.afterRemove = "Remove"
            self.afterInfo = "While an agent works, the chat shows one line; tap it to see every step."
            self.details = "Technical Details"
            self.detailsInfo = "Under each step in the expanded list: the tool and its arguments."
        }
    }
}

private enum RelayAgentProgressEntry: ItemListNodeEntry {
    case header(Int32, Int32, String)
    case choice(Int32, Int32, String, Bool, String, String)  // section, id, title, checked, option, value
    case info(Int32, Int32, String)
    case details(String, Bool)
    case agent(String, String)

    var section: ItemListSectionId {
        switch self {
        case let .header(section, _, _), let .choice(section, _, _, _, _, _), let .info(section, _, _):
            return section
        case .details:
            return 4
        case .agent:
            return 5
        }
    }

    var stableId: Int32 {
        switch self {
        case let .header(_, id, _), let .choice(_, id, _, _, _, _), let .info(_, id, _):
            return id
        case .details:
            return 400
        case .agent:
            return 500
        }
    }

    static func <(lhs: RelayAgentProgressEntry, rhs: RelayAgentProgressEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func ==(lhs: RelayAgentProgressEntry, rhs: RelayAgentProgressEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.header(a1, a2, a3), .header(b1, b2, b3)), let (.info(a1, a2, a3), .info(b1, b2, b3)):
            return a1 == b1 && a2 == b2 && a3 == b3
        case let (.choice(a1, a2, a3, a4, a5, a6), .choice(b1, b2, b3, b4, b5, b6)):
            return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4 && a5 == b5 && a6 == b6
        case let (.agent(a1, a2), .agent(b1, b2)):
            return a1 == b1 && a2 == b2
        case let (.details(a1, a2), .details(b1, b2)):
            return a1 == b1 && a2 == b2
        default:
            return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayAgentProgressArguments
        switch self {
        case let .header(_, _, text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .choice(_, _, title, checked, option, value):
            return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: title, style: .left, checked: checked, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.update { preferences in
                    switch option {
                    case "summary":
                        preferences.liveSummary = value
                    case "cadence":
                        preferences.summaryCadence = Int32(value)
                    case "reasoning":
                        preferences.reasoningMode = value
                        preferences.showReasoning = value != "hidden"
                    case "after":
                        preferences.keepAfterAnswer = value == "collapse"
                    default:
                        break
                    }
                }
            })
        case let .info(_, _, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .agent(title, label):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: title, label: label, sectionId: self.section, style: .blocks, action: {
                arguments.openAgent()
            })
        case let .details(title, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: title, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.update { $0.showDetails = value }
            })
        }
    }
}

public func relayAgentProgressController(context: AccountContext) -> ViewController {
    let key = RelayAgentProgressPreferences.key
    var pushImpl: ((ViewController) -> Void)?
    let arguments = RelayAgentProgressArguments(update: { f in
        let _ = context.engine.preferences.update(id: key, { entry in
            var preferences = entry?.get(RelayAgentProgressPreferences.self) ?? RelayAgentProgressPreferences()
            f(&preferences)
            // The plugin keeps the newest change per person (another device's older choice never undoes it).
            preferences.changedAt = Int64(Date().timeIntervalSince1970 * 1000)
            return EnginePreferencesEntry(preferences)
        }).start()
    }, openAgent: {
        if let page = relayAgentSettingsPageFactory?(context) {
            pushImpl?(page)
        }
    })
    let preferences = context.engine.data.subscribe(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: key))
    |> map { entry -> RelayAgentProgressPreferences in
        return entry?.get(RelayAgentProgressPreferences.self) ?? RelayAgentProgressPreferences()
    }

    let signal = combineLatest(context.sharedContext.presentationData, preferences)
    |> map { presentationData, preferences -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let relayLanguage = presentationData.strings.baseLanguageCode.lowercased()
        let texts = RelayAgentProgressTexts(russian: relayLanguage == "ru" || relayLanguage.hasPrefix("ru-") || relayLanguage.hasPrefix("ru_"))
        let summary = preferences.effectiveLiveSummary
        let cadence = preferences.effectiveCadence
        let reasoning = preferences.effectiveReasoningMode
        let keep = preferences.keepAfterAnswer ?? true
        var entries: [RelayAgentProgressEntry] = [
            .header(0, 0, texts.summaryHeader),
            .choice(0, 1, texts.summaryOff, summary == "off", "summary", "off"),
            .choice(0, 2, texts.summaryRules, summary == "rules", "summary", "rules"),
            .choice(0, 3, texts.summaryModel, summary == "llm", "summary", "llm"),
            .info(0, 4, texts.summaryInfo),
        ]
        if summary != "off" {
            entries += [
                .header(1, 100, texts.cadenceHeader),
                .choice(1, 101, texts.cadence5, cadence == 5, "cadence", "5"),
                .choice(1, 102, texts.cadence10, cadence == 10, "cadence", "10"),
            ]
        }
        entries += [
            .header(2, 200, texts.reasoningHeader),
            .choice(2, 201, texts.reasoningHidden, reasoning == "hidden", "reasoning", "hidden"),
            .choice(2, 202, texts.reasoningShort, reasoning == "short", "reasoning", "short"),
            .choice(2, 203, texts.reasoningFull, reasoning == "full", "reasoning", "full"),
            .info(2, 204, texts.reasoningInfo),
            .header(3, 300, texts.afterHeader),
            .choice(3, 301, texts.afterCollapse, keep, "after", "collapse"),
            .choice(3, 302, texts.afterRemove, !keep, "after", "remove"),
            .info(3, 303, texts.afterInfo),
            .details(texts.details, preferences.showDetails ?? true),
            .info(4, 401, texts.detailsInfo),
        ]
        if relayAgentSettingsPageFactory != nil {
            // The agent's own page: the bot, the floating otter, the strip, Live Activity.
            let ru = texts.title == "Ход работы агентов"
            entries.append(.agent(ru ? "Агент" : "Agent", ru ? "Выдра, строка, Live Activity" : "Otter, Strip, Live Activity"))
        }
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(texts.title), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks)
        return (controllerState, (listState, arguments))
    }
    let controller = ItemListController(context: context, state: signal, tabBarItem: nil)
    pushImpl = { [weak controller] page in
        controller?.push(page)
    }
    return controller
}
