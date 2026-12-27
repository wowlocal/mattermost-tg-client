import Foundation

/// The pictures of picture sources (Apps widgets, `snapshot` cards; D2): PNGs the app renders into
/// `<group>/relay-home/shots/`, one per source, family and appearance, and the index of when each was taken. The
/// family names are WidgetKit's (`systemSmall`, …) written as strings, so this file needs no WidgetKit.
public struct RelayHomeShotIndex: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        public var key: String
        public var family: String
        public var dark: Bool
        public var file: String
        /// ms since 1970.
        public var takenAt: Int64
        /// The point size it was rendered at.
        public var width: Double
        public var height: Double

        public init(key: String, family: String, dark: Bool, file: String, takenAt: Int64, width: Double, height: Double) {
            self.key = key
            self.family = family
            self.dark = dark
            self.file = file
            self.takenAt = takenAt
            self.width = width
            self.height = height
        }

        enum CodingKeys: String, CodingKey {
            case key
            case family
            case dark
            case file
            case takenAt = "taken_at"
            case width
            case height
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    public func entry(key: String, family: String, dark: Bool) -> Entry? {
        return self.entries.first(where: { $0.key == key && $0.family == family && $0.dark == dark })
    }

    public mutating func put(_ entry: Entry) {
        self.entries.removeAll(where: { $0.key == entry.key && $0.family == entry.family && $0.dark == entry.dark })
        self.entries.append(entry)
    }

    /// Drops the entries of keys not in `keep`; returns the files no entry uses any more.
    public mutating func prune(keep: Set<String>) -> [String] {
        let gone = self.entries.filter { !keep.contains($0.key) }.map(\.file)
        self.entries.removeAll(where: { !keep.contains($0.key) })
        let used = Set(self.entries.map(\.file))
        return gone.filter { !used.contains($0) }
    }
}

/// The two appearances of one source in one family, as the widget reads them.
public struct RelayHomePicture: Equatable {
    public var light: URL?
    public var dark: URL?
    /// The older of the two shots' times (the stamp tells the truth about the staler one).
    public var takenAt: Int64?

    public init(light: URL?, dark: URL?, takenAt: Int64?) {
        self.light = light
        self.dark = dark
        self.takenAt = takenAt
    }
}

public extension RelayHomeStore {
    static let shotIndexFile = "shots/index.json"

    /// A stable file name for a shot: the key hashed (keys hold `|` and `/`), the family and the appearance.
    static func shotFileName(key: String, family: String, dark: Bool) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash) + "-" + family + (dark ? "-dark" : "-light") + ".png"
    }

    func readShotIndex() -> RelayHomeShotIndex {
        guard let data = self.read(Self.shotIndexFile), let index = try? JSONDecoder().decode(RelayHomeShotIndex.self, from: data) else {
            return RelayHomeShotIndex()
        }
        return index
    }

    @discardableResult
    func writeShotIndex(_ index: RelayHomeShotIndex) -> Bool {
        guard let data = try? JSONEncoder().encode(index) else {
            return false
        }
        try? FileManager.default.createDirectory(at: self.shotsDirectory, withIntermediateDirectories: true)
        return self.write(data, to: Self.shotIndexFile)
    }

    /// The picture of `key` for `family`, falling back to the nearest family that has one (a medium shot for a large
    /// widget the app has not rendered yet beats a blank).
    func picture(key: String, family: String, index: RelayHomeShotIndex? = nil) -> RelayHomePicture {
        let index = index ?? self.readShotIndex()
        let order: [String]
        switch family {
        case "systemSmall":
            order = ["systemSmall", "systemMedium", "systemLarge"]
        case "systemMedium":
            order = ["systemMedium", "systemLarge", "systemSmall"]
        default:
            order = [family, "systemLarge", "systemMedium", "systemSmall"]
        }
        for candidate in order {
            let light = index.entry(key: key, family: candidate, dark: false)
            let dark = index.entry(key: key, family: candidate, dark: true)
            if light != nil || dark != nil {
                let times = [light?.takenAt, dark?.takenAt].compactMap { $0 }
                return RelayHomePicture(light: light.map { self.shotsDirectory.appendingPathComponent($0.file) }, dark: dark.map { self.shotsDirectory.appendingPathComponent($0.file) }, takenAt: times.min())
            }
        }
        return RelayHomePicture(light: nil, dark: nil, takenAt: nil)
    }
}

/// The widget sizes the extension saw on this device (D2): family → points, so the app renders pictures at the exact
/// size. Until the extension has recorded one, `fallback` (by screen width) is used.
public struct RelayHomeSizes: Codable, Equatable {
    public var sizes: [String: [Double]]

    public init(sizes: [String: [Double]] = [:]) {
        self.sizes = sizes
    }

    public func size(family: String) -> (width: Double, height: Double)? {
        guard let pair = self.sizes[family], pair.count == 2, pair[0] > 0, pair[1] > 0 else {
            return nil
        }
        return (pair[0], pair[1])
    }

    /// Apple's published widget sizes by screen width in points (the nearest smaller screen when not listed).
    public static func fallback(family: String, screenWidth: Double) -> (width: Double, height: Double) {
        let table: [(screen: Double, small: Double, mediumWidth: Double, largeHeight: Double)] = [
            (320, 141, 292, 311),
            (375, 148, 321, 324),
            (390, 158, 338, 354),
            (393, 158, 338, 354),
            (402, 162, 345, 365),
            (414, 169, 360, 379),
            (428, 170, 364, 382),
            (430, 170, 364, 382),
            (440, 174, 370, 393),
        ]
        let row = table.last(where: { $0.screen <= screenWidth }) ?? table[0]
        switch family {
        case "systemSmall":
            return (row.small, row.small)
        case "systemMedium":
            return (row.mediumWidth, row.small)
        default:
            return (row.mediumWidth, row.largeHeight)
        }
    }
}

public extension RelayHomeStore {
    func readSizes() -> RelayHomeSizes {
        guard let data = self.read(Self.sizesFile), let sizes = try? JSONDecoder().decode(RelayHomeSizes.self, from: data) else {
            return RelayHomeSizes()
        }
        return sizes
    }

    /// The extension records a family's size when it differs from the file's.
    func recordSize(family: String, width: Double, height: Double) {
        var sizes = self.readSizes()
        if let old = sizes.size(family: family), abs(old.width - width) < 0.5, abs(old.height - height) < 0.5 {
            return
        }
        sizes.sizes[family] = [width, height]
        if let data = try? JSONEncoder().encode(sizes) {
            self.write(data, to: Self.sizesFile)
        }
    }
}
