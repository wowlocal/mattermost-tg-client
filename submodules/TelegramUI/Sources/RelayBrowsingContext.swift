import Foundation
import TelegramCore
import BrowserUI

/// Browsing context (`docs/relay-agent-browser.md`, "Browsing context"): what the person looked at in Relay, so a
/// bot they ask in its DM ("what's this?", "summarise it") knows. Kept per account on the device:
///
/// - a ring buffer of the pages they visited (the browser's address and title as they change), coalesced by origin
///   and path, with who drove (the person, or a bot through the agent browser);
/// - the text of the last few pages (`Snapshot`: the visible part and up to 8,000 characters of the whole page, and
///   what was selected), taken when the browser closes or is minimized and when the app resigns active; bots read it
///   only with the `page_text` command (never in the post);
/// - the bot app they used last;
/// - per DM, the signature of the context last attached there: a post carries the context only when it changed.
///
/// The post's descriptor (`props.relay_context`, 1–2 KB) is built on the Postbox queue while the post is built
/// (`MattermostSync.relayContextProvider`), so this is a locked store with no UIKit; the coordinator feeds it on the
/// main queue. "Clear Browsing History" (the browser's menu) empties all of it.
final class RelayBrowsingContext: @unchecked Sendable {
    struct Visit: Codable, Equatable {
        var url: String
        var title: String
        /// `web`, `instant` (Instant View), `document`.
        var kind: String
        /// Origin and path: visits of one page (another query, a fragment, a redirect back) coalesce into one.
        var key: String
        var firstAt: Double
        var lastAt: Double
        /// `person`, or `bot` while a bot's command drove the browser.
        var driver: String
        var bot: String?
    }

    struct Snapshot: Codable {
        var url: String
        var title: String
        var key: String
        var at: Double
        var viewport: String
        var text: String
        var selection: String?
        /// What made it: `minimize`, `close`, `background`, `page_text`.
        var reason: String
    }

    struct AppUse: Codable {
        var id: String
        var name: String
        var bot: String?
        var open: Bool
        var at: Double
    }

    private struct Saved: Codable {
        var visits: [Visit] = []
        var snapshots: [Snapshot] = []
        var app: AppUse?
        var attached: [String: String] = [:]
    }

    static let maxVisits = 30
    static let maxSnapshots = 6
    /// Pages and apps older than this when the person writes are left out.
    static let maxAge: Double = 6 * 3600 * 1000

    private static let registryLock = NSLock()
    private static var registry: [AccountRecordId: RelayBrowsingContext] = [:]

    static func forAccount(_ id: AccountRecordId) -> RelayBrowsingContext? {
        self.registryLock.lock()
        defer { self.registryLock.unlock() }
        return self.registry[id]
    }

    static func install(accountId: AccountRecordId, deviceId: String) -> RelayBrowsingContext {
        self.registryLock.lock()
        defer { self.registryLock.unlock() }
        if let existing = self.registry[accountId] {
            return existing
        }
        let context = RelayBrowsingContext(accountId: accountId, deviceId: deviceId)
        self.registry[accountId] = context
        return context
    }

    private let lock = NSLock()
    private let deviceId: String
    private let fileURL: URL?
    private let saveQueue = DispatchQueue(label: "relay.browsing-context.save")
    private var saved = Saved()
    /// The browser showing the newest visit, while it is alive (a weak load is safe on any thread).
    private weak var liveScreen: BrowserScreen?
    private var liveKey: String?
    /// `foreground`, `minimized`, `background` (another screen over it).
    private var liveState = "foreground"

    private init(accountId: AccountRecordId, deviceId: String) {
        self.deviceId = deviceId
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        if let directory = support?.appendingPathComponent("relay-browsing", isDirectory: true) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.fileURL = directory.appendingPathComponent("\(accountId.int64).json")
        } else {
            self.fileURL = nil
        }
        if let url = self.fileURL, let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(Saved.self, from: data) {
            self.saved = value
        }
    }

    static func now() -> Double {
        return (Date().timeIntervalSince1970 * 1000.0).rounded()
    }

    /// Origin and path, lowercased host, no query or fragment.
    static func key(_ urlString: String) -> String {
        guard let components = URLComponents(string: urlString), let host = components.host else {
            return urlString
        }
        var key = (components.scheme ?? "https").lowercased() + "://" + host.lowercased()
        if let port = components.port {
            key += ":\(port)"
        }
        let path = components.path
        key += path.isEmpty ? "/" : path
        return key
    }

    private func with<T>(_ f: (inout Saved) -> T, save: Bool = false) -> T {
        self.lock.lock()
        let value = f(&self.saved)
        let snapshot = save ? self.saved : nil
        self.lock.unlock()
        if let snapshot, let url = self.fileURL {
            self.saveQueue.async {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
            }
        }
        return value
    }

    // MARK: Feeding (main queue)

    /// The browser shows `url` (a new address or a new title). A visit of the same origin and path as the newest one
    /// updates it; a bot's driving is recorded as such.
    func recordVisit(url: String, title: String, kind: String, driver: String, bot: String?, screen: BrowserScreen) {
        let key = RelayBrowsingContext.key(url)
        let now = RelayBrowsingContext.now()
        let title = String(title.prefix(200))
        self.lock.lock()
        self.liveScreen = screen
        self.liveKey = key
        self.lock.unlock()
        self.with({ saved in
            if var last = saved.visits.last, last.key == key {
                last.url = url
                if !title.isEmpty {
                    last.title = title
                }
                last.kind = kind
                last.lastAt = now
                if driver == "bot" {
                    last.driver = driver
                    last.bot = bot
                }
                saved.visits[saved.visits.count - 1] = last
            } else {
                saved.visits.append(Visit(url: url, title: title, kind: kind, key: key, firstAt: now, lastAt: now, driver: driver, bot: bot))
                if saved.visits.count > RelayBrowsingContext.maxVisits {
                    saved.visits.removeFirst(saved.visits.count - RelayBrowsingContext.maxVisits)
                }
            }
        }, save: true)
    }

    /// Where the live browser is now: `foreground`, `minimized`, `background`; `closed` lets it go.
    func setLiveState(_ state: String, screen: BrowserScreen) {
        self.lock.lock()
        defer { self.lock.unlock() }
        if state == "closed" {
            if self.liveScreen === screen {
                self.liveScreen = nil
            }
            return
        }
        if self.liveScreen === screen || self.liveScreen == nil {
            self.liveScreen = screen
            self.liveState = state
            if let page = screen.relayPage {
                self.liveKey = RelayBrowsingContext.key(page.url)
            }
        }
    }

    func touchLastVisit(key: String) {
        let now = RelayBrowsingContext.now()
        self.with({ saved in
            if let index = saved.visits.lastIndex(where: { $0.key == key }) {
                saved.visits[index].lastAt = now
            }
        }, save: true)
    }

    func addSnapshot(_ snapshot: Snapshot) {
        self.with({ saved in
            saved.snapshots.removeAll { $0.key == snapshot.key }
            saved.snapshots.append(snapshot)
            if saved.snapshots.count > RelayBrowsingContext.maxSnapshots {
                saved.snapshots.removeFirst(saved.snapshots.count - RelayBrowsingContext.maxSnapshots)
            }
        }, save: true)
    }

    func recordApp(id: String, name: String, bot: String?, open: Bool) {
        let now = RelayBrowsingContext.now()
        self.with({ saved in
            saved.app = AppUse(id: id, name: name, bot: bot, open: open, at: now)
        }, save: true)
    }

    /// Clear Browsing History: the visits, the kept page texts, the app, and what each DM was told (so nothing of the
    /// old browsing is sent again).
    func clear() {
        self.lock.lock()
        self.liveScreen = nil
        self.liveKey = nil
        self.lock.unlock()
        self.with({ saved in
            saved = Saved()
        }, save: true)
    }

    // MARK: Reading (any queue)

    func snapshot(forKey key: String?) -> Snapshot? {
        return self.with { saved in
            if let key {
                return saved.snapshots.last(where: { $0.key == key })
            }
            return saved.snapshots.last
        }
    }

    func visit(forKey key: String) -> Visit? {
        return self.with { saved in saved.visits.last(where: { $0.key == key }) }
    }

    var visits: [Visit] {
        return self.with { $0.visits }
    }

    /// The descriptor for a post in `channelId` (a DM with a bot): JSON, or nil when there is nothing to say or it
    /// is what that DM was told last (`peek` reads it without counting it as told).
    func descriptor(channelId: String, peek: Bool = false) -> Data? {
        let now = RelayBrowsingContext.now()
        self.lock.lock()
        let live = self.liveScreen != nil
        let liveKey = self.liveKey
        let liveState = self.liveState
        let saved = self.saved
        self.lock.unlock()

        var object: [String: Any] = ["v": 1, "sent_at": now, "device_id": self.deviceId]
        var signature: [String] = []
        let visits = saved.visits.filter { now - $0.lastAt < RelayBrowsingContext.maxAge }
        if let current = visits.last {
            var page: [String: Any] = [
                "url": String(current.url.prefix(500)),
                "title": RelayBrowsingContext.oneLine(current.title, 80),
                "at": current.lastAt,
                "state": live && liveKey == current.key ? liveState : "closed",
                "driver": current.driver
            ]
            if current.kind != "web" {
                page["kind"] = current.kind
            }
            if let bot = current.bot, current.driver == "bot" {
                page["bot"] = bot
            }
            var selection = ""
            if let snapshot = saved.snapshots.last(where: { $0.key == current.key }), snapshot.at >= current.firstAt, let text = snapshot.selection {
                selection = RelayBrowsingContext.oneLine(text, 500)
                if !selection.isEmpty {
                    page["selection"] = selection
                }
            }
            object["page"] = page
            signature.append("page:\(current.url)|\(page["title"] ?? "")|\(selection)")
            var recent: [[String: Any]] = []
            var seen: Set<String> = [current.key]
            for visit in visits.dropLast().reversed() where !seen.contains(visit.key) {
                seen.insert(visit.key)
                recent.append(["url": String(visit.url.prefix(300)), "title": RelayBrowsingContext.oneLine(visit.title, 60), "at": visit.lastAt])
                signature.append("recent:\(visit.key)")
                if recent.count == 4 {
                    break
                }
            }
            if !recent.isEmpty {
                object["recent"] = recent
            }
        }
        if let app = saved.app, now - app.at < RelayBrowsingContext.maxAge {
            var entry: [String: Any] = ["id": app.id, "name": RelayBrowsingContext.oneLine(app.name, 60), "open": app.open, "at": app.at]
            if let bot = app.bot {
                entry["bot"] = bot
            }
            object["app"] = entry
            // Each use of an app is news: its time counts.
            signature.append("app:\(app.id):\(app.open):\(Int64(app.at))")
        }
        guard !signature.isEmpty else {
            return nil
        }
        // Keep it within ~2 KB: drop the oldest recent pages first.
        var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        while let current = data, current.count > 2048, var recent = object["recent"] as? [[String: Any]], !recent.isEmpty {
            recent.removeLast()
            object["recent"] = recent.isEmpty ? nil : recent
            data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        let joined = signature.joined(separator: "\n")
        if peek {
            return data
        }
        let alreadyTold: Bool = self.with({ saved in
            if saved.attached[channelId] == joined {
                return true
            }
            saved.attached[channelId] = joined
            return false
        }, save: true)
        return alreadyTold ? nil : data
    }

    static func oneLine(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return line.count <= limit ? line : String(line.prefix(limit - 1)) + "…"
    }

    func debugState() -> [String: Any] {
        let saved = self.with { $0 }
        self.lock.lock()
        let live = self.liveScreen != nil
        let liveKey = self.liveKey ?? ""
        let liveState = self.liveState
        self.lock.unlock()
        var state: [String: Any] = [
            "visits": saved.visits.map { ["url": $0.url, "title": $0.title, "kind": $0.kind, "driver": $0.driver, "bot": $0.bot ?? "", "firstAt": $0.firstAt, "lastAt": $0.lastAt] },
            "snapshots": saved.snapshots.map { ["url": $0.url, "at": $0.at, "reason": $0.reason, "chars": $0.text.count, "viewportChars": $0.viewport.count, "selection": $0.selection ?? ""] },
            "attached": saved.attached,
            "live": live,
            "liveKey": liveKey,
            "liveState": liveState
        ]
        if let app = saved.app {
            state["app"] = ["id": app.id, "name": app.name, "open": app.open, "at": app.at, "bot": app.bot ?? ""]
        }
        if let data = self.descriptor(channelId: "", peek: true), let object = try? JSONSerialization.jsonObject(with: data) {
            state["descriptor"] = object
            state["descriptorBytes"] = data.count
        }
        return state
    }
}
