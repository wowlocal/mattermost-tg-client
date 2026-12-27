import Foundation
import MattermostSyncCore
import MessageWidget

/// The boot sentinel (docs/relay-telegram-widgets.md, §3.6), over `RelayWidgetSentinelRecord`: a key is recorded
/// before a widget's first boot and cleared by its first report, and every record is cleared when the app leaves
/// cleanly; a key left at two launches in a row is disabled on this device until the person taps "Try again". The
/// record is a file written atomically before each boot, so it is on disk if that boot takes the app down. Main thread.
public final class RelayTGWidgetSentinel {
    public static let shared = RelayTGWidgetSentinel(fileURL: RelayTGWidgetSentinel.defaultFileURL())

    /// Posted (main queue) when a key is enabled again: bubbles and tiles showing "Try again" lay out anew.
    public static let didChangeNotification = Notification.Name("RelayTGWidgetSentinelDidChange")

    private static let legacyDisabledKey = "relay.tgwidgets.disabled"

    private let fileURL: URL?
    private var record: RelayWidgetSentinelRecord
    /// Keys that reported in this run: booted again (a relayout, another bubble) without a new record.
    private var reported: Set<String> = []

    public init(fileURL: URL?, defaults: UserDefaults = .standard) {
        self.fileURL = fileURL
        var record = RelayWidgetSentinelRecord()
        if let fileURL, let data = try? Data(contentsOf: fileURL), let decoded = try? JSONDecoder().decode(RelayWidgetSentinelRecord.self, from: data) {
            record = decoded
        } else {
            // The first build's record (UserDefaults, one strike): kept as disabled keys.
            for key in defaults.stringArray(forKey: RelayTGWidgetSentinel.legacyDisabledKey) ?? [] {
                _ = record.willBoot(key)
                _ = record.launch()
                _ = record.willBoot(key)
                _ = record.launch()
            }
        }
        defaults.removeObject(forKey: RelayTGWidgetSentinel.legacyDisabledKey)
        defaults.removeObject(forKey: "relay.tgwidgets.booting")
        self.record = record
        if self.record.launch() {
            self.save()
        }
    }

    private static func defaultFileURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("relay-tgwidgets", isDirectory: true).appendingPathComponent("sentinel.json")
    }

    private func save() {
        guard let fileURL, let data = try? JSONEncoder().encode(self.record) else {
            return
        }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic])
    }

    public func isDisabled(postId: String) -> Bool {
        return self.record.isDisabled("post:" + postId)
    }

    public func isDisabled(key: String) -> Bool {
        return self.record.isDisabled(key)
    }

    public func willBoot(postId: String) {
        self.willBoot(key: "post:" + postId)
    }

    public func didReport(postId: String) {
        self.didReport(key: "post:" + postId)
    }

    public func willBoot(key: String) {
        guard !self.reported.contains(key) else {
            return
        }
        if self.record.willBoot(key) {
            self.save()
        }
    }

    public func didReport(key: String) {
        self.reported.insert(key)
        if self.record.didReport(key) {
            self.save()
        }
    }

    /// The app left cleanly (`RelayTGWidgets.bootstrap` observes background and terminate).
    public func noteCleanExit() {
        if self.record.cleanExit() {
            self.save()
        }
    }

    /// A person's "Try again", and the DEBUG remote's `tgwidget do=sentinel-clear`.
    public func enable(key: String) {
        if self.record.enable(key) {
            self.save()
        }
        self.reported.remove(key)
        NotificationCenter.default.post(name: RelayTGWidgetSentinel.didChangeNotification, object: nil)
    }

    public var disabledKeys: [String] {
        return self.record.disabled.sorted()
    }

    public var strikes: [String: Int] {
        return self.record.strikes
    }
}

/// The server's widget settings per account (§3.6): the last `/v2/config` answer (`widgets_enabled`, `widget_bots`)
/// kept on disk, so a launch starts from it, and checked by the account a message or app belongs to (two accounts on
/// two servers never overwrite each other's switch). Any thread.
public final class RelayTGWidgetServerConfig {
    public static let shared = RelayTGWidgetServerConfig()

    private static let defaultsKey = "relay.tgwidgets.serverConfig"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var entries: [String: RelayWidgetServerSettings]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: RelayTGWidgetServerConfig.defaultsKey), let decoded = try? JSONDecoder().decode([String: RelayWidgetServerSettings].self, from: data) {
            self.entries = decoded
        } else {
            self.entries = [:]
        }
    }

    public func settings(account: String) -> RelayWidgetServerSettings {
        self.lock.lock()
        defer {
            self.lock.unlock()
        }
        return self.entries[account] ?? .defaults
    }

    /// Whether a widget of this bot (Mattermost user id) is drawn for this account.
    public func renders(account: String, bot: String) -> Bool {
        return self.settings(account: account).renders(bot: bot)
    }

    public func isEnabled(account: String) -> Bool {
        return self.settings(account: account).enabled
    }

    /// A new `/v2/config` answer for this account: saved, and bubbles and tiles lay out again when it changed.
    public func update(account: String, settings: RelayWidgetServerSettings) {
        self.lock.lock()
        let changed = self.entries[account] != settings
        self.entries[account] = settings
        let data = changed ? try? JSONEncoder().encode(self.entries) : nil
        self.lock.unlock()
        guard changed else {
            return
        }
        if let data {
            self.defaults.set(data, forKey: RelayTGWidgetServerConfig.defaultsKey)
        }
        MessageWidgetAvailability.noteChange()
    }
}
