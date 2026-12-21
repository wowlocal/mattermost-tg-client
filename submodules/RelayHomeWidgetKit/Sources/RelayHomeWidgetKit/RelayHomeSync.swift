import Foundation

/// The extension's own files (docs/relay-home-widgets.md, review decision 3: one writer per file). The app owns
/// `catalog.json`; the extension owns these and the app only reads them.

/// The extension's fetched copy of one account's home cards (`server-<account hash>.json`).
public struct RelayHomeFetched: Codable, Equatable {
    public var account: String
    public var rev: Int64
    /// ms since 1970.
    public var fetchedAt: Int64
    public var items: [RelayHomeItem]
    /// The server said 401/403: the account's session is gone.
    public var unauthorized: Bool
    /// Score ops the server answered for, with the `data_rev` of that answer (newest last, at most `ackedKept`): a copy
    /// at that `data_rev` or later already holds the op, so the overlay's copy of it is not applied again while it is
    /// still queued (HOME-014: the answer is written here before the op leaves the overlay).
    public var acked: [Ack]?

    public struct Ack: Codable, Equatable {
        public var opId: String
        public var dataRev: Int64

        public init(opId: String, dataRev: Int64) {
            self.opId = opId
            self.dataRev = dataRev
        }

        enum CodingKeys: String, CodingKey {
            case opId = "op_id"
            case dataRev = "data_rev"
        }
    }

    public static let ackedKept = 128

    public init(account: String, rev: Int64, fetchedAt: Int64, items: [RelayHomeItem], unauthorized: Bool = false, acked: [Ack]? = nil) {
        self.account = account
        self.rev = rev
        self.fetchedAt = fetchedAt
        self.items = items
        self.unauthorized = unauthorized
        self.acked = acked
    }

    enum CodingKeys: String, CodingKey {
        case account
        case rev
        case fetchedAt = "fetched_at"
        case items
        case unauthorized
        case acked
    }

    /// `a` is a later state of the card than `b` by the server's order: `updated_at`, then `data_rev`.
    public static func isNewer(_ a: RelayHomeItem, than b: RelayHomeItem) -> Bool {
        if a.updatedAt != b.updatedAt {
            return a.updatedAt > b.updatedAt
        }
        return (a.dataRev ?? 0) > (b.dataRev ?? 0)
    }

    /// This copy with a list the server answered (HOME-014): the list's cards, except where this copy already holds a
    /// later state of a card (a score answer written while the list was on its way) or a card in `keep` (score ops for
    /// it are on their way now, and their answer speaks for it). A card missing from the list is gone.
    public func merging(list: [RelayHomeItem], rev: Int64, fetchedAt: Int64, keep: Set<String> = []) -> RelayHomeFetched {
        var previous: [String: RelayHomeItem] = [:]
        if !self.unauthorized {
            for item in self.items {
                previous[item.key] = item
            }
        }
        var keptAny = false
        let items = list.map { item -> RelayHomeItem in
            guard let mine = previous[item.key] else {
                return item
            }
            if keep.contains(item.key) || RelayHomeFetched.isNewer(mine, than: item) {
                keptAny = true
                return mine
            }
            return item
        }
        // A kept card is an older copy of what the server listed: the revision stays where it was, so the next fetch
        // asks for the whole list again instead of getting «unchanged» and never seeing that card's other changes
        // (rc-3 review of HOME-014).
        let nextRev = keptAny && !self.unauthorized ? min(self.rev, rev) : rev
        return RelayHomeFetched(account: self.account, rev: nextRev, fetchedAt: fetchedAt, items: items, unauthorized: false, acked: self.unauthorized ? nil : self.acked)
    }

    /// Notes ops the server answered for at `dataRev`.
    public mutating func noteAcked(_ opIds: [String], dataRev: Int64) {
        guard !opIds.isEmpty else {
            return
        }
        var acked = self.acked ?? []
        let ids = Set(opIds)
        acked.removeAll(where: { ids.contains($0.opId) })
        acked.append(contentsOf: opIds.sorted().map { Ack(opId: $0, dataRev: dataRev) })
        if acked.count > RelayHomeFetched.ackedKept {
            acked.removeFirst(acked.count - RelayHomeFetched.ackedKept)
        }
        self.acked = acked
    }
}

/// Scoreboard taps not yet acknowledged by the server (`overlay.json`, review decision 2): commutative ops, each with
/// its id, applied over the server's fields when drawing and sent until the server answers for them.
public struct RelayHomeOverlay: Codable, Equatable {
    public struct Op: Codable, Equatable {
        public var opId: String
        public var key: String
        public var side: Int
        public var delta: Int
        /// ms since 1970.
        public var at: Int64
        /// A list card's row action (docs/relay-location-widgets.md): the row, the state key and either the value it
        /// is set to (a toggle: set, not flip, so a replayed or undone op is still exact) or a counter's delta. nil
        /// row: a scoreboard op.
        public var row: String?
        public var stateKey: String?
        public var set: RelayHomeRowValue?
        public var add: Int?

        public init(opId: String, key: String, side: Int, delta: Int, at: Int64) {
            self.opId = opId
            self.key = key
            self.side = side
            self.delta = delta
            self.at = at
            self.row = nil
            self.stateKey = nil
            self.set = nil
            self.add = nil
        }

        public init(opId: String, key: String, row: String, stateKey: String, set: RelayHomeRowValue?, add: Int?, at: Int64) {
            self.opId = opId
            self.key = key
            self.side = 0
            self.delta = 0
            self.at = at
            self.row = row
            self.stateKey = stateKey
            self.set = set
            self.add = add
        }

        enum CodingKeys: String, CodingKey {
            case opId = "op_id"
            case key
            case side
            case delta
            case at
            case row
            case stateKey = "state_key"
            case set
            case add
        }
    }

    public var ops: [Op]

    public init(ops: [Op] = []) {
        self.ops = ops
    }

    /// Ops older than this are dropped unsent (a card gone for a day; the person sees the server's score again).
    public static let maxAgeMs: Int64 = 24 * 3600 * 1000

    public func ops(for key: String) -> [Op] {
        return self.ops.filter { $0.key == key }
    }

    /// `fields` (a list card's JSON text) with its row ops applied in order.
    public static func applyRows(_ ops: [Op], to fields: String?) -> String? {
        let action = RelayHomeRows.parse(fields)?.action
        var fields = fields
        for op in ops {
            if let row = op.row, let stateKey = op.stateKey {
                fields = RelayHomeRows.apply(row: row, key: stateKey, set: op.set, add: op.add, action: action, to: fields)
            }
        }
        return fields
    }

    /// `fields` (a scoreboard's JSON text) with `ops` applied: each side's score moved by its deltas, clamped at 0.
    public static func apply(_ ops: [Op], to fields: String?) -> String? {
        let ops = ops.filter { $0.row == nil }
        guard !ops.isEmpty, let fields, let data = fields.data(using: .utf8), var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], var sides = object["sides"] as? [Any], sides.count == 2 else {
            return fields
        }
        for op in ops where op.side == 0 || op.side == 1 {
            guard var side = sides[op.side] as? [String: Any] else {
                continue
            }
            let score = (side["score"] as? NSNumber)?.intValue ?? 0
            side["score"] = max(0, min(9999, score + op.delta))
            sides[op.side] = side
        }
        object["sides"] = sides
        guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return fields
        }
        return String(data: out, encoding: .utf8)
    }
}

/// Which cards are on the Home or Lock Screen of this device (`placed.json`, review decision 4): written by the
/// extension at every timeline (the resolved key, so also a widget that took the default), read by the app for reloads
/// and by the push registration.
public struct RelayHomePlaced: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        public var families: [String]
        /// ms since 1970.
        public var seen: Int64
    }

    public var keys: [String: Entry]

    public init(keys: [String: Entry] = [:]) {
        self.keys = keys
    }

    /// A key not seen for two days is not placed any more (its widget was removed).
    public static let forgetAfterMs: Int64 = 48 * 3600 * 1000

    public mutating func note(key: String, family: String, now: Int64) {
        var entry = self.keys[key] ?? Entry(families: [], seen: now)
        if !entry.families.contains(family) {
            entry.families.append(family)
            entry.families.sort()
        }
        entry.seen = now
        self.keys[key] = entry
        self.keys = self.keys.filter { now - $0.value.seen <= Self.forgetAfterMs }
    }

    public func current(now: Int64) -> Set<String> {
        return Set(self.keys.filter { now - $0.value.seen <= Self.forgetAfterMs }.keys)
    }
}

/// QA's simulated clock for the widget's own copy (`home op=age h=N`): `resolve` keeps the newer of the catalog's and
/// this copy's `updatedAt` and the later `checkedAt`, so the catalog aged alone still shows the fresh time (rc-3 r8).
extension RelayHomeFetched {
    public func aged(byMilliseconds milliseconds: Int64) -> RelayHomeFetched {
        guard milliseconds != 0 else {
            return self
        }
        var fetched = self
        fetched.items = fetched.items.map { $0.aged(byMilliseconds: milliseconds) }
        return fetched
    }
}

public extension RelayHomeStore {
    static let overlayFile = "overlay.json"
    static let placedFile = "placed.json"

    static func fetchedFile(account: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in account.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "server-" + String(format: "%016llx", hash) + ".json"
    }

    func readFetched(account: String) -> RelayHomeFetched? {
        return self.readFetched(file: Self.fetchedFile(account: account))
    }

    func readFetched(file: String) -> RelayHomeFetched? {
        guard let data = self.read(file) else {
            return nil
        }
        return try? JSONDecoder().decode(RelayHomeFetched.self, from: data)
    }

    @discardableResult
    func writeFetched(_ fetched: RelayHomeFetched) -> Bool {
        guard let data = try? JSONEncoder().encode(fetched) else {
            return false
        }
        return self.write(data, to: Self.fetchedFile(account: fetched.account))
    }

    /// The account's copy changed in place under an exclusive `flock` on `fetched.lock` (HOME-014): a list fetch and a
    /// score answer both read, change and write it, and the one that read first must not write the other's newer
    /// score back over with an older one. `nil` after `change`: nothing is written.
    @discardableResult
    func mutateFetched(account: String, _ change: (inout RelayHomeFetched?) -> Void) -> RelayHomeFetched? {
        let lockPath = self.directory.appendingPathComponent("fetched.lock").path
        // The folder first: on a first run only write() made it, and the lock silently did not lock (rc-3 review).
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            flock(fd, LOCK_EX)
        }
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        var fetched = self.readFetched(account: account)
        let before = fetched
        change(&fetched)
        if let fetched, fetched != before {
            self.writeFetched(fetched)
        }
        return fetched
    }

    func readOverlay() -> RelayHomeOverlay {
        guard let data = self.read(Self.overlayFile), let overlay = try? JSONDecoder().decode(RelayHomeOverlay.self, from: data) else {
            return RelayHomeOverlay()
        }
        return overlay
    }

    @discardableResult
    func writeOverlay(_ overlay: RelayHomeOverlay) -> Bool {
        guard let data = try? JSONEncoder().encode(overlay) else {
            return false
        }
        return self.write(data, to: Self.overlayFile)
    }

    /// The queue changed in place under an exclusive `flock` on `overlay.lock`: the app and the extension both add and
    /// remove ops, and a tap appended between another process's read and write would be lost (review fix, HOME-008).
    @discardableResult
    func mutateOverlay(_ change: (inout RelayHomeOverlay) -> Void) -> RelayHomeOverlay {
        let lockPath = self.directory.appendingPathComponent("overlay.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            flock(fd, LOCK_EX)
        }
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        var overlay = self.readOverlay()
        change(&overlay)
        self.writeOverlay(overlay)
        return overlay
    }

    func readPlaced() -> RelayHomePlaced {
        guard let data = self.read(Self.placedFile), let placed = try? JSONDecoder().decode(RelayHomePlaced.self, from: data) else {
            return RelayHomePlaced()
        }
        return placed
    }

    func notePlaced(key: String, family: String, now: Date = Date()) {
        var placed = self.readPlaced()
        let before = placed
        placed.note(key: key, family: family, now: Int64(now.timeIntervalSince1970 * 1000.0))
        if placed.keys.keys.sorted() != before.keys.keys.sorted() || placed.keys[key]?.families != before.keys[key]?.families || (now.timeIntervalSince1970 * 1000.0) - Double(before.keys[key]?.seen ?? 0) > 3600 * 1000 {
            if let data = try? JSONEncoder().encode(placed) {
                self.write(data, to: Self.placedFile)
            }
        }
    }
}

/// What a widget shows for a key (review decision 3): the newer of the app's catalog item and the extension's fetched
/// copy (by the server's `updated_at`, then `data_rev`), with the overlay's unacknowledged score taps applied. Pure.
public enum RelayHomeResolve {
    public enum Result: Equatable {
        case item(RelayHomeItem)
        /// The key's account is not signed in (not in the catalog), or its session was refused.
        case signedOut
        /// Neither copy has the card.
        case removed
    }

    public static func resolve(key: String, catalog: RelayHomeCatalog, fetched: RelayHomeFetched?, overlay: RelayHomeOverlay, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)) -> Result {
        guard let account = RelayHomeKey.account(of: key), catalog.account(account) != nil else {
            return .signedOut
        }
        if let fetched, fetched.account == account, fetched.unauthorized, fetched.fetchedAt > catalog.writtenAt {
            return .signedOut
        }
        let fromCatalog = catalog.item(key)
        // The fetched copy speaks for the whole account when it is newer than the catalog: a card missing from it is
        // gone (removed after the app last wrote).
        let fetchedNewer = fetched.map { $0.account == account && !$0.unauthorized && $0.fetchedAt > catalog.writtenAt } ?? false
        let fromFetched = fetched?.account == account ? fetched?.items.first(where: { $0.key == key }) : nil
        var chosen: RelayHomeItem?
        switch (fromCatalog, fromFetched) {
        case let (a?, b?):
            if b.updatedAt != a.updatedAt {
                chosen = b.updatedAt > a.updatedAt ? b : a
            } else {
                chosen = (b.dataRev ?? 0) >= (a.dataRev ?? 0) ? b : a
            }
            if (chosen?.checkedAt ?? 0) < max(a.checkedAt ?? 0, b.checkedAt ?? 0) {
                chosen?.checkedAt = max(a.checkedAt ?? 0, b.checkedAt ?? 0)
            }
        case let (a?, nil):
            chosen = fetchedNewer ? nil : a
        case let (nil, b?):
            // The catalog lacks it: only a copy fetched after the catalog was written may still show it (a card the
            // app has not seen yet); an older copy is a card the app already saw removed (review fix 1).
            chosen = fetchedNewer ? b : nil
        case (nil, nil):
            chosen = nil
        }
        guard var item = chosen else {
            return .removed
        }
        if let expiresAt = item.expiresAt, expiresAt <= now {
            return .removed
        }
        // An op the server answered for is in every copy from that answer on (HOME-014): it stays in the overlay only
        // until the extension removes it, just after writing the answer.
        var ackedAt: [String: Int64] = [:]
        if let fetched, fetched.account == account {
            for ack in fetched.acked ?? [] {
                ackedAt[ack.opId] = ack.dataRev
            }
        }
        let itemRev = item.dataRev ?? 0
        let ops = overlay.ops(for: key).filter { op in
            guard let rev = ackedAt[op.opId] else {
                return true
            }
            return itemRev < rev
        }
        if !ops.isEmpty, item.template == "scoreboard" {
            item.fields = RelayHomeOverlay.apply(ops, to: item.fields)
        } else if !ops.isEmpty, item.template == "list" {
            item.fields = RelayHomeOverlay.applyRows(ops, to: item.fields)
        }
        return .item(item)
    }
}
