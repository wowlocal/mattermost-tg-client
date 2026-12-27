import Foundation
import UIKit
import WebKit
import AsyncDisplayKit
import Display
import TelegramCore
import TelegramPresentationData
import AccountContext
import RelayAgentBrowser
import UIKitRuntimeUtils
import RelayAppsCore

/// A bot app, full screen (docs/relay-agent-browser.md, "Bot apps"), on Relay's navigation stack: the screen is
/// RelayAppsCore's `RelayAppView` (the web view, the capsule, the morph, reloads, load reports) in a Telegram
/// `ViewController`, which adds the status bar, the navigation (Ask <bot> opens the chat, the alerts) and the agent's
/// page host (the agent's bar goes on this screen's view). The agent's browser tools act on it like on the browser.
///
/// A screen that morphs out of its tile flies over the live Apps tab: the navigation takes the view of a covered
/// controller out of the window, so for the length of a morph this screen puts the controller below it back under
/// itself (`relayAppViewShowUnderlay`), laid out with the screen's own layout. That layout is the navigation's for
/// its top controller, whatever it is now (shorter than the window while a browser is minimized), so the tab under
/// the app is exactly the tab the person sees before and after.
public final class RelayAppScreen: ViewController, AgentPageHost, RelayAppViewHost {
    private let context: AccountContext
    /// The app's view (RelayAppsCore).
    public let appView: RelayAppView
    private var presentationData: PresentationData
    private var validLayout: ContainerViewLayout?
    /// The controller below this screen while its view is under this screen's for a morph.
    private weak var underlay: ViewController?

    public convenience init(context: AccountContext, appId: String, path: String? = nil) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let manager = RelayAppsManager.manager(accountId: context.account.id)
        self.init(context: context, appView: RelayAppView(manager: manager, appId: appId, path: path, theme: RelayAppsTheme(presentationTheme: presentationData.theme)))
    }

    /// A screen for a view the Apps tab made (prewarmed on touch-down, with its morph set).
    init(context: AccountContext, appView: RelayAppView) {
        self.context = context
        self.appView = appView
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style
        appView.host = self
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    public var appId: String {
        return self.appView.appId
    }

    public var app: RelayAppSummary? {
        return self.appView.app
    }

    /// The version the page shows (its load's pinned snapshot).
    public var shownVersion: String? {
        return self.appView.shownVersion
    }

    /// Page loads since the screen opened.
    public var loadCount: Int {
        return self.appView.loadCount
    }

    /// DEBUG: the morph's state and marks.
    public var morphDebugState: [String: Any] {
        return self.appView.morphDebugState
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        // The app view draws the app's background itself; behind a morph the tab's last frame shows.
        self.displayNode.backgroundColor = self.appView.morph == nil ? self.presentationData.theme.list.plainBackgroundColor : .clear
        self.displayNodeDidLoad()
        self.view.addSubview(self.appView)
        self.appView.attach()
        if self.appView.ownsEdgePan {
            // The morph's own edge pan is meant to scrub the way back. This flag takes the navigation's swipe from the
            // middle of the screen away, not its swipe from the left edge (InteractiveTransitionGestureRecognizer:
            // only `disablesInteractiveTransitionGestureRecognizerNow` turns that off), so the two recognizers
            // compete for an edge swipe. With synthesized touches on the simulator the navigation's slide takes it
            // (they never start a UIScreenEdgePanGestureRecognizer, in the Lab neither); which one a finger gets is
            // not measured. Either way works: the slide pops the screen and the tile is the tab's own.
            self.view.disablesInteractiveTransitionGestureRecognizer = true
        }
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.appView.didAppear()
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.appView.didDisappear()
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.validLayout = layout
        // The tab under a morph first: the app view measures the tile's rect from it.
        if let underlay = self.shownUnderlay {
            self.layoutUnderlay(underlay, layout: layout, transition: transition)
        }
        self.appView.frame = CGRect(origin: .zero, size: layout.size)
        let top = max(layout.statusBarHeight ?? 0.0, layout.safeInsets.top)
        // The display's corners are this view's only where it reaches them: a minimized browser's bar sits between
        // the navigation's content and the display's bottom edge (the navigation drops the screen's corner radii for
        // its own transitions then, NavigationContainer).
        let cornerRadius = layout.deviceMetrics.screenCornerRadius
        let reachesBottom = (self.navigationController as? NavigationController)?.minimizedContainer == nil
        let hostLayout = RelayAppsHostLayout(size: layout.size, safeInsets: layout.safeInsets, top: top, bottom: layout.intrinsicInsets.bottom + layout.safeInsets.bottom, topCornerRadius: cornerRadius, bottomCornerRadius: reachesBottom ? cornerRadius : 0.0)
        self.appView.update(layout: hostLayout, setFrame: { view, frame in
            transition.updateFrame(view: view, frame: frame)
        })
    }

    // MARK: RelayAppViewHost

    public func relayAppViewDismiss(_ appView: RelayAppView, animated: Bool) {
        // An underlay stays where it is: the navigation shows that controller next, and finds its view in place.
        self.underlay = nil
        if let navigationController = self.navigationController as? NavigationController {
            navigationController.filterController(self, animated: animated)
        } else {
            self.dismiss()
        }
    }

    /// The controller under this screen whose view this screen put there (not one the navigation shows itself).
    private var shownUnderlay: ViewController? {
        guard let underlay = self.underlay, underlay.isNodeLoaded, self.isNodeLoaded, let container = self.displayNode.supernode, underlay.displayNode.supernode === container else {
            return nil
        }
        return underlay
    }

    /// The layout the navigation gives the controller it shows: this screen's own (without the keyboard, as the
    /// navigation's back swipe lays the controller below out).
    private func layoutUnderlay(_ controller: ViewController, layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        controller.containerLayoutUpdated(layout.withUpdatedInputHeight(nil), transition: transition)
        transition.updateFrame(node: controller.displayNode, frame: CGRect(origin: .zero, size: layout.size))
    }

    /// The controller below this screen on the navigation stack goes back under this screen's view, laid out as the
    /// navigation will lay it out when this screen is gone, as the navigation's own back swipe does
    /// (`NavigationContainer`'s pan). False when this screen is not on top of a stack with something below it.
    public func relayAppViewShowUnderlay(_ appView: RelayAppView) -> Bool {
        guard self.isNodeLoaded, let layout = self.validLayout, let container = self.displayNode.supernode, let navigationController = self.navigationController as? NavigationController else {
            return false
        }
        if navigationController.fillingMaster, self.coversFullWidthMaster {
            // iPad, the Apps tab filling the window: this screen covers the master, which stays live under it (the
            // controller below on the stack may be a hidden chat, never to be put here).
            return self.view.window != nil
        }
        let controllers = navigationController.viewControllers
        guard controllers.count >= 2, controllers[controllers.count - 1] === self, let below = controllers[controllers.count - 2] as? ViewController else {
            return false
        }
        if below.isNodeLoaded, below.displayNode.supernode != nil, below.displayNode.supernode !== container {
            // The navigation shows it beside this screen (a split layout): it is live already.
            return below.view.window != nil
        }
        self.underlay = below
        self.layoutUnderlay(below, layout: layout, transition: .immediate)
        if below.displayNode.supernode !== container {
            // Its appearance is the navigation's to announce (when this screen goes), not this insertion's.
            below.setIgnoreAppearanceMethodInvocations(true)
            container.insertSubnode(below.displayNode, belowSubnode: self.displayNode)
            below.setIgnoreAppearanceMethodInvocations(false)
            below.displayNode.recursivelyEnsureDisplaySynchronously(true)
        }
        return true
    }

    /// The morph is over with the app open: the controller below leaves the window again, unless the navigation
    /// shows it by now (this screen was removed meanwhile).
    public func relayAppViewHideUnderlay(_ appView: RelayAppView) {
        guard let below = self.shownUnderlay else {
            self.underlay = nil
            return
        }
        self.underlay = nil
        if let navigationController = self.navigationController as? NavigationController, navigationController.viewControllers.last === below {
            return
        }
        below.setIgnoreAppearanceMethodInvocations(true)
        below.displayNode.removeFromSupernode()
        below.setIgnoreAppearanceMethodInvocations(false)
    }

    public func relayAppsAskBot(_ app: RelayAppSummary) {
        guard let navigationController = self.navigationController as? NavigationController else {
            return
        }
        RelayAppsNavigation.openChat(context: self.context, app: app, navigationController: navigationController)
    }

    public func relayAppsConfirm(title: String, message: String, action: String, perform: @escaping () -> Void) {
        RelayAppsNavigation.confirm(context: self.context, on: self, title: title, message: message, action: action, perform: perform)
    }

    /// A link out of the app: Relay's browser over the app screen (back returns to the app), unless it opts out.
    public func relayAppsOpenLink(_ url: String, open: RelayLinkOpen?) {
        RelayLinkOpener.open(context: self.context, url: url, open: open, navigationController: self.navigationController as? NavigationController)
    }

    // MARK: AgentPageHost

    public var agentPageWebView: WKWebView? {
        return self.isViewLoaded ? self.appView.agentPageWebView : nil
    }

    public var agentPageContainerView: UIView {
        return self.view
    }

    public var agentPageApp: (id: String, botUserId: String)? {
        return self.appView.agentPageApp
    }

    public func agentPageConsole() -> [String]? {
        return self.appView.agentPageConsole()
    }

    public func agentPageClose() {
        self.appView.close()
    }

    // MARK: Load reports (the agent's push)

    /// Waits up to `timeout` for the page to show `version` (reloading it if it shows another), and describes the
    /// load: version, timing, errors and the console tail.
    public func loadReport(version: String, timeout: TimeInterval) async -> [String: Any] {
        return await self.appView.loadReport(version: version, timeout: timeout)
    }
}
