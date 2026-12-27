import Foundation
import UIKit
import Display
import SwiftSignalKit
import BrowserUI
import RelayAgentSession
import RelayBrowserKit

/// Relay browser UI v4 (docs/relay-browser-ui-v4.md): the phone gestures the mobile browsers agree on, on Relay's
/// bottom bar and tab overview, with Telegram's components and motion.
///
/// - UI4-1: a swipe sideways on the address capsule walks the person's own tabs in one stable order (`TabStrip`),
///   past the last one to a new tab (Safari, Chrome, Firefox).
/// - UI4-2: a swipe up on the bar opens the tab overview (Safari).
/// - UI4-3: touch and hold ‹: the pages back (Telegram's own browser toolbar; BrowserScreen).
/// - UI4-4: touch and hold ⧉: New Tab / Close Tab (Safari, Chrome; BrowserScreen).
/// - UI4-5: a card in the overview swipes away sideways to close (Safari, Chrome, Telegram's minimized list).
extension RelayAgentBrowserCoordinator {
    func installBrowserUIv4() {
        BrowserScreen.relayTabNeighbor = { screen, next in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.tabNeighbor(of: screen, next: next)
            }
        }
        BrowserScreen.relaySwitchTab = { screen, next in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.swipeTab(from: screen, next: next) ?? false
            }
        }
        BrowserScreen.relayReopenClosedTab = { screen in
            return MainActor.assumeIsolated {
                guard let coordinator = RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId], let url = coordinator.lastClosedTab else {
                    return nil
                }
                return {
                    MainActor.assumeIsolated {
                        coordinator.lastClosedTab = nil
                        coordinator.switchTab(to: .reopen(url))
                    }
                }
            }
        }
        BrowserScreen.relayTabCount = { screen in
            return MainActor.assumeIsolated {
                return RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId]?.syncTabStrip().count ?? 0
            }
        }
        BrowserScreen.relayNewTab = { screen in
            MainActor.assumeIsolated {
                guard let coordinator = RelayAgentBrowserCoordinator.coordinators[screen.relayAccountId] else {
                    return
                }
                coordinator.switchTab(to: .newTab)
            }
        }
    }

    /// Whether a browser is one of the person's own tabs (not an agent's page, not one on the offscreen stage).
    func isOwnTab(_ screen: BrowserScreen) -> Bool {
        return !self.session.isAgentPage(screen) && !screen.relayIsAgentPage && !screen.relayHeadless
    }

    /// The person's own browsers by tab id, and the tab strip synced with them. A browser seen for the first time goes
    /// to the end; the first sync takes the minimized ones oldest first, then the navigation's from the bottom (the
    /// order they were most likely opened in).
    @discardableResult
    func syncTabStrip() -> [String: BrowserScreen] {
        var screens: [String: BrowserScreen] = [:]
        var live: [String] = []
        func add(_ screen: BrowserScreen) {
            guard self.isOwnTab(screen) else {
                return
            }
            let id = RelayTabOverviewController.ownId(screen)
            if screens[id] == nil {
                screens[id] = screen
                live.append(id)
            }
        }
        for controller in self.rootController?.minimizedContainer?.controllers ?? [] {
            if let screen = controller as? BrowserScreen {
                add(screen)
            }
        }
        for controller in self.rootController?.viewControllers ?? [] {
            if let screen = controller as? BrowserScreen, !screen.isMinimized {
                add(screen)
            }
        }
        // A browser on its way into the strip or back from it is listed nowhere for a moment: it keeps its place
        // (simulator QA: it went to the end, and the next swipe went the wrong way). A closed one is forgotten.
        var keep = Set<String>()
        for (id, entry) in self.tabStripScreens {
            if screens[id] != nil {
                continue
            }
            if let screen = entry.screen, self.isOwnTab(screen) {
                keep.insert(id)
            } else {
                self.tabStripScreens[id] = nil
            }
        }
        for (id, screen) in screens {
            self.tabStripScreens[id] = RelayWeakBrowser(screen: screen)
        }
        self.tabStrip.sync(live: live, keep: keep)
        return screens
    }

    /// UI4-1: the tab a swipe from `screen` reaches, as the bar draws it. None from an agent's page or on iPad (no
    /// minimized strip there, the bar is Telegram's top chrome anyway).
    func tabNeighbor(of screen: BrowserScreen, next: Bool) -> RelayTabNeighbor? {
        guard self.rootController?.validLayout?.metrics.widthClass != .regular else {
            return nil
        }
        let screens = self.syncTabStrip()
        let id = RelayTabOverviewController.ownId(screen)
        guard screens[id] != nil else {
            return nil
        }
        let url = screen.relayPage?.url ?? ""
        let blank = url.isEmpty || url == "about:blank"
        switch self.tabStrip.neighbor(of: id, next ? .next : .previous, currentIsBlank: blank, among: Set(screens.keys)) {
        case let .tab(other):
            let page = screens[other]?.relayPage?.url ?? ""
            let otherURL = page == "about:blank" ? "" : page
            return RelayTabNeighbor(url: otherURL, isSecure: otherURL.lowercased().hasPrefix("https://"), isNewTab: false)
        case .newTab:
            return RelayTabNeighbor(url: "", isSecure: false, isNewTab: true)
        case .none:
            return nil
        }
    }

    /// UI4-1: the swipe let go past the point of no return: the other tab (or a new one past the last) slides in
    /// beside this one (BROW-071, `BrowserScreen.relaySlide`), this one going into Telegram's strip unseen. Where it
    /// cannot (the strip busy, the tab not in the strip), Safari's tab switch (`TabSwitch`), the overview's path.
    @discardableResult
    func swipeTab(from screen: BrowserScreen, next: Bool) -> Bool {
        let screens = self.syncTabStrip()
        let id = RelayTabOverviewController.ownId(screen)
        guard screens[id] != nil else {
            return false
        }
        let url = screen.relayPage?.url ?? ""
        let blank = url.isEmpty || url == "about:blank"
        switch self.tabStrip.neighbor(of: id, next ? .next : .previous, currentIsBlank: blank, among: Set(screens.keys)) {
        case let .tab(other):
            if let target = screens[other], target.isMinimized, screen.relaySlide(to: target, forward: next) {
                return true
            }
            self.switchTab(to: .own(other))
            return true
        case .newTab:
            if screen.relayCanSlide, let browser = self.makeStartPage(), screen.relaySlide(to: browser, forward: next) {
                return true
            }
            self.switchTab(to: .newTab)
            return true
        case .none:
            return false
        }
    }

    /// UI4-4: a tab of the person's closing (✕, ⋯ «Закрыть», ⧉'s «Закрыть вкладку», a card's ✕ or swipe) is the one
    /// «Открыть закрытую вкладку» brings back. A blank start page or an agent's page is not.
    func noteTabClosing(_ screen: BrowserScreen) {
        // A closed browser may live on for a moment (its snapshot): it leaves the tab order now.
        let id = RelayTabOverviewController.ownId(screen)
        self.tabStripScreens[id] = nil
        self.tabStrip.remove(id)
        guard self.isOwnTab(screen), let url = screen.relayPage?.url, !url.isEmpty, url != "about:blank" else {
            return
        }
        self.lastClosedTab = url
    }

    /// UI4-6: the person's own browser on top of the navigation redraws its bar (the tab count on ⧉) after the tabs
    /// changed behind it (a card closed in the overview).
    func refreshTopBrowserChrome() {
        guard let screen = self.rootController?.viewControllers.last as? BrowserScreen, !screen.isMinimized else {
            return
        }
        screen.relayRefreshChrome()
    }

    /// UI4-6: ⧉'s count follows the tabs: a browser coming back was last laid out while it was minimized (with the
    /// count of that time), and the one on top must redraw after a tab opens, minimizes or closes behind it.
    func tabsChanged(_ screen: BrowserScreen, _ event: BrowserScreen.RelayEvent) {
        switch event {
        case .maximized:
            // The browser coming back was laid out while minimized: its count now (review nit), and again once the
            // one it replaced is in the strip.
            screen.relayRefreshChrome()
            Queue.mainQueue().after(0.5) { [weak self] in
                MainActor.assumeIsolated {
                    self?.refreshTopBrowserChrome()
                }
            }
        case .minimized, .closing:
            Queue.mainQueue().after(0.5) { [weak self] in
                MainActor.assumeIsolated {
                    self?.refreshTopBrowserChrome()
                }
            }
        default:
            break
        }
    }
}

/// A tab's browser, held weakly (RelayAgentBrowserCoordinator.tabStripScreens).
struct RelayWeakBrowser {
    weak var screen: BrowserScreen?
}
