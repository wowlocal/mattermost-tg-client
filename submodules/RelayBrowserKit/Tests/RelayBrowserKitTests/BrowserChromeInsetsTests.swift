import Foundation
import Testing
@testable import RelayBrowserKit

struct BrowserChromeInsetsTests {
    /// BrowserUI's expressions before the accessory (BrowserContentComponent and BrowserWebContent.updateLayout).
    private func today(hasBottomPanel: Bool, safe: CGFloat, f: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
        let insets = hasBottomPanel ? (49.0 + safe) * (1.0 - f) : 0.0
        let full = hasBottomPanel ? 49.0 + safe : 0.0
        let custom = full == 0.0 ? safe : safe * (1.0 - insets / full)
        return (insets, full, custom)
    }

    @Test(arguments: [0.0, 0.25, 0.5, 1.0])
    func noAccessoryIsToday(f: CGFloat) {
        for panel in [true, false] {
            for safe: CGFloat in [0.0, 34.0] {
                for keyboard: CGFloat in [0.0, 336.0] {
                    let got = BrowserChromeInsets.contentBottom(hasBottomPanel: panel, safeBottom: safe, collapse: f, accessory: 0.0, keyboard: keyboard)
                    let want = today(hasBottomPanel: panel, safe: safe, f: f)
                    #expect(got.insets == want.0 && got.full == want.1)
                    #expect(BrowserChromeInsets.customBottomInset(safeBottom: safe, insets: got.insets, full: got.full, accessory: 0.0) == want.2)
                }
            }
        }
    }

    @Test func accessorySitsOnTheHighestEdge() {
        // Toolbar shown: on the toolbar.
        var got = BrowserChromeInsets.contentBottom(hasBottomPanel: true, safeBottom: 34.0, collapse: 0.0, accessory: 120.0, keyboard: 0.0)
        #expect(got.insets == 120.0 + 83.0 && got.full == 120.0 + 83.0)
        // Toolbar gone: on the home indicator, never under it.
        got = BrowserChromeInsets.contentBottom(hasBottomPanel: true, safeBottom: 34.0, collapse: 1.0, accessory: 120.0, keyboard: 0.0)
        #expect(got.insets == 154.0 && got.full == 203.0)
        // The keyboard is higher than both.
        got = BrowserChromeInsets.contentBottom(hasBottomPanel: true, safeBottom: 34.0, collapse: 0.0, accessory: 60.0, keyboard: 336.0)
        #expect(got.insets == 396.0 && got.full == 396.0)
        // iPad (no bottom panel): on the safe area.
        got = BrowserChromeInsets.contentBottom(hasBottomPanel: false, safeBottom: 20.0, collapse: 0.0, accessory: 60.0, keyboard: 0.0)
        #expect(got.insets == 80.0)
        #expect(BrowserChromeInsets.customBottomInset(safeBottom: 34.0, insets: 154.0, full: 203.0, accessory: 120.0) == 0.0)
    }

    /// Relay's bottom bar: one row per case (safe, collapse, accessory, keyboard) → (insets, full).
    @Test func relayBottomBarTable() {
        let rows: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            // No accessory: the bar slides away like the toolbar, the full inset is the bar.
            (34.0, 0.0, 0.0, 0.0, 90.0, 90.0),
            (34.0, 0.5, 0.0, 0.0, 45.0, 90.0),
            (34.0, 1.0, 0.0, 0.0, 0.0, 90.0),
            (0.0, 0.0, 0.0, 0.0, 56.0, 56.0),
            // The keyboard alone changes nothing (WebKit avoids it itself).
            (34.0, 0.0, 0.0, 336.0, 90.0, 90.0),
            // The dock on the bar.
            (34.0, 0.0, 120.0, 0.0, 210.0, 210.0),
            // The dock on the collapsed capsule (34 + 29), never on the home indicator under it.
            (34.0, 1.0, 120.0, 0.0, 183.0, 210.0),
            (34.0, 0.5, 120.0, 0.0, 196.5, 210.0),
            // No home indicator: the capsule ends 4 pt above the edge, the dock 39 pt over that.
            (0.0, 1.0, 64.0, 0.0, 107.0, 120.0),
            // The keyboard is higher than the bar.
            (34.0, 0.0, 64.0, 336.0, 400.0, 400.0),
        ]
        for (safe, f, accessory, keyboard, insets, full) in rows {
            let got = BrowserChromeInsets.relayContentBottom(safeBottom: safe, collapse: f, accessory: accessory, keyboard: keyboard)
            #expect(got.insets == insets && got.full == full, "safe \(safe) f \(f) accessory \(accessory) keyboard \(keyboard): \(got)")
            // WebKit's own inset follows the same rule as BrowserUI's toolbar.
            let custom = BrowserChromeInsets.customBottomInset(safeBottom: safe, insets: got.insets, full: got.full, accessory: accessory)
            #expect(custom == (accessory > 0.0 ? 0.0 : safe * f))
        }
        #expect(BrowserChromeInsets.relayContentTop(statusBar: 54.0) == 54.0)
    }

    /// rc-3 BROW-073: on a sheet (no status bar inside it) the page starts under the strip the sheet is dragged by;
    /// full screen (a status bar) and Telegram's own chrome keep the old top.
    @Test func sheetGrabber() {
        #expect(BrowserChromeInsets.relayShowsSheetGrabber(bottomChrome: true, statusBar: 0.0))
        #expect(!BrowserChromeInsets.relayShowsSheetGrabber(bottomChrome: true, statusBar: 54.0))
        #expect(!BrowserChromeInsets.relayShowsSheetGrabber(bottomChrome: false, statusBar: 0.0))
        #expect(BrowserChromeInsets.relayContentTop(statusBar: 0.0, sheetGrabber: true) == BrowserChromeInsets.relaySheetGrabberHeight)
        #expect(BrowserChromeInsets.relayContentTop(statusBar: 0.0, sheetGrabber: false) == 0.0)
        #expect(BrowserChromeInsets.relayContentTop(statusBar: 54.0) == 54.0)
        // The strip is a drag handle a thumb finds: at least Telegram's grabber zone.
        #expect(BrowserChromeInsets.relaySheetGrabberHeight >= 20.0)
    }

    /// The collapsed capsule (where the bar draws it) and the dock above it never overlap, with or without a home
    /// indicator.
    @Test func dockClearsTheCapsule() {
        for safe: CGFloat in [0.0, 20.0, 34.0] {
            let capsuleTop = BrowserChromeInsets.relayCapsuleBottom(safeBottom: safe) + BrowserChromeInsets.relayCapsuleHeight
            let dockBottom = BrowserChromeInsets.relayContentBottom(safeBottom: safe, collapse: 1.0, accessory: 100.0, keyboard: 0.0).insets - 100.0
            #expect(dockBottom - capsuleTop == BrowserChromeInsets.relayCapsuleGap)
            #expect(BrowserChromeInsets.relayCapsuleBottom(safeBottom: safe) >= 4.0)
        }
    }

    /// Relay's bar never changes the stock expression: `contentBottom` stays what BrowserUI had (the non-Relay path).
    @Test func stockPathUnchanged() {
        let got = BrowserChromeInsets.contentBottom(hasBottomPanel: true, safeBottom: 34.0, collapse: 0.0, accessory: 0.0, keyboard: 0.0)
        #expect(got.insets == 83.0 && got.full == 83.0)
    }
}
