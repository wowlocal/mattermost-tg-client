import Foundation

/// The plugin's requests with the account's session (`/plugins/org.relaychat.browser/<path>`): the HTTP status and body,
/// nil when the request could not be made. Relay: MattermostSync's `agentBrowserRequest`.
public protocol CloudPluginTransport {
    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)?
}

/// A task page the sync reads (the WebKit side: `CloudWebPage`).
@MainActor
public protocol CloudPageSource: AnyObject {
    /// The page's state now; `storage`: localStorage and sessionStorage (else cookies and the address only); `big`:
    /// IndexedDB and Cache Storage too. Nil when the page shows no web page.
    func snapshot(storage: Bool, big: Bool) async -> CloudPageSnapshot?
    /// Everything, for a protected return that moves `tabs` tabs together.
    func snapshotForReturn(tabs: Int) async -> CloudPageSnapshot?
    /// After a protected upload: the address, cookies and form fields alone, for `CloudPageSnapshot.returnChange`.
    func snapshotForReturnCheck() async -> CloudPageSnapshot?
}

extension CloudPageSource {
    public func snapshotForReturn(tabs: Int) async -> CloudPageSnapshot? {
        await self.snapshot(storage: true, big: true)
    }

    public func snapshotForReturnCheck() async -> CloudPageSnapshot? {
        await self.snapshot(storage: true, big: false)
    }
}

/// One WebSocket. `send` may be called from any thread (the heartbeat's queue).
public protocol CloudSocketConnection: AnyObject {
    func send(_ text: String, completion: @escaping (Error?) -> Void)
    /// The next text message, or the error that closed the socket.
    func receive(_ handler: @escaping (Result<String, Error>) -> Void)
    func cancel()
}

public protocol CloudSocketFactory {
    func connect(url: URL) -> CloudSocketConnection
}

/// URLSession's WebSocket.
public final class URLSessionCloudSocketFactory: CloudSocketFactory {
    let session: URLSession

    public init(session: URLSession = URLSession(configuration: .default)) {
        self.session = session
    }

    public func connect(url: URL) -> CloudSocketConnection {
        let task = self.session.webSocketTask(with: url)
        task.maximumMessageSize = 1 << 20
        task.resume()
        return URLSessionCloudSocket(task: task)
    }
}

final class URLSessionCloudSocket: CloudSocketConnection {
    let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(_ text: String, completion: @escaping (Error?) -> Void) {
        self.task.send(.string(text), completionHandler: completion)
    }

    func receive(_ handler: @escaping (Result<String, Error>) -> Void) {
        self.task.receive { result in
            switch result {
            case let .success(.string(text)):
                handler(.success(text))
            case let .success(.data(data)):
                handler(.success(String(data: data, encoding: .utf8) ?? ""))
            case .success:
                handler(.success(""))
            case let .failure(error):
                handler(.failure(error))
            }
        }
    }

    func cancel() {
        self.task.cancel(with: .goingAway, reason: nil)
    }
}

/// What the sync tells the session.
@MainActor
public protocol CloudSyncDelegate: AnyObject {
    /// The socket fence (finding 2): `.fence` pauses the synced pages; `.checkRoutes` asks the plugin who holds their
    /// sites (then `CloudSync.socketRoutesChecked()`).
    func cloudSync(_ sync: CloudSync, socketAction action: CloudFence.SocketAction)
    /// The socket is back after the socket fence: the session checks the routes again and resumes.
    func cloudSyncSocketBack(_ sync: CloudSync)
    /// A page went over (or back under) its budget.
    func cloudSync(_ sync: CloudSync, page: String, overBudget reason: String?)
    /// The plugin refused a ticket (the feature is off for the person: 403).
    func cloudSyncNotAllowed(_ sync: CloudSync)
}

/// What the heartbeat reads off the main thread: the socket and the app's state, behind a lock.
final class CloudHeartbeatBox: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: CloudSocketConnection?
    private var state: CloudAppState = .active
    private var counts: [String: Int] = [:]

    func set(connection: CloudSocketConnection?) {
        self.lock.lock()
        self.connection = connection
        self.lock.unlock()
    }

    func set(state: CloudAppState) {
        self.lock.lock()
        self.state = state
        self.lock.unlock()
    }

    func get() -> (CloudSocketConnection?, CloudAppState) {
        self.lock.lock()
        defer { self.lock.unlock() }
        return (self.connection, self.state)
    }

    func count(_ state: CloudAppState) {
        self.lock.lock()
        self.counts[state.rawValue, default: 0] += 1
        self.lock.unlock()
    }

    func snapshot() -> [String: Int] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.counts
    }
}

/// One task page's warm sync.
@MainActor
final class CloudPageSync {
    let key: String
    var site: String
    weak var source: CloudPageSource?
    var mirror = CloudShadowMirror()
    var seq = 0
    var pendingSnapshot: String?
    var pendingOffset: Int?
    var transmission = UUID()
    var confirmedReturn: (id: String, url: String)?
    /// The return was confirmed: warm sync stays off until `CloudSync.releaseReturn`, so the mirror (the base of the
    /// take-back's merge) keeps describing the uploaded copy.
    var returnHeld = false
    var returnRevision: UInt64 = 0
    var lastChange: CloudTransferDiagnostics.Code = .changedPage
    var receiptIssue: CloudTransferDiagnostics.Code?
    var failure: (receipt: String, code: CloudTransferDiagnostics.Code)?

    func invalidateReturn(_ why: CloudTransferDiagnostics.Code = .changedPage) {
        self.lastChange = why
        self.returnRevision &+= 1
        self.confirmedReturn = nil
    }

    var cancelRead: (@MainActor () -> Void)?
    var returning = false
    var needFull = true
    var dirty = false
    var bigDirty = true
    var running: Task<Void, Never>?
    var nextWarm = Date.distantPast
    var warmPaused = false
    var document: UInt64 = 0

    func stopWarm() {
        running?.cancel()
        running = nil
    }

    var budget = CloudBudget()
    var overBudget: String?
    var everSynced = false
    var lastSyncedAt: Date?
    var bytesSent = 0
    var syncs = 0
    /// One delta at a time per page (the commit's own syncs and the warm loop may meet).
    var inFlight = false

    init(key: String, site: String, source: CloudPageSource) {
        self.key = key
        self.site = site
        self.source = source
    }
}

/// The device's one WebSocket per account to the cloud service (docs/relay-cloud-wire.md, "Device ↔ service"), with the
/// plugin's ticket and its renewal; the task pages' deltas with their byte budgets; the heartbeat (1 s, on its own
/// queue: it keeps going whatever the main thread does, also while Relay is merely inactive); and the socket fence's
/// clock (2 s down).
@MainActor
public final class CloudSync {
    public let deviceId: String
    let plugin: CloudPluginTransport
    let factory: CloudSocketFactory
    public weak var delegate: CloudSyncDelegate?

    public private(set) var ticket: CloudTicket?
    private var ticketGeneration = 0
    private var connection: CloudSocketConnection?
    /// hello went out on the current socket.
    public private(set) var connected = false
    /// Since when the socket has been down while wanted (nil: up, or not wanted).
    public private(set) var socketDownSince: Date?
    public private(set) var wanted = false
    /// The socket fence: the synced pages were paused because the socket was down, and whether the plugin was asked
    /// since.
    public private(set) var fencedBySocket = false
    public private(set) var routesChecked = false
    /// The ticket is renewed even with no socket wanted (sites in the cloud: their mailbox is read with it, also for a
    /// last take-back when the person turns the setting off and the plugin refuses new tickets).
    public private(set) var keepTicket = false

    public var appState: CloudAppState = .active {
        didSet {
            self.heartbeat.set(state: self.appState)
            if self.appState != .background, self.wanted, self.connection == nil {
                self.connect()
            }
        }
    }

    let heartbeat = CloudHeartbeatBox()
    private var heartbeatTimer: DispatchSourceTimer?
    private let heartbeatQueue = DispatchQueue(label: "relay.cloud.heartbeat", qos: .userInitiated)
    private var watchTimer: Timer?
    private var renewTimer: Timer?
    private var reconnectDelay: TimeInterval = 0.5
    private var reconnectTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    var pages: [String: CloudPageSync] = [:]
    private var acks: [String: CheckedContinuation<Bool, Never>] = [:]
    /// Page key, return attempt, bytes acknowledged by the worker, total bytes.
    public var onUpload: ((String, String, Int, Int) -> Void)?
    /// The stores of each origin as the current return read them first. Its tabs share one storage, and the service
    /// takes them together only when they agree, while a live page writes between two reads.
    private struct ReturnStores {
        let receipt: String
        /// The tabs that read or took them: once one of them is released or gone, so is the attempt.
        var pages: Set<String> = []
        var origins: [String: (local: [String: String]?, databases: [CloudJSON]?, caches: [CloudJSON]?)] = [:]
    }
    private var returnStores: ReturnStores?
    // Never reuse a sequence while a previous callback can still arrive.
    private var lastSequence: [String: Int] = [:]
    /// Recent events (DEBUG state). Never values.
    public private(set) var log: [String] = []
    /// How long an acknowledgement is waited for before the next sync is a full one.
    public var ackTimeout: TimeInterval = 3.0

    public init(deviceId: String, plugin: CloudPluginTransport, factory: CloudSocketFactory = URLSessionCloudSocketFactory()) {
        self.deviceId = deviceId
        self.plugin = plugin
        self.factory = factory
    }

    func note(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        self.log.append("\(formatter.string(from: Date())) \(text)")
        if self.log.count > 120 {
            self.log.removeFirst(self.log.count - 120)
        }
    }

    // MARK: Lifecycle

    /// Wants the socket (the hand-off is on and a task page is live): connects, starts the heartbeat and the fence's
    /// clock.
    public func start() {
        guard !self.wanted else {
            return
        }
        self.wanted = true
        self.socketDownSince = Date()
        self.startHeartbeat()
        self.watchTimer?.invalidate()
        self.watchTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.watchSocket()
            }
        }
        self.connect()
        self.note("start")
    }

    /// No socket wanted (off, no task page, another account): everything stops; the pages' mirrors are kept.
    public func stop() {
        guard self.wanted else {
            return
        }
        self.wanted = false
        self.watchTimer?.invalidate()
        self.watchTimer = nil
        if !self.keepTicket {
            self.renewTimer?.invalidate()
            self.renewTimer = nil
        }
        self.reconnectTask?.cancel()
        self.reconnectTask = nil
        self.heartbeatTimer?.cancel()
        self.heartbeatTimer = nil
        self.dropConnection()
        self.socketDownSince = nil
        self.fencedBySocket = false
        self.routesChecked = false
        for (_, continuation) in self.acks {
            continuation.resume(returning: false)
        }
        self.acks.removeAll()
        self.note("stop")
    }

    private func startHeartbeat() {
        self.heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: self.heartbeatQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(50))
        let box = self.heartbeat
        timer.setEventHandler {
            // Never waits for the main thread.
            let (connection, state) = box.get()
            guard let connection else {
                return
            }
            connection.send(CloudSocketOutgoing.heartbeat(state).encoded()) { _ in }
            box.count(state)
        }
        timer.resume()
        self.heartbeatTimer = timer
    }

    public var heartbeatCounts: [String: Int] {
        return self.heartbeat.snapshot()
    }

    // MARK: Ticket

    /// The cached URL and an existing device socket belong to the previous engine. On the new
    /// socket every page starts with a full sync. Ignore outstanding ticket replies from the old tier.
    public func tierChanged() {
        self.ticketGeneration += 1
        self.ticket = nil
        self.renewTimer?.invalidate()
        self.renewTimer = nil
        self.dropConnection()
        if self.wanted {
            self.socketDownSince = self.socketDownSince ?? Date()
            self.reconnectNow()
        }
    }

    /// `POST /v2/cloud/ticket`; renewed two minutes before it ends.
    public func fetchTicket() async -> CloudTicket? {
        let generation = self.ticketGeneration
        let body = JSONEncoder.cloud(CloudTicketRequest(deviceId: self.deviceId))
        guard let response = await self.plugin.request(method: "POST", path: CloudPaths.ticket, body: body, timeout: 10.0) else {
            self.note("ticket: unreachable")
            return nil
        }
        guard generation == self.ticketGeneration else { return nil }
        guard response.status == 200, let ticket = try? JSONDecoder().decode(CloudTicket.self, from: response.body) else {
            self.note("ticket: \(response.status)")
            if response.status == 403 {
                self.delegate?.cloudSyncNotAllowed(self)
            }
            return nil
        }
        self.ticket = ticket
        self.renewTimer?.invalidate()
        let wait = max(30.0, ticket.renewAt().timeIntervalSinceNow)
        self.renewTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.wanted || self.keepTicket else { return }
                Task { @MainActor in
                    _ = await self.fetchTicket()
                }
            }
        }
        self.note("ticket: \(ticket.tier), \(Int(wait))s to renewal")
        return ticket
    }

    /// Keeps the ticket renewed while `on`, socket or not (CloudSync.keepTicket).
    public func keepTicketFresh(_ on: Bool) {
        guard on != self.keepTicket else {
            return
        }
        self.keepTicket = on
        if on {
            if self.unexpiredTicket(margin: 120.0) == nil {
                Task { @MainActor in
                    _ = await self.fetchTicket()
                }
            }
        } else if !self.wanted {
            self.renewTimer?.invalidate()
            self.renewTimer = nil
        }
    }

    /// The ticket this device holds, if it is valid `margin` seconds more (no request: the plugin may refuse a new one).
    public func unexpiredTicket(margin: TimeInterval = 5.0) -> CloudTicket? {
        guard let ticket = self.ticket, Double(ticket.expiresAt) / 1000.0 - Date().timeIntervalSince1970 > margin else {
            return nil
        }
        return ticket
    }

    /// A ticket valid for at least a minute more.
    public func validTicket() async -> CloudTicket? {
        if let ticket = self.ticket, Double(ticket.expiresAt) / 1000.0 - Date().timeIntervalSince1970 > 60.0 {
            return ticket
        }
        return await self.fetchTicket()
    }

    // MARK: Socket

    private func connect() {
        guard self.wanted, self.connection == nil, self.connectTask == nil, self.appState != .background else {
            return
        }
        self.connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.connectTask = nil }
            guard let ticket = await self.validTicket(), let url = ticket.socketURL else {
                self.scheduleReconnect()
                return
            }
            guard self.wanted, self.connection == nil, self.ticket?.tier == ticket.tier else {
                return
            }
            let connection = self.factory.connect(url: url)
            self.connection = connection
            self.heartbeat.set(connection: connection)
            self.receive(connection)
            connection.send(CloudSocketOutgoing.hello(deviceId: self.deviceId).encoded()) { [weak self] error in
                Task { @MainActor in
                    guard let self, self.connection === connection else { return }
                    if error != nil {
                        self.socketFailed(connection, reason: "hello failed")
                    } else {
                        self.socketOpened()
                    }
                }
            }
        }
    }

    private func socketOpened() {
        self.connected = true
        self.reconnectDelay = 0.5
        let wasFenced = self.fencedBySocket
        self.socketDownSince = nil
        self.fencedBySocket = false
        self.routesChecked = false
        // A new socket: the shadow may be the service's from before (or gone), so everything goes again in full.
        for page in self.pages.values {
            page.needFull = true
        }
        self.note("socket: open")
        if wasFenced {
            self.delegate?.cloudSyncSocketBack(self)
        }
        for page in self.pages.values {
            self.schedule(page, delay: 0.0)
        }
    }

    private func receive(_ connection: CloudSocketConnection) {
        connection.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.connection === connection else { return }
                switch result {
                case let .success(text):
                    if let message = CloudSocketIncoming.decode(text) {
                        self.handle(message)
                    }
                    self.receive(connection)
                case .failure:
                    self.socketFailed(connection, reason: "closed")
                }
            }
        }
    }

    private func socketFailed(_ connection: CloudSocketConnection, reason: String) {
        guard self.connection === connection else {
            return
        }
        self.note("socket: \(reason)")
        self.dropConnection()
        if self.wanted, self.socketDownSince == nil {
            self.socketDownSince = Date()
        }
        self.scheduleReconnect()
    }

    private func dropConnection() {
        for page in self.pages.values {
            page.stopWarm()
            page.invalidateReturn(.disconnected)
            page.cancelRead?()
        }
        self.connection?.cancel()
        self.connection = nil
        self.connected = false
        self.heartbeat.set(connection: nil)
        for continuation in self.acks.values { continuation.resume(returning: false) }
        self.acks.removeAll()
    }

    private func scheduleReconnect() {
        guard self.wanted, self.appState != .background, self.reconnectTask == nil else {
            return
        }
        let delay = self.reconnectDelay
        self.reconnectDelay = min(self.reconnectDelay * 2.0, 10.0)
        self.reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            self.reconnectTask = nil
            self.connect()
        }
    }

    /// Reconnects at once (becoming active).
    public func reconnectNow() {
        self.reconnectTask?.cancel()
        self.reconnectTask = nil
        self.reconnectDelay = 0.5
        self.connect()
    }

    private func handle(_ message: CloudSocketIncoming) {
        switch message.kind {
        case .syncedPart:
            guard let key = message.page, let current = self.pages[key], let end = current.pendingOffset,
                  current.seq == message.seq, current.site == message.site, current.pendingSnapshot != nil,
                  current.pendingSnapshot == message.returnSnapshot, end == message.received else { return }
            self.acks.removeValue(forKey: "\(key)#\(current.seq)")?.resume(returning: true)
        case .synced:
            if let page = message.page, self.pages[page]?.pendingOffset == nil, let seq = message.seq,
               let continuation = self.acks.removeValue(forKey: "\(page)#\(seq)") {
                let current = self.pages[page]
                let matches = current?.seq == seq && current?.site == message.site &&
                    current?.pendingSnapshot == message.returnSnapshot
                if !matches { current?.receiptIssue = .wrongAttempt }
                continuation.resume(returning: matches)
            }
        case .needFull:
            if let key = message.page, let page = self.pages[key] {
                guard message.seq == nil || message.seq == page.seq else { return }
                self.acks.removeValue(forKey: "\(key)#\(page.seq)")?.resume(returning: false)
                page.receiptIssue = .stale
                page.needFull = true
                self.schedule(page, delay: 0.0)
            }
        case .overBudget:
            if let key = message.page, let page = self.pages[key] {
                guard message.seq == nil || message.seq == page.seq else { return }
                self.acks.removeValue(forKey: "\(key)#\(page.seq)")?.resume(returning: false)
                page.receiptIssue = .refusal(message.detail)
                let reason = "too much page data" + (message.detail.map { " (\($0.prefix(80)))" } ?? "")
                page.overBudget = reason
                page.needFull = true
                self.deferWarm(page, rate: true)
                self.delegate?.cloudSync(self, page: key, overBudget: reason)
            }
        case .none:
            break
        }
    }

    // MARK: The socket fence

    private func watchSocket() {
        self.pollStorage()
        let synced = self.pages.values.contains { $0.everSynced }
        let action = CloudFence.socketAction(socketDownSince: self.socketDownSince, now: Date(), hasSyncedPages: synced, fencedBySocket: self.fencedBySocket, routesChecked: self.routesChecked)
        switch action {
        case .none:
            return
        case .fence:
            self.fencedBySocket = true
            self.note("fence: the socket has been down \(CloudFence.socketDownFence)s")
        case .checkRoutes:
            // Asked once per fence; the session answers through socketRoutesChecked().
            self.routesChecked = true
        }
        self.delegate?.cloudSync(self, socketAction: action)
    }

    /// The storage poll: while Relay is active, every page's storage is read again this often, whatever the hooks said.
    /// The hooks catch `setItem` (the usual write) at once; this catches what they cannot see (a write by property,
    /// `localStorage.token = …`; a document whose hooks came too late), so a sign-in reaches the shadow before the hide.
    /// The delta is empty, and nothing is sent, when nothing changed.
    public var storagePollInterval: TimeInterval = 10.0
    private var lastStoragePoll = Date()

    private func pollStorage() {
        guard self.connected, self.appState == .active, Date().timeIntervalSince(self.lastStoragePoll) >= self.storagePollInterval else {
            return
        }
        self.lastStoragePoll = Date()
        for page in self.pages.values where page.running == nil && page.overBudget == nil {
            self.schedule(page, delay: 0.0)
        }
    }

    /// The plugin said the phone holds the fenced sites: the pages resume (unsynced) until the socket is back.
    public func socketRoutesChecked(resume: Bool) {
        if resume {
            self.fencedBySocket = false
            self.routesChecked = true
        } else {
            // Not answered: ask again on the next tick.
            self.routesChecked = false
        }
    }

    /// The socket is down past the fence's 2 s (the Settings status line's "unreachable").
    public var unreachable: Bool {
        guard self.wanted, let down = self.socketDownSince else {
            return false
        }
        return Date().timeIntervalSince(down) >= CloudFence.socketDownFence
    }

    // MARK: Pages

    /// Starts following a task page (`<bot>/<task>`) of `site`.
    public func register(page key: String, site: String, source: CloudPageSource) {
        if let existing = self.pages[key] {
            if existing.source !== source || existing.site != site {
                existing.invalidateReturn()
                existing.stopWarm()
                existing.document &+= 1
                existing.needFull = true
                existing.nextWarm = .distantPast
                existing.cancelRead?()
            }
            existing.source = source
            existing.returnHeld = false
            if existing.site != site {
                existing.site = site
                existing.needFull = true
            }
        } else {
            let entry = CloudPageSync(key: key, site: site, source: source)
            entry.seq = self.lastSequence[key] ?? 0
            self.pages[key] = entry
        }
        if let page = self.pages[key] {
            self.schedule(page, delay: 0.0)
        }
    }

    public func unregister(page key: String) {
        if let page = self.pages.removeValue(forKey: key) {
            page.running?.cancel()
            page.cancelRead?()
            self.dropReturnStores(of: key)
            self.lastSequence[key] = page.seq
            self.acks.removeValue(forKey: "\(key)#\(page.seq)")?.resume(returning: false)
        }
    }

    public var pageKeys: [String] {
        return Array(self.pages.keys).sorted()
    }

    /// The page's state changed: `kind` is the hooks' "storage", "big", "state", or "cookies" / "navigation".
    public func pageChanged(_ key: String, kind: String) {
        guard let page = self.pages[key] else {
            return
        }
        switch kind {
        case "state", "storage", "big", "cache", "cookies":
            // A protected return moves the page as it was when it was read, after the network fence. A live page goes
            // on writing (open sockets, workers, timers), so its writes never stop the transfer: they only make the
            // next warm delta. The cookie signal names no site: the check after the upload compares this page's own.
            break
        case "input": page.invalidateReturn(.changedInput)
        default: page.invalidateReturn(.changedPage)
        }
        if kind == "navigation" {
            page.document &+= 1
            page.cancelRead?()
        }
        if kind == "big" || kind == "cache" || kind == "navigation" {
            page.bigDirty = true
        }
        self.schedule(page, delay: kind == "state" ? 0.3 : (kind == "big" ? 0.15 : 0.03))
    }

    /// Every page (a cookie changed: the cookie store has no per-page signal).
    public func allPagesChanged(kind: String) {
        for key in self.pages.keys {
            self.pageChanged(key, kind: kind)
        }
    }

    /// What the shadow has of the page (the base of the take-back's merges).
    public func mirror(page key: String) -> CloudShadowMirror? {
        return self.pages[key]?.mirror
    }

    /// The shadow has the page: a sync went through on this socket, none is owed in full, none waits.
    public func isSynced(page key: String) -> Bool {
        guard let page = self.pages[key] else {
            return false
        }
        return page.everSynced && !page.needFull && page.overBudget == nil && self.connected
    }

    /// Only the current receipt is allowed to explain this return.
    public func returnFailure(page key: String, snapshot: String) -> CloudTransferDiagnostics.Code? {
        guard let failure = self.pages[key]?.failure, failure.receipt == snapshot else { return nil }
        return failure.code
    }

    public func confirms(page key: String, snapshot: String, url: String) -> Bool {
        guard let returned = self.pages[key]?.confirmedReturn else { return false }
        return returned.id == snapshot && returned.url == url && self.isSynced(page: key)
    }

    public func overBudget(page key: String) -> String? {
        return self.pages[key]?.overBudget
    }

    public func site(page key: String) -> String? {
        return self.pages[key]?.site
    }

    /// A burst of storage hooks gets one read and at most one scheduled
    /// follow-up. A rejected page must not be re-exported on every scroll.
    private func schedule(_ page: CloudPageSync, delay: TimeInterval) {
        page.dirty = true
        guard page.running == nil, !page.returning, self.canWarm(page) else { return }
        let wait = max(delay, page.nextWarm.timeIntervalSinceNow)
        page.running = Task { @MainActor [weak self, weak page] in
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(min(wait, 65.0) * 1_000_000_000))
            }
            guard let self, let page, !Task.isCancelled else { return }
            if self.canWarm(page), page.dirty, !page.returning, page.nextWarm.timeIntervalSinceNow < 0.005 {
                page.dirty = false
                page.nextWarm = Date().addingTimeInterval(0.35)
                _ = await self.syncOnce(page, storage: true, big: page.bigDirty || page.needFull, warm: true)
            }
            guard !Task.isCancelled else { return }
            page.running = nil
            if page.dirty, self.pages[page.key] === page {
                self.schedule(page, delay: 0.15)
            }
        }
    }

    private func canWarm(_ page: CloudPageSync) -> Bool {
        self.pages[page.key] === page && self.connected &&
            (self.appState != .background || self.inBackgroundTask) && !page.warmPaused && !page.returnHeld
    }

    /// The confirmed return did not move the page: it goes on here, and so does its warm sync. The service keeps no
    /// base from a return, so the next delta is a full one.
    public func releaseReturn(page key: String) {
        self.dropReturnStores(of: key)
        guard let page = self.pages[key], page.returnHeld else { return }
        page.returnHeld = false
        page.needFull = true
        self.schedule(page, delay: 0.3)
    }

    private func dropReturnStores(of key: String) {
        if self.returnStores?.pages.contains(key) == true { self.returnStores = nil }
    }

    /// The tabs of one return on one origin send the same stores: the ones read first.
    private func sharingStores(_ snapshot: CloudPageSnapshot, page key: String, receipt: String) -> CloudPageSnapshot {
        var stores = self.returnStores ?? ReturnStores(receipt: receipt)
        if stores.receipt != receipt { stores = ReturnStores(receipt: receipt) }
        stores.pages.insert(key)
        var shared = snapshot
        if let first = stores.origins[snapshot.origin] {
            shared.localStorage = first.local
            shared.indexedDB = first.databases
            shared.cacheStorage = first.caches
        } else {
            stores.origins[snapshot.origin] = (snapshot.localStorage, snapshot.indexedDB, snapshot.cacheStorage)
        }
        self.returnStores = stores
        return shared
    }

    /// The site did not accept this session. Keep the local tab intact,
    /// but stop mirroring it until the next eligible or explicit transfer.
    public func pauseWarmSync(page key: String, paused: Bool) {
        guard let page = self.pages[key], paused != page.warmPaused else { return }
        page.warmPaused = paused
        if paused {
            page.stopWarm()
        } else {
            page.needFull = true
            self.schedule(page, delay: 0.15)
        }
    }

    private func deferWarm(_ page: CloudPageSync, rate: Bool) {
        page.nextWarm = Date().addingTimeInterval(rate ? CloudBudget.window + 1 : 30)
        self.schedule(page, delay: 0)
    }

    /// Set by the session around its commit (the sync may run in the background then).
    public var inBackgroundTask = false

    /// How long a sync waits for the page's delta in flight before it gives up (the commit's own waits are shorter:
    /// CloudSync.commitWait).
    nonisolated public static let inFlightWait: TimeInterval = 10.0
    /// The commit's syncs: each gives up after this long, so the commit never outlives its background task.
    nonisolated public static let commitWait: TimeInterval = 2.0

    /// Waiting on an old document's JavaScript is not a cancellable operation
    /// in WebKit. Release the sync slot independently. A late value has no
    /// continuation and can never send a frame, advance seq or update the mirror.
    private func read(_ page: CloudPageSync, limit: TimeInterval, _ work: @escaping @MainActor () async -> CloudPageSnapshot?) async -> CloudPageSnapshot? {
        return await withCheckedContinuation { continuation in
            let once = CloudOnce()
            let finish: @MainActor (CloudPageSnapshot?) -> Void = { [weak page] result in
                guard once.claim() else { return }
                page?.cancelRead = nil
                continuation.resume(returning: result)
            }
            page.cancelRead = { finish(nil) }
            Task { @MainActor in
                finish(await work())
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0.01, limit) * 1_000_000_000))
                finish(nil)
            }
        }
    }

    /// One delta of the page: read, diff, budget, send, wait for the acknowledgement. True when the shadow has it.
    /// False at once when another delta of the page is still in flight after `waitLimit`.
    @discardableResult
    func syncOnce(_ page: CloudPageSync, storage: Bool, big: Bool, waitLimit: TimeInterval = CloudSync.inFlightWait, returnSnapshot: String? = nil, returnTabs: Int = 1, warm: Bool = false) async -> Bool {
        let began = ProcessInfo.processInfo.systemUptime
        let waitEnd = Date().addingTimeInterval(waitLimit)
        func record(_ phase: CloudTransferDiagnostics.Phase, _ code: CloudTransferDiagnostics.Code,
                    bytes: Int? = nil, received: Int? = nil) {
            guard let receipt = returnSnapshot else { return }
            CloudTransferDiagnostics.record(receipt, phase, code, bytes: bytes, received: received,
                elapsedMs: Int((ProcessInfo.processInfo.systemUptime - began) * 1000))
        }
        func failed(_ phase: CloudTransferDiagnostics.Phase, _ code: CloudTransferDiagnostics.Code,
                    bytes: Int? = nil, received: Int? = nil) -> Bool {
            if let receipt = returnSnapshot {
                page.failure = (receipt, code)
                record(phase, code, bytes: bytes, received: received)
            }
            return false
        }
        guard self.connected, let source = page.source else {
            return failed(.capture, self.connected ? .missingSource : .offline)
        }
        guard !page.returning, returnSnapshot != nil || !page.warmPaused else { return failed(.capture, .busy) }
        if returnSnapshot != nil {
            page.failure = nil
            page.returning = true
            page.returnHeld = false
            page.invalidateReturn()
            page.cancelRead?()
        }
        defer {
            if returnSnapshot != nil {
                page.returning = false
                if page.dirty && self.pages[page.key] === page {
                    self.schedule(page, delay: 0.3)
                }
            }
        }
        while page.inFlight {
            if Date() >= waitEnd || Task.isCancelled {
                self.note("sync: \(page.key) gave up waiting for the delta in flight")
                return failed(.capture, Task.isCancelled ? .cancelled : .timeout)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard (!page.returning || returnSnapshot != nil), self.pages[page.key] === page,
              self.connected, page.source === source, !Task.isCancelled else {
            return failed(.capture, !self.connected ? .disconnected : Task.isCancelled ? .cancelled : .wrongDocument)
        }
        page.inFlight = true
        defer {
            page.inFlight = false
        }
        let generation = page.document
        let revision = page.returnRevision
        let full = page.needFull || returnSnapshot != nil
        let site = page.site
        let socket = self.connection
        func issue(_ fallback: CloudTransferDiagnostics.Code) -> CloudTransferDiagnostics.Code {
            if Task.isCancelled { return .cancelled }
            if self.connection !== socket || !self.connected { return .disconnected }
            if self.pages[page.key] !== page || page.source !== source || generation != page.document || page.site != site {
                return .wrongDocument
            }
            if page.returnRevision != revision { return page.lastChange }
            if Date() >= waitEnd { return .timeout }
            return fallback
        }
        if returnSnapshot != nil { page.overBudget = nil }
        record(.capture, .started)
        let readStarted = Date()
        let readLimit = min(returnSnapshot == nil ? 4.0 : 20.0, waitEnd.timeIntervalSinceNow)
        if big || full { page.bigDirty = false }
        guard readLimit > 0,
              var snapshot = await self.read(page, limit: readLimit, {
                  returnSnapshot != nil ? await source.snapshotForReturn(tabs: returnTabs) : await source.snapshot(storage: storage || full, big: big || full)
              }),
              self.pages[page.key] === page, page.site == site, self.connection === socket, self.connected,
              generation == page.document, page.source === source, !Task.isCancelled,
              returnSnapshot != nil || !page.warmPaused,
              !warm || (!page.returning && self.canWarm(page)) else {
            if big || full { page.bigDirty = true }
            return failed(.capture, issue(Date().timeIntervalSince(readStarted) >= readLimit ? .timeout : .invalidSnapshot))
        }
        if snapshot.misc["storageTooLarge"] == .bool(true) {
            let reason = returnSnapshot != nil ? "return page too large" : CloudBudget.Verdict.overSize(CloudBudget.shadowLimit + 1).reason
            if page.overBudget != reason {
                page.overBudget = reason
                self.delegate?.cloudSync(self, page: page.key, overBudget: reason)
            }
            page.needFull = true
            self.deferWarm(page, rate: false)
            return failed(.capture, .tooLarge)
        }
        if returnSnapshot != nil && snapshot.misc["storageIncomplete"] == .bool(true) {
            self.note("return: page storage is not portable")
            return failed(.capture, snapshot.captureIssue ?? .storageIncomplete)
        }
        if let returnSnapshot { snapshot = self.sharingStores(snapshot, page: page.key, receipt: returnSnapshot) }
        record(.capture, .ready)
        let base = page.seq
        let result = await CloudPreparedFrame.prepare(snapshot, mirror: page.mirror, budget: page.budget,
            site: site, key: page.key, base: base, full: full, receipt: returnSnapshot)
        // The capture or the job may have been superseded while a large
        // database was being hashed. Never advance the new page's sequence.
        guard self.pages[page.key] === page, page.site == site, page.source === source,
              self.connection === socket, self.connected, !Task.isCancelled, page.seq == base,
              generation == page.document, returnSnapshot != nil || !page.warmPaused,
              (!warm || (!page.returning && self.canWarm(page))),
              returnSnapshot == nil || page.returnRevision == revision else {
            return failed(.encode, issue(.stale), bytes: result.originBytes)
        }
        let verdict = result.verdict
        if !verdict.isOK {
            let reason = verdict.reason
            if page.overBudget != reason {
                page.overBudget = reason
                self.note("budget: \(page.key) \(reason ?? "")")
                self.delegate?.cloudSync(self, page: page.key, overBudget: reason)
            }
            page.needFull = true
            if case .overRate = verdict { self.deferWarm(page, rate: true) }
            else { self.deferWarm(page, rate: false) }
            return failed(.encode, .refusal(reason), bytes: result.originBytes)
        }
        guard result.text != nil || result.upload != nil else {
            return returnSnapshot == nil ? true : failed(.encode, .invalidSnapshot)
        }
        page.seq += 1
        let seq = page.seq
        page.pendingSnapshot = returnSnapshot
        defer { page.pendingSnapshot = nil; page.pendingOffset = nil }
        page.budget.record(origin: snapshot.origin, bytes: result.originBytes, now: Date(), lane: result.lane)
        let bytes = result.upload?.bytes.count ?? result.text?.utf8.count ?? 0
        if let returnSnapshot { self.onUpload?(page.key, returnSnapshot, 0, bytes) }
        var acked = false
        var received = 0
        record(.upload, .started, bytes: bytes, received: 0)
        if let upload = result.upload {
            var offset = 0
            while offset < bytes {
                guard let part = await upload.part(at: offset),
                      self.pages[page.key] === page, page.site == site, page.source === source, page.seq == seq,
                      self.connection === socket, self.connected, !Task.isCancelled, generation == page.document,
                      page.returnRevision == revision, Date() < waitEnd else { break }
                page.pendingOffset = part.end < bytes ? part.end : nil
                guard await self.sendAndWait(part.text, page: page.key, seq: seq) else { break }
                if part.end < bytes && (offset == 0 || part.end * 4 / bytes != offset * 4 / bytes) {
                    record(.upload, .progress, bytes: bytes, received: part.end)
                }
                offset = part.end
                received = offset
                if offset < bytes { self.onUpload?(page.key, upload.token, offset, bytes) }
            }
            acked = offset == bytes
        } else if let text = result.text {
            acked = await self.sendAndWait(text, page: page.key, seq: seq)
        }
        guard self.pages[page.key] === page, page.site == site, page.source === source,
              self.connection === socket, self.connected, page.document == generation else {
            page.needFull = true
            return failed(.upload, issue(.disconnected), bytes: bytes, received: received)
        }
        page.bytesSent += bytes
        page.syncs += 1
        if acked {
            page.mirror = result.mirror
            page.everSynced = true
            page.needFull = false
            page.lastSyncedAt = Date()
            if page.overBudget != nil {
                if !warm {
                    page.stopWarm()
                    page.nextWarm = .distantPast
                }
                page.overBudget = nil
                self.delegate?.cloudSync(self, page: page.key, overBudget: nil)
            }
        } else {
            page.needFull = true
            self.note("sync: \(page.key) #\(seq) not acknowledged")
        }
        if !acked && returnSnapshot != nil {
            return failed(.upload, issue(page.receiptIssue ?? .badReply), bytes: bytes, received: received)
        }
        if acked, let returnSnapshot {
            record(.upload, .success, bytes: bytes, received: bytes)
            self.onUpload?(page.key, returnSnapshot, bytes, bytes)
            let left = min(20.0, waitEnd.timeIntervalSinceNow)
            guard left > 0, page.returnRevision == revision, page.source === source else {
                return failed(.verify, issue(.timeout), bytes: bytes, received: bytes)
            }
            let checkStart = ProcessInfo.processInfo.systemUptime
            guard let current = await self.read(page, limit: left, { await source.snapshotForReturnCheck() }) else {
                let elapsed = ProcessInfo.processInfo.systemUptime - checkStart
                return failed(.verify, issue(elapsed >= left ? .timeout : .invalidSnapshot), bytes: bytes, received: bytes)
            }
            let change = snapshot.returnChange(to: current)
            guard self.pages[page.key] === page, page.site == site, self.connection === socket, self.connected,
                  !Task.isCancelled, page.returnRevision == revision, page.source === source,
                  change == nil, Date() < waitEnd else {
                self.note("return: page changed during confirmation")
                return failed(.verify, issue(change ?? .verificationMismatch), bytes: bytes, received: bytes)
            }
            record(.verify, .success, bytes: bytes, received: bytes)
            page.confirmedReturn = (returnSnapshot, snapshot.url)
            page.returnHeld = true
        }
        return acked
    }

    // Install the waiter before the write. A fast peer can answer before
    // URLSession invokes the send completion callback.
    private func sendAndWait(_ text: String, page: String, seq: Int) async -> Bool {
        guard let connection = self.connection, self.connected else { return false }
        let key = "\(page)#\(seq)"
        // Each chunk has its own waiter under the same page sequence.
        // A late timeout or send error belongs only to its own write.
        let transmission = UUID()
        self.pages[page]?.transmission = transmission
        self.pages[page]?.receiptIssue = nil
        let timeout = self.pages[page]?.pendingSnapshot == nil ? self.ackTimeout : max(self.ackTimeout, 15.0)
        return await withCheckedContinuation { continuation in
            self.acks[key] = continuation
            connection.send(text) { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor in
                    guard self?.pages[page]?.transmission == transmission, let pending = self?.acks.removeValue(forKey: key) else { return }
                    self?.pages[page]?.receiptIssue = .disconnected
                    pending.resume(returning: false)
                }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, self.pages[page]?.transmission == transmission, let continuation = self.acks.removeValue(forKey: key) else { return }
                self.pages[page]?.receiptIssue = .timeout
                continuation.resume(returning: false)
            }
        }
    }

    /// The commit's last cookie delta (no page script: fast, also on a page being suspended), then waits for it; false
    /// after `within` seconds whatever it waits on (a delta in flight, the page, the acknowledgement).
    public func syncCookies(page key: String, within: TimeInterval = CloudSync.commitWait) async -> Bool {
        guard let page = self.pages[key] else {
            return false
        }
        return await CloudSync.bounded(within) {
            await self.syncOnce(page, storage: false, big: false, waitLimit: within)
        }
    }

    /// The final storage delta after the commit, if time allows; false after `within` seconds.
    public func syncStorage(page key: String, within: TimeInterval = CloudSync.commitWait, returnSnapshot: String? = nil, returnTabs: Int = 1) async -> Bool {
        guard let page = self.pages[key] else {
            CloudTransferDiagnostics.record(returnSnapshot, .capture, .missingSource)
            return false
        }
        let complete = await CloudSync.bounded(within) {
            await self.syncOnce(page, storage: true, big: returnSnapshot != nil, waitLimit: within, returnSnapshot: returnSnapshot, returnTabs: returnTabs)
        }
        if !complete, let receipt = returnSnapshot, page.failure?.receipt != receipt {
            page.failure = (receipt, .timeout)
            CloudTransferDiagnostics.record(receipt, .verify, .timeout)
        }
        return complete
    }

    /// `work`'s answer, or false once `limit` seconds passed (the work goes on; only the caller stops waiting).
    public static func bounded(_ limit: TimeInterval, _ work: @escaping @MainActor () async -> Bool) async -> Bool {
        let once = CloudOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task { @MainActor in
                let value = await work()
                if once.claim() {
                    continuation.resume(returning: value)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0.0, limit) * 1_000_000_000))
                if once.claim() {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// The DEBUG state.
    public func debugState() -> [String: Any] {
        var pages: [[String: Any]] = []
        for page in self.pages.values.sorted(by: { $0.key < $1.key }) {
            pages.append([
                "page": page.key, "site": page.site, "synced": page.everSynced && !page.needFull, "needFull": page.needFull,
                "seq": page.seq, "syncs": page.syncs, "bytes": page.bytesSent, "overBudget": page.overBudget ?? "",
                "shadowBytes": page.mirror.sizes.values.reduce(0) { $0 + $1.total },
                "lastSyncedAgoS": page.lastSyncedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
            ])
        }
        return [
            "wanted": self.wanted, "connected": self.connected, "tier": self.ticket?.tier ?? "",
            "service": self.ticket?.serviceURL ?? "", "downS": self.socketDownSince.map { Int(Date().timeIntervalSince($0)) } ?? -1,
            "fencedBySocket": self.fencedBySocket, "routesChecked": self.routesChecked, "appState": self.appState.rawValue,
            "heartbeats": self.heartbeatCounts, "pages": pages, "log": Array(self.log.suffix(40))
        ]
    }
}

/// The tabs of one return wait for each other before any of them is read: a tab whose requests are still finishing
/// (a token refresh) may write the storage that every tab of the site shares.
@MainActor
public final class CloudTabGate {
    private var missing: Set<Int>

    public init(tabs: Int) {
        self.missing = Set(0 ..< tabs)
    }

    /// The tab made its last requests, or gave up.
    public func arrive(_ tab: Int) {
        self.missing.remove(tab)
    }

    /// False when a tab has not arrived by `limit`.
    public func everyone(until limit: Date) async -> Bool {
        while !self.missing.isEmpty {
            if Date() >= limit || Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }
}

/// The first of several callers to claim it wins (a continuation resumed once).
final class CloudOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self.claimed {
            return false
        }
        self.claimed = true
        return true
    }
}

/// The cloud service's HTTP side, with the ticket (`X-Relay-Cloud-Ticket`): the mailbox and the frames.
public struct CloudServiceClient {
    public let ticket: CloudTicket
    let session: URLSession

    public init(ticket: CloudTicket, session: URLSession = .shared) {
        self.ticket = ticket
        self.session = session
    }

    func request(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 20.0) -> URLRequest? {
        guard let url = self.ticket.serviceURL(path: path) else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(self.ticket.ticket, forHTTPHeaderField: "X-Relay-Cloud-Ticket")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func escape(_ part: String) -> String {
        return part.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? part
    }

    public enum MailboxFetch: Equatable {
        case found(CloudMailbox)
        /// 404: the service has none for the site.
        case none
        /// Not reached, refused, or not readable: try again later.
        case failed
    }

    /// `GET /v1/mailbox/{site}`.
    public func fetchMailbox(site: String) async -> MailboxFetch {
        guard let request = self.request("v1/mailbox/\(CloudServiceClient.escape(site))"), let (data, response) = try? await self.session.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else {
            return .failed
        }
        if status == 404 {
            return .none
        }
        guard status == 200, let mailbox = try? JSONDecoder().decode(CloudMailbox.self, from: data) else {
            return .failed
        }
        return .found(mailbox)
    }

    /// `GET /v1/mailbox/{site}`: nil when there is none (404) or it could not be read.
    public func mailbox(site: String) async -> CloudMailbox? {
        if case let .found(mailbox) = await self.fetchMailbox(site: site) {
            return mailbox
        }
        return nil
    }

    /// `POST /v1/mailbox/{site}/ack {"epoch"}`: the service deletes it.
    @discardableResult
    public func ackMailbox(site: String, epoch: Int64) async -> Bool {
        guard let request = self.request("v1/mailbox/\(CloudServiceClient.escape(site))/ack", method: "POST", body: JSONEncoder.cloud(CloudMailboxAck(epoch: epoch))), let (_, response) = try? await self.session.data(for: request) else {
            return false
        }
        return ((response as? HTTPURLResponse)?.statusCode ?? 500) < 300
    }

    /// `POST /v1/seed/{site}` (cloud-first): this device's cookies of a site the plugin started in the cloud. True when
    /// the service took it (or had one already).
    @discardableResult
    public func seed(site: String, _ body: CloudSeedRequest) async -> Bool {
        guard let request = self.request("v1/seed/\(CloudServiceClient.escape(site))", method: "POST", body: JSONEncoder.cloud(body), timeout: 5.0), let (_, response) = try? await self.session.data(for: request) else {
            return false
        }
        return ((response as? HTTPURLResponse)?.statusCode ?? 500) < 300
    }

    /// `GET /v1/frames/{site}/{bot}/{task}`: the last frame (JPEG), for Watch and the swap overlay.
    public func frame(site: String, bot: String, task: String) async -> Data? {
        let path = "v1/frames/\(CloudServiceClient.escape(site))/\(CloudServiceClient.escape(bot))/\(CloudServiceClient.escape(task.isEmpty ? "_" : task))"
        guard let request = self.request(path, timeout: 10.0), let (data, response) = try? await self.session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        return data
    }
}
