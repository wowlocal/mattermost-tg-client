import Foundation
import UIKit
import SwiftSignalKit
import Display
import TelegramPresentationData
import TelegramCore
import AccountContext
import ChatInterfaceState
import MattermostSync
import MattermostSyncCore
import MattermostUI
import BrowserUI
import PresentationDataUtils
import RelayAgentBrowser
import RelayAgentSession
import RelayAppsCore
import RelayBrowserKit

// Relay browser v2, Phase 1 (docs/relay-browser-v2.md): the agent's panel docked under the page, the start page instead
// of `about:blank` and a keyboard, favourites, and ✕ on an agent's page asking first. Phase 2 (2.1): the bottom bar's
// ⧉ (the task list until Phase 3's tab overview) and Relay's words in the browser's chrome.

/// The person's favourite sites, per account (D6): Relay's own preference, local only.
extension RelayBrowserFavorites {
    /// Relay's numbers: 1001 permissions, 1002 cloud settings, 1003 agent progress settings.
    static let key: EngineDataBuffer = applicationSpecificPreferencesKey(1004)
}

/// The in-app browser docks the agent's panel under its page (D3).
extension BrowserScreen {
    public func agentPageSetAccessory(_ view: UIView?) -> Bool {
        self.relaySetBottomAccessory(view)
        return true
    }

    public func agentPageAccessoryNeedsLayout() {
        self.relayBottomAccessoryNeedsLayout()
    }
}

/// A start page shown now, refreshed while it is on screen.
final class RelayStartPageEntry {
    weak var view: RelayStartPageView?
    weak var screen: BrowserScreen?

    init(view: RelayStartPageView, screen: BrowserScreen) {
        self.view = view
        self.screen = screen
    }
}

extension RelayAgentBrowserCoordinator {
    func installBrowserV2() {
        self.loadFavorites()
        // Relay's list-like views follow Telegram's text size, as Telegram's lists do (QA B17).
        if let context = self.context {
            self.textSizeDisposable?.dispose()
            // The start page's colours follow the theme too, on every change (rc-2: a switch to night mode with the
            // start page or its typing list open).
            self.textSizeDisposable = (context.sharedContext.presentationData
            |> deliverOnMainQueue).startStrict(next: { presentationData in
                MainActor.assumeIsolated {
                    RelayTextSize.scale = presentationData.listsFontSize.baseDisplaySize / 17.0
                    RelayAgentBrowserCoordinator.applyHubPalette(presentationData.theme)
                }
            })
            // Relay's words follow Telegram's language: `RelayInterfaceLanguage` (watched by the root controller).
        }
        self.installProgressFeed()
        BrowserScreen.relayStartPageFactory = { screen in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.makeStartPage(for: screen)
            }
        }
        BrowserScreen.relayCloseOverride = { screen in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.closeAgentPage(screen) ?? false
            }
        }
        BrowserScreen.relayFavorites = (
            contains: { screen, url in
                return MainActor.assumeIsolated {
                    return RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.favorites.contains(url: url) ?? false
                }
            },
            toggle: { screen, url, title in
                MainActor.assumeIsolated {
                    guard let coordinator = RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId] else { return }
                    if coordinator.favorites.contains(url: url) {
                        coordinator.favorites.remove(url: url)
                    } else {
                        coordinator.favorites.add(url: url, title: title)
                    }
                    coordinator.saveFavorites()
                }
            },
            title: { _, isFavorite in
                let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
                return isFavorite ? strings.removeFromFavorites : strings.addToFavorites
            }
        )
        BrowserScreen.relayStrings = {
            return MainActor.assumeIsolated {
                return AgentStrings(AgentBrowserSession.chromeLanguage)
            }
        }
        BrowserScreen.relayShowTabs = { screen in
            MainActor.assumeIsolated {
                RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.showTabs(from: screen)
            }
        }
        BrowserScreen.relayTypingFactory = { screen in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.makeTypingSuggestions(for: screen)
            }
        }
        self.installBrowserUIv4()
        self.installIsland()
    }

    // MARK: The island (docs/relay-browser-v2.md, 3.2)

    static func coordinator(of session: AgentBrowserSession) -> RelayAgentBrowserCoordinator? {
        return RelayAgentBrowserCoordinator.coordinators.values.first { $0.session === session }
    }

    /// The island shows the apps' background tabs (▶N, their menu) and opens the tab overview; the capsule stays away
    /// while it does (RelayAgentBackgroundTabs.swift).
    private func installIsland() {
        AgentBrowserSession.overviewAvailable = { _ in
            return MainActor.assumeIsolated { RelayTabOverviewController.enabled }
        }
        AgentBrowserSession.islandActiveChanged = { session in
            MainActor.assumeIsolated {
                RelayAgentBrowserCoordinator.coordinator(of: session)?.backgroundTabsHost?.refreshIndicator()
            }
        }
        AgentBrowserSession.islandBackground = { session in
            return MainActor.assumeIsolated {
                // With the overview off the capsule keeps the background tabs (RelayAgentBackgroundTabs.capsuleReplaced).
                guard RelayTabOverviewController.enabled, let coordinator = RelayAgentBrowserCoordinator.coordinator(of: session) else {
                    return (0, "")
                }
                let pool = coordinator.apps.native.backgroundTabs
                let tabs = pool.tabs
                guard let front = tabs.first(where: { $0.playing }) ?? tabs.first(where: { $0.isAudio }) ?? tabs.first else {
                    return (0, "")
                }
                let icon = pool.appInfo(front.appId).icon
                return (tabs.count, icon.isEmpty ? (front.isAudio ? "📻" : "🌐") : icon)
            }
        }
        AgentBrowserSession.islandMenuExtras = { session in
            return MainActor.assumeIsolated {
                guard let coordinator = RelayAgentBrowserCoordinator.coordinator(of: session) else {
                    return []
                }
                let pool = coordinator.apps.native.backgroundTabs
                let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
                var items: [UIMenuElement] = pool.tabs.map { tab in
                    let info = pool.appInfo(tab.appId)
                    let name = tab.label.isEmpty || tab.label == tab.host ? info.name : tab.label
                    return UIMenu(title: tab.host.isEmpty ? name : "\(name) · \(tab.host)", options: .displayInline, children: coordinator.backgroundTabMenu(tab, strings: strings, beforeShow: { coordinator.closeOverview() }))
                }
                if pool.tabs.count > 1 {
                    items.append(RelayMenus.action(title: strings.stopAllBackgroundTabs, image: UIImage(systemName: "stop.circle"), attributes: .destructive) {
                        pool.stopAll()
                    })
                }
                return items
            }
        }
        AgentBrowserSession.showOverview = { session in
            return MainActor.assumeIsolated {
                guard let coordinator = RelayAgentBrowserCoordinator.coordinator(of: session) else {
                    return false
                }
                let top = coordinator.rootController?.viewControllers.last as? BrowserScreen
                return coordinator.showOverview(from: top)
            }
        }
        AgentBrowserSession.overviewShown = { session in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinator(of: session)?.overviewController != nil
            }
        }
        if let context = self.context {
            // QA 2026-12-14 (chat bug 8): the island's state as Telegram's call bar (RelayAgentStatusBar.swift).
            RelayAgentStatusBar.install(context: context, mainWindow: self.mainWindow, rootController: { session in
                return MainActor.assumeIsolated {
                    return RelayAgentBrowserCoordinator.coordinator(of: session)?.rootController
                }
            })
        }
        AgentBrowserSession.islandWillOpenTask = { session in
            MainActor.assumeIsolated {
                RelayAgentBrowserCoordinator.coordinator(of: session)?.closeOverview()
            }
        }
    }

    // MARK: ⧉ in the bottom bar (2.1)

    /// ⧉: the tab overview (Phase 3); with it off, the session's task list (the agents' pages), and with no agent
    /// page to list it says so instead of doing nothing.
    func showTabs(from screen: BrowserScreen) {
        // Phase 3: the tab overview (every page the person has); the task list is the fallback without it.
        if self.showOverview(from: screen) {
            return
        }
        // The list shows only beside other pages (a single watched page has no chip and no list).
        if self.session.showList(), self.session.listShown {
            return
        }
        guard let context = self.context else {
            return
        }
        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        let controller = textAlertController(context: context, title: strings.noOtherTabs, text: strings.noOtherTabsText, actions: [
            TextAlertAction(type: .defaultAction, title: strings.ok, action: {})
        ])
        screen.present(controller, in: .window(.root))
    }

    // MARK: The dock's progress feed (docs/relay-browser-v2.md, 2.2)

    /// The bot DMs' progress posts and answers: the dock of a task in that chat shows the chat's line, its steps and, once
    /// the turn ended, the summary and the answer.
    private func installProgressFeed() {
        AgentBrowserSession.openChat = { session, channelId in
            MainActor.assumeIsolated {
                for coordinator in RelayAgentBrowserCoordinator.coordinators.values where coordinator.session === session {
                    coordinator.openChat(channelId: channelId)
                }
            }
        }
        self.agentPostsDisposable?.dispose()
        self.agentPostsDisposable = (MattermostSync.agentPostEvents(accountId: self.accountId)
        |> deliverOnMainQueue).start(next: { [weak self] event in
            MainActor.assumeIsolated {
                self?.agentPost(event)
            }
        })
    }

    private func agentPost(_ event: MattermostAgentPostEvent) {
        let conversation = Conversation(channelId: event.channelId, botUserId: event.botUserId, rootId: event.rootId)
        if let props = event.progress {
            let running = props.state == .running
            if let updated = running ? props.updated : (props.finished ?? props.updated) {
                self.session.updateCloudTurn(channel: event.channelId, bot: event.botUserId, root: event.rootId, started: props.started, updated: updated, running: running)
            }
            if let prior = self.channelProgress[conversation] {
                guard props.started >= prior.props.started else { return }
                if props.started == prior.props.started {
                    if props.state == .running && prior.props.state != .running { return }
                    if (props.finished ?? props.updated ?? event.at) < (prior.props.finished ?? prior.props.updated ?? prior.at) { return }
                }
            }
            self.channelProgress[conversation] = (props, event.at)
            if self.channelProgress.count > 64, let key = self.channelProgress.min(by: { $0.value.at < $1.value.at })?.key {
                self.channelProgress.removeValue(forKey: key)
            }
        } else if !event.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, AgentProgressText.kind(of: event.message) == .answer {
            // Only the bot's answer: not Hermes' tool lines, its «💾 Self-improvement review» notice or a transcript.
            guard event.at >= (self.channelAnswer[conversation]?.at ?? 0) else { return }
            self.channelAnswer[conversation] = (event.message, event.at)
            if self.channelAnswer.count > 64, let key = self.channelAnswer.min(by: { $0.value.at < $1.value.at })?.key {
                self.channelAnswer.removeValue(forKey: key)
            }
        }
        for task in self.session.dockedTasks() where task.conversation == conversation {
            guard let progress = self.channelProgress[conversation], Double(progress.at) / 1000.0 >= task.since.timeIntervalSince1970 - 60.0 else {
                continue
            }
            let props = progress.props
            let steps = props.steps.filter { !$0.isQuiet }.suffix(4).map { "\($0.icon) \($0.text)" }
            let current = props.current.map { "\($0.icon) \($0.text)" }
            var answer = ""
            if let reply = self.channelAnswer[conversation], reply.at >= progress.at {
                answer = reply.text
            }
            let running = props.state == .running
            let summary = props.summary ?? AgentProgressBlock.summary(props)
            self.session.updateProgress(task: task.id, AgentProgressFeed(running: running, failed: props.state == .failed, current: current, steps: Array(steps), summary: summary, answer: answer))
        }
        // The Live Activity reads every task's chat (the step's words, done), not only the docked ones'.
        RelayLiveActivityController.shared.refresh(.changed)
    }

    /// «В чат»: the task's conversation.
    func openChat(channelId: String, rootPostId: String = "") {
        guard let context = self.context, let navigationController = self.rootController,
              let topic = MattermostSync.taskTopic(accountId: self.accountId, channelId: channelId, rootPostId: rootPostId) else {
            return
        }
        if let root = topic.rootMessageId, !topic.isForum {
            mattermostOpenThread(context: context, navigationController: navigationController, peerId: topic.peerId, threadId: Int64(root.id), messageId: nil)
            return
        }
        // A bot forum (the topic is a tab of the chat), or a root not stored here yet: the chat, at the root.
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: topic.peerId))
        |> deliverOnMainQueue).startStandalone(next: { peer in
            guard let peer else {
                return
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer), subject: topic.rootMessageId.map { .message(id: .id($0), highlight: nil, timecode: nil, setupReply: false) }, keepStack: .always))
        })
    }

    // MARK: Favourites

    private func loadFavorites() {
        guard let context = self.context else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: RelayBrowserFavorites.key))
        |> deliverOnMainQueue).start(next: { [weak self] entry in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.favorites = entry?.get(RelayBrowserFavorites.self) ?? RelayBrowserFavorites()
                self.refreshStartPages()
            }
        })
    }

    func saveFavorites() {
        let value = self.favorites
        self.refreshStartPages()
        guard let context = self.context else {
            return
        }
        let _ = context.engine.preferences.update(id: RelayBrowserFavorites.key, { _ in
            return EnginePreferencesEntry(value)
        }).start()
    }

    // MARK: The start page (1.7)

    /// Telegram's theme for the start page (pipeline BROW-016), kept for the theme's style (`RelayHubPalette.apply`).
    static func applyHubPalette(_ theme: PresentationTheme) {
        RelayHubPalette.apply(background: theme.list.plainBackgroundColor, card: theme.overallDarkAppearance ? theme.list.itemBlocksBackgroundColor : theme.list.blocksBackgroundColor, link: theme.list.itemAccentColor, isDark: theme.overallDarkAppearance)
    }

    func makeStartPage(for screen: BrowserScreen) -> UIView? {
        // Telegram's theme: the page's background, its cards and the accent (pipeline BROW-016).
        if let context = self.context {
            RelayAgentBrowserCoordinator.applyHubPalette(context.sharedContext.currentPresentationData.with { $0 }.theme)
        }
        // Never over an agent's page (a bot's `open` without an address, a watched blank page): review 11.
        guard !screen.relayHeadless, !screen.relayIsAgentPage, !self.session.isAgentPage(screen) else {
            return nil
        }
        let view = RelayStartPageView()
        view.onOpenSite = { [weak screen] url in
            screen?.relayOpen(url: url)
        }
        view.onOpenTask = { [weak self] id in
            _ = self?.session.openTask(id: id)
        }
        // A background tab's «Открыть»: its page in this tab, as a favourite opens (it is the person's page now, not an
        // agent's: openBrowser(url:) marked it one, so it never showed in «Ваши»).
        view.onOpenTab = { [weak screen] tab in
            screen?.relayOpen(url: tab.id)
        }
        view.onAddFavorite = { [weak self] site in
            guard let self else { return }
            self.favorites.add(url: site.url, title: site.title)
            self.saveFavorites()
        }
        view.onRemoveFavorite = { [weak self] site in
            guard let self else { return }
            self.favorites.remove(url: site.url)
            self.saveFavorites()
        }
        view.onEditFavorites = { [weak self] shown, edited in
            guard let self else { return }
            self.favorites.apply(shown: shown, edited: edited)
            self.saveFavorites()
        }
        view.onShowAllLive = { [weak self, weak screen] in
            guard let self, let screen else { return }
            self.showTabs(from: screen)
        }
        view.onAsk = { [weak self, weak screen] chip in
            self?.ask(chip, from: screen)
        }
        view.onOpenApp = { [weak self] appId in
            _ = self?.openApp(appId)
        }
        view.allChatLinks = { [weak self] in
            return self?.chatLinks ?? []
        }
        // «Все» as Telegram's own list screen (pipeline BROW-049).
        view.presentAllChatLinks = { [weak self, weak screen] links, open in
            guard let context = self?.context, let screen else {
                return (dismiss: {}, isShown: { false })
            }
            return relayPresentChatLinksList(context: context, from: screen, links: links, strings: AgentStrings(AgentBrowserSession.chromeLanguage), open: open)
        }
        self.startPages.append(RelayStartPageEntry(view: view, screen: screen))
        self.startChatLinks()
        self.refresh(view)
        self.startStartPageTimer()
        return view
    }

    func startPageModel() -> StartPageModel {
        var background: [StartPageModel.BackgroundTab] = []
        for tab in self.apps.native.backgroundTabs.tabs {
            let state: StartPageModel.BackgroundTab.State
            switch tab.state {
            case "needs_you", "needsYou":
                state = .needsYou
            case "loading", "opening":
                state = .opening
            default:
                state = tab.isAudio ? (tab.playing ? .playing : .paused) : .keeping
            }
            let info = self.apps.native.backgroundTabs.appInfo(tab.appId)
            // The tab's address is its id here: «Открыть» shows that page.
            background.append(StartPageModel.BackgroundTab(id: tab.url, app: info.name.isEmpty ? tab.name : info.name, label: tab.label, site: tab.host, state: state))
        }
        let favorites = self.favorites.items.map { StartPageModel.Site(url: $0.url, title: $0.title) }
        let recent = (self.browsing.personsRecentVisits()).map { StartPageModel.Site(url: $0.url, title: $0.title) }
        return StartPageModel(live: self.session.startPageTasks(), background: background, favorites: favorites, recent: recent, chatLinks: self.chatLinks, askBot: self.defaultBot()?.name, apps: self.startPageApps())
    }

    // MARK: The Relay hub (docs/relay-browser-v2.md, 3.3)

    /// Agent control: the agent status strip on or off (off brings rc-1's floating island back), live.
    public static var agentStatusStripEnabled: Bool {
        get { RelayAgentStatusBar.enabled }
        set {
            RelayAgentStatusBar.enabled = newValue
            for coordinator in self.coordinators.values {
                coordinator.session.refreshIsland()
            }
        }
    }

    /// Agent control (docs/relay-agent-control.md): the account's default agent (the same rule as «Попросить …»).
    public static func agentDefaultBot(accountId: AccountRecordId) -> (userId: String, name: String)? {
        return self.coordinators[accountId]?.defaultBot()
    }

    /// The bot «Попросить …» asks: the bot of the most recent agent task, else the last bot that drove the browser.
    func defaultBot() -> (userId: String, name: String)? {
        if let bot = self.session.latestTaskBot() {
            return bot
        }
        if let bot = self.browsing.latestDrivingBot() {
            if bot.name.isEmpty, let app = self.apps.apps.first(where: { $0.botUserId == bot.userId }) {
                return (bot.userId, app.botName)
            }
            return bot
        }
        return nil
    }

    /// The person's Relay apps with a page and a shown icon, as the Apps tab lists them.
    func startPageApps() -> [StartPageModel.App] {
        return self.apps.apps.filter { self.apps.hasPage($0.id) && !self.apps.iconHidden($0.id) }.map { app in
            return StartPageModel.App(id: app.id, name: app.name, glyph: app.icon ?? "", color: RelayAgentBrowserCoordinator.hexColor(app.color))
        }
    }

    static func hexColor(_ text: String?) -> UInt32? {
        guard var hex = text?.trimmingCharacters(in: .whitespaces), !hex.isEmpty else {
            return nil
        }
        if hex.hasPrefix("#") {
            hex.removeFirst()
        }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else {
            return nil
        }
        return value
    }

    /// A chip: the default bot's chat opens with the request typed in, not sent.
    func ask(_ chip: StartAsk.Chip, from screen: BrowserScreen?) {
        guard let context = self.context, let navigationController = self.rootController, let bot = self.defaultBot(),
              let peerId = MattermostSync.relayCallPeerId(accountId: self.accountId, userId: bot.userId) else {
            return
        }
        screen?.relayCloseAddressBar()
        let text = AgentStrings(AgentBrowserSession.chromeLanguage).askRequest(chip)
        // Never replace an unsent draft (the owner): the request goes on a new line below it. The chat under the
        // browser saved its draft when it disappeared, so the stored interface state is current.
        let draft = context.engine.peers.getOpaqueChatInterfaceState(peerId: peerId, threadId: nil)
        |> take(1)
        |> map { state -> NSAttributedString in
            return state.flatMap { ChatInterfaceState.parse($0).composeInputState.inputText } ?? NSAttributedString()
        }
        let _ = (combineLatest(context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId)), draft)
        |> deliverOnMainQueue).startStandalone(next: { peer, draft in
            guard let peer else {
                return
            }
            let input = NSMutableAttributedString(string: text)
            if StartAsk.draftEnds(draft.string, with: text) {
                input.setAttributedString(draft)
            } else if let separator = StartAsk.draftSeparator(draft.string) {
                input.setAttributedString(draft)
                input.append(NSAttributedString(string: separator + text))
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer), updateTextInputState: ChatTextInputState(inputText: input), activateInput: .text, keepStack: .always))
        })
    }

    /// Links in the person's 30 most recent chats, from the local database: Mattermost posts with a link carry the
    /// `.webPage` tag (MattermostSync's PostConverter tags any URL entity, preview or not), so each chat's tagged history
    /// view gives its newest links. Server search is not used (it needs words to search for).
    func startChatLinks() {
        guard self.chatLinksDisposable == nil, let context = self.context else {
            return
        }
        let account = context.account
        let peers = context.engine.messages.chatList(group: .root, count: 30)
        |> map { list -> [EnginePeer] in
            return list.items.compactMap { $0.renderedPeer.peer }
        }
        |> distinctUntilChanged(isEqual: { $0.map(\.id) == $1.map(\.id) })
        let links = peers
        |> mapToSignal { peers -> Signal<[StartPageModel.ChatLink], NoError> in
            guard !peers.isEmpty else {
                return .single([])
            }
            let views = peers.map { peer -> Signal<[StartPageModel.ChatLink], NoError> in
                return account.viewTracker.aroundMessageHistoryViewForLocation(.peer(peerId: peer.id, threadId: nil), index: .upperBound, anchorIndex: .upperBound, count: 10, trackHoles: false, fixedCombinedReadStates: nil, tag: .tag(.webPage))
                |> map { view -> [StartPageModel.ChatLink] in
                    return view.0.entries.flatMap { RelayAgentBrowserCoordinator.chatLinks(in: EngineMessage($0.message), chat: peer) }
                }
                |> distinctUntilChanged
            }
            return combineLatest(views)
            |> map { lists -> [StartPageModel.ChatLink] in
                return StartPageModel.chatLinks(lists.flatMap { $0 })
            }
        }
        self.chatLinksDisposable = (links
        |> deliverOnMainQueue).start(next: { [weak self] links in
            MainActor.assumeIsolated {
                guard let self, self.chatLinks != links else { return }
                self.chatLinks = links
                self.refreshStartPages()
            }
        })
    }

    func stopChatLinks() {
        self.chatLinksDisposable?.dispose()
        self.chatLinksDisposable = nil
        // Not shown again until they are read again (no stale links in a start page or the typing suggestions).
        self.chatLinks = []
    }

    /// The links of one message: its preview's page, else its links (a bare address, or a link under text), without
    /// Mattermost's own channel links.
    nonisolated static func chatLinks(in message: EngineMessage, chat: EnginePeer) -> [StartPageModel.ChatLink] {
        let sender = message.author.map { RelayAgentBrowserCoordinator.firstName($0) } ?? ""
        let chatName: String
        if case .user = chat {
            chatName = ""
        } else {
            chatName = RelayAgentBrowserCoordinator.firstName(chat)
        }
        let date = Double(message.timestamp)
        var result: [StartPageModel.ChatLink] = []
        var seen = Set<String>()
        func add(_ url: String, _ title: String) {
            guard StartPageModel.isWebSite(url), !url.contains("/_redirect/"), seen.insert(url).inserted else {
                return
            }
            result.append(StartPageModel.ChatLink(url: url, title: title, sender: sender, chat: chatName, date: date))
        }
        for media in message.media {
            if let webpage = media as? TelegramMediaWebpage, case let .Loaded(content) = webpage.content {
                add(content.url, content.title ?? content.websiteName ?? "")
            }
        }
        let text = message.text as NSString
        for attribute in message.attributes {
            guard let entities = attribute as? TextEntitiesMessageAttribute else { continue }
            for entity in entities.entities {
                let range = NSRange(location: entity.range.lowerBound, length: entity.range.count)
                guard range.location >= 0, range.location + range.length <= text.length else { continue }
                let piece = text.substring(with: range)
                switch entity.type {
                case .Url:
                    let url = piece.contains("://") ? piece : "https://" + piece
                    add(url, result.isEmpty ? RelayAgentBrowserCoordinator.textAround(message.text, without: piece) : "")
                case let .TextUrl(url):
                    add(url, piece)
                default:
                    break
                }
            }
        }
        return result
    }

    /// The message's words without the link, when they say something (a title for a bare address).
    nonisolated static func textAround(_ text: String, without link: String) -> String {
        let rest = text.replacingOccurrences(of: link, with: " ").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        let trimmed = rest.trimmingCharacters(in: CharacterSet(charactersIn: " :—-–·,"))
        return trimmed.count >= 3 ? String(trimmed.prefix(90)) : ""
    }

    /// «Аня»: a person's first name (else the username), a chat's title.
    nonisolated static func firstName(_ peer: EnginePeer) -> String {
        switch peer {
        case let .user(user):
            if let first = user.firstName, !first.isEmpty {
                return first
            }
            if let last = user.lastName, !last.isEmpty {
                return last
            }
            return user.addressName ?? ""
        case let .channel(channel):
            return channel.title
        case let .legacyGroup(group):
            return group.title
        case let .community(community):
            return community.title
        case .secretChat:
            return ""
        }
    }

    /// The suggestions while the address is edited over the start page (3.3): the person's sites, requests for the top
    /// one, chat links, the web search.
    func makeTypingSuggestions(for screen: BrowserScreen) -> (UIView & RelayBrowserTypingView)? {
        guard !screen.relayHeadless, !screen.relayIsAgentPage, !self.session.isAgentPage(screen) else {
            return nil
        }
        let view = RelayStartSuggestionsView()
        view.strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        view.provider = { [weak self, weak view] query in
            guard let self else {
                return StartSuggestions(query: query, favorites: [], visits: [], chatLinks: [], askBot: nil, now: Date().timeIntervalSince1970)
            }
            view?.strings = AgentStrings(AgentBrowserSession.chromeLanguage)
            let favorites = self.favorites.items.map { StartPageModel.Site(url: $0.url, title: $0.title) }
            let visits = self.browsing.personsVisits().map { StartSuggestions.Visit(url: $0.url, title: $0.title, at: $0.at) }
            return StartSuggestions(query: query, favorites: favorites, visits: visits, chatLinks: self.chatLinks, askBot: self.defaultBot()?.name, now: Date().timeIntervalSince1970)
        }
        view.onOpenSite = { [weak screen] url in
            screen?.relayOpen(url: url)
        }
        view.onSearch = { [weak screen] text in
            screen?.relayOpen(typed: text)
        }
        view.onAsk = { [weak self, weak screen] chip in
            self?.ask(chip, from: screen)
        }
        self.startChatLinks()
        let host = RelayStartTypingHost(content: view)
        self.typingViews.add(host)
        return host
    }

    private func refresh(_ view: RelayStartPageView) {
        view.update(model: self.startPageModel(), strings: AgentStrings(AgentBrowserSession.chromeLanguage))
    }

    func refreshStartPages() {
        self.startPages.removeAll { $0.view == nil || $0.screen == nil }
        for entry in self.startPages {
            if let view = entry.view, view.window != nil, !view.isHidden {
                self.refresh(view)
            }
        }
    }

    /// While a start page is on screen its live tasks follow (every 2 s; nothing runs without one).
    private func startStartPageTimer() {
        guard self.startPageTimer == nil else {
            return
        }
        self.startPageTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.startPages.removeAll { $0.view == nil || $0.screen == nil }
                if self.startPages.isEmpty {
                    timer.invalidate()
                    self.startPageTimer = nil
                    self.stopChatLinks()
                    return
                }
                // A start page kept by a browser that moved on (navigated, minimized) is not on screen: the 30 chats'
                // link views stop until one shows again (review 3).
                let visible = self.startPages.contains { entry in
                    guard let view = entry.view else { return false }
                    return view.window != nil && !view.isHidden
                } || self.typingViews.allObjects.contains { $0.window != nil && !$0.isHidden }
                if !visible {
                    self.stopChatLinks()
                    return
                }
                self.startChatLinks()
                self.refreshStartPages()
            }
        }
    }

    // MARK: ✕ on an agent's page (review 14: close is not stop)

    /// The page an agent drives: «Свернуть» (the task goes on) or «Остановить задачу». True when it asked.
    func closeAgentPage(_ screen: BrowserScreen) -> Bool {
        guard let context = self.context, let task = self.session.pageTask(screen) else {
            return false
        }
        let strings = task.strings
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let id = task.id
        let controller = textAlertController(context: context, title: strings.closeAgentPageTitle(task.label), text: strings.closeAgentPageText, actions: [
            TextAlertAction(type: .defaultAction, title: strings.minimize, action: { [weak self, weak screen] in
                guard let self, let screen else { return }
                if task.watched {
                    self.session.unwatchAgentPage()
                } else {
                    screen.relayMinimize()
                }
            }),
            TextAlertAction(type: .destructiveAction, title: strings.stopTask, action: { [weak self, weak screen] in
                guard let self else { return }
                _ = self.session.stop(task: id)
                screen?.dismiss()
            }),
            TextAlertAction(type: .genericAction, title: strings.cancel, action: {})
        ], actionLayout: .vertical)
        _ = presentationData
        screen.present(controller, in: .window(.root))
        return true
    }
}

/// The browser's typing view (BrowserUI's protocol) around the Telegram-free suggestions.
final class RelayStartTypingHost: UIView, RelayBrowserTypingView {
    let content: RelayStartSuggestionsView

    init(content: RelayStartSuggestionsView) {
        self.content = content
        super.init(frame: .zero)
        self.addSubview(content)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func relayUpdate(query: String) {
        self.content.update(query: query)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.content.frame = self.bounds
    }
}
