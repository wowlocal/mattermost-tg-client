import Foundation
import UIKit

/// The Apps drawer's widget pictures (docs/relay-apps-drawer.md, "Rendering"): pictures, not the tab's live pages, so
/// the drawer opens at once and takes no page from the Apps tab (interactive widgets get pages of the drawer's own once
/// the sheet settles: RelayAppsDrawerLiveWidgets). A picture is the one the tab keeps on disk for that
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
        /// When it was rendered: a picture older than `RelayWidgetHost.pictureMaxAge` is stale too (a clock's hands,
        /// a countdown, «2 мин назад» move with time alone, with no new head or data; the owner's single-hand watch
        /// showed 19:05 in the drawer at 21:00, 2026-12-21).
        public var takenAt: Date?

        public init(image: UIImage?, stale: Bool, version: String? = nil, dataEtag: String? = nil, takenAt: Date? = nil) {
            self.image = image
            self.stale = stale
            self.version = version
            self.dataEtag = dataEtag
            self.takenAt = takenAt
        }

        /// Older than `RelayWidgetHost.pictureMaxAge` at `now` (a picture of unknown age is judged by head and data only).
        public func tooOld(now: Date = Date()) -> Bool {
            guard let takenAt = self.takenAt else {
                return false
            }
            return now.timeIntervalSince(takenAt) > RelayWidgetHost.pictureMaxAge
        }
    }

    private let manager: RelayAppsManager
    /// Native widgets' refreshed pictures (they have no files).
    private var native: [RelayWidgetHost.Key: UIImage] {
        get { self.nativeByTheme[self.cacheScope] ?? [:] }
        set { self.nativeByTheme[self.cacheScope] = newValue }
    }
    private var nativeByTheme: [String: [RelayWidgetHost.Key: UIImage]] = [:]
    private var queue: [(key: RelayWidgetHost.Key, frame: CGSize)] = []
    private var running = false
    private var cancelled = false
    /// An app is opening or open over the drawer: no new render starts (each is a fresh page and web process, and the
    /// app's first load competed with them); the one under way finishes. The queue runs again when unpaused.
    public var paused = false {
        didSet {
            if !self.paused, oldValue {
                self.runNext()
            }
        }
    }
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
    /// The drawer's tile size (pictures are rendered and stored at it): a stored picture of another size is not shown.
    /// The tile size of a key (its own size class on the tab's portrait grid); a stored picture of another size is not
    /// shown (it would be stretched or cut).
    public var tileSize: ((RelayWidgetHost.Key) -> CGSize)?
    /// A refreshed picture is ready (the drawer shows it).
    public var onPicture: ((RelayWidgetHost.Key, UIImage) -> Void)?
    /// The drawer has a live page for the key (`RelayAppsDrawerLiveWidgets`): its picture is only shown until the page
    /// is ready, and the page runs the widget's `relay.browse` itself.
    public var isLive: ((RelayWidgetHost.Key) -> Bool)?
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

    /// The key the drawer shows a widget at: the size the tab places it at (the drawer's tiles have the tab's sizes;
    /// an S square showed a wide widget's picture scaled to fill, cropped on both sides, TestFlight 32296).
    public func key(for item: RelayAppsGridItem) -> RelayWidgetHost.Key? {
        guard case let .widget(app, widget, placed) = item else {
            return nil
        }
        return RelayWidgetHost.Key(app: app, widget: widget, size: placed)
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
        // The tab's picture in memory counts as fresh only when it is of the app's current head and data: the tab keeps
        // an older one on a tile while its page reloads (and for widgets the push's load report rendered), and the
        // drawer showed it after a push until a relaunch, never rendering the new version (2026-12-07, DHL, Roveband).
        if let image = self.manager.widgets.currentSnapshot(key), !RelaySnapshotSheet.looksNearlyBlank(image) {
            return Picture(image: image, stale: false, version: app?.headVersion, dataEtag: app?.dataEtag)
        }
        var cachedPicture: Picture?
        if var cached = self.cache[key], cached.image != nil {
            // The app changed since (a new head or new data): shown, and refreshed.
            if let app, cached.version != nil, cached.version != app.headVersion || cached.dataEtag != app.dataEtag {
                cached.stale = true
            }
            if cached.tooOld() {
                cached.stale = true
            }
            if !cached.stale {
                return cached
            }
            cachedPicture = cached
        }
        if let image = self.manager.widgets.snapshot(key), !RelaySnapshotSheet.looksNearlyBlank(image) {
            // The tab's older picture: shown until the new one is rendered.
            return Picture(image: image, stale: true)
        }
        if let cachedPicture {
            return cachedPicture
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
        let tileSize = self.tileSize?(key)
        // The theme the file is of: the read lands in that theme's cache, and is shown only while it is still the theme
        // (a read that finished after a switch showed the other theme's picture).
        let scope = self.cacheScope
        RelayWidgetHost.diskQueue.async {
            var picture = RelayWidgetHost.readStoredPicture(base: base, revision: revision, scale: scale, headVersion: headVersion, dataEtag: dataEtag, size: tileSize)
            if let image = picture.image, RelaySnapshotSheet.looksNearlyBlank(image) {
                picture = Picture(image: nil, stale: true)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.loading.remove(key)
                    var picture = picture
                    picture.version = headVersion
                    picture.dataEtag = dataEtag
                    RelayAppsDrawerPictures.shared[scope, default: [:]][key] = picture
                    guard scope == self.cacheScope else {
                        return
                    }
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
        self.refresh(keys, frameFor: { _ in frame })
    }

    /// Each key renders at its own frame (`frameFor`: the tile's size for its size class).
    public func refresh(_ keys: [RelayWidgetHost.Key], frameFor: (RelayWidgetHost.Key) -> CGSize) {
        guard !self.cancelled else {
            // The drawer closed: a settle that finishes later starts nothing.
            return
        }
        // Each key once per drawer: a widget that fails to render is not rendered again on every settle; after three
        // rejected renders not again in this session.
        let fresh = keys.filter { !self.attempted.contains($0) && (RelayAppsDrawerPictures.rejections[self.rejectionKey($0)] ?? 0) < RelayAppsDrawerPictures.maxRejections }
        var queued = 0
        for key in fresh {
            let frame = frameFor(key)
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

    /// The app got a new head or new data while the drawer is up: its widgets may render again (each key renders once
    /// per drawer otherwise), and the rejections of its old version no longer hold.
    public func appChanged(_ app: String) {
        self.attempted = self.attempted.filter { $0.app != app }
        for key in Array(self.rejectedAt.keys) where key.app == app {
            self.rejectedAt[key] = nil
        }
        let prefix = "\(app)/"
        for rejection in Array(RelayAppsDrawerPictures.rejections.keys) where rejection.hasPrefix(prefix) {
            RelayAppsDrawerPictures.rejections[rejection] = nil
        }
    }

    /// The app's card closed over the drawer: it may have changed what its widgets read (its storage), which has no head
    /// or data etag to judge a picture by, so its pictures are stale (APPS-002).
    public func appClosed(_ app: String) {
        for key in Array(self.cache.keys) where key.app == app {
            self.cache[key]?.stale = true
        }
        self.appChanged(app)
    }

    /// The drawer closed: nothing more is rendered (a render under way finishes and is kept), for good.
    public func cancel() {
        self.cancelled = true
        self.queue.removeAll()
        self.wanted.removeAll()
    }

    private func runNext() {
        guard !self.running, !self.cancelled, !self.paused, !self.queue.isEmpty else {
            return
        }
        if RelayHighFrameRate.isAnimating {
            // Not during the drawer's own moves or a card or morph over it: after (300 ms after the last ends).
            DispatchQueue.main.asyncAfter(deadline: .now() + RelayHighFrameRate.quietIn + 0.02) { [weak self] in
                self?.runNext()
            }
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
            let scope = self.cacheScope
            let shot = await manager.nativeWidgets.offscreenSnapshot(app: key.app, spec: spec, size: key.size, frameSize: frame, theme: manager.nativeWidgets.theme, version: manager.app(key.app)?.headVersion, timeout: 6.0)
            guard scope == self.cacheScope else {
                return nil
            }
            if let image = shot.image {
                self.native[key] = image
            }
            return shot.image
        }
        let host = manager.widgets
        let themeName = host.theme.name
        let scope = self.cacheScope
        // A tile past the drawer's live cap stays a picture: its render runs the widget's `relay.browse` (never shown,
        // as the tab's past-the-cap picture, `RelayWidgetHost.runOffscreen`), so the picture holds the widget's data,
        // not its "no data" state. Its storage writes stay in the snapshot's overlay (`RelayAppPage.sandboxesStorage`).
        let browse = RelayAppsDrawerPictures.browseWait(live: self.isLive?(key) ?? false)
        let shot = await host.offscreenSnapshot(app: key.app, spec: spec, size: key.size, frameSize: frame, theme: host.theme, timeout: 6.0, stable: true, browse: browse)
        guard host.theme.name == themeName else {
            // The theme changed while it rendered: the picture is of the other theme (and would land in its files).
            self.log.append("\(key): theme changed, dropped")
            return nil
        }
        let measured = shot.image.map { RelayAppsDrawerPictures.measures($0).map { String(format: "%.2f", $0) } } ?? []
        self.log.append("\(key) \(themeName): rendered \(shot.report["rendered"] ?? "?") ready \(shot.report["ready"] ?? "?") blank \(shot.report["blank"] ?? false) capture \(shot.report["capture"] ?? "?") pixels \(shot.report["pixels"] ?? "?") measures \(measured) \(shot.report["reason"] ?? "")")
        if let captures = shot.report["captures"] as? Int {
            RelayAppsDrawerPictures.captureCounts.append(captures)
        }
        if self.log.count > 20 {
            self.log.removeFirst(self.log.count - 20)
        }
        // Kept when the widget said it was ready (its own signal) or settled, and the picture is not blank. The picture
        // is painted by the web process from the page (`captureDetached`), not read from tiles that may not be drawn
        // yet, so no guess about what a half-drawn picture looks like is needed (that guess rejected Today's valid
        // render, its title in bold black over the top third, and missed a plate on Streak).
        let settled = (shot.report["settled"] as? Bool) == true || (shot.report["ready"] as? String) == "signal"
        guard let image = shot.image, (shot.report["rendered"] as? Bool) == true, shot.report["blank"] == nil, !RelaySnapshotSheet.looksNearlyBlank(image), settled else {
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
        RelayAppsDrawerPictures.shared[scope, default: [:]][key] = Picture(image: image, stale: false, version: manager.app(key.app)?.headVersion, dataEtag: manager.app(key.app)?.dataEtag, takenAt: Date())
        return image
    }
}

extension RelayAppsDrawerPictures {
    /// How long a picture's render waits for the widget's `relay.browse` / `relay.fetch`: a tile with a live page
    /// (which runs them itself) none, a tile past the live cap as long as the tab's past-the-cap pictures.
    static func browseWait(live: Bool) -> TimeInterval? {
        return live ? nil : RelayWidgetHost.offscreenBrowseWait
    }

    private func rejectionKey(_ key: RelayWidgetHost.Key) -> String {
        return "\(key.description)|\(self.manager.widgets.theme.name)"
    }

    /// Top and rest black shares, top and rest opaque shares of a 24 × 24 sample, for the log only (no picture is
    /// judged by them).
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
    /// `size`: the tile it is shown in; a picture taken at another size (more than a point off: the 171×210 tiles of
    /// before the square proportions, another width) is not shown, it would be stretched or cut. Rendered again.
    nonisolated static func readStoredPicture(base: URL, revision: Int, scale: CGFloat, headVersion: String?, dataEtag: String?, size: CGSize? = nil) -> RelayAppsDrawerPictures.Picture {
        let meta = (try? Data(contentsOf: base.appendingPathExtension("json"))).flatMap { try? JSONDecoder().decode(SnapshotMeta.self, from: $0) }
        if let meta, let size, abs(meta.width - Double(size.width)) > 1.0 || abs(meta.height - Double(size.height)) > 1.0 {
            return RelayAppsDrawerPictures.Picture(image: nil, stale: true)
        }
        guard let meta, meta.rev == revision, let data = try? Data(contentsOf: base.appendingPathExtension("png")), let decoded = UIImage(data: data, scale: scale) else {
            return RelayAppsDrawerPictures.Picture(image: nil, stale: true)
        }
        let image = decoded.preparingForDisplay() ?? decoded
        let stale = RelayWidgetHost.isStale(version: meta.version, dataEtag: meta.dataEtag, headVersion: headVersion, appDataEtag: dataEtag, takenAtMs: meta.takenAt)
        return RelayAppsDrawerPictures.Picture(image: image, stale: stale, takenAt: RelayWidgetHost.date(ms: meta.takenAt))
    }

    /// A picture taken of `version` with `dataEtag` is older than the app's head or data (an unknown head or etag judges
    /// nothing), or, taken at `takenAtMs`, older than `pictureMaxAge`: a widget may change with time alone (a clock).
    nonisolated static func isStale(version: String, dataEtag: String, headVersion: String?, appDataEtag: String?, takenAtMs: Int64? = nil, now: Date = Date()) -> Bool {
        if version != (headVersion ?? version) || dataEtag != (appDataEtag ?? dataEtag) {
            return true
        }
        if let taken = RelayWidgetHost.date(ms: takenAtMs), now.timeIntervalSince(taken) > RelayWidgetHost.pictureMaxAge {
            return true
        }
        return false
    }

    /// How old a widget's picture may be before a surface that shows only pictures (the Apps drawer, the launcher's
    /// peek) renders it again. Its visible web widgets get live pages anyway; this bounds the ones past the live cap.
    nonisolated static let pictureMaxAge: TimeInterval = 120.0

    nonisolated static func date(ms: Int64?) -> Date? {
        guard let ms, ms > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: Double(ms) / 1000.0)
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
