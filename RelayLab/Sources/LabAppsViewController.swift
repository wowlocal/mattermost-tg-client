import UIKit
import WebKit
import RelayAppsCore

/// The Lab's Apps tab: RelayAppsCore's grid (the same view Relay shows), hosted with UIKit. The title's switch picks
/// mock mode (apps from RelayLab/MockApps) or the server (the Lab's own user through MattermostKit).
final class LabAppsViewController: UIViewController, RelayAppsGridHost {
    private var mode: LabMode
    private var gridView: RelayAppsGridView?
    private var manager: RelayAppsManager?
    private var watcher: LabMockWatcher?
    private var session: LabMattermostSession?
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
            self.install(manager: manager, detail: "mock · \(folder.live ? "live " : "")\(folder.url.lastPathComponent)")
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
                    self.install(manager: manager, detail: "@\(me.username) · \(url.host ?? "")")
                    session.connect(manager: manager)
                } catch {
                    guard let self, self.session === session else { return }
                    self.show(message: "Could not sign in to \(url.absoluteString): \(error)")
                }
            }
        }
    }

    private var detail = ""

    private func install(manager: RelayAppsManager, detail: String) {
        self.manager = manager
        self.detail = detail
        manager.native.environment = RelayAppNativeEnvironment(
            dataStore: { _ in WKWebsiteDataStore.default() },
            applicationNameForUserAgent: "RelayLab",
            hostView: { [weak self] in
                return self?.view.window
            },
            presentForPerson: { _, _, _ in
                // The Lab has no browser yet (a later step): a page that needs the person fails as when Relay cannot show it.
                return nil
            }
        )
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
        let layout = RelayAppsHostLayout(size: bounds.size, safeInsets: safe, top: safe.top, bottom: safe.bottom + 14.0, screenCornerRadius: LabScreen.cornerRadius(self.view))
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
            lines.append("User: @\(session.me?.username ?? "?")")
            lines.append("WebSocket: \(session.state)")
            lines.append("Plugin events: \(session.events.suffix(6).joined(separator: ", "))")
        }
        let alert = UIAlertController(title: "Relay Lab", message: lines.joined(separator: "\n"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        self.present(alert, animated: true)
    }

    // MARK: RelayAppsGridHost

    func relayAppsOpenBrowser() {
        self.notYet("The Browser", "The Lab's browser with the agent comes later. Relay's Browser tile opens its in-app browser.")
    }

    func relayAppsPresent(_ appView: RelayAppView, animated: Bool) {
        let controller = LabAppViewController(appView: appView)
        // Over the tab, without a transition of its own when it morphs (it draws the tab's last frame behind itself).
        controller.modalPresentationStyle = .overFullScreen
        self.present(controller, animated: animated)
    }

    func relayAppsAskBot(_ app: RelayAppSummary) {
        self.notYet("Ask \(app.botName)", "Relay opens the chat the app was made in. The Lab has no chat view yet.")
    }

    func relayAppsConfirm(title: String, message: String, action: String, perform: @escaping () -> Void) {
        LabAlerts.confirm(on: self, title: title, message: message, action: action, perform: perform)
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
