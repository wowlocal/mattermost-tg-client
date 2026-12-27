import Foundation

/// How far the browser's web view stays clear of the bottom (docs/relay-browser-v2.md, review 3): the toolbar (49 pt
/// over the safe area, sliding away as the header collapses: `collapse` 0…1), and Relay's bottom accessory (the agent
/// dock) with the keyboard under it. With no accessory every value is exactly BrowserUI's own expression, so a browser
/// without an agent is laid out as before.
public enum BrowserChromeInsets {
    public static let toolbarHeight: CGFloat = 49.0

    /// The web view's bottom inset while the toolbar is (partly) shown, and the full one (BrowserWebContent uses it
    /// near the page's end, so the last lines are never under the toolbar).
    public static func contentBottom(hasBottomPanel: Bool, safeBottom: CGFloat, collapse: CGFloat, accessory: CGFloat, keyboard: CGFloat) -> (insets: CGFloat, full: CGFloat) {
        let bar = hasBottomPanel ? (toolbarHeight + safeBottom) * (1.0 - collapse) : 0.0
        let fullBar = hasBottomPanel ? toolbarHeight + safeBottom : 0.0
        guard accessory > 0.0 else {
            return (bar, fullBar)
        }
        // The accessory sits on whatever reaches highest: the toolbar, the keyboard, the home indicator.
        return (accessory + max(bar, keyboard, safeBottom), accessory + max(fullBar, keyboard, safeBottom))
    }

    // MARK: Relay's bottom chrome (docs/relay-browser-v2.md, 2.1)

    /// The bottom bar `‹ · [🔒 host] · ⧉ · ⋯` over the safe area: a 44 pt row with 6 pt above and below it.
    public static let relayBarHeight: CGFloat = 56.0
    /// The host capsule the bar collapses to (the 44 pt address at 0.75), and the room between it and the agent dock.
    public static let relayCapsuleHeight: CGFloat = 33.0
    public static let relayCapsuleGap: CGFloat = 6.0

    /// How far above the screen's bottom the collapsed capsule ends: 10 pt into the home indicator's area, at least
    /// 4 pt above the edge (no home indicator).
    public static func relayCapsuleBottom(safeBottom: CGFloat) -> CGFloat {
        return max(safeBottom - 10.0, 4.0)
    }

    /// What the collapsed bar keeps clear of the bottom for the agent dock: the capsule and the gap over it.
    public static func relayCollapsedBar(safeBottom: CGFloat) -> CGFloat {
        return relayCapsuleBottom(safeBottom: safeBottom) + relayCapsuleHeight + relayCapsuleGap
    }

    /// rc-3 BROW-073: the strip at the top of the browser sheet that drags it (Telegram's header does in Telegram's
    /// browser): the bottom chrome left the sheet no header, so a drag at its top scrolled the page.
    public static let relaySheetGrabberHeight: CGFloat = 24.0

    /// The sheet has its top strip when the bottom chrome is shown and no status bar is inside the screen (a card
    /// under the status bar: its backdrop is the strip otherwise, already not the page).
    public static func relayShowsSheetGrabber(bottomChrome: Bool, statusBar: CGFloat) -> Bool {
        return bottomChrome && statusBar <= 0.0
    }

    /// The web view's top with Relay's bottom chrome: the header keeps only the status bar's backdrop, whatever the
    /// collapse, and the sheet's strip under it (BROW-073).
    public static func relayContentTop(statusBar: CGFloat, sheetGrabber: Bool = false) -> CGFloat {
        return statusBar + (sheetGrabber ? relaySheetGrabberHeight : 0.0)
    }

    /// `contentBottom` for Relay's bottom bar. Without an accessory the bar slides away as BrowserUI's toolbar does
    /// (the host capsule floats over the page, `(56 + safe) · (1 − collapse)`); with one the accessory sits on the bar,
    /// on the capsule once collapsed (never under it), or on the keyboard when that is higher.
    public static func relayContentBottom(safeBottom: CGFloat, collapse: CGFloat, accessory: CGFloat, keyboard: CGFloat) -> (insets: CGFloat, full: CGFloat) {
        let full = relayBarHeight + safeBottom
        guard accessory > 0.0 else {
            return (full * (1.0 - collapse), full)
        }
        let bar = full * (1.0 - collapse) + relayCollapsedBar(safeBottom: safeBottom) * collapse
        return (accessory + max(bar, keyboard, safeBottom), accessory + max(full, keyboard, safeBottom))
    }

    /// WKWebView's own bottom safe-area inset. Without an accessory, BrowserUI's: the home indicator's share that the
    /// collapsing toolbar uncovers. With one, nothing: the web view ends above the accessory, clear of the indicator.
    public static func customBottomInset(safeBottom: CGFloat, insets: CGFloat, full: CGFloat, accessory: CGFloat) -> CGFloat {
        if accessory > 0.0 {
            return 0.0
        }
        if full == 0.0 {
            return safeBottom
        }
        return safeBottom * (1.0 - insets / full)
    }
}
