import Foundation
import UIKit
import WebKit
import AsyncDisplayKit
import Display
import TelegramCore
import TelegramPresentationData
import AccountContext
import BrowserUI
import PresentationDataUtils
import RelayAgentSession
import RelayAppsCore
import RelayBrowserKit

/// The tab overview (docs/relay-browser-v2.md, 3.1), opened by the bottom bar's ⧉ and the island: every page the person
/// has in one grid — the agents' live pages (the session's tasks; watch on a tap), the apps' background tabs (show the
/// page), the person's minimized browsers (maximize). A Telegram `ViewController` on the window's root over everything;
/// the island is raised over it.
final class RelayTabOverviewController: ViewController {
    /// Off: ⧉ and the island open the task list again (Phase 2).
    static var enabled = true

    weak var coordinator: RelayAgentBrowserCoordinator?
    /// The browser the overview was opened from (its card is outlined), if any.
    weak var openedFrom: BrowserScreen?
    let contentView = RelayTabOverviewView()
    private(set) var model = TabOverviewModel(agent: [], background: [], yours: [])
    private(set) var isShown = false
    private var dismissing = false
    private var timer: Foundation.Timer?
    private var lastPictures = Date.distantPast
    /// The person's own browsers by card id.
    private var ownScreens: [String: WeakScreen] = [:]
    private var presentationData: PresentationData

    struct WeakScreen {
        weak var screen: BrowserScreen?
    }

    init(coordinator: RelayAgentBrowserCoordinator, context: AccountContext, openedFrom: BrowserScreen?) {
        self.coordinator = coordinator
        self.openedFrom = openedFrom
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = self.presentationData.theme.overallDarkAppearance ? .White : .Black
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.timer?.invalidate()
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = .clear
        self.displayNodeDidLoad()
        self.contentView.overrideUserInterfaceStyle = self.presentationData.theme.overallDarkAppearance ? .dark : .light
        self.contentView.alpha = 0.0
        self.contentView.onDone = { [weak self] in
            self?.close()
        }
        self.contentView.onNew = { [weak self] in
            self?.openNewTab()
        }
        self.contentView.onStopAll = { [weak self] in
            self?.askStopAll()
        }
        self.contentView.onOpen = { [weak self] card in
            self?.open(card)
        }
        self.contentView.onClose = { [weak self] card in
            self?.closeCard(card)
        }
        self.contentView.onPlayPause = { [weak self] card in
            self?.playPause(card)
        }
        self.contentView.menuForCard = { [weak self] card in
            return self?.menu(for: card)
        }
        self.displayNode.view.addSubview(self.contentView)
        self.refresh()
        self.timer = Foundation.Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.contentView.frame = CGRect(origin: .zero, size: layout.size)
        // The groups keep to the band (iPhone Duo); the bottom bar spans the strip. Room at the top for the status bar
        // and the island under it (expanded, 56 pt).
        let statusHeight = layout.statusBarHeight ?? layout.safeInsets.top
        let islandBottom = RelayAgentPresenceController.islandGeometry(layout).top + RelayIslandLayout.expandedHeight
        let band = layout.sideInsets(forBandFrom: 0.0, to: layout.size.height)
        self.contentView.contentInsets = UIEdgeInsets(top: max(statusHeight + 40.0, islandBottom + 14.0), left: band.left, bottom: layout.intrinsicInsets.bottom > 0.0 ? layout.intrinsicInsets.bottom : layout.safeInsets.bottom, right: band.right)
        let bottomEdge = layout.bottomEdgeSideInsets()
        self.contentView.barSideInsets = (bottomEdge.left, bottomEdge.right)
        if !self.isShown {
            self.isShown = true
            self.contentView.transform = CGAffineTransform(scaleX: 1.04, y: 1.04)
            UIView.animate(withDuration: 0.25, delay: 0.0, options: [.curveEaseOut], animations: {
                self.contentView.alpha = 1.0
                self.contentView.transform = .identity
            })
        }
        // The first pictures, now that the cards have a size (review 4).
        if self.lastPictures == .distantPast, self.contentView.bounds.width > 64.0 {
            self.lastPictures = Date()
            self.takePictures()
        }
    }

    // MARK: The model

    func refresh() {
        guard let coordinator = self.coordinator, !self.dismissing else {
            return
        }
        let session = coordinator.session
        let current = self.openedFrom.flatMap { session.taskId(owning: $0) }
        var background: [TabOverviewModel.BackgroundEntry] = []
        let pool = coordinator.apps.native.backgroundTabs
        for tab in pool.tabs {
            let info = pool.appInfo(tab.appId)
            background.append(TabOverviewModel.BackgroundEntry(tab: StartPageModel.BackgroundTab(id: RelayTabOverviewController.backgroundId(tab), app: info.name.isEmpty ? tab.name : info.name, label: tab.label, site: tab.host, state: RelayTabOverviewController.state(tab)), since: tab.since))
        }
        var yours: [TabOverviewModel.OwnTab] = []
        var screens: [String: WeakScreen] = [:]
        func own(_ screen: BrowserScreen, current: Bool) {
            guard !session.isAgentPage(screen), !screen.relayIsAgentPage, !screen.relayHeadless else {
                return
            }
            let id = "screen-\(UInt(bitPattern: ObjectIdentifier(screen).hashValue))"
            guard screens[id] == nil else {
                return
            }
            screens[id] = WeakScreen(screen: screen)
            let page = screen.relayPage
            // A blank page (the start page) reads «Новая вкладка» (review 9).
            let url = page?.url ?? ""
            let blank = url.isEmpty || url == "about:blank"
            let title = blank ? AgentStrings(AgentBrowserSession.chromeLanguage).newTab : (page?.title ?? "")
            yours.append(TabOverviewModel.OwnTab(id: id, title: title, url: blank ? "" : url, current: current))
        }
        if let from = self.openedFrom, !from.isMinimized {
            own(from, current: true)
        }
        // The minimized ones, newest first.
        for controller in (coordinator.rootController?.minimizedContainer?.controllers ?? []).reversed() {
            if let screen = controller as? BrowserScreen {
                own(screen, current: false)
            }
        }
        self.ownScreens = screens
        let model = TabOverviewModel(agent: session.overviewTasks(), currentAgent: current, background: background, yours: yours)
        self.model = model
        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        self.contentView.update(sections: model.sections(strings), footer: model.footer(strings), strings: strings)
        // The pictures: at once, then every few seconds (the agents' pages change).
        // Not before the first layout (width 0: the cards' size would be negative); containerLayoutUpdated takes them.
        if self.contentView.bounds.width > 64.0, Date().timeIntervalSince(self.lastPictures) > 3.0 {
            self.lastPictures = Date()
            self.takePictures()
        }
    }

    static func backgroundId(_ tab: RelayAppBackgroundTabs.Tab) -> String {
        return "bg:\(tab.appId)/\(tab.name)"
    }

    static func state(_ tab: RelayAppBackgroundTabs.Tab) -> StartPageModel.BackgroundTab.State {
        switch tab.state {
        case "needs_you", "needsYou", "needs_person":
            return .needsYou
        case "loading", "opening":
            return .opening
        default:
            return tab.isAudio ? (tab.playing ? .playing : .paused) : .keeping
        }
    }

    private func backgroundTab(_ id: String) -> RelayAppBackgroundTabs.Tab? {
        return self.coordinator?.apps.native.backgroundTabs.tabs.first { RelayTabOverviewController.backgroundId($0) == id }
    }

    private func takePictures() {
        guard let coordinator = self.coordinator else {
            return
        }
        let width = RelayTabOverviewView.grid(width: max(1.0, self.contentView.bounds.width - 32.0)).card.width
        let aspect = RelayTabOverviewView.pictureAspect
        for task in self.model.agent {
            let id = task.id
            coordinator.session.overviewThumbnail(id: id, width: width, aspect: aspect) { [weak self] image in
                MainActor.assumeIsolated {
                    if let image {
                        self?.contentView.setThumbnail(id: id, image: image)
                    }
                }
            }
        }
        var webViews: [(String, WKWebView)] = []
        for entry in self.model.background {
            if let tab = self.backgroundTab(entry.tab.id) {
                webViews.append((entry.tab.id, tab.webView))
            }
        }
        for (id, weakScreen) in self.ownScreens {
            if let webView = weakScreen.screen?.relayAgentWebView {
                webViews.append((id, webView))
            }
        }
        for (id, webView) in webViews where webView.bounds.width > 0.0 {
            let configuration = WKSnapshotConfiguration()
            configuration.afterScreenUpdates = false
            configuration.rect = CGRect(x: 0.0, y: 0.0, width: webView.bounds.width, height: min(webView.bounds.height, webView.bounds.width * aspect))
            configuration.snapshotWidth = NSNumber(value: Double(width))
            webView.takeSnapshot(with: configuration) { [weak self] image, _ in
                MainActor.assumeIsolated {
                    if let image {
                        self?.contentView.setThumbnail(id: id, image: image)
                    }
                }
            }
        }
    }

    // MARK: Actions

    /// Goes away (animated), then `then`.
    func close(then: (() -> Void)? = nil) {
        guard !self.dismissing else {
            return
        }
        self.dismissing = true
        self.timer?.invalidate()
        self.timer = nil
        if self.coordinator?.overviewController === self {
            self.coordinator?.overviewController = nil
            self.coordinator?.session.refreshIsland()
        }
        UIView.animate(withDuration: 0.2, animations: {
            self.contentView.alpha = 0.0
            self.contentView.transform = CGAffineTransform(scaleX: 1.03, y: 1.03)
        }, completion: { _ in
            self.dismiss()
        })
        then?()
    }

    private func open(_ card: TabOverviewModel.Card) {
        guard let coordinator = self.coordinator else {
            return
        }
        switch card.group {
        case .agent:
            if card.accent == .current {
                self.close()
            } else {
                self.close {
                    _ = coordinator.session.openOverviewTask(id: card.id)
                }
            }
        case .background:
            guard let tab = self.backgroundTab(card.id), let url = URL(string: tab.url) else {
                return
            }
            self.close {
                _ = coordinator.openBrowser(url: url)
            }
        case .yours:
            let screen = self.ownScreens[card.id]?.screen
            self.close {
                if let screen, screen.isMinimized {
                    screen.relayMaximize()
                }
            }
        }
    }

    private func closeCard(_ card: TabOverviewModel.Card) {
        guard let coordinator = self.coordinator else {
            return
        }
        switch card.group {
        case .agent:
            coordinator.session.stopOverviewTask(id: card.id)
        case .background:
            if let tab = self.backgroundTab(card.id) {
                coordinator.apps.native.backgroundTabs.stop(tab)
            }
        case .yours:
            guard let screen = self.ownScreens[card.id]?.screen else {
                break
            }
            if screen.isMinimized, let container = coordinator.rootController?.minimizedContainer {
                if container.controllers.count <= 1 {
                    container.dismissAll(completion: {})
                } else {
                    container.removeController(screen)
                }
            } else {
                screen.dismiss()
            }
        }
        // The model follows at once (the page may take a moment to go).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refresh()
        }
        self.refresh()
    }

    private func playPause(_ card: TabOverviewModel.Card) {
        guard let coordinator = self.coordinator, let tab = self.backgroundTab(card.id) else {
            return
        }
        let pool = coordinator.apps.native.backgroundTabs
        Task { @MainActor [weak self] in
            _ = await pool.perform("toggle", on: tab)
            try? await Task.sleep(nanoseconds: 300_000_000)
            pool.pollMedia(tab)
            self?.refresh()
        }
    }

    private func openNewTab() {
        guard let coordinator = self.coordinator else {
            return
        }
        self.close {
            coordinator.openStartPage()
        }
    }

    private func askStopAll() {
        guard let coordinator = self.coordinator, let context = coordinator.context else {
            return
        }
        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        let controller = textAlertController(context: context, title: strings.stopAllAgentTasksTitle, text: strings.stopAllAgentTasksText, actions: [
            TextAlertAction(type: .genericAction, title: strings.cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: strings.stop, action: { [weak self] in
                self?.coordinator?.session.stopAllAgentTasks()
                self?.refresh()
            })
        ])
        coordinator.mainWindow?.present(controller, on: .root)
    }

    private func menu(for card: TabOverviewModel.Card) -> UIMenu? {
        guard let coordinator = self.coordinator else {
            return nil
        }
        let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
        switch card.group {
        case .agent:
            let id = card.id
            return UIMenu(children: [
                UIAction(title: strings.watch, image: UIImage(systemName: "eye")) { [weak self] _ in self?.open(card) },
                UIAction(title: strings.takeOver, image: UIImage(systemName: "hand.raised")) { [weak self] _ in
                    self?.close {
                        coordinator.session.takeOverOverviewTask(id: id)
                    }
                },
                UIAction(title: strings.stopTask, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] _ in self?.closeCard(card) }
            ])
        case .background:
            guard let tab = self.backgroundTab(card.id) else {
                return nil
            }
            return UIMenu(children: coordinator.backgroundTabMenu(tab, strings: strings, beforeShow: { [weak self] in self?.close() }))
        case .yours:
            return nil
        }
    }

    // MARK: DEBUG

    var debugState: [String: Any] {
        return [
            "shown": self.isShown && !self.dismissing,
            "footer": self.contentView.footer,
            "groups": self.contentView.debugGroups,
            "order": self.contentView.sections.map { $0.group.rawValue }
        ]
    }

    /// A card's tap or ✕ from the debug remote (by group and index).
    func debugTap(group: TabOverviewModel.Group, index: Int, close: Bool) -> Bool {
        guard let section = self.contentView.sections.first(where: { $0.group == group }), index >= 0, index < section.cards.count else {
            return false
        }
        let card = section.cards[index]
        if close {
            self.closeCard(card)
        } else {
            self.open(card)
        }
        return true
    }

    func debugStopAll() {
        self.askStopAll()
    }
}

extension RelayAgentBrowserCoordinator {
    // MARK: The tab overview (3.1)

    /// Opens the overview (over everything, the island raised over it); true when it opened.
    @discardableResult
    func showOverview(from screen: BrowserScreen?) -> Bool {
        guard RelayTabOverviewController.enabled, let context = self.context, let window = self.mainWindow else {
            return false
        }
        if let existing = self.overviewController, existing.isShown {
            existing.refresh()
            return true
        }
        let controller = RelayTabOverviewController(coordinator: self, context: context, openedFrom: screen)
        self.overviewController = controller
        window.present(controller, on: .root)
        // The island stays over the overview (rec-tabs): shown for the page it covers, raised over it.
        self.session.refreshIsland()
        self.session.raisePresence()
        return true
    }

    func refreshOverview() {
        self.overviewController?.refresh()
    }

    func closeOverview() {
        self.overviewController?.close()
    }

    /// «+»: a new browser on the start page (as the Apps tab's Browser tile opens it).
    func openStartPage() {
        guard let context = self.context, let root = self.rootController else {
            return
        }
        let browser = BrowserScreen(context: context, subject: .webPage(url: "about:blank"))
        browser.relayFocusAddressOnAppear = BrowserScreen.relayStartPageFactory == nil
        browser.relayWantsStartPage = true
        root.pushViewController(browser)
    }

    /// A background tab's items (the island's menu, a card's menu): Show Page, Play/Pause, Stop.
    func backgroundTabMenu(_ tab: RelayAppBackgroundTabs.Tab, strings: AgentStrings, beforeShow: (() -> Void)? = nil) -> [UIMenuElement] {
        let pool = self.apps.native.backgroundTabs
        var actions: [UIMenuElement] = [
            UIAction(title: strings.showPage, image: UIImage(systemName: "safari")) { [weak self] _ in
                beforeShow?()
                if let url = URL(string: tab.url) {
                    _ = self?.openBrowser(url: url)
                }
            }
        ]
        if tab.isAudio {
            actions.append(UIAction(title: tab.playing ? strings.pause : strings.play, image: UIImage(systemName: tab.playing ? "pause.fill" : "play.fill")) { _ in
                Task { @MainActor in
                    _ = await pool.perform("toggle", on: tab)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    pool.pollMedia(tab)
                }
            })
        }
        actions.append(UIAction(title: strings.stopBackgroundTab, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { _ in
            pool.stop(tab)
        })
        return actions
    }
}
