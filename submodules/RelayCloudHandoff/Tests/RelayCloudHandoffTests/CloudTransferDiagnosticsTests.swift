import Foundation
import XCTest
@testable import RelayCloudHandoff

final class CloudTransferDiagnosticsTests: XCTestCase {
    final class Sink: @unchecked Sendable {
        var lines: [String] = [] // on the diagnostic queue, read after flush
    }

    func testUploadAndExportHaveOnlyStructuredMetadata() throws {
        let sink = Sink()
        CloudTransferDiagnostics.install { sink.lines.append($0) }
        defer {
            CloudTransferDiagnostics.install(nil)
            CloudTransferDiagnostics.flush()
        }
        let token = "fresh-attempt-01"
        CloudTransferDiagnostics.record(nil, .capture, .started)
        CloudTransferDiagnostics.record(token, .upload, .progress, bytes: 22490359, received: 524288, pages: 1)
        CloudTransferDiagnostics.record(token, .upload, .refusal("private.example/?key=sensitive"))
        CloudTransferDiagnostics.record("not-the-same", .finish, .success)
        CloudTransferDiagnostics.flush()
        XCTAssertEqual(sink.lines.count, 3)
        let log = sink.lines.map { "[RelayHandoff] 2026-12-25 11:47:01.000 " + $0 }.joined(separator: "\n")
        var bundle = CloudTransferDiagnostics.Export()
        bundle.add(log: log)
        let text = String(decoding: bundle.jsonLines, as: UTF8.self)
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains("sensitive"))
        XCTAssertFalse(text.contains("private.example"))
        let events = try text.split(separator: "\n").map {
            try JSONDecoder().decode(CloudTransferDiagnostics.Event.self, from: Data($0.utf8))
        }
        XCTAssertEqual(events.map(\.code), [.progress, .notConfirmed, .success])
        XCTAssertEqual(events.first?.attempt, "353b932d31250acc")
        XCTAssertEqual(events.first?.bytes, 22490359)
        XCTAssertEqual(events.first?.received, 524288)
        XCTAssertEqual(events.first?.attempt, events[1].attempt)
        XCTAssertNotEqual(events.first?.attempt, events.last?.attempt)
    }

    func testExtractionDropsUntrustedDetailAndRejectsBadIdentifiers() throws {
        var export = CloudTransferDiagnostics.Export()
        let event = #"{"version":1,"utcMs":4,"attempt":"353b932d31250acc","phase":"verify","code":"changedStorage","unsafe":"private"}"#
        export.add(log: "[RelayHandoff] at " + event + "\n[Other] " + event)
        export.add(log: "[RelayHandoff] at " + event.replacingOccurrences(of: "353b932d31250acc", with: "a-private-id"))
        export.add(log: "[RelayHandoff] at " + event.replacingOccurrences(of: "changedStorage", with: "unknown"))
        let output = String(decoding: export.jsonLines, as: UTF8.self)
        XCTAssertEqual(output.split(separator: "\n").count, 1)
        XCTAssertTrue(output.contains("changedStorage"))
        XCTAssertFalse(output.contains("unsafe"))
        XCTAssertFalse(output.contains("private"))
        XCTAssertFalse(output.contains("unknown"))
    }
}
