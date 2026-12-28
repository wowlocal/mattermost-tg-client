// Simulator-only input for mojo_agent.py. The agent checks the foreground frame through
// its existing AXe session before sending portrait coordinates. No accessibility client here.
import Foundation
import FBControlCore
import FBSimulatorControl

private final class Reporter: NSObject, FBEventReporter {
    var metadata: [String: String] = [:]
    func report(_ value: FBEventReporterSubject) {}
    func addMetadata(_ values: [String: String]) {}
}

private struct Gesture: Decodable {
    let udid: String
    let size: [Double]
    let points: [[Double]]
    let hold: Double
    let gap: Double
    let step: Double?

    func valid(for lane: String) -> Bool {
        guard udid == lane, size.count == 2, size[0] > 0, size[0] < 700, size[1] > size[0],
              (1 ... 30).contains(points.count), (0 ... 10).contains(hold), (0 ... 10).contains(gap) else {
            return false
        }
        for point in points {
            guard point.count == 2, (0 ... size[0]).contains(point[0]), (0 ... size[1]).contains(point[1]) else {
                return false
            }
        }
        if let step {
            return points.count == 2 && points[0] != points[1] && (0.25 ... 50).contains(step)
        }
        return Double(points.count) * hold + Double(points.count - 1) * gap <= 20
    }

    func send(to hid: FBSimulatorHID, logger: FBControlCoreLogger) async throws {
        if let step {
            let a = points[0]
            let b = points[1]
            let distance = hypot(b[0] - a[0], b[1] - a[1])
            // Same swipe generator and step as AXe 1.8. Avoid a zero-step path for a short drag.
            let event = FBSimulatorHIDEvent.swipe(
                a[0], yStart: a[1], xEnd: b[0], yEnd: b[1], delta: min(distance, step), duration: hold
            )
            try await hid.send(event: event, logger: logger)
        } else {
            for (index, point) in points.enumerated() {
                if index > 0 {
                    try await Task.sleep(nanoseconds: UInt64(gap * 1e9))
                }
                let down = FBSimulatorHIDEvent.touch(direction: .down, x: point[0], y: point[1])
                let up = FBSimulatorHIDEvent.touch(direction: .up, x: point[0], y: point[1])
                try await hid.send(event: .composite([down, .delay(hold), up]), logger: logger)
            }
        }
        try await Task.sleep(nanoseconds: 25_000_000)
    }
}

@main
struct RelayTouch {
    private static func reply(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    @MainActor static func main() async {
        guard CommandLine.arguments.count == 2,
              let lane = ProcessInfo.processInfo.environment["RELAY_QA_CONTACT_UDID"],
              lane == CommandLine.arguments[1], UUID(uuidString: lane) != nil else {
            exit(64)
        }
        let logger = FBCompositeLogger(loggers: [])
        do {
            try FBSimulatorControlFrameworkLoader.essentialFrameworks.loadPrivateFrameworks(logger)
            try FBSimulatorControlFrameworkLoader.xcodeFrameworks.loadPrivateFrameworks(logger)
            FBControlCoreGlobalConfiguration.defaultLogger = logger
            let configuration = FBSimulatorControlConfiguration(deviceSetPath: nil, logger: logger, reporter: Reporter())
            let control = try FBSimulatorControl.withConfiguration(configuration)
            guard let sim = control.set.allSimulators.first(where: { $0.udid == lane && $0.state == .booted }) else {
                reply("no booted simulator")
                exit(65)
            }
            let hid = try await sim.connectToHID()
            reply("ready")
            while let line = readLine() {
                guard let gesture = try? JSONDecoder().decode(Gesture.self, from: Data(line.utf8)),
                      gesture.valid(for: lane) else {
                    reply("invalid gesture")
                    continue
                }
                try await gesture.send(to: hid, logger: logger)
                reply("sent")
            }
            withExtendedLifetime(control) {}
        } catch {
            reply("input error " + String(describing: type(of: error)))
            exit(1)
        }
    }
}
