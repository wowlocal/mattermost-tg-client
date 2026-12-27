import XCTest
@testable import MattermostSyncCore

final class EditedMarkTests: XCTestCase {
    /// GENU-210: a bot's widget card the bot updates (its caption patched on a tap) shows no «изменено».
    func testBotWidgetCardHidesTheMark() {
        XCTAssertTrue(EditedMark.isHidden(isBotAuthor: true, hasProgress: false, hasWidgetProps: true))
    }

    func testProgressPostHidesTheMark() {
        XCTAssertTrue(EditedMark.isHidden(isBotAuthor: true, hasProgress: true, hasWidgetProps: false))
    }

    func testOrdinaryEditsKeepTheMark() {
        XCTAssertFalse(EditedMark.isHidden(isBotAuthor: true, hasProgress: false, hasWidgetProps: false))
        XCTAssertFalse(EditedMark.isHidden(isBotAuthor: false, hasProgress: false, hasWidgetProps: false))
        // A person's post with widget props is not a bot's card: their edit stays marked.
        XCTAssertFalse(EditedMark.isHidden(isBotAuthor: false, hasProgress: false, hasWidgetProps: true))
    }
}
