import Foundation
import UIKit

/// What an app's tasks ask of the host (Relay): open a task's place, and the person's answer to automatic purchases.
@MainActor
public protocol RelayAppTaskHost: AnyObject {
    /// Shows the task: its page while it waits on the person (`needs_you`, with `page_task`), else its topic in the
    /// bot's chat (`root_id`, `channel_id`). False when neither can be shown.
    func relayAppTaskOpen(appId: String, task: [String: Any]) -> Bool
    /// Asks the person once per app whether its tasks may pay without stopping. nil: nobody could be asked.
    func relayAppTaskAskAutoConfirm(appId: String, appName: String) async -> Bool?
}

/// App tasks (docs/relay-widget-tasks.md): `relay.agent.task(spec)` and its functions, forwarded to the plugin's
/// `/v2/app-tasks` routes with the account's session. The page's `onUpdate` long-polls `task_status`.
extension RelayAppAgent {
    func task(appId: String, op: String, descriptor: [String: Any]) async -> RelayAppPage.Response {
        switch op {
        case "task":
            return await self.startTask(appId: appId, descriptor: descriptor)
        case "task_list":
            guard let response = await self.request("GET", "v2/app-tasks?app_id=\(appId)", timeout: 15.0) else {
                return self.taskNetworkFailure()
            }
            if response.status == 200, let auto = response.object["auto_confirm"] as? Bool {
                self.rememberTaskPolicy(appId: appId, auto: auto)
            }
            return self.taskAnswer(response, value: response.object["tasks"] ?? [])
        case "task_policy":
            guard let response = await self.request("GET", "v2/app-tasks/policy?app_id=\(appId)", timeout: 15.0) else {
                return self.taskNetworkFailure()
            }
            if response.status == 200, let auto = response.object["auto_confirm"] as? Bool {
                self.rememberTaskPolicy(appId: appId, auto: auto)
            }
            return self.taskAnswer(response, value: ["auto_confirm": response.object["auto_confirm"] ?? NSNull()])
        default:
            break
        }
        guard let id = descriptor["id"] as? String, !id.isEmpty, id.count <= 64, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return RelayAppNative.json(200, ["ok": false, "error": "bad_args", "detail": "the task's id is required"])
        }
        switch op {
        case "task_status":
            var path = "v2/app-tasks/\(id)"
            var timeout: TimeInterval = 15.0
            if let since = (descriptor["since"] as? NSNumber)?.intValue {
                let wait = min(20.0, max(0.0, (descriptor["wait"] as? NSNumber)?.doubleValue ?? 20.0))
                path += "?since=\(since)&wait=\(wait)"
                timeout = wait + 10.0
            }
            guard let response = await self.request("GET", path, timeout: timeout) else {
                return self.taskNetworkFailure()
            }
            return self.taskAnswer(response, value: response.object)
        case "task_cancel":
            guard let response = await self.request("POST", "v2/app-tasks/\(id)/cancel", body: [:], timeout: 15.0) else {
                return self.taskNetworkFailure()
            }
            self.note("task \(appId) \(id): cancel → \(response.status)")
            return self.taskAnswer(response, value: response.object)
        case "task_open":
            guard let response = await self.request("GET", "v2/app-tasks/\(id)", timeout: 15.0) else {
                return self.taskNetworkFailure()
            }
            guard response.status == 200 else {
                return self.taskAnswer(response, value: false)
            }
            let opened = self.taskHost?.relayAppTaskOpen(appId: appId, task: response.object) ?? false
            self.note("task \(appId) \(id): open (\(response.object["state"] as? String ?? "?")) → \(opened)")
            return RelayAppNative.json(200, ["ok": true, "value": opened])
        default:
            return RelayAppNative.json(200, ["ok": false, "error": "bad_args", "detail": "unknown task operation \(op)"])
        }
    }

    /// Starts a task. A `confirm: none` task the person has not decided on asks them once (natively), stores the
    /// answer on the server and is sent again with the same id.
    private func startTask(appId: String, descriptor: [String: Any]) async -> RelayAppPage.Response {
        guard var spec = descriptor["spec"] as? [String: Any] else {
            return RelayAppNative.json(200, ["ok": false, "error": "bad_args", "detail": "relay.agent.task(spec): spec is an object"])
        }
        // The page says whether a tap led here (navigator.userActivation): a task never starts on its own.
        if descriptor["tapped"] as? Bool == false {
            return RelayAppNative.json(200, ["ok": false, "error": "needs_tap", "detail": "relay.agent.task() starts a task only after the person tapped the page"])
        }
        spec["app_id"] = appId
        spec["id"] = UUID().uuidString.lowercased()
        guard JSONSerialization.isValidJSONObject(spec) else {
            return RelayAppNative.json(200, ["ok": false, "error": "bad_args", "detail": "the task's spec must be JSON"])
        }
        for attempt in 0 ..< 2 {
            guard let response = await self.request("POST", "v2/app-tasks", body: spec, timeout: 30.0) else {
                return self.taskNetworkFailure()
            }
            if response.status == 409, response.object["error"] as? String == "confirm_needed", attempt == 0 {
                let name = response.object["app_name"] as? String ?? self.appName(appId)
                guard let allowed = await self.taskHost?.relayAppTaskAskAutoConfirm(appId: appId, appName: name) else {
                    return RelayAppNative.json(200, ["ok": false, "error": "confirm_declined", "detail": "nobody could be asked about automatic purchases"])
                }
                guard await self.setTaskPolicy(appId: appId, auto: allowed) else {
                    return self.taskNetworkFailure()
                }
                self.note("task \(appId): automatic purchases \(allowed ? "allowed" : "declined")")
                if !allowed {
                    return RelayAppNative.json(200, ["ok": false, "error": "confirm_declined", "detail": "the person keeps asking before paying for this app; start the task with confirm: before_payment"])
                }
                continue
            }
            if response.status == 200 {
                self.note("task \(appId) \(response.object["id"] as? String ?? ""): \(response.object["state"] as? String ?? "?")\(response.object["existing"] as? Bool == true ? " (already running)" : "")")
            } else {
                self.note("task \(appId): start refused \(response.status) \(response.object["error"] ?? "")")
            }
            return self.taskAnswer(response, value: response.object)
        }
        return RelayAppNative.json(200, ["ok": false, "error": "confirm_needed", "detail": "the purchase policy was not stored"])
    }

    /// PUT the person's purchase choice for the app (also the app menu's switch). False: it did not reach the server.
    public func setTaskPolicy(appId: String, auto: Bool) async -> Bool {
        guard let response = await self.request("PUT", "v2/app-tasks/policy", body: ["app_id": appId, "auto_confirm": auto], timeout: 15.0), response.status == 200 else {
            return false
        }
        self.rememberTaskPolicy(appId: appId, auto: auto)
        return true
    }

    /// The person's purchase choice for an app as this device knows it (nil: never asked here).
    public func taskPolicy(appId: String) -> Bool? {
        return self.taskPolicies[appId]
    }

    func rememberTaskPolicy(appId: String, auto: Bool) {
        guard self.taskPolicies[appId] != auto else {
            return
        }
        self.taskPolicies[appId] = auto
        if let raw = try? JSONEncoder().encode(self.taskPolicies) {
            try? raw.write(to: self.taskPoliciesFile, options: .atomic)
        }
    }

    private func appName(_ appId: String) -> String {
        return appId
    }

    private func taskNetworkFailure() -> RelayAppPage.Response {
        return RelayAppNative.json(200, ["ok": false, "error": "network", "detail": "Relay could not reach the server"])
    }

    /// The plugin's answer as the bridge's: ok with value, or the error (an older plugin's unknown route:
    /// `unsupported`).
    private func taskAnswer(_ response: (status: Int, object: [String: Any]), value: Any) -> RelayAppPage.Response {
        if response.status == 200 {
            return RelayAppNative.json(200, ["ok": true, "value": value])
        }
        var failure = response.object
        failure["ok"] = false
        if response.status == 404, failure["detail"] as? String == "unknown route" {
            failure["error"] = "unsupported"
            failure["detail"] = "the server's Relay plugin is older and has no app tasks"
        }
        failure["error"] = failure["error"] ?? "http_\(response.status)"
        if failure["detail"] == nil, let message = failure["message"] {
            failure["detail"] = message
        }
        return RelayAppNative.json(200, failure)
    }
}

/// The app menu's "Automatic Purchases" switch (the icon's and the app screen's menus): shown once the person decided
/// for this app (the first `confirm: none` task asks), so the choice stays visible and can be changed.
@MainActor
func relayAppTaskMenu(agent: RelayAppAgent, appId: String) -> [UIMenuElement] {
    guard let auto = agent.taskPolicy(appId: appId) else {
        return []
    }
    return [RelayMenus.action(title: RelayAppsStrings.current.automaticPurchases, subtitle: auto ? RelayAppsStrings.current.tasksPayWithoutAsking : RelayAppsStrings.current.tasksStopBeforePaying, image: UIImage(systemName: "cart"), state: auto ? .on : .off) { [weak agent] in
        guard let agent else {
            return
        }
        Task { @MainActor in
            let stored = await agent.setTaskPolicy(appId: appId, auto: !auto)
            agent.note("task \(appId): automatic purchases \(!auto ? "on" : "off") from the menu → \(stored)")
        }
    }]
}
