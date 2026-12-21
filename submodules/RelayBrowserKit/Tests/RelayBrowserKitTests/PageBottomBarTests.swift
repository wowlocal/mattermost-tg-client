import Foundation
import Testing
@testable import RelayBrowserKit

struct PageBottomBarTests {
    @Test
    func parsesTheScriptsRects() {
        let result: [Any] = [[NSNumber(value: 0), NSNumber(value: 1240.5), NSNumber(value: 402), NSNumber(value: 61)], [8.0, 900.0, 60.0, 60.0]]
        #expect(PageBottomBar.rects(from: result) == [CGRect(x: 0.0, y: 1240.5, width: 402.0, height: 61.0), CGRect(x: 8.0, y: 900.0, width: 60.0, height: 60.0)])
    }

    @Test
    func dropsMalformedRects() {
        #expect(PageBottomBar.rects(from: nil).isEmpty)
        #expect(PageBottomBar.rects(from: "[]").isEmpty)
        let result: [Any] = [[1.0, 2.0, 3.0], [0.0, 10.0, 0.0, 40.0], [0.0, 10.0, 100.0, -1.0], ["a", 1.0, 2.0, 3.0], [0.0, Double.nan, 10.0, 10.0], [0.0, 10.0, 100.0, 40.0]]
        #expect(PageBottomBar.rects(from: result) == [CGRect(x: 0.0, y: 10.0, width: 100.0, height: 40.0)])
    }

    @Test
    func scriptTestsTheBottomOfTheVisualViewport() {
        let script = PageBottomBar.script
        #expect(script.contains("elementsFromPoint"))
        #expect(script.contains("visualViewport"))
        #expect(script.contains("'fixed'") && script.contains("'sticky'"))
        #expect(!script.contains("\\("))
    }
}
