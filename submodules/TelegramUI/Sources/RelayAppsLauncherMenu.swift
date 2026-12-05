import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import ContextUI
import MattermostSync
import RelayApps
import RelayAppsCore
import ChatTextInputPanelNode

// MATTERMOST: the launcher menu and apps in chats (docs/relay-nav-activity-hub.md §3, §4).
// - The Apps button's long press (phone) / the Apps side item's (iPad): two widget peeks, up to four recent apps, Hub
//   (when the Hub has widgets, `RelayHubBridge`), All Apps.
// - The composer's Apps icon in an ordinary chat: the same menu.
// - The composer's Apps pill in a bot's DM (and its forum's topics): that bot's widgets and apps; with one app and no
//   widgets the tap opens it at once. Apps open per their open mode: the card over the chat, or full screen.
@MainActor
enum RelayAppsLauncher {
    /// Where the menu was asked for: the chat it opens over (cards) and the view it points at.
    struct Origin {
        /// The screen a card goes over (a chat, or the tab on screen) and the menu is presented from.
        weak var chatController: ViewController?
        weak var sourceView: UIView?
        /// The tab's long press: the extracted item view (the menu comes out of the button).
        var actionsPosition: ContextControllerReferenceViewInfo.ActionsPosition
    }

    #if DEBUG
    /// Debug remote (`nav do=state`): what the last menu listed, as titles, and whether one is up.
    static var lastItems: [String] = []
    static weak var lastMenu: ContextController?
    #endif

    /// Wires the Apps tab's long press and the composer's slot for `root`'s account.
    static func install(root: TelegramRootController, context: AccountContext, appsController: RelayAppsTabController) {
        appsController.tabBarItemContextActionType = .always
        appsController.tabBarContextActionImpl = { [weak root] sourceView, gesture in
            MainActor.assumeIsolated {
                guard let root else { return }
                // Cards from this menu go over the tab on screen.
                self.present(root: root, context: context, bot: nil, origin: Origin(chatController: root.rootTabController?.currentController, sourceView: sourceView.contentView, actionsPosition: .top), gesture: gesture)
            }
        }
        let accountId = context.account.id
        RelayComposerApps.mode = { context, peer, chatController in
            return MainActor.assumeIsolated {
                return self.composerMode(context: context, accountId: accountId, peer: peer, chatController: chatController)
            }
        }
        RelayComposerApps.tapped = { [weak root] context, peer, sourceView, chatController in
            MainActor.assumeIsolated {
                guard let root, context.account.id == accountId else { return }
                self.composerTapped(root: root, context: context, accountId: accountId, peer: peer, sourceView: sourceView, chatController: chatController)
            }
        }
    }

    /// What the composer's slot shows (`RelayComposerApps.mode`).
    private static func composerMode(context: AccountContext, accountId: AccountRecordId, peer: EnginePeer?, chatController: ViewController?) -> RelayComposerAppsMode {
        guard MattermostBackend.isEnabled, context.account.id == accountId, let chat = chatController as? ChatControllerImpl, chat.subject == nil else {
            return .none
        }
        guard let manager = RelayAppsManager.existing(account: RelayAppsAccountKey(accountId: accountId)), !manager.apps.isEmpty else {
            return .none
        }
        if let botId = self.botUserId(context: context, peer: peer) {
            let apps = manager.apps.filter { $0.botUserId == botId }
            if !apps.isEmpty {
                return .pill(title: "Apps", dot: apps.contains(where: { manager.badge($0.id) != nil }))
            }
        }
        return .icon
    }

    /// The slot's tap (`RelayComposerApps.tapped`): the launcher, or the bot's menu.
    private static func composerTapped(root: TelegramRootController, context: AccountContext, accountId: AccountRecordId, peer: EnginePeer?, sourceView: UIView, chatController: ViewController?) {
        chatController?.view.endEditing(true)
        let bot = self.botUserId(context: context, peer: peer).flatMap { botId -> String? in
            guard let manager = RelayAppsManager.existing(account: RelayAppsAccountKey(accountId: accountId)) else { return nil }
            return manager.apps.contains(where: { $0.botUserId == botId }) ? botId : nil
        }
        self.present(root: root, context: context, bot: bot, origin: Origin(chatController: chatController, sourceView: sourceView, actionsPosition: .top), gesture: nil)
    }

    /// The Mattermost user id of a bot peer (a DM with a bot), nil for anything else.
    static func botUserId(context: AccountContext, peer: EnginePeer?) -> String? {
        guard case let .user(user) = peer, user.botInfo != nil else {
            return nil
        }
        return MattermostDirectory.userProfile(accountId: context.account.id, peerId: user.id)?.userId
    }

    /// The menu (`bot`: only that bot's apps and widgets; one app and no widgets opens it directly).
    @discardableResult
    static func present(root: TelegramRootController, context: AccountContext, bot: String?, origin: Origin, gesture: ContextGesture?) -> Bool {
        let manager = RelayAppsManager.manager(accountId: context.account.id)
        let recents = RelayAppsRecents.recents(for: manager)
        let model: RelayAppsLauncherModel
        if let bot {
            let full = recents.launcher(bot: bot)
            let botApps = manager.apps.filter { $0.botUserId == bot && manager.hasPage($0.id) }
            // The bot's apps, all of them (recently used first); its widgets last used first.
            var apps = full.apps
            for app in botApps.sorted(by: { $0.updatedAt > $1.updatedAt }) where !apps.contains(app.id) {
                apps.append(app.id)
            }
            model = RelayAppsLauncherModel(widgetPeeks: full.widgetPeeks, apps: apps)
            if model.widgetPeeks.isEmpty, model.apps.count == 1 {
                gesture?.cancel()
                RelayAppsOpening.open(context: context, appId: model.apps[0], over: origin.chatController, sourceView: origin.sourceView, navigationController: root)
                return true
            }
        } else {
            model = recents.launcher()
        }
        let items = self.items(root: root, context: context, manager: manager, model: model, bot: bot, origin: origin)
        guard !items.isEmpty, let sourceView = origin.sourceView else {
            gesture?.cancel()
            return false
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let controller = makeContextController(context: context, presentationData: presentationData, source: .reference(RelayAppsLauncherReferenceSource(sourceView: sourceView, actionsPosition: origin.actionsPosition)), items: .single(ContextController.Items(content: .list(items))), recognizer: nil, gesture: gesture)
        #if DEBUG
        self.lastMenu = controller
        #endif
        let presenter: ViewController? = origin.chatController ?? root.rootTabController
        presenter?.presentInGlobalOverlay(controller)
        return presenter != nil
    }

    private static func items(root: TelegramRootController, context: AccountContext, manager: RelayAppsManager, model: RelayAppsLauncherModel, bot: String?, origin: Origin) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        var titles: [String] = []
        let openOrigin = origin
        for peek in model.widgetPeeks {
            guard let app = manager.app(peek.app) else { continue }
            let name = manager.layout.widget(peek.app, peek.widget)?.name ?? peek.widget
            let picture = RelayAppsOpening.widgetPicture(manager: manager, appId: peek.app, widget: peek.widget) ?? RelayAppIcon.image(app, size: 40.0)
            titles.append("widget:\(peek.app)/\(peek.widget)")
            items.append(.action(ContextMenuActionItem(text: name, textLayout: .secondLineWithValue(app.name), icon: { _ in nil }, iconSource: ContextMenuActionItemIconSource(size: CGSize(width: 64.0, height: 40.0), contentMode: .scaleAspectFill, cornerRadius: 10.0, signal: .single(picture)), iconPosition: .left, action: { [weak root] _, f in
                f(.dismissWithoutContent)
                MainActor.assumeIsolated {
                    RelayAppsOpening.openWidget(context: context, appId: peek.app, widget: peek.widget, over: openOrigin.chatController, sourceView: openOrigin.sourceView, navigationController: root)
                }
            })))
        }
        if !items.isEmpty && !model.apps.isEmpty {
            items.append(.separator)
        }
        for appId in model.apps {
            guard let app = manager.app(appId) else { continue }
            let icon = RelayAppIcon.image(app, size: 30.0)
            let subtitle = bot == nil ? app.botName : relayAppAge(sinceMs: app.updatedAt)
            titles.append("app:\(appId)")
            items.append(.action(ContextMenuActionItem(text: app.name, textLayout: .secondLineWithValue(subtitle), badge: manager.badge(appId).map { ContextMenuActionBadge(value: $0, color: .accent) }, icon: { _ in nil }, iconSource: ContextMenuActionItemIconSource(size: CGSize(width: 30.0, height: 30.0), cornerRadius: 8.0, signal: .single(icon)), iconPosition: .left, action: { [weak root] _, f in
                f(.dismissWithoutContent)
                MainActor.assumeIsolated {
                    RelayAppsOpening.open(context: context, appId: appId, over: openOrigin.chatController, sourceView: openOrigin.sourceView, navigationController: root)
                }
            })))
        }
        if !items.isEmpty {
            items.append(.separator)
        }
        let hubAvailable = RelayHubBridge.isAvailable()
        if bot == nil && hubAvailable {
            titles.append("hub")
            // The Hub's top tile as a peek (its kept picture), else a symbol.
            let isDark = context.sharedContext.currentPresentationData.with { $0 }.theme.overallDarkAppearance
            let hubPicture = RelayHubRelayHost.active?.store.peekPicture(dark: isDark)
            items.append(.action(ContextMenuActionItem(text: "Hub", icon: { theme in
                return hubPicture == nil ? generateTintedImage(image: UIImage(systemName: "rectangle.stack"), color: theme.contextMenu.primaryColor) : nil
            }, iconSource: hubPicture.map { ContextMenuActionItemIconSource(size: CGSize(width: 64.0, height: 36.0), contentMode: .scaleAspectFill, cornerRadius: 9.0, signal: .single($0)) }, iconPosition: hubPicture == nil ? .right : .left, action: { _, f in
                f(.dismissWithoutContent)
                MainActor.assumeIsolated {
                    RelayHubBridge.open(openOrigin.sourceView)
                }
            })))
        }
        titles.append("all-apps")
        items.append(.action(ContextMenuActionItem(text: "All Apps", icon: { theme in
            return generateTintedImage(image: UIImage(systemName: "square.grid.2x2"), color: theme.contextMenu.primaryColor)
        }, action: { [weak root] _, f in
            f(.dismissWithoutContent)
            root?.relaySelectAppsTab()
        })))
        #if DEBUG
        self.lastItems = titles
        #endif
        return items
    }
}

private final class RelayAppsLauncherReferenceSource: ContextReferenceContentSource {
    let keepInPlace: Bool = true
    private let sourceView: UIView
    private let actionsPosition: ContextControllerReferenceViewInfo.ActionsPosition

    init(sourceView: UIView, actionsPosition: ContextControllerReferenceViewInfo.ActionsPosition) {
        self.sourceView = sourceView
        self.actionsPosition = actionsPosition
    }

    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: mainWindowScreenBounds, actionsPosition: self.actionsPosition)
    }
}

extension TelegramRootController {
    /// "All Apps": the Apps tab, over whatever was pushed.
    func relaySelectAppsTab() {
        guard let tabs = self.rootTabController, let index = tabs.controllers.firstIndex(where: { $0 is RelayAppsTabController }) else {
            return
        }
        self.popToRoot(animated: true)
        tabs.selectedIndex = index
    }
}
