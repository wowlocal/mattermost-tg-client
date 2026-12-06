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
    /// Opens the Hub panel over the current root screen. `source` is the view the request came from, if any.
    public static var open: (_ source: UIView?) -> Void = { _ in }

    /// Posted (on the main queue) whenever `isAvailable`, `hasUnseenChanges` or `hintBotIds` may have changed.
    public static let didChange = Notification.Name("RelayHubBridge.didChange")

    public static func notifyChanged() {
        NotificationCenter.default.post(name: RelayHubBridge.didChange, object: nil)
    }
}
