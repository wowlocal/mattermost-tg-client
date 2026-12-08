import Foundation
import UIKit

/// The Hub's widgets on screen (docs/relay-nav-activity-hub.md, §5.4): native views on Telegram's widget runtime
/// (`RelayNativeWidgets.make`, the Apps tab's renderer: the widget's html with its `data` as `publicData`, not
/// interactive), at most `maxLive` at a time, and their pictures.
///
/// A picture is taken after each live render settles and kept per (id, html_rev, data_rev, theme) in
/// `relay-hub/<account>/pictures/`. The pull drags pictures (a live view costs ~15 ms of main thread to make, ~3 MB
/// to keep), the launcher's peek and `hub_snapshot` use them too; live views boot only once the panel settles, for
/// the visible tiles.
@MainActor
public final class RelayHubWidgetHost {
    public static let maxLive = 8

    final class Entry {
        let id: String
        /// The html's identity (`RelayHubWidget.revisionKey`).
        let htmlRev: String
        let view: RelayNativeWidgetView
        let size: CGSize
        var publicData: String?
        var dataRev: Int64
        var lastUsed = Date()
        var displayed = false
        var pictured: String?
        var pictureWork: DispatchWorkItem?

        init(id: String, htmlRev: String, view: RelayNativeWidgetView, size: CGSize, publicData: String?, dataRev: Int64) {
            self.id = id
            self.htmlRev = htmlRev
            self.view = view
            self.size = size
            self.publicData = publicData
            self.dataRev = dataRev
        }
    }

    private weak var store: RelayHubStore?
    let directory: URL
    private var entries: [String: Entry] = [:]
    private var pictures: [String: UIImage] = [:]
    public private(set) var theme: RelayAppsTheme = .system(dark: false)
    /// Counters for the DEBUG state.
    public private(set) var made = 0
    public private(set) var failed = 0
    public private(set) var picturesTaken = 0
    private var observer: Int?
    public private(set) var log: [String] = []

    init(store: RelayHubStore, directory: URL) {
        self.store = store
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.observer = store.addObserver { [weak self] in
            self?.storeChanged()
        }
    }

    private func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 30 {
            self.log.removeFirst(self.log.count - 30)
        }
    }

    /// Whether the host app has a renderer (Relay: Telegram's runtime) and the gate lets this bot's widget run.
    public func canRender(_ widget: RelayHubWidget) -> Bool {
        guard RelayNativeWidgets.make != nil, let store = self.store else {
            return false
        }
        return RelayNativeWidgets.gate?(store.account, RelayHubWidgetHost.appKey(widget), widget.bot, widget.slug) ?? true
    }

    /// The renderer's `app` for a Hub widget (its storage and sentinel keys): `hub.<bot>`.
    static func appKey(_ widget: RelayHubWidget) -> String {
        return "hub.\(widget.bot)"
    }

    // MARK: Live views

    /// A view of the widget made from its html, not shown anywhere; nil when it cannot run (no renderer, gated, the
    /// html not fetched, the runtime refused it). `snapshot`: nobody sees it.
    private func makeView(_ widget: RelayHubWidget, size: CGSize, theme: RelayAppsTheme) -> RelayNativeWidgetView? {
        guard let store = self.store, let make = RelayNativeWidgets.make, self.canRender(widget), let html = store.html(for: widget) else {
            return nil
        }
        let request = RelayNativeWidgetRequest(
            account: store.account.rawValue,
            app: RelayHubWidgetHost.appKey(widget),
            widget: widget.slug,
            name: widget.title,
            source: html,
            publicData: widget.publicData,
            size: size,
            theme: theme,
            interactive: false,
            canQuery: false,
            send: { _, completion in
                // Hub widgets are read-only (§5.2): no requests to the bot.
                completion(.failure(.notAllowed))
                return {}
            },
            openLink: { _, _ in
                // A tap is the tile's (its link), never the widget's.
            }
        )
        guard let view = make(request) else {
            self.failed += 1
            self.note("\(widget.id): the renderer refused it")
            return nil
        }
        self.made += 1
        view.isUserInteractionEnabled = false
        return view
    }

    /// The live view for a tile, made when needed (at most `maxLive` kept: the least recently used idle one goes).
    /// Nil when the widget cannot run natively: the tile shows its picture or its title instead.
    public func display(_ widget: RelayHubWidget, size: CGSize) -> UIView? {
        if let entry = self.entries[widget.id], entry.htmlRev != widget.revisionKey || entry.size != size {
            self.drop(entry)
        }
        let entry: Entry
        if let existing = self.entries[widget.id] {
            entry = existing
        } else {
            guard let view = self.makeView(widget, size: size, theme: self.theme) else {
                return nil
            }
            entry = Entry(id: widget.id, htmlRev: widget.revisionKey, view: view, size: size, publicData: widget.publicData, dataRev: widget.pictureRev)
            self.entries[widget.id] = entry
            self.note("\(widget.id): live (\(self.entries.count) kept)")
        }
        entry.displayed = true
        entry.lastUsed = Date()
        entry.view.frame = CGRect(origin: .zero, size: size)
        entry.view.setVisible(true)
        self.trim()
        self.schedulePicture(entry)
        return entry.view
    }

    /// The tile went (the panel closed, the tile scrolled off): the view pauses and stays made a while.
    public func undisplay(_ id: String) {
        guard let entry = self.entries[id] else {
            return
        }
        entry.displayed = false
        entry.lastUsed = Date()
        entry.view.setVisible(false)
        entry.view.removeFromSuperview()
        entry.pictureWork?.cancel()
    }

    public func undisplayAll() {
        for id in Array(self.entries.keys) {
            self.undisplay(id)
        }
    }

    /// The widget went (removed, purged): its view and pictures.
    func forget(_ id: String) {
        if let entry = self.entries[id] {
            self.drop(entry)
        }
        self.pictures = self.pictures.filter { !$0.key.hasPrefix(self.picturePrefix(id)) }
        let prefix = self.picturePrefix(id)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: self.directory.path)) ?? [] where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: self.directory.appendingPathComponent(name))
        }
    }

    private func drop(_ entry: Entry) {
        entry.pictureWork?.cancel()
        entry.view.setVisible(false)
        entry.view.removeFromSuperview()
        self.entries[entry.id] = nil
    }

    private func trim() {
        guard self.entries.count > RelayHubWidgetHost.maxLive else {
            return
        }
        let idle = self.entries.values.filter { !$0.displayed }.sorted { $0.lastUsed < $1.lastUsed }
        for entry in idle.prefix(self.entries.count - RelayHubWidgetHost.maxLive) {
            self.drop(entry)
        }
    }

    public var liveCount: Int {
        return self.entries.count
    }

    public var displayedIds: [String] {
        return self.entries.values.filter(\.displayed).map(\.id).sorted()
    }

    /// The store changed: live views get their new `publicData` (a `setState`, no restart); a new html makes the view
    /// again the next time it shows.
    private func storeChanged() {
        guard let store = self.store else {
            return
        }
        for entry in Array(self.entries.values) {
            guard let widget = store.widget(entry.id) else {
                self.drop(entry)
                continue
            }
            if widget.revisionKey != entry.htmlRev {
                if !entry.displayed {
                    self.drop(entry)
                }
                continue
            }
            let value = widget.publicData
            if value != entry.publicData || widget.pictureRev != entry.dataRev {
                entry.publicData = value
                entry.dataRev = widget.pictureRev
                entry.view.setPublicData(value)
                self.note("\(entry.id): publicData \(value?.utf8.count ?? 0) bytes (data_rev \(widget.dataRev))")
                if entry.displayed {
                    self.schedulePicture(entry)
                }
            }
        }
    }

    public func setTheme(_ theme: RelayAppsTheme) {
        guard theme != self.theme else {
            return
        }
        self.theme = theme
        for entry in self.entries.values {
            entry.view.setTheme(theme)
            entry.pictured = nil
            if entry.displayed {
                self.schedulePicture(entry)
            }
        }
    }

    /// Whether the live view of `id` drew its first frame.
    public func isRunning(_ id: String) -> Bool {
        guard let entry = self.entries[id] else {
            return false
        }
        return entry.view.firstFrameMs != nil && entry.view.problem == nil
    }

    // MARK: Pictures

    private func picturePrefix(_ id: String) -> String {
        return String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }) + "~"
    }

    private func pictureName(_ id: String, htmlRev: String, dataRev: Int64, dark: Bool) -> String {
        let rev = String(htmlRev.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        return "\(self.picturePrefix(id))\(rev)-\(dataRev)-\(dark ? "dark" : "light").png"
    }

    /// The best picture of the widget in this theme: of its current state when there is one, else the newest older
    /// one (a picture a tick old beats an empty tile during the pull).
    public func picture(for widget: RelayHubWidget, dark: Bool) -> UIImage? {
        let exact = self.pictureName(widget.id, htmlRev: widget.revisionKey, dataRev: widget.pictureRev, dark: dark)
        if let image = self.pictures[exact] {
            return image
        }
        let url = self.directory.appendingPathComponent(exact)
        if let image = UIImage(contentsOfFile: url.path) {
            self.pictures[exact] = image
            return image
        }
        let prefix = self.picturePrefix(widget.id)
        let suffix = dark ? "-dark.png" : "-light.png"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: self.directory.path)) ?? []).filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
        let newest = names.max { a, b in
            let da = (try? FileManager.default.attributesOfItem(atPath: self.directory.appendingPathComponent(a).path)[.modificationDate] as? Date) ?? .distantPast
            let db = (try? FileManager.default.attributesOfItem(atPath: self.directory.appendingPathComponent(b).path)[.modificationDate] as? Date) ?? .distantPast
            return da < db
        }
        if let newest, let image = UIImage(contentsOfFile: self.directory.appendingPathComponent(newest).path) {
            self.pictures[newest] = image
            return image
        }
        return nil
    }

    /// Whether the widget's current state has a picture in this theme.
    public func hasCurrentPicture(_ widget: RelayHubWidget, dark: Bool) -> Bool {
        let name = self.pictureName(widget.id, htmlRev: widget.revisionKey, dataRev: widget.pictureRev, dark: dark)
        return self.pictures[name] != nil || FileManager.default.fileExists(atPath: self.directory.appendingPathComponent(name).path)
    }

    /// After a live render settles (its first frame, then 0.4 s), its picture is kept.
    private func schedulePicture(_ entry: Entry) {
        entry.pictureWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak entry] in
            MainActor.assumeIsolated {
                guard let self, let entry else {
                    return
                }
                self.takePicture(entry, attempt: 0)
            }
        }
        entry.pictureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func takePicture(_ entry: Entry, attempt: Int) {
        guard entry.displayed, self.entries[entry.id] === entry else {
            return
        }
        if entry.view.firstFrameMs == nil, entry.view.problem == nil, attempt < 10 {
            let work = DispatchWorkItem { [weak self, weak entry] in
                MainActor.assumeIsolated {
                    guard let self, let entry else {
                        return
                    }
                    self.takePicture(entry, attempt: attempt + 1)
                }
            }
            entry.pictureWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
            return
        }
        guard entry.view.problem == nil, let image = entry.view.snapshotImage(), !RelaySnapshotSheet.looksBlank(image) else {
            return
        }
        self.savePicture(image, id: entry.id, htmlRev: entry.htmlRev, dataRev: entry.dataRev, dark: self.theme.isDark)
    }

    func savePicture(_ image: UIImage, id: String, htmlRev: String, dataRev: Int64, dark: Bool) {
        let name = self.pictureName(id, htmlRev: htmlRev, dataRev: dataRev, dark: dark)
        self.pictures[name] = image
        self.picturesTaken += 1
        let directory = self.directory
        let prefix = self.picturePrefix(id)
        let suffix = dark ? "-dark.png" : "-light.png"
        // Only the newest per id and theme stays.
        for other in self.pictures.keys where other != name && other.hasPrefix(prefix) && other.hasSuffix(suffix) {
            self.pictures[other] = nil
        }
        guard let png = image.pngData() else {
            return
        }
        DispatchQueue.global(qos: .utility).async {
            for other in ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []) where other != name && other.hasPrefix(prefix) && other.hasSuffix(suffix) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(other))
            }
            try? png.write(to: directory.appendingPathComponent(name), options: .atomic)
        }
        self.note("\(id): picture (\(dark ? "dark" : "light"), data_rev \(dataRev))")
    }

    // MARK: Offscreen (hub_snapshot)

    /// The widget rendered for a bot to look at (`hub_snapshot`): a view made for it (never the panel's) at `size` in
    /// `theme`, waited for its first frame at most `timeout`, drawn straight from the runtime, then let go. Its
    /// picture is kept too (it is the widget's current state).
    public func offscreenSnapshot(_ widget: RelayHubWidget, size: CGSize, theme: RelayAppsTheme, timeout: TimeInterval) async -> RelayOffscreenShot {
        let started = Date()
        var report: [String: Any] = ["id": widget.slug, "widget_id": widget.id, "title": widget.title, "theme": theme.isDark ? "dark" : "light", "rendered_by": "telegram", "viewport": [Int(size.width), Int(size.height)], "html_rev": widget.htmlRev, "data_rev": widget.dataRev]
        if widget.data != nil || widget.fields != nil, widget.publicData == nil {
            report["warning"] = "data is over 1024 bytes as JSON: publicData is null"
        }
        if let store = self.store, store.html(for: widget) == nil {
            _ = await store.ensureHTML(widget)
        }
        guard let view = self.makeView(widget, size: size, theme: theme) else {
            report["rendered"] = false
            report["reason"] = RelayNativeWidgets.make == nil ? "this client has no Telegram widget runtime" : (self.store?.html(for: widget) == nil ? "the widget's html could not be fetched" : (self.canRender(widget) ? "the Telegram-format widget did not start" : "widgets are switched off for this bot (the server's widget settings or the crash sentinel)"))
            return RelayOffscreenShot(image: nil, size: size, report: report)
        }
        view.frame = CGRect(origin: .zero, size: size)
        view.setTheme(theme)
        view.setVisible(true)
        defer {
            view.setVisible(false)
        }
        let deadline = started.addingTimeInterval(min(timeout, 5.0))
        while view.firstFrameMs == nil, view.problem == nil, Date() < deadline {
            view.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        view.layoutIfNeeded()
        let image = view.snapshotImage()
        report["errors"] = view.problem.map { [$0] } ?? []
        if let ms = view.firstFrameMs, view.problem == nil {
            report["rendered"] = image != nil
            report["ready"] = true
            report["ready_ms"] = Int(ms.rounded())
        } else {
            report["rendered"] = false
            report["ready"] = false
            report["reason"] = view.problem ?? "no first frame within \(Int(min(timeout, 5.0) * 1000)) ms"
        }
        if let image {
            if RelaySnapshotSheet.looksBlank(image) {
                report["blank"] = true
            } else if view.problem == nil {
                self.savePicture(image, id: widget.id, htmlRev: widget.revisionKey, dataRev: widget.pictureRev, dark: theme.isDark)
            }
        }
        report["total_ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
        return RelayOffscreenShot(image: image, size: size, report: report)
    }

    // MARK: Debug

    public func debugState() -> [String: Any] {
        let entries = self.entries.values.sorted { $0.id < $1.id }.map { entry -> [String: Any] in
            return [
                "id": entry.id,
                "displayed": entry.displayed,
                "in_window": entry.view.window != nil,
                "html_rev": entry.htmlRev,
                "data_rev": entry.dataRev,
                "public_data_bytes": entry.publicData?.utf8.count ?? -1,
                "first_frame_ms": entry.view.firstFrameMs.map { ($0 * 10.0).rounded() / 10.0 } ?? NSNull(),
                "problem": entry.view.problem ?? NSNull(),
                "frame": [Int(entry.view.frame.width), Int(entry.view.frame.height)],
            ]
        }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: self.directory.path)) ?? []).sorted()
        return ["renderer": RelayNativeWidgets.make != nil, "max_live": RelayHubWidgetHost.maxLive, "live": entries, "made": self.made, "failed": self.failed, "pictures_taken": self.picturesTaken, "picture_files": files, "theme": self.theme.isDark ? "dark" : "light", "log": Array(self.log.suffix(15))]
    }
}
