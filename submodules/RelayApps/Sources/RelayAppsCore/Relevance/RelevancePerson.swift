import Foundation

/// A choice synced across the person's devices: last write wins by (t, device).
public struct RelevanceSyncedChoice<Value: Codable & Equatable>: Codable, Equatable {
    public var value: Value
    /// When it was made (ms).
    public var t: Double
    public var device: String

    public init(value: Value, t: Double, device: String) {
        self.value = value
        self.t = t
        self.device = device
    }

    /// Whether `self` wins over `other`.
    func wins(over other: RelevanceSyncedChoice) -> Bool {
        return self.t != other.t ? self.t > other.t : self.device > other.device
    }
}

/// The person's relevance choices (design §2.4 rows 2–4, §4.7, §5). Pins, hides and "Show Now" are per device;
/// snoozes and "Show Less Like This" are synced (owner decision 3). Keys are `RelevanceTarget.key`s.
public struct RelevancePersonState: Codable, Equatable {
    /// Pinned ("Always Show"), in the person's order (the Hub's Pinned section uses it). Per device.
    public var pins: [String] = []
    /// Hidden by the person until they show it again ("You hid it"). Per device.
    public var hidden: [String] = []
    /// "Show Now": shown until the instant (ms), the next local midnight. Per device.
    public var shownNow: [String: Double] = [:]
    /// Snoozes ("Hide for Now", a widget's "Later"): hidden until the instant (ms); an ended one stays as a past
    /// instant so that the end syncs too.
    public var snoozes: [String: RelevanceSyncedChoice<Double>] = [:]
    /// "Show Less Like This": 0…3.
    public var showLess: [String: RelevanceSyncedChoice<Int>] = [:]
    /// Synced choices not yet sent (`PUT /v1/relevance/person`).
    public var outbox: [String] = []

    public init() {
    }

    /// Every key is optional: a file from an older build (or one missing a key) keeps what it has.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pins = try c.decodeIfPresent([String].self, forKey: .pins) ?? []
        self.hidden = try c.decodeIfPresent([String].self, forKey: .hidden) ?? []
        self.shownNow = try c.decodeIfPresent([String: Double].self, forKey: .shownNow) ?? [:]
        self.snoozes = try c.decodeIfPresent([String: RelevanceSyncedChoice<Double>].self, forKey: .snoozes) ?? [:]
        self.showLess = try c.decodeIfPresent([String: RelevanceSyncedChoice<Int>].self, forKey: .showLess) ?? [:]
        self.outbox = try c.decodeIfPresent([String].self, forKey: .outbox) ?? []
    }

    public static let maxShowLess = 3
    /// ×0.6 per level of "Show Less" (§2.4 row 4).
    public static let showLessFactor = 0.6

    public func isPinned(_ key: String) -> Bool {
        return self.pins.contains(key)
    }

    public func snoozedUntil(_ key: String, now: Double) -> Double? {
        guard let until = self.snoozes[key]?.value, until > now else { return nil }
        return until
    }

    public func showLessLevel(_ key: String) -> Int {
        return Swift.max(0, Swift.min(RelevancePersonState.maxShowLess, self.showLess[key]?.value ?? 0))
    }

    /// One target's choices, as `ctx.person` carries them (SPEC §5) plus this device's Show Now.
    public struct Choice: Equatable {
        public var pinned: Bool
        public var hidden: Bool
        /// Show Less level (1–3; larger reads as 3).
        public var less: Int
        public var snoozedUntil: Double?
        public var shownNowUntil: Double?

        public init(pinned: Bool = false, hidden: Bool = false, less: Int = 0, snoozedUntil: Double? = nil, shownNowUntil: Double? = nil) {
            self.pinned = pinned
            self.hidden = hidden
            self.less = less
            self.snoozedUntil = snoozedUntil
            self.shownNowUntil = shownNowUntil
        }
    }

    public func choice(_ key: String) -> Choice {
        return Choice(pinned: self.isPinned(key), hidden: self.hidden.contains(key), less: self.showLessLevel(key), snoozedUntil: self.snoozes[key]?.value, shownNowUntil: self.shownNow[key])
    }

    /// The person's choices over a verdict (§2.4; SPEC §4 step 5): Show Less scales the priority (×0.6 per level,
    /// left to right, then rounded half up); then the first that applies: pin (shown, the rule's reason kept), Show Now,
    /// hidden by the person, an active snooze (the person's, or `snoozedUntil` from the log's `snooze` events).
    public func apply(_ verdict: RelevanceVerdict, key: String, now: Double, snoozedUntil: Double? = nil) -> RelevanceVerdict {
        var choice = self.choice(key)
        if let extra = snoozedUntil, extra > (choice.snoozedUntil ?? -.infinity) {
            choice.snoozedUntil = extra
        }
        return RelevancePersonState.apply(choice, to: verdict, now: now)
    }

    public static func apply(_ choice: Choice, to verdict: RelevanceVerdict, now: Double) -> RelevanceVerdict {
        var v = verdict
        let less = Swift.min(RelevancePersonState.maxShowLess, choice.less)
        if less > 0 {
            var priority = Double(v.priority)
            for _ in 0 ..< less {
                priority *= RelevancePersonState.showLessFactor
            }
            v.priority = Relex.int(Relex.round(priority)) ?? v.priority
        }
        if choice.pinned {
            v.show = true
            v.by = .pin
        } else if let until = choice.shownNowUntil, until > now {
            v.show = true
            v.by = .showNow
            v.until = Relex.mn(v.until ?? .infinity, until.rounded(.up))
        } else if choice.hidden {
            v.show = false
            v.by = .person
            v.reason = RelayAppsStrings.current.youHidIt
        } else if let until = choice.snoozedUntil, until > now {
            v.show = false
            v.by = .snooze
            v.reason = RelayAppsStrings.current.remindLater
            v.until = Relex.mn(v.until ?? .infinity, until.rounded(.up))
        }
        if v.until == .infinity {
            v.until = nil
        }
        return v
    }

    // MARK: Changes

    /// Pins (at `index` of the pinned order, or last). A pin clears a hide and a Show Now.
    public mutating func pin(_ key: String, at index: Int? = nil) {
        self.pins.removeAll { $0 == key }
        self.pins.insert(key, at: Swift.max(0, Swift.min(index ?? self.pins.count, self.pins.count)))
        self.hidden.removeAll { $0 == key }
        self.shownNow[key] = nil
    }

    public mutating func unpin(_ key: String) {
        self.pins.removeAll { $0 == key }
    }

    /// Hides until shown again; clears a pin and a Show Now.
    public mutating func hide(_ key: String) {
        if !self.hidden.contains(key) {
            self.hidden.append(key)
        }
        self.pins.removeAll { $0 == key }
        self.shownNow[key] = nil
    }

    public mutating func unhide(_ key: String) {
        self.hidden.removeAll { $0 == key }
    }

    /// Shown until `until` (the next local midnight) without a pin; clears a hide.
    public mutating func showNow(_ key: String, until: Double) {
        self.shownNow[key] = until
        self.hidden.removeAll { $0 == key }
    }

    public mutating func snooze(_ key: String, until: Double, now: Double, device: String) {
        self.snoozes[key] = RelevanceSyncedChoice(value: until, t: now, device: device)
        self.markOutbox(key)
    }

    /// "End Snooze".
    public mutating func endSnooze(_ key: String, now: Double, device: String) {
        guard self.snoozes[key] != nil else { return }
        self.snoozes[key] = RelevanceSyncedChoice(value: now, t: now, device: device)
        self.markOutbox(key)
    }

    /// One more level of Show Less (at most three); `level` sets it outright (0 clears).
    public mutating func showLess(_ key: String, level: Int? = nil, now: Double, device: String) {
        let next = Swift.max(0, Swift.min(RelevancePersonState.maxShowLess, level ?? self.showLessLevel(key) + 1))
        self.showLess[key] = RelevanceSyncedChoice(value: next, t: now, device: device)
        self.markOutbox(key)
    }

    /// Every choice about a target goes: pin, hide and Show Now here; the snooze ends and Show Less is 0 everywhere.
    public mutating func forget(_ key: String, now: Double, device: String) {
        self.unpin(key)
        self.unhide(key)
        self.shownNow[key] = nil
        if self.snoozes[key] != nil {
            self.endSnooze(key, now: now, device: device)
        }
        if self.showLess[key] != nil {
            self.showLess(key, level: 0, now: now, device: device)
        }
    }

    /// Drops what has ended: Show Now and snoozes past for a day.
    public mutating func prune(now: Double) {
        self.shownNow = self.shownNow.filter { $0.value > now }
        let outbox = self.outbox
        self.snoozes = self.snoozes.filter { $0.value.value > now - Relex.dayMs || outbox.contains($0.key) }
    }

    private mutating func markOutbox(_ key: String) {
        if !self.outbox.contains(key) {
            self.outbox.append(key)
        }
    }

    // MARK: Sync

    /// The synced choices another device (through the server) knows; merged last-write-wins per key.
    public struct Synced: Codable, Equatable {
        public var snoozes: [String: RelevanceSyncedChoice<Double>]
        public var showLess: [String: RelevanceSyncedChoice<Int>]

        public init(snoozes: [String: RelevanceSyncedChoice<Double>] = [:], showLess: [String: RelevanceSyncedChoice<Int>] = [:]) {
            self.snoozes = snoozes
            self.showLess = showLess
        }

        enum CodingKeys: String, CodingKey {
            case snoozes
            case showLess = "show_less"
        }
    }

    /// One target's synced choices as the server keeps them (SPEC §7: `{snoozed_until?, show_less?, t, device?}`).
    public struct WireTarget: Codable, Equatable {
        public var snoozedUntil: Double?
        public var showLess: Int?
        public var t: Double
        public var device: String?

        public init(snoozedUntil: Double? = nil, showLess: Int? = nil, t: Double, device: String? = nil) {
            self.snoozedUntil = snoozedUntil
            self.showLess = showLess
            self.t = t
            self.device = device
        }

        enum CodingKeys: String, CodingKey {
            case snoozedUntil = "snoozed_until"
            case showLess = "show_less"
            case t, device
        }
    }

    /// `PUT /v1/relevance/person {device, targets}`'s `targets`: the outbox's targets, each with its latest choice
    /// time.
    public func wireTargets() -> [String: WireTarget] {
        var out: [String: WireTarget] = [:]
        for key in self.outbox where RelevanceTarget.isSyncable(key) {
            let snooze = self.snoozes[key], less = self.showLess[key]
            let t = Swift.max(snooze?.t ?? 0, less?.t ?? 0)
            // An ended snooze (its end at or before the choice) is sent as null, which clears it (SPEC §7).
            let until = snooze.flatMap { $0.value > $0.t ? $0.value : nil }
            out[key] = WireTarget(snoozedUntil: until, showLess: less?.value, t: t)
        }
        return out
    }

    /// The server's `person.targets` (the answer to the PUT, or `GET /v1/relevance`), each target as a whole: its
    /// choices win over this device's when its `t` is later; a snooze it lacks (or 0) is no snooze, a show_less it
    /// lacks is 0. `full`: a full read (`GET /v1/relevance`), which leaves cleared targets out, so a synced choice it no
    /// longer lists is cleared here too, unless this device has a change for it waiting to be sent.
    @discardableResult
    public mutating func merge(wire targets: [String: WireTarget], full: Bool = false) -> Bool {
        let before = self
        var synced = Synced()
        for (key, target) in targets {
            let device = target.device ?? ""
            let until = target.snoozedUntil.flatMap { $0 > 0 ? $0 : nil }
            // No snooze: an ended one at the target's time (it wins only over an older choice).
            synced.snoozes[key] = RelevanceSyncedChoice(value: until ?? 0, t: target.t, device: device)
            synced.showLess[key] = RelevanceSyncedChoice(value: target.showLess ?? 0, t: target.t, device: device)
        }
        self.merge(synced)
        if full {
            let pending = Set(self.outbox)
            for key in Array(self.snoozes.keys) where targets[key] == nil && !pending.contains(key) && RelevanceTarget.isSyncable(key) {
                self.snoozes[key] = nil
            }
            for key in Array(self.showLess.keys) where targets[key] == nil && !pending.contains(key) && RelevanceTarget.isSyncable(key) {
                self.showLess[key] = nil
            }
        }
        // Choices that say nothing (no snooze, level 0) are not kept, unless waiting to be sent.
        let outbox = self.outbox
        self.snoozes = self.snoozes.filter { $0.value.value > 0 || outbox.contains($0.key) }
        self.showLess = self.showLess.filter { $0.value.value > 0 || outbox.contains($0.key) }
        return self != before
    }

    /// The server took the outbox's targets as sent: they leave the outbox unless they changed since.
    public mutating func acknowledge(wire sent: [String: WireTarget]) {
        let current = self.wireTargets()
        self.outbox.removeAll { key in sent[key] != nil && current[key] == sent[key] }
    }

    /// What to send: the outbox's choices.
    public func pendingSync() -> Synced {
        var out = Synced()
        for key in self.outbox {
            out.snoozes[key] = self.snoozes[key]
            out.showLess[key] = self.showLess[key]
        }
        return out
    }

    /// The server accepted `sent`: those keys leave the outbox unless they changed since.
    public mutating func acknowledge(_ sent: Synced) {
        let snoozes = self.snoozes, showLess = self.showLess
        self.outbox.removeAll { key in
            snoozes[key] == sent.snoozes[key] && showLess[key] == sent.showLess[key]
        }
    }

    /// Merges the server's view. True when anything changed.
    @discardableResult
    public mutating func merge(_ remote: Synced) -> Bool {
        let before = self
        for (key, choice) in remote.snoozes {
            if let mine = self.snoozes[key], !choice.wins(over: mine) {
                continue
            }
            self.snoozes[key] = choice
        }
        for (key, choice) in remote.showLess {
            if let mine = self.showLess[key], !choice.wins(over: mine) {
                continue
            }
            self.showLess[key] = choice
        }
        return self != before
    }
}

/// The person's choices of one account on this device, kept in `relay-apps/<account>/relevance/person.json`.
public final class RelevancePerson {
    public private(set) var state: RelevancePersonState
    /// Moves on every change (part of the engine's cache key).
    public private(set) var revision = 0
    public let device: String
    private let file: URL?
    /// Called after every change.
    public var onChange: (() -> Void)?

    /// `directory`: `relay-apps/<account>/relevance/` (nil: in memory only).
    public init(directory: URL?, device: String) {
        self.device = device
        self.file = directory?.appendingPathComponent("person.json")
        if let file = self.file, let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(RelevancePersonState.self, from: data) {
            self.state = state
        } else {
            self.state = RelevancePersonState()
        }
    }

    public func update(_ change: (inout RelevancePersonState) -> Void) {
        var next = self.state
        change(&next)
        guard next != self.state else { return }
        self.state = next
        self.revision += 1
        self.save()
        self.onChange?()
    }

    private func save() {
        guard let file = self.file else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self.state) {
            try? data.write(to: file, options: .atomic)
        }
    }

    // MARK: The tile menu (§5.2) and "Hidden for now" (§5.1)

    public enum SnoozeOption: String, CaseIterable {
        case hour
        case tomorrow
        case week
    }

    /// When a snooze ends: in an hour; tomorrow at 08:00; in a week.
    public static func snoozeEnd(_ option: SnoozeOption, now: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        switch option {
        case .hour:
            return now.addingTimeInterval(3600)
        case .tomorrow:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
            return calendar.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) ?? tomorrow
        case .week:
            return calendar.date(byAdding: .day, value: 7, to: now) ?? now.addingTimeInterval(7 * 86400)
        }
    }

    /// The next local midnight: where Show Now ends.
    public static func nextMidnight(after now: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
    }

    public func pin(_ target: RelevanceTarget, at index: Int? = nil) {
        self.update { $0.pin(target.key, at: index) }
    }

    public func unpin(_ target: RelevanceTarget) {
        self.update { $0.unpin(target.key) }
    }

    public func hide(_ target: RelevanceTarget) {
        self.update { $0.hide(target.key) }
    }

    public func unhide(_ target: RelevanceTarget) {
        self.update { $0.unhide(target.key) }
    }

    public func showNow(_ target: RelevanceTarget, now: Date, timeZone: TimeZone) {
        let until = RelevancePerson.nextMidnight(after: now, timeZone: timeZone).timeIntervalSince1970 * 1000
        self.update { $0.showNow(target.key, until: until) }
    }

    public func snooze(_ target: RelevanceTarget, until: Date, now: Date) {
        let device = self.device
        self.update { $0.snooze(target.key, until: until.timeIntervalSince1970 * 1000, now: now.timeIntervalSince1970 * 1000, device: device) }
    }

    public func endSnooze(_ target: RelevanceTarget, now: Date) {
        let device = self.device
        self.update { $0.endSnooze(target.key, now: now.timeIntervalSince1970 * 1000, device: device) }
    }

    public func showLess(_ target: RelevanceTarget, level: Int? = nil, now: Date) {
        let device = self.device
        self.update { $0.showLess(target.key, level: level, now: now.timeIntervalSince1970 * 1000, device: device) }
    }

    public func merge(_ remote: RelevancePersonState.Synced) {
        self.update { $0.merge(remote) }
    }

    public func acknowledge(_ sent: RelevancePersonState.Synced) {
        self.update { $0.acknowledge(sent) }
    }

    /// The server's `person.targets` (SPEC §7); `full`: from `GET /v1/relevance`.
    public func merge(wire targets: [String: RelevancePersonState.WireTarget], full: Bool = false) {
        self.update { $0.merge(wire: targets, full: full) }
    }

    public func acknowledge(wire sent: [String: RelevancePersonState.WireTarget]) {
        self.update { $0.acknowledge(wire: sent) }
    }
}
