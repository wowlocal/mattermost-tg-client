import UIKit
import AccountContext
import AppBundle
import AsyncDisplayKit
import ContextUI
import Display
import MattermostSync
import MattermostSyncCore
import TelegramCore
import TelegramPresentationData
import UndoUI

// Only the two controls below determine what reaches the server. Screenshot
// notifications have no image payload and never trigger a request by themselves.
private final class RelayFeedbackContent: AlertContentNode {
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let title = UILabel()
    private let warning = UILabel()
    private let kind: UISegmentedControl
    private let comment = UITextField()
    private let problem = UILabel()
    private let actions = UIStackView()
    private let cancel = UIButton(type: .system)
    private let send = UIButton(type: .system)
    private let ru: Bool
    private var sending = false
    var onSubmit: ((AgentDialogFeedback.Kind, String) -> Void)?
    var onCancel: (() -> Void)?

    override var dismissOnOutsideTap: Bool { !self.sending }

    init(theme: AlertControllerTheme, russian: Bool, topic: Bool, screenshot: Bool) {
        self.ru = russian
        self.kind = UISegmentedControl(items: russian ? ["Есть проблема", "Всё получилось"] : ["Problem", "Worked well"])
        super.init()
        self.view.accessibilityIdentifier = "relay-dialog-feedback"
        self.view.accessibilityViewIsModal = true
        self.view.addSubview(self.scroll)
        self.scroll.addSubview(self.stack)
        self.scroll.keyboardDismissMode = .interactive
        self.stack.axis = .vertical
        self.stack.spacing = 12
        self.title.font = UIFont.preferredFont(forTextStyle: .headline)
        self.title.textAlignment = .center
        self.title.numberOfLines = 0
        self.title.accessibilityTraits.insert(.header)
        self.title.text = ru ? "Оставить отзыв?" : "Send feedback?"
        let scope = topic ? (ru ? "этой темы" : "this topic") : (ru ? "этого диалога" : "this conversation")
        var message = ru
            ? "Команда Relay проанализирует логи \(scope). Убедитесь, что в переписке и комментарии нет чувствительных данных."
            : "The Relay team will review the logs for \(scope). Make sure the conversation and your comment contain no sensitive data."
        if screenshot {
            message += ru ? " Скриншот не отправляется." : " The screenshot won’t be sent."
        }
        self.warning.text = message
        self.warning.font = UIFont.preferredFont(forTextStyle: .footnote)
        self.warning.numberOfLines = 0
        self.warning.textAlignment = .center
        self.kind.selectedSegmentIndex = 0
        self.kind.accessibilityIdentifier = "relay-feedback-kind"
        self.kind.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        self.comment.accessibilityIdentifier = "relay-feedback-comment"
        self.comment.placeholder = ru ? "Комментарий (необязательно)" : "Comment (optional)"
        self.comment.font = UIFont.preferredFont(forTextStyle: .subheadline)
        self.comment.borderStyle = .roundedRect
        self.comment.returnKeyType = .done
        self.comment.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        self.problem.numberOfLines = 0
        self.problem.textAlignment = .center
        self.problem.font = UIFont.preferredFont(forTextStyle: .footnote)
        self.problem.isHidden = true
        for item in [self.title, self.warning, self.kind, self.comment, self.problem] as [UIView] {
            self.stack.addArrangedSubview(item)
        }

        self.actions.axis = .horizontal
        self.actions.distribution = .fillEqually
        self.actions.spacing = 8
        self.view.addSubview(self.actions)
        self.cancel.accessibilityIdentifier = "relay-feedback-cancel"
        self.cancel.setTitle(ru ? "Отмена" : "Cancel", for: .normal)
        self.send.accessibilityIdentifier = "relay-feedback-send"
        self.send.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        self.send.layer.cornerRadius = 11
        self.send.setTitle(ru ? "Отправить" : "Send", for: .normal)
        self.actions.addArrangedSubview(self.cancel)
        self.actions.addArrangedSubview(self.send)
        self.updateTheme(theme)
        self.cancel.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        self.send.addAction(UIAction { [weak self] _ in
            guard let self, !self.sending else { return }
            self.onSubmit?(self.kind.selectedSegmentIndex == 1 ? .positive : .problem, self.comment.text ?? "")
        }, for: .touchUpInside)
        self.comment.addAction(UIAction { [weak self] _ in
            self?.comment.resignFirstResponder()
        }, for: .editingDidEndOnExit)
        self.comment.addAction(UIAction { [weak self] _ in
            self?.problem.isHidden = true
            self?.requestLayout?(.immediate)
        }, for: .editingChanged)
    }

    override func updateTheme(_ theme: AlertControllerTheme) {
        self.title.textColor = theme.primaryColor
        self.warning.textColor = theme.primaryColor
        self.problem.textColor = theme.destructiveColor
        self.comment.textColor = theme.primaryColor
        self.comment.backgroundColor = theme.highlightedItemColor
        self.comment.tintColor = theme.accentColor
        self.kind.selectedSegmentTintColor = theme.accentColor
        self.kind.setTitleTextAttributes([.foregroundColor: theme.primaryColor], for: .normal)
        self.kind.setTitleTextAttributes([.foregroundColor: theme.contrastColor], for: .selected)
        self.cancel.tintColor = theme.accentColor
        self.send.backgroundColor = theme.accentColor
        self.send.setTitleColor(theme.contrastColor, for: .normal)
    }

    func setSending(_ busy: Bool, error: String? = nil) {
        self.sending = busy
        if busy { self.comment.resignFirstResponder() }
        self.kind.isEnabled = !busy
        self.comment.isEnabled = !busy
        self.cancel.isEnabled = !busy
        self.send.isEnabled = !busy
        self.send.setTitle(busy ? (self.ru ? "Отправляем…" : "Sending…") : (self.ru ? "Отправить" : "Send"), for: .normal)
        self.problem.text = error
        self.problem.isHidden = error == nil
        self.requestLayout?(.immediate)
        if let error {
            self.scroll.scrollRectToVisible(self.problem.frame, animated: true)
            UIAccessibility.post(notification: .announcement, argument: error)
        }
    }

    override func updateLayout(size: CGSize, transition: ContainedViewLayoutTransition) -> CGSize {
        let width = min(size.width, 340)
        let inner = max(1, width - 32)
        let height = ceil(self.stack.systemLayoutSizeFitting(CGSize(width: inner, height: 0),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height)
        let visible = max(44, min(height, size.height - 98))
        self.stack.frame = CGRect(x: 0, y: 0, width: inner, height: height)
        self.scroll.frame = CGRect(x: 16, y: 18, width: inner, height: visible)
        self.scroll.contentSize = CGSize(width: inner, height: height)
        self.actions.frame = CGRect(x: 16, y: visible + 32, width: inner, height: 44)
        if self.comment.isFirstResponder {
            self.stack.layoutIfNeeded()
            self.scroll.scrollRectToVisible(self.comment.frame, animated: false)
        }
        return CGSize(width: width, height: visible + 90)
    }
}

extension ChatControllerImpl {
    private var relayFeedbackBot: RelayAgentBotChat? {
        guard MattermostBackend.isEnabled, let peerId = self.chatLocation.peerId,
              self.chatLocation.threadId != EngineMessage.newTopicThreadId else { return nil }
        return MattermostSync.agentBotChats(accountId: self.context.account.id).first { $0.peerId == peerId }
    }

    func relayObserveFeedbackScreenshots() {
        self.relayStopFeedbackScreenshots()
        guard MattermostBackend.isEnabled, self.chatLocation.peerId?.namespace == Namespaces.Peer.CloudUser else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(self.relayOfferFeedbackAfterScreenshot),
                                                name: UIApplication.userDidTakeScreenshotNotification, object: nil)
    }

    func relayStopFeedbackScreenshots() {
        NotificationCenter.default.removeObserver(self, name: UIApplication.userDidTakeScreenshotNotification, object: nil)
    }

    @objc private func relayOfferFeedbackAfterScreenshot() {
        let state = self.presentationInterfaceState
        guard self.didAppear, self.viewIfLoaded?.window?.isKeyWindow == true, self.traceVisibility(),
              self.view.window?.windowScene?.activationState == .foregroundActive,
              self.effectiveNavigationController?.isStackTransitionInProgress != true,
              state.search == nil, state.interfaceState.selectionState == nil, state.inputTextPanelState.mediaRecordingState == nil,
              !self.relayAgentSheetMinimized, self.relayFeedbackAlert == nil, let bot = self.relayFeedbackBot else { return }
        // A global context menu can leave the chat visible underneath it. Wait for
        // another screenshot instead of queuing an alert behind that menu.
        let visible = MainActor.assumeIsolated {
            guard let app = RelayAgentControl.shared.app, RelayScreenDescriptor.topChat(app: app) === self else { return false }
            return RelayScreenDescriptor.attentionHolder(context: self.context, app: app) == nil
        }
        guard visible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - self.relayLastFeedbackScreenshot > 1 else { return }
        self.relayLastFeedbackScreenshot = now
        self.relayShowFeedback(bot: bot, screenshot: true)
    }

    /// The chat and the floating agent sheet share this action.
    func relayDialogFeedbackItem() -> ContextMenuItem? {
        guard let bot = self.relayFeedbackBot else { return nil }
        let threadId = self.chatLocation.threadId
        let ru = self.presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        return .action(ContextMenuActionItem(text: ru ? "Оставить отзыв" : "Send Feedback", icon: { theme in
            generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/MessageBubble"), color: theme.contextMenu.primaryColor)
        }, action: { [weak self] _, dismiss in
            dismiss(.default)
            guard let self, self.chatLocation.peerId == bot.peerId, self.chatLocation.threadId == threadId else { return }
            self.relayShowFeedback(bot: bot, screenshot: false)
        }))
    }

    private func relayShowFeedback(bot: RelayAgentBotChat, screenshot: Bool) {
        guard self.relayFeedbackAlert == nil else { return }
        let accountId = self.context.account.id
        let threadId = self.chatLocation.threadId
        let ru = self.presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru")
        let theme = AlertControllerTheme(presentationData: self.presentationData)
        let content = RelayFeedbackContent(theme: theme, russian: ru, topic: threadId != nil, screenshot: screenshot)
        let alert = AlertController(theme: theme, contentNode: content)
        self.relayFeedbackAlert = alert
        var last: AgentDialogFeedback?
        content.onCancel = { [weak alert] in alert?.dismissAnimated() }
        content.onSubmit = { [weak self, weak alert, weak content] kind, text in
            guard let self, let alert, let content else { return }
            guard self.context.account.id == accountId, self.chatLocation.peerId == bot.peerId, self.chatLocation.threadId == threadId else {
                alert.dismissAnimated()
                return
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let same = last?.kind == kind && (last?.comment ?? "") == trimmed
            let id = same ? last.flatMap { UUID(uuidString: $0.id) } ?? UUID() : UUID()
            guard let feedback = AgentDialogFeedback(id: id, channelId: bot.channelId, threadId: threadId, kind: kind, comment: trimmed, postId: { localId in
                MattermostSync.agentPostId(accountId: accountId, messageId: EngineMessage.Id(peerId: bot.peerId, namespace: Namespaces.Message.Cloud, id: localId))
            }) else {
                content.setSending(false, error: ru ? "Тема ещё не синхронизирована. Попробуйте позже." : "This topic hasn’t synced yet. Try again later.")
                return
            }
            guard feedback.validComment, let body = try? JSONEncoder().encode(feedback) else {
                content.setSending(false, error: ru ? "Сократите комментарий до 1000 символов." : "Shorten your comment to 1,000 characters.")
                return
            }
            last = feedback
            content.setSending(true)
            Task { @MainActor [weak self, weak alert, weak content] in
                let result = await MattermostSync.agentBrowserRequest(accountId: accountId, method: "POST", path: "v2/dialog-feedback", body: body, timeout: 12.0)
                guard let self, let alert, let content else { return }
                if let result, AgentDialogFeedback.acknowledged(status: result.status, body: result.body) {
                    alert.dismissAnimated()
                    self.present(UndoOverlayController(presentationData: self.presentationData, content: .succeed(text: ru ? "Спасибо за отзыв!" : "Thanks for your feedback!", timeout: nil, customUndoText: nil), elevatedLayout: false, position: .top, animateInAsReplacement: false, action: { _ in false }), in: .current)
                } else {
                    let message: String
                    switch result?.status {
                    case 403, 404:
                        message = ru ? "Для этого диалога отправка недоступна." : "Feedback is unavailable for this conversation."
                    case 429:
                        message = ru ? "Попробуйте через минуту." : "Please try again in a minute."
                    default:
                        message = ru ? "Не удалось отправить. Попробуйте ещё раз." : "Couldn’t send feedback. Try again."
                    }
                    content.setSending(false, error: message)
                }
            }
        }
        self.chatDisplayNode.dismissInput()
        self.present(alert, in: .window(.root))
    }
}
