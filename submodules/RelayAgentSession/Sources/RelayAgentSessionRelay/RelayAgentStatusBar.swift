import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import AccountContext
import RelayAgentSession
import RelayBrowserKit

// MATTERMOST (QA 2026-12-14, chat bug 8): the agent's island floated under the status bar and covered the centre of
// every navigation title (a chat's name, a settings screen's title). Telegram shows an activity that runs away from its
// screen (a call) as a strip in the status bar that moves the navigation bars down (`setForceInCallStatusBar`,
// `CallStatusBarNodeImpl`): the agent's state uses the same strip, so nothing is covered. While a call holds that bar
// the island floats as before.

/// The strip: Telegram's call bar layout (24 pt of content at the bottom of the bar, 13 pt semibold white, centred),
/// tinted as the island (violet while the agent works, orange when it needs the person).
final class RelayAgentStatusBarNode: CallStatusBarNode {
    private let backgroundNode = ASDisplayNode()
    private let titleNode = ImmediateTextNode()
    private var currentSize: CGSize?

    override init() {
        super.init()
        self.backgroundNode.isLayerBacked = true
        self.addSubnode(self.backgroundNode)
        self.titleNode.displaysAsynchronously = false
        self.titleNode.maximumNumberOfLines = 1
        self.titleNode.truncationType = .end
        self.addSubnode(self.titleNode)
    }

    override func didLoad() {
        super.didLoad()
        self.view.accessibilityIdentifier = "relay-agent-status-bar"
        self.view.isAccessibilityElement = true
        self.view.accessibilityTraits = .button
    }

    func update(text: String, needsYou: Bool) {
        let color = needsYou ? RelayIslandView.needColor : RelayIslandView.agentColor
        self.backgroundNode.backgroundColor = color
        self.titleNode.attributedText = NSAttributedString(string: text, font: Font.semibold(13.0), textColor: .white)
        if self.isNodeLoaded {
            self.view.accessibilityLabel = text
        }
        if let size = self.currentSize {
            self.update(size: size)
        }
    }

    override func update(size: CGSize) {
        self.currentSize = size
        self.backgroundNode.frame = CGRect(origin: CGPoint(), size: size)
        let contentHeight: CGFloat = 24.0
        let titleSize = self.titleNode.updateLayout(CGSize(width: max(1.0, size.width - 40.0), height: contentHeight))
        self.titleNode.frame = CGRect(origin: CGPoint(x: floor((size.width - titleSize.width) / 2.0), y: size.height - contentHeight + floor((contentHeight - titleSize.height) / 2.0)), size: titleSize)
    }
}

@MainActor
enum RelayAgentStatusBar {
    /// The text of the strip: «✋ Нужны вы · Запись МИД», «👆 Агент · Запись МИД», «▶2 фоновые вкладки».
    static func text(_ model: RelayIslandModel, strings: AgentStrings) -> String {
        if let front = model.front {
            if model.needsYou {
                return "✋ " + model.title(strings)
            }
            let name = !front.title.isEmpty ? front.title : (!front.site.isEmpty ? front.site : "")
            var text = model.icon + " " + front.bot + (name.isEmpty ? "" : " · " + name)
            if model.tasks.count > 1 {
                text += " · +\(model.tasks.count - 1)"
            }
            if !model.backgroundBadge.isEmpty {
                text += "  " + model.backgroundBadge
            }
            return text
        }
        if model.pendingQuestion {
            return "❓ " + strings.needsYou
        }
        return (model.backgroundIcon.isEmpty ? "▶" : model.backgroundIcon) + " " + model.backgroundBadge
    }

    private static var node: RelayAgentStatusBarNode?
    private static var shown = false
    private static var callOngoing = false
    private static var callDisposable: Disposable?

    private static var tapped: (() -> Void)?
    private static weak var hookedWindow: Window1?

    /// Installs the hook (once per process; the main navigation controller comes from the session's coordinator).
    /// A tap on the bar reaches the window's `inCallNavigate` (StatusBar → NavigationController → Window1), which opens
    /// a call: while the agent's bar is up (no call), it opens the agent's task instead.
    static func install(context: AccountContext, mainWindow: Window1?, rootController: @escaping (AgentBrowserSession) -> NavigationController?) {
        if let mainWindow, self.hookedWindow !== mainWindow {
            self.hookedWindow = mainWindow
            let previous = mainWindow.inCallNavigate
            mainWindow.inCallNavigate = {
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard RelayAgentStatusBar.shown, !RelayAgentStatusBar.callOngoing, let tapped = RelayAgentStatusBar.tapped else {
                        return false
                    }
                    tapped()
                    return true
                }
                if !handled {
                    previous?()
                }
            }
        }
        if self.callDisposable == nil {
            self.callDisposable = (context.sharedContext.hasOngoingCall.get()
            |> deliverOnMainQueue).start(next: { value in
                MainActor.assumeIsolated {
                    RelayAgentStatusBar.callOngoing = value
                }
            })
        }
        AgentBrowserSession.islandStatusBar = { session, model, strings in
            return MainActor.assumeIsolated {
                guard let navigationController = rootController(session) else {
                    return false
                }
                if model.mode == .hidden || self.callOngoing {
                    if self.shown {
                        self.shown = false
                        // A call's own bar replaces it (SharedAccountContext sets it); otherwise the bar goes.
                        if !self.callOngoing {
                            navigationController.setForceInCallStatusBar(nil)
                        }
                    }
                    return false
                }
                let node = self.node ?? RelayAgentStatusBarNode()
                self.node = node
                self.tapped = { [weak session] in
                    session?.islandStatusBarTapped()
                }
                node.update(text: self.text(model, strings: strings), needsYou: model.needsYou)
                // Set once; again only when something else took the bar meanwhile (a call's bar, which clears it as
                // the call ends): re-setting schedules a layout pass.
                if !self.shown || node.supernode == nil {
                    self.shown = true
                    navigationController.setForceInCallStatusBar(node)
                }
                return true
            }
        }
    }
}
