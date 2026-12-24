import XCTest
@testable import RelayBrowserKit

final class RelayOtterMotionTests: XCTestCase {
    func testOneArcAndGroundContact() {
        let start = RelayOtterMotion(seconds: 0)
        let crouch = RelayOtterMotion(seconds: 0.115)
        let peak = RelayOtterMotion(seconds: 0.39)
        let land = RelayOtterMotion(seconds: 0.68)
        XCTAssertLessThan(crouch.height, 0.95)
        XCTAssertEqual(crouch.lift, 0)
        XCTAssertEqual(peak.lift, 0.098, accuracy: 0.00001)
        XCTAssertGreaterThan(peak.feet, 0.99)
        XCTAssertLessThan(peak.shadowOpacity, 0.34)
        XCTAssertEqual(start.badgeOpacity, 0)
        XCTAssertEqual(peak.badgeOpacity, 1)
        XCTAssertGreaterThan(peak.badgeScale, 1)
        XCTAssertLessThan(land.height, 0.95)
        XCTAssertEqual(land.lift, 0)
        XCTAssertLessThan(RelayOtterMotion(seconds: 0.28).tail, 0)
        XCTAssertGreaterThan(RelayOtterMotion(seconds: 0.53).tail, 0.30)
        let rest = RelayOtterMotion(seconds: RelayOtterMotion.duration)
        XCTAssertEqual(rest, RelayOtterMotion(seconds: 100))
        XCTAssertEqual(rest.height, 1)
        XCTAssertEqual(rest.width, 1)
        XCTAssertEqual(rest.tilt, 0)
        XCTAssertEqual(rest.tail, 0)
        XCTAssertEqual(rest.feet, 0)
        XCTAssertEqual(rest.badgeScale, 1)
    }

    func testFlightStaysInTheWindowAtEveryScale() {
        for attention in [false, true] {
            var previous = RelayOtterMotion(seconds: 0, attention: attention)
            for ms in 1 ... 1000 {
                let pose = RelayOtterMotion(seconds: Double(ms) / 1000, attention: attention)
                if ms <= 390 {
                    XCTAssertGreaterThanOrEqual(pose.lift, previous.lift - 1e-8)
                } else {
                    XCTAssertLessThanOrEqual(pose.lift, previous.lift + 1e-8)
                }
                let crown = RelayOtterMotion.ground - pose.lift - RelayOtterMotion.size * pose.height
                XCTAssertGreaterThan(crown, 0.02)
                XCTAssertGreaterThanOrEqual(pose.lift, 0)
                XCTAssertLessThan(abs(pose.lift - previous.lift), 0.0013)
                XCTAssertLessThan(abs(pose.height - previous.height), 0.002)
                XCTAssertLessThan(abs(pose.tail - previous.tail), 0.0032)
                previous = pose
            }
        }
        let small = RelayOtterMotion(seconds: 0.39, attention: true)
        XCTAssertEqual(small.lift, 0.05096, accuracy: 0.00001)
    }
}
