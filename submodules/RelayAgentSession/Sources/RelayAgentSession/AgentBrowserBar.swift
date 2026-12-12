import Foundation
import UIKit
import RelayBrowserKit

/// Over the web view while a command acts on the page: swallows the person's touches so they cannot race the agent.
/// A **tap** on it pauses the agent (docs/relay-browser-v2.md, D4: the person takes the page over); a pan, a scroll or
/// a pinch does nothing. The browser's header, the dock and the system's gestures are not under it.
public final class RelayAgentBrowserCover: UIView {
    /// A tap: the person wants the page.
    public var onTap: (() -> Void)?

    /// A layer that draws nothing gets no real touches (CLAUDE.md, "iOS 26/27 windows and touch delivery"):
    /// transparent contents make the cover hit-testable without drawing.
    private static let transparentImage: CGImage? = {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: CGSize(width: 1.0, height: 1.0), format: format).image { _ in }.cgImage
    }()

    public init(frame: CGRect, botName: String, strings: AgentStrings) {
        super.init(frame: frame)
        self.layer.contents = RelayAgentBrowserCover.transparentImage
        self.accessibilityIdentifier = "relay-agent-browser-cover"
        self.isAccessibilityElement = true
        self.accessibilityLabel = strings.coverLabel(botName)
        self.accessibilityHint = strings.coverHint
        self.accessibilityLanguage = strings.language.rawValue
        self.accessibilityCustomActions = [UIAccessibilityCustomAction(name: strings.takeOver) { [weak self] _ in
            self?.onTap?()
            return true
        }]
        // Taps only: the recognizer fails as soon as the finger moves, so trying to scroll the page never pauses.
        let tap = UITapGestureRecognizer(target: self, action: #selector(self.tapped))
        self.addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    @objc private func tapped() {
        self.onTap?()
    }

    /// The test hook (the debug remote): as if the person tapped.
    public func simulateTap() {
        self.onTap?()
    }
}

/// The agent's panel on the page (docs/relay-browser-v2.md, 1.1–1.6): docked **under** the page as the browser's
/// bottom accessory, so the page gets shorter instead of covered. One line while the agent drives (the current step
/// in the chat's words, «Виталик · DNS · корзина · на телефоне», ✋ and ■); «Ваш ход» with the bot's request and
/// «Готово» / «Не могу» while the bot handed the page over; «Страница у вас» with «Продолжить» while the person has
/// it. Touching and holding the panel shows the code permission and Stop and Forget. Not docked (a bot app's person
/// page) it floats over the page as before.
public final class RelayAgentBrowserBar: UIView {
    public var onStop: ((_ forget: Bool) -> Void)?
    public var onDone: (() -> Void)?
    public var onCant: (() -> Void)?
    public var onTakeOver: (() -> Void)?
    public var onGiveBack: (() -> Void)?
    /// ⌄: the page goes back offscreen and the agent goes on (docs/relay-agent-offscreen.md, "Watching").
    public var onMinimize: (() -> Void)?
    /// The panel's height changed (a state, the message): the host lays the page out again.
    public var onHeightChange: (() -> Void)?
    /// Shows ⌄ (the agent's page while the person watches it offscreen-style).
    public var showsMinimize = false {
        didSet {
            self.minimizeButton.isHidden = !self.showsMinimize || self.isDocked
            self.setNeedsLayout()
        }
    }
    /// Docked under the page (the browser's bottom accessory): flat top corners on the page's edge, no shadow.
    public var isDocked = false {
        didSet {
            self.refresh()
        }
    }

    public enum Mode: Equatable {
        case driving
        case handedOver
        case personHasPage
    }

    public private(set) var mode = Mode.driving
    public private(set) var strings: AgentStrings
    private var name: String
    private var subtitle = ""
    private var activity = ""
    private var canDecline = false
    private var refused = 0
    private var codeGrantLine: String?
    private var forgettable = false

    private let avatar = UIImageView()
    private let initials = UILabel()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let messageLabel = UILabel()
    private let takeOverButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)
    private let minimizeButton = UIButton(type: .system)
    private let resumeButton = UIButton(type: .system)
    private let doneButton: UIButton
    private let cantButton: UIButton

    static let accent = UIColor(red: 0.48, green: 0.38, blue: 1.0, alpha: 1.0)
    static let attention = UIColor(red: 1.0, green: 0.62, blue: 0.04, alpha: 1.0)

    public init(name: String, strings: AgentStrings = AgentStrings(.en)) {
        self.name = name
        self.strings = strings
        func big(_ identifier: String, filled: Bool) -> UIButton {
            var configuration = filled ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
            configuration.cornerStyle = .large
            if filled {
                configuration.baseBackgroundColor = RelayAgentBrowserBar.attention
                configuration.baseForegroundColor = .black
            }
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFont.systemFont(ofSize: 16.0, weight: .semibold)
                return attributes
            }
            let button = UIButton(configuration: configuration)
            button.accessibilityIdentifier = identifier
            return button
        }
        self.doneButton = big("relay-agent-browser-done", filled: true)
        self.cantButton = big("relay-agent-browser-cant", filled: false)
        super.init(frame: .zero)
        self.accessibilityIdentifier = "relay-agent-browser-bar"

        self.avatar.contentMode = .scaleAspectFill
        self.avatar.clipsToBounds = true
        self.avatar.backgroundColor = RelayAgentBrowserBar.accent
        self.avatar.layer.cornerRadius = 18.0
        self.addSubview(self.avatar)
        self.initials.font = .systemFont(ofSize: 15.0, weight: .semibold)
        self.initials.textColor = .white
        self.initials.textAlignment = .center
        self.initials.text = String(name.prefix(1)).uppercased()
        self.avatar.addSubview(self.initials)

        self.titleLabel.font = .systemFont(ofSize: 16.0, weight: .semibold)
        self.titleLabel.textColor = .label
        self.titleLabel.lineBreakMode = .byTruncatingTail
        self.titleLabel.accessibilityIdentifier = "relay-agent-browser-step"
        self.addSubview(self.titleLabel)
        self.subtitleLabel.font = .systemFont(ofSize: 12.5)
        self.subtitleLabel.textColor = .secondaryLabel
        self.subtitleLabel.lineBreakMode = .byTruncatingTail
        self.addSubview(self.subtitleLabel)
        self.messageLabel.font = .systemFont(ofSize: 15.0)
        self.messageLabel.textColor = .label
        self.messageLabel.numberOfLines = 5
        self.messageLabel.accessibilityIdentifier = "relay-agent-browser-message"
        self.addSubview(self.messageLabel)

        func circle(_ button: UIButton, _ symbol: String, _ tint: UIColor, _ identifier: String, _ action: @escaping () -> Void) {
            button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15.0, weight: .semibold)), for: .normal)
            button.tintColor = tint
            button.backgroundColor = tint.withAlphaComponent(0.16)
            button.layer.cornerRadius = 18.0
            button.accessibilityIdentifier = identifier
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
            self.addSubview(button)
        }
        circle(self.takeOverButton, "hand.raised.fill", RelayAgentBrowserBar.accent, "relay-agent-browser-take-over", { [weak self] in self?.onTakeOver?() })
        circle(self.stopButton, "stop.fill", .systemRed, "relay-agent-browser-stop", { [weak self] in self?.onStop?(false) })
        circle(self.minimizeButton, "chevron.down", .secondaryLabel, "relay-agent-browser-minimize", { [weak self] in self?.onMinimize?() })
        self.minimizeButton.isHidden = true

        var resume = UIButton.Configuration.filled()
        resume.cornerStyle = .capsule
        resume.baseBackgroundColor = RelayAgentBrowserBar.accent
        resume.baseForegroundColor = .white
        resume.contentInsets = NSDirectionalEdgeInsets(top: 6.0, leading: 14.0, bottom: 6.0, trailing: 14.0)
        resume.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 15.0, weight: .semibold)
            return attributes
        }
        self.resumeButton.configuration = resume
        self.resumeButton.accessibilityIdentifier = "relay-agent-browser-give-back"
        self.resumeButton.addAction(UIAction { [weak self] _ in self?.onGiveBack?() }, for: .touchUpInside)
        self.addSubview(self.resumeButton)

        self.doneButton.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .touchUpInside)
        self.cantButton.addAction(UIAction { [weak self] _ in self?.onCant?() }, for: .touchUpInside)
        self.addSubview(self.doneButton)
        self.addSubview(self.cantButton)

        self.addInteraction(UIContextMenuInteraction(delegate: self))
        self.applyStyle()
        self.applyStrings()
        self.showDriving()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    // MARK: Content

    /// The bot and task ("Виталик · DNS · корзина"); the avatar's letter.
    public func update(name: String) {
        self.name = name
        self.initials.text = String(name.prefix(1)).uppercased()
        self.refresh()
    }

    /// The second line: «Виталик · DNS · корзина · на телефоне».
    public func update(subtitle: String) {
        self.subtitle = subtitle
        self.refresh()
    }

    public func update(strings: AgentStrings) {
        guard strings != self.strings else { return }
        self.strings = strings
        self.applyStrings()
        self.refresh()
    }

    /// The current step («👆 Нажимаю «В корзину»…»), empty between commands.
    public func update(activity: String) {
        self.activity = activity
        if self.mode == .driving {
            self.refresh()
        }
    }

    /// The line that says the bot can run its own code here without asking, or nil (in the long-press menu).
    public func update(codeGrant line: String?) {
        self.codeGrantLine = line
    }

    /// Whether the menu offers Stop and Forget Permission (the bot is always allowed).
    public func update(forgettable: Bool) {
        self.forgettable = forgettable
        self.stopButton.menu = forgettable ? UIMenu(children: [
            UIAction(title: self.strings.stopAndForget, image: UIImage(systemName: "xmark.shield"), attributes: .destructive) { [weak self] _ in
                self?.onStop?(true)
            }
        ]) : nil
    }

    public func setAvatar(_ image: UIImage?) {
        guard let image else { return }
        self.avatar.image = image
        self.initials.isHidden = true
    }

    public func showDriving() {
        self.mode = .driving
        self.refresh()
    }

    /// `canDecline`: «Не могу» shows only where the plugin knows its end state.
    public func showHandOver(reason: String, canDecline: Bool = false) {
        self.mode = .handedOver
        self.messageLabel.text = AgentText.clean(reason, max: 400)
        self.canDecline = canDecline
        self.refresh()
    }

    /// `refused`: the bot's commands turned away meanwhile (it is told when the person resumes).
    public func showPersonHasPage(refused: Int) {
        self.mode = .personHasPage
        self.refused = refused
        self.refresh()
    }

    private func applyStrings() {
        self.doneButton.configuration?.title = self.strings.done
        self.cantButton.configuration?.title = self.strings.cant
        self.resumeButton.configuration?.title = self.strings.resume
        self.takeOverButton.accessibilityLabel = self.strings.takeOver
        self.stopButton.accessibilityLabel = self.strings.stop
        self.minimizeButton.accessibilityLabel = self.strings.hidePage
        for view in [self, self.titleLabel, self.subtitleLabel, self.messageLabel, self.takeOverButton, self.stopButton, self.minimizeButton, self.resumeButton, self.doneButton, self.cantButton] {
            view.accessibilityLanguage = self.strings.language.rawValue
        }
        self.update(forgettable: self.forgettable)
    }

    private func refresh() {
        switch self.mode {
        case .driving:
            self.titleLabel.text = self.activity.isEmpty ? self.strings.thinking : self.activity
            self.titleLabel.textColor = .label
            self.subtitleLabel.text = self.subtitle.isEmpty ? self.name : self.subtitle
        case .handedOver:
            self.titleLabel.text = "✋ " + self.strings.yourTurn
            self.titleLabel.textColor = RelayAgentBrowserBar.attention
            self.subtitleLabel.text = self.subtitle.isEmpty ? self.name : self.subtitle
        case .personHasPage:
            self.titleLabel.text = "✋ " + self.strings.youHaveThePage
            self.titleLabel.textColor = .label
            self.subtitleLabel.text = self.strings.botWaits(self.botName, asked: self.refused)
        }
        self.takeOverButton.isHidden = self.mode != .driving
        self.resumeButton.isHidden = self.mode != .personHasPage
        // Docked, the page's own ✕ offers «Свернуть» and Stop sits in the long-press menu while the person has the
        // page: the row keeps room for the words (the lab's dock: ✋ ■, or «Продолжить» alone).
        self.minimizeButton.isHidden = !self.showsMinimize || self.isDocked
        self.stopButton.isHidden = self.isDocked && self.mode == .personHasPage
        self.messageLabel.isHidden = self.mode != .handedOver
        self.doneButton.isHidden = self.mode != .handedOver
        self.cantButton.isHidden = self.mode != .handedOver || !self.canDecline
        self.applyStyle()
        self.setNeedsLayout()
        self.invalidateIntrinsicContentSize()
        let height = self.preferredHeight(width: self.bounds.width > 0.0 ? self.bounds.width : 360.0)
        if height != self.reportedHeight {
            self.reportedHeight = height
            self.onHeightChange?()
        }
    }

    private var reportedHeight: CGFloat = 0.0

    /// The bot's name alone (the label is "Виталик · task").
    private var botName: String {
        return self.name.components(separatedBy: " · ").first ?? self.name
    }

    private func applyStyle() {
        let attention = self.mode == .handedOver
        self.backgroundColor = UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            if attention {
                return dark ? UIColor(red: 0.20, green: 0.14, blue: 0.05, alpha: 0.98) : UIColor(red: 1.0, green: 0.96, blue: 0.89, alpha: 0.98)
            }
            return dark ? UIColor(white: 0.11, alpha: 0.98) : UIColor(white: 1.0, alpha: 0.98)
        }
        self.layer.cornerCurve = .continuous
        self.layer.cornerRadius = self.isDocked ? 20.0 : 18.0
        self.layer.maskedCorners = self.isDocked ? [.layerMinXMinYCorner, .layerMaxXMinYCorner] : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        self.layer.borderWidth = attention ? 1.5 : 0.5
        self.layer.borderColor = (attention ? RelayAgentBrowserBar.attention : UIColor.separator).resolvedColor(with: self.traitCollection).cgColor
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = self.isDocked ? 0.12 : 0.22
        self.layer.shadowRadius = self.isDocked ? 8.0 : 14.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: self.isDocked ? -2.0 : 4.0)
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        self.applyStyle()
    }

    // MARK: Layout (the parent sets the frame; CLAUDE.md "View frame ownership")

    private static let side: CGFloat = 16.0
    private static let header: CGFloat = 64.0

    /// The panel's height for a width.
    public func preferredHeight(width: CGFloat) -> CGFloat {
        guard self.mode == .handedOver else {
            return RelayAgentBrowserBar.header
        }
        let text = min(self.messageLabel.sizeThatFits(CGSize(width: width - 2.0 * RelayAgentBrowserBar.side, height: .greatestFiniteMagnitude)).height, 5.0 * 20.0)
        return RelayAgentBrowserBar.header - 6.0 + (text > 0.0 ? text + 12.0 : 0.0) + 46.0 + 14.0
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        return CGSize(width: size.width, height: self.preferredHeight(width: size.width))
    }

    public override var intrinsicContentSize: CGSize {
        return CGSize(width: UIView.noIntrinsicMetric, height: self.preferredHeight(width: self.bounds.width > 0.0 ? self.bounds.width : 360.0))
    }

    private var laidOutWidth: CGFloat = 0.0

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        if bounds.width != self.laidOutWidth {
            self.laidOutWidth = bounds.width
            self.invalidateIntrinsicContentSize()
        }
        let side = RelayAgentBrowserBar.side
        self.avatar.frame = CGRect(x: side, y: 14.0, width: 36.0, height: 36.0)
        self.initials.frame = self.avatar.bounds
        // The buttons on the right of the header row, right to left.
        var right = bounds.width - side
        func place(_ view: UIView, width: CGFloat) {
            guard !view.isHidden else { return }
            right -= width
            view.frame = CGRect(x: right, y: 14.0, width: width, height: 36.0)
            right -= 8.0
        }
        place(self.stopButton, width: 36.0)
        place(self.takeOverButton, width: 36.0)
        if !self.resumeButton.isHidden {
            let width = min(self.resumeButton.sizeThatFits(CGSize(width: 200.0, height: 36.0)).width, 180.0)
            place(self.resumeButton, width: width)
        }
        place(self.minimizeButton, width: 36.0)
        let textX = 60.0
        let textWidth = max(0.0, right - textX)
        self.titleLabel.frame = CGRect(x: textX, y: 12.0, width: textWidth, height: 22.0)
        self.subtitleLabel.frame = CGRect(x: textX, y: 34.0, width: textWidth, height: 17.0)
        guard self.mode == .handedOver else {
            return
        }
        let textHeight = min(self.messageLabel.sizeThatFits(CGSize(width: bounds.width - 2.0 * side, height: .greatestFiniteMagnitude)).height, 5.0 * 20.0)
        self.messageLabel.frame = CGRect(x: side, y: RelayAgentBrowserBar.header - 6.0, width: bounds.width - 2.0 * side, height: textHeight)
        let buttonsY = RelayAgentBrowserBar.header - 6.0 + (textHeight > 0.0 ? textHeight + 12.0 : 0.0)
        let buttons = self.cantButton.isHidden ? [self.doneButton] : [self.doneButton, self.cantButton]
        let width = (bounds.width - 2.0 * side - 10.0 * CGFloat(buttons.count - 1)) / CGFloat(buttons.count)
        for (index, button) in buttons.enumerated() {
            button.frame = CGRect(x: side + CGFloat(index) * (width + 10.0), y: buttonsY, width: width, height: 46.0)
        }
    }

    public var debugText: String {
        var buttons: [String] = []
        switch self.mode {
        case .driving:
            buttons = ["[Take over]"]
        case .handedOver:
            buttons = ["[Done]"] + (self.canDecline ? ["[I can't]"] : [])
        case .personHasPage:
            buttons = ["[Give back]"]
        }
        let message = self.mode == .handedOver ? (self.messageLabel.text ?? "") : ""
        return ([self.titleLabel.text ?? "", self.subtitleLabel.text ?? "", message, self.codeGrantLine ?? ""] + buttons + [self.stopButton.menu == nil ? "[Stop]" : "[Stop (hold: Forget)]", self.isDocked ? "(docked)" : "(floating)"]).filter { !$0.isEmpty }.joined(separator: " | ")
    }
}

extension RelayAgentBrowserBar: UIContextMenuInteractionDelegate {
    /// Touch and hold: the bot's code permission here (a permission, not a status: docs/relay-browser-v2.md, 1.2) and
    /// Stop and Forget.
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        var children: [UIMenuElement] = []
        if self.stopButton.isHidden {
            children.append(UIAction(title: self.strings.stop, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] _ in
                self?.onStop?(false)
            })
        }
        if let line = self.codeGrantLine {
            children.append(UIAction(title: line, image: UIImage(systemName: "chevron.left.forwardslash.chevron.right"), attributes: .disabled) { _ in })
        }
        if self.forgettable {
            children.append(UIAction(title: self.strings.stopAndForget, image: UIImage(systemName: "xmark.shield"), attributes: .destructive) { [weak self] _ in
                self?.onStop?(true)
            })
        }
        guard !children.isEmpty else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: children)
        }
    }
}
