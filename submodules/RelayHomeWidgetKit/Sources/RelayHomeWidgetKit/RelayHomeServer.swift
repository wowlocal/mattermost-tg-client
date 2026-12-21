import Foundation

/// The server's home cards (org.relaychat.browser 0.18.0, `GET /v1/home`; docs/relay-home-widgets.md, review decision
/// 5) as catalog items. Used by the app's writer and by the extension's own fetch, so both read the server alike.
public enum RelayHomeServer {
    public static let pluginPath = "/plugins/org.relaychat.browser"
    public static let listPath = "/v1/home"
    public static let changedEvent = "custom_org.relaychat.browser_home_changed"
    public static let feature = "home_widgets"

    /// The list's answer: the cards and the person's home revision (`if_rev`).
    public struct List: Equatable {
        public var rev: Int64
        public var items: [RelayHomeItem]
    }

    /// Decodes `{widgets: [view], rev}` for `account`.
    public static func decodeList(_ data: Data, account: String) -> List? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let views = (object["widgets"] as? [Any]) ?? []
        let items = views.compactMap { ($0 as? [String: Any]).flatMap { self.item(view: $0, account: account) } }
        return List(rev: self.int64(object["rev"]) ?? 0, items: items)
    }

    /// One card's view as an item; nil when it lacks its bot or slug.
    public static func item(view: [String: Any], account: String) -> RelayHomeItem? {
        guard let bot = view["bot"] as? String, !bot.isEmpty, let slug = view["slug"] as? String, !slug.isEmpty else {
            return nil
        }
        let displayName = (view["bot_display_name"] as? String) ?? ""
        let username = (view["bot_username"] as? String) ?? ""
        let botName = !displayName.isEmpty ? displayName : (!username.isEmpty ? username : bot)
        let title = ((view["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? slug
        var live = false
        var staleAfter = self.int64(view["stale_after"]).map { Int($0) }
        if let binding = view["live"] as? [String: Any] {
            live = true
            if staleAfter == nil, let every = self.int64(binding["every"]), every > 0 {
                staleAfter = Int(every * 2)
            }
        }
        let updatedAt = self.int64(view["updated_at"]) ?? self.int64(view["created_at"]) ?? 0
        return RelayHomeItem(
            key: RelayHomeKey.card(account: account, bot: bot, slug: slug),
            account: account,
            kind: .card,
            bot: bot,
            botName: botName,
            channelId: (view["channel_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            title: title,
            placement: "home",
            template: view["template"] as? String,
            fields: self.jsonText(view["fields"]),
            visual: self.jsonText(view["visual"]),
            link: self.jsonText(view["link"]),
            updatedAt: updatedAt,
            checkedAt: self.int64(view["checked_at"]),
            staleAfter: staleAfter,
            expiresAt: self.int64(view["expires_at"]).flatMap { $0 > 0 ? $0 : nil },
            live: live,
            slug: slug,
            dataRev: self.int64(view["data_rev"])
        )
    }

    static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.int64Value
        }
        if let text = value as? String {
            return Int64(text)
        }
        return nil
    }

    static func jsonText(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else {
            return nil
        }
        if let text = value as? String {
            return text
        }
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Requests (the extension's; the app goes through its own plugin transport)

    public enum FetchResult: Equatable {
        case list(List)
        /// 304: nothing changed since `if_rev`.
        case unchanged
        /// 401/403: the session is gone (signed out elsewhere, revoked).
        case unauthorized
        /// Anything else (network, 5xx, an older server without home widgets): keep what we have.
        case failed
    }

    public static func fetchList(session: URLSession, server: String, token: String, account: String, ifRev: Int64?, timeout: TimeInterval = 8) async -> FetchResult {
        var path = self.pluginPath + self.listPath
        if let ifRev {
            path += "?if_rev=\(ifRev)"
        }
        guard let url = URL(string: server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else {
            return .failed
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else {
            return .failed
        }
        switch http.statusCode {
        case 200:
            return self.decodeList(data, account: account).map { .list($0) } ?? .failed
        case 304:
            return .unchanged
        case 401, 403:
            return .unauthorized
        default:
            return .failed
        }
    }

    /// The answer to a scoreboard's ops: which ops the server took (applied now or before).
    public struct ActionAnswer: Equatable {
        public var done: Set<String>
        public var fields: String?
        public var updatedAt: Int64?
        public var dataRev: Int64?
    }

    public enum ActionResult: Equatable {
        case done(ActionAnswer)
        /// The card is gone or not a scoreboard any more: drop its ops.
        case rejected
        /// Network, 429, 5xx: keep the ops for later.
        case retry
    }

    /// The server takes at most this many ops in one request (`homeMaxOpsPerCall`).
    public static let maxOpsPerCall = 50

    /// `{ops: [{op_id, side, delta}]}` (a scoreboard), `{ops: [{op_id, row, key, set | add}]}` (a list card's row action).
    public static func opsBody(_ ops: [RelayHomeOverlay.Op]) -> Data? {
        let body: [String: Any] = ["ops": ops.map { op -> [String: Any] in
            if let row = op.row, let stateKey = op.stateKey {
                var out: [String: Any] = ["op_id": op.opId, "row": row, "key": stateKey]
                if let set = op.set {
                    switch set {
                    case let .bool(value):
                        out["set"] = value
                    case let .int(value):
                        out["set"] = value
                    }
                } else {
                    out["add"] = op.add ?? 0
                }
                return out
            }
            return ["op_id": op.opId, "side": op.side, "delta": op.delta]
        }]
        return try? JSONSerialization.data(withJSONObject: body)
    }

    public static func postOps(session: URLSession, server: String, token: String, bot: String, slug: String, ops: [RelayHomeOverlay.Op], timeout: TimeInterval = 1.5) async -> ActionResult {
        let path = self.pluginPath + "/v1/home/widgets/\(bot)/\(slug)/action"
        guard let url = URL(string: server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else {
            return .rejected
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = self.opsBody(ops)
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else {
            return .retry
        }
        return self.actionResult(status: http.statusCode, body: data)
    }

    public static func actionResult(status: Int, body: Data) -> ActionResult {
        switch status {
        case 200:
            let object = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:]
            let applied = (object["applied"] as? [String]) ?? []
            let duplicate = (object["duplicate"] as? [String]) ?? []
            return .done(ActionAnswer(done: Set(applied + duplicate), fields: self.jsonText(object["fields"]), updatedAt: self.int64(object["updated_at"]), dataRev: self.int64(object["data_rev"])))
        case 400, 404, 409:
            return .rejected
        default:
            return .retry
        }
    }
}
