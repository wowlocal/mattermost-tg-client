import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import AvatarNode
import MattermostSync
import BrowserUI
import RelayAppsCore

/// Relay's host of the Hub (docs/relay-nav-activity-hub.md, §5): one per account, made by the agent coordinator when
/// the account comes on screen. It sets `RelayHubBridge` (the launcher's Hub row, the chat list's hint) and
/// `RelayHubPresenter` (the pulls, the avatars) for the account on screen, shows the panel over the root navigation
/// (the whole window: the panel hangs from the screen's navigation bar and dims the rest), and does what a tile leads
/// to: the bot's chat, a post's chat, an app full screen, a web page in the in-app browser. The Hub is closed before
/// anything is pushed.
@MainActor
public final class RelayHubRelayHost: RelayHubPanelHost {
    private static var hosts: [AccountRecordId: RelayHubRelayHost] = [:]

    /// The account's host, made once; `install` again (an account switch back) points it at the new context and makes
    /// it the one the bridge and the presenter use.
    @discardableResult
    public static func install(context: AccountContext, rootController: NavigationController) -> RelayHubRelayHost {
        // Telegram's menus and sheets for the Hub's and the Apps' long presses, and Telegram's language for Relay's words.
        RelayTelegramMenus.install(context: context)
        let host: RelayHubRelayHost
        if let existing = self.hosts[context.account.id] {
            host = existing
            host.context = context
            host.rootController = rootController
        } else {
            host = RelayHubRelayHost(context: context, rootController: rootController)
            self.hosts[context.account.id] = host
        }
        for other in self.hosts.values where other !== host {
            other.close(animated: false)
        }
        host.activate()
        return host
    }

    public static func host(accountId: AccountRecordId) -> RelayHubRelayHost? {
        return self.hosts[accountId]
    }

    /// The host the bridge points at (the account on screen).
    public private(set) static weak var active: RelayHubRelayHost?

    public let accountId: AccountRecordId
    private weak var context: AccountContext?
    private weak var rootController: NavigationController?
    public let store: RelayHubStore
    public private(set) var panel: RelayHubPanel?
    private var panelController: RelayHubPanelHostController?
    private var theme: RelayAppsTheme
    private var presentationDisposable: Disposable?
    private var observer: Int?
    private var avatars: [String: UIImage] = [:]
    private var avatarWaiters: [String: [@MainActor (UIImage?) -> Void]] = [:]
    private var avatarDisposables = DisposableSet()
    /// The chat lists' inline Hubs this host made (their theme follows).
    private let inlineViews = NSHashTable<RelayHubInlineView>.weakObjects()
    /// What the last tile tap or menu did (DEBUG state).
    public private(set) var lastAction: [String: Any] = [:]

    private init(context: AccountContext, rootController: NavigationController) {
        self.accountId = context.account.id
        self.context = context
        self.rootController = rootController
        let apps = RelayAppsManager.manager(accountId: context.account.id)
        self.store = RelayHubStore.store(for: apps)
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        self.theme = RelayAppsTheme(presentationTheme: presentationData.theme)
        self.store.host.setTheme(self.theme)
        self.presentationDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            guard let self else {
                return
            }
            let theme = RelayAppsTheme(presentationTheme: presentationData.theme)
            self.theme = theme
            self.store.host.setTheme(theme)
            self.panel?.setTheme(theme)
            for inline in self.inlineViews.allObjects {
                inline.setTheme(theme)
            }
        })
        self.observer = self.store.addObserver { [weak self] in
            guard let self, RelayHubRelayHost.active === self else {
                return
            }
            RelayHubBridge.notifyChanged()
        }
        self.store.pull(reason: "launch")
    }

    deinit {
        self.presentationDisposable?.dispose()
        self.avatarDisposables.dispose()
    }

    /// The bridge and the presenter follow this account.
    private func activate() {
        RelayHubRelayHost.active = self
        RelayHubBridge.isAvailable = { [weak self] in
            return self?.store.isAvailable ?? false
        }
        RelayHubBridge.hasUnseenChanges = { [weak self] in
            return self?.store.hasUnseenChanges ?? false
        }
        RelayHubBridge.hintBotIds = { [weak self] in
            return self?.store.hintBotIds ?? []
        }
        RelayHubBridge.hintState = { [weak self] in
            return self?.store.hintState ?? .none
        }
        RelayHubBridge.open = { [weak self] source in
            self?.open(source: source)
        }
        RelayHubPresenter.beginPull = { [weak self] source, top, column in
            return self?.beginPull(source: source, top: top, column: column)
        }
        RelayHubPresenter.openAt = { [weak self] _, top, column in
            self?.open(top: top, column: column, animated: true)
        }
        RelayHubPresenter.isOpen = { [weak self] in
            return self?.panel != nil
        }
        RelayHubPresenter.hintLabel = { [weak self] in
            return self?.store.hintLabel
        }
        RelayHubPresenter.makeInline = { [weak self] in
            guard let self else {
                return nil
            }
            let view = RelayHubInlineView(store: self.store, theme: self.theme)
            view.host = self
            self.inlineViews.add(view)
            return view
        }
        RelayHubPresenter.inlineIsCurrent = { [weak self] view in
            return view.store === self?.store
        }
        RelayHubPresenter.avatar = { [weak self] bot, size, completion in
            guard let self else {
                completion(nil)
                return
            }
            self.avatar(bot: bot, size: size, completion: completion)
        }
        RelayHubBridge.notifyChanged()
    }

    // MARK: Presenting

    private var container: UIView? {
        guard let root = self.rootController, root.isViewLoaded, root.view.window != nil else {
            return nil
        }
        return root.view
    }

    private func makePanel(top: CGFloat, column: CGRect) -> RelayHubPanel? {
        guard let container = self.container else {
            return nil
        }
        // A panel still up (or still animating away) goes now, with its controller and its watch.
        self.panel?.close(animated: false)
        self.panelController?.view.removeFromSuperview()
        self.panelController = nil
        self.panel = nil
        self.stopWatching()
        // The panel's own controller: its menus present through it (the root navigation refuses `present`).
        let controller = RelayHubPanelHostController()
        controller.view.frame = container.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let panel = RelayHubPanel(store: self.store, theme: self.theme, top: top, column: column, frame: controller.view.bounds)
        panel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.host = self
        controller.view.addSubview(panel)
        container.addSubview(controller.view)
        self.panelController = controller
        self.panel = panel
        self.startWatching()
        return panel
    }

    // MARK: Closing with the screen

    /// What the screen was when the panel came: the navigation's stack and the selected tab.
    private struct ScreenState: Equatable {
        var stack: [ObjectIdentifier]
        var tab: Int?
        var tabController: ObjectIdentifier?
    }

    private var watchTimer: Foundation.Timer?
    private var watchedState: ScreenState?
    /// The selected tab's re-tap while the panel is up (the Apps button on Apps, Chats on Chats): it closes the Hub
    /// first. Restored when the panel goes.
    private var wrappedRetap: (controller: ViewController, original: (() -> Void)?)?

    private var tabs: TabBarController? {
        return self.rootController?.viewControllers.lazy.compactMap { $0 as? TabBarController }.first
    }

    private func screenState() -> ScreenState {
        let tabs = self.tabs
        return ScreenState(stack: (self.rootController?.viewControllers ?? []).map { ObjectIdentifier($0) }, tab: tabs?.selectedIndex, tabController: tabs?.currentController.map { ObjectIdentifier($0) })
    }

    /// While the panel is up, a tab change, a push (a chat opened elsewhere, the agent's app) or a re-tap of the
    /// selected tab closes it (animated), so a tab tap never leaves it over another screen. The tab bar sits above
    /// the panel's dim on a phone, so its taps are not the panel's to catch.
    private func startWatching() {
        self.stopWatching()
        self.watchedState = self.screenState()
        if let current = self.tabs?.currentController {
            let original = current.scrollToTopWithTabBar
            self.wrappedRetap = (current, original)
            current.scrollToTopWithTabBar = { [weak self] in
                if let self, let panel = self.panel, panel.phase != .closing, panel.phase != .closed {
                    RelayHubDebugLog.note("closed: the selected tab was tapped again")
                    self.close(animated: true)
                    return
                }
                original?()
            }
        }
        let timer = Foundation.Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkScreen()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.watchTimer = timer
    }

    private func checkScreen() {
        guard let panel = self.panel, panel.phase != .closing, panel.phase != .closed, let watched = self.watchedState else {
            return
        }
        let now = self.screenState()
        if now != watched {
            RelayHubDebugLog.note(now.stack != watched.stack ? "closed: a screen was pushed or popped" : "closed: the tab changed")
            self.close(animated: true)
        }
    }

    private func stopWatching() {
        self.watchTimer?.invalidate()
        self.watchTimer = nil
        self.watchedState = nil
        if let wrapped = self.wrappedRetap {
            wrapped.controller.scrollToTopWithTabBar = wrapped.original
            self.wrappedRetap = nil
        }
    }

    func beginPull(source: UIView, top: CGFloat, column: CGRect) -> RelayHubPullSession? {
        guard self.panel == nil, self.store.isAvailable, let panel = self.makePanel(top: top, column: column) else {
            return nil
        }
        // The pull refreshes the list meanwhile (the panel follows the store).
        self.store.pull(reason: "panel")
        return RelayHubPullSession(update: { [weak panel] distance, locked in
            panel?.setPull(distance: distance, locked: locked)
        }, end: { [weak panel] open in
            guard let panel else {
                return
            }
            if open {
                panel.open(animated: true)
            } else {
                panel.close(animated: true)
            }
        })
    }

    /// Opens the panel at once (the launcher's Hub row, the hint, the debug remote), hanging from the navigation bar
    /// of the screen on top.
    public func open(source: UIView?) {
        // The chat list on screen: its inline band (the design's Hub), revealed by scrolling the list.
        if let inline = RelayHubPresenter.inline, inline.inlineAvailable, self.chatListOnScreen, inline.openInline() {
            RelayHubDebugLog.note("opened: the chat list's inline Hub")
            return
        }
        let geometry = self.defaultGeometry()
        self.open(top: geometry.top, column: geometry.column, animated: true)
    }

    public func open(top: CGFloat, column: CGRect, animated: Bool) {
        guard self.store.isAvailable || !self.store.mutedBots.isEmpty else {
            return
        }
        if let panel = self.panel, panel.phase == .open || panel.phase == .opening {
            return
        }
        guard let panel = self.makePanel(top: top, column: column) else {
            return
        }
        self.store.pull(reason: "panel")
        panel.layoutIfNeeded()
        panel.open(animated: animated)
    }

    public func close(animated: Bool, completion: (() -> Void)? = nil) {
        guard let panel = self.panel else {
            completion?()
            return
        }
        panel.close(animated: animated, completion: completion)
    }

    /// The chat list is the screen on top (its tab selected, nothing pushed).
    private var chatListOnScreen: Bool {
        guard let tabs = self.rootController?.topViewController as? TabBarController, let screen = tabs.currentController else {
            return false
        }
        return String(describing: type(of: screen)).contains("ChatList")
    }

    /// The bottom of the navigation bar of the screen on top (the tab's screen under the tab bar), and the panel's
    /// column: the window's width, centred at most 640 pt on a wide window.
    func defaultGeometry() -> (top: CGFloat, column: CGRect) {
        let bounds = self.container.map { $0.convert($0.bounds, to: nil) } ?? UIScreen.main.bounds
        var top = (self.container?.safeAreaInsets.top ?? 47.0) + 52.0
        var screen = self.rootController?.topViewController as? ViewController
        if let tabs = screen as? TabBarController {
            screen = tabs.currentController
            // The chat list on screen: its column (iPad: the list's column), under its own bar.
            if let screen, String(describing: type(of: screen)).contains("ChatList"), let geometry = RelayHubPresenter.chatListGeometry?() {
                return geometry
            }
        }
        if let bar = screen?.navigationBar, bar.view.window != nil, !bar.view.isHidden {
            top = bar.view.convert(bar.view.bounds, to: nil).maxY
        }
        let width = bounds.width > 700.0 ? min(640.0, bounds.width) : bounds.width
        return (top, CGRect(x: bounds.minX + floor((bounds.width - width) / 2.0), y: bounds.minY, width: width, height: bounds.height))
    }

    // MARK: RelayHubPanelHost

    public func relayHubOpen(_ widget: RelayHubWidget) {
        switch widget.link {
        case .chat:
            self.openChat(widget, postId: nil)
        case let .post(postId):
            self.openChat(widget, postId: postId)
        case let .app(appId, path):
            guard let context = self.context, let root = self.rootController else {
                return
            }
            self.lastAction = ["action": "open_app", "app": appId, "path": path ?? NSNull(), "widget": widget.id]
            root.pushViewController(RelayAppScreen(context: context, appId: appId, path: path))
        case let .url(url):
            guard let context = self.context, let root = self.rootController else {
                return
            }
            // Relay's browser, unless the card's link opts out (its `open`, kept as the URL's marker: RelayHubLink).
            self.lastAction = ["action": "open_url", "url": RelayLinkOpen.displayed(url), "open": (RelayLinkOpen.split(url).open ?? .inApp).rawValue, "widget": widget.id]
            RelayLinkOpener.open(context: context, url: url, navigationController: root)
        }
    }

    public func relayHubOpenChat(_ widget: RelayHubWidget) {
        self.openChat(widget, postId: nil)
    }

    public func relayHubPanelDidClose(_ panel: RelayHubPanel) {
        if self.panel === panel {
            self.panel = nil
            self.panelController?.view.removeFromSuperview()
            self.panelController = nil
            self.stopWatching()
        }
        RelayHubBridge.notifyChanged()
    }

    /// The bot's DM (the widget's channel, else the bot's own chat). A post link opens the same chat: Relay has no
    /// jump to a Mattermost post id outside the debug tools yet.
    private func openChat(_ widget: RelayHubWidget, postId: String?) {
        guard let context = self.context, let root = self.rootController else {
            return
        }
        let accountId = context.account.id
        let peerId = (widget.channelId.isEmpty ? nil : MattermostSync.relayCallChannel(accountId: accountId, channelId: widget.channelId)?.peerId) ?? MattermostSync.relayCallPeerId(accountId: accountId, userId: widget.bot)
        self.lastAction = ["action": postId == nil ? "open_chat" : "open_post", "widget": widget.id, "channel_id": widget.channelId, "post_id": postId ?? NSNull(), "peer": peerId.map { String(describing: $0) } ?? NSNull()]
        guard let peerId else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
        |> deliverOnMainQueue).startStandalone(next: { [weak root] peer in
            guard let peer, let root else {
                return
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: root, context: context, chatLocation: .peer(peer)))
        })
    }

    // MARK: Avatars

    private func avatar(bot: String, size: CGFloat, completion: @escaping @MainActor (UIImage?) -> Void) {
        let key = "\(bot)@\(Int(size))"
        if let image = self.avatars[key] {
            completion(image)
            return
        }
        if self.avatarWaiters[key] != nil {
            self.avatarWaiters[key]?.append(completion)
            return
        }
        self.avatarWaiters[key] = [completion]
        guard let context = self.context, let peerId = MattermostSync.relayCallPeerId(accountId: context.account.id, userId: bot) else {
            self.finishAvatar(key, nil)
            return
        }
        let account = context.account
        let disposable = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
        |> mapToSignal { peer -> Signal<UIImage?, NoError> in
            guard let peer else {
                return .single(nil)
            }
            return peerAvatarCompleteImage(account: account, peer: peer, size: CGSize(width: size, height: size), font: avatarPlaceholderFont(size: max(8.0, floor(size * 0.45))))
        }
        |> take(1)
        |> deliverOnMainQueue).startStrict(next: { [weak self] image in
            self?.finishAvatar(key, image)
        })
        self.avatarDisposables.add(disposable)
    }

    private func finishAvatar(_ key: String, _ image: UIImage?) {
        if let image {
            self.avatars[key] = image
        }
        let waiters = self.avatarWaiters[key] ?? []
        self.avatarWaiters[key] = nil
        for waiter in waiters {
            waiter(image)
        }
    }

    // MARK: Debug

    public func debugState() -> [String: Any] {
        var out: [String: Any] = [
            "account": "\(self.accountId.int64)",
            "active": RelayHubRelayHost.active === self,
            "open": self.panel != nil || RelayHubPresenter.inline?.inlineView.map { $0.reveal > 0.5 } == true,
            "store": self.store.debugState(),
            "widget_host": self.store.host.debugState(),
            "bridge": ["available": RelayHubBridge.isAvailable(), "unseen": RelayHubBridge.hasUnseenChanges(), "hint_bots": RelayHubBridge.hintBotIds()] as [String: Any],
            "last_action": self.lastAction,
            "surfaces": RelayHubDebugLog.notes,
        ]
        if let panel = self.panel {
            out["panel"] = panel.debugState()
        } else if let inline = RelayHubPresenter.inline?.inlineView, inline.reveal > 0.5 {
            // The chat list's band in the panel's place (the smoke reads its cards there).
            out["panel"] = inline.debugState()
        }
        if let inline = RelayHubPresenter.inline {
            var state = inline.inlineView?.debugState() ?? [:]
            state["available"] = inline.inlineAvailable
            state["list_offset"] = inline.listOffset.map { Double($0) } ?? NSNull()
            out["inline"] = state
        } else {
            out["inline"] = ["available": false]
        }
        if let geometry = RelayHubPresenter.chatListGeometry?() {
            out["chat_list"] = ["top": geometry.top, "column": ["x": geometry.column.minX, "y": geometry.column.minY, "width": geometry.column.width, "height": geometry.column.height]] as [String: Any]
        }
        return out
    }
}
