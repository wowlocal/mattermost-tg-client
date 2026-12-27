import Foundation

/// One read of a task page's state (the WebKit side makes it: CloudWebPage). A nil part was not read this time (a cheap
/// read: cookies and the URL only; IndexedDB and Cache Storage only when they changed).
public struct CloudPageSnapshot: Equatable, Sendable {
    public var url: String
    /// `scheme://host[:port]` of the page.
    public var origin: String
    /// Cookie key (`CloudSite.cookieKey`) → the encoded cookie (`CloudCookieCodec`), of the hosts in play.
    public var cookies: [String: CloudJSON]
    public var localStorage: [String: String]?
    public var sessionStorage: [String: String]?
    public var indexedDB: [CloudJSON]?
    public var cacheStorage: [CloudJSON]?
    public var nonExtractableKeys: Bool?
    /// Local diagnosis only. Never include a database name or data in this field.
    var captureIssue: CloudTransferDiagnostics.Code?
    /// `pageState`, `hosts`, `history`, `observed`, `viewport`, `phoneSignature`, `phoneProbe`, … (the wire's delta
    /// fields besides cookies and origins; `url` is added from `url`).
    public var misc: [String: CloudJSON]

    public init(url: String, origin: String, cookies: [String: CloudJSON] = [:], localStorage: [String: String]? = nil, sessionStorage: [String: String]? = nil, indexedDB: [CloudJSON]? = nil, cacheStorage: [CloudJSON]? = nil, nonExtractableKeys: Bool? = nil, misc: [String: CloudJSON] = [:]) {
        self.url = url
        self.origin = origin
        self.cookies = cookies
        self.localStorage = localStorage
        self.sessionStorage = sessionStorage
        self.indexedDB = indexedDB
        self.cacheStorage = cacheStorage
        self.nonExtractableKeys = nonExtractableKeys
        self.misc = misc
    }

    /// Why the page read again after a protected upload is no longer the one that was sent (nil: it still is): another
    /// address, other cookies, or an edited form. The page's stores are left out on purpose: they are sent as one copy
    /// taken behind the network fence, a live page never stops writing to them, and the cloud checks the sign-in
    /// before it takes the page over (a refusal leaves the tab here).
    func returnChange(to current: CloudPageSnapshot) -> CloudTransferDiagnostics.Code? {
        if self.url != current.url || self.origin != current.origin {
            return .changedPage
        }
        if Self.signIn(self.cookies) != Self.signIn(current.cookies) {
            return .changedCookies
        }
        if self.misc["pageState"]?["fields"] != current.misc["pageState"]?["fields"] {
            return .changedInput
        }
        return nil
    }

    /// The cookies without their lifetimes: sites renew those on a timer, and the sign-in stays the same.
    private static func signIn(_ cookies: [String: CloudJSON]) -> [String: CloudJSON] {
        return cookies.mapValues { cookie in
            guard case var .object(fields) = cookie else { return cookie }
            fields["expires"] = nil
            return .object(fields)
        }
    }

    /// The hosts in play the snapshot named (`misc.hosts`).
    public var hosts: [String] {
        return self.misc["hosts"]?.arrayValue?.compactMap { $0.stringValue } ?? []
    }
}

/// What the cloud's shadow of one page has, as far as the phone knows (what it sent and the service acknowledged):
/// enough to send only what changed, and the base of the take-back's merges (cookie values, storage hashes, store
/// hashes).
public struct CloudShadowMirror: Equatable, Codable, Sendable {
    public struct OriginSize: Equatable, Codable, Sendable {
        public var localStorage = 0
        public var sessionStorage = 0
        public var indexedDB = 0
        public var cacheStorage = 0

        public init() {
        }

        public var total: Int {
            return self.localStorage + self.sessionStorage + self.indexedDB + self.cacheStorage
        }
    }

    /// Cookie key → `CloudMerge.hash` of the encoded cookie's JSON (any change of value, expiry or flags is a change).
    public var cookies: [String: String] = [:]
    /// Cookie key → `CloudMerge.hash(value)`: the base of the three-way cookie merge. Hashes only, like every other
    /// field, so the mirror can be kept on disk across a process death (no cookie value is ever written there).
    public var cookieValues: [String: String] = [:]
    /// Origin → key → `CloudMerge.hash(value)`.
    public var localStorage: [String: [String: String]] = [:]
    public var sessionStorage: [String: [String: String]] = [:]
    /// Origin → `CloudMerge.storeKey` → hash.
    public var stores: [String: [String: String]] = [:]
    /// Origin → hash of its Cache Storage dump.
    public var caches: [String: String] = [:]
    /// Delta field → `CloudMerge.hash` of its JSON (hashes only: `pageState` carries typed field values).
    public var misc: [String: String] = [:]
    /// Origin → what the shadow holds of it (bytes of JSON).
    public var sizes: [String: OriginSize] = [:]
    /// Every host the page named while synced (the import filter's hosts).
    public var hosts: Set<String> = []

    public init() {
    }

    enum CodingKeys: String, CodingKey {
        case cookies, cookieValues, localStorage, sessionStorage, stores, caches, misc, sizes, hosts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.cookies = c.value(.cookies, [:])
        self.cookieValues = c.value(.cookieValues, [:])
        self.localStorage = c.value(.localStorage, [:])
        self.sessionStorage = c.value(.sessionStorage, [:])
        self.stores = c.value(.stores, [:])
        self.caches = c.value(.caches, [:])
        // A mirror saved before misc held hashes kept the JSON itself (typed field values): hashed on the way in, so
        // the next save drops it.
        self.misc = c.value(.misc, [String: String]()).mapValues { CloudMerge.isHash($0) ? $0 : CloudMerge.hash($0) }
        self.sizes = c.value(.sizes, [:])
        self.hosts = c.value(.hosts, [])
    }

    /// The shadow's size for an origin.
    public func size(of origin: String) -> Int {
        return self.sizes[origin]?.total ?? 0
    }
}

/// A delta and the mirror it leads to once the service acknowledges it.
public struct CloudDeltaResult: Equatable {
    /// The wire's `d`: `cookies_up` (each with `key`), `cookies_del`, `origins: {origin: {ls_set, ls_del, ss_set,
    /// ss_del, localStorage_full, sessionStorage_full, indexedDB, cacheStorage, nonExtractableKeys}}`, `url`,
    /// `pageState`, `hosts`, `history`, `observed`, `viewport`, `deviceProfile`, `phoneSignature`, `phoneProbe`.
    public var delta: [String: CloudJSON]
    public var mirror: CloudShadowMirror
    /// The JSON size of the whole delta.
    public var bytes: Int
    /// The JSON size of its origin part (what the per-origin budget counts).
    public var originBytes: Int

    public var isEmpty: Bool {
        return self.delta.isEmpty
    }
}

public enum CloudDelta {
    /// The delta from `mirror` to `snapshot`. `full`: everything again (the service asked, the socket reconnected, an
    /// acknowledgement timed out), replacing the shadow.
    public static func compute(snapshot: CloudPageSnapshot, mirror old: CloudShadowMirror, full: Bool, measureFrame: Bool = true) -> CloudDeltaResult {
        var mirror = old
        var delta: [String: CloudJSON] = [:]
        if full {
            mirror.cookies = [:]
            mirror.cookieValues = [:]
            mirror.misc = [:]
        }
        // Cookies of the hosts in play.
        var up: [CloudJSON] = []
        for key in snapshot.cookies.keys.sorted() {
            guard let cookie = snapshot.cookies[key] else {
                continue
            }
            let text = CloudMerge.hash(CloudJSON.canonicalString(cookie.any))
            if mirror.cookies[key] != text {
                var object = cookie.objectValue ?? [:]
                object["key"] = .string(key)
                up.append(.object(object))
                mirror.cookies[key] = text
            }
            mirror.cookieValues[key] = CloudMerge.hash(cookie["value"]?.stringValue ?? "")
        }
        let gone = mirror.cookies.keys.filter { snapshot.cookies[$0] == nil }.sorted()
        for key in gone {
            mirror.cookies[key] = nil
            mirror.cookieValues[key] = nil
        }
        if !up.isEmpty {
            delta["cookies_up"] = .array(up)
        }
        if !gone.isEmpty {
            delta["cookies_del"] = .array(gone.map { .string($0) })
        }
        // The page's origin.
        let origin = snapshot.origin
        var part: [String: CloudJSON] = [:]
        var size = mirror.sizes[origin] ?? CloudShadowMirror.OriginSize()
        func area(_ now: [String: String]?, prefix: String, fullName: String, hashes: inout [String: [String: String]], size: inout Int) {
            guard let now else {
                return
            }
            let sent = full ? [:] : (hashes[origin] ?? [:])
            var nowHashes: [String: String] = [:]
            var bytes = 0
            var set: [String: CloudJSON] = [:]
            for (key, value) in now {
                let hash = CloudMerge.hash(value)
                nowHashes[key] = hash
                bytes += key.utf8.count + value.utf8.count
                if sent[key] != hash {
                    set[key] = .string(value)
                }
            }
            if full {
                part[fullName] = .object(now.mapValues { .string($0) })
            } else {
                let removed = sent.keys.filter { now[$0] == nil }.sorted()
                if !set.isEmpty {
                    part[prefix + "_set"] = .object(set)
                }
                if !removed.isEmpty {
                    part[prefix + "_del"] = .array(removed.map { .string($0) })
                }
            }
            hashes[origin] = nowHashes
            size = bytes
        }
        area(snapshot.localStorage, prefix: "ls", fullName: "localStorage_full", hashes: &mirror.localStorage, size: &size.localStorage)
        area(snapshot.sessionStorage, prefix: "ss", fullName: "sessionStorage_full", hashes: &mirror.sessionStorage, size: &size.sessionStorage)
        if let databases = snapshot.indexedDB {
            let hashes = CloudMerge.storeHashes(databases)
            if full || mirror.stores[origin] != hashes {
                part["indexedDB"] = .array(databases)
                if let nonExtractable = snapshot.nonExtractableKeys {
                    part["nonExtractableKeys"] = .bool(nonExtractable)
                }
            }
            mirror.stores[origin] = hashes
            size.indexedDB = CloudJSON.canonical(CloudJSON.array(databases).any).count
        }
        if let caches = snapshot.cacheStorage {
            let hash = CloudMerge.hash(json: CloudJSON.array(caches).any)
            if full || mirror.caches[origin] != hash {
                part["cacheStorage"] = .array(caches)
            }
            mirror.caches[origin] = hash
            size.cacheStorage = CloudJSON.canonical(CloudJSON.array(caches).any).count
        }
        mirror.sizes[origin] = size
        var originBytes = 0
        if !part.isEmpty {
            let object = CloudJSON.object([origin: .object(part)])
            delta["origins"] = object
            originBytes = CloudJSON.canonical(object.any).count
        }
        // The page's address, its state, the hosts in play, …
        var misc = snapshot.misc
        misc["url"] = .string(snapshot.url)
        for key in misc.keys.sorted() {
            guard let value = misc[key] else {
                continue
            }
            // A hash, never the JSON: `pageState` holds what the person typed, and the mirror is kept on disk.
            let hash = CloudMerge.hash(CloudJSON.canonicalString(value.any))
            if full || mirror.misc[key] != hash {
                delta[key] = value
                mirror.misc[key] = hash
            }
        }
        if snapshot.misc["hosts"] != nil {
            // The page's hosts in play now (CloudHostsInPlay): replaced, not grown.
            mirror.hosts = Set(snapshot.hosts.map { $0.lowercased() })
        }
        if let host = URL(string: snapshot.url)?.host?.lowercased() {
            mirror.hosts.insert(host)
        }
        let bytes = !measureFrame || delta.isEmpty ? 0 : CloudJSON.canonical(CloudJSON.object(delta).any).count
        return CloudDeltaResult(delta: delta, mirror: mirror, bytes: bytes, originBytes: originBytes)
    }
}

/// The byte budgets of warm sync (finding 10): 256 KB per origin per minute, and 2 MB per origin in the shadow. Over
/// either, the page is kept on the phone ("too much page data").
public struct CloudBudget: Equatable, Sendable {
    public static let bytesPerMinute = 256 * 1024
    public static let shadowLimit = 2 * 1024 * 1024
    public static let window: TimeInterval = 60.0

    public enum Verdict: Equatable, Sendable {
        case ok
        /// The origin sent this much within the last minute, with the delta.
        case overRate(Int)
        /// The shadow would hold this much of the origin.
        case overSize(Int)

        public var isOK: Bool {
            return self == .ok
        }

        /// The row's words.
        public var reason: String? {
            switch self {
            case .ok:
                return nil
            case .overRate:
                return "too much page data (over 256 KB a minute)"
            case let .overSize(bytes):
                return bytes > CloudReturnUpload.maximumBytes ? "return page too large" : "too much page data (over 2 MB)"
            }
        }
    }

    /// Only automatic background transfers count against shadow budgets.
    /// A protected handback is a one-shot upload with its own receipt.
    public enum Lane: Equatable, Sendable {
        case warm, initial, handback

        public static func forFrame(full: Bool, returning: Bool, bytes: Int) -> Lane {
            if returning { return .handback }
            return full && bytes > CloudBudget.bytesPerMinute ? .initial : .warm
        }

        fileprivate var limit: Int {
            switch self {
            case .warm: return CloudBudget.bytesPerMinute
            case .initial: return CloudBudget.shadowLimit
            case .handback: return .max
            }
        }
    }

    struct Sent: Equatable, Sendable {
        var lane: Lane
        var at: Date
        var bytes: Int
    }

    var sent: [String: [Sent]] = [:]

    public init() {
    }

    /// What the origin sent within the window before `now`.
    public func sentInWindow(origin: String, now: Date, lane: Lane = .warm) -> Int {
        return (self.sent[origin] ?? []).filter { $0.lane == lane && now.timeIntervalSince($0.at) < CloudBudget.window }.reduce(0) { $0 + $1.bytes }
    }

    /// May a delta of `bytes` for `origin` go out, with the shadow then holding `shadowSize` of it.
    public func check(origin: String, bytes: Int, shadowSize: Int, now: Date, lane: Lane = .warm) -> Verdict {
        if lane == .handback { return .ok }
        if max(bytes, shadowSize) > CloudBudget.shadowLimit {
            return .overSize(max(bytes, shadowSize))
        }
        let total = self.sentInWindow(origin: origin, now: now, lane: lane) + bytes
        if total > lane.limit {
            return .overRate(total)
        }
        return .ok
    }

    public mutating func record(origin: String, bytes: Int, now: Date, lane: Lane = .warm) {
        guard lane != .handback, bytes > 0 else {
            return
        }
        var list = (self.sent[origin] ?? []).filter { now.timeIntervalSince($0.at) < CloudBudget.window }
        list.append(Sent(lane: lane, at: now, bytes: bytes))
        self.sent[origin] = list
    }
}
