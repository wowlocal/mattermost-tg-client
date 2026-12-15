import Foundation
import UIKit
import WebKit
import RelayBrowserKit

/// Relay, the cloud browser's lease (docs/relay-cloud-handoff.md, "One holder per site"): while an agent's page of a
/// site runs in the person's cloud browser, the person's own browser does not load that site here. The page waits under
/// a strip "<bot> is using <site> in the cloud · Use here"; Use here brings the site back and the page loads.
public struct RelayBrowserCloudLease {
    /// The bot's name.
    public let holder: String
    /// The registrable domain.
    public let site: String

    public init(holder: String, site: String) {
        self.holder = holder
        self.site = site
    }
}

/// Set by the agent session's host (RelayAgentSessionRelay).
public enum RelayBrowserCloud {
    /// Who holds the URL's site in the cloud for this web view; nil: load (also for an agent's own task page).
    public static var lease: ((WKWebView, URL) -> RelayBrowserCloudLease?)?
    /// Use here: brings the site back; `completion(true)` once it is the phone's.
    public static var useHere: ((String, @escaping (Bool) -> Void) -> Void)?
}

/// The strip over a page that waits for its site.
final class RelayCloudLeaseStrip: UIView {
    let label = UILabel()
    let button = UIButton(type: .system)
    var onUseHere: (() -> Void)?
    var site = ""
    var pendingURL: URL?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = .secondarySystemBackground
        self.accessibilityIdentifier = "relay-cloud-lease-strip"
        self.label.font = .systemFont(ofSize: 14.0)
        self.label.textColor = .label
        self.label.numberOfLines = 2
        self.addSubview(self.label)
        self.button.setTitle(BrowserScreen.relayStrings().useHere, for: .normal)
        self.button.titleLabel?.font = .systemFont(ofSize: 15.0, weight: .semibold)
        self.button.accessibilityIdentifier = "relay-cloud-lease-use-here"
        self.button.addAction(UIAction { [weak self] _ in
            self?.onUseHere?()
        }, for: .touchUpInside)
        self.addSubview(self.button)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let buttonWidth = self.button.sizeThatFits(CGSize(width: 200.0, height: 44.0)).width + 16.0
        self.button.frame = CGRect(x: self.bounds.width - buttonWidth - 8.0, y: 0.0, width: buttonWidth, height: self.bounds.height)
        self.label.frame = CGRect(x: 16.0, y: 0.0, width: max(0.0, self.button.frame.minX - 24.0), height: self.bounds.height)
    }
}

extension BrowserWebContent {
    private var relayCloudStrip: RelayCloudLeaseStrip? {
        return self.subviews.first { $0 is RelayCloudLeaseStrip } as? RelayCloudLeaseStrip
    }

    /// A main-frame load of a site the cloud holds: cancelled, the strip shown (true). Otherwise false.
    func relayCloudLeaseBlocks(_ navigationAction: WKNavigationAction) -> Bool {
        guard navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", let lease = RelayBrowserCloud.lease?(self.webView, url) else {
            if navigationAction.targetFrame?.isMainFrame ?? true {
                self.relayRemoveCloudStrip()
            }
            return false
        }
        self.relayShowCloudStrip(lease, url: url)
        return true
    }

    private func relayShowCloudStrip(_ lease: RelayBrowserCloudLease, url: URL) {
        let strip = self.relayCloudStrip ?? RelayCloudLeaseStrip()
        if strip.superview == nil {
            self.addSubview(strip)
        }
        strip.site = lease.site
        strip.pendingURL = url
        let strings = BrowserScreen.relayStrings()
        strip.label.text = strings.cloudHolds(lease.holder, site: lease.site)
        strip.button.setTitle(strings.useHere, for: .normal)
        strip.button.isEnabled = true
        strip.onUseHere = { [weak self, weak strip] in
            guard let strip else { return }
            strip.button.isEnabled = false
            strip.label.text = strings.bringingBack(lease.site)
            RelayBrowserCloud.useHere?(lease.site) { done in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if done {
                        self.relayRemoveCloudStrip()
                        if let pending = strip.pendingURL {
                            self.webView.load(URLRequest(url: pending))
                        }
                    } else {
                        strip.button.isEnabled = true
                        strip.label.text = strings.cloudStillHolds(lease.holder, site: lease.site)
                    }
                }
            }
        }
        self.relayLayoutCloudStrip()
    }

    func relayRemoveCloudStrip() {
        self.relayCloudStrip?.removeFromSuperview()
    }

    /// Over the top of the page (the web view's frame starts under the browser's header).
    func relayLayoutCloudStrip() {
        guard let strip = self.relayCloudStrip else {
            return
        }
        strip.frame = CGRect(x: self.webView.frame.minX, y: self.webView.frame.minY, width: self.webView.frame.width, height: 52.0)
        self.bringSubviewToFront(strip)
    }
}
