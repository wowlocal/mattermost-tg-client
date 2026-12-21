import XCTest
import UIKit
import WebKit
@testable import RelayAppsCore

/// The drawer's interactive widgets (docs/relay-apps-drawer.md, "Interactive widgets"): the owner's dns-cart button did
/// nothing in the drawer (2026-12-07), whose tiles were pictures only. Which tiles get a live page, and that a tile
/// whose page shows hands the touch to the page (and before that, to the tile).
@MainActor
final class DrawerLiveWidgetTests: XCTestCase {
    private func key(_ app: String, _ widget: String = "w", _ size: RelayWidgetSize = .m) -> RelayWidgetHost.Key {
        return RelayWidgetHost.Key(app: app, widget: widget, size: size)
    }

    func testWebWidgetsInteractiveFirstInOrderUpToTheCap() {
        let shown: [RelayAppsDrawerLiveWidgets.Candidate] = [
            .init(key: self.key("price"), interactive: false, web: true),
            .init(key: self.key("cart"), interactive: true, web: true),
            .init(key: self.key("native"), interactive: true, web: false),
            .init(key: self.key("a"), interactive: true, web: true),
            .init(key: self.key("cart"), interactive: true, web: true),
            .init(key: self.key("b"), interactive: true, web: true),
            .init(key: self.key("c"), interactive: true, web: true),
            .init(key: self.key("d"), interactive: true, web: true),
        ]
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(shown), [self.key("cart"), self.key("a"), self.key("b"), self.key("c")])
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(shown, limit: 1), [self.key("cart")])
        // QA 2026-12-14: the tiles on screen get the pages first (the person scrolled to the last one).
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(shown, onScreen: [self.key("c")], limit: 2), [self.key("c"), self.key("cart")])
        // 2026-12-21: a web widget that is not interactive gets a page too (after the interactive ones): a picture
        // stands still in time (the owner's watch read 19:05 in the drawer at 21:00).
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(Array(shown.prefix(1))), [self.key("price")])
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(shown, limit: 5), [self.key("cart"), self.key("a"), self.key("b"), self.key("c"), self.key("d")])
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(shown, onScreen: [self.key("price"), self.key("c")], limit: 3), [self.key("c"), self.key("price"), self.key("cart")])
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.maxLive, 4)
        // Every tile on screen is live, up to 10 (six S squares on screen: six pages).
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.limit(onScreen: 2), 4)
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.limit(onScreen: 6), 6)
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.limit(onScreen: 9), 9)
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.limit(onScreen: 13), 10)
        // Touched while it showed its picture (past the cap): first, the last of the others goes.
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(shown, promoted: self.key("d")), [self.key("d"), self.key("cart"), self.key("a"), self.key("b")])
        // A promoted key that cannot be live changes nothing.
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.liveKeys(shown, promoted: self.key("native")), [self.key("cart"), self.key("a"), self.key("b"), self.key("c")])
    }

    func testTheShownPageTakesTheTouch() {
        let cell = RelayAppsDrawerWidgetCell(frame: CGRect(x: 0.0, y: 0.0, width: 338.0, height: 158.0))
        cell.widgetSize = .m
        cell.set(picture: UIImage(), placeholder: nil, label: "Cart, cart widget", caption: nil, captionColor: .white, isDark: true)
        cell.layoutIfNeeded()
        let centre = CGPoint(x: 169.0, y: 79.0)
        func hitsPage(_ webView: WKWebView) -> Bool {
            var view = cell.hitTest(centre, with: nil)
            while let current = view {
                if current === webView { return true }
                view = current.superview
            }
            return false
        }
        // A picture: the tile's (the cell's selection opens its card, or nothing).
        XCTAssertTrue(cell.isAccessibilityElement)
        let webView = WKWebView(frame: .zero)
        cell.adoptLive(webView)
        XCTAssertEqual(webView.frame.size, cell.contentView.bounds.size)
        XCTAssertFalse(hitsPage(webView), "a page that has not shown yet takes no touch")
        cell.showLive(true, animated: false)
        XCTAssertTrue(cell.liveShown)
        XCTAssertTrue(hitsPage(webView), "the shown page takes the touch")
        XCTAssertFalse(cell.isAccessibilityElement, "VoiceOver reaches the page's controls")
        // A new picture (a refresh) keeps the page in front.
        cell.set(picture: UIImage(), placeholder: nil, label: "Cart, cart widget", caption: nil, captionColor: .white, isDark: true)
        XCTAssertTrue(hitsPage(webView))
        // The page leaves (the drawer closed, the tile reused): the tile is a picture again.
        XCTAssertTrue(cell.releaseLive() === webView)
        XCTAssertFalse(cell.liveShown)
        XCTAssertNil(webView.superview)
        XCTAssertFalse(hitsPage(webView))
        XCTAssertTrue(cell.isAccessibilityElement)
        // Shown is only ever for an adopted page.
        cell.showLive(true, animated: false)
        XCTAssertFalse(cell.liveShown)
    }

    /// A widget that is not interactive is shown live (time moves in it) but its tile keeps the touch and VoiceOver:
    /// a tap opens it, as on its picture.
    func testALookOnlyPageLeavesTheTouchToTheTile() {
        let cell = RelayAppsDrawerWidgetCell(frame: CGRect(x: 0.0, y: 0.0, width: 338.0, height: 158.0))
        cell.widgetSize = .m
        cell.set(picture: UIImage(), placeholder: nil, label: "Watch, watch widget", caption: nil, captionColor: .white, isDark: true)
        cell.layoutIfNeeded()
        let webView = WKWebView(frame: .zero)
        webView.isUserInteractionEnabled = false
        cell.adoptLive(webView)
        cell.showLive(true, animated: false)
        XCTAssertTrue(cell.liveShown)
        var view = cell.hitTest(CGPoint(x: 169.0, y: 79.0), with: nil)
        var reachedPage = false
        while let current = view {
            if current === webView { reachedPage = true }
            view = current.superview
        }
        XCTAssertFalse(reachedPage, "a look-only page takes no touch")
        XCTAssertTrue(cell.isAccessibilityElement, "the tile stays the button")
    }

    /// A picture older than `pictureMaxAge` is stale with the same head and data (a clock).
    func testOldPictureIsStale() {
        let now = Date()
        let fresh = Int64((now.timeIntervalSince1970 - 30.0) * 1000.0)
        let old = Int64((now.timeIntervalSince1970 - RelayWidgetHost.pictureMaxAge - 5.0) * 1000.0)
        XCTAssertFalse(RelayWidgetHost.isStale(version: "v1", dataEtag: "e", headVersion: "v1", appDataEtag: "e", takenAtMs: fresh, now: now))
        XCTAssertTrue(RelayWidgetHost.isStale(version: "v1", dataEtag: "e", headVersion: "v1", appDataEtag: "e", takenAtMs: old, now: now))
        XCTAssertFalse(RelayWidgetHost.isStale(version: "v1", dataEtag: "e", headVersion: "v1", appDataEtag: "e", takenAtMs: nil, now: now))
        let picture = RelayAppsDrawerPictures.Picture(image: nil, stale: false, takenAt: now.addingTimeInterval(-(RelayWidgetHost.pictureMaxAge + 1.0)))
        XCTAssertTrue(picture.tooOld(now: now))
    }

    /// rc-4 (widget-fresh × app-fetch-fixes): a tile past the drawer's live cap (10 on screen) stays a picture, and its
    /// render runs the widget's relay.browse as the tab's past-the-cap picture does; a tile with a live page runs none.
    func testAPicturePastTheLiveCapBrowses() {
        XCTAssertEqual(RelayAppsDrawerLiveWidgets.maxOnScreen, 10)
        XCTAssertEqual(RelayAppsDrawerPictures.browseWait(live: false), RelayWidgetHost.offscreenBrowseWait)
        XCTAssertNil(RelayAppsDrawerPictures.browseWait(live: true))
    }
}
