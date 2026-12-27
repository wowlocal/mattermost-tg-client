import Foundation
import CryptoKit
import WidgetCoreValues

/// A widget's Web Storage (sdk-v1 §2.8, §5.4), kept by Relay: `localStorage` on disk, `sessionStorage` in memory until
/// the app quits. One area per key: `post:<post id>` for a widget in a chat, `app:<app>:<widget>` for an Apps-tab
/// widget, under the account's folder. The runtime enforces the 4 KB quota; this stores what it commits, writes a
/// `local` commit after 1 s and at once on `flush` (the widget hid or went, the app went to the background). Main thread.
public final class RelayTGWidgetStorage {
    public static let shared = RelayTGWidgetStorage()

    public struct Key: Hashable {
        public var account: String
        public var name: String

        public init(account: String, name: String) {
            self.account = account
            self.name = name
        }

        public static func post(account: String, postId: String) -> Key {
            return Key(account: account, name: "post:" + postId)
        }

        public static func app(account: String, app: String, widget: String) -> Key {
            return Key(account: account, name: "app:\(app):\(widget)")
        }
    }

    /// The `local` areas read or written in this run, most recent last; at most `cacheLimit` clean ones are kept
    /// (a dirty one stays until it is written).
    private var local: [Key: [MessageWidgetStorage.Entry]] = [:]
    private var recent: [Key] = []
    public static let cacheLimit = 64
    private var session: [Key: [MessageWidgetStorage.Entry]] = [:]
    private var dirty: Set<Key> = []
    private var timer: Timer?
    /// The folder the account folders go in; tests point it elsewhere.
    public var root: URL

    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.root = base.appendingPathComponent("relay-tgwidgets", isDirectory: true)
        }
    }

    func fileURL(_ key: Key) -> URL {
        let digest = SHA256.hash(data: Data(key.name.utf8)).map { String(format: "%02x", $0) }.joined()
        let account = key.account.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return self.root.appendingPathComponent(account.isEmpty ? "default" : account, isDirectory: true).appendingPathComponent(String(digest.prefix(32)) + ".json")
    }

    /// What the widget starts with: the stored `local` area and this run's `session` area.
    public func preload(_ key: Key) -> MessageWidgetStorage {
        let local: [MessageWidgetStorage.Entry]
        if let cached = self.local[key] {
            local = cached
        } else {
            local = self.read(key)
            self.local[key] = local
        }
        self.touch(key)
        return MessageWidgetStorage(local: local, session: self.session[key] ?? [])
    }

    /// A commit from the runtime: the area's whole new content.
    public func commit(_ key: Key, _ commit: MessageWidgetStorageCommit) {
        switch commit.area {
        case .local:
            self.local[key] = commit.entries
            self.dirty.insert(key)
            self.touch(key)
            self.scheduleWrite()
        case .session:
            self.session[key] = commit.entries
        }
    }

    /// Writes `key`'s pending `local` area now.
    public func flush(_ key: Key) {
        guard self.dirty.remove(key) != nil else {
            return
        }
        self.write(key, self.local[key] ?? [])
    }

    public func flushAll() {
        self.timer?.invalidate()
        self.timer = nil
        for key in self.dirty {
            self.write(key, self.local[key] ?? [])
        }
        self.dirty.removeAll()
    }

    /// Both areas go with their message or app (sdk-v1 §5.4).
    public func delete(_ key: Key) {
        self.local[key] = nil
        self.recent.removeAll { $0 == key }
        self.session[key] = nil
        self.dirty.remove(key)
        try? FileManager.default.removeItem(at: self.fileURL(key))
    }

    /// Marks `key` most recent and drops the oldest clean areas past `cacheLimit` (they are on disk).
    private func touch(_ key: Key) {
        self.recent.removeAll { $0 == key }
        self.recent.append(key)
        var index = 0
        while self.local.count > RelayTGWidgetStorage.cacheLimit, index < self.recent.count {
            let candidate = self.recent[index]
            if candidate != key, !self.dirty.contains(candidate) {
                self.local[candidate] = nil
                self.recent.remove(at: index)
            } else {
                index += 1
            }
        }
    }

    /// The `local` areas held in memory now (tests).
    public var cachedCount: Int {
        return self.local.count
    }

    private func scheduleWrite() {
        if self.timer != nil {
            return
        }
        self.timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            self?.timer = nil
            self?.flushAll()
        }
    }

    private func read(_ key: Key) -> [MessageWidgetStorage.Entry] {
        guard let data = try? Data(contentsOf: self.fileURL(key)), let pairs = (try? JSONSerialization.jsonObject(with: data)) as? [[String]] else {
            return []
        }
        return pairs.compactMap { pair in
            pair.count == 2 ? MessageWidgetStorage.Entry(key: pair[0], value: pair[1]) : nil
        }
    }

    private func write(_ key: Key, _ entries: [MessageWidgetStorage.Entry]) {
        let url = self.fileURL(key)
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let pairs = entries.map { [$0.key, $0.value] }
        guard let data = try? JSONSerialization.data(withJSONObject: pairs) else {
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}
