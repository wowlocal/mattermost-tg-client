import Foundation
import UIKit
import MattermostUI
import RelayApps
import RelayAppsCore

/// Widget relevance for the coordinator's account (design §7.1 P3): the engine is made at start, so the Hub's
/// relevance provider is the engine's before the Apps tab ever shows.
extension RelayAgentBrowserCoordinator {
    func installRelevance() {
        _ = RelayAppsRelevance.relevance(for: self.apps)
    }
}

#if DEBUG
// Debug remote for widget relevance (design §7.4; `tools/relay-remote.py <udid> relevance do=<…>`):
//   state                          the engine (device, clock, timer, verdicts on both surfaces, stores, person, log)
//                                  and the Apps tab's composition (tiles, pinned, Hidden for now, its row's frame)
//   explain target= [surface=]     each rule's when (value, horizon) for a target (widget:<app>/<w>, app:<app>, hub:<id>)
//   set-now value=<ms|ISO|+3d|-2h> | reset=1    the engine's clock (time injected for the smoke)
//   event app= type= [widget=] [props=<json>] [at=<ms|+rel>]   appends to the app's log (sent to the server)
//   state-set app= key= value=<json>             the app's synced state
//   pin|unpin|show-now|show-less|end-snooze target=   the tile menu's and Hidden for now's actions
//   forget target=                 every choice about the target goes (pin, hide, Show Now, snooze, Show Less)
//   snooze target= option=hour|tomorrow|week      Hide for Now
//   hidden act=present|dismiss|showNow|alwaysShow|endSnooze [key=]   Hidden for now (the sheet, or a row's action; `act`,
//                                  since `action` names the debug command itself)
//   apply                          the tab takes the verdicts again, as when it appears
//   suggestions value=on|off       Suggestions on top
//   sync | report                  pull and push now / send the device report now
extension RelayAgentBrowserCoordinator {
    func installRelevanceDebugCommands() {
        let previous = MattermostDebugChatCommands.handler
        MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
            guard action == "relevance", let self else {
                return previous?(action, command, completion) ?? false
            }
            MainActor.assumeIsolated {
                self.runRelevanceDebugCommand(command, completion: completion)
            }
            return true
        }
    }

    private var relevanceGrid: RelayAppsGridView? {
        let tab = self.rootTabController?.controllers.first(where: { $0 is RelayAppsTabController }) as? RelayAppsTabController
        return tab?.debugCollectionView?.superview as? RelayAppsGridView
    }

    /// `1796450400000`, `2026-12-05T09:00:00+03:00`, or relative to the engine's clock: `+3d`, `-90m`, `+1h30m` is
    /// not supported (one unit).
    private static func relevanceInstant(_ text: String, now: Date) -> Date? {
        if let ms = Double(text) {
            return Date(timeIntervalSince1970: ms / 1000)
        }
        if text.hasPrefix("+") || text.hasPrefix("-"), let ms = RelevanceSpec.duration(String(text.dropFirst())) {
            return now.addingTimeInterval((text.hasPrefix("-") ? -ms : ms) / 1000)
        }
        return ISO8601DateFormatter().date(from: text)
    }

    private func runRelevanceDebugCommand(_ command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        let what = command["do"] as? String ?? "state"
        let relevance = RelayAppsRelevance.relevance(for: self.apps)
        let engine = relevance.engine
        Task { @MainActor in
            var error: String?
            var extra: [String: Any] = [:]
            let targetKey = command["target"] as? String ?? ""
            let target = RelevanceTarget(key: targetKey)
            func needTarget() -> RelevanceTarget? {
                if target == nil {
                    error = "target= is widget:<app>/<widget>, app:<app> or hub:<id> (got \(targetKey))"
                }
                return target
            }
            switch what {
            case "state":
                break
            case "explain":
                if let target = needTarget() {
                    extra["explain"] = engine.explain(target, surface: RelevanceSurface(rawValue: command["surface"] as? String ?? "apps") ?? .apps)
                }
            case "set-now":
                if (command["reset"] as? String) == "1" {
                    engine.clockOverride = nil
                } else if let value = command["value"] as? String, let date = RelayAgentBrowserCoordinator.relevanceInstant(value, now: engine.now) {
                    engine.clockOverride = date
                } else {
                    error = "set-now value=<ms | ISO 8601 | +3d | -2h> or reset=1"
                }
            case "event":
                let app = (command["app"] as? String ?? "").lowercased()
                guard !app.isEmpty, let type = command["type"] as? String, !type.isEmpty else {
                    error = "event app= type= [widget=] [props=<json>] [at=]"
                    break
                }
                var props = RelexValue.null
                if let raw = command["props"] as? String, !raw.isEmpty {
                    guard let parsed = try? RelexValue(json: Data(raw.utf8)) else {
                        error = "props= is JSON"
                        break
                    }
                    props = parsed
                }
                let at = (command["at"] as? String).flatMap { RelayAgentBrowserCoordinator.relevanceInstant($0, now: engine.now) } ?? engine.now
                do {
                    try engine.store(app: app).append(type: type, widget: command["widget"] as? String, props: props, at: (at.timeIntervalSince1970 * 1000).rounded())
                    relevance.sync(reason: "debug event", pull: false)
                } catch {
                    extra["refused"] = "\(error)"
                }
            case "state-set":
                let app = (command["app"] as? String ?? "").lowercased()
                guard !app.isEmpty, let key = command["key"] as? String, let raw = command["value"] as? String, let value = try? RelexValue(json: Data(raw.utf8)) else {
                    error = "state-set app= key= value=<json>"
                    break
                }
                do {
                    try engine.store(app: app).setState(key, value, at: (engine.now.timeIntervalSince1970 * 1000).rounded())
                    relevance.sync(reason: "debug state", pull: false)
                } catch {
                    extra["refused"] = "\(error)"
                }
            case "pin":
                if let target = needTarget() { relevance.pin(target) }
            case "unpin":
                if let target = needTarget() { relevance.unpin(target) }
            case "show-now":
                if let target = needTarget() { relevance.showNow(target) }
            case "show-less":
                if let target = needTarget() { relevance.showLess(target) }
            case "end-snooze":
                if let target = needTarget() { relevance.endSnooze(target) }
            case "forget":
                if let target = needTarget() { relevance.forget(target) }
            case "snooze":
                if let target = needTarget() {
                    relevance.snooze(target, RelevancePerson.SnoozeOption(rawValue: command["option"] as? String ?? "hour") ?? .hour)
                }
            case "hidden":
                let action = command["act"] as? String ?? "present"
                if let grid = self.relevanceGrid {
                    if !grid.debugHidden(key: command["key"] as? String ?? "", action: action) {
                        error = "no hidden tile \(command["key"] as? String ?? "") for \(action)"
                    }
                } else {
                    error = "no Apps tab"
                }
            case "apply":
                self.relevanceGrid?.debugApplyRelevance()
            case "suggestions":
                relevance.suggestionsOnTop = (command["value"] as? String ?? "on") != "off"
            case "sync":
                await relevance.syncNow(reason: "debug")
            case "report":
                await relevance.sendReport()
            default:
                error = "unknown relevance do=\(what)"
            }
            if ["pin", "unpin", "show-now", "show-less", "end-snooze", "forget", "snooze", "set-now", "event", "state-set", "suggestions"].contains(what) {
                // The tile menu's actions apply at once (the person's own action); time and events as a reappearance.
                self.relevanceGrid?.debugApplyRelevance()
            }
            extra["relevance"] = relevance.debugState()
            if let grid = self.relevanceGrid {
                extra["tab"] = grid.debugRelevance()
            }
            completion(error == nil, error, extra)
        }
    }
}
#endif
