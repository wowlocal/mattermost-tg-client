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
}
