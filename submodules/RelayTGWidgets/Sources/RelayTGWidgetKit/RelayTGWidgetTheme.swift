import Foundation
import UIKit
import MessageWidget
import WidgetCoreValues

/// A widget's palette from Relay's colours (sdk-v1 §2.3, §2.4, §5.1; upstream's `messageWidgetTheme` is the reference):
/// every key of `themeParams` as lowercase `#rrggbb`, colours with alpha composited over `background`, which is itself
/// composited over white (light) or black (dark). Telegram-free: the chat's bubble and the Apps tab's glass both fill it.
public struct RelayTGWidgetPalette: Equatable {
    public var dark: Bool
    /// What the widget sits on: the bubble's fill, or the glass's average tint.
    public var background: UIColor
    public var text: UIColor
    public var secondaryText: UIColor
    public var link: UIColor
    public var accent: UIColor
    public var button: UIColor
    public var buttonText: UIColor
    public var destructive: UIColor
    /// The message text's size in pt (Relay's Text Size), its line height and the text bubble's insets.
    public var fontSize: CGFloat
    public var lineHeight: CGFloat
    public var textInsets: UIEdgeInsets

    public init(dark: Bool, background: UIColor, text: UIColor, secondaryText: UIColor, link: UIColor, accent: UIColor, button: UIColor, buttonText: UIColor, destructive: UIColor, fontSize: CGFloat = 17.0, lineHeight: CGFloat = 1.3, textInsets: UIEdgeInsets = UIEdgeInsets(top: 6.0, left: 11.0, bottom: 6.0, right: 11.0)) {
        self.dark = dark
        self.background = background
        self.text = text
        self.secondaryText = secondaryText
        self.link = link
        self.accent = accent
        self.button = button
        self.buttonText = buttonText
        self.destructive = destructive
        self.fontSize = fontSize
        self.lineHeight = lineHeight
        self.textInsets = textInsets
    }

    public var theme: MessageWidgetInstance.Theme {
        let base: UIColor = self.dark ? .black : .white
        let background = RelayTGWidgetPalette.composite(self.background, alpha: 1.0, over: base)
        let hex: (UIColor) -> String = { color in
            RelayTGWidgetPalette.hex(RelayTGWidgetPalette.composite(color, alpha: 1.0, over: background))
        }
        let backgroundHex = RelayTGWidgetPalette.hex(background)
        let params: [String: String] = [
            "bg_color": backgroundHex,
            "text_color": hex(self.text),
            "hint_color": hex(self.secondaryText),
            "link_color": hex(self.link),
            "button_color": hex(self.button),
            "button_text_color": hex(self.buttonText),
            "secondary_bg_color": RelayTGWidgetPalette.hex(RelayTGWidgetPalette.composite(self.accent, alpha: 0.1, over: background)),
            "accent_text_color": hex(self.accent),
            "subtitle_text_color": hex(self.secondaryText),
            "destructive_text_color": hex(self.destructive),
            "section_bg_color": backgroundHex,
            "section_header_text_color": hex(self.secondaryText),
            "section_separator_color": RelayTGWidgetPalette.hex(RelayTGWidgetPalette.composite(self.secondaryText, alpha: 0.25, over: background)),
            "header_bg_color": backgroundHex,
            "bottom_bar_bg_color": backgroundHex,
        ]
        return MessageWidgetInstance.Theme(
            colorScheme: self.dark ? .dark : .light,
            params: params,
            button: MessageWidgetInstance.Theme.ButtonTokens(bg: params["button_color"], text: params["button_text_color"]),
            text: MessageWidgetInstance.Theme.TextTokens(
                fontSize: Double(self.fontSize),
                lineHeight: Double(self.lineHeight),
                padding: RelayTGWidgetPalette.px((self.textInsets.top + self.textInsets.bottom) / 2.0) + " " + RelayTGWidgetPalette.px(self.textInsets.left)
            )
        )
    }

    static func px(_ value: CGFloat) -> String {
        let rounded = (Double(value) * 1000.0).rounded() / 1000.0
        return (rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)) + "px"
    }

    static func composite(_ color: UIColor, alpha: CGFloat, over base: UIColor) -> UIColor {
        var r: CGFloat = 0.0, g: CGFloat = 0.0, b: CGFloat = 0.0, a: CGFloat = 0.0
        var br: CGFloat = 0.0, bg: CGFloat = 0.0, bb: CGFloat = 0.0, ba: CGFloat = 0.0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        base.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        let t = max(0.0, min(1.0, a * alpha))
        return UIColor(red: r * t + br * (1.0 - t), green: g * t + bg * (1.0 - t), blue: b * t + bb * (1.0 - t), alpha: 1.0)
    }

    static func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0.0, g: CGFloat = 0.0, b: CGFloat = 0.0, a: CGFloat = 0.0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let channel: (CGFloat) -> Int = { value in
            return Int((max(0.0, min(1.0, value)) * 255.0).rounded())
        }
        return String(format: "#%02x%02x%02x", channel(r), channel(g), channel(b))
    }
}
