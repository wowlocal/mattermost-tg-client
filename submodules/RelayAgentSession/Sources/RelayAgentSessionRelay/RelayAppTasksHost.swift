import Foundation
import UIKit
import SwiftSignalKit
import Display
import TelegramCore
import AccountContext
import PresentationDataUtils
import MattermostSync
import MattermostUI
import RelayAppsCore
import RelayAgentSession

// App tasks (docs/relay-widget-tasks.md): Relay's side of `relay.agent.task`: open a task (its page while it waits
// on the person, else its topic in the bot's chat) and ask the person, once per app, about automatic purchases.
extension RelayAgentBrowserCoordinator: RelayAppTaskHost {
    func installAppTasks() {
        self.apps.agent.taskHost = self
    }

    public func relayAppTaskOpen(appId: String, task: [String: Any]) -> Bool {
        // Waiting on the person (a hand-over or Take over): the page itself, with its request card.
        if task["state"] as? String == "needs_you", let page = task["page_task"] as? String, let bot = task["bot_user_id"] as? String, !page.isEmpty {
            if self.session.watchAgentPage(task: "\(bot)/\(page)") {
                return true
            }
        }
        guard let context = self.context, let navigationController = self.rootController,
              let channelId = task["channel_id"] as? String,
              let topic = MattermostSync.taskTopic(accountId: self.accountId, channelId: channelId, rootPostId: task["root_id"] as? String ?? "") else {
            return false
        }
        if let root = topic.rootMessageId, !topic.isForum {
            mattermostOpenThread(context: context, navigationController: navigationController, peerId: topic.peerId, threadId: Int64(root.id), messageId: nil)
            return true
        }
        // A bot forum (the topic is a tab of the chat), or a root not stored here yet: the chat, at the root.
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: topic.peerId))
        |> deliverOnMainQueue).startStandalone(next: { peer in
            guard let peer else {
                return
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer), subject: topic.rootMessageId.map { .message(id: .id($0), highlight: nil, timecode: nil, setupReply: false) }, keepStack: .always))
        })
        return true
    }

    public func relayAppTaskAskAutoConfirm(appId: String, appName: String) async -> Bool? {
        guard let context = self.context, let navigationController = self.rootController,
              let presenter = navigationController.topViewController as? ViewController ?? navigationController.viewControllers.last as? ViewController else {
            return nil
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            var answered = false
            var finish: (Bool?) -> Void = { _ in }
            let alert = textAlertController(context: context, title: "Let \(appName) buy without asking?", text: "\(appName)'s tasks will pay at the last step without stopping for you. You can turn this off in the app's menu (Automatic Purchases).", actions: [
                TextAlertAction(type: .genericAction, title: "Ask Before Paying", action: { finish(false) }),
                TextAlertAction(type: .defaultAction, title: "Allow Automatic Purchases", action: { finish(true) })
            ], actionLayout: .vertical, dismissOnOutsideTap: false)
            finish = { value in
                guard !answered else {
                    return
                }
                answered = true
                continuation.resume(returning: value)
            }
            // Gone another way (an account switch, the window's controllers replaced): nobody answered.
            // (On the next turn of the main queue: a button's own action, which may run right after the dismissal
            // starts, answers first.)
            (alert as? AlertController)?.dismissed = { _ in
                DispatchQueue.main.async {
                    finish(nil)
                }
            }
            presenter.present(alert, in: .window(.root))
            // Nobody answers within two minutes: the question goes and the task does not start.
            DispatchQueue.main.asyncAfter(deadline: .now() + 120.0) { [weak alert] in
                if !answered {
                    finish(nil)
                    alert?.dismiss()
                }
            }
        }
    }
}
