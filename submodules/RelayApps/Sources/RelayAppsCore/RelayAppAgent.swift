import Foundation
import UIKit
import CryptoKit

/// `relay.agent` (docs/relay-agent-browser.md, "relay.agent"): a bot app calling its bot, through the
/// org.relaychat.browser plugin, which keeps each call for a worker in the bot's Hermes.
///
/// - `tools`, `call`, `ask`: `POST /v2/app-calls?wait=20` with a UUID minted here, then `GET /v2/app-calls/{id}?wait=20`
///   until it ends; a network or server failure repeats the same request (the id never runs a call twice). The page
///   reaches it through its scheme handler (`POST /__relay/agent`); WebKit's `stop` (the page went away, an
///   `AbortSignal`) cancels the task and, unless the call writes `into` the app's data (which must land even after the
///   page is gone), cancels the call if no worker took it yet.
/// - A result cache (`maxAge`, per account on disk): the same call within maxAge answers from it (`cached: true`).
/// - `tell`: written to the per-account outbox first and answered at once; the outbox is sent on launch, on foreground,
///   on the WebSocket's hello (the same moments the apps pull) and, in a background task, when the app goes to the
///   background. Each tell keeps its id, so a replay after a relaunch is never delivered twice.
/// - Presence: on those same moments `POST /v2/presence` settles the bots' "wake me when Relay is open" records.
/// - `status`: the plugin answers whether the bot's worker polls, without asking the bot.
///
/// The agent route is not one of the native helpers (`RelayAppNative`): a widget's ready gate that waits for the
/// page's fetches and browses never waits for an agent call (an ask can take seconds; `into` delivers it later).
@MainActor
public final class RelayAppAgent {
    struct OutboxItem: Codable {
        var id: String
        var app: String
        var event: String
        /// The event's data as JSON (nil: none).
        var data: Data?
        var sentAt: Int64
        var attempts: Int
    }

    struct CacheEntry: Codable {
        var at: Double
        var answer: Data
    }

    static let maxCacheEntries = 120
    static let maxCachedAnswer = 256 * 1024
    static let outboxLimit = 500
    static let tellLifetime: TimeInterval = 24 * 3600

    private let transport: RelayPluginTransport
    private let directory: URL
    private var outbox: [OutboxItem] = []
    private var cache: [String: CacheEntry] = [:]
    private var flushing = false
    private var flushAgain = false
    private var backgroundObserver: NSObjectProtocol?
    /// DEBUG: tells stay in the outbox and are not sent (the outbox test: terminate Relay before the send lands).
    public var holdOutbox = false
    private(set) var log: [String] = []
    private(set) var stats: [String: Int] = [:]
    private var lastPresence: [String: Any] = [:]
    /// App tasks (`RelayAppTasks.swift`): what the app asks of the host (open a task, the purchase question), and the
    /// person's purchase choices this device knows (app id → automatic), saved with the outbox.
    public weak var taskHost: RelayAppTaskHost?
    var taskPolicies: [String: Bool] = [:]

    init(transport: RelayPluginTransport, directory: URL) {
        self.transport = transport
        self.directory = directory
        if let raw = try? Data(contentsOf: self.outboxFile), let items = try? JSONDecoder().decode([OutboxItem].self, from: raw) {
            self.outbox = items
        }
        if let raw = try? Data(contentsOf: self.cacheFile), let entries = try? JSONDecoder().decode([String: CacheEntry].self, from: raw) {
            self.cache = entries
        }
        if let raw = try? Data(contentsOf: self.taskPoliciesFile), let policies = try? JSONDecoder().decode([String: Bool].self, from: raw) {
            self.taskPolicies = policies
        }
        self.backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushInBackground()
            }
        }
    }

    private var outboxFile: URL {
        return self.directory.appendingPathComponent("agent-outbox.json")
    }

    var taskPoliciesFile: URL {
        return self.directory.appendingPathComponent("task-policies.json")
    }

    private var cacheFile: URL {
        return self.directory.appendingPathComponent("agent-cache.json")
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 80 {
            self.log.removeFirst(self.log.count - 80)
        }
    }

    private func count(_ key: String) {
        self.stats[key, default: 0] += 1
    }

    func request(_ method: String, _ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 30.0) async -> (status: Int, object: [String: Any])? {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        guard let response = await self.transport.request(method: method, path: path, body: data, timeout: timeout) else {
            return nil
        }
        let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        return (response.status, object)
    }

    // MARK: The page's requests

    /// Answers `POST /__relay/agent` of app `appId`: `{op: tools|call|ask|tell|status, …}` → `{ok, value, …}` or
    /// `{ok: false, error, detail}`.
    func respond(appId: String, request: URLRequest) async -> RelayAppPage.Response {
        guard request.httpMethod?.uppercased() == "POST", let body = RelayAppNative.body(of: request),
              let descriptor = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let op = descriptor["op"] as? String else {
            return RelayAppNative.failure(400, "bad_args", "relay.agent: the bridge sent no operation")
        }
        switch op {
        case "status":
            return await self.status(appId: appId)
        case "tell":
            return self.tell(appId: appId, descriptor: descriptor)
        case "tools", "call", "ask":
            return await self.call(appId: appId, kind: op, descriptor: descriptor)
        case "task", "task_status", "task_list", "task_cancel", "task_open", "task_policy":
            return await self.task(appId: appId, op: op, descriptor: descriptor)
        default:
            return RelayAppNative.failure(400, "bad_args", "relay.agent: unknown operation \(op)")
        }
    }

    private func status(appId: String) async -> RelayAppPage.Response {
        guard let response = await self.request("GET", "v2/app-calls/status?app_id=\(appId)", timeout: 10.0) else {
            return RelayAppNative.json(200, ["ok": true, "value": ["agent": "unknown", "online": false, "reachable": false, "detail": "Relay could not reach the server"]])
        }
        guard response.status == 200 else {
            return RelayAppNative.failure(response.status, response.object["error"] as? String ?? "failed", response.object["detail"] as? String ?? "status failed")
        }
        var value = response.object
        value["ok"] = nil
        value["reachable"] = true
        return RelayAppNative.json(200, ["ok": true, "value": value])
    }

    private func call(appId: String, kind: String, descriptor: [String: Any]) async -> RelayAppPage.Response {
        let started = Date()
        var body: [String: Any] = ["app_id": appId, "kind": kind, "sent_at": Int64(Date().timeIntervalSince1970 * 1000)]
        switch kind {
        case "tools":
            if let name = descriptor["name"] as? String, !name.isEmpty {
                body["name"] = name
            }
        case "call":
            guard let name = descriptor["name"] as? String, !name.isEmpty else {
                return RelayAppNative.failure(400, "bad_args", "relay.agent.call(name, args): name is the tool's name")
            }
            body["name"] = name
            body["args"] = descriptor["args"] ?? [String: Any]()
        default:
            guard let text = descriptor["text"] as? String, !text.isEmpty else {
                return RelayAppNative.failure(400, "bad_args", "relay.agent.ask(text, opts): text is required")
            }
            body["text"] = text
            if let data = descriptor["data"], !(data is NSNull) {
                body["data"] = data
            }
            if let schema = descriptor["schema"] as? [String: Any] {
                body["schema"] = schema
            }
        }
        let into = (descriptor["into"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let into {
            body["into"] = into
        }
        let timeoutMs = (descriptor["timeout"] as? NSNumber)?.intValue ?? 0
        if timeoutMs > 0 {
            body["timeout_ms"] = timeoutMs
        }
        guard JSONSerialization.isValidJSONObject(body) else {
            return RelayAppNative.failure(400, "bad_args", "relay.agent: args, data and schema must be JSON")
        }
        // The result cache: the same call (op, tool or text, args, data, schema) within maxAge.
        let maxAge = (descriptor["maxAge"] as? NSNumber)?.doubleValue ?? 0.0
        var cacheKey: String?
        if maxAge > 0 {
            var keyed = body
            keyed["sent_at"] = nil
            keyed["timeout_ms"] = nil
            if let raw = try? JSONSerialization.data(withJSONObject: keyed, options: [.sortedKeys]) {
                cacheKey = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
            }
            if let key = cacheKey, let entry = self.cache[key], Date().timeIntervalSince1970 * 1000 - entry.at <= maxAge,
               var answer = (try? JSONSerialization.jsonObject(with: entry.answer)) as? [String: Any] {
                answer["cached"] = true
                answer["age_ms"] = Int(Date().timeIntervalSince1970 * 1000 - entry.at)
                self.count("cached")
                self.note("\(kind) \(appId) \(body["name"] as? String ?? ""): from the cache, \(answer["age_ms"] ?? 0) ms old")
                return RelayAppNative.json(200, answer)
            }
        }
        let id = UUID().uuidString.lowercased()
        body["id"] = id
        // How long the device waits: the call's own time plus the network.
        let defaultSeconds: Double = kind == "tools" ? 20.0 : (kind == "ask" ? 60.0 : 60.0)
        let deadline = Date().addingTimeInterval((timeoutMs > 0 ? Double(timeoutMs) / 1000.0 : defaultSeconds) + 15.0)
        self.count(kind)
        var sent = false
        var view: [String: Any]?
        var lastStatus = 0
        while view == nil {
            if Task.isCancelled {
                self.cancelled(id: id, into: into, appId: appId, kind: kind)
                return RelayAppNative.failure(499, "cancelled", "the page went away")
            }
            let response = sent ? await self.request("GET", "v2/app-calls/\(id)?wait=20", timeout: 30.0) : await self.request("POST", "v2/app-calls?wait=20", body: body, timeout: 30.0)
            if Task.isCancelled {
                self.cancelled(id: id, into: into, appId: appId, kind: kind)
                return RelayAppNative.failure(499, "cancelled", "the page went away")
            }
            if let response {
                lastStatus = response.status
                switch response.status {
                case 200:
                    view = response.object
                case 202:
                    sent = true
                case 404 where sent:
                    view = ["error": "timeout", "detail": "the call is no longer known to the server"]
                case 400 ..< 500, 503:
                    // Refused before it was stored: agent_unavailable (503), rate_limited (429), bad_args, app_not_found.
                    var failure = response.object
                    failure["ok"] = false
                    failure["error"] = failure["error"] ?? "http_\(response.status)"
                    failure["ms"] = Int(Date().timeIntervalSince(started) * 1000)
                    self.count("refused")
                    self.note("\(kind) \(appId) \(body["name"] as? String ?? ""): refused \(response.status) \(failure["error"] ?? "")")
                    return RelayAppNative.json(200, failure)
                default:
                    break
                }
            }
            if view == nil {
                if Date() > deadline {
                    self.note("\(kind) \(appId): no answer in time (last status \(lastStatus))")
                    return RelayAppNative.json(200, ["ok": false, "error": lastStatus == 0 ? "network" : "timeout", "detail": lastStatus == 0 ? "Relay could not reach the server" : "no answer in time", "id": id])
                }
                if response == nil || (response?.status ?? 0) >= 500 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard let view else {
            return RelayAppNative.failure(500, "bridge", "no answer")
        }
        var answer: [String: Any]
        if view["state"] as? String == "done", let result = view["result"] as? [String: Any] {
            answer = result
            if answer["ok"] as? Bool != true {
                answer["ok"] = false
                answer["error"] = answer["error"] ?? "failed"
            }
        } else {
            answer = ["ok": false, "error": view["error"] as? String ?? (view["state"] as? String ?? "failed"), "detail": view["detail"] as? String ?? ""]
        }
        answer["id"] = id
        answer["kind"] = kind
        answer["ms"] = ms
        answer["cached"] = false
        if let into = view["into"] {
            answer["into"] = into
        }
        if answer["ok"] as? Bool == true {
            self.count("ok")
            if let key = cacheKey, let raw = try? JSONSerialization.data(withJSONObject: answer), raw.count <= RelayAppAgent.maxCachedAnswer {
                self.cache[key] = CacheEntry(at: Date().timeIntervalSince1970 * 1000, answer: raw)
                self.trimCache()
                self.saveCache()
            }
        } else {
            self.count("failed")
        }
        self.note("\(kind) \(appId) \(body["name"] as? String ?? ""): \(answer["ok"] as? Bool == true ? "ok" : (answer["error"] as? String ?? "failed")) in \(ms) ms\(into.map { ", into \($0)" } ?? "")")
        return RelayAppNative.json(200, answer)
    }

    /// The page went away while a call ran: one no worker claimed yet is cancelled, unless it writes `into` the app's
    /// data (that must still land).
    private func cancelled(id: String, into: String?, appId: String, kind: String) {
        self.count("cancelled")
        guard into == nil else {
            self.note("\(kind) \(appId): the page went away; the call goes on (into)")
            return
        }
        self.note("\(kind) \(appId): the page went away; cancelling")
        let transport = self.transport
        Task.detached {
            _ = await transport.request(method: "POST", path: "v2/app-calls/\(id)/cancel", body: Data("{}".utf8), timeout: 10.0)
        }
    }

    private func trimCache() {
        guard self.cache.count > RelayAppAgent.maxCacheEntries else {
            return
        }
        let oldest = self.cache.sorted { $0.value.at < $1.value.at }.prefix(self.cache.count - RelayAppAgent.maxCacheEntries)
        for (key, _) in oldest {
            self.cache[key] = nil
        }
    }

    private func saveCache() {
        if let raw = try? JSONEncoder().encode(self.cache) {
            try? raw.write(to: self.cacheFile, options: .atomic)
        }
    }

    // MARK: tell and the outbox

    private func tell(appId: String, descriptor: [String: Any]) -> RelayAppPage.Response {
        guard let event = descriptor["event"] as? String, !event.isEmpty, event.count <= 64 else {
            return RelayAppNative.failure(400, "bad_args", "relay.agent.tell(event, data): event is a short name (at most 64 characters)")
        }
        var data: Data?
        if let value = descriptor["data"], !(value is NSNull) {
            guard JSONSerialization.isValidJSONObject([value]), let raw = try? JSONSerialization.data(withJSONObject: [value]), raw.count <= 512 * 1024 else {
                return RelayAppNative.failure(400, "bad_args", "relay.agent.tell: data must be JSON, at most 512 KB")
            }
            // The array wrapper lets any JSON value (a number, a string) be stored; it is taken off when sent.
            data = raw
        }
        guard self.outbox.count < RelayAppAgent.outboxLimit else {
            return RelayAppNative.failure(429, "rate_limited", "the outbox is full (\(RelayAppAgent.outboxLimit) events wait to be sent)")
        }
        let item = OutboxItem(id: UUID().uuidString.lowercased(), app: appId, event: event, data: data, sentAt: Int64(Date().timeIntervalSince1970 * 1000), attempts: 0)
        self.outbox.append(item)
        self.saveOutbox()
        self.count("tell")
        self.note("tell \(appId) \(event): queued (\(self.outbox.count) in the outbox\(self.holdOutbox ? ", held" : ""))")
        self.flushOutbox(reason: "tell")
        return RelayAppNative.json(200, ["ok": true, "value": ["queued": true, "id": item.id], "id": item.id, "kind": "tell"])
    }

    private func saveOutbox() {
        if let raw = try? JSONEncoder().encode(self.outbox) {
            try? raw.write(to: self.outboxFile, options: .atomic)
        }
    }

    /// Sends what the outbox holds (several calls at once become one, plus one more after it).
    public func flushOutbox(reason: String) {
        Task { @MainActor in
            await self.flushNow(reason: reason)
        }
    }

    public func flushNow(reason: String) async {
        if self.flushing {
            self.flushAgain = true
            return
        }
        self.flushing = true
        defer { self.flushing = false }
        repeat {
            self.flushAgain = false
            await self.flushOnce(reason: reason)
        } while self.flushAgain
    }

    private func flushOnce(reason: String) async {
        guard !self.holdOutbox, !self.outbox.isEmpty else {
            return
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var sent = 0
        var dropped = 0
        for item in self.outbox {
            if now - item.sentAt > Int64(RelayAppAgent.tellLifetime * 1000) {
                self.removeFromOutbox(item.id)
                dropped += 1
                continue
            }
            var body: [String: Any] = ["id": item.id, "app_id": item.app, "kind": "tell", "event": item.event, "sent_at": item.sentAt]
            if let raw = item.data, let wrapped = try? JSONSerialization.jsonObject(with: raw) as? [Any], let value = wrapped.first {
                body["data"] = value
            }
            let response = await self.request("POST", "v2/app-calls?wait=0", body: body, timeout: 15.0)
            guard let response else {
                self.bumpAttempts(item.id)
                self.note("outbox (\(reason)): the server is unreachable; \(self.outbox.count) wait")
                return
            }
            switch response.status {
            case 200, 202:
                self.removeFromOutbox(item.id)
                sent += 1
            case 429, 500...:
                self.bumpAttempts(item.id)
                self.note("outbox (\(reason)): \(response.status), later; \(self.outbox.count) wait")
                return
            default:
                // Refused for good (the app was deleted, bad data): it would never go through.
                self.removeFromOutbox(item.id)
                dropped += 1
                self.note("outbox (\(reason)): \(item.event) refused \(response.status) \(response.object["error"] as? String ?? "")")
            }
        }
        self.count("tell_sent")
        self.note("outbox (\(reason)): sent \(sent), dropped \(dropped), \(self.outbox.count) left")
    }

    private func removeFromOutbox(_ id: String) {
        self.outbox.removeAll { $0.id == id }
        self.saveOutbox()
    }

    private func bumpAttempts(_ id: String) {
        if let index = self.outbox.firstIndex(where: { $0.id == id }) {
            self.outbox[index].attempts += 1
            self.saveOutbox()
        }
    }

    /// The app went to the background: send the outbox in a background task (iOS gives it ~30 s).
    private func flushInBackground() {
        guard !self.outbox.isEmpty, !self.holdOutbox else {
            return
        }
        let task = RelayAppBackgroundTask()
        task.id = UIApplication.shared.beginBackgroundTask(withName: "relay-agent-outbox") {
            MainActor.assumeIsolated {
                task.end()
            }
        }
        Task { @MainActor in
            await self.flushNow(reason: "background")
            task.end()
        }
    }

    // MARK: Presence

    /// Relay is open (launch, foreground, the WebSocket's hello, the Apps tab): the bots' wakes for this person are
    /// settled, and the outbox is sent.
    public func cameOnline(reason: String) {
        self.flushOutbox(reason: reason)
        let deviceId = UserDefaults.standard.string(forKey: "relayAgentBrowser.deviceId") ?? "ios-unknown"
        Task { @MainActor in
            guard let response = await self.request("POST", "v2/presence", body: ["device_id": deviceId], timeout: 10.0) else {
                self.note("presence (\(reason)): the server is unreachable")
                return
            }
            let settled = response.object["settled"] as? [String] ?? []
            self.lastPresence = ["reason": reason, "status": response.status, "settled": settled, "at": ISO8601DateFormatter().string(from: Date())]
            if !settled.isEmpty || response.status != 200 {
                self.note("presence (\(reason)): \(response.status), woke \(settled.count) bot wait(s)")
            }
        }
    }

    // MARK: DEBUG

    public func debugState() -> [String: Any] {
        return [
            "outbox": self.outbox.map { ["id": $0.id, "app": $0.app, "event": $0.event, "sent_at": $0.sentAt, "attempts": $0.attempts] as [String: Any] },
            "holdOutbox": self.holdOutbox,
            "cacheEntries": self.cache.count,
            "stats": self.stats,
            "presence": self.lastPresence,
            "log": self.log
        ]
    }

    public func clearCache() {
        self.cache.removeAll()
        self.saveCache()
    }
}

/// A background task's id, ended once (by its expiration or when the work is done).
@MainActor
private final class RelayAppBackgroundTask {
    var id: UIBackgroundTaskIdentifier = .invalid

    func end() {
        if self.id != .invalid {
            UIApplication.shared.endBackgroundTask(self.id)
            self.id = .invalid
        }
    }
}
