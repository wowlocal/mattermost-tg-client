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
        self.session.start(screens: self, presentation: self, permissions: self)
    }

    private var window: UIWindow? {
        return self.windowProvider()
    }

    func stop() {
        self.session.stopEvents()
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
