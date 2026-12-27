import Foundation
import CryptoKit
import RelayAppsCore

/// Mock mode: the plugin's app API (`docs/relay-agent-browser.md`, "Bot apps", "Store"), answered from a folder.
/// Every subfolder is an app (its name is the id); its files are the app's head version, whose id is a hash of the
/// files, so an edit makes a new head. Two files are not part of the version:
/// - `lab.json`: `{name, icon, color, bot}` for the Apps tab;
/// - `data.json`: `{key: value, …}`, the app's data (what a bot pushes with `PUT /v1/apps/{id}/data/{key}`).
///
/// `LabMockWatcher` polls the folder and sends the plugin's `app_changed` hint when a version or the data changes, so
/// an open app reloads and widgets refresh as they do when a bot pushes.
final class LabMockTransport: RelayPluginTransport, @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var deleted: Set<String> = []

    init(folder: URL) {
        self.folder = folder
    }

    struct App {
        var id: String
        var name: String
        var icon: String?
        var color: String?
        var bot: String
        var files: [String: Data]
        var head: String
        var updatedAt: Int64
        var data: [String: Any]
        var dataEtag: String
        var dataUpdatedAt: Int64
    }

    /// The apps in the folder now (sorted by id).
    func scan() -> [App] {
        let fm = FileManager.default
        let ids = ((try? fm.contentsOfDirectory(atPath: self.folder.path)) ?? []).filter { id in
            var isDirectory: ObjCBool = false
            return !id.hasPrefix(".") && fm.fileExists(atPath: self.folder.appendingPathComponent(id).path, isDirectory: &isDirectory) && isDirectory.boolValue
        }.sorted()
        let deleted = self.lock.withLock { self.deleted }
        return ids.filter { !deleted.contains($0) }.compactMap { self.read(id: $0) }
    }

    private func read(id: String) -> App? {
        let root = self.folder.appendingPathComponent(id, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey]) else {
            return nil
        }
        let rootPath = root.resolvingSymlinksInPath().path
        var files: [String: Data] = [:]
        var newest: Date = .distantPast
        var dataModified: Date = .distantPast
        var meta: [String: Any] = [:]
        var data: [String: Any] = [:]
        var dataRaw = Data()
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true, let contents = try? Data(contentsOf: url) else { continue }
            let path = String(url.resolvingSymlinksInPath().path.dropFirst(rootPath.count + 1))
            if path.hasPrefix(".") || path.contains("/.") {
                continue
            }
            let modified = values?.contentModificationDate ?? .distantPast
            switch path {
            case "lab.json":
                meta = (try? JSONSerialization.jsonObject(with: contents)) as? [String: Any] ?? [:]
            case "data.json":
                data = (try? JSONSerialization.jsonObject(with: contents)) as? [String: Any] ?? [:]
                dataRaw = contents
                dataModified = modified
            default:
                files[path] = contents
                newest = max(newest, modified)
            }
        }
        guard !files.isEmpty else { return nil }
        var hasher = SHA256()
        for path in files.keys.sorted() {
            hasher.update(data: Data(path.utf8))
            hasher.update(data: files[path]!)
        }
        let head = "m-" + hasher.finalize().prefix(5).map { String(format: "%02x", $0) }.joined()
        let etag = dataRaw.isEmpty ? "" : "d-" + SHA256.hash(data: dataRaw).prefix(5).map { String(format: "%02x", $0) }.joined()
        let ms = { (date: Date) -> Int64 in Int64(max(0.0, date.timeIntervalSince1970) * 1000.0) }
        return App(
            id: id,
            name: meta["name"] as? String ?? id,
            icon: meta["icon"] as? String,
            color: meta["color"] as? String,
            bot: meta["bot"] as? String ?? "Lab Bot",
            files: files,
            head: head,
            updatedAt: ms(newest),
            data: data,
            dataEtag: etag,
            dataUpdatedAt: dataRaw.isEmpty ? 0 : ms(dataModified)
        )
    }

    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        let route = path.split(separator: "?").first.map(String.init) ?? path
        let parts = route.split(separator: "/").map(String.init)
        switch (method, parts.count) {
        case ("GET", 2) where parts == ["v1", "apps"]:
            let apps = self.scan().map { app -> [String: Any] in
                var view: [String: Any] = [
                    "id": app.id, "slug": app.id, "name": app.name, "bot_user_id": "lab-bot", "bot_username": "lab-bot",
                    "bot_display_name": app.bot, "channel_id": "lab", "head": app.head, "created_at": app.updatedAt,
                    "updated_at": app.updatedAt,
                    "versions": [["id": app.head, "created_at": app.updatedAt, "size": app.files.values.reduce(0) { $0 + $1.count }, "files": app.files.count]]
                ]
                view["icon"] = app.icon
                view["color"] = app.color
                if !app.dataEtag.isEmpty {
                    view["data_etag"] = app.dataEtag
                    view["data_updated_at"] = app.dataUpdatedAt
                }
                return view
            }
            return self.json(200, ["apps": apps, "server_time": Int64(Date().timeIntervalSince1970 * 1000.0)])
        case ("GET", 5) where parts[0] == "v1" && parts[1] == "apps" && parts[3] == "versions":
            guard let app = self.scan().first(where: { $0.id == parts[2] }), app.head == parts[4] else {
                return self.json(404, ["error": "not_found", "detail": "no version \(parts[4]) (the folder changed since)"])
            }
            struct Snapshot: Encodable {
                var id: String
                var app: String
                var files: [String: Data]
            }
            guard let raw = try? JSONEncoder().encode(Snapshot(id: app.head, app: app.id, files: app.files)) else {
                return nil
            }
            return (200, raw)
        case ("GET", 4) where parts[0] == "v1" && parts[1] == "apps" && parts[3] == "data":
            guard let app = self.scan().first(where: { $0.id == parts[2] }) else {
                return self.json(404, ["error": "not_found"])
            }
            var items: [String: Any] = [:]
            for (key, value) in app.data {
                items[key] = ["value": value, "updated_at": app.dataUpdatedAt]
            }
            return self.json(200, ["etag": app.dataEtag, "updated_at": app.dataUpdatedAt, "items": items])
        case ("DELETE", 3) where parts[0] == "v1" && parts[1] == "apps":
            // Hidden until the Lab relaunches; the folder stays.
            _ = self.lock.withLock {
                self.deleted.insert(parts[2])
            }
            return self.json(200, ["ok": true])
        case ("POST", 2) where parts == ["v2", "presence"]:
            return self.json(200, ["settled": []])
        default:
            // relay.agent and the rest need a bot: there is none in mock mode.
            return self.json(503, ["error": "mock", "detail": "the Lab's mock mode has no bot (\(method) \(route))"])
        }
    }

    private func json(_ status: Int, _ object: [String: Any]) -> (status: Int, body: Data)? {
        guard let raw = try? JSONSerialization.data(withJSONObject: object) else {
            return nil
        }
        return (status, raw)
    }
}

/// Polls the mock folder (every `interval`) and sends `app_changed` for a new head or new data, as the plugin's
/// WebSocket event would: the open app reloads, its widgets refresh, the list catches up.
@MainActor
final class LabMockWatcher {
    private let transport: LabMockTransport
    private weak var manager: RelayAppsManager?
    private var timer: Timer?
    private var known: [String: (head: String, etag: String)] = [:]
    private(set) var changes = 0

    init(transport: LabMockTransport, manager: RelayAppsManager, interval: TimeInterval = 0.7) {
        self.transport = transport
        self.manager = manager
        self.known = Dictionary(uniqueKeysWithValues: transport.scan().map { ($0.id, ($0.head, $0.dataEtag)) })
        self.timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
            }
        }
    }

    func stop() {
        self.timer?.invalidate()
        self.timer = nil
    }

    private func poll() {
        guard let manager = self.manager else {
            self.stop()
            return
        }
        let apps = self.transport.scan()
        var listChanged = Set(apps.map(\.id)) != Set(self.known.keys)
        for app in apps {
            let before = self.known[app.id]
            if let before, before.head != app.head {
                self.send(manager, ["app": app.id, "kind": "version", "head": app.head])
            }
            if let before, before.etag != app.dataEtag {
                self.send(manager, ["app": app.id, "kind": "data", "data_etag": app.dataEtag])
            }
            if before == nil {
                listChanged = true
            }
        }
        self.known = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, ($0.head, $0.dataEtag)) })
        if listChanged {
            self.changes += 1
            manager.pull(reason: "mock folder")
        }
    }

    private func send(_ manager: RelayAppsManager, _ event: [String: String]) {
        self.changes += 1
        if let data = try? JSONSerialization.data(withJSONObject: event) {
            manager.handleEvent(data: data)
        }
    }
}
