import UIKit
import WebKit
import RelayAgentBrowser

/// The Lab's browser, for the agent's UX (the bar, the cover, the sheets, hand-over, Take over): a `WKWebView` with an
/// address field, back, forward, reload and close. It is the page the shared agent session drives (`AgentPageHost`),
/// as Relay's `BrowserScreen` is.
///
/// Not Relay's browser: no sign-in popups (a `target=_blank` link or `window.open` loads in this same page, with no
/// opener), no HTTP sign-in dialog (Basic/Digest challenges get WebKit's default handling: the page shows the
/// server's 401), no minimize pill, no Instant View, no per-site data stores (the Lab's default website data store),
/// no browsing history or page snapshots (the browsing context).
/// The Lab's web view: as Relay's (`BrowserUI.WebView`), it refuses the first responder while it is an agent's page on
/// the stage, so a focus the agent makes there never takes the person's keyboard (docs/relay-agent-offscreen.md,
/// "Focus").
final class LabWebView: WKWebView {
    var staged = false {
        didSet {
            if self.staged, !oldValue {
                self.endEditing(true)
            }
        }
    }

    override var canBecomeFirstResponder: Bool {
        return self.staged ? false : super.canBecomeFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        return self.staged ? false : super.becomeFirstResponder()
    }
}

final class LabBrowserViewController: UIViewController, AgentPageHost, UITextFieldDelegate, WKNavigationDelegate, WKUIDelegate {
    /// Safari's tail, as Relay's browser sends it (`RelayBrowserWebsiteData.applicationNameForUserAgent`).
    static var applicationNameForUserAgent: String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var raw = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("kern.osversion", &raw, &size, nil, 0)
        let firmware = size > 0 ? String(cString: raw) : "15E148"
        return "Version/\(UIDevice.current.systemVersion) Mobile/\(firmware) Safari/604.1"
    }

    private let initialURL: URL?
    private let focusAddress: Bool
    private(set) var webView: WKWebView?
    /// The page is an agent's page on the stage (its web view refuses the keyboard).
    var staged = false {
        didSet {
            (self.webView as? LabWebView)?.staged = self.staged
        }
    }
    private let addressField = UITextField()
    private let closeButton = UIButton(type: .system)
    private let header = UIView()
    private let progress = UIProgressView(progressViewStyle: .bar)
    private let toolbar = UIToolbar()
    private var backItem: UIBarButtonItem?
    private var forwardItem: UIBarButtonItem?
    private var reloadItem: UIBarButtonItem?
    private var observations: [NSKeyValueObservation] = []
    /// Called once the screen is gone (closed by the person, the agent or Done).
    var onClose: (() -> Void)?
    /// The agent's page while watched (docs/relay-agent-offscreen.md): ⌄ in the header sends it back offscreen.
    var onMinimize: (() -> Void)? {
        didSet {
            self.minimizeButton.isHidden = self.onMinimize == nil
        }
    }
    private let minimizeButton = UIButton(type: .system)

    /// `url` nil: an empty page with the address field focused (the Browser tile).
    init(url: URL?, focusAddress: Bool = false) {
        self.initialURL = url
        self.focusAddress = focusAddress
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .systemBackground
        self.view.accessibilityIdentifier = "lab-browser"

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.applicationNameForUserAgent = LabBrowserViewController.applicationNameForUserAgent
        configuration.allowsInlineMediaPlayback = true
        let webView = LabWebView(frame: .zero, configuration: configuration)
        webView.staged = self.staged
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        webView.accessibilityIdentifier = "lab-browser-web"
        self.view.addSubview(webView)
        self.webView = webView

        self.header.backgroundColor = .secondarySystemBackground
        self.view.addSubview(self.header)

        self.addressField.borderStyle = .roundedRect
        self.addressField.backgroundColor = .tertiarySystemBackground
        self.addressField.placeholder = "Search or enter address"
        self.addressField.keyboardType = .webSearch
        self.addressField.returnKeyType = .go
        self.addressField.autocapitalizationType = .none
        self.addressField.autocorrectionType = .no
        self.addressField.clearButtonMode = .whileEditing
        self.addressField.font = .systemFont(ofSize: 15.0)
        self.addressField.delegate = self
        self.addressField.accessibilityIdentifier = "lab-browser-address"
        self.header.addSubview(self.addressField)

        self.closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        self.closeButton.accessibilityIdentifier = "lab-browser-close"
        self.closeButton.accessibilityLabel = "Close"
        self.closeButton.addAction(UIAction { [weak self] _ in
            self?.close()
        }, for: .touchUpInside)
        self.header.addSubview(self.closeButton)

        self.minimizeButton.setImage(UIImage(systemName: "chevron.down"), for: .normal)
        self.minimizeButton.accessibilityIdentifier = "lab-browser-minimize"
        self.minimizeButton.accessibilityLabel = "Minimize"
        self.minimizeButton.isHidden = self.onMinimize == nil
        self.minimizeButton.addAction(UIAction { [weak self] _ in
            self?.onMinimize?()
        }, for: .touchUpInside)
        self.header.addSubview(self.minimizeButton)

        self.progress.isHidden = true
        self.header.addSubview(self.progress)

        let back = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"), primaryAction: UIAction { [weak self] _ in self?.webView?.goBack() })
        back.accessibilityIdentifier = "lab-browser-back"
        back.accessibilityLabel = "Back"
        let forward = UIBarButtonItem(image: UIImage(systemName: "chevron.forward"), primaryAction: UIAction { [weak self] _ in self?.webView?.goForward() })
        forward.accessibilityIdentifier = "lab-browser-forward"
        forward.accessibilityLabel = "Forward"
        let reload = UIBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), primaryAction: UIAction { [weak self] _ in
            guard let webView = self?.webView else { return }
            if webView.isLoading {
                webView.stopLoading()
            } else {
                webView.reload()
            }
        })
        reload.accessibilityIdentifier = "lab-browser-reload"
        reload.accessibilityLabel = "Reload"
        let space = UIBarButtonItem(systemItem: .flexibleSpace)
        self.toolbar.items = [back, space, forward, space, reload]
        self.backItem = back
        self.forwardItem = forward
        self.reloadItem = reload
        self.view.addSubview(self.toolbar)

        self.observations = [
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in self?.updateChrome() },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in self?.updateChrome() },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in self?.updateChrome() },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in self?.updateChrome() },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in self?.updateChrome() }
        ]
        if let url = self.initialURL {
            webView.load(URLRequest(url: url))
        }
        self.updateChrome()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if self.focusAddress, self.webView?.url == nil {
            self.addressField.becomeFirstResponder()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = self.view.bounds
        let safe = self.view.safeAreaInsets
        let headerHeight: CGFloat = 52.0
        self.header.frame = CGRect(x: 0.0, y: 0.0, width: bounds.width, height: safe.top + headerHeight)
        let side = 12.0 + max(safe.left, safe.right)
        self.closeButton.frame = CGRect(x: bounds.width - side - 36.0, y: safe.top + 8.0, width: 36.0, height: 36.0)
        self.minimizeButton.frame = CGRect(x: self.closeButton.frame.minX - 40.0, y: safe.top + 8.0, width: 36.0, height: 36.0)
        let fieldEnd = self.minimizeButton.isHidden ? self.closeButton.frame.minX : self.minimizeButton.frame.minX
        self.addressField.frame = CGRect(x: side, y: safe.top + 8.0, width: fieldEnd - side - 8.0, height: 36.0)
        self.progress.frame = CGRect(x: 0.0, y: self.header.frame.height - 2.0, width: bounds.width, height: 2.0)
        let toolbarHeight: CGFloat = 44.0
        self.toolbar.frame = CGRect(x: 0.0, y: bounds.height - safe.bottom - toolbarHeight, width: bounds.width, height: toolbarHeight + safe.bottom)
        self.webView?.frame = CGRect(x: 0.0, y: self.header.frame.maxY, width: bounds.width, height: self.toolbar.frame.minY - self.header.frame.maxY)
    }

    private func updateChrome() {
        guard let webView = self.webView else { return }
        if !self.addressField.isFirstResponder {
            self.addressField.text = webView.url?.absoluteString
        }
        self.backItem?.isEnabled = webView.canGoBack
        self.forwardItem?.isEnabled = webView.canGoForward
        self.reloadItem?.image = UIImage(systemName: webView.isLoading ? "xmark" : "arrow.clockwise")
        self.progress.isHidden = !webView.isLoading
        self.progress.progress = Float(webView.estimatedProgress)
    }

    /// Closes the browser (✕, the agent's `close`, Done on a page shown to the person).
    /// The agent's page closes off the stage: loading and media stop now; the page ends when the controller and its
    /// web view are released (as in Relay: a navigation to about:blank kept a web view alive while it waited).
    func tearDown() {
        self.webView?.stopLoading()
        if #available(iOS 15.0, *) {
            self.webView?.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
    }

    func close() {
        guard let presenting = self.presentingViewController, !self.isBeingDismissed else {
            return
        }
        presenting.dismiss(animated: true, completion: { [weak self] in
            self?.onClose?()
        })
    }

    // MARK: Address

    /// An address (a dot or a scheme, or localhost, and no spaces) opens as typed (https:// added); anything else is a
    /// DuckDuckGo search, as in Relay's browser.
    static func url(forTyped text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let looksLikeAddress = !text.contains(" ") && (text.contains(".") || text.contains("://") || text.hasPrefix("localhost"))
        if looksLikeAddress {
            if text.contains("://") {
                return URL(string: text)
            }
            return URL(string: (text.hasPrefix("localhost") || text.hasPrefix("127.0.0.1") ? "http://" : "https://") + text)
        }
        var components = URLComponents(string: "https://duckduckgo.com/")
        components?.queryItems = [URLQueryItem(name: "q", value: text)]
        return components?.url
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let url = LabBrowserViewController.url(forTyped: textField.text ?? "") {
            self.webView?.load(URLRequest(url: url))
        }
        textField.resignFirstResponder()
        return true
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        self.updateChrome()
    }

    // MARK: WKUIDelegate

    /// No popups in the Lab: a new window's request loads in this page.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    // MARK: AgentPageHost

    var agentPageWebView: WKWebView? {
        return self.isViewLoaded ? self.webView : nil
    }

    var agentPageContainerView: UIView {
        return self.view
    }

    var agentPageApp: (id: String, botUserId: String)? {
        return nil
    }

    func agentPageConsole() -> [String]? {
        return nil
    }

    func agentPageClose() {
        self.close()
    }
}
