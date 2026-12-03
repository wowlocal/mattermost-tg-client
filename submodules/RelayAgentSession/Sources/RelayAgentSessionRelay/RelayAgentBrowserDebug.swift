#if DEBUG
import Foundation
import UIKit
import WebKit
import SwiftSignalKit
import Display
import AccountContext
import BrowserUI
import MattermostSync
import MattermostUI
import RelayAgentBrowser
import RelayApps
import RelayAppsCore
import RelayAgentSession

// Debug remote (`tools/relay-remote.py <udid> agent-browser do=<…>`): the prompts' buttons and the bar's, through the
// same code as the taps, and the coordinator's state. do: state, allow, allow-always, deny, done, stop, forget,
// takeover, giveback, eval-once, eval-site, eval-deny, ws-reconnect (drop the WebSocket and connect again at once),
// js (run test code in the page world of the browser on top or the minimized one).
extension RelayAgentBrowserCoordinator {
    func installDebugCommands() {
        let previous = MattermostDebugChatCommands.handler
        MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
            if action == "apps", let self {
                MainActor.assumeIsolated {
                    self.runAppsDebugCommand(command, completion: completion)
                }
                return true
            }
            guard action == "agent-browser", let self else {
                return previous?(action, command, completion) ?? false
            }
            MainActor.assumeIsolated {
                self.runDebugCommand(command["do"] as? String ?? "state", command: command, completion: completion)
            }
            return true
        }
    }

    private func runDebugCommand(_ what: String, command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        Task { @MainActor in
            var error: String?
            var extra: [String: Any] = [:]
            switch what {
            // Browsing context: `browse url=` opens a page as a tapped link does; `minimize`, `maximize`,
            // `close-browser` as the person's gestures and buttons; `select text=` selects that text on the page;
            // `context` (the visits, kept pages, app, what each DM was told, the next descriptor); `clear-history` as
            // the browser's menu item.
            case "browse":
                if let context = self.context, let root = self.rootController, let url = command["url"] as? String, !url.isEmpty {
                    root.pushViewController(BrowserScreen(context: context, subject: .webPage(url: url)))
                } else {
                    error = "browse needs url="
                }
            // `frames on=1|0`: keeps the simulator drawing (a 1 pt view whose colour changes every frame). Headless
            // simulators capture screenshots and deliver AXe's touches on a display refresh, so on a screen where
            // nothing moves (a sheet, the keyboard put away) they waited minutes. Tests only.
            case "frames":
                RelayDebugFrameKeeper.shared.set(on: (command["on"] as? String ?? "1") != "0", in: self.mainWindow?.hostView.containerView)
                extra["frames"] = RelayDebugFrameKeeper.shared.isOn
            case "minimize":
                if let screen = self.rootController?.viewControllers.last as? BrowserScreen {
                    screen.relayMinimize()
                } else {
                    error = "no browser on top"
                }
            case "maximize":
                if let screen = self.minimizedBrowser() {
                    screen.relayMaximize()
                } else {
                    error = "no minimized browser"
                }
            case "close-browser":
                if let screen = self.rootController?.viewControllers.last as? BrowserScreen {
                    screen.dismiss()
                } else {
                    error = "no browser on top"
                }
            case "select":
                let text = command["text"] as? String ?? ""
                if let webView = self.liveBrowser()?.relayAgentWebView, !text.isEmpty {
                    let script = "const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT); let n; while ((n = walker.nextNode())) { const i = n.data.indexOf(text); if (i >= 0) { const r = document.createRange(); r.setStart(n, i); r.setEnd(n, i + text.length); const s = getSelection(); s.removeAllRanges(); s.addRange(r); return String(s); } } return null;"
                    let selected = try? await webView.callAsyncJavaScript(script, arguments: ["text": text], in: nil, contentWorld: .defaultClient)
                    if selected as? String == nil {
                        error = "text not found on the page"
                    }
                } else {
                    error = "select needs text= and a browser"
                }
            // `js code=<body> [which=top|minimized]`: runs `code` as the body of an async function in the page world
            // of the browser on top (or the last minimized one, e.g. the page under a sign-in popup) and returns
            // what it returns in `js` (strings as they are, anything else as its description), with the page's
            // address in `jsUrl`. Tests only (the sign-in popup checks); not the agent's `eval`.
            case "js":
                let code = command["code"] as? String ?? ""
                let screen = (command["which"] as? String) == "minimized" ? self.minimizedBrowser() : self.rootController?.viewControllers.reversed().compactMap({ $0 as? BrowserScreen }).first
                if let webView = screen?.relayAgentWebView, !code.isEmpty {
                    extra["jsUrl"] = webView.url?.absoluteString ?? ""
                    do {
                        let value = try await webView.callAsyncJavaScript(code, arguments: [:], in: nil, contentWorld: .page)
                        if let value = value as? String {
                            extra["js"] = value
                        } else {
                            extra["js"] = value.map { "\($0)" } ?? "undefined"
                        }
                    } catch {
                        extra["jsError"] = "\(error)"
                    }
                } else {
                    error = "js needs code= and a browser (which=top|minimized)"
                }
            case "context":
                break
            case "clear-history":
                self.clearBrowsingHistory()
            case "allow", "allow-always", "deny":
                if !self.session.answerConsent(what == "allow" ? .allow : (what == "allow-always" ? .always : .deny)) {
                    error = "no permission prompt"
                }
            case "done":
                if !self.session.finishHandOver() {
                    error = "the page is not handed over"
                }
            case "stop", "forget":
                self.session.stop(forget: what == "forget")
            case "takeover":
                if !self.session.takeOver() {
                    error = "cannot take over now (no browser, already taken over, or handed over)"
                }
            case "giveback":
                if !self.session.giveBackPage() {
                    error = "the person does not have the page"
                }
            case "eval-once", "eval-site", "eval-deny":
                if !self.session.answerEval(what == "eval-once" ? .once : (what == "eval-site" ? .site : .deny)) {
                    error = "no eval sheet"
                }
            case "ws-reconnect":
                let accountId = self.accountId
                Task {
                    let done = await MattermostSync.agentBrowserReconnectWebSocket(accountId: accountId)
                    await MainActor.run {
                        self.session.note(done ? "websocket: reconnect forced" : "websocket: no socket to reconnect")
                    }
                }
            case "state":
                break
            default:
                error = "unknown: \(what)"
            }
            if what == "context" || what == "clear-history" || what == "browse" || what == "minimize" || what == "maximize" || what == "close-browser" || what == "select" {
                extra["browsing"] = self.browsing.debugState()
            }
            Queue.mainQueue().after(0.3) {
                MainActor.assumeIsolated {
                    var state = self.debugState()
                    for (key, value) in extra {
                        state[key] = value
                    }
                    completion(error == nil, error, state)
                }
            }
    
        }
    }

    /// `tools/relay-remote.py <udid> apps do=<…> [app=<id>] [code=<js>]`: state (the manager's list, cache, badges,
    /// sync log, and the open app's load and console), tab (select the Apps tab), open, close, pull, reset, delete
    /// (no confirmation), js (run `code` as the body of an async function in the open app's page world).
    private func runAppsDebugCommand(_ command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        let what = command["do"] as? String ?? "state"
        let appId = (command["app"] as? String)?.lowercased() ?? ""
        let manager = self.apps
        Task { @MainActor in
            var error: String?
            var extra: [String: Any] = [:]
            switch what {
            case "state":
                break
            case "pull":
                await manager.pullNow(reason: "debug")
            case "tab":
                if let root = self.rootController {
                    root.popToRoot(animated: false)
                    if let tabs = self.rootTabController, let index = tabs.controllers.firstIndex(where: { $0 is RelayAppsTabController }) {
                        tabs.selectedIndex = index
                    } else {
                        error = "no Apps tab"
                    }
                }
            case "open":
                if let context = self.context, let root = self.rootController, manager.app(appId) != nil {
                    let screen = RelayAppScreen(context: context, appId: appId)
                    root.pushViewController(screen)
                    let report = await screen.loadReport(version: manager.app(appId)?.headVersion ?? "", timeout: 8.0)
                    extra["load"] = report
                } else {
                    error = "no app \(appId)"
                }
            case "close":
                if let screen = manager.openRelayScreens(appId: appId).first ?? (self.rootController?.viewControllers.last as? RelayAppScreen) {
                    screen.agentPageClose()
                } else {
                    error = "no open app"
                }
            case "browser-tile":
                if let tabs = self.rootTabController, let tab = tabs.controllers.first(where: { $0 is RelayAppsTabController }) as? RelayAppsTabController {
                    tab.debugOpenBrowser()
                } else {
                    error = "no Apps tab"
                }
            case "person-done", "person-stop":
                if let page = self.session.personPage {
                    page.finish(what == "person-done" ? "done" : "stopped")
                } else {
                    error = "no page shown to the person"
                }
            // relay.agent: `agent-hold on=1|0` keeps tells in the outbox (the outbox test terminates Relay before the
            // send lands), `agent-flush` sends it, `agent-cache-clear` empties the result cache; `state` has `agent`.
            case "agent-hold":
                manager.agent.holdOutbox = "\(command["on"] ?? "1")" != "0"
            case "agent-flush":
                await manager.agent.flushNow(reason: "debug")
            case "agent-cache-clear":
                manager.agent.clearCache()
            case "reset":
                await manager.resetStorage(appId)
            case "delete":
                if !(await manager.delete(appId)) {
                    error = "delete failed"
                }
            // Widgets (docs/relay-agent-browser.md, "Widgets"): `widgets` (the host: window, live, LRU, snapshots,
            // each entry's readiness and overflow; the tab's tiles with their frames), `tap app= [widget=]` (a tap
            // on the tile, with the morph), `widget-policy policy=`, `glass glass=liquid|blur|none`,
            // `widget-js app= widget= [size=] code=`, `widget-kill …` (the web process), `widget-size … size=`,
            // `widget-remove`, `widget-show`, `tab-scroll y=`, `morph-slow factor=`, `morph-state`, `rotate to=`, `scrollbench
            // [matrix=quick|full|smoke]`, `bench-state`, `renderer value=`, `renderer-choice app= widget= value=`. The
            // state's `nativeWidgets` has the Telegram-rendered ones (problem, first frame ms).
            case "widgets":
                extra["tiles"] = self.appsTab()?.debugTiles() ?? []
            // `renderer value=manifest|web|telegram` (docs/relay-telegram-widgets.md §4.2): which renderer draws the
            // widgets that have both entries; `manifest` follows the person's menu choice and then `relay.json`.
            // `renderer-choice app= widget= value=web|telegram|manifest`: the menu's switch, as the person does it.
            case "renderer":
                let value = command["value"] as? String ?? "manifest"
                if ["manifest", "web", "telegram"].contains(value) {
                    manager.setRendererOverride(value)
                } else {
                    error = "value: manifest, web or telegram"
                }
            case "renderer-choice":
                let value = command["value"] as? String ?? "manifest"
                let widget = command["widget"] as? String ?? ""
                if manager.layout.widget(appId, widget) == nil {
                    error = "no widget \(appId)/\(widget)"
                } else if ["manifest", "web", "telegram"].contains(value) {
                    manager.setWidgetRenderer(app: appId, widget: widget, renderer: value == "manifest" ? nil : value)
                } else {
                    error = "value: manifest, web or telegram"
                }
            case "tap":
                if let tab = self.appsTab() {
                    if !tab.debugOpen(appId: appId, widget: (command["widget"] as? String).flatMap { $0.isEmpty ? nil : $0 }) {
                        error = "no such tile"
                    } else {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                } else {
                    error = "no Apps tab"
                }
            case "widget-policy":
                if let policy = RelayWidgetHost.Policy(rawValue: command["policy"] as? String ?? "") {
                    manager.widgets.policy = policy
                } else {
                    error = "policy: live, snapshotWhileScrolling or snapshotOnly"
                }
            case "glass":
                if let glass = RelayTileGlass(rawValue: command["glass"] as? String ?? ""), let tab = self.appsTab() {
                    tab.debugSetGlass(glass)
                } else {
                    error = "glass: liquid, blur or none"
                }
            case "widget-js", "widget-kill", "widget-size", "widget-remove", "widget-show":
                let widget = command["widget"] as? String ?? ""
                let placedSize = manager.layout.items.compactMap { item -> RelayWidgetSize? in
                    if case let .widget(app, id, size) = item, app == appId, id == widget { return size }
                    return nil
                }.first
                let size = RelayWidgetSize(rawValue: command["size"] as? String ?? "") ?? placedSize ?? .s
                let key = RelayWidgetHost.Key(app: appId, widget: widget, size: size)
                switch what {
                case "widget-js":
                    do {
                        let value = try await manager.widgets.evaluate(key, code: command["code"] as? String ?? "return null")
                        if let value, JSONSerialization.isValidJSONObject([value]) {
                            extra["value"] = value
                        } else {
                            extra["value"] = value.map { "\($0)" } ?? NSNull()
                        }
                    } catch let e {
                        error = "\(e)"
                    }
                case "widget-kill":
                    if !manager.widgets.killProcess(key) {
                        error = "no live page for \(key)"
                    }
                case "widget-size":
                    manager.setWidgetSize(app: appId, widget: widget, size: size)
                case "widget-remove":
                    manager.removeWidget(app: appId, widget: widget)
                default:
                    manager.showWidget(app: appId, widget: widget)
                }
            case "reveal":
                if let tab = self.appsTab() {
                    if !tab.debugReveal(appId: appId, widget: (command["widget"] as? String).flatMap { $0.isEmpty ? nil : $0 }) {
                        error = "no such tile"
                    }
                } else {
                    error = "no Apps tab"
                }
            case "tab-scroll":
                if let tab = self.appsTab() {
                    tab.debugScroll(to: CGFloat(Double(command["y"] as? String ?? "0") ?? 0.0))
                } else {
                    error = "no Apps tab"
                }
            case "morph-slow":
                RelayAppMorph.slowFactor = max(0.1, min(40.0, Double(command["factor"] as? String ?? "1") ?? 1.0))
                extra["slowFactor"] = RelayAppMorph.slowFactor
            case "morph-state":
                break
            // `rotate to=portrait|landscape`: asks the scene for that orientation (the morph's rotation checks).
            case "rotate":
                if #available(iOS 16.0, *), let scene = self.mainWindow?.hostView.containerView.window?.windowScene {
                    let landscape = (command["to"] as? String ?? "portrait") == "landscape"
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait), errorHandler: nil)
                } else {
                    error = "no window scene"
                }
            case "scrollbench":
                if let tab = self.appsTab() {
                    if !tab.startBenchmark(matrix: command["matrix"] as? String ?? "quick") {
                        error = "a benchmark runs already (or the tab has not loaded)"
                    }
                } else {
                    error = "no Apps tab"
                }
            case "bench-state":
                break
            case "js":
                guard let screen = manager.openRelayScreens(appId: appId).first ?? (self.rootController?.viewControllers.last as? RelayAppScreen), let webView = screen.agentPageWebView else {
                    error = "no open app"
                    break
                }
                do {
                    let value = try await webView.callAsyncJavaScript(command["code"] as? String ?? "return null", arguments: [:], in: nil, contentWorld: .page)
                    if let value, JSONSerialization.isValidJSONObject([value]) {
                        extra["value"] = value
                    } else {
                        extra["value"] = value.map { "\($0)" } ?? NSNull()
                    }
                } catch let e {
                    error = "\(e)"
                }
            default:
                error = "unknown: \(what)"
            }
            var state = manager.debugState()
            state["personPage"] = self.session.personPage?.debugText ?? ""
            state["widgets"] = manager.widgets.debugState()
            state["nativeWidgets"] = manager.nativeWidgets.debugState()
            state["bench"] = RelayScrollBenchmark.status
            // `geometry`: where the last morph put things, in window coordinates (its rect against the tile's own);
            // `probe`: its hand-over, frame by frame (the frames with two pictures of the tile or none).
            state["morph"] = ["last": RelayAppMorph.lastMarks, "slowFactor": RelayAppMorph.slowFactor, "screen": (self.rootController?.viewControllers.last as? RelayAppScreen)?.morphDebugState ?? [:], "geometry": RelayAppMorph.lastGeometry, "probe": RelayAppMorph.lastProbe]
            for (key, value) in extra {
                state[key] = value
            }
            if let top = self.rootController?.viewControllers.last {
                state["top"] = "\(type(of: top))"
            }
            if let screen = (self.rootController?.viewControllers.last as? RelayAppScreen) {
                state["openApp"] = screen.appId
                state["shownVersion"] = screen.shownVersion ?? ""
                state["loads"] = screen.loadCount
                state["console"] = Array((screen.agentPageConsole() ?? []).suffix(40))
                state["url"] = screen.agentPageWebView?.url?.absoluteString ?? ""
            }
            completion(error == nil, error, state)
        }
    }

    /// The session's state plus Relay's navigation: the screen on top, browsers on the stack and minimized.
    private func debugState() -> [String: Any] {
        var state = self.session.debugState()
        if let top = self.rootController?.viewControllers.last {
            state["top"] = "\(type(of: top))"
        }
        if let root = self.rootController {
            state["browsersOnStack"] = root.viewControllers.filter { $0 is BrowserScreen }.count
            state["browsersMinimized"] = (root.minimizedContainer?.controllers ?? []).filter { $0 is BrowserScreen }.count
        }
        return state
    }

    /// The Apps tab of this account, if it is in the root tab bar.
    private func appsTab() -> RelayAppsTabController? {
        return self.rootTabController?.controllers.first(where: { $0 is RelayAppsTabController }) as? RelayAppsTabController
    }
}

/// Debug remote `agent-browser do=frames`: a 1 pt view, almost transparent, whose colour changes on every display
/// frame, so a headless simulator keeps refreshing (its screenshots and injected touches wait for a refresh).
@MainActor
final class RelayDebugFrameKeeper: NSObject {
    static let shared = RelayDebugFrameKeeper()
    private var view: UIView?
    private var link: CADisplayLink?
    private var flip = false

    var isOn: Bool { self.link != nil }

    func set(on: Bool, in container: UIView?) {
        if on, self.link == nil, let container {
            let view = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            view.alpha = 0.02
            container.addSubview(view)
            self.view = view
            let link = CADisplayLink(target: self, selector: #selector(self.tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !on {
            self.link?.invalidate()
            self.link = nil
            self.view?.removeFromSuperview()
            self.view = nil
        }
    }

    @objc private func tick() {
        self.flip.toggle()
        self.view?.backgroundColor = self.flip ? .black : .white
        self.view?.superview?.bringSubviewToFront(self.view!)
    }
}
#endif
