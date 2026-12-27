#if DEBUG
import Foundation
import UIKit
import Display
import MattermostUI
import RelayApps
import RelayAppsCore

// Debug remote for the Hub (docs/relay-nav-activity-hub.md §5; `tools/relay-remote.py <udid> hub do=<…>`):
//   state                       the store (feature, rev, widgets with data and why hidden), the layout, the widget
//                               host (live views, pictures), the panel (phase, sheet, tiles with window frames and
//                               centres for AXe), the title hint's frame, the bridge
//   open | close                the chat list's inline band (scrolled to reveal) on the chat list, else the panel
//                               over the screen on top (as the launcher's Hub row) / away
//   inline-state | inline-open | inline-close | inline-menu id=   the chat list's inline band (state has `inline`)
//   pull                        GET /v1/hub now (and the config)
//   move id=                    Move to Top
//   size id= value=s|m|bot      Size ▸ Small / Wide (bot: the bot's size again)
//   remove id=                  Remove (the server, every device)
//   mute bot=|id= / unmute bot= Mute / Unmute <bot>
//   tap id=                     a tile's tap (its link; the panel closes)
//   menu id=                    the tile's long-press menu, as titles
//   hint                        a tap on the chat list's title hint
//   tab value=chats|apps        selects the tab (the pull's surfaces)
//   snapshot [bot=] [theme=]    the widgets rendered offscreen (as hub_snapshot), the PNG in Documents/relay-debug
//   relevance hide=a,b scores=id:n,id:n | reset=1   a test relevance provider (reset: the engine's again)
//   seen                        marks the Hub seen (the hint's dot goes)
//   compose | smart value=on|off | scene-state | capacity value=   relevance on the Hub (P4)
//   pin|unpin|show-less|show-now|end-snooze id= / snooze id= value=hour|tomorrow|week   the tile menu's choices
//   expand | hidden-action id= value=show-now|always-show|end-snooze                    "N more", Hidden for Now
extension RelayAgentBrowserCoordinator {
    func installHubDebugCommands() {
        let previous = MattermostDebugChatCommands.handler
        MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
            guard action == "hub", let self else {
                return previous?(action, command, completion) ?? false
            }
            MainActor.assumeIsolated {
                self.runHubDebugCommand(command, completion: completion)
            }
            return true
        }
    }

    private func runHubDebugCommand(_ command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        let what = command["do"] as? String ?? "state"
        Task { @MainActor in
            guard let host = self.hubHost else {
                completion(false, "no Hub host for this account", [:])
                return
            }
            let store = host.store
            var error: String?
            var extra: [String: Any] = [:]
            let id = (command["id"] as? String) ?? ""
            switch what {
            case "state":
                break
            case "open":
                host.open(source: nil)
                if self.inlineRevealed {
                    await self.waitForInline(open: true)
                } else if host.panel == nil {
                    error = store.isAvailable ? "the panel could not be shown (no window)" : "no Hub: the feature is off or no widget shows"
                } else {
                    await self.waitForHubPanel(host, phase: .open)
                }
            case "close":
                if host.panel != nil {
                    host.close(animated: true)
                    try? await Task.sleep(nanoseconds: 450_000_000)
                } else if self.inlineRevealed {
                    RelayHubPresenter.inline?.closeInline()
                    await self.waitForInline(open: false)
                } else {
                    error = "the Hub is not open"
                }
            case "inline-state":
                break
            case "inline-open":
                if let inline = RelayHubPresenter.inline, inline.openInline() {
                    await self.waitForInline(open: true)
                } else {
                    error = "no inline Hub on screen (the main chat list, cards to show)"
                }
            case "inline-close":
                RelayHubPresenter.inline?.closeInline()
                await self.waitForInline(open: false)
            case "inline-menu":
                if let titles = RelayHubPresenter.inline?.inlineView?.menuTitles(id) {
                    extra["menu"] = titles
                } else {
                    error = "no card \(id) in the inline Hub"
                }
            case "pull":
                await store.pullNow(reason: "debug")
            case "move":
                if store.widget(id) == nil {
                    error = "no widget \(id)"
                } else {
                    store.moveToTop(id)
                }
            case "size":
                let value = (command["value"] as? String ?? "").lowercased()
                if store.widget(id) == nil {
                    error = "no widget \(id)"
                } else if value == "bot" {
                    store.setSize(nil, for: id)
                } else if let size = RelayHubSize(rawValue: value), store.widget(id)?.sizes.contains(size) == true {
                    store.setSize(size, for: id)
                } else {
                    error = "value is one of \(store.widget(id)?.sizes.map(\.rawValue).joined(separator: ", ") ?? "") or bot"
                }
            case "remove":
                if store.widget(id) == nil {
                    error = "no widget \(id)"
                } else {
                    extra["server_ok"] = await store.remove(id)
                }
            case "mute", "unmute":
                let bot = (command["bot"] as? String) ?? store.widget(id)?.bot ?? ""
                if bot.isEmpty {
                    error = "\(what) needs bot= (or id= of one of its widgets)"
                } else {
                    extra["server_ok"] = await store.setMuted(bot: bot, muted: what == "mute")
                }
            case "tap":
                if host.panel == nil, self.inlineRevealed, let inline = RelayHubPresenter.inline?.inlineView {
                    if !inline.debugTap(id) {
                        error = "no card \(id) in the inline Hub"
                    } else {
                        try? await Task.sleep(nanoseconds: 700_000_000)
                    }
                } else if let panel = host.panel, panel.phase == .open {
                    if !panel.debugTap(id) {
                        error = "no tile \(id) in the panel"
                    } else {
                        try? await Task.sleep(nanoseconds: 700_000_000)
                    }
                } else {
                    error = "the Hub is not open"
                }
            case "menu":
                if let titles = host.panel?.menuTitles(id) ?? RelayHubPresenter.inline?.inlineView?.menuTitles(id) {
                    extra["menu"] = titles
                } else {
                    error = "no tile \(id) in an open panel"
                }
            case "hint":
                if let hint = self.findHubView("relay-hub-hint") as? UIControl, !hint.isHidden {
                    hint.sendActions(for: .touchUpInside)
                    if host.panel == nil {
                        await self.waitForInline(open: true)
                    } else {
                        await self.waitForHubPanel(host, phase: .open)
                    }
                } else {
                    error = "no title hint on screen"
                }
            case "tab":
                let value = (command["value"] as? String ?? "chats").lowercased()
                if let root = self.rootController, let tabs = self.rootTabController {
                    root.popToRoot(animated: false)
                    let index: Int?
                    if value == "apps" {
                        index = tabs.controllers.firstIndex(where: { $0 is RelayAppsTabController })
                    } else {
                        index = tabs.controllers.firstIndex(where: { String(describing: type(of: $0)).contains("ChatList") })
                    }
                    if let index {
                        tabs.selectedIndex = index
                    } else {
                        error = "no \(value) tab"
                    }
                } else {
                    error = "no tabs"
                }
            case "snapshot":
                let bot = command["bot"] as? String
                let darks: [Bool]
                switch (command["theme"] as? String ?? "both").lowercased() {
                case "light":
                    darks = [false]
                case "dark":
                    darks = [true]
                default:
                    darks = [false, true]
                }
                let widgets = store.widgets.filter { bot == nil || $0.bot == bot }
                if widgets.isEmpty {
                    error = "no widgets"
                } else {
                    let metrics = RelayHubMetrics(width: min(640.0, self.mainWindow?.hostView.containerView.bounds.width ?? UIScreen.main.bounds.width))
                    var columns: [RelaySnapshotSheet.Column] = []
                    var reports: [[String: Any]] = []
                    for dark in darks {
                        var cells: [RelaySnapshotSheet.Cell] = []
                        for widget in widgets {
                            let size = RelayHubArrangement.size(of: widget, layout: store.layout)
                            let frame = metrics.tileSize(size)
                            let shot = await store.host.offscreenSnapshot(widget, size: frame, theme: RelayAppsTheme.system(dark: dark), timeout: 4.0)
                            reports.append(shot.report)
                            cells.append(RelaySnapshotSheet.Cell(image: shot.image, size: frame, label: "\(widget.title) · \(size.rawValue.uppercased())", card: .glass(RelayHubMetrics.cornerRadius)))
                        }
                        columns.append(RelaySnapshotSheet.Column(dark: dark, cells: cells))
                    }
                    extra["widgets"] = reports
                    if let sheet = RelaySnapshotSheet.compose(columns) {
                        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("relay-debug", isDirectory: true)
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let url = folder.appendingPathComponent("hub-snapshot.png")
                        try? sheet.png.write(to: url, options: .atomic)
                        extra["png"] = url.path
                        extra["image_size"] = [Int(sheet.pixels.width), Int(sheet.pixels.height)]
                    } else {
                        error = "the sheet could not be drawn"
                    }
                }
            case "relevance":
                if (command["reset"] as? String) == "1" {
                    // Back to the account's relevance engine (RelayAppsRelevance), which this store asks.
                    store.relevance = RelayAppsRelevance.relevance(for: self.apps).provider
                    NotificationCenter.default.post(name: RelayWidgetRelevanceProviders.didChange, object: nil)
                } else {
                    let hidden = Set(((command["hide"] as? String) ?? "").split(separator: ",").map(String.init))
                    var scores: [String: Double] = [:]
                    for pair in ((command["scores"] as? String) ?? "").split(separator: ",") {
                        let parts = pair.split(separator: ":", maxSplits: 1).map(String.init)
                        if parts.count == 2, let value = Double(parts[1]) {
                            scores[parts[0]] = value
                        }
                    }
                    store.relevance = RelayDebugHubRelevance(hidden: hidden, scores: scores)
                    NotificationCenter.default.post(name: RelayWidgetRelevanceProviders.didChange, object: nil)
                }
            case "seen":
                store.markSeen()
            // Relevance on the Hub (relevance design §2.6, P4): `compose` (the panel as it would appear now: tiles with
            // section, priority, reason; more; hidden with reasons; units of the budget; the hint's bots and label;
            // the active scenes), `smart value=on|off`, `scene-state` (each bot's active scene and its slots), the
            // person's choices as the tile menu makes them (`pin|unpin|show-less|show-now|end-snooze id=`,
            // `snooze id= value=hour|tomorrow|week`), `expand` ("N more"), `hidden-action id= value=show-now|
            // always-show|end-snooze` (the Hidden for Now sheet's row), `capacity value=4|6|8|10`.
            case "compose":
                extra["compose"] = store.compose().debugJSON
            case "smart":
                let value = (command["value"] as? String ?? "").lowercased()
                if value == "on" || value == "off" {
                    if let panel = host.panel, panel.phase == .open {
                        panel.setSmart(value == "on")
                    } else {
                        store.smartHub = value == "on"
                    }
                } else {
                    extra["smart"] = store.smartHub
                }
            case "scene-state":
                let engine = RelayAppsRelevance.relevance(for: self.apps).engine
                extra["scenes"] = engine.activeScenes().mapValues { scene -> [String: Any] in
                    return ["id": scene.id, "name": scene.name, "priority": scene.priority, "until": scene.until.map { Int64($0) } ?? NSNull(), "slots": scene.slots.map { slots in slots.map { ["widget": $0.widget, "size": $0.size ?? NSNull(), "priority": $0.priority ?? NSNull()] as [String: Any] } } ?? NSNull()] as [String: Any]
                }
                extra["compose"] = store.compose().debugJSON
            case "pin", "unpin", "show-less", "show-now", "end-snooze", "snooze":
                if store.widget(id) == nil {
                    error = "no widget \(id)"
                } else if !store.hasRelevance {
                    error = "no relevance engine for this account"
                } else {
                    switch what {
                    case "pin":
                        store.setAlwaysShow(id, true)
                    case "unpin":
                        store.setAlwaysShow(id, false)
                    case "show-less":
                        store.showLess(id)
                    case "show-now":
                        store.showNow(id)
                    case "end-snooze":
                        store.endSnooze(id)
                    default:
                        if let option = RelevancePerson.SnoozeOption(rawValue: (command["value"] as? String ?? "hour").lowercased()) {
                            store.hideForNow(id, option)
                        } else {
                            error = "value is hour, tomorrow or week"
                        }
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    extra["compose"] = store.compose().debugJSON
                }
            case "expand":
                if !(host.panel?.debugExpand() ?? RelayHubPresenter.inline?.inlineView?.debugExpand() ?? false) {
                    error = "no open panel with tiles behind \"more\""
                }
            case "hidden-action":
                if !(host.panel?.debugHiddenAction(id, (command["value"] as? String ?? "").lowercased()) ?? false) {
                    error = "no hidden tile \(id) in an open panel, or value is not show-now, always-show or end-snooze"
                }
            case "capacity":
                if let value = Int(command["value"] as? String ?? ""), (1 ... 20).contains(value) {
                    store.capacity = value
                } else {
                    extra["capacity"] = store.capacity
                }
            default:
                error = "unknown hub op \(what)"
            }
            var state = host.debugState()
            if let hint = self.findHubView("relay-hub-hint"), !hint.isHidden, hint.window != nil {
                let frame = hint.convert(hint.bounds, to: nil)
                var info: [String: Any] = ["frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height], "center": ["x": frame.midX, "y": frame.midY]]
                if let titleHint = hint as? RelayHubTitleHintView {
                    // HUB-024: whether the title's own tap (the passcode lock, the re-login) has the hint yield.
                    info["yields"] = titleHint.yieldsToTitle?() ?? false
                    info["accessible"] = titleHint.isAccessibilityElement
                }
                state["hint"] = info
            } else {
                state["hint"] = NSNull()
            }
            if let label = self.findHubView("relay-hub-hint-label") as? RelayHubHintLabelView, !label.isHidden, label.window != nil {
                let frame = label.convert(label.bounds, to: nil)
                state["hint_label"] = ["text": label.text ?? "", "center": ["x": frame.midX, "y": frame.midY]] as [String: Any]
            } else {
                state["hint_label"] = NSNull()
            }
            let window = self.mainWindow?.hostView.containerView.bounds.size ?? .zero
            state["window"] = ["width": window.width, "height": window.height]
            for (key, value) in extra {
                state[key] = value
            }
            completion(error == nil, error, state)
        }
    }

    /// The chat list's inline band shows (more than a sliver).
    private var inlineRevealed: Bool {
        return (RelayHubPresenter.inline?.inlineView?.reveal ?? 0.0) > 0.5
    }

    /// Waits for the band's scroll to settle open or closed.
    private func waitForInline(open: Bool) async {
        for _ in 0 ..< 30 {
            if let view = RelayHubPresenter.inline?.inlineView {
                let full = view.contentHeight(width: view.bounds.width)
                if open ? view.reveal >= full - 1.0 : view.reveal <= 0.5 {
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    private func waitForHubPanel(_ host: RelayHubRelayHost, phase: RelayHubPanel.Phase) async {
        for _ in 0 ..< 30 {
            if host.panel?.phase == phase {
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // The live views boot after the panel settles.
        try? await Task.sleep(nanoseconds: 400_000_000)
    }

    private func findHubView(_ identifier: String) -> UIView? {
        guard let root = self.mainWindow?.hostView.containerView.window ?? self.rootController?.view.window else {
            return nil
        }
        var stack: [UIView] = [root]
        while let view = stack.popLast() {
            if view.accessibilityIdentifier == identifier {
                return view
            }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
}

/// The debug remote's relevance provider: hides some widgets, scores others.
struct RelayDebugHubRelevance: RelayWidgetRelevance {
    let hidden: Set<String>
    let scores: [String: Double]

    func relevance(of subject: RelayWidgetRelevanceSubject, now: Date) -> RelayWidgetRelevanceVerdict {
        if self.hidden.contains(subject.id) {
            return RelayWidgetRelevanceVerdict(visible: false, reason: "debug: hidden")
        }
        return RelayWidgetRelevanceVerdict(visible: true, score: self.scores[subject.id], reason: self.scores[subject.id] == nil ? nil : "debug: scored")
    }
}
#endif
