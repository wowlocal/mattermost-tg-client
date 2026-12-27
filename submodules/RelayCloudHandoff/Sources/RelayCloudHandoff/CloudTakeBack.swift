import Foundation

/// The sites whose final state may wait for this device in the service's mailbox (docs/relay-cloud-handoff.md,
/// "Durability": "the phone applies the mailbox when it brings a site back, and on launch for sites whose route went
/// back to it"). `GET /v2/cloud/routes` lists no `phone` route, so a site that came back while Relay was away (a service
/// restart, Stop, the setting turned off) is known only from here: every site this device committed or saw in the cloud,
/// with its tasks as the route last named them; and from the plugin's `pending_takeback` routes, for a site that never
/// left this device (a task that started in the cloud while Relay was closed). Kept on disk beside the merge bases (no values: names and addresses).
public struct CloudPendingTakeBacks: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        /// The route's tasks, as last known (the pages to restore).
        public var tasks: [CloudRouteTask]
        /// Unix ms when the site left the phone.
        public var since: Int64
        /// The route's epoch when the site left the phone: a mailbox older than it is an earlier hand-off's (stale).
        public var epoch: Int64
        /// A `pending_takeback` route's epoch: once taken back, `POST /v2/cloud/adopted` with it. Nil: this device's own
        /// hand-off (nothing to adopt).
        public var adopt: Int64?
        /// Taken back already; only the adoption is owed (nothing is applied again).
        public var owed: Bool

        public init(tasks: [CloudRouteTask], since: Int64, epoch: Int64 = 0, adopt: Int64? = nil, owed: Bool = false) {
            self.tasks = tasks
            self.since = since
            self.epoch = epoch
            self.adopt = adopt
            self.owed = owed
        }

        enum CodingKeys: String, CodingKey {
            case tasks, since, epoch, adopt, owed
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.tasks = c.value(.tasks, [])
            self.since = c.value(.since, Int64(0))
            self.epoch = c.value(.epoch, Int64(0))
            self.adopt = c.optional(.adopt)
            self.owed = c.value(.owed, false)
        }

        /// The mailbox is this hand-off's (not an earlier one's left with the service).
        public func accepts(mailboxEpoch: Int64) -> Bool {
            return mailboxEpoch >= self.epoch
        }
    }

    public private(set) var sites: [String: Entry] = [:]

    public init() {
    }

    public var isEmpty: Bool {
        return self.sites.isEmpty
    }

    /// A route this device learnt (an event, an answer): a site in the cloud, or committed by this device, is pending
    /// with the route's tasks (a task Stop or `close` took off the route goes from here too). A `phone` route changes
    /// nothing (the site is then due), except a `pending_takeback` one for this device (or none named): it is pending
    /// from then on, to adopt once taken back. True when something changed.
    @discardableResult
    public mutating func note(_ route: CloudRoute, deviceId: String, now: Int64) -> Bool {
        guard !route.site.isEmpty else {
            return false
        }
        let before = self.sites[route.site]
        switch route.state {
        case .moving, .cloud:
            self.sites[route.site] = Entry(tasks: route.tasks, since: before?.since ?? now, epoch: before?.epoch ?? route.epoch)
        case .committed:
            guard route.device == deviceId || route.device.isEmpty else {
                return false
            }
            if before == nil || !route.tasks.isEmpty {
                self.sites[route.site] = Entry(tasks: route.tasks.isEmpty ? (before?.tasks ?? []) : route.tasks, since: before?.since ?? now, epoch: before?.epoch ?? route.epoch)
            }
        case .phone:
            // A give-back no device took (Relay was closed: a task that started in the cloud, a hand-over there): this
            // device takes it back as a Bring back would, then adopts it. Any mailbox is this one's (the service keeps
            // one per site), so the entry's own epoch floor stays as it was (0 when the site never left this device).
            guard route.awaitsTakeback(by: deviceId) else {
                return false
            }
            if let before, before.owed, before.adopt == route.epoch {
                // Taken back already; only the adoption is owed (the plugin was not reached): not restored again.
                return false
            }
            // Exactly the route's tasks (the wire: a pending take-back reopens the route's tasks): none when the bot
            // ended its task in the cloud, whatever this device committed earlier. A page of the mailbox with no task on
            // the route gives only the site's cookies.
            self.sites[route.site] = Entry(tasks: route.tasks, since: before?.since ?? now, epoch: before?.epoch ?? 0, adopt: route.epoch)
        }
        return self.sites[route.site] != before
    }

    /// This device committed the site at `epoch` with these tasks: a new hand-off (an earlier one's entry is replaced).
    public mutating func noteCommitted(site: String, tasks: [CloudRouteTask], epoch: Int64, now: Int64) {
        guard !site.isEmpty else {
            return
        }
        self.sites[site] = Entry(tasks: tasks, since: now, epoch: epoch)
    }

    /// Pending sites this phone holds again (no route, or this device's `phone` route): their mailbox is applied. Read
    /// it only after the routes were asked (an empty table at launch says nothing).
    public func due(in table: CloudRouteTable, deviceId: String) -> [String] {
        return self.sites.keys.filter { table.isPhones(site: $0, deviceId: deviceId) }.sorted()
    }

    /// Pending sites another of the person's devices took back (it applies the mailbox): nothing for this one to do.
    public func heldElsewhere(in table: CloudRouteTable, deviceId: String) -> [String] {
        return self.sites.keys.filter { site in
            guard table.route(site: site) == nil, let holder = table.phoneHolders[site] else {
                return false
            }
            return !holder.isEmpty && holder != deviceId
        }.sorted()
    }

    public func entry(site: String) -> Entry? {
        return self.sites[site]
    }

    public mutating func remove(site: String) {
        self.sites[site] = nil
    }

    /// The site was taken back but `POST /v2/cloud/adopted` did not reach the plugin: only the adoption is owed (the
    /// next take-back of it adopts, and restores nothing again).
    public mutating func owesAdoption(site: String, epoch: Int64) {
        let before = self.sites[site]
        self.sites[site] = Entry(tasks: [], since: before?.since ?? 0, epoch: before?.epoch ?? 0, adopt: epoch, owed: true)
    }

    /// Only these tasks of the site still wait for their state (the others were restored); none left: not pending.
    public mutating func keep(site: String, tasks: [CloudRouteTask]) {
        guard var entry = self.sites[site] else {
            return
        }
        if tasks.isEmpty {
            self.sites[site] = nil
        } else {
            entry.tasks = tasks
            self.sites[site] = entry
        }
    }
}

/// The restoring gate: a task whose page is being restored from the cloud's state runs no command until the restore
/// ends (the plugin publishes the held commands as soon as the route is the phone's, which can be before the take-back
/// has applied the mailbox). A wait is bounded: past it the command runs on whatever the page is.
@MainActor
public final class CloudRestoreGate {
    nonisolated public static let defaultWait: TimeInterval = 30.0

    private var restoring: [String: Int] = [:]
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)]] = [:]

    public init() {
    }

    public func isRestoring(_ key: String) -> Bool {
        return (self.restoring[key] ?? 0) > 0
    }

    public var keys: [String] {
        return self.restoring.keys.sorted()
    }

    /// The tasks' restores start (counted: two take-backs of one task need two ends).
    public func begin(_ keys: [String]) {
        for key in keys {
            self.restoring[key, default: 0] += 1
        }
    }

    /// The tasks' restores end: their waiting commands go on.
    public func end(_ keys: [String]) {
        for key in keys {
            guard let count = self.restoring[key] else {
                continue
            }
            if count > 1 {
                self.restoring[key] = count - 1
                continue
            }
            self.restoring[key] = nil
            for waiter in self.waiters.removeValue(forKey: key) ?? [] {
                waiter.continuation.resume(returning: true)
            }
        }
    }

    /// Waits while the task's page is being restored, at most `timeout`. True when no restore runs (or it ended), false
    /// when the wait ran out.
    public func wait(_ key: String, timeout: TimeInterval = CloudRestoreGate.defaultWait) async -> Bool {
        guard self.isRestoring(key) else {
            return true
        }
        let id = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            self.waiters[key, default: []].append((id: id, continuation: continuation))
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0.0, timeout) * 1_000_000_000))
                guard var list = self.waiters[key], let index = list.firstIndex(where: { $0.id == id }) else {
                    return
                }
                let waiter = list.remove(at: index)
                self.waiters[key] = list.isEmpty ? nil : list
                waiter.continuation.resume(returning: false)
            }
        }
    }
}

/// Runs jobs together against a hard deadline (the commit's pages phase): the answer comes when every job finished,
/// or at the deadline with what finished by then, whatever the others are waiting for (a backgrounded web view's
/// script, the cookie store, the socket). The deadline is a timer off the main thread, so it fires even while the jobs
/// keep the main actor waiting; the unfinished jobs are cancelled and their late results dropped. Each job reports its
/// current step, so the caller can name what the deadline caught.
@MainActor
public enum CloudRace {
    public struct Outcome: Equatable {
        /// Job index → its result, for the jobs that finished in time.
        public var finished: [Int: String]
        /// Job index → the step it was at when the deadline came.
        public var timedOut: [Int: String]
    }

    /// A job's way to say which step it is at (thread-safe).
    public final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [Int: String] = [:]
        private var results: [Int: String] = [:]
        private var remaining: Int
        private let once = CloudOnce()
        fileprivate var continuation: CheckedContinuation<Outcome, Never>?

        fileprivate init(count: Int) {
            self.remaining = count
        }

        public func step(_ index: Int, _ name: String) {
            self.lock.lock()
            self.steps[index] = name
            self.lock.unlock()
        }

        fileprivate func finish(_ index: Int, _ result: String) {
            self.lock.lock()
            guard self.results[index] == nil else {
                self.lock.unlock()
                return
            }
            self.results[index] = result
            self.remaining -= 1
            let done = self.remaining <= 0
            self.lock.unlock()
            if done {
                self.end()
            }
        }

        fileprivate func end() {
            guard self.once.claim() else {
                return
            }
            self.lock.lock()
            let finished = self.results
            var timedOut: [Int: String] = [:]
            for (index, step) in self.steps where finished[index] == nil {
                timedOut[index] = step
            }
            let continuation = self.continuation
            self.continuation = nil
            self.lock.unlock()
            continuation?.resume(returning: Outcome(finished: finished, timedOut: timedOut))
        }
    }

    public static func run(deadline: Date, jobs: [@MainActor (Int, Progress) async -> String]) async -> Outcome {
        let progress = Progress(count: jobs.count)
        for index in jobs.indices {
            progress.step(index, "start")
        }
        var tasks: [Task<Void, Never>] = []
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            progress.continuation = continuation
            let wait = deadline.timeIntervalSinceNow
            guard !jobs.isEmpty, wait > 0 else {
                progress.end()
                return
            }
            let cutoff = DispatchTime.now() + wait
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: cutoff) {
                progress.end()
            }
            for (index, job) in jobs.enumerated() {
                tasks.append(Task { @MainActor in
                    // A queued page can outlive the budget if the main actor was busy.
                    guard !Task.isCancelled, DispatchTime.now() < cutoff else {
                        progress.end()
                        return
                    }
                    let result = await job(index, progress)
                    guard DispatchTime.now() < cutoff else {
                        progress.end()
                        return
                    }
                    progress.finish(index, result)
                })
            }
        }
        for task in tasks {
            task.cancel()
        }
        return outcome
    }
}
