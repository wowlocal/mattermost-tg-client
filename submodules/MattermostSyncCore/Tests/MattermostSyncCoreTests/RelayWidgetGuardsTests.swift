import XCTest
@testable import MattermostSyncCore

final class RelayWidgetGuardsTests: XCTestCase {
    func testServerSettingsFromConfig() {
        XCTAssertEqual(RelayWidgetServerSettings(config: [:]), .defaults)
        let off = RelayWidgetServerSettings(config: ["widgets_enabled": false])
        XCTAssertFalse(off.renders(bot: "b1"))
        let listed = RelayWidgetServerSettings(config: ["widgets_enabled": true, "widget_bots": ["b1", 7]])
        XCTAssertEqual(listed.bots, ["b1"])
        XCTAssertTrue(listed.renders(bot: "b1"))
        XCTAssertFalse(listed.renders(bot: "b2"))
        XCTAssertFalse(listed.renders(bot: ""))  // an author not known yet: not drawn while a list is set
        XCTAssertTrue(RelayWidgetServerSettings.defaults.renders(bot: ""))
        let data = try! JSONEncoder().encode(listed)
        XCTAssertEqual(try! JSONDecoder().decode(RelayWidgetServerSettings.self, from: data), listed)
    }

    func testSentinelCleanExitNeverDisables() {
        var record = RelayWidgetSentinelRecord()
        XCTAssertTrue(record.willBoot("post:a"))
        XCTAssertFalse(record.willBoot("post:a"))
        XCTAssertTrue(record.cleanExit())  // e.g. a force-quit from the switcher: the app went to the background first
        XCTAssertFalse(record.launch())
        XCTAssertFalse(record.isDisabled("post:a"))
    }

    func testSentinelOneCrashIsAStrikeTwoDisable() {
        var record = RelayWidgetSentinelRecord()
        _ = record.willBoot("post:a")
        XCTAssertTrue(record.launch())  // the app died while it booted
        XCTAssertFalse(record.isDisabled("post:a"))
        XCTAssertEqual(record.strikes["post:a"], 1)
        _ = record.willBoot("post:a")
        _ = record.launch()  // and again
        XCTAssertTrue(record.isDisabled("post:a"))
        XCTAssertTrue(record.booting.isEmpty)
    }

    func testSentinelReportClearsStrikes() {
        var record = RelayWidgetSentinelRecord()
        _ = record.willBoot("post:a")
        _ = record.launch()
        _ = record.willBoot("post:a")
        XCTAssertTrue(record.didReport("post:a"))  // this time it booted
        _ = record.launch()
        XCTAssertNil(record.strikes["post:a"])
        _ = record.willBoot("post:a")
        _ = record.launch()
        XCTAssertFalse(record.isDisabled("post:a"))  // one strike again, not two
    }

    func testSentinelEnable() {
        var record = RelayWidgetSentinelRecord()
        for _ in 0..<2 {
            _ = record.willBoot("app:x")
            _ = record.launch()
        }
        XCTAssertTrue(record.isDisabled("app:x"))
        XCTAssertTrue(record.enable("app:x"))
        XCTAssertFalse(record.isDisabled("app:x"))
        let data = try! JSONEncoder().encode(record)
        XCTAssertEqual(try! JSONDecoder().decode(RelayWidgetSentinelRecord.self, from: data), record)
    }
}
