import Foundation
import UIKit

/// The Apps drawer's widget pictures (docs/relay-apps-drawer.md, "Rendering"): pictures only, never live pages, so the
/// drawer opens at once and takes no page from the Apps tab. A picture is the one the tab keeps on disk for that
/// widget, size and theme (or the native renderer's); after the sheet settles, a one-at-a-time refresh renders the
/// widgets whose picture is missing or older than the app's head and data (an offscreen page in the widget host's
/// holder) and writes the same files the tab reads.
@MainActor
public final class RelayAppsDrawerPictures {
    public struct Picture {
        public var image: UIImage?
        /// The picture is older than the app's head or data, or there is none: worth a refresh.
        public var stale: Bool
        /// The app's head and data when it was read or rendered (a cached picture is judged against them).
        public var version: String?
        public var dataEtag: String?

        public init(image: UIImage?, stale: Bool, version: String? = nil, dataEtag: String? = nil) {
            self.image = image
            self.stale = stale
            self.version = version
            self.dataEtag = dataEtag
        }
    }

    private let manager: RelayAppsManager
    /// Native widgets' refreshed pictures (they have no files).
    private var native: [RelayWidgetHost.Key: UIImage] = [:]
    private var queue: [(key: RelayWidgetHost.Key, frame: CGSize)] = []
    private var running = false
    private var cancelled = false
    /// Stored pictures read for this drawer (off the main thread, on the host's disk queue), and those being read.
    private var cache: [RelayWidgetHost.Key: Picture] {
        get { RelayAppsDrawerPictures.shared[self.cacheScope] ?? [:] }
        set { RelayAppsDrawerPictures.shared[self.cacheScope] = newValue }
    }
    /// The pictures shown, kept across the drawer's opens (a reopen showed a tile's fallback for a moment before its
    /// picture loaded again): per account and theme, judged stale again against the app on each read.
    private static var shared: [String: [RelayWidgetHost.Key: Picture]] = [:]
    private var cacheScope: String {
        return "\(ObjectIdentifier(self.manager).hashValue)|\(self.manager.widgets.theme.name)"
    }
    private var loading: Set<RelayWidgetHost.Key> = []
    /// Refreshes asked for while a key's file was being read.
    private var wanted: [RelayWidgetHost.Key: CGSize] = [:]
    /// Keys rendered (or tried) in this drawer.
    private var attempted: Set<RelayWidgetHost.Key> = []
    /// A refreshed picture is ready (the drawer shows it).
    public var onPicture: ((RelayWidgetHost.Key, UIImage) -> Void)?
    /// DEBUG: refreshes done, and what each render said.
    public private(set) var refreshed: [String] = []
    public private(set) var log: [String] = []
    /// Renders not kept, per key, for the process: after `maxRejections` a key keeps its fallback for the session (a
    /// widget that always captures badly is not rendered on every settle).
    private static var rejections: [String: Int] = [:]
    static let maxRejections = 3
    /// DEBUG: every rejection with its measures (top/rest black share, top/rest opaque share), and the count.
    public static private(set) var rejectionLog: [String] = []
    /// The last render was rejected as a bad capture (retried after a backoff).
    private var lastRejected = false
    /// When a key's first render was rejected (its fallback has shown since).
    private var rejectedAt: [RelayWidgetHost.Key: Date] = [:]
    /// DEBUG: retries scheduled, and how long each rejected key showed its fallback before a picture came.
    public static private(set) var retries = 0
    public static private(set) var fallbackMs: [Int] = []
    /// DEBUG: how many captures each render needed (the stability loop agrees after 2 when the page was composited).
    public static private(set) var captureCounts: [Int] = []
    public static var rejectionCount: Int {
        return RelayAppsDrawerPictures.rejections.values.reduce(0, +)
    }

    public init(manager: RelayAppsManager) {
        self.manager = manager
    }

    /// The key the drawer shows a widget at: its S picture when the spec allows S (the drawer's tiles are S), else the
    /// size the tab places it at (shown scaled to fill).
    public func key(for item: RelayAppsGridItem) -> RelayWidgetHost.Key? {
        guard case let .widget(app, widget, placed) = item else {
            return nil
        }
        let spec = self.manager.layout.widget(app, widget)
        let size: RelayWidgetSize = spec?.sizes.contains(.s) == true ? .s : placed
        return RelayWidgetHost.Key(app: app, widget: widget, size: size)
    }

    /// What the drawer shows now for `key`: the live host's picture in memory, else the file on disk.
    public func picture(_ key: RelayWidgetHost.Key) -> Picture {
        let app = self.manager.app(key.app)
        if let spec = self.manager.layout.widget(key.app, key.widget), self.manager.usesNativeWidget(app: key.app, spec: spec) {
            if let image = self.native[key] ?? self.manager.nativeWidgets.snapshot(key) {
                return Picture(image: image, stale: self.native[key] == nil && self.manager.nativeWidgets.snapshot(key) == nil)
            }
            return Picture(image: nil, stale: true)
        }
        if let image = self.manager.widgets.snapshot(key), !RelayAppsDrawerPictures.looksPartial(image, dark: self.manager.widgets.theme.isDark) {
            return Picture(image: image, stale: false)
        }
        if var cached = self.cache[key], cached.image != nil {
            // The app changed since (a new head or new data): shown, and refreshed.
            if let app, cached.version != nil, cached.version != app.headVersion || cached.dataEtag != app.dataEtag {
                cached.stale = true
            }
            return cached
        }
        self.load(key, headVersion: app?.headVersion, dataEtag: app?.dataEtag)
        return Picture(image: nil, stale: true)
    }

    /// Reads and decodes the stored picture on the host's disk queue; `onPicture` gets it when there is one.
    private func load(_ key: RelayWidgetHost.Key, headVersion: String?, dataEtag: String?) {
        guard !self.loading.contains(key) else {
            return
        }
        self.loading.insert(key)
        let host = self.manager.widgets
        let base = host.snapshotBase(key, theme: host.theme.name)
        let revision = RelayWidgetHost.snapshotRevision
        let scale = UIScreen.main.scale
        let dark = host.theme.isDark
        RelayWidgetHost.diskQueue.async {
            var picture = RelayWidgetHost.readStoredPicture(base: base, revision: revision, scale: scale, headVersion: headVersion, dataEtag: dataEtag)
            if let image = picture.image, RelayAppsDrawerPictures.looksPartial(image, dark: dark) {
                // Taken before the page had drawn (a black band over half-drawn rows): not shown, rendered again.
                picture = Picture(image: nil, stale: true)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.loading.remove(key)
                    var picture = picture
                    picture.version = headVersion
                    picture.dataEtag = dataEtag
                    self.cache[key] = picture
                    if let image = picture.image {
                        self.onPicture?(key, image)
                    }
                    if let frame = self.wanted.removeValue(forKey: key), picture.stale, !self.cancelled, !self.attempted.contains(key) {
                        self.queue.append((key, frame))
                        self.attempted.insert(key)
                        self.runNext()
                    }
                }
            }
        }
    }

    /// Renders the stale pictures of `items` (at `frame`, the drawer's tile size), one at a time, after the sheet
    /// settles; each finished picture goes to `onPicture`.
    public func refresh(_ keys: [RelayWidgetHost.Key], frame: CGSize) {
        guard !self.cancelled else {
            // The drawer closed: a settle that finishes later starts nothing.
            return
        }
        // Each key once per drawer: a widget that fails to render is not rendered again on every settle; after three
        // rejected renders not again in this session.
        let fresh = keys.filter { !self.attempted.contains($0) && (RelayAppsDrawerPictures.rejections[self.rejectionKey($0)] ?? 0) < RelayAppsDrawerPictures.maxRejections }
        var queued = 0
        for key in fresh {
            let picture = self.picture(key)
            if self.loading.contains(key) {
                // Its file is being read: it is queued then if it turns out stale.
                self.wanted[key] = frame
            } else if picture.stale && !self.queue.contains(where: { $0.key == key }) {
                self.queue.append((key, frame))
                self.attempted.insert(key)
                queued += 1
            }
        }
        self.log.append("refresh \(keys.count) keys, queued \(queued)")
        self.runNext()
    }

    /// The drawer closed: nothing more is rendered (a render under way finishes and is kept), for good.
    public func cancel() {
        self.cancelled = true
        self.queue.removeAll()
        self.wanted.removeAll()
    }

    private func runNext() {
        guard !self.running, !self.cancelled, !self.queue.isEmpty else {
            return
        }
        let job = self.queue.removeFirst()
        guard let spec = self.manager.layout.widget(job.key.app, job.key.widget) else {
            self.runNext()
            return
        }
        self.running = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lastRejected = false
            let image = await self.render(job.key, spec: spec, frame: job.frame)
            self.running = false
            if let image {
                self.refreshed.append(job.key.description)
                if let since = self.rejectedAt.removeValue(forKey: job.key) {
                    // The tile showed its fallback since the first rejected render.
                    RelayAppsDrawerPictures.fallbackMs.append(Int(Date().timeIntervalSince(since) * 1000.0))
                }
                self.onPicture?(job.key, image)
            } else if self.lastRejected, !self.cancelled, (RelayAppsDrawerPictures.rejections[self.rejectionKey(job.key)] ?? 0) < RelayAppsDrawerPictures.maxRejections {
                // A rejected capture (a cold page's opaque plate): again soon, in a fresh offscreen web view, so the
                // tile shows its fallback for seconds, not for the session.
                if self.rejectedAt[job.key] == nil {
                    self.rejectedAt[job.key] = Date()
                }
                let count = RelayAppsDrawerPictures.rejections[self.rejectionKey(job.key)] ?? 1
                let delay = count <= 1 ? 0.6 : 2.0
                RelayAppsDrawerPictures.retries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.cancelled, !self.queue.contains(where: { $0.key == job.key }) else { return }
                    self.queue.append(job)
                    self.runNext()
                }
            }
            self.runNext()
        }
    }

    private func render(_ key: RelayWidgetHost.Key, spec: RelayWidgetSpec, frame: CGSize) async -> UIImage? {
        let manager = self.manager
        if manager.usesNativeWidget(app: key.app, spec: spec) {
            let shot = await manager.nativeWidgets.offscreenSnapshot(app: key.app, spec: spec, size: key.size, frameSize: frame, theme: manager.nativeWidgets.theme, version: manager.app(key.app)?.headVersion, timeout: 6.0)
            if let image = shot.image {
                self.native[key] = image
            }
            return shot.image
        }
        let host = manager.widgets
        let themeName = host.theme.name
        let shot = await host.offscreenSnapshot(app: key.app, spec: spec, size: key.size, frameSize: frame, theme: host.theme, timeout: 6.0, stable: true)
        guard host.theme.name == themeName else {
            // The theme changed while it rendered: the picture is of the other theme (and would land in its files).
            self.log.append("\(key): theme changed, dropped")
            return nil
        }
        self.log.append("\(key): rendered \(shot.report["rendered"] ?? "?") ready \(shot.report["ready"] ?? "?") blank \(shot.report["blank"] ?? false) captures \(shot.report["captures"] ?? "?") stable \(shot.report["stable"] ?? "?") \(shot.report["reason"] ?? "")")
        if let captures = shot.report["captures"] as? Int {
            RelayAppsDrawerPictures.captureCounts.append(captures)
        }
        if self.log.count > 20 {
            self.log.removeFirst(self.log.count - 20)
        }
        // Kept only when the widget said it was ready (its own signal) or settled, and the picture is whole: a picture
        // taken mid-paint (the top third black, half-drawn rows) is never kept, here or on disk.
        let settled = (shot.report["settled"] as? Bool) == true || (shot.report["ready"] as? String) == "signal"
        guard let image = shot.image, (shot.report["rendered"] as? Bool) == true, shot.report["blank"] == nil, settled, !RelayAppsDrawerPictures.looksPartial(image, dark: host.theme.isDark) else {
            let measures = shot.image.map { RelayAppsDrawerPictures.measures($0) } ?? []
            let line = "\(key) \(themeName): not kept (settled \(settled), stable \(shot.report["stable"] ?? "?"), captures \(shot.report["captures"] ?? "?"), measures \(measures.map { String(format: "%.2f", $0) }))"
            self.log.append(line)
            RelayAppsDrawerPictures.rejections[self.rejectionKey(key), default: 0] += 1
            self.lastRejected = true
            RelayAppsDrawerPictures.rejectionLog.append(line)
            if RelayAppsDrawerPictures.rejectionLog.count > 30 {
                RelayAppsDrawerPictures.rejectionLog.removeFirst(RelayAppsDrawerPictures.rejectionLog.count - 30)
            }
            return nil
        }
        host.storePicture(key, image: image, frame: frame, version: shot.report["version"] as? String ?? "", dataEtag: manager.app(key.app)?.dataEtag ?? "")
        self.cache[key] = Picture(image: image, stale: false, version: manager.app(key.app)?.headVersion, dataEtag: manager.app(key.app)?.dataEtag)
        return image
    }
}

extension RelayAppsDrawerPictures {
    /// A picture taken before the page had drawn: its top third mostly opaque black while the rest is not (in the light
    /// theme), or nearly all black on top over a drawn rest (dark). A 24 × 24 sample; pure.
    private func rejectionKey(_ key: RelayWidgetHost.Key) -> String {
        return "\(key.description)|\(self.manager.widgets.theme.name)"
    }

    /// Top and rest black shares, top and rest opaque shares (`looksPartial`'s measures), for the log.
    nonisolated static func measures(_ image: UIImage) -> [Double] {
        guard let pixels = RelaySnapshotSheet.sample(image) else {
            return []
        }
        let side = 24
        func share(_ rows: Range<Int>, _ test: (Int) -> Bool) -> Double {
            var hit = 0
            var total = 0
            for row in rows {
                for column in 0 ..< side {
                    total += 1
                    if test((row * side + column) * 4) {
                        hit += 1
                    }
                }
            }
            return total == 0 ? 0.0 : Double(hit) / Double(total)
        }
        let black: (Int) -> Bool = { i in pixels[i + 3] > 200 && pixels[i] < 24 && pixels[i + 1] < 24 && pixels[i + 2] < 24 }
        let opaque: (Int) -> Bool = { i in pixels[i + 3] > 200 }
        return [share(0 ..< side / 3, black), share(side / 3 ..< side, black), share(0 ..< side / 3, opaque), share(side / 3 ..< side, opaque)]
    }

    nonisolated static func looksPartial(_ image: UIImage, dark: Bool) -> Bool {
        guard let cgImage = image.cgImage else {
            return false
        }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else {
            return false
        }
        // Row 0 of the bitmap is the image's top.
        func blackShare(rows: Range<Int>) -> Double {
            var black = 0
            var total = 0
            for row in rows {
                for column in 0 ..< side {
                    let i = (row * side + column) * 4
                    total += 1
                    if pixels[i + 3] > 200, pixels[i] < 24, pixels[i + 1] < 24, pixels[i + 2] < 24 {
                        black += 1
                    }
                }
            }
            return total == 0 ? 0.0 : Double(black) / Double(total)
        }
        func opaqueShare(rows: Range<Int>) -> Double {
            var opaque = 0
            var total = 0
            for row in rows {
                for column in 0 ..< side {
                    total += 1
                    if pixels[(row * side + column) * 4 + 3] > 200 {
                        opaque += 1
                    }
                }
            }
            return total == 0 ? 0.0 : Double(opaque) / Double(total)
        }
        let top = blackShare(rows: 0 ..< side / 3)
        let rest = blackShare(rows: side / 3 ..< side)
        if dark ? (top > 0.6 && rest < 0.25) : (top > 0.3 && top > rest + 0.25) {
            return true
        }
        // A glass widget's picture (transparent) whose top third came out as an opaque plate over a transparent rest:
        // WebKit's offscreen capture of a page not yet composited (a smeared, low-resolution band over the title).
        return opaqueShare(rows: 0 ..< side / 3) > 0.6 && opaqueShare(rows: side / 3 ..< side) < 0.1
    }
}

extension RelayWidgetHost {
    /// The picture the Apps tab keeps on disk for `key` in the current theme, no grid needed; stale when it is older
    /// than `headVersion` / `dataEtag` (or missing).
    /// The picture the Apps tab keeps on disk for `key` in the current theme, read now (on the caller's thread); stale
    /// when it is older than `headVersion` / `dataEtag` (or missing). The drawer reads them off the main thread.
    func storedPicture(_ key: Key, headVersion: String?, dataEtag: String?) -> RelayAppsDrawerPictures.Picture {
        return RelayWidgetHost.readStoredPicture(base: self.snapshotBase(key, theme: self.theme.name), revision: RelayWidgetHost.snapshotRevision, scale: UIScreen.main.scale, headVersion: headVersion, dataEtag: dataEtag)
    }

    /// Off the main thread (the host's disk queue): reads, decodes and judges one stored picture.
    nonisolated static func readStoredPicture(base: URL, revision: Int, scale: CGFloat, headVersion: String?, dataEtag: String?) -> RelayAppsDrawerPictures.Picture {
        let meta = (try? Data(contentsOf: base.appendingPathExtension("json"))).flatMap { try? JSONDecoder().decode(SnapshotMeta.self, from: $0) }
        guard let meta, meta.rev == revision, let data = try? Data(contentsOf: base.appendingPathExtension("png")), let decoded = UIImage(data: data, scale: scale) else {
            return RelayAppsDrawerPictures.Picture(image: nil, stale: true)
        }
        let image = decoded.preparingForDisplay() ?? decoded
        let stale = meta.version != (headVersion ?? meta.version) || meta.dataEtag != (dataEtag ?? meta.dataEtag)
        return RelayAppsDrawerPictures.Picture(image: image, stale: stale)
    }

    /// Writes a picture where the tab reads it (the same files, the same meta), off the main thread.
    func storePicture(_ key: Key, image: UIImage, frame: CGSize, version: String, dataEtag: String) {
        let meta = SnapshotMeta(version: version, dataEtag: dataEtag, width: Double(frame.width), height: Double(frame.height), takenAt: Int64(Date().timeIntervalSince1970 * 1000.0), rev: RelayWidgetHost.snapshotRevision)
        let base = self.snapshotBase(key, theme: self.theme.name)
        let json = try? JSONEncoder().encode(meta)
        RelayWidgetHost.diskQueue.async {
            try? FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let png = image.pngData() {
                try? png.write(to: base.appendingPathExtension("png"), options: .atomic)
            }
            if let json {
                try? json.write(to: base.appendingPathExtension("json"), options: .atomic)
            }
        }
    }
}
