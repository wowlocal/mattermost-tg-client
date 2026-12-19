import Foundation
import UIKit
import RelayAppsCore
import RelayBrowserKit

/// The one indicator (docs/relay-browser-v2.md, 3.2): a black capsule at the top centre, under the Dynamic Island. Compact: the bot's avatar (a spinner while it works), the step's icon, ▶N background tabs. Expanded
/// while the bot needs the person: «Нужны вы · Запись МИД · Минск», the message, «Открыть». Tap: open; touch and
/// hold: the menu (the chip's and the background capsule's items); swipe up on the expanded island: compact.
///
/// The overlay that hosts it sets its frame (`RelayIslandLayout`: just under the status bar and the Dynamic Island); the
/// view lays its content out against its bounds.
public final class RelayIslandView: UIControl {
    public var onTap: (() -> Void)?
    /// «Открыть» on the expanded island.
    public var onOpen: (() -> Void)?
    /// Swiped up while expanded.
    public var onCollapse: (() -> Void)?
    /// The long-press menu, built when it opens (nil: no menu).
    public var menuProvider: (() -> UIMenu?)?
    private var menuTrigger: RelayMenuTrigger?

    public private(set) var model = RelayIslandModel(tasks: [])
    public private(set) var strings = AgentStrings(.en)
    private let avatar = UILabel()
    private let spinner = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let iconLabel = UILabel()
    private let badgeLabel = UILabel()
    private let titleLabel = UILabel()
    private let messageLabel = UILabel()
    private let openButton = UIButton(type: .system)
    private let gradient = CAGradientLayer()

    public static let agentColor = UIColor(red: 0.545, green: 0.455, blue: 1.0, alpha: 1.0)
    public static let needColor = UIColor(red: 1.0, green: 0.624, blue: 0.039, alpha: 1.0)
    static let backgroundColorTint = UIColor(red: 1.0, green: 0.698, blue: 0.42, alpha: 1.0)

    public override init(frame: CGRect) {
        super.init(frame: frame)
        // Black in both themes, like the Dynamic Island above it; drawn (not clear), so real touches arrive (CLAUDE.md).
        self.backgroundColor = .black
        self.layer.cornerCurve = .continuous
        self.clipsToBounds = true
        self.accessibilityIdentifier = "relay-island"
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.overrideUserInterfaceStyle = .dark

        self.gradient.colors = [UIColor(red: 0.616, green: 0.482, blue: 1.0, alpha: 1.0).cgColor, UIColor(red: 0.357, green: 0.549, blue: 1.0, alpha: 1.0).cgColor]
        self.gradient.startPoint = CGPoint(x: 0.0, y: 0.0)
        self.gradient.endPoint = CGPoint(x: 1.0, y: 1.0)
        self.layer.addSublayer(self.gradient)
        self.avatar.textColor = .white
        self.avatar.textAlignment = .center
        self.avatar.font = .systemFont(ofSize: 11.0, weight: .bold)
        self.avatar.isUserInteractionEnabled = false
        self.addSubview(self.avatar)
        for shape in [self.spinner, self.ring] {
            shape.fillColor = UIColor.clear.cgColor
            shape.lineWidth = 2.0
            shape.lineCap = .round
            self.layer.addSublayer(shape)
        }
        self.spinner.strokeColor = RelayIslandView.agentColor.cgColor
        self.spinner.strokeEnd = 0.3
        self.ring.strokeColor = RelayIslandView.needColor.cgColor

        self.iconLabel.font = .systemFont(ofSize: 15.0)
        self.iconLabel.textAlignment = .center
        self.iconLabel.isUserInteractionEnabled = false
        self.addSubview(self.iconLabel)
        self.badgeLabel.font = .systemFont(ofSize: 14.0, weight: .semibold)
        self.badgeLabel.textColor = RelayIslandView.backgroundColorTint
        self.badgeLabel.isUserInteractionEnabled = false
        self.addSubview(self.badgeLabel)
        self.titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        self.titleLabel.textColor = .white
        self.titleLabel.numberOfLines = 2
        self.titleLabel.isUserInteractionEnabled = false
        self.addSubview(self.titleLabel)
        self.messageLabel.font = .systemFont(ofSize: 12.5)
        self.messageLabel.textColor = UIColor(white: 1.0, alpha: 0.7)
        self.messageLabel.isUserInteractionEnabled = false
        self.addSubview(self.messageLabel)

        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = RelayIslandView.needColor
        configuration.baseForegroundColor = .black
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 4.0, leading: 9.0, bottom: 4.0, trailing: 9.0)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 13.0, weight: .semibold)
            return attributes
        }
        self.openButton.configuration = configuration
        self.openButton.accessibilityIdentifier = "relay-island-open"
        self.openButton.addAction(UIAction { [weak self] _ in self?.onOpen?() }, for: .touchUpInside)
        self.addSubview(self.openButton)

        self.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
        // Touch and hold: Telegram's context menu with the island lifted (RelayMenus; QA B21), UIKit's in the Relay Lab.
        self.menuTrigger = RelayMenuTrigger(view: self, preview: { [weak self] in
            guard let self else { return nil }
            return (self, self.bounds.height / 2.0)
        }, menu: { [weak self] in
            return self?.menuProvider?()
        })
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(self.swipedUp))
        swipe.direction = .up
        self.addGestureRecognizer(swipe)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    @objc private func swipedUp() {
        if self.model.mode == .expanded {
            self.onCollapse?()
        }
    }

    public func update(_ model: RelayIslandModel, strings: AgentStrings) {
        let spinningChanged = model.spinning != self.model.spinning || model.needsYou != self.model.needsYou
        self.model = model
        self.strings = strings
        let agent = model.front != nil
        self.avatar.text = agent ? model.avatarLetter : (model.backgroundIcon.isEmpty ? "🌐" : model.backgroundIcon)
        self.avatar.font = agent ? .systemFont(ofSize: model.mode == .expanded ? 13.0 : 11.0, weight: .bold) : .systemFont(ofSize: 15.0)
        self.gradient.isHidden = !agent
        self.iconLabel.text = model.icon
        self.badgeLabel.text = model.backgroundBadge
        self.titleLabel.text = model.title(strings)
        self.messageLabel.text = model.message
        self.openButton.configuration?.title = strings.open
        let expanded = model.mode == .expanded
        self.titleLabel.isHidden = !expanded
        self.messageLabel.isHidden = !expanded
        self.openButton.isHidden = !expanded
        self.iconLabel.isHidden = expanded || model.icon.isEmpty
        self.badgeLabel.isHidden = expanded || model.backgroundBadge.isEmpty
        self.accessibilityLabel = model.accessibilityLabel(strings)
        self.accessibilityHint = strings.islandHint
        self.accessibilityLanguage = strings.language.rawValue
        if spinningChanged || self.spinner.animation(forKey: "spin") == nil && model.spinning || self.ring.animation(forKey: "pulse") == nil && model.needsYou {
            self.updateAnimations()
        }
        self.setNeedsLayout()
    }

    private func updateAnimations() {
        self.spinner.removeAllAnimations()
        self.ring.removeAllAnimations()
        self.spinner.isHidden = !self.model.spinning
        self.ring.isHidden = !self.model.needsYou
        if self.model.spinning {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0.0
            spin.toValue = Double.pi * 2.0
            spin.duration = 1.1
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            RelayIslandView.limitFrameRate(spin)
            self.spinner.add(spin, forKey: "spin")
        }
        if self.model.needsYou {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.25
            pulse.duration = 0.6
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            RelayIslandView.limitFrameRate(pulse)
            self.ring.add(pulse, forKey: "pulse")
        }
    }

    /// The spinner turns for a whole agent turn and 20 s after it: at the display's rate (120 Hz on ProMotion) it
    /// had the render server composite the screen, a staged agent page included, all that time (PERF-002). A 22 pt
    /// arc turning once in 1.1 s reads the same at 30 frames a second.
    static func limitFrameRate(_ animation: CAAnimation) {
        if #available(iOS 15.0, *) {
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15.0, maximum: 30.0, preferred: 30.0)
        }
    }

    /// The compact content's widths (the avatar; the icon and ▶N): the overlay sizes the island with them
    /// (`RelayIslandLayout.compactFrame`).
    public var compactContentWidths: (leading: CGFloat, trailing: CGFloat) {
        let leading: CGFloat = 12.0 + 22.0 + 8.0
        var trailing: CGFloat = 8.0
        if !self.model.icon.isEmpty {
            trailing += 20.0
        }
        if !self.model.backgroundBadge.isEmpty {
            trailing += (trailing > 8.0 ? 4.0 : 0.0) + ceil(self.badgeLabel.sizeThatFits(CGSize(width: 80.0, height: 20.0)).width)
        }
        return (leading, max(trailing + 12.0, 34.0))
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        let expanded = self.model.mode == .expanded
        self.layer.cornerRadius = bounds.height / 2.0
        let avatarSize: CGFloat = expanded ? 30.0 : 22.0
        var avatarFrame: CGRect
        if expanded {
            avatarFrame = CGRect(x: 12.0, y: (bounds.height - avatarSize) / 2.0, width: avatarSize, height: avatarSize)
            let buttonSize = self.openButton.sizeThatFits(CGSize(width: 120.0, height: 30.0))
            self.openButton.frame = CGRect(x: bounds.width - 10.0 - buttonSize.width, y: (bounds.height - 30.0) / 2.0, width: buttonSize.width, height: 30.0)
            let textX = avatarFrame.maxX + 10.0
            let textWidth = max(0.0, self.openButton.frame.minX - 8.0 - textX)
            // The title on up to two lines, the message on one, centred together.
            let titleHeight = min(34.0, ceil(self.titleLabel.sizeThatFits(CGSize(width: textWidth, height: 40.0)).height))
            let blockTop = floor((bounds.height - titleHeight - 16.0) / 2.0)
            self.titleLabel.frame = CGRect(x: textX, y: blockTop, width: textWidth, height: titleHeight)
            self.messageLabel.frame = CGRect(x: textX, y: blockTop + titleHeight, width: textWidth, height: 16.0)
        } else {
            avatarFrame = CGRect(x: 12.0, y: (bounds.height - avatarSize) / 2.0, width: avatarSize, height: avatarSize)
            var x = max(avatarFrame.maxX + 8.0, bounds.width - self.compactContentWidths.trailing + 8.0)
            if !self.iconLabel.isHidden {
                self.iconLabel.frame = CGRect(x: x, y: (bounds.height - 20.0) / 2.0, width: 20.0, height: 20.0)
                x += 24.0
            }
            if !self.badgeLabel.isHidden {
                let width = ceil(self.badgeLabel.sizeThatFits(CGSize(width: 80.0, height: 20.0)).width)
                self.badgeLabel.frame = CGRect(x: x, y: (bounds.height - 20.0) / 2.0, width: width, height: 20.0)
            }
        }
        self.avatar.frame = avatarFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.gradient.frame = avatarFrame
        self.gradient.cornerRadius = avatarSize / 2.0
        let ringFrame = avatarFrame.insetBy(dx: -3.0, dy: -3.0)
        for shape in [self.spinner, self.ring] {
            shape.bounds = CGRect(origin: .zero, size: ringFrame.size)
            shape.position = CGPoint(x: ringFrame.midX, y: ringFrame.midY)
            shape.path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: ringFrame.size).insetBy(dx: 1.0, dy: 1.0)).cgPath
        }
        CATransaction.commit()
    }

    /// The island's words for the DEBUG state.
    public var debugText: String {
        return self.model.text(self.strings)
    }
}
