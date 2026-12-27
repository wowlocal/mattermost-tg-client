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
    /// `chat_widget_snapshot {post_id, theme?, width?}`: a Telegram-format chat widget booted offscreen and drawn into
    /// a picture (docs/relay-widget-snapshot.md). Only a host with the widget runtime says it runs them.
    var runsChatWidgetSnapshots: Bool { get }
    func chatWidgetSnapshot(_ command: AgentBrowserCommand) async -> AgentBrowserResult
    /// Agent control (docs/relay-agent-control.md): `ui_settings_list/get/set`, `ui_navigate`, `ui_screen` act on the
    /// app itself, not on a page. Only a host that runs them says so (the ack's `app_control` feature).
    var runsAgentControl: Bool { get }
    func agentControl(_ command: AgentBrowserCommand) async -> AgentBrowserResult
}

extension AgentSessionScreens {
    public func widgetReport(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        return .failure("unknown_action", "this client does not run Telegram-format widgets")
    }

    public var runsChatWidgetSnapshots: Bool {
        return false
    }

    public func chatWidgetSnapshot(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        return .failure("unsupported", "this client does not run Telegram-format widgets")
    }

    public var runsAgentControl: Bool {
        return false
    }

    public func agentControl(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        return .failure("unsupported", "this client has no agent control")
    }
}

/// The agent's own pages offscreen (docs/relay-agent-offscreen.md, "The stage"): a host that can make a browser page
/// without showing it, show that same page when the person watches, and take it back. A host without them (the
/// defaults) keeps the old behaviour: the agent's browser is shown full height.
@MainActor
public protocol AgentOffscreenScreens: AnyObject {
    /// Makes a browser page at `url` that is not shown: its view goes on `stage` in this same turn (the host lays it
    /// out at the stage's size and keeps the page alive until `closeOffscreen` or the page closes itself). Nil when
    /// none can be made.
    func makeOffscreenBrowser(url: URL, stage: AgentOffscreenStage) -> AgentPageHost?
    /// Shows a staged page as the host shows its browser (Relay: pushes the same `BrowserScreen`; the Lab: presents
    /// its browser): the page leaves the stage without reloading. False when it cannot be shown now.
    func watch(_ page: AgentPageHost, stage: AgentOffscreenStage) -> Bool
    /// Takes a watched page off the screen and back onto the stage, without closing it.
    func unwatch(_ page: AgentPageHost, stage: AgentOffscreenStage)
    /// The page is shown to the person now (watched).
    func isWatched(_ page: AgentPageHost) -> Bool
    /// Closes an agent page, staged, watched or on its way back to the stage (the bot's `close`, Stop and Close, an
    /// idle page, an account switch): off the stage, its page stopped, and the host's close event sent as for a ✕.
    func closeAgentPage(_ page: AgentPageHost, stage: AgentOffscreenStage)
    /// The page is on its way from the person's screen back to the stage (an unwatch's animation): neither watched nor
    /// staged for a moment, but alive. A command in that moment waits for it rather than lose it.
    func isInTransit(_ page: AgentPageHost) -> Bool
    /// Stop while the person watches the page: it stays on their screen as their own browser, and the host stops
    /// counting it as the agent's (it is no longer watched, staged or headless).
    func releaseAgentPage(_ page: AgentPageHost)
    /// The person has the page (a hand-over, Take over), or the bot has it back: the host lifts or restores what it
    /// refuses on an agent's page (the share sheet, passkeys, payments, the clipboard).
    func setPersonHasPage(_ page: AgentPageHost, _ value: Bool)
    /// The address the person's own browser shows (open or minimized), if any: `open` without a URL starts there, and
    /// `no_browser` names it.
    var personBrowserURL: URL? { get }
    /// The address of the person's own browser page while it is on screen (not minimized, not under another screen):
    /// a cloud-first start leaves that site to the phone (docs/relay-cloud-first.md, review #7).
    var personBrowserOnScreenURL: URL? { get }
    /// What the page raised while offscreen since the last call (JS dialogs answered, links not followed, prompts
    /// refused): the agent's next result carries them once (`dialogs`). A line may start with a code in brackets
    /// (`[file_input_blocked] …`, `[page_crashed] …`): the result then fails with that code.
    func takeDialogs(_ page: AgentPageHost) -> [String]
}

extension AgentOffscreenScreens {
    public func takeDialogs(_ page: AgentPageHost) -> [String] {
        return []
    }

    public var personBrowserOnScreenURL: URL? {
        return nil
    }

    public func isInTransit(_ page: AgentPageHost) -> Bool {
        return false
    }

    public func releaseAgentPage(_ page: AgentPageHost) {
    }

    public func setPersonHasPage(_ page: AgentPageHost, _ value: Bool) {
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
    /// Shows the bot's permission question as the platform's alert (Relay: Telegram's, docs/relay-consent-alert.md).
    /// The host sets the alert's `onTextChanged` and `onClose`, calls `answer(_:)` for its buttons and `.deny` when it
    /// goes without one (a tap outside, Esc). False: nothing can be shown now (the question is answered no).
    func presentConsentAlert(_ alert: AgentConsentAlert) -> Bool
}

/// The bot's permission question as an alert: a title, a text (Telegram's markdown: the bot's name in `**`), and the
/// three answers, «Разрешить» (the default), «Разрешить всегда» and «Отмена», stacked. It answers once.
@MainActor
public final class AgentConsentAlert {
    public let title: String
    public private(set) var text: String
    public let allowTitle: String
    public let alwaysAllowTitle: String
    public let cancelTitle: String
    /// Set by the session: the person's answer.
    var onAnswer: ((RelayAgentConsentAnswer) -> Void)?
    /// Set by the host: the text changed (another command of the same bot waits on the question).
    public var onTextChanged: ((String) -> Void)?
    /// Set by the host: the session takes the question away (answered elsewhere, its deadline, Stop).
    public var onClose: (() -> Void)?
    public private(set) var isClosed = false

    public init(title: String, text: String, allowTitle: String, alwaysAllowTitle: String, cancelTitle: String) {
        self.title = title
        self.text = text
        self.allowTitle = allowTitle
        self.alwaysAllowTitle = alwaysAllowTitle
        self.cancelTitle = cancelTitle
    }

    /// The person's answer through the host's alert (a button; `.deny` when it went without one). Once.
    public func answer(_ answer: RelayAgentConsentAnswer) {
        guard !self.isClosed else {
            return
        }
        self.isClosed = true
        self.onAnswer?(answer)
    }

    func update(text: String) {
        guard text != self.text, !self.isClosed else {
            return
        }
        self.text = text
        self.onTextChanged?(text)
    }

    /// The session takes it away: the host's alert goes, and nothing is answered through it any more.
    func close() {
        guard !self.isClosed else {
            return
        }
        self.isClosed = true
        self.onClose?()
    }

    /// The DEBUG state's line: what the person reads and the buttons.
    public var debugText: String {
        return "\(self.title) — \(self.text) [\(self.allowTitle)] [\(self.alwaysAllowTitle)] [\(self.cancelTitle)]"
    }
}

/// The agent's presence while its page is offscreen (docs/relay-agent-offscreen.md, "The chip, the cards and the
/// request card"): the host shows the overlay above its screens, lets touches through it, and tells it the geometry.
@MainActor
public protocol AgentPresenceHosting: AnyObject {
    /// Shows `overlay` (a full-screen passthrough view) above everything the person uses; again while shown is fine.
    func showPresence(_ overlay: AgentPresenceOverlay)
    func hidePresence(_ overlay: AgentPresenceOverlay)
    /// A local notification while Relay is in the background: the bot needs the person. `id` replaces an earlier one.
    func notifyPerson(id: String, title: String, body: String)
    /// Takes the notification back (the person opened the page, the request ended).
    func withdrawNotification(id: String)
    /// The bot's picture for the request card, if the host has one.
    func botAvatar(botUserId: String) async -> UIImage?
    /// The chip's resting place, remembered per device.
    var chipPlace: (leading: Bool, heightShare: CGFloat)? { get set }
    /// The same notification with what its tap needs (`relayAgentAccount`, `relayAgentTask`: the account and the task
    /// key, docs/relay-agent-tasks.md "Attention"): the host's response handler watches that task.
    func notifyPerson(id: String, title: String, body: String, userInfo: [String: String])
}

extension AgentPresenceHosting {
    public func notifyPerson(id: String, title: String, body: String, userInfo: [String: String]) {
        self.notifyPerson(id: id, title: title, body: body)
    }
}

/// Where the bots the person always allows are kept (Relay: the account's preferences).
@MainActor
public protocol AgentPermissionsStore: AnyObject {
    /// Reads the saved permissions once and calls `completion` with them (empty when none were saved).
    func loadPermissions(_ completion: @escaping @MainActor (RelayAgentBrowserPermissions) -> Void)
    /// Saves them (the session calls it only when they changed).
    func savePermissions(_ value: RelayAgentBrowserPermissions)
}
