import Foundation
import UIKit

// The agent's presence while its page runs offscreen (docs/relay-agent-offscreen.md, "The chip, the cards and the
// request card"): a chip over the host's screens (tap: watch the page), question cards that drop from the top, and the
// attention state (a pulsing ring, an edge glow, one haptic) when the bot needs the person. Nothing here blocks: the
// overlay lets every touch outside the chip and the cards through.

/// What the chip shows.
public struct AgentPresenceState: Equatable {
    public var botName: String
    /// The page's host ("github.com"), empty before the page has an address.
    public var site: String
    /// What the agent does now ("Typing in Search…"), or idle text.
    public var activity: String
    /// A command runs (the dot pulses).
    public var working: Bool
    /// The phone is kept awake for the agent.
    public var awake: Bool
    /// The bot needs the person: its message. Nil otherwise.
    public var attention: String?
    /// A question card was put away and waits (a badge on the chip).
    public var pendingQuestion: Bool
    /// The person has the page (Take over).
    public var personHasPage: Bool

    public init(botName: String, site: String = "", activity: String = "", working: Bool = false, awake: Bool = false, attention: String? = nil, pendingQuestion: Bool = false, personHasPage: Bool = false) {
        self.botName = botName
        self.site = site
        self.activity = activity
        self.working = working
        self.awake = awake
        self.attention = attention
        self.pendingQuestion = pendingQuestion
        self.personHasPage = personHasPage
    }

    /// One line for the DEBUG state and VoiceOver.
    public var text: String {
        var line = "\(self.botName)"
        if !self.site.isEmpty {
            line += self.personHasPage ? " · you have \(self.site)" : " is browsing \(self.site)"
        }
        if let attention = self.attention {
            line += " · Needs you: \(attention)"
        } else if !self.activity.isEmpty {
            line += " · \(self.activity)"
        }
        if self.awake {
            line += " · keeping awake"
        }
        if self.pendingQuestion {
            line += " · question waiting"
        }
        return line
    }
}

/// The chip's long-press menu.
public enum AgentPresenceMenuAction {
    case watch
    case takeOver
    case stop
    case stopAndForget
}

/// A full-screen layer over the host's content that lets touches through except on the chip and the cards. The host
/// adds it above its screens (Relay: a Telegram overlay controller on the window's root; the Lab: a window of its own)
/// and tells it the safe area and how much of the bottom is taken (tab bar, keyboard).
public final class AgentPresenceOverlay: UIView {
    public let chip = AgentPresenceChip()
    private let glow = AgentEdgeGlowView()
    private var cards: [AgentPromptCard] = []
    private var putAway: [AgentPromptCard] = []
    private var safeInsets = UIEdgeInsets.zero
    private var bottomTaken: CGFloat = 0.0
    /// Where the chip rests: its edge and its centre's height as a share of the free height (remembered by the host).
    public private(set) var chipEdgeIsLeading = false
    public private(set) var chipHeightShare: CGFloat = 0.62
    public var onChipMoved: ((Bool, CGFloat) -> Void)?
    /// The chip is shown (false while the person watches the page, or no bot has it).
    public var chipVisible = false {
        didSet {
            self.chip.isHidden = !self.chipVisible
            self.setNeedsLayout()
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = .clear
        self.accessibilityIdentifier = "relay-agent-presence"
        self.glow.isUserInteractionEnabled = false
        self.glow.alpha = 0.0
        self.addSubview(self.glow)
        self.chip.isHidden = true
        self.addSubview(self.chip)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panChip(_:)))
        self.chip.addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// Only the chip and the cards take touches.
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for view in self.subviews.reversed() where view !== self.glow && !view.isHidden && view.alpha > 0.01 && view.isUserInteractionEnabled {
            let local = self.convert(point, to: view)
            if let hit = view.hitTest(local, with: event) {
                return hit
            }
        }
        return nil
    }

    public func setChipPlace(leading: Bool, heightShare: CGFloat) {
        self.chipEdgeIsLeading = leading
        self.chipHeightShare = min(max(heightShare, 0.0), 1.0)
        self.setNeedsLayout()
    }

    /// The host's geometry: the safe area and the bottom it keeps for itself (tab bar, composer, keyboard).
    public func updateGeometry(safeInsets: UIEdgeInsets, bottomTaken: CGFloat) {
        guard safeInsets != self.safeInsets || bottomTaken != self.bottomTaken else {
            return
        }
        self.safeInsets = safeInsets
        self.bottomTaken = bottomTaken
        self.setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.glow.frame = bounds
        let size = self.chip.sizeThatFits(CGSize(width: min(bounds.width - 32.0, 300.0), height: 60.0))
        let top = self.safeInsets.top + 60.0
        let bottom = bounds.height - max(self.bottomTaken, self.safeInsets.bottom) - 12.0 - size.height
        let y = top + max(0.0, bottom - top) * self.chipHeightShare
        let x = self.chipEdgeIsLeading ? self.safeInsets.left + 10.0 : bounds.width - self.safeInsets.right - 10.0 - size.width
        if self.chip.dragging == nil {
            self.chip.frame = CGRect(x: x, y: min(y, max(top, bottom)), width: size.width, height: size.height)
        }
        var cardTop = self.safeInsets.top + 6.0
        for card in self.cards {
            let width = min(bounds.width - 16.0 - self.safeInsets.left - self.safeInsets.right, 440.0)
            let height = card.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            if !card.isSwipingAway {
                card.frame = CGRect(x: (bounds.width - width) / 2.0, y: cardTop, width: width, height: height)
            }
            cardTop += height + 8.0
        }
    }

    @objc private func panChip(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            self.chip.dragging = self.chip.center
        case .changed:
            guard let start = self.chip.dragging else { return }
            let move = pan.translation(in: self)
            self.chip.center = CGPoint(x: start.x + move.x, y: start.y + move.y)
        default:
            guard self.chip.dragging != nil else { return }
            self.chip.dragging = nil
            let size = self.chip.bounds.size
            let top = self.safeInsets.top + 60.0
            let bottom = self.bounds.height - max(self.bottomTaken, self.safeInsets.bottom) - 12.0 - size.height
            let leading = self.chip.center.x < self.bounds.midX
            let share = max(0.0, min(1.0, (self.chip.frame.minY - top) / max(1.0, bottom - top)))
            self.chipEdgeIsLeading = leading
            self.chipHeightShare = share
            self.onChipMoved?(leading, share)
            UIView.animate(withDuration: 0.25, delay: 0.0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0.0) {
                self.layoutSubviews()
            }
        }
    }

    // MARK: Attention

    /// The bot needs the person: the chip's ring pulses and the screen's edges glow until `attention(false)`. The
    /// haptic is the caller's (once per request).
    public func attention(_ on: Bool) {
        self.chip.attention(on)
        if on {
            self.glow.start()
            UIView.animate(withDuration: 0.4) { self.glow.alpha = 1.0 }
        } else {
            UIView.animate(withDuration: 0.3, animations: { self.glow.alpha = 0.0 }, completion: { _ in
                if self.glow.alpha == 0.0 {
                    self.glow.stop()
                }
            })
        }
    }

    public var attentionShown: Bool {
        return self.glow.alpha > 0.0
    }

    // MARK: Cards

    /// Shows a question card at the top (one at a time; the next waits for this one's answer).
    public func show(_ card: AgentPromptCard) {
        card.onSwipedAway = { [weak self, weak card] in
            guard let self, let card else { return }
            self.cards.removeAll { $0 === card }
            self.putAway.append(card)
            card.removeFromSuperview()
            self.chip.setBadge(!self.putAway.isEmpty)
            self.setNeedsLayout()
            self.onCardsChanged?()
        }
        card.onFinished = { [weak self, weak card] in
            guard let self, let card else { return }
            self.cards.removeAll { $0 === card }
            self.putAway.removeAll { $0 === card }
            self.chip.setBadge(!self.putAway.isEmpty)
            UIView.animate(withDuration: 0.25, animations: {
                card.alpha = 0.0
                card.transform = CGAffineTransform(translationX: 0.0, y: -30.0)
            }, completion: { _ in
                card.removeFromSuperview()
            })
            self.setNeedsLayout()
            self.onCardsChanged?()
        }
        self.cards.append(card)
        self.addSubview(card)
        self.layoutSubviews()
        card.transform = CGAffineTransform(translationX: 0.0, y: -card.frame.maxY)
        UIView.animate(withDuration: 0.35, delay: 0.0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.0) {
            card.transform = .identity
        }
    }

    /// A card was put away or answered: the session shows the chip while a put-away card waits, page or not.
    public var onCardsChanged: (() -> Void)?

    /// A question card the person swiped away waits: the chip brings it back.
    public var hasPutAwayCards: Bool {
        return !self.putAway.isEmpty
    }

    /// Brings put-away cards back (the chip's tap while one waits).
    @discardableResult
    public func restorePutAwayCards() -> Bool {
        guard !self.putAway.isEmpty else {
            return false
        }
        let cards = self.putAway
        self.putAway.removeAll()
        self.chip.setBadge(false)
        for card in cards {
            card.resetSwipe()
            self.show(card)
        }
        return true
    }

    public var visibleCards: [AgentPromptCard] {
        return self.cards
    }

    public var debugText: String {
        var parts: [String] = []
        if !self.chip.isHidden {
            parts.append("chip: \(self.chip.accessibilityLabel ?? "")")
        }
        for card in self.cards {
            parts.append("card: \(card.debugText)")
        }
        if !self.putAway.isEmpty {
            parts.append("put away: \(self.putAway.count)")
        }
        if self.attentionShown {
            parts.append("attention")
        }
        return parts.joined(separator: " | ")
    }
}

/// The chip: a live thumbnail of the page, the bot and the site, what it does, an "Awake" glyph. Tap: watch.
public final class AgentPresenceChip: UIControl {
    public var onTap: (() -> Void)?
    public var onMenu: ((AgentPresenceMenuAction) -> Void)?
    /// Whether the menu offers Stop and Forget (an always-allowed bot).
    public var forgettable = false
    var dragging: CGPoint?

    private let thumbnail = UIImageView()
    private let dot = UIView()
    private let titleLabel = UILabel()
    private let activityLabel = UILabel()
    private let awakeView = UIImageView(image: UIImage(systemName: "bolt.fill"))
    private let badge = UIView()
    private let ring = CAShapeLayer()
    private var presence = AgentPresenceState(botName: "")

    public init() {
        super.init(frame: .zero)
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.16, alpha: 0.96) : UIColor(white: 1.0, alpha: 0.97) }
        self.layer.cornerRadius = 22.0
        self.layer.cornerCurve = .continuous
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.18
        self.layer.shadowRadius = 10.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 3.0)
        self.accessibilityIdentifier = "relay-agent-chip"
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.accessibilityHint = "Double-tap to watch the page."

        self.thumbnail.contentMode = .scaleAspectFill
        self.thumbnail.clipsToBounds = true
        self.thumbnail.layer.cornerRadius = 6.0
        self.thumbnail.backgroundColor = .tertiarySystemFill
        self.thumbnail.isUserInteractionEnabled = false
        self.addSubview(self.thumbnail)
        self.dot.layer.cornerRadius = 4.0
        self.dot.isUserInteractionEnabled = false
        self.addSubview(self.dot)
        self.titleLabel.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.titleLabel.textColor = .label
        self.activityLabel.font = .systemFont(ofSize: 12.0)
        self.activityLabel.textColor = .secondaryLabel
        self.addSubview(self.titleLabel)
        self.addSubview(self.activityLabel)
        self.awakeView.tintColor = .systemOrange
        self.awakeView.contentMode = .scaleAspectFit
        self.awakeView.isHidden = true
        self.addSubview(self.awakeView)
        self.badge.backgroundColor = .systemRed
        self.badge.layer.cornerRadius = 5.0
        self.badge.isHidden = true
        self.addSubview(self.badge)

        self.ring.fillColor = UIColor.clear.cgColor
        self.ring.lineWidth = 2.5
        self.ring.opacity = 0.0
        self.layer.addSublayer(self.ring)

        self.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
        // Touch and hold: Watch, Take Over, Stop (UIControl's own context menu interaction).
        self.isContextMenuInteractionEnabled = true
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func update(_ state: AgentPresenceState) {
        self.presence = state
        self.titleLabel.text = state.site.isEmpty ? state.botName : "\(state.botName) · \(state.site)"
        if let attention = state.attention {
            self.activityLabel.text = "Needs you: \(attention)"
            self.activityLabel.textColor = self.tintColor
        } else {
            self.activityLabel.text = state.personHasPage ? "You have the page" : (state.activity.isEmpty ? (state.working ? "Working…" : (state.awake ? "Thinking about the next step" : "Idle")) : state.activity)
            self.activityLabel.textColor = .secondaryLabel
        }
        self.dot.backgroundColor = state.attention != nil ? self.tintColor : (state.working ? .systemBlue : .systemGray)
        self.awakeView.isHidden = !state.awake
        self.accessibilityLabel = state.text
        self.setNeedsLayout()
    }

    public func setThumbnail(_ image: UIImage?) {
        self.thumbnail.image = image
    }

    public var hasThumbnail: Bool {
        return self.thumbnail.image != nil
    }

    func setBadge(_ on: Bool) {
        self.badge.isHidden = !on
        var presence = self.presence
        presence.pendingQuestion = on
        self.update(presence)
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        let text = max(self.titleLabel.sizeThatFits(CGSize(width: 400, height: 20)).width, self.activityLabel.sizeThatFits(CGSize(width: 400, height: 20)).width)
        let width = min(size.width, 8.0 + 30.0 + 10.0 + 8.0 + 6.0 + text + (self.presence.awake ? 20.0 : 0.0) + 14.0)
        return CGSize(width: max(width, 150.0), height: 52.0)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.thumbnail.frame = CGRect(x: 8.0, y: 6.0, width: 30.0, height: 40.0)
        self.dot.frame = CGRect(x: 48.0, y: 14.0, width: 8.0, height: 8.0)
        let trailing: CGFloat = self.presence.awake ? 34.0 : 14.0
        self.titleLabel.frame = CGRect(x: 62.0, y: 8.0, width: bounds.width - 62.0 - trailing, height: 18.0)
        self.activityLabel.frame = CGRect(x: 48.0, y: 27.0, width: bounds.width - 48.0 - trailing, height: 17.0)
        self.awakeView.frame = CGRect(x: bounds.width - 28.0, y: (bounds.height - 16.0) / 2.0, width: 16.0, height: 16.0)
        self.badge.frame = CGRect(x: bounds.width - 12.0, y: -2.0, width: 10.0, height: 10.0)
        self.ring.frame = bounds
        self.ring.path = UIBezierPath(roundedRect: bounds.insetBy(dx: -3.0, dy: -3.0), cornerRadius: 25.0).cgPath
        self.ring.strokeColor = self.tintColor.cgColor
    }

    func attention(_ on: Bool) {
        self.ring.removeAllAnimations()
        self.layer.removeAnimation(forKey: "attention")
        guard on else {
            self.ring.opacity = 0.0
            self.layer.shadowColor = UIColor.black.cgColor
            self.layer.shadowOpacity = 0.18
            return
        }
        self.ring.opacity = 1.0
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.25
        pulse.duration = 0.6
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        self.ring.add(pulse, forKey: "pulse")
        self.layer.shadowColor = self.tintColor.cgColor
        let shadow = CABasicAnimation(keyPath: "shadowOpacity")
        shadow.fromValue = 0.25
        shadow.toValue = 0.8
        shadow.duration = 0.6
        shadow.autoreverses = true
        shadow.repeatCount = .infinity
        self.layer.add(shadow, forKey: "attention")
    }
}

extension AgentPresenceChip {
    public override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            var actions: [UIMenuElement] = [
                UIAction(title: "Watch", image: UIImage(systemName: "eye")) { [weak self] _ in self?.onMenu?(.watch) },
                UIAction(title: "Take Over", image: UIImage(systemName: "hand.raised")) { [weak self] _ in self?.onMenu?(.takeOver) },
                UIAction(title: "Stop \(self.presence.botName)", image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] _ in self?.onMenu?(.stop) }
            ]
            if self.forgettable {
                actions.append(UIAction(title: "Stop and Forget Permission", image: UIImage(systemName: "xmark.circle"), attributes: .destructive) { [weak self] _ in self?.onMenu?(.stopAndForget) })
            }
            return UIMenu(children: actions)
        }
    }
}

/// A thin glow along the screen's edges, breathing slowly, while the bot needs the person.
final class AgentEdgeGlowView: UIView {
    private let shape = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.shape.fillColor = UIColor.clear.cgColor
        self.shape.lineWidth = 3.0
        self.shape.shadowRadius = 12.0
        self.shape.shadowOpacity = 1.0
        self.shape.shadowOffset = .zero
        self.layer.addSublayer(self.shape)
        self.accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.shape.frame = self.bounds
        // Rounded like a modern phone's screen (no public API gives the display's radius; square on a phone with a
        // home button, where the bottom inset is 0).
        let radius: CGFloat = (self.window?.safeAreaInsets.bottom ?? 0.0) > 0.0 ? 48.0 : 0.0
        self.shape.path = UIBezierPath(roundedRect: self.bounds.insetBy(dx: 1.5, dy: 1.5), cornerRadius: max(radius - 1.5, 0.0)).cgPath
        self.shape.strokeColor = self.tintColor.withAlphaComponent(0.55).cgColor
        self.shape.shadowColor = self.tintColor.cgColor
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        self.setNeedsLayout()
    }

    func start() {
        self.setNeedsLayout()
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 0.9
        breathe.toValue = 0.3
        breathe.duration = 1.4
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        self.shape.add(breathe, forKey: "breathe")
    }

    func stop() {
        self.shape.removeAllAnimations()
    }
}

/// A question as a card at the top (the permission, the code): a title, a detail, optional code lines and buttons;
/// swiping it up puts it away for now (the chip keeps a badge). It answers once.
public final class AgentPromptCard: UIView {
    public struct Button {
        public var title: String
        public var identifier: String
        public var primary: Bool
        public var destructive: Bool
        /// Touch and hold: these extra choices (Always Allow).
        public var menu: [(title: String, identifier: String, action: () -> Void)]
        public var action: () -> Void

        public init(title: String, identifier: String, primary: Bool = false, destructive: Bool = false, menu: [(title: String, identifier: String, action: () -> Void)] = [], action: @escaping () -> Void) {
            self.title = title
            self.identifier = identifier
            self.primary = primary
            self.destructive = destructive
            self.menu = menu
            self.action = action
        }
    }

    var onSwipedAway: (() -> Void)?
    var onFinished: (() -> Void)?
    private(set) var isSwipingAway = false
    private var finished = false
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let codeLabel = UILabel()
    private var buttons: [UIButton] = []
    public let kind: String
    /// Taps on the buttons count only after this: a card that drops in while the person is about to tap the screen
    /// under it never takes that tap as an answer.
    private var armedAt = Date().addingTimeInterval(0.7)

    public init(kind: String, title: String, detail: String, code: String? = nil, buttons: [Button]) {
        self.kind = kind
        super.init(frame: .zero)
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.14, alpha: 0.98) : UIColor(white: 1.0, alpha: 0.98) }
        self.layer.cornerRadius = 20.0
        self.layer.cornerCurve = .continuous
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.2
        self.layer.shadowRadius = 16.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 6.0)
        self.layer.borderWidth = 1.0
        self.layer.borderColor = self.tintColor.withAlphaComponent(0.5).cgColor
        self.accessibilityIdentifier = "relay-agent-card-\(kind)"

        self.titleLabel.text = AgentText.clean(title, max: 120)
        self.titleLabel.font = .systemFont(ofSize: 16.0, weight: .semibold)
        self.titleLabel.numberOfLines = 2
        self.titleLabel.textColor = .label
        self.addSubview(self.titleLabel)
        self.detailLabel.text = AgentText.clean(detail, max: 300)
        self.detailLabel.font = .systemFont(ofSize: 14.0)
        self.detailLabel.textColor = .secondaryLabel
        self.detailLabel.numberOfLines = 4
        self.addSubview(self.detailLabel)
        if let code, !code.isEmpty {
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
            var preview = lines.prefix(3).joined(separator: "\n")
            if lines.count > 3 {
                preview += "\n… \(lines.count - 3) more line\(lines.count == 4 ? "" : "s")"
            }
            self.codeLabel.text = preview
            self.codeLabel.font = .monospacedSystemFont(ofSize: 12.0, weight: .regular)
            self.codeLabel.textColor = .label
            self.codeLabel.numberOfLines = 4
            self.codeLabel.backgroundColor = .tertiarySystemFill
            self.codeLabel.layer.cornerRadius = 8.0
            self.codeLabel.clipsToBounds = true
            self.addSubview(self.codeLabel)
        }
        for spec in buttons {
            var configuration: UIButton.Configuration = spec.primary ? .filled() : .gray()
            configuration.title = spec.title
            configuration.cornerStyle = .large
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFont.systemFont(ofSize: 15.0, weight: .semibold)
                return attributes
            }
            if spec.destructive {
                configuration.baseForegroundColor = .systemRed
            }
            let button = UIButton(configuration: configuration)
            button.accessibilityIdentifier = spec.identifier
            let action = spec.action
            button.addAction(UIAction { [weak self] _ in
                guard let self, Date() >= self.armedAt else { return }
                action()
            }, for: .touchUpInside)
            if !spec.menu.isEmpty {
                // Touch and hold: the extra choices (a tap still answers with the button's own action).
                button.menu = UIMenu(children: spec.menu.map { item in
                    let action = UIAction(title: item.title) { [weak self] _ in
                        guard let self, Date() >= self.armedAt else { return }
                        item.action()
                    }
                    action.accessibilityIdentifier = item.identifier
                    return action
                })
                button.showsMenuAsPrimaryAction = false
            }
            self.buttons.append(button)
            self.addSubview(button)
        }
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(self.pan(_:)))
        self.addGestureRecognizer(swipe)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    private var codeHeight: CGFloat {
        return self.codeLabel.superview == nil ? 0.0 : CGFloat(min(4, (self.codeLabel.text ?? "").split(separator: "\n").count)) * 15.0 + 12.0
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = size.width - 32.0
        let title = self.titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        let detail = self.detailLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        let code = self.codeHeight
        return CGSize(width: size.width, height: 16.0 + title + 4.0 + detail + (code > 0 ? code + 10.0 : 0.0) + 14.0 + 44.0 + 14.0)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let inner = self.bounds.width - 32.0
        var y: CGFloat = 16.0
        let title = self.titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        self.titleLabel.frame = CGRect(x: 16.0, y: y, width: inner, height: title)
        y += title + 4.0
        let detail = self.detailLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        self.detailLabel.frame = CGRect(x: 16.0, y: y, width: inner, height: detail)
        y += detail
        if self.codeHeight > 0 {
            y += 10.0
            self.codeLabel.frame = CGRect(x: 16.0, y: y, width: inner, height: self.codeHeight)
            y += self.codeHeight
        }
        y += 14.0
        let count = CGFloat(max(1, self.buttons.count))
        let width = (inner - 10.0 * (count - 1.0)) / count
        for (index, button) in self.buttons.enumerated() {
            button.frame = CGRect(x: 16.0 + CGFloat(index) * (width + 10.0), y: y, width: width, height: 44.0)
        }
        self.layer.borderColor = self.tintColor.withAlphaComponent(0.5).cgColor
    }

    /// Answered (or taken back by the session): the card goes.
    public func finish() {
        guard !self.finished else { return }
        self.finished = true
        self.onFinished?()
    }

    public var isFinished: Bool {
        return self.finished
    }

    func resetSwipe() {
        self.armedAt = Date().addingTimeInterval(0.7)
        self.isSwipingAway = false
        self.transform = .identity
        self.alpha = 1.0
    }

    @objc private func pan(_ pan: UIPanGestureRecognizer) {
        let move = pan.translation(in: self.superview)
        switch pan.state {
        case .changed:
            self.isSwipingAway = true
            self.transform = CGAffineTransform(translationX: 0.0, y: min(0.0, move.y))
        case .ended, .cancelled:
            if move.y < -40.0 || pan.velocity(in: self.superview).y < -500.0 {
                UIView.animate(withDuration: 0.2, animations: {
                    self.transform = CGAffineTransform(translationX: 0.0, y: -self.frame.maxY - 20.0)
                }, completion: { _ in
                    self.onSwipedAway?()
                })
            } else {
                self.isSwipingAway = false
                UIView.animate(withDuration: 0.2) { self.transform = .identity }
            }
        default:
            break
        }
    }

    public var debugText: String {
        let buttons = self.buttons.map { "[\($0.configuration?.title ?? "")]" }.joined(separator: " ")
        return "\(self.titleLabel.text ?? "") — \(self.detailLabel.text ?? "") \(buttons)"
    }
}
