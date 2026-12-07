import Foundation
import UIKit
import ObjectiveC

// The round accessory item beside a horizontal tab bar (Relay's Apps button, docs/relay-nav-activity-hub.md §1). The
// item stays a tab of the controller list on every device; only its drawing changes: on a horizontal bar it leaves
// the bar and becomes a round glass button of the bar's height to its right, in the slot and geometry of the bar's
// search accessory (which Relay never shows); on a vertical (side) bar it is an ordinary item.

/// The round button's diameter on a regular bar: the bar's thickness (an item plus the inner inset on both sides).
public let tabBarAccessoryDiameter: CGFloat = tabBarItemLength + tabBarInnerInset * 2.0

/// The round button's diameter: the thickness of the bar beside it (a compact bar is thinner).
public func tabBarAccessoryDiameter(isCompact: Bool) -> CGFloat {
    return (isCompact ? tabBarCompactItemThickness : tabBarItemLength) + tabBarInnerInset * 2.0
}
/// The gap between the bar and the round button.
public let tabBarAccessorySpacing: CGFloat = 8.0

private var tabBarItemIsAccessoryKey: UInt8 = 0

public extension UITabBarItem {
    /// Drawn as the round accessory button on a horizontal bar (an ordinary item on a vertical one). Set once by the
    /// controller list's owner, before the tabs are set up.
    var tabBarIsAccessory: Bool {
        get {
            return (objc_getAssociatedObject(self, &tabBarItemIsAccessoryKey) as? NSNumber)?.boolValue ?? false
        }
        set {
            objc_setAssociatedObject(self, &tabBarItemIsAccessoryKey, NSNumber(value: newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }
}

private var tabBarItemAccessoryTapKey: UInt8 = 0

private final class TabBarAccessoryTapBox {
    let action: () -> Void

    init(_ action: @escaping () -> Void) {
        self.action = action
    }
}

public extension UITabBarItem {
    /// What a tap on the round button does on a phone (a horizontal bar in a compact-width window), instead of
    /// selecting the tab: Relay's Apps drawer (docs/relay-apps-drawer.md). nil: the tap selects the tab. A wide window
    /// and the side bar always select it.
    var tabBarAccessoryTap: (() -> Void)? {
        get {
            return (objc_getAssociatedObject(self, &tabBarItemAccessoryTapKey) as? TabBarAccessoryTapBox)?.action
        }
        set {
            objc_setAssociatedObject(self, &tabBarItemAccessoryTapKey, newValue.map { TabBarAccessoryTapBox($0) }, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }
}

/// Which items a bar draws in its row and which one as the round button.
public struct TabBarAccessorySplit: Equatable {
    /// Indices (into the full item list) of the items in the bar's row, in order.
    public var barIndices: [Int]
    /// The item drawn as the round button, if any.
    public var accessoryIndex: Int?

    public init(barIndices: [Int], accessoryIndex: Int?) {
        self.barIndices = barIndices
        self.accessoryIndex = accessoryIndex
    }
}

/// The first item flagged as the accessory leaves the row on a horizontal bar, unless it is the only item (a bar
/// needs a row); a vertical bar keeps every item in its row. Further flagged items stay ordinary.
public func tabBarAccessorySplit(isAccessory: [Bool], axis: TabBarAxis) -> TabBarAccessorySplit {
    let all = Array(isAccessory.indices)
    guard axis == .horizontal, isAccessory.count > 1, let index = isAccessory.firstIndex(of: true) else {
        return TabBarAccessorySplit(barIndices: all, accessoryIndex: nil)
    }
    return TabBarAccessorySplit(barIndices: all.filter { $0 != index }, accessoryIndex: index)
}

/// The length along the axis the row's items get when a round button sits beside it.
public func tabBarRowAvailableLength(availableLength: CGFloat, hasAccessory: Bool, isCompact: Bool = false) -> CGFloat {
    return hasAccessory ? availableLength - tabBarAccessoryDiameter(isCompact: isCompact) - tabBarAccessorySpacing : availableLength
}

/// The round button's frame in the component's coordinates: right of the row, as tall as the row.
public func tabBarAccessoryFrame(rowSize: CGSize) -> CGRect {
    return CGRect(x: rowSize.width + tabBarAccessorySpacing, y: 0.0, width: rowSize.height, height: rowSize.height)
}

/// The lens while the selected tab is the round button: shrunk to nothing at the row's trailing end, so no item of
/// the row reads as selected (the button shows the selection).
public func tabBarHiddenLensSelectionFrame(axis: TabBarAxis, barSize: CGSize) -> CGRect {
    switch axis {
    case .horizontal:
        return CGRect(x: max(0.0, barSize.width - tabBarInnerInset * 2.0), y: 0.0, width: tabBarInnerInset * 2.0, height: barSize.height)
    case .vertical:
        return CGRect(x: 0.0, y: max(0.0, barSize.height - tabBarInnerInset * 2.0), width: barSize.width, height: tabBarInnerInset * 2.0)
    }
}
