import Foundation
import UIKit

/// Relay (docs/relay-otter.md, decision 3): bars of Telegram's screens that sit at the bottom in the floating tab bar's
/// place (the chat list search's filter strip, …). The floating otter keeps above the visible ones, as above the tab
/// bar. Weak: a screen registers its bar once and forgets it.
public enum RelayBottomChrome {
    private static let table = NSHashTable<UIView>.weakObjects()

    public static func register(_ view: UIView) {
        self.table.add(view)
    }

    public static var views: [UIView] {
        return self.table.allObjects
    }
}
