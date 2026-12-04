import XCTest
import RichTextEditorCore
@testable import ChatRichTextEditorComposer

/// A table cell's blocks flatten to one run list (`ChatInputTableCell` is inline-only). After Merge Cells a cell
/// holds several paragraphs: they must be joined with a space, not glued ("mugsteapots").
final class TableCellJoinTests: XCTestCase {
    private func text(_ runs: [TextRun]) -> String {
        return runs.map { $0.text }.joined()
    }

    func testParagraphsAreJoinedWithASpace() {
        XCTAssertEqual(text(joinedCellRuns([[TextRun(text: "mugs")], [TextRun(text: "teapots")]])), "mugs teapots")
    }

    func testExistingWhitespaceAndEmptyPiecesAddNoSpace() {
        XCTAssertEqual(text(joinedCellRuns([[TextRun(text: "mugs ")], [TextRun(text: "teapots")]])), "mugs teapots")
        XCTAssertEqual(text(joinedCellRuns([[TextRun(text: "mugs")], [], [TextRun(text: "")], [TextRun(text: "teapots")]])), "mugs teapots")
        XCTAssertEqual(text(joinedCellRuns([[TextRun(text: "single")]])), "single")
        XCTAssertEqual(text(joinedCellRuns([])), "")
    }

    func testFormattingRunsStayAsTheyAre() {
        var bold = CharacterAttributes.plain
        bold.bold = true
        let runs = joinedCellRuns([[TextRun(text: "a", attributes: bold)], [TextRun(text: "b")]])
        XCTAssertEqual(runs.map { $0.text }, ["a", " ", "b"])
        XCTAssertEqual(runs[0].attributes, bold)
        XCTAssertEqual(runs[1].attributes, .plain)
    }
}
