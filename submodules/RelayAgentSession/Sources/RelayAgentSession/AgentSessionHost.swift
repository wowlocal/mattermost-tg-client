import Foundation
import UIKit
import WebKit
import RelayAgentBrowser
import RelayAppsCore

// What the agent session (`AgentBrowserSession`) needs from the app that hosts it: Relay (the RelayAgentSessionRelay
// module: MattermostSync, Telegram's navigation and sheets, the account's preferences) or the Relay Lab (MattermostKit,
// UIKit). The session itself is Foundation, UIKit and WebKit only.

/// One event of the org.relaychat.browser plugin from the account's WebSocket: `custom_org.relaychat.browser_*`
/// (`command`, `resolved`, `cancel`, `app_changed`), or `hello` (the WebSocket connected).
public struct AgentPluginEvent {
    public let name: String
    /// The event's `data` object as JSON.
    public let data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

/// Stops an event subscription when cancelled or released.
public final class AgentPluginSubscription {
    private var stop: (() -> Void)?

    public init(_ stop: @escaping () -> Void) {
        self.stop = stop
    }

    public func cancel() {
        self.stop?()
        self.stop = nil
    }

    deinit {
        self.stop?()
    }
}

/// The account's session with the plugin: its requests (`RelayPluginTransport`) and its WebSocket events.
public protocol AgentPluginSession: RelayPluginTransport {
    /// Delivers the plugin's events and `hello` on the main actor, in order, until the subscription is cancelled or
    /// released. Only the events meant for this account's user arrive (the plugin sends each to its target user).
    @MainActor
    func subscribe(_ handler: @escaping @MainActor (AgentPluginEvent) -> Void) -> AgentPluginSubscription
}

/// A bot app's screen as the agent drives it (Relay: `RelayAppScreen`; the Lab: RelayAppsCore's `RelayAppView`).
@MainActor
public protocol AgentAppScreen: AgentPageHost {
    /// Waits up to `timeout` for the page to show `version` (reloading it if it shows another) and describes the
    /// load (RelayAppsCore's load report).
    func loadReport(version: String, timeout: TimeInterval) async -> [String: Any]
}

extension RelayAppView: AgentAppScreen {
}

/// The host's screens: the pages on its navigation, its browser and the browser's identity.
@MainActor
public protocol AgentSessionScreens: AnyObject {
    /// The topmost page screen: a browser or a bot app on the navigation stack, else the browser the person
    /// minimized last (it stays alive: `open` reuses it instead of showing another).
    func topPage() -> AgentPageHost?
    /// Shows a new browser at `url` on top; nil when none can be shown now.
    func openBrowser(url: URL) -> AgentPageHost?
    /// The page is a browser the person minimized (Relay's minimize pill; false where the host has none).
    func isMinimized(_ page: AgentPageHost) -> Bool
    /// Brings a minimized browser back on top.
    func maximize(_ page: AgentPageHost)
    /// The host whose HTTP sign-in dialog waits for the person over the page, if any.
    func pendingHTTPAuth(on page: AgentPageHost) -> String?
    /// The page is still on the navigation stack.
    func isShown(_ page: AgentPageHost) -> Bool
    /// The page's view once the screen has loaded it (nil before: the view is not made just to ask).
    func loadedContainerView(of page: AgentPageHost) -> UIView?
    /// Closes a page the person was shown (Done on a `relay.browse` sign-in page).
    func closeShownPage(_ page: AgentPageHost)
    /// Shows the bot app (the screen already on the navigation stack, else a new one); nil when it cannot be shown.
    func openApp(_ appId: String) -> AgentAppScreen?
    /// The screens showing the app (normally one), shown or not.
    func appScreens(_ appId: String) -> [AgentAppScreen]
    /// The window's root container: hidden pages of the native helpers live there, widgets are measured by its width.
    var windowContainerView: UIView? { get }
    /// The website data store of the host's browser for `url` (the person's sign-ins).
    func websiteDataStore(for url: URL) -> WKWebsiteDataStore
    /// The browser's `applicationNameForUserAgent`.
    var applicationNameForUserAgent: String { get }
    /// `page_text {url?}`: the text of a page the person looked at (Relay: the browsing context).
    func pageText(_ command: AgentBrowserCommand) async -> AgentBrowserResult
    /// `widget_report {post_id, wait_ms?}`: how a Telegram-format widget in a post runs on this device
    /// (docs/relay-telegram-widgets.md, §3.7). A host without the widget runtime answers `unknown_action`.
    func widgetReport(_ command: AgentBrowserCommand) async -> AgentBrowserResult
}

extension AgentSessionScreens {
    public func widgetReport(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        return .failure("unknown_action", "this client does not run Telegram-format widgets")
    }
}

/// The colours of the permission and code sheets (Relay: its theme's action sheet).
public struct AgentSheetTheme {
    public var dim: UIColor
    public var card: UIColor
    public var separator: UIColor
    public var accent: UIColor
    public var primaryText: UIColor
    public var secondaryText: UIColor
    public var inputText: UIColor
    public var inputBackground: UIColor
    public var destructive: UIColor

    public init(dim: UIColor, card: UIColor, separator: UIColor, accent: UIColor, primaryText: UIColor, secondaryText: UIColor, inputText: UIColor, inputBackground: UIColor, destructive: UIColor) {
        self.dim = dim
        self.card = card
        self.separator = separator
        self.accent = accent
        self.primaryText = primaryText
        self.secondaryText = secondaryText
        self.inputText = inputText
        self.inputBackground = inputBackground
        self.destructive = destructive
    }

    /// The system's colours.
    public static var system: AgentSheetTheme {
        return AgentSheetTheme(dim: UIColor(white: 0.0, alpha: 0.4), card: .secondarySystemBackground, separator: .separator, accent: .systemBlue, primaryText: .label, secondaryText: .secondaryLabel, inputText: .label, inputBackground: .tertiarySystemBackground, destructive: .systemRed)
    }
}

/// How the host presents the session's sheets and what its theme is.
@MainActor
public protocol AgentSessionPresenting: AnyObject {
    /// The sheets' colours; nil when nothing can be presented now (the session then answers as if the person said
    /// no).
    var sheetTheme: AgentSheetTheme? { get }
    /// The theme of the person's apps, for the widgets' contact sheet; nil when unknown.
    var appsTheme: RelayAppsTheme? { get }
    /// Presents a sheet over the whole window. The sheet answers once and then calls `onFinished`, after which the
    /// host removes what it presented; the host calls `dismissUnanswered()` if it takes the sheet away itself.
    func presentSheet(_ sheet: AgentSheetView)
}

/// Where the bots the person always allows are kept (Relay: the account's preferences).
@MainActor
public protocol AgentPermissionsStore: AnyObject {
    /// Reads the saved permissions once and calls `completion` with them (empty when none were saved).
    func loadPermissions(_ completion: @escaping @MainActor (RelayAgentBrowserPermissions) -> Void)
    /// Saves them (the session calls it only when they changed).
    func savePermissions(_ value: RelayAgentBrowserPermissions)
}
