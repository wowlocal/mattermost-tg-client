import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import ContextUI
import TabBarUI
import TabBarLayout
import ChatListUI
import MattermostSync
import MattermostUI
import RelayApps
import RelayAppsCore
import RelayHomeWidgetKit
import ChatTextInputPanelNode

// MATTERMOST: debug only. The navigation's debug remote (`tools/relay-remote.py <udid> nav do=<op>`,
// docs/relay-nav-activity-hub.md §6), each op through the code a tap runs:
// - `state`: the tab bar (titles, badges, selection, frames in the window; the Apps item drawn as the round button on a
//   horizontal bar), the Activity tab (segment, per-segment badges and frames, team), the Mentions counter and list,
//   the launcher (recents, what it would list, the last menu), the composer's Apps slot, a card over a chat, the Hub;
// - `tab name=chats|activity|apps|settings`: selects that tab (over a popped stack);
// - `segment id=threads|mentions`: the Activity tab on that segment;
// - `team id=<team id>` (or `team menu=1`): the Threads segment's team (or its menu);
// - `apps-button`: the Apps button's tap (selects the Apps tab);
// - `launcher [bot=<bot user id>]`: the launcher menu as the button's long press (`bot`: the bot DM pill's menu);
//   `launcher-dismiss` closes it;
// - `composer-apps`: the tap on the composer's Apps icon / pill in the chat on top;
// - `open-app app=<id> [widget=<id>]`: opens the app from the chat on top as the menu's row does (card or full screen);
// - `card op=collapse|fullscreen|state`: the card over the chat;
// - the Apps drawer (docs/relay-apps-drawer.md): `drawer-open` (as the round button's tap on a phone), `drawer-close`,
//   `drawer-state`, `drawer-detent value=half|full|closed`, `drawer-search q=<text>` (full first), `drawer-card-close`,
//   `drawer-tap id=<key>` (`app:<id>`, `widget:<app>/<widget>`, `browser`: the tile's tap), `drawer-debug
//   reduceMotion=1|0|default compact=1|0|default` (overrides), `drawer-accessibility op=increment|decrement|close|
//   escape` (VoiceOver's actions on the drawer); `state` has `drawer`;
// - `hub-open`, `hub-state`: through `RelayHubBridge`; the Hub's own ops (`hub-close`, `hub-move`, `hub-size`,
//   `hub-remove`, `hub-mute`, `hub-unmute`) go to `RelayDebugNav.hubHandler` once the Hub sets it.
#if DEBUG
public enum RelayDebugNav {
    /// The Hub's debug ops (set by RelayHub*): returns false for an op it does not know.
    public static var hubHandler: ((_ what: String, _ command: [String: Any], _ completion: @escaping (Bool, String?, [String: Any]) -> Void) -> Bool)?
}

extension TelegramRootController {
    func relayDebugInstallNavCommands() {
        // `home op=age` survives a relaunch: the files stay shifted, so the catalog keeps composing with that age.
        if let ageFile = RelayHomeStore.shared()?.directory.appendingPathComponent("debug-age"), let text = try? String(contentsOf: ageFile, encoding: .utf8), let age = Int64(text) {
            RelayHomeCatalogWriter.shared.debugAgeMilliseconds = age
        }
        let previous = MattermostDebugChatCommands.handler
        MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
            guard action == "nav", let self else {
                return previous?(action, command, completion) ?? false
            }
            self.relayDebugRunNavCommand(command["do"] as? String ?? "state", command: command, completion: completion)
            return true
        }
    }

    private var relayDebugTabs: TabBarControllerImpl? {
        return self.rootTabController as? TabBarControllerImpl
    }

    private var relayDebugActivity: RelayActivityController? {
        return self.rootTabController?.controllers.first(where: { $0 is RelayActivityController }) as? RelayActivityController
    }

    private var relayDebugTopChat: ChatControllerImpl? {
        return self.viewControllers.last as? ChatControllerImpl
    }

    private func relayDebugTabName(_ controller: ViewController) -> String {
        switch controller {
        case is ChatListController:
            return "chats"
        case is RelayActivityController:
            return "activity"
        case is RelayAppsTabController:
            return "apps"
        default:
            return controller.tabBarItem.title?.lowercased() ?? "\(type(of: controller))"
        }
    }

    private func relayDebugSelectTab(_ name: String) -> Bool {
        guard let tabs = self.rootTabController else {
            return false
        }
        let index = tabs.controllers.firstIndex(where: { self.relayDebugTabName($0) == name }) ?? (name == "settings" ? tabs.controllers.indices.last : nil)
        guard let index else {
            return false
        }
        self.popToRoot(animated: false)
        tabs.selectedIndex = index
        return true
    }

    private func relayDebugFrame(_ rect: CGRect) -> [Double] {
        return [rect.minX, rect.minY, rect.width, rect.height].map { Double($0) }
    }

    private func relayDebugNavState(context: AccountContext) -> [String: Any] {
        let accountId = context.account.id
        var state: [String: Any] = [:]
        if let tabs = self.rootTabController, let tabsImpl = self.relayDebugTabs {
            var items: [[String: Any]] = []
            let accessoryIndex = tabs.controllers.firstIndex(where: { $0.tabBarItem.tabBarIsAccessory })
            let isVertical = tabsImpl.currentlyAppliedLayout.map { tabsImpl.verticalTabBarFrame(for: $0) != nil } ?? false
            for (index, controller) in tabs.controllers.enumerated() {
                var item: [String: Any] = [
                    "name": self.relayDebugTabName(controller),
                    "title": controller.tabBarItem.title ?? "",
                    "badge": controller.tabBarItem.badgeValue ?? "",
                    "selected": index == tabs.selectedIndex,
                    "roundButton": index == accessoryIndex && !isVertical
                ]
                if let frame = tabs.frameForControllerTab(controller: controller) {
                    item["frame"] = self.relayDebugFrame(tabsImpl.view.convert(frame, to: nil))
                }
                items.append(item)
            }
            state["tabs"] = items
            state["tabBar"] = isVertical ? "vertical" : "horizontal"
            if tabs.selectedIndex < tabs.controllers.count {
                state["selectedTab"] = self.relayDebugTabName(tabs.controllers[tabs.selectedIndex])
            }
        }
        if let activity = self.relayDebugActivity {
            var activityState: [String: Any] = [
                "segment": activity.selectedSegmentId,
                "segments": activity.debugSegments(),
                "badge": activity.totalBadge?.text ?? ""
            ]
            if let team = activity.selectedTeamName {
                activityState["team"] = team
            }
            if let mentions = activity.segments.first(where: { $0.id == "mentions" })?.controller as? MattermostPostListController {
                activityState["mentionsRows"] = mentions.debugMessages.count
                activityState["mentionsUnreadRows"] = mentions.debugUnreadCount
                activityState["mentionsLoading"] = mentions.debugIsLoading
            }
            state["activity"] = activityState
        }
        state["mentionsTotal"] = MattermostSync.currentMentionsTotal(accountId: accountId)
        state["teams"] = MattermostSync.teams(accountId: accountId).map { ["id": $0.id, "name": $0.name] }
        let manager = RelayAppsManager.manager(accountId: accountId)
        let recents = RelayAppsRecents.recents(for: manager)
        let model = recents.launcher()
        state["launcher"] = [
            "apps": model.apps,
            "peeks": model.widgetPeeks.map { "\($0.app)/\($0.widget)" },
            "recents": recents.debugState(),
            "lastItems": RelayAppsLauncher.lastItems,
            "menuUp": RelayAppsLauncher.lastMenu != nil
        ] as [String: Any]
        state["apps"] = manager.apps.map { ["id": $0.id, "name": $0.name, "bot": $0.botUserId, "openMode": manager.openMode($0.id, icon: true).rawValue] }
        var composer: [String: Any] = ["mode": "\(RelayComposerApps.visibleMode)"]
        if let button = RelayComposerApps.visibleButton, let window = button.window {
            composer["frame"] = self.relayDebugFrame(button.convert(button.bounds, to: window))
            composer["visible"] = button.alpha > 0.01 && !button.isHidden
        }
        if let chat = self.relayDebugTopChat {
            composer["chat"] = chat.presentationInterfaceState.renderedPeer?.peer.map { EnginePeer($0).compactDisplayTitle } ?? ""
            composer["bot"] = RelayAppsLauncher.botUserId(context: context, peer: chat.presentationInterfaceState.renderedPeer?.peer.map { EnginePeer($0) }) ?? ""
        }
        state["composer"] = composer
        state["card"] = RelayAppCardPresenter.current?.debugState() ?? ["up": false]
        state["hub"] = ["available": RelayHubBridge.isAvailable(), "unseen": RelayHubBridge.hasUnseenChanges(), "hintBots": RelayHubBridge.hintBotIds()] as [String: Any]
        state["drawer"] = RelayAppsDrawerRelayHost.existing(accountId: accountId)?.debugState() ?? ["phase": "closed"]
        if let top = self.viewControllers.last {
            state["top"] = "\(type(of: top))"
        }
        return state
    }

    private func relayDebugRunNavCommand(_ what: String, command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        guard let context = self.chatListController?.context else {
            completion(false, "no account", [:])
            return
        }
        let after: (Double, @escaping () -> Void) -> Void = { delay, f in
            Queue.mainQueue().after(delay, f)
        }
        let finish: (String?, Double) -> Void = { [weak self] error, delay in
            after(delay) {
                guard let self else { return }
                completion(error == nil, error, self.relayDebugNavState(context: context))
            }
        }
        switch what {
        case "state":
            finish(nil, 0.0)
        case "hit-test":
            // `x= y=` (window points): the view a touch there reaches, and its superviews (QA: who takes a tap).
            let x = CGFloat(Double(command["x"] as? String ?? "") ?? 0.0)
            let y = CGFloat(Double(command["y"] as? String ?? "") ?? 0.0)
            var chain: [String] = []
            if let window = self.chatListController?.view.window {
                var view = window.hitTest(CGPoint(x: x, y: y), with: nil)
                while let current = view, chain.count < 40 {
                    chain.append("\(type(of: current)) \(current.accessibilityIdentifier ?? "") \(Int(current.frame.minX)),\(Int(current.frame.minY)) \(Int(current.frame.width))x\(Int(current.frame.height))")
                    view = current.superview
                }
            }
            completion(true, nil, ["hit": chain])
        case "tab":
            let name = (command["name"] as? String ?? "").lowercased()
            finish(self.relayDebugSelectTab(name) ? nil : "no tab \(name)", 0.6)
        case "segment":
            let id = command["id"] as? String ?? ""
            guard self.relayDebugSelectTab("activity"), let activity = self.relayDebugActivity else {
                finish("no Activity tab", 0.0)
                return
            }
            finish(activity.selectSegment(id: id, animated: true) ? nil : "no segment \(id)", 0.8)
        case "team":
            guard let activity = self.relayDebugActivity else {
                finish("no Activity tab", 0.0)
                return
            }
            if command["menu"] as? String == "1" {
                activity.presentTeamMenu()
                finish(nil, 0.6)
            } else {
                let id = command["id"] as? String ?? ""
                finish(activity.selectTeam(id: id) ? nil : "no team \(id)", 0.8)
            }
        case "apps-button":
            finish(self.relayDebugSelectTab("apps") ? nil : "no Apps tab", 0.6)
        case "launcher":
            guard let tabs = self.rootTabController, let tabsImpl = self.relayDebugTabs, let apps = tabs.controllers.first(where: { $0 is RelayAppsTabController }), let frame = tabs.frameForControllerTab(controller: apps) else {
                finish("no Apps button", 0.0)
                return
            }
            // A stand-in for the button's view at its frame (the menu points at it); gone with the menu.
            let anchor = UIView(frame: frame)
            anchor.isUserInteractionEnabled = false
            tabsImpl.view.addSubview(anchor)
            after(30.0) {
                anchor.removeFromSuperview()
            }
            let bot = command["bot"] as? String
            let shown = RelayAppsLauncher.present(root: self, context: context, bot: bot, origin: RelayAppsLauncher.Origin(chatController: bot != nil ? self.relayDebugTopChat : tabs.currentController, sourceView: anchor, actionsPosition: .top), gesture: nil)
            finish(shown ? nil : "nothing to show", 1.0)
        case "launcher-dismiss":
            RelayAppsLauncher.lastMenu?.dismiss(completion: nil)
            finish(nil, 0.6)
        case "composer-apps":
            guard let chat = self.relayDebugTopChat else {
                finish("no chat on top", 0.0)
                return
            }
            guard RelayComposerApps.visibleMode != .none, let button = RelayComposerApps.visibleButton, button.window != nil else {
                finish("no Apps entry in this chat's composer", 0.0)
                return
            }
            RelayComposerApps.tapped(context, chat.presentationInterfaceState.renderedPeer?.peer.map { EnginePeer($0) }, button, chat)
            finish(nil, 1.2)
        case "open-app":
            let appId = (command["app"] as? String ?? "").lowercased()
            let chat = self.relayDebugTopChat
            let source = chat != nil ? RelayComposerApps.visibleButton : nil
            if let widget = command["widget"] as? String {
                RelayAppsOpening.openWidget(context: context, appId: appId, widget: widget, over: chat, sourceView: source, navigationController: self)
            } else {
                RelayAppsOpening.open(context: context, appId: appId, over: chat, sourceView: source, navigationController: self)
            }
            finish(nil, 1.5)
        case "card":
            let op = command["op"] as? String ?? "state"
            guard let presenter = RelayAppCardPresenter.current else {
                finish(op == "state" ? nil : "no card", 0.0)
                return
            }
            switch op {
            case "collapse":
                presenter.collapse()
                finish(nil, 0.8)
            case "fullscreen":
                finish(presenter.goFullScreen() ? nil : "card cannot go full screen now", 1.2)
            default:
                finish(nil, 0.0)
            }
        case "drawer-open":
            let host = RelayAppsDrawerRelayHost.host(context: context, rootController: self)
            finish(host.openDrawer() ? nil : "the drawer did not open (one is up, or no window)", 0.8)
        case "drawer-close":
            RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.closeDrawer(animated: true)
            finish(nil, 0.6)
        case "drawer-state":
            finish(nil, 0.0)
        case "drawer-debug":
            // Overrides for checks without the system settings: reduceMotion=1|0|default, compact=1|0|default.
            func flag(_ name: String) -> Bool?? {
                switch command[name] as? String {
                case "1": return .some(true)
                case "0": return .some(false)
                case "default": return .some(nil)
                default: return nil
                }
            }
            if let value = flag("reduceMotion") {
                RelayAppsDrawerView.debugReduceMotion = value
            }
            if let value = flag("compact") {
                RelayAppsDrawerView.debugCompactHeight = value
            }
            RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.drawer?.debugRelayout()
            finish(nil, 0.5)
        case "drawer-voiceover":
            // What VoiceOver reaches with the drawer up: the topmost modal view and the elements in it.
            func modal(_ view: UIView) -> UIView? {
                if view.isHidden || view.alpha < 0.01 { return nil }
                for subview in view.subviews.reversed() {
                    if let found = modal(subview) { return found }
                }
                return view.accessibilityViewIsModal ? view : nil
            }
            func elements(_ object: NSObject, _ out: inout [String]) {
                if out.count > 200 { return }
                if let view = object as? UIView, view.isHidden || view.alpha < 0.01 { return }
                if object.accessibilityElementsHidden { return }
                if object.isAccessibilityElement {
                    out.append((object.accessibilityLabel ?? "") + ((object.accessibilityValue).map { " [\($0)]" } ?? ""))
                    return
                }
                if let view = object as? UIView {
                    for subview in view.subviews { elements(subview, &out) }
                }
            }
            var info: [String: Any] = [:]
            if let window = self.view.window, let found = modal(window) {
                var out: [String] = []
                elements(found, &out)
                var chain: [String] = []
                var view: UIView? = found
                while let current = view, chain.count < 8 {
                    chain.append("\(type(of: current))(\(Int(current.frame.width))x\(Int(current.frame.height)), \(current.subviews.count) subviews, modal \(current.accessibilityViewIsModal), alpha \(current.alpha))")
                    view = current.superview
                }
                info = ["modal": "\(type(of: found))", "chain": chain, "count": out.count, "elements": Array(out.prefix(40))]
            }
            completion(true, nil, ["voiceover": info])
        case "drawer-accessibility":
            // VoiceOver's adjust and Close on the drawer's header, as the rotor does them.
            guard let drawer = RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.drawer else {
                finish("no drawer", 0.0)
                return
            }
            switch command["op"] as? String ?? "" {
            case "increment":
                drawer.debugAccessibility(.increment)
            case "decrement":
                drawer.debugAccessibility(.decrement)
            case "close":
                drawer.debugAccessibility(.close)
            case "escape":
                drawer.debugAccessibility(.escape)
            default:
                finish("op= increment|decrement|close|escape", 0.0)
                return
            }
            finish(nil, 0.8)
        case "drawer-detent":
            guard let drawer = RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.drawer, let detent = RelayAppsDrawerDetents.Detent(rawValue: command["value"] as? String ?? "") else {
                finish("no drawer, or value= is not half|full|closed", 0.0)
                return
            }
            finish(drawer.setDetent(detent, animated: true) ? nil : "the drawer has no \(detent.rawValue) detent", 0.7)
        case "drawer-search":
            guard let drawer = RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.drawer else {
                finish("no drawer", 0.0)
                return
            }
            let searched = drawer.search(command["q"] as? String ?? "")
            finish(searched ? nil : "no search field (\(RelayAppsDrawerModel.searchMinApps) apps needed)", 0.5)
        case "drawer-tap":
            guard let drawer = RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.drawer else {
                finish("no drawer", 0.0)
                return
            }
            let key = command["id"] as? String ?? ""
            finish(drawer.debugTap(key: key) ? nil : "no tile \(key) in the drawer", 1.5)
        case "drawer-widget-js":
            // `id=widget:<app>/<widget> code=`: JS in the drawer's live page of an interactive widget (its button's
            // rect for a real touch, its status after it); the value is the state's `drawerWidgetJs`.
            guard let drawer = RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.drawer else {
                finish("no drawer", 0.0)
                return
            }
            let key = command["id"] as? String ?? ""
            let code = command["code"] as? String ?? "return null"
            Task { @MainActor [weak self] in
                guard let self else { return }
                var error: String?
                var value: Any = NSNull()
                do {
                    let result = try await drawer.debugEvaluateWidget(key: key, code: code)
                    if let result, JSONSerialization.isValidJSONObject([result]) {
                        value = result
                    } else {
                        value = result.map { "\($0)" } ?? NSNull()
                    }
                } catch let e {
                    error = "\(e)"
                }
                var state = self.relayDebugNavState(context: context)
                state["drawerWidgetJs"] = value
                completion(error == nil, error, state)
            }
        case "drawer-card-close":
            // The card over the drawer back into its tile (the dim's tap), animated.
            guard let drawer = RelayAppsDrawerRelayHost.existing(accountId: context.account.id)?.drawer else {
                finish("no drawer", 0.0)
                return
            }
            finish(drawer.debugCollapseCard() ? nil : "no card over the drawer", 1.0)
        case "hub-open":
            guard RelayHubBridge.isAvailable() else {
                finish("the Hub has nothing to show (or the server has no hub feature)", 0.0)
                return
            }
            RelayHubBridge.open(nil)
            finish(nil, 1.0)
        case "hub-state":
            finish(nil, 0.0)
        case "home":
            // Home Screen widgets (docs/relay-home-widgets.md), setup only: `op=state` (default: the catalog writer, the
            // account's home cards, placed keys, pending taps), `op=pull` (the account's cards now), `op=reload` (every
            // widget's timeline), `op=timeline s=<seconds>` (the extension asks for its next timeline after that long,
            // also while Relay is not running; s=0 back to 30 min), `op=offline on=1|0` (the extension's client behaves
            // as offline), `op=add bot= slug=` (the «На экран «Домой»» sheet).
            let manager = RelayAppsManager.manager(accountId: context.account.id)
            let cards = RelayHomeCardsStore.store(for: manager)
            let reply: () -> Void = { [weak self] in
                guard let self else { return }
                var state = self.relayDebugNavState(context: context)
                var home = RelayHomeCatalogWriter.shared.debugState()
                home["cards"] = cards.debugState()
                state["home"] = home
                completion(true, nil, state)
            }
            switch command["op"] as? String ?? "state" {
            case "pull":
                Task { @MainActor in
                    await cards.pullNow(reason: "debug")
                    RelayHomeCatalogWriter.shared.writeNow(reason: "debug")
                    reply()
                }
            case "reload":
                RelayHomeCatalogWriter.shared.writeNow(reason: "debug")
                RelayHomeCatalogWriter.shared.reload(reason: "debug")
                reply()
            case "timeline":
                guard let seconds = Double(command["s"] as? String ?? "") ?? (command["s"] as? Double),
                      seconds.isFinite, seconds >= 0.0, let store = RelayHomeStore.shared() else {
                    completion(false, "timeline requires a shared store and a nonnegative interval", [:])
                    return
                }
                let file = store.directory.appendingPathComponent("debug-timeline")
                do {
                    if seconds > 0.0 {
                        try String(seconds).write(to: file, atomically: true, encoding: .utf8)
                    } else if FileManager.default.fileExists(atPath: file.path) {
                        try FileManager.default.removeItem(at: file)
                    }
                } catch {
                    completion(false, "could not change the widget timeline", [:])
                    return
                }
                // The timelines already given to iOS still end in 30 min: new ones now.
                RelayHomeCatalogWriter.shared.reload(reason: "debug timeline")
                var state = self.relayDebugNavState(context: context)
                state["homeTimeline"] = seconds
                completion(true, nil, state)
            case "offline":
                if let store = RelayHomeStore.shared() {
                    let flag = store.directory.appendingPathComponent("debug-offline")
                    if (command["on"] as? String ?? "1") == "1" {
                        FileManager.default.createFile(atPath: flag.path, contents: Data())
                    } else {
                        try? FileManager.default.removeItem(at: flag)
                    }
                }
                reply()
            case "age":
                // QA's simulated clock (HOME-F11): the cards' data written `h` hours older (h=0 back to now), then
                // the catalog rewritten and the widgets reloaded, so the stale footer shows without waiting hours.
                let hours = Double(command["h"] as? String ?? "") ?? (command["h"] as? Double ?? 0.0)
                let age = Int64(max(0.0, hours) * 3600.0 * 1000.0)
                // Both copies the widget reads are shifted in place by the change: `resolve` keeps the newer of the
                // two, and a card store not loaded yet (offline, just relaunched) leaves the catalog's items as they
                // were, so a compose alone did not age them (rc-3 r8/r9). Loaded stores' cards get the full age in
                // `compose`; h=0 shifts the catalog back and drops the fetched copies.
                // The age already applied is kept beside the files it shifted (`debug-age`), so a relaunch between
                // h=2 and h=0 still shifts them back.
                let ageFile = RelayHomeStore.shared()?.directory.appendingPathComponent("debug-age")
                let applied = ageFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap { Int64($0) } ?? 0
                let extra = age - applied
                RelayHomeCatalogWriter.shared.debugAgeMilliseconds = age
                if let ageFile {
                    if age > 0 {
                        try? String(age).write(to: ageFile, atomically: true, encoding: .utf8)
                    } else {
                        try? FileManager.default.removeItem(at: ageFile)
                    }
                }
                if extra != 0, let store = RelayHomeStore.shared() {
                    if let catalog = store.readCatalog() {
                        _ = store.writeCatalog(catalog.aged(byMilliseconds: extra))
                    }
                    // Every account's fetched copy on disk (the account list may not be set yet after a relaunch).
                    // Going back (h lower) deletes them instead: the extension may have written true times since the
                    // age, which a shift back would put in the future (review); its next fetch writes them again.
                    let files = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
                    for file in files where file.hasPrefix("server-") && file.hasSuffix(".json") {
                        if extra < 0 {
                            try? FileManager.default.removeItem(at: store.directory.appendingPathComponent(file))
                        } else if let account = store.readFetched(file: file)?.account {
                            store.mutateFetched(account: account) { fetched in
                                fetched = fetched?.aged(byMilliseconds: extra)
                            }
                        }
                    }
                }
                RelayHomeCatalogWriter.shared.writeNow(reason: "debug age")
                RelayHomeCatalogWriter.shared.reload(reason: "debug age")
                reply()
            case "queue-score":
                // A scoreboard tap queued as the widget queues it (`overlay.json`), without the widget: QA of the
                // app's flush (HOME-008). `key`, `side` 0|1, `delta`.
                if let store = RelayHomeStore.shared(), let key = command["key"] as? String {
                    let side = Int(command["side"] as? String ?? "") ?? (command["side"] as? Int ?? 1)
                    let delta = Int(command["delta"] as? String ?? "") ?? (command["delta"] as? Int ?? 1)
                    let op = RelayHomeOverlay.Op(opId: UUID().uuidString.lowercased(), key: key, side: side, delta: delta, at: Int64(Date().timeIntervalSince1970 * 1000.0))
                    store.mutateOverlay { $0.ops.append(op) }
                }
                reply()
            case "add":
                RelayHomeAddSheet.present(context: context, bot: command["bot"] as? String ?? "", slug: command["slug"] as? String ?? "")
                Queue.mainQueue().after(1.0) { reply() }
            default:
                reply()
            }
        case "hub-live":
            // Live Hub cards (docs/relay-hub-live.md): `op=state` (default), `op=reveal` (the reveal trigger),
            // `op=run id=<bot.slug> trigger=reveal|tap|app_change|background`, `op=background budget=<s>` (the
            // background participant, run in the foreground: its logic, not iOS's background behaviour).
            let manager = RelayAppsManager.manager(accountId: context.account.id)
            let store = RelayHubStore.store(for: manager)
            let runner = RelayHubLiveRunner.attach(manager: manager, store: store)
            let reply: ([String: Any]) -> Void = { [weak self] extra in
                guard let self else { return }
                var state = self.relayDebugNavState(context: context)
                var live = runner.debugState()
                for (key, value) in extra {
                    live[key] = value
                }
                live["hub"] = store.debugState()["widgets"]
                state["hubLive"] = live
                completion(true, nil, state)
            }
            switch command["op"] as? String ?? "state" {
            case "reveal":
                runner.revealed()
                Queue.mainQueue().after(1.0) { reply([:]) }
            case "run":
                let id = command["id"] as? String ?? ""
                guard let widget = store.widget(id) else {
                    finish("no Hub widget \(id)", 0.0)
                    return
                }
                let trigger = RelayHubLiveTrigger(rawValue: command["trigger"] as? String ?? "reveal") ?? .reveal
                Task { @MainActor in
                    let outcome = await runner.run(widget, trigger: trigger, budget: trigger == .tap ? RelayHubLive.personBudget : RelayHubLive.foregroundBudget)
                    reply(["outcome": outcome.map { ["status": $0.status.rawValue, "reason": $0.reason ?? NSNull(), "fields": $0.fields ?? NSNull(), "blockers": $0.blockers, "url": $0.url ?? NSNull()] as [String: Any] } ?? NSNull()])
                }
            case "background":
                let budget = (command["budget"] as? NSNumber)?.doubleValue ?? Double(command["budget"] as? String ?? "") ?? 25.0
                Task { @MainActor in
                    let ran = await RelayHubLiveRunner.runBackground(budget: budget)
                    reply(["background_ran": ran])
                }
            default:
                reply([:])
            }
        default:
            if what.hasPrefix("hub-"), let handler = RelayDebugNav.hubHandler, handler(what, command, { [weak self] ok, error, extra in
                guard let self else { return }
                var state = self.relayDebugNavState(context: context)
                state["hubOp"] = extra
                completion(ok, error, state)
            }) {
                return
            }
            finish("unknown nav op \(what)", 0.0)
        }
    }
}
#endif
