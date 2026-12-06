import XCTest
@testable import RelayCloudHandoff

final class FakeSocket: CloudSocketConnection, @unchecked Sendable {
    let lock = NSLock()
    var sent: [String] = []
    var handler: ((Result<String, Error>) -> Void)?
    var cancelled = false
    var refuse = false

    func send(_ text: String, completion: @escaping (Error?) -> Void) {
        self.lock.lock()
        self.sent.append(text)
        let refuse = self.refuse
        self.lock.unlock()
        completion(refuse ? URLError(.cannotConnectToHost) : nil)
    }

    func receive(_ handler: @escaping (Result<String, Error>) -> Void) {
        self.lock.lock()
        self.handler = handler
        self.lock.unlock()
    }

    func cancel() {
        self.cancelled = true
    }

    func deliver(_ text: String) {
        self.lock.lock()
        let handler = self.handler
        self.handler = nil
        self.lock.unlock()
        handler?(.success(text))
    }

    func fail() {
        self.lock.lock()
        let handler = self.handler
        self.handler = nil
        self.lock.unlock()
        handler?(.failure(URLError(.networkConnectionLost)))
    }

    var messages: [[String: Any]] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }
}

final class FakeFactory: CloudSocketFactory, @unchecked Sendable {
    var sockets: [FakeSocket] = []
    var urls: [URL] = []
    /// New sockets cannot connect (the service is unreachable).
    var refuse = false

    func connect(url: URL) -> CloudSocketConnection {
        let socket = FakeSocket()
        socket.refuse = self.refuse
        self.urls.append(url)
        self.sockets.append(socket)
        return socket
    }
}

struct FakePlugin: CloudPluginTransport {
    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        if path == CloudPaths.ticket {
            let expires = Int64((Date().timeIntervalSince1970 + 600) * 1000)
            return (200, Data(#"{"ticket": "v1.u.d.\#(expires).sig", "expires_at": \#(expires), "service_url": "http://127.0.0.1:8976", "tier": "reliable"}"#.utf8))
        }
        return (404, Data())
    }
}

@MainActor
final class FakePage: CloudPageSource {
    var ls: [String: String] = ["a": "1"]
    var cookie = "1"

    func snapshot(storage: Bool, big: Bool) async -> CloudPageSnapshot? {
        let cookies = [CloudSite.cookieKey(name: "sid", domain: ".example.com", path: "/"): CloudJSON(any: ["name": "sid", "value": self.cookie, "domain": ".example.com", "path": "/"])]
        return CloudPageSnapshot(url: "https://app.example.com/", origin: "https://app.example.com", cookies: cookies, localStorage: storage ? self.ls : nil, sessionStorage: storage ? [:] : nil)
    }
}

@MainActor
final class FakeDelegate: CloudSyncDelegate {
    var actions: [CloudFence.SocketAction] = []
    var back = 0
    var budgets: [String?] = []

    func cloudSync(_ sync: CloudSync, socketAction action: CloudFence.SocketAction) {
        self.actions.append(action)
    }

    func cloudSyncSocketBack(_ sync: CloudSync) {
        self.back += 1
    }

    func cloudSync(_ sync: CloudSync, page: String, overBudget reason: String?) {
        self.budgets.append(reason)
    }

    func cloudSyncNotAllowed(_ sync: CloudSync) {
    }
}

@MainActor
final class CloudSyncTests: XCTestCase {
    func wait(_ what: String, timeout: TimeInterval = 3.0, _ condition: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end {
                XCTFail("timed out: \(what)")
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testHelloSyncAckAndDelta() async {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: factory)
        let delegate = FakeDelegate()
        sync.delegate = delegate
        let page = FakePage()
        sync.start()
        await self.wait("connected") { sync.connected }
        XCTAssertEqual(factory.urls.first?.absoluteString.hasPrefix("ws://127.0.0.1:8976/v1/devices/ws?ticket=v1.u.d."), true)
        let socket = factory.sockets[0]
        XCTAssertEqual(socket.messages.first?["t"] as? String, "hello")
        sync.register(page: "b1/t", site: "example.com", source: page)
        await self.wait("full sync sent") { socket.messages.contains { $0["t"] as? String == "sync" } }
        let first = socket.messages.first { $0["t"] as? String == "sync" }!
        XCTAssertEqual(first["full"] as? Bool, true)
        XCTAssertEqual(first["page"] as? String, "b1/t")
        XCTAssertFalse(sync.isSynced(page: "b1/t"), "not before the service acknowledges it")
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 1}"#)
        await self.wait("synced") { sync.isSynced(page: "b1/t") }
        XCTAssertEqual(sync.mirror(page: "b1/t")?.cookieValues["sid|example.com|/"], CloudMerge.hash("1"))
        // A change: an incremental delta with its base.
        page.ls["a"] = "2"
        sync.pageChanged("b1/t", kind: "storage")
        await self.wait("delta sent") { socket.messages.filter { $0["t"] as? String == "sync" }.count == 2 }
        let second = socket.messages.filter { $0["t"] as? String == "sync" }[1]
        XCTAssertEqual(second["full"] as? Bool, false)
        XCTAssertEqual(second["base"] as? Int, 1)
        XCTAssertEqual(((second["d"] as? [String: Any])?["origins"] as? [String: Any])?.keys.first, "https://app.example.com")
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 2}"#)
        await self.wait("synced again") { sync.mirror(page: "b1/t")?.localStorage["https://app.example.com"]?["a"] == CloudMerge.hash("2") }
        // The commit's cookie-only delta.
        page.cookie = "2"
        let cookies = Task { await sync.syncCookies(page: "b1/t") }
        await self.wait("cookie delta") { socket.messages.filter { $0["t"] as? String == "sync" }.count == 3 }
        let third = socket.messages.filter { $0["t"] as? String == "sync" }[2]
        XCTAssertNil((third["d"] as? [String: Any])?["origins"])
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 3}"#)
        let ok = await cookies.value
        XCTAssertTrue(ok)
        // The service asks for everything again.
        socket.deliver(#"{"t": "need_full", "site": "example.com", "page": "b1/t"}"#)
        await self.wait("full again") { socket.messages.filter { $0["t"] as? String == "sync" }.last?["full"] as? Bool == true }
        sync.stop()
    }

    func testHeartbeatAndSocketFence() async {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: factory)
        sync.ackTimeout = 0.5
        let delegate = FakeDelegate()
        sync.delegate = delegate
        let page = FakePage()
        sync.start()
        await self.wait("connected") { sync.connected }
        let socket = factory.sockets[0]
        sync.appState = .inactive
        await self.wait("heartbeat", timeout: 3.0) { socket.messages.contains { $0["t"] as? String == "hb" && $0["state"] as? String == "inactive" } }
        sync.register(page: "b1/t", site: "example.com", source: page)
        await self.wait("sync sent") { socket.messages.contains { $0["t"] as? String == "sync" } }
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 1}"#)
        await self.wait("synced") { sync.isSynced(page: "b1/t") }
        // The socket drops: after 2 s the synced page is fenced, then the routes are asked.
        factory.refuse = true
        socket.fail()
        await self.wait("fence", timeout: 4.0) { delegate.actions.contains(.fence) }
        XCTAssertTrue(sync.fencedBySocket)
        await self.wait("check routes") { delegate.actions.contains(.checkRoutes) }
        sync.socketRoutesChecked(resume: true)
        XCTAssertFalse(sync.fencedBySocket)
        sync.stop()
    }

    func testBudgetKeepsPageOnPhone() async {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: factory)
        let delegate = FakeDelegate()
        sync.delegate = delegate
        let page = FakePage()
        page.ls = ["big": String(repeating: "x", count: 300 * 1024)]
        sync.start()
        await self.wait("connected") { sync.connected }
        sync.register(page: "b1/t", site: "example.com", source: page)
        await self.wait("over budget") { sync.overBudget(page: "b1/t") != nil }
        XCTAssertEqual(sync.overBudget(page: "b1/t"), "too much page data (over 256 KB a minute)")
        XCTAssertFalse(sync.isSynced(page: "b1/t"))
        XCTAssertFalse(factory.sockets[0].messages.contains { $0["t"] as? String == "sync" }, "nothing over budget goes out")
        sync.stop()
    }
    /// The review's finding 9: the commit's syncs never wait without limit (a delta in flight whose acknowledgement does
    /// not come, a page that does not answer): they give up after their bound, so the commit stays inside its
    /// background task.
    func testCommitSyncsAreBounded() async {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: factory)
        sync.ackTimeout = 30.0
        let page = FakePage()
        sync.start()
        await self.wait("connected") { sync.connected }
        sync.register(page: "b1/t", site: "example.com", source: page)
        let socket = factory.sockets[0]
        await self.wait("full sync sent") { socket.messages.contains { $0["t"] as? String == "sync" } }
        // Never acknowledged: the first delta stays in flight.
        let started = Date()
        let cookies = await sync.syncCookies(page: "b1/t", within: 0.5)
        XCTAssertFalse(cookies)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        let storage = await sync.syncStorage(page: "b1/t", within: 0.3)
        XCTAssertFalse(storage)
        let late = await CloudSync.bounded(0.1) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return true
        }
        XCTAssertFalse(late)
        let quick = await CloudSync.bounded(2.0) { true }
        XCTAssertTrue(quick)
        sync.stop()
    }

    /// A storage write the hooks did not report (a write by property, a document whose hooks came too late) reaches
    /// the shadow by the storage poll while Relay is active; nothing is sent when nothing changed.
    func testStoragePollCatchesUnreportedWrites() async {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: factory)
        sync.storagePollInterval = 0.6
        let page = FakePage()
        sync.start()
        await self.wait("connected") { sync.connected }
        sync.register(page: "b1/t", site: "example.com", source: page)
        let socket = factory.sockets[0]
        await self.wait("full sync sent") { socket.messages.contains { $0["t"] as? String == "sync" } }
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 1}"#)
        await self.wait("synced") { sync.isSynced(page: "b1/t") }
        // Nothing changed: polls send nothing.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(socket.messages.filter { $0["t"] as? String == "sync" }.count, 1)
        // A sign-in token, with no pageChanged from the hooks.
        page.ls["token"] = "signed-in"
        await self.wait("polled delta", timeout: 3.0) { socket.messages.filter { $0["t"] as? String == "sync" }.count == 2 }
        let delta = socket.messages.filter { $0["t"] as? String == "sync" }[1]
        let part = ((delta["d"] as? [String: Any])?["origins"] as? [String: Any])?["https://app.example.com"] as? [String: Any]
        XCTAssertEqual((part?["ls_set"] as? [String: Any])?["token"] as? String, "signed-in")
        // Not while Relay is in the background.
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 2}"#)
        await self.wait("synced again") { sync.mirror(page: "b1/t")?.localStorage["https://app.example.com"]?["token"] == CloudMerge.hash("signed-in") }
        sync.appState = .background
        page.ls["token"] = "rotated"
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(socket.messages.filter { $0["t"] as? String == "sync" }.count, 2)
        sync.stop()
    }

    /// A page followed afresh (a take-back's restored page) starts with a full sync, and need_full (the service dropped
    /// the shadow at a give-back) brings another full one.
    func testFreshRegistrationAndNeedFullAreFull() async {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: factory)
        let page = FakePage()
        sync.start()
        await self.wait("connected") { sync.connected }
        sync.register(page: "b1/t", site: "example.com", source: page)
        let socket = factory.sockets[0]
        await self.wait("full sync sent") { socket.messages.contains { $0["t"] as? String == "sync" } }
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 1}"#)
        await self.wait("synced") { sync.isSynced(page: "b1/t") }
        // Followed afresh: unregistered and registered again.
        sync.unregister(page: "b1/t")
        sync.register(page: "b1/t", site: "example.com", source: page)
        await self.wait("second full") { socket.messages.filter { $0["t"] as? String == "sync" }.count == 2 }
        XCTAssertEqual(socket.messages.filter { $0["t"] as? String == "sync" }[1]["full"] as? Bool, true)
        sync.stop()
    }

    /// A closing page's last delta: storage and cookies, acknowledged (true) or given up at its bound (false), never
    /// later.
    func testClosingPageLastDelta() async {
        let factory = FakeFactory()
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: factory)
        sync.ackTimeout = 30.0
        let page = FakePage()
        sync.start()
        await self.wait("connected") { sync.connected }
        sync.register(page: "b1/t", site: "example.com", source: page)
        let socket = factory.sockets[0]
        await self.wait("full sync sent") { socket.messages.contains { $0["t"] as? String == "sync" } }
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 1}"#)
        await self.wait("synced") { sync.isSynced(page: "b1/t") }
        // The bot's last step rotated the token just before the close.
        page.ls["rt"] = "rotated"
        let last = Task { await sync.syncStorage(page: "b1/t", within: CloudFence.closingDeltaWait) }
        await self.wait("last delta sent") { socket.messages.filter { $0["t"] as? String == "sync" }.count == 2 }
        let delta = socket.messages.filter { $0["t"] as? String == "sync" }[1]
        XCTAssertEqual(((((delta["d"] as? [String: Any])?["origins"] as? [String: Any])?["https://app.example.com"] as? [String: Any])?["ls_set"] as? [String: Any])?["rt"] as? String, "rotated")
        socket.deliver(#"{"t": "synced", "site": "example.com", "page": "b1/t", "seq": 2}"#)
        let acked = await last.value
        XCTAssertTrue(acked)
        // Not acknowledged: given up at the bound.
        page.ls["rt"] = "rotated-again"
        let started = Date()
        let unacked = await sync.syncStorage(page: "b1/t", within: 0.4)
        XCTAssertFalse(unacked)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        sync.unregister(page: "b1/t")
        XCTAssertNil(sync.site(page: "b1/t"), "released whatever the outcome")
        sync.stop()
    }

    /// The ticket stays at hand with no socket (sites in the cloud): their mailbox is read with it.
    func testTicketKeptWithoutSocket() async {
        let sync = CloudSync(deviceId: "ios-1", plugin: FakePlugin(), factory: FakeFactory())
        XCTAssertNil(sync.unexpiredTicket())
        sync.keepTicketFresh(true)
        await self.wait("ticket") { sync.unexpiredTicket() != nil }
        XCTAssertTrue(sync.keepTicket)
        XCTAssertFalse(sync.wanted)
        sync.start()
        sync.stop()
        XCTAssertNotNil(sync.unexpiredTicket(margin: 60.0), "stopping the socket keeps the ticket")
        sync.keepTicketFresh(false)
        XCTAssertFalse(sync.keepTicket)
    }

    /// The mailbox's three answers: there, none (404), not reached (try again later). A plain-http service off this
    /// device is never asked.
    func testMailboxFetch() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubMailboxProtocol.self]
        let session = URLSession(configuration: configuration)
        let ticket = CloudTicket(ticket: "tk", expiresAt: 0, serviceURL: "http://127.0.0.1:8976", tier: "standard")
        let client = CloudServiceClient(ticket: ticket, session: session)
        let found = await client.fetchMailbox(site: "found.example")
        XCTAssertEqual(found, .found(CloudMailbox(site: "found.example", epoch: 9)))
        let none = await client.fetchMailbox(site: "none.example")
        XCTAssertEqual(none, .none)
        let failed = await client.fetchMailbox(site: "broken.example")
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(StubMailboxProtocol.tickets(), ["tk", "tk", "tk"])
        let remote = CloudServiceClient(ticket: CloudTicket(ticket: "tk", expiresAt: 0, serviceURL: "http://cloud.example", tier: "standard"), session: session)
        let refused = await remote.fetchMailbox(site: "found.example")
        XCTAssertEqual(refused, .failed)
        XCTAssertEqual(StubMailboxProtocol.tickets().count, 3, "the ticket never went out in cleartext")
    }
}

final class StubMailboxProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var seen: [String] = []

    static func tickets() -> [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.seen
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        StubMailboxProtocol.lock.lock()
        StubMailboxProtocol.seen.append(self.request.value(forHTTPHeaderField: "X-Relay-Cloud-Ticket") ?? "")
        StubMailboxProtocol.lock.unlock()
        let path = self.request.url?.path ?? ""
        let status: Int
        var body = Data()
        if path.hasSuffix("/found.example") {
            status = 200
            body = Data(#"{"site": "found.example", "epoch": 9}"#.utf8)
        } else if path.hasSuffix("/none.example") {
            status = 404
        } else {
            status = 502
        }
        let response = HTTPURLResponse(url: self.request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: body)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
    }
}
