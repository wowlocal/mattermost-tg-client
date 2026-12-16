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

    public init(account: String, rev: Int64, fetchedAt: Int64, items: [RelayHomeItem], unauthorized: Bool = false) {
        self.account = account
        self.rev = rev
        self.fetchedAt = fetchedAt
        self.items = items
        self.unauthorized = unauthorized
    }

    enum CodingKeys: String, CodingKey {
        case account
        case rev
        case fetchedAt = "fetched_at"
        case items
        case unauthorized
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

        public init(opId: String, key: String, side: Int, delta: Int, at: Int64) {
            self.opId = opId
            self.key = key
            self.side = side
            self.delta = delta
            self.at = at
        }

        enum CodingKeys: String, CodingKey {
            case opId = "op_id"
            case key
            case side
            case delta
            case at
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

    /// `fields` (a scoreboard's JSON text) with `ops` applied: each side's score moved by its deltas, clamped at 0.
    public static func apply(_ ops: [Op], to fields: String?) -> String? {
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
        let ops = overlay.ops(for: key)
        if !ops.isEmpty, item.template == "scoreboard" {
            item.fields = RelayHomeOverlay.apply(ops, to: item.fields)
        }
        return .item(item)
    }
}
