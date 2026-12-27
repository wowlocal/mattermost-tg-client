import Foundation
import UIKit
import WebKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import MattermostUI
import BrowserUI
import PresentationDataUtils
import RelayAppsCore

/// The Apps tab (docs/relay-agent-browser.md, "Bot apps" and "Widgets"). The grid, its tiles, widgets, menus and the
/// morph into an app are RelayAppsCore's `RelayAppsGridView`; this controller is Relay's host for it: the navigation
/// bar, the tab bar item and its badge, the theme, Relay's in-app browser for the Browser tile (on an empty page with
/// the address field focused), the app screens it pushes, the bot's chat and the alerts.
public final class RelayAppsTabController: ViewController, RelayAppsGridHost {
    private let context: AccountContext
    private let manager: RelayAppsManager
    private var presentationData: PresentationData
    private var presentationDataDisposable: Disposable?
    private var observer: Int?
    private var gridView: RelayAppsGridView?
    private var validLayout: ContainerViewLayout?

    public init(context: AccountContext) {
        self.context = context
        self.manager = RelayAppsManager.manager(accountId: context.account.id)
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentationData, style: .glass))
        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style
        self.title = RelayAppsStrings.current.apps
        self.updateTabBarItem()
        self.observer = self.manager.addObserver { [weak self] in
            self?.updateTabBarItem()
        }
        // Widgets render for the agent's reports too, before the tab is first shown: their theme is set now.
        self.manager.widgets.setTheme(self.appsTheme.widgetTheme)
        self.manager.nativeWidgets.setTheme(self.appsTheme)
        self.presentationDataDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            guard let self else { return }
            self.presentationData = presentationData
            self.statusBar.statusBarStyle = presentationData.theme.rootController.statusBarStyle.style
            self.navigationBar?.updatePresentationData(NavigationBarPresentationData(presentationData: presentationData, style: .glass), transition: .immediate)
            self.updateTabBarItem()
            self.manager.widgets.setTheme(self.appsTheme.widgetTheme)
            self.manager.nativeWidgets.setTheme(self.appsTheme)
            if self.isNodeLoaded {
                self.displayNode.backgroundColor = presentationData.theme.list.plainBackgroundColor
            }
            self.gridView?.setTheme(self.appsTheme)
        })
        self.scrollToTop = { [weak self] in
            self?.gridView?.scrollToTop()
        }
        // The tab is made at launch: bring the list in step once the account is up.
        self.manager.pull(reason: "launch")
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    /// The long press of the Apps button (docs/relay-nav-activity-hub.md §3): the launcher menu, set by
    /// TelegramRootController (it has the context menus).
    public var tabBarContextActionImpl: ((ContextExtractedContentContainingView, ContextGesture) -> Void)?

    override public func tabBarItemContextAction(sourceView: ContextExtractedContentContainingView, gesture: ContextGesture) {
        if let tabBarContextActionImpl = self.tabBarContextActionImpl {
            tabBarContextActionImpl(sourceView, gesture)
        } else {
            super.tabBarItemContextAction(sourceView: sourceView, gesture: gesture)
        }
    }

    deinit {
        self.presentationDataDisposable?.dispose()
        if let observer = self.observer {
            let manager = self.manager
            Queue.mainQueue().async {
                MainActor.assumeIsolated {
                    manager.removeObserver(observer)
                }
            }
        }
    }

    private var appsTheme: RelayAppsTheme {
        return RelayAppsTheme(presentationTheme: self.presentationData.theme)
    }

    private func updateTabBarItem() {
        let icons = relayTabBarIcons(.apps, theme: self.presentationData.theme)
        self.tabBarItem.title = RelayAppsStrings.current.apps
        self.tabBarItem.image = icons.image
        self.tabBarItem.selectedImage = icons.selectedImage
        let badges = self.manager.apps.filter { self.manager.badge($0.id) != nil }.count
        self.tabBarItem.badgeValue = badges > 0 ? "\(badges)" : nil
    }

    /// iPad and the app on a Mac: the Apps tab takes the whole window, not the split's narrow master column
    /// (docs/relay-apps-layout.md, "iPad"). Chats bring the split back.
    override public var prefersFullWidthMaster: Bool {
        return true
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNodeDidLoad()
        self.displayNode.backgroundColor = self.presentationData.theme.list.plainBackgroundColor
        let gridView = RelayAppsGridView(manager: self.manager, theme: self.appsTheme)
        gridView.host = self
        // Below the navigation bar, which displayNodeDidLoad added.
        self.view.insertSubview(gridView, at: 0)
        self.gridView = gridView
        gridView.hubPull = self.makeHubPull(source: gridView)
        // A layout that came before the view loaded (the tab bar lays out every tab).
        if let layout = self.validLayout {
            self.layoutGrid(layout, transition: .immediate)
        }
        #if DEBUG
        // The scroll benchmark (docs/relay-agent-browser.md, "Widgets"): touch and hold the tab's title.
        if let navigationBar = self.navigationBar {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(self.benchmarkPress(_:)))
            press.minimumPressDuration = 0.8
            navigationBar.view.addGestureRecognizer(press)
        }
        #endif
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.gridView?.willAppear()
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.gridView?.didDisappear()
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.validLayout = layout
        self.layoutGrid(layout, transition: transition)
    }

    private func layoutGrid(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        guard let gridView = self.gridView else { return }
        gridView.frame = CGRect(origin: .zero, size: layout.size)
        let top = self.navigationLayout(layout: layout).navigationFrame.maxY
        let cornerRadius = layout.deviceMetrics.screenCornerRadius
        let hostLayout = RelayAppsHostLayout(size: layout.size, safeInsets: layout.safeInsets, top: top, bottom: layout.intrinsicInsets.bottom + layout.safeInsets.bottom, topCornerRadius: cornerRadius, bottomCornerRadius: cornerRadius)
        gridView.update(layout: hostLayout, setFrame: { view, frame in
            transition.updateFrame(view: view, frame: frame)
        })
    }

    // MARK: RelayAppsGridHost

    /// The Browser tile: Relay's in-app browser (the browser's own data store, so the person's sign-ins), on the start
    /// page (no keyboard). The agent's tools work on it like on any
    /// browser (the coordinator drives the topmost `BrowserScreen`).
    public func relayAppsOpenBrowser() {
        guard let navigationController = self.navigationController as? NavigationController else { return }
        let browser = BrowserScreen(context: self.context, subject: .webPage(url: "about:blank"))
        // iPad: over the Apps tab while it fills the window.
        browser.coversFullWidthMaster = true
        // The start page shows over the blank page, with no keyboard (docs/relay-browser-v2.md, 1.7); without one the
        // address field is focused as before.
        browser.relayFocusAddressOnAppear = BrowserScreen.relayStartPageFactory == nil
        browser.relayWantsStartPage = true
        navigationController.pushViewController(browser)
    }

    /// The app screen goes on the root navigation stack; with the morph it is pushed without the navigation's slide
    /// (it flies over this tab, which the screen keeps under itself while it morphs: `RelayAppScreen`).
    public func relayAppsPresent(_ appView: RelayAppView, animated: Bool) {
        guard let navigationController = self.navigationController as? NavigationController else { return }
        let screen = RelayAppScreen(context: self.context, appView: appView)
        // iPad: over the Apps tab while it fills the window, full width (docs/relay-apps-layout.md, "iPad").
        screen.coversFullWidthMaster = true
        if animated {
            navigationController.pushViewController(screen)
        } else {
            navigationController.pushViewController(screen, animated: false, completion: {})
        }
    }

    /// The expanded card covers the whole tab, the navigation bar included (docs/relay-apps-layout.md).
    public func relayAppsCardContainer() -> UIView? {
        return self.isViewLoaded ? self.view : nil
    }

    public func relayAppsAskBot(_ app: RelayAppSummary) {
        guard let navigationController = self.navigationController as? NavigationController else { return }
        RelayAppsNavigation.openChat(context: self.context, app: app, navigationController: navigationController)
    }

    public func relayAppsConfirm(title: String, message: String, action: String, perform: @escaping () -> Void) {
        RelayAppsNavigation.confirm(context: self.context, on: self, title: title, message: message, action: action, perform: perform)
    }

    /// A link from an app's card or widget on the tab: Relay's browser over the tab, unless it opts out.
    public func relayAppsOpenLink(_ url: String, open: RelayLinkOpen?) {
        RelayLinkOpener.open(context: self.context, url: url, open: open, navigationController: self.navigationController as? NavigationController)
    }

    #if DEBUG
    public func debugOpenBrowser() {
        self.relayAppsOpenBrowser()
    }

    /// Debug remote: a tap on the tile, as the UI does it (with the morph when the tile is on screen).
    public func debugOpen(appId: String, widget: String? = nil) -> Bool {
        return self.gridView?.debugOpen(appId: appId, widget: widget) ?? false
    }

    public var debugCollectionView: UICollectionView? {
        return self.gridView?.debugCollectionView
    }

    /// The long-press menu of a tile, as titles (submenus "Size ▸ Small|Medium"); nil when there is no such tile.
    public var debugCardWebView: WKWebView? {
        return self.gridView?.debugCardWebView
    }

    public func debugCardState() -> [String: Any] {
        return self.gridView?.debugCardState() ?? [:]
    }

    public func debugCard(_ action: String, fraction: CGFloat, release: Bool) -> Bool {
        return self.gridView?.debugCard(action, fraction: fraction, release: release) ?? false
    }

    public func debugMove(appId: String, widget: String?, to: Int) -> Bool {
        return self.gridView?.debugMove(appId: appId, widget: widget, to: to) ?? false
    }

    public func debugMenu(appId: String, widget: String?) -> [String]? {
        return self.gridView?.debugMenu(appId: appId, widget: widget)
    }

    /// The tiles with their frames in the window (for AXe taps and swipes).
    public func debugTiles() -> [[String: Any]] {
        return self.gridView?.debugTiles() ?? []
    }

    /// Scrolls the tile into the middle of the screen (the campaign taps tiles by their accessibility frame).
    public func debugReveal(appId: String, widget: String?) -> Bool {
        return self.gridView?.debugReveal(appId: appId, widget: widget) ?? false
    }

    public func debugSetGlass(_ glass: RelayTileGlass) {
        self.gridView?.debugSetGlass(glass)
    }

    public func debugScroll(to y: CGFloat) {
        self.gridView?.debugScroll(to: y)
    }

    @objc private func benchmarkPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, self.gridView?.benchmarkRunning == false else { return }
        let presentationData = self.presentationData
        let alert = textAlertController(context: self.context, title: "Scroll benchmark", text: "Scrolls a test grid of widgets by itself and measures every frame, then shows the numbers and posts them to the server. Keep the phone still and do not touch the screen.\n\nQuick: 9 runs, about 3 minutes. Full: 37 runs, about 12 minutes.", actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .genericAction, title: "Full", action: { [weak self] in
                self?.startBenchmark(matrix: "full")
            }),
            TextAlertAction(type: .defaultAction, title: "Quick", action: { [weak self] in
                self?.startBenchmark(matrix: "quick")
            })
        ], actionLayout: .vertical)
        self.present(alert, in: .window(.root))
    }

    /// Starts the scroll benchmark (the long press, or the debug remote's `apps do=scrollbench`).
    @discardableResult
    public func startBenchmark(matrix: String) -> Bool {
        return self.gridView?.startBenchmark(matrix: matrix) ?? false
    }
    #endif
}
