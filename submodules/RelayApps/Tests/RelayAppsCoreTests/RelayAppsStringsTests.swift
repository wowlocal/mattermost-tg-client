import XCTest
import UIKit
@testable import RelayAppsCore

/// Relay's own words in the Hub, Apps and the drawer follow Telegram's language (QA 2026-12-14: they were English in a
/// Russian Telegram), and the menus Relay shows with Telegram's context menu still run their actions.
final class RelayAppsStringsTests: XCTestCase {
    override func tearDown() {
        RelayAppsStrings.language = .en
        super.tearDown()
    }

    func testLanguageFromTelegramsCode() {
        XCTAssertEqual(RelayAppsStrings.language(code: "ru"), .ru)
        XCTAssertEqual(RelayAppsStrings.language(code: "ru-RU"), .ru)
        XCTAssertEqual(RelayAppsStrings.language(code: "en"), .en)
        XCTAssertEqual(RelayAppsStrings.language(code: "uk"), .en)
        XCTAssertEqual(RelayAppsStrings.language(code: nil), .en)
    }

    func testRussianPlurals() {
        let ru = RelayAppsStrings(.ru)
        XCTAssertEqual(ru.hiddenForNowCount(1), "1 скрыта на время")
        XCTAssertEqual(ru.hiddenForNowCount(3), "3 скрыты на время")
        XCTAssertEqual(ru.hiddenForNowCount(11), "11 скрыто на время")
        XCTAssertEqual(ru.botsMuted(2), "2 бота заглушены")
        XCTAssertEqual(ru.pullUpHint(apps: 21, widgets: 5), "Потяните вверх: 21 приложение и 5 виджетов")
        XCTAssertEqual(RelayAppsStrings(.en).botsMuted(1), "1 bot muted")
        XCTAssertEqual(RelayAppsStrings(.en).pullUpHint(apps: 13, widgets: 14), "Pull up for all 13 apps and 14 widgets")
    }

    func testAges() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ms: (TimeInterval) -> Int64 = { Int64((now.timeIntervalSince1970 - $0) * 1000.0) }
        let ru = RelayAppsStrings(.ru)
        let en = RelayAppsStrings(.en)
        XCTAssertEqual(en.updatedAgo(sinceMs: ms(10), now: now), "updated just now")
        XCTAssertEqual(ru.updatedAgo(sinceMs: ms(10), now: now), "обновлено только что")
        XCTAssertEqual(en.updatedAgo(sinceMs: ms(8 * 86400), now: now), "updated 8d ago")
        XCTAssertEqual(ru.updatedAgo(sinceMs: ms(8 * 86400), now: now), "обновлено 8 дн. назад")
        XCTAssertEqual(ru.updatedShort(sinceMs: ms(4 * 60), now: now), "обновлено 4 мин")
        XCTAssertEqual(en.dataAge(sinceMs: ms(3 * 3600), now: now), "● data 3h")
    }

    func testHubMenuFollowsTheLanguage() {
        RelayAppsStrings.language = .ru
        XCTAssertEqual(RelayAppsStrings.current.alwaysShow, "Всегда показывать")
        XCTAssertEqual(RelayHubSize.s.title, "Маленький")
        XCTAssertEqual(RelayHubLive.needsLabel(blockers: ["login"]), "войдите")
    }

    /// Telegram's menu (Relay's adapter) runs an action through `perform`, since UIKit offers no way to call a
    /// UIAction's handler.
    @MainActor
    func testMenuActionsCanBePerformed() {
        var ran = 0
        let action = RelayMenus.action(title: "A", subtitle: "sub", image: nil, attributes: .destructive) {
            ran += 1
        }
        XCTAssertTrue(RelayMenus.perform(action))
        XCTAssertEqual(ran, 1)
        XCTAssertTrue(action.attributes.contains(.destructive))
        XCTAssertFalse(RelayMenus.perform(UIAction(title: "plain") { _ in }), "an action not made by RelayMenus has no handler to run")
    }
}
