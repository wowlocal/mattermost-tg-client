import Foundation
import RelayAgentBrowser
import RelayAppsCore

/// What the session keeps across launches, in the app's defaults per account: this device's id (for claims), the
/// phase of every claimed command (a relaunch reports it, `app_restarted`), and the hand-overs bots wait on (a
/// relaunch ends them, `app_lost`).
@MainActor
public final class RelayAgentBrowserStore {
    public enum Phase: String, Codable {
        case queued
        case consent
        case executing
        case delivering

        var description: String {
            switch self {
            case .queued: return "waiting to run"
            case .consent: return "waiting for the person to allow the bot"
            case .executing: return "running"
            case .delivering: return "done, while its result was being sent"
            }
        }
    }

    public struct Pending: Codable {
        public var id: String
        public var phase: Phase
        /// The device's deadline (seconds since 1970).
        public var deadline: Double
        public var action: String
        public var bot: String
        public var botUsername: String
        public var channel: String
        public var contractVersion: Int
        /// The plugin's `features` from the command (docs/relay-agent-offscreen.md); nil in entries saved before.
        public var features: [String]?
        /// The command's task (docs/relay-agent-tasks.md); nil for the default task and in entries saved before.
        public var task: String? = nil

        var command: AgentBrowserCommand {
            return AgentBrowserCommand(id: self.id, action: self.action, args: [:], botUserId: self.bot, botUsername: self.botUsername, botDisplayName: self.botUsername, channelId: self.channel, deadline: Date(timeIntervalSince1970: self.deadline), contractVersion: self.contractVersion, evalAllowedSites: [], features: self.features ?? [], task: self.task ?? "")
        }
    }

    public struct PersonWait: Codable, Equatable {
        public var id: String
        public var kind: String
        public var bot: String
        public var channel: String
        /// The plugin's `features` from the command that started it: "I can't" (`declined`) is tapped after that
        /// command has ended, so the hand-over keeps what its plugin supports. Nil in entries saved before.
        public var features: [String]?
        /// The task whose page the person has (`AgentTaskKey.id`, "<bot>/<task>"): Done, I can't, Give back and Stop
        /// end only that task's waits. Nil in entries saved before (they end with any task's).
        public var task: String?

        public init(id: String, kind: String, bot: String, channel: String, features: [String]? = nil, task: String? = nil) {
            self.id = id
            self.kind = kind
            self.bot = bot
            self.channel = channel
            self.features = features
            self.task = task
        }

        /// The plugin knows the `declined` end state.
        public var canDecline: Bool {
            return self.features?.contains("handover_declined") ?? false
        }
    }

    /// The state a hand-over is ended with after the plugin answered `status` to ending it `state`, when it must be
    /// sent again: `done` only for `declined` refused with 400 (a plugin before 0.8.2 that knows no such state); nil
    /// for every other answer (401, 403, 404 and the rest are not "unknown state", and an older server is the only
    /// reason to fall back).
    public nonisolated static func fallbackEndState(sent state: String, status: Int) -> String? {
        return state == "declined" && status == 400 ? "done" : nil
    }

    private let defaults = UserDefaults.standard
    private let pendingKey: String
    private let waitsKey: String
    public let deviceId: String
    public private(set) var pending: [String: Pending]
    public private(set) var personWaits: [String: PersonWait]

    /// `account`: Relay's is the account record id's int64 (`relayAgentBrowser.pending.<int64>`), as before the split.
    public init(account: RelayAppsAccountKey) {
        self.pendingKey = "relayAgentBrowser.pending.\(account.rawValue)"
        self.waitsKey = "relayAgentBrowser.personWaits.\(account.rawValue)"
        if let id = UserDefaults.standard.string(forKey: "relayAgentBrowser.deviceId") {
            self.deviceId = id
        } else {
            self.deviceId = "ios-" + UUID().uuidString.lowercased()
            UserDefaults.standard.set(self.deviceId, forKey: "relayAgentBrowser.deviceId")
        }
        let decoder = JSONDecoder()
        self.pending = (UserDefaults.standard.data(forKey: self.pendingKey)).flatMap { try? decoder.decode([String: Pending].self, from: $0) } ?? [:]
        self.personWaits = (UserDefaults.standard.data(forKey: self.waitsKey)).flatMap { try? decoder.decode([String: PersonWait].self, from: $0) } ?? [:]
    }

    func setPhase(_ phase: Phase, for command: AgentBrowserCommand) {
        self.pending[command.id] = Pending(id: command.id, phase: phase, deadline: command.deadline.timeIntervalSince1970, action: command.action, bot: command.botUserId, botUsername: command.botUsername, channel: command.channelId, contractVersion: command.contractVersion, features: command.features.isEmpty ? nil : command.features, task: command.task.isEmpty ? nil : command.task)
        self.save()
    }

    /// nil: the command is over on this device.
    func setPhase(_ phase: Phase?, for id: String) {
        if phase == nil, self.pending.removeValue(forKey: id) != nil {
            self.save()
        }
    }

    func takePending() -> [Pending] {
        let all = Array(self.pending.values)
        self.pending.removeAll()
        self.save()
        return all
    }

    func addPersonWait(_ wait: PersonWait) {
        self.personWaits[wait.id] = wait
        self.save()
    }

    func takePersonWaits() -> [PersonWait] {
        let all = Array(self.personWaits.values)
        if !all.isEmpty {
            self.personWaits.removeAll()
            self.save()
        }
        return all
    }

    /// The person-waits of one task (`task`: `AgentTaskKey.id`), removed. Entries without a task (saved before tasks)
    /// go with any task's.
    func takePersonWaits(task: String) -> [PersonWait] {
        let taken = self.personWaits.values.filter { $0.task == nil || $0.task == task }
        guard !taken.isEmpty else {
            return []
        }
        for wait in taken {
            self.personWaits.removeValue(forKey: wait.id)
        }
        self.save()
        return taken
    }

    /// The person-waits of one task, left in the store (cloud-first: they end once the page's return is answered, and a
    /// relaunch meanwhile still ends them as app_lost). `excluding`: waits already on their way out.
    func personWaits(task: String, excluding: Set<String>) -> [PersonWait] {
        return self.personWaits.values.filter { ($0.task == nil || $0.task == task) && !excluding.contains($0.id) }
    }

    /// One wait leaves the store (its end was sent).
    func removePersonWait(_ id: String) {
        if self.personWaits.removeValue(forKey: id) != nil {
            self.save()
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        self.defaults.set(try? encoder.encode(self.pending), forKey: self.pendingKey)
        self.defaults.set(try? encoder.encode(self.personWaits), forKey: self.waitsKey)
    }
}

/// The bots an account always allows to use the browser (Always Allow on the permission prompt), kept by the host
/// (Relay: the account's preferences, so they last across launches and go with the account when it logs out).
/// Codable by field name: Relay's saved entries from before the split decode unchanged.
public struct RelayAgentBrowserPermissions: Codable, Equatable {
    public var alwaysAllowed: [String] = []
    /// Always-allowed bots the person stopped: their next command asks again (Stop means "ask me next time").
    public var askNextTime: [String] = []

    public init(alwaysAllowed: [String] = [], askNextTime: [String] = []) {
        self.alwaysAllowed = alwaysAllowed
        self.askNextTime = askNextTime
    }
}
