import UIKit
import RelayAppsCore

/// A bot app full screen: RelayAppsCore's app view (the same one Relay's `RelayAppScreen` shows), presented over the
/// Apps screen. With a morph it is presented without a transition and morphs out of its tile and back, over the Apps
/// screen itself (an over-full-screen presentation keeps it in the window).
final class LabAppViewController: UIViewController, RelayAppViewHost {
    let appView: RelayAppView

    init(appView: RelayAppView) {
        self.appView = appView
        super.init(nibName: nil, bundle: nil)
        appView.host = self
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .clear
        self.view.addSubview(self.appView)
        self.appView.attach()
        if self.appView.ownsEdgePan {
            self.isModalInPresentation = true
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.appView.didAppear()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.appView.didDisappear()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = self.view.bounds
        self.appView.frame = bounds
        let safe = self.view.safeAreaInsets
        let cornerRadius = LabScreen.cornerRadius(self.view)
        self.appView.update(layout: RelayAppsHostLayout(size: bounds.size, safeInsets: safe, top: safe.top, bottom: safe.bottom, topCornerRadius: cornerRadius, bottomCornerRadius: cornerRadius), setFrame: { $0.frame = $1 })
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .default
    }

    // MARK: RelayAppViewHost

    func relayAppViewDismiss(_ appView: RelayAppView, animated: Bool) {
        self.presentingViewController?.dismiss(animated: animated)
    }

    /// The screen is presented over full screen: what it covers stays in the window under it, live.
    func relayAppViewShowUnderlay(_ appView: RelayAppView) -> Bool {
        return self.modalPresentationStyle == .overFullScreen && self.presentingViewController != nil
    }

    func relayAppViewHideUnderlay(_ appView: RelayAppView) {
    }

    func relayAppsAskBot(_ app: RelayAppSummary) {
        let alert = UIAlertController(title: "Ask \(app.botName)", message: "Relay opens the chat the app was made in. The Lab has no chat view yet.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        self.present(alert, animated: true)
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
}
