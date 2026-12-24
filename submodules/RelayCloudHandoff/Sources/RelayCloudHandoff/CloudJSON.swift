import Foundation

/// Any JSON value: the parts of the wire whose shape is the page's (the delta's `d`, a mailbox's origins and cookies,
/// a page state). Converts to and from what `JSONSerialization` and `callAsyncJavaScript` give (`Any`).
public enum CloudJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([CloudJSON])
    case object([String: CloudJSON])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([CloudJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: CloudJSON].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .number(value):
            if value.rounded() == value, abs(value) < 9.0e15 {
                try container.encode(Int64(value))
            } else {
                try container.encode(value)
            }
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }

    /// From a `JSONSerialization` / WebKit value. Anything else (a date, a class instance) becomes its description.
    public init(any value: Any?) {
        guard let value, !(value is NSNull) else {
            self = .null
            return
        }
        if let number = value as? NSNumber {
            if CloudJSON.isBool(number) {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        } else if let string = value as? String {
            self = .string(string)
        } else if let array = value as? [Any] {
            self = .array(array.map { CloudJSON(any: $0) })
        } else if let object = value as? [String: Any] {
            self = .object(object.mapValues { CloudJSON(any: $0) })
        } else {
            self = .string(String(describing: value))
        }
    }

    /// What `JSONSerialization` takes (NSNull for null).
    public var any: Any {
        switch self {
        case .null:
            return NSNull()
        case let .bool(value):
            return value
        case let .number(value):
            if value.rounded() == value, abs(value) < 9.0e15 {
                return Int64(value)
            }
            return value
        case let .string(value):
            return value
        case let .array(value):
            return value.map { $0.any }
        case let .object(value):
            return value.mapValues { $0.any }
        }
    }

    public subscript(key: String) -> CloudJSON? {
        if case let .object(object) = self {
            return object[key]
        }
        return nil
    }

    public var stringValue: String? {
        if case let .string(value) = self {
            return value
        }
        return nil
    }

    public var objectValue: [String: CloudJSON]? {
        if case let .object(value) = self {
            return value
        }
        return nil
    }

    public var arrayValue: [CloudJSON]? {
        if case let .array(value) = self {
            return value
        }
        return nil
    }

    static func isBool(_ number: NSNumber) -> Bool {
        let type = String(cString: number.objCType)
        return type == "c" || type == "B"
    }
}

extension CloudJSON {
    /// Makes a value JSON-serializable (`callAsyncJavaScript` gives NSNull, nested dictionaries and numbers; a value
    /// of another kind becomes its description).
    public static func safe(_ value: Any?) -> Any {
        return CloudJSON(any: value).any
    }

    /// The value's JSON with sorted keys (the same value gives the same text): what hashes and size counts read.
    public static func canonical(_ value: Any?) -> Data {
        let safe = CloudJSON.safe(value)
        return (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys, .fragmentsAllowed])) ?? Data()
    }

    public static func canonicalString(_ value: Any?) -> String {
        return String(data: CloudJSON.canonical(value), encoding: .utf8) ?? ""
    }
}
