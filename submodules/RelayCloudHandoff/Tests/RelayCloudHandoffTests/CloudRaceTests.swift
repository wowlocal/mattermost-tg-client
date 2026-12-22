import XCTest
@testable import RelayCloudHandoff

/// The commit's pages phase has a hard deadline: what finished goes, the rest is named and cancelled.
@MainActor
final class CloudRaceTests: XCTestCase {
    func testDeadlineTakesWhatFinished() async {
        let started = Date()
        let outcome = await CloudRace.run(deadline: Date().addingTimeInterval(0.3), jobs: [
            { index, progress in
                progress.step(index, "cookies")
                return "cookies"
            },
            { index, progress in
                progress.step(index, "pause")
                // A page script that never answers (no cancellation check: it does not care).
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { continuation.resume() }
                }
                return "late"
            },
            { index, progress in
                progress.step(index, "settle")
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                progress.step(index, "storage")
                return "storage"
            },
        ])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "the deadline, not the slow jobs")
        XCTAssertEqual(outcome.finished, [0: "cookies"])
        XCTAssertEqual(outcome.timedOut, [1: "pause", 2: "settle"])
    }

    func testAllFinishedBeforeTheDeadline() async {
        let started = Date()
        let outcome = await CloudRace.run(deadline: Date().addingTimeInterval(5.0), jobs: [
            { _, _ in "a" },
            { _, _ in
                try? await Task.sleep(nanoseconds: 50_000_000)
                return "b"
            },
        ])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "no wait for the deadline")
        XCTAssertEqual(outcome.finished, [0: "a", 1: "b"])
        XCTAssertEqual(outcome.timedOut, [:])
    }

    func testNoJobsAndAPastDeadline() async {
        let none = await CloudRace.run(deadline: Date().addingTimeInterval(5.0), jobs: [])
        XCTAssertEqual(none.finished, [:])
        var started = false
        let past = await CloudRace.run(deadline: Date().addingTimeInterval(-1.0), jobs: [
            { index, progress in
                started = true
                progress.step(index, "pause")
                return "x"
            },
        ])
        await Task.yield()
        XCTAssertFalse(started)
        XCTAssertTrue(past.finished.isEmpty)
        XCTAssertEqual(past.timedOut, [0: "start"], "the deadline came before the job began")
    }
}
