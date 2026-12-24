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
    public var root: String
    public var routeSince: Int64?
    public var state: CloudRouteState
    public var tier: String?
    public var handover: CloudHandover?
    public var choice: CloudHandover?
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

/// A cloud tab can outlive its agent turn. Keep the tab in the overview,
/// but show the activity strip only during work or a request for the person.
public struct CloudTurnActivity {
    public enum Indicator: Equatable {
        case needsPerson
        case working(until: Date)
        case finished(at: Date)
        case idle
    }

    private struct Conversation: Hashable {
        let channel: String
        let bot: String
        let root: String
    }

    private struct Progress {
        let started: Int64
        let timestamp: Int64
    }

    private var ends: [Conversation: Progress] = [:]
    private var running: [Conversation: Progress] = [:]

    public init() {}

    /// Only progress for this same turn may extend the working window.
    /// Keep a separate terminal watermark so delayed edits cannot revive it.
    @discardableResult
    public mutating func update(channel: String, bot: String, root: String, started: Int64, updated: Int64, now: Date = Date()) -> Bool {
        guard !channel.isEmpty, !bot.isEmpty, started > 0, updated >= started,
              Double(updated) / 1000 <= now.timeIntervalSince1970 + 20 else { return false }
        let key = Conversation(channel: channel, bot: bot, root: root)
        if let end = self.ends[key], end.timestamp >= started { return false }
        if let prior = self.running[key], prior.started > started || (prior.started == started && prior.timestamp >= updated) { return false }
        self.running[key] = Progress(started: started, timestamp: updated)
        if self.running.count > 64, let oldest = self.running.min(by: { $0.value.timestamp < $1.value.timestamp })?.key {
            self.running.removeValue(forKey: oldest)
        }
        return true
    }

    /// Progress timestamps and lastCommandAt are both server milliseconds.
    /// Receipt time would let a late edit hide a newer task.
    @discardableResult
    public mutating func end(channel: String, bot: String, root: String, started: Int64, finished: Int64) -> Bool {
        guard !channel.isEmpty, !bot.isEmpty, started > 0, finished >= started else { return false }
        let key = Conversation(channel: channel, bot: bot, root: root)
        if let prior = self.ends[key], prior.timestamp >= finished { return false }
        self.ends[key] = Progress(started: started, timestamp: finished)
        if let pulse = self.running[key], pulse.started <= finished {
            self.running.removeValue(forKey: key)
        }
        if self.ends.count > 64, let oldest = self.ends.min(by: { $0.value.timestamp < $1.value.timestamp })?.key {
            self.ends.removeValue(forKey: oldest)
        }
        return true
    }

    public func indicator(for task: CloudRemoteTask, now: Date, workingWindow: TimeInterval) -> Indicator {
        if task.handover != nil || task.choice != nil { return .needsPerson }
        let last = max(task.lastCommandAt ?? 0, task.routeSince ?? 0)
        guard last > 0 else { return .idle }
        let key = Conversation(channel: task.channel, bot: task.bot, root: task.root)
        if let end = self.ends[key], end.started <= last, last <= end.timestamp {
            return .finished(at: Date(timeIntervalSince1970: Double(end.timestamp) / 1000))
        }
        // Progress can be absent, for example on a cold start. A fresh
        // command lights the strip again without reopening the tab.
        let pulse = self.running[key]
        let newest = pulse.flatMap { $0.started <= last ? max(last, $0.timestamp) : nil } ?? last
        let activity = Date(timeIntervalSince1970: Double(newest) / 1000)
        let until = activity.addingTimeInterval(workingWindow)
        guard now < until, activity.timeIntervalSince(now) <= workingWindow else { return .idle }
        return .working(until: until)
    }
}

/// The person's routes as this device knows them: `GET /v2/cloud/routes` at launch and on becoming active, then every
/// `cloud_route` event. A route in state `phone` is the same as none (dropped), but its epoch is kept: an answer or an
/// event older than what is known (a lower epoch) never replaces a newer one, whichever came last.
public struct CloudRouteTable: Equatable {
    public private(set) var routes: [String: CloudRoute] = [:]
    /// The newest epoch known per site, `phone` routes included (they leave `routes`, not this).
    public private(set) var epochs: [String: Int64] = [:]
    /// When each site last changed by an event or an answer: a full list asked for before that does not undo it.
    var changedAt: [String: Date] = [:]
    /// The device a `phone` route last named, per site (an event: the routes list has no phone route).
    public private(set) var phoneHolders: [String: String] = [:]

    public init() {
    }

    /// The full list from `GET /v2/cloud/routes` (routes not in state `phone`), asked for at `requestedAt`. A listed
    /// route older than the known epoch is ignored; a site not listed is the phone's, unless it changed after the
    /// request went out (the answer is older than that change).
    public mutating func replaceAll(_ routes: [CloudRoute], requestedAt: Date = Date()) {
        var listed = Set<String>()
        for route in routes where !route.site.isEmpty {
            listed.insert(route.site)
            if let known = self.epochs[route.site], route.epoch < known {
                continue
            }
            self.epochs[route.site] = route.epoch
            if route.state == .phone {
                self.routes[route.site] = nil
                self.phoneHolders[route.site] = route.device
            } else {
                self.routes[route.site] = route
                self.phoneHolders[route.site] = nil
            }
        }
        for site in Array(self.routes.keys) where !listed.contains(site) {
            if let changed = self.changedAt[site], changed > requestedAt {
                continue
            }
            self.routes[site] = nil
        }
    }

    /// One route (an event, a commit's or unfence's answer). False when it was older than what is known.
    @discardableResult
    public mutating func apply(_ route: CloudRoute, at now: Date = Date()) -> Bool {
        guard !route.site.isEmpty else {
            return false
        }
        if let known = self.epochs[route.site], route.epoch < known {
            return false
        }
        self.epochs[route.site] = route.epoch
        self.changedAt[route.site] = now
        if route.state == .phone {
            self.phoneHolders[route.site] = route.device
        } else {
            self.phoneHolders[route.site] = nil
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

    /// The site is the phone's (an unfence answered without a route): its epoch floor stays.
    public mutating func remove(site: String, at now: Date = Date()) {
        self.routes[site] = nil
        self.changedAt[site] = now
    }

    /// The site is the phone's, and not known to be another device's phone (`deviceId`'s own, or no device named).
    public func isPhones(site: String, deviceId: String) -> Bool {
        if let route = self.routes[site] {
            return route.heldBy(device: deviceId)
        }
        let holder = self.phoneHolders[site] ?? ""
        return holder.isEmpty || holder == deviceId
    }

    /// Completing an asynchronous restore may only consume the generation it started reading.
    /// The site can go back to the cloud and arrive here again while a cookie store is still busy.
    public func ownsReturn(site: String, epoch: Int64, deviceId: String) -> Bool {
        return (self.epochs[site] ?? 0) == epoch && self.isPhones(site: site, deviceId: deviceId)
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
        for route in self.routes.values.sorted(by: { ($0.since ?? 0, $0.site) < ($1.since ?? 0, $1.site) }) where route.showsRemote {
            for task in route.tasks {
                let choice = route.state == .cloud && task.handover == nil && task.choice?.isChoice == true ? task.choice : nil
                out.append(CloudRemoteTask(key: task.key, bot: task.bot, botName: task.botName, task: task.task, title: task.title, site: route.site, url: task.url, channel: task.channel, root: task.root, routeSince: route.since, state: route.state, tier: route.tier, handover: task.handover, choice: choice, lastCommandAt: task.lastCommandAt, epoch: route.epoch))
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
/// `russian`: Telegram's interface language is Russian (Settings passes it from its strings).
public enum CloudStatusLine {
    public static func text(on: Bool, unreachable: Bool, cloudSites: [String], russian: Bool = false) -> String {
        guard on else {
            return russian ? "Выкл." : "Off"
        }
        if unreachable {
            return russian ? "Облако недоступно · страницы остаются на телефоне" : "Cloud unreachable · pages stay on the phone"
        }
        if cloudSites.isEmpty {
            return russian ? "Вкл. · в облаке ничего нет" : "On · nothing in the cloud"
        }
        let count = cloudSites.count
        if russian {
            let n10 = count % 10
            let n100 = count % 100
            let pages = n10 == 1 && n100 != 11 ? "страница" : ((2 ... 4).contains(n10) && !(12 ... 14).contains(n100) ? "страницы" : "страниц")
            return "Вкл. · в облаке \(count) \(pages) (\(cloudSites.joined(separator: ", ")))"
        }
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
