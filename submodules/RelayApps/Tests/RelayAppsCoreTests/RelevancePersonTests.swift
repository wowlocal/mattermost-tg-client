import XCTest
@testable import RelayAppsCore

/// The person's choices (design §2.4, §4.7, §5): pins, hides and Show Now per device; snoozes and Show Less synced,
/// last write wins, with an outbox.
final class RelevancePersonTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RelayAppsStrings.language = .en
    }

    private let now = 1_796_450_400_000.0
    private let key = RelevanceTarget.widget(app: "coffee", widget: "buy").key

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("relevance-person-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPinsKeepThePersonsOrderAndClearHides() {
        var state = RelevancePersonState()
        state.hide("a")
        state.showNow("b", until: now + 1)
        state.pin("a")
        state.pin("b")
        state.pin("c", at: 0)
        XCTAssertEqual(state.pins, ["c", "a", "b"])
        XCTAssertTrue(state.hidden.isEmpty)
        XCTAssertNil(state.shownNow["b"])
        state.pin("b", at: 0) // "Move to Top" is pin at the top
        XCTAssertEqual(state.pins, ["b", "c", "a"])
        state.unpin("c")
        XCTAssertEqual(state.pins, ["b", "a"])
        // A hide unpins.
        state.hide("a")
        XCTAssertEqual(state.pins, ["b"])
    }

    func testShowNowEndsAtMidnight() {
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        // 2026-12-05 22:40 Berlin.
        let date = Date(timeIntervalSince1970: 1_796_506_800)
        let midnight = RelevancePerson.nextMidnight(after: date, timeZone: berlin)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = berlin
        XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: midnight), DateComponents(day: 6, hour: 0, minute: 0))
        var state = RelevancePersonState()
        state.showNow(key, until: midnight.timeIntervalSince1970 * 1000)
        let hidden = RelevanceVerdict(show: false, by: .rule, rule: "stocked", reason: "Stocked")
        XCTAssertTrue(state.apply(hidden, key: key, now: date.timeIntervalSince1970 * 1000).show)
        XCTAssertFalse(state.apply(hidden, key: key, now: midnight.timeIntervalSince1970 * 1000).show)
        state.prune(now: midnight.timeIntervalSince1970 * 1000 + 1)
        XCTAssertTrue(state.shownNow.isEmpty)
    }

    func testSnoozeOptions() {
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        let date = Date(timeIntervalSince1970: 1_796_506_800) // Sat 22:40
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = berlin
        XCTAssertEqual(RelevancePerson.snoozeEnd(.hour, now: date, timeZone: berlin), date.addingTimeInterval(3600))
        XCTAssertEqual(calendar.dateComponents([.day, .hour], from: RelevancePerson.snoozeEnd(.tomorrow, now: date, timeZone: berlin)), DateComponents(day: 6, hour: 8))
        XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: RelevancePerson.snoozeEnd(.week, now: date, timeZone: berlin)), DateComponents(day: 12, hour: 22, minute: 40))
    }

    func testSnoozeAndShowLessSyncLastWriteWins() {
        var phone = RelevancePersonState()
        var ipad = RelevancePersonState()
        phone.snooze(key, until: now + 3_600_000, now: now, device: "phone")
        phone.showLess(key, now: now, device: "phone")
        // The phone sends its outbox; the server hands it to the iPad.
        let sent = phone.pendingSync()
        XCTAssertEqual(sent.snoozes[key]?.value, now + 3_600_000)
        XCTAssertEqual(sent.showLess[key]?.value, 1)
        XCTAssertTrue(ipad.merge(sent))
        XCTAssertEqual(ipad.snoozedUntil(key, now: now), now + 3_600_000)
        XCTAssertEqual(ipad.showLessLevel(key), 1)
        // Merged choices are not the iPad's to send.
        XCTAssertTrue(ipad.outbox.isEmpty)
        phone.acknowledge(sent)
        XCTAssertTrue(phone.outbox.isEmpty)
        // The iPad ends the snooze later: that wins on the phone; an older snooze does not come back.
        ipad.endSnooze(key, now: now + 60_000, device: "ipad")
        XCTAssertNil(ipad.snoozedUntil(key, now: now + 60_001))
        phone.merge(ipad.pendingSync())
        XCTAssertNil(phone.snoozedUntil(key, now: now + 60_001))
        phone.merge(sent)
        XCTAssertNil(phone.snoozedUntil(key, now: now + 60_001))
    }

    /// `PUT /v1/relevance/person {device, targets}` and the server's `person.targets` (SPEC §7).
    func testWireShape() throws {
        var state = RelevancePersonState()
        state.snooze(key, until: now + 3_600_000, now: now, device: "phone")
        state.showLess(key, now: now + 5, device: "phone")
        let sent = state.wireTargets()
        XCTAssertEqual(sent[key], .init(snoozedUntil: now + 3_600_000, showLess: 1, t: now + 5))
        let json = String(decoding: try JSONEncoder().encode(sent), as: UTF8.self)
        XCTAssertTrue(json.contains("\"snoozed_until\"") && json.contains("\"show_less\""))
        state.acknowledge(wire: sent)
        XCTAssertTrue(state.outbox.isEmpty)
        // An older answer changes nothing.
        XCTAssertFalse(state.merge(wire: [key: .init(snoozedUntil: now + 9_999_999, showLess: 3, t: now, device: "ipad")]))
        // Another device ended the snooze later: a read without snoozed_until (or with 0) is no snooze, and without
        // show_less is level 0 (the server keeps a target's fields; what it lacks it does not have).
        XCTAssertTrue(state.merge(wire: [key: .init(snoozedUntil: 0, t: now + 10, device: "ipad")]))
        XCTAssertNil(state.snoozedUntil(key, now: now + 1))
        XCTAssertEqual(state.showLessLevel(key), 0)
    }

    /// An ended snooze is sent as null (SPEC §7: null clears it).
    func testEndedSnoozeIsSentAsNull() throws {
        var state = RelevancePersonState()
        state.snooze(key, until: now + 3_600_000, now: now, device: "phone")
        state.endSnooze(key, now: now + 60_000, device: "phone")
        let sent = state.wireTargets()
        XCTAssertNotNil(sent[key])
        XCTAssertNil(sent[key]?.snoozedUntil)
        XCTAssertEqual(sent[key]?.t, now + 60_000)
    }

    /// A full read (`GET /v1/relevance`) leaves cleared targets out: a synced choice it no longer lists is cleared here,
    /// unless this device has a change for it waiting to be sent.
    func testAFullReadClearsWhatTheServerNoLongerLists() {
        var state = RelevancePersonState()
        let other = RelevanceTarget.widget(app: "coffee", widget: "other").key
        state.merge(wire: [key: .init(snoozedUntil: now + 3_600_000, t: now, device: "ipad"), other: .init(showLess: 2, t: now, device: "ipad")])
        XCTAssertNotNil(state.snoozedUntil(key, now: now))
        state.showLess(other, level: 3, now: now + 5, device: "phone") // waiting to be sent
        state.merge(wire: [:], full: true)
        XCTAssertNil(state.snoozedUntil(key, now: now), "the snooze another device ended is gone")
        XCTAssertEqual(state.showLessLevel(other), 3, "a change waiting to be sent stays")
        // A partial answer (a PUT's) never clears.
        state.merge(wire: [key: .init(snoozedUntil: now + 3_600_000, t: now + 9, device: "ipad")])
        state.merge(wire: [:])
        XCTAssertNotNil(state.snoozedUntil(key, now: now))
    }

    /// Only keys the plugin accepts leave the device (one it refuses fails the whole request).
    func testOnlySyncableTargetsAreSent() {
        XCTAssertTrue(RelevanceTarget.isSyncable("widget:coffee/buy"))
        XCTAssertTrue(RelevanceTarget.isSyncable("app:smoke-coffee"))
        XCTAssertTrue(RelevanceTarget.isSyncable("hub:\(String(repeating: "a", count: 26)).weather"))
        XCTAssertFalse(RelevanceTarget.isSyncable("hub:bot.weather"))
        XCTAssertFalse(RelevanceTarget.isSyncable("widget:Coffee/buy"))
        XCTAssertFalse(RelevanceTarget.isSyncable("browser"))
        var state = RelevancePersonState()
        state.snooze("hub:bot.weather", until: now + 1000, now: now, device: "phone")
        state.snooze(key, until: now + 1000, now: now, device: "phone")
        XCTAssertEqual(Array(state.wireTargets().keys), [key])
    }

    func testAcknowledgeKeepsAChoiceThatChangedSince() {
        var state = RelevancePersonState()
        state.showLess(key, now: now, device: "phone")
        let sent = state.pendingSync()
        state.showLess(key, now: now + 1, device: "phone")
        state.acknowledge(sent)
        XCTAssertEqual(state.outbox, [key])
        XCTAssertEqual(state.pendingSync().showLess[key]?.value, 2)
    }

    func testShowLessHasThreeLevels() {
        var state = RelevancePersonState()
        for _ in 0 ..< 5 {
            state.showLess(key, now: now, device: "d")
        }
        XCTAssertEqual(state.showLessLevel(key), 3)
        state.showLess(key, level: 0, now: now, device: "d")
        XCTAssertEqual(state.showLessLevel(key), 0)
        let promoted = RelevanceVerdict(show: true, by: .rule, rule: "r", priority: 95)
        state.showLess(key, level: 1, now: now, device: "d")
        XCTAssertEqual(state.apply(promoted, key: key, now: now).priority, 57)
        XCTAssertFalse(state.apply(promoted, key: key, now: now).isPromoted)
    }

    func testChoicesPersistPerAccount() {
        let directory = self.tempDirectory()
        let person = RelevancePerson(directory: directory, device: "phone")
        var changes = 0
        person.onChange = { changes += 1 }
        let target = RelevanceTarget.widget(app: "coffee", widget: "buy")
        person.pin(target)
        person.snooze(.hub(id: "bot.weather"), until: Date(timeIntervalSince1970: (now + 3_600_000) / 1000), now: Date(timeIntervalSince1970: now / 1000))
        person.pin(target) // no change, no notice
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(person.revision, 2)
        let relaunched = RelevancePerson(directory: directory, device: "phone")
        XCTAssertEqual(relaunched.state.pins, [target.key])
        XCTAssertEqual(relaunched.state.snoozedUntil("hub:bot.weather", now: now), now + 3_600_000)
        XCTAssertEqual(relaunched.state.outbox, ["hub:bot.weather"])
    }

    /// Pins survive a bot's new layout revision (owner decision 1): they live in the person's own file, which a layout
    /// revision never writes, and a pinned tile is never hidden by rules (see also RelevanceComposeTests).
    func testPinsAreNotPartOfTheLayout() throws {
        let directory = self.tempDirectory()
        let person = RelevancePerson(directory: directory, device: "phone")
        person.pin(.icon(app: "coffee"))
        XCTAssertTrue(RelevancePerson(directory: directory, device: "phone").state.isPinned("app:coffee"))
        let verdict = person.state.apply(RelevanceVerdict(show: false, by: .rule, rule: "r"), key: "app:coffee", now: now)
        XCTAssertEqual(verdict.by, .pin)
    }
}
