import Foundation

/// A worker receives immutable values only. WebKit, socket ownership, sequence
/// numbers and byte accounting stay on the main actor.
struct CloudPreparedFrame: Sendable {
    let text: String?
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
                let verdict = budget.check(origin: snapshot.origin, bytes: bytes,
                                           shadowSize: delta.mirror.size(of: snapshot.origin), now: Date(), lane: lane)
                var text: String?
                if verdict.isOK && (full || !delta.isEmpty) {
                    var fields = delta.delta
                    if let receipt { fields["returnSnapshot"] = .string(receipt) }
                    text = CloudSocketOutgoing.sync(site: site, page: key, seq: base + 1,
                        base: full ? nil : base, full: full, delta: .object(fields)).encoded()
                }
                return Self(text: text, mirror: delta.mirror, originBytes: bytes, lane: lane, verdict: verdict)
            }
        }.value
    }

    static func matches(_ sent: CloudPageSnapshot, _ current: CloudPageSnapshot) async -> Bool {
        return await Task.detached(priority: .userInitiated) {
            assert(!Thread.isMainThread)
            return sent.sameReturnState(as: current)
        }.value
    }
}
