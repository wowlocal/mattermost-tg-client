import Foundation
import XCTest
@testable import RelayCloudHandoff

@MainActor
final class CloudMirrorWritesTests: XCTestCase {
    private actor Gate {
        var blocked: CheckedContinuation<Void, Never>?
        var order: [String] = []

        func store(_ value: CloudMirrorWrites.Value, _ file: URL) async -> Bool {
            if file.lastPathComponent == "b" { return true }
            self.order.append(value.keys.first ?? "removed")
            if self.order.count == 1 { await withCheckedContinuation { self.blocked = $0 } }
            return true
        }
        func resume() {
            self.blocked?.resume()
            self.blocked = nil
        }
    }

    func testRecreatedSessionReadsLatestAndFlushIsOrderedPerAccount() async throws {
        let gate = Gate()
        let queue = CloudMirrorWrites(persist: { await gate.store($0, $1) })
        let a = URL(fileURLWithPath: "/test/a")
        let b = URL(fileURLWithPath: "/test/b")
        queue.save(["first": .init()], at: a)
        for _ in 0 ..< 100 {
            if await gate.blocked != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        queue.save(["second": .init()], at: a)
        XCTAssertNotNil(queue.latest(at: a)?["second"])
        let pending = Task { await queue.flush(at: a) }
        queue.save(["other": .init()], at: b)
        let other = await queue.flush(at: b)
        XCTAssertTrue(other)
        let before = await gate.order
        XCTAssertEqual(before, ["first"])
        await gate.resume()
        let saved = await pending.value
        XCTAssertTrue(saved)
        let after = await gate.order
        XCTAssertEqual(after, ["first", "second"])
    }

    func testUnchangedMirrorCanRecoverWhenDiskBecomesWritable() async {
        actor Disk {
            var calls = 0
            func write() -> Bool { calls += 1; return calls > 2 }
        }
        let disk = Disk()
        let queue = CloudMirrorWrites(persist: { _, _ in await disk.write() })
        let url = URL(fileURLWithPath: "/test/recover")
        queue.save(["unchanged": .init()], at: url)
        let first = await queue.flush(at: url)
        let second = await queue.flush(at: url)
        XCTAssertFalse(first)
        XCTAssertTrue(second)
        let attempts = await disk.calls
        XCTAssertEqual(attempts, 3)
    }

    func testFailedSaveDoesNotClaimSuccess() async {
        let queue = CloudMirrorWrites(persist: { _, _ in false })
        let url = URL(fileURLWithPath: "/test/failed")
        queue.save(["first": .init()], at: url)
        let saved = await queue.flush(at: url)
        XCTAssertFalse(saved)
        XCTAssertNotNil(queue.latest(at: url)?["first"])
    }
}
