import Foundation

/// How a link a bot put in a widget opens (docs/relay-inline-widgets.md, "Links"; the plugin's `links.py` is the
/// other half): in Relay's in-app browser by default, the external browser or another app only when the bot opted in.
/// Telegram-free: the decision lives here, the opening in Relay's adapter (`RelayLinkOpener`).
public enum RelayLinkOpen: String, Equatable, CaseIterable {
    /// Relay's in-app browser, the one the person browses with (never an app that claims the site, never the agent's
    /// hidden page). Also what a missing or unknown value means.
    case inApp = "in_app"
    /// The system browser.
    case external
    /// A deep link or universal link into another app: an https one no app takes opens in the in-app browser, a custom
    /// scheme no app handles shows the "can't open" error.
    case app

    /// The fragment component that carries the mode through a widget runtime that passes only a URL:
    /// `#relay-open=<mode>`, or `&relay-open=<mode>` at the end of a fragment the URL has.
    public static let markerPrefix = "relay-open="

    /// An `open` value: nil when absent, `.inApp` for anything unknown.
    public init?(value: Any?) {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else {
            return nil
        }
        self = RelayLinkOpen(rawValue: text) ?? .inApp
    }

    /// The URL without its marker, and the marked mode (nil when there is none; `.inApp` for an unknown value, which is
    /// stripped all the same). The site never sees the marker.
    public static func split(_ url: String) -> (url: String, open: RelayLinkOpen?) {
        guard let hash = url.firstIndex(of: "#") else {
            return (url, nil)
        }
        let head = String(url[..<hash])
        let fragment = url[url.index(after: hash)...]
        var parts = fragment.split(separator: "&", omittingEmptySubsequences: false)
        guard let last = parts.last, last.hasPrefix(self.markerPrefix) else {
            return (url, nil)
        }
        let value = String(last.dropFirst(self.markerPrefix.count))
        parts.removeLast()
        let rest = parts.joined(separator: "&")
        return (rest.isEmpty ? head : head + "#" + rest, RelayLinkOpen(rawValue: value) ?? .inApp)
    }

    /// `url` carrying `open` (the in-app default adds nothing; an earlier marker is replaced).
    public static func marked(_ url: String, open: RelayLinkOpen?) -> String {
        let base = self.split(url).url
        guard let open, open != .inApp else {
            return base
        }
        guard base.contains("#") else {
            return base + "#" + self.markerPrefix + open.rawValue
        }
        return base + (base.hasSuffix("#") ? "" : "&") + self.markerPrefix + open.rawValue
    }

    /// Schemes a widget, a card or an app may never open: they run code or read local data in the client.
    public static let refusedSchemes: Set<String> = ["javascript", "data", "file", "about", "blob", "vbscript", "content", "intent", "ftp", "ws", "wss"]
    /// Relay's own links (handled inside the app by Telegram's URL opener: agent control, home widgets, servers).
    public static let relaySchemes: Set<String> = ["relay", "mattermost"]

    /// What to do with a link. `url` is the address to open (without the marker).
    public enum Action: Equatable {
        /// Relay's in-app browser.
        case inAppBrowser(url: String)
        /// The system browser (the person's default browser).
        case systemBrowser(url: String)
        /// Another app by its universal link; when none takes it, the in-app browser.
        case universalLink(url: String)
        /// A custom scheme, or tel:/mailto:/maps: (the system's handling); the "can't open" error when nothing handles
        /// it and `reportFailure`.
        case system(url: String, reportFailure: Bool)
        /// Relay's own link (relay://, mattermost://): Telegram's opener routes it inside the app.
        case relay(url: String)
        /// Nothing: an empty URL or a refused scheme.
        case refuse
    }

    /// The action for `rawURL` (which may carry a marker) opened with `explicit` (a card's `open` field), else the
    /// marker, else in-app.
    public static func action(for rawURL: String, explicit: RelayLinkOpen? = nil) -> Action {
        let (written, marked) = self.split(rawURL.trimmingCharacters(in: .whitespacesAndNewlines))
        let open = explicit ?? marked ?? .inApp
        guard let parsed = self.parse(written), let scheme = parsed.scheme?.lowercased(), !scheme.isEmpty else {
            return .refuse
        }
        let url = parsed.absoluteString
        if self.refusedSchemes.contains(scheme) {
            return .refuse
        }
        if self.relaySchemes.contains(scheme) {
            return .relay(url: url)
        }
        guard scheme == "http" || scheme == "https" else {
            // tel:, mailto:, maps:, an app's own scheme: the system, as Telegram does.
            return .system(url: url, reportFailure: open == .app)
        }
        switch open {
        case .inApp:
            return .inAppBrowser(url: url)
        case .external:
            return .systemBrowser(url: url)
        case .app:
            return .universalLink(url: url)
        }
    }

    /// A URL as written, or with its non-ASCII characters and spaces percent-encoded (iOS 15–16 refuse those, iOS 17
    /// encodes them itself); nil when it still does not parse.
    static func parse(_ text: String) -> URL? {
        if let url = URL(string: text), url.scheme != nil {
            return url
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: "#")
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed), let url = URL(string: encoded), url.scheme != nil else {
            return nil
        }
        return url
    }

    /// The address to show the person before opening (the confirmation of a widget's link): without the marker.
    public static func displayed(_ url: String) -> String {
        return self.split(url).url
    }
}
