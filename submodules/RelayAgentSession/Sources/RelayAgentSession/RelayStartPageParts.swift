import Foundation
import UIKit
import RelayBrowserKit

/// The start page's colours (the lab's `start-relay-*` palette, light and dark): the browser sets the style on the view
/// from Telegram's theme.
public enum RelayHubPalette {
    /// Telegram's theme for the hub's background, cards and links (the person's theme and accent colour; pipeline
    /// BROW-016: fixed iOS colours). The app sets it from `presentationData.theme` on every theme change; the defaults
    /// are the lab's. Kept per style behind dynamic colours (rc-2): the views set them once, and a switch to night
    /// mode with the start page or its typing list open flips their style; fixed colours left them in the old theme
    /// (a white list with white text).
    public static func apply(background: UIColor, card: UIColor, link: UIColor, isDark: Bool) {
        self.themeColors[isDark] = (background, card, link)
    }

    private static var themeColors: [Bool: (background: UIColor, card: UIColor, link: UIColor)] = [:]

    private static func fromTheme(_ pick: @escaping ((background: UIColor, card: UIColor, link: UIColor)) -> UIColor, _ fallback: UIColor) -> UIColor {
        return UIColor { traits in
            let colors = RelayHubPalette.themeColors[traits.userInterfaceStyle == .dark]
            return (colors.map(pick) ?? fallback).resolvedColor(with: traits)
        }
    }

    static func dynamic(_ dark: UInt32, _ light: UInt32, darkAlpha: CGFloat = 1.0, lightAlpha: CGFloat = 1.0) -> UIColor {
        return UIColor { traits in
            return traits.userInterfaceStyle == .dark ? UIColor(rgb: dark, alpha: darkAlpha) : UIColor(rgb: light, alpha: lightAlpha)
        }
    }

    static let background = fromTheme({ $0.background }, dynamic(0x000000, 0xFFFFFF))
    /// Cards, rows, tiles' backdrop (`--solid2`).
    static let card = fromTheme({ $0.card }, dynamic(0x2C2C2E, 0xF2F2F7))
    /// A card's quiet button (`--solid`).
    static let button = dynamic(0x1C1C1E, 0xFFFFFF)
    static let text = dynamic(0xFFFFFF, 0x000000)
    static let muted = dynamic(0xEBEBF5, 0x3C3C43, darkAlpha: 0.62, lightAlpha: 0.62)
    static let muted2 = dynamic(0xEBEBF5, 0x3C3C43, darkAlpha: 0.38, lightAlpha: 0.35)
    static let separator = dynamic(0xFFFFFF, 0x3C3C43, darkAlpha: 0.12, lightAlpha: 0.16)
    static let link = fromTheme({ $0.link }, dynamic(0x0A84FF, 0x007AFF))
    /// The agent (`--ag`) and its tint (`--ag2`).
    static let agent = dynamic(0x8B74FF, 0x6E56CF)
    static let agentTint = dynamic(0x8B74FF, 0x6E56CF, darkAlpha: 0.18, lightAlpha: 0.12)
    /// Needs you (`--need`, `--need2`).
    static let need = dynamic(0xFF9F0A, 0xF08C00)
    static let needTint = dynamic(0xFF9F0A, 0xFF9500, darkAlpha: 0.16, lightAlpha: 0.14)
}

extension UIColor {
    convenience init(rgb: UInt32, alpha: CGFloat = 1.0) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255.0, green: CGFloat((rgb >> 8) & 0xFF) / 255.0, blue: CGFloat(rgb & 0xFF) / 255.0, alpha: alpha)
    }
}

/// A section's title in capitals with an optional action on the right («Все · 4», «Изменить»).
final class RelayHubHeader: UIView {
    /// 17 at Telegram's default text size (QA B17).
    static var height: CGFloat {
        return max(17.0, RelayTextSize.lineHeight(RelayTextSize.font(13.0, weight: .semibold)))
    }

    let label = UILabel()
    let action = UIButton(type: .system)
    var onAction: (() -> Void)?

    init(title: String, action: String?, identifier: String) {
        super.init(frame: .zero)
        self.label.text = title.uppercased()
        self.label.font = RelayTextSize.font(13.0, weight: .semibold)
        self.label.textColor = RelayHubPalette.muted
        self.label.accessibilityTraits = .header
        self.label.accessibilityLabel = title
        self.addSubview(self.label)
        self.setAction(action)
        self.action.titleLabel?.font = RelayTextSize.font(13.0, weight: .medium)
        self.action.setTitleColor(RelayHubPalette.link, for: .normal)
        self.action.contentHorizontalAlignment = .right
        self.action.accessibilityIdentifier = identifier
        self.action.addAction(UIAction { [weak self] _ in self?.onAction?() }, for: .touchUpInside)
        self.addSubview(self.action)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func setAction(_ title: String?) {
        self.action.setTitle(title, for: .normal)
        self.action.isHidden = title == nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        let actionWidth = self.action.isHidden ? 0.0 : min(size.width / 2.0, self.action.sizeThatFits(CGSize(width: size.width, height: size.height)).width + 4.0)
        self.label.frame = CGRect(x: 0.0, y: 0.0, width: size.width - actionWidth - 8.0, height: size.height)
        // A taller touch target than the line.
        self.action.frame = CGRect(x: size.width - actionWidth, y: -10.0, width: actionWidth, height: size.height + 20.0)
    }
}

/// A site's icon: its glyph on its colour.
final class RelayHubBadgeView: UIView {
    private let label = UILabel()

    init(badge: SiteBadge, size: CGFloat, radius: CGFloat, font: CGFloat) {
        super.init(frame: CGRect(x: 0.0, y: 0.0, width: size, height: size))
        self.isUserInteractionEnabled = false
        self.backgroundColor = UIColor(rgb: badge.color)
        self.layer.cornerRadius = radius
        self.layer.cornerCurve = .continuous
        self.clipsToBounds = true
        self.label.text = badge.glyph
        self.label.textAlignment = .center
        self.label.textColor = UIColor(rgb: badge.textColor)
        let long = badge.glyph.count > 2
        self.label.font = .systemFont(ofSize: long ? floor(font * 0.62) : font, weight: .heavy)
        self.label.adjustsFontSizeToFitWidth = true
        self.label.minimumScaleFactor = 0.5
        self.addSubview(self.label)
    }

    /// An emoji or a letter on a colour (an app's icon).
    convenience init(glyph: String, color: UInt32?, size: CGFloat, radius: CGFloat, font: CGFloat) {
        self.init(badge: SiteBadge(glyph: glyph, color: color ?? 0x5B8CFF), size: size, radius: radius, font: font)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.label.frame = self.bounds.insetBy(dx: 3.0, dy: 0.0)
    }
}

/// One row of a rounded list: an icon, a title, a second line, an optional trailing mark.
final class RelayHubRow: UIControl {
    let icon: UIView
    let title = UILabel()
    let detail = UILabel()
    let trailing = UILabel()
    let separator = UIView()

    init(icon: UIView, title: NSAttributedString, detail: NSAttributedString, trailing: String?, identifier: String) {
        self.icon = icon
        super.init(frame: .zero)
        self.accessibilityIdentifier = identifier
        self.isAccessibilityElement = true
        self.accessibilityLabel = title.string + ", " + detail.string
        self.accessibilityTraits = .link
        self.icon.isUserInteractionEnabled = false
        self.addSubview(self.icon)
        self.title.attributedText = title
        self.title.lineBreakMode = .byTruncatingTail
        self.addSubview(self.title)
        self.detail.attributedText = detail
        self.detail.lineBreakMode = .byTruncatingTail
        self.addSubview(self.detail)
        if let trailing {
            self.trailing.text = trailing
            self.trailing.font = RelayTextSize.font(15.0)
            self.trailing.textColor = RelayHubPalette.muted2
            self.addSubview(self.trailing)
        }
        self.separator.backgroundColor = RelayHubPalette.separator
        self.addSubview(self.separator)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// 56 at Telegram's default text size; taller with a larger one (QA B17: list rows follow the text size).
    static var height: CGFloat {
        return max(56.0, 18.0 + RelayTextSize.lineHeight(RelayTextSize.font(15.0, weight: .medium)) + 1.0 + RelayTextSize.lineHeight(RelayTextSize.font(13.0)))
    }

    override var isHighlighted: Bool {
        didSet {
            self.backgroundColor = self.isHighlighted ? RelayHubPalette.separator : .clear
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        self.icon.frame = CGRect(x: 12.0, y: floor((size.height - 34.0) / 2.0), width: 34.0, height: 34.0)
        let textX: CGFloat = 57.0
        let trailingWidth: CGFloat = self.trailing.superview == nil ? 0.0 : 28.0
        let textWidth = size.width - textX - 12.0 - trailingWidth
        // The two lines centred in the row at any text size (20 + 17 at the default).
        let titleHeight = max(20.0, ceil(self.title.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height))
        let detailHeight = max(17.0, ceil(self.detail.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height))
        let top = max(9.0, floor((size.height - titleHeight - 1.0 - detailHeight) / 2.0))
        self.title.numberOfLines = 1
        self.detail.numberOfLines = 1
        self.title.frame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
        self.detail.frame = CGRect(x: textX, y: top + titleHeight + 1.0, width: textWidth, height: detailHeight)
        self.trailing.frame = CGRect(x: size.width - 12.0 - trailingWidth, y: 0.0, width: trailingWidth, height: size.height)
        self.trailing.textAlignment = .right
        self.separator.frame = CGRect(x: textX, y: size.height - 0.5, width: size.width - textX, height: 0.5)
    }

    /// `text` with every case-insensitive occurrence of `query` in the link colour (the lab's `.hl`).
    static func highlighted(_ text: String, query: String, font: UIFont, color: UIColor, highlight: UIColor, highlightFont: UIFont? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return result
        }
        let ns = text as NSString
        var range = NSRange(location: 0, length: ns.length)
        while range.length > 0 {
            let found = ns.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: range)
            if found.location == NSNotFound {
                break
            }
            result.addAttributes([.foregroundColor: highlight, .font: highlightFont ?? font], range: found)
            range = NSRange(location: found.location + found.length, length: ns.length - found.location - found.length)
        }
        return result
    }
}

/// Rows in one rounded box.
final class RelayHubRowsBox: UIView {
    private(set) var rows: [RelayHubRow] = []

    init(rows: [RelayHubRow]) {
        super.init(frame: .zero)
        self.backgroundColor = RelayHubPalette.card
        self.layer.cornerRadius = 16.0
        self.layer.cornerCurve = .continuous
        self.clipsToBounds = true
        self.rows = rows
        for row in rows {
            self.addSubview(row)
        }
        rows.last?.separator.isHidden = true
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    var height: CGFloat {
        return CGFloat(self.rows.count) * RelayHubRow.height
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (index, row) in self.rows.enumerated() {
            row.frame = CGRect(x: 0.0, y: CGFloat(index) * RelayHubRow.height, width: self.bounds.width, height: RelayHubRow.height)
        }
    }
}

/// Requests for the bot as capsules that wrap (the lab's `.chips`).
final class RelayHubChips: UIView {
    private(set) var buttons: [UIButton] = []

    /// `bold`: the typing suggestions' chips (the label bold, in the agent's colour); else the start page's.
    init(labels: [String], bold: Bool, identifiers: [String], action: @escaping (Int) -> Void) {
        super.init(frame: .zero)
        for (index, label) in labels.enumerated() {
            var configuration = UIButton.Configuration.plain()
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 8.0, leading: 12.0, bottom: 8.0, trailing: 14.0)
            let text = NSMutableAttributedString(string: "✨  ", attributes: [.font: UIFont.systemFont(ofSize: 13.5)])
            text.append(NSAttributedString(string: label, attributes: [
                .font: bold ? UIFont.systemFont(ofSize: 14.5, weight: .semibold) : UIFont.systemFont(ofSize: 14.0),
                .foregroundColor: bold ? RelayHubPalette.agent : RelayHubPalette.text,
            ]))
            configuration.attributedTitle = AttributedString(text)
            configuration.titleLineBreakMode = .byTruncatingTail
            configuration.background.backgroundColor = RelayHubPalette.agentTint
            configuration.background.cornerRadius = 17.0
            let button = UIButton(configuration: configuration)
            button.accessibilityIdentifier = identifiers.count > index ? identifiers[index] : nil
            button.accessibilityLabel = label
            button.addAction(UIAction { _ in action(index) }, for: .touchUpInside)
            self.buttons.append(button)
            self.addSubview(button)
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    private func frames(width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0.0
        var y: CGFloat = 0.0
        let height: CGFloat = 36.0
        for button in self.buttons {
            let fit = button.sizeThatFits(CGSize(width: width, height: height))
            let w = min(width, ceil(fit.width))
            if x > 0.0, x + w > width {
                x = 0.0
                y += height + 8.0
            }
            frames.append(CGRect(x: x, y: y, width: w, height: height))
            x += w + 8.0
        }
        return frames
    }

    func height(width: CGFloat) -> CGFloat {
        return self.frames(width: width).last?.maxY ?? 0.0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (button, frame) in zip(self.buttons, self.frames(width: self.bounds.width)) {
            button.frame = frame
        }
    }
}
