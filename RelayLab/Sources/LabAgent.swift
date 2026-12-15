import UIKit
import WebKit
import RelayAgentBrowser
import RelayAppsCore
import RelayAgentSession

/// The plugin's events in the Lab: the server session's WebSocket posts them here, the agent session subscribes.
@MainActor
final class LabPluginEventHub {
    private var handlers: [Int: @MainActor (AgentPluginEvent) -> Void] = [:]
    private var next = 0

    func post(_ event: AgentPluginEvent) {
        for handler in self.handlers.values {
            handler(event)
        }
    }

    func add(_ handler: @escaping @MainActor (AgentPluginEvent) -> Void) -> Int {
        self.next += 1
        self.handlers[self.next] = handler
        return self.next
    }

    func remove(_ token: Int) {
        self.handlers[token] = nil
    }
}

/// The Lab's plugin session: requests through the mode's transport (MattermostKit, or the mock folder), events from
/// the hub (none in mock mode).
final class LabPluginSession: AgentPluginSession, @unchecked Sendable {
    private let transport: RelayPluginTransport
    private let hub: LabPluginEventHub

    init(transport: RelayPluginTransport, hub: LabPluginEventHub) {
        self.transport = transport
        self.hub = hub
    }

    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        return await self.transport.request(method: method, path: path, body: body, timeout: timeout)
    }

    @MainActor
    func subscribe(_ handler: @escaping @MainActor (AgentPluginEvent) -> Void) -> AgentPluginSubscription {
        let hub = self.hub
        let token = hub.add(handler)
        return AgentPluginSubscription { [weak hub] in
            MainActor.assumeIsolated {
                hub?.remove(token)
            }
        }
    }
}

/// The Lab's host of the shared agent session (RelayAgentSession's `AgentBrowserSession`, the one Relay runs): the Lab
/// browser and the app screens as its pages, its sheets in a window of their own over the Lab, Always Allow in the
/// Lab's defaults. Screens are presented over whatever is on top (the Lab has no navigation stack of pages).
@MainActor
final class LabAgentHost: AgentSessionScreens, AgentSessionPresenting, AgentPermissionsStore {
    let session: AgentBrowserSession
    let hub: LabPluginEventHub
    private let windowProvider: () -> UIWindow?
    private var sheetWindow: UIWindow?
    private let permissionsKey: String
    /// The app screens this host presented (the agent's `app_open`) or was given (the Apps tab).
    private var appControllers: [WeakController] = []
    /// The agent's pages this host keeps while they are on the stage (watched ones are kept by their presentation).
    fileprivate var stagedBrowsers: [LabBrowserViewController] = []
    /// The agent's pages, staged or watched.
    fileprivate var agentBrowsers: [WeakBrowser] = []
    /// The agent's page the person watches (explicit: set when it is presented, cleared when it goes back or closes).
    fileprivate weak var watchedBrowser: LabBrowserViewController?
    /// Watched pages on their way back to the stage (the dismissal animates): kept, and alive for the session.
    fileprivate var transitBrowsers: [LabBrowserViewController] = []
    fileprivate var presenceWindow: LabPassthroughWindow?
    /// Notifications the Lab would post (it has no UserNotifications in its allowlist): the DEBUG list.
    fileprivate(set) var notifications: [String] = []

    fileprivate struct WeakBrowser {
        weak var browser: LabBrowserViewController?
    }

    private struct WeakController {
        weak var controller: LabAppViewController?
    }

    /// `window`: the Lab's window (asked each time: mock mode starts before the window is up).
    init(manager: RelayAppsManager, transport: RelayPluginTransport, window: @escaping () -> UIWindow?) {
        let hub = LabPluginEventHub()
        self.hub = hub
        self.windowProvider = window
        self.permissionsKey = "relayLab.agentPermissions.\(manager.account.rawValue)"
        self.session = AgentBrowserSession(account: manager.account, apps: manager, plugin: LabPluginSession(transport: transport, hub: hub))
        self.session.start(screens: self, presentation: self, permissions: self, offscreen: self, presence: self)
    }

    private var window: UIWindow? {
        return self.windowProvider()
    }

    func stop() {
        self.session.stopEvents()
        self.presenceWindow?.isHidden = true
        self.presenceWindow = nil
        self.sheetWindow?.isHidden = true
        self.sheetWindow = nil
    }

    // MARK: Presenting screens

    /// The controller everything new is presented from: the window's root, then whatever it presents on top.
    private func topController() -> UIViewController? {
        var controller = self.window?.rootViewController
        // Not from an alert (the Info sheet, a confirmation): screens go under it, on what it covers.
        while let presented = controller?.presentedViewController, !presented.isBeingDismissed, !(presented is UIAlertController) {
            controller = presented
        }
        return controller
    }

    /// The presented screens, bottom first.
    private func presentedStack() -> [UIViewController] {
        var stack: [UIViewController] = []
        var controller = self.window?.rootViewController?.presentedViewController
        while let current = controller, !current.isBeingDismissed {
            stack.append(current)
            controller = current.presentedViewController
        }
        return stack
    }

    /// The Browser tile and the agent: a Lab browser over whatever is on top.
    @discardableResult
    func presentBrowser(url: URL?, focusAddress: Bool) -> LabBrowserViewController? {
        guard let top = self.topController() else {
            return nil
        }
        let browser = LabBrowserViewController(url: url, focusAddress: focusAddress)
        top.present(browser, animated: true)
        return browser
    }

    /// An app screen the Apps tab made (a tap on a tile, with its morph) or the agent opens.
    func presentApp(_ appView: RelayAppView, animated: Bool) {
        guard let top = self.topController() else {
            return
        }
        let controller = LabAppViewController(appView: appView)
        // Over the tab, which stays in the window under it: the morph flies over the live tab.
        controller.modalPresentationStyle = .overFullScreen
        self.appControllers.removeAll { $0.controller == nil }
        self.appControllers.append(WeakController(controller: controller))
        top.present(controller, animated: animated)
    }

    // MARK: AgentSessionScreens

    func topPage() -> AgentPageHost? {
        for controller in self.presentedStack().reversed() {
            if let browser = controller as? LabBrowserViewController {
                return browser
            }
            if let app = controller as? LabAppViewController {
                return app.appView
            }
        }
        return nil
    }

    func openBrowser(url: URL) -> AgentPageHost? {
        return self.presentBrowser(url: url, focusAddress: false)
    }

    func isMinimized(_ page: AgentPageHost) -> Bool {
        // The Lab has no minimize pill (Relay's browser only).
        return false
    }

    func maximize(_ page: AgentPageHost) {
    }

    func pendingHTTPAuth(on page: AgentPageHost) -> String? {
        // The Lab's browser shows no HTTP sign-in dialog (Relay's browser only).
        return nil
    }

    func isShown(_ page: AgentPageHost) -> Bool {
        return self.presentedStack().contains { controller in
            controller === page || (controller as? LabAppViewController)?.appView === page
        }
    }

    func loadedContainerView(of page: AgentPageHost) -> UIView? {
        guard let controller = page as? UIViewController, controller.isViewLoaded else {
            return nil
        }
        return controller.view
    }

    func closeShownPage(_ page: AgentPageHost) {
        (page as? LabBrowserViewController)?.close()
    }

    func openApp(_ appId: String) -> AgentAppScreen? {
        if let shown = self.appScreens(appId).first(where: { self.isShown($0) }) {
            return shown
        }
        let appView = RelayAppView(manager: self.session.apps, appId: appId, theme: self.appsTheme ?? RelayAppsTheme.system(dark: false))
        self.presentApp(appView, animated: true)
        return appView
    }

    func appScreens(_ appId: String) -> [AgentAppScreen] {
        return self.session.apps.openScreens(appId: appId).compactMap { $0 as? RelayAppView }
    }

    var windowContainerView: UIView? {
        return self.window
    }

    func websiteDataStore(for url: URL) -> WKWebsiteDataStore {
        // The Lab browser's store: relay.fetch / relay.browse see the person's sign-ins there.
        return WKWebsiteDataStore.default()
    }

    var applicationNameForUserAgent: String {
        return LabBrowserViewController.applicationNameForUserAgent
    }

    /// `page_text`: the Lab keeps no browsing context (Relay's browser does); it reads the Lab browser on top, live.
    func pageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard let browser = self.topPage() as? LabBrowserViewController, let webView = browser.webView, let url = webView.url?.absoluteString, url != "about:blank" else {
            return .failure("unknown_page", "the Relay Lab keeps no browsing history; no Lab browser is open")
        }
        if let wanted = command.string("url"), !wanted.isEmpty, URL(string: wanted)?.host != webView.url?.host {
            return .failure("unknown_page", "the Relay Lab keeps no browsing history; its browser shows \(url)")
        }
        let page = AgentPage(webView: webView)
        let full = await page.observe(full: true)
        var result = AgentBrowserResult(ok: true, outcome: "the text of the page the Lab's browser shows now (open)")
        result.url = url
        result.title = webView.title ?? full.title
        result.extra = ["source": "live", "state": "open", "text": String(full.text.prefix(8000))]
        return result
    }

    // MARK: AgentSessionPresenting

    var sheetTheme: AgentSheetTheme? {
        return self.window == nil ? nil : AgentSheetTheme.system
    }

    var appsTheme: RelayAppsTheme? {
        guard let window = self.window else {
            return nil
        }
        return RelayAppsTheme.system(dark: window.traitCollection.userInterfaceStyle == .dark)
    }

    /// A window of its own over the Lab (as Telegram presents on the window's root), so a screen the agent presents
    /// meanwhile is never presented from the sheet, nor dismissed with it.
    func presentSheet(_ sheet: AgentSheetView) {
        guard let scene = self.window?.windowScene else {
            sheet.dismissUnanswered()
            return
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        let controller = LabSheetController(sheet: sheet)
        window.rootViewController = controller
        sheet.onFinished = { [weak self, weak window] in
            window?.isHidden = true
            if let self, self.sheetWindow === window {
                self.sheetWindow = nil
            }
            self?.window?.makeKey()
        }
        self.sheetWindow?.isHidden = true
        self.sheetWindow = window
        window.makeKeyAndVisible()
    }

    /// The permission question: the Lab has no Telegram, so UIKit's alert (Relay: Telegram's, docs/relay-consent-alert.md),
    /// in a window of its own as the sheets.
    func presentConsentAlert(_ alert: AgentConsentAlert) -> Bool {
        guard let scene = self.window?.windowScene else {
            return false
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        let host = UIViewController()
        window.rootViewController = host
        let controller = UIAlertController(title: alert.title, message: alert.text.replacingOccurrences(of: "**", with: ""), preferredStyle: .alert)
        let finish: (RelayAgentConsentAnswer) -> Void = { [weak self, weak window, weak alert] answer in
            window?.isHidden = true
            if let self, self.sheetWindow === window {
                self.sheetWindow = nil
            }
            self?.window?.makeKey()
            alert?.answer(answer)
        }
        controller.addAction(UIAlertAction(title: alert.allowTitle, style: .default, handler: { _ in finish(.allow) }))
        controller.addAction(UIAlertAction(title: alert.alwaysAllowTitle, style: .default, handler: { _ in finish(.always) }))
        controller.addAction(UIAlertAction(title: alert.cancelTitle, style: .cancel, handler: { _ in finish(.deny) }))
        controller.preferredAction = controller.actions.first
        alert.onTextChanged = { [weak controller] text in
            controller?.message = text.replacingOccurrences(of: "**", with: "")
        }
        alert.onClose = { [weak self, weak window] in
            window?.isHidden = true
            if let self, self.sheetWindow === window {
                self.sheetWindow = nil
            }
            self?.window?.makeKey()
        }
        self.sheetWindow?.isHidden = true
        self.sheetWindow = window
        window.makeKeyAndVisible()
        host.present(controller, animated: true)
        return true
    }

    // MARK: AgentPermissionsStore

    func loadPermissions(_ completion: @escaping @MainActor (RelayAgentBrowserPermissions) -> Void) {
        let value = UserDefaults.standard.data(forKey: self.permissionsKey).flatMap { try? JSONDecoder().decode(RelayAgentBrowserPermissions.self, from: $0) }
        completion(value ?? RelayAgentBrowserPermissions())
    }

    func savePermissions(_ value: RelayAgentBrowserPermissions) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: self.permissionsKey)
    }
}

/// The sheet's window root: the card fills it; the geometry is the window's safe area and the keyboard.
final class LabSheetController: UIViewController {
    private let sheet: AgentSheetView

    init(sheet: AgentSheetView) {
        self.sheet = sheet
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .clear
        self.sheet.load()
        self.view.addSubview(self.sheet)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = self.view.bounds
        let safe = self.view.safeAreaInsets
        self.sheet.frame = bounds
        self.sheet.layout(size: bounds.size, sideInset: 8.0 + max(safe.left, safe.right), bottomInset: safe.bottom + 8.0, topLimit: safe.top + 12.0)
    }
}

// MARK: Offscreen (docs/relay-agent-offscreen.md)

/// The agent's pages on the stage, watched in the Lab's browser; the chip and the cards in a window of their own over
/// the Lab that lets every other touch through.
extension LabAgentHost: AgentOffscreenScreens, AgentPresenceHosting {
    fileprivate func isAgentBrowser(_ browser: LabBrowserViewController) -> Bool {
        self.agentBrowsers.removeAll { $0.browser == nil }
        return self.agentBrowsers.contains { $0.browser === browser }
    }

    func makeOffscreenBrowser(url: URL, stage: AgentOffscreenStage) -> AgentPageHost? {
        let browser = LabBrowserViewController(url: url)
        browser.staged = true
        // The view loads (its web view starts loading) and goes on the stage in this same turn: no callback of the
        // page ever finds it outside a window.
        stage.add(browser.view)
        browser.view.layoutIfNeeded()
        browser.onClose = { [weak self, weak browser] in
            guard let self, let browser else { return }
            self.forget(browser, stage: stage)
        }
        browser.onMinimize = { [weak self] in
            self?.session.unwatchAgentPage()
        }
        self.stagedBrowsers.append(browser)
        self.agentBrowsers.append(WeakBrowser(browser: browser))
        return browser
    }

    private func forget(_ browser: LabBrowserViewController, stage: AgentOffscreenStage) {
        if self.watchedBrowser === browser {
            self.watchedBrowser = nil
        }
        stage.remove(browser.view)
        self.stagedBrowsers.removeAll { $0 === browser }
        self.transitBrowsers.removeAll { $0 === browser }
        self.agentBrowsers.removeAll { $0.browser == nil || $0.browser === browser }
    }

    func watch(_ page: AgentPageHost, stage: AgentOffscreenStage) -> Bool {
        guard let browser = page as? LabBrowserViewController, self.isAgentBrowser(browser), browser.presentingViewController == nil, let top = self.topController() else {
            return false
        }
        stage.remove(browser.view)
        browser.modalPresentationStyle = .fullScreen
        browser.staged = false
        self.watchedBrowser = browser
        top.present(browser, animated: true)
        // The presentation keeps it now; the stage list keeps only what is on the stage.
        self.stagedBrowsers.removeAll { $0 === browser }
        return true
    }

    func unwatch(_ page: AgentPageHost, stage: AgentOffscreenStage) {
        guard let browser = page as? LabBrowserViewController, let presenting = browser.presentingViewController, !browser.isBeingDismissed else {
            return
        }
        // In transit (kept here) while it moves: the presentation lets go of it at the end of the dismissal.
        self.transitBrowsers.append(browser)
        browser.staged = true
        if self.watchedBrowser === browser {
            self.watchedBrowser = nil
        }
        presenting.dismiss(animated: true) { [weak self] in
            guard let self, self.transitBrowsers.contains(where: { $0 === browser }) else {
                return
            }
            self.transitBrowsers.removeAll { $0 === browser }
            self.stagedBrowsers.append(browser)
            stage.add(browser.view)
            browser.view.layoutIfNeeded()
        }
    }

    func isInTransit(_ page: AgentPageHost) -> Bool {
        return self.transitBrowsers.contains { $0 === (page as? LabBrowserViewController) }
    }

    func releaseAgentPage(_ page: AgentPageHost) {
        guard let browser = page as? LabBrowserViewController else {
            return
        }
        if self.watchedBrowser === browser {
            self.watchedBrowser = nil
        }
        browser.staged = false
        browser.onMinimize = nil
        self.stagedBrowsers.removeAll { $0 === browser }
        self.transitBrowsers.removeAll { $0 === browser }
        self.agentBrowsers.removeAll { $0.browser == nil || $0.browser === browser }
    }

    func isWatched(_ page: AgentPageHost) -> Bool {
        guard let browser = page as? LabBrowserViewController else {
            return false
        }
        return self.watchedBrowser === browser
    }

    func closeAgentPage(_ page: AgentPageHost, stage: AgentOffscreenStage) {
        guard let browser = page as? LabBrowserViewController else {
            return
        }
        if browser.presentingViewController != nil {
            browser.close()
        }
        browser.tearDown()
        self.forget(browser, stage: stage)
    }

    var personBrowserURL: URL? {
        for controller in self.presentedStack().reversed() {
            if let browser = controller as? LabBrowserViewController, !self.isAgentBrowser(browser) {
                return browser.webView?.url
            }
        }
        return nil
    }

    // MARK: AgentPresenceHosting

    func showPresence(_ overlay: AgentPresenceOverlay) {
        guard let scene = self.window?.windowScene else {
            return
        }
        let window: LabPassthroughWindow
        if let current = self.presenceWindow {
            window = current
        } else {
            window = LabPassthroughWindow(windowScene: scene)
            // Over the Lab's screens, under its sheet window (alert level) and the keyboard.
            window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1.0)
            let root = LabPresenceController()
            window.rootViewController = root
            self.presenceWindow = window
        }
        if let root = window.rootViewController as? LabPresenceController, overlay.superview !== root.view {
            root.overlay = overlay
            root.view.addSubview(overlay)
            root.view.setNeedsLayout()
        }
        if window.isHidden {
            window.isHidden = false
        }
    }

    func hidePresence(_ overlay: AgentPresenceOverlay) {
        self.presenceWindow?.isHidden = true
    }

    func notifyPerson(id: String, title: String, body: String) {
        // The Lab has no notifications (UserNotifications is outside its import allowlist): Relay posts them.
        self.notifications.append("\(id): \(title) — \(body)")
        self.session.note("notification (Lab: not posted): \(title) — \(body)")
    }

    func withdrawNotification(id: String) {
        self.session.note("notification withdrawn: \(id)")
    }

    func botAvatar(botUserId: String) async -> UIImage? {
        return nil
    }

    var chipPlace: (leading: Bool, heightShare: CGFloat)? {
        get {
            guard let raw = UserDefaults.standard.array(forKey: "relayLab.chipPlace") as? [Double], raw.count == 2 else {
                return nil
            }
            return (raw[0] > 0.5, CGFloat(raw[1]))
        }
        set {
            if let newValue {
                UserDefaults.standard.set([newValue.leading ? 1.0 : 0.0, Double(newValue.heightShare)], forKey: "relayLab.chipPlace")
            }
        }
    }
}

/// A window whose own background takes no touches: only its subviews' (the chip, the cards) do.
final class LabPassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit === self || hit === self.rootViewController?.view {
            return nil
        }
        return hit
    }
}

/// The presence window's root: the overlay fills it, with the safe area and the keyboard as its geometry.
final class LabPresenceController: UIViewController {
    var overlay: AgentPresenceOverlay?
    private var keyboardHeight: CGFloat = 0.0

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .clear
        NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            self.keyboardHeight = max(0.0, self.view.bounds.height - frame.minY)
            self.view.setNeedsLayout()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let overlay = self.overlay else { return }
        overlay.frame = self.view.bounds
        overlay.updateGeometry(safeInsets: self.view.safeAreaInsets, bottomTaken: max(self.keyboardHeight, self.view.safeAreaInsets.bottom + 49.0))
    }
}
