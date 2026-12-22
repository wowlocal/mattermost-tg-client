import Foundation
import UIKit
import MessageWidget
import WidgetCoreValues
import RelayTGWidgetKit
import RelayAppsCore

/// Relay's native renderer for the Apps tab (docs/relay-telegram-widgets.md, §4): RelayAppsCore's
/// `RelayNativeWidgets.make` builds a `RelayTGWidgetTile` (Telegram's widget runtime) from the widget's `tg_entry`.
enum RelayTGAppWidgets {
    /// Once, before the first tile (`RelayAppsManager.manager(accountId:)`).
    @MainActor
    static func install() {
        if RelayNativeWidgets.make != nil {
            return
        }
        RelayNativeWidgets.make = { request in
            return RelayTGAppWidgetView(request: request)
        }
        // Gated like the chat's bubbles (§3.6): the server's widget switch and widget bots for the app's account, and
        // the sentinel. A gated widget keeps its web entry.
        RelayNativeWidgets.gate = { account, app, bot, widget in
            return RelayTGWidgetServerConfig.shared.renders(account: account.rawValue, bot: bot) && !RelayTGWidgetSentinel.shared.isDisabled(key: RelayTGAppWidgets.sentinelKey(account: account.rawValue, app: app, widget: widget))
        }
        // The widget's menu "Render with Telegram" is the person's "Try again" for a widget the sentinel turned off.
        RelayNativeWidgets.personChoseNative = { account, app, widget in
            let key = RelayTGAppWidgets.sentinelKey(account: account.rawValue, app: app, widget: widget)
            if RelayTGWidgetSentinel.shared.isDisabled(key: key) {
                RelayTGWidgetSentinel.shared.enable(key: key)
            }
        }
        let regate: (Notification) -> Void = { _ in
            MainActor.assumeIsolated {
                for manager in RelayAppsManager.all {
                    manager.nativeGateDidChange()
                }
            }
        }
        RelayTGAppWidgets.observers = [
            NotificationCenter.default.addObserver(forName: MessageWidgetAvailability.didChangeNotification, object: nil, queue: .main, using: regate),
            NotificationCenter.default.addObserver(forName: RelayTGWidgetSentinel.didChangeNotification, object: nil, queue: .main, using: regate),
        ]
    }

    @MainActor private static var observers: [NSObjectProtocol] = []

    /// An app widget's key in the boot sentinel.
    static func sentinelKey(account: String, app: String, widget: String) -> String {
        return "app:\(account):\(app):\(widget)"
    }

    /// The tab's colours as a widget's palette (sdk-v1 §5.1): the widget sits on the glass, so its `bg_color` is the
    /// glass's average over the tab's backdrop (measured on the simulator: a light pastel grey in light, a dark grey
    /// in dark), the list's text colours, the accent as link, accent and button.
    static func palette(_ theme: RelayAppsTheme) -> RelayTGWidgetPalette {
        let background = theme.isDark ? UIColor(red: 0.16, green: 0.165, blue: 0.19, alpha: 1.0) : UIColor(red: 0.93, green: 0.94, blue: 0.965, alpha: 1.0)
        let destructive = UIColor.systemRed.resolvedColor(with: UITraitCollection(userInterfaceStyle: theme.isDark ? .dark : .light))
        return RelayTGWidgetPalette(dark: theme.isDark, background: background, text: theme.primaryText, secondaryText: theme.secondaryText, link: theme.accent, accent: theme.accent, button: theme.accent, buttonText: .white, destructive: destructive, fontSize: 17.0)
    }
}

/// One Apps-tab widget on Telegram's runtime: a transparent view over the tile's glass.
final class RelayTGAppWidgetView: UIView, RelayNativeWidgetView, RelayTGWidgetHosting {
    private let tile: RelayTGWidgetTile
    private let request: RelayNativeWidgetRequest
    private var toast: UILabel?
    private let linkTaps = RelayLinkTapWitness()
    private var diagnosticsRead = 0
    private let created: CFTimeInterval
    /// When the runtime first answered a size. `RelayTGWidgetTile.firstReportMs` misses a boot that finishes within
    /// `layout(width:)`'s wait (the runtime answers it there and calls `onLayoutChange` only for later changes), which
    /// is the usual case: so it is also read here, right after the tile's layout.
    private var firstSizeMs: Double?

    init?(request: RelayNativeWidgetRequest) {
        let created = CACurrentMediaTime()
        let state = MessageWidgetState(chatData: nil, publicData: request.publicData.map { Data($0.utf8) })
        // A bot's app widget: requests on a tap when the widget declares a handler (`queries`); no chat, no viewer.
        let context = MessageWidgetContext(isCopy: false, canQuery: request.canQuery, backgroundQuery: false, chatType: nil, viewer: nil)
        guard let tile = RelayTGWidgetTile(source: request.source, palette: RelayTGAppWidgets.palette(request.theme), state: state, context: context, target: .app(appId: request.app, widget: request.widget), host: nil, storageKey: .app(account: request.account, app: request.app, widget: request.widget), sentinelKey: RelayTGAppWidgets.sentinelKey(account: request.account, app: request.app, widget: request.widget)) else {
            return nil
        }
        self.tile = tile
        self.request = request
        self.created = created
        super.init(frame: CGRect(origin: .zero, size: request.size))
        self.backgroundColor = .clear
        self.clipsToBounds = true
        tile.bridge.host = self
        tile.frame = self.bounds
        self.addSubview(tile)
        self.addGestureRecognizer(self.linkTaps)
        self.accessibilityIdentifier = "relay-tgwidget-\(request.app)-\(request.widget)"
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.tile.frame = self.bounds
        self.noteFirstSize()
        if let toast = self.toast {
            let size = toast.sizeThatFits(CGSize(width: self.bounds.width - 24.0, height: 40.0))
            toast.frame = CGRect(x: floor((self.bounds.width - size.width - 20.0) / 2.0), y: self.bounds.height - size.height - 20.0, width: size.width + 20.0, height: size.height + 10.0)
        }
    }

    // MARK: RelayNativeWidgetView

    func setVisible(_ visible: Bool) {
        self.tile.setVisible(visible)
    }

    func setPublicData(_ json: String?) {
        self.tile.setState(MessageWidgetState(chatData: nil, publicData: json.map { Data($0.utf8) }))
    }

    func setTheme(_ theme: RelayAppsTheme) {
        self.tile.setPalette(RelayTGAppWidgets.palette(theme))
    }

    func snapshotImage() -> UIImage? {
        self.tile.layoutIfNeeded()
        return self.tile.snapshotImage(scale: UIScreen.main.scale)
    }

    var problem: String? {
        return self.tile.problem
    }

    func takeRefusedLinks() -> [String] {
        guard let diagnostics = self.tile.instance?.diagnostics, diagnostics.count > self.diagnosticsRead else {
            return []
        }
        let new = diagnostics[self.diagnosticsRead...]
        self.diagnosticsRead = diagnostics.count
        return new.filter { $0.kind == "activation-blocked" && $0.detail.hasPrefix("open") }.map { $0.detail }
    }

    var firstFrameMs: Double? {
        self.noteFirstSize()
        return self.firstSizeMs ?? self.tile.firstReportMs
    }

    private func noteFirstSize() {
        guard self.firstSizeMs == nil, self.bounds.width > 1.0 else {
            return
        }
        self.tile.layoutIfNeeded()
        if self.tile.instance?.reportedHeight != nil {
            self.firstSizeMs = (CACurrentMediaTime() - self.created) * 1000.0
        }
    }

    // MARK: RelayTGWidgetHosting

    func relayTGWidgetRequest(target: RelayTGWidgetTarget, data: Data, completion: @escaping (MessageWidgetRequestOutcome) -> Void) -> () -> Void {
        guard let text = String(data: data, encoding: .utf8) else {
            completion(.failed)
            return {}
        }
        return self.request.send(text) { result in
            switch result {
            case let .success(value):
                completion(.answered(value.map { Data($0.utf8) }))
            case .failure(.timeout):
                completion(.timeout)
            case .failure(.rateLimited):
                completion(.rateLimited)
            case .failure(.notAllowed), .failure(.failed):
                completion(.failed)
            }
        }
    }

    func relayTGWidgetOpenLink(url: String) {
        self.request.openLink(url, self.linkTaps.take())
    }

    func relayTGWidgetDidCopy(text: String) {
        self.toast?.removeFromSuperview()
        let label = UILabel()
        label.text = RelayAppsStrings.current.copied(String(text.prefix(40)))
        label.font = .systemFont(ofSize: 12.0, weight: .semibold)
        label.textColor = .white
        label.textAlignment = .center
        label.backgroundColor = UIColor(white: 0.0, alpha: 0.7)
        label.layer.cornerRadius = 10.0
        label.layer.masksToBounds = true
        self.addSubview(label)
        self.toast = label
        self.setNeedsLayout()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self, weak label] in
            UIView.animate(withDuration: 0.2, animations: {
                label?.alpha = 0.0
            }, completion: { _ in
                label?.removeFromSuperview()
                if self?.toast === label {
                    self?.toast = nil
                }
            })
        }
    }
}
