import Foundation

/// The optional deviceProfile in a page delta. Only the settings the cloud browser consumes may
/// cross the wire. The values come from the page world, so even the types are untrusted.
enum CloudDeviceProfile {
    static func viewport(_ value: [String: Any]?) -> CloudJSON? {
        guard let width = value?["width"] as? NSNumber, let height = value?["height"] as? NSNumber,
              (100 ... 8000).contains(width.doubleValue), (100 ... 8000).contains(height.doubleValue) else {
            return nil
        }
        return .object(["width": .number(width.doubleValue.rounded(.down)), "height": .number(height.doubleValue.rounded(.down))])
    }

    static func collect(_ raw: Any?) -> CloudJSON? {
        guard let input = raw as? [String: Any], let ua = input["ua"] as? String,
              !ua.isEmpty, ua.utf16.count < 400, ua.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        var result: [String: CloudJSON] = ["ua": .string(ua)]
        if let languages = input["languages"] as? [Any] {
            let valid = languages.compactMap { $0 as? String }.filter {
                !$0.isEmpty && $0.utf16.count <= 35 && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }
            if !valid.isEmpty {
                result["languages"] = .array(valid.prefix(4).map(CloudJSON.string))
            }
        }
        if let zone = input["tz"] as? String, !zone.isEmpty, zone.utf16.count < 64, zone.rangeOfCharacter(from: .controlCharacters) == nil {
            result["tz"] = .string(zone)
        }
        func number(_ value: Any?, in range: ClosedRange<Double>) -> Double? {
            guard let n = value as? NSNumber, !CloudJSON.isBool(n), range.contains(n.doubleValue) else {
                return nil
            }
            return n.doubleValue
        }
        result["screen"] = self.viewport(input["screen"] as? [String: Any])
        if let scale = number(input["dpr"], in: 0.5 ... 5) {
            result["dpr"] = .number(scale)
        }
        return .object(result)
    }
}
