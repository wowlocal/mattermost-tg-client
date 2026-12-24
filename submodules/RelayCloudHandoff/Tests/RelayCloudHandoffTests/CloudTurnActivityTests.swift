import Foundation
import XCTest
@testable import RelayCloudHandoff

final class CloudTurnActivityTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1000)

    private func tab(last: Int64? = 998000, root: String = "thread", channel: String = "dm", bot: String = "agent",
                     since: Int64? = 990000, attention: Bool = false) -> CloudRemoteTask {
        var table = CloudRouteTable()
        let task = CloudRouteTask(bot: bot, task: "job", channel: channel, root: root,
                                  handover: attention ? CloudHandover(id: "h") : nil, lastCommandAt: last)
        _ = table.apply(CloudRoute(site: "example.com", state: .cloud, epoch: 5, since: since, tasks: [task]))
        return table.remoteTasks()[0]
    }

    func testFinishIsScopedAndANewCommandReactivatesTheTab() {
        var activity = CloudTurnActivity()
        let working = CloudTurnActivity.Indicator.working(until: now.addingTimeInterval(18))
        XCTAssertEqual(activity.indicator(for: tab(), now: now, workingWindow: 20), working)
        XCTAssertTrue(activity.end(channel: "dm", bot: "agent", root: "thread", started: 995000, finished: 999000))
        XCTAssertFalse(activity.end(channel: "dm", bot: "agent", root: "thread", started: 995000, finished: 999000))
        XCTAssertEqual(activity.indicator(for: tab(), now: now, workingWindow: 20), .finished(at: now.addingTimeInterval(-1)))
        for other in [tab(root: "other"), tab(root: ""), tab(channel: "another"), tab(bot: "other")] {
            XCTAssertEqual(activity.indicator(for: other, now: now, workingWindow: 20), working)
        }
        XCTAssertEqual(activity.indicator(for: tab(last: 1000000), now: now, workingWindow: 20), .working(until: now.addingTimeInterval(20)))
        XCTAssertEqual(activity.indicator(for: tab(attention: true), now: now, workingWindow: 20), .needsPerson)
    }

    func testOnlyMatchingProgressKeepsALongRunningCommandVisible() {
        var activity = CloudTurnActivity()
        let old = tab(last: 960000, since: 950000)
        let working = CloudTurnActivity.Indicator.working(until: now.addingTimeInterval(18))
        XCTAssertTrue(activity.update(channel: "dm", bot: "agent", root: "thread", started: 955000, updated: 998000, now: now))
        XCTAssertEqual(activity.indicator(for: old, now: now, workingWindow: 20), working)
        XCTAssertEqual(activity.indicator(for: old, now: now.addingTimeInterval(18), workingWindow: 20), .idle)
        XCTAssertEqual(activity.indicator(for: tab(last: 960000, root: "other", since: 950000), now: now, workingWindow: 20), .idle)
        XCTAssertEqual(activity.indicator(for: tab(last: 951000, since: 950000), now: now, workingWindow: 20), .idle)
        XCTAssertFalse(activity.update(channel: "dm", bot: "agent", root: "thread", started: 955000, updated: 997000, now: now))
        XCTAssertFalse(activity.update(channel: "dm", bot: "agent", root: "thread", started: 955000, updated: .max, now: now))
        XCTAssertTrue(activity.end(channel: "dm", bot: "agent", root: "thread", started: 955000, finished: 999000))
        XCTAssertFalse(activity.update(channel: "dm", bot: "agent", root: "thread", started: 955000, updated: 1000000, now: now))
        XCTAssertEqual(activity.indicator(for: old, now: now, workingWindow: 20), .finished(at: now.addingTimeInterval(-1)))
        XCTAssertTrue(activity.update(channel: "dm", bot: "agent", root: "thread", started: 1000000, updated: 1001000, now: now))
        XCTAssertEqual(activity.indicator(for: old, now: now, workingWindow: 20), .finished(at: now.addingTimeInterval(-1)))
    }

    func testMissedProgressAndAnOldRouteAreNotPermanentWork() {
        var activity = CloudTurnActivity()
        XCTAssertEqual(activity.indicator(for: tab(), now: now.addingTimeInterval(18), workingWindow: 20), .idle)
        XCTAssertEqual(activity.indicator(for: tab(last: nil, since: nil), now: now, workingWindow: 20), .idle)
        XCTAssertEqual(activity.indicator(for: tab(last: nil), now: now, workingWindow: 20), .working(until: now.addingTimeInterval(10)))
        XCTAssertEqual(activity.indicator(for: tab(last: .max), now: now, workingWindow: 20), .idle)
        XCTAssertFalse(activity.end(channel: "dm", bot: "agent", root: "thread", started: 1000000, finished: 900000))
        XCTAssertTrue(activity.end(channel: "dm", bot: "agent", root: "thread", started: 999000, finished: 1000000))
        XCTAssertEqual(activity.indicator(for: tab(), now: now, workingWindow: 20), .working(until: now.addingTimeInterval(18)))
    }
}
