import Foundation
import UIKit
import RelayBrowserKit

/// Over the web view while the person watches a page the bot handed over (docs/relay-agent-offscreen.md, "The request
/// card on the page"): the bot's avatar and name, its message in its own words, Done / I can't / Stop. At the top of
/// the page, or at the bottom when the element the bot points at is in the top half; collapsible to one line (the
/// chevron) and draggable between top and bottom, so it never sits on what the person needs.
public final class AgentRequestCard: UIView {
    public var onDone: (() -> Void)?
    public var onCant: (() -> Void)?
    public var onStop: (() -> Void)?
    /// The card moved (top or bottom) or collapsed: the host lays it out again.
    public var onPlacementChanged: (() -> Void)?

    /// Docked at the bottom by default: at the top it covered a sign-in page's own button (Android, "Continue as …");
    /// beside the element the bot points at when there is one.
    public private(set) var atBottom = true
    public private(set) var collapsed = false
    private let avatar = UIImageView()
    private let initials = UILabel()
    private let nameLabel = UILabel()
    private let messageLabel = UILabel()
    private let chevron = UIButton(type: .system)
    private let doneButton: UIButton
    private let cantButton: UIButton
    private let stopButton: UIButton
    private let botName: String
    public let message: String

    private let siteLabel = UILabel()
    private let canDecline: Bool
    private let strings: AgentStrings

    /// `message` and `botName` are the bot's text in native chrome: cleaned (no bidi controls) and capped; `site`, the
    /// page's real host, stands beside them so the bot cannot pass for another site. `canDecline`: "I can't" shows
    /// only when the plugin knows its end state.
    public init(botName: String, message: String, site: String, canDecline: Bool, avatar: UIImage?, strings: AgentStrings = AgentStrings(.en)) {
        self.botName = AgentText.clean(botName, max: 60)
        self.message = AgentText.clean(message, max: 400)
        self.canDecline = canDecline
        self.strings = strings
        func button(_ title: String, _ style: UIButton.Configuration, _ identifier: String) -> UIButton {
            var configuration = style
            configuration.title = title
            configuration.cornerStyle = .large
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFont.systemFont(ofSize: 15.0, weight: .semibold)
                return attributes
            }
            let button = UIButton(configuration: configuration)
            button.accessibilityIdentifier = identifier
            return button
        }
        self.doneButton = button(strings.done, .filled(), "relay-agent-request-done")
        self.cantButton = button(strings.cant, .gray(), "relay-agent-request-cant")
        var stopStyle = UIButton.Configuration.gray()
        stopStyle.baseForegroundColor = .systemRed
        self.stopButton = button(strings.stop, stopStyle, "relay-agent-request-stop")
        super.init(frame: .zero)
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 0.97) : UIColor(white: 1.0, alpha: 0.97) }
        self.layer.cornerRadius = 20.0
        self.layer.cornerCurve = .continuous
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.22
        self.layer.shadowRadius = 14.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 4.0)
        self.layer.borderWidth = 1.5
        self.accessibilityIdentifier = "relay-agent-request-card"

        self.avatar.image = avatar
        self.avatar.contentMode = .scaleAspectFill
        self.avatar.clipsToBounds = true
        self.avatar.layer.cornerRadius = 18.0
        self.avatar.backgroundColor = .systemBlue
        self.addSubview(self.avatar)
        self.initials.text = String(self.botName.prefix(1)).uppercased()
        self.initials.font = .systemFont(ofSize: 16.0, weight: .semibold)
        self.initials.textColor = .white
        self.initials.textAlignment = .center
        self.initials.isHidden = avatar != nil
        self.avatar.addSubview(self.initials)
        self.nameLabel.text = self.botName
        self.siteLabel.text = site.isEmpty ? "" : strings.onSite(site)
        self.siteLabel.font = .systemFont(ofSize: 12.0)
        self.siteLabel.textColor = .tertiaryLabel
        self.siteLabel.accessibilityIdentifier = "relay-agent-request-site"
        self.addSubview(self.siteLabel)
        self.nameLabel.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.nameLabel.textColor = .secondaryLabel
        self.addSubview(self.nameLabel)
        self.messageLabel.text = self.message
        self.messageLabel.font = .systemFont(ofSize: 16.0, weight: .medium)
        self.messageLabel.textColor = .label
        self.messageLabel.numberOfLines = 0
        self.messageLabel.accessibilityIdentifier = "relay-agent-request-message"
        self.addSubview(self.messageLabel)
        self.chevron.setImage(UIImage(systemName: "chevron.up"), for: .normal)
        self.chevron.accessibilityIdentifier = "relay-agent-request-collapse"
        self.chevron.accessibilityLabel = strings.collapse
        self.chevron.addAction(UIAction { [weak self] _ in self?.toggleCollapsed() }, for: .touchUpInside)
        self.addSubview(self.chevron)
        for button in [self.doneButton, self.cantButton, self.stopButton] {
            self.addSubview(button)
        }
        self.cantButton.isHidden = !canDecline
        self.doneButton.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .touchUpInside)
        self.cantButton.addAction(UIAction { [weak self] _ in self?.onCant?() }, for: .touchUpInside)
        self.stopButton.addAction(UIAction { [weak self] _ in self?.onStop?() }, for: .touchUpInside)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.pan(_:)))
        self.addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(self.tapCollapsed))
        self.addGestureRecognizer(tap)
        // Docked at the bottom, it stays above the keyboard while the person types on the page (a sign-in).
        self.keyboardObserver = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            MainActor.assumeIsolated {
                self?.keyboardFrame = frame
                self?.onPlacementChanged?()
            }
        }
    }

    deinit {
        if let observer = self.keyboardObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private var keyboardObserver: NSObjectProtocol?
    /// The keyboard's frame in screen coordinates (zero height when it is down).
    private var keyboardFrame: CGRect = .zero

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func setAvatar(_ image: UIImage?) {
        guard let image else { return }
        self.avatar.image = image
        self.initials.isHidden = true
    }

    /// Bottom when the element the bot points at is in the top half of the page's viewport.
    public func place(atBottom: Bool) {
        self.atBottom = atBottom
        self.onPlacementChanged?()
    }

    private func toggleCollapsed() {
        self.collapsed.toggle()
        self.chevron.setImage(UIImage(systemName: self.collapsed ? "chevron.down" : "chevron.up"), for: .normal)
        self.chevron.accessibilityLabel = self.collapsed ? self.strings.expand : self.strings.collapse
        self.onPlacementChanged?()
    }

    @objc private func tapCollapsed() {
        if self.collapsed {
            self.toggleCollapsed()
        }
    }

    @objc private func pan(_ pan: UIPanGestureRecognizer) {
        guard let superview = self.superview else { return }
        let move = pan.translation(in: superview)
        switch pan.state {
        case .changed:
            self.transform = CGAffineTransform(translationX: 0.0, y: move.y)
        case .ended, .cancelled:
            self.transform = .identity
            let center = self.frame.midY + move.y
            let bottom = center > superview.bounds.midY
            if bottom != self.atBottom {
                self.atBottom = bottom
            }
            self.onPlacementChanged?()
        default:
            break
        }
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        if self.collapsed {
            return CGSize(width: size.width, height: 48.0)
        }
        let message = self.messageLabel.sizeThatFits(CGSize(width: size.width - 32.0, height: .greatestFiniteMagnitude)).height
        return CGSize(width: size.width, height: 14.0 + 36.0 + 8.0 + min(message, 120.0) + 14.0 + 44.0 + 14.0)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.layer.borderColor = self.tintColor.cgColor
        if self.collapsed {
            self.avatar.frame = CGRect(x: 10.0, y: 8.0, width: 32.0, height: 32.0)
            self.avatar.layer.cornerRadius = 16.0
            self.initials.frame = self.avatar.bounds
            self.nameLabel.isHidden = true
            self.siteLabel.isHidden = true
            self.messageLabel.numberOfLines = 1
            self.messageLabel.frame = CGRect(x: 50.0, y: 8.0, width: bounds.width - 50.0 - 44.0, height: 32.0)
            self.chevron.frame = CGRect(x: bounds.width - 42.0, y: 6.0, width: 36.0, height: 36.0)
            for button in [self.doneButton, self.cantButton, self.stopButton] {
                button.isHidden = true
            }
            return
        }
        self.nameLabel.isHidden = false
        self.siteLabel.isHidden = false
        self.messageLabel.numberOfLines = 0
        for button in self.visibleButtons {
            button.isHidden = false
        }
        self.avatar.frame = CGRect(x: 16.0, y: 14.0, width: 36.0, height: 36.0)
        self.avatar.layer.cornerRadius = 18.0
        self.initials.frame = self.avatar.bounds
        self.nameLabel.frame = CGRect(x: 60.0, y: 14.0, width: bounds.width - 60.0 - 50.0, height: 18.0)
        self.siteLabel.frame = CGRect(x: 60.0, y: 32.0, width: bounds.width - 60.0 - 50.0, height: 16.0)
        self.chevron.frame = CGRect(x: bounds.width - 46.0, y: 14.0, width: 36.0, height: 36.0)
        let messageHeight = min(self.messageLabel.sizeThatFits(CGSize(width: bounds.width - 32.0, height: .greatestFiniteMagnitude)).height, 120.0)
        self.messageLabel.frame = CGRect(x: 16.0, y: 58.0, width: bounds.width - 32.0, height: messageHeight)
        let y = 58.0 + messageHeight + 14.0
        let buttons = self.visibleButtons
        let count = CGFloat(buttons.count)
        let width = (bounds.width - 32.0 - 10.0 * (count - 1.0)) / count
        for (index, button) in buttons.enumerated() {
            button.frame = CGRect(x: 16.0 + CGFloat(index) * (width + 10.0), y: y, width: width, height: 44.0)
        }
    }

    private var visibleButtons: [UIButton] {
        return self.canDecline ? [self.doneButton, self.cantButton, self.stopButton] : [self.doneButton, self.stopButton]
    }

    /// Lays the card out in `container` over the web view's frame (`pageFrame`, in the container's coordinates).
    public func layout(in container: UIView, pageFrame: CGRect, bottomInset: CGFloat) {
        let width = min(pageFrame.width - 24.0, 520.0)
        let height = self.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let x = pageFrame.midX - width / 2.0
        // Above the home indicator and the keyboard, whichever reaches higher into the page.
        var bottom = max(bottomInset, container.safeAreaInsets.bottom - (container.bounds.maxY - pageFrame.maxY))
        if self.keyboardFrame.height > 0.0, let window = container.window {
            let keyboard = container.convert(window.convert(self.keyboardFrame, from: nil), from: window)
            bottom = max(bottom, pageFrame.maxY - keyboard.minY)
        }
        let y = self.atBottom ? pageFrame.maxY - bottom - height - 12.0 : pageFrame.minY + 12.0
        self.frame = CGRect(x: x, y: y, width: width, height: height)
    }

    public var debugText: String {
        return "\(self.botName) \(self.siteLabel.text ?? ""): \(self.message) [Done]\(self.canDecline ? " [I can't]" : "") [Stop]\(self.atBottom ? " (bottom)" : " (top)")\(self.collapsed ? " (collapsed)" : "")"
    }
}

/// Text a bot wrote, shown in native chrome (cards, the chip, the request card): bidi controls and other invisible
/// format characters removed (they can make one site's name read as another's), whitespace collapsed, capped.
public enum AgentText {
    public static func clean(_ text: String, max: Int) -> String {
        let scalars = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x200B ... 0x200F, 0x202A ... 0x202E, 0x2060 ... 0x2069, 0x061C, 0xFEFF:
                return false
            default:
                return true
            }
        }
        var cleaned = String(String.UnicodeScalarView(scalars))
        cleaned = cleaned.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        if cleaned.count > max {
            cleaned = String(cleaned.prefix(max - 1)) + "…"
        }
        return cleaned
    }
}
