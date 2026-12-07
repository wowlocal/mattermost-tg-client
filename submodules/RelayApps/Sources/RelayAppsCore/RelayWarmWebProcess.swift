import Foundation
import UIKit
import WebKit

/// One hidden, warm web view (an empty page) on the apps' website data store, while the Apps tab or the drawer is
/// visible: an app opened from them no longer pays for the web stack's start. Measured on the card's load times
/// (2026-12-06, a loaded simulator): asked → WebKit started was 2.6–3.8 s, the page itself ~100 ms; the wait was the
/// web content process (and the network and GPU processes behind it) starting. A live page keeps those processes up,
/// and WebKit prewarms the next content process after a launch.
///
/// Small on purpose: one 1 pt view behind the window's content, alpha 0.01, no touches, hidden from VoiceOver. Held by
/// the tab and the drawer (`hold` / `release` by reason); gone in the background, on a memory warning and when
/// nothing holds it. An app's open (`opened`) leaves it, and the page is made again only after the animations end
/// (`RelayHighFrameRate.isAnimating`), so its work never shares the open's frames.
@MainActor
public final class RelayWarmWebProcess {
    private weak var manager: RelayAppsManager?
    private var holders = Set<String>()
    private var webView: WKWebView?
    private var holder: UIView?
    private var observers: [NSObjectProtocol] = []
    /// A memory warning dropped it: not again until the holds change.
    private var suppressed = false
    /// DEBUG (`apps do=warm value=off`): no warm page, to measure an open without it.
    public static var debugDisabled = false {
        didSet {
            for process in RelayWarmWebProcess.all.allObjects {
                if RelayWarmWebProcess.debugDisabled {
                    process.drop()
                } else {
                    process.warmSoon()
                }
            }
        }
    }
    private static let all = NSHashTable<RelayWarmWebProcess>.weakObjects()
    /// DEBUG: warm-ups and drops.
    public private(set) var warmups = 0
    public private(set) var drops = 0

    init(manager: RelayAppsManager) {
        self.manager = manager
        RelayWarmWebProcess.all.add(self)
        let center = NotificationCenter.default
        self.observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.drop()
            }
        })
        self.observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.warmSoon()
            }
        })
        self.observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.suppressed = true
                self?.drop()
            }
        })
    }

    deinit {
        for observer in self.observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public var isWarm: Bool {
        return self.webView != nil
    }

    /// `reason` (`tab`, `drawer`) is visible: warm while any holds it.
    public func hold(_ reason: String) {
        guard !self.holders.contains(reason) else {
            return
        }
        self.holders.insert(reason)
        self.suppressed = false
        self.warmSoon()
    }

    public func release(_ reason: String) {
        guard self.holders.remove(reason) != nil else {
            return
        }
        if self.holders.isEmpty {
            self.drop()
        }
    }

    /// An app is opening: nothing is made now; the page stays (its processes are what the app uses).
    public func opened() {
        self.warmSoon()
    }

    private func warmSoon() {
        guard !self.holders.isEmpty, !self.suppressed, !RelayWarmWebProcess.debugDisabled, self.webView == nil else {
            return
        }
        if RelayHighFrameRate.isAnimating || UIApplication.shared.applicationState == .background {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.3, RelayHighFrameRate.quietIn + 0.05)) { [weak self] in
                self?.warmSoon()
            }
            return
        }
        guard let manager = self.manager, let host = manager.native.environment?.hostView() else {
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = manager.dataStore
        let webView = WKWebView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0), configuration: configuration)
        webView.isUserInteractionEnabled = false
        let holder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
        holder.clipsToBounds = true
        holder.alpha = 0.01
        holder.isUserInteractionEnabled = false
        holder.accessibilityElementsHidden = true
        holder.addSubview(webView)
        host.insertSubview(holder, at: 0)
        webView.loadHTMLString("<!doctype html><meta charset=utf-8><title>warm</title>", baseURL: nil)
        self.webView = webView
        self.holder = holder
        self.warmups += 1
    }

    private func drop() {
        guard let webView = self.webView else {
            return
        }
        webView.stopLoading()
        webView.removeFromSuperview()
        self.holder?.removeFromSuperview()
        self.webView = nil
        self.holder = nil
        self.drops += 1
    }

    public func debugState() -> [String: Any] {
        return ["warm": self.isWarm, "holders": self.holders.sorted(), "warmups": self.warmups, "drops": self.drops, "suppressed": self.suppressed]
    }
}
