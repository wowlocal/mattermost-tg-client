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
import MinimizedContainer
import UndoUI
import ChatInterfaceState
import ChatPresentationInterfaceState

// The agent from any screen (docs/relay-agent-control.md, "(c)"): the person's agent conversation (its last topic)
// over the current screen, with the screen under it as context for what they send.

@MainActor
final class RelayAgentSheetHost {
    static let shared = RelayAgentSheetHost()

    /// The sheet's chat while it is up.
    private weak var sheet: ViewController?
    private var sheetPeer: EnginePeer.Id?
    /// The agent's DM the sheet shows (while it is up or in the bar).
    var sheetPeerId: EnginePeer.Id? {
        return self.sheet == nil ? nil : self.sheetPeer
    }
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
        // Telegram's minimize morph for the sheet (rc-3 AGEN-016): the bar's header and the chat's glass header sit at
        // different heights, so they swap at once instead of cross-fading (one title and one ✕ at every frame; the card
        // comes back up with its header).
        MinimizedContainerImpl.relaySwapsHeaderAtOnce = { controller in
            return (controller as? ChatControllerImpl)?.relayAgentSheet == true
        }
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
        guard self.isInFront, let sheet = self.sheet as? ChatControllerImpl else {
            return
        }
        self.minimize(sheet, topEdgeOffset: nil, velocity: nil, animated: true)
    }

    static let minimizedKey = "relay.agent.anywhere.minimized"

    /// Into Telegram's minimized bar at the bottom of every screen (as a mini app or the browser goes).
    func minimize(_ sheet: ChatControllerImpl, topEdgeOffset: CGFloat?, velocity: CGFloat?, animated: Bool) {
        guard let root = RelayAgentControl.shared.app?.rootController else {
            return
        }
        // The floating otter (docs/relay-otter.md, decision 7): the sheet goes back into the agent's face instead
        // of Telegram's minimized bar, as Telegram's player goes into its PiP.
        if RelayOtterDefaults.sheetCollapsesIntoOtter, RelayOtter.enabled, RelayOtter.shared.controller != nil {
            self.collapseIntoOtter(sheet, root: root, animated: animated, velocity: velocity)
            return
        }
        // iPad's split layout (regular width): Telegram's navigation controller has no minimized bar there (it removes
        // the container in split mode), so the sheet goes back into the agent button left of the tab bar, which stays
        // in the master column on every screen and brings the same conversation back (rc-3 AGEN-017).
        if case .regular = root.validLayout?.metrics.widthClass {
            self.collapseIntoEntry(sheet, root: root, animated: animated, velocity: velocity)
            return
        }
        let context = sheet.context
        RelayAgentControl.shared.sheetWillMinimize(context: context)
        // The bar shows the controller's title; the chat draws its own title view, so the title is set only while it
        // is in the bar (it would overlap the topic's title on the sheet).
        sheet.title = self.sheetTitle
        root.minimizeViewController(sheet, topEdgeOffset: topEdgeOffset, damping: 180.0, velocity: velocity, beforeMaximize: { [weak sheet] _, completion in
            sheet?.title = nil
            completion()
        }, setupContainer: { current in
            if let current = current as? MinimizedContainerImpl {
                return current
            }
            return MinimizedContainerImpl(sharedContext: context.sharedContext)
        }, animated: animated)
        let _ = RelayAgentSheetHost.screenBox.swap(nil)
        UserDefaults.standard.set(true, forKey: RelayAgentSheetHost.minimizedKey)
        // The chat that was under the sheet (it may be the agent's DM itself): only a DM opened after this closes the
        // minimized sheet (review fix).
        self.frontAtMinimize = RelayScreenDescriptor.visibleControllers(app: RelayAgentControl.shared.app).first(where: { $0 !== sheet }) as? ChatControllerImpl
    }

    private weak var frontAtMinimize: ChatControllerImpl?

    /// The sheet while it is collapsed into the otter: kept alive (as Telegram's `MinimizedContainer` keeps a
    /// minimized controller), so the otter's tap brings back the same topic, scroll position and draft.
    private var parkedSheet: ChatControllerImpl?
    /// The parked sheet's modal dismissal runs until then (`park`; `open` waits for it).
    private var parkDismissUntil: Date?

    var isParked: Bool {
        return self.parkedSheet != nil
    }

    private func collapseIntoOtter(_ sheet: ChatControllerImpl, root: NavigationController, animated: Bool, velocity: CGFloat?) {
        self.park(sheet, root: root, animated: animated, velocity: velocity, into: { flight in
            RelayOtter.shared.receiveCollapse(flight)
        })
        // The window comes up for the card once the sheet is off the stack.
        RelayOtter.shared.tick()
    }

    /// The sheet kept alive off screen (the otter's or the agent button's tap brings it back as it was), the card's
    /// picture handed to `into` to fly away.
    ///
    /// rc-3 OTTE-006: the card keeps moving from where the finger let go, as Telegram's minimize does: the flight is
    /// committed (`CATransaction.flush`) before the stack changes, so the render server runs it while the main thread
    /// lays the screen under it out (that work held the card still for ~0.2 s at the release point), it starts with
    /// the swipe's speed, and the dim under the card fades with the modal's own dismissal instead of dropping in one
    /// frame.
    private func park(_ sheet: ChatControllerImpl, root: NavigationController, animated: Bool, velocity: CGFloat?, into: (RelayCardFlight) -> Void) {
        let context = sheet.context
        RelayAgentControl.shared.sheetWillMinimize(context: context)
        var flight: RelayCardFlight?
        if animated, sheet.isViewLoaded, let window = sheet.view.window {
            let from = sheet.view.convert(sheet.view.bounds, to: nil)
            if let snapshot = sheet.view.snapshotView(afterScreenUpdates: false) {
                // Telegram's modal hands over points per millisecond, negative while the card moves down (the scroll
                // offset shrinks); the iPad's drag the same (`RelayAgentSheetDrag`).
                let down = max(0.0, -(velocity ?? 0.0) * 1000.0)
                flight = RelayCardFlight(snapshot: snapshot, from: from, velocity: down, window: window)
            }
        }
        self.noteDebug("park (animated \(flight != nil), \(Int(flight?.velocity ?? 0)) pt/s)")
        self.frontAtMinimize = RelayScreenDescriptor.visibleControllers(app: RelayAgentControl.shared.app).first(where: { $0 !== sheet }) as? ChatControllerImpl
        self.parkedSheet = sheet
        if let flight {
            into(flight)
            CATransaction.flush()
            // The modal's own dismissal runs (its dim fades, the screen under it comes back) with the card's picture
            // flying over it; the card itself is hidden meanwhile and shown again when it comes back (`open`).
            sheet.displayNode.alpha = 0.0
            root.filterController(sheet, animated: true)
            self.parkDismissUntil = Date().addingTimeInterval(0.45)
        } else {
            root.filterController(sheet, animated: animated)
        }
        let _ = RelayAgentSheetHost.screenBox.swap(nil)
        UserDefaults.standard.set(false, forKey: RelayAgentSheetHost.minimizedKey)
    }

    /// iPad: the card shrinks into the round agent button left of the tab bar (as into the otter's window).
    private func collapseIntoEntry(_ sheet: ChatControllerImpl, root: NavigationController, animated: Bool, velocity: CGFloat?) {
        self.park(sheet, root: root, animated: animated, velocity: velocity, into: { flight in
            guard let button = RelayAgentSheetHost.findView(in: root.view, identifier: "relay-agent-entry-tabbar"), button.window === flight.window else {
                return
            }
            let target = button.convert(button.bounds, to: nil)
            flight.fly(to: target, fromRadius: 38.0, toRadius: target.height / 2.0, in: flight.window, below: nil)
        })
    }

    static func findView(in view: UIView, identifier: String) -> UIView? {
        if view.accessibilityIdentifier == identifier, !view.isHidden {
            return view
        }
        for subview in view.subviews {
            if let found = RelayAgentSheetHost.findView(in: subview, identifier: identifier) {
                return found
            }
        }
        return nil
    }

    /// The otter was turned off with the sheet in it: the conversation closes (its draft stays in the topic), so the
    /// otter turned on again never finds a second handle in Telegram's bar (review fix).
    func otterWentAway() {
        guard self.parkedSheet != nil else {
            return
        }
        self.forget("otter-went-away")
    }

    /// The otter was turned on with the sheet in Telegram's minimized bar: the bar goes (the otter is the handle now).
    func otterCame() {
        guard let sheet = self.sheet as? ChatControllerImpl, self.isMinimized, let root = RelayAgentControl.shared.app?.rootController else {
            return
        }
        if let container = root.minimizedContainer, container.controllers.count > 1 {
            container.removeController(sheet)
        } else {
            root.dismissMinimizedControllers(animated: true)
        }
        self.forget("otter-came")
    }

    /// Another account (or none) is on screen: nothing of the previous account's agent sheet may come back.
    func resetForAccountChange() {
        self.forget("account-change")
        self.frontAtMinimize = nil
    }

    /// The sheet is on the root stack (in front, or under a screen pushed from it).
    var isOnStack: Bool {
        guard let sheet = self.sheet, let root = RelayAgentControl.shared.app?.rootController else {
            return false
        }
        return root.viewControllers.contains(where: { $0 === sheet })
    }

    /// «Спросить про этот экран»: the question typed in the sheet's composer (not over a draft the person has there).
    /// rc-4: the next `prefill` (the sheet shown) also starts the voice recorder.
    private var recordOnOpen = false

    private func prefill(_ chat: ChatControllerImpl, text: String?) {
        if self.recordOnOpen {
            self.recordOnOpen = false
            Queue.mainQueue().after(0.7) { [weak chat] in
                MainActor.assumeIsolated {
                    guard let chat, chat.audioRecorderValue == nil, chat.presentationInterfaceState.inputTextPanelState.mediaRecordingState == nil else {
                        return
                    }
                    chat.requestAudioRecorder(beginWithTone: false)
                    Queue.mainQueue().after(0.3) { [weak chat] in
                        MainActor.assumeIsolated {
                            chat?.lockMediaRecorder()
                        }
                    }
                }
            }
        }
        guard let text, !text.isEmpty else {
            return
        }
        Queue.mainQueue().after(0.7) { [weak chat] in
            MainActor.assumeIsolated {
                guard let chat, chat.presentationInterfaceState.interfaceState.composeInputState.inputText.length == 0 else {
                    return
                }
                chat.updateChatPresentationInterfaceState(animated: true, interactive: true, {
                    $0.updatedInterfaceState { $0.withUpdatedComposeInputState(ChatTextInputState(inputText: NSAttributedString(string: text))) }
                })
            }
        }
    }

    /// The sheet is in the minimized bar now.
    var isMinimized: Bool {
        guard let sheet = self.sheet as? ChatControllerImpl, let container = RelayAgentControl.shared.app?.rootController.minimizedContainer else {
            return false
        }
        return container.controllers.contains(where: { $0 === sheet })
    }

    /// At launch: the bar comes back when the sheet was minimized at exit (decision 9).
    func restoreIfMinimized(context: AccountContext, app: AuthorizedApplicationContext) {
        guard UserDefaults.standard.bool(forKey: RelayAgentSheetHost.minimizedKey), self.sheet == nil else {
            return
        }
        if RelayOtter.enabled {
            // The otter is the entry on every screen: no bar to bring back.
            UserDefaults.standard.set(false, forKey: RelayAgentSheetHost.minimizedKey)
            return
        }
        self.open(context: context, app: app, quoted: nil, minimized: true)
    }

    /// Remembers whether the bar is up (a ✕ on it closed it) when Relay goes to the background, and closes the
    /// minimized sheet when the person opens the agent's full DM (one live conversation per topic).
    func noteState() {
        guard let app = RelayAgentControl.shared.app else {
            return
        }
        if let sheet = self.sheet as? ChatControllerImpl, self.parkedSheet === sheet {
            // In the otter. One live conversation (AC-ANY-F6): opening the agent's full DM lets it go, and the DM
            // shows the sheet's topic.
            if let top = RelayScreenDescriptor.topChat(app: app), top !== sheet, top !== self.frontAtMinimize, top.chatLocation.peerId == self.sheetPeer {
                let sheetThread = sheet.chatLocation.threadId
                self.forget("parked: the agent's DM opened")
                if let sheetThread, sheetThread != EngineMessage.newTopicThreadId, top.chatLocation.threadId == nil {
                    top.updateChatLocationThread(threadId: sheetThread)
                }
            }
            return
        }
        if let sheet = self.sheet as? ChatControllerImpl {
            let minimized = self.isMinimized
            if !minimized && !app.rootController.viewControllers.contains(where: { $0 === sheet }) {
                // Neither in the bar nor on the stack. While it comes back up from the bar it is in neither for the
                // 0.4 s of the transition (the container lets it go at once, the stack takes it at the end), with its
                // minimized flag still set: only a sheet seen out of both for three samples in a row is closed.
                if sheet.relayAgentSheetMinimized {
                    self.missingSamples += 1
                    if self.missingSamples < 3 {
                        return
                    }
                }
                // Closed (✕ on the bar, or swiped away): forgotten, with its context.
                self.forget("off the stack and out of the bar")
                return
            }
            self.missingSamples = 0
            if minimized, let top = RelayScreenDescriptor.topChat(app: app), top !== sheet, top !== self.frontAtMinimize, top.chatLocation.peerId == self.sheetPeer {
                // One live conversation (AC-ANY-F6, rc-2 QA AGEN-013): the bar goes as a whole when the sheet was its
                // only item (`removeController` alone left an empty bar up), and the DM shows the sheet's topic, where
                // what was written in the sheet is.
                let sheetThread = sheet.chatLocation.threadId
                if let container = app.rootController.minimizedContainer, container.controllers.count > 1 {
                    container.removeController(sheet)
                } else {
                    app.rootController.dismissMinimizedControllers(animated: true)
                }
                self.forget("bar: the agent's DM opened")
                if let sheetThread, sheetThread != EngineMessage.newTopicThreadId, top.chatLocation.threadId == nil {
                    top.updateChatLocationThread(threadId: sheetThread)
                }
            }
        }
    }

    private var missingSamples = 0
    private var sheetTitle: String?
    /// `open(quoted:)` brings the bar up with a context of its own, which the restore must keep.
    private var keepContextOnMaximize = false

    /// ✕ on the minimized bar.
    func closedFromBar() {
        UserDefaults.standard.set(false, forKey: RelayAgentSheetHost.minimizedKey)
        UserDefaults.standard.synchronize()
    }

    /// The last things the host did, for the debug remote's `otter do=state` (rc-3 OTTE-004).
    private(set) var debugEvents: [String] = []

    func noteDebug(_ event: String) {
        self.debugEvents.append(String(format: "%.2f ", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000.0)) + event)
        if self.debugEvents.count > 12 {
            self.debugEvents.removeFirst(self.debugEvents.count - 12)
        }
    }

    private func forget(_ reason: String) {
        self.noteDebug("forget: " + reason)
        self.parkedSheet = nil
        self.sheet = nil
        self.missingSamples = 0
        self.underScreen = nil
        self.quoted = nil
        let _ = RelayAgentSheetHost.screenBox.swap(nil)
        UserDefaults.standard.set(false, forKey: RelayAgentSheetHost.minimizedKey)
    }

    /// Opens the agent's conversation over the current screen. `quoted`: a message the person asks about.
    func open(context: AccountContext, app: AuthorizedApplicationContext?, quoted: [String: Any]?, minimized: Bool = false, prefill: String? = nil, record: Bool = false) {
        guard let root = app?.rootController, let bot = RelayAgentSheetHost.agentBot(context: context) else {
            return
        }
        // rc-4: «Сказать голосом» (the otter's menu): the sheet opens with the composer's voice recorder running, locked
        // as after Telegram's slide up, so the person speaks and sends (or cancels) with the recorder's own controls.
        self.recordOnOpen = record && !minimized
        if let sheet = self.sheet as? ChatControllerImpl, sheet.context.account.id != context.account.id {
            // A sheet of another account (review fix): never brought back here.
            self.forget("another account")
        }
        if let sheet = self.sheet as? ChatControllerImpl {
            if self.isMinimized {
                self.noteDebug("open: from the bar")
                // The bar: bring it back up (same topic, draft kept), with the new context.
                self.underScreen = RelayScreenDescriptor.describe(context: context, app: app)["screen"] as? [String: Any]
                self.quoted = quoted
                self.keepContextOnMaximize = true
                self.publishScreen()
                sheet.title = nil
                root.maximizeViewController(sheet, animated: true)
                self.prefill(sheet, text: prefill)
                return
            }
            if let index = root.viewControllers.firstIndex(where: { $0 === sheet }) {
                // On the stack under a screen pushed from it (a profile, a thread): back to the sheet (review fix).
                self.noteDebug("open: on the stack at \(index)")
                if index < root.viewControllers.count - 1 {
                    root.setViewControllers(Array(root.viewControllers[...index]), animated: true)
                }
                self.prefill(sheet, text: prefill)
                return
            }
            if self.parkedSheet === sheet, let until = self.parkDismissUntil, until > Date() {
                // The otter was tapped while the modal's dismissal still runs: come back once it is over, or the push
                // would race the old transition and the card could blink or vanish (rc-3 review).
                let delay = until.timeIntervalSinceNow
                Queue.mainQueue().after(max(0.05, delay)) {
                    MainActor.assumeIsolated {
                        self.parkDismissUntil = nil
                        self.open(context: context, app: app, quoted: quoted, minimized: minimized, prefill: prefill, record: record)
                    }
                }
                return
            }
            if self.parkedSheet === sheet {
                // Out of the otter: the same chat again, about the screen it is over now.
                self.noteDebug("open: out of the otter")
                // The screen under it is read while the sheet is still parked: `describe` samples the composer
                // (`RelayInterruption.sample` → `noteState`), which forgot a sheet that was neither parked nor on the
                // stack yet, and the otter came back over it once the tap's grace ended (rc-3 OTTE-004).
                self.underScreen = RelayScreenDescriptor.describe(context: context, app: app)["screen"] as? [String: Any]
                self.quoted = quoted
                self.publishScreen()
                // Hidden while its picture flew away (`park`).
                sheet.displayNode.alpha = 1.0
                root.pushViewController(sheet)
                self.parkedSheet = nil
                self.showContextHint(context: context)
                self.prefill(sheet, text: prefill)
                return
            }
        }
        self.noteDebug("open: a new sheet (had one: \(self.sheet != nil))")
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
            if let chat = chat as? ChatControllerImpl {
                RelayAgentSheetDrag.attach(to: chat)
            }
            (chat as? ChatControllerImpl)?.relayAgentSheet = true
            (chat as? ChatControllerImpl)?.relayAgentSheetTitle = bot.title
            self.sheetTitle = bot.title
            self.sheet = chat
            if minimized, let chat = chat as? ChatControllerImpl {
                self.minimize(chat, topEdgeOffset: nil, velocity: nil, animated: false)
            } else {
                root.pushViewController(chat)
                self.showContextHint(context: context)
                if let chat = chat as? ChatControllerImpl {
                    self.prefill(chat, text: prefill)
                }
            }
        })
    }

    /// The round agent button left of the tab bar (option A's root entry): the agent's avatar; refreshed when the agent
    /// or its picture changes.
    private var buttonDisposable: Disposable?

    private var installAttempts = 0

    func installTabBarButtonWhenReady(context: AccountContext, app: AuthorizedApplicationContext) {
        if self.installAttempts == 0 {
            // The browser button needs no agent: at once.
            self.installTabBarButton(context: context, app: app)
        }
        if RelayAgentSheetHost.agentBot(context: context) != nil {
            self.installTabBarButton(context: context, app: app)
            self.restoreIfMinimized(context: context, app: app)
            return
        }
        self.installAttempts += 1
        guard self.installAttempts < 120 else {
            return
        }
        Queue.mainQueue().after(2.0) { [weak app] in
            guard let app else {
                return
            }
            MainActor.assumeIsolated {
                RelayAgentSheetHost.shared.installTabBarButtonWhenReady(context: context, app: app)
            }
        }
    }

    /// The chosen agent or the otter changed: the button and the sheet's picture follow.
    func refreshTabBarButton(context: AccountContext) {
        if let app = RelayAgentControl.shared.app {
            self.installTabBarButton(context: context, app: app)
        }
    }

    /// rc-4, the owner: «слева снизу где сейчас в таббаре кнопка с виталиком вставим кнопку для открытия браузера».
    /// The round slot left of the floating tab bar is the person's browser, always (Telegram's browser glyph, the Apps
    /// circle's size and glass): a tap opens it where they left off (the one tab, the tab overview for several, a start
    /// page for none); a long press opens Telegram's menu «Новая вкладка», «Все вкладки» and, while the otter is hidden,
    /// «Показать выдру». The otter is the only agent entry (docs/relay-browser-tabs-spec.md, TABS-F9).
    func installTabBarButton(context: AccountContext, app: AuthorizedApplicationContext) {
        guard let tabs = app.rootController.rootTabController as? TabBarControllerImpl else {
            return
        }
        let ru = RelayAgentControl.lang(context) == "ru"
        let accountId = context.account.id
        let tap: () -> Void = {
            RelayAgentBrowserCoordinator.openPersonBrowser(accountId: accountId)
        }
        let longPress: () -> Void = { [weak app] in
            guard let app else {
                return
            }
            RelayAgentSheetHost.shared.showBrowserButtonMenu(context: context, app: app)
        }
        tabs.relayLeadingAccessory = RelayTabBarLeadingAccessory(image: UIImage(bundleImageName: "Instant View/Browser"), label: ru ? "Браузер" : "Browser", tap: tap, longPress: longPress, isGlyph: true, identifier: "relay-browser-entry-tabbar")
        // The agent's picture for the sheet in Telegram's minimized bar.
        self.buttonDisposable?.dispose()
        self.buttonDisposable = nil
        guard let bot = RelayAgentSheetHost.agentBot(context: context) else {
            return
        }
        self.buttonDisposable = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: bot.peerId))
        |> mapToSignal { peer -> Signal<UIImage?, NoError> in
            guard let peer else {
                return .single(nil)
            }
            return peerAvatarCompleteImage(account: context.account, peer: peer, size: CGSize(width: 64.0, height: 64.0), font: avatarPlaceholderFont(size: 28.0))
        }
        |> deliverOnMainQueue).startStrict(next: { image in
            RelayAgentSheetHost.shared.avatar = image
        })
    }

    /// The browser button's long press: Telegram's context menu over the tab bar.
    func showBrowserButtonMenu(context: AccountContext, app: AuthorizedApplicationContext) {
        guard let button = RelayAgentSheetHost.findView(in: app.rootController.view, identifier: "relay-browser-entry-tabbar") else {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let ru = RelayAgentControl.lang(context) == "ru"
        let accountId = context.account.id
        HapticFeedback().impact(.medium)
        var items: [ContextMenuItem] = []
        items.append(.action(ContextMenuActionItem(text: ru ? "Новая вкладка" : "New Tab", icon: { theme in
            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Add"), color: theme.contextMenu.primaryColor)
        }, action: { _, f in
            f(.default)
            Queue.mainQueue().after(0.2) {
                MainActor.assumeIsolated {
                    RelayAgentBrowserCoordinator.openNewPersonTab(accountId: accountId)
                }
            }
        })))
        items.append(.action(ContextMenuActionItem(text: ru ? "Все вкладки" : "All Tabs", icon: { theme in
            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Browser"), color: theme.contextMenu.primaryColor)
        }, action: { _, f in
            f(.default)
            Queue.mainQueue().after(0.2) {
                MainActor.assumeIsolated {
                    RelayAgentBrowserCoordinator.showPersonTabs(accountId: accountId)
                }
            }
        })))
        if !RelayOtter.enabled {
            items.append(.action(ContextMenuActionItem(text: ru ? "Показать выдру" : "Show Otter", icon: { theme in
                return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Fave"), color: theme.contextMenu.primaryColor)
            }, action: { _, f in
                f(.default)
                RelayOtter.shared.setEnabled(true)
            })))
        }
        let menu = makeContextController(presentationData: presentationData, source: .reference(RelayBrowserButtonMenuSource(view: button)), items: .single(ContextController.Items(content: .list(items))), gesture: nil)
        if let front = RelayScreenDescriptor.visibleControllers(app: app).first {
            front.presentInGlobalOverlay(menu)
        } else {
            context.sharedContext.mainWindow?.presentInGlobalOverlay(menu)
        }
    }

    /// «Контекст: Настройки › Уведомления · Убрать»: what the person's next message carries (Telegram's info toast
    /// over the sheet; its action drops the context).
    func showContextHint(context: AccountContext) {
        let ru = RelayAgentControl.lang(context) == "ru"
        var text: String?
        if let quoted = self.quoted, let excerpt = quoted["text"] as? String, !excerpt.isEmpty {
            text = (ru ? "Сообщение: «" : "Message: «") + String(excerpt.prefix(60)) + "»"
        } else if let screen = self.underScreen {
            text = RelayAgentSheetHost.breadcrumb(screen, ru: ru)
        }
        guard let text else {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let toast = UndoOverlayController(presentationData: presentationData, content: .info(title: ru ? "Контекст" : "Context", text: text, timeout: nil, customUndoText: ru ? "Убрать" : "Remove"), elevatedLayout: false, action: { action in
            if case .undo = action {
                MainActor.assumeIsolated {
                    RelayAgentSheetHost.shared.clearContext()
                }
                return true
            }
            return false
        }, additionalView: RelayAgentControl.shared.holdOverlays ? { RelayHoldView() } : nil)
        toast.tag = "relay-agent-sheet-context"
        // On the sheet itself, above its composer like the other agent toasts (review fix); it stays with the sheet.
        Queue.mainQueue().after(0.45) {
            MainActor.assumeIsolated {
                RelayAgentControl.shared.presentToast(context: context, followSheet: false) { _ in toast }
            }
        }
    }

    /// «Настройки › Уведомления», «Чат: Town Square», «Чаты».
    static func breadcrumb(_ screen: [String: Any], ru: Bool) -> String? {
        let title = screen["title"] as? String ?? ""
        switch screen["kind"] as? String ?? "" {
        case "settings":
            let page = (screen["page"] as? String).flatMap { RelaySettingsCatalog.page($0) }
            let pageTitle = page.map { ru ? $0.ru : $0.en } ?? title
            return (ru ? "Настройки" : "Settings") + (pageTitle.isEmpty || page?.id == "settings" ? "" : " › " + pageTitle)
        case "chat":
            return (ru ? "Чат: " : "Chat: ") + title
        case "thread":
            return (ru ? "Тред в " : "Thread in ") + title
        case "chats":
            return ru ? "Чаты" : "Chats"
        case "browser":
            return (ru ? "Браузер: " : "Browser: ") + title
        case "profile":
            return ru ? "Профиль" : "Profile"
        case "apps", "app":
            return ru ? "Приложения" : "Apps"
        default:
            return title.isEmpty ? nil : title
        }
    }

    /// The agent's avatar (the tab-bar button's and the minimized bar's icon).
    var avatar: UIImage?

    /// Maximized from the bar: the context is the screen the bar was over.
    func didMaximize(context: AccountContext) {
        guard let app = RelayAgentControl.shared.app else {
            return
        }
        self.missingSamples = 0
        // Up again: a relaunch brings back a full sheet as it was left, not the bar.
        UserDefaults.standard.set(false, forKey: RelayAgentSheetHost.minimizedKey)
        if self.keepContextOnMaximize {
            self.keepContextOnMaximize = false
        } else {
            let under = RelayScreenDescriptor.visibleControllers(app: app).first(where: { $0 !== self.sheet })
            self.underScreen = under.map { RelayScreenDescriptor.describe(controller: $0, context: context, lang: RelayAgentControl.lang(context)) }
            self.quoted = nil
        }
        self.publishScreen()
        self.showContextHint(context: context)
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
    case selected(String)
    case model(String, String, String)
    case memory(String, String)
    case skills(String, String, String)
    case strip(String, Bool)
    case liveActivity(String, Bool)
    case lockDetails(String, Bool)
    case hubTop(String, Bool)
    case otter(String, Bool)
    case otterInfo(String)

    var section: ItemListSectionId {
        switch self {
        case .selected, .model, .memory, .skills:
            return 0
        case .botHeader, .bot, .botInfo:
            return 1
        case .otter, .otterInfo:
            return 2
        default:
            return 3
        }
    }

    var stableId: Int {
        switch self {
        case .selected: return 0
        case .model: return 1
        case .memory: return 2
        case .skills: return 3
        case .botHeader: return 10
        case let .bot(index, _, _, _): return 11 + index
        case .botInfo: return 900
        case .strip: return 1000
        case .liveActivity: return 1001
        case .lockDetails: return 1002
        case .hubTop: return 1003
        case .otter: return 950
        case .otterInfo: return 951
        }
    }

    static func < (lhs: RelayAgentSettingsEntry, rhs: RelayAgentSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func == (lhs: RelayAgentSettingsEntry, rhs: RelayAgentSettingsEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.botHeader(a), .botHeader(b)), let (.botInfo(a), .botInfo(b)), let (.otterInfo(a), .otterInfo(b)):
            return a == b
        case let (.selected(a), .selected(b)):
            return a == b
        case let (.memory(a1, a2), .memory(b1, b2)):
            return a1 == b1 && a2 == b2
        case let (.skills(a1, a2, a3), .skills(b1, b2, b3)), let (.model(a1, a2, a3), .model(b1, b2, b3)):
            return a1 == b1 && a2 == b2 && a3 == b3
        case let (.bot(a1, a2, a3, a4), .bot(b1, b2, b3, b4)):
            return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case let (.strip(a, x), .strip(b, y)), let (.liveActivity(a, x), .liveActivity(b, y)), let (.lockDetails(a, x), .lockDetails(b, y)), let (.hubTop(a, x), .hubTop(b, y)), let (.otter(a, x), .otter(b, y)):
            return a == b && x == y
        default:
            return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayAgentSettingsArguments
        switch self {
        case let .botHeader(text), let .selected(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .bot(_, userId, title, selected):
            return ItemListCheckboxItem(presentationData: presentationData, title: title, style: .left, checked: selected, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.selectBot(userId)
            })
        case let .botInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .memory(title, bot):
            return ItemListDisclosureItem(presentationData: presentationData, title: title, label: "", sectionId: self.section, style: .blocks, action: { arguments.openProfile(bot, true) })
        case let .skills(title, label, bot):
            return ItemListDisclosureItem(presentationData: presentationData, title: title, label: label, sectionId: self.section, style: .blocks, action: { arguments.openProfile(bot, false) })
        case let .model(title, label, bot):
            // The agent's own model (docs/relay-agent-models.md): its provider and model, from its Hermes.
            return ItemListDisclosureItem(presentationData: presentationData, title: title, label: label, sectionId: self.section, style: .blocks, action: {
                arguments.openModel(bot)
            })
        case let .strip(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.status_strip", $0) })
        case let .liveActivity(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.live_activity", $0) })
        case let .lockDetails(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.live_activity.lock_details", $0) })
        case let .hubTop(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.hub.suggestions_on_top", $0) })
        case let .otter(title, value):
            return ItemListSwitchItem(presentationData: presentationData, title: title, value: value, sectionId: self.section, style: .blocks, updated: { arguments.toggle("relay.otter", $0) })
        case let .otterInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private final class RelayAgentSettingsArguments {
    let selectBot: (String) -> Void
    let toggle: (String, Bool) -> Void
    let openModel: (String) -> Void
    let openProfile: (String, Bool) -> Void

    init(selectBot: @escaping (String) -> Void, toggle: @escaping (String, Bool) -> Void, openModel: @escaping (String) -> Void, openProfile: @escaping (String, Bool) -> Void) {
        self.selectBot = selectBot
        self.toggle = toggle
        self.openModel = openModel
        self.openProfile = openProfile
    }
}

/// Settings › Ход работы агентов › Агент: which bot is «the agent», and the agent's indicators. Each switch goes through
/// the registry's own entry, so the agent's change and the person's are the same write.
@MainActor
func relayAgentSettingsController(context: AccountContext) -> ViewController {
    let refresh = ValuePromise<Int>(0, ignoreRepeated: false)
    var generation = 0
    var pushImpl: ((ViewController) -> Void)?
    // The chosen agent's model («Модель агента»'s label), read from its Hermes once per bot.
    var modelLabels: [String: String] = [:]
    var profileInfo: [String: RelayAgentProfile] = [:]
    var modelLabelAsked: Set<String> = []
    let arguments = RelayAgentSettingsArguments(selectBot: { userId in
        if userId.isEmpty {
            UserDefaults.standard.removeObject(forKey: RelayAgentSheetHost.botKey(context))
        } else {
            UserDefaults.standard.set(userId, forKey: RelayAgentSheetHost.botKey(context))
        }
        RelayAgentSheetHost.shared.refreshTabBarButton(context: context)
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
    }, openModel: { id in
        guard let bot = MattermostSync.agentBotChats(accountId: context.account.id).first(where: { $0.botUserId == id }) else {
            return
        }
        modelLabelAsked.remove(bot.botUserId)  // read again when the person comes back
        pushImpl?(relayAgentModelController(context: context, bot: bot, chatRoot: nil))
    }, openProfile: { id, memory in
        guard let bot = MattermostSync.agentBotChats(accountId: context.account.id).first(where: { $0.botUserId == id }) else { return }
        if !memory { modelLabelAsked.remove(bot.botUserId) }
        pushImpl?(relayAgentProfileController(context: context, bot: bot, memory: memory))
    })
    let signal = combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, refresh.get())
    |> mapToSignal { presentationData, _ -> Signal<(ItemListControllerState, (ItemListNodeState, Any)), NoError> in
        return Signal { subscriber in
            let task = Task { @MainActor in
                let ru = presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru")
                var entries: [RelayAgentSettingsEntry] = []
                let current = RelayAgentSheetHost.agentBot(context: context)
                let bots = MattermostSync.agentBotChats(accountId: context.account.id)
                if let current {
                    let info = profileInfo[current.botUserId]
                    let skills = info.map { ru ? "\($0.enabled) из \($0.total)" : "\($0.enabled) of \($0.total)" } ?? ""
                    entries.append(.selected(current.title.uppercased()))
                    entries.append(.model(ru ? "Модель агента" : "Agent Model", modelLabels[current.botUserId] ?? "", current.botUserId))
                    entries.append(.memory(ru ? "Память" : "Memory", current.botUserId))
                    entries.append(.skills(ru ? "Навыки" : "Skills", skills, current.botUserId))
                    if modelLabelAsked.insert(current.botUserId).inserted {
                        Task { @MainActor in
                            let result = await RelayAgentSettingsClient.call(context: context, bot: current, op: "profile", args: [:])
                            if case let .success(data) = result, let profile = RelayAgentProfile(data) {
                                profileInfo[current.botUserId] = profile
                                modelLabels[current.botUserId] = profile.model?.model
                            } else if let label = await relayAgentModelLabel(context: context, bot: current) {
                                modelLabels[current.botUserId] = label
                            }
                            generation += 1
                            refresh.set(generation)
                        }
                    }
                }
                entries.append(.botHeader(ru ? "ВЫБОР АГЕНТА" : "CHOOSE AN AGENT"))
                if !bots.isEmpty {
                    let saved = UserDefaults.standard.string(forKey: RelayAgentSheetHost.botKey(context))
                    let automatic = !bots.contains(where: { $0.botUserId == saved })
                    entries.append(.bot(0, "", ru ? "Автоматически" : "Automatic", automatic))
                    for (index, bot) in bots.enumerated() {
                        entries.append(.bot(index + 1, bot.botUserId, bot.title, bot.botUserId == saved))
                    }
                    entries.append(.botInfo(ru ? "Выбранный агент открывается в шторке. В автоматическом режиме используется последний активный агент." : "This agent opens in the sheet. Automatic uses the most recently active agent."))
                } else {
                    entries.append(.botInfo(ru ? "Начните диалог с агентом, чтобы настроить его здесь." : "Start a conversation with an agent to see its settings here."))
                }
                func value(_ id: String) async -> Bool {
                    return await RelaySettingsRegistry.entry(id)?.read(context, nil) as? Bool ?? false
                }
                // The floating otter (docs/relay-otter.md, decision 10): its own section, as Telegram's settings group
                // a switch with its footer.
                entries.append(.otter(ru ? "Плавающая выдра" : "Floating Otter", await value("relay.otter")))
                entries.append(.otterInfo(ru ? "\(current?.title ?? "Агент") в маленьком окне поверх всех экранов: нажмите, чтобы поговорить, удерживайте для меню." : "\(current?.title ?? "The agent") in a small window over every screen: tap to talk, hold for the menu."))
                entries.append(.strip(ru ? "Строка агента" : "Agent Status Strip", await value("relay.status_strip")))
                entries.append(.liveActivity("Live Activity", await value("relay.live_activity")))
                entries.append(.lockDetails(ru ? "Подробности на экране блокировки" : "Details on Lock Screen", await value("relay.live_activity.lock_details")))
                entries.append(.hubTop(ru ? "Подсказки хаба сверху" : "Hub Suggestions on Top", await value("relay.hub.suggestions_on_top")))
                let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(ru ? "Мой агент" : "My Agent"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
                let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: false)
                subscriber.putNext((controllerState, (listState, arguments)))
            }
            return ActionDisposable {
                task.cancel()
            }
        }
    }
    let controller = ItemListController(context: context, state: signal)
    pushImpl = { [weak controller] page in
        controller?.push(page)
    }
    controller.didAppear = { _ in
        // Back from «Модель агента»: its label reads the agent again.
        generation += 1
        refresh.set(generation)
    }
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
    let title = lang == "ru" ? "Спросить \(bot.title)" : "Ask \(bot.title)"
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

// MARK: - The sheet minimizes like a mini app

/// iPad (rc-3 AGEN-017): at regular width the sheet is Telegram's centred form sheet. Its modal container's drag did not
/// always move the card (on rc2-ipad not at all with the otter on), and where it did, the minimize went into Telegram's
/// bar, which the split layout does not have (the sheet was gone). A drag down from the sheet's header moves the card
/// with the finger and, let go far or fast enough, minimizes it: into the otter when it is on, else into the agent
/// button (`RelayAgentSheetHost.minimize`); a short drag springs back. A tap on the dim keeps closing it, as Telegram's
/// minimizable mini apps do at regular width (AttachmentController minimizes on a dim tap only when not on a tablet).
/// The phone keeps Telegram's own modal drag.
@MainActor
final class RelayAgentSheetDrag: NSObject, UIGestureRecognizerDelegate {
    private weak var chat: ChatControllerImpl?
    private weak var card: UIView?
    private weak var dim: UIView?
    private var cardTransform = CATransform3DIdentity
    private var touchInHeader = false

    /// The gesture recognizer does not keep its target: each sheet's chat keeps its own drag (rc-3 review: one static
    /// slot let a second sheet release the first sheet's drag).
    private static var associationKey: UInt8 = 0

    static func attach(to chat: ChatControllerImpl) {
        let drag = RelayAgentSheetDrag()
        objc_setAssociatedObject(chat, &RelayAgentSheetDrag.associationKey, drag, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        drag.chat = chat
        let pan = UIPanGestureRecognizer(target: drag, action: #selector(RelayAgentSheetDrag.panned(_:)))
        pan.delegate = drag
        pan.cancelsTouchesInView = true
        chat.view.addGestureRecognizer(pan)
    }

    /// The sheet is a form sheet (narrower than its window: iPad regular width), up and not on its way into the bar.
    private var isFormSheet: Bool {
        guard let chat, chat.relayAgentSheet, !chat.relayAgentSheetMinimized, chat.isViewLoaded, let window = chat.view.window else {
            return false
        }
        return window.bounds.width - chat.view.bounds.width > 100.0
    }

    private var headerHeight: CGFloat {
        let bar = self.chat?.navigationBar?.frame.maxY ?? 0.0
        return min(120.0, max(76.0, bar))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard self.isFormSheet, let view = gestureRecognizer.view else {
            self.touchInHeader = false
            return false
        }
        self.touchInHeader = touch.location(in: view).y < self.headerHeight
        return self.touchInHeader
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard self.touchInHeader, self.isFormSheet, let pan = gestureRecognizer as? UIPanGestureRecognizer else {
            return false
        }
        let velocity = pan.velocity(in: pan.view)
        return velocity.y > 0.0 && velocity.y > abs(velocity.x)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // From the header the drag wins over the history list under the glass header (it would scroll instead).
        return self.touchInHeader && otherGestureRecognizer is UIPanGestureRecognizer
    }

    /// The card is the modal container's clipping view around the chat; the dim is its container's first view.
    private func findCard() -> UIView? {
        var current = self.chat?.view.superview
        while let view = current {
            if view.clipsToBounds && view.layer.cornerRadius >= 20.0 {
                return view
            }
            current = view.superview
        }
        return nil
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let chat = self.chat else {
            return
        }
        let translation = max(0.0, pan.translation(in: pan.view?.window).y)
        switch pan.state {
        case .began:
            self.card = self.findCard()
            self.cardTransform = self.card?.layer.transform ?? CATransform3DIdentity
            if let card = self.card, let modal = card.superview?.superview {
                self.dim = modal.subviews.first(where: { $0 !== card.superview && $0.frame.size == modal.bounds.size })
            }
            chat.view.endEditing(true)
        case .changed:
            self.card?.layer.transform = CATransform3DTranslate(self.cardTransform, 0.0, translation, 0.0)
            if let card = self.card, card.bounds.height > 0.0 {
                self.dim?.alpha = max(0.0, 1.0 - translation / card.bounds.height)
            }
        case .ended, .cancelled:
            let velocity = pan.velocity(in: pan.view?.window).y
            if pan.state == .ended, translation > 110.0 || (velocity > 700.0 && translation > 24.0) {
                let top = self.card.flatMap { $0.superview?.convert($0.frame, to: nil).minY } ?? 0.0
                // Points per millisecond, negative downwards, as Telegram's modal drag hands its velocity to the
                // minimize. The card's picture leaves from where the finger let go and the dim fades with the modal's
                // dismissal (rc-3 OTTE-006: the dim dropped at once and the card waited at the release point).
                RelayAgentSheetHost.shared.minimize(chat, topEdgeOffset: top, velocity: -velocity / 1000.0, animated: true)
                if let card = self.card {
                    card.layer.transform = self.cardTransform
                }
            } else {
                let transition = ContainedViewLayoutTransition.animated(duration: 0.4, curve: .spring)
                if let card = self.card {
                    transition.updateTransform(layer: card.layer, transform: self.cardTransform)
                }
                if let dim = self.dim {
                    transition.updateAlpha(layer: dim.layer, alpha: 1.0)
                }
            }
            self.card = nil
            self.dim = nil
            self.touchInHeader = false
        default:
            break
        }
    }
}

extension ChatControllerImpl: MinimizableController {
    public var isMinimizable: Bool {
        return self.relayAgentSheet
    }

    public var isMinimized: Bool {
        get {
            return self.relayAgentSheetMinimized
        }
        set {
            let wasMinimized = self.relayAgentSheetMinimized
            self.relayAgentSheetMinimized = newValue
            // The chat's own header stays as it is: the bar's opaque header covers it in the bar and leaves it at once
            // on the way up (`MinimizedContainerImpl.relaySwapsHeaderAtOnce`), so the snapshot the bar keeps has it and
            // the card rises with it (rc-3 AGEN-016; fading it here left the snapshot headerless).
            if self.relayAgentSheet, !newValue, let navigationBar = self.navigationBar, navigationBar.alpha < 1.0 {
                navigationBar.alpha = 1.0
            }
            if self.relayAgentSheet, wasMinimized, !newValue {
                // Back up from the bar: what the person writes now is about the screen under it.
                MainActor.assumeIsolated {
                    RelayAgentSheetHost.shared.didMaximize(context: self.context)
                }
            }
        }
    }

    public var minimizedIcon: UIImage? {
        return self.relayAgentSheet ? MainActor.assumeIsolated({ RelayAgentSheetHost.shared.avatar }) : nil
    }

    public func requestMinimize(topEdgeOffset: CGFloat?, initialVelocity: CGFloat?) {
        guard self.relayAgentSheet else {
            return
        }
        MainActor.assumeIsolated {
            RelayAgentSheetHost.shared.minimize(self, topEdgeOffset: topEdgeOffset, velocity: initialVelocity, animated: true)
        }
    }

    public func shouldDismissImmediately() -> Bool {
        if self.relayAgentSheet {
            // Telegram's bar asks this only when the person closes it (✕ or a swipe away): forgotten now, so a
            // relaunch right after does not bring it back (rc-2 QA AGEN-014; the 1 s sampling needed 3 s).
            MainActor.assumeIsolated {
                RelayAgentSheetHost.shared.closedFromBar()
            }
        }
        return true
    }
}

/// The browser button's menu opens above it, as the Apps circle's over the tab bar.
private final class RelayBrowserButtonMenuSource: ContextReferenceContentSource {
    private let view: UIView

    init(view: UIView) {
        self.view = view
    }

    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.view, contentAreaInScreenSpace: mainWindowScreenBounds, actionsPosition: .top)
    }
}
