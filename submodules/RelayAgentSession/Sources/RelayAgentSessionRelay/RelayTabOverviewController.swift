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
import SwiftSignalKit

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
    private var presentationDataDisposable: Disposable?

    struct WeakScreen {
        weak var screen: BrowserScreen?
    }

    init(coordinator: RelayAgentBrowserCoordinator, context: AccountContext, openedFrom: BrowserScreen?) {
        self.coordinator = coordinator
        self.openedFrom = openedFrom
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: nil)
        // VoiceOver reads the overview alone (pipeline BROW-014): Telegram's navigation hides the browser and the chats
        // under a controller that blocks the background (it resets any flag set by hand on its next layout).
        self.blocksBackgroundWhenInOverlay = true
        self.applyTheme()
        // The theme follows every change while the overview is up, as Telegram's controllers follow presentationData
        // (BROW-078: auto-night switches the theme at sunset with the browser open).
        self.presentationDataDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            MainActor.assumeIsolated {
                guard let self else {
                    return
                }
                let previousTheme = self.presentationData.theme
                self.presentationData = presentationData
                if previousTheme !== presentationData.theme {
                    self.applyTheme()
                }
            }
        })
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.timer?.invalidate()
        self.presentationDataDisposable?.dispose()
    }

    /// Telegram's theme for the overview (pipeline BROW-016): grouped background, cells, accent, and the status bar.
    private func applyTheme() {
        let theme = self.presentationData.theme
        self.statusBar.statusBarStyle = theme.overallDarkAppearance ? .White : .Black
        self.contentView.applyTheme(background: theme.list.blocksBackgroundColor, card: theme.list.itemBlocksBackgroundColor, accent: theme.list.itemAccentColor, isDark: theme.overallDarkAppearance)
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = .clear
        self.displayNodeDidLoad()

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
        // UI4-5: Telegram's tick as a card swiped sideways passes the point where letting go closes it.
        let haptic = HapticFeedback()
        self.contentView.onSwipeTick = {
            haptic.tap()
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
            // Telegram's spring (pipeline BROW-015: a plain ease-out fade).
            let transition = ContainedViewLayoutTransition.animated(duration: 0.4, curve: .spring)
            self.contentView.layer.transform = CATransform3DMakeScale(1.04, 1.04, 1.0)
            transition.updateAlpha(layer: self.contentView.layer, alpha: 1.0)
            transition.updateTransformScale(layer: self.contentView.layer, scale: 1.0)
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
            let id = RelayTabOverviewController.ownId(screen)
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
        // Every other browser of the person's still on the navigation (one an agent page or a popup was pushed over):
        // a tab too, never hidden from the overview.
        for screen in (coordinator.rootController?.viewControllers ?? []).reversed().compactMap({ $0 as? BrowserScreen }) where !screen.isMinimized {
            own(screen, current: false)
        }
        // The minimized ones, newest first.
        for controller in (coordinator.rootController?.minimizedContainer?.controllers ?? []).reversed() {
            if let screen = controller as? BrowserScreen {
                own(screen, current: false)
            }
        }
        self.ownScreens = screens
        // Browser UI v4 (UI4-1): «Ваши» in the tab order the bar's swipe walks (Safari's grid is in tab order too).
        coordinator.syncTabStrip()
        let byId = Dictionary(yours.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        yours = coordinator.tabStrip.ordered(yours.map { $0.id }).compactMap { byId[$0] }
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
            guard let screen = weakScreen.screen else {
                continue
            }
            // A start page is a native view over a blank web view: its picture is the screen itself (QA B2: the
            // card was a white square).
            if screen.relayShowsStartPage, screen.isViewLoaded, screen.view.bounds.width > 0.0 {
                let view = screen.view!
                let size = CGSize(width: view.bounds.width, height: min(view.bounds.height, view.bounds.width * aspect))
                let format = UIGraphicsImageRendererFormat()
                format.scale = max(1.0, width / size.width * 2.0)
                // The screen on display draws its hierarchy; a minimized one (in the strip, mostly off screen, where
                // drawHierarchy gives a blank picture: QA review 13) renders its layer tree.
                let minimized = screen.isMinimized
                let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                    if minimized {
                        view.layer.render(in: context.cgContext)
                    } else {
                        view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
                    }
                }
                self.contentView.setThumbnail(id: id, image: image)
                continue
            }
            if let webView = screen.relayAgentWebView {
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
        let transition = ContainedViewLayoutTransition.animated(duration: 0.3, curve: .spring)
        transition.updateTransformScale(layer: self.contentView.layer, scale: 1.03)
        let coordinator = self.coordinator
        transition.updateAlpha(layer: self.contentView.layer, alpha: 0.0, completion: { [weak self] _ in
            self?.dismiss()
            // UI4-6: ⧉'s count on the page under the overview follows what was closed or opened there.
            coordinator?.refreshTopBrowserChrome()
        })
        then?()
    }

    private func open(_ card: TabOverviewModel.Card) {
        switch card.group {
        case .agent:
            self.switchTab(to: .agent(card.id))
        case .background:
            self.switchTab(to: .background(card.id))
        case .yours:
            self.switchTab(to: .own(card.id))
        }
    }

    /// Safari's tab switch (RelayBrowserKit `TabSwitch`), after the overview fades.
    func switchTab(to target: TabSwitch.Target) {
        guard let coordinator = self.coordinator else {
            return
        }
        let background: RelayAppBackgroundTabs.Tab?
        if case let .background(id) = target {
            background = self.backgroundTab(id)
        } else {
            background = nil
        }
        self.close {
            coordinator.switchTab(to: target, background: background)
        }
    }

    /// A tab's id for the browser's lifetime. Not its address (review 3: a new browser at a closed one's address took
    /// its place in the tab order): a UUID made with the browser (`BrowserScreen.relayTabId`).
    static func ownId(_ screen: BrowserScreen) -> String {
        return "screen-" + screen.relayTabId
    }

    private func closeCard(_ card: TabOverviewModel.Card) {
        guard let coordinator = self.coordinator else {
            return
        }
        switch card.group {
        case .agent:
            // An agent's task stops only after a question, as the browser's ✕ asks on its page (QA B10): a waiting
            // bot is usually between two steps of the same job.
            if let task = self.model.agent.first(where: { $0.id == card.id }), let context = coordinator.context {
                let strings = AgentStrings(AgentBrowserSession.chromeLanguage)
                let label = task.title.isEmpty ? (task.site.isEmpty ? task.bot : task.site) : task.title
                let id = card.id
                let controller = textAlertController(context: context, title: strings.stopTaskTitle(label), text: strings.stopTaskText, actions: [
                    TextAlertAction(type: .genericAction, title: strings.cancel, action: {}),
                    TextAlertAction(type: .destructiveAction, title: strings.stop, action: { [weak self] in
                        self?.coordinator?.session.stopOverviewTask(id: id)
                        self?.refresh()
                    })
                ])
                coordinator.mainWindow?.present(controller, on: .root)
                return
            }
            coordinator.session.stopOverviewTask(id: card.id)
        case .background:
            if let tab = self.backgroundTab(card.id) {
                coordinator.apps.native.backgroundTabs.stop(tab)
            }
        case .yours:
            guard let screen = self.ownScreens[card.id]?.screen else {
                break
            }
            if screen.isMinimized, let root = coordinator.rootController, let container = root.minimizedContainer {
                // The browsing context keeps the page's text as for a closed browser.
                BrowserScreen.relayEventHandler?(screen, .closing)
                if container.controllers.count <= 1 {
                    // The navigation's own dismissal: the container's `dismissAll` alone only animated, the last
                    // minimized browser stayed (QA B8).
                    root.dismissMinimizedControllers(animated: true)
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

    /// «+»: a new tab on the start page beside the others (the page on screen stays in «Ваши»).
    private func openNewTab() {
        self.switchTab(to: .newTab)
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
                RelayMenus.action(title: strings.watch, image: UIImage(systemName: "eye")) { [weak self] in self?.open(card) },
                RelayMenus.action(title: strings.takeOver, image: UIImage(systemName: "hand.raised")) { [weak self] in
                    self?.close {
                        coordinator.session.takeOverOverviewTask(id: id)
                    }
                },
                RelayMenus.action(title: strings.stopTask, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] in self?.closeCard(card) }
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

    /// Safari's tab switch (RelayBrowserKit `TabSwitch`): the browsers on screen are put away first — the person's
    /// page minimizes into Telegram's strip, so it stays a tab in «Ваши»; a watched agent page goes back offscreen —
    /// then the picked tab (or «+»'s new start page, or a background tab's page) comes forward. Nothing on screen is
    /// replaced or closed (the owner's report, 2026-12-14: «+» replaced the page on screen).
    ///
    /// Only the browsers at the top of the navigation are "on screen" (one under a chat stays where it is, listed in
    /// «Ваши»), one at a time: each minimize waits for Telegram's strip to finish the last (a maximize or a second add
    /// during its animation is dropped). iPad keeps Telegram's behaviour: no strip there, the new page goes on top.
    func switchTab(to target: TabSwitch.Target, background: RelayAppBackgroundTabs.Tab? = nil) {
        guard let root = self.rootController else {
            return
        }
        let session = self.session
        let minimized = (root.minimizedContainer?.controllers ?? []).compactMap { $0 as? BrowserScreen }
        // The target must exist before anything is put away (review 5): else the person lands on the chats with nothing.
        switch target {
        case .newTab:
            break
        case let .reopen(url):
            guard URL(string: url) != nil else { return }
        case let .own(id):
            let known = minimized.contains { RelayTabOverviewController.ownId($0) == id } || root.viewControllers.contains { ($0 as? BrowserScreen).map { RelayTabOverviewController.ownId($0) == id } ?? false }
            guard known else { return }
        case let .agent(id):
            guard session.overviewTasks().contains(where: { $0.id == id }) else { return }
        case .background:
            guard background.flatMap({ URL(string: $0.url) }) != nil else { return }
        }
        // The run of browsers on top of the navigation, bottom to top; an agent's page that is not the watched one (a
        // legacy pushed page) ends the run: Telegram's minimize would hide it in a strip the overview does not list.
        var run: [BrowserScreen] = []
        for controller in root.viewControllers.reversed() {
            guard let screen = controller as? BrowserScreen, !screen.isMinimized else {
                break
            }
            if screen.relayIsAgentPage, self.watchedScreen !== screen {
                break
            }
            run.insert(screen, at: 0)
        }
        var screens: [String: BrowserScreen] = [:]
        var shown: [TabSwitch.Shown] = []
        for screen in run {
            if self.watchedScreen === screen, let task = session.taskId(owning: screen) {
                screens[task] = screen
                shown.append(TabSwitch.Shown(id: task, kind: .agent))
            } else {
                let id = RelayTabOverviewController.ownId(screen)
                screens[id] = screen
                shown.append(TabSwitch.Shown(id: id, kind: .own))
            }
        }
        let regular = root.validLayout?.metrics.widthClass == .regular
        let steps = TabSwitch.plan(shown: regular ? [] : shown, target: target)
        var putAway: [BrowserScreen] = []
        var finish: [TabSwitch.Step] = []
        for step in steps {
            switch step {
            case let .minimize(id), let .unwatch(id):
                if let screen = screens[id] {
                    putAway.append(screen)
                }
            case .openStartPage, .maximize, .watch, .showBackground, .openPage:
                finish.append(step)
            }
        }
        // A picked own tab under a chat (not minimized, not on top): it comes back up (review 6).
        if case let .own(id) = target, !regular, finish.isEmpty, !shown.contains(where: { $0.id == id }), let buried = root.viewControllers.compactMap({ $0 as? BrowserScreen }).first(where: { RelayTabOverviewController.ownId($0) == id }) {
            var stack = root.viewControllers.filter { $0 !== buried }
            stack.append(buried)
            root.setViewControllers(stack, animated: true)
            return
        }
        self.putAway(putAway) { [weak self] in
            guard let self else { return }
            for step in finish {
                switch step {
                case .openStartPage:
                    self.openStartPage()
                case let .maximize(id):
                    if let screen = (root.minimizedContainer?.controllers ?? []).compactMap({ $0 as? BrowserScreen }).first(where: { RelayTabOverviewController.ownId($0) == id }) {
                        screen.relayMaximize()
                    } else if let screen = root.viewControllers.compactMap({ $0 as? BrowserScreen }).first(where: { RelayTabOverviewController.ownId($0) == id }) {
                        var stack = root.viewControllers.filter { $0 !== screen }
                        stack.append(screen)
                        root.setViewControllers(stack, animated: true)
                    }
                case let .watch(id):
                    _ = self.session.openOverviewTask(id: id)
                case .showBackground:
                    if let tab = background, let url = URL(string: tab.url) {
                        self.openPersonBrowser(url: url)
                    }
                case let .openPage(address):
                    if let url = URL(string: address) {
                        self.openPersonBrowser(url: url)
                    }
                case .minimize, .unwatch:
                    break
                }
            }
        }
    }

    /// Puts the browsers away top first (the person's minimize: a watched agent page goes back offscreen through
    /// `relayMinimizeOverride`), each after Telegram's strip and the navigation have settled, then `then`.
    private func putAway(_ screens: [BrowserScreen], then: @escaping () -> Void) {
        guard let screen = screens.last else {
            self.whenStripIdle(then)
            return
        }
        let rest = Array(screens.dropLast())
        // A watched agent page leaves by the navigation's pop (0.4 s), the person's page by the strip's add.
        let popped = self.watchedScreen === screen
        screen.requestMinimize(topEdgeOffset: nil, initialVelocity: nil)
        Queue.mainQueue().after(popped ? 0.45 : 0.1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else {
                    then()
                    return
                }
                self.whenStripIdle {
                    self.putAway(rest, then: then)
                }
            }
        }
    }

    /// `then` once Telegram's minimized strip runs no animation (polled; at most 2 s). Its add starts on the next
    /// commit, so it waits at least 0.2 s.
    private func whenStripIdle(_ then: @escaping () -> Void, waited: Double = 0.0) {
        let idle = self.rootController?.minimizedContainer?.relayIsIdle ?? true
        if (idle && waited >= 0.2) || waited >= 2.0 {
            then()
            return
        }
        Queue.mainQueue().after(0.05) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else {
                    then()
                    return
                }
                self.whenStripIdle(then, waited: waited + 0.05)
            }
        }
    }

    /// A page of the person's own (a background tab's «Показать страницу»): an ordinary browser, a tab in «Ваши».
    @discardableResult
    func openPersonBrowser(url: URL) -> BrowserScreen? {
        guard let context = self.context, let root = self.rootController else {
            return nil
        }
        let browser = BrowserScreen(context: context, subject: .webPage(url: url.absoluteString))
        root.pushViewController(browser)
        return browser
    }

    /// «+»: a new browser on the start page (as the Apps tab's Browser tile opens it).
    func openStartPage() {
        guard let root = self.rootController, let browser = self.makeStartPage() else {
            return
        }
        root.pushViewController(browser)
    }

    /// A new browser on the start page, not shown yet («+», the bar swipe past the last tab).
    func makeStartPage() -> BrowserScreen? {
        guard let context = self.context else {
            return nil
        }
        let browser = BrowserScreen(context: context, subject: .webPage(url: "about:blank"))
        browser.relayFocusAddressOnAppear = BrowserScreen.relayStartPageFactory == nil
        browser.relayWantsStartPage = true
        return browser
    }

    /// A background tab's items (the island's menu, a card's menu): Show Page, Play/Pause, Stop.
    func backgroundTabMenu(_ tab: RelayAppBackgroundTabs.Tab, strings: AgentStrings, beforeShow: (() -> Void)? = nil) -> [UIMenuElement] {
        let pool = self.apps.native.backgroundTabs
        var actions: [UIMenuElement] = [
            RelayMenus.action(title: strings.showPage, image: UIImage(systemName: "safari")) { [weak self] in
                beforeShow?()
                self?.switchTab(to: .background(RelayTabOverviewController.backgroundId(tab)), background: tab)
            }
        ]
        if tab.isAudio {
            actions.append(RelayMenus.action(title: tab.playing ? strings.pause : strings.play, image: UIImage(systemName: tab.playing ? "pause.fill" : "play.fill")) {
                Task { @MainActor in
                    _ = await pool.perform("toggle", on: tab)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    pool.pollMedia(tab)
                }
            })
        }
        actions.append(RelayMenus.action(title: strings.stopBackgroundTab, image: UIImage(systemName: "stop.circle"), attributes: .destructive) {
            pool.stop(tab)
        })
        return actions
    }
}

// MARK: The round browser button left of the tab bar (rc-4, the owner: «слева снизу где сейчас в таббаре кнопка с
// виталиком вставим кнопку для открытия браузера»; docs/relay-browser-tabs-spec.md, TABS-F9)

public extension RelayAgentBrowserCoordinator {
    /// The person's own tabs (never an agent's page): the browsers on the navigation and the minimized ones.
    internal func personTabs() -> [BrowserScreen] {
        var seen = Set<String>()
        var out: [BrowserScreen] = []
        let onStack = (self.rootController?.viewControllers ?? []).compactMap { $0 as? BrowserScreen }.filter { !$0.isMinimized }
        let minimized = (self.rootController?.minimizedContainer?.controllers ?? []).reversed().compactMap { $0 as? BrowserScreen }
        for screen in onStack + minimized {
            guard !self.session.isAgentPage(screen), !screen.relayIsAgentPage, !screen.relayHeadless else {
                continue
            }
            if seen.insert(RelayTabOverviewController.ownId(screen)).inserted {
                out.append(screen)
            }
        }
        return out
    }

    private static var personBrowserOpenedAt: Double = 0.0

    /// Tap: the browser where the person left off: the one tab, the tab overview when there are several, a new start
    /// page when there are none.
    static func openPersonBrowser(accountId: AccountRecordId) {
        guard let coordinator = self.coordinators[accountId] else {
            return
        }
        // rc-4 BROW-085: the second tap of a double tap, while what the first one opened comes up (the tab bar still
        // takes touches): the button found that new page among the tabs and «switched» to it, which minimized it.
        let now = CACurrentMediaTime()
        guard now - self.personBrowserOpenedAt > 0.6 else {
            return
        }
        self.personBrowserOpenedAt = now
        let tabs = coordinator.personTabs()
        if tabs.count > 1, coordinator.showOverview(from: nil) {
            return
        }
        if let one = tabs.first {
            coordinator.switchTab(to: .own(RelayTabOverviewController.ownId(one)))
        } else {
            coordinator.switchTab(to: .newTab)
        }
    }

    /// The menu's «Новая вкладка».
    static func openNewPersonTab(accountId: AccountRecordId) {
        self.coordinators[accountId]?.switchTab(to: .newTab)
    }

    /// The menu's «Все вкладки»: the tab overview (with no tab yet, its empty «Ваши» and «+»).
    static func showPersonTabs(accountId: AccountRecordId) {
        _ = self.coordinators[accountId]?.showOverview(from: nil)
    }
}
