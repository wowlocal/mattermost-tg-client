import Foundation
import UIKit

/// Telegram's text size for Relay's browser views (QA B17; the owner's Telegram parity standard): Settings ▸ Appearance
/// ▸ Text Size, or the system's size with «Use System Text Size», as Telegram's own lists and alerts follow it
/// (`presentationData.listsFontSize.baseDisplaySize`, 17 by default). Like Telegram, list-like content scales — the start
/// page's section headers and rows, the typing suggestions, the tab overview's section titles, the permission card
/// and sheets (Telegram's alerts scale) — while panels, tiles and cards keep their sizes (Telegram's media and pinned
/// bars, its horizontal peer lists): the dock, the island, the bottom bar, the favourite tiles, the live cards and the
/// overview's cards. Set by the app; views made afterwards follow it.
@MainActor
public enum RelayTextSize {
    /// The list text size over the default (17 pt): 1 by default, about 0.82 to 1.9 at the ends of Telegram's range.
    public static var scale: CGFloat = 1.0

    /// Telegram's rounding of a scaled size (`floor`, as its `AlertControllerTheme` and list items do).
    public static func size(_ base: CGFloat) -> CGFloat {
        return floor(base * self.scale * 2.0) / 2.0
    }

    public static func font(_ base: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        return .systemFont(ofSize: self.size(base), weight: weight)
    }

    /// A line of `font`, rounded up to a point (for the views that lay their labels out by hand).
    public static func lineHeight(_ font: UIFont) -> CGFloat {
        return ceil(font.lineHeight)
    }
}
