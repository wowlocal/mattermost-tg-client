import XCTest
@testable import RelayAppsCore

/// App tasks (docs/relay-widget-tasks.md): the bridge's task operations against a fake plugin and host.
@MainActor
final class AppTaskTests: XCTestCase {
    final class FakePlugin: RelayPluginTransport, @unchecked Sendable {
        var policy: Bool?
        var requests: [(String, String, [String: Any])] = []
        let lock = NSLock()

        func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
            let object = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            self.lock.lock()
            self.requests.append((method, path, object))
            let policy = self.policy
            self.lock.unlock()
            func answer(_ status: Int, _ value: [String: Any]) -> (Int, Data) {
                return (status, try! JSONSerialization.data(withJSONObject: value))
            }
            switch (method, path) {
            case ("POST", "v2/app-tasks"):
                if object["confirm"] as? String == "none" && policy == nil {
                    return answer(409, ["ok": false, "error": "confirm_needed", "app_name": "Coffee"])
                }
                let confirm = object["confirm"] as? String == "none" && policy == true ? "none" : "before_payment"
                return answer(200, ["id": object["id"] ?? "", "state": "queued", "confirm": confirm, "version": 2])
            case ("PUT", "v2/app-tasks/policy"):
                self.lock.lock()
                self.policy = object["auto_confirm"] as? Bool
                self.lock.unlock()
                return answer(200, ["auto_confirm": object["auto_confirm"] ?? false])
            case ("GET", "v2/app-tasks/t-1"):
                return answer(200, ["id": "t-1", "state": "needs_you", "root_id": "r", "page_task": "s.x", "bot_user_id": "b"])
            case ("GET", "v2/app-tasks/gone"):
                return answer(404, ["error": "not_found", "detail": "no such task"])
            case ("GET", "v2/app-tasks?app_id=old"):
                return answer(404, ["error": "not_found", "detail": "unknown route"])
            default:
                return answer(404, ["error": "not_found"])
            }
        }
    }

    final class FakeHost: RelayAppTaskHost {
        var answer: Bool?
        var asked = 0
        var opened: [[String: Any]] = []

        func relayAppTaskOpen(appId: String, task: [String: Any]) -> Bool {
            self.opened.append(task)
            return true
        }

        func relayAppTaskAskAutoConfirm(appId: String, appName: String) async -> Bool? {
            self.asked += 1
            return self.answer
        }
    }

    private var plugin: FakePlugin!
    private var host: FakeHost!
    private var agent: RelayAppAgent!

    override func setUp() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("app-task-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.plugin = FakePlugin()
        self.host = FakeHost()
        self.agent = RelayAppAgent(transport: self.plugin, directory: directory)
        self.agent.taskHost = self.host
    }

    private func call(_ op: String, _ fields: [String: Any]) async -> [String: Any] {
        var body = fields
        body["op"] = op
        var request = URLRequest(url: URL(string: "relayapp://coffee/__relay/agent")!)
        request.httpMethod = "POST"
        request.httpBody = try! JSONSerialization.data(withJSONObject: body)
        let response = await self.agent.respond(appId: "coffee", request: request)
        return (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    private let spec: [String: Any] = ["title": "Buy beans", "url": "http://127.0.0.1:8899/", "instructions": "1. Buy.", "success": "An order number"]

    func testStartSendsTheSpecWithAnId() async {
        let out = await self.call("task", ["spec": self.spec, "tapped": true])
        XCTAssertEqual(out["ok"] as? Bool, true)
        let sent = self.plugin.requests.first { $0.1 == "v2/app-tasks" }?.2
        XCTAssertEqual(sent?["app_id"] as? String, "coffee")
        XCTAssertEqual((sent?["id"] as? String)?.count, 36)
        XCTAssertEqual((out["value"] as? [String: Any])?["state"] as? String, "queued")
    }

    func testNoTapNoTask() async {
        let out = await self.call("task", ["spec": self.spec, "tapped": false])
        XCTAssertEqual(out["error"] as? String, "needs_tap")
        XCTAssertTrue(self.plugin.requests.isEmpty)
    }

    func testAutomaticPurchaseAsksOnceAndStoresTheAnswer() async {
        var none = self.spec
        none["confirm"] = "none"
        self.host.answer = true
        let out = await self.call("task", ["spec": none, "tapped": true])
        XCTAssertEqual(out["ok"] as? Bool, true)
        XCTAssertEqual((out["value"] as? [String: Any])?["confirm"] as? String, "none")
        XCTAssertEqual(self.host.asked, 1)
        XCTAssertEqual(self.agent.taskPolicy(appId: "coffee"), true)
        let starts = self.plugin.requests.filter { $0.1 == "v2/app-tasks" }
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(starts[0].2["id"] as? String, starts[1].2["id"] as? String, "the retry keeps the task's id")
    }

    func testDeclinedAutomaticPurchase() async {
        var none = self.spec
        none["confirm"] = "none"
        self.host.answer = false
        let out = await self.call("task", ["spec": none, "tapped": true])
        XCTAssertEqual(out["error"] as? String, "confirm_declined")
        XCTAssertEqual(self.agent.taskPolicy(appId: "coffee"), false)
        XCTAssertEqual(self.plugin.policy, false)
    }

    func testOpenAsksTheHostWithTheTask() async {
        let out = await self.call("task_open", ["id": "t-1"])
        XCTAssertEqual(out["value"] as? Bool, true)
        XCTAssertEqual(self.host.opened.first?["page_task"] as? String, "s.x")
    }

    func testErrorsAndOlderPlugin() async {
        let gone = await self.call("task_status", ["id": "gone"])
        XCTAssertEqual(gone["error"] as? String, "not_found")
        let list = await self.agent.respond(appId: "old", request: {
            var r = URLRequest(url: URL(string: "relayapp://old/__relay/agent")!)
            r.httpMethod = "POST"
            r.httpBody = try! JSONSerialization.data(withJSONObject: ["op": "task_list"])
            return r
        }())
        let object = (try? JSONSerialization.jsonObject(with: list.body) as? [String: Any]) ?? [:]
        XCTAssertEqual(object["error"] as? String, "unsupported")
        let bad = await self.call("task_status", ["id": "../x"])
        XCTAssertEqual(bad["error"] as? String, "bad_args")
    }

    func testSnapshotsMayOnlyReadTasks() {
        let body = { (op: String) in try! JSONSerialization.data(withJSONObject: ["op": op]) }
        for op in ["task", "task_cancel", "task_open"] {
            XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: body(op)), op)
        }
        for op in ["task_status", "task_list", "task_policy"] {
            XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: body(op)), op)
        }
    }
}
