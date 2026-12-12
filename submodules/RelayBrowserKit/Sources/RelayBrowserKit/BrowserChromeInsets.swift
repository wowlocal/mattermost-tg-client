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
