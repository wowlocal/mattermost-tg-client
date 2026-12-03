import Foundation

/// The boot sentinel (docs/relay-telegram-widgets.md, §3.6): Telegram's runtime runs in Relay's process, so a widget
/// that crashes the app while it boots would crash it again every time its chat opens. Before a widget's first boot its
/// key is recorded, and its first report (a height, or a failure to start) clears it; a launch that finds a record left
/// disables that widget on this device. Main thread.
public final class RelayTGWidgetSentinel {
    public static let shared = RelayTGWidgetSentinel()

    private static let bootingKey = "relay.tgwidgets.booting"
    private static let disabledKey = "relay.tgwidgets.disabled"

    private let defaults: UserDefaults
    private var booting: Set<String>
    private var disabled: Set<String>
    /// Keys that reported in this run: booted again (a relayout, another bubble) without a new record.
    private var reported: Set<String> = []

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let left = Set(defaults.stringArray(forKey: RelayTGWidgetSentinel.bootingKey) ?? [])
        var disabled = Set(defaults.stringArray(forKey: RelayTGWidgetSentinel.disabledKey) ?? [])
        disabled.formUnion(left)
        self.disabled = disabled
        self.booting = []
        defaults.set(Array(disabled), forKey: RelayTGWidgetSentinel.disabledKey)
        defaults.removeObject(forKey: RelayTGWidgetSentinel.bootingKey)
    }

    public func isDisabled(postId: String) -> Bool {
        return self.disabled.contains("post:" + postId)
    }

    public func isDisabled(key: String) -> Bool {
        return self.disabled.contains(key)
    }

    public func willBoot(postId: String) {
        self.willBoot(key: "post:" + postId)
    }

    public func didReport(postId: String) {
        self.didReport(key: "post:" + postId)
    }

    public func willBoot(key: String) {
        guard !self.reported.contains(key), !self.booting.contains(key) else {
            return
        }
        self.booting.insert(key)
        self.defaults.set(Array(self.booting), forKey: RelayTGWidgetSentinel.bootingKey)
    }

    public func didReport(key: String) {
        self.reported.insert(key)
        guard self.booting.remove(key) != nil else {
            return
        }
        self.defaults.set(Array(self.booting), forKey: RelayTGWidgetSentinel.bootingKey)
    }

    /// The DEBUG remote's `tgwidget do=sentinel-clear`, and a person's "Try again".
    public func enable(key: String) {
        self.disabled.remove(key)
        self.defaults.set(Array(self.disabled), forKey: RelayTGWidgetSentinel.disabledKey)
    }

    public var disabledKeys: [String] {
        return self.disabled.sorted()
    }
}
