import Foundation

// The messages of docs/relay-cloud-wire.md, as the phone sends and reads them. Times are Unix ms. Decoding is lenient
// (a missing key takes its default) so a newer plugin's additions never break an older phone.

/// The plugin's paths (relative to `/plugins/org.relaychat.browser/`) and its WebSocket event.
public enum CloudPaths {
    public static let config = "v2/config"
    public static let settings = "v2/cloud/settings"
    public static let ticket = "v2/cloud/ticket"
    public static let commit = "v2/cloud/commit"
    public static let unfence = "v2/cloud/unfence"
    public static let bringBack = "v2/cloud/bringback"
    public static let stop = "v2/cloud/stop"
    /// `PUT {"device_id", "bots": [...], "tasks": [...]}`: the bots that may start new tasks without asking, and the
    /// live tasks that may go on, whenever either changes (Allow, Always Allow, Stop, forget, ask next time, a task
    /// opening or ending). The one place the name lives.
    public static let allowedBots = "v2/cloud/allowed-bots"
    /// `POST {"device_id", "site", "epoch"}`: this device took back a `pending_takeback` route (409: another did).
    public static let adopted = "v2/cloud/adopted"

    public static func routes(deviceId: String) -> String {
        return "v2/cloud/routes?device_id=" + (deviceId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? deviceId)
    }

    /// `custom_org.relaychat.browser_cloud_route`: `{"route": {…}}` on every route change.
    public static let routeEvent = "custom_org.relaychat.browser_cloud_route"
}

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        return ((try? self.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }

    func optional<T: Decodable>(_ key: Key) -> T? {
        return (try? self.decodeIfPresent(T.self, forKey: key)) ?? nil
    }
}

// MARK: Settings

/// `GET /v2/config`'s `cloud` object.
public struct CloudConfig: Codable, Equatable {
    /// Enabled, a secret and at least one tier URL.
    public var available: Bool
    /// The person passes `CloudAllowedUsers`.
    public var allowed: Bool
    /// The person is in `CloudAutoOnUsers`.
    public var autoOn: Bool
    public var tiers: [String]
    /// The parity gate: Standard may run bot commands.
    public var standardRunsCommands: Bool
    /// Cloud-first (plugin 0.22.0): new agent pages open in the cloud; `defaultOn`: on unless the person turns it off.
    public var cloudFirst: Bool
    public var defaultOn: Bool

    enum CodingKeys: String, CodingKey {
        case available, allowed, tiers
        case autoOn = "auto_on"
        case standardRunsCommands = "standard_runs_commands"
        case cloudFirst = "cloud_first"
        case defaultOn = "default_on"
    }

    public init(available: Bool = false, allowed: Bool = false, autoOn: Bool = false, tiers: [String] = [], standardRunsCommands: Bool = false, cloudFirst: Bool = false, defaultOn: Bool = false) {
        self.cloudFirst = cloudFirst
        self.defaultOn = defaultOn
        self.available = available
        self.allowed = allowed
        self.autoOn = autoOn
        self.tiers = tiers
        self.standardRunsCommands = standardRunsCommands
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.available = c.value(.available, false)
        self.allowed = c.value(.allowed, false)
        self.autoOn = c.value(.autoOn, false)
        self.tiers = c.value(.tiers, [])
        self.standardRunsCommands = c.value(.standardRunsCommands, false)
        self.cloudFirst = c.value(.cloudFirst, false)
        self.defaultOn = c.value(.defaultOn, false)
    }

    /// `GET /v2/config`'s body; nil when it has no `cloud` (a plugin before 0.16.0: the feature is not offered).
    public static func decode(configBody data: Data) -> CloudConfig? {
        struct Envelope: Decodable {
            var cloud: CloudConfig?
        }
        return (try? JSONDecoder().decode(Envelope.self, from: data))?.cloud
    }
}

public enum CloudTier: String, Codable, CaseIterable {
    case auto
    case standard
    case reliable
}

/// `GET /v2/cloud/settings`.
public struct CloudSettings: Codable, Equatable {
    public var enabled: Bool
    public var tier: CloudTier
    public var resolvedTier: CloudTier?
    public var effectiveTier: CloudTier { self.resolvedTier ?? self.tier }
    /// Sites (registrable domains) the person keeps on the phone.
    public var keptOnPhone: [String]
    public var adminOn: Bool
    public var setByPerson: Bool
    /// Cloud-first (plugin 0.22.0).
    public var cloudFirst: Bool
    public var defaultOn: Bool

    enum CodingKeys: String, CodingKey {
        case enabled, tier
        case resolvedTier = "resolved_tier"
        case keptOnPhone = "kept_on_phone"
        case adminOn = "admin_on"
        case setByPerson = "set_by_person"
        case cloudFirst = "cloud_first"
        case defaultOn = "default_on"
    }

    public init(enabled: Bool = false, tier: CloudTier = .auto, keptOnPhone: [String] = [], adminOn: Bool = false, setByPerson: Bool = false) {
        self.enabled = enabled
        self.tier = tier
        self.keptOnPhone = keptOnPhone
        self.adminOn = adminOn
        self.setByPerson = setByPerson
        self.cloudFirst = false
        self.defaultOn = false
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = c.value(.enabled, false)
        self.tier = CloudTier(rawValue: c.value(.tier, "auto")) ?? .auto
        self.resolvedTier = c.optional(.resolvedTier)
        self.keptOnPhone = c.value(.keptOnPhone, [])
        self.adminOn = c.value(.adminOn, false)
        self.setByPerson = c.value(.setByPerson, false)
        self.cloudFirst = c.value(.cloudFirst, false)
        self.defaultOn = c.value(.defaultOn, false)
    }
}

/// `PUT /v2/cloud/settings`: each field optional (nil fields are left out of the body).
public struct CloudSettingsUpdate: Encodable, Equatable {
    public var enabled: Bool?
    public var tier: CloudTier?
    public var keptOnPhone: [String]?

    enum CodingKeys: String, CodingKey {
        case enabled, tier
        case keptOnPhone = "kept_on_phone"
    }

    public init(enabled: Bool? = nil, tier: CloudTier? = nil, keptOnPhone: [String]? = nil) {
        self.enabled = enabled
        self.tier = tier
        self.keptOnPhone = keptOnPhone
    }
}

/// What the device keeps of the setting between launches (Relay: the account's preferences,
/// `applicationSpecificPreferencesKey(1002)`). The server is the source of truth; this is its last answer.
public struct CloudSettingsCache: Codable, Equatable {
    public var settings: CloudSettings
    /// nil: never read (the server's `/v2/config` had no `cloud`, or it was not reached yet).
    public var config: CloudConfig?
    /// Unix ms of the last answer.
    public var savedAt: Int64

    public init(settings: CloudSettings = CloudSettings(), config: CloudConfig? = nil, savedAt: Int64 = 0) {
        self.settings = settings
        self.config = config
        self.savedAt = savedAt
    }

    /// Stored as one JSON string: Postbox's preferences encoder has no single-value containers, so a nested enum
    /// (`CloudTier`) or optional struct would hit its `preconditionFailure()` (a crash at launch, found on the
    /// simulator 2026-12-06). The plain JSON round-trip keeps every field.
    private struct Stored: Codable {
        var settings: CloudSettings
        var config: CloudConfig?
        var savedAt: Int64
    }

    private enum StoredKeys: String, CodingKey {
        case json
    }

    /// The fields' keys (a cache written before the JSON-string form).
    enum CodingKeys: String, CodingKey {
        case settings, config, savedAt
    }

    public init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: StoredKeys.self), let json = try? c.decode(String.self, forKey: .json),
           let stored = try? JSONDecoder().decode(Stored.self, from: Data(json.utf8)) {
            self.settings = stored.settings
            self.config = stored.config
            self.savedAt = stored.savedAt
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.settings = c.value(.settings, CloudSettings())
        self.config = c.optional(.config)
        self.savedAt = c.value(.savedAt, Int64(0))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: StoredKeys.self)
        let data = try JSONEncoder().encode(Stored(settings: self.settings, config: self.config, savedAt: self.savedAt))
        try c.encode(String(decoding: data, as: UTF8.self), forKey: .json)
    }

    /// The feature runs on this device: the server offers it, the person may use it, and the setting is on.
    public var isOn: Bool {
        guard let config = self.config, config.available, config.allowed else {
            return false
        }
        return self.settings.enabled
    }

    /// Cloud-first (docs/relay-cloud-first.md): on, and the server opens new agent pages in the cloud.
    public var isCloudFirst: Bool {
        return self.isOn && (self.settings.cloudFirst || self.config?.cloudFirst == true)
    }
}

// MARK: Ticket

public struct CloudTicket: Codable, Equatable {
    public var ticket: String
    public var expiresAt: Int64
    public var serviceURL: String
    public var tier: String

    enum CodingKeys: String, CodingKey {
        case ticket, tier
        case expiresAt = "expires_at"
        case serviceURL = "service_url"
    }

    public init(ticket: String, expiresAt: Int64, serviceURL: String, tier: String) {
        self.ticket = ticket
        self.expiresAt = expiresAt
        self.serviceURL = serviceURL
        self.tier = tier
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ticket = try c.decode(String.self, forKey: .ticket)
        self.expiresAt = c.value(.expiresAt, Int64(0))
        self.serviceURL = try c.decode(String.self, forKey: .serviceURL)
        self.tier = c.value(.tier, "")
    }

    /// The ticket is valid 10 minutes; the device renews it at 8 (two minutes before it ends).
    public func renewAt() -> Date {
        return Date(timeIntervalSince1970: Double(self.expiresAt) / 1000.0 - 120.0)
    }

    /// The service URL's host is this device (the dev services on `http://127.0.0.1:8975` and `:8976`): the only place
    /// a plain scheme is allowed.
    public static func isLoopback(host: String?) -> Bool {
        guard var host = host?.lowercased() else {
            return false
        }
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// The service URL with `secure` (https/wss) or `plain` (http/ws) as its scheme: https and wss map to the secure
    /// one; http and ws only on loopback. Nil for anything else (the ticket never travels in cleartext off the device).
    func serviceComponents(secure: String, plain: String) -> URLComponents? {
        guard var components = URLComponents(string: self.serviceURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), let host = components.host, !host.isEmpty else {
            return nil
        }
        let scheme = components.scheme?.lowercased() ?? ""
        if scheme == "https" || scheme == "wss" {
            components.scheme = secure
        } else if (scheme == "http" || scheme == "ws"), CloudTicket.isLoopback(host: host) {
            components.scheme = plain
        } else {
            return nil
        }
        return components
    }

    /// `{service_url}/v1/devices/ws?ticket=…`: wss for an https or wss service; ws only for a loopback one.
    public var socketURL: URL? {
        guard var components = self.serviceComponents(secure: "wss", plain: "ws") else {
            return nil
        }
        components.path = (components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path) + "/v1/devices/ws"
        components.queryItems = [URLQueryItem(name: "ticket", value: self.ticket)]
        // A '+' in the ticket must not read as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// `{service_url}/<path>` over https (http only for a loopback service); nil otherwise.
    public func serviceURL(path: String) -> URL? {
        guard let base = self.serviceComponents(secure: "https", plain: "http")?.url else {
            return nil
        }
        return URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + path)
    }
}

public struct CloudTicketRequest: Encodable {
    public var deviceId: String

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
    }

    public init(deviceId: String) {
        self.deviceId = deviceId
    }
}

// MARK: Routes

public enum CloudRouteState: String, Codable {
    case phone
    case committed
    case moving
    case cloud
}

/// A hand-over the bot made in the cloud: drawn as the request card after Bring back.
public struct CloudHandover: Codable, Equatable {
    public var id: String
    public var message: String?
    public var index: Int?
    /// Cloud-first: the hand-over's `done_url`.
    public var doneURL: String?

    enum CodingKeys: String, CodingKey {
        case id, message, index
        case doneURL = "done_url"
    }

    public init(id: String, message: String? = nil, index: Int? = nil, doneURL: String? = nil) {
        self.id = id
        self.message = message
        self.index = index
        self.doneURL = doneURL
    }

    /// Only a plugin command ID can be used as a path component for an answer.
    public var isChoice: Bool {
        guard let message, !message.isEmpty, message.unicodeScalars.count <= 1400,
              self.index == nil, self.doneURL == nil, (8 ... 64).contains(self.id.utf8.count) else { return false }
        return self.id.utf8.allSatisfy { (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 45 || $0 == 95 }
    }
}

public struct CloudRouteTask: Codable, Equatable {
    public var bot: String
    public var botName: String
    public var task: String
    public var title: String?
    public var channel: String
    public var root: String
    public var url: String?
    public var handover: CloudHandover?
    public var choice: CloudHandover?
    public var lastCommandAt: Int64?

    enum CodingKeys: String, CodingKey {
        case bot, task, title, channel, root, url, handover, choice
        case botName = "bot_name"
        case lastCommandAt = "last_command_at"
    }

    public init(bot: String, botName: String = "", task: String, title: String? = nil, channel: String = "", root: String = "", url: String? = nil, handover: CloudHandover? = nil, lastCommandAt: Int64? = nil) {
        self.bot = bot
        self.botName = botName
        self.task = task
        self.title = title
        self.channel = channel
        self.root = root
        self.url = url
        self.handover = handover
        self.lastCommandAt = lastCommandAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.bot = c.value(.bot, "")
        self.botName = c.value(.botName, "")
        self.task = c.value(.task, "")
        self.title = c.optional(.title)
        self.channel = c.value(.channel, "")
        self.root = c.value(.root, "")
        self.url = c.optional(.url)
        self.handover = c.optional(.handover)
        self.choice = c.optional(.choice)
        self.lastCommandAt = c.optional(.lastCommandAt)
    }

    /// `<bot>/<task>`, as the session keys tasks.
    public var key: String {
        return "\(self.bot)/\(self.task)"
    }
}

/// `route:<person>:<site>`, as the plugin publishes it.
public struct CloudRoute: Codable, Equatable {
    public var site: String
    public var state: CloudRouteState
    /// `<device_id>` (phone, committed) or `cloud:<tier>` (moving, cloud).
    public var device: String
    public var epoch: Int64
    public var since: Int64?
    public var hideAt: Int64?
    public var tier: String?
    public var tasks: [CloudRouteTask]
    /// The commit's answer for a site that was not committable (its route stays `phone`).
    public var refused: String?
    /// Why the last change happened (`person`, `handover`, `task_end`, `idle`, `need`, `away`, …).
    public var reason: String?
    /// The service's failure code when a move or a cloud run ended on `phone`: `refused` (the site would not
    /// continue in the cloud: kept on the phone for 24 hours), `cloud_full`, `cloud_restarted` (transient).
    public var failed: String?
    /// A `phone` route the cloud gave back while no device of the person was there to take it (Relay closed): its
    /// state waits in the mailbox until a device takes it back and says so (`POST /v2/cloud/adopted`).
    public var pendingTakeback: Bool
    /// Cloud-first (docs/relay-cloud-first.md): the plugin committed it in the cloud-first model; `origin` is what
    /// committed it (`start`, `return`, `away`, `hide`); `seed`: a start that wants this device's cookies of the site.
    public var cloudFirst: Bool
    public var origin: String?
    public var seed: Bool
    public var returnWait: String?
    public var returnSnapshot: String?

    enum CodingKeys: String, CodingKey {
        case site, state, device, epoch, since, tier, tasks, refused, reason, failed, origin, seed
        case returnWait = "return_wait"
        case returnSnapshot = "return_snapshot"
        case hideAt = "hide_at"
        case pendingTakeback = "pending_takeback"
        case cloudFirst = "cloud_first"
    }

    public init(site: String, state: CloudRouteState, device: String = "", epoch: Int64 = 0, since: Int64? = nil, hideAt: Int64? = nil, tier: String? = nil, tasks: [CloudRouteTask] = [], refused: String? = nil, pendingTakeback: Bool = false, cloudFirst: Bool = false, origin: String? = nil, seed: Bool = false) {
        self.cloudFirst = cloudFirst
        self.origin = origin
        self.seed = seed
        self.site = site
        self.state = state
        self.device = device
        self.epoch = epoch
        self.since = since
        self.hideAt = hideAt
        self.tier = tier
        self.tasks = tasks
        self.refused = refused
        self.pendingTakeback = pendingTakeback
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.site = c.value(.site, "")
        self.state = CloudRouteState(rawValue: c.value(.state, "phone")) ?? .phone
        self.device = c.value(.device, "")
        self.epoch = c.value(.epoch, Int64(0))
        self.since = c.optional(.since)
        self.hideAt = c.optional(.hideAt)
        self.tier = c.optional(.tier)
        self.tasks = c.value(.tasks, [])
        self.refused = c.optional(.refused)
        self.reason = c.optional(.reason)
        self.failed = c.optional(.failed)
        self.pendingTakeback = c.value(.pendingTakeback, false)
        self.cloudFirst = c.value(.cloudFirst, false)
        self.origin = c.optional(.origin)
        self.seed = c.value(.seed, false)
        self.returnWait = c.optional(.returnWait)
        self.returnSnapshot = c.optional(.returnSnapshot)
    }

    /// Only the exact final read which this user action authorized may
    /// close a live phone page. Retries reuse their wait but not their snapshot.
    public func confirmsReturn(key: String, wait: String?, snapshot: String?) -> Bool {
        guard self.state == .cloud, self.tasks.contains(where: { $0.key == key }) else { return false }
        guard wait != nil || snapshot != nil else { return true }
        return self.origin == "return" && self.returnWait == wait && snapshot != nil && self.returnSnapshot == snapshot
    }

    /// Cloud-first: a start, a return or an away commit is the cloud's from the commit: the phone never un-fences it.
    public var committedToCloud: Bool {
        return self.state == .committed && self.cloudFirst && ["start", "return", "away"].contains(self.origin ?? "")
    }

    /// A give-back no device took yet that this device should take: no device named, or this one.
    public func awaitsTakeback(by deviceId: String) -> Bool {
        return self.state == .phone && self.pendingTakeback && (self.device.isEmpty || self.device == deviceId)
    }

    /// The site would not continue in the cloud (the service's `refused`): the device keeps it on the phone for a day.
    public var siteRefusedCloud: Bool {
        return self.state == .phone && self.failed == "refused"
    }

    /// The phone of `deviceId` holds the site (the same as no route).
    public func heldBy(device deviceId: String) -> Bool {
        return self.state == .phone && (self.device.isEmpty || self.device == deviceId)
    }

    /// The cloud holds the site, or is taking it over.
    public var inCloud: Bool {
        return self.state == .moving || self.state == .cloud
    }

    /// The task list shows its tasks as remote ones: in the cloud, or committed to it (cloud-first, review #15).
    public var showsRemote: Bool {
        return self.inCloud || self.committedToCloud
    }
}

/// `GET /v2/cloud/routes`, and the commit's and unfence's answers.
public struct CloudRoutesResponse: Codable, Equatable {
    public var routes: [CloudRoute]

    public init(routes: [CloudRoute]) {
        self.routes = routes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // An invalid envelope is not evidence that the site returned to this device.
        struct Identity: Decodable {
            let site: String
            let state: CloudRouteState
            let epoch: Int64
        }
        let identities = try c.decode([Identity].self, forKey: .routes)
        guard identities.allSatisfy({ !$0.site.isEmpty && $0.epoch >= 0 }) else {
            throw DecodingError.dataCorruptedError(forKey: .routes, in: c, debugDescription: "Invalid cloud route")
        }
        self.routes = try c.decode([CloudRoute].self, forKey: .routes)
    }
}

/// The `cloud_route` event's data, and `POST /v2/cloud/bringback`'s 202.
public struct CloudRouteEnvelope: Codable, Equatable {
    public var route: CloudRoute

    public init(route: CloudRoute) {
        self.route = route
    }
}

// MARK: Hide and open

/// What the bot's code may do without asking, as the phone decided it: a trusted bot (Always Allow, not stopped) or
/// origins the person allowed for this bot. The cloud runs `eval` only within it; anything else is `needs_person`.
public struct CloudEvalGrant: Codable, Equatable {
    public var trusted: Bool
    public var origins: [String]

    public init(trusted: Bool = false, origins: [String] = []) {
        self.trusted = trusted
        self.origins = origins
    }
}

public struct CloudCommitTask: Codable, Equatable {
    public var bot: String
    public var task: String
    public var title: String
    public var url: String
    public var eval: CloudEvalGrant?
    /// Cloud-first: what the person did before an immediate commit, for the agent's first cloud result.
    public var note: String?

    public init(bot: String, task: String, title: String, url: String, eval: CloudEvalGrant? = nil, note: String? = nil) {
        self.bot = bot
        self.task = task
        self.title = title
        self.url = url
        self.eval = eval
        self.note = note
    }
}

public struct CloudCommitSite: Codable, Equatable {
    public var site: String
    public var tasks: [CloudCommitTask]

    public init(site: String, tasks: [CloudCommitTask]) {
        self.site = site
        self.tasks = tasks
    }
}

/// A command still running at the commit: the plugin answers it `app_backgrounded` with its phase.
public struct CloudInterrupted: Codable, Equatable {
    public enum Phase: String, Codable {
        case executing
        case delivering
    }

    public var id: String
    public var phase: Phase

    public init(id: String, phase: Phase) {
        self.id = id
        self.phase = phase
    }
}

/// `POST /v2/cloud/commit`.
public struct CloudCommitRequest: Codable, Equatable {
    public var deviceId: String
    public var hideAt: Int64
    public var sites: [CloudCommitSite]
    public var interrupted: [CloudInterrupted]
    /// Claimed by this device, not started: the plugin re-targets them.
    public var released: [String]
    /// The bots that may start new tasks without asking (CloudAllowedBots); the plugin answers a new task of any other
    /// bot `needs_person`.
    public var allowedBots: [String]
    /// The live tasks (`<bot>/<task>`, here or in the cloud) whose commands may go on, whatever their bot's mark.
    public var continueTasks: [String]
    /// Cloud-first: the person's part is over and the page returns now (no 10 s wait).
    public var immediate: Bool
    /// A failed return must not publish the waiting commands to a phone.
    public var requireCloud: Bool?
    public var returnWait: String?
    public var returnSnapshot: String?
    /// The device's page report (CloudPageReport), with the commit.
    public var pages: [CloudReportedPage]?
    public var visibleSites: [String]?
    public var features: [String]?

    enum CodingKeys: String, CodingKey {
        case sites, interrupted, released, immediate, pages, features
        case requireCloud = "require_cloud"
        case returnWait = "return_wait"
        case returnSnapshot = "return_snapshot"
        case deviceId = "device_id"
        case hideAt = "hide_at"
        case allowedBots = "allowed_bots"
        case continueTasks = "continue_tasks"
        case visibleSites = "visible_sites"
    }

    public init(deviceId: String, hideAt: Int64, sites: [CloudCommitSite], interrupted: [CloudInterrupted] = [], released: [String] = [], allowedBots: [String] = [], continueTasks: [String] = [], immediate: Bool = false, report: CloudPageReport? = nil) {
        self.deviceId = deviceId
        self.hideAt = hideAt
        self.sites = sites
        self.interrupted = interrupted
        self.released = released
        self.allowedBots = allowedBots
        self.continueTasks = continueTasks
        self.immediate = immediate
        self.pages = report?.pages
        self.visibleSites = report?.visibleSites
        self.features = report?.features
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceId = c.value(.deviceId, "")
        self.hideAt = c.value(.hideAt, Int64(0))
        self.sites = c.value(.sites, [])
        self.interrupted = c.value(.interrupted, [])
        self.released = c.value(.released, [])
        self.allowedBots = c.value(.allowedBots, [])
        self.continueTasks = c.value(.continueTasks, [])
        self.immediate = c.value(.immediate, false)
        self.requireCloud = c.optional(.requireCloud)
        self.returnWait = c.optional(.returnWait)
        self.returnSnapshot = c.optional(.returnSnapshot)
        self.pages = c.optional(.pages)
        self.visibleSites = c.optional(.visibleSites)
        self.features = c.optional(.features)
    }
}

/// `PUT /v2/cloud/allowed-bots` (CloudPaths.allowedBots): either list changed.
public struct CloudAllowedBotsRequest: Codable, Equatable {
    public var deviceId: String
    public var bots: [String]
    /// `continue_tasks`'s list: the live tasks that may go on.
    public var tasks: [String]
    /// The device's page report (cloud-first): its task pages and their sites, the site of the person's own page on
    /// screen, and what this build knows (`cloud_first`).
    public var pages: [CloudReportedPage]?
    public var visibleSites: [String]?
    public var features: [String]?
    /// The eval grant of each allowed bot (cloud-first: a task that starts in the cloud runs code as here).
    public var grants: [String: CloudEvalGrant]?

    enum CodingKeys: String, CodingKey {
        case bots, tasks, pages, features, grants
        case deviceId = "device_id"
        case visibleSites = "visible_sites"
    }

    public init(deviceId: String, bots: [String], tasks: [String] = [], report: CloudPageReport? = nil) {
        self.deviceId = deviceId
        self.bots = bots
        self.tasks = tasks
        self.pages = report?.pages
        self.visibleSites = report?.visibleSites
        self.features = report?.features
        self.grants = report.flatMap { $0.grants.isEmpty ? nil : $0.grants }
    }
}

/// One task page on this device and the site it is on.
public struct CloudReportedPage: Codable, Equatable, Hashable {
    public var bot: String
    public var task: String
    public var site: String

    public init(bot: String, task: String, site: String) {
        self.bot = bot
        self.task = task
        self.site = site
    }
}

/// What the device tells the plugin of its pages (docs/relay-cloud-first.md, review #2, #7, #10): the truth of "a
/// task's page is on a phone", the sites a cloud-first start must leave to the phone, and that this build knows
/// cloud-first. Sorted, so a change is a change of the set.
public struct CloudPageReport: Equatable {
    public static let features = ["cloud_first", "cloud_take_back", "handover_done_url", "cloud_choice"]
    public var pages: [CloudReportedPage]
    public var visibleSites: [String]
    public var features: [String]
    /// The allowed bots' eval grants (Always Allow for code, site grants), for tasks that start in the cloud.
    public var grants: [String: CloudEvalGrant]

    public init(pages: [CloudReportedPage], visibleSites: [String], features: [String] = CloudPageReport.features, grants: [String: CloudEvalGrant] = [:]) {
        self.pages = Array(Set(pages)).sorted { ($0.bot, $0.task, $0.site) < ($1.bot, $1.task, $1.site) }
        self.visibleSites = Array(Set(visibleSites.filter { !$0.isEmpty })).sorted()
        self.features = features
        self.grants = grants
    }
}

/// `POST /v1/seed/{site}` (cloud-first): this device's cookies of a site the plugin started in the cloud, and the jar
/// generation of the last mailbox it applied for the site (the service's jar rule).
public struct CloudSeedRequest: Codable, Equatable {
    public var epoch: Int64
    public var cookies: [CloudJSON]
    public var appliedGen: Int64
    /// The same optional presentation settings as a phone page's first sync, before any site is opened.
    public var deviceProfile: CloudJSON?

    enum CodingKeys: String, CodingKey {
        case epoch, cookies, deviceProfile
        case appliedGen = "applied_gen"
    }

    public init(epoch: Int64, cookies: [CloudJSON], appliedGen: Int64, deviceProfile: CloudJSON? = nil) {
        self.epoch = epoch
        self.cookies = cookies
        self.appliedGen = appliedGen
        self.deviceProfile = deviceProfile
    }
}

/// `done_url` of a hand-over (cloud-first): the page the person should end on, as a prefix or with `*` (any run of
/// characters). A bare `*` (or empty) never matches: it would end every hand-over at once.
public enum CloudDoneURL {
    /// A pattern names a page: http(s), with a host that has a letter or digit and a dot (or is localhost), not a bare
    /// wildcard (`https://*`, `http*` match nothing; review 2, #16).
    public static func isValid(_ pattern: String) -> Bool {
        let p = pattern.lowercased()
        let rest: Substring
        if p.hasPrefix("https://") {
            rest = p.dropFirst(8)
        } else if p.hasPrefix("http://") {
            rest = p.dropFirst(7)
        } else {
            return false
        }
        var host = rest.prefix { !"/?#".contains($0) }
        if let colon = host.firstIndex(of: ":") {
            host = host[..<colon]
        }
        let named = host.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard named.contains(where: { $0.isLetter || $0.isNumber }) else {
            return false
        }
        return named.contains(".") || named == "localhost"
    }

    /// The text after a matched prefix starts a new part of the address (or the prefix ends in `/`).
    static func atBoundary(_ prefix: Substring, _ rest: Substring) -> Bool {
        guard let next = rest.first else {
            return true
        }
        return prefix.hasSuffix("/") || "/?#:".contains(next)
    }

    public static func matches(_ pattern: String?, url: URL?) -> Bool {
        guard let pattern = pattern?.trimmingCharacters(in: .whitespacesAndNewlines), !pattern.isEmpty, let url else {
            return false
        }
        guard CloudDoneURL.isValid(pattern), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return false
        }
        let text = url.absoluteString
        if !pattern.contains("*") {
            return text.hasPrefix(pattern) && CloudDoneURL.atBoundary(Substring(pattern), Substring(text).dropFirst(pattern.count))
        }
        // A glob: the parts in order, the first at the start; a pattern ending without * may also be followed by more
        // of the URL (a prefix).
        let parts = pattern.components(separatedBy: "*")
        var rest = Substring(text)
        for (i, part) in parts.enumerated() where !part.isEmpty {
            if i == 0 {
                guard rest.hasPrefix(part) else { return false }
                rest = rest.dropFirst(part.count)
            } else {
                guard let r = rest.range(of: part) else { return false }
                rest = rest[r.upperBound...]
            }
        }
        // a pattern that ends with text (not *): that text ends at a boundary
        if let last = parts.last, !last.isEmpty {
            return CloudDoneURL.atBoundary(Substring(last), rest)
        }
        return true
    }
}

/// What the plugin was last told of the person's consent: the bots that may start new tasks, and the tasks that may
/// go on.
public struct CloudConsent: Equatable {
    public var bots: [String]
    public var tasks: [String]

    public init(bots: [String], tasks: [String]) {
        self.bots = bots
        self.tasks = tasks
    }
}

/// The person's consent as the session holds it (no new rule, no new question):
/// - `bots`: the bots that may start new tasks without asking: allowed in this session or Always Allow, and neither
///   stopped (Stop with the bot's other tasks going on) nor marked to ask next time;
/// - `tasks`: every live task (`<bot>/<task>`) on the phone or in the cloud, whose commands go on whatever its bot's
///   mark (Stop ends one task; the bot's others go on, as on the phone).
/// A bot is never allowed because of a task alone. Both sorted, so a change is a change of the set.
public enum CloudAllowedBots {
    /// A one-session grant follows a live task, including while its page is
    /// returning to a phone. An empty give-back only has a cookie jar to apply.
    public static func endedSessions(previous: Set<String>, current: Set<String>, returning: Set<String>) -> Set<String> {
        return previous.subtracting(current).subtracting(returning)
    }

    public static func bots(allowedThisSession: Set<String>, alwaysAllowed: [String], askNextTime: [String], stopped: Set<String>) -> [String] {
        let ask = Set(askNextTime)
        return allowedThisSession.union(alwaysAllowed).filter { !$0.isEmpty && !ask.contains($0) && !stopped.contains($0) }.sorted()
    }

    /// The live task keys, phone and cloud together (a key with no bot is left out).
    public static func tasks(phone: [String], cloud: [String]) -> [String] {
        return Set(phone).union(cloud).filter { !$0.isEmpty && !$0.hasPrefix("/") }.sorted()
    }
}

/// `POST /v2/cloud/adopted` (CloudPaths.adopted).
public struct CloudAdoptedRequest: Codable, Equatable {
    public var deviceId: String
    public var site: String
    public var epoch: Int64

    enum CodingKeys: String, CodingKey {
        case site, epoch
        case deviceId = "device_id"
    }

    public init(deviceId: String, site: String, epoch: Int64) {
        self.deviceId = deviceId
        self.site = site
        self.epoch = epoch
    }
}

/// `POST /v2/cloud/unfence`.
public struct CloudUnfenceRequest: Codable, Equatable {
    public var deviceId: String
    public var sites: [String]

    enum CodingKeys: String, CodingKey {
        case sites
        case deviceId = "device_id"
    }

    public init(deviceId: String, sites: [String]) {
        self.deviceId = deviceId
        self.sites = sites
    }
}

public enum CloudBringBackReason: String, Codable {
    case person
    case handover
    case taskEnd = "task_end"
    case idle
}

/// `POST /v2/cloud/bringback`.
public struct CloudBringBackRequest: Codable, Equatable {
    public var deviceId: String
    public var site: String
    public var reason: CloudBringBackReason

    enum CodingKeys: String, CodingKey {
        case site, reason
        case deviceId = "device_id"
    }

    public init(deviceId: String, site: String, reason: CloudBringBackReason) {
        self.deviceId = deviceId
        self.site = site
        self.reason = reason
    }
}

/// `POST /v2/cloud/stop`.
public struct CloudStopRequest: Codable, Equatable {
    public var bot: String
    public var task: String

    public init(bot: String, task: String) {
        self.bot = bot
        self.task = task
    }
}

// MARK: Device ↔ service socket

/// The app's state in the heartbeat.
public enum CloudAppState: String, Codable {
    case active
    case inactive
    case background
}

/// What the device sends on `{service_url}/v1/devices/ws`.
public enum CloudSocketOutgoing: Equatable {
    case hello(deviceId: String)
    case heartbeat(CloudAppState)
    /// `page` is `<bot>/<task>`; `base` is nil for a full sync.
    case sync(site: String, page: String, seq: Int, base: Int?, full: Bool, delta: CloudJSON)

    /// The text frame.
    public func encoded() -> String {
        var object: [String: Any]
        switch self {
        case let .hello(deviceId):
            object = ["t": "hello", "device_id": deviceId]
        case let .heartbeat(state):
            object = ["t": "hb", "state": state.rawValue]
        case let .sync(site, page, seq, base, full, delta):
            object = ["t": "sync", "site": site, "page": page, "seq": seq, "base": base.map { $0 as Any } ?? NSNull(), "full": full, "d": delta.any]
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

/// What the service sends: `synced`, `need_full`, `over_budget`.
public struct CloudSocketIncoming: Codable, Equatable {
    public enum Kind: String {
        case synced
        case syncedPart = "synced_part"
        case needFull = "need_full"
        case overBudget = "over_budget"
    }

    public var t: String
    public var site: String?
    public var page: String?
    public var seq: Int?
    public var detail: String?
    public var received: Int?
    public var returnSnapshot: String?

    enum CodingKeys: String, CodingKey {
        case t, site, page, seq, detail, received
        case returnSnapshot = "return_snapshot"
    }

    public init(t: String, site: String? = nil, page: String? = nil, seq: Int? = nil, detail: String? = nil) {
        self.t = t
        self.site = site
        self.page = page
        self.seq = seq
        self.detail = detail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.t = c.value(.t, "")
        self.site = c.optional(.site)
        self.page = c.optional(.page)
        self.seq = c.optional(.seq)
        self.received = c.optional(.received)
        self.returnSnapshot = c.optional(.returnSnapshot)
        // `detail` may be any JSON: kept as text.
        if let text: String = c.optional(.detail) {
            self.detail = text
        } else if let any: CloudJSON = c.optional(.detail) {
            self.detail = CloudJSON.canonicalString(any.any)
        } else {
            self.detail = nil
        }
    }

    public var kind: Kind? {
        return Kind(rawValue: self.t)
    }

    public static func decode(_ text: String) -> CloudSocketIncoming? {
        return try? JSONDecoder().decode(CloudSocketIncoming.self, from: Data(text.utf8))
    }
}

// MARK: Mailbox

/// `GET {service_url}/v1/mailbox/{site}`: the final state bundle (the prototype's export).
public struct CloudMailbox: Codable, Equatable {
    public struct Page: Codable, Equatable {
        public var bot: String
        public var task: String
        public var url: String?
        public var pageState: CloudJSON?
        public var sessionStorage: [String: String]?
        /// The task ended in the cloud (the bot closed it, Stop): its state is in the bundle, its page is never reopened.
        public var ended: Bool

        public init(bot: String, task: String, url: String? = nil, pageState: CloudJSON? = nil, ended: Bool = false) {
            self.bot = bot
            self.task = task
            self.url = url
            self.pageState = pageState
            self.ended = ended
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.bot = c.value(.bot, "")
            self.task = c.value(.task, "")
            self.url = c.optional(.url)
            self.pageState = c.optional(.pageState)
            self.sessionStorage = c.optional(.sessionStorage)
            self.ended = c.value(.ended, false)
        }
    }

    public var site: String
    public var epoch: Int64
    public var url: String?
    public var pages: [Page]
    /// Encoded cookies (CloudCookieCodec's dictionaries).
    public var cookies: [CloudJSON]
    public var deleted: [CloudJSON]
    /// origin → `{localStorage, sessionStorage, indexedDB, cacheStorage, …}` (transfer.js `dump`).
    public var origins: [String: CloudJSON]
    public var hosts: [String]
    /// The jar generation of this give-back (cloud-first: the seed says which one this device applied).
    public var gen: Int64
    /// Another registrable domain the cloud's page was on (an identity provider, a payment page): its cookies are in
    /// the bundle too and pass the import filter (docs/relay-cloud-first.md, review #11).
    public var extraSites: [String]

    enum CodingKeys: String, CodingKey {
        case site, epoch, url, pages, cookies, deleted, origins, hosts, gen
        case extraSites = "extra_sites"
    }

    public init(site: String, epoch: Int64, url: String? = nil, pages: [Page] = [], cookies: [CloudJSON] = [], deleted: [CloudJSON] = [], origins: [String: CloudJSON] = [:], hosts: [String] = [], gen: Int64 = 0, extraSites: [String] = []) {
        self.gen = gen
        self.extraSites = extraSites
        self.site = site
        self.epoch = epoch
        self.url = url
        self.pages = pages
        self.cookies = cookies
        self.deleted = deleted
        self.origins = origins
        self.hosts = hosts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.site = c.value(.site, "")
        self.epoch = c.value(.epoch, Int64(0))
        self.url = c.optional(.url)
        self.pages = c.value(.pages, [])
        self.cookies = c.value(.cookies, [])
        self.deleted = c.value(.deleted, [])
        self.origins = c.value(.origins, [:])
        self.hosts = c.value(.hosts, [])
        self.gen = c.value(.gen, Int64(0))
        self.extraSites = c.value(.extraSites, [])
    }

    /// The import filter's sites for this bundle: the route's and the extra ones.
    public func filterSites(_ site: String) -> Set<String> {
        // a public suffix (github.io) is never a site to take cookies for (review 2, #18)
        return Set([site] + self.extraSites.filter { !$0.isEmpty && !CloudSite.isPublicSuffix($0) })
    }

    /// The entry of one task's page, if the cloud had one.
    public func page(bot: String, task: String) -> Page? {
        return self.pages.first { $0.bot == bot && $0.task == task }
    }

    /// Of `tasks` (the route's, or the take-back's), those whose page reopens: not one the bundle marks `ended`. None
    /// left: the bundle is applied without a page (cookies and the origins' storage), never dropped.
    public func reopening(_ tasks: [CloudRouteTask]) -> [CloudRouteTask] {
        return tasks.filter { self.page(bot: $0.bot, task: $0.task)?.ended != true }
    }
}

/// `POST /v1/mailbox/{site}/ack`.
public struct CloudMailboxAck: Codable, Equatable {
    public var epoch: Int64

    public init(epoch: Int64) {
        self.epoch = epoch
    }
}

extension JSONEncoder {
    /// The wire's bodies.
    public static func cloud<T: Encodable>(_ value: T) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(value)
    }
}
