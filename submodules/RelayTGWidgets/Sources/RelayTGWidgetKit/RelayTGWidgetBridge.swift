import Foundation
import UIKit
import MessageWidget
import WidgetCoreValues

/// Where a widget's request goes (sdk-v1 §2.14): the bot that posted it (`post`), or the bot of the app a tile belongs to
/// (`app`). Relay sends both through the `org.relaychat.browser` plugin (docs/relay-telegram-widgets.md, §3.5, §4.1).
public enum RelayTGWidgetTarget: Hashable {
    case post(postId: String)
    case app(appId: String, widget: String)
}

/// What a surface gives the shared bridge: the request transport and its own UI for links and copies.
public protocol RelayTGWidgetHosting: AnyObject {
    /// One request to the widget's bot; `completion` exactly once, on any thread. The returned closure cancels it
    /// (the widget went away): it is then never completed.
    func relayTGWidgetRequest(target: RelayTGWidgetTarget, data: Data, completion: @escaping (MessageWidgetRequestOutcome) -> Void) -> () -> Void
    /// A link the runtime checked after a tap. `openTelegramLink` comes here too (Relay has no `t.me` handling of its
    /// own): the host shows the whole URL and Open / Cancel, and opens on Open. `displayUpdated(dialog)` when it is
    /// shown, `displayUpdated(nil)` when it goes (`MessageWidgetLinkDialog`: one at a time).
    func relayTGWidgetConfirmOpen(url: String, displayUpdated: @escaping (AnyObject?) -> Void)
    /// A text the widget copied after a tap: the host shows it in a toast (sdk-v1 §2.15).
    func relayTGWidgetDidCopy(text: String)
}

/// The SDK's bridge calls for one widget (upstream's `ChatMessageWidgetBubbleContentNode.onBridge` is the reference).
/// Requests in flight are cancelled with `cancelAll` when the widget goes. Main thread.
public final class RelayTGWidgetBridge {
    public let target: RelayTGWidgetTarget
    public weak var host: RelayTGWidgetHosting?
    private var inFlight: [Int64: () -> Void] = [:]
    private let impact = (light: UIImpactFeedbackGenerator(style: .light), medium: UIImpactFeedbackGenerator(style: .medium), heavy: UIImpactFeedbackGenerator(style: .heavy), rigid: UIImpactFeedbackGenerator(style: .rigid), soft: UIImpactFeedbackGenerator(style: .soft))
    private let notification = UINotificationFeedbackGenerator()
    private let selection = UISelectionFeedbackGenerator()
    /// Every call, for the DEBUG remote and tests: `request:<data>`, `openLink:<url>`, …
    public private(set) var log: [String] = []

    public init(target: RelayTGWidgetTarget, host: RelayTGWidgetHosting?) {
        self.target = target
        self.host = host
    }

    deinit {
        for cancel in self.inFlight.values {
            cancel()
        }
    }

    public func cancelAll() {
        let pending = self.inFlight
        self.inFlight.removeAll()
        for cancel in pending.values {
            cancel()
        }
    }

    private func note(_ entry: String) {
        self.log.append(entry)
        if self.log.count > 50 {
            self.log.removeFirst(self.log.count - 50)
        }
    }

    public func handle(_ call: MessageWidgetBridgeCall, instance: MessageWidgetInstance) {
        switch call {
        case let .request(id, data, _):
            self.note("request:" + (String(data: data, encoding: .utf8) ?? "<bytes>"))
            guard let host = self.host else {
                instance.completeRequest(id: id, outcome: .failed)
                return
            }
            var finished = false
            let cancel = host.relayTGWidgetRequest(target: self.target, data: data, completion: { [weak self, weak instance] outcome in
                let deliver = {
                    guard !finished else {
                        return
                    }
                    finished = true
                    self?.inFlight[id] = nil
                    self?.note("answer:\(outcome)")
                    instance?.completeRequest(id: id, outcome: outcome)
                }
                if Thread.isMainThread {
                    deliver()
                } else {
                    DispatchQueue.main.async(execute: deliver)
                }
            })
            if !finished {
                self.inFlight[id] = cancel
            }
        case let .wallet(id, _):
            // No wallet in Relay: the context says so (`wallet` false), so the runtime should never admit one.
            instance.completeRequest(id: id, outcome: .failed)
        case let .copyText(text):
            self.note("copy:" + text)
            UIPasteboard.general.string = text
            self.host?.relayTGWidgetDidCopy(text: text)
        case let .openLink(url), let .openTelegramLink(url):
            self.note("open:" + url)
            guard let host = self.host else {
                return
            }
            MessageWidgetLinkDialog.shared.request { displayUpdated in
                host.relayTGWidgetConfirmOpen(url: url, displayUpdated: displayUpdated)
            }
        case let .haptic(kind, value):
            switch (kind, value) {
            case ("impact", "light"):
                self.impact.light.impactOccurred()
            case ("impact", "medium"):
                self.impact.medium.impactOccurred()
            case ("impact", "heavy"):
                self.impact.heavy.impactOccurred()
            case ("impact", "rigid"):
                self.impact.rigid.impactOccurred()
            case ("impact", "soft"):
                self.impact.soft.impactOccurred()
            case ("notification", "success"):
                self.notification.notificationOccurred(.success)
            case ("notification", "error"):
                self.notification.notificationOccurred(.error)
            case ("notification", "warning"):
                self.notification.notificationOccurred(.warning)
            case ("selection", _):
                self.selection.selectionChanged()
            default:
                break
            }
        case .watchPublicData:
            // No shared widgets in v1: the post's own edits bring its state.
            break
        }
    }
}
