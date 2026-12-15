import Foundation

/// A place in Relay the agent (ui_navigate) or a link (relay://go?...) takes the person to (docs/relay-agent-control.md,
/// "(b) Navigation"). One model for both, so a route the bot sends and the link it prints open the same screen.
///
/// Link form: `relay://go?to=<destination>&<field>=<value>...`, fields as in the JSON route. Pure: the executor that
/// opens it lives in TelegramUI.
public struct RelayRoute: Equatable {
    public enum Destination: String, CaseIterable {
        case chats, chat, thread, message, profile, settings, hub, apps, app, browser, search, folder, agent, back
    }

    public static let fieldNames = ["channel", "post", "user", "page", "setting", "app", "url", "query", "folder", "team"]

    public var to: Destination
    /// channel (id, ~name or @user), post (Mattermost post id), user (id or @username), page (settings page id),
    /// setting (a registry id), app, url, query, folder (id or title), team.
    public var fields: [String: String]

    public init(to: Destination, fields: [String: String] = [:]) {
        self.to = to
        self.fields = fields.filter { RelayRoute.fieldNames.contains($0.key) && !$0.value.isEmpty }
    }

    public subscript(_ field: String) -> String? {
        return self.fields[field]
    }

    public enum ParseError: Error, Equatable {
        case unknownDestination(String)
        case missingField(String)
        case badURL
    }

    /// The fields one of which a destination needs.
    public static func requiredFields(_ to: Destination) -> [String] {
        switch to {
        case .chat: return ["channel", "user", "query"]
        case .thread: return ["post", "query"]
        case .message: return ["post"]
        case .profile: return ["user"]
        case .app: return ["app"]
        case .browser: return ["url"]
        case .search: return ["query"]
        case .folder: return ["folder"]
        default: return []
        }
    }

    /// A route from the command's JSON (`{"to": "thread", "post": "..."}`); numbers and bools become strings.
    public static func parse(json: [String: Any]) -> Result<RelayRoute, ParseError> {
        let raw = (json["to"] as? String ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard let to = Destination(rawValue: raw) else {
            return .failure(.unknownDestination(raw))
        }
        var fields: [String: String] = [:]
        for name in fieldNames {
            guard let value = json[name] else { continue }
            let text: String
            switch value {
            case let s as String: text = s.trimmingCharacters(in: .whitespacesAndNewlines)
            case let n as NSNumber: text = n.stringValue
            default: continue
            }
            if !text.isEmpty {
                fields[name] = text
            }
        }
        return validated(RelayRoute(to: to, fields: fields))
    }

    /// A route from a relay://go link; nil when the URL is not one (another relay:// host is someone else's).
    public static func parse(url: URL) -> Result<RelayRoute, ParseError>? {
        guard url.scheme?.lowercased() == "relay", url.host?.lowercased() == "go" else {
            return nil
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failure(.badURL)
        }
        var json: [String: Any] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value {
                json[item.name] = value
            }
        }
        return parse(json: json)
    }

    private static func validated(_ route: RelayRoute) -> Result<RelayRoute, ParseError> {
        let needs = requiredFields(route.to)
        if !needs.isEmpty && !needs.contains(where: { route.fields[$0] != nil }) {
            return .failure(.missingField(needs.joined(separator: "|")))
        }
        if route.to == .browser, let url = route.fields["url"] {
            let lower = url.lowercased()
            if !(lower.hasPrefix("http://") || lower.hasPrefix("https://")) {
                return .failure(.missingField("url"))
            }
        }
        return .success(route)
    }

    /// The relay://go link for this route (fields in a fixed order, values percent-encoded strictly: "&", "=" and "+"
    /// inside a value must not split it).
    public var url: URL {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func enc(_ s: String) -> String {
            return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
        }
        var parts = ["to=" + self.to.rawValue]
        for name in RelayRoute.fieldNames {
            if let value = self.fields[name] {
                parts.append(name + "=" + enc(value))
            }
        }
        return URL(string: "relay://go?" + parts.joined(separator: "&"))!
    }

    public var json: [String: Any] {
        var out: [String: Any] = ["to": self.to.rawValue]
        for (k, v) in self.fields {
            out[k] = v
        }
        return out
    }
}
