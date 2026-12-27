import Foundation
import CoreLocation
import RelayHomeWidgetKit

/// The device location for Relay Apps (docs/relay-location-widgets.md, «Location API»): `POST /__relay/location`
/// answers `relay.location(...)` and the page's `navigator.geolocation` (the bridge script polyfills it, because
/// WebKit gives `relayapp://` pages no working geolocation: rc-3, the owner's «Обновить гео» did nothing).
///
/// The only permission is the OS prompt («while using the app»), asked the first time a page on screen asks. A page
/// nobody sees (a bot's snapshot, a Hub card's run) never prompts: it gets a fix only when the permission is already
/// there. Errors carry the standard GeolocationPositionError codes (1 denied, 2 unavailable, 3 timeout). A fix is
/// also kept in the App Group for the Home Screen widgets that sort by distance; it never leaves the phone.
@MainActor
public final class RelayAppLocation: NSObject, CLLocationManagerDelegate {
    public static let shared = RelayAppLocation()

    public struct Fix {
        public var latitude: Double
        public var longitude: Double
        public var accuracy: Double
        public var altitude: Double?
        public var altitudeAccuracy: Double?
        public var heading: Double?
        public var speed: Double?
        /// ms since 1970.
        public var timestamp: Int64

        init(_ location: CLLocation) {
            self.latitude = location.coordinate.latitude
            self.longitude = location.coordinate.longitude
            self.accuracy = max(0.0, location.horizontalAccuracy)
            self.altitude = location.verticalAccuracy >= 0 ? location.altitude : nil
            self.altitudeAccuracy = location.verticalAccuracy >= 0 ? location.verticalAccuracy : nil
            self.heading = location.course >= 0 ? location.course : nil
            self.speed = location.speed >= 0 ? location.speed : nil
            self.timestamp = Int64(location.timestamp.timeIntervalSince1970 * 1000.0)
        }

        var json: [String: Any] {
            var out: [String: Any] = ["ok": true, "latitude": self.latitude, "longitude": self.longitude, "accuracy": self.accuracy, "timestamp": self.timestamp]
            out["altitude"] = self.altitude ?? NSNull()
            out["altitudeAccuracy"] = self.altitudeAccuracy ?? NSNull()
            out["heading"] = self.heading ?? NSNull()
            out["speed"] = self.speed ?? NSNull()
            return out
        }
    }

    public enum Failure: String, Error {
        case denied
        case unavailable
        case timeout

        /// GeolocationPositionError's code.
        var code: Int {
            switch self {
            case .denied:
                return 1
            case .unavailable:
                return 2
            case .timeout:
                return 3
            }
        }

        public var message: String {
            switch self {
            case .denied:
                return "User denied Geolocation"
            case .unavailable:
                return "Position unavailable"
            case .timeout:
                return "Timeout expired"
            }
        }
    }

    public struct Options {
        public var highAccuracy: Bool
        /// Seconds; a fix this young is answered at once (0: a new one).
        public var maxAge: Double
        /// Seconds for the fix itself, after the OS prompt (if any) was answered.
        public var timeout: Double
        /// The OS prompt may be shown (a page on screen).
        public var mayAsk: Bool

        public init(highAccuracy: Bool = false, maxAge: Double = 0, timeout: Double = 20, mayAsk: Bool = true) {
            self.highAccuracy = highAccuracy
            self.maxAge = maxAge
            self.timeout = timeout
            self.mayAsk = mayAsk
        }
    }

    private let manager = CLLocationManager()
    private var authorizationWaiters: [(id: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// Each waiter takes a fix no older than `oldest` (its start minus its `maxAge`): CoreLocation often hands the
    /// cached location first after `startUpdatingLocation`.
    private var fixWaiters: [(id: Int, oldest: Date, continuation: CheckedContinuation<Result<CLLocation, Failure>, Never>)] = []
    private var nextWaiter = 0
    private var updating = false

    /// Called with each new fix (the Home Screen widgets reload when a card sorts by distance).
    public var onFix: ((CLLocation) -> Void)?

    override init() {
        super.init()
        self.manager.delegate = self
        self.manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    public var authorization: CLAuthorizationStatus {
        return self.manager.authorizationStatus
    }

    /// Asks the OS when it never asked (the prompt shows only while Relay is active); answers when decided, or after
    /// `limit` seconds still undecided (a prompt dismissed by leaving the app: never hang, review fix).
    public func requestAuthorizationIfNeeded(limit: TimeInterval = 90) async {
        guard self.manager.authorizationStatus == .notDetermined else {
            return
        }
        self.nextWaiter += 1
        let id = self.nextWaiter
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.authorizationWaiters.append((id, continuation))
            // Asked again for each waiter: a prompt dismissed earlier shows again while Relay is in front.
            self.manager.requestWhenInUseAuthorization()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                guard let self, let index = self.authorizationWaiters.firstIndex(where: { $0.id == id }) else {
                    return
                }
                self.authorizationWaiters.remove(at: index).continuation.resume()
            }
        }
    }

    public func current(_ options: Options) async -> Result<Fix, Failure> {
        // A synchronous call to locationd: never on the main thread (Apple: it can make the UI unresponsive).
        let enabled = await Task.detached(priority: .userInitiated) {
            CLLocationManager.locationServicesEnabled()
        }.value
        guard enabled else {
            return .failure(.denied)
        }
        if self.manager.authorizationStatus == .notDetermined {
            guard options.mayAsk else {
                return .failure(.denied)
            }
            // The person answers the prompt in their own time (the page's timeout starts after it, as in Safari).
            await self.requestAuthorizationIfNeeded()
        }
        switch self.manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            break
        default:
            return .failure(.denied)
        }
        if options.maxAge > 0, let last = self.manager.location, -last.timestamp.timeIntervalSinceNow <= options.maxAge {
            self.keep(last)
            return .success(Fix(last))
        }
        if options.highAccuracy {
            self.manager.desiredAccuracy = kCLLocationAccuracyBest
        }
        let timeout = min(max(options.timeout, 0.5), 60.0)
        self.nextWaiter += 1
        let id = self.nextWaiter
        let result: Result<CLLocation, Failure> = await withCheckedContinuation { continuation in
            self.fixWaiters.append((id, Date().addingTimeInterval(-max(options.maxAge, 0.0) - 1.0), continuation))
            if !self.updating {
                self.updating = true
                self.manager.startUpdatingLocation()
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finish(id: id, .failure(.timeout))
            }
        }
        return result.map { Fix($0) }
    }

    private func finish(id: Int, _ result: Result<CLLocation, Failure>) {
        guard let index = self.fixWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = self.fixWaiters.remove(at: index)
        waiter.continuation.resume(returning: result)
        self.stopIfIdle()
    }

    private func finishAll(_ result: Result<CLLocation, Failure>) {
        let waiters = self.fixWaiters
        self.fixWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: result)
        }
        self.stopIfIdle()
    }

    private func stopIfIdle() {
        if self.fixWaiters.isEmpty, self.updating {
            self.updating = false
            self.manager.stopUpdatingLocation()
            self.manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        }
    }

    /// Keeps a fix for the Home Screen widgets (App Group, this phone only).
    private func keep(_ location: CLLocation) {
        let fix = RelayHomeLocationFix(lat: location.coordinate.latitude, lon: location.coordinate.longitude, accuracy: max(0.0, location.horizontalAccuracy), at: Int64(location.timestamp.timeIntervalSince1970 * 1000.0))
        RelayHomeStore.shared()?.writeLocation(fix, fromApp: true)
        self.onFix?(location)
    }

    // MARK: CLLocationManagerDelegate

    nonisolated public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            guard manager.authorizationStatus != .notDetermined else {
                return
            }
            let waiters = self.authorizationWaiters
            self.authorizationWaiters.removeAll()
            for waiter in waiters {
                waiter.continuation.resume()
            }
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                break
            default:
                self.finishAll(.failure(.denied))
            }
        }
    }

    nonisolated public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            guard let location = locations.last(where: { $0.horizontalAccuracy >= 0 }) else {
                return
            }
            self.keep(location)
            // Only the waiters this fix is fresh enough for; the others wait for the next one (or their timeout).
            let ready = self.fixWaiters.filter { location.timestamp >= $0.oldest }
            self.fixWaiters.removeAll(where: { location.timestamp >= $0.oldest })
            for waiter in ready {
                waiter.continuation.resume(returning: .success(location))
            }
            self.stopIfIdle()
        }
    }

    nonisolated public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            let code = (error as? CLError)?.code
            if code == .locationUnknown {
                // CoreLocation keeps trying: the waiters' own timeouts end them.
                return
            }
            self.finishAll(.failure(code == .denied ? .denied : .unavailable))
        }
    }

    // MARK: The page's request

    /// `POST /__relay/location {timeout (ms), maximumAge (ms), enableHighAccuracy}` → the fix, or `{ok: false, code,
    /// error, message}`.
    func respond(request: URLRequest, mayAsk: Bool) async -> RelayAppPage.Response {
        let object = RelayAppNative.body(of: request).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        func seconds(_ key: String, _ fallback: Double) -> Double {
            guard let number = object[key] as? NSNumber else {
                return fallback
            }
            let value = number.doubleValue
            return value.isFinite ? max(0.0, value / 1000.0) : fallback
        }
        let options = Options(highAccuracy: (object["enableHighAccuracy"] as? Bool) ?? false, maxAge: seconds("maximumAge", 0), timeout: seconds("timeout", 20), mayAsk: mayAsk)
        switch await self.current(options) {
        case let .success(fix):
            return RelayAppNative.json(200, fix.json)
        case let .failure(failure):
            return RelayAppNative.json(200, ["ok": false, "code": failure.code, "error": failure.rawValue, "message": failure.message])
        }
    }
}
