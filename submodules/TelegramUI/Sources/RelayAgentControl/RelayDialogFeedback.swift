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

// Only explicit confirmation submits the selected kind and optional comment. Screenshot
// notifications have no image payload and never trigger a request by themselves.
private final class RelayFeedbackContent: AlertContentNode {
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let title = UILabel()
    private let warning = UILabel()
    private let kind: UISegmentedControl
    private let comment = UITextField()
    private let input = UIStackView()
    private let microphone = UIButton(type: .system)
    private let voiceStatus = UILabel()
    private let removeVoice = UIButton(type: .system)
    private let voice: RelayFeedbackVoice
    private let problem = UILabel()
    private let actions = UIStackView()
    private let cancel = UIButton(type: .system)
    private let send = UIButton(type: .system)
    private let ru: Bool
    private var sending = false
    var onSubmit: ((AgentDialogFeedback.Kind, String, Data?) -> Void)?
    var onCancel: (() -> Void)?

    override var dismissOnOutsideTap: Bool { !self.sending }

    init(context: AccountContext, theme: AlertControllerTheme, russian: Bool, topic: Bool, screenshot: Bool) {
        self.voice = RelayFeedbackVoice(context: context)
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
            ? "Команда Relay проанализирует логи \(scope). Проверьте, что в переписке и комментарии нет чувствительных данных."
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
        self.comment.placeholder = ru ? "Комментарий по желанию" : "Comment (optional)"
        self.comment.font = UIFont.preferredFont(forTextStyle: .subheadline)
        self.comment.adjustsFontSizeToFitWidth = true
        self.comment.minimumFontSize = 12
        self.comment.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.input.axis = .horizontal
        self.input.alignment = .center
        self.input.spacing = 4
        self.voiceStatus.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        self.voiceStatus.adjustsFontSizeToFitWidth = true
        self.voiceStatus.minimumScaleFactor = 0.8
        self.voiceStatus.isHidden = true
        self.microphone.accessibilityIdentifier = "relay-feedback-voice"
        self.removeVoice.accessibilityIdentifier = "relay-feedback-remove-voice"
        self.removeVoice.setImage(UIImage(systemName: "trash"), for: .normal)
        self.removeVoice.accessibilityLabel = ru ? "Удалить запись" : "Delete recording"
        for button in [self.microphone, self.removeVoice] {
            let width = button.widthAnchor.constraint(equalToConstant: 44)
            width.priority = .defaultHigh
            width.isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        for item in [self.comment, self.voiceStatus, self.microphone, self.removeVoice] as [UIView] { self.input.addArrangedSubview(item) }
        self.microphone.addAction(UIAction { [weak self] _ in
            guard let self, !self.sending else { return }
            if self.voice.recording {
                self.voice.stop()
            } else if self.voice.data != nil {
                self.voice.play()
            } else if (self.comment.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.comment.resignFirstResponder()
                self.voice.record()
            }
        }, for: .touchUpInside)
        self.removeVoice.addAction(UIAction { [weak self] _ in self?.voice.discard() }, for: .touchUpInside)
        self.voice.changed = { [weak self] error in
            guard let self else { return }
            self.updateVoice()
            if let error {
                let text: String
                switch error {
                case "permission": text = self.ru ? "Разрешите Relay доступ к микрофону в настройках устройства." : "Allow Relay to use the microphone in device settings."
                case "call": text = self.ru ? "Дождитесь окончания звонка." : "Finish your call first."
                case "play": text = self.ru ? "Не удалось воспроизвести запись." : "Couldn’t play the recording."
                default: text = self.ru ? "Не удалось записать. Попробуйте ещё раз." : "Couldn’t record. Please try again."
                }
                self.setSending(false, error: text)
            } else if !self.problem.isHidden {
                self.problem.isHidden = true
                self.requestLayout?(.immediate)
            }
        }
        self.comment.borderStyle = .roundedRect
        self.comment.returnKeyType = .done
        self.comment.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        self.problem.numberOfLines = 0
        self.problem.textAlignment = .center
        self.problem.font = UIFont.preferredFont(forTextStyle: .footnote)
        self.problem.isHidden = true
        for item in [self.title, self.warning, self.kind, self.input, self.problem] as [UIView] {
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
        self.updateVoice()
        self.cancel.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        self.send.addAction(UIAction { [weak self] _ in
            guard let self, !self.sending else { return }
            guard !self.voice.busy else { return }
            self.voice.stop()
            self.onSubmit?(self.kind.selectedSegmentIndex == 1 ? .positive : .problem, self.voice.data == nil ? (self.comment.text ?? "") : "", self.voice.data)
        }, for: .touchUpInside)
        self.comment.addAction(UIAction { [weak self] _ in
            self?.comment.resignFirstResponder()
        }, for: .editingDidEndOnExit)
        self.comment.addAction(UIAction { [weak self] _ in
            self?.problem.isHidden = true
            self?.updateVoice()
            self?.requestLayout?(.immediate)
        }, for: .editingChanged)
    }

    func closeVoice() { self.voice.close() }

    private func updateVoice() {
        let ready = self.voice.data != nil
        let active = ready || self.voice.busy
        let text = self.comment.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resized = self.comment.isHidden != active
        self.comment.isHidden = active
        self.voiceStatus.isHidden = !active
        self.removeVoice.isHidden = !ready
        self.microphone.isEnabled = !self.sending && !self.voice.preparing && (active || text.isEmpty)
        self.removeVoice.isEnabled = !self.sending && !self.voice.preparing
        self.send.isEnabled = !self.sending && !self.voice.busy
        self.microphone.accessibilityHint = nil
        let symbol = self.voice.recording || self.voice.playing ? "stop.fill" : (ready ? "play.fill" : "mic.fill")
        self.microphone.setImage(UIImage(systemName: symbol), for: .normal)
        if self.voice.recording {
            self.microphone.accessibilityLabel = self.ru ? "Остановить запись" : "Stop recording"
            self.voiceStatus.text = (self.ru ? "Запись " : "Recording ") + self.voice.timerText + " / 1:00"
        } else if self.voice.preparing {
            self.voiceStatus.text = self.ru ? "Подготовка…" : "Preparing…"
        } else if ready {
            self.microphone.accessibilityLabel = self.voice.playing ? (self.ru ? "Остановить" : "Stop") : (self.ru ? "Прослушать" : "Play recording")
            self.voiceStatus.text = (self.ru ? "Голосовое  " : "Voice  ") + self.voice.timerText
        } else {
            self.microphone.accessibilityLabel = self.ru ? "Записать голосовой комментарий" : "Record voice comment"
            self.microphone.accessibilityHint = self.ru ? "До одной минуты" : "Up to one minute"
        }
        if resized { self.requestLayout?(.immediate) }
    }

    override func updateTheme(_ theme: AlertControllerTheme) {
        self.title.textColor = theme.primaryColor
        self.warning.textColor = theme.primaryColor
        self.problem.textColor = theme.destructiveColor
        self.comment.textColor = theme.primaryColor
        self.voiceStatus.textColor = theme.primaryColor
        self.microphone.tintColor = theme.accentColor
        self.removeVoice.tintColor = theme.destructiveColor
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
        self.updateVoice()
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
        let content = RelayFeedbackContent(context: self.context, theme: theme, russian: ru, topic: threadId != nil, screenshot: screenshot)
        let alert = AlertController(theme: theme, contentNode: content)
        alert.willDismiss = { [weak content] in content?.closeVoice() }
        self.relayFeedbackAlert = alert
        var last: AgentDialogFeedback?
        content.onCancel = { [weak alert] in alert?.dismissAnimated() }
        content.onSubmit = { [weak self, weak alert, weak content] kind, text, voice in
            guard let self, let alert, let content else { return }
            guard self.context.account.id == accountId, self.chatLocation.peerId == bot.peerId, self.chatLocation.threadId == threadId else {
                alert.dismissAnimated()
                return
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let same = last?.kind == kind && (last?.comment ?? "") == trimmed && last?.voice == voice
            let id = same ? last.flatMap { UUID(uuidString: $0.id) } ?? UUID() : UUID()
            guard let feedback = AgentDialogFeedback(id: id, channelId: bot.channelId, threadId: threadId, kind: kind, comment: trimmed, voice: voice, postId: { localId in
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
                let result = await MattermostSync.agentBrowserRequest(accountId: accountId, method: "POST", path: "v2/dialog-feedback", body: body, timeout: voice == nil ? 12.0 : 35.0)
                guard let self, let alert, let content else { return }
                if let result, AgentDialogFeedback.acknowledged(status: result.status, body: result.body) {
                    alert.dismissAnimated()
                    self.present(UndoOverlayController(presentationData: self.presentationData, content: .succeed(text: ru ? "Спасибо за отзыв!" : "Thanks for your feedback!", timeout: nil, customUndoText: nil), elevatedLayout: false, position: .top, animateInAsReplacement: false, action: { _ in false }), in: .current)
                } else {
                    let message: String
                    switch result?.status {
                    case 400, 413:
                        message = ru ? "Сервер не принял комментарий. Попробуйте записать заново или отправить текст." : "Comment rejected. Record again or send text."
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
