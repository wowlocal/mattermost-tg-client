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
import WidgetKit
import CoreLocation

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
        |> map { $0.strings.baseLanguageCode }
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
                RelayHomeWidgets.refreshLocation(ask: false)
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

    // MARK: Bound lists (docs/relay-location-widgets.md)

    /// The catalog has a card drawn by distance.
    private static func locationCardKeys() -> [String] {
        guard let catalog = RelayHomeStore.shared()?.readCatalog() else {
            return []
        }
        return catalog.items.filter { $0.template == "list" && (RelayHomeRows.parse($0.fields)?.needsLocation ?? false) }.map(\.key)
    }

    private static var lastLocationRefresh: Date?

    /// The app may use the location but its widgets may not (Settings › Relay › Location).
    static func widgetsDenied() -> Bool {
        let manager = CLLocationManager()
        let status = manager.authorizationStatus
        return (status == .authorizedWhenInUse || status == .authorizedAlways) && !manager.isAuthorizedForWidgetUpdates
    }

    /// A fresh fix for the widgets that sort by distance (at foreground, at most every 2 min; `ask`: the person tapped
    /// the widget's location state, so the OS prompt may show), then their timelines reload.
    static func refreshLocation(ask: Bool) {
        guard ask || !self.locationCardKeys().isEmpty else {
            return
        }
        if !ask, let last = self.lastLocationRefresh, -last.timeIntervalSinceNow < 120 {
            return
        }
        self.lastLocationRefresh = Date()
        let location = RelayAppLocation.shared
        if !ask && location.authorization == .notDetermined {
            return
        }
        // Denied before this tap (or allowed for the app but not its widgets): only Settings can change it (a «Don't
        // Allow» answered just now is respected).
        let deniedBefore = location.authorization == .denied || location.authorization == .restricted || (ask && RelayHomeWidgets.widgetsDenied())
        Task { @MainActor in
            let result = await location.current(RelayAppLocation.Options(highAccuracy: false, maxAge: 60, timeout: 15, mayAsk: ask))
            if ask, deniedBefore, RelayHomeWidgets.widgetsDenied() || { if case .failure(.denied) = result { return true }; return false }() {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            }
            WidgetCenter.shared.reloadTimelines(ofKind: "org.relaychat.home")
        }
    }

    /// A row's own link (`relay://home/row`): `in_app` in Relay's browser, `external` in the system's, `app` its app
    /// (an https universal link, or the app's own scheme), else its `fallback` (or the URL itself) in Relay's browser.
    static func openRow(context: AccountContext, key: String, row: String) {
        let item = RelayHomeStore.shared()?.readCatalog()?.item(key)
        guard let link = RelayHomeRows.parse(item?.fields)?.row(row)?.link, let url = URL(string: link.url) else {
            self.open(context: context, key: key, check: false)
            return
        }
        let inApp: @MainActor (String) -> Void = { text in
            guard let card = RelayHomeLink.card(of: key), let account = RelayHomeCatalogWriter.shared.accounts.first(where: { $0.id == card.account }) ?? RelayHomeStore.shared()?.readCatalog()?.account(card.account), let record = Int64(account.recordId) else {
                if let url = URL(string: text) {
                    UIApplication.shared.open(url)
                }
                return
            }
            let accountId = AccountRecordId(rawValue: record)
            let go: @MainActor () -> Void = {
                self.openLink(accountId: accountId, bot: card.bot, slug: card.slug, item: item, url: text, attempt: 0)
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
        let scheme = url.scheme?.lowercased() ?? ""
        let web = scheme == "http" || scheme == "https"
        switch link.open {
        case "external":
            UIApplication.shared.open(url)
        case "app":
            UIApplication.shared.open(url, options: web ? [.universalLinksOnly: true] : [:]) { opened in
                MainActor.assumeIsolated {
                    if !opened {
                        if let fallback = link.fallback {
                            inApp(fallback)
                        } else if web {
                            inApp(link.url)
                        }
                    }
                }
            }
        default:
            if web {
                inApp(link.url)
            } else {
                UIApplication.shared.open(url) { opened in
                    MainActor.assumeIsolated {
                        if !opened, let fallback = link.fallback {
                            inApp(fallback)
                        }
                    }
                }
            }
        }
    }

    private static func openLink(accountId: AccountRecordId, bot: String, slug: String, item: RelayHomeItem?, url: String, attempt: Int) {
        guard let host = RelayHubRelayHost.host(accountId: accountId) else {
            if attempt < 20 {
                Queue.mainQueue().after(0.25) {
                    MainActor.assumeIsolated {
                        self.openLink(accountId: accountId, bot: bot, slug: slug, item: item, url: url, attempt: attempt + 1)
                    }
                }
            }
            return
        }
        let widget = RelayHubWidget(id: bot + "." + slug, bot: bot, botDisplayName: item?.botName ?? "", channelId: item?.channelId ?? "", slug: slug, title: item?.title ?? slug, link: RelayHubLink(json: ["url": url]), createdAt: Date())
        host.relayHubOpen(widget)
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
            case let .row(key, row):
                RelayHomeWidgets.openRow(context: context, key: key, row: row)
            case .location:
                RelayHomeWidgets.refreshLocation(ask: true)
            }
        }
    })
    return true
}
