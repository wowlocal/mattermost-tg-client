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
public final class RelayAppScreen: ViewController, AgentPageHost, RelayAppViewHost {
    private let context: AccountContext
    /// The app's view (RelayAppsCore).
    public let appView: RelayAppView
    private var presentationData: PresentationData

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
            // The morph's own edge pan scrubs the way back; the navigation's slide would not match it.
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
        self.appView.frame = CGRect(origin: .zero, size: layout.size)
        let top = max(layout.statusBarHeight ?? 0.0, layout.safeInsets.top)
        let hostLayout = RelayAppsHostLayout(size: layout.size, safeInsets: layout.safeInsets, top: top, bottom: layout.intrinsicInsets.bottom + layout.safeInsets.bottom, screenCornerRadius: layout.deviceMetrics.screenCornerRadius)
        self.appView.update(layout: hostLayout, setFrame: { view, frame in
            transition.updateFrame(view: view, frame: frame)
        })
    }

    // MARK: RelayAppViewHost

    public func relayAppViewDismiss(_ appView: RelayAppView, animated: Bool) {
        if let navigationController = self.navigationController as? NavigationController {
            navigationController.filterController(self, animated: animated)
        } else {
            self.dismiss()
        }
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
