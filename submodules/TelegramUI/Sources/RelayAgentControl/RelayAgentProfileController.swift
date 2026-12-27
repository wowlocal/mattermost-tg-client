import Foundation
import UIKit
import AccountContext
import Display
import ItemListUI
import MattermostSync
import PresentationDataUtils
import RelayBrowserKit
import SwiftSignalKit
import TelegramPresentationData

// Both screens are bound to the bot that was selected when they opened.
// Memory entries and searches are held only by this screen, never in account preferences.
private struct ProfilePageState: Equatable {
    var loading = true
    var error: String?
    var pending: String?
    var query = ""
    var groups: [RelayAgentProfile.Memory] = []
    var skills: [RelayAgentProfile.Skill] = []
}

private final class ProfileActions {
    var filter: (String) -> Void = { _ in }
    var set: (String, Bool) -> Void = { _, _ in }
    var reload: () -> Void = {}
}

private struct ProfileRow: ItemListNodeEntry {
    enum Content: Equatable {
        case heading(String)
        case info(String)
        case search(String, String)
        case memory(String)
        case skill(RelayAgentProfile.Skill, String, Bool)
        case retry(String)
    }

    let section: ItemListSectionId
    let stableId: Int
    let content: Content

    static func < (lhs: ProfileRow, rhs: ProfileRow) -> Bool { lhs.stableId < rhs.stableId }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! ProfileActions
        switch self.content {
        case let .heading(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .search(query, placeholder):
            return ItemListSingleLineInputItem(presentationData: presentationData, title: NSAttributedString(string: ""),
                text: query, placeholder: placeholder, type: .regular(capitalization: false, autocorrection: false),
                returnKeyType: .search, clearType: .onFocus, sectionId: self.section,
                textUpdated: actions.filter, action: { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) })
        case let .info(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .memory(text):
            return ItemListTextWithLabelItem(presentationData: presentationData, label: "", text: text, style: .blocks,
                enabledEntityTypes: [], multiline: true, sectionId: self.section, action: nil)
        case let .skill(skill, detail, ready):
            let title = skill.title.prefix(1).uppercased() + skill.title.dropFirst()
            return ItemListSwitchItem(presentationData: presentationData, title: title, text: detail, value: skill.enabled,
                enabled: ready && skill.locked == nil, displayLocked: skill.locked != nil, maximumNumberOfLines: 2,
                sectionId: self.section, style: .blocks, updated: { actions.set(skill.id, $0) }, action: { actions.set(skill.id, !skill.enabled) })
        case let .retry(text):
            return ItemListActionItem(presentationData: presentationData, title: text, kind: .generic,
                alignment: .natural, sectionId: self.section, style: .blocks, action: actions.reload)
        }
    }
}

private func profileRows(_ state: ProfilePageState, memory: Bool, botName: String, ru: Bool) -> [ProfileRow] {
    var rows: [ProfileRow] = []
    func add(_ section: Int, _ id: Int, _ content: ProfileRow.Content) {
        rows.append(ProfileRow(section: ItemListSectionId(section), stableId: id, content: content))
    }
    if state.loading && state.groups.isEmpty && state.skills.isEmpty {
        add(0, 0, .info(ru ? "Получаем данные от агента…" : "Loading from the agent…"))
        return rows
    }
    if let error = state.error {
        add(0, 0, .info(error))
        add(0, 1, .retry(ru ? "Обновить" : "Reload"))
        if state.groups.isEmpty && state.skills.isEmpty { return rows }
    }
    if memory {
        add(1, 10, .info(ru ? "Долговременные записи агента «\(botName)». Сначала показаны последние добавленные." : "Long-term notes from \(botName), most recently added first."))
        for (index, group) in state.groups.enumerated() {
            let title = group.id == "user" ? (ru ? "О вас" : "About you") : (ru ? "Заметки агента" : "Agent notes")
            let section = 2 + index
            let offset = 100 + index * 1_000_000
            add(section, offset, .heading(title.uppercased() + "  ·  \(group.entries.count)"))
            if !group.enabled {
                add(section, offset + 1, .info(ru ? "Этот раздел памяти отключён." : "This part of memory is turned off."))
            } else if group.entries.isEmpty {
                add(section, offset + 1, .info(ru ? "Пока нет записей." : "No notes yet."))
            } else {
                for (i, text) in group.entries.enumerated() { add(section, offset + 2 + i, .memory(text)) }
            }
        }
        return rows
    }
    let count = state.skills.filter(\.enabled).count
    add(1, 10, .search(state.query, ru ? "Поиск по навыкам" : "Search skills"))
    add(1, 11, .info(ru ? "Изменения действуют в Relay для всех чатов с агентом «\(botName)»." : "Changes apply to all Relay chats with \(botName)."))
    add(2, 20, .heading(ru ? "ВКЛЮЧЕНО  ·  \(count) ИЗ \(state.skills.count)" : "ENABLED  ·  \(count) OF \(state.skills.count)"))
    var visible = 0
    for (i, skill) in state.skills.enumerated() where RelayAgentProfile.matches(state.query, skill.id, skill.title, skill.category, skill.description) {
        let detail: String
        switch skill.locked {
        case "essential"?: detail = ru ? "Обязательный навык Hermes" : "Required by Hermes"
        case .some: detail = ru ? "Отключён в настройках Hermes" : "Disabled in Hermes settings"
        case nil: detail = skill.description.isEmpty ? skill.category : skill.description
        }
        add(2, 100 + i, .skill(skill, detail, state.pending == nil && !state.loading))
        visible += 1
    }
    if visible == 0 {
        add(2, 21, .info(state.skills.isEmpty ? (ru ? "У агента пока нет навыков." : "This agent has no skills yet.") : (ru ? "Навыки не найдены." : "No matching skills.")))
    }
    return rows
}

@MainActor
func relayAgentProfileController(context: AccountContext, bot: RelayAgentBotChat, memory: Bool) -> ViewController {
    let ru = RelayAgentControl.lang(context) == "ru"
    let title = memory ? (ru ? "Память" : "Memory") : (ru ? "Навыки" : "Skills")
    let initial = ProfilePageState()
    let values = ValuePromise(initial, ignoreRepeated: true)
    var state = initial
    func publish() { values.set(state) }
    let actions = ProfileActions()
    var serial = 0
    func fetch() {
        guard state.pending == nil else { return }
        serial += 1
        let request = serial
        state.loading = true
        state.error = nil
        publish()
        Task { @MainActor in
            let result = await RelayAgentSettingsClient.call(context: context, bot: bot, op: memory ? "memory" : "skills", args: [:])
            guard request == serial else { return }
            state.loading = false
            state.groups = []
            state.skills = []
            switch result {
            case let .success(data):
                if memory, let groups = RelayAgentProfile.memory(data) {
                    state.groups = groups
                } else if !memory, let rows = RelayAgentProfile.skills(data) {
                    state.skills = rows
                } else {
                    state.error = ru ? "Обновите плагин агента." : "Update the agent’s plugin."
                }
            case .failure(.forbidden):
                state.error = ru ? "Этот раздел доступен только владельцу личного агента." : "Only the owner of a personal agent can open this section."
            case .failure(.oldServer):
                state.error = ru ? "Нужно обновить сервер Relay." : "Update the Relay server."
            case .failure:
                state.error = ru ? "Нет ответа от агента. Попробуйте ещё раз." : "No response from the agent. Please try again."
            }
            publish()
        }
    }
    actions.reload = { fetch() }
    actions.filter = { text in
        state.query = text
        publish()
    }
    actions.set = { id, enabled in
        guard state.pending == nil, !state.loading, let i = state.skills.firstIndex(where: { $0.id == id }),
              state.skills[i].locked == nil, state.skills[i].enabled != enabled else { return }
        let before = state.skills[i]
        var change = before
        change.enabled = enabled
        state.pending = id
        state.error = nil
        state.skills[i] = change
        publish()
        Task { @MainActor in
            let result = await RelayAgentSettingsClient.call(context: context, bot: bot, op: "set_skill", args: change.update)
            guard state.pending == id else { return }
            state.pending = nil
            if case let .success(reply) = result, change.acknowledged(reply) {
                publish()
            } else {
                state.skills[i] = before
                state.error = ru ? "Агент не подтвердил изменение. Обновите список навыков." : "Change unconfirmed. Reload the skill list."
                publish()
                if case .failure(.pending) = result { fetch() }
            }
        }
    }
    let signal = combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, values.get())
    |> map { presentation, value -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let data = ItemListPresentationData(presentation)
        let button = value.loading || value.pending != nil
            ? ItemListNavigationButton(content: .none, style: .activity, enabled: true, action: {})
            : ItemListNavigationButton(content: .text(ru ? "Обновить" : "Refresh"), style: .regular, enabled: true, action: actions.reload)
        let bar = ItemListControllerState(presentationData: data, title: .text(title), leftNavigationButton: nil, rightNavigationButton: button, backNavigationButton: ItemListBackButton(title: presentation.strings.Common_Back))
        let list = ItemListNodeState(presentationData: data, entries: profileRows(value, memory: memory, botName: bot.title, ru: ru), style: .blocks, animateChanges: false)
        return (bar, (list, actions))
    }
    let controller = ItemListController(context: context, state: signal)
    controller.view.accessibilityIdentifier = memory ? "relay-agent-memory" : "relay-agent-skills"
    fetch()
    return controller
}
