import XCTest
import UIKit
@testable import RelayAppsCore

/// Offscreen snapshots (docs/relay-widget-snapshot.md): the sheet a bot gets back, the blank check, and what a snapshot
/// page may not do.
final class SnapshotSheetTests: XCTestCase {
    private func image(_ size: CGSize, draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: size, format: format).image { draw($0.cgContext) }
    }

    func testBlankDetection() {
        XCTAssertTrue(RelaySnapshotSheet.looksBlank(nil))
        XCTAssertTrue(RelaySnapshotSheet.looksBlank(self.image(CGSize(width: 40, height: 40)) { _ in }))
        XCTAssertTrue(RelaySnapshotSheet.looksBlank(self.image(CGSize(width: 40, height: 40)) { ctx in
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }))
        XCTAssertFalse(RelaySnapshotSheet.looksBlank(self.image(CGSize(width: 40, height: 40)) { ctx in
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            ctx.setFillColor(UIColor.black.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 40))
        }))
    }

    func testCanvasAndScaleKeepTheLongEdge() {
        let cell = RelaySnapshotSheet.Cell(image: nil, size: CGSize(width: 171, height: 171), label: "x", card: .glass(22))
        let columns = [RelaySnapshotSheet.Column(dark: false, cells: [cell, cell]), RelaySnapshotSheet.Column(dark: true, cells: [cell, cell])]
        let canvas = RelaySnapshotSheet.canvasSize(columns)
        XCTAssertEqual(canvas.width, (171 + 32) * 2)
        XCTAssertGreaterThan(canvas.height, 171 * 2)
        XCTAssertEqual(RelaySnapshotSheet.scale(for: canvas, maxPixels: 1800, maxScale: 2), 2)
        let page = CGSize(width: 434 * 2, height: 2500)
        XCTAssertLessThanOrEqual(page.height * RelaySnapshotSheet.scale(for: page, maxPixels: 1600, maxScale: 1.5), 1600)
    }

    func testComposeMakesAPNG() {
        let picture = self.image(CGSize(width: 171, height: 171)) { ctx in
            ctx.setFillColor(UIColor.systemBlue.cgColor)
            ctx.fill(CGRect(x: 20, y: 20, width: 60, height: 60))
        }
        let columns = [RelaySnapshotSheet.Column(dark: false, cells: [RelaySnapshotSheet.Cell(image: picture, size: CGSize(width: 171, height: 171), label: "Water · S", card: .glass(22))]),
                       RelaySnapshotSheet.Column(dark: true, cells: [RelaySnapshotSheet.Cell(image: nil, size: CGSize(width: 171, height: 171), label: "Water · S", card: .glass(22))])]
        guard let sheet = RelaySnapshotSheet.compose(columns) else {
            return XCTFail("no sheet")
        }
        XCTAssertEqual(Array(sheet.png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertEqual(sheet.pixels.width, RelaySnapshotSheet.canvasSize(columns).width * 2)
        XCTAssertNil(RelaySnapshotSheet.compose([]))
    }

    /// The stale-band mitigation: a snapshot right after the device switched the app's version captures twice (the
    /// last kept), every capture after two animation frames and 150 ms.
    func testCapturePlanAfterAVersionSwitch() {
        XCTAssertEqual(RelaySnapshotSheet.captures(versionSwitched: true), 2)
        XCTAssertEqual(RelaySnapshotSheet.captures(versionSwitched: false), 1)
        XCTAssertEqual(RelaySnapshotSheet.settleBeforeCapture, 0.15, accuracy: 0.001)
    }

    func testSnapshotPagesRefuseActingHelpers() {
        let body = { (op: String) in try! JSONSerialization.data(withJSONObject: ["op": op]) }
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/browse", body: nil))
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/browse/close", body: nil))
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: body("tell")))
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: body("ask")))
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: body("call")))
        XCTAssertTrue(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: nil))
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: body("status")))
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/agent", body: body("tools")))
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__relay/fetch", body: nil))
        XCTAssertFalse(RelayAppSchemeHandler.refusedInSnapshot(path: "/__data/x", body: nil))
        let refusal = RelayAppSchemeHandler.snapshotRefusal("/__relay/agent")
        let object = try? JSONSerialization.jsonObject(with: refusal.body) as? [String: Any]
        XCTAssertEqual(object?["error"] as? String, "snapshot")
        XCTAssertEqual(refusal.status, 200)
    }
}
