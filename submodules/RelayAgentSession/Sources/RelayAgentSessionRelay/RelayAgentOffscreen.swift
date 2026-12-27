import Foundation
import UIKit
import WebKit
import UserNotifications
import AsyncDisplayKit
import SwiftSignalKit
import Display
import UIKitRuntimeUtils
import TelegramCore
import AccountContext
import BrowserUI
import RelayAgentBrowser
import RelayAgentSession
import RelayBrowserKit

// Relay's side of the agent's offscreen pages (docs/relay-agent-offscreen.md): the agent's `BrowserScreen` lives on the
// session's stage at the back of the main window's root container, headless (nothing it raises shows over the
// person's screen); the chip's tap pushes that same screen on the root navigation (no reload) and the person's
// minimize takes it back; the chip and the cards are a Telegram overlay on the window's root that lets touches
// through; the keep-awake goes through Telegram's own counted idle-timer extension; notifications through
// UNUserNotificationCenter (the authorization Relay already asks for).
extension RelayAgentBrowserCoordinator {
    func installOffscreen() {
        BrowserScreen.relayMinimizeOverride = { screen in
            return MainActor.assumeIsolated {
                guard let coordinator = RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId], coordinator.watchedScreen === screen, coordinator.session.isAgentPage(screen) else {
                    return false
                }
                coordinator.session.unwatchAgentPage()
                return true
            }
        }
        BrowserScreen.relayOpenOffscreen = { opener, url, configuration in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinators[opener.relayAccountId]?.openPopupOffscreen(opener: opener, url: url, configuration: configuration)
            }
        }
        AgentKeepAwake.shared.systemHold = { [weak self] in
            guard let bindings = self?.context?.sharedContext.applicationBindings else {
                let previous = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
                return { UIApplication.shared.isIdleTimerDisabled = previous }
            }
            // Telegram's counted extension (voice recording and calls use it too).
            let extensionDisposable = bindings.pushIdleTimerExtension()
            return { extensionDisposable.dispose() }
        }
    }

    /// The layout a staged page is given: the root navigation's, full size, without the keyboard.
    private func stageLayout(size: CGSize) -> ContainerViewLayout? {
        guard let root = self.rootController?.validLayout else {
            return nil
        }
        return ContainerViewLayout(size: size, metrics: root.metrics, deviceMetrics: root.deviceMetrics, intrinsicInsets: UIEdgeInsets(), safeInsets: root.safeInsets, reservedCorners: root.reservedCorners, division: root.division, additionalInsets: UIEdgeInsets(), statusBarHeight: root.statusBarHeight, inputHeight: nil, inputHeightIsInteractivellyChanging: false, inVoiceOver: root.inVoiceOver, presentedInFormSheet: false)
    }

    /// Puts a screen on the stage: its view added in this same turn (the web view is made and starts loading on the
    /// first access to the view), laid out at the stage's size, headless, out of UIKit's appearance calls.
    private func stage(_ screen: BrowserScreen, on stage: AgentOffscreenStage) {
        if let container = self.windowContainerView {
            stage.install(in: container)
        }
        screen.relayHeadless = true
        screen.setIgnoreAppearanceMethodInvocations(true)
        stage.add(screen.view)
        screen.setIgnoreAppearanceMethodInvocations(false)
        if let layout = self.stageLayout(size: stage.size) {
            screen.containerLayoutUpdated(layout, transition: .immediate)
        }
        if !self.stagedScreens.contains(where: { $0 === screen }) {
            self.stagedScreens.append(screen)
        }
        self.transitScreens.removeAll { $0 === screen }
    }

    private func unstage(_ screen: BrowserScreen, from stage: AgentOffscreenStage) {
        screen.setIgnoreAppearanceMethodInvocations(true)
        stage.remove(screen.view)
        screen.setIgnoreAppearanceMethodInvocations(false)
        self.stagedScreens.removeAll { $0 === screen }
        self.transitScreens.removeAll { $0 === screen }
    }

    /// A page on a headless screen opened a window (sign-in popups): its screen goes on the stage over the opener,
    /// with WebKit's configuration (it loads nothing itself and keeps `window.opener`); the agent's commands act on
    /// it until it closes.
    func openPopupOffscreen(opener: BrowserScreen, url: String, configuration: WKWebViewConfiguration) -> WKWebView? {
        guard let context = self.context, self.stagedScreens.contains(where: { $0 === opener }) || self.watchedScreen === opener || self.transitScreens.contains(where: { $0 === opener }) else {
            return nil
        }
        // A task's stack is at most 3 deep: a 4th window is refused as a popup blocker would (the bot hears why).
        guard self.session.canOpenPopup(over: opener) else {
            self.session.popupRefused(over: opener, url: url)
            return nil
        }
        let popup = BrowserScreen(context: context, subject: .webPage(url: url), preferredConfiguration: configuration)
        self.stage(popup, on: self.session.stage)
        self.session.agentPageOpened(popup, opener: opener)
        return popup.relayAgentWebView
    }

    /// The screen is about to close (✕, the agent's `close`, a popup's `window.close()`): off the stage, forgotten.
    func agentScreenClosing(_ screen: BrowserScreen) {
        let staged = self.stagedScreens.contains { $0 === screen }
        if staged {
            self.unstage(screen, from: self.session.stage)
        }
        if self.watchedScreen === screen {
            self.watchedScreen = nil
        }
        if staged || self.session.isAgentPage(screen) {
            self.session.agentPageClosed(screen)
        }
    }

    /// The watched agent page went off the navigation other than by ✕ or the person's minimize (a notification's
    /// navigation, an account switch): it goes back on the stage rather than hang detached and throttled.
    func agentScreenDisappearing(_ screen: BrowserScreen) {
        guard self.watchedScreen === screen else {
            return
        }
        Queue.mainQueue().after(0.7) { [weak self, weak screen] in
            MainActor.assumeIsolated {
                guard let self, let screen, self.watchedScreen === screen, screen.navigationController == nil, !screen.isMinimized else {
                    return
                }
                self.session.note("offscreen: the watched page left the navigation; back on the stage")
                self.watchedScreen = nil
                self.stage(screen, on: self.session.stage)
                self.session.agentPageWentOffscreen(screen)
            }
        }
    }
}

extension RelayAgentBrowserCoordinator: AgentOffscreenScreens {
    public func makeOffscreenBrowser(url: URL, stage: AgentOffscreenStage) -> AgentPageHost? {
        guard let context = self.context else {
            return nil
        }
        let screen = BrowserScreen(context: context, subject: .webPage(url: url.absoluteString))
        screen.relayIsAgentPage = true
        self.stage(screen, on: stage)
        return screen
    }

    public func watch(_ page: AgentPageHost, stage: AgentOffscreenStage) -> Bool {
        guard let screen = page as? BrowserScreen, let navigationController = self.rootController, self.stagedScreens.contains(where: { $0 === screen }) else {
            return false
        }
        self.unstage(screen, from: stage)
        screen.relayHeadless = false
        self.watchedScreen = screen
        navigationController.pushViewController(screen)
        return true
    }

    public func unwatch(_ page: AgentPageHost, stage: AgentOffscreenStage) {
        guard let screen = page as? BrowserScreen, self.watchedScreen === screen, let navigationController = self.rootController else {
            return
        }
        self.watchedScreen = nil
        // In transit (kept here) while the navigation lets go of it (its removal animates, then takes the node away):
        // alive for the session, so a command meanwhile waits for it instead of losing the page.
        if !self.transitScreens.contains(where: { $0 === screen }) {
            self.transitScreens.append(screen)
        }
        screen.relayHeadless = true
        navigationController.filterController(screen, animated: true)
        // On the stage once the navigation has let go of the view (the removal's end), so it is never moved from
        // under the animation; the gap without a window is a fraction of a second.
        func settle(_ tries: Int) {
            Queue.mainQueue().after(0.05) { [weak self, weak screen] in
                MainActor.assumeIsolated {
                    guard let self, let screen, self.transitScreens.contains(where: { $0 === screen }) else {
                        return
                    }
                    if (screen.view.window != nil && screen.view.superview !== stage.view) && tries < 30 {
                        settle(tries + 1)
                        return
                    }
                    self.stage(screen, on: stage)
                }
            }
        }
        settle(0)
    }

    public func isWatched(_ page: AgentPageHost) -> Bool {
        return self.watchedScreen === (page as? BrowserScreen)
    }

    public func isInTransit(_ page: AgentPageHost) -> Bool {
        return self.transitScreens.contains { $0 === (page as? BrowserScreen) }
    }

    public func closeAgentPage(_ page: AgentPageHost, stage: AgentOffscreenStage) {
        guard let screen = page as? BrowserScreen else {
            page.agentPageClose()
            return
        }
        let watched = self.watchedScreen === screen
        if watched {
            self.watchedScreen = nil
        }
        self.unstage(screen, from: stage)
        // The close event a ✕ sends (the browsing context keeps the page's last text; `agentScreenClosing` finds it
        // already off the stage), then the page stops loading and playing; it ends when the screen is released, which
        // the DEBUG state checks (`closedWebViewsAlive`).
        BrowserScreen.relayEventHandler?(screen, .closing)
        let closedWebView = screen.relayAgentWebView
        screen.relayTearDown()
        #if DEBUG
        if let closedWebView {
            RelayAgentBrowserCoordinator.closedWebViews.append(WeakWebView(webView: closedWebView))
        }
        let session = self.session
        Queue.mainQueue().after(1.0) { [weak closedWebView] in
            let webView = closedWebView
            MainActor.assumeIsolated {
                session.note("offscreen: closed page \(webView.map { "still alive (\($0.url?.absoluteString ?? "no url"), in a window: \($0.window != nil))" } ?? "released")")
            }
        }
        #endif
        if watched || screen.navigationController != nil {
            self.rootController?.filterController(screen, animated: true)
        }
    }

    public func setPersonHasPage(_ page: AgentPageHost, _ value: Bool) {
        (page as? BrowserScreen)?.relaySetPersonHasPage(value)
    }

    public func releaseAgentPage(_ page: AgentPageHost) {
        guard let screen = page as? BrowserScreen else {
            return
        }
        if self.watchedScreen === screen {
            self.watchedScreen = nil
        }
        self.stagedScreens.removeAll { $0 === screen }
        self.transitScreens.removeAll { $0 === screen }
        screen.relayReleaseAgentPage()
    }

    public func takeDialogs(_ page: AgentPageHost) -> [String] {
        return (page as? BrowserScreen)?.relayTakeDialogs() ?? []
    }

    public var personBrowserOnScreenURL: URL? {
        // The top screen of the stack, when it is the person's own browser (a minimized one, or one under a chat,
        // does not count).
        guard let screen = self.rootController?.viewControllers.last as? BrowserScreen, !self.session.isAgentPage(screen), screen !== self.watchedScreen,
              let page = screen.relayPage, page.kind == "web", page.url != "about:blank" else {
            return nil
        }
        return URL(string: page.url)
    }

    public var personBrowserURL: URL? {
        guard let page = self.personBrowser()?.relayPage, page.kind == "web", page.url != "about:blank" else {
            return nil
        }
        return URL(string: page.url)
    }
}

extension RelayAgentBrowserCoordinator {
    /// The person opened an agent notification (Relay's `userNotificationCenter(_:didReceive:)`): an attention
    /// notification watches its task when its account is the one on screen; otherwise, or when the task is gone, the
    /// task list opens. False when it is not an agent notification.
    public static func handleNotificationResponse(userInfo: [AnyHashable: Any]) -> Bool {
        guard userInfo["relayAgent"] is String else {
            return false
        }
        let account = userInfo["relayAgentAccount"] as? String
        let task = userInfo["relayAgentTask"] as? String
        // The app is coming to the foreground: act once it has (the navigation must be able to push).
        Queue.mainQueue().after(0.4) {
            MainActor.assumeIsolated {
                let active = RelayAgentBrowserCoordinator.coordinators.values.filter { !$0.session.isSuspended }
                guard let coordinator = active.first(where: { account == nil || $0.session.account.rawValue == account }) ?? active.first else {
                    return
                }
                if let task, coordinator.session.account.rawValue == account || account == nil {
                    coordinator.session.openFromNotification(task: task)
                } else {
                    coordinator.session.showList()
                }
            }
        }
        return true
    }
}

extension RelayAgentBrowserCoordinator: AgentPresenceHosting {
    public func showPresence(_ overlay: AgentPresenceOverlay) {
        if let controller = self.presenceController, controller.overlay === overlay, controller.isPresented {
            return
        }
        guard let window = self.mainWindow else {
            return
        }
        let controller = RelayAgentPresenceController(overlay: overlay)
        self.presenceController = controller
        window.present(controller, on: .root)
    }

    public func hidePresence(_ overlay: AgentPresenceOverlay) {
        guard let controller = self.presenceController, controller.overlay === overlay else {
            return
        }
        self.presenceController = nil
        controller.dismiss()
    }

    public func notifyPerson(id: String, title: String, body: String) {
        self.notifyPerson(id: id, title: title, body: body, userInfo: [:])
    }

    /// The notification carries the account and the task (`relayAgentAccount`, `relayAgentTask`): its tap watches that
    /// task (`handleNotificationResponse`, from Relay's notification delegate).
    public func notifyPerson(id: String, title: String, body: String, userInfo: [String: String]) {
        // While the Live Activity is live, it says this (a request lights the screen with its alert): one alert, not
        // two (docs/relay-live-activity.md, review 8). Without it (off for Relay, the request failed) the notification
        // goes as before.
        if RelayLiveActivityController.shared.replacesNotification(id: id) {
            self.postedNotifications.append("\(id): replaced by the live activity")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = "relay-agent"
        var info: [String: String] = userInfo
        info["relayAgent"] = id
        content.userInfo = info
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        let session = self.session
        UNUserNotificationCenter.current().add(request) { error in
            Task { @MainActor in
                session.note("notification \(id): \(error.map { "failed: \($0.localizedDescription)" } ?? "posted")")
            }
        }
        self.postedNotifications.append("\(id): \(title) — \(body)\(userInfo["relayAgentTask"].map { " [task \($0)]" } ?? "")")
    }

    public func withdrawNotification(id: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    }

    public func botAvatar(botUserId: String) async -> UIImage? {
        // The request card shows the bot's initial (Relay's bots have no avatar the session can read cheaply).
        return nil
    }

    public var chipPlace: (leading: Bool, heightShare: CGFloat)? {
        get {
            guard let raw = UserDefaults.standard.array(forKey: "relayAgentBrowser.chipPlace") as? [Double], raw.count == 2 else {
                return nil
            }
            return (raw[0] > 0.5, CGFloat(raw[1]))
        }
        set {
            if let newValue {
                UserDefaults.standard.set([newValue.leading ? 1.0 : 0.0, Double(newValue.heightShare)], forKey: "relayAgentBrowser.chipPlace")
            }
        }
    }
}

/// The chip and the cards over Relay's screens: a Telegram overlay on the window's root (as the undo toasts are) whose
/// own area takes no touches, so chats, tabs and the composer work under it; the status bar is left alone.
final class RelayAgentPresenceController: ViewController {
    let overlay: AgentPresenceOverlay
    private(set) var isPresented = false

    private final class PassthroughNode: ASDisplayNode {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit === self.view ? nil : hit
        }
    }

    init(overlay: AgentPresenceOverlay) {
        self.overlay = overlay
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    override func loadDisplayNode() {
        self.displayNode = PassthroughNode()
        self.displayNode.backgroundColor = .clear
        self.displayNodeDidLoad()
        self.overlay.removeFromSuperview()
        self.displayNode.view.addSubview(self.overlay)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.isPresented = true
    }

    override func dismiss(completion: (() -> Void)? = nil) {
        self.isPresented = false
        super.dismiss(completion: completion)
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.isPresented = true
        self.overlay.frame = CGRect(origin: .zero, size: layout.size)
        // The bottom the chip keeps clear of: the keyboard, else the tab bar or a chat's composer (about 56 pt over
        // the safe area).
        let bottom = max(layout.inputHeight ?? 0.0, layout.safeInsets.bottom + 56.0)
        self.overlay.updateGeometry(safeInsets: layout.safeInsets, bottomTaken: bottom)
        self.overlay.islandGeometry = RelayAgentPresenceController.islandGeometry(layout)
    }

    /// The island's place (docs/relay-browser-v2.md, 3.2): the status height the navigation bars lay out below (iPhone
    /// Duo's compact 16 beside its status island), the top corner blocks (docs/iphone-duo-layout.md), the Dynamic
    /// Island on a portrait phone that has one.
    static func islandGeometry(_ layout: ContainerViewLayout) -> RelayIslandLayout.Geometry {
        let statusHeight = layout.navigationBarStatusBarHeight ?? layout.statusBarHeight ?? layout.safeInsets.top
        let portrait = layout.size.width < layout.size.height
        // An overlay's layout may carry a reduced safe top; the status bar's height says whether the top is the island's.
        let hasIsland = layout.deviceMetrics.hasDynamicIsland && portrait && layout.reservedCorners == .none && max(layout.safeInsets.top, layout.statusBarHeight ?? 0.0) >= 51.0
        return RelayIslandLayout.Geometry(
            width: layout.size.width,
            statusHeight: statusHeight,
            safeLeft: layout.safeInsets.left,
            safeRight: layout.safeInsets.right,
            topLeftBlock: layout.reservedCorners.topLeft?.width ?? 0.0,
            topRightBlock: layout.reservedCorners.topRight?.width ?? 0.0,
            hasDynamicIsland: hasIsland
        )
    }
}

#if DEBUG
/// Closed agent pages' web views, to see in the DEBUG state whether any outlives its close.
struct WeakWebView {
    weak var webView: WKWebView?
}

extension RelayAgentBrowserCoordinator {
    static var closedWebViews: [WeakWebView] = []

    static var closedWebViewsAlive: [String] {
        self.closedWebViews.removeAll { $0.webView == nil }
        return self.closedWebViews.compactMap { $0.webView }.map { "\($0.url?.absoluteString ?? "nil") loading \($0.isLoading) window \($0.window != nil) superview \($0.superview.map { "\(type(of: $0))" } ?? "nil")" }
    }
}
#endif
