import Foundation
import UIKit
import RelayAppsCore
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
    enum ReturnState {
        case local, offered, sending, failed, unverified, tooLarge, limited, localUnconfirmed
        case changed, incomplete, connection, busy
    }
    var returnState: (() -> ReturnState)?
    var cloudUpload: (() -> Int?)?
    private let uploadBar = UIProgressView(progressViewStyle: .default)
    private let uploadLabel = UILabel()
    private let uploadSpinner = UIActivityIndicatorView(style: .medium)
    var onReturnDecision: ((Bool) -> Void)?
    private var showingReturnChoice = false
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
        self.grabber.isHidden = !self.isDocked
        let shown = self.showsSteps ? Array(self.steps.suffix(RelayAgentBrowserBar.shownSteps)) : []
        for (index, label) in self.stepLabels.enumerated() {
            if index < shown.count {
                let isCurrent = index == shown.count - 1
                label.text = shown[index] + (isCurrent ? "…" : "")
                label.font = isCurrent ? .systemFont(ofSize: 13.0, weight: .semibold) : .systemFont(ofSize: 13.0)
                label.textColor = isCurrent ? .label : .secondaryLabel
                label.isHidden = false
            } else {
                label.isHidden = true
            }
        }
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
        /// The bot's turn ended (its progress post says done): the summary and its answer (2.2).
        case done
    }

    /// «В чат» on the done panel: the conversation the task belongs to.
    public var onOpenChat: (() -> Void)?
    /// «Закрыть» on the done panel: the page closes.
    public var onClosePage: (() -> Void)?

    public private(set) var mode = Mode.driving
    public private(set) var strings: AgentStrings
    private var name: String
    private var subtitle = ""
    private var activity = ""
    private var canDecline = false
    private var refused = 0
    private var codeGrantLine: String?
    private var forgettable = false
    /// The last steps (oldest first; the current one last), shown under the headline while driving (docs/relay-browser-v2.md,
    /// 2.2); the grabber folds them away, for every page of the session.
    private var steps: [String] = []
    /// A consequential step the bot asks to allow (2.4): the hand-over form shows the request's summary.
    private var confirm: AgentConfirm?
    private var confirmSite = ""
    private let confirmTitle = UILabel()
    private let effectLabel = UILabel()
    private var rowViews: [(label: UILabel, value: UILabel)] = []
    public static var stepsFolded = false
    private let grabber = UIView()
    private var stepLabels: [UILabel] = []
    private static let shownSteps = 4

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
                attributes.font = UIFont.systemFont(ofSize: 15.0, weight: .semibold)
                return attributes
            }
            configuration.titleLineBreakMode = .byTruncatingTail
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
        self.uploadBar.isHidden = true
        self.uploadBar.progressTintColor = RelayAgentBrowserBar.accent
        self.uploadBar.accessibilityIdentifier = "relay-cloud-upload-progress"
        self.uploadLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        self.uploadLabel.textColor = .secondaryLabel
        self.uploadLabel.isHidden = true
        self.uploadLabel.accessibilityIdentifier = "relay-cloud-upload-phase"
        self.uploadSpinner.hidesWhenStopped = true
        self.addSubview(self.uploadBar)
        self.addSubview(self.uploadLabel)
        self.addSubview(self.uploadSpinner)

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

        self.doneButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.showingReturnChoice { self.onReturnDecision?(false); return }
            if self.mode == .done { self.onOpenChat?() } else { self.onDone?() }
        }, for: .touchUpInside)
        self.cantButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.showingReturnChoice { self.onReturnDecision?(true); return }
            if self.mode == .done { self.onClosePage?() } else { self.onCant?() }
        }, for: .touchUpInside)
        self.addSubview(self.doneButton)
        self.addSubview(self.cantButton)

        self.confirmTitle.font = .systemFont(ofSize: 19.0, weight: .bold)
        self.confirmTitle.textColor = .label
        self.confirmTitle.numberOfLines = 2
        self.confirmTitle.isHidden = true
        self.confirmTitle.accessibilityIdentifier = "relay-agent-confirm-title"
        self.addSubview(self.confirmTitle)
        self.effectLabel.numberOfLines = 4
        self.effectLabel.isHidden = true
        self.addSubview(self.effectLabel)
        self.grabber.backgroundColor = UIColor.tertiaryLabel
        self.grabber.layer.cornerRadius = 2.5
        self.grabber.isUserInteractionEnabled = false
        self.addSubview(self.grabber)
        for _ in 0 ..< RelayAgentBrowserBar.shownSteps {
            let label = UILabel()
            label.font = .systemFont(ofSize: 13.0)
            label.textColor = .secondaryLabel
            label.lineBreakMode = .byTruncatingTail
            label.isHidden = true
            self.addSubview(label)
            self.stepLabels.append(label)
        }
        let fold = UITapGestureRecognizer(target: self, action: #selector(self.toggleSteps))
        fold.cancelsTouchesInView = false
        self.addGestureRecognizer(fold)
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(self.swipeSteps(_:)))
        swipe.cancelsTouchesInView = false
        self.addGestureRecognizer(swipe)

        // Touch and hold the dock: Telegram's context menu with the dock lifted (RelayMenus; QA B21), UIKit's in the Lab.
        self.menuTrigger = RelayMenuTrigger(view: self, preview: { [weak self] in
            guard let self else { return nil }
            return (self, self.layer.cornerRadius)
        }, menu: { [weak self] in
            return self?.makeMenu()
        })
        // Touch and hold ■: Stop and Forget, the same way.
        self.stopMenuTrigger = RelayMenuTrigger(view: self.stopButton, menu: { [weak self] in
            guard let self, self.forgettable else { return nil }
            return UIMenu(children: [
                RelayMenus.action(title: self.strings.stopAndForget, image: UIImage(systemName: "xmark.shield"), attributes: .destructive) { [weak self] in
                    self?.onStop?(true)
                }
            ])
        })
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
        // UIKit's button menu only without Telegram's (the Relay Lab): the trigger above shows it in Relay.
        self.stopButton.menu = forgettable && RelayMenus.present == nil ? UIMenu(children: [
            RelayMenus.action(title: self.strings.stopAndForget, image: UIImage(systemName: "xmark.shield"), attributes: .destructive) { [weak self] in
                self?.onStop?(true)
            }
        ]) : nil
    }

    private var menuTrigger: RelayMenuTrigger?
    private var stopMenuTrigger: RelayMenuTrigger?

    /// The last steps, oldest first (the current one last).
    public func update(steps: [String]) {
        guard steps != self.steps else { return }
        self.steps = steps
        if self.mode == .driving {
            self.refresh()
        }
    }

    private var showsSteps: Bool {
        return self.isDocked && self.mode == .driving && !RelayAgentBrowserBar.stepsFolded && self.steps.count > 1
    }

    /// A tap on the grabber's strip (the top 18 pt) folds or unfolds the steps.
    @objc private func toggleSteps(_ recognizer: UITapGestureRecognizer) {
        guard self.isDocked, self.mode == .driving, recognizer.location(in: self).y < 18.0 else { return }
        RelayAgentBrowserBar.stepsFolded.toggle()
        self.refresh()
    }

    /// A swipe down folds them, up unfolds them.
    @objc private func swipeSteps(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .ended, self.isDocked, self.mode == .driving else { return }
        let dy = recognizer.translation(in: self).y
        if abs(dy) > 24.0 {
            RelayAgentBrowserBar.stepsFolded = dy > 0.0
            self.refresh()
        }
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

    /// `canDecline`: «Не могу» shows only where the plugin knows its end state. `confirm`: the bot asks to allow a
    /// consequential step (the summary, «Отклонить» / «Разрешить один раз»); `site` is the page's real host.
    public func showHandOver(reason: String, canDecline: Bool = false, confirm: AgentConfirm? = nil, site: String = "") {
        self.mode = .handedOver
        self.messageLabel.text = AgentText.clean(reason, max: 400)
        self.canDecline = canDecline || confirm != nil
        self.confirm = confirm
        self.confirmSite = site
        for row in self.rowViews {
            row.label.removeFromSuperview()
            row.value.removeFromSuperview()
        }
        self.rowViews = []
        if let confirm {
            self.confirmTitle.text = confirm.title
            for row in confirm.rows {
                let label = UILabel()
                label.text = row.label
                label.font = .systemFont(ofSize: 14.0)
                label.textColor = .secondaryLabel
                let value = UILabel()
                value.text = row.value
                value.font = .systemFont(ofSize: 14.0, weight: .semibold)
                value.textColor = .label
                value.textAlignment = .right
                value.lineBreakMode = .byTruncatingTail
                self.addSubview(label)
                self.addSubview(value)
                self.rowViews.append((label, value))
            }
            let effect = NSMutableAttributedString(string: self.strings.whatHappens, attributes: [.font: UIFont.systemFont(ofSize: 13.0, weight: .semibold), .foregroundColor: UIColor.label])
            effect.append(NSAttributedString(string: confirm.effect, attributes: [.font: UIFont.systemFont(ofSize: 13.0), .foregroundColor: UIColor.secondaryLabel]))
            self.effectLabel.attributedText = confirm.effect.isEmpty ? nil : effect
        }
        self.refresh()
    }

    /// The bot's turn ended: «✓ 9 шагов · 4 мин», its answer, «Закрыть» / «В чат».
    public func showDone(summary: String, answer: String, failed: Bool) {
        self.mode = .done
        self.doneSummary = summary
        self.doneFailed = failed
        self.messageLabel.text = AgentText.clean(RelayAgentBrowserBar.plainMarkdown(answer), max: 400)
        self.refresh()
    }

    /// The bot's answer is Mattermost markdown; the panel shows it as plain text («**62 999 ₽**» → «62 999 ₽»).
    static func plainMarkdown(_ text: String) -> String {
        var out = text
        for mark in ["**", "__", "~~", "`"] {
            out = out.replacingOccurrences(of: mark, with: "")
        }
        // [title](url) → title
        if let regex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\([^)]+\\)") {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        }
        return out
    }

    private var doneSummary = ""
    private var doneFailed = false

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

    func refreshCloudReturn() { self.refresh() }

    // A byte acknowledgement only updates these views, never the height of
    // the dock or the website viewport.
    func refreshUpload() {
        let value = self.mode == .handedOver ? self.cloudUpload?() : nil
        guard let value else {
            self.uploadLabel.isHidden = true
            self.uploadBar.isHidden = true
            self.uploadSpinner.stopAnimating()
            return
        }
        self.uploadLabel.isHidden = false
        self.uploadBar.isHidden = value < 0
        self.uploadBar.setProgress(Float(max(0, value)) / 100, animated: value > 0 && !UIAccessibility.isReduceMotionEnabled)
        if value < 0 || value == 100 {
            self.uploadLabel.text = value < 0 ? self.strings.preparingCloud : self.strings.verifyingCloud
            self.uploadSpinner.startAnimating()
        } else {
            self.uploadLabel.text = self.strings.uploadingCloud(value)
            self.uploadSpinner.stopAnimating()
        }
        self.setNeedsLayout()
    }

    private func refresh() {
        let state: ReturnState = (self.mode == .personHasPage || self.mode == .handedOver) ? (self.returnState?() ?? .local) : .local
        switch state {
        case .local, .offered, .sending: self.showingReturnChoice = false
        case .failed, .unverified, .tooLarge, .limited, .localUnconfirmed, .changed, .incomplete, .connection, .busy:
            self.showingReturnChoice = true
        }
        if self.showingReturnChoice || state == .sending {
            self.mode = .handedOver
            self.confirm = nil
            switch state {
            case .tooLarge: self.messageLabel.text = self.strings.returnCloudSize
            case .limited: self.messageLabel.text = self.strings.returnCloudRate
            case .localUnconfirmed: self.messageLabel.text = self.strings.localUnconfirmed
            case .changed: self.messageLabel.text = self.strings.returnCloudChanged
            case .connection: self.messageLabel.text = self.strings.returnCloudConnection
            case .incomplete: self.messageLabel.text = self.strings.returnCloudIncomplete
            case .busy: self.messageLabel.text = self.strings.returnCloudBusy
            default: self.messageLabel.text = self.showingReturnChoice ? self.strings.returnCloudWhy(state == .unverified) : ""
            }
        }
        switch self.mode {
        case .driving:
            self.titleLabel.text = self.activity.isEmpty ? self.strings.thinking : self.activity
            self.titleLabel.textColor = .label
            self.subtitleLabel.text = self.subtitle.isEmpty ? self.name : self.subtitle
        case .handedOver:
            if self.confirm != nil {
                self.titleLabel.text = self.strings.asks(self.botName, site: self.confirmSite)
                self.titleLabel.textColor = .secondaryLabel
                self.subtitleLabel.text = self.subtitle.isEmpty ? self.name : self.subtitle
            } else {
                self.titleLabel.text = "✋ " + self.strings.yourTurn
                self.titleLabel.textColor = RelayAgentBrowserBar.attention
                self.subtitleLabel.text = self.subtitle.isEmpty ? self.name : self.subtitle
            }
        case .done:
            self.titleLabel.text = self.doneSummary
            self.titleLabel.textColor = self.doneFailed ? .systemRed : .systemGreen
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
        self.grabber.isHidden = !self.isDocked
        let shown = self.showsSteps ? Array(self.steps.suffix(RelayAgentBrowserBar.shownSteps)) : []
        for (index, label) in self.stepLabels.enumerated() {
            if index < shown.count {
                let isCurrent = index == shown.count - 1
                label.text = shown[index] + (isCurrent ? "…" : "")
                label.font = isCurrent ? .systemFont(ofSize: 13.0, weight: .semibold) : .systemFont(ofSize: 13.0)
                label.textColor = isCurrent ? .label : .secondaryLabel
                label.isHidden = false
            } else {
                label.isHidden = true
            }
        }
        self.stopButton.isHidden = self.isDocked && self.mode == .personHasPage
        let confirming = self.mode == .handedOver && self.confirm != nil
        let done = self.mode == .done
        self.messageLabel.isHidden = (self.mode != .handedOver && !done) || confirming || (done && (self.messageLabel.text ?? "").isEmpty)
        self.confirmTitle.isHidden = !confirming
        self.effectLabel.isHidden = !confirming || self.effectLabel.attributedText == nil
        for row in self.rowViews {
            row.label.isHidden = !confirming
            row.value.isHidden = !confirming
        }
        self.doneButton.isHidden = self.mode != .handedOver && !done
        self.cantButton.isHidden = (self.mode != .handedOver || !self.canDecline) && !done
        // The confirm form: «Разрешить один раз» in the agent's purple, «Отклонить» beside it.
        self.doneButton.configuration?.title = confirming ? self.strings.allowOnce : self.strings.done
        self.resumeButton.configuration?.title = state == .offered ? self.strings.continueCloud : self.strings.resume
        self.doneButton.isEnabled = state != .sending
        self.doneButton.accessibilityIdentifier = self.showingReturnChoice ? "relay-agent-browser-cloud-retry" : "relay-agent-browser-done"
        self.cantButton.accessibilityIdentifier = self.showingReturnChoice ? "relay-agent-browser-allow-here" : "relay-agent-browser-cant"
        self.doneButton.configuration?.baseBackgroundColor = confirming ? RelayAgentBrowserBar.accent : RelayAgentBrowserBar.attention
        self.doneButton.configuration?.baseForegroundColor = confirming ? .white : .black
        self.cantButton.configuration?.title = confirming ? self.strings.decline : self.strings.cant
        if self.showingReturnChoice {
            self.titleLabel.text = self.strings.returnCloudFailed
            self.doneButton.configuration?.title = self.strings.retryCloud
            self.cantButton.configuration?.title = self.strings.allowHere
            self.cantButton.isHidden = false
        } else if state == .sending {
            self.titleLabel.text = self.strings.returnCloudPending
            self.doneButton.configuration?.title = self.strings.returnCloudPending
            self.cantButton.isHidden = true
        } else if state == .offered && !confirming {
            self.doneButton.configuration?.title = self.strings.continueCloud
        }
        self.refreshUpload()
        if !self.uploadLabel.isHidden {
            self.titleLabel.text = self.strings.transferCloud
            self.titleLabel.textColor = .label
            self.doneButton.isHidden = true
            self.cantButton.isHidden = true
        }
        if done {
            self.doneButton.configuration?.title = self.strings.toChat
            self.doneButton.configuration?.baseBackgroundColor = .systemBlue
            self.doneButton.configuration?.baseForegroundColor = .white
            self.cantButton.configuration?.title = self.strings.closePage
        }
        self.stopButton.isHidden = self.stopButton.isHidden || done
        self.takeOverButton.isHidden = self.takeOverButton.isHidden || done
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
        let attention = self.mode == .handedOver && self.confirm == nil
        // Opaque, as Telegram's panels are (BROW-074: at 0.98 the page's text under the docked panel showed through the
        // finished-task card, WebKit drawing the page past its frame into the dock's place).
        self.backgroundColor = UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            if attention {
                return dark ? UIColor(red: 0.20, green: 0.14, blue: 0.05, alpha: 1.0) : UIColor(red: 1.0, green: 0.96, blue: 0.89, alpha: 1.0)
            }
            return dark ? UIColor(white: 0.11, alpha: 1.0) : UIColor(white: 1.0, alpha: 1.0)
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
        guard self.mode == .handedOver || self.mode == .done else {
            if self.showsSteps {
                return RelayAgentBrowserBar.header + CGFloat(min(self.steps.count, RelayAgentBrowserBar.shownSteps)) * 19.0 + 10.0
            }
            return RelayAgentBrowserBar.header
        }
        let inner = width - 2.0 * RelayAgentBrowserBar.side
        if self.confirm != nil && self.mode == .handedOver {
            return RelayAgentBrowserBar.header - 6.0 + self.confirmBodyHeight(width: inner) + 46.0 + 14.0
        }
        let text = min(self.messageLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height, 5.0 * 20.0)
        return RelayAgentBrowserBar.header - 6.0 + (text > 0.0 ? text + 12.0 : 0.0) + 46.0 + 14.0
    }

    /// The confirm form's title, rows and "what happens" line.
    private func confirmBodyHeight(width: CGFloat) -> CGFloat {
        let title = min(self.confirmTitle.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height, 52.0)
        let rows = CGFloat(self.rowViews.count) * 30.0
        let effect = self.effectLabel.attributedText == nil ? 0.0 : min(self.effectLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height, 72.0) + 10.0
        return title + 10.0 + (rows > 0.0 ? rows + 10.0 : 0.0) + effect + 4.0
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
        self.grabber.frame = CGRect(x: floor((bounds.width - 36.0) / 2.0), y: 5.0, width: 36.0, height: 5.0)
        var stepY = RelayAgentBrowserBar.header - 2.0
        for label in self.stepLabels where !label.isHidden {
            label.frame = CGRect(x: side + 4.0, y: stepY, width: bounds.width - 2.0 * side - 8.0, height: 18.0)
            stepY += 19.0
        }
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
        guard self.mode == .handedOver || self.mode == .done else {
            return
        }
        if self.confirm != nil && self.mode == .handedOver {
            let inner = bounds.width - 2.0 * side
            var y = RelayAgentBrowserBar.header - 6.0
            let titleHeight = min(self.confirmTitle.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height, 52.0)
            self.confirmTitle.frame = CGRect(x: side, y: y, width: inner, height: titleHeight)
            y += titleHeight + 10.0
            for row in self.rowViews {
                let labelWidth = min(row.label.sizeThatFits(CGSize(width: inner, height: 20.0)).width, inner * 0.45)
                row.label.frame = CGRect(x: side, y: y + 5.0, width: labelWidth, height: 20.0)
                row.value.frame = CGRect(x: side + labelWidth + 8.0, y: y + 5.0, width: inner - labelWidth - 8.0, height: 20.0)
                y += 30.0
            }
            if !self.rowViews.isEmpty {
                y += 10.0
            }
            if self.effectLabel.attributedText != nil {
                let height = min(self.effectLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height, 72.0)
                self.effectLabel.frame = CGRect(x: side, y: y, width: inner, height: height)
                y += height + 10.0
            }
            y += 4.0
            let half = (inner - 10.0) / 2.0
            self.cantButton.frame = CGRect(x: side, y: y, width: half, height: 46.0)
            self.doneButton.frame = CGRect(x: side + half + 10.0, y: y, width: half, height: 46.0)
            return
        }
        let textHeight = min(self.messageLabel.sizeThatFits(CGSize(width: bounds.width - 2.0 * side, height: .greatestFiniteMagnitude)).height, 5.0 * 20.0)
        self.messageLabel.frame = CGRect(x: side, y: RelayAgentBrowserBar.header - 6.0, width: bounds.width - 2.0 * side, height: textHeight)
        let buttonsY = RelayAgentBrowserBar.header - 6.0 + (textHeight > 0.0 ? textHeight + 12.0 : 0.0)
        if !self.uploadLabel.isHidden {
            self.uploadSpinner.frame = CGRect(x: side, y: buttonsY + 3.0, width: 20.0, height: 20.0)
            let x = side + (self.uploadSpinner.isAnimating ? 28.0 : 0.0)
            self.uploadLabel.frame = CGRect(x: x, y: buttonsY, width: max(0, bounds.width - x - side), height: 26.0)
            self.uploadBar.frame = CGRect(x: side, y: buttonsY + 34.0, width: max(0, bounds.width - 2.0 * side), height: 4.0)
            return
        }
        let buttons = self.cantButton.isHidden ? [self.doneButton] : (self.mode == .done ? [self.cantButton, self.doneButton] : [self.doneButton, self.cantButton])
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
            buttons = self.confirm != nil ? ["[Decline]", "[Allow Once]"] : ["[Done]"] + (self.canDecline ? ["[I can't]"] : [])
        case .personHasPage:
            buttons = ["[Give back]"]
        case .done:
            buttons = ["[Close]", "[To chat]"]
        }
        var message = (self.mode == .handedOver || self.mode == .done) ? (self.messageLabel.text ?? "") : ""
        if !self.uploadLabel.isHidden { message = self.uploadLabel.text ?? "" }
        if let confirm = self.confirm, self.mode == .handedOver {
            message = "confirm: " + confirm.title + " " + confirm.rows.map { "\($0.label)=\($0.value)" }.joined(separator: ", ") + " · " + confirm.effect
        }
        return ([self.titleLabel.text ?? "", self.subtitleLabel.text ?? "", message, self.codeGrantLine ?? ""] + buttons + [!self.forgettable ? "[Stop]" : "[Stop (hold: Forget)]", self.isDocked ? "(docked)" : "(floating)"]).filter { !$0.isEmpty }.joined(separator: " | ")
    }
}

extension RelayAgentBrowserBar {
    /// Touch and hold: the bot's code permission here as the menu's header (a permission, not a status:
    /// docs/relay-browser-v2.md, 1.2), Stop when the dock shows none, and Stop and Forget.
    func makeMenu() -> UIMenu? {
        var children: [UIMenuElement] = []
        if self.stopButton.isHidden {
            children.append(RelayMenus.action(title: self.strings.stop, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] in
                self?.onStop?(false)
            })
        }
        if self.forgettable {
            children.append(RelayMenus.action(title: self.strings.stopAndForget, image: UIImage(systemName: "xmark.shield"), attributes: .destructive) { [weak self] in
                self?.onStop?(true)
            })
        }
        guard !children.isEmpty else {
            return nil
        }
        return UIMenu(title: self.codeGrantLine ?? "", children: children)
    }
}

/// A soft glow around the page while the agent drives it (purple) or needs the person (orange): docs/relay-browser-v2.md,
/// 2.3. On the web view, under the cover; it never takes a touch.
public final class RelayAgentPageGlow: UIView {
    public enum Mode: Equatable {
        case driving
        case needsYou
    }

    private let shape = CAShapeLayer()
    public private(set) var mode: Mode = .driving

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.isUserInteractionEnabled = false
        self.accessibilityIdentifier = "relay-agent-page-glow"
        self.shape.fillColor = UIColor.clear.cgColor
        self.shape.lineWidth = 3.0
        self.shape.shadowOffset = .zero
        self.shape.shadowRadius = 9.0
        self.shape.shadowOpacity = 0.9
        self.layer.addSublayer(self.shape)
        self.apply()
    }

    /// PERF-004: the glow breathes only where the person can see it. On the offscreen stage (a page the agent drives
    /// while the person is elsewhere, the usual case for a whole task) its loop made the render server redraw the
    /// full-screen page 60 times a second for as long as commands came (~15 % of a core on the simulator, plus its log
    /// stream), for nobody. A page moving between the stage and the screen leaves the window and comes back, which
    /// brings it here.
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        self.updateBreathing()
    }

    private func updateBreathing() {
        let wanted = self.window != nil && !AgentOffscreenStage.isStaged(self)
        if wanted, self.shape.animation(forKey: "breathe") == nil {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.45
            breathe.toValue = 1.0
            breathe.duration = 1.4
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // A slow opacity loop reads the same at 30 frames a second (as the island's and the otter's loops).
            RelayIslandView.limitFrameRate(breathe)
            self.shape.add(breathe, forKey: "breathe")
        } else if !wanted {
            self.shape.removeAnimation(forKey: "breathe")
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func set(mode: Mode) {
        guard mode != self.mode else { return }
        self.mode = mode
        self.apply()
    }

    private func apply() {
        let color = self.mode == .needsYou ? RelayAgentBrowserBar.attention : RelayAgentBrowserBar.accent
        self.shape.strokeColor = color.withAlphaComponent(0.85).cgColor
        self.shape.shadowColor = color.cgColor
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        self.shape.frame = self.bounds
        self.shape.path = UIBezierPath(roundedRect: self.bounds.insetBy(dx: 1.5, dy: 1.5), cornerRadius: 10.0).cgPath
    }
}
