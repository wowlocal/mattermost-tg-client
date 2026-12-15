import Foundation
import ContextUI
import UIKit
import SwiftSignalKit
import Postbox
import Display
import TelegramCore
import TelegramPresentationData
import AccountContext
import ItemListUI
import PresentationDataUtils
import MattermostSync
import RelayAgentSessionRelay
import RelayBrowserKit
import AvatarNode
import TabBarUI

// The agent from any screen (docs/relay-agent-control.md, "(c)"): the person's agent conversation (its last topic)
// over the current screen, with the screen under it as context for what they send.

@MainActor
final class RelayAgentSheetHost {
    static let shared = RelayAgentSheetHost()

    /// The sheet's chat while it is up.
    private weak var sheet: ViewController?
    private var sheetPeer: EnginePeer.Id?
    private var sheetChannel: String?
    /// The screen under the sheet when it opened (its descriptor), sent with what the person writes there; nil after
    /// the person removed the context.
    private(set) var underScreen: [String: Any]?
    /// The quoted message from «Спросить Виталика» (post id and an excerpt).
    private var quoted: [String: Any]?
    private static let screenBox = Atomic<(channel: String, json: Data)?>(value: nil)

    var isInFront: Bool {
        guard let sheet = self.sheet, let root = RelayAgentControl.shared.app?.rootController else {
            return false
        }
        return root.viewControllers.last === sheet
    }

    static func installProviders() {
        MattermostSync.relayScreenProvider = { _, channelId, _ in
            guard let current = RelayAgentSheetHost.screenBox.with({ $0 }), current.channel == channelId else {
                return nil
            }
            return current.json
        }
    }

    private func publishScreen() {
        guard let channel = self.sheetChannel, var screen = self.underScreen else {
            let _ = RelayAgentSheetHost.screenBox.swap(nil)
            return
        }
        screen["via"] = "sheet"
        if let quoted = self.quoted {
            screen["quoted"] = quoted
        }
        if let data = try? JSONSerialization.data(withJSONObject: screen) {
            let _ = RelayAgentSheetHost.screenBox.swap((channel, data))
        }
    }

    /// The person's agent: `relay.agent.bot` if chosen, else the bot of the latest agent work, else the bot DM with
    /// the newest message.
    static func agentBot(context: AccountContext) -> RelayAgentBotChat? {
        let bots = MattermostSync.agentBotChats(accountId: context.account.id)
        if let chosen = UserDefaults.standard.string(forKey: RelayAgentSheetHost.botKey(context)), let bot = bots.first(where: { $0.botUserId == chosen }) {
            return bot
        }
        if let latest = RelayAgentBrowserCoordinator.agentDefaultBot(accountId: context.account.id), let bot = bots.first(where: { $0.botUserId == latest.userId }) {
            return bot
        }
        return bots.first
    }

    static func botKey(_ context: AccountContext) -> String {
        return "relay.agent.anywhere.bot.\(context.account.id.int64)"
    }

    func minimizeIfInFront() {
        guard self.isInFront, let sheet = self.sheet else {
            return
        }
        // v1 (modal card): the sheet goes away; its conversation stays reachable from the entries.
        sheet.dismiss()
        self.sheet = nil
        let _ = RelayAgentSheetHost.screenBox.swap(nil)
    }

    /// Opens the agent's conversation over the current screen. `quoted`: a message the person asks about.
    func open(context: AccountContext, app: AuthorizedApplicationContext?, quoted: [String: Any]?) {
        guard let root = app?.rootController, let bot = RelayAgentSheetHost.agentBot(context: context) else {
            return
        }
        if let sheet = self.sheet, root.viewControllers.contains(where: { $0 === sheet }) {
            return
        }
        let under = RelayScreenDescriptor.describe(context: context, app: app)["screen"] as? [String: Any]
        self.underScreen = under
        self.quoted = quoted
        self.sheetPeer = bot.peerId
        self.sheetChannel = bot.channelId
        self.publishScreen()
        let peerId = bot.peerId
        let _ = (context.account.postbox.transaction { transaction -> Int64? in
            if let remembered = RelayBotTopicMemory.threadId(accountId: context.account.id, peerId: peerId),
               transaction.getMessageHistoryThreadInfo(peerId: peerId, threadId: remembered) != nil {
                return remembered
            }
            return transaction.getMessageHistoryThreadIndex(peerId: peerId, limit: 1).first?.threadId
        }
        |> deliverOnMainQueue).startStandalone(next: { [weak self, weak root] threadId in
            guard let self, let root else {
                return
            }
            let location: ChatLocation
            if let threadId {
                location = .replyThread(message: ChatReplyThreadMessage(peerId: peerId, threadId: threadId, channelMessageId: nil, isChannelPost: false, isForumPost: true, isMonoforumPost: false, maxMessage: nil, maxReadIncomingMessageId: nil, maxReadOutgoingMessageId: nil, unreadCount: 0, initialFilledHoles: IndexSet(), initialAnchor: .automatic, isNotAvailable: false))
            } else {
                location = .peer(id: peerId)
            }
            let chat = context.sharedContext.makeChatController(context: context, chatLocation: location, subject: nil, botStart: nil, mode: .standard(.default), params: nil)
            chat.navigationPresentation = .modal
            chat.view.accessibilityIdentifier = "relay-agent-sheet"
            self.sheet = chat
            root.pushViewController(chat)
        })
    }

    /// The round agent button left of the tab bar (option A's root entry): the agent's avatar; refreshed when the agent
    /// or its picture changes.
    private var buttonDisposable: Disposable?

    func installTabBarButton(context: AccountContext, app: AuthorizedApplicationContext) {
        guard let tabs = app.rootController.rootTabController as? TabBarControllerImpl, let bot = RelayAgentSheetHost.agentBot(context: context) else {
            return
        }
        let lang = RelayAgentControl.lang(context)
        let label = lang == "ru" ? "Спросить: \(bot.title)" : "Ask \(bot.title)"
        let tap: () -> Void = { [weak app] in
            RelayAgentSheetHost.shared.open(context: context, app: app, quoted: nil)
        }
        tabs.relayLeadingAccessory = RelayTabBarLeadingAccessory(image: nil, label: label, tap: tap, longPress: tap)
        self.buttonDisposable?.dispose()
        self.buttonDisposable = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: bot.peerId))
        |> mapToSignal { peer -> Signal<UIImage?, NoError> in
            guard let peer else {
                return .single(nil)
            }
            return peerAvatarCompleteImage(account: context.account, peer: peer, size: CGSize(width: 64.0, height: 64.0))
        }
        |> deliverOnMainQueue).startStrict(next: { [weak tabs] image in
            tabs?.relayLeadingAccessory = RelayTabBarLeadingAccessory(image: image, label: label, tap: tap, longPress: tap)
        })
    }

    /// The person removed the context strip: what they send next goes without it.
    func clearContext() {
        self.underScreen = nil
        self.quoted = nil
        self.publishScreen()
    }
}

// MARK: - Settings › Ход работы агентов › Агент

private enum RelayAgentSettingsEntry: ItemListNodeEntry {
    case botHeader(String)
    case bot(Int, String, String, Bool)
    case botInfo(String)
    case strip(String, Bool)
    case liveActivity(String, Bool)
    case lockDetails(String, Bool)
    case hubTop(String, Bool)

    var section: ItemListSectionId {
        switch self {
        case .botHeader, .bot, .botInfo:
            return 0
        default:
            return 1
        }
    }

    var stableId: Int {
        switch self {
        case .botHeader: return 0
        case let .bot(index, _, _, _): return 1 + index
        case .botInfo: return 900
        case .strip: return 1000
        case .liveActivity: return 1001
        case .lockDetails: return 1002
        case .hubTop: return 1003
        }
    }

    static func < (lhs: RelayAgentSettingsEntry, rhs: RelayAgentSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func == (lhs: RelayAgentSettingsEntry, rhs: RelayAgentSettingsEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.botHeader(a), .botHeader(b)), let (.botInfo(a), .botInfo(b)):
            return a == b
        case let (.bot(a1, a2, a3, a4), .bot(b1, b2, b3, b4)):
            return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case let (.strip(a, x), .strip(b, y)), let (.liveActivity(a, x), .liveActivity(b, y)), let (.lockDetails(a, x), .lockDetails(b, y)), let (.hubTop(a, x), .hubTop(b, y)):
            return a == b && x == y
        default:
            return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayAgentSettingsArguments
        switch self {
        case let .botHeader(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .bot(_, userId, title, selected):
            return ItemListCheckboxItem(presentationData: presentationData, title: title, style: .left, checked: selected, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.selectBot(userId)
            })
        case let .botInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .strip(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.status_strip", $0) })
        case let .liveActivity(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.live_activity", $0) })
        case let .lockDetails(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.live_activity.lock_details", $0) })
        case let .hubTop(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.hub.suggestions_on_top", $0) })
        }
    }
}

private final class RelayAgentSettingsArguments {
    let selectBot: (String) -> Void
    let toggle: (String, Bool) -> Void

    init(selectBot: @escaping (String) -> Void, toggle: @escaping (String, Bool) -> Void) {
        self.selectBot = selectBot
        self.toggle = toggle
    }
}

/// Settings › Ход работы агентов › Агент: which bot is «the agent», and the agent's indicators. Each switch goes through
/// the registry's own entry, so the agent's change and the person's are the same write.
@MainActor
func relayAgentSettingsController(context: AccountContext) -> ViewController {
    let refresh = ValuePromise<Int>(0, ignoreRepeated: false)
    var generation = 0
    let arguments = RelayAgentSettingsArguments(selectBot: { userId in
        UserDefaults.standard.set(userId, forKey: RelayAgentSheetHost.botKey(context))
        generation += 1
        refresh.set(generation)
    }, toggle: { id, value in
        Task { @MainActor in
            if let entry = RelaySettingsRegistry.entry(id) {
                let _ = await entry.apply(context, .bool(value), nil)
            }
            generation += 1
            refresh.set(generation)
        }
    })
    let signal = combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, refresh.get())
    |> mapToSignal { presentationData, _ -> Signal<(ItemListControllerState, (ItemListNodeState, Any)), NoError> in
        return Signal { subscriber in
            let task = Task { @MainActor in
                let ru = presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru")
                var entries: [RelayAgentSettingsEntry] = [.botHeader(ru ? "АГЕНТ" : "AGENT")]
                let current = RelayAgentSheetHost.agentBot(context: context)
                for (index, bot) in MattermostSync.agentBotChats(accountId: context.account.id).enumerated() {
                    entries.append(.bot(index, bot.botUserId, bot.title, bot.botUserId == current?.botUserId))
                }
                entries.append(.botInfo(ru ? "С ним вы говорите из шторки на любом экране; он может менять настройки Relay и открывать нужные экраны." : "The agent you talk to from the sheet on any screen; it can change Relay's settings and take you to screens."))
                func value(_ id: String) async -> Bool {
                    return await RelaySettingsRegistry.entry(id)?.read(context, nil) as? Bool ?? false
                }
                entries.append(.strip(ru ? "Строка агента" : "Agent Status Strip", await value("relay.status_strip")))
                entries.append(.liveActivity("Live Activity", await value("relay.live_activity")))
                entries.append(.lockDetails(ru ? "Подробности на экране блокировки" : "Details on Lock Screen", await value("relay.live_activity.lock_details")))
                entries.append(.hubTop(ru ? "Подсказки хаба сверху" : "Hub Suggestions on Top", await value("relay.hub.suggestions_on_top")))
                let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(ru ? "Агент" : "Agent"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
                let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: false)
                subscriber.putNext((controllerState, (listState, arguments)))
            }
            return ActionDisposable {
                task.cancel()
            }
        }
    }
    let controller = ItemListController(context: context, state: signal)
    return controller
}

// MARK: - «Спросить Виталика» in a message's menu

/// The message menu's «Спросить <agent>»: the agent's sheet with the message as its context (its post id and its first
/// words, since the bot may not be in that channel). Not in the agent's own DM.
@MainActor
func relayAskAgentContextMenuItem(context: AccountContext, message: Message, strings: PresentationStrings) -> ContextMenuItem? {
    guard MattermostBackend.isEnabled, !(message.media.first is TelegramMediaAction),
          let bot = RelayAgentSheetHost.agentBot(context: context), message.id.peerId != bot.peerId,
          let post = MattermostSync.agentPostId(accountId: context.account.id, messageId: message.id) else {
        return nil
    }
    let lang = RelayAgentControl.lang(context)
    let title = lang == "ru" ? "Спросить: \(bot.title)" : "Ask \(bot.title)"
    let excerpt = String(message.text.prefix(200))
    return .action(ContextMenuActionItem(text: title, icon: { theme in
        return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Bots"), color: theme.actionSheet.primaryTextColor)
    }, action: { _, f in
        f(.default)
        Queue.mainQueue().after(0.25) {
            MainActor.assumeIsolated {
                RelayAgentSheetHost.shared.open(context: context, app: RelayAgentControl.shared.app, quoted: ["post": post, "text": excerpt])
            }
        }
    }))
}
