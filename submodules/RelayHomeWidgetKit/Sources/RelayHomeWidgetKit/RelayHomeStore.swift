import Foundation

/// The App Group files (docs/relay-home-widgets.md, D4): `<group>/relay-home/`. Written with
/// `completeUntilFirstUserAuthentication`, so the extension reads them while the phone is locked after its first
/// unlock. Writes are atomic (a temporary file moved in place), so a reader never sees half a file.
public final class RelayHomeStore {
    public static let catalogFile = "catalog.json"
    public static let sizesFile = "sizes.json"
    public static let pendingAddFile = "pending-add.json"

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `group.<base bundle id>`: an extension's base id drops its last component (`org.relaychat.Relay.Widget` →
    /// `org.relaychat.Relay`), as `MattermostSessionKeychain.sharedAccessGroup`.
    public static func groupIdentifier(bundleIdentifier: String, isExtension: Bool) -> String {
        var base = bundleIdentifier
        if isExtension, let dot = bundleIdentifier.range(of: ".", options: .backwards) {
            base = String(bundleIdentifier[..<dot.lowerBound])
        }
        return "group." + base
    }

    /// The store in this process's App Group container; nil when the target lacks the group entitlement (a device
    /// build whose profile has no App Groups: the widgets then show "open Relay").
    nonisolated(unsafe) private static var excludedFromBackup = false

    public static func shared() -> RelayHomeStore? {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
            return nil
        }
        let group = self.groupIdentifier(bundleIdentifier: bundleIdentifier, isExtension: Bundle.main.bundlePath.hasSuffix(".appex"))
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        var directory = container.appendingPathComponent("relay-home", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Not in backups (as Telegram's telegram-data): cached cards, queued taps and pictures are the device's own.
        // Once per process (the extension builds a store for each timeline entry).
        if !self.excludedFromBackup {
            self.excludedFromBackup = true
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        return RelayHomeStore(directory: directory)
    }

    public var shotsDirectory: URL {
        return self.directory.appendingPathComponent("shots", isDirectory: true)
    }

    // MARK: Files

    public func read(_ name: String) -> Data? {
        return try? Data(contentsOf: self.directory.appendingPathComponent(name))
    }

    @discardableResult
    public func write(_ data: Data, to name: String) -> Bool {
        let url = self.directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: [.atomic])
            #endif
            return true
        } catch {
            return false
        }
    }

    public func remove(_ name: String) {
        try? FileManager.default.removeItem(at: self.directory.appendingPathComponent(name))
    }

    // MARK: The catalog

    public func readCatalog() -> RelayHomeCatalog? {
        guard let data = self.read(Self.catalogFile), let catalog = try? JSONDecoder().decode(RelayHomeCatalog.self, from: data), catalog.version == RelayHomeCatalog.currentVersion else {
            return nil
        }
        return catalog
    }

    @discardableResult
    public func writeCatalog(_ catalog: RelayHomeCatalog) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(catalog) else {
            return false
        }
        if let old = self.read(Self.catalogFile), old == data {
            return true
        }
        return self.write(data, to: Self.catalogFile)
    }

    // MARK: The default choice (D3)

    /// The source the person last tapped «На экран «Домой»» on: the picker's default for 15 min.
    public struct PendingAdd: Codable, Equatable {
        public var key: String
        public var at: Int64

        public init(key: String, at: Int64) {
            self.key = key
            self.at = at
        }
    }

    public static let pendingAddWindowMs: Int64 = 15 * 60 * 1000

    public func setPendingAdd(key: String, now: Date = Date()) {
        let pending = PendingAdd(key: key, at: Int64(now.timeIntervalSince1970 * 1000.0))
        if let data = try? JSONEncoder().encode(pending) {
            self.write(data, to: Self.pendingAddFile)
        }
    }

    public func pendingAdd(now: Date = Date()) -> String? {
        guard let data = self.read(Self.pendingAddFile), let pending = try? JSONDecoder().decode(PendingAdd.self, from: data) else {
            return nil
        }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000.0)
        guard nowMs - pending.at <= Self.pendingAddWindowMs, nowMs >= pending.at else {
            return nil
        }
        return pending.key
    }
}
