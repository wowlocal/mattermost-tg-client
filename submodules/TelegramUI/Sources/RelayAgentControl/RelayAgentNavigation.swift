import Foundation
import UIKit
import AsyncDisplayKit
import SwiftSignalKit
import Display
import TelegramCore
import TelegramPresentationData
import AccountContext
import AvatarNode
import ComponentFlow
import MultilineTextComponent
import ChatMessageNotificationItem
import BrowserUI
import SettingsUI
import MattermostUI
import MattermostSync
import MattermostSyncCore
import RelayApps
import RelayAppsCore
import ChatListUI
import ItemListUI
import RelayAgentSessionRelay
import RelayBrowserKit
import PeerInfoScreen
import TelegramCallsUI
import UndoUI

// Agent control's navigation and screen (docs/relay-agent-control.md, "(b) Navigation"): one executor for the agent's
// `ui_navigate` and `relay://go` links, the «never yank» policy, the banner, and what `ui_screen` reports.

// MARK: - What is on screen

@MainActor
enum RelayScreenDescriptor {
    /// The controllers the person sees, top first (presented ones, then the navigation's top, then the tab's).
    static func visibleControllers(app: AuthorizedApplicationContext?) -> [ViewController] {
        guard let root = app?.rootController else {
            return []
        }
        var out: [ViewController] = []
        for controller in root.viewControllers.reversed() {
            if let controller = controller as? ViewController, !(controller is TabBarController) {
                out.append(controller)
            }
        }
        if let tabs = root.rootTabController, let current = tabs.currentController {
            out.append(current)
        }
        return out
    }

    /// The chat on top (a chat pushed on the root stack, the top of the stack only).
    static func topChat(app: AuthorizedApplicationContext?) -> ChatControllerImpl? {
        return self.visibleControllers(app: app).first as? ChatControllerImpl
    }

    /// The bot's conversation (its DM, any topic) is what the person looks at: no toast for the bot's changes there.
    static func isLookingAtAgent(context: AccountContext, app: AuthorizedApplicationContext?, botUserId: String) -> Bool {
        guard let bot = MattermostSync.relayCallPeerId(accountId: context.account.id, userId: botUserId),
              let chat = self.topChat(app: app) else {
            return false
        }
        return chat.chatLocation.peerId == bot
    }

    static func settingsPage(of controller: ViewController, lang: String, strings: PresentationStrings? = nil) -> String? {
        if let page = RelayRouteExecutor.shared.pageOf(controller) {
            return page
        }
        let title = (controller.navigationItem.title ?? controller.title ?? "").trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else {
            return nil
        }
        // Screens whose title is not the catalog's name for them (Telegram titles Notifications and Sounds
        // «Уведомления» / "Notifications"; Relay's push page is «Push и упоминания»): matched by the app's own title
        // strings, so a page opened by hand reads as the page (rc-2 QA AGEN-011).
        if let strings, controller is ItemListController {
            if title == strings.Notifications_Title {
                return "notifications"
            }
            if title == strings.Relay_NotificationPrefs_Title {
                return "push"
            }
        }
        return RelaySettingsCatalog.pages.first(where: { $0.ru == title || $0.en == title })?.id
    }

    static func describe(controller: ViewController, context: AccountContext, lang: String) -> [String: Any] {
        var out: [String: Any] = [:]
        if let chat = controller as? ChatControllerImpl {
            let peerId = chat.chatLocation.peerId
            let accountId = context.account.id
            out["kind"] = "chat"
            if let peerId, let channelId = MattermostSync.agentChannelId(accountId: accountId, peerId: peerId) {
                out["channel"] = channelId
                if let info = MattermostSync.agentChat(accountId: accountId, channelId: channelId) {
                    out["title"] = info.title
                    out["channel_name"] = info.handle
                    if let team = info.teamName {
                        out["team"] = team
                    }
                }
            }
            if let threadId = chat.chatLocation.threadId, let peerId, let rootId = Int32(exactly: threadId) {
                out["kind"] = "thread"
                if let post = MattermostSync.agentPostId(accountId: accountId, messageId: EngineMessage.Id(peerId: peerId, namespace: Namespaces.Message.Cloud, id: rootId)) {
                    out["post"] = post
                }
            }
            let state = chat.presentationInterfaceState
            out["draft"] = !state.interfaceState.composeInputState.inputText.string.isEmpty
            return out
        }
        if let browser = controller as? BrowserScreen {
            out["kind"] = "browser"
            if let page = browser.relayPage {
                out["url"] = page.url
                out["title"] = page.title
            }
            return out
        }
        if let app = controller as? RelayAppScreen {
            out["kind"] = "app"
            out["app"] = app.appId
            return out
        }
        if controller is RelayAppsTabController {
            out["kind"] = "apps"
            return out
        }
        if let list = controller as? ChatListController {
            out["kind"] = "chats"
            if let folderId = list.selectedFolderId {
                out["folder"] = folderId
            }
            return out
        }
        if let peerInfo = controller as? PeerInfoScreenImpl {
            if peerInfo.peerId == context.account.peerId {
                out["kind"] = "settings"
                out["page"] = "settings"
            } else {
                out["kind"] = "profile"
                if let userId = MattermostSync.agentChannelId(accountId: context.account.id, peerId: peerInfo.peerId) {
                    out["channel"] = userId
                }
            }
            return out
        }
        if let page = self.settingsPage(of: controller, lang: lang, strings: context.sharedContext.currentPresentationData.with({ $0 }).strings) {
            out["kind"] = "settings"
            out["page"] = page
            if let row = RelayRouteExecutor.shared.rowOf(controller) {
                out["row"] = row
            }
            out["title"] = controller.navigationItem.title ?? controller.title ?? ""
            return out
        }
        out["kind"] = "other"
        out["title"] = controller.navigationItem.title ?? controller.title ?? String(describing: type(of: controller))
        return out
    }

    /// `ui_screen`: the screen on top, the tab, whether the person types or is in a call; on an iPad split, both
    /// columns.
    static func describe(context: AccountContext, app: AuthorizedApplicationContext?) -> [String: Any] {
        let lang = RelayAgentControl.lang(context)
        let visible = self.visibleControllers(app: app)
        var out: [String: Any] = [:]
        if let top = visible.first {
            if RelayAgentSheetHost.shared.isInFront, visible.count >= 2 {
                // The agent's own sheet: what the person means is the screen under it.
                out["screen"] = ["kind": "agent_sheet", "under": self.describe(controller: visible[1], context: context, lang: lang)]
            } else {
                out["screen"] = self.describe(controller: top, context: context, lang: lang)
            }
        }
        if let tabs = app?.rootController.rootTabController, let current = tabs.currentController {
            out["tab"] = self.describe(controller: current, context: context, lang: lang)["kind"] ?? "other"
        }
        if let root = app?.rootController, case .regular = root.validLayout?.metrics.widthClass, visible.count >= 2 {
            out["split"] = ["detail": out["screen"] ?? [:], "master": self.describe(controller: visible[visible.count - 1], context: context, lang: lang)]
        }
        out["typing"] = RelayInterruption.shared.typingRecently()
        out["in_call"] = RelayAgentStatusBar.callBarIsUp
        out["lang"] = lang
        return out
    }

    /// What is in front of the screen and holds the person's attention, or nil: `menu` (a context menu or a peek),
    /// `alert`, `media` (the viewer, stories), `call`, `camera` (the camera or the media editor), `attach` (the
    /// attach menu). One walk for the floating otter (it hides) and the never-yank rule (the agent asks instead):
    /// the window's controllers, a full-screen screen pushed on the root, and the root's overlay containers, where a
    /// chat row's or a message's long-press menu lives and the window's walk does not go (otter review 1).
    /// `ignoring`: controllers of the caller's own (the otter's window, its menu).
    static func attentionHolder(context: AccountContext, app: AuthorizedApplicationContext, ignoring: @escaping (ContainableController) -> Bool = { _ in false }) -> String? {
        var reason: String?
        let classify: (ContainableController) -> Bool = { controller in
            if ignoring(controller) || controller is UndoOverlayController {
                return true
            }
            let name = String(describing: type(of: controller))
            if name.contains("ContextController") || name.contains("PeekController") {
                reason = "menu"
            } else if controller is AlertController || controller is ActionSheetController || name.hasSuffix("AlertScreen") {
                // Telegram's component alerts (`AlertScreen`: `textAlertController(context:)`, the agent's browser
                // permission question) are alerts too (rc-3 OTTE-003: the otter stayed over the consent alert).
                reason = "alert"
            } else if name.contains("GalleryController") || name.contains("StoryContainer") || name.contains("SecretMediaPreview") {
                reason = "media"
            } else if controller is VoiceChatController || name.contains("CallController") || name.contains("CallScreen") || name.contains("VoiceChatJoinScreen") {
                reason = "call"
            } else if name.contains("CameraScreen") || name.contains("MediaEditorScreen") || name.contains("LegacyController") {
                reason = "camera"
            } else if name.contains("AttachmentController") {
                reason = "attach"
            }
            return reason == nil
        }
        context.sharedContext.mainWindow?.forEachViewController(classify, excludeNavigationSubControllers: true)
        // Full-screen screens pushed on the root (stories, the camera, the media editor).
        if reason == nil, let top = app.rootController.viewControllers.last as? ContainableController {
            let _ = classify(top)
            if reason == "menu" || reason == "alert" {
                reason = nil
            }
        }
        // A call's own screen anywhere on the root stack, private or group: its preview, menus and sheets come on top of
        // it (leaving or minimizing the call takes it off the stack).
        if reason == nil, app.rootController.viewControllers.contains(where: { ($0 is CallController || $0 is VoiceChatController) && $0.viewIfLoaded?.window != nil }) {
            reason = "call"
        }
        // Menus presented in the global overlay (a chat row's or a message's long press) live in the root navigation
        // controller's overlay containers, which the window's walk does not visit.
        if reason == nil {
            for controller in app.rootController.globalOverlayControllers + app.rootController.overlayControllers {
                if !classify(controller) {
                    break
                }
            }
        }
        // UIKit's own alerts and sheets presented over the app's window (a system share sheet, a UIAlertController).
        if reason == nil, app.rootController.isViewLoaded, let window = app.rootController.view.window,
           let presented = window.rootViewController?.presentedViewController, !presented.isBeingDismissed, presented.viewIfLoaded?.window != nil {
            reason = presented is UIAlertController ? "alert" : "presented"
        }
        return reason
    }
}

// MARK: - Never yank

@MainActor
final class RelayInterruption {
    static let shared = RelayInterruption()

    private var timer: SwiftSignalKit.Timer?
    private var lastText: (peer: EnginePeer.Id?, text: String) = (nil, "")
    private var lastChange: Date = .distantPast
    private var lastChangePeer: EnginePeer.Id?
    weak var app: AuthorizedApplicationContext?

    /// Samples the top chat's composer once a second (text changes are typing).
    func start(app: AuthorizedApplicationContext) {
        self.app = app
        guard self.timer == nil else {
            return
        }
        let timer = SwiftSignalKit.Timer(timeout: 1.0, repeat: true, completion: { [weak self] in
            MainActor.assumeIsolated {
                self?.sample()
            }
        }, queue: Queue.mainQueue())
        self.timer = timer
        timer.start()
    }

    private func sample() {
        guard UIApplication.shared.applicationState == .active else {
            return
        }
        RelayAgentSheetHost.shared.noteState()
        guard let chat = RelayScreenDescriptor.topChat(app: self.app) else {
            return
        }
        let peer = chat.chatLocation.peerId
        let text = chat.presentationInterfaceState.interfaceState.composeInputState.inputText.string
        if peer == self.lastText.peer, text != self.lastText.text {
            self.lastChange = Date()
            self.lastChangePeer = peer
        }
        self.lastText = (peer, text)
    }

    func typingRecently(excluding peer: EnginePeer.Id? = nil) -> Bool {
        self.sample()
        guard Date().timeIntervalSince(self.lastChange) < 8.0 else {
            return false
        }
        return peer == nil || self.lastChangePeer != peer
    }

    /// Why the person must not be moved now, or nil. `origin`: the chat the request came from (never busy).
    func busy(context: AccountContext, origin: EnginePeer.Id?) -> String? {
        if RelayAgentStatusBar.callBarIsUp || context.sharedContext.callManager?.hasActiveCall == true {
            return "call"
        }
        if let chat = RelayScreenDescriptor.topChat(app: self.app), chat.presentationInterfaceState.inputTextPanelState.mediaRecordingState != nil {
            return "recording"
        }
        if self.typingRecently(excluding: origin) {
            return "typing"
        }
        // The same walk as the floating otter's (a chat row's or a message's long-press menu lives in the root's
        // overlay containers, which the window's walk alone missed: AGEN-019), but not the otter itself.
        let otter = RelayOtter.shared.controller
        if let app = self.app ?? RelayAgentControl.shared.app, let holder = RelayScreenDescriptor.attentionHolder(context: context, app: app, ignoring: { $0 === otter }) {
            switch holder {
            case "media", "call":
                return holder
            default:
                return "modal"
            }
        }
        if RelayHubPresenter.isOpen() {
            return "modal"
        }
        if let origin {
            // The person left the conversation they asked from (another chat, tab or page on top).
            let top = RelayScreenDescriptor.visibleControllers(app: self.app).first
            if let chat = top as? ChatControllerImpl, chat.chatLocation.peerId == origin {
                return nil
            }
            if RelayAgentSheetHost.shared.isInFront {
                return nil
            }
            return "left"
        }
        return nil
    }
}

// MARK: - The banner

/// «Виталик: открыть тред «Релиз»» — Telegram's in-app banner with the bot's avatar; a tap goes there.
final class RelayAgentNavigateNotificationItem: NotificationItem {
    let context: AccountContext
    let peer: EnginePeer?
    let title: String
    let text: String
    let action: () -> Void

    var groupingKey: AnyHashable? {
        return "relay-agent-nav"
    }

    init(context: AccountContext, peer: EnginePeer?, title: String, text: String, action: @escaping () -> Void) {
        self.context = context
        self.peer = peer
        self.title = title
        self.text = text
        self.action = action
    }

    func node(compact: Bool) -> NotificationItemNode {
        let node = RelayAgentNavigateNotificationItemNode()
        node.setup(self)
        return node
    }

    func tapped(_ take: @escaping () -> (ASDisplayNode?, () -> Void)) {
        let (_, dismiss) = take()
        dismiss()
        MainActor.assumeIsolated {
            if RelayAgentControl.shared.holdOverlays {
                RelayAgentControl.shared.app?.notificationController.setBlocking(nil)
            }
        }
        self.action()
    }

    func canBeExpanded() -> Bool {
        return false
    }

    func expand(_ take: @escaping () -> (ASDisplayNode?, () -> Void)) {
    }
}

final class RelayAgentNavigateNotificationItemNode: NotificationItemNode {
    private var item: RelayAgentNavigateNotificationItem?
    private let avatarNode = AvatarNode(font: avatarPlaceholderFont(size: 16.0))
    private let titleView = ComponentView<Empty>()
    private let textView = ComponentView<Empty>()

    override init() {
        super.init()
        self.addSubnode(self.avatarNode)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
    }

    func setup(_ item: RelayAgentNavigateNotificationItem) {
        self.item = item
        let presentationData = item.context.sharedContext.currentPresentationData.with { $0 }
        if let peer = item.peer {
            self.avatarNode.setPeer(context: item.context, theme: presentationData.theme, peer: peer, overrideImage: nil, emptyColor: presentationData.theme.list.mediaPlaceholderColor)
        }
        self.accessibilityLabel = item.title + ": " + item.text
        self.view.accessibilityIdentifier = "relay-agent-nav-banner"
    }

    override func updateLayout(width: CGFloat, transition: ContainedViewLayoutTransition) -> CGFloat {
        let height: CGFloat = 64.0
        guard let item = self.item else {
            return height
        }
        let presentationData = item.context.sharedContext.currentPresentationData.with { $0 }
        let inset: CGFloat = 12.0
        let avatarSize: CGFloat = 40.0
        let textX = inset + avatarSize + 10.0
        let maxWidth = width - textX - inset
        let titleSize = self.titleView.update(transition: .immediate, component: AnyComponent(MultilineTextComponent(
            text: .plain(NSAttributedString(string: item.title, font: Font.semibold(15.0), textColor: presentationData.theme.list.itemPrimaryTextColor)))),
            environment: {}, containerSize: CGSize(width: maxWidth, height: 100.0))
        let textSize = self.textView.update(transition: .immediate, component: AnyComponent(MultilineTextComponent(
            text: .plain(NSAttributedString(string: item.text, font: Font.regular(15.0), textColor: presentationData.theme.list.itemPrimaryTextColor)),
            maximumNumberOfLines: 1)),
            environment: {}, containerSize: CGSize(width: maxWidth, height: 100.0))
        let top = floor((height - titleSize.height - textSize.height - 1.0) / 2.0)
        if let view = self.titleView.view {
            if view.superview == nil {
                self.view.addSubview(view)
            }
            view.frame = CGRect(origin: CGPoint(x: textX, y: top), size: titleSize)
        }
        if let view = self.textView.view {
            if view.superview == nil {
                self.view.addSubview(view)
            }
            view.frame = CGRect(origin: CGPoint(x: textX, y: top + titleSize.height + 1.0), size: textSize)
        }
        transition.updateFrame(node: self.avatarNode, frame: CGRect(x: inset, y: floor((height - avatarSize) / 2.0), width: avatarSize, height: avatarSize))
        return height
    }
}

// MARK: - The executor

@MainActor
final class RelayRouteExecutor {
    static let shared = RelayRouteExecutor()

    /// Settings pages this executor opened (page id, row), for `ui_screen`.
    private var openedPages: [(controller: WeakBox, page: String, row: String?)] = []

    final class WeakBox {
        weak var value: ViewController?
        init(_ value: ViewController) {
            self.value = value
        }
    }

    func pageOf(_ controller: ViewController) -> String? {
        return self.openedPages.first(where: { $0.controller.value === controller })?.page
    }

    func rowOf(_ controller: ViewController) -> String? {
        return self.openedPages.first(where: { $0.controller.value === controller })?.row ?? nil
    }

    private func remember(_ controller: ViewController?, page: String, row: String?) {
        self.openedPages.removeAll(where: { $0.controller.value == nil })
        if let controller {
            self.openedPages.append((WeakBox(controller), page, row))
        }
    }

    private func root(_ app: AuthorizedApplicationContext?) -> TelegramRootController? {
        return app?.rootController
    }

    private func push(_ controller: ViewController, app: AuthorizedApplicationContext?) {
        RelayAgentSheetHost.shared.minimizeIfInFront()
        self.root(app)?.pushViewController(controller)
    }

    // MARK: ui_navigate

    func navigate(context: AccountContext, app: AuthorizedApplicationContext?, request: RelayAgentControlRequest) async -> [String: Any] {
        let routeJSON = request.args["route"] as? [String: Any] ?? [:]
        let route: RelayRoute
        switch RelayRoute.parse(json: routeJSON) {
        case let .success(value):
            route = value
        case let .failure(error):
            switch error {
            case let .unknownDestination(to):
                return ["ok": false, "error": "bad_route", "outcome": "no destination \(to)"]
            case let .missingField(fields):
                return ["ok": false, "error": "bad_route", "outcome": "needs \(fields)"]
            case .badURL:
                return ["ok": false, "error": "bad_route", "outcome": "bad route"]
            }
        }
        return await self.go(context: context, app: app, request: request, route: route)
    }

    /// Resolves a route and goes there, or offers it as a banner while the person is busy.
    func go(context: AccountContext, app: AuthorizedApplicationContext?, request: RelayAgentControlRequest, route: RelayRoute) async -> [String: Any] {
        let link = route.url.absoluteString
        // Resolve first (nothing moves for a route that leads nowhere).
        let resolved = await self.resolve(context: context, route: route)
        guard case let .ready(target, open) = resolved else {
            if case let .failed(error, extra) = resolved {
                var out: [String: Any] = ["ok": false, "error": error, "outcome": error, "link": link]
                for (k, v) in extra {
                    out[k] = v
                }
                return out
            }
            return ["ok": false, "error": "not_found", "outcome": "not found", "link": link]
        }
        let origin = MattermostSync.agentChat(accountId: context.account.id, channelId: request.channelId)?.peerId
        if let reason = RelayInterruption.shared.busy(context: context, origin: origin) {
            let lang = RelayAgentControl.lang(context)
            let peer = await RelayAgentControl.shared.botPeer(context, botUserId: request.botUserId)
            let text = lang == "ru" ? "Открыть: \(target)" : "Open: \(target)"
            let item = RelayAgentNavigateNotificationItem(context: context, peer: peer, title: request.botDisplayName, text: text, action: {
                let _ = open()
            })
            if RelayAgentControl.shared.holdOverlays {
                // Debug remote's hold: the banner stays until tapped.
                app?.notificationController.setBlocking(item)
            } else {
                app?.notificationController.enqueue(item)
            }
            return ["ok": true, "outcome": "banner", "busy": reason, "target": target, "link": link]
        }
        // Asked from the sheet: «Вернуться» brings back the tab it was over and the sheet itself (AC-NAV-F10).
        let fromSheet = RelayAgentSheetHost.shared.isInFront && RelayAgentSheetHost.shared.sheetPeerId == origin
        let originTab = self.root(app)?.rootTabController?.selectedIndex
        let switchedTab = open()
        if switchedTab, let origin {
            let botUserId = request.botUserId
            RelayAgentControl.shared.showReturnToast(context: context, botUserId: botUserId, botName: request.botDisplayName, target: target, back: { [weak self] in
                if fromSheet, let root = self?.root(app), let tabs = root.rootTabController, let originTab, originTab < tabs.controllers.count {
                    root.popToRoot(animated: false)
                    tabs.selectedIndex = originTab
                    // The sheet comes back from the bar; one the person closed meanwhile stays closed.
                    if RelayAgentSheetHost.shared.sheetPeerId != nil {
                        RelayAgentSheetHost.shared.open(context: context, app: app, quoted: nil)
                    }
                    return
                }
                self?.reopen(context: context, app: app, peerId: origin)
            })
        }
        var out: [String: Any] = ["ok": true, "outcome": "opened", "target": target, "link": link]
        try? await Task.sleep(nanoseconds: 600_000_000)
        out["screen"] = RelayScreenDescriptor.describe(context: context, app: app)["screen"]
        return out
    }

    private func reopen(context: AccountContext, app: AuthorizedApplicationContext?, peerId: EnginePeer.Id) {
        guard let root = self.root(app) else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
        |> deliverOnMainQueue).startStandalone(next: { peer in
            guard let peer else {
                return
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: root, context: context, chatLocation: .peer(peer), keepStack: .always))
        })
    }

    enum Resolved {
        /// A title for the banner and the result, and the opener (true when it switched tabs).
        case ready(String, () -> Bool)
        case failed(String, [String: Any])
    }

    private func linkDestination(_ context: AccountContext, _ route: MattermostLinkRoute) async -> MattermostLinkDestination? {
        let target = MattermostSync.agentLinkTarget(accountId: context.account.id, route: route)
        return await relayAwait(MattermostSync.linkDestination(target: target))
    }

    /// `to: chat`: the chat opens on the Chats tab (AC-NAV-F10), a tab switch when another tab was in front (then
    /// «Вернуться» brings that tab back; rc-2 QA AGEN-012). True when it switched tabs.
    private func openOnChatsTab(_ destination: MattermostLinkDestination, context: AccountContext, app: AuthorizedApplicationContext?) -> Bool {
        guard let root = self.root(app) else {
            return false
        }
        var switched = false
        if let tabs = root.rootTabController, !(tabs.currentController is ChatListController) {
            RelayAgentSheetHost.shared.minimizeIfInFront()
            root.openChats()
            switched = true
        }
        self.open(destination, context: context, app: app)
        return switched
    }

    /// Opens a resolved link destination on the current stack.
    private func open(_ destination: MattermostLinkDestination, context: AccountContext, app: AuthorizedApplicationContext?) {
        guard let root = self.root(app) else {
            return
        }
        RelayAgentSheetHost.shared.minimizeIfInFront()
        switch destination {
        case let .message(peerId, threadId, messageId):
            if let threadId {
                mattermostOpenThread(context: context, navigationController: root, peerId: peerId, threadId: threadId, messageId: messageId)
                return
            }
            let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
            |> deliverOnMainQueue).startStandalone(next: { peer in
                guard let peer else {
                    return
                }
                context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: root, context: context, chatLocation: .peer(peer), subject: .message(id: .id(messageId), highlight: ChatControllerSubject.MessageHighlight(quote: nil), timecode: nil, setupReply: false), keepStack: .always))
            })
        case let .chat(peerId):
            let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
            |> deliverOnMainQueue).startStandalone(next: { peer in
                guard let peer else {
                    return
                }
                context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: root, context: context, chatLocation: .peer(peer), keepStack: .always))
            })
        case .failed:
            break
        }
    }

    private func failure(_ f: MattermostLinkFailure) -> String {
        switch f {
        case .postNotFound, .channelNotFound, .userNotFound:
            return "not_found"
        case .unreachable:
            return "offline"
        }
    }

    func resolve(context: AccountContext, route: RelayRoute) async -> Resolved {
        let accountId = context.account.id
        let lang = RelayAgentControl.lang(context)
        let app = RelayAgentControl.shared.app
        switch route.to {
        case .chats:
            return .ready(lang == "ru" ? "Чаты" : "Chats", { [weak self] in
                // The sheet goes into the bar first: `openChats` pops the root stack, which dropped it with its draft
                // (rc-2 QA AGEN-012).
                RelayAgentSheetHost.shared.minimizeIfInFront()
                self?.root(app)?.openChats()
                return true
            })
        case .chat:
            let reference = route["channel"] ?? route["user"].map { $0.hasPrefix("@") ? $0 : "@" + $0 } ?? route["query"] ?? ""
            let found = MattermostSync.agentChats(accountId: accountId, reference: reference)
            if found.count > 1 {
                return .failed("ambiguous", ["candidates": found.prefix(5).map { ["title": $0.title, "channel": $0.channelId, "handle": $0.handle, "team": $0.teamName ?? ""] }])
            }
            if let chat = found.first {
                return .ready(chat.title, { [weak self] in
                    return self?.openOnChatsTab(.chat(peerId: chat.peerId), context: context, app: app) ?? false
                })
            }
            if reference.hasPrefix("@"), let destination = await self.linkDestination(context, .directMessage(teamName: nil, username: String(reference.dropFirst()))) {
                if case let .failed(f) = destination {
                    return .failed(self.failure(f), [:])
                }
                return .ready(reference, { [weak self] in
                    return self?.openOnChatsTab(destination, context: context, app: app) ?? false
                })
            }
            if reference.hasPrefix("~"), let destination = await self.linkDestination(context, .channel(teamName: nil, channelName: String(reference.dropFirst()))) {
                if case let .failed(f) = destination {
                    return .failed(self.failure(f), [:])
                }
                return .ready(reference, { [weak self] in
                    return self?.openOnChatsTab(destination, context: context, app: app) ?? false
                })
            }
            return .failed("not_found", [:])
        case .thread, .message:
            if let post = route["post"] {
                guard let destination = await self.linkDestination(context, route.to == .thread ? .thread(teamName: nil, rootId: post) : .post(teamName: nil, postId: post)) else {
                    return .failed("not_found", [:])
                }
                if case let .failed(f) = destination {
                    return .failed(self.failure(f), [:])
                }
                let title = route.to == .thread ? (lang == "ru" ? "тред" : "the thread") : (lang == "ru" ? "сообщение" : "the message")
                return .ready(title, { [weak self] in
                    self?.open(destination, context: context, app: app)
                    return false
                })
            }
            // A thread by words: the server's search; one clear result opens, several come back as candidates.
            let query = route["query"] ?? ""
            let found = await MattermostSync.agentSearchPosts(accountId: accountId, query: query, limit: 6)
            var candidates: [[String: Any]] = []
            for messageId in found {
                guard let post = MattermostSync.agentPostId(accountId: accountId, messageId: messageId) else {
                    continue
                }
                let message = await relayAwait(context.engine.data.get(TelegramEngine.EngineData.Item.Messages.Message(id: messageId))) ?? nil
                let text = message?.text ?? ""
                var entry: [String: Any] = ["post": post, "text": String(text.prefix(120))]
                if let channel = MattermostSync.agentChannelId(accountId: accountId, peerId: messageId.peerId),
                   let chat = MattermostSync.agentChat(accountId: accountId, channelId: channel) {
                    entry["chat"] = chat.title
                    entry["channel"] = channel
                }
                candidates.append(entry)
            }
            if candidates.isEmpty {
                return .failed("not_found", [:])
            }
            let words = query.lowercased()
            if candidates.count == 1, let text = candidates[0]["text"] as? String, text.lowercased().contains(words), let post = candidates[0]["post"] as? String,
               let destination = await self.linkDestination(context, .post(teamName: nil, postId: post)), !self.isFailure(destination) {
                return .ready(String(text.prefix(40)), { [weak self] in
                    self?.open(destination, context: context, app: app)
                    return false
                })
            }
            return .failed("ambiguous", ["candidates": Array(candidates.prefix(5))])
        case .profile:
            guard let user = route["user"], let peerId = MattermostSync.agentUserPeerId(accountId: accountId, user: user),
                  let peer = await relayAwait(context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))) ?? nil else {
                return .failed("not_found", [:])
            }
            return .ready(peer.compactDisplayTitle, { [weak self] in
                if let controller = context.sharedContext.makePeerInfoController(context: context, updatedPresentationData: nil, peer: peer, mode: .generic, avatarInitiallyExpanded: false, fromChat: false, requestsContext: nil) {
                    self?.push(controller, app: app)
                }
                return false
            })
        case .settings:
            let pageId = route["page"] ?? route["setting"].flatMap { RelaySettingsCatalog.descriptor($0)?.page } ?? "settings"
            guard let page = RelaySettingsCatalog.page(pageId) else {
                return .failed("not_found", ["detail": "no settings page \(pageId)"])
            }
            let path = route["setting"].flatMap { RelaySettingsCatalog.descriptor($0) }.map { RelayRouteExecutor.settingPath($0, page: page) } ?? page.path
            return .ready(lang == "ru" ? page.ru : page.en, { [weak self] in
                self?.openPage(context: context, app: app, page: page.id, path: path)
                return false
            })
        case .hub:
            return .ready(lang == "ru" ? "Хаб" : "Hub", {
                RelayHubRelayHost.active?.open(source: nil)
                return false
            })
        case .apps:
            return .ready(lang == "ru" ? "Приложения" : "Apps", { [weak self] in
                guard let root = self?.root(app), let tabs = root.rootTabController,
                      let index = tabs.controllers.firstIndex(where: { $0 is RelayAppsTabController }) else {
                    return false
                }
                RelayAgentSheetHost.shared.minimizeIfInFront()
                root.popToRoot(animated: false)
                tabs.selectedIndex = index
                return true
            })
        case .app:
            let appId = route["app"] ?? ""
            return .ready(appId, { [weak self] in
                RelayAgentSheetHost.shared.minimizeIfInFront()
                RelayAppsOpening.open(context: context, appId: appId, over: nil, sourceView: nil, navigationController: self?.root(app))
                return false
            })
        case .browser:
            guard let url = route["url"] else {
                return .failed("bad_route", [:])
            }
            return .ready(url, { [weak self] in
                self?.push(BrowserScreen(context: context, subject: .webPage(url: url)), app: app)
                return false
            })
        case .search:
            let query = route["query"] ?? ""
            return .ready(query, { [weak self] in
                RelayAgentSheetHost.shared.minimizeIfInFront()
                self?.root(app)?.openChatsController(activateSearch: true, query: query)
                return true
            })
        case .folder:
            let reference = (route["folder"] ?? "").lowercased()
            let filters = await relayAwait(context.engine.peers.currentChatListFilters()) ?? []
            var folderId: Int32?
            var title = reference
            for filter in filters {
                if case let .filter(id, filterTitle, _, _) = filter, String(id) == reference || filterTitle.text.lowercased() == reference {
                    folderId = id
                    title = filterTitle.text
                }
            }
            guard let folderId else {
                return .failed("not_found", [:])
            }
            return .ready(title, { [weak self] in
                guard let root = self?.root(app) else {
                    return false
                }
                root.openChats()
                root.chatListController?.navigateToFolder(folderId: folderId, completion: {})
                return true
            })
        case .agent:
            return .ready(lang == "ru" ? "Агент" : "Agent", {
                RelayAgentSheetHost.shared.open(context: context, app: app, quoted: nil)
                return false
            })
        case .back:
            return .failed("bad_route", ["detail": "back is not a destination"])
        }
    }

    private func isFailure(_ destination: MattermostLinkDestination) -> Bool {
        if case .failed = destination {
            return true
        }
        return false
    }

    // MARK: Settings pages

    /// Opens a settings page (on the current stack) with a row in view: Telegram's settings router for Telegram's
    /// pages, Relay's own pages directly.
    func openPage(context: AccountContext, app: AuthorizedApplicationContext?, page: String, path: String) {
        guard let root = self.root(app) else {
            return
        }
        RelayAgentSheetHost.shared.minimizeIfInFront()
        let accountId = context.account.id
        var controller: ViewController?
        switch path {
        case "":
            root.openSettings(edit: false)
            return
        case "relay:devices":
            controller = mattermostDevicesController(context: context)
        case "relay:cloud-browser":
            controller = relayCloudBrowserController(context: context, request: { method, path, body in
                return await MattermostSync.agentBrowserRequest(accountId: accountId, method: method, path: path, body: body, timeout: 10.0)
            })
        case "relay:agent-progress":
            controller = relayAgentProgressController(context: context)
        case "relay:agent":
            controller = relayAgentSettingsController(context: context)
        case "relay:agent-model":
            controller = relayAgentModelSettingsPage(context: context)
        case "relay:status":
            controller = mattermostStatusController(context: context, openCustomStatus: { [weak self] in
                self?.openPage(context: context, app: app, page: "custom_status", path: "relay:custom-status")
            })
        case "relay:custom-status":
            controller = mattermostCustomStatusController(context: context, pickEmoji: { [weak root] sourceView, completion in
                guard let root else {
                    return nil
                }
                return mattermostPickEmoji(context: context, sourceView: sourceView, present: { picker in
                    (root.topViewController as? ViewController)?.present(picker, in: .window(.root))
                }, completion: completion)
            })
        case "relay:push":
            controller = MattermostUIHooks.makeNotificationPreferencesController?(context)
        case "relay:saved-posts":
            controller = MattermostPostListController(context: context, kind: .saved)
        case "relay:about":
            controller = relayAboutController(context: context)
        default:
            handleSettingsPathUrl(context: context, path: path, navigationController: root, completion: { [weak self, weak root] found in
                if found, let top = root?.topViewController as? ViewController {
                    self?.remember(top, page: page, row: path)
                } else if !found, let self, let pagePath = RelaySettingsCatalog.page(page)?.path, pagePath != path {
                    // A row the router does not know: its page, without the row.
                    self.openPage(context: context, app: app, page: page, path: pagePath)
                }
            })
            return
        }
        if let controller {
            self.remember(controller, page: page, row: nil)
            root.pushViewController(controller)
        }
    }

    /// The setting's page with its row in view (and flashing where the screen flashes focused rows).
    func openSetting(context: AccountContext, app: AuthorizedApplicationContext?, descriptor: RelaySettingDescriptor) async -> Bool {
        guard let page = RelaySettingsCatalog.page(descriptor.page) else {
            return false
        }
        self.openPage(context: context, app: app, page: page.id, path: RelayRouteExecutor.settingPath(descriptor, page: page))
        return true
    }

    /// The router path for a setting's row: its Settings-search id, or its page's path for Relay's own rows (which
    /// the router does not know).
    static func settingPath(_ descriptor: RelaySettingDescriptor, page: (id: String, ru: String, en: String, path: String)) -> String {
        let row = descriptor.row
        return row.isEmpty || row.hasPrefix("relay/") || row.hasPrefix("mattermost") ? page.path : row
    }
}
