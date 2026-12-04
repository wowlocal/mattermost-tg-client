import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import UndoUI
import ContextUI
import AttachmentUI
import ChatControllerInteraction
import MattermostSync
import MattermostUI

// MATTERMOST: following a bot's answer into its thread (docs/relay-thread-follow.md). A bot that answers in threads
// (Hermes thread mode) gets the person's post's thread opened right after Send; MattermostSync decides when
// (`AgentThreadFollow.swift`) and this screen checks the person is still where they sent from.

extension ChatControllerImpl {
    /// Starts listening to agent turn events once the screen has appeared: a bot's DM (opens threads) or a thread
    /// in one (answers in the chat, VoiceOver).
    func relayStartThreadFollow() {
        guard MattermostBackend.isEnabled, self.relayThreadFollowDisposable == nil else {
            return
        }
        let peerId: EnginePeer.Id
        let threadId: Int64?
        switch self.chatLocation {
        case let .peer(id):
            peerId = id
            threadId = nil
        case let .replyThread(thread):
            peerId = thread.peerId
            threadId = thread.threadId
        case .customChatContents:
            return
        }
        guard peerId.namespace == Namespaces.Peer.CloudUser else {
            return
        }
        if case .scheduledMessages = self.presentationInterfaceState.subject {
            return
        }
        self.relayThreadFollowDisposable = (MattermostSync.agentEvents(accountId: self.context.account.id)
        |> deliverOnMainQueue).startStrict(next: { [weak self] event in
            self?.relayHandleAgentEvent(event, peerId: peerId, threadId: threadId)
        })
    }

    private var relayBotName: String {
        if let peer = self.presentationInterfaceState.renderedPeer?.peer {
            return EnginePeer(peer).compactDisplayTitle
        }
        return ""
    }

    /// The screen is the one the person looks at, and nothing is on top of it or moving: no context menu, attach
    /// sheet, alert or action sheet presented (in the chat or the window), no push or pop (or swipe back) under way.
    private var relayIsFrontmost: Bool {
        guard self.isNodeLoaded, self.view.window != nil, let navigationController = self.effectiveNavigationController, navigationController.topViewController === self else {
            return false
        }
        guard UIApplication.shared.applicationState == .active, !navigationController.isStackTransitionInProgress else {
            return false
        }
        func blocks(_ controller: ContainableController) -> Bool {
            if controller is ContextControllerProtocol || controller is AlertController || controller is ActionSheetController || controller is AttachmentController {
                return true
            }
            return (controller as? ViewController)?.blocksBackgroundWhenInOverlay == true
        }
        if self.presentationContext.controllers.contains(where: { blocks($0.0) }) {
            return false
        }
        var covered = false
        self.context.sharedContext.mainWindow?.forEachViewController({ controller in
            if blocks(controller) {
                covered = true
                return false
            }
            return true
        }, excludeNavigationSubControllers: true)
        return !covered
    }

    private func relayHandleAgentEvent(_ event: MattermostAgentEvent, peerId: EnginePeer.Id, threadId: Int64?) {
        switch event {
        case let .openThread(eventPeerId, eventThreadId, afterSend):
            guard eventPeerId == peerId, threadId == nil, self.relayIsFrontmost, let navigationController = self.effectiveNavigationController else {
                return
            }
            // Never while the person does something here: a follow-up being typed, a recording, a selection, a search.
            let state = self.presentationInterfaceState
            guard state.interfaceState.effectiveInputState.inputText.length == 0, state.inputTextPanelState.mediaRecordingState == nil, state.interfaceState.selectionState == nil, state.search == nil else {
                return
            }
            let keyboardUp = self.chatDisplayNode.isInputViewFocused
            Logger.shared.log("RelayThreadFollow", "open thread \(eventThreadId) of \(peerId) (\(afterSend ? "after send" : "first reply"), keyboard \(keyboardUp))")
            mattermostOpenThread(context: self.context, navigationController: navigationController, peerId: peerId, threadId: eventThreadId, messageId: nil, activateInput: keyboardUp)
            if UIAccessibility.isVoiceOverRunning {
                let name = self.relayBotName
                let text = self.presentationData.strings.Relay_Agent_ThreadOpened(name).string
                Queue.mainQueue().after(0.6, {
                    UIAccessibility.post(notification: .announcement, argument: text)
                })
            }
        case let .answered(eventPeerId, eventThreadId):
            guard eventPeerId == peerId, threadId == eventThreadId, self.relayIsFrontmost, UIAccessibility.isVoiceOverRunning else {
                return
            }
            UIAccessibility.post(notification: .announcement, argument: self.presentationData.strings.Relay_Agent_Replied(self.relayBotName).string)
        case let .answeredInChat(eventPeerId, eventThreadId, answerMessageId):
            guard eventPeerId == peerId, threadId == eventThreadId, self.relayIsFrontmost else {
                return
            }
            let presentationData = self.presentationData
            let text = presentationData.strings.Relay_Agent_RepliedInChat(self.relayBotName).string
            let context = self.context
            self.present(UndoOverlayController(presentationData: presentationData, content: .info(title: nil, text: text, timeout: 6.0, customUndoText: presentationData.strings.Relay_Agent_RepliedInChatShow), elevatedLayout: false, action: { [weak self] action in
                guard case .undo = action, let self, let navigationController = self.effectiveNavigationController else {
                    return false
                }
                // Back to the DM (the screen under this thread when it was opened from there), at the answer.
                if let index = navigationController.viewControllers.firstIndex(where: { $0 === self }), index > 0, let chat = navigationController.viewControllers[index - 1] as? ChatControllerImpl, chat.chatLocation.peerId == peerId, case .peer = chat.chatLocation {
                    let _ = navigationController.popToViewController(chat, animated: true)
                    if let answerMessageId {
                        chat.navigateToMessage(from: nil, to: .id(answerMessageId, NavigateToMessageParams(timestamp: nil, quote: nil)), forceInCurrentChat: true)
                    }
                } else {
                    let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
                    |> deliverOnMainQueue).startStandalone(next: { peer in
                        guard let peer else {
                            return
                        }
                        context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer), subject: answerMessageId.map { .message(id: .id($0), highlight: ChatControllerSubject.MessageHighlight(quote: nil), timecode: nil, setupReply: false) }, keepStack: .always))
                    })
                }
                return true
            }), in: .current)
        }
    }
}
