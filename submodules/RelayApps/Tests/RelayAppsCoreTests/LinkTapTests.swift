import XCTest
@testable import RelayAppsCore

/// When a widget's link may open (docs/relay-inline-widgets.md §9, "Only from a tap"). Android's LinkTapRuleTest has the
/// same cases.
final class LinkTapTests: XCTestCase {
    func testATapOpensOneLink() {
        var rule = RelayLinkTapRule()
        rule.lifted(now: 100.0, downAt: 99.9)
        XCTAssertEqual(rule.take(now: 100.1, onScreen: true), .open)
        XCTAssertEqual(rule.take(now: 100.2, onScreen: true), .noTap)
        rule.lifted(now: 101.0, downAt: 100.9)
        XCTAssertEqual(rule.take(now: 101.0, onScreen: true), .open)
    }

    func testNothingOpensWithoutATap() {
        var rule = RelayLinkTapRule()
        XCTAssertEqual(rule.take(now: 5.0, onScreen: true), .noTap)
    }

    func testAShortFetchBetweenTheTapAndTheLink() {
        var rule = RelayLinkTapRule()
        rule.lifted(now: 10.0, downAt: 9.9)
        XCTAssertEqual(rule.take(now: 10.0 + RelayLinkTapRule.window, onScreen: true), .open)
        rule.lifted(now: 20.0, downAt: 19.9)
        XCTAssertEqual(rule.take(now: 20.1 + RelayLinkTapRule.window, onScreen: true), .lateTap)
        XCTAssertEqual(rule.take(now: 20.2, onScreen: true), .noTap)
        XCTAssertEqual(RelayLinkTapRule.window, 2.0)
    }

    func testAHoldIsNoTap() {
        var rule = RelayLinkTapRule()
        rule.lifted(now: 10.0, downAt: 9.6)
        XCTAssertEqual(rule.take(now: 10.1, onScreen: true), .noTap, "the tile's menu came up")
        rule.lifted(now: 11.0, downAt: 10.7)
        XCTAssertEqual(rule.take(now: 11.1, onScreen: true), .open)
    }

    func testAWidgetOffScreenOpensNothingAndLosesItsTap() {
        var rule = RelayLinkTapRule()
        rule.lifted(now: 1.0, downAt: 0.9)
        XCTAssertEqual(rule.take(now: 1.1, onScreen: false), .offScreen)
        XCTAssertEqual(rule.take(now: 1.2, onScreen: true), .noTap)
    }

    @MainActor func testOnScreen() {
        let window = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 300.0, height: 600.0))
        let list = UIView(frame: window.bounds)
        list.clipsToBounds = true
        let tile = UIView(frame: CGRect(x: 10.0, y: 10.0, width: 100.0, height: 100.0))
        XCTAssertFalse(RelayLinkTapWitness.isShown(tile, in: window))
        window.addSubview(list)
        list.addSubview(tile)
        XCTAssertTrue(RelayLinkTapWitness.isShown(tile, in: window))
        tile.frame.origin.y = 700.0
        XCTAssertFalse(RelayLinkTapWitness.isShown(tile, in: window), "scrolled out")
        tile.frame.origin.y = 10.0
        list.alpha = 0.01
        XCTAssertFalse(RelayLinkTapWitness.isShown(tile, in: window), "the pages' holder")
        list.alpha = 1.0
        list.isHidden = true
        XCTAssertFalse(RelayLinkTapWitness.isShown(tile, in: window))
    }
}
