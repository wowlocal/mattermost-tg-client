import Foundation
import UIKit
import RelayAppsCore
import RelayBrowserKit

/// A question to the person in a sheet over the whole window, like Telegram's action sheets: the subclass's content on
/// a card, then one full-width button per answer, over a dimmed window. The view fills what the host presents (Relay:
/// a Telegram `ViewController` shell, `RelayAgentSheetController`; the Lab: a UIKit view controller): the host gives it
/// the geometry (`layout`) and removes what it presented when the sheet calls `onFinished`.
@MainActor
open class AgentSheetView: UIView {
    public let theme: AgentSheetTheme
    /// After the answer's animation: the host removes what it presented.
    public var onFinished: (() -> Void)?
    public private(set) var answered = false

    private let dimView = UIView()
    public let cardView = UIView()
    private var buttons: [UIButton] = []
    private var separators: [UIView] = []
    private var contentLoaded = false
    private var didAnimateIn = false
    /// Keyboards put away while the sheet is up: the composer keeps its focus after a send, and an app window can
    /// never sit above the keyboard's (CLAUDE.md, "iOS 26/27 windows and touch delivery"), so the sheet's buttons
    /// were under the keys.
    private var keyboardObserver: NSObjectProtocol?
    private var keyboardDismissals = 0

    public init(theme: AgentSheetTheme) {
        self.theme = theme
        super.init(frame: .zero)
    }

    required public init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        if let observer = self.keyboardObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Puts the keyboard away (the draft stays in its field) so the person sees the sheet's buttons at once, and
    /// again if something brings it back while the sheet is up (a composer that takes its focus back), a few times
    /// at most.
    public static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes {
            for window in (scene as? UIWindowScene)?.windows ?? [] {
                window.endEditing(true)
            }
        }
    }

    private func watchKeyboard() {
        AgentSheetView.dismissKeyboard()
        guard self.keyboardObserver == nil else {
            return
        }
        self.keyboardObserver = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.answered, self.keyboardDismissals < 5 else {
                    return
                }
                self.keyboardDismissals += 1
                DispatchQueue.main.async {
                    AgentSheetView.dismissKeyboard()
                }
            }
        }
    }

    private func stopWatchingKeyboard() {
        if let observer = self.keyboardObserver {
            NotificationCenter.default.removeObserver(observer)
            self.keyboardObserver = nil
        }
    }

    /// The host is about to show the sheet: puts the keyboard away and builds the content (once).
    public func load() {
        self.watchKeyboard()
        guard !self.contentLoaded else {
            return
        }
        self.contentLoaded = true
        self.dimView.backgroundColor = self.theme.dim
        self.dimView.alpha = 0.0
        self.addSubview(self.dimView)

        self.cardView.backgroundColor = self.theme.card
        self.cardView.layer.cornerRadius = 16.0
        self.cardView.layer.cornerCurve = .continuous
        self.cardView.clipsToBounds = true
        self.addSubview(self.cardView)

        self.loadContent()
    }

    /// Adds the content views to `cardView` and the buttons (`addButton`), in order.
    open func loadContent() {
    }

    /// Lays the content out from the card's top inset, `width` wide, in at most `available` points; returns its
    /// height.
    open func layoutContent(width: CGFloat, available: CGFloat) -> CGFloat {
        return 0.0
    }

    /// A full-width button under the content that runs `action` when tapped. The caller may give it a `menu`, which
    /// then opens on touch and hold while a tap still acts.
    @discardableResult
    public func addButton(_ title: String, weight: UIFont.Weight, identifier: String, action: @escaping () -> Void) -> UIButton {
        let separator = UIView()
        separator.backgroundColor = self.theme.separator
        self.cardView.addSubview(separator)
        self.separators.append(separator)
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(self.theme.accent, for: .normal)
        button.titleLabel?.font = RelayTextSize.font(17.0, weight: weight)
        button.titleLabel?.numberOfLines = 2
        button.titleLabel?.textAlignment = .center
        button.addAction(UIAction { _ in
            action()
        }, for: .touchUpInside)
        button.accessibilityIdentifier = identifier
        self.cardView.addSubview(button)
        self.buttons.append(button)
        return button
    }

    /// Lays the sheet out in the host's `size` (the view's own bounds): `sideInset` on each side (at least the side
    /// safe insets), `bottomInset` above the bottom (the home indicator, a keyboard), and the card's top at most up to
    /// `topLimit`. The first layout slides the card in.
    public func layout(size: CGSize, sideInset: CGFloat, bottomInset: CGFloat, topLimit: CGFloat) {
        self.dimView.frame = CGRect(origin: .zero, size: size)
        let width = min(size.width - sideInset * 2.0, 480.0)
        let inner = width - 32.0
        let maxHeight = size.height - topLimit - bottomInset

        let buttonHeights = self.buttons.map { button -> CGFloat in
            let fit = button.titleLabel?.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height ?? 20.0
            return max(57.0, ceil(fit) + 24.0)
        }
        let topInset: CGFloat = 20.0
        let gapBeforeButtons: CGFloat = 16.0
        let contentHeight = self.layoutContent(width: inner, available: max(120.0, maxHeight - topInset - gapBeforeButtons - buttonHeights.reduce(0.0, +)))

        var y = topInset + contentHeight + gapBeforeButtons
        let separatorHeight = 1.0 / UIScreen.main.scale
        for (index, button) in self.buttons.enumerated() {
            self.separators[index].frame = CGRect(x: 0.0, y: y, width: width, height: separatorHeight)
            button.frame = CGRect(x: 16.0, y: y, width: inner, height: buttonHeights[index])
            y += buttonHeights[index]
        }
        let cardHeight = min(maxHeight, y)
        let cardFrame = CGRect(x: floor((size.width - width) / 2.0), y: size.height - bottomInset - cardHeight, width: width, height: cardHeight)
        if self.didAnimateIn {
            self.cardView.frame = cardFrame
        } else {
            self.didAnimateIn = true
            self.cardView.frame = cardFrame.offsetBy(dx: 0.0, dy: cardHeight + bottomInset)
            UIView.animate(withDuration: 0.4, delay: 0.0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0.0, options: [.allowUserInteraction], animations: {
                self.cardView.frame = cardFrame
                self.dimView.alpha = 1.0
            })
        }
    }

    /// Marks the sheet answered (once): the subclass reports its answer first, then the card slides away and the
    /// host is told (`onFinished`). False when it was answered already.
    func finish(report: () -> Void) -> Bool {
        guard !self.answered else {
            return false
        }
        self.answered = true
        self.stopWatchingKeyboard()
        report()
        let offset = self.cardView.frame.height + 40.0
        UIView.animate(withDuration: 0.25, delay: 0.0, options: [.curveEaseIn], animations: {
            self.cardView.frame = self.cardView.frame.offsetBy(dx: 0.0, dy: offset)
            self.dimView.alpha = 0.0
        }, completion: { [weak self] _ in
            self?.onFinished?()
        })
        return true
    }

    /// The host took the sheet away unanswered: it answers its dismiss answer (no animation; the host removes it).
    open func dismissUnanswered() {
        self.stopWatchingKeyboard()
    }

    func markAnsweredWithoutAnimation(report: () -> Void) {
        if !self.answered {
            self.answered = true
            report()
        }
        self.stopWatchingKeyboard()
    }

    /// The sheet's text (DEBUG state).
    open var debugText: String {
        return ""
    }
}

/// A sheet that asks one question: `onAnswer` is called once, with the button the person tapped, or `dismissAnswer`
/// when the host takes the sheet away unanswered.
@MainActor
open class AgentQuestionSheet<Answer>: AgentSheetView {
    private let dismissAnswer: Answer
    /// Called once, with the button the person tapped (or `dismissAnswer` when the sheet goes away unanswered).
    public var onAnswer: ((Answer) -> Void)?

    public init(theme: AgentSheetTheme, dismissAnswer: Answer) {
        self.dismissAnswer = dismissAnswer
        super.init(theme: theme)
    }

    required public init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// A full-width button under the content that answers `answer` when tapped.
    @discardableResult
    public func addButton(_ title: String, answer: Answer, weight: UIFont.Weight, identifier: String) -> UIButton {
        return self.addButton(title, weight: weight, identifier: identifier, action: { [weak self] in
            self?.answer(answer)
        })
    }

    /// The person's answer, from a button or the debug remote; the sheet slides away.
    public func answer(_ answer: Answer) {
        _ = self.finish(report: {
            self.onAnswer?(answer)
        })
    }

    override open func dismissUnanswered() {
        self.markAnsweredWithoutAnimation(report: {
            self.onAnswer?(self.dismissAnswer)
        })
    }
}

public enum RelayAgentConsentAnswer {
    case deny
    /// Until the browser it drives closes.
    case allow
    /// Saved on the device for this account, until Stop and Forget Permission.
    case always
}

/// "Let <bot> use your browser?". A tap on Allow allows the bot until the browser closes; touching and holding Allow
/// opens a menu with Always Allow <bot>, which keeps the permission on the device.
@MainActor
public final class RelayAgentConsentSheet: AgentQuestionSheet<RelayAgentConsentAnswer> {
    public static let hint = "Touch and hold Allow to always allow this bot."

    private let botName: String
    private let detail: String
    private let strings: AgentStrings
    private let titleLabel = UILabel()
    private let textLabel = UILabel()
    private let hintLabel = UILabel()
    private var allowMenuTrigger: RelayMenuTrigger?

    public init(theme: AgentSheetTheme, botName: String, detail: String, strings: AgentStrings = AgentStrings(.en)) {
        self.botName = botName
        self.detail = detail
        self.strings = strings
        super.init(theme: theme, dismissAnswer: .deny)
    }

    required public init?(coder: NSCoder) {
        preconditionFailure()
    }

    override public func loadContent() {
        self.cardView.accessibilityIdentifier = "relay-agent-consent-sheet"

        self.titleLabel.text = self.strings.consentTitle(self.botName)
        self.titleLabel.font = RelayTextSize.font(17.0, weight: .semibold)
        self.titleLabel.textColor = self.theme.primaryText
        self.titleLabel.textAlignment = .center
        self.titleLabel.numberOfLines = 0

        self.textLabel.text = self.detail
        self.textLabel.font = RelayTextSize.font(15.0)
        self.textLabel.textColor = self.theme.primaryText
        self.textLabel.textAlignment = .center
        self.textLabel.numberOfLines = 0

        self.hintLabel.text = self.strings.consentHint
        self.hintLabel.font = RelayTextSize.font(13.0)
        self.hintLabel.textColor = self.theme.secondaryText
        self.hintLabel.textAlignment = .center
        self.hintLabel.numberOfLines = 0

        for label in [self.titleLabel, self.textLabel, self.hintLabel] {
            self.cardView.addSubview(label)
        }

        let allow = self.addButton(self.strings.allow, answer: .allow, weight: .semibold, identifier: "relay-agent-consent-allow")
        // Touch and hold Allow: «Always allow» in Telegram's context menu (RelayMenus; QA B21), UIKit's in the Lab.
        let makeMenu: () -> UIMenu = { [weak self] in
            return UIMenu(children: [
                RelayMenus.action(title: self?.strings.alwaysAllow(self?.botName ?? "") ?? "", image: UIImage(systemName: "checkmark.shield")) { [weak self] in
                    self?.answer(.always)
                }
            ])
        }
        if RelayMenus.present != nil {
            self.allowMenuTrigger = RelayMenuTrigger(view: allow, menu: makeMenu)
        } else {
            allow.menu = makeMenu()
            allow.showsMenuAsPrimaryAction = false
        }
        self.addButton(self.strings.dontAllow, answer: .deny, weight: .regular, identifier: "relay-agent-consent-deny")
    }

    override public func layoutContent(width: CGFloat, available: CGFloat) -> CGFloat {
        var y: CGFloat = 20.0
        for (label, gap) in [(self.titleLabel, 8.0), (self.textLabel, 10.0), (self.hintLabel, 0.0)] {
            let height = ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            label.frame = CGRect(x: 16.0, y: y, width: width, height: height)
            y += height + gap
        }
        return y - 20.0
    }

    override public var debugText: String {
        return [self.titleLabel.text ?? "", self.textLabel.text ?? "", self.hintLabel.text ?? ""].joined(separator: " | ")
    }
}

/// Whether a bot may run the JavaScript it wrote on the page: the bot, the site, the bot's purpose, the code itself
/// (scrollable, monospaced), what such code can do, and Don't Allow / Run Once / Allow on This Site.
public enum RelayAgentEvalAnswer {
    case deny
    case once
    case site
}

@MainActor
public final class RelayAgentEvalSheet: AgentQuestionSheet<RelayAgentEvalAnswer> {
    private let botName: String
    private let origin: String
    private let purpose: String
    private let code: String
    private let world: String

    private let headerScroll = UIScrollView()
    private let titleLabel = UILabel()
    private let originLabel = UILabel()
    private let purposeLabel = UILabel()
    private let codeView = UITextView()
    private let codeCaption = UILabel()
    private let warningLabel = UILabel()

    private var strings = AgentStrings(.en)

    public convenience init(theme: AgentSheetTheme, botName: String, origin: String, purpose: String, code: String, world: String, strings: AgentStrings) {
        self.init(theme: theme, botName: botName, origin: origin, purpose: purpose, code: code, world: world)
        self.strings = strings
    }

    public init(theme: AgentSheetTheme, botName: String, origin: String, purpose: String, code: String, world: String) {
        self.botName = botName
        self.origin = origin
        self.purpose = purpose
        self.code = code
        self.world = world
        super.init(theme: theme, dismissAnswer: .deny)
    }

    required public init?(coder: NSCoder) {
        preconditionFailure()
    }

    override public func loadContent() {
        self.cardView.accessibilityIdentifier = "relay-agent-eval-sheet"

        self.titleLabel.text = self.strings.evalTitle(self.botName)
        self.titleLabel.font = RelayTextSize.font(17.0, weight: .semibold)
        self.titleLabel.textColor = self.theme.primaryText
        self.titleLabel.textAlignment = .center
        self.titleLabel.numberOfLines = 0

        let site = self.origin.components(separatedBy: "://").last ?? self.origin
        self.originLabel.text = site + (self.world == "page" ? self.strings.withSiteScripts : "")
        self.originLabel.font = .monospacedSystemFont(ofSize: 13.0, weight: .medium)
        self.originLabel.textColor = self.theme.secondaryText
        self.originLabel.textAlignment = .center
        self.originLabel.numberOfLines = 0

        let purposeText = NSMutableAttributedString(string: self.strings.botSays, attributes: [.font: RelayTextSize.font(15.0, weight: .semibold), .foregroundColor: self.theme.primaryText])
        purposeText.append(NSAttributedString(string: self.purpose, attributes: [.font: RelayTextSize.font(15.0), .foregroundColor: self.theme.primaryText]))
        self.purposeLabel.attributedText = purposeText
        self.purposeLabel.numberOfLines = 0

        let lines = self.code.split(separator: "\n", omittingEmptySubsequences: false).count
        self.codeCaption.text = self.strings.codeLines(lines)
        self.codeCaption.font = RelayTextSize.font(12.0, weight: .medium)
        self.codeCaption.textColor = self.theme.secondaryText

        self.codeView.text = self.code
        self.codeView.font = .monospacedSystemFont(ofSize: 12.0, weight: .regular)
        self.codeView.textColor = self.theme.inputText
        self.codeView.backgroundColor = self.theme.inputBackground
        self.codeView.isEditable = false
        self.codeView.isSelectable = true
        self.codeView.autocorrectionType = .no
        self.codeView.dataDetectorTypes = []
        self.codeView.layer.cornerRadius = 10.0
        self.codeView.layer.cornerCurve = .continuous
        self.codeView.textContainerInset = UIEdgeInsets(top: 8.0, left: 6.0, bottom: 8.0, right: 6.0)
        self.codeView.alwaysBounceVertical = true
        self.codeView.accessibilityIdentifier = "relay-agent-eval-code"

        self.warningLabel.text = self.strings.evalWarning
        self.warningLabel.font = RelayTextSize.font(13.0)
        self.warningLabel.textColor = self.theme.destructive
        self.warningLabel.numberOfLines = 0

        self.headerScroll.alwaysBounceVertical = false
        self.headerScroll.showsVerticalScrollIndicator = true
        for subview in [self.titleLabel, self.originLabel, self.purposeLabel] {
            self.headerScroll.addSubview(subview)
        }
        self.cardView.addSubview(self.headerScroll)
        self.cardView.addSubview(self.codeCaption)
        self.cardView.addSubview(self.codeView)
        self.cardView.addSubview(self.warningLabel)

        self.addButton(self.strings.dontAllow, answer: .deny, weight: .semibold, identifier: "relay-agent-eval-deny")
        self.addButton(self.strings.runOnce, answer: .once, weight: .regular, identifier: "relay-agent-eval-once")
        self.addButton(self.strings.allowOnSite, answer: .site, weight: .regular, identifier: "relay-agent-eval-site")
    }

    override public func layoutContent(width inner: CGFloat, available: CGFloat) -> CGFloat {
        // Header (title, site, purpose) scrolls on its own when the purpose is long.
        var y: CGFloat = 0.0
        let titleHeight = ceil(self.titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        self.titleLabel.frame = CGRect(x: 0.0, y: y, width: inner, height: titleHeight)
        y += titleHeight + 4.0
        let originHeight = ceil(self.originLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        self.originLabel.frame = CGRect(x: 0.0, y: y, width: inner, height: originHeight)
        y += originHeight + 12.0
        let purposeHeight = ceil(self.purposeLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        self.purposeLabel.frame = CGRect(x: 0.0, y: y, width: inner, height: purposeHeight)
        y += purposeHeight
        let headerContentHeight = y
        self.headerScroll.contentSize = CGSize(width: inner, height: headerContentHeight)

        let captionHeight: CGFloat = 16.0
        let warningHeight = ceil(self.warningLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        let fixed: CGFloat = 14.0 + captionHeight + 6.0 + 12.0 + warningHeight
        let codeNatural = ceil(self.codeView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        let space = max(120.0, available - fixed)
        let headerHeight = min(headerContentHeight, max(60.0, space * 0.35))
        let codeHeight = max(64.0, min(codeNatural, space - headerHeight))

        var cy: CGFloat = 20.0
        self.headerScroll.frame = CGRect(x: 16.0, y: cy, width: inner, height: headerHeight)
        cy += headerHeight + 14.0
        self.codeCaption.frame = CGRect(x: 18.0, y: cy, width: inner - 4.0, height: captionHeight)
        cy += captionHeight + 6.0
        self.codeView.frame = CGRect(x: 16.0, y: cy, width: inner, height: codeHeight)
        cy += codeHeight + 12.0
        self.warningLabel.frame = CGRect(x: 16.0, y: cy, width: inner, height: warningHeight)
        cy += warningHeight
        return cy - 20.0
    }

    override public var debugText: String {
        return [self.titleLabel.text ?? "", self.originLabel.text ?? "", self.purposeLabel.attributedText?.string ?? "", "\(self.code.count) chars of code", self.warningLabel.text ?? ""].joined(separator: " | ")
    }
}
