import Foundation
import UIKit

/// The seam between the navigation pieces and the Hub (docs/relay-nav-activity-hub.md, §3 and §5): the launcher menu
/// (Apps button long-press, the composer's Apps icon) shows a "Hub" row and the chat list shows its title hint only
/// when the Hub has something to show; the Hub (RelayHub*) sets these closures once it is up for an account.
/// Defaults: no Hub.
@MainActor
public enum RelayHubBridge {
    /// True when the server has the `hub` feature and the Hub has at least one visible widget.
    public static var isAvailable: () -> Bool = { false }
    /// True when a widget changed since the person last opened the Hub (the hint's dot).
    public static var hasUnseenChanges: () -> Bool = { false }
    /// Up to three bot avatars for the chat list's title hint, newest change first (bot user ids).
    public static var hintBotIds: () -> [String] = { [] }
    /// The three above (and the needs-you label) from one composition of the Hub: what the chat list's title hint reads.
    public static var hintState: () -> RelayHubHintState = { .none }
    /// Opens the Hub panel over the current root screen. `source` is the view the request came from, if any.
    public static var open: (_ source: UIView?) -> Void = { _ in }

    /// Posted (on the main queue) whenever `isAvailable`, `hasUnseenChanges` or `hintBotIds` may have changed.
    public static let didChange = Notification.Name("RelayHubBridge.didChange")

    public static func notifyChanged() {
        NotificationCenter.default.post(name: RelayHubBridge.didChange, object: nil)
    }
}

/// What the chat list's title hint shows (`RelayHubBridge.hintState`).
public struct RelayHubHintState: Equatable {
    public var isAvailable: Bool
    /// Up to three bots (`hintBotIds`).
    public var botIds: [String]
    public var hasUnseenChanges: Bool
    /// A needs-you widget's reason under the title (`RelayHubPresenter.hintLabel`).
    public var label: String?

    public init(isAvailable: Bool, botIds: [String], hasUnseenChanges: Bool, label: String?) {
        self.isAvailable = isAvailable
        self.botIds = botIds
        self.hasUnseenChanges = hasUnseenChanges
        self.label = label
    }

    public static let none = RelayHubHintState(isAvailable: false, botIds: [], hasUnseenChanges: false, label: nil)
}
