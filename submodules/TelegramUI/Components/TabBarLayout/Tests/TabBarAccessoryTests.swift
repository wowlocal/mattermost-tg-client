import XCTest
import UIKit
import Display
import TabBarLayout

final class TabBarAccessoryTests: XCTestCase {
    // Relay: Chats · Activity · Apps · Settings, Apps flagged.

    func test_horizontal_flaggedItemLeavesTheRow() {
        let split = tabBarAccessorySplit(isAccessory: [false, false, true, false], axis: .horizontal)
        XCTAssertEqual(split.barIndices, [0, 1, 3])
        XCTAssertEqual(split.accessoryIndex, 2)
    }

    func test_vertical_flaggedItemIsOrdinary() {
        let split = tabBarAccessorySplit(isAccessory: [false, false, true, false], axis: .vertical)
        XCTAssertEqual(split.barIndices, [0, 1, 2, 3])
        XCTAssertNil(split.accessoryIndex)
    }

    func test_noFlag_allInRow() {
        let split = tabBarAccessorySplit(isAccessory: [false, false, false], axis: .horizontal)
        XCTAssertEqual(split.barIndices, [0, 1, 2])
        XCTAssertNil(split.accessoryIndex)
    }

    func test_onlyItem_staysInRow() {
        let split = tabBarAccessorySplit(isAccessory: [true], axis: .horizontal)
        XCTAssertEqual(split.barIndices, [0])
        XCTAssertNil(split.accessoryIndex)
    }

    func test_secondFlag_staysOrdinary() {
        let split = tabBarAccessorySplit(isAccessory: [true, false, true], axis: .horizontal)
        XCTAssertEqual(split.barIndices, [1, 2])
        XCTAssertEqual(split.accessoryIndex, 0)
    }

    func test_buttonGeometry_isTheSearchSlot() {
        // The bar's height (56 + 4 * 2), 8 pt right of the row: the search accessory's slot.
        XCTAssertEqual(tabBarAccessoryDiameter, 64.0)
        XCTAssertEqual(tabBarRowAvailableLength(availableLength: 378.0, hasAccessory: true), 306.0)
        XCTAssertEqual(tabBarRowAvailableLength(availableLength: 378.0, hasAccessory: false), 378.0)
        XCTAssertEqual(tabBarAccessoryFrame(rowSize: CGSize(width: 306.0, height: 64.0)), CGRect(x: 314.0, y: 0.0, width: 64.0, height: 64.0))
    }

    func test_compactBar_thinnerButton() {
        XCTAssertEqual(tabBarAccessoryDiameter(isCompact: true), 48.0)
        XCTAssertEqual(tabBarRowAvailableLength(availableLength: 378.0, hasAccessory: true, isCompact: true), 322.0)
        XCTAssertEqual(tabBarAccessoryFrame(rowSize: CGSize(width: 200.0, height: 48.0)), CGRect(x: 208.0, y: 0.0, width: 48.0, height: 48.0))
    }

    func test_rowWithButton_threeItemsShareTheRest() {
        let available = tabBarRowAvailableLength(availableLength: 378.0, hasAccessory: true)
        let layout = tabBarItemsLayout(axis: .horizontal, isCompact: false, unboundItemWidths: [60.0, 70.0, 70.0], availableLength: available)
        XCTAssertEqual(layout.size, CGSize(width: 306.0, height: 64.0))
        XCTAssertEqual(layout.itemFrames.count, 3)
    }

    func test_hiddenLens_collapsesAtTheTrailingEnd() {
        let frame = tabBarHiddenLensSelectionFrame(axis: .horizontal, barSize: CGSize(width: 306.0, height: 64.0))
        XCTAssertEqual(frame, CGRect(x: 298.0, y: 0.0, width: 8.0, height: 64.0))
        // The lens is drawn inset by the inner inset: nothing left of it.
        XCTAssertEqual(frame.insetBy(dx: tabBarInnerInset, dy: 0.0).width, 0.0)
    }

    func test_accessoryTap_roundTrips() {
        let item = UITabBarItem(title: "Apps", image: nil, selectedImage: nil)
        XCTAssertNil(item.tabBarAccessoryTap)
        var tapped = 0
        item.tabBarAccessoryTap = { tapped += 1 }
        item.tabBarAccessoryTap?()
        XCTAssertEqual(tapped, 1)
        item.tabBarAccessoryTap = nil
        XCTAssertNil(item.tabBarAccessoryTap)
    }

    func test_itemFlag_roundTrips() {
        let item = UITabBarItem(title: "Apps", image: nil, selectedImage: nil)
        XCTAssertFalse(item.tabBarIsAccessory)
        item.tabBarIsAccessory = true
        XCTAssertTrue(item.tabBarIsAccessory)
    }
}
