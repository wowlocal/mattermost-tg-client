import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import BrowserUI
import RelayAppsCore

/// Relay's host of the Apps drawer (docs/relay-apps-drawer.md): one per account. The round Apps button's tap on a phone
/// opens the drawer over the root navigation view (covering the tab bar), in its own controller so menus and alerts
/// present through it; the drawer's apps open full screen on the root stack. The drawer closes when a screen is pushed
/// or popped, or the tab changes, by anything it did not start, and it and the Hub exclude each other.
@MainActor
public final class RelayAppsDrawerRelayHost: RelayAppsDrawerHost {
    private static var hosts: [AccountRecordId: RelayAppsDrawerRelayHost] = [:]

    /// The account's host (made once; a later call points it at the new root).
    public static func host(context: AccountContext, rootController: NavigationController) -> RelayAppsDrawerRelayHost {
        if let existing = self.hosts[context.account.id] {
            existing.context = context
            existing.rootController = rootController
            return existing
        }
        let host = RelayAppsDrawerRelayHost(context: context, rootController: rootController)
        self.hosts[context.account.id] = host
        return host
    }

    public static func existing(accountId: AccountRecordId) -> RelayAppsDrawerRelayHost? {
        return self.hosts[accountId]
    }

    /// The drawer that is up, whichever account (the Hub's host closes it before opening).
    public static var open: RelayAppsDrawerView? {
        return self.hosts.values.lazy.compactMap { $0.drawer }.first
    }

    private weak var context: AccountContext?
    private weak var rootController: NavigationController?
    public private(set) var drawer: RelayAppsDrawerView?
    private var controller: RelayHubPanelHostController?
    private var presentationDisposable: Disposable?
    private var theme: RelayAppsTheme
    /// A push the drawer made itself (an app, the browser): the screen watch lets it be.
    private var ownPush = false

    private init(context: AccountContext, rootController: NavigationController) {
        self.context = context
        self.rootController = rootController
        self.theme = RelayAppsTheme(presentationTheme: context.sharedContext.currentPresentationData.with { $0 }.theme)
        self.presentationDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            guard let self else { return }
            self.theme = RelayAppsTheme(presentationTheme: presentationData.theme)
            self.drawer?.setTheme(self.theme)
        })
    }

    deinit {
        self.presentationDisposable?.dispose()
    }

    /// Opens the drawer (the button's tap); nothing when one is up.
    @discardableResult
    public func openDrawer(animated: Bool = true) -> Bool {
        guard self.drawer == nil, let context = self.context, let root = self.rootController, root.isViewLoaded, root.view.window != nil else {
            return false
        }
        // The Hub and the drawer never show together.
        RelayHubRelayHost.active?.close(animated: false)
        let manager = RelayAppsManager.manager(accountId: context.account.id)
        manager.pull(reason: "drawer")
        let controller = RelayHubPanelHostController()
        controller.view.frame = root.view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // VoiceOver: the drawer's container is the modal among the root's views (the drawer's own flag only hides
        // its siblings inside the container), so the screen under it is not read.
        controller.view.accessibilityViewIsModal = true
        let drawer = RelayAppsDrawerView(manager: manager, theme: self.theme)
        drawer.frame = controller.view.bounds
        drawer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        drawer.host = self
        controller.view.addSubview(drawer)
        root.view.addSubview(controller.view)
        self.controller = controller
        self.drawer = drawer
        guard drawer.open(animated: animated) else {
            // No layout (no detents): nothing is left over the screen.
            self.drawer = nil
            controller.view.removeFromSuperview()
            self.controller = nil
            return false
        }
        self.startWatching()
        return true
    }

    public func closeDrawer(animated: Bool) {
        self.drawer?.close(animated: animated)
    }

    // MARK: RelayAppsDrawerHost

    public func relayAppsDrawerPresent(_ appView: RelayAppView, animated: Bool) {
        guard let context = self.context, let root = self.rootController else { return }
        self.ownPush = true
        let screen = RelayAppScreen(context: context, appView: appView)
        if animated {
            root.pushViewController(screen)
        } else {
            root.pushViewController(screen, animated: false, completion: {})
        }
    }

    public func relayAppsDrawerOpenBrowser() {
        guard let context = self.context, let root = self.rootController else { return }
        self.ownPush = true
        let browser = BrowserScreen(context: context, subject: .webPage(url: "about:blank"))
        // The start page shows over the blank page, with no keyboard (docs/relay-browser-v2.md, 1.7); without one the
        // address field is focused as before.
        browser.relayFocusAddressOnAppear = BrowserScreen.relayStartPageFactory == nil
        browser.relayWantsStartPage = true
        root.pushViewController(browser)
    }

    public func relayAppsDrawerOpenLink(_ url: String) {
        guard let context = self.context, let root = self.rootController else { return }
        RelayLinkOpener.confirmAndOpen(context: context, url: url, navigationController: root, before: { [weak self] in
            // Like the Browser tile: the drawer's own push, it goes when the browser covers it.
            self?.ownPush = true
        })
    }

    public func relayAppsDrawerDidClose(_ drawer: RelayAppsDrawerView) {
        guard drawer === self.drawer else { return }
        self.drawer = nil
        self.controller?.view.removeFromSuperview()
        self.controller = nil
        self.stopWatching()
        self.ownPush = false
    }

    // MARK: Closing with the screen

    private struct ScreenState: Equatable {
        var stack: [ObjectIdentifier]
        var tab: Int?
    }

    private var watchTimer: Foundation.Timer?
    private var watched: ScreenState?

    private func screenState() -> ScreenState {
        let tabs = self.rootController?.viewControllers.lazy.compactMap { $0 as? TabBarController }.first
        return ScreenState(stack: (self.rootController?.viewControllers ?? []).map { ObjectIdentifier($0) }, tab: tabs?.selectedIndex)
    }

    /// A push or pop the drawer did not start (a notification's chat, the agent's app), a tab change, or the Hub
    /// opening: the drawer goes at once.
    private func startWatching() {
        self.stopWatching()
        self.watched = self.screenState()
        let timer = Foundation.Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkScreen()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.watchTimer = timer
    }

    private func stopWatching() {
        self.watchTimer?.invalidate()
        self.watchTimer = nil
        self.watched = nil
    }

    private func checkScreen() {
        guard let drawer = self.drawer, let watched = self.watched else { return }
        if RelayHubPresenter.isOpen() {
            drawer.removeNow()
            return
        }
        let now = self.screenState()
        guard now != watched else { return }
        if self.ownPush {
            // The drawer's own app or browser: it goes when that covers it (the morph's end), not because of it. Seen
            // once: any later change is someone else's again.
            self.watched = now
            self.ownPush = false
            return
        }
        drawer.removeNow()
    }

    #if DEBUG
    public func debugState() -> [String: Any] {
        return self.drawer?.debugState() ?? ["phase": "closed"]
    }
    #endif
}
