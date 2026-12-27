import Foundation

// The replicated inputs of one app (design §3.6, §4.6, §4.7): its event log, its small state record and this
// device's engagement counters, each with an outbox, kept in `relay-apps/<account>/<app>/relevance/`. The transport
// (`POST /v1/apps/{id}/events`, `GET …/events?after=`, `PUT …/state/{key}`, the device report) is the manager's (P3);
// this is the data and its merge rules.

public enum RelevanceStoreError: Error, Equatable {
    /// A state value over 4 KB, the state over 32 KB, or event props over 256 bytes.
    case tooLarge
    case invalid(String)
}

/// The app's event log: append-only, merged by id, ordered by (t, id); a ring of 500 events and 90 days.
public struct RelevanceEventLog: Codable, Equatable {
    /// In log order.
    public private(set) var events: [RelexEvent] = []
    /// The server's sequence number this device has pulled up to (`GET …/events?after=`).
    public var serverSeq: Int = 0
    /// Ids of events written here and not yet acknowledged by the server.
    public private(set) var outbox: [String] = []
    /// Moves on every change (the engine's cache key).
    public private(set) var revision = 0
    /// Numbers the ids of events written here.
    private var localSequence = 0

    static let engagementTypes: Set<String> = ["shown", "tap", "open", "action"]
    static let idCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")

    /// Clocks: an event more than five minutes ahead of the reference time is clamped to it (§4.7).
    public static let maxClockSkewMs: Double = 5 * 60 * 1000

    public init() {
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.events = try c.decodeIfPresent([RelexEvent].self, forKey: .events) ?? []
        self.serverSeq = try c.decodeIfPresent(Int.self, forKey: .serverSeq) ?? 0
        self.outbox = try c.decodeIfPresent([String].self, forKey: .outbox) ?? []
        self.revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        self.localSequence = try c.decodeIfPresent(Int.self, forKey: .localSequence) ?? 0
    }

    /// Appends an event written on this device (a page's `relay.event`, a task's lifecycle, the person's dismiss).
    public mutating func append(_ event: RelexEvent, now: Double) throws {
        var e = event
        if e.t > now + RelevanceEventLog.maxClockSkewMs {
            e.t = now
        }
        if e.id == nil || e.id?.isEmpty == true {
            // Ids order the log among events of the same millisecond (SPEC: by (t, id)): a time-ordered local id
            // keeps this device's writes in the order they were made ("End Snooze" after the snooze it ends).
            // SPEC §7: a device mints `<device>:<unique>` within `[A-Za-z0-9_.:-]{1,80}`.
            self.localSequence += 1
            let random = UUID().uuidString.lowercased().prefix(8)
            let stamp = String(format: "%013.0f-%06ld-", e.t, self.localSequence % 1_000_000) + random
            let device = String((e.device ?? "").unicodeScalars.filter { RelevanceEventLog.idCharacters.contains($0) }.prefix(40))
            e.id = device.isEmpty ? stamp : "\(device):\(stamp)"
        }
        if !e.props.isNull, e.props.jsonSize > RelevanceLimits.propsBytes {
            throw RelevanceStoreError.tooLarge
        }
        if e.type.isEmpty {
            throw RelevanceStoreError.invalid("an event needs a type")
        }
        // Engagement travels as counters (`noteSeen` / `noteUsed`); the server refuses these as events (SPEC §7).
        if RelevanceEventLog.engagementTypes.contains(e.type) {
            throw RelevanceStoreError.invalid("\(e.type) is engagement, kept as counters")
        }
        guard !self.events.contains(where: { $0.id == e.id }) else { return }
        self.events.append(e)
        self.events = RelexEvent.logOrder(self.events)
        self.outbox.append(e.id!)
        self.trim(now: now)
        self.revision += 1
    }

    /// Merges events from the server (union by id). `serverNow`: the server's clock, for the clamp (else `now`).
    /// True when anything changed.
    @discardableResult
    public mutating func merge(_ remote: [RelexEvent], seq: Int? = nil, now: Double, serverNow: Double? = nil) -> Bool {
        var known = Set(self.events.compactMap(\.id))
        var changed = false
        let reference = serverNow ?? now
        for event in remote {
            var e = event
            guard let id = e.id, !id.isEmpty, !known.contains(id) else { continue }
            if e.t > reference + RelevanceEventLog.maxClockSkewMs {
                e.t = reference
            }
            known.insert(id)
            self.events.append(e)
            changed = true
        }
        if let seq, seq > self.serverSeq {
            self.serverSeq = seq
            changed = true
        }
        if changed {
            self.events = RelexEvent.logOrder(self.events)
            self.trim(now: now)
            self.revision += 1
        }
        return changed
    }

    /// The server's `reset: true` (this device's seq is not in its log any more): its events replace the copy, the
    /// events not sent yet stay.
    public mutating func replace(with remote: [RelexEvent], seq: Int, now: Double, serverNow: Double? = nil) {
        let unsent = Set(self.outbox)
        let kept = self.events.filter { unsent.contains($0.id ?? "") }
        self.events = kept
        self.serverSeq = 0
        self.merge(remote, seq: seq, now: now, serverNow: serverNow)
        self.serverSeq = seq
        self.revision += 1
    }

    /// The events to send (`POST /v1/apps/{id}/events`), in log order.
    public func pending() -> [RelexEvent] {
        let ids = Set(self.outbox)
        return self.events.filter { $0.id.map(ids.contains) ?? false }
    }

    /// The server took these ids (accepted or duplicates).
    public mutating func acknowledge(_ ids: [String], seq: Int? = nil) {
        let sent = Set(ids)
        let before = self.outbox.count
        self.outbox.removeAll { sent.contains($0) }
        if let seq, seq > self.serverSeq {
            self.serverSeq = seq
        }
        if self.outbox.count != before {
            self.revision += 1
        }
    }

    /// The ring: the newest 500 events of the last 90 days (an unsent event is kept until it is sent).
    mutating func trim(now: Double) {
        let horizon = now - RelevanceLimits.eventDays * Relex.dayMs
        let unsent = Set(self.outbox)
        self.events.removeAll { $0.t < horizon && !unsent.contains($0.id ?? "") }
        if self.events.count > RelevanceLimits.eventsPerApp {
            var excess = self.events.count - RelevanceLimits.eventsPerApp
            self.events.removeAll { event in
                guard excess > 0, !unsent.contains(event.id ?? "") else { return false }
                excess -= 1
                return true
            }
        }
    }

    /// Reset Data (§7.5): the log goes.
    public mutating func reset() {
        self.events = []
        self.outbox = []
        self.serverSeq = 0
        self.revision += 1
    }
}

/// The app's state record (`relay.state`): last write wins per key by (t, device); 4 KB a key, 32 KB in all.
public struct RelevanceAppState: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        /// null: deleted (kept so that the delete syncs and wins).
        public var value: RelexValue
        public var t: Double
        public var device: String

        public init(value: RelexValue, t: Double, device: String) {
            self.value = value
            self.t = t
            self.device = device
        }

        func wins(over other: Entry) -> Bool {
            return self.t != other.t ? self.t > other.t : self.device > other.device
        }
    }

    public private(set) var entries: [String: Entry] = [:]
    /// Keys written here and not yet sent (`PUT /v1/apps/{id}/state/{key}`).
    public private(set) var outbox: [String] = []
    public private(set) var revision = 0

    public init() {
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.entries = try c.decodeIfPresent([String: Entry].self, forKey: .entries) ?? [:]
        self.outbox = try c.decodeIfPresent([String].self, forKey: .outbox) ?? []
        self.revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
    }

    /// What expressions read as `state`.
    public var value: RelexValue {
        var map: [String: RelexValue] = [:]
        for (key, entry) in self.entries where !entry.value.isNull {
            map[key] = entry.value
        }
        return .map(map)
    }

    public mutating func set(_ key: String, _ value: RelexValue, t: Double, device: String) throws {
        guard !key.isEmpty else { throw RelevanceStoreError.invalid("an empty key") }
        if value.jsonSize > RelevanceLimits.stateKeyBytes {
            throw RelevanceStoreError.tooLarge
        }
        var next = self.entries
        next[key] = Entry(value: value, t: t, device: device)
        if RelevanceAppState.size(next) > RelevanceLimits.stateBytes {
            throw RelevanceStoreError.tooLarge
        }
        self.entries = next
        if !self.outbox.contains(key) {
            self.outbox.append(key)
        }
        self.revision += 1
    }

    /// Merges the server's entries. True when anything changed.
    @discardableResult
    public mutating func merge(_ remote: [String: Entry]) -> Bool {
        var changed = false
        for (key, entry) in remote {
            if let mine = self.entries[key], !entry.wins(over: mine) {
                continue
            }
            self.entries[key] = entry
            changed = true
        }
        if changed {
            self.revision += 1
        }
        return changed
    }

    public func pending() -> [String: Entry] {
        var out: [String: Entry] = [:]
        for key in self.outbox {
            out[key] = self.entries[key]
        }
        return out
    }

    public mutating func acknowledge(_ sent: [String: Entry]) {
        let entries = self.entries
        self.outbox.removeAll { key in sent[key] != nil && entries[key] == sent[key] }
    }

    public mutating func reset() {
        self.entries = [:]
        self.outbox = []
        self.revision += 1
    }

    private static func size(_ entries: [String: Entry]) -> Int {
        return entries.reduce(0) { $0 + $1.key.utf8.count + $1.value.value.jsonSize }
    }
}

/// Engagement (§3.6): per widget, this device's impressions (`shown`: on screen for a second, once per appearance)
/// and uses (`tap`, `open`, `action`), and other devices' daily aggregates. Raw impressions never leave the device;
/// the aggregates do, at most every 15 minutes (the report's `counters`).
public struct RelevanceEngagement: Codable, Equatable {
    public enum Use: String, Codable {
        case tap
        case open
        case action
    }

    public struct Instant: Codable, Equatable {
        public var t: Double
        /// "shown", "tap", "open" or "action".
        public var kind: String
    }

    /// A day's counts.
    public struct Day: Codable, Equatable {
        public var seen: Int
        public var used: Int

        public init(seen: Int = 0, used: Int = 0) {
            self.seen = seen
            self.used = used
        }
    }

    /// One widget's counters as devices exchange them (SPEC §7, the report's `counters`): per local date
    /// (`"2026-12-05"`), and the last impression and use.
    public struct Counters: Codable, Equatable {
        public var days: [String: Day]
        public var lastSeen: Double?
        public var lastUsed: Double?

        public init(days: [String: Day] = [:], lastSeen: Double? = nil, lastUsed: Double? = nil) {
            self.days = days
            self.lastSeen = lastSeen
            self.lastUsed = lastUsed
        }

        enum CodingKeys: String, CodingKey {
            case days
            case lastSeen = "last_seen"
            case lastUsed = "last_used"
        }
    }

    public static let keepDays = 30.0
    public static let maxInstantsPerWidget = 400

    /// This device: widget id → instants, oldest first.
    public private(set) var local: [String: [Instant]] = [:]
    /// Other devices: device → widget id → counters.
    public private(set) var remote: [String: [String: Counters]] = [:]
    public private(set) var revision = 0

    public init() {
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.local = try c.decodeIfPresent([String: [Instant]].self, forKey: .local) ?? [:]
        self.remote = try c.decodeIfPresent([String: [String: Counters]].self, forKey: .remote) ?? [:]
        self.revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
    }

    public mutating func noteSeen(widget: String, at t: Double) {
        self.note(widget: widget, Instant(t: t, kind: "shown"), now: t)
    }

    public mutating func noteUsed(widget: String, _ use: Use, at t: Double) {
        self.note(widget: widget, Instant(t: t, kind: use.rawValue), now: t)
    }

    private mutating func note(widget: String, _ instant: Instant, now: Double) {
        var list = self.local[widget] ?? []
        list.append(instant)
        list.sort { $0.t < $1.t }
        let horizon = now - RelevanceEngagement.keepDays * Relex.dayMs
        list.removeAll { $0.t < horizon }
        if list.count > RelevanceEngagement.maxInstantsPerWidget {
            list.removeFirst(list.count - RelevanceEngagement.maxInstantsPerWidget)
        }
        self.local[widget] = list
        self.revision += 1
    }

    /// This device's counters per widget, to send (days are local dates in `timeZone`).
    public func dailyAggregates(timeZone: TimeZone) -> [String: Counters] {
        let calendar = RelevanceEngagement.calendar(timeZone)
        var out: [String: Counters] = [:]
        for (widget, list) in self.local {
            var counters = Counters()
            for instant in list {
                let day = RelevanceEngagement.dateKey(instant.t, calendar)
                var counts = counters.days[day] ?? Day()
                if instant.kind == "shown" {
                    counts.seen += 1
                    counters.lastSeen = Swift.max(counters.lastSeen ?? 0, instant.t)
                } else {
                    counts.used += 1
                    counters.lastUsed = Swift.max(counters.lastUsed ?? 0, instant.t)
                }
                counters.days[day] = counts
            }
            out[widget] = counters
        }
        return out
    }

    /// Another device's counters (they replace what was known of that device).
    public mutating func mergeRemote(device: String, _ counters: [String: Counters]) {
        guard self.remote[device] != counters else { return }
        self.remote[device] = counters
        self.revision += 1
    }

    /// The widget's engagement as events for the evaluator (`shown`, `tap`, … with the widget): this device's exactly;
    /// other devices' counts at each day's last instant, or that device's last impression or use when it is earlier
    /// (so today's count already). Engagement rules are soft by nature (§4.7).
    public func events(widget: String, timeZone: TimeZone) -> [RelexEvent] {
        var out: [RelexEvent] = (self.local[widget] ?? []).map { RelexEvent(t: $0.t, type: $0.kind, widget: widget) }
        let calendar = RelevanceEngagement.calendar(timeZone)
        for devices in self.remote.values {
            guard let counters = devices[widget] else { continue }
            for (day, counts) in counters.days {
                guard let end = RelevanceEngagement.dayEnd(day, calendar) else { continue }
                let seenAt = Swift.min(end, counters.lastSeen ?? end)
                let usedAt = Swift.min(end, counters.lastUsed ?? end)
                // Counts from another device are clamped: a negative one must not make an empty range trap.
                for _ in 0 ..< Swift.max(0, Swift.min(counts.seen, RelevanceEngagement.maxInstantsPerWidget)) {
                    out.append(RelexEvent(t: seenAt, type: "shown", widget: widget))
                }
                for _ in 0 ..< Swift.max(0, Swift.min(counts.used, RelevanceEngagement.maxInstantsPerWidget)) {
                    out.append(RelexEvent(t: usedAt, type: "tap", widget: widget))
                }
            }
        }
        return out
    }

    static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    static func dateKey(_ t: Double, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: t / 1000))
        return String(format: "%04ld-%02ld-%02ld", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The last millisecond of a local date ("2026-12-05").
    static func dayEnd(_ key: String, _ calendar: Calendar) -> Double? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])), let next = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return next.timeIntervalSince1970 * 1000 - 1
    }

    public mutating func reset() {
        self.local = [:]
        self.remote = [:]
        self.revision += 1
    }
}

/// One app's relevance inputs on this device, persisted under `relay-apps/<account>/<app>/relevance/`
/// (`events.json`, `state.json`, `engagement.json`).
public final class RelevanceStore {
    public let app: String
    public let device: String
    public private(set) var log: RelevanceEventLog
    public private(set) var state: RelevanceAppState
    public private(set) var engagement: RelevanceEngagement
    private let directory: URL?
    /// Called after every change (the engine re-evaluates the app's targets at once, §4.1).
    public var onChange: (() -> Void)?

    /// `directory`: the app's `relevance/` folder (nil: in memory only).
    public init(app: String, device: String, directory: URL?) {
        self.app = app
        self.device = device
        self.directory = directory
        func read<T: Decodable>(_ name: String, _ type: T.Type) -> T? {
            guard let directory, let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        self.log = read("events.json", RelevanceEventLog.self) ?? RelevanceEventLog()
        self.state = read("state.json", RelevanceAppState.self) ?? RelevanceAppState()
        self.engagement = read("engagement.json", RelevanceEngagement.self) ?? RelevanceEngagement()
    }

    /// The cache key's part for this app's inputs.
    public var revision: String {
        return "\(self.log.revision).\(self.log.events.count).\(self.state.revision).\(self.engagement.revision)"
    }

    // MARK: Local writes

    /// `relay.event(type, props)`, a task's lifecycle (`<name>.started` …), the person's dismiss.
    public func append(type: String, widget: String? = nil, props: RelexValue = .null, at t: Double) throws {
        try self.log.append(RelexEvent(t: t, type: type, widget: widget, props: props, device: self.device), now: t)
        self.save(log: true)
    }

    /// `relay.state.set(key, value)`; null deletes.
    public func setState(_ key: String, _ value: RelexValue, at t: Double) throws {
        try self.state.set(key, value, t: t, device: self.device)
        self.save(state: true)
    }

    public func noteSeen(widget: String, at t: Double) {
        self.engagement.noteSeen(widget: widget, at: t)
        self.save(engagement: true)
    }

    public func noteUsed(widget: String, _ use: RelevanceEngagement.Use, at t: Double) {
        self.engagement.noteUsed(widget: widget, use, at: t)
        self.save(engagement: true)
    }

    // MARK: Sync

    public func mergeEvents(_ events: [RelexEvent], seq: Int?, now: Double, serverNow: Double? = nil) {
        if self.log.merge(events, seq: seq, now: now, serverNow: serverNow) {
            self.save(log: true)
        }
    }

    public func replaceEvents(_ events: [RelexEvent], seq: Int, now: Double, serverNow: Double? = nil) {
        self.log.replace(with: events, seq: seq, now: now, serverNow: serverNow)
        self.save(log: true)
    }

    public func pendingEvents() -> [RelexEvent] {
        return self.log.pending()
    }

    public func acknowledgeEvents(_ ids: [String], seq: Int?) {
        self.log.acknowledge(ids, seq: seq)
        self.save(log: true, notify: false)
    }

    public func mergeState(_ entries: [String: RelevanceAppState.Entry]) {
        if self.state.merge(entries) {
            self.save(state: true)
        }
    }

    public func pendingState() -> [String: RelevanceAppState.Entry] {
        return self.state.pending()
    }

    public func acknowledgeState(_ sent: [String: RelevanceAppState.Entry]) {
        self.state.acknowledge(sent)
        self.save(state: true, notify: false)
    }

    /// Another device's counters for this app's widgets (from `GET /v1/relevance`'s `devices[].counters`).
    public func mergeCounters(device: String, _ counters: [String: RelevanceEngagement.Counters]) {
        guard device != self.device else { return }
        let before = self.engagement.revision
        self.engagement.mergeRemote(device: device, counters)
        if self.engagement.revision != before {
            self.save(engagement: true)
        }
    }

    /// Reset Data clears the log, the state and the counters.
    public func reset() {
        self.log.reset()
        self.state.reset()
        self.engagement.reset()
        self.save(log: true, state: true, engagement: true)
    }

    // MARK: Inputs

    /// The events a target's evaluation sees: the app's log plus that widget's engagement.
    public func events(widget: String?, timeZone: TimeZone = .current) -> [RelexEvent] {
        guard let widget else { return self.log.events }
        return self.log.events + self.engagement.events(widget: widget, timeZone: timeZone)
    }

    private func save(log: Bool = false, state: Bool = false, engagement: Bool = false, notify: Bool = true) {
        if let directory = self.directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            if log, let data = try? encoder.encode(self.log) {
                try? data.write(to: directory.appendingPathComponent("events.json"), options: .atomic)
            }
            if state, let data = try? encoder.encode(self.state) {
                try? data.write(to: directory.appendingPathComponent("state.json"), options: .atomic)
            }
            if engagement, let data = try? encoder.encode(self.engagement) {
                try? data.write(to: directory.appendingPathComponent("engagement.json"), options: .atomic)
            }
        }
        if notify {
            self.onChange?()
        }
    }
}
