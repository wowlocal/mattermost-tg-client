import Foundation
import UIKit
import SwiftSignalKit
import Display
import TelegramCore
import TelegramPresentationData
import AccountContext
import ItemListUI
import PresentationDataUtils
import MattermostSync
import RelayBrowserKit
import UndoUI

// MATTERMOST: Settings › Ход работы агентов › Агент › Модель агента (docs/relay-agent-models.md). The agent's own
// model and provider, read from and changed through its Hermes (server plugin 0.27.0: POST /v2/agent-settings; Hermes
// relay_browser 0.37.0 applies it with Hermes's own /model mechanism). Telegram's list page: a scope section when the
// page is opened from a chat («По умолчанию» / «Для этого чата»), one section per provider with its models (a
// checkmark on the current one, context · tools · price under the name), a pick applies at once with an Undo toast.

/// One request to the bot's Hermes through the plugin: the answer's `result` object, or an error code.
@MainActor
enum RelayAgentSettingsClient {
    enum Failure: Error, Equatable {
        case unavailable
        case forbidden
        case oldServer
        /// The agent had not answered when Relay stopped waiting: it may still apply (the page reads it again).
        case pending
        case failed(String)
    }

    static func call(context: AccountContext, bot: RelayAgentBotChat, op: String, args: [String: Any]) async -> Result<[String: Any], Failure> {
        let id = UUID().uuidString.lowercased()
        let body: [String: Any] = ["id": id, "channel_id": bot.channelId, "bot_id": bot.botUserId, "op": op, "args": args]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure(.failed("bad_request"))
        }
        var response = await MattermostSync.agentBrowserRequest(accountId: context.account.id, method: "POST", path: "v2/agent-settings?wait=20", body: data, timeout: 30.0)
        // A request still running after the plugin's wait (a cold model list): wait for it again, never send it twice.
        var polls = 0
        while let current = response, current.status == 202, polls < 2 {
            polls += 1
            response = await MattermostSync.agentBrowserRequest(accountId: context.account.id, method: "GET", path: "v2/agent-settings/\(id)?wait=20", body: nil, timeout: 30.0)
        }
        guard let response else {
            return .failure(.unavailable)
        }
        let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        switch response.status {
        case 200:
            break
        case 202:
            return .failure(.pending)
        case 404:
            return .failure(.oldServer)
        case 403:
            return .failure(.forbidden)
        case 503:
            return .failure(.unavailable)
        default:
            return .failure(.failed(object["detail"] as? String ?? object["error"] as? String ?? "HTTP \(response.status)"))
        }
        if let error = object["error"] as? String {
            return .failure(error == "agent_unavailable" ? .unavailable : .failed(object["detail"] as? String ?? error))
        }
        guard let result = object["result"] as? [String: Any] else {
            return .failure(.failed("no result"))
        }
        if result["ok"] as? Bool == false {
            let error = result["error"] as? String ?? "failed"
            return .failure(error == "forbidden" ? .forbidden : .failed(result["detail"] as? String ?? error))
        }
        return .success(result)
    }
}

private struct RelayAgentModelState: Equatable {
    var setting: RelayAgentModelSetting?
    var scope: RelayAgentModelSetting.Scope
    var loading = true
    var applying = false
    var query = ""
    var error: RelayAgentSettingsClient.Failure?
}

private final class RelayAgentModelArguments {
    let selectScope: (RelayAgentModelSetting.Scope) -> Void
    let pick: (String, String) -> Void
    let resetChat: () -> Void
    var search: (String) -> Void = { _ in }

    init(selectScope: @escaping (RelayAgentModelSetting.Scope) -> Void, pick: @escaping (String, String) -> Void, resetChat: @escaping () -> Void) {
        self.selectScope = selectScope
        self.pick = pick
        self.resetChat = resetChat
    }
}

private enum RelayAgentModelEntry: ItemListNodeEntry {
    case scopeHeader(String)
    case scope(Int, String, String, Bool, Bool, RelayAgentModelSetting.Scope)  // index, title, subtitle, checked, enabled, scope
    case resetChat(String)
    case scopeInfo(String)
    case status(String)
    case filter(String, String)
    case current(String, String)
    case providerHeader(Int, String)
    case model(Int, Int, String, String, Bool, String, String)  // provider index, row, title, subtitle, checked, provider id, model id
    case providerInfo(Int, String)
    case footer(Int, String)

    var section: ItemListSectionId {
        switch self {
        case .scopeHeader, .scope, .resetChat, .scopeInfo:
            return 0
        case .status, .filter, .current:
            return 1
        case let .providerHeader(index, _), let .model(index, _, _, _, _, _, _), let .providerInfo(index, _):
            return ItemListSectionId(2 + index)
        case let .footer(count, _):
            return ItemListSectionId(2 + count)
        }
    }

    var stableId: Int {
        switch self {
        case .scopeHeader: return 0
        case let .scope(index, _, _, _, _, _): return 1 + index
        case .resetChat: return 10
        case .scopeInfo: return 11
        case .filter: return 15
        case .current: return 16
        case .status: return 20
        case let .providerHeader(index, _): return 1000 + index * 100000
        case let .model(index, row, _, _, _, _, _): return 1001 + index * 100000 + row
        case let .providerInfo(index, _): return 100999 + index * 100000
        case .footer: return Int.max
        }
    }

    static func < (lhs: RelayAgentModelEntry, rhs: RelayAgentModelEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func == (lhs: RelayAgentModelEntry, rhs: RelayAgentModelEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.filter(a, b), .filter(c, d)), let (.current(a, b), .current(c, d)):
            return a == c && b == d
        case let (.scopeHeader(a), .scopeHeader(b)), let (.resetChat(a), .resetChat(b)), let (.scopeInfo(a), .scopeInfo(b)), let (.status(a), .status(b)):
            return a == b
        case let (.scope(a1, a2, a3, a4, a5, a6), .scope(b1, b2, b3, b4, b5, b6)):
            return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4 && a5 == b5 && a6 == b6
        case let (.providerHeader(a1, a2), .providerHeader(b1, b2)), let (.providerInfo(a1, a2), .providerInfo(b1, b2)), let (.footer(a1, a2), .footer(b1, b2)):
            return a1 == b1 && a2 == b2
        case let (.model(a1, a2, a3, a4, a5, a6, a7), .model(b1, b2, b3, b4, b5, b6, b7)):
            return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4 && a5 == b5 && a6 == b6 && a7 == b7
        default:
            return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayAgentModelArguments
        switch self {
        case let .scopeHeader(text), let .providerHeader(_, text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .scope(_, title, subtitle, checked, enabled, scope):
            return ItemListCheckboxItem(presentationData: presentationData, title: title, subtitle: subtitle, style: .left, checked: checked, enabled: enabled, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.selectScope(scope)
            }, tag: RelayAgentModelTag.scope(scope.rawValue))
        case let .resetChat(title):
            return ItemListActionItem(presentationData: presentationData, title: title, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.resetChat()
            }, tag: RelayAgentModelTag.resetChat)
        case let .scopeInfo(text), let .providerInfo(_, text), let .footer(_, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .filter(query, placeholder):
            return ItemListSingleLineInputItem(presentationData: presentationData, title: NSAttributedString(string: ""),
                text: query, placeholder: placeholder, type: .regular(capitalization: false, autocorrection: false),
                returnKeyType: .search, clearType: .onFocus, sectionId: self.section, textUpdated: arguments.search,
                action: { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) })
        case let .current(label, text):
            return ItemListTextWithLabelItem(presentationData: presentationData, label: label, text: text,
                style: .blocks, enabledEntityTypes: [], multiline: true, sectionId: self.section, action: nil)
        case let .status(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .model(_, _, title, subtitle, checked, provider, model):
            return ItemListCheckboxItem(presentationData: presentationData, title: title, subtitle: subtitle.isEmpty ? nil : subtitle, style: .left, checked: checked, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.pick(provider, model)
            }, tag: RelayAgentModelTag.model(provider + "/" + model))
        }
    }
}

/// Item tags: the rows' accessibility identifiers for QA (`relay-agent-model-<provider>/<model>`).
private enum RelayAgentModelTag: ItemListItemTag, Equatable {
    case scope(String)
    case resetChat
    case model(String)

    func isEqual(to other: ItemListItemTag) -> Bool {
        return (other as? RelayAgentModelTag) == self
    }
}

private func relayAgentModelEntries(state: RelayAgentModelState, russian: Bool, botTitle: String) -> [RelayAgentModelEntry] {
    var entries: [RelayAgentModelEntry] = []
    guard let setting = state.setting else {
        let text: String
        switch state.error {
        case .unavailable?:
            text = RelayAgentModelTexts.unavailable(russian: russian)
        case .forbidden?:
            text = RelayAgentModelTexts.forbidden(russian: russian)
        case .oldServer?:
            text = RelayAgentModelTexts.oldServer(russian: russian)
        case .pending?:
            text = RelayAgentModelTexts.loading(russian: russian)
        case let .failed(detail)?:
            text = RelayAgentModelTexts.failed(russian: russian) + ": " + detail
        case nil:
            text = RelayAgentModelTexts.loading(russian: russian)
        }
        entries.append(.status(text))
        return entries
    }
    if setting.chatAvailable || setting.chatUnavailable != nil {
        entries.append(.scopeHeader(RelayAgentModelTexts.scopeHeader(russian: russian)))
        entries.append(.scope(0, RelayAgentModelTexts.scopeDefault(russian: russian), RelayAgentModelTexts.scopeDefaultSubtitle(russian: russian), state.scope == .defaultScope, true, .defaultScope))
        entries.append(.scope(1, RelayAgentModelTexts.scopeChat(russian: russian), RelayAgentModelTexts.scopeChatSubtitle(russian: russian), state.scope == .chat, setting.chatAvailable, .chat))
        if !setting.chatAvailable {
            entries.append(.scopeInfo(RelayAgentModelTexts.chatUnavailable(russian: russian)))
        }
        if state.scope == .chat, setting.chatRoute != nil {
            entries.append(.resetChat(RelayAgentModelTexts.resetChat(russian: russian)))
        }
        if state.scope == .chat {
            entries.append(.scopeInfo(RelayAgentModelTexts.chatFooter(russian: russian, defaultLabel: setting.label(setting.defaultRoute))))
        }
    }
    let checked = setting.checked(scope: state.scope)
    entries.append(.filter(state.query, russian ? "Поиск модели или провайдера" : "Find a model or provider"))
    let current = setting.label(checked)
    if !current.isEmpty {
        entries.append(.current(russian ? "Сейчас у агента «\(botTitle)»" : "Current model for \(botTitle)", current))
    }
    var matches = 0
    for (index, provider) in setting.providers.enumerated() {
        let models = provider.models.enumerated().filter { _, model in
            RelayAgentProfile.matches(state.query, provider.id, provider.name, model.id, model.displayTitle, model.subtitle(russian: russian))
        }
        guard !models.isEmpty else { continue }
        matches += models.count
        entries.append(.providerHeader(index, provider.name.uppercased() + "  ·  \(models.count)"))
        for (row, model) in models {
            let isChecked = checked.map { $0.model == model.id && ($0.provider.isEmpty || $0.provider == provider.id) } ?? false
            entries.append(.model(index, row, model.displayTitle, model.subtitle(russian: russian), isChecked, provider.id, model.id))
        }
        if state.query.isEmpty && provider.total > provider.models.count {
            entries.append(.providerInfo(index, RelayAgentModelTexts.more(russian: russian, count: provider.total - provider.models.count)))
        }
    }
    let missing = setting.providers.reduce(0) { $0 + max(0, $1.total - $1.models.count) }
    if missing > 0 && !state.query.isEmpty {
        entries.append(.footer(setting.providers.count, russian ? "Поиск по загруженным моделям. Не загружено \(missing)." : "Searching loaded models only. \(missing) not loaded."))
    } else if matches == 0 {
        entries.append(.status(russian ? "Модели не найдены." : "No matching models."))
    } else {
        entries.append(.footer(setting.providers.count, RelayAgentModelTexts.footer(russian: russian)))
    }
    return entries
}

/// The page for one agent bot. `chatRoot`: the topic it was opened from (nil: Settings, «по умолчанию» only; "": the
/// DM's top level).
@MainActor
func relayAgentModelController(context: AccountContext, bot: RelayAgentBotChat, chatRoot: String?) -> ViewController {
    let russian = RelayAgentControl.lang(context) == "ru"
    let initial = RelayAgentModelState(setting: nil, scope: chatRoot != nil ? .chat : .defaultScope)
    let statePromise = ValuePromise(initial, ignoreRepeated: true)
    let stateValue = Atomic(value: initial)
    let updateState: ((RelayAgentModelState) -> RelayAgentModelState) -> Void = { f in
        statePromise.set(stateValue.modify { f($0) })
    }
    let chatArgs: [String: Any]? = chatRoot.map { ["root_id": $0] }

    func load(refresh: Bool) {
        Task { @MainActor in
            var args: [String: Any] = [:]
            if let chatArgs {
                args["chat"] = chatArgs
            }
            if refresh {
                args["refresh"] = true
            }
            let result = await RelayAgentSettingsClient.call(context: context, bot: bot, op: "get", args: args)
            updateState { state in
                var state = state
                state.loading = false
                switch result {
                case let .success(answer):
                    state.setting = RelayAgentModelSetting(answer: answer)
                    state.error = state.setting == nil ? .oldServer : nil
                    if state.setting?.chatAvailable != true {
                        state.scope = .defaultScope
                    }
                case let .failure(error):
                    if state.setting == nil {
                        state.error = error
                    }
                }
                return state
            }
        }
    }

    func showToast(text: String, undo: (() -> Void)?) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let make: (RelayToastPlacement) -> UndoOverlayController = { placement in
            let toast = UndoOverlayController(presentationData: presentationData, content: .info(title: nil, text: text, timeout: nil, customUndoText: undo == nil ? nil : RelayAgentModelTexts.undo(russian: russian)), elevatedLayout: placement.elevated, position: placement.position, appearance: placement.appearance, action: { action in
                if case .undo = action, let undo {
                    undo()
                    return true
                }
                return false
            }, additionalView: RelayAgentControl.shared.holdOverlays ? { RelayHoldView() } : nil)
            toast.tag = "relay-agent-model-toast"
            return toast
        }
        // Through agent control's toasts: on the screen in front (this page), registered as live so the floating otter
        // keeps above it instead of covering «Отменить».
        RelayAgentControl.shared.debugLog.append("agent model toast: \(text)")
        RelayAgentControl.shared.presentToast(context: context, followSheet: true, make)
    }

    /// One set: shown at once (the checkmark moves), applied by the agent, the toast offers Undo; a refusal puts the
    /// checkmark back and says why.
    func apply(scope: RelayAgentModelSetting.Scope, value: RelayAgentModelRoute?, undoId: String?, isUndo: Bool) {
        let current = stateValue.with { $0 }
        guard let before = current.setting, !current.applying else {
            return
        }
        updateState { state in
            var state = state
            state.applying = true
            if let setting = state.setting {
                switch scope {
                case .defaultScope:
                    state.setting = setting.with(defaultRoute: value ?? setting.defaultRoute)
                case .chat:
                    state.setting = setting.with(chatRoute: value)
                }
            }
            return state
        }
        var args: [String: Any] = ["setting": "agent.model", "scope": scope.rawValue, "value": value.map { $0.json as Any } ?? NSNull()]
        if let undoId {
            args["undo_id"] = undoId
        }
        if scope == .chat, let chatArgs {
            args["chat"] = chatArgs
        }
        Task { @MainActor in
            let result = await RelayAgentSettingsClient.call(context: context, bot: bot, op: "set", args: args)
            RelayAgentControl.shared.debugLog.append("agent model set \(scope.rawValue) \(value?.model ?? "-"): \(result)")
            switch result {
            case let .success(answer):
                updateState { state in
                    var state = state
                    state.applying = false
                    return state
                }
                // The page reads the agent again (its answer is the truth: a resolved id, a provider name).
                load(refresh: false)
                if isUndo {
                    return
                }
                let previous = RelayAgentModelRoute((answer["previous"]) as Any?)
                let newUndo = answer["undo_id"] as? String
                let label: String
                if scope == .chat && value == nil {
                    label = RelayAgentModelTexts.toastReset(russian: russian, label: before.label(before.defaultRoute))
                } else {
                    let applied = RelayAgentModelRoute(answer["value"] as Any?) ?? value
                    label = RelayAgentModelTexts.toast(russian: russian, label: before.label(applied), chat: scope == .chat)
                }
                if answer["unchanged"] as? Bool == true {
                    return
                }
                showToast(text: label, undo: {
                    switch scope {
                    case .defaultScope:
                        apply(scope: .defaultScope, value: previous, undoId: newUndo, isUndo: true)
                    case .chat:
                        apply(scope: .chat, value: previous, undoId: nil, isUndo: true)
                    }
                })
            case let .failure(error):
                updateState { state in
                    var state = state
                    state.applying = false
                    state.setting = before
                    return state
                }
                // What the agent has now decides (a slow answer may still have applied): read it again.
                load(refresh: false)
                let detail: String
                switch error {
                case .unavailable:
                    detail = RelayAgentModelTexts.unavailable(russian: russian)
                case .forbidden:
                    detail = RelayAgentModelTexts.forbidden(russian: russian)
                case .oldServer:
                    detail = RelayAgentModelTexts.oldServer(russian: russian)
                case .pending:
                    detail = RelayAgentModelTexts.pending(russian: russian)
                case let .failed(text):
                    detail = RelayAgentModelTexts.failed(russian: russian) + ": " + text
                }
                showToast(text: detail, undo: nil)
            }
        }
    }

    let arguments = RelayAgentModelArguments(selectScope: { scope in
        updateState { state in
            var state = state
            state.scope = scope
            return state
        }
    }, pick: { provider, model in
        let state = stateValue.with { $0 }
        guard !state.applying, let setting = state.setting else {
            return
        }
        let route = RelayAgentModelRoute(provider: provider, model: model)
        if route.same(setting.checked(scope: state.scope)) && (state.scope == .defaultScope || setting.chatRoute != nil) {
            return
        }
        apply(scope: state.scope, value: route, undoId: nil, isUndo: false)
    }, resetChat: {
        let state = stateValue.with { $0 }
        guard !state.applying, state.setting?.chatRoute != nil else {
            return
        }
        apply(scope: .chat, value: nil, undoId: nil, isUndo: false)
    })

    arguments.search = { query in
        updateState { state in
            var state = state
            state.query = query
            return state
        }
    }
    let signal = combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, statePromise.get())
    |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let right: ItemListNavigationButton? = (state.loading || state.applying) ? ItemListNavigationButton(content: .none, style: .activity, enabled: true, action: {}) : nil
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(RelayAgentModelTexts.title(russian: russian)), leftNavigationButton: nil, rightNavigationButton: right, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: relayAgentModelEntries(state: state, russian: russian, botTitle: bot.title), style: .blocks, animateChanges: false)
        return (controllerState, (listState, arguments))
    }
    let controller = ItemListController(context: context, state: signal)
    controller.view.accessibilityIdentifier = "relay-agent-models"
    load(refresh: false)
    return controller
}

/// The «Модель агента» row's label on the Агент page: the agent's default model, read once.
@MainActor
func relayAgentModelLabel(context: AccountContext, bot: RelayAgentBotChat) async -> String? {
    return try? await relayAgentModelLabelResult(context: context, bot: bot).get()
}

/// The same, with why there is none: refused for good (`forbidden`, `oldServer`) or not answered this time.
@MainActor
func relayAgentModelLabelResult(context: AccountContext, bot: RelayAgentBotChat) async -> Result<String, RelayAgentSettingsClient.Failure> {
    switch await RelayAgentSettingsClient.call(context: context, bot: bot, op: "get", args: [:]) {
    case let .success(answer):
        guard let setting = RelayAgentModelSetting(answer: answer) else {
            return .failure(.failed("no setting"))
        }
        return .success(setting.label(setting.defaultRoute))
    case let .failure(failure):
        return .failure(failure)
    }
}

/// The agent sheet's ⋯ «Модель агента»: the page for the sheet's bot, scoped to the topic it shows (nil when the peer is
/// not one of the person's agent bots).
@MainActor
func relayAgentModelOpener(context: AccountContext, peerId: EnginePeer.Id, threadId: Int64?) -> (() -> ViewController)? {
    guard let bot = MattermostSync.agentBotChats(accountId: context.account.id).first(where: { $0.peerId == peerId }) else {
        return nil
    }
    var root = ""
    if let threadId, threadId != EngineMessage.newTopicThreadId,
       let post = MattermostSync.agentPostId(accountId: context.account.id, messageId: EngineMessage.Id(peerId: peerId, namespace: Namespaces.Message.Cloud, id: Int32(clamping: threadId))) {
        root = post
    }
    return {
        return relayAgentModelController(context: context, bot: bot, chatRoot: root)
    }
}
