import Foundation
import CryptoKit

/// The merges of a take-back (docs/relay-cloud-handoff.md, "Storage written while offline"). Pure: the WebKit side
/// (CloudTransfer) reads the phone's state, asks these what to write, and writes it.
///
/// The base is what the phone last synced to the cloud's shadow (`CloudShadowMirror`): a cookie's value, a storage
/// key's hash, an IndexedDB store's hash. Against it each side either changed a value or did not.
public enum CloudMerge {
    /// The hash of a value as the mirror keeps it (8 bytes of SHA-256, hex). An absent value has its own mark.
    public static func hash(_ value: String?) -> String {
        guard let value else {
            return CloudMerge.absent
        }
        return SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func hash(data: Data) -> String {
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The hash of any JSON value (sorted keys).
    public static func hash(json value: Any?) -> String {
        return CloudMerge.hash(data: CloudJSON.canonical(value))
    }

    public static let absent = "-"

    /// A value `hash` made (16 lower-case hex digits, or the absent mark).
    public static func isHash(_ text: String) -> Bool {
        return text == CloudMerge.absent || (text.utf8.count == 16 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
    }

    // MARK: Cookies: three-way

    public struct CookieOutcome: Equatable {
        /// The cloud's cookies to write (encoded, as CloudCookieCodec decodes them).
        public var set: [CloudJSON] = []
        /// Keys (`CloudSite.cookieKey`) of the phone's cookies to delete.
        public var delete: [String] = []
        /// Cookies only the phone changed since the base: the phone's value stays.
        public var keptPhone: [String] = []
        /// Left out by the import filter.
        public var filtered = 0
    }

    /// The cloud's cookies win, except a cookie only the phone changed since the base (the cloud's value is still the
    /// base); a cookie the cloud deleted goes only when the phone has not changed it since the base.
    /// `phone`: cookie key → the phone's value now. `base`: cookie key → `CloudMerge.hash` of the value at the last sync.
    public static func cookies(cloud: [CloudJSON], deleted: [CloudJSON], phone: [String: String], base: [String: String], filter: CloudImportFilter?) -> CookieOutcome {
        var outcome = CookieOutcome()
        for cookie in cloud {
            guard let name = cookie["name"]?.stringValue, let domain = cookie["domain"]?.stringValue else {
                continue
            }
            if let filter, !filter.allows(cookieDomain: domain) {
                outcome.filtered += 1
                continue
            }
            let key = CloudSite.cookieKey(name: name, domain: domain, path: cookie["path"]?.stringValue)
            let value = cookie["value"]?.stringValue
            if let have = phone[key], let was = base[key], CloudMerge.hash(have) != was, CloudMerge.hash(value ?? "") == was {
                outcome.keptPhone.append(key)
                continue
            }
            // The same value as the phone's is still written, so its flags and expiry follow the cloud's.
            outcome.set.append(cookie)
        }
        for cookie in deleted {
            guard let name = cookie["name"]?.stringValue, let domain = cookie["domain"]?.stringValue else {
                continue
            }
            if let filter, !filter.allows(cookieDomain: domain) {
                outcome.filtered += 1
                continue
            }
            let key = CloudSite.cookieKey(name: name, domain: domain, path: cookie["path"]?.stringValue)
            guard let have = phone[key] else {
                continue
            }
            if let was = base[key], CloudMerge.hash(have) != was {
                // The phone changed it since: it stays.
                outcome.keptPhone.append(key)
                continue
            }
            outcome.delete.append(key)
        }
        return outcome
    }

    // MARK: localStorage / sessionStorage: per key

    public struct StorageOutcome: Equatable {
        /// The area as it is written back (replacing what the origin has).
        public var merged: [String: String] = [:]
        /// Keys changed only on the phone since the base: the phone's value (or its deletion) stays.
        public var keptPhone: [String] = []
        /// Keys changed only in the cloud: the cloud's.
        public var tookCloud: [String] = []
        /// Keys changed on both: the cloud's (it held the site's session), logged.
        public var conflicts: [String] = []

        /// Nothing of the phone's differs from what is written.
        public func isSame(as phone: [String: String]) -> Bool {
            return self.merged == phone
        }
    }

    /// One area of one origin. `base`: key → `hash(value)` at the last sync (a key missing from it was absent).
    public static func storage(phone: [String: String], cloud: [String: String], base: [String: String]) -> StorageOutcome {
        var outcome = StorageOutcome()
        let keys = Set(phone.keys).union(cloud.keys).union(base.keys)
        for key in keys.sorted() {
            let was = base[key] ?? CloudMerge.absent
            let phoneValue = phone[key]
            let cloudValue = cloud[key]
            let phoneChanged = CloudMerge.hash(phoneValue) != was
            let cloudChanged = CloudMerge.hash(cloudValue) != was
            let chosen: String?
            if phoneChanged, !cloudChanged {
                chosen = phoneValue
                outcome.keptPhone.append(key)
            } else if cloudChanged, !phoneChanged {
                chosen = cloudValue
                outcome.tookCloud.append(key)
            } else if phoneChanged, cloudChanged {
                chosen = cloudValue
                if phoneValue != cloudValue {
                    outcome.conflicts.append(key)
                }
            } else {
                // Neither changed: both are the base (equal), whichever is present.
                chosen = cloudValue ?? phoneValue
            }
            if let chosen {
                outcome.merged[key] = chosen
            }
        }
        return outcome
    }

    // MARK: IndexedDB: per store

    /// `db\u{1}store`: a store's key in the mirror.
    public static func storeKey(db: String, store: String) -> String {
        return db + "\u{1}" + store
    }

    /// The hash of every store of a transfer.js `indexedDB` dump: storeKey → hash of the store (its schema and
    /// records).
    public static func storeHashes(_ databases: [CloudJSON]) -> [String: String] {
        var out: [String: String] = [:]
        for database in databases {
            guard let name = database["name"]?.stringValue else {
                continue
            }
            for store in database["stores"]?.arrayValue ?? [] {
                guard let storeName = store["name"]?.stringValue else {
                    continue
                }
                out[CloudMerge.storeKey(db: name, store: storeName)] = CloudMerge.hash(json: store.any)
            }
        }
        return out
    }

    public struct IndexedDBOutcome: Equatable {
        /// The cloud's databases with only the stores it changed (written with transfer.js `seedStores`: each listed
        /// store is cleared and refilled; the others are left as the phone has them).
        public var write: [CloudJSON] = []
        public var tookCloud: [String] = []
        public var keptPhone: [String] = []
    }

    /// The cloud's store when it changed there since the base, else the phone's (left alone). A store the cloud does
    /// not have is left alone too (a store it could not export, or deleted: the phone's stays).
    public static func indexedDB(cloud: [CloudJSON], base: [String: String]) -> IndexedDBOutcome {
        var outcome = IndexedDBOutcome()
        for database in cloud {
            guard case var .object(object) = database, let name = object["name"]?.stringValue else {
                continue
            }
            var stores: [CloudJSON] = []
            for store in object["stores"]?.arrayValue ?? [] {
                guard let storeName = store["name"]?.stringValue else {
                    continue
                }
                let key = CloudMerge.storeKey(db: name, store: storeName)
                if CloudMerge.hash(json: store.any) != base[key] {
                    stores.append(store)
                    outcome.tookCloud.append(key)
                } else {
                    outcome.keptPhone.append(key)
                }
            }
            if !stores.isEmpty {
                object["stores"] = .array(stores)
                outcome.write.append(.object(object))
            }
        }
        return outcome
    }
}

/// HTTPCookie ↔ the wire's cookie object (the prototype's encoding, from the relay/agent-remote spike): HttpOnly and
/// the CHIPS partition (`StoragePartition`) included. Values are secrets: callers report names and counts only.
public enum CloudCookieCodec {
    public static func encode(_ cookie: HTTPCookie) -> [String: Any] {
        var out: [String: Any] = [
            "name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path,
            "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly, "session": cookie.isSessionOnly,
            "hostOnly": !cookie.domain.hasPrefix(".")
        ]
        if let expires = cookie.expiresDate {
            out["expires"] = expires.timeIntervalSince1970
        }
        // HTTPCookie has lax and strict only: None and unset both come back nil; the service maps that per engine.
        if let sameSite = cookie.sameSitePolicy {
            out["sameSite"] = sameSite.rawValue.lowercased()
        }
        // CHIPS: the partition (top-level site) of a partitioned cookie; WebKit keeps it in this property.
        if let partition = cookie.properties?[HTTPCookiePropertyKey("StoragePartition")] as? String, !partition.isEmpty {
            out["partition"] = partition
        }
        return out
    }

    public static func decode(_ object: [String: Any]) -> HTTPCookie? {
        guard let name = object["name"] as? String, let value = object["value"] as? String, var domain = object["domain"] as? String else {
            return nil
        }
        if name.hasPrefix("__Host-"), domain.hasPrefix(".") {
            // __Host- is host-only by definition.
            domain.removeFirst()
        }
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: (object["path"] as? String) ?? "/"]
        if (object["secure"] as? Bool) == true || name.hasPrefix("__Host-") || name.hasPrefix("__Secure-") {
            properties[.secure] = "TRUE"
        }
        let session = (object["session"] as? Bool) == true
        if let expires = (object["expires"] as? NSNumber)?.doubleValue, !session {
            properties[.expires] = Date(timeIntervalSince1970: expires)
        }
        if session {
            properties[.discard] = "TRUE"
        }
        if let sameSite = object["sameSite"] as? String, sameSite == "lax" || sameSite == "strict" {
            properties[HTTPCookiePropertyKey("SameSite")] = sameSite
        }
        if (object["httpOnly"] as? Bool) == true {
            properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
        }
        if let partition = object["partition"] as? String, !partition.isEmpty {
            properties[HTTPCookiePropertyKey("StoragePartition")] = partition
        }
        return HTTPCookie(properties: properties)
    }

    public static func key(_ cookie: HTTPCookie) -> String {
        return CloudSite.cookieKey(name: cookie.name, domain: cookie.domain, path: cookie.path)
    }
}
