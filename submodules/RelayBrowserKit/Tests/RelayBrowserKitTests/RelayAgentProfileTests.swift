import Foundation
import XCTest
@testable import RelayBrowserKit

final class RelayAgentProfileTests: XCTestCase {
    func testSplitMemoryGroupsAndDisabledTarget() {
        let user: [String: Any] = ["id": "user", "enabled": true, "entries": ["Сохранил заметку"]]
        let note: [String: Any] = ["id": "memory", "enabled": false, "entries": [String]()]
        XCTAssertEqual(RelayAgentProfile.memory(["groups": [user, note]])?.first?.entries, ["Сохранил заметку"])
        XCTAssertNil(RelayAgentProfile.memory(["groups": [user, user]]))
        XCTAssertNil(RelayAgentProfile.memory(["groups": [user, ["id": "memory", "enabled": false, "entries": ["hidden"]]]]))
    }

    func testSkillNamesAndUpdatesAreExact() throws {
        let value: [String: Any] = ["id": "phone/review-app", "enabled": true, "description": "Review", "category": "mobile"]
        var skill = try XCTUnwrap(RelayAgentProfile.skills(["skills": [value]])?.first)
        XCTAssertNil(RelayAgentProfile.skills(["skills": [value, value]]))
        XCTAssertEqual(skill.title, "review app")
        skill.enabled = false
        XCTAssertEqual(skill.update["id"] as? String, "phone/review-app")
        XCTAssertTrue(skill.acknowledged(["id": skill.id, "ok": true, "enabled": false]))
        XCTAssertFalse(skill.acknowledged(["id": "review-app", "ok": true, "enabled": false]))
        XCTAssertFalse(skill.acknowledged(["id": skill.id, "ok": true, "enabled": true]))
        XCTAssertFalse(skill.acknowledged(["id": skill.id, "ok": true, "enabled": 0]))
    }

    func testMultiWordProviderAndSkillSearch() {
        XCTAssertTrue(RelayAgentProfile.matches(" CLOUD.ru  41 ", "Cloud.ru", "GigaChat 41B"))
        XCTAssertTrue(RelayAgentProfile.matches("поиск", "Поиск заметок"))
        XCTAssertFalse(RelayAgentProfile.matches("other 41", "GigaChat 41B"))
        XCTAssertTrue(RelayAgentProfile.matches(" ", ""))
        XCTAssertNil(RelayAgentProfile(["total": 2, "enabled": 3]))
    }
}
