import Foundation

/// Fragments of one UTF-8 sync frame. A part receipt never authorizes
/// ownership. Only the complete frame can produce a final receipt.
struct CloudReturnUpload: Sendable {
    static let chunkBytes = 512 * 1024
    static let maximumBytes = 32 * 1024 * 1024
    /// What the page's stores may take of it: the rest is for cookies, the form and what is written meanwhile.
    private static let storageBytes = 30 * 1024 * 1024
    /// The service takes 40 MiB for all the tabs of one return.
    private static let batchStorageBytes = 38 * 1024 * 1024

    static func storageRoom(tabs: Int) -> Int {
        return min(Self.storageBytes, Self.batchStorageBytes / max(1, tabs))
    }

    let bytes: Data
    let site: String
    let key: String
    let seq: Int
    let token: String

    func part(at offset: Int) async -> (text: String, end: Int)? {
        await Task.detached(priority: .userInitiated) { () -> (String, Int)? in
            guard offset >= 0, offset < bytes.count else { return nil }
            let end = min(offset + Self.chunkBytes, bytes.count)
            let fields: [String: Any] = ["t": "sync_part", "site": site, "page": key, "seq": seq,
                "return_snapshot": token, "offset": offset, "total": bytes.count,
                "chunk": bytes[offset ..< end].base64EncodedString()]
            guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes]) else { return nil }
            return (String(decoding: data, as: UTF8.self), end)
        }.value
    }
}

/// A worker receives immutable values only. WebKit, socket ownership, sequence
/// numbers and byte accounting stay on the main actor.
struct CloudPreparedFrame: Sendable {
    let text: String?
    let upload: CloudReturnUpload?
    let mirror: CloudShadowMirror
    let originBytes: Int
    let lane: CloudBudget.Lane
    let verdict: CloudBudget.Verdict

    static func prepare(_ snapshot: CloudPageSnapshot, mirror: CloudShadowMirror, budget: CloudBudget,
                        site: String, key: String, base: Int, full: Bool, receipt: String?) async -> Self {
        return await Task.detached(priority: receipt == nil ? .utility : .userInitiated) {
            autoreleasepool {
                assert(!Thread.isMainThread)
                let delta = CloudDelta.compute(snapshot: snapshot, mirror: mirror, full: full, measureFrame: false)
                let bytes = delta.originBytes
                let lane = CloudBudget.Lane.forFrame(full: full, returning: receipt != nil, bytes: bytes)
                var verdict = budget.check(origin: snapshot.origin, bytes: bytes,
                                           shadowSize: delta.mirror.size(of: snapshot.origin), now: Date(), lane: lane)
                var text: String?
                if verdict.isOK && (full || !delta.isEmpty) {
                    var fields = delta.delta
                    if let receipt { fields["returnSnapshot"] = .string(receipt) }
                    text = CloudSocketOutgoing.sync(site: site, page: key, seq: base + 1,
                        base: full ? nil : base, full: full, delta: .object(fields)).encoded()
                }
                var upload: CloudReturnUpload?
                if let receipt, let content = text, content.utf8.count > CloudReturnUpload.chunkBytes {
                    text = nil
                    if content.utf8.count > CloudReturnUpload.maximumBytes {
                        verdict = .overSize(content.utf8.count)
                    } else {
                        upload = CloudReturnUpload(bytes: Data(content.utf8), site: site, key: key, seq: base + 1, token: receipt)
                    }
                }
                return Self(text: text, upload: upload, mirror: delta.mirror, originBytes: bytes, lane: lane, verdict: verdict)
            }
        }.value
    }
}
