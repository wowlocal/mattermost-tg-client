import Foundation

/// The per-app log of the native helpers (docs/relay-agent-browser.md, "Debugging an app's data refresh"): the last
/// `limit` outcomes of `relay.fetch` and `relay.browse`, and the lines the app writes with `relay.log`, so its bot can
/// read why a refresh failed on the phone (`app_log`) without asking the person to tap anything.
///
/// What an entry may hold is deliberately narrow: a URL keeps its scheme, host and path only (a query or a fragment can
/// carry a token, also inside a message), and nothing from headers or cookies is ever recorded. Kept in memory per app
/// and written to `<directory>/<app>/native/log.json` (a folder of its own: the app's top level is its version files,
/// which an update prunes), so it survives a relaunch and an update and goes with the app.
@MainActor
public final class RelayAppActivityLog {
    public struct Entry: Equatable {
        public var at: Int64
        public var kind: String
        public var origin: String
        public var url: String?
        public var status: Int?
        public var code: String
        public var ms: Int?
        public var blockers: [String]?
        public var title: String?
        public var message: String?
        public var session: String?
        public var text: String?
        public var level: String?

        public init(at: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0), kind: String, origin: String, url: String? = nil, status: Int? = nil, code: String, ms: Int? = nil, blockers: [String]? = nil, title: String? = nil, message: String? = nil, session: String? = nil, text: String? = nil, level: String? = nil) {
            self.at = at
            self.kind = kind
            self.origin = origin
            self.url = url.map(RelayAppActivityLog.redact)
            self.status = status
            self.code = String(code.prefix(40))
            self.ms = ms
            self.blockers = blockers.flatMap { $0.isEmpty ? nil : Array($0.prefix(8)) }
            self.title = title.flatMap { $0.isEmpty ? nil : RelayAppActivityLog.clip($0, 80) }
            self.message = message.flatMap { $0.isEmpty ? nil : RelayAppActivityLog.clip(RelayAppActivityLog.redactURLs(in: $0), 200) }
            self.session = session
            self.text = text.map { RelayAppActivityLog.clip($0, 500) }
            self.level = level
        }

        public var json: [String: Any] {
            var object: [String: Any] = ["at": self.at, "kind": self.kind, "origin": self.origin, "code": self.code]
            object["url"] = self.url
            object["status"] = self.status
            object["ms"] = self.ms
            object["blockers"] = self.blockers
            object["title"] = self.title
            object["message"] = self.message
            object["session"] = self.session
            object["text"] = self.text
            object["level"] = self.level
            return object
        }

        init?(json object: [String: Any]) {
            guard let kind = object["kind"] as? String, let origin = object["origin"] as? String, let code = object["code"] as? String else {
                return nil
            }
            self.init(at: (object["at"] as? NSNumber)?.int64Value ?? 0, kind: kind, origin: origin, url: object["url"] as? String, status: (object["status"] as? NSNumber)?.intValue, code: code, ms: (object["ms"] as? NSNumber)?.intValue, blockers: object["blockers"] as? [String], title: object["title"] as? String, message: object["message"] as? String, session: object["session"] as? String, text: object["text"] as? String, level: object["level"] as? String)
        }
    }

    public nonisolated static let limit = 50

    /// Before an app's log is read: whoever keeps lines elsewhere adds them (the Telegram runtime's refused links).
    var willRead: ((_ app: String) -> Void)?

    /// Where the files go (`<directory>/<app>/native-log.json`); nil keeps the log in memory only.
    public var directory: URL?
    private var entries: [String: [Entry]] = [:]

    public init(directory: URL? = nil) {
        self.directory = directory
    }

    /// A URL as the log keeps it: scheme, host, port and path; never its query, fragment or user info.
    public nonisolated static func redact(_ raw: String) -> String {
        guard var components = URLComponents(string: raw), components.host != nil else {
            return String(raw.split(separator: "?", maxSplits: 1).first?.split(separator: "#", maxSplits: 1).first ?? "").prefix(300).description
        }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return String((components.string ?? raw).prefix(300))
    }

    /// `text` with every http(s) URL in it redacted (`redact`): an error message can quote the address it failed on.
    public nonisolated static func redactURLs(in text: String) -> String {
        guard text.contains("http"), let regex = try? NSRegularExpression(pattern: "https?://[^\\s\"'<>]+", options: [.caseInsensitive]) else {
            return text
        }
        var out = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            out.replaceSubrange(range, with: RelayAppActivityLog.redact(String(out[range])))
        }
        return out
    }

    nonisolated static func clip(_ text: String, _ count: Int) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ")
        return single.count <= count ? single : String(single.prefix(count - 1)) + "…"
    }

    public func append(_ entry: Entry, app: String) {
        var list = self.load(app)
        list.append(entry)
        if list.count > RelayAppActivityLog.limit {
            list.removeFirst(list.count - RelayAppActivityLog.limit)
        }
        self.entries[app] = list
        self.save(app, list)
    }

    /// The last `last` entries, oldest first.
    public func entries(app: String, last: Int = RelayAppActivityLog.limit) -> [Entry] {
        self.willRead?(app)
        return Array(self.load(app).suffix(max(0, last)))
    }

    /// The entries made at or after `since` (ms since 1970), oldest first.
    public func entries(app: String, since: Int64) -> [Entry] {
        self.willRead?(app)
        return self.load(app).filter { $0.at >= since }
    }

    public func clear(app: String) {
        self.entries[app] = []
        if let file = self.file(app) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func file(_ app: String) -> URL? {
        guard let directory = self.directory, !app.isEmpty, !app.contains("/"), !app.hasPrefix(".") else {
            return nil
        }
        return directory.appendingPathComponent(app, isDirectory: true).appendingPathComponent("native", isDirectory: true).appendingPathComponent("log.json")
    }

    private func load(_ app: String) -> [Entry] {
        if let cached = self.entries[app] {
            return cached
        }
        var list: [Entry] = []
        if let file = self.file(app), let data = try? Data(contentsOf: file), let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            list = array.compactMap { Entry(json: $0) }.suffix(RelayAppActivityLog.limit).map { $0 }
        }
        self.entries[app] = list
        return list
    }

    private func save(_ app: String, _ list: [Entry]) {
        guard let file = self.file(app) else {
            return
        }
        // The app's folder exists only for apps the device has (a debug run without an app is kept in memory).
        let appFolder = file.deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: appFolder.path) else {
            return
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: list.map { $0.json }) {
            try? data.write(to: file, options: .atomic)
        }
    }
}
