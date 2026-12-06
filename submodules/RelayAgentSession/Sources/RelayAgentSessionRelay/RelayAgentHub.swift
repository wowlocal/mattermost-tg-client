import Foundation
import UIKit
import Display
import AccountContext
import RelayApps
import RelayAppsCore

/// The Hub for the coordinator's account (docs/relay-nav-activity-hub.md, §5): its Relay host (the bridge, the panel,
/// what a tile leads to) follows the account on screen.
extension RelayAgentBrowserCoordinator {
    func installHub() {
        guard let context = self.context, let root = self.rootController else {
            return
        }
        RelayHubRelayHost.install(context: context, rootController: root)
    }

    var hubHost: RelayHubRelayHost? {
        return RelayHubRelayHost.host(accountId: self.accountId)
    }
}
