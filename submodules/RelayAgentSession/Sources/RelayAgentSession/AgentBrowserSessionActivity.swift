import Foundation
import UIKit
import RelayBrowserKit
import RelayAgentBrowser

// MARK: The Live Activity (docs/relay-live-activity.md, "Review and decisions" 1 and 4)

/// One live agent task as the Live Activity needs it: the model's task plus what the app adds from the chat.
public struct AgentActivityTask {
    public var model: RelayActivityModel.Task
    /// The task's conversation (the app reads its progress feed).
    public var channelId: String
    public var conversation: AgentBrowserCommand.Conversation?
    /// A command claimed, queued or running, a hand-over, or the person has the page: the turn is not over whatever
    /// the chat says.
    public var busy: Bool
    /// A command acts on the page now (between commands the chat's line is the freshest).
    public var executing: Bool
}

extension AgentBrowserSession {
    public enum ActivityEvent: String {
        /// Something the activity shows may have changed (every presence update, before its early returns).
        case changed
        /// Relay is about to leave the foreground: the last chance for an update the system shows at once.
        case resignActive
        /// Relay is in the background: the tasks are paused or went to the cloud (written inside the background task).
        case background
        /// Relay is active again.
        case active
    }

    /// Set by the app (RelayLiveActivityController).
    public static var activityHook: ((AgentBrowserSession, ActivityEvent) -> Void)?

    func activityChanged(_ event: ActivityEvent) {
        AgentBrowserSession.activityHook?(self, event)
    }

    /// Every live agent task (the watched one too), then the cloud's: what the activity is built from.
    public func activityTasks() -> [AgentActivityTask] {
        let background = AgentBrowserSession.applicationState() == .background
        let hiddenAt = self.activityHiddenAt
        var result: [AgentActivityTask] = []
        var seen = Set<String>()
        for task in self.orderedTasks where task.endedBy == nil && task.key != AgentTaskKey.account {
            guard task.browser != nil || task.runningCommand != nil || !task.queue.isEmpty || task.personHas else {
                continue
            }
            let phase: RelayActivityModel.Task.Phase
            var since: Date?
            if task.handOver != nil {
                phase = task.handOverConfirm != nil ? .confirm : .needsYou
                since = task.handOver?.since
            } else if task.takenOverSince != nil {
                phase = .personHasPage
                since = task.takenOverSince
            } else if self.islandWorking(task) {
                phase = .working
            } else {
                phase = .waiting
            }
            let inCloud = self.activityMoving.contains(task.key)
            let paused = background && !inCloud
            if paused, phase == .working || phase == .waiting {
                since = hiddenAt ?? since
            }
            let site = task.browser?.agentPageWebView?.url?.host ?? ""
            let message = task.handOverConfirm?.title ?? task.handOverMessage ?? ""
            let model = RelayActivityModel.Task(id: task.key.id, bot: task.botName, title: task.title ?? "", site: site, phase: phase, inCloud: inCloud, paused: paused, icon: task.stepIcon, step: task.lastStep, message: message, started: task.startedAt, stateSince: since, steps: task.steps.count, lastActivity: task.lastActivity)
            let busy = task.executing || task.runningCommand != nil || !task.queue.isEmpty || task.handOver != nil || task.personHas
            result.append(AgentActivityTask(model: model, channelId: task.channelId, conversation: inCloud ? nil : task.bot.conversation, busy: busy, executing: task.executing))
            seen.insert(task.key.id)
        }
        // The cloud's tasks (their pages run there): in the cloud, whatever Relay does.
        for remote in self.cloudRemoteStates() where !seen.contains(remote.key) {
            guard remote.attention != nil || remote.working else { continue }
            let phase: RelayActivityModel.Task.Phase = remote.attention != nil ? .needsYou : .working
            let model = RelayActivityModel.Task(id: remote.key, bot: remote.botName, title: remote.title ?? "", site: remote.site, phase: phase, inCloud: true, icon: "☁️", message: remote.attention ?? "", started: hiddenAt ?? Date(), lastActivity: hiddenAt ?? Date())
            result.append(AgentActivityTask(model: model, channelId: "", conversation: nil, busy: true, executing: remote.working))
        }
        return result
    }

    /// The language of Relay's own words in the activity: the front task's, else the chrome's.
    public func activityLanguage(task id: String?) -> AgentLanguage {
        if let task = self.task(id: id) {
            return self.language(task)
        }
        return AgentBrowserSession.chromeLanguage
    }

    /// The person opened the activity's link: the task's page (watched, or its minimized browser), else the
    /// overview (the task list without one). False when there is nothing to show.
    @discardableResult
    public func openFromActivity(task id: String) -> Bool {
        if !id.isEmpty {
            if self.openTask(id: id) {
                return true
            }
            if self.cloudPerform(.watch, key: id) {
                return true
            }
        }
        if AgentBrowserSession.showOverview?(self) == true {
            return true
        }
        return self.showList()
    }

    /// The activity's DEBUG line per task.
    public func activityDebugTasks() -> [String] {
        return self.activityTasks().map { item in
            let m = item.model
            return "\(m.id) \(m.phase.rawValue)\(m.inCloud ? " cloud" : "")\(m.paused ? " paused" : "")\(item.busy ? " busy" : "") [\(item.channelId)]"
        }
    }
}
