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

        var command: AgentBrowserCommand {
            return AgentBrowserCommand(id: self.id, action: self.action, args: [:], botUserId: self.bot, botUsername: self.botUsername, botDisplayName: self.botUsername, channelId: self.channel, deadline: Date(timeIntervalSince1970: self.deadline), contractVersion: self.contractVersion, evalAllowedSites: [])
        }
    }

    public struct PersonWait: Codable, Equatable {
        public var id: String
        public var kind: String
        public var bot: String
        public var channel: String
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
        self.pending[command.id] = Pending(id: command.id, phase: phase, deadline: command.deadline.timeIntervalSince1970, action: command.action, bot: command.botUserId, botUsername: command.botUsername, channel: command.channelId, contractVersion: command.contractVersion)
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
