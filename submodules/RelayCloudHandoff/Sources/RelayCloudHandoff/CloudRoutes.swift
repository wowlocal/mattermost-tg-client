import Foundation

/// A task whose page the cloud holds (finding 6): drawn in the chip and the task list with the cloud glyph, counted for
/// its bot's permission, without a cap slot. Built from the route.
public struct CloudRemoteTask: Equatable {
    /// `<bot>/<task>`.
    public var key: String
    public var bot: String
    public var botName: String
    public var task: String
    public var title: String?
    public var site: String
    public var url: String?
    public var channel: String
    public var state: CloudRouteState
    public var tier: String?
    public var handover: CloudHandover?
    public var lastCommandAt: Int64?
    public var epoch: Int64

    /// "Vitalik · flights", or "Vitalik".
    public var label: String {
        let name = self.botName.isEmpty ? "Agent" : self.botName
        if let title = self.title, !title.isEmpty {
            return "\(name) · \(title)"
        }
        return name
    }
}

/// The person's routes as this device knows them: `GET /v2/cloud/routes` at launch and on becoming active, then every
/// `cloud_route` event. A route in state `phone` is the same as none (dropped). An event older than what is known
/// (a lower epoch) is ignored.
public struct CloudRouteTable: Equatable {
    public private(set) var routes: [String: CloudRoute] = [:]

    public init() {
    }

    /// The full list from `GET /v2/cloud/routes` (routes not in state `phone`).
    public mutating func replaceAll(_ routes: [CloudRoute]) {
        var next: [String: CloudRoute] = [:]
        for route in routes where route.state != .phone && !route.site.isEmpty {
            next[route.site] = route
        }
        self.routes = next
    }

    /// One route (an event, a commit's or unfence's answer). False when it was older than what is known.
    @discardableResult
    public mutating func apply(_ route: CloudRoute) -> Bool {
        guard !route.site.isEmpty else {
            return false
        }
        if let known = self.routes[route.site], known.epoch > route.epoch {
            return false
        }
        if route.state == .phone {
            if self.routes[route.site] == nil {
                // A phone route the table never had: nothing changes, but it is news (the phone holds it).
                return true
            }
            self.routes[route.site] = nil
        } else {
            self.routes[route.site] = route
        }
        return true
    }

    public mutating func remove(site: String) {
        self.routes[site] = nil
    }

    public func route(site: String) -> CloudRoute? {
        return self.routes[site]
    }

    public func route(for url: URL) -> CloudRoute? {
        guard let site = CloudSite.site(of: url) else {
            return nil
        }
        return self.routes[site]
    }

    /// The route that keeps this device from loading the site (the lease): any route but this phone's own.
    public func lease(site: String, deviceId: String) -> CloudRoute? {
        guard let route = self.routes[site], !route.heldBy(device: deviceId) else {
            return nil
        }
        return route
    }

    /// The tasks whose pages the cloud holds or is taking over, oldest site first.
    public func remoteTasks() -> [CloudRemoteTask] {
        var out: [CloudRemoteTask] = []
        for route in self.routes.values.sorted(by: { ($0.since ?? 0, $0.site) < ($1.since ?? 0, $1.site) }) where route.inCloud {
            for task in route.tasks {
                out.append(CloudRemoteTask(key: task.key, bot: task.bot, botName: task.botName, task: task.task, title: task.title, site: route.site, url: task.url, channel: task.channel, state: route.state, tier: route.tier, handover: task.handover, lastCommandAt: task.lastCommandAt, epoch: route.epoch))
            }
        }
        return out
    }

    public func remoteTask(key: String) -> CloudRemoteTask? {
        return self.remoteTasks().first { $0.key == key }
    }

    /// The sites in the cloud (the Settings status line).
    public var cloudSites: [String] {
        return self.routes.values.filter { $0.inCloud }.map { $0.site }.sorted()
    }
}

/// The Settings status line (docs/relay-cloud-handoff.md, "What the person sees").
public enum CloudStatusLine {
    public static func text(on: Bool, unreachable: Bool, cloudSites: [String]) -> String {
        guard on else {
            return "Off"
        }
        if unreachable {
            return "Cloud unreachable · pages stay on the phone"
        }
        if cloudSites.isEmpty {
            return "On · nothing in the cloud"
        }
        let count = cloudSites.count
        return "On · \(count) page\(count == 1 ? "" : "s") in the cloud (\(cloudSites.joined(separator: ", ")))"
    }
}

/// What the device's session tells other screens (Settings) about the hand-off, per account (Relay: the account record
/// id's int64 as text, as RelayAppsAccountKey): the status line's facts. Process-wide.
public final class CloudHandoffStatusBoard {
    public struct Status: Equatable {
        public var on: Bool
        public var unreachable: Bool
        public var cloudSites: [String]

        public init(on: Bool = false, unreachable: Bool = false, cloudSites: [String] = []) {
            self.on = on
            self.unreachable = unreachable
            self.cloudSites = cloudSites
        }

        public var line: String {
            return CloudStatusLine.text(on: self.on, unreachable: self.unreachable, cloudSites: self.cloudSites)
        }
    }

    public static let shared = CloudHandoffStatusBoard()

    private let lock = NSLock()
    private var statuses: [String: Status] = [:]
    private var observers: [UUID: (String, Status) -> Void] = [:]

    public func status(account: String) -> Status? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.statuses[account]
    }

    public func set(_ status: Status, account: String) {
        self.lock.lock()
        let changed = self.statuses[account] != status
        self.statuses[account] = status
        let observers = Array(self.observers.values)
        self.lock.unlock()
        if changed {
            for observer in observers {
                observer(account, status)
            }
        }
    }

    /// Called on every change (on the setter's thread); the token's release stops it.
    public func observe(_ observer: @escaping (String, Status) -> Void) -> CloudObservation {
        let id = UUID()
        self.lock.lock()
        self.observers[id] = observer
        self.lock.unlock()
        return CloudObservation { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.observers[id] = nil
            self.lock.unlock()
        }
    }
}

/// Stops an observation when cancelled or released.
public final class CloudObservation {
    private var stop: (() -> Void)?

    init(_ stop: @escaping () -> Void) {
        self.stop = stop
    }

    public func cancel() {
        self.stop?()
        self.stop = nil
    }

    deinit {
        self.stop?()
    }
}
