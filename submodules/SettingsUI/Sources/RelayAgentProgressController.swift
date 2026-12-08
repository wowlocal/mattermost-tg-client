import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext

// MATTERMOST: Settings › Agent progress (docs/relay-agent-progress.md §5). An agent's progress post is one line (the
// current step; after the answer the summary «✓ 14 шагов · 2 мин») that expands into every step. The person chooses
// whether the expanded history shows the model's reasoning and whether the steps stay after the answer. Kept in the
// account's preferences (`RelayAgentProgressPreferences`); MattermostSync re-renders the chats when they change.

private final class RelayAgentProgressArguments {
    let toggleReasoning: (Bool) -> Void
    let toggleKeep: (Bool) -> Void

    init(toggleReasoning: @escaping (Bool) -> Void, toggleKeep: @escaping (Bool) -> Void) {
        self.toggleReasoning = toggleReasoning
        self.toggleKeep = toggleKeep
    }
}

private struct RelayAgentProgressTexts {
    let title: String
    let keep: String
    let keepInfo: String
    let reasoning: String
    let reasoningInfo: String

    init(russian: Bool) {
        if russian {
            self.title = "Ход работы агентов"
            self.keep = "Оставлять шаги после ответа"
            self.keepInfo = "Пока агент работает, в чате видна одна строка: что он делает сейчас. Нажмите на неё, чтобы увидеть все шаги. После ответа строка сворачивается в итог («✓ 14 шагов · 2 мин»); если выключить, шаги исчезают."
            self.reasoning = "Показывать рассуждения"
            self.reasoningInfo = "В развёрнутом списке шагов — ещё и рассуждения модели, если агент их присылает."
        } else {
            self.title = "Agent progress"
            self.keep = "Keep Steps After the Answer"
            self.keepInfo = "While an agent works, the chat shows one line: what it is doing now. Tap it to see every step. After the answer the line collapses to a summary (“✓ 14 steps · 2 min”); turn this off to remove the steps instead."
            self.reasoning = "Show Reasoning"
            self.reasoningInfo = "The expanded list of steps also shows the model's reasoning, when the agent sends it."
        }
    }
}

private enum RelayAgentProgressEntry: ItemListNodeEntry {
    case keep(String, Bool)
    case keepInfo(String)
    case reasoning(String, Bool)
    case reasoningInfo(String)

    var section: ItemListSectionId {
        switch self {
        case .keep, .keepInfo:
            return 0
        case .reasoning, .reasoningInfo:
            return 1
        }
    }

    var stableId: Int32 {
        switch self {
        case .keep:
            return 0
        case .keepInfo:
            return 1
        case .reasoning:
            return 2
        case .reasoningInfo:
            return 3
        }
    }

    static func <(lhs: RelayAgentProgressEntry, rhs: RelayAgentProgressEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func ==(lhs: RelayAgentProgressEntry, rhs: RelayAgentProgressEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.keep(a1, a2), .keep(b1, b2)), let (.reasoning(a1, a2), .reasoning(b1, b2)):
            return a1 == b1 && a2 == b2
        case let (.keepInfo(a), .keepInfo(b)), let (.reasoningInfo(a), .reasoningInfo(b)):
            return a == b
        default:
            return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayAgentProgressArguments
        switch self {
        case let .keep(title, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: title, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleKeep(value)
            })
        case let .reasoning(title, value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: title, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleReasoning(value)
            })
        case let .keepInfo(text), let .reasoningInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

public func relayAgentProgressController(context: AccountContext) -> ViewController {
    let key = RelayAgentProgressPreferences.key
    let update: (@escaping (inout RelayAgentProgressPreferences) -> Void) -> Void = { f in
        let _ = context.engine.preferences.update(id: key, { entry in
            var preferences = entry?.get(RelayAgentProgressPreferences.self) ?? RelayAgentProgressPreferences()
            f(&preferences)
            return EnginePreferencesEntry(preferences)
        }).start()
    }
    let arguments = RelayAgentProgressArguments(toggleReasoning: { value in
        update { $0.showReasoning = value }
    }, toggleKeep: { value in
        update { $0.keepAfterAnswer = value }
    })
    let preferences = context.engine.data.subscribe(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: key))
    |> map { entry -> RelayAgentProgressPreferences in
        return entry?.get(RelayAgentProgressPreferences.self) ?? RelayAgentProgressPreferences()
    }

    let signal = combineLatest(context.sharedContext.presentationData, preferences)
    |> map { presentationData, preferences -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let texts = RelayAgentProgressTexts(russian: presentationData.strings.primaryComponent.languageCode.hasPrefix("ru"))
        let entries: [RelayAgentProgressEntry] = [
            .keep(texts.keep, preferences.keepAfterAnswer ?? true),
            .keepInfo(texts.keepInfo),
            .reasoning(texts.reasoning, preferences.showReasoning),
            .reasoningInfo(texts.reasoningInfo),
        ]
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(texts.title), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks)
        return (controllerState, (listState, arguments))
    }
    return ItemListController(context: context, state: signal, tabBarItem: nil)
}
