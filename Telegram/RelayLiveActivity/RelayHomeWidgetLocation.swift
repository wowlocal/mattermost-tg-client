import Foundation
import CoreLocation
import AppIntents
import WidgetKit
import RelayHomeWidgetKit

// Home Screen list bindings (docs/relay-location-widgets.md), the extension's side: the phone's location for a card that
// sorts or shows by distance (`NSWidgetWantsLocation`; the app's when-in-use permission, which the extension cannot
// ask for: the widget says so and a tap opens Relay, which asks), and the row actions' App Intent.

@MainActor
final class RelayHomeWidgetLocation: NSObject, CLLocationManagerDelegate {
    static let shared = RelayHomeWidgetLocation()

    /// A fix younger than this is used as it is.
    static let freshFor: TimeInterval = 4 * 60

    private let manager = CLLocationManager()
    private var waiters: [CheckedContinuation<CLLocation?, Never>] = []
    /// The round the waiters belong to: a timer left from an earlier round never ends a later one (review fix).
    private var round = 0

    override init() {
        super.init()
        self.manager.delegate = self
        self.manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    @available(iOS 17.0, *)
    func locate(store: RelayHomeStore) async -> RelayHomeTimeline.Location {
        let access = self.access()
        let fix = await self.fix(store: store)
        return RelayHomeTimeline.Location(access: access, fix: fix)
    }

    func access() -> RelayHomeLocationAccess {
        switch self.manager.authorizationStatus {
        case .notDetermined:
            return .notAsked
        case .authorizedWhenInUse, .authorizedAlways:
            return self.manager.isAuthorizedForWidgetUpdates ? .allowed : .widgetDenied
        default:
            return .denied
        }
    }

    /// The newest fix: the stored one when it is fresh, else a new one (at most `timeout`), kept in the App Group.
    func fix(store: RelayHomeStore, timeout: TimeInterval = 8) async -> RelayHomeLocationFix? {
        let stored = store.readLocation()
        if let stored, Date().timeIntervalSince1970 * 1000.0 - Double(stored.at) < Self.freshFor * 1000.0 {
            return stored
        }
        guard self.access() == .allowed else {
            return stored
        }
        let location: CLLocation? = await withCheckedContinuation { continuation in
            self.waiters.append(continuation)
            if self.waiters.count == 1 {
                self.round += 1
                let round = self.round
                self.manager.requestLocation()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if let self, self.round == round {
                        self.finish(nil)
                    }
                }
            }
        }
        guard let location else {
            return stored
        }
        let fix = RelayHomeLocationFix(lat: location.coordinate.latitude, lon: location.coordinate.longitude, accuracy: max(0.0, location.horizontalAccuracy), at: Int64(location.timestamp.timeIntervalSince1970 * 1000.0))
        store.writeLocation(fix, fromApp: false)
        return fix
    }

    private func finish(_ location: CLLocation?) {
        self.round += 1
        let waiters = self.waiters
        self.waiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: location)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        Task { @MainActor in
            self.finish(location)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.finish(nil)
        }
    }
}

/// A row action's tap on the widget (a toggle or a counter, or its undo): the op goes into the overlay (the widget
/// redraws with it at once), then the queue is sent, exactly once by its op id.
@available(iOS 17.0, *)
struct RelayHomeRowIntent: AppIntent {
    static var title: LocalizedStringResource = "Row action"
    static var isDiscoverable: Bool = false

    @Parameter(title: "Widget")
    var key: String
    @Parameter(title: "Row")
    var row: String
    @Parameter(title: "State")
    var stateKey: String
    /// 0: add, 1: set a bool, 2: set a number.
    @Parameter(title: "Kind")
    var kind: Int
    @Parameter(title: "Value")
    var value: Int
    @Parameter(title: "Undo")
    var undo: Bool

    init() {
    }

    init(key: String, op: RelayHomeRowOp, undo: Bool) {
        self.key = key
        self.row = op.row
        self.stateKey = op.stateKey
        self.undo = undo
        switch op.set {
        case let .bool(on)?:
            self.kind = 1
            self.value = on ? 1 : 0
        case let .int(number)?:
            self.kind = 2
            self.value = number
        case nil:
            self.kind = 0
            self.value = op.add ?? 0
        }
    }

    var op: RelayHomeRowOp {
        switch self.kind {
        case 1:
            return RelayHomeRowOp(row: self.row, stateKey: self.stateKey, set: .bool(self.value != 0), add: nil)
        case 2:
            return RelayHomeRowOp(row: self.row, stateKey: self.stateKey, set: .int(self.value), add: nil)
        default:
            return RelayHomeRowOp(row: self.row, stateKey: self.stateKey, set: nil, add: self.value)
        }
    }

    func perform() async throws -> some IntentResult {
        await RelayHomeExtensionSync.shared.rowOp(key: self.key, op: self.op, undo: self.undo)
        return .result()
    }
}
