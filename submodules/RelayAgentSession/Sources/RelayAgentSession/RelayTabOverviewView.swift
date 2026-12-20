import Foundation
import UIKit
import RelayAppsCore
import RelayBrowserKit

/// The tab overview's content (docs/relay-browser-v2.md, 3.1; the lab's rec-tabs): the groups of cards in a grid, a
/// bar at the bottom with «+», the footer («Виталик · 2 · фон · 2») and «Готово». Telegram-free; the app's controller
/// (`RelayTabOverviewController`) gives it the model, the insets and the pictures, and acts on its callbacks.
public final class RelayTabOverviewView: UIView {
    public var onOpen: ((TabOverviewModel.Card) -> Void)?
    public var onClose: ((TabOverviewModel.Card) -> Void)?
    public var onPlayPause: ((TabOverviewModel.Card) -> Void)?
    /// «Стоп» on the agents' group.
    public var onStopAll: (() -> Void)?
    public var onNew: (() -> Void)?
    public var onDone: (() -> Void)?
    /// A card's long-press menu (nil: none).
    public var menuForCard: ((TabOverviewModel.Card) -> UIMenu?)?
    /// Browser UI v4 (UI4-5): a card swiped sideways crossed the point where letting go closes it (the app plays
    /// Telegram's tick; this view is Telegram-free).
    public var onSwipeTick: (() -> Void)?

    public private(set) var sections: [TabOverviewModel.Section] = []
    public private(set) var footer = ""
    private var strings = AgentStrings(.en)
    private let scrollView = UIScrollView()
    private var headers: [UILabel] = []
    private var stopButtons: [UIButton] = []
    private var cards: [String: RelayTabCardView] = [:]
    private let emptyLabel = UILabel()
    private let bar = UIView()
    private let newButton = UIButton(type: .system)
    private let footerLabel = UILabel()
    private let doneButton = UIButton(type: .system)
    private var images: [String: UIImage] = [:]

    /// The content's insets: `top` above the first group (the status bar and the island), `left`/`right` the band
    /// (iPhone Duo), `bottom` the safe area under the bar; the bar's own sides span the strip (`barLeft`, `barRight`).
    public var contentInsets = UIEdgeInsets.zero {
        didSet {
            if oldValue != self.contentInsets {
                self.setNeedsLayout()
            }
        }
    }
    public var barSideInsets: (left: CGFloat, right: CGFloat) = (0.0, 0.0) {
        didSet {
            self.setNeedsLayout()
        }
    }

    /// Favicon tiles' colours (`TabOverviewModel.colorCount`).
    static let tileColors: [UIColor] = [
        UIColor(red: 0.988, green: 0.522, blue: 0.027, alpha: 1.0),
        UIColor(red: 0.231, green: 0.482, blue: 1.0, alpha: 1.0),
        UIColor(red: 0.910, green: 0.349, blue: 0.047, alpha: 1.0),
        UIColor(red: 0.188, green: 0.820, blue: 0.345, alpha: 1.0),
        UIColor(red: 0.545, green: 0.455, blue: 1.0, alpha: 1.0),
        UIColor(red: 0.196, green: 0.196, blue: 0.220, alpha: 1.0),
        UIColor(red: 1.0, green: 0.271, blue: 0.227, alpha: 1.0),
        UIColor(red: 0.353, green: 0.784, blue: 0.980, alpha: 1.0)
    ]

    /// The Telegram theme's accent (the person's colour), for «Готово» and the current card's outline (QA B22:
    /// hard-coded system blue). Set by `applyTheme`.
    public private(set) var accentColor: UIColor = .systemBlue
    /// The Telegram theme's cell colour, the cards' background (pipeline BROW-016). Set by `applyTheme`.
    private var cardColor: UIColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.110, green: 0.110, blue: 0.118, alpha: 1.0) : .white }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.051, green: 0.055, blue: 0.071, alpha: 1.0) : UIColor(red: 0.949, green: 0.949, blue: 0.969, alpha: 1.0) }
        self.accessibilityIdentifier = "relay-tab-overview"
        self.scrollView.alwaysBounceVertical = true
        self.scrollView.showsVerticalScrollIndicator = false
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.addSubview(self.scrollView)
        self.emptyLabel.textColor = .secondaryLabel
        self.emptyLabel.font = RelayTextSize.font(17.0)
        self.emptyLabel.textAlignment = .center
        self.emptyLabel.isHidden = true
        self.scrollView.addSubview(self.emptyLabel)

        self.addSubview(self.bar)
        var plus = UIButton.Configuration.gray()
        plus.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20.0, weight: .regular))
        plus.cornerStyle = .capsule
        plus.baseForegroundColor = .label
        self.newButton.configuration = plus
        self.newButton.accessibilityIdentifier = "relay-tab-overview-new"
        self.newButton.addAction(UIAction { [weak self] _ in self?.onNew?() }, for: .touchUpInside)
        self.bar.addSubview(self.newButton)
        self.footerLabel.font = .systemFont(ofSize: 15.0)
        self.footerLabel.textColor = .secondaryLabel
        self.footerLabel.textAlignment = .center
        self.footerLabel.adjustsFontSizeToFitWidth = true
        self.footerLabel.minimumScaleFactor = 0.8
        self.bar.addSubview(self.footerLabel)
        self.doneButton.titleLabel?.font = .systemFont(ofSize: 18.0, weight: .semibold)
        self.doneButton.setTitleColor(.systemBlue, for: .normal)
        self.doneButton.accessibilityIdentifier = "relay-tab-overview-done"
        self.doneButton.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .touchUpInside)
        self.bar.addSubview(self.doneButton)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// Telegram's theme (pipeline BROW-016): the grouped background, the cards' colour, the accent, and the style the
    /// labels and «+» resolve in. The app applies it when the overview is made and on every theme change, as Telegram's
    /// controllers follow `presentationData` (BROW-078: the colours were statics the app set after this view was made,
    /// so it took the previous overview's background; and a switch with the browser open, auto-night at sunset, left
    /// the old background under the new theme's text).
    public func applyTheme(background: UIColor, card: UIColor, accent: UIColor, isDark: Bool) {
        self.overrideUserInterfaceStyle = isDark ? .dark : .light
        self.backgroundColor = background
        self.cardColor = card
        self.accentColor = accent
        self.doneButton.setTitleColor(accent, for: .normal)
        for view in self.cards.values {
            view.applyTheme(background: card, accent: accent)
        }
    }

    public func update(sections: [TabOverviewModel.Section], footer: String, strings: AgentStrings) {
        let changed = sections != self.sections || footer != self.footer || strings != self.strings
        self.sections = sections
        self.footer = footer
        self.strings = strings
        guard changed else {
            return
        }
        self.footerLabel.text = footer
        self.doneButton.setTitle(strings.done, for: .normal)
        self.newButton.accessibilityLabel = strings.openNewTab
        self.emptyLabel.text = strings.noTabs
        self.emptyLabel.isHidden = !sections.isEmpty
        self.accessibilityLanguage = strings.language.rawValue
        for header in self.headers {
            header.removeFromSuperview()
        }
        for button in self.stopButtons {
            button.removeFromSuperview()
        }
        self.headers = []
        self.stopButtons = []
        var live = Set<String>()
        for section in sections {
            let header = UILabel()
            header.text = section.title.uppercased(with: Locale(identifier: strings.language.rawValue))
            header.font = RelayTextSize.font(15.0, weight: .semibold)
            header.textColor = .secondaryLabel
            header.accessibilityTraits = .header
            self.scrollView.addSubview(header)
            self.headers.append(header)
            let stop = UIButton(type: .system)
            if let title = section.stop {
                stop.setTitle(title.uppercased(with: Locale(identifier: strings.language.rawValue)), for: .normal)
                stop.titleLabel?.font = RelayTextSize.font(15.0, weight: .semibold)
                stop.setTitleColor(.systemRed, for: .normal)
                stop.accessibilityIdentifier = "relay-tab-overview-stop-\(section.group.rawValue)"
                stop.addAction(UIAction { [weak self] _ in self?.onStopAll?() }, for: .touchUpInside)
            } else {
                stop.isHidden = true
            }
            self.scrollView.addSubview(stop)
            self.stopButtons.append(stop)
            for card in section.cards {
                let key = "\(section.group.rawValue)|\(card.id)"
                live.insert(key)
                let view: RelayTabCardView
                if let existing = self.cards[key] {
                    view = existing
                } else {
                    view = RelayTabCardView()
                    view.applyTheme(background: self.cardColor, accent: self.accentColor)
                    view.onOpen = { [weak self, weak view] in
                        guard let self, let card = view?.card else { return }
                        self.onOpen?(card)
                    }
                    view.onClose = { [weak self, weak view] in
                        guard let self, let card = view?.card else { return }
                        self.onClose?(card)
                    }
                    view.onPlayPause = { [weak self, weak view] in
                        guard let self, let card = view?.card else { return }
                        self.onPlayPause?(card)
                    }
                    view.menuProvider = { [weak self, weak view] in
                        guard let self, let card = view?.card else { return nil }
                        return self.menuForCard?(card)
                    }
                    view.onSwipeTick = { [weak self] in
                        self?.onSwipeTick?()
                    }
                    self.cards[key] = view
                    self.scrollView.addSubview(view)
                }
                view.update(card, strings: strings)
                if let image = self.images[card.id] {
                    view.setImage(image)
                }
            }
        }
        var removed = false
        for (key, view) in self.cards where !live.contains(key) {
            view.removeFromSuperview()
            self.cards[key] = nil
            removed = true
        }
        self.setNeedsLayout()
        // UI4-5: the cards after a closed one move up into its place (Safari's grid; Telegram's spring), not jump. Only
        // the cards that were there move: the rebuilt headers and any new card are placed at once (review 2: they flew
        // in from the corner).
        if removed, self.window != nil, self.bounds.width > 0.0 {
            var from: [String: CGPoint] = [:]
            for (key, view) in self.cards where view.bounds.width > 0.0 {
                from[key] = view.center
            }
            UIView.performWithoutAnimation {
                self.layoutIfNeeded()
            }
            for (key, view) in self.cards {
                guard let old = from[key], old != view.center else {
                    continue
                }
                let to = view.center
                view.center = old
                UIView.animate(withDuration: 0.4, delay: 0.0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0.0, options: [.allowUserInteraction, .beginFromCurrentState], animations: {
                    view.center = to
                })
            }
        }
    }

    /// The page's picture for the card with `id` (kept for the next update too).
    public func setThumbnail(id: String, image: UIImage) {
        self.images[id] = image
        for (key, view) in self.cards where key.hasSuffix("|\(id)") {
            view.setImage(image)
        }
    }

    /// The column count and a card's size for `width` (the band's).
    public static func grid(width: CGFloat) -> (columns: Int, card: CGSize) {
        let spacing: CGFloat = 12.0
        let columns = max(2, Int((width + spacing) / (180.0 + spacing)))
        let cardWidth = floor((width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        return (columns, CGSize(width: cardWidth, height: floor(cardWidth * RelayTabCardView.pictureAspect) + RelayTabCardView.footerHeight))
    }

    /// The pictures' aspect (height over width) the app should snapshot at.
    public static var pictureAspect: CGFloat {
        return RelayTabCardView.pictureAspect
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        let insets = self.contentInsets
        let barHeight: CGFloat = 76.0
        self.bar.frame = CGRect(x: 0.0, y: bounds.height - insets.bottom - barHeight, width: bounds.width, height: barHeight + insets.bottom)
        let barLeft = self.barSideInsets.left + 20.0
        let barRight = self.barSideInsets.right + 20.0
        self.newButton.frame = CGRect(x: barLeft, y: 12.0, width: 52.0, height: 52.0)
        let doneWidth = max(64.0, ceil(self.doneButton.sizeThatFits(CGSize(width: 200.0, height: 44.0)).width))
        self.doneButton.frame = CGRect(x: bounds.width - barRight - doneWidth, y: 16.0, width: doneWidth, height: 44.0)
        let footerX = self.newButton.frame.maxX + 12.0
        self.footerLabel.frame = CGRect(x: footerX, y: 16.0, width: max(0.0, self.doneButton.frame.minX - 12.0 - footerX), height: 44.0)

        self.scrollView.frame = CGRect(x: 0.0, y: 0.0, width: bounds.width, height: self.bar.frame.minY)
        let left = insets.left + 16.0
        let width = bounds.width - insets.left - insets.right - 32.0
        let grid = RelayTabOverviewView.grid(width: width)
        var y = insets.top
        for (index, section) in self.sections.enumerated() {
            let header = self.headers[index]
            let stop = self.stopButtons[index]
            let stopWidth = stop.isHidden ? 0.0 : ceil(stop.sizeThatFits(CGSize(width: 200.0, height: 30.0)).width)
            // 30 at Telegram's default text size; the section titles follow it (QA B17), the cards keep their size.
            let headerHeight = max(30.0, RelayTextSize.lineHeight(RelayTextSize.font(15.0, weight: .semibold)) + 8.0)
            header.frame = CGRect(x: left + 4.0, y: y, width: width - stopWidth - 12.0, height: headerHeight)
            stop.frame = CGRect(x: left + width - stopWidth - 2.0, y: y, width: stopWidth, height: headerHeight)
            y += headerHeight + 6.0
            for (cardIndex, card) in section.cards.enumerated() {
                guard let view = self.cards["\(section.group.rawValue)|\(card.id)"] else { continue }
                let column = cardIndex % grid.columns
                let row = cardIndex / grid.columns
                // Bounds and centre, not the frame: a card being swiped away has a transform (UI4-5).
                let frame = CGRect(x: left + CGFloat(column) * (grid.card.width + 12.0), y: y + CGFloat(row) * (grid.card.height + 12.0), width: grid.card.width, height: grid.card.height)
                view.bounds = CGRect(origin: .zero, size: frame.size)
                view.center = CGPoint(x: frame.midX, y: frame.midY)
            }
            let rows = (section.cards.count + grid.columns - 1) / grid.columns
            y += CGFloat(rows) * (grid.card.height + 12.0) + 14.0
        }
        self.emptyLabel.frame = CGRect(x: left, y: insets.top + 80.0, width: width, height: max(30.0, RelayTextSize.lineHeight(self.emptyLabel.font) + 8.0))
        self.scrollView.contentSize = CGSize(width: bounds.width, height: y + 8.0)
    }

    /// The overview as text for the DEBUG state: each group's cards.
    public var debugGroups: [String: [String]] {
        var out: [String: [String]] = [:]
        for section in self.sections {
            out[section.group.rawValue] = section.cards.map { card in
                var line = card.site
                if !card.badge.isEmpty {
                    line += " [\(card.badgeLine)]"
                }
                if card.inCloud == true {
                    line += " ☁"
                }
                if card.accent == .current {
                    line += " (current)"
                }
                if self.images[card.id] != nil {
                    line += " (picture)"
                }
                return line
            }
        }
        return out
    }

    /// A card's frame in this view (DEBUG taps): group and index in it.
    public func cardFrame(group: TabOverviewModel.Group, index: Int) -> CGRect? {
        guard let section = self.sections.first(where: { $0.group == group }), index >= 0, index < section.cards.count, let view = self.cards["\(group.rawValue)|\(section.cards[index].id)"] else {
            return nil
        }
        return view.convert(view.bounds, to: self)
    }
}

/// One card: the page's picture with the badge, the favicon, the host (☁ or the phone for an agent's), ✕.
final class RelayTabCardView: UIControl {
    static let pictureAspect: CGFloat = 0.83
    static let footerHeight: CGFloat = 44.0

    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var menuProvider: (() -> UIMenu?)?
    var onSwipeTick: (() -> Void)?
    private var menuTrigger: RelayMenuTrigger?
    private(set) var card: TabOverviewModel.Card?
    /// UI4-5: swipe sideways to close (Safari, Chrome; Telegram's minimized browsers list).
    private var swipePan: UIPanGestureRecognizer?
    private var swipePast = false
    private var swipeClosing = false

    private let picture = UIImageView()
    private let placeholder = UILabel()
    private let badge = UILabel()
    private let badgeBackground = UIView()
    private let tile = UILabel()
    private let siteLabel = UILabel()
    private let whereView = UIImageView()
    private let closeButton = RelayTabCloseButton(type: .system)
    private let playButton = UIButton(type: .system)
    /// The theme's accent for the current card's outline (`RelayTabOverviewView.applyTheme`).
    private var accentColor: UIColor = .systemBlue

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.layer.cornerRadius = 18.0
        self.layer.cornerCurve = .continuous
        self.clipsToBounds = true
        self.isAccessibilityElement = false

        self.picture.contentMode = .scaleAspectFill
        self.picture.clipsToBounds = true
        self.picture.isUserInteractionEnabled = false
        self.addSubview(self.picture)
        self.placeholder.font = .systemFont(ofSize: 44.0, weight: .bold)
        self.placeholder.textAlignment = .center
        self.placeholder.textColor = UIColor(white: 1.0, alpha: 0.9)
        self.placeholder.isUserInteractionEnabled = false
        self.addSubview(self.placeholder)
        self.badgeBackground.layer.cornerRadius = 13.0
        self.badgeBackground.layer.cornerCurve = .continuous
        self.badgeBackground.isUserInteractionEnabled = false
        self.addSubview(self.badgeBackground)
        self.badge.font = .systemFont(ofSize: 14.0, weight: .bold)
        // «Agent Browser · ждёт» on a phone's card: a slightly smaller font before the state word is cut (QA B14).
        self.badge.adjustsFontSizeToFitWidth = true
        self.badge.minimumScaleFactor = 0.75
        self.badge.isUserInteractionEnabled = false
        self.addSubview(self.badge)
        self.tile.font = .systemFont(ofSize: 12.0, weight: .heavy)
        self.tile.textColor = .white
        self.tile.textAlignment = .center
        self.tile.layer.cornerRadius = 5.0
        self.tile.layer.masksToBounds = true
        self.tile.isUserInteractionEnabled = false
        self.addSubview(self.tile)
        // Telegram's list size, not 16 pt: «Новая вкладка» was cut to «Новая вкл…» (pipeline BROW-020).
        self.siteLabel.font = .systemFont(ofSize: 14.0, weight: .medium)
        self.siteLabel.adjustsFontSizeToFitWidth = true
        self.siteLabel.minimumScaleFactor = 0.85
        self.siteLabel.textColor = .label
        self.siteLabel.isUserInteractionEnabled = false
        self.addSubview(self.siteLabel)
        self.whereView.tintColor = .secondaryLabel
        self.whereView.contentMode = .scaleAspectFit
        self.whereView.isUserInteractionEnabled = false
        self.addSubview(self.whereView)
        self.closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15.0, weight: .medium)), for: .normal)
        self.closeButton.tintColor = .label
        self.closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        self.addSubview(self.closeButton)
        var play = UIButton.Configuration.filled()
        play.cornerStyle = .capsule
        play.baseBackgroundColor = UIColor(white: 0.0, alpha: 0.7)
        play.baseForegroundColor = .white
        self.playButton.configuration = play
        self.playButton.addAction(UIAction { [weak self] _ in self?.onPlayPause?() }, for: .touchUpInside)
        self.addSubview(self.playButton)

        self.addAction(UIAction { [weak self] _ in self?.onOpen?() }, for: .touchUpInside)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.handleSwipe(_:)))
        pan.maximumNumberOfTouches = 1
        self.addGestureRecognizer(pan)
        self.swipePan = pan
        // Touch and hold: Telegram's context menu with the card lifted (RelayMenus; QA B21), UIKit's in the Relay Lab.
        self.menuTrigger = RelayMenuTrigger(view: self, preview: { [weak self] in
            guard let self else { return nil }
            return (self, self.layer.cornerRadius)
        }, menu: { [weak self] in
            return self?.menuProvider?()
        })
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// The theme's cell colour and accent (BROW-078: on every theme change too, the outline included).
    func applyTheme(background: UIColor, accent: UIColor) {
        self.backgroundColor = background
        self.accentColor = accent
        if self.card?.accent == .current {
            self.layer.borderColor = accent.cgColor
        }
    }

    func update(_ card: TabOverviewModel.Card, strings: AgentStrings) {
        self.card = card
        let color = RelayTabOverviewView.tileColors[card.colorIndex % RelayTabOverviewView.tileColors.count]
        self.tile.text = card.letter
        self.tile.backgroundColor = color
        self.placeholder.text = card.letter
        self.placeholder.isHidden = self.picture.image != nil
        if self.picture.image == nil {
            self.picture.backgroundColor = color.withAlphaComponent(0.85)
        }
        self.siteLabel.text = card.title.isEmpty ? card.site : card.title
        self.badge.text = card.badgeLine
        self.badge.isHidden = card.badge.isEmpty
        self.badgeBackground.isHidden = card.badge.isEmpty
        switch card.badgeStyle {
        case .needsYou:
            self.badgeBackground.backgroundColor = RelayIslandView.needColor
            self.badge.textColor = .black
        case .agent:
            self.badgeBackground.backgroundColor = RelayIslandView.agentColor
            self.badge.textColor = .white
        case .background:
            self.badgeBackground.backgroundColor = UIColor(white: 0.0, alpha: 0.72)
            self.badge.textColor = .white
        }
        switch card.accent {
        case .current:
            self.layer.borderWidth = 3.0
            self.layer.borderColor = self.accentColor.cgColor
        case .needsYou:
            self.layer.borderWidth = 2.5
            self.layer.borderColor = RelayIslandView.needColor.cgColor
        case .agent:
            self.layer.borderWidth = 2.5
            self.layer.borderColor = RelayIslandView.agentColor.cgColor
        case .none:
            self.layer.borderWidth = 0.0
        }
        if let inCloud = card.inCloud {
            self.whereView.isHidden = false
            let isPad = UIDevice.current.userInterfaceIdiom == .pad
            self.whereView.image = UIImage(systemName: inCloud ? "cloud.fill" : (isPad ? "ipad" : "iphone"))
            self.whereView.accessibilityLabel = inCloud ? strings.inCloud : strings.onThisDevice(isPad: isPad)
        } else {
            self.whereView.isHidden = true
        }
        // The badge already says ▶ / ⏸: the button is the other one.
        self.playButton.isHidden = !card.playable
        self.playButton.configuration?.image = UIImage(systemName: card.playing ? "pause.fill" : "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.0, weight: .bold))
        self.playButton.accessibilityLabel = card.playing ? strings.pause : strings.play
        self.closeButton.accessibilityLabel = card.group == .agent ? strings.stopTask : strings.closeTab
        self.closeButton.accessibilityIdentifier = "relay-tab-card-close-\(card.group.rawValue)"
        self.accessibilityIdentifier = "relay-tab-card-\(card.group.rawValue)"
        // VoiceOver: the card as one button, ✕ and ▶ as their own.
        self.isAccessibilityElement = false
        self.picture.isAccessibilityElement = true
        self.picture.accessibilityTraits = .button
        // The title, the host when it says more, the state, and «текущая» for the page the overview was opened from
        // (pipeline BROW-021: the start page's card and «+» both read «Новая вкладка»).
        let title = card.title.isEmpty ? card.site : card.title
        self.picture.accessibilityLabel = [title, title == card.site ? "" : card.site, card.badgeLine, card.accent == .current ? strings.currentTab : ""].filter { !$0.isEmpty }.joined(separator: ", ")
        self.picture.accessibilityIdentifier = "relay-tab-card-\(card.group.rawValue)-open"
        self.setNeedsLayout()
    }

    // MARK: Swipe to close (UI4-5)

    /// Only a sideways swipe: up and down scroll the overview.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = self.swipePan, gestureRecognizer === pan else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let velocity = pan.velocity(in: self)
        return !self.swipeClosing && self.card != nil && abs(velocity.x) > abs(velocity.y) * 1.2
    }

    /// Letting go past 30 % of the card's width, or a flick, closes it (40 % kept a card in the iPad's left column:
    /// the screen's edge left too little room, simulator QA).
    static let swipeCloseFraction: CGFloat = 0.3

    static func swipeCloses(translation: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        if abs(velocity) > 600.0 && abs(translation) > 12.0 && (velocity < 0.0) == (translation < 0.0) {
            return true
        }
        return abs(translation) > width * RelayTabCardView.swipeCloseFraction && !(abs(velocity) > 600.0 && (velocity < 0.0) != (translation < 0.0))
    }

    @objc private func handleSwipe(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self.superview).x
        let velocity = recognizer.velocity(in: self.superview).x
        let width = max(1.0, self.bounds.width)
        switch recognizer.state {
        case .began:
            self.swipePast = false
            self.isHighlighted = false
        case .changed:
            self.transform = CGAffineTransform(translationX: translation, y: 0.0)
            self.alpha = 1.0 - min(0.6, abs(translation) / (width * 1.5))
            let past = abs(translation) > width * RelayTabCardView.swipeCloseFraction
            if past != self.swipePast {
                self.swipePast = past
                if past {
                    self.onSwipeTick?()
                }
            }
        case .ended, .cancelled, .failed:
            let closes = recognizer.state == .ended && RelayTabCardView.swipeCloses(translation: translation, velocity: velocity, width: width)
            guard closes, let card = self.card else {
                self.springBack()
                return
            }
            if !self.swipePast {
                self.onSwipeTick?()
            }
            if card.group == .agent {
                // Stopping an agent's task asks first (QA B10): the card comes back and the question shows.
                self.springBack()
                self.onClose?()
                return
            }
            self.swipeClosing = true
            let direction: CGFloat = translation < 0.0 ? -1.0 : 1.0
            let distance = (self.superview?.bounds.width ?? width * 2.0) + width
            UIView.animate(withDuration: 0.3, delay: 0.0, usingSpringWithDamping: 1.0, initialSpringVelocity: abs(velocity) / distance, options: [.beginFromCurrentState], animations: {
                self.transform = CGAffineTransform(translationX: direction * distance, y: 0.0)
                self.alpha = 0.0
            }, completion: { [weak self] _ in
                guard let self else { return }
                self.onClose?()
                // A tab that does not go (a page that refuses to close) comes back.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self, self.superview != nil, self.swipeClosing else { return }
                    self.swipeClosing = false
                    self.springBack()
                }
            })
        default:
            break
        }
    }

    private func springBack() {
        UIView.animate(withDuration: 0.4, delay: 0.0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.0, options: [.allowUserInteraction, .beginFromCurrentState], animations: {
            self.transform = .identity
            self.alpha = 1.0
        })
    }

    func setImage(_ image: UIImage) {
        self.picture.image = image
        self.picture.backgroundColor = .clear
        self.placeholder.isHidden = true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        let pictureHeight = bounds.height - RelayTabCardView.footerHeight
        self.picture.frame = CGRect(x: 0.0, y: 0.0, width: bounds.width, height: pictureHeight)
        self.placeholder.frame = self.picture.frame
        let badgeSize = self.badge.sizeThatFits(CGSize(width: bounds.width - 40.0, height: 26.0))
        let badgeWidth = min(bounds.width - 16.0, ceil(badgeSize.width) + 20.0)
        self.badgeBackground.frame = CGRect(x: 8.0, y: 8.0, width: badgeWidth, height: 26.0)
        self.badge.frame = self.badgeBackground.frame.insetBy(dx: 10.0, dy: 0.0)
        self.playButton.frame = CGRect(x: bounds.width - 8.0 - 30.0, y: 6.0, width: 30.0, height: 30.0)
        let footerY = pictureHeight
        self.tile.frame = CGRect(x: 10.0, y: footerY + (RelayTabCardView.footerHeight - 22.0) / 2.0, width: 22.0, height: 22.0)
        // 32 pt drawn, a 44 pt touch (RelayTabCloseButton): more room for the title (pipeline BROW-017, BROW-020).
        self.closeButton.frame = CGRect(x: bounds.width - 34.0, y: footerY, width: 32.0, height: RelayTabCardView.footerHeight)
        let whereWidth: CGFloat = self.whereView.isHidden ? 0.0 : 18.0
        let siteX = self.tile.frame.maxX + 8.0
        let siteWidth = min(ceil(self.siteLabel.sizeThatFits(CGSize(width: 300.0, height: 22.0)).width), self.closeButton.frame.minX - siteX - whereWidth - 6.0)
        self.siteLabel.frame = CGRect(x: siteX, y: footerY, width: max(0.0, siteWidth), height: RelayTabCardView.footerHeight)
        self.whereView.frame = CGRect(x: self.siteLabel.frame.maxX + 4.0, y: footerY + (RelayTabCardView.footerHeight - 14.0) / 2.0, width: 14.0, height: 14.0)
    }
}

/// A ✕ drawn small with Telegram's 44 pt touch area around it (pipeline BROW-017).
final class RelayTabCloseButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let dx = max(0.0, (44.0 - self.bounds.width) / 2.0)
        let dy = max(0.0, (44.0 - self.bounds.height) / 2.0)
        return self.bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }
}
