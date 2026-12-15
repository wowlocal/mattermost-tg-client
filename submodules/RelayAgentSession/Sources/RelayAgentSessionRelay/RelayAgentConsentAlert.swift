import Foundation
import UIKit
import SwiftSignalKit
import Display
import ComponentFlow
import AccountContext
import AlertComponent
import RelayAgentSession

// The bot's permission question as Telegram's own alert (docs/relay-consent-alert.md, BROW-050; the owner: "make
// telegram alert"): the `AlertScreen` that `textAlertController(context:)` builds, with the same title and text
// components, centred over Telegram's dim with its spring, as WebApp's «Allow Sending Messages?». The wrapper takes a
// fixed text; the question's text follows its waiters (another command of the same bot naming another site), so the
// content comes from a signal.
extension RelayAgentBrowserCoordinator {
    public func presentConsentAlert(_ alert: AgentConsentAlert) -> Bool {
        guard let context = self.context, let window = self.context?.sharedContext.mainWindow else {
            return false
        }
        let title = alert.title
        let text = ValuePromise<String>(alert.text, ignoreRepeated: true)
        let content: Signal<[AnyComponentWithIdentity<AlertComponentEnvironment>], NoError> = text.get()
        |> map { text -> [AnyComponentWithIdentity<AlertComponentEnvironment>] in
            return [
                AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: title))),
                AnyComponentWithIdentity(id: "text", component: AnyComponent(AlertTextComponent(content: .plain(text))))
            ]
        }
        // Stacked, as Telegram's three-button alerts: Allow (the default, bold), Always Allow, Cancel.
        let actions: [AlertScreen.Action] = [
            AlertScreen.Action(title: alert.allowTitle, type: .default, action: { [weak alert] in
                alert?.answer(.allow)
            }),
            AlertScreen.Action(title: alert.alwaysAllowTitle, action: { [weak alert] in
                alert?.answer(.always)
            }),
            AlertScreen.Action(title: alert.cancelTitle, action: { [weak alert] in
                alert?.answer(.deny)
            })
        ]
        let controller = AlertScreen(
            configuration: AlertScreen.Configuration(actionAlignment: .vertical, dismissOnOutsideTap: true, allowInputInset: false),
            contentSignal: content,
            actionsSignal: .single(actions),
            updatedPresentationData: (initial: context.sharedContext.currentPresentationData.with { $0 }, signal: context.sharedContext.presentationData)
        )
        alert.onTextChanged = { value in
            text.set(value)
        }
        alert.onClose = { [weak controller] in
            controller?.dismiss()
        }
        controller.dismissed = { [weak alert] _ in
            // Gone without a button (a tap outside, Esc): «Отмена», as Telegram's own write-access alert. After a button
            // or the session's close the alert has answered already and this does nothing.
            alert?.answer(.deny)
        }
        window.present(controller, on: .root)
        return true
    }
}
