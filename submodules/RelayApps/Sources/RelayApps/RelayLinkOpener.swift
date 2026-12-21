import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import PresentationDataUtils
import MattermostSync
import BrowserUI
import RelayAppsCore

/// Opens a link a bot put in a widget, a Hub or Home Screen card or an app (docs/relay-inline-widgets.md, "Links"):
/// Relay's in-app browser by default (the person's own `BrowserScreen`, never handed to an app that claims the site
/// and never the agent's hidden page), the system browser or another app only when the link opts in
/// (`RelayLinkOpen`). Telegram's own message links keep Telegram's opener (`OpenUrl.swift`).
public enum RelayLinkOpener {
    /// The last link opened and how, for the debug remote and the QA scenarios.
    @MainActor public private(set) static var last: [String: Any] = [:]

    @MainActor
    public static func open(context: AccountContext, url rawURL: String, open explicit: RelayLinkOpen? = nil, navigationController: NavigationController?) {
        let navigationController = navigationController ?? (context.sharedContext.mainWindow?.viewController as? NavigationController)
        let action = RelayLinkOpen.action(for: rawURL, explicit: explicit)
        switch action {
        case .refuse:
            self.note(rawURL, "refused")
        case let .relay(url):
            // relay://, mattermost://: Telegram's opener routes them inside Relay (agent control, home widgets, servers).
            self.note(url, "relay")
            self.openThroughTelegram(context: context, url: url, navigationController: navigationController)
        case let .inAppBrowser(url):
            if MattermostSync.linkTarget(url: url, preferredAccountId: context.account.id) != nil {
                // A link into a signed-in server opens its chat, as a message link does.
                self.note(url, "server")
                self.openThroughTelegram(context: context, url: url, navigationController: navigationController)
                return
            }
            self.openInAppUnlessThePersonChoseABrowser(context: context, url: url, navigationController: navigationController, how: "in_app")
        case let .systemBrowser(url):
            self.note(url, "external")
            self.openInSystemBrowser(context: context, url: url)
        case let .universalLink(url):
            guard let target = URL(string: url) else {
                self.note(url, "refused")
                return
            }
            UIApplication.shared.open(target, options: [.universalLinksOnly: true], completionHandler: { opened in
                MainActor.assumeIsolated {
                    if opened {
                        self.note(url, "app")
                    } else {
                        // No app takes it: the page, as an in-app link opens.
                        self.openInAppUnlessThePersonChoseABrowser(context: context, url: url, navigationController: navigationController, how: "in_app (no app)")
                    }
                }
            })
        case let .system(url, reportFailure):
            guard let target = URL(string: url) else {
                self.note(url, "refused")
                return
            }
            UIApplication.shared.open(target, options: [:], completionHandler: { opened in
                MainActor.assumeIsolated {
                    self.note(url, opened ? "system" : "system (nothing opened it)")
                    if !opened && reportFailure {
                        self.showCantOpen(context: context)
                    }
                }
            })
        }
    }

    /// Asks first with the whole address (sdk-v1 §5.2; a widget's link), then opens it. `before` runs on Open.
    @MainActor
    public static func confirmAndOpen(context: AccountContext, url: String, navigationController: NavigationController?, before: (() -> Void)? = nil) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let alert = textAlertController(context: context, title: RelayAppsStrings.current.openLinkTitle, text: RelayLinkOpen.displayed(url), actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .defaultAction, title: RelayAppsStrings.current.open, action: {
                MainActor.assumeIsolated {
                    before?()
                    self.open(context: context, url: url, navigationController: navigationController)
                }
            })
        ])
        context.sharedContext.presentGlobalController(alert, nil)
    }

    /// The person's own Settings ▸ Privacy ▸ Open Links In wins over the bot's default: Relay's browser unless they chose
    /// an external one (Relay never writes that remote setting today, so it is Relay's browser in practice).
    @MainActor
    private static func openInAppUnlessThePersonChoseABrowser(context: AccountContext, url: String, navigationController: NavigationController?, how: String) {
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: PreferencesKeys.webBrowserSettings))
        |> deliverOnMainQueue).startStandalone(next: { entry in
            MainActor.assumeIsolated {
                let settings = entry?.get(AccountWebBrowserSettings.self) ?? AccountWebBrowserSettings.defaultSettings
                if settings.openExternalBrowser {
                    self.note(url, "external (the person's setting)")
                    self.openInSystemBrowser(context: context, url: url)
                } else {
                    self.openInApp(context: context, url: url, navigationController: navigationController, how: how)
                }
            }
        })
    }

    @MainActor
    private static func openInApp(context: AccountContext, url: String, navigationController: NavigationController?, how: String = "in_app") {
        guard let navigationController else {
            self.note(url, "in_app (no navigation)")
            return
        }
        self.note(url, how)
        navigationController.pushViewController(BrowserScreen(context: context, subject: .webPage(url: url)))
    }

    /// The system's handling of a web link: the default browser the person chose in iOS Settings (Safari unless they
    /// changed it). iOS has no public way to skip an installed app that claims the site by a universal link, so such
    /// an app may take it (docs/relay-inline-widgets.md §9).
    @MainActor
    private static func openInSystemBrowser(context: AccountContext, url: String) {
        context.sharedContext.applicationBindings.openUrl(url)
    }

    @MainActor
    private static func openThroughTelegram(context: AccountContext, url: String, navigationController: NavigationController?) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        context.sharedContext.openExternalUrl(context: context, urlContext: .generic, url: url, forceExternal: false, presentationData: presentationData, navigationController: navigationController, dismissInput: {})
    }

    @MainActor
    private static func showCantOpen(context: AccountContext) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let alert = textAlertController(context: context, title: RelayAppsStrings.current.cantOpenLinkTitle, text: RelayAppsStrings.current.cantOpenLinkText, actions: [
            TextAlertAction(type: .defaultAction, title: presentationData.strings.Common_OK, action: {})
        ])
        context.sharedContext.presentGlobalController(alert, nil)
    }

    @MainActor
    private static func note(_ url: String, _ how: String) {
        self.last = ["url": url, "opened": how, "at": Date().timeIntervalSince1970]
    }
}
