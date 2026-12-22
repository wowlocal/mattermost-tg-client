import Foundation
import UIKit
import Display
import AccountContext
import RelayApps
import RelayAppsCore
import ChatMessageWidgetBubbleContentNode

/// The Hub for the coordinator's account (docs/relay-nav-activity-hub.md, §5): its Relay host (the bridge, the panel,
/// what a tile leads to) follows the account on screen.
extension RelayAgentBrowserCoordinator {
    func installHub() {
        guard let context = self.context, let root = self.rootController else {
            return
        }
        RelayHubRelayHost.install(context: context, rootController: root)
        RelayAppsLinks.fallback = { [weak context, weak root] url, open in
            guard let context else { return }
            RelayLinkOpener.open(context: context, url: url, open: open, navigationController: root)
        }
        // A chat widget's links open as the Hub's and the apps' do (docs/relay-inline-widgets.md, "Links").
        ChatMessageWidgetBubbleContentNode.relayOpenLink = { context, url, navigationController in
            MainActor.assumeIsolated {
                RelayLinkOpener.open(context: context, url: url, navigationController: navigationController)
            }
        }
    }

    var hubHost: RelayHubRelayHost? {
        return RelayHubRelayHost.host(accountId: self.accountId)
    }
}
