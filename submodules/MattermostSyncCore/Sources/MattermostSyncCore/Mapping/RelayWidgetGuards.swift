import Foundation

/// The server's widget settings for one account (docs/relay-telegram-widgets.md, §3.6): the org.relaychat.browser
/// plugin's `/v2/config` `widgets_enabled` (the kill switch) and `widget_bots` (the allowlist; absent: every bot).
/// Relay keeps the last value per account and starts from it, so a launch never draws widgets the server turned off.
public struct RelayWidgetServerSettings: Codable, Equatable {
    public var enabled: Bool
    /// The bots (Mattermost user ids) whose widgets are drawn; nil: every bot.
    public var bots: [String]?

    public static let defaults = RelayWidgetServerSettings(enabled: true, bots: nil)

    public init(enabled: Bool, bots: [String]?) {
        self.enabled = enabled
        self.bots = bots
    }

    /// From a `/v2/config` answer: a plugin without the fields leaves widgets on, for every bot.
    public init(config: [String: Any]) {
        self.enabled = config["widgets_enabled"] as? Bool ?? true
        self.bots = (config["widget_bots"] as? [Any]).map { $0.compactMap { $0 as? String } }
    }

    /// Whether a widget by this bot (its Mattermost user id; "" when unknown) is drawn and may ask.
    public func renders(bot: String) -> Bool {
        guard self.enabled else {
            return false
        }
        guard let bots = self.bots else {
            return true
        }
        return !bot.isEmpty && bots.contains(bot)
    }
}

/// The boot sentinel's record (§3.6). Telegram's runtime runs in Relay's process, so a widget that crashes the app
/// while it boots would crash it every time its chat opens. Each key (a post's or an app widget's) is recorded before
/// its first boot and cleared by its first report (a height, or a failure to start), and every recorded key is cleared
/// when the app leaves cleanly (background, terminate). A launch that finds keys left counts a strike for each; a key
/// is disabled on this device only after `strikeLimit` such launches in a row, so one force-quit or one unrelated
/// crash during a boot never disables a widget. The person can enable it again (the bubble's "Try again").
public struct RelayWidgetSentinelRecord: Codable, Equatable {
    public static let strikeLimit = 2

    public private(set) var booting: [String] = []
    public private(set) var strikes: [String: Int] = [:]
    public private(set) var disabled: [String] = []

    public init() {}

    /// At launch: every key still booting when the app last stopped counts a strike. True when something changed.
    public mutating func launch() -> Bool {
        guard !self.booting.isEmpty else {
            return false
        }
        for key in self.booting {
            let count = (self.strikes[key] ?? 0) + 1
            if count >= RelayWidgetSentinelRecord.strikeLimit {
                self.strikes[key] = nil
                if !self.disabled.contains(key) {
                    self.disabled.append(key)
                }
            } else {
                self.strikes[key] = count
            }
        }
        self.booting.removeAll()
        return true
    }

    public func isDisabled(_ key: String) -> Bool {
        return self.disabled.contains(key)
    }

    /// Before a boot; true when the record changed (and must reach the disk before the boot).
    public mutating func willBoot(_ key: String) -> Bool {
        guard !self.booting.contains(key) else {
            return false
        }
        self.booting.append(key)
        return true
    }

    /// After the first report: the boot did not crash. True when the record changed.
    public mutating func didReport(_ key: String) -> Bool {
        let wasBooting = self.booting.contains(key)
        self.booting.removeAll { $0 == key }
        let hadStrikes = self.strikes.removeValue(forKey: key) != nil
        return wasBooting || hadStrikes
    }

    /// The app left cleanly (background, terminate): nothing booting crashed it. True when the record changed.
    public mutating func cleanExit() -> Bool {
        guard !self.booting.isEmpty else {
            return false
        }
        self.booting.removeAll()
        return true
    }

    /// The person's "Try again" (and the DEBUG remote's `sentinel-clear`).
    public mutating func enable(_ key: String) -> Bool {
        let was = self.disabled.contains(key) || self.strikes[key] != nil
        self.disabled.removeAll { $0 == key }
        self.strikes[key] = nil
        return was
    }
}
