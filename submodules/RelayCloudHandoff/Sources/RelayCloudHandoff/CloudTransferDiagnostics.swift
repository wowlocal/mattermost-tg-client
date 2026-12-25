import Foundation
import CryptoKit

/// The app's diagnostic logger owns retention and opt-in. Never forward a
/// WebView message, URL, command, credential or arbitrary error string here.
public enum CloudTransferDiagnostics {
    public static let tag = "RelayHandoff"

    public enum Phase: String, Codable, Sendable {
        case start, eligibility, fence, settle, capture, encode, upload, verify, commit, owner, finish
    }

    public enum Code: String, Codable, Sendable {
        case manual, retry, automatic, agent, consent, background, started, ready, progress, success, failed
        case disabled, noPage, keptLocal, userControl, busy, pending, pageAsleep, notSettled
        case offline, disconnected, timeout, cancelled, missingSource, wrongDocument, storageIncomplete
        case missingStorage, nonPortableKeys, skippedDatabase, changedCookies, changedStorage, changedDatabase
        case changedInput, changedPage, changedCache, invalidSnapshot, verificationMismatch, tooLarge, rateLimit
        case refused, signIn, permission, capacity, wrongAttempt, badReply, stale, notConfirmed, notSaved

        /// The other side is untrusted. Do not copy its detail into logs.
        public static func refusal(_ value: String?) -> Code {
            switch value {
            case "snapshot_size", "return page too large", "return batch too large", "origin exceeds 2 MiB": return .tooLarge
            case "snapshot_rate", "sync rate limit": return .rateLimit
            case "login_required": return .signIn
            case "not_allowed": return .permission
            case "kept_on_phone": return .keptLocal
            case "cloud_full", "return capacity": return .capacity
            case "cloud_unavailable": return .offline
            case "upload out of order", "duplicate upload", "not_on_phone": return .stale
            case "incomplete return": return .storageIncomplete
            case "page changed": return .changedPage
            case "refused": return .refused
            default: return .notConfirmed
            }
        }
    }

    /// The one-shot receipt is an opaque capability. Only its domain-separated
    /// short fingerprint is shared with the worker's diagnostics.
    static func fingerprint(_ receipt: String) -> String {
        let digest = SHA256.hash(data: Data(("relay.handoff.v1|" + receipt).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    struct Event: Codable, Sendable {
        let version: Int
        let utcMs: Int64
        let attempt: String
        let phase: Phase
        let code: Code
        let bytes: Int?
        let received: Int?
        let pages: Int?
        let status: Int?
        let elapsedMs: Int?

        var valid: Bool {
            version == 1 && utcMs > 0 && attempt.utf8.count == 16 &&
                attempt.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
                [bytes, received, pages, status, elapsedMs].allSatisfy { ($0 ?? 0) >= 0 }
        }
    }

    /// Install once in the app. A standalone package, test, or extension has no sink.
    private final class Writer: @unchecked Sendable {
        let queue = DispatchQueue(label: "org.relaychat.handoff.diagnostics", qos: .utility)
        var sink: (@Sendable (String) -> Void)?
    }
    private static let writer = Writer()

    public static func install(_ sink: (@Sendable (String) -> Void)?) {
        writer.queue.async { writer.sink = sink }
    }

    public static func record(_ receipt: String?, _ phase: Phase, _ code: Code, bytes: Int? = nil,
                              received: Int? = nil, pages: Int? = nil, status: Int? = nil, elapsedMs: Int? = nil) {
        guard let receipt, !receipt.isEmpty else { return }
        let utc = Int64(Date().timeIntervalSince1970 * 1000)
        writer.queue.async {
            guard let sink = writer.sink else { return }
            let event = Event(version: 1, utcMs: utc, attempt: fingerprint(receipt), phase: phase, code: code,
                              bytes: bytes, received: received, pages: pages, status: status, elapsedMs: elapsedMs)
            if event.valid, let encoded = try? JSONEncoder().encode(event) {
                sink(String(decoding: encoded, as: UTF8.self))
            }
        }
    }

    /// Drain into the app logger before its file flush on the export queue.
    public static func flush() {
        writer.queue.sync {}
    }

    /// Newest files first. Decode into a closed schema before extracting an
    /// independent JSONL timeline. Unknown fields never reach the export.
    public struct Export {
        private var entries: [Event] = []
        public init() {}

        public mutating func add(log: String) {
            guard entries.count < 1500, log.contains("[RelayHandoff] ") else { return }
            let decoder = JSONDecoder()
            for line in log.split(separator: "\n").reversed() where line.hasPrefix("[RelayHandoff] ") {
                guard line.utf8.count < 768, let start = line.firstIndex(of: "{"),
                      let event = try? decoder.decode(Event.self, from: Data(line[start...].utf8)), event.valid else { continue }
                entries.append(event)
                if entries.count >= 1500 { break }
            }
        }

        public var jsonLines: Data {
            var result = Data()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            for event in entries.reversed() {
                if let line = try? encoder.encode(event) {
                    result.append(line)
                    result.append(10)
                }
            }
            return result
        }
    }
}
