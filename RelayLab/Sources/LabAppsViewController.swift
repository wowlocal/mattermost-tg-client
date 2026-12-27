import UIKit
import WebKit
import RelayAppsCore
import RelayAgentSession

/// The Lab's Apps tab: RelayAppsCore's grid (the same view Relay shows), hosted with UIKit. The title's switch picks
/// mock mode (apps from RelayLab/MockApps) or the server (the Lab's own user through MattermostKit).
final class LabAppsViewController: UIViewController, RelayAppsGridHost {
    private var mode: LabMode
    private var gridView: RelayAppsGridView?
    private var manager: RelayAppsManager?
    private var watcher: LabMockWatcher?
    private var session: LabMattermostSession?
    /// The agent session's host: the Lab browser, app screens and sheets the bots' commands drive.
    private var agent: LabAgentHost?
    private let modeControl = UISegmentedControl(items: LabMode.allCases.map(\.title))
    private let messageLabel = UILabel()
    private let statusLabel = UILabel()
    private var observer: Int?

    init() {
        self.mode = LabConfig.mode
        super.init(nibName: nil, bundle: nil)
        self.title = "Relay Lab"
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .systemBackground
        self.modeControl.selectedSegmentIndex = LabMode.allCases.firstIndex(of: self.mode) ?? 0
        self.modeControl.addTarget(self, action: #selector(self.modeChanged), for: .valueChanged)
        self.modeControl.accessibilityIdentifier = "lab-mode"
        self.navigationItem.titleView = self.modeControl
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "info.circle"), style: .plain, target: self, action: #selector(self.showInfo))
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), style: .plain, target: self, action: #selector(self.pullNow))
        self.messageLabel.numberOfLines = 0
        self.messageLabel.textAlignment = .center
        self.messageLabel.textColor = .secondaryLabel
        self.messageLabel.font = .systemFont(ofSize: 15.0)
        self.view.addSubview(self.messageLabel)
        self.statusLabel.font = .monospacedSystemFont(ofSize: 10.0, weight: .regular)
        self.statusLabel.textColor = .secondaryLabel
        self.statusLabel.textAlignment = .center
        self.statusLabel.accessibilityIdentifier = "lab-status"
        self.view.addSubview(self.statusLabel)
        self.start()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.gridView?.willAppear()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.gridView?.didDisappear()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        self.gridView?.setTheme(self.theme)
    }

    private var theme: RelayAppsTheme {
        return RelayAppsTheme.system(dark: self.traitCollection.userInterfaceStyle == .dark)
    }

    // MARK: Modes

    @objc private func modeChanged() {
        let mode = LabMode.allCases[self.modeControl.selectedSegmentIndex]
        guard mode != self.mode else { return }
        self.mode = mode
        LabConfig.mode = mode
        self.start()
    }

    private func stop() {
        self.watcher?.stop()
        self.watcher = nil
        self.agent?.stop()
        self.agent = nil
        self.session?.disconnect()
        self.session = nil
        if let observer = self.observer {
            self.manager?.removeObserver(observer)
        }
        self.observer = nil
        self.gridView?.didDisappear()
        self.gridView?.removeFromSuperview()
        self.gridView = nil
        self.manager = nil
    }

    private func start() {
        self.stop()
        self.show(message: nil)
        switch self.mode {
        case .mock:
            let folder = LabConfig.mockFolder()
            let transport = LabMockTransport(folder: folder.url)
            let manager = RelayAppsManager.manager(account: RelayAppsAccountKey("lab-mock"), transport: transport)
            if folder.live {
                self.watcher = LabMockWatcher(transport: transport, manager: manager)
            }
            self.install(manager: manager, transport: transport, detail: "mock · \(folder.live ? "live " : "")\(folder.url.lastPathComponent)")
        case .server:
            let url: URL
            switch LabConfig.serverURL() {
            case let .success(value):
                url = value
            case let .failure(error):
                self.show(message: error.description)
                return
            }
            if let status = LabConfig.tokenStoreStatus {
                self.show(message: "The token passed at launch could not be kept in the keychain (OSStatus \(status)).")
                return
            }
            guard let token = LabConfig.token else {
                self.show(message: "No token for \(url.absoluteString).\n\nLaunch the Lab with SIMCTL_CHILD_RELAYLAB_TOKEN=<the Lab user's personal access token> (tools/relay-lab-run.sh --server does it).")
                return
            }
            let session = LabMattermostSession(serverURL: url, token: token)
            self.session = session
            self.show(message: "Signing in to \(url.host ?? "")…")
            Task { @MainActor [weak self] in
                do {
                    let me = try await session.signIn()
                    guard let self, self.session === session else { return }
                    // The Lab's own storage per server and user (the folder relay-apps/<key>/ in the Lab's container).
                    let key = RelayAppsAccountKey("lab-\(url.host ?? "server")-\(me.id)")
                    let manager = RelayAppsManager.manager(account: key, transport: session.transport)
                    session.onChange = { [weak self] in
                        self?.updateStatus()
                    }
                    self.show(message: nil)
                    let agentNote = session.acceptsCommands ? " · agent" : ""
                    self.install(manager: manager, transport: session.transport, detail: "@\(me.username) · \(url.host ?? "")\(agentNote)")
                    if let agent = self.agent {
                        session.connect(hub: agent.hub)
                    }
                } catch {
                    guard let self, self.session === session else { return }
                    self.show(message: "Could not sign in to \(url.absoluteString): \(error)")
                }
            }
        }
    }

    private var detail = ""

    private func install(manager: RelayAppsManager, transport: RelayPluginTransport, detail: String) {
        self.manager = manager
        self.detail = detail
        // The shared agent session (RelayAgentSession, as in Relay): the bots' browser commands (server mode, the
        // Lab's agent user only), app_open / app_report, and the native helpers' environment: relay.fetch and
        // relay.browse use the Lab browser's website data, and a page that needs the person opens in the Lab browser.
        // The scene's window, not this screen's view.window: a full-screen presentation (the Lab browser) takes this
        // screen's view out of the window while it is up, and the agent still needs the window then (its sheets).
        self.agent = LabAgentHost(manager: manager, transport: transport, window: { [weak self] in
            return (self?.view.window?.windowScene?.delegate as? LabSceneDelegate)?.window ?? LabSceneDelegate.current?.window
        })
        let gridView = RelayAppsGridView(manager: manager, theme: self.theme)
        gridView.host = self
        self.view.insertSubview(gridView, at: 0)
        self.gridView = gridView
        self.observer = manager.addObserver { [weak self] in
            self?.updateStatus()
        }
        self.view.setNeedsLayout()
        self.view.layoutIfNeeded()
        if self.view.window != nil {
            gridView.willAppear()
        } else {
            manager.pull(reason: "launch")
        }
        self.updateStatus()
    }

    private func show(message: String?) {
        self.messageLabel.text = message
        self.messageLabel.isHidden = message == nil
        self.view.setNeedsLayout()
    }

    private func updateStatus() {
        guard let manager = self.manager else {
            self.statusLabel.text = nil
            return
        }
        var parts = [self.detail, "\(manager.apps.count) apps"]
        if let lastSync = manager.lastSync {
            parts.append("synced \(relayAppAge(sinceMs: Int64(lastSync.timeIntervalSince1970 * 1000.0)))")
        }
        if manager.lastSyncFailed {
            parts.append("offline")
        }
        if let session = self.session {
            parts.append("ws \(session.state)")
        }
        self.statusLabel.text = parts.joined(separator: " · ")
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = self.view.bounds
        let safe = self.view.safeAreaInsets
        self.statusLabel.frame = CGRect(x: 8.0, y: bounds.height - safe.bottom - 16.0, width: bounds.width - 16.0, height: 14.0)
        let side: CGFloat = 32.0
        let size = self.messageLabel.sizeThatFits(CGSize(width: bounds.width - side * 2.0, height: .greatestFiniteMagnitude))
        self.messageLabel.frame = CGRect(x: side, y: floor((bounds.height - size.height) / 2.0), width: bounds.width - side * 2.0, height: size.height)
        guard let gridView = self.gridView else { return }
        gridView.frame = bounds
        // The grid scrolls under the (translucent) navigation bar; the status line sits above the home indicator.
        let cornerRadius = LabScreen.cornerRadius(self.view)
        let layout = RelayAppsHostLayout(size: bounds.size, safeInsets: safe, top: safe.top, bottom: safe.bottom + 14.0, topCornerRadius: cornerRadius, bottomCornerRadius: cornerRadius)
        gridView.update(layout: layout, setFrame: { $0.frame = $1 })
    }

    @objc private func pullNow() {
        self.manager?.pull(reason: "lab")
    }

    @objc private func showInfo() {
        var lines = ["Mode: \(self.mode.title)", "Device id: \(LabConfig.deviceId)"]
        if let manager = self.manager {
            lines.append("Account key: \(manager.account.rawValue)")
            lines.append("Apps: \(manager.apps.map(\.id).joined(separator: ", "))")
        }
        if self.mode == .mock {
            let folder = LabConfig.mockFolder()
            lines.append("Folder: \(folder.url.path)\(folder.live ? " (live)" : " (bundle copy)")")
            lines.append("Folder changes sent: \(self.watcher?.changes ?? 0)")
        }
        if let session = self.session {
            lines.append("Server: \(session.serverURL.absoluteString)")
            lines.append("User: @\(session.me?.username ?? "?")\(session.acceptsCommands ? " (runs the agent's commands)" : " (not @\(LabConfig.agentUser): browser commands ignored)")")
            lines.append("WebSocket: \(session.state)")
            lines.append("Plugin events: \(session.events.suffix(6).joined(separator: ", "))")
        }
        if let agent = self.agent {
            let state = agent.session.debugState()
            lines.append("Agent: \(state["running"] as? Bool == true ? "running \(state["runningAction"] ?? "")" : "idle"), queued \(state["queued"] ?? 0), allowed \((state["allowedBots"] as? [String])?.count ?? 0), always \((state["alwaysAllowedBots"] as? [String])?.count ?? 0)")
            lines.append("Agent events: \(((state["events"] as? [String]) ?? []).suffix(4).joined(separator: "; "))")
        }
        let alert = UIAlertController(title: "Relay Lab", message: lines.joined(separator: "\n"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        self.present(alert, animated: true)
    }

    // MARK: RelayAppsGridHost

    func relayAppsOpenBrowser() {
        // An empty page with the address field focused, as Relay's tile opens its browser.
        self.agent?.presentBrowser(url: nil, focusAddress: true)
    }

    func relayAppsPresent(_ appView: RelayAppView, animated: Bool) {
        if let agent = self.agent {
            agent.presentApp(appView, animated: animated)
            return
        }
        let controller = LabAppViewController(appView: appView)
        // Over the tab, which stays in the window under it: the morph flies over the live tab.
        controller.modalPresentationStyle = .overFullScreen
        self.present(controller, animated: animated)
    }

    func relayAppsAskBot(_ app: RelayAppSummary) {
        self.notYet("Ask \(app.botName)", "Relay opens the chat the app was made in. The Lab has no chat view yet.")
    }

    func relayAppsConfirm(title: String, message: String, action: String, perform: @escaping () -> Void) {
        LabAlerts.confirm(on: self, title: title, message: message, action: action, perform: perform)
    }

    func relayAppsOpenLink(_ url: String, open: RelayLinkOpen?) {
        // The Lab has no in-app browser: every web link goes to the system, as before.
        switch RelayLinkOpen.action(for: url, explicit: open) {
        case let .inAppBrowser(target), let .systemBrowser(target), let .universalLink(target), let .system(target, _), let .relay(target):
            if let target = URL(string: target) {
                UIApplication.shared.open(target)
            }
        case .refuse:
            break
        }
    }

    private func notYet(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        self.present(alert, animated: true)
    }
}

enum LabAlerts {
    static func confirm(on controller: UIViewController, title: String, message: String, action: String, perform: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in perform() })
        controller.present(alert, animated: true)
    }
}

enum LabScreen {
    /// The display's corner radius for the morph's full-screen mask. UIKit has no public API for it; the Lab reads the
    /// screen's private `_displayCornerRadius` when it answers (Relay uses its own device table), else 0.
    static func cornerRadius(_ view: UIView) -> CGFloat {
        guard let screen = view.window?.screen else { return 0.0 }
        let selector = NSSelectorFromString("_displayCornerRadius")
        guard screen.responds(to: selector), let value = screen.value(forKey: "_displayCornerRadius") as? CGFloat else {
            return 0.0
        }
        return value
    }
}
