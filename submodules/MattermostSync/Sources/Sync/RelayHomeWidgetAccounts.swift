import Foundation
import TelegramCore

/// The accounts the Home Screen widgets' catalog lists (docs/relay-home-widgets.md, review decision 10): every account
/// whose sync runs, with its server and Mattermost user (the catalog's stable account id). `accountsChanged` is called
/// on the main queue after an account starts, stops or its session expires; the Relay adapter sets it.
public struct MattermostRunningAccount: Equatable {
    public var recordId: Int64
    public var serverURL: String
    public var userId: String
    /// «Site · host» or the host, as the account list shows the server.
    public var label: String
}

public extension MattermostSync {
    static var accountsChanged: (() -> Void)?

    static func runningAccounts() -> [MattermostRunningAccount] {
        let syncs = self.accounts.with { Array($0.values) }
        return syncs.map { sync in
            MattermostRunningAccount(recordId: sync.account.id.int64, serverURL: sync.server.url, userId: sync.server.userId, label: MattermostSync.serverLabel(url: sync.server.url, siteName: sync.server.siteName))
        }.sorted(by: { $0.recordId < $1.recordId })
    }

    internal static func noteAccountsChanged() {
        DispatchQueue.main.async {
            self.accountsChanged?()
        }
    }
}
