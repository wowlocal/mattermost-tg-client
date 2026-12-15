import Foundation
import UIKit
import AsyncDisplayKit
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

    /// The bot DM pill's menu: this many of the bot's apps at most (the rest under All Apps).
    static let maxBotApps = 5

    private struct ComposerObserver {
        weak var manager: RelayAppsManager?
        var token: Int
    }
    /// The manager observer that re-lays out the composers, per account (a new root replaces its account's).
    private static var composerObservers: [AccountRecordId: ComposerObserver] = [:]

    #if DEBUG
    /// Debug remote (`nav do=state`): what the last menu listed, as titles, and whether one is up.
    static var lastItems: [String] = []
    static weak var lastMenu: ContextController?
    #endif

    /// Wires the Apps tab's long press and the composer's slot for `root`'s account.
    static func install(root: TelegramRootController, context: AccountContext, appsController: RelayAppsTabController) {
        appsController.tabBarItemContextActionType = .always
        RelayComposerApps.newLabel = { RelayAppsStrings.current.badge("New").lowercased() }
        // The recents hook onto the manager now, so every app used from here on counts.
        let manager = RelayAppsManager.manager(accountId: context.account.id)
        let _ = RelayAppsRecents.recents(for: manager)
        // The composer decides icon or pill when it lays out: when the apps or their badges change (the list loads after
        // the chat opened, a bot's app gets a badge), the chats on the stack lay out again.
        if let previous = self.composerObservers[context.account.id] {
            self.composerObservers[context.account.id] = nil
            previous.manager?.removeObserver(previous.token)
        }
        var lastKey = ""
        let token = manager.addObserver { [weak root, weak manager] in
            guard let root, let manager else { return }
            let key = manager.apps.map { "\($0.id):\($0.botUserId):\(manager.badge($0.id) ?? "")" }.joined(separator: ",")
            guard key != lastKey else { return }
            lastKey = key
            for case let chat as ChatControllerImpl in root.viewControllers where chat.isViewLoaded {
                chat.requestLayout(transition: .immediate)
            }
        }
        self.composerObservers[context.account.id] = ComposerObserver(manager: manager, token: token)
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
                return .pill(title: RelayAppsStrings.current.apps, dot: apps.contains(where: { manager.badge($0.id) != nil }))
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
            // The bot's two widget peeks (last used first), then at most five of its apps, recently used first, then
            // the newest; the rest are in All Apps.
            var apps = full.apps
            for app in botApps.sorted(by: { $0.updatedAt > $1.updatedAt }) where !apps.contains(app.id) {
                apps.append(app.id)
            }
            model = RelayAppsLauncherModel(widgetPeeks: Array(full.widgetPeeks.prefix(RelayAppsLauncherModel.maxPeeks)), apps: Array(apps.prefix(RelayAppsLauncher.maxBotApps)))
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

    /// A row badge's width with its gap, as Telegram's context menu draws it (ContextControllerActionsStackNode: NEW
    /// in bold 11 pt capitals, 5 pt each side; others regular 13 pt).
    static func badgeWidth(_ value: String, strings: RelayAppsStrings) -> CGFloat {
        let isNew = value == "New"
        let text = strings.badge(value)
        let font = isNew ? Font.bold(11.0) : Font.regular(13.0)
        let width = ceil(((isNew ? text.uppercased() : text) as NSString).size(withAttributes: [.font: font]).width)
        return width + 10.0 + 8.0
    }

    /// `text` cut with "…" to fit `width` points at the menu's text size.
    static func truncated(_ text: String, width: CGFloat, fontSize: CGFloat) -> String {
        let font = Font.regular(fontSize)
        func fits(_ value: String) -> Bool {
            return (value as NSString).size(withAttributes: [.font: font]).width <= width
        }
        if fits(text) {
            return text
        }
        var characters = Array(text)
        while !characters.isEmpty {
            characters.removeLast()
            let candidate = String(characters).trimmingCharacters(in: .whitespaces) + "…"
            if fits(candidate) {
                return candidate
            }
        }
        return "…"
    }

    private static func items(root: TelegramRootController, context: AccountContext, manager: RelayAppsManager, model: RelayAppsLauncherModel, bot: String?, origin: Origin) -> [ContextMenuItem] {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        var items: [ContextMenuItem] = []
        var titles: [String] = []
        let openOrigin = origin
        for peek in model.widgetPeeks {
            guard let app = manager.app(peek.app) else { continue }
            let name = manager.layout.widget(peek.app, peek.widget)?.name ?? peek.widget
            let snapshot = RelayAppsOpening.widgetPicture(manager: manager, appId: peek.app, widget: peek.widget)
            titles.append("widget:\(peek.app)/\(peek.widget)")
            // A real peek above the rows: the widget's picture at a readable size (about 2:1), its name under it.
            items.append(.custom(RelayWidgetPeekContextItem(picture: snapshot ?? RelayAppIcon.image(app, size: 44.0), isPlaceholder: snapshot == nil, caption: "\(name) · \(app.name)", open: { [weak root] in
                MainActor.assumeIsolated {
                    RelayAppsOpening.openWidget(context: context, appId: peek.app, widget: peek.widget, over: openOrigin.chatController, sourceView: openOrigin.sourceView, navigationController: root)
                }
            }), false))
        }
        if !items.isEmpty && !model.apps.isEmpty {
            items.append(.separator)
        }
        // The bot's name only when the rows come from more than one bot (in a bot's DM, or with one bot's apps, it is
        // obvious); then the age alone, short, so "<bot> · 4m ago" fits the menu's width.
        let showsBot = bot == nil && Set(model.apps.compactMap { manager.app($0)?.botUserId }).count > 1
        for appId in model.apps {
            guard let app = manager.app(appId) else { continue }
            let icon = RelayAppIcon.image(app, size: 30.0)
            let strings = RelayAppsStrings.current
            // The row's text width: what the title had beside the English NEW (pipeline CHAT-025: Russian cut both lines).
            let textWidth = 120.0 + self.badgeWidth("New", strings: RelayAppsStrings(.en))
            let subtitle: String
            if showsBot {
                subtitle = "\(app.botName) · " + strings.ago(sinceMs: app.updatedAt)
            } else {
                // «обновлено 24 мин назад» when it fits the row, else Telegram's short form «24 мин назад».
                let full = strings.updatedAgo(sinceMs: app.updatedAt)
                let subtitleFont = Font.regular(floor(presentationData.listsFontSize.baseDisplaySize * 14.0 / 17.0))
                subtitle = (full as NSString).size(withAttributes: [.font: subtitleFont]).width <= textWidth ? full : strings.ago(sinceMs: app.updatedAt)
            }
            titles.append("app:\(appId)")
            // With a badge the name is cut, never the badge (the row would push the badge past the menu's edge): the
            // badge's own width in this language comes off the row (Russian «НОВОЕ» is wider than NEW; CHAT-025).
            let badgeValue = manager.badge(appId)
            let title = badgeValue.map { self.truncated(app.name, width: max(60.0, textWidth - self.badgeWidth($0, strings: strings)), fontSize: presentationData.listsFontSize.baseDisplaySize) } ?? app.name
            items.append(.action(ContextMenuActionItem(text: title, textLayout: .secondLineWithValue(subtitle), badge: badgeValue.map { ContextMenuActionBadge(value: strings.badge($0), color: $0 == "New" ? .new : .accent) }, icon: { _ in nil }, iconSource: ContextMenuActionItemIconSource(size: CGSize(width: 30.0, height: 30.0), cornerRadius: 8.0, signal: .single(icon)), iconPosition: .left, action: { [weak root] _, f in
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
            // A glyph: the Hub's top tile at row size was a picture nobody could read.
            items.append(.action(ContextMenuActionItem(text: RelayAppsStrings.current.hub, icon: { theme in
                return generateTintedImage(image: UIImage(systemName: "rectangle.stack"), color: theme.contextMenu.primaryColor)
            }, action: { _, f in
                f(.dismissWithoutContent)
                MainActor.assumeIsolated {
                    RelayHubBridge.open(openOrigin.sourceView)
                }
            })))
        }
        titles.append("all-apps")
        items.append(.action(ContextMenuActionItem(text: RelayAppsStrings.current.allApps, icon: { theme in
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
        // The menu stays clear of the status bar (and the clock), and next to the button it came from.
        var area = mainWindowScreenBounds
        let topInset = max(20.0, self.sourceView.window?.safeAreaInsets.top ?? 0.0) + 8.0
        area.origin.y += topInset
        area.size.height -= topInset
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: area, actionsPosition: self.actionsPosition)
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

/// A widget peek in the launcher menu: its picture at a readable size (fitted into 2:1, rounded), its name and app under
/// it; a tap opens the widget's app as the menu's rows do.
private final class RelayWidgetPeekContextItem: ContextMenuCustomItem {
    let picture: UIImage
    let isPlaceholder: Bool
    let caption: String
    let open: () -> Void

    init(picture: UIImage, isPlaceholder: Bool, caption: String, open: @escaping () -> Void) {
        self.picture = picture
        self.isPlaceholder = isPlaceholder
        self.caption = caption
        self.open = open
    }

    func node(presentationData: PresentationData, getController: @escaping () -> ContextControllerProtocol?, actionSelected: @escaping (ContextMenuActionResult) -> Void) -> ContextMenuCustomNode {
        return RelayWidgetPeekContextItemNode(item: self, presentationData: presentationData, actionSelected: actionSelected)
    }
}

private final class RelayWidgetPeekContextItemNode: ASDisplayNode, ContextMenuCustomNode {
    private static let preferredWidth: CGFloat = 240.0
    private static let inset: CGFloat = 12.0

    private let item: RelayWidgetPeekContextItem
    private let actionSelected: (ContextMenuActionResult) -> Void
    private let highlightNode = ASDisplayNode()
    private let frameNode = ASDisplayNode()
    private let imageNode = ASImageNode()
    private let captionNode = ImmediateTextNode()

    var needsSeparator: Bool {
        return false
    }

    var needsPadding: Bool {
        return false
    }

    init(item: RelayWidgetPeekContextItem, presentationData: PresentationData, actionSelected: @escaping (ContextMenuActionResult) -> Void) {
        self.item = item
        self.actionSelected = actionSelected
        super.init()
        self.highlightNode.alpha = 0.0
        self.addSubnode(self.highlightNode)
        self.frameNode.cornerRadius = 14.0
        self.frameNode.clipsToBounds = true
        self.addSubnode(self.frameNode)
        self.imageNode.image = item.picture
        self.imageNode.displaysAsynchronously = false
        self.imageNode.contentMode = .scaleAspectFit
        self.frameNode.addSubnode(self.imageNode)
        self.captionNode.maximumNumberOfLines = 1
        self.captionNode.truncationType = .end
        self.captionNode.displaysAsynchronously = false
        self.addSubnode(self.captionNode)
        self.isAccessibilityElement = true
        self.accessibilityLabel = item.caption
        self.accessibilityTraits = .button
        self.updateTheme(presentationData: presentationData)
    }

    func updateLayout(constrainedWidth: CGFloat, constrainedHeight: CGFloat) -> (CGSize, (CGSize, ContainedViewLayoutTransition) -> Void) {
        let inset = RelayWidgetPeekContextItemNode.inset
        let width = min(constrainedWidth, RelayWidgetPeekContextItemNode.preferredWidth)
        // About 2:1, at most 96 pt tall, so two peeks and five rows fit above the button.
        let box = CGSize(width: width - inset * 2.0, height: min(96.0, floor((width - inset * 2.0) / 2.0)))
        let captionSize = self.captionNode.updateLayout(CGSize(width: box.width, height: 40.0))
        let height = inset + box.height + 6.0 + captionSize.height + 8.0
        return (CGSize(width: width, height: height), { [weak self] size, transition in
            guard let self else { return }
            let boxWidth = size.width - inset * 2.0
            let boxFrame = CGRect(x: inset, y: inset, width: boxWidth, height: box.height)
            transition.updateFrame(node: self.highlightNode, frame: CGRect(origin: .zero, size: size))
            // The picture fitted into the 2:1 box and the rounded frame around the picture itself, so it is one shape
            // (a grey frame around a narrower picture read as a second tile); a placeholder (the app's icon) at its own
            // size, centred on the grey frame.
            let imageSize = self.item.picture.size
            var scale = min(boxFrame.width / max(1.0, imageSize.width), boxFrame.height / max(1.0, imageSize.height))
            if self.item.isPlaceholder {
                scale = min(scale, 1.0)
            }
            let fitted = CGSize(width: floor(imageSize.width * scale), height: floor(imageSize.height * scale))
            if self.item.isPlaceholder {
                transition.updateFrame(node: self.frameNode, frame: boxFrame)
                transition.updateFrame(node: self.imageNode, frame: CGRect(x: floor((boxFrame.width - fitted.width) / 2.0), y: floor((boxFrame.height - fitted.height) / 2.0), width: fitted.width, height: fitted.height))
            } else {
                transition.updateFrame(node: self.frameNode, frame: CGRect(x: boxFrame.minX, y: boxFrame.minY, width: fitted.width, height: fitted.height))
                transition.updateFrame(node: self.imageNode, frame: CGRect(origin: .zero, size: fitted))
            }
            let captionFrame = CGRect(x: inset + 2.0, y: boxFrame.maxY + 6.0, width: min(captionSize.width, boxWidth), height: captionSize.height)
            transition.updateFrame(node: self.captionNode, frame: captionFrame)
        })
    }

    func updateTheme(presentationData: PresentationData) {
        let theme = presentationData.theme.contextMenu
        self.highlightNode.backgroundColor = theme.itemHighlightedBackgroundColor
        // A widget's picture is drawn for glass (transparent around its text): the frame is its tile, with a hairline.
        self.frameNode.borderWidth = self.item.isPlaceholder ? 0.0 : 0.5
        self.frameNode.borderColor = theme.itemSeparatorColor.cgColor
        self.frameNode.backgroundColor = self.item.isPlaceholder ? theme.itemSeparatorColor.withAlphaComponent(0.35) : (presentationData.theme.overallDarkAppearance ? UIColor(white: 1.0, alpha: 0.10) : UIColor(white: 1.0, alpha: 0.7))
        self.captionNode.attributedText = NSAttributedString(string: self.item.caption, font: Font.regular(13.0), textColor: theme.secondaryColor)
    }

    func canBeHighlighted() -> Bool {
        return true
    }

    func updateIsHighlighted(isHighlighted: Bool) {
        self.highlightNode.alpha = isHighlighted ? 1.0 : 0.0
    }

    func performAction() {
        self.actionSelected(.dismissWithoutContent)
        self.item.open()
    }
}
