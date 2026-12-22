import Foundation
import UIKit
import Display
import TelegramCore
import AccountContext
import MattermostSync
import RelayBrowserKit
import SettingsUI
import ItemListUI
import PeerInfoScreen

// MATTERMOST: the shorter ways to «Модель агента» (docs/relay-agent-models.md, "Where the page is"): the row in the
// agent bot's own profile, and Settings search. Both open the page Settings › Ход работы агентов › Агент has.

/// The profile row's value: the bot's default model, read from its Hermes when the profile shows. A bot whose Hermes does
/// not answer `get` (another bot, an old server, a person it refuses) has no row: the page would not work either.
@MainActor
private final class RelayAgentModelProfileRows {
    static let shared = RelayAgentModelProfileRows()

    private struct Row {
        var label: String?
        var asking = false
        var askedAt = Date.distantPast
        var changed: (() -> Void)?
    }

    /// A profile lays out many times; its row reads the agent again at most this often.
    private static let freshSeconds: TimeInterval = 15.0
    private var rows: [String: Row] = [:]

    func row(context: AccountContext, peerId: EnginePeer.Id, changed: @escaping () -> Void) -> RelayAgentModelProfileRow? {
        guard let bot = MattermostSync.agentBotChats(accountId: context.account.id).first(where: { $0.peerId == peerId }) else {
            return nil
        }
        let key = "\(context.account.id.int64):\(bot.botUserId)"
        var row = self.rows[key] ?? Row()
        row.changed = changed
        self.rows[key] = row
        if !row.asking && Date().timeIntervalSince(row.askedAt) > RelayAgentModelProfileRows.freshSeconds {
            self.read(context: context, bot: bot, key: key)
        }
        guard let label = row.label else {
            return nil
        }
        return RelayAgentModelProfileRow(title: RelayAgentControl.lang(context) == "ru" ? "Модель агента" : "Agent Model", value: label, open: { [weak self] in
            guard let navigationController = context.sharedContext.mainWindow?.viewController as? NavigationController else {
                return
            }
            let page = relayAgentModelController(context: context, bot: bot, chatRoot: nil)
            (page as? ItemListController)?.didDisappear = { [weak self] _ in
                // Back in the profile: the person may have picked another model.
                self?.read(context: context, bot: bot, key: key)
            }
            navigationController.pushViewController(page)
        })
    }

    private func read(context: AccountContext, bot: RelayAgentBotChat, key: String) {
        self.rows[key]?.asking = true
        Task { @MainActor in
            let label = await relayAgentModelLabel(context: context, bot: bot)
            guard var row = self.rows[key] else {
                return
            }
            let isNew = row.label != label
            row.label = label
            row.asking = false
            row.askedAt = Date()
            self.rows[key] = row
            if isNew {
                row.changed?()
            }
        }
    }
}

/// Installs both (called with Relay's other hooks, `RelayAgentControl.install`).
@MainActor
func relayInstallAgentModelShortcuts() {
    relayAgentModelProfileRow = { context, peerId, changed in
        return MainActor.assumeIsolated {
            return RelayAgentModelProfileRows.shared.row(context: context, peerId: peerId, changed: changed)
        }
    }
    relayAgentModelPage = RelayAgentModelPage(isAvailable: { context in
        return MainActor.assumeIsolated {
            return RelayAgentSheetHost.agentBot(context: context) != nil
        }
    }, make: { context in
        return MainActor.assumeIsolated {
            return relayAgentModelSettingsPage(context: context)
        }
    })
}

/// The chosen agent's page, as its row on the Агент page opens it; nil without an agent.
@MainActor
func relayAgentModelSettingsPage(context: AccountContext) -> ViewController? {
    guard let bot = RelayAgentSheetHost.agentBot(context: context) else {
        return nil
    }
    return relayAgentModelController(context: context, bot: bot, chatRoot: nil)
}
