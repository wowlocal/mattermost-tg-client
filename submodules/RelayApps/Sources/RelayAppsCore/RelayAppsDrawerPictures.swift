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
    }

    private let manager: RelayAppsManager
    /// Native widgets' refreshed pictures (they have no files).
    private var native: [RelayWidgetHost.Key: UIImage] = [:]
    private var queue: [(key: RelayWidgetHost.Key, frame: CGSize)] = []
    private var running = false
    private var cancelled = false
    /// A refreshed picture is ready (the drawer shows it).
    public var onPicture: ((RelayWidgetHost.Key, UIImage) -> Void)?
    /// DEBUG: refreshes done, and what each render said.
    public private(set) var refreshed: [String] = []
    public private(set) var log: [String] = []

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
        if let image = self.manager.widgets.snapshot(key) {
            return Picture(image: image, stale: false)
        }
        return self.manager.widgets.storedPicture(key, headVersion: app?.headVersion, dataEtag: app?.dataEtag)
    }

    /// Renders the stale pictures of `items` (at `frame`, the drawer's tile size), one at a time, after the sheet
    /// settles; each finished picture goes to `onPicture`.
    public func refresh(_ keys: [RelayWidgetHost.Key], frame: CGSize) {
        self.log.append("refresh \(keys.count) keys, stale \(keys.filter { self.picture($0).stale }.count)")
        for key in keys where self.picture(key).stale && !self.queue.contains(where: { $0.key == key }) {
            self.queue.append((key, frame))
        }
        self.cancelled = false
        self.runNext()
    }

    /// The drawer closed: nothing more is rendered (a render under way finishes and is kept).
    public func cancel() {
        self.cancelled = true
        self.queue.removeAll()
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
            let image = await self.render(job.key, spec: spec, frame: job.frame)
            self.running = false
            if let image {
                self.refreshed.append(job.key.description)
                self.onPicture?(job.key, image)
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
        let shot = await host.offscreenSnapshot(app: key.app, spec: spec, size: key.size, frameSize: frame, theme: host.theme, timeout: 6.0)
        self.log.append("\(key): rendered \(shot.report["rendered"] ?? "?") ready \(shot.report["ready"] ?? "?") blank \(shot.report["blank"] ?? false) \(shot.report["reason"] ?? "")")
        if self.log.count > 20 {
            self.log.removeFirst(self.log.count - 20)
        }
        guard let image = shot.image, (shot.report["rendered"] as? Bool) == true, shot.report["blank"] == nil else {
            return nil
        }
        host.storePicture(key, image: image, frame: frame, version: shot.report["version"] as? String ?? "", dataEtag: manager.app(key.app)?.dataEtag ?? "")
        return image
    }
}

extension RelayWidgetHost {
    /// The picture the Apps tab keeps on disk for `key` in the current theme, no grid needed; stale when it is older
    /// than `headVersion` / `dataEtag` (or missing).
    func storedPicture(_ key: Key, headVersion: String?, dataEtag: String?) -> RelayAppsDrawerPictures.Picture {
        let base = self.snapshotBase(key, theme: self.theme.name)
        let meta = (try? Data(contentsOf: base.appendingPathExtension("json"))).flatMap { try? JSONDecoder().decode(SnapshotMeta.self, from: $0) }
        guard let meta, meta.rev == RelayWidgetHost.snapshotRevision, let data = try? Data(contentsOf: base.appendingPathExtension("png")), let image = UIImage(data: data, scale: UIScreen.main.scale) else {
            return RelayAppsDrawerPictures.Picture(image: nil, stale: true)
        }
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
