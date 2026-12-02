import Foundation
import UIKit
import AsyncDisplayKit
import Display
import TelegramPresentationData

/// Relay Agent Browser (`docs/relay-agent-browser.md`): a question to the person in a sheet over the whole window,
/// like Telegram's action sheets: the subclass's content on a card, then one full-width button per answer. The
/// answer is reported once (`onAnswer`), with `dismissAnswer` when the sheet goes away unanswered.
class RelayAgentSheetController<Answer>: ViewController {
    let presentationData: PresentationData
    private let dismissAnswer: Answer
    /// Called once, with the button the person tapped (or `dismissAnswer` when the sheet goes away unanswered).
    var onAnswer: ((Answer) -> Void)?
    private var answered = false

    private let dimView = UIView()
    let cardView = UIView()
    private var buttons: [UIButton] = []
    private var separators: [UIView] = []
    private var didAnimateIn = false
    /// Keyboards put away while the sheet is up: the composer keeps its focus after a send, and an app window can
    /// never sit above the keyboard's (CLAUDE.md, "iOS 26/27 windows and touch delivery"), so the sheet's buttons
    /// were under the keys.
    private var keyboardObserver: NSObjectProtocol?
    private var keyboardDismissals = 0

    init(presentationData: PresentationData, dismissAnswer: Answer) {
        self.presentationData = presentationData
        self.dismissAnswer = dismissAnswer
        super.init(navigationBarPresentationData: nil)
        self.blocksBackgroundWhenInOverlay = true
        self.statusBar.statusBarStyle = .Ignore
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = self.keyboardObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Puts the keyboard away (the draft stays in its field) so the person sees the sheet's buttons at once, and
    /// again if something brings it back while the sheet is up (a composer that takes its focus back), a few times
    /// at most.
    static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes {
            for window in (scene as? UIWindowScene)?.windows ?? [] {
                window.endEditing(true)
            }
        }
    }

    private func watchKeyboard() {
        RelayAgentSheetController.dismissKeyboard()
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
                    RelayAgentSheetController.dismissKeyboard()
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

    override func loadDisplayNode() {
        self.watchKeyboard()
        self.displayNode = ASDisplayNode()
        self.displayNodeDidLoad()
        let view = self.displayNode.view
        let theme = self.presentationData.theme.actionSheet

        self.dimView.backgroundColor = theme.dimColor
        self.dimView.alpha = 0.0
        view.addSubview(self.dimView)

        self.cardView.backgroundColor = theme.opaqueItemBackgroundColor
        self.cardView.layer.cornerRadius = 16.0
        self.cardView.layer.cornerCurve = .continuous
        self.cardView.clipsToBounds = true
        view.addSubview(self.cardView)

        self.loadContent()
    }

    /// Adds the content views to `cardView` and the buttons (`addButton`), in order.
    func loadContent() {
    }

    /// Lays the content out from the card's top inset, `width` wide, in at most `available` points; returns its
    /// height.
    func layoutContent(width: CGFloat, available: CGFloat) -> CGFloat {
        return 0.0
    }

    /// A full-width button under the content that answers `answer` when tapped. The caller may give it a `menu`,
    /// which then opens on touch and hold while a tap still answers.
    @discardableResult
    func addButton(_ title: String, answer: Answer, weight: UIFont.Weight, identifier: String) -> UIButton {
        let theme = self.presentationData.theme.actionSheet
        let separator = UIView()
        separator.backgroundColor = theme.opaqueItemSeparatorColor
        self.cardView.addSubview(separator)
        self.separators.append(separator)
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(theme.controlAccentColor, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 17.0, weight: weight)
        button.titleLabel?.numberOfLines = 2
        button.titleLabel?.textAlignment = .center
        button.addAction(UIAction { [weak self] _ in
            self?.answer(answer)
        }, for: .touchUpInside)
        button.accessibilityIdentifier = identifier
        self.cardView.addSubview(button)
        self.buttons.append(button)
        return button
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        let size = layout.size
        self.dimView.frame = CGRect(origin: .zero, size: size)
        let sideInset: CGFloat = 8.0 + max(layout.safeInsets.left, layout.safeInsets.right)
        let width = min(size.width - sideInset * 2.0, 480.0)
        let inner = width - 32.0
        // Above the keyboard should one be up after all (it was put away when the sheet appeared).
        let bottomInset = max(layout.intrinsicInsets.bottom, layout.safeInsets.bottom, layout.inputHeight ?? 0.0) + 8.0
        let topLimit = max(layout.statusBarHeight ?? 0.0, layout.safeInsets.top) + 12.0
        let maxHeight = size.height - topLimit - bottomInset

        let buttonHeights = self.buttons.map { button -> CGFloat in
            let fit = button.titleLabel?.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height ?? 20.0
            return max(57.0, ceil(fit) + 24.0)
        }
        let topInset: CGFloat = 20.0
        let gapBeforeButtons: CGFloat = 16.0
        let contentHeight = self.layoutContent(width: inner, available: max(120.0, maxHeight - topInset - gapBeforeButtons - buttonHeights.reduce(0.0, +)))

        var y = topInset + contentHeight + gapBeforeButtons
        let separatorHeight = 1.0 / UIScreenScale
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

    /// The person's answer, from a button or the debug remote; dismisses the sheet.
    func answer(_ answer: Answer) {
        guard !self.answered else {
            return
        }
        self.answered = true
        self.stopWatchingKeyboard()
        self.onAnswer?(answer)
        let offset = self.cardView.frame.height + 40.0
        UIView.animate(withDuration: 0.25, delay: 0.0, options: [.curveEaseIn], animations: {
            self.cardView.frame = self.cardView.frame.offsetBy(dx: 0.0, dy: offset)
            self.dimView.alpha = 0.0
        }, completion: { [weak self] _ in
            self?.presentingViewController?.dismiss(animated: false, completion: nil)
        })
    }

    override func dismiss(completion: (() -> Void)? = nil) {
        if !self.answered {
            self.answered = true
            self.onAnswer?(self.dismissAnswer)
        }
        self.stopWatchingKeyboard()
        self.presentingViewController?.dismiss(animated: false, completion: completion)
    }
}
