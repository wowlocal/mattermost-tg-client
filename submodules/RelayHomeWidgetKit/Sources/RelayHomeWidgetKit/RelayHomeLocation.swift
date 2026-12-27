import Foundation

/// A location fix of this phone, kept only in the App Group (`location-app.json` by the app, `location-widget.json` by
/// the extension: one writer per file).
public struct RelayHomeLocationFix: Codable, Equatable {
    public var lat: Double
    public var lon: Double
    /// Metres.
    public var accuracy: Double
    /// ms since 1970.
    public var at: Int64

    public init(lat: Double, lon: Double, accuracy: Double, at: Int64) {
        self.lat = lat
        self.lon = lon
        self.accuracy = accuracy
        self.at = at
    }
}

public extension RelayHomeStore {
    static let appLocationFile = "location-app.json"
    static let widgetLocationFile = "location-widget.json"

    /// The newest fix either side wrote.
    func readLocation() -> RelayHomeLocationFix? {
        let fixes = [Self.appLocationFile, Self.widgetLocationFile].compactMap { name -> RelayHomeLocationFix? in
            guard let data = self.read(name) else {
                return nil
            }
            return try? JSONDecoder().decode(RelayHomeLocationFix.self, from: data)
        }
        return fixes.max(by: { $0.at < $1.at })
    }

    @discardableResult
    func writeLocation(_ fix: RelayHomeLocationFix, fromApp: Bool) -> Bool {
        guard let data = try? JSONEncoder().encode(fix) else {
            return false
        }
        return self.write(data, to: fromApp ? Self.appLocationFile : Self.widgetLocationFile)
    }
}

