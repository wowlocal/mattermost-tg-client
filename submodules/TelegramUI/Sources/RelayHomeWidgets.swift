import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import MattermostSync
import RelayAppsCore
import RelayApps
import RelayHomeWidgetKit

// MATTERMOST: Home Screen widgets that bots build (docs/relay-home-widgets.md): the app's side. It tells the catalog
// writer the signed-in accounts and Relay's language, keeps every account's home cards pulled (launch, foreground,
// the `home_changed` event through the agent session), and opens what a widget's tap asks for.
@MainActor
enum RelayHomeWidgets {
    private static var installed = false
    private static var languageDisposable: Disposable?
    private static var activeObserver: NSObjectProtocol?
    private static var resignObserver: NSObjectProtocol?

    static func install(sharedContext: SharedAccountContextImpl) {
        guard !self.installed else {
            return
        }
        self.installed = true
        MattermostSync.accountsChanged = {
            MainActor.assumeIsolated {
                RelayHomeWidgets.refreshAccounts(reason: "accounts", confirmed: true)
            }
        }
        self.languageDisposable = (sharedContext.presentationData
        |> map { $0.strings.primaryComponent.languageCode }
        |> distinctUntilChanged
        |> deliverOnMainQueue).startStrict(next: { code in
            MainActor.assumeIsolated {
                RelayHomeCatalogWriter.shared.setLanguage(code)
            }
        })
        self.activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                RelayHomeWidgets.refreshAccounts(reason: "active", confirmed: false)
                RelayHomeCatalogWriter.shared.reloadIfTapsPending()
            }
        }
        // Leaving the app moves Relay's auto-lock deadline: the widgets compute their locked entry from it.
        self.resignObserver = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                RelayHomeCatalogWriter.shared.reload(reason: "resign-active")
            }
        }
        MattermostUIHooks.makeHomeWidgetsController = { context in
            return MainActor.assumeIsolated {
                relayHomeWidgetsListController(context: context)
            }
        }
        self.refreshAccounts(reason: "launch", confirmed: false)
    }

    /// The running accounts into the writer, and a pull of each one's home cards.
    static func refreshAccounts(reason: String, confirmed: Bool) {
        let running = MattermostSync.runningAccounts()
        let accounts = running.map { RelayHomeAccount(recordId: String($0.recordId), name: $0.label, server: $0.serverURL, userId: $0.userId) }
        RelayHomeCatalogWriter.shared.setAccounts(accounts, confirmed: confirmed)
        for account in running {
            let manager = RelayAppsManager.manager(accountId: AccountRecordId(rawValue: account.recordId))
            RelayHomeCardsStore.store(for: manager).pull(reason: reason)
        }
    }

    // MARK: Links

    /// Opens what a widget's tap asks for: the card's link (its bot's chat, an app, a page), after switching to the
    /// card's account. A card or account Relay does not have opens Relay as it was.
    static func open(context: AccountContext, key: String, check: Bool) {
        // The writer's accounts are empty until the syncs start (a tap that launched Relay): the catalog on disk knows
        // the account too (review fix 7).
        guard let card = RelayHomeLink.card(of: key), let account = RelayHomeCatalogWriter.shared.accounts.first(where: { $0.id == card.account }) ?? RelayHomeStore.shared()?.readCatalog()?.account(card.account), let record = Int64(account.recordId) else {
            return
        }
        let accountId = AccountRecordId(rawValue: record)
        let go: @MainActor () -> Void = {
            let manager = RelayAppsManager.manager(accountId: accountId)
            let store = RelayHomeCardsStore.store(for: manager)
            if check {
                store.pull(reason: "widget-check")
            }
            let item = store.item(bot: card.bot, slug: card.slug) ?? RelayHomeStore.shared()?.readCatalog()?.item(key)
            self.openCard(accountId: accountId, bot: card.bot, slug: card.slug, item: item, attempt: 0)
        }
        if accountId != context.account.id {
            context.sharedContext.switchToAccount(id: accountId, fromSettingsController: nil, withChatListController: nil)
            Queue.mainQueue().after(1.0) {
                MainActor.assumeIsolated {
                    go()
                }
            }
        } else {
            go()
        }
    }

    /// The Hub host does what a card's link says (it is the same link model); it exists once the account's UI is up,
    /// so a cold launch waits for it a little.
    private static func openCard(accountId: AccountRecordId, bot: String, slug: String, item: RelayHomeItem?, attempt: Int) {
        guard let host = RelayHubRelayHost.host(accountId: accountId) else {
            if attempt < 20 {
                Queue.mainQueue().after(0.25) {
                    MainActor.assumeIsolated {
                        self.openCard(accountId: accountId, bot: bot, slug: slug, item: item, attempt: attempt + 1)
                    }
                }
            }
            return
        }
        let linkObject = item?.link.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }
        let widget = RelayHubWidget(id: bot + "." + slug, bot: bot, botDisplayName: item?.botName ?? "", channelId: item?.channelId ?? "", slug: slug, title: item?.title ?? slug, link: RelayHubLink(json: linkObject), createdAt: Date())
        host.relayHubOpen(widget)
    }
}

/// `relay://home…` (docs/relay-home-widgets.md, D6): a widget's tap and the chat button; routed before the server
/// links, after the passcode lock.
func relayOpenHomeWidgetLink(context: AccountContext, url: String) -> Bool {
    guard MattermostBackend.isEnabled, let target = RelayHomeLink.parse(url) else {
        return false
    }
    let _ = (context.sharedContext.appLockContext.isPasscodeLocked
    |> filter { !$0 }
    |> take(1)
    |> deliverOnMainQueue).startStandalone(next: { _ in
        MainActor.assumeIsolated {
            switch target {
            case let .open(key, check):
                if let key {
                    RelayHomeWidgets.open(context: context, key: key, check: check)
                }
            case let .add(bot, slug):
                RelayHomeAddSheet.present(context: context, bot: bot, slug: slug)
            }
        }
    })
    return true
}
