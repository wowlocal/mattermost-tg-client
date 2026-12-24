import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import PresentationDataUtils
import AlertComponent
import MattermostSync
import ComponentFlow
import GlassBackgroundComponent
import RelayAppsCore

// Relay's side of RelayAppsCore's seam (RelayAppsHost.swift): the account's key, MattermostSync as the plugin
// transport, Telegram's glass and theme, and the navigation (the chat, alerts). The Relay Lab implements the same
// protocols with UIKit and MattermostKit (RelayLab/).

extension RelayAppsAccountKey {
    /// Today's key: the account record id's int64 (`relay-apps/<int64>/`, `relayApps.dataStore.<int64>`).
    public init(accountId: AccountRecordId) {
        self.init("\(accountId.int64)")
    }
}

/// The plugin through the account's Mattermost session (`MattermostSync.agentBrowserRequest`).
struct RelayMattermostPluginTransport: RelayPluginTransport, @unchecked Sendable {
    let accountId: AccountRecordId

    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        return await MattermostSync.agentBrowserRequest(accountId: self.accountId, method: method, path: path, body: body, timeout: timeout)
    }
}

// Retroactive: neither module owns both; Relay is the one place that pairs them.
extension GlassBackgroundView: @retroactive RelayGlassSurface {
    public func updateGlass(size: CGSize, cornerRadius: CGFloat, isDark: Bool) {
        self.update(size: size, cornerRadius: cornerRadius, isDark: isDark, tintColor: .init(kind: .panel), transition: .immediate)
    }
}

extension RelayAppsTheme {
    /// The list colours of Relay's presentation theme.
    public init(presentationTheme theme: PresentationTheme) {
        self.init(
            isDark: theme.overallDarkAppearance,
            background: theme.list.plainBackgroundColor,
            primaryText: theme.list.itemPrimaryTextColor,
            secondaryText: theme.list.itemSecondaryTextColor,
            accent: theme.list.itemAccentColor
        )
    }
}

extension RelayAppsManager {
    /// The manager of a Relay account: Relay's glass, MattermostSync as the transport.
    public static func manager(accountId: AccountRecordId) -> RelayAppsManager {
        RelayGlass.make = {
            return GlassBackgroundView(frame: .zero)
        }
        // Apps-tab widgets with a `tg_entry` may run on Telegram's widget runtime (docs/relay-telegram-widgets.md §4).
        RelayTGAppWidgets.install()
        return self.manager(account: RelayAppsAccountKey(accountId: accountId), transport: RelayMattermostPluginTransport(accountId: accountId))
    }

    /// The Relay screens showing `appId` (normally one).
    public func openRelayScreens(appId: String) -> [RelayAppScreen] {
        return self.openScreens(appId: appId).compactMap { $0.screenHost as? RelayAppScreen }
    }
}

/// Opening a bot's chat and confirming destructive actions, shared by the app screen and the Apps tab.
enum RelayAppsNavigation {
    @MainActor
    static func openChat(context: AccountContext, app: RelayAppSummary, navigationController: NavigationController) {
        guard let peerId = MattermostSync.relayCallChannel(accountId: context.account.id, channelId: app.channelId)?.peerId else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
        |> deliverOnMainQueue).startStandalone(next: { peer in
            guard let peer else {
                return
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer)))
        })
    }

    /// Drawer, cards, Hub and link errors share the overlay used by their
    /// context menus. A root-level alert alone can be hidden by a panel.
    @MainActor
    static func presentAlert(_ alert: ViewController, context: AccountContext, on controller: ViewController? = nil) {
        if let host = RelayHubPanelHostController.covering, let window = context.sharedContext.mainWindow {
            if let dialog = alert as? AlertScreen {
                let restore = host.beginAlert()
                let previous = dialog.dismissed
                dialog.dismissed = { outside in
                    previous?(outside)
                    restore()
                }
            }
            window.presentInGlobalOverlay(alert)
            alert.view.accessibilityViewIsModal = true
            RelayTelegramMenus.raiseOverCoveringHost(alert)
        } else if let controller {
            controller.present(alert, in: .window(.root))
        } else {
            context.sharedContext.presentGlobalController(alert, nil)
        }
    }

    @MainActor
    static func confirm(context: AccountContext, on controller: ViewController?, title: String, message: String, action: String, perform: @escaping () -> Void) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let alert = textAlertController(context: context, title: title, text: message, actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: action, action: perform)
        ])
        self.presentAlert(alert, context: context, on: controller)
    }
}
