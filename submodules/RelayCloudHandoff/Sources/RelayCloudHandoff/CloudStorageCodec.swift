import Foundation

/// WebKit returns one JSON string. Decode and inspect large arrays off the
/// UI executor. Only value types cross the boundary, never the WebView.
enum CloudStorageCodec {
    struct Capture: Sendable {
        var snapshot: CloudPageSnapshot
        var viewport: CloudJSON?
        var visible: Bool
        var profile: CloudJSON?
    }

    private static func object(_ text: String) -> [String: Any]? {
        assert(!Thread.isMainThread)
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private static func strings(_ value: Any?) -> [String: String] {
        guard let input = value as? [String: Any] else { return [:] }
        return input.mapValues { ($0 as? String) ?? CloudJSON.canonicalString($0) }
    }

    static func capture(_ text: String, url: String, origin: String, big: Bool, phoneOnly: Set<String> = []) async -> Capture? {
        return await Task.detached(priority: .utility) { () -> Capture? in
            autoreleasepool {
                guard let dump = object(text), !dump.isEmpty else { return nil }
                let stateURL = (dump["pageState"] as? [String: Any])?["url"] as? String
                guard stateURL == nil || stateURL == url else { return nil }
                var snapshot = CloudPageSnapshot(url: url, origin: origin)
                if dump["storageTooLarge"] as? Bool == true {
                    snapshot.misc["storageTooLarge"] = .bool(true)
                    return Capture(snapshot: snapshot, visible: false)
                }
                guard dump["localStorage"] is [String: Any], dump["sessionStorage"] is [String: Any] else { return nil }
                snapshot.localStorage = strings(dump["localStorage"])
                snapshot.sessionStorage = strings(dump["sessionStorage"])
                if big {
                    snapshot.indexedDB = CloudJSON(any: dump["indexedDB"]).arrayValue
                    snapshot.cacheStorage = CloudJSON(any: dump["cacheStorage"]).arrayValue
                    snapshot.nonExtractableKeys = dump["nonExtractableKeys"] as? Bool
                    let partial = dump["storageIncomplete"] as? Bool == true || snapshot.nonExtractableKeys == true
                        || (dump["idbSkipped"] as? [Any])?.isEmpty != true || snapshot.indexedDB == nil
                        || snapshot.cacheStorage == nil
                    snapshot.misc["storageIncomplete"] = .bool(partial)
                    if partial {
                        if snapshot.nonExtractableKeys == true {
                            snapshot.captureIssue = .nonPortableKeys
                        } else if let skipped = dump["idbSkipped"] as? [Any], !skipped.isEmpty {
                            snapshot.captureIssue = .skippedDatabase
                        } else if snapshot.indexedDB == nil || snapshot.cacheStorage == nil {
                            snapshot.captureIssue = .missingStorage
                        } else {
                            snapshot.captureIssue = .storageIncomplete
                        }
                    }
                }
                snapshot.misc["pageState"] = CloudJSON(any: dump["pageState"])
                var observed = dump["observed"] as? [String: Any] ?? [:]
                if !phoneOnly.isEmpty, let origins = observed["origins"] as? [Any] {
                    observed["origins"] = origins.compactMap { item -> String? in
                        guard let url = item as? String, let site = CloudSite.site(ofURLString: url),
                              !phoneOnly.contains(site) else { return nil }
                        return url
                    }
                }
                snapshot.misc["observed"] = CloudJSON(any: observed)
                snapshot.misc["phoneSignature"] = CloudJSON(any: dump["signature"])
                let viewport = dump["viewport"] as? [String: Any]
                return Capture(snapshot: snapshot, viewport: CloudDeviceProfile.viewport(viewport),
                    visible: viewport?["hidden"] as? Bool == false,
                    profile: CloudDeviceProfile.collect(dump["deviceProfile"]))
            }
        }.value
    }

    struct Restore: Sendable {
        var seed: String
        var databases: String?
        var storeCount: Int
        var kept: [String]
        var conflicts: [String]
    }

    private static func encode(_ value: Any) -> String? {
        guard let bytes = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    static func restore(_ phoneText: String, origin: String, data: CloudJSON, base: CloudShadowMirror,
                        sessionStorage: Bool) async -> Restore? {
        return await Task.detached(priority: .userInitiated) { () -> Restore? in
            autoreleasepool {
                guard let phone = object(phoneText), phone["localStorage"] is [String: Any],
                      phone["storageIncomplete"] as? Bool != true else { return nil }
                let local = CloudMerge.storage(phone: strings(phone["localStorage"]),
                    cloud: strings(data["localStorage"]?.any), base: base.localStorage[origin] ?? [:])
                // A fresh tab has no changes relative to the old tab's sessionStorage.
                let session = CloudMerge.storage(phone: [:],
                    cloud: sessionStorage ? strings(data["sessionStorage"]?.any) : [:], base: [:])
                var seed: [String: Any] = ["localStorage": local.merged, "sessionStorage": session.merged]
                if let caches = data["cacheStorage"]?.arrayValue, !caches.isEmpty {
                    let content = CloudJSON.array(caches).any
                    if CloudMerge.hash(json: content) != base.caches[origin] { seed["cacheStorage"] = content }
                }
                let stores = CloudMerge.indexedDB(cloud: data["indexedDB"]?.arrayValue ?? [], base: base.stores[origin] ?? [:])
                guard let encoded = encode(seed) else { return nil }
                var databases: String?
                if !stores.write.isEmpty {
                    guard let text = encode(CloudJSON.array(stores.write).any) else { return nil }
                    databases = text
                }
                return Restore(seed: encoded, databases: databases, storeCount: stores.tookCloud.count,
                    kept: (local.keptPhone + session.keptPhone).map { "storage " + $0 },
                    conflicts: local.conflicts + session.conflicts)
            }
        }.value
    }
}
