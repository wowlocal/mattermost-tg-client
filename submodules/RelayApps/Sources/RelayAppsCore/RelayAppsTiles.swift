import Foundation
import UIKit
import WebKit

/// What sits behind a widget (the benchmark compares them): the host's glass (`RelayGlass.make`; Relay's is
/// `GlassBackgroundView`: UIGlassEffect on iOS 26+), the demo's blur (`UIBlurEffect` with a fill and a hairline), or a flat translucent fill.
public enum RelayTileGlass: String, CaseIterable {
    case liquid
    case blur
    case none
}

/// One widget's surface: glass, then the transparent web view, then its snapshot over it until the live page is
/// ready (and while scrolling under the `snapshotWhileScrolling` policy). Clipped to the glass's rounded rect. A
/// widget that runs natively (`RelayNativeWidgetHost`) shows its transparent view in `nativeContainer` instead, over
/// the same glass; the web container, snapshot and placeholder are then hidden.
final class RelayWidgetTileView: UIView {
    var key: RelayWidgetHost.Key?
    private(set) var glassStyle: RelayTileGlass = .liquid
    private var liquid: RelayGlassSurface?
    private var blur: UIVisualEffectView?
    private let fill = UIView()
    private let clip = UIView()
    let webContainer = UIView()
    /// The native widget's view (`showNative`), when the widget runs natively.
    let nativeContainer = UIView()
    private(set) var showsNative = false
    private let snapshotView = UIImageView()
    private let placeholder = UILabel()
    /// Under the placeholder's glyph: the widget's name, so a tile that has not drawn yet still says what it is.
    private let placeholderTitle = UILabel()
    /// The placeholder's strength: readable on dark glass too (QA review 37; it was 0.35).
    private static let placeholderAlpha: CGFloat = 0.8
    private(set) var liveShown = false
    private var isDark = false
    var cornerRadius: CGFloat = 22.0 {
        didSet {
            self.setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.fill.isUserInteractionEnabled = false
        self.clip.clipsToBounds = true
        self.clip.layer.cornerCurve = .continuous
        self.webContainer.clipsToBounds = true
        self.nativeContainer.clipsToBounds = true
        self.nativeContainer.isHidden = true
        self.snapshotView.contentMode = .topLeft
        self.snapshotView.isUserInteractionEnabled = false
        self.snapshotView.alpha = 0.0
        self.placeholder.textAlignment = .center
        self.placeholder.font = .systemFont(ofSize: 30.0)
        self.placeholder.alpha = RelayWidgetTileView.placeholderAlpha
        self.placeholder.isUserInteractionEnabled = false
        self.placeholderTitle.textAlignment = .center
        self.placeholderTitle.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.placeholderTitle.numberOfLines = 1
        self.placeholderTitle.lineBreakMode = .byTruncatingTail
        self.placeholder.addSubview(self.placeholderTitle)
        self.addSubview(self.fill)
        self.addSubview(self.clip)
        self.clip.addSubview(self.webContainer)
        self.clip.addSubview(self.nativeContainer)
        self.clip.addSubview(self.snapshotView)
        self.clip.addSubview(self.placeholder)
        self.setGlass(.liquid, isDark: false)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func setGlass(_ style: RelayTileGlass, isDark: Bool) {
        let changed = style != self.glassStyle || isDark != self.isDark || (style == .liquid && self.liquid == nil) || (style == .blur && self.blur == nil)
        self.glassStyle = style
        self.isDark = isDark
        guard changed else {
            return
        }
        self.liquid?.removeFromSuperview()
        self.liquid = nil
        self.blur?.removeFromSuperview()
        self.blur = nil
        self.fill.layer.borderWidth = 0.0
        switch style {
        case .liquid:
            let glass = RelayGlass.make()
            glass.frame = self.bounds
            glass.isUserInteractionEnabled = false
            self.insertSubview(glass, at: 0)
            self.liquid = glass
            self.fill.backgroundColor = .clear
        case .blur:
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: isDark ? .systemThinMaterialDark : .systemThinMaterialLight))
            blur.isUserInteractionEnabled = false
            blur.clipsToBounds = true
            blur.layer.cornerCurve = .continuous
            self.insertSubview(blur, at: 0)
            self.blur = blur
            self.fill.backgroundColor = isDark ? UIColor(white: 1.0, alpha: 0.06) : UIColor(white: 1.0, alpha: 0.28)
            self.fill.layer.borderWidth = 0.5
            self.fill.layer.borderColor = (isDark ? UIColor(white: 1.0, alpha: 0.16) : UIColor(white: 0.0, alpha: 0.07)).cgColor
        case .none:
            self.fill.backgroundColor = isDark ? UIColor(white: 1.0, alpha: 0.08) : UIColor(white: 1.0, alpha: 0.6)
        }
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.fill.frame = bounds
        self.fill.layer.cornerRadius = self.cornerRadius
        self.fill.layer.cornerCurve = .continuous
        if let liquid = self.liquid {
            liquid.frame = bounds
            liquid.updateGlass(size: bounds.size, cornerRadius: self.cornerRadius, isDark: self.isDark)
        }
        if let blur = self.blur {
            blur.frame = bounds
            blur.layer.cornerRadius = self.cornerRadius
        }
        self.clip.frame = bounds
        self.clip.layer.cornerRadius = self.cornerRadius
        self.webContainer.frame = bounds
        for view in self.webContainer.subviews {
            view.frame = bounds
        }
        self.nativeContainer.frame = bounds
        for view in self.nativeContainer.subviews {
            view.frame = bounds
        }
        self.snapshotView.frame = bounds
        self.placeholder.frame = bounds
        // The glyph is centred; the name sits under it.
        self.placeholderTitle.frame = CGRect(x: 12.0, y: bounds.midY + 22.0, width: max(0.0, bounds.width - 24.0), height: 18.0)
    }

    /// The tile as drawn now without its rounded clip (the morph clips it to the glass's shape at every frame): its
    /// web or native content, snapshot and placeholder, each as it shows. A snapshot of the rounded tile scaled up
    /// has corners larger than the card's, which showed the glass beside them.
    func flatPicture() -> UIView {
        let picture = UIView(frame: self.bounds)
        picture.clipsToBounds = true
        for view in self.clip.subviews where !view.isHidden && view.alpha > 0.01 {
            guard let copy = view.snapshotView(afterScreenUpdates: false) else { continue }
            copy.frame = view.frame
            copy.alpha = view.alpha
            copy.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            picture.addSubview(copy)
        }
        return picture
    }

    /// The widget runs natively: its view in the native container, nothing of the web renderer over it.
    func showNative(_ view: UIView) {
        if view.superview !== self.nativeContainer {
            self.nativeContainer.subviews.forEach { $0.removeFromSuperview() }
            view.frame = self.bounds
            self.nativeContainer.addSubview(view)
        }
        self.showsNative = true
        self.nativeContainer.isHidden = false
        self.webContainer.isHidden = true
        self.snapshotView.alpha = 0.0
        self.placeholder.alpha = 0.0
    }

    /// The native view went (to its host's LRU): the tile is the web renderer's again.
    func hideNative() {
        guard self.showsNative || !self.nativeContainer.subviews.isEmpty else {
            return
        }
        self.showsNative = false
        self.nativeContainer.subviews.forEach { $0.removeFromSuperview() }
        self.nativeContainer.isHidden = true
        self.webContainer.isHidden = false
        if !self.liveShown {
            self.placeholder.alpha = self.snapshotView.alpha > 0.0 ? 0.0 : RelayWidgetTileView.placeholderAlpha
        }
    }

    func setPlaceholder(_ text: String?, title: String? = nil, color: UIColor? = nil) {
        self.placeholder.text = text
        self.placeholderTitle.text = title
        if let color {
            self.placeholder.textColor = color
            self.placeholderTitle.textColor = color
        }
    }

    /// The live web view comes into the tile (from the holder or another tile) without reloading.
    func adopt(_ webView: WKWebView) {
        if webView.superview !== self.webContainer {
            self.webContainer.subviews.forEach { $0.removeFromSuperview() }
            webView.frame = self.bounds
            self.webContainer.addSubview(webView)
        }
    }

    /// Shows the snapshot over the web view (or the placeholder when there is none). A tile showing its native view
    /// keeps it: the web host may still hold this tile, and its snapshot or page over the native view drew the widget
    /// twice (QA review 35).
    func showSnapshot(_ image: UIImage?, animated: Bool) {
        self.liveShown = false
        if self.showsNative {
            if let image {
                self.snapshotView.image = image
            }
            self.snapshotView.alpha = 0.0
            self.placeholder.alpha = 0.0
            self.webContainer.isHidden = true
            return
        }
        if let image {
            self.snapshotView.image = image
            self.snapshotView.alpha = 1.0
            self.placeholder.alpha = 0.0
        } else {
            self.snapshotView.alpha = 0.0
            self.placeholder.alpha = RelayWidgetTileView.placeholderAlpha
        }
    }

    /// A newer snapshot; what shows does not change.
    func updateSnapshot(_ image: UIImage?) {
        if let image {
            self.snapshotView.image = image
            if !self.liveShown, !self.showsNative {
                self.snapshotView.alpha = 1.0
                self.placeholder.alpha = 0.0
            }
        }
    }

    /// The live page is ready: the snapshot fades out over it.
    func revealLive(animated: Bool) {
        self.liveShown = true
        // A native tile keeps its web container hidden: the web page under the native view was a second render.
        self.webContainer.isHidden = self.showsNative
        if animated && self.snapshotView.alpha > 0.0 {
            UIView.animate(withDuration: 0.2) {
                self.snapshotView.alpha = 0.0
                self.placeholder.alpha = 0.0
            }
        } else {
            self.snapshotView.alpha = 0.0
            self.placeholder.alpha = 0.0
        }
    }

    func setLiveHidden(_ hidden: Bool) {
        self.webContainer.isHidden = hidden || self.showsNative
        if hidden {
            self.liveShown = false
        }
    }

    /// The tile is reused for something else.
    func clear() {
        self.key = nil
        self.liveShown = false
        self.webContainer.isHidden = false
        self.webContainer.subviews.forEach { $0.removeFromSuperview() }
        self.snapshotView.image = nil
        self.snapshotView.alpha = 0.0
        self.placeholder.alpha = RelayWidgetTileView.placeholderAlpha
    }
}

/// An app's icon (emoji on its colour), or the Browser: icon, name, and one status line (the data's age).
final class RelayAppCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
    var menuProvider: (() -> UIMenu?)?
    var onMenu: ((Bool) -> Void)?
    let iconView = UIView()
    private let emojiLabel = UILabel()
    private let symbolView = UIImageView()
    private let badgeLabel = PaddedLabel()
    private let nameLabel = UILabel()
    private let ageLabel = UILabel()
    /// "Always Show" (relevance, design §5.2): a small pin in the corner.
    private let pinView = RelayTilePin()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.iconView.layer.cornerRadius = 14.0
        self.iconView.layer.cornerCurve = .continuous
        self.emojiLabel.font = .systemFont(ofSize: 30.0)
        self.emojiLabel.textAlignment = .center
        self.badgeLabel.font = .systemFont(ofSize: 9.0, weight: .bold)
        self.badgeLabel.textColor = .white
        self.badgeLabel.layer.cornerRadius = 8.0
        self.badgeLabel.clipsToBounds = true
        self.badgeLabel.textAlignment = .center
        self.nameLabel.font = .systemFont(ofSize: 12.0, weight: .medium)
        self.nameLabel.textAlignment = .center
        self.nameLabel.numberOfLines = 1
        self.nameLabel.lineBreakMode = .byTruncatingTail
        self.ageLabel.font = .systemFont(ofSize: 10.0, weight: .medium)
        self.ageLabel.textAlignment = .center
        self.contentView.addSubview(self.iconView)
        self.iconView.addSubview(self.emojiLabel)
        self.symbolView.contentMode = .center
        self.symbolView.tintColor = .white
        self.symbolView.isHidden = true
        self.iconView.addSubview(self.symbolView)
        self.contentView.addSubview(self.pinView)
        self.contentView.addSubview(self.badgeLabel)
        self.contentView.addSubview(self.nameLabel)
        self.contentView.addSubview(self.ageLabel)
        self.addInteraction(UIContextMenuInteraction(delegate: self))
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: self.isHighlighted ? 0.08 : 0.2) {
                self.iconView.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
                self.iconView.alpha = self.isHighlighted ? 0.85 : 1.0
            }
        }
    }

    /// The Browser tile: a globe on a neutral colour; no bot, badge, age or menu.
    func setPinned(_ pinned: Bool) {
        self.pinView.isHidden = !pinned
        self.setNeedsLayout()
    }

    func configureBrowser(theme: RelayAppsTheme) {
        self.menuProvider = nil
        self.iconView.backgroundColor = UIColor(red: 0.46, green: 0.49, blue: 0.54, alpha: 1.0)
        self.emojiLabel.isHidden = true
        self.symbolView.isHidden = false
        self.symbolView.image = UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 30.0, weight: .regular))
        self.nameLabel.text = "Browser"
        self.nameLabel.textColor = theme.primaryText
        self.ageLabel.text = nil
        self.badgeLabel.isHidden = true
        self.accessibilityIdentifier = "relay-apps-browser"
        self.accessibilityLabel = "Browser"
        self.setNeedsLayout()
    }

    /// `widgetOnly`: the icon of a widget-only app, shown while none of its widgets is on the tab; a tap brings them
    /// back.
    func configure(app: RelayAppSummary, badge: String?, theme: RelayAppsTheme, widgetOnly: Bool = false) {
        self.pinView.ring = theme.background
        self.emojiLabel.isHidden = false
        self.symbolView.isHidden = true
        self.iconView.backgroundColor = RelayAppCell.color(app.color, fallbackSeed: app.id)
        self.emojiLabel.text = (app.icon?.isEmpty == false ? app.icon : nil) ?? String(app.name.prefix(1)).uppercased()
        self.emojiLabel.textColor = .white
        self.nameLabel.text = app.name
        self.nameLabel.textColor = theme.primaryText
        if let badge {
            self.badgeLabel.text = badge.uppercased()
            self.badgeLabel.backgroundColor = badge == "New" ? UIColor.systemGreen : UIColor.systemBlue
            self.badgeLabel.isHidden = false
        } else {
            self.badgeLabel.isHidden = true
        }
        var age = ""
        if let updated = app.dataUpdatedAt, updated > 0 {
            age = "● data \(relayAppAge(sinceMs: updated))"
            let minutes = (Date().timeIntervalSince1970 * 1000.0 - Double(updated)) / 60000.0
            self.ageLabel.textColor = minutes < 15.0 ? UIColor.systemGreen : (minutes < 120.0 ? UIColor.systemOrange : UIColor.systemRed)
        } else if app.headVersion == nil {
            age = "no version yet"
            self.ageLabel.textColor = theme.secondaryText
        } else {
            age = "updated \(relayAppAge(sinceMs: app.updatedAt))"
            self.ageLabel.textColor = theme.secondaryText
        }
        self.ageLabel.text = age
        self.accessibilityIdentifier = "relay-app-\(app.id)"
        // The bot moved off the tile (no room at 75 pt); it is in the label and the menu's title.
        self.accessibilityLabel = [app.name, "by \(app.botName)", badge, age, widgetOnly ? "widgets hidden" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        self.accessibilityHint = widgetOnly ? "Shows the app's widgets again" : nil
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.contentView.bounds.width
        let icon = RelayAppsGridMetrics.iconSize
        self.iconView.frame = CGRect(x: floor((width - icon) / 2.0), y: 0.0, width: icon, height: icon)
        self.emojiLabel.frame = self.iconView.bounds
        self.symbolView.frame = self.iconView.bounds
        let badgeSize = self.badgeLabel.sizeThatFits(CGSize(width: width, height: 16.0))
        let badgeWidth = max(16.0, badgeSize.width)
        self.badgeLabel.frame = CGRect(x: min(width - badgeWidth, self.iconView.frame.maxX - badgeWidth + 8.0), y: -6.0, width: badgeWidth, height: 16.0)
        self.pinView.frame = RelayTilePin.frame(in: self.iconView.frame, inset: RelayTilePin.iconInset, badge: self.badgeLabel.isHidden ? nil : self.badgeLabel.frame)
        self.nameLabel.frame = CGRect(x: -6.0, y: self.iconView.frame.maxY + 6.0, width: width + 12.0, height: 15.0)
        self.ageLabel.frame = CGRect(x: -8.0, y: self.nameLabel.frame.maxY + 2.0, width: width + 16.0, height: 13.0)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu = self.menuProvider?() else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        self.onMenu?(true)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        self.onMenu?(false)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: self.iconView.bounds, cornerRadius: self.iconView.layer.cornerRadius)
        return UITargetedPreview(view: self.iconView, parameters: parameters)
    }

    /// The morph flies this icon's picture: the icon itself is hidden meanwhile (its name and status stay).
    /// `isHidden`, not alpha: the highlight animates the icon's alpha.
    func setMorphHidden(_ hidden: Bool) {
        self.iconView.isHidden = hidden
    }

    /// The icon as an image (the morph's picture of it).
    func iconImage() -> UIImage {
        let renderer = UIGraphicsImageRenderer(bounds: self.iconView.bounds)
        return renderer.image { context in
            self.iconView.layer.render(in: context.cgContext)
        }
    }

    static func color(_ raw: String?, fallbackSeed: String) -> UIColor {
        if let raw, let color = UIColor(relayHex: raw) {
            return color
        }
        let palette: [UInt32] = [0x2A9DF4, 0x34C759, 0xFF9500, 0xAF52DE, 0xFF2D55, 0x5AC8FA, 0x5856D6, 0xFFCC00]
        let hash = fallbackSeed.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        let value = palette[Int(hash % UInt32(palette.count))]
        return UIColor(red: CGFloat((value >> 16) & 0xff) / 255.0, green: CGFloat((value >> 8) & 0xff) / 255.0, blue: CGFloat(value & 0xff) / 255.0, alpha: 1.0)
    }
}

/// A widget: its glass tile filling its 2- or 4-row slot, with no name under it (docs/relay-apps-layout.md: the
/// space goes to the widget; VoiceOver still reads its name and its app's).
final class RelayWidgetCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
    var menuProvider: (() -> UIMenu?)?
    var onMenu: ((Bool) -> Void)?
    let tile = RelayWidgetTileView()
    private let badgeLabel = PaddedLabel()
    /// "Always Show" (relevance, design §5.2): a small pin in the corner.
    private let pinView = RelayTilePin()
    private(set) var glassSize: CGSize = .zero
    private(set) var interactive = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.badgeLabel.font = .systemFont(ofSize: 9.0, weight: .bold)
        self.badgeLabel.textColor = .white
        self.badgeLabel.backgroundColor = .systemGreen
        self.badgeLabel.layer.cornerRadius = 8.0
        self.badgeLabel.clipsToBounds = true
        self.badgeLabel.textAlignment = .center
        self.badgeLabel.text = "NEW"
        self.contentView.addSubview(self.tile)
        self.contentView.addSubview(self.badgeLabel)
        self.contentView.addSubview(self.pinView)
        self.addInteraction(UIContextMenuInteraction(delegate: self))
        // A pointer (iPad trackpad, the app on a Mac) lifts the tile a little.
        self.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(self.hovered(_:))))
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override var isHighlighted: Bool {
        didSet {
            guard !self.interactive else { return }
            UIView.animate(withDuration: self.isHighlighted ? 0.08 : 0.22) {
                self.tile.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.96, y: 0.96) : .identity
            }
        }
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard !self.isHighlighted else { return }
        let inside = recognizer.state == .began || recognizer.state == .changed
        UIView.animate(withDuration: 0.15) {
            self.tile.transform = inside ? CGAffineTransform(scaleX: 1.02, y: 1.02) : .identity
        }
    }

    /// `opens`: a tap opens the app (false: a widget-only app, or `"opens": false`; the press still bounces).
    func configure(app: RelayAppSummary, spec: RelayWidgetSpec, size: RelayWidgetSize, glassSize: CGSize, fresh: Bool, glass: RelayTileGlass, theme: RelayAppsTheme, opens: Bool = true) {
        self.pinView.ring = theme.background
        self.glassSize = glassSize
        self.interactive = spec.interactive
        self.tile.cornerRadius = RelayAppsGridMetrics.cornerRadius(size)
        self.tile.setGlass(glass, isDark: theme.isDark)
        self.tile.setPlaceholder((app.icon?.isEmpty == false ? app.icon : nil) ?? String(app.name.prefix(1)).uppercased(), title: spec.name, color: theme.primaryText)
        self.badgeLabel.isHidden = !fresh
        self.setNeedsLayout()
        self.accessibilityIdentifier = "relay-widget-\(app.id)-\(spec.id)"
        // A plain widget is one button (it opens the app), or one element that opens nothing; an interactive one
        // leaves its page's controls reachable.
        self.isAccessibilityElement = !spec.interactive
        self.accessibilityTraits = opens ? .button : .staticText
        self.accessibilityLabel = "\(spec.name), \(app.name) widget"
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.contentView.bounds.width
        let size = self.glassSize == .zero ? CGSize(width: width, height: width) : self.glassSize
        self.tile.bounds = CGRect(origin: .zero, size: size)
        // Centred on whole points, as `RelayAppsGridLayout.glassFrame` places it (bounds and centre, not the frame:
        // the highlight scales the tile).
        self.tile.center = CGPoint(x: floor((width - size.width) / 2.0) + size.width / 2.0, y: size.height / 2.0)
        let badgeWidth = max(16.0, self.badgeLabel.sizeThatFits(CGSize(width: width, height: 16.0)).width)
        self.badgeLabel.frame = CGRect(x: floor((width + size.width) / 2.0) - badgeWidth + 6.0, y: -6.0, width: badgeWidth, height: 16.0)
        self.pinView.frame = RelayTilePin.frame(in: CGRect(x: floor((width - size.width) / 2.0), y: 0.0, width: size.width, height: size.height), inset: RelayTilePin.tileInset, badge: self.badgeLabel.isHidden ? nil : self.badgeLabel.frame)
    }

    func setPinned(_ pinned: Bool) {
        self.pinView.isHidden = !pinned
        self.setNeedsLayout()
    }

    /// The morph or the card flies this tile's picture: the tile (glass and widget) is hidden meanwhile.
    func setMorphHidden(_ hidden: Bool) {
        self.tile.isHidden = hidden
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu = self.menuProvider?() else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        self.onMenu?(true)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        self.onMenu?(false)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: self.tile.bounds, cornerRadius: self.tile.cornerRadius)
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: self.tile, parameters: parameters)
    }
}

/// The pin on an Always Show tile, the same on Apps and Hub tiles and on Android (lead decision): a white `pin.fill` on a
/// small opaque dark circle with a 1.5 pt ring in the background colour, straddling the tile's top-trailing corner as
/// the NEW badge does (centred on the top edge, `inset` in from the side, half outside the tile, so it covers no widget
/// text); with a badge in that corner it sits `badgeGap` leading of the badge on the same edge. Its superview must not
/// clip it.
final class RelayTilePin: UIImageView {
    static let size: CGFloat = 20.0
    static let ringWidth: CGFloat = 1.5
    /// The centre's distance in from the tile's trailing side.
    static let tileInset: CGFloat = 2.0
    static let iconInset: CGFloat = 2.0
    /// Between the pin and a badge beside it.
    static let badgeGap: CGFloat = 5.0

    /// The pin's frame on a tile whose frame is `tile`: centred on the top edge, `inset` in from the trailing side
    /// (leading in a right-to-left layout); with `badge` (a NEW or count badge in that corner), `badgeGap` leading of it.
    static func frame(in tile: CGRect, inset: CGFloat, badge: CGRect? = nil, rightToLeft: Bool = UIApplication.shared.userInterfaceLayoutDirection == .rightToLeft) -> CGRect {
        let size = RelayTilePin.size
        // Centred on the tile's top edge (QA review 36: lower, it sat on the widget's corner text), as high as a badge.
        let centreY = min(tile.minY, badge?.midY ?? tile.minY)
        if let badge {
            let x = rightToLeft ? badge.maxX + RelayTilePin.badgeGap : badge.minX - RelayTilePin.badgeGap - size
            return CGRect(x: x, y: centreY - size / 2.0, width: size, height: size)
        }
        let centreX = rightToLeft ? tile.minX + inset : tile.maxX - inset
        return CGRect(x: centreX - size / 2.0, y: centreY - size / 2.0, width: size, height: size)
    }

    /// The ring's colour: the surface behind the tiles.
    var ring: UIColor = .systemBackground {
        didSet {
            self.layer.borderColor = self.ring.cgColor
        }
    }

    init() {
        super.init(image: UIImage(systemName: "pin.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.0, weight: .bold)))
        self.contentMode = .center
        self.tintColor = .white
        // Opaque (QA review 36): a translucent disc showed the tile's edge through it as a seam.
        self.backgroundColor = UIColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1.0)
        self.layer.cornerRadius = RelayTilePin.size / 2.0
        self.layer.borderWidth = RelayTilePin.ringWidth
        self.layer.borderColor = self.ring.cgColor
        self.clipsToBounds = true
        self.isHidden = true
        self.accessibilityIdentifier = "relay-tile-pin"
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        self.layer.borderColor = self.ring.resolvedColor(with: self.traitCollection).cgColor
    }
}

final class PaddedLabel: UILabel {
    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let base = super.sizeThatFits(size)
        return CGSize(width: base.width + 10.0, height: base.height)
    }
}

extension UIColor {
    /// `#2a9df4`, `2a9df4`, `#abc`.
    convenience init?(relayHex raw: String) {
        var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        if text.count == 3 {
            text = text.map { "\($0)\($0)" }.joined()
        }
        guard text.count == 6, let value = UInt32(text, radix: 16) else {
            return nil
        }
        self.init(red: CGFloat((value >> 16) & 0xff) / 255.0, green: CGFloat((value >> 8) & 0xff) / 255.0, blue: CGFloat(value & 0xff) / 255.0, alpha: 1.0)
    }
}
