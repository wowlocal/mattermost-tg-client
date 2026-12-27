import XCTest
@testable import MattermostSyncCore

private actor ActivityRecorder {
    var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

private actor ActivityGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var open = false
    func wait() async {
        if open { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { open = true; continuation?.resume(); continuation = nil }
}

final class AccountActivityTests: XCTestCase {
    private func waitFor(_ recorder: ActivityRecorder, count: Int) async throws {
        for _ in 0..<1000 {
            if await recorder.values.count >= count { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Activity did not start")
    }

    func testActivationChecksADisconnectedSocketAtOnce() {
        // Not connected: checked whatever the time away (a short trip to Settings, or no background seen).
        XCTAssertTrue(AccountSocketLifecycle.checksOnActivation(secondsAway: 2, connected: false))
        XCTAssertTrue(AccountSocketLifecycle.checksOnActivation(secondsAway: nil, connected: false))
        // Connected: only after 10 s away.
        XCTAssertFalse(AccountSocketLifecycle.checksOnActivation(secondsAway: 3, connected: true))
        XCTAssertFalse(AccountSocketLifecycle.checksOnActivation(secondsAway: nil, connected: true))
        XCTAssertTrue(AccountSocketLifecycle.checksOnActivation(secondsAway: 10, connected: true))
    }

    func testConnectionTimeline() {
        var timeline = ConnectionTimeline(capacity: 4, startedAt: 100)
        XCTAssertEqual(timeline.record("bootstrap", "attempt 1", at: 101), "bootstrap attempt 1 (+1.0s not connected)")
        XCTAssertEqual(timeline.record("ws", "connected", at: 103.5, connected: true), "ws connected (not connected for 3.5s)")
        XCTAssertNil(timeline.notConnectedSince)
        XCTAssertEqual(timeline.record("foreground", "after 4 s", at: 110), "foreground after 4 s")
        XCTAssertEqual(timeline.record("ws", "waitingToReconnect attempt 2 in 1.0s", at: 120, connected: false), "ws waitingToReconnect attempt 2 in 1.0s (+0.0s not connected)")
        XCTAssertEqual(timeline.record("ws", "connecting attempt 2", at: 121, connected: false), "ws connecting attempt 2 (+1.0s not connected)")
        XCTAssertEqual(timeline.notConnectedSince, 120)
        XCTAssertEqual(timeline.longestOutage, 3.5)
        // The capacity keeps the newest.
        XCTAssertEqual(timeline.events.count, 4)
        XCTAssertEqual(timeline.events.first?.kind, "ws")
        XCTAssertEqual(timeline.lines(now: 122).last, "-1.0s ws connecting attempt 2 [+1.0s]")
        timeline.record("ws", "connected", at: 400, connected: true)
        XCTAssertEqual(timeline.longestOutage, 280)
    }

    func testSocketPolicyDoesNotDependOnPrimaryPresence() {
        XCTAssertTrue(AccountSocketLifecycle.requiresSocket(mobile: true, foreground: true, callSignalling: false, stopped: false))
        XCTAssertTrue(AccountSocketLifecycle.requiresSocket(mobile: true, foreground: false, callSignalling: true, stopped: false))
        XCTAssertFalse(AccountSocketLifecycle.requiresSocket(mobile: true, foreground: false, callSignalling: false, stopped: false))
        XCTAssertFalse(AccountSocketLifecycle.requiresSocket(mobile: true, foreground: true, callSignalling: true, stopped: true))
        XCTAssertTrue(AccountSocketLifecycle.requiresSocket(mobile: false, foreground: false, callSignalling: false, stopped: false))
    }

    func testLatestForegroundWinsWhileConnectIsRunning() async throws {
        let recorder = ActivityRecorder(), gate = ActivityGate()
        let lifecycle = AccountSocketLifecycle(connect: { await recorder.append("connect"); await gate.wait() }, disconnect: { await recorder.append("disconnect") }, reconnect: { await recorder.append("reconnect") }, verify: { await recorder.append("verify") })
        let first = Task { await lifecycle.update(.init(revision: 1, required: true)) }
        try await waitFor(recorder, count: 1)
        await lifecycle.update(.init(revision: 2, required: false))
        await lifecycle.update(.init(revision: 3, required: true, verify: 1))
        await gate.release()
        await first.value
        await lifecycle.update(.init(revision: 2, required: false))
        let values = await recorder.values
        XCTAssertEqual(values, ["connect", "verify"])
    }

    func testBackgroundDuringConnectClosesTheSocketAndIgnoresReconnect() async throws {
        let recorder = ActivityRecorder(), gate = ActivityGate()
        let lifecycle = AccountSocketLifecycle(connect: { await recorder.append("connect"); await gate.wait() }, disconnect: { await recorder.append("disconnect") }, reconnect: { await recorder.append("reconnect") }, verify: { await recorder.append("verify") })
        let first = Task { await lifecycle.update(.init(revision: 1, required: true)) }
        try await waitFor(recorder, count: 1)
        await lifecycle.update(.init(revision: 2, required: false, reconnect: 1, verify: 1))
        await gate.release()
        await first.value
        let values = await recorder.values
        XCTAssertEqual(values, ["connect", "disconnect"])
    }

    func testInitialActivationConnectsOnceThenChecksRetainedSocket() async {
        let recorder = ActivityRecorder()
        let lifecycle = AccountSocketLifecycle(connect: { await recorder.append("connect") }, disconnect: { await recorder.append("disconnect") }, reconnect: { await recorder.append("reconnect") }, verify: { await recorder.append("verify") })
        await lifecycle.update(.init(revision: 1, required: true, verify: 1))
        await lifecycle.update(.init(revision: 2, required: true, verify: 2))
        let values = await recorder.values
        XCTAssertEqual(values, ["connect", "verify"])
    }

    func testPresenceTransitionDuringAReportIsSentImmediatelyAfterIt() async throws {
        let recorder = ActivityRecorder(), gate = ActivityGate()
        let reporter = PresenceActivityReporter { active in
            await recorder.append(String(active))
            if active { await gate.wait() }
        }
        let first = Task { await reporter.update(.init(revision: 1, active: true, connected: true)) }
        try await waitFor(recorder, count: 1)
        await reporter.update(.init(revision: 2, active: false, connected: true))
        await gate.release()
        await first.value
        await reporter.update(.init(revision: 1, active: true, connected: true))
        let values = await recorder.values
        XCTAssertEqual(values, ["true", "false"])
    }

    func testFailedActivityBacksOffButANewTransitionDoesNotWait() async {
        let recorder = ActivityRecorder()
        let reporter = PresenceActivityReporter(now: { 0 }) { active in
            await recorder.append(String(active))
            if active { throw NSError(domain: "test", code: 1) }
        }
        await reporter.update(.init(revision: 1, active: true, connected: true))
        await reporter.update(.init(revision: 2, active: true, connected: true))
        await reporter.update(.init(revision: 3, active: true, connected: true))
        await reporter.update(.init(revision: 4, active: false, connected: true))
        await reporter.update(.init(revision: 5, active: true, connected: false))
        let values = await recorder.values
        XCTAssertEqual(values, ["true", "false"])
    }
}
