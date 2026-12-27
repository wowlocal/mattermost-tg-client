import Foundation

/// A short per-file queue for the hash-only merge base. A re-created
/// session sees the newest value immediately, even during a disk write.
/// A commit can await persistence without blocking UI or other accounts.
@MainActor
public final class CloudMirrorWrites {
    public typealias Value = [String: CloudShadowMirror]
    public static let shared = CloudMirrorWrites()
    private struct Job {
        let id: UUID
        let value: Value
        let work: Task<Bool, Never>
    }
    private var jobs: [URL: Job] = [:]
    private let persist: @Sendable (Value, URL) async -> Bool

    init(persist: @escaping @Sendable (Value, URL) async -> Bool = { write($0, $1) }) {
        self.persist = persist
    }

    public func latest(at url: URL) -> Value? {
        return self.jobs[url]?.value
    }

    public func save(_ value: Value, at url: URL) {
        let previous = self.jobs[url]?.work
        let persist = self.persist
        let id = UUID()
        let work = Task.detached(priority: .utility) {
            _ = await previous?.value
            return await persist(value, url)
        }
        self.jobs[url] = Job(id: id, value: value, work: work)
        Task { @MainActor [weak self] in
            if await work.value, self?.jobs[url]?.id == id {
                self?.jobs[url] = nil
            }
        }
    }

    public func flush(at url: URL) async -> Bool {
        var retried = false
        while let job = self.jobs[url] {
            let saved = await job.work.value
            if self.jobs[url]?.id == job.id {
                if saved {
                    self.jobs[url] = nil
                    return true
                }
                // Retry a transient write once, including a previous
                // failure whose hash-only snapshot has not changed.
                guard !retried, !Task.isCancelled else { return false }
                retried = true
                self.save(job.value, at: url)
            }
        }
        return true
    }

    nonisolated private static func write(_ value: Value, _ location: URL) -> Bool {
        assert(!Thread.isMainThread)
        do {
            var url = location
            if value.isEmpty {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            } else {
                let data = try JSONEncoder().encode(value)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try url.setResourceValues(values)
            }
            return true
        } catch {
            return false
        }
    }
}
