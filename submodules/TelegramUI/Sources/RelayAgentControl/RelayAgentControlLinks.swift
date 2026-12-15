import Foundation
import SwiftSignalKit
import AccountContext
import MattermostUI
import RelayBrowserKit

/// `relay://go?to=…` (docs/relay-agent-control.md, "(b)"): the same route the agent's `ui_navigate` takes, opened as a
/// tap opens it (the person tapped it, so nothing is «busy»). Navigation only. True when the URL was one.
@MainActor
func relayOpenRouteLink(context: AccountContext, url: String) -> Bool {
    guard let parsed = URL(string: url), let result = RelayRoute.parse(url: parsed) else {
        return false
    }
    guard case let .success(route) = result else {
        return true
    }
    Task { @MainActor in
        if case let .ready(_, open) = await RelayRouteExecutor.shared.resolve(context: context, route: route) {
            let _ = open()
        }
    }
    return true
}

#if DEBUG
/// Debug remote (`tools/relay-remote.py <udid> agent-control do=…`), setup only: `cmd` runs a `ui_*` command as if the
/// plugin sent it (`ui=ui_settings_set args={"id":…}`, from the default agent); `hold on=1|0` keeps toasts and
/// banners up until tapped; `mute-duration seconds=N` is what `chat.mute 2m` means; `state` the last commands, the
/// registry's size, the screen and busy().
@MainActor
func relayAgentControlDebug(context: AccountContext, command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
    let control = RelayAgentControl.shared
    switch command["do"] as? String ?? "state" {
    case "hold":
        control.holdOverlays = (command["on"] as? String ?? "1") != "0"
        completion(true, nil, ["hold": control.holdOverlays])
    case "mute-duration":
        control.debugMuteSeconds = Int32(command["seconds"] as? String ?? "120") ?? 120
        completion(true, nil, ["seconds": Int(control.debugMuteSeconds)])
    case "cmd":
        // `ui`: the ui_* action (`action` is the debug remote's own field).
        let action = command["ui"] as? String ?? ""
        var args: [String: Any] = [:]
        if let text = command["args"] as? String, let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            args = object
        }
        let bot = RelayAgentSheetHost.agentBot(context: context)
        let request = RelayAgentControlRequest(id: UUID().uuidString, action: action, args: args, botUserId: bot?.botUserId ?? "",
                                               botUsername: "", botDisplayName: bot?.title ?? "Agent", channelId: bot?.channelId ?? "",
                                               receivedAt: Date())
        Task { @MainActor in
            let result = await control.run(context: context, request: request)
            let json = (try? JSONSerialization.data(withJSONObject: result)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            completion(true, nil, ["result": json])
        }
    default:
        var state: [String: Any] = ["log": control.debugLog, "registry": RelaySettingsRegistry.entries.count,
                                    "hold": control.holdOverlays, "sheet": RelayAgentSheetHost.shared.isInFront]
        state["busy"] = RelayInterruption.shared.busy(context: context, origin: nil) ?? ""
        if let screen = (try? JSONSerialization.data(withJSONObject: RelayScreenDescriptor.describe(context: context, app: control.app))).flatMap({ String(data: $0, encoding: .utf8) }) {
            state["screen"] = screen
        }
        completion(true, nil, state)
    }
}
#endif
