import Foundation

// The widget relevance engine (design: ~/prototypes/relay-relevance/design.md; normative text to come in
// infra/relay-browser/relevance/SPEC.md). This file: Relex's value type and the semantics pinned in design §3.7.

/// A Relex value (§3.3): null, boolean, number (IEEE double, the only number type), string, list, map.
///
/// Equality is structural for lists and maps, and strings compare by Unicode scalars, not by Swift's canonical
/// equivalence (§3.7 #12). Booleans are never numbers (#3). There is no "undefined": absent is null (#4).
public enum RelexValue: Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case list([RelexValue])
    case map([String: RelexValue])

    public static func == (lhs: RelexValue, rhs: RelexValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case let (.bool(a), .bool(b)):
            return a == b
        case let (.number(a), .number(b)):
            return a == b
        case let (.string(a), .string(b)):
            return Relex.scalarsEqual(a, b)
        case let (.list(a), .list(b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0 == $1 }
        case let (.map(a), .map(b)):
            guard a.count == b.count else { return false }
            for (key, value) in a {
                guard let other = b[key], other == value else { return false }
            }
            return true
        default:
            return false
        }
    }

    public static let emptyMap = RelexValue.map([:])

    /// The member `key` of a map (absent: null); a list's item at a canonical index ("0", "17").
    public subscript(key: String) -> RelexValue {
        switch self {
        case let .map(map):
            return map[key] ?? .null
        case let .list(items):
            if let index = Relex.arrayIndex(key), index < items.count {
                return items[index]
            }
            return .null
        default:
            return .null
        }
    }

    /// A number that is not NaN.
    public var number: Double? {
        if case let .number(value) = self, !value.isNaN {
            return value
        }
        return nil
    }

    public var string: String? {
        if case let .string(value) = self {
            return value
        }
        return nil
    }

    /// Only `true` is true (§3.3).
    public var isTrue: Bool {
        if case .bool(true) = self {
            return true
        }
        return false
    }

    public var isNull: Bool {
        if case .null = self {
            return true
        }
        return false
    }

    /// The JSON loader's "present and not empty": a non-null value that is not false, 0 or "".
    var isPresent: Bool {
        switch self {
        case .null:
            return false
        case let .bool(value):
            return value
        case let .number(value):
            return value != 0 && !value.isNaN
        case let .string(value):
            return !value.isEmpty
        case .list, .map:
            return true
        }
    }
}

// MARK: - JSON

public extension RelexValue {
    /// Decodes JSON text with Relex's own reader: numbers from their text (§3.7 #11), and a number too large for a
    /// double is null (SPEC §3), where JSONSerialization would refuse the whole document.
    init(json data: Data) throws {
        var reader = RelexJSONReader(bytes: [UInt8](data))
        self = try reader.document()
    }

    /// From a `JSONSerialization` object.
    init(any: Any) {
        if any is NSNull {
            self = .null
        } else if let string = any as? String {
            self = .string(string)
        } else if let number = any as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                // NSDecimalNumber.doubleValue is off by 1–3 ulp for some literals; Double(String) rounds correctly.
                let value = number is NSDecimalNumber ? (Double(number.stringValue) ?? .nan) : number.doubleValue
                // Numbers are always finite: an integer too large for a double is null (SPEC §3).
                self = value.isFinite ? .number(value) : .null
            }
        } else if let array = any as? [Any] {
            self = .list(array.map { RelexValue(any: $0) })
        } else if let dictionary = any as? [String: Any] {
            var map: [String: RelexValue] = [:]
            map.reserveCapacity(dictionary.count)
            for (key, value) in dictionary {
                map[key] = RelexValue(any: value)
            }
            self = .map(map)
        } else {
            self = .null
        }
    }

    /// A `JSONSerialization` object (non-finite numbers become null, as `JSON.stringify` writes them).
    var jsonObject: Any {
        switch self {
        case .null:
            return NSNull()
        case let .bool(value):
            return value
        case let .number(value):
            return value.isFinite ? value as Any : NSNull()
        case let .string(value):
            return value
        case let .list(items):
            return items.map(\.jsonObject)
        case let .map(map):
            return map.mapValues(\.jsonObject)
        }
    }

    /// Canonical JSON text (sorted keys): what hashes and files use.
    func jsonData() -> Data {
        return (try? JSONSerialization.data(withJSONObject: self.jsonObject, options: [.sortedKeys, .fragmentsAllowed])) ?? Data("null".utf8)
    }

    /// The size of the value as JSON, in bytes.
    var jsonSize: Int {
        return self.jsonData().count
    }
}

public struct RelexJSONError: Error, Equatable {
    public let offset: Int
    public let message: String
}

/// A strict JSON reader (RFC 8259) producing `RelexValue`s.
struct RelexJSONReader {
    let bytes: [UInt8]
    var i = 0
    var depth = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func document() throws -> RelexValue {
        self.skipSpace()
        let value = try self.value()
        self.skipSpace()
        if self.i != self.bytes.count {
            throw self.fail("text after the value")
        }
        return value
    }

    private func fail(_ message: String) -> RelexJSONError {
        return RelexJSONError(offset: self.i, message: message)
    }

    private mutating func skipSpace() {
        while self.i < self.bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(self.bytes[self.i]) {
            self.i += 1
        }
    }

    private mutating func literal(_ word: String, _ value: RelexValue) throws -> RelexValue {
        let w = Array(word.utf8)
        guard self.i + w.count <= self.bytes.count, Array(self.bytes[self.i ..< self.i + w.count]) == w else {
            throw self.fail("unexpected character")
        }
        self.i += w.count
        return value
    }

    private mutating func value() throws -> RelexValue {
        guard self.i < self.bytes.count else { throw self.fail("unexpected end") }
        switch self.bytes[self.i] {
        case UInt8(ascii: "{"):
            return try self.object()
        case UInt8(ascii: "["):
            return try self.array()
        case UInt8(ascii: "\""):
            return .string(try self.string())
        case UInt8(ascii: "t"):
            return try self.literal("true", .bool(true))
        case UInt8(ascii: "f"):
            return try self.literal("false", .bool(false))
        case UInt8(ascii: "n"):
            return try self.literal("null", .null)
        default:
            return try self.number()
        }
    }

    private mutating func nest() throws {
        self.depth += 1
        if self.depth > 512 {
            throw self.fail("nested too deeply")
        }
    }

    private mutating func object() throws -> RelexValue {
        try self.nest()
        defer { self.depth -= 1 }
        self.i += 1
        var map: [String: RelexValue] = [:]
        self.skipSpace()
        if self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: "}") {
            self.i += 1
            return .map(map)
        }
        while true {
            self.skipSpace()
            guard self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: "\"") else { throw self.fail("expected a key") }
            let key = try self.string()
            self.skipSpace()
            guard self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: ":") else { throw self.fail("expected ':'") }
            self.i += 1
            self.skipSpace()
            map[key] = try self.value()
            self.skipSpace()
            guard self.i < self.bytes.count else { throw self.fail("unexpected end") }
            if self.bytes[self.i] == UInt8(ascii: ",") {
                self.i += 1
                continue
            }
            if self.bytes[self.i] == UInt8(ascii: "}") {
                self.i += 1
                return .map(map)
            }
            throw self.fail("expected ',' or '}'")
        }
    }

    private mutating func array() throws -> RelexValue {
        try self.nest()
        defer { self.depth -= 1 }
        self.i += 1
        var items: [RelexValue] = []
        self.skipSpace()
        if self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: "]") {
            self.i += 1
            return .list(items)
        }
        while true {
            self.skipSpace()
            items.append(try self.value())
            self.skipSpace()
            guard self.i < self.bytes.count else { throw self.fail("unexpected end") }
            if self.bytes[self.i] == UInt8(ascii: ",") {
                self.i += 1
                continue
            }
            if self.bytes[self.i] == UInt8(ascii: "]") {
                self.i += 1
                return .list(items)
            }
            throw self.fail("expected ',' or ']'")
        }
    }

    private mutating func hex4() throws -> UInt32 {
        guard self.i + 4 <= self.bytes.count else { throw self.fail("a short \\u escape") }
        var n: UInt32 = 0
        for _ in 0 ..< 4 {
            let c = self.bytes[self.i]
            let d: UInt32
            switch c {
            case 48 ... 57: d = UInt32(c - 48)
            case 65 ... 70: d = UInt32(c - 55)
            case 97 ... 102: d = UInt32(c - 87)
            default: throw self.fail("a bad \\u escape")
            }
            n = n * 16 + d
            self.i += 1
        }
        return n
    }

    private mutating func string() throws -> String {
        self.i += 1
        var out: [UInt8] = []
        while true {
            guard self.i < self.bytes.count else { throw self.fail("an unterminated string") }
            let c = self.bytes[self.i]
            self.i += 1
            if c == UInt8(ascii: "\"") {
                break
            }
            if c < 0x20 {
                throw self.fail("a control character in a string")
            }
            if c != UInt8(ascii: "\\") {
                out.append(c)
                continue
            }
            guard self.i < self.bytes.count else { throw self.fail("an unterminated escape") }
            let e = self.bytes[self.i]
            self.i += 1
            switch e {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"):
                var scalar = try self.hex4()
                if scalar >= 0xD800 && scalar < 0xDC00, self.i + 1 < self.bytes.count, self.bytes[self.i] == UInt8(ascii: "\\"), self.bytes[self.i + 1] == UInt8(ascii: "u") {
                    let save = self.i
                    self.i += 2
                    let low = try self.hex4()
                    if low >= 0xDC00 && low < 0xE000 {
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    } else {
                        self.i = save
                    }
                }
                // A lone surrogate becomes U+FFFD (Swift strings are valid Unicode).
                out.append(contentsOf: Array(String(Character(Unicode.Scalar(scalar) ?? "\u{FFFD}")).utf8))
            default:
                throw self.fail("a bad escape")
            }
        }
        guard let text = String(bytes: out, encoding: .utf8) else { throw self.fail("not UTF-8") }
        return text
    }

    private mutating func number() throws -> RelexValue {
        let start = self.i
        func digits() -> Int {
            let from = self.i
            while self.i < self.bytes.count, self.bytes[self.i] >= 48, self.bytes[self.i] <= 57 {
                self.i += 1
            }
            return self.i - from
        }
        if self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: "-") {
            self.i += 1
        }
        let whole = digits()
        guard whole > 0 else { throw self.fail("unexpected character") }
        if whole > 1, self.bytes[self.i - whole] == 48 {
            throw self.fail("a leading zero")
        }
        if self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: ".") {
            self.i += 1
            guard digits() > 0 else { throw self.fail("a bad fraction") }
        }
        if self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: "e") || self.bytes[self.i] == UInt8(ascii: "E") {
            self.i += 1
            if self.i < self.bytes.count, self.bytes[self.i] == UInt8(ascii: "+") || self.bytes[self.i] == UInt8(ascii: "-") {
                self.i += 1
            }
            guard digits() > 0 else { throw self.fail("a bad exponent") }
        }
        let text = String(decoding: self.bytes[start ..< self.i], as: UTF8.self)
        guard let value = Double(text), value.isFinite else { return .null }
        return .number(value)
    }
}

extension RelexValue: Codable {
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
        } else if let value = try? container.decode([RelexValue].self) {
            self = .list(value)
        } else {
            self = .map(try container.decode([String: RelexValue].self))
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
            if value.isFinite {
                try container.encode(value)
            } else {
                try container.encodeNil()
            }
        case let .string(value):
            try container.encode(value)
        case let .list(items):
            try container.encode(items)
        case let .map(map):
            try container.encode(map)
        }
    }
}

// MARK: - The pinned semantics (§3.7)

/// Relex's constants and the helpers every part of the engine shares.
public enum Relex {
    /// The version of the IR this device runs; a newer one fails open (§2.4).
    public static let irVersion = 1
    /// The tick a non-affine condition falls back to (§4.2); priorities and wording use six of them.
    public static let tickMs: Double = 5 * minuteMs

    public static let secondMs: Double = 1000
    public static let minuteMs: Double = 60 * secondMs
    public static let hourMs: Double = 60 * minuteMs
    public static let dayMs: Double = 24 * hourMs

    /// Strings are equal by their Unicode scalars (equal UTF-8 is equal scalars).
    @inline(__always)
    static func scalarsEqual(_ a: String, _ b: String) -> Bool {
        return a.utf8.elementsEqual(b.utf8)
    }

    /// Strings order by Unicode scalar value (#7); UTF-8 byte order is scalar order.
    @inline(__always)
    static func scalarsLess(_ a: String, _ b: String) -> Bool {
        return a.utf8.lexicographicallyPrecedes(b.utf8)
    }

    static func contains(_ haystack: String, _ needle: String) -> Bool {
        if needle.isEmpty {
            return true
        }
        let h = Array(haystack.utf8), n = Array(needle.utf8)
        guard n.count <= h.count else { return false }
        var i = 0
        while i + n.count <= h.count {
            if h[i ..< i + n.count].elementsEqual(n) {
                return true
            }
            i += 1
        }
        return false
    }

    /// A canonical array index: "0", "17", never "01" or "1.0".
    static func arrayIndex(_ key: String) -> Int? {
        let bytes = key.utf8
        if bytes.isEmpty || bytes.count > 9 || (bytes.count > 1 && bytes.first == 48) {
            return nil
        }
        var n = 0
        for c in bytes {
            guard c >= 48 && c <= 57 else { return nil }
            n = n * 10 + Int(c - 48)
        }
        return n
    }

    /// Rounding: half up toward +∞, exact at 0.49999999999999994 (#1).
    @inline(__always)
    public static func round(_ x: Double) -> Double {
        let f = x.rounded(.down)
        return x - f >= 0.5 ? f + 1 : f
    }

    /// `min` and `max` where NaN wins (the reference's `Math.min`).
    @inline(__always)
    static func mn(_ a: Double, _ b: Double) -> Double {
        return a.isNaN || b.isNaN ? .nan : (b < a ? b : a)
    }

    @inline(__always)
    static func mx(_ a: Double, _ b: Double) -> Double {
        return a.isNaN || b.isNaN ? .nan : (b > a ? b : a)
    }

    /// A number in a reason: at most one decimal, no exponent, -0 as 0 (#2).
    public static func reasonNumber(_ x: Double) -> String {
        guard x.isFinite else { return "?" }
        let tenths = Relex.round(x * 10)
        if tenths == 0 {
            return "0"
        }
        guard Swift.abs(tenths) < 9.0e18 else {
            return String(format: "%.0f", tenths / 10)
        }
        let n = Int64(tenths)
        let whole = n / 10, frac = Swift.abs(n % 10)
        let sign = n < 0 && whole == 0 ? "-" : ""
        return frac == 0 ? "\(sign)\(whole)" : "\(sign)\(whole).\(frac)"
    }

    /// The text of a value where a name or a key is needed (numbers in their shortest form, as JSON writes them).
    static func text(_ v: RelexValue) -> String {
        switch v {
        case .null:
            return "null"
        case let .bool(b):
            return b ? "true" : "false"
        case let .number(d):
            return numberText(d)
        case let .string(s):
            return s
        case let .list(items):
            return items.map { $0.isNull ? "" : text($0) }.joined(separator: ",")
        case .map:
            return "[object Object]"
        }
    }

    /// A number as JSON and JavaScript write it, for keys and plain text: integers without ".0", no exponent below 1e21.
    static func numberText(_ x: Double) -> String {
        if x.isNaN {
            return "NaN"
        }
        if x == 0 {
            return "0"
        }
        if x.isInfinite {
            return x < 0 ? "-Infinity" : "Infinity"
        }
        if x == x.rounded(.towardZero) && Swift.abs(x) < 9007199254740992 {
            return String(Int64(x))
        }
        var digits: [UInt8] = []
        var point = 0, exp = 0, expSign = 1
        var seenPoint = false, inExp = false
        for c in Swift.abs(x).description.utf8 {
            if inExp {
                if c == 45 {
                    expSign = -1
                } else if c >= 48 && c <= 57 {
                    exp = exp * 10 + Int(c - 48)
                }
            } else if c == 101 || c == 69 {
                inExp = true
            } else if c == 46 {
                seenPoint = true
            } else if c >= 48 && c <= 57 {
                digits.append(c)
                if !seenPoint {
                    point += 1
                }
            }
        }
        var n = point + expSign * exp
        var lead = 0
        while lead < digits.count - 1 && digits[lead] == 48 {
            lead += 1
            n -= 1
        }
        digits.removeFirst(lead)
        while digits.count > 1 && digits.last == 48 {
            digits.removeLast()
        }
        let k = digits.count
        let str = { (b: ArraySlice<UInt8>) in String(decoding: b, as: UTF8.self) }
        var out: String
        if k <= n && n <= 21 {
            out = str(digits[...]) + String(repeating: "0", count: n - k)
        } else if 0 < n && n <= 21 {
            out = str(digits[..<n]) + "." + str(digits[n...])
        } else if -6 < n && n <= 0 {
            out = "0." + String(repeating: "0", count: -n) + str(digits[...])
        } else {
            let e = n - 1
            out = str(digits[..<1]) + (k > 1 ? "." + str(digits[1...]) : "") + "e" + (e < 0 ? "-" : "+") + String(Swift.abs(e))
        }
        return x < 0 ? "-" + out : out
    }

    /// The largest integer a double holds exactly (2^53).
    public static let maxSafeInteger: Double = 9007199254740992

    /// A decoded number as an integer: nil when it is not finite; truncated and clamped to ±2^53, so a value a bot or
    /// the server sends (`1e300`) can never trap a conversion.
    public static func int(_ x: Double?) -> Int? {
        guard let x, x.isFinite else { return nil }
        return Int(Swift.max(-maxSafeInteger, Swift.min(maxSafeInteger, x.rounded(.towardZero))))
    }

    /// The same as an `Int64` for JSON (0 when not finite).
    public static func int64(_ x: Double) -> Int64 {
        return Int64(Relex.int(x) ?? 0)
    }

    /// 10^n for a whole n, by multiplication (no `pow`, #8): exact up to 10^22.
    static func powerOfTen(_ n: Int) -> Double {
        var p = 1.0
        for _ in 0 ..< Swift.min(Swift.abs(n), 308) {
            p *= 10
        }
        return n < 0 ? 1 / p : p
    }
}
