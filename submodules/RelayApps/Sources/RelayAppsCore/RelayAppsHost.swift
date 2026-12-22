import Foundation
import UIKit

// What RelayAppsCore needs from the app that hosts it (Relay, or the Relay Lab). Core is Foundation, UIKit and WebKit
// only: Telegram's UI (Display, glass, the theme) and its session (MattermostSync) stay in the host, behind these.

/// The key of one account's apps on this device: the folder `relay-apps/<key>/` (the cache, the layout, the outbox)
/// and the user-defaults key of its website data store. Relay's is the account record id's int64 as a string (today's
/// key: changing it would orphan the caches and every app's storage on the device).
public struct RelayAppsAccountKey: Hashable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

/// Requests to the org.relaychat.browser plugin (`/plugins/org.relaychat.browser/<path>`, path with its version and
/// query) with the account's session: the HTTP status and body, nil when the request could not be made (no session,
/// the network).
public protocol RelayPluginTransport: Sendable {
    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)?
}

/// The colours the Apps tab and the app screen draw with (Relay: its presentation theme's list colours).
public struct RelayAppsTheme: Equatable {
    public var isDark: Bool
    /// Behind the grid and the app (Relay: `list.plainBackgroundColor`).
    public var background: UIColor
    public var primaryText: UIColor
    public var secondaryText: UIColor
    public var accent: UIColor

    public init(isDark: Bool, background: UIColor, primaryText: UIColor, secondaryText: UIColor, accent: UIColor) {
        self.isDark = isDark
        self.background = background
        self.primaryText = primaryText
        self.secondaryText = secondaryText
        self.accent = accent
    }

    /// The system's colours for a light or dark interface.
    public static func system(dark: Bool) -> RelayAppsTheme {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        return RelayAppsTheme(
            isDark: dark,
            background: UIColor.systemBackground.resolvedColor(with: traits),
            primaryText: UIColor.label.resolvedColor(with: traits),
            secondaryText: UIColor.secondaryLabel.resolvedColor(with: traits),
            accent: UIColor.systemBlue.resolvedColor(with: traits)
        )
    }

    /// The CSS variables a widget's page gets.
    public var widgetTheme: RelayWidgetTheme {
        return RelayWidgetTheme(isDark: self.isDark, text: self.primaryText, secondary: self.secondaryText, accent: self.accent)
    }
}

/// A glass surface behind a widget and behind the morph (Relay: `GlassBackgroundView`).
public protocol RelayGlassSurface: UIView {
    func updateGlass(size: CGSize, cornerRadius: CGFloat, isDark: Bool)
}

/// Makes the glass surfaces. The host sets `make` before the first tile or app screen is made; the default is the
/// system's glass (`UIGlassEffect` on iOS 26 and later, a thin material blur before).
public enum RelayGlass {
    @MainActor public static var make: () -> RelayGlassSurface = {
        return RelaySystemGlassView(frame: .zero)
    }
}

/// The default glass: `UIGlassEffect` (iOS 26+), else `UIBlurEffect(.systemThinMaterial)`, in a rounded clip.
public final class RelaySystemGlassView: UIView, RelayGlassSurface {
    private let effectView = UIVisualEffectView(effect: nil)
    private var isDark: Bool?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.effectView.clipsToBounds = true
        self.effectView.layer.cornerCurve = .continuous
        self.addSubview(self.effectView)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func updateGlass(size: CGSize, cornerRadius: CGFloat, isDark: Bool) {
        if self.isDark != isDark {
            self.isDark = isDark
            if #available(iOS 26.0, *) {
                self.effectView.effect = UIGlassEffect(style: .regular)
                self.effectView.overrideUserInterfaceStyle = isDark ? .dark : .light
            } else {
                self.effectView.effect = UIBlurEffect(style: isDark ? .systemThinMaterialDark : .systemThinMaterialLight)
            }
        }
        self.effectView.frame = CGRect(origin: .zero, size: size)
        self.effectView.layer.cornerRadius = cornerRadius
    }
}

/// What the Apps tab and the app screen ask of the host's navigation (Relay: the chat, its alerts).
@MainActor
public protocol RelayAppsUIHost: AnyObject {
    /// Ask <bot>: the app's chat with its bot.
    func relayAppsAskBot(_ app: RelayAppSummary)
    /// A destructive action's confirmation (Cancel / `action`); `perform` runs on the confirm.
    func relayAppsConfirm(title: String, message: String, action: String, perform: @escaping () -> Void)
    /// A link out of an app or one of its widgets (docs/relay-inline-widgets.md, "Links"): Relay's in-app browser
    /// unless `open` (else the URL's marker) says the system browser or another app (Relay: `RelayLinkOpener`).
    func relayAppsOpenLink(_ url: String, open: RelayLinkOpen?)
}

/// Links out of apps and their widgets, whoever shows them. One without a host (its surface is going, or was never given
/// one) is not dropped: it goes to the main navigation and the app's log says so (rc-4 lost every link of a card opened
/// from the Apps drawer without a word, HUB-029).
@MainActor
public enum RelayAppsLinks {
    /// Relay: the browser on the root navigation (`RelayAgentHub.installHub`).
    public static var fallback: ((_ url: String, _ open: RelayLinkOpen?) -> Void)?

    static func open(_ url: String, open: RelayLinkOpen? = nil, app: String, manager: RelayAppsManager?, host: RelayAppsUIHost?) {
        if let host {
            host.relayAppsOpenLink(url, open: open)
            return
        }
        let message = self.fallback != nil ? "the screen that showed it was gone; opened over the main screen" : "nothing here can open it"
        manager?.native.activity.append(RelayAppActivityLog.Entry(kind: "link", origin: "app", url: url, code: "no_host", message: message), app: app)
        self.fallback?(url, open)
    }
}

/// The Apps tab's host (Relay: `RelayAppsTabController`).
@MainActor
public protocol RelayAppsGridHost: RelayAppsUIHost {
    /// The Browser tile.
    func relayAppsOpenBrowser()
    /// Shows an app screen. `animated` is false when the screen morphs out of its tile itself (`appView.morph`).
    func relayAppsPresent(_ appView: RelayAppView, animated: Bool)
    /// Where an expanded card goes (docs/relay-apps-layout.md): a view over the whole tab, the bars' area included
    /// (Relay: the tab controller's view, above its navigation bar). The same size as the grid view. Nil: the grid.
    func relayAppsCardContainer() -> UIView?
}

public extension RelayAppsGridHost {
    func relayAppsCardContainer() -> UIView? {
        return nil
    }
}

/// An app screen's host (Relay: `RelayAppScreen`, a view controller whose view the app view fills).
@MainActor
public protocol RelayAppViewHost: RelayAppsUIHost {
    /// The screen goes away (✕, Delete App, the agent's close). `animated` is false after the morph back: what the
    /// app covered is under it already (`relayAppViewShowUnderlay`), so nothing may move.
    func relayAppViewDismiss(_ appView: RelayAppView, animated: Bool)
    /// A morph starts (out of the tile, or back into it): what the app covers must be under the app view, live and
    /// laid out as it will be once the app is gone, until `relayAppViewHideUnderlay` or the dismissal. The morph
    /// draws no picture of the tab; it flies over the tab itself. Relay puts the controller below the screen back
    /// under it (the navigation takes a covered controller's view out of the window); a host that presents the app
    /// over its Apps screen has nothing to do. False when the host cannot: the screen then shows and goes without a
    /// morph.
    func relayAppViewShowUnderlay(_ appView: RelayAppView) -> Bool
    /// The morph is over with the app open (it opened, or the way back was cancelled): the underlay may go.
    func relayAppViewHideUnderlay(_ appView: RelayAppView)
}

/// The geometry the host gives a view of core, in the view's own coordinates (the view fills the host's view).
/// Nothing in it says where the view is in the window: the morph measures that when it starts.
public struct RelayAppsHostLayout: Equatable {
    public var size: CGSize
    public var safeInsets: UIEdgeInsets
    /// Where content starts below the host's bars (the Apps tab: the navigation bar's bottom; an app screen: the
    /// status bar's bottom, at least the top safe inset).
    public var top: CGFloat
    /// The height covered at the bottom (the tab bar and the home indicator).
    public var bottom: CGFloat
    /// The radius of the view's top corners at full size (the morph's mask): the display's when the view's top edge
    /// is the display's.
    public var topCornerRadius: CGFloat
    /// The same for the bottom corners: 0 when something sits between the view and the display's bottom edge
    /// (Relay: a minimized browser's bar).
    public var bottomCornerRadius: CGFloat

    public init(size: CGSize, safeInsets: UIEdgeInsets, top: CGFloat, bottom: CGFloat, topCornerRadius: CGFloat, bottomCornerRadius: CGFloat) {
        self.size = size
        self.safeInsets = safeInsets
        self.top = top
        self.bottom = bottom
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
    }
}

/// Sets a view's frame the host's way (Relay: an animated `ContainedViewLayoutTransition`); the default sets it at once.
public typealias RelayFrameSetter = (_ view: UIView, _ frame: CGRect) -> Void

/// Runs `work` on the main thread: at once when already there (as SwiftSignalKit's `Queue.mainQueue().async`, which
/// the deinits of the tab and the app screen used), else on the next turn of the main queue.
func relayOnMain(_ work: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            work()
        }
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                work()
            }
        }
    }
}
