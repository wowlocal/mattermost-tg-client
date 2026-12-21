import Foundation
import UIKit
import WebKit

/// Relay's theme as a widget page sees it: `prefers-color-scheme` (the web view's interface style) and CSS variables.
public struct RelayWidgetTheme: Equatable {
    public var isDark: Bool
    public var text: String
    public var secondary: String
    public var accent: String
    public var good: String
    public var warn: String
    public var bad: String

    public init(isDark: Bool, text: UIColor, secondary: UIColor, accent: UIColor) {
        self.isDark = isDark
        self.text = RelayWidgetTheme.css(text)
        self.secondary = RelayWidgetTheme.css(secondary)
        self.accent = RelayWidgetTheme.css(accent)
        self.good = isDark ? "#30d158" : "#248a3d"
        self.warn = isDark ? "#ff9f0a" : "#c93400"
        self.bad = isDark ? "#ff453a" : "#d70015"
    }

    public var name: String {
        return self.isDark ? "dark" : "light"
    }

    /// `{"--relay-text": "rgba(…)", …}`.
    var cssJSON: String {
        let vars = ["--relay-text": self.text, "--relay-secondary": self.secondary, "--relay-accent": self.accent, "--relay-good": self.good, "--relay-warn": self.warn, "--relay-bad": self.bad]
        return (try? JSONSerialization.data(withJSONObject: vars, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func css(_ color: UIColor) -> String {
        var r: CGFloat = 0.0, g: CGFloat = 0.0, b: CGFloat = 0.0, a: CGFloat = 0.0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return "#888888"
        }
        let c = { (v: CGFloat) -> Int in Int((max(0.0, min(1.0, v)) * 255.0).rounded()) }
        return "rgba(\(c(r)), \(c(g)), \(c(b)), \(String(format: "%.3f", a)))"
    }

    static let fallbackLight = RelayWidgetTheme(isDark: false, text: .black, secondary: UIColor(white: 0.45, alpha: 1.0), accent: .systemBlue)
    static let fallbackDark = RelayWidgetTheme(isDark: true, text: .white, secondary: UIColor(white: 0.62, alpha: 1.0), accent: .systemBlue)
}

/// The widgets' web views (docs/relay-agent-browser.md, "Widgets"), one per account: a `RelayAppPage(.widget)` per
/// (app, widget, size), at the app's own origin, pooled and windowed, with an on-disk snapshot of each for an instant
/// first paint.
///
/// - Cells do not own web views: a tile *shows* the host's entry (`display`), and the web view moves between the
///   tile and an off-screen holder in the window without reloading.
/// - The window: the tab passes the tiles inside the viewport ±0.5 screen, nearest first; the first `maxLive` (8)
///   get a live page. A page that leaves the window is kept detached (WebKit throttles it) in an LRU of `lruSize` (4);
///   beyond it the page is torn down and only its snapshot stays.
/// - Snapshots (`relay-apps/<account>/<app>/widgets/<widget>-<size>-<light|dark>.png` and `.json`: version, data
///   etag, width) are written after every ready signal and shown at once when the tab opens, offline, while a page
///   reloads or refreshes, and after its web process died. A snapshot is taken only of a page that is on screen in
///   its tile (outside the window, or in the 1 pt holder, WebKit draws only what shows, and a picture taken there
///   after the page changed is a black band with smeared text) and has settled (no data request, no CSS transition
///   running: `RelayAppPage.widgetSettled`), so it shows the widget as it rests. A page
///   takes its snapshot's place when it has settled too, with a short cross-fade: if nothing changed, nothing shows.
/// - While the tab's view is out of the window (an app or a chat covers it, another tab shows) the tiles show their
///   snapshots and the pages are out of the tiles (`tabWillLeaveWindow`); they come back one a turn of the run loop
///   after the tab is the screen again (`tabAppeared`). WebKit hides a page that comes back into a window until its
///   next commit and can wait up to 250 ms for it on the main thread: that must not happen in the frame the tab
///   comes back, nor under a morph, which flies over the tab.
/// - The policy (`live`, `snapshotWhileScrolling`, `snapshotOnly`) is what the scroll benchmark compares; the
///   device measurement decides the default (`live` until then). Interactive widgets are always live.
@MainActor
public final class RelayWidgetHost {
    public enum Policy: String, CaseIterable {
        case live
        case snapshotWhileScrolling
        case snapshotOnly
    }

    public struct Key: Hashable, CustomStringConvertible {
        public var app: String
        public var widget: String
        public var size: RelayWidgetSize

        public init(app: String, widget: String, size: RelayWidgetSize) {
            self.app = app
            self.widget = widget
            self.size = size
        }

        public var description: String {
            return "\(self.app)/\(self.widget):\(self.size.rawValue)"
        }
    }

    struct SnapshotMeta: Codable, Equatable {
        var version: String
        var dataEtag: String
        var width: Double
        var height: Double
        var takenAt: Int64
        /// `snapshotRevision` of the build that took it; a picture without it is not shown (it may be one of an
        /// unsettled page, or of a page outside the window).
        var rev: Int?
    }

    /// 2: taken in the window, after the page settled.
    /// 3: widgets fill their slot (no name under them), so pictures of the square tiles are not shown.
    /// 4: pictures from before the drawer's detached capture and the theme check (a plate, the other theme) go.
    /// 5: the square tile proportions (S 171×171, was 171×210): every older picture is of the old shape.
    static let snapshotRevision = 5

    final class Entry {
        let key: Key
        var spec: RelayWidgetSpec
        var size: CGSize
        var page: RelayAppPage?
        var snapshot: UIImage?
        var snapshotMeta: SnapshotMeta?
        var snapshotTheme: String?
        var ready: RelayAppPage.WidgetReady?
        var readyVersion: String?
        var loadStarted: Date?
        var lastUsed = Date()
        weak var tile: RelayWidgetTileView?
        var reloadWork: DispatchWorkItem?
        var snapshotWork: DispatchWorkItem?
        /// The tile shows the snapshot over a ready page, because the app's morph landed that picture on it
        /// (`landingPicture`); the page shows again when the app's close has refreshed it (`appClosed`).
        var landed = false
        /// The snapshot is this page's, settled, in the current theme, and nothing has changed the page since: the
        /// tile can show it in the page's place without a visible change.
        var snapshotFresh = false
        /// A snapshot was due while the page was outside the window: taken when it is back.
        var snapshotPending = false
        /// Snapshots put off because the page had not taken the theme yet (at most 10 in a row).
        var themeWaits = 0
        /// Counts the times something may have changed the page (`scheduleSnapshot`): a snapshot that was being
        /// taken across one is not fresh.
        var snapshotRequest = 0
        /// The page is out of its tile while the tab is out of the window (`tabWillLeaveWindow`).
        var parked = false
        /// Counts the waits for the page to settle before it shows; only the latest one shows it.
        var revealGeneration = 0
        /// A refresh was due while the page was out of the window: run when it is back in its tile.
        var refreshPending = false
        /// The snapshot no longer shows the head, the data or the theme: render it again when it is in the window.
        var stale = false

        init(key: Key, spec: RelayWidgetSpec, size: CGSize) {
            self.key = key
            self.spec = spec
            self.size = size
        }

        var isLiveReady: Bool {
            return self.page != nil && self.ready != nil
        }
    }

    /// Snapshot files are written in order, off the main thread.
    static let diskQueue = DispatchQueue(label: "relay.widgets.snapshots", qos: .utility)

    nonisolated public static let maxLive = 8
    public static let lruSize = 4
    /// How long a past-the-cap tile's offscreen picture waits for its `relay.browse` / `relay.fetch` calls.
    static let offscreenBrowseWait: TimeInterval = 8.0
    /// The most live pages a regular-width screen (the iPad dashboard) keeps: it shows a dozen widgets at once.
    nonisolated public static let maxLiveRegular = 12

    /// How many pages may be live: 8 on a phone; on a regular-width screen as many as are visible, up to 12 (an iPad
    /// has the memory, and a visible interactive widget then stays usable).
    nonisolated public static func liveCap(visible: Int, regular: Bool) -> Int {
        return regular ? max(RelayWidgetHost.maxLive, min(visible, RelayWidgetHost.maxLiveRegular)) : RelayWidgetHost.maxLive
    }

    /// The order the window's keys get live pages in: the key touched last (`promote`), then the keys whose tile has
    /// no picture of this theme, then the stale ones, each in the window's order (nearest first). A tile past the cap
    /// that never got a page never got a picture and showed its fallback for good (the iPad dashboard, 12 widgets at
    /// once, 2026-12-06); now it gets a page first, and an offscreen render when it is still past the cap.
    nonisolated public static func liveOrder(_ window: [Key], promoted: Key?, needsPicture: (Key) -> Int) -> [Key] {
        let ranked = window.enumerated().map { index, key -> (Int, Int, Key) in
            let rank = key == promoted ? -1 : (2 - needsPicture(key))
            return (rank, index, key)
        }
        return ranked.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }.map(\.2)
    }

    /// The live cap now (`liveCap`, set by the grid from its visible widgets and size class).
    public var liveLimit: Int = RelayWidgetHost.maxLive {
        didSet {
            if self.liveLimit != oldValue {
                self.applyWindow()
            }
        }
    }
    /// The widget touched last (touch-down on its tile): live first, so an interactive widget shown as a picture
    /// past the cap works from the next touch (this tap opens the app, as a picture's tap does).
    private var promoted: Key?
    /// Tiles past the cap with no picture: rendered offscreen, one at a time (the drawer's detached capture).
    private var offscreenQueue: [Key] = []
    private var offscreenRunning = false

    private weak var manager: RelayAppsManager?
    private let directory: URL
    private var entries: [Key: Entry] = [:]
    /// The tiles in the live window, nearest first.
    private var window: [Key] = []
    public var policy: Policy = .live {
        didSet {
            if self.policy != oldValue {
                self.note("policy \(self.policy.rawValue)")
                self.applyWindow()
            }
        }
    }
    public private(set) var theme: RelayWidgetTheme = .fallbackLight
    /// The Apps tab is on screen (load reports then come from its tiles).
    public var tabVisible = false
    /// The tab's view left the window and its pages have not been brought back yet (`tabWillLeaveWindow`,
    /// `bringPagesBack`): tiles show snapshots.
    private var pagesAway = false
    /// `bringBack` is going through the pages.
    private var bringingPagesBack = false
    public private(set) var isScrolling = false
    /// Off-screen pages (loading for a tile that is not shown yet, rendering a report): a 1 pt holder in the window.
    private let holder: UIView
    /// A tap that opens the app (a link in the widget, a tap outside an interactive widget's controls).
    public var onOpen: ((Key, String) -> Void)?
    /// The person used an interactive widget's control.
    public var onUsed: ((String) -> Void)?
    /// A link out of the app a widget on screen opens (a link, `relay.openLink`): the host asks the person first, as
    /// for a Telegram-renderer widget's link, then opens it (Relay's browser by default) and calls `opened`.
    public var onLink: ((_ url: String, _ opened: @escaping () -> Void) -> Void)?
    public private(set) var stats: [String: Int] = [:]
    public private(set) var log: [String] = []

    init(manager: RelayAppsManager, directory: URL) {
        self.manager = manager
        self.directory = directory
        self.holder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
        self.holder.clipsToBounds = true
        self.holder.isUserInteractionEnabled = false
        self.holder.accessibilityElementsHidden = true
        self.holder.alpha = 0.01
    }

    private func count(_ key: String) {
        self.stats[key, default: 0] += 1
    }

    func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 80 {
            self.log.removeFirst(self.log.count - 80)
        }
    }

    // MARK: Entries

    private func entry(_ key: Key, spec: RelayWidgetSpec, size: CGSize) -> Entry {
        if let entry = self.entries[key] {
            if entry.spec != spec {
                entry.spec = spec
                entry.stale = true
                self.teardown(entry)
            }
            if entry.size != size {
                entry.size = size
                entry.page?.webView.frame.size = size
                if entry.snapshotMeta.map({ abs($0.width - Double(size.width)) > 0.5 || abs($0.height - Double(size.height)) > 0.5 }) ?? false {
                    entry.stale = true
                }
            }
            return entry
        }
        let entry = Entry(key: key, spec: spec, size: size)
        self.loadSnapshot(entry)
        self.entries[key] = entry
        return entry
    }

    /// The manager, for the offscreen snapshots (RelayOffscreenSnapshot.swift).
    var snapshotManager: RelayAppsManager? {
        return self.manager
    }

    /// Where offscreen snapshots render (docs/relay-widget-snapshot.md): a window-sized view behind the root, alpha
    /// 0.01, no touches, hidden from accessibility (the agent's stage, docs/relay-agent-offscreen.md). Not the 1 pt
    /// holder: a snapshot taken there came out with a band of stale tiles over the widget's top (simulator,
    /// 2026-12-05), as RelayWidgetHost's snapshot notes say for the tiles.
    private var snapshotStage: UIView?

    func offscreenHolder() -> UIView {
        guard let host = self.manager?.native.environment?.hostView() else {
            self.hostHolder()
            return self.holder
        }
        if let stage = self.snapshotStage, stage.superview === host {
            stage.frame = host.bounds
            return stage
        }
        self.snapshotStage?.removeFromSuperview()
        let stage = UIView(frame: host.bounds)
        stage.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stage.clipsToBounds = true
        stage.isUserInteractionEnabled = false
        stage.accessibilityElementsHidden = true
        stage.alpha = 0.01
        host.insertSubview(stage, at: 0)
        self.snapshotStage = stage
        return stage
    }

    private func hostHolder() {
        if self.holder.superview == nil, let host = self.manager?.native.environment?.hostView() {
            host.insertSubview(self.holder, at: 0)
        }
    }

    /// A page for the entry, created and loaded when it has none.
    @discardableResult
    private func ensurePage(_ entry: Entry) -> RelayAppPage? {
        if let page = entry.page {
            return page
        }
        guard let manager = self.manager, manager.headSnapshot(entry.key.app) != nil else {
            return nil
        }
        let page = RelayAppPage(manager: manager, appId: entry.key.app, purpose: .widget(entry.spec, entry.key.size), widgetTheme: self.theme, frame: CGRect(origin: .zero, size: entry.size))
        let key = entry.key
        page.onWidgetReady = { [weak self] ready in
            self?.pageReady(key, ready)
        }
        page.onWidgetOpen = { [weak self] path in
            self?.noteUsed(key, .tap)
            self?.onOpen?(key, path)
        }
        page.onWidgetUsed = { [weak self] in
            self?.noteUsed(key, .action)
            self?.onUsed?(key.app)
        }
        page.openLink = { [weak self] url in
            // Only a widget the person sees may ask: a page parked off screen (no tile, or a tile out of the window)
            // never puts a link in front of them (docs/relay-inline-widgets.md, "Links").
            guard let self, let tile = self.entries[key]?.tile, tile.window != nil else {
                self?.note("\(key): a link from a widget not on screen, dropped")
                return
            }
            self.onLink?(url, { [weak self] in
                self?.noteUsed(key, .tap)
            })
        }
        page.onProcessTerminated = { [weak self] in
            guard let self, let entry = self.entries[key] else { return }
            self.count("processTerminated")
            self.note("\(key): web process ended; the snapshot shows until it is ready again")
            entry.ready = nil
            entry.tile?.showSnapshot(entry.snapshot, animated: false)
        }
        entry.page = page
        entry.ready = nil
        entry.loadStarted = Date()
        self.count("created")
        if let tile = entry.tile {
            tile.adopt(page.webView)
        } else {
            self.hostHolder()
            self.holder.addSubview(page.webView)
        }
        page.load()
        self.note("\(key): page created (\(self.liveCount) live)")
        return page
    }

    private var liveCount: Int {
        return self.entries.values.filter { $0.page != nil }.count
    }

    private func teardown(_ entry: Entry) {
        guard let page = entry.page else {
            return
        }
        entry.reloadWork?.cancel()
        entry.snapshotWork?.cancel()
        page.onWidgetReady = nil
        page.onWidgetOpen = nil
        page.onWidgetUsed = nil
        page.openLink = nil
        page.onProcessTerminated = nil
        page.webView.stopLoading()
        page.webView.removeFromSuperview()
        entry.page = nil
        entry.ready = nil
        entry.parked = false
        entry.refreshPending = false
        entry.snapshotFresh = false
        entry.snapshotPending = false
        entry.revealGeneration += 1
        entry.tile?.showSnapshot(entry.snapshot, animated: false)
        self.count("tornDown")
    }

    // MARK: Tiles

    /// A tile shows the widget: its snapshot at once, the live page when it is ready.
    func display(_ key: Key, spec: RelayWidgetSpec, size: CGSize, in tile: RelayWidgetTileView) {
        let entry = self.entry(key, spec: spec, size: size)
        if let previous = entry.tile, previous !== tile {
            previous.clear()
        }
        entry.tile = tile
        entry.lastUsed = Date()
        self.scheduleImpression(entry, tile: tile)
        tile.showSnapshot(entry.snapshot, animated: false)
        if let page = entry.page {
            if self.pagesAway, entry.ready != nil, entry.snapshotFresh, entry.snapshot != nil {
                // The tab is out of the window (or under a morph): the picture, and the page later (`bringPagesBack`).
                if page.webView.superview != nil, page.webView.superview !== self.holder {
                    page.webView.removeFromSuperview()
                }
                entry.parked = true
            } else {
                entry.parked = false
                tile.adopt(page.webView)
                // A tile a morph is landing on keeps the landed picture (`landingPicture`).
                if entry.ready != nil, self.showsLive(entry), !entry.landed {
                    tile.revealLive(animated: false)
                }
                if entry.snapshotPending, entry.ready != nil {
                    self.scheduleSnapshot(entry, delay: 0.3)
                }
            }
        }
        if self.window.contains(key) {
            self.applyWindow()
        }
    }

    // MARK: Relevance (design §3.6: engagement; §3.6: the page's face)

    /// An impression: the tile is still this widget's, in the window, on the visible tab a second after it showed
    /// (once per appearance).
    private func scheduleImpression(_ entry: Entry, tile: RelayWidgetTileView) {
        let key = entry.key
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self, weak tile] in
            MainActor.assumeIsolated {
                guard let self, let tile, let entry = self.entries[key], entry.tile === tile, tile.window != nil, self.tabVisible, let manager = self.manager else { return }
                RelayAppsRelevance.existing(account: manager.account)?.noteSeen(app: key.app, widget: key.widget)
            }
        }
    }

    private func noteUsed(_ key: Key, _ use: RelevanceEngagement.Use) {
        guard let manager = self.manager else { return }
        RelayAppsRelevance.existing(account: manager.account)?.noteUsed(app: key.app, widget: key.widget, use)
    }

    /// The app's verdicts moved: its live widget pages get `relay.widget.onRelevance`.
    func relevanceDidChange(_ app: String) {
        for entry in self.entries.values where entry.key.app == app {
            if let page = entry.page, entry.ready != nil {
                page.deliverRelevance()
            }
        }
    }

    /// The tile went away (scrolled off, reused): the page goes to the holder while it is in the window.
    func undisplay(_ tile: RelayWidgetTileView) {
        guard let key = tile.key, let entry = self.entries[key], entry.tile === tile else {
            tile.clear()
            return
        }
        entry.tile = nil
        entry.parked = false
        entry.landed = false
        entry.revealGeneration += 1
        tile.clear()
        if let page = entry.page {
            if self.window.contains(key) {
                self.hostHolder()
                self.holder.addSubview(page.webView)
            } else {
                page.webView.removeFromSuperview()
            }
        }
    }

    private func showsLive(_ entry: Entry) -> Bool {
        if entry.spec.interactive {
            return true
        }
        switch self.policy {
        case .live:
            return true
        case .snapshotWhileScrolling:
            return !self.isScrolling || entry.snapshot == nil
        case .snapshotOnly:
            return entry.snapshot == nil
        }
    }

    /// The tiles in the live window, nearest to the viewport first (the tab computes it on scroll; only changes
    /// matter).
    public func setWindow(_ keys: [Key]) {
        guard keys != self.window else {
            return
        }
        self.window = keys
        self.applyWindow()
    }

    /// An `applyWindow` waits for the animation that runs (`RelayHighFrameRate.isAnimating`).
    private var applyPending = false

    private func applyWindow() {
        if RelayHighFrameRate.isAnimating {
            // No page is made or torn down during a card, drawer or morph animation: once it is over.
            if !self.applyPending {
                self.applyPending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + RelayHighFrameRate.quietIn + 0.02) { [weak self] in
                    guard let self else { return }
                    self.applyPending = false
                    self.applyWindow()
                }
            }
            return
        }
        // No web view is made or torn down while the grid scrolls: creating one costs the main thread tens of ms
        // (a dropped frame or three, measured by the scroll benchmark); tiles show their snapshot until it stops.
        if self.isScrolling {
            return
        }
        var live = 0
        var keep = Set<Key>()
        let order = RelayWidgetHost.liveOrder(self.window, promoted: self.promoted, needsPicture: { key in
            self.entries[key].map { self.needsPicture($0) } ?? 0
        })
        for key in order {
            guard let entry = self.entries[key] else {
                continue
            }
            entry.lastUsed = Date()
            let needsPage: Bool
            switch self.policy {
            case .snapshotOnly where !entry.spec.interactive:
                // A page only to render a missing or stale snapshot; released once it is written.
                needsPage = entry.snapshot == nil || entry.stale || entry.snapshotTheme != self.theme.name
            default:
                needsPage = true
            }
            if needsPage, live < self.liveLimit {
                live += 1
                keep.insert(key)
                if let page = entry.page {
                    if entry.tile == nil, page.webView.superview == nil {
                        self.hostHolder()
                        self.holder.addSubview(page.webView)
                    }
                    if entry.stale, entry.ready != nil {
                        entry.stale = false
                        self.scheduleReload(entry)
                    }
                } else {
                    entry.stale = false
                    self.ensurePage(entry)
                }
            }
        }
        // Past the cap with no picture of this theme and no page: rendered offscreen (else the fallback stays).
        let missing = self.window.filter { key in
            guard !keep.contains(key), let entry = self.entries[key] else { return false }
            return entry.page == nil && self.needsPicture(entry) == 2
        }
        if !missing.isEmpty {
            self.queueOffscreen(missing)
        }
        // Out of the window: detached (throttled), the most recent `lruSize` kept, the rest torn down.
        let others = self.entries.values.filter { $0.page != nil && !keep.contains($0.key) }.sorted { $0.lastUsed > $1.lastUsed }
        for (index, entry) in others.enumerated() {
            if index < RelayWidgetHost.lruSize && self.policy != .snapshotOnly {
                if entry.tile == nil {
                    entry.page?.webView.removeFromSuperview()
                }
            } else {
                self.teardown(entry)
            }
        }
    }

    /// 2: the tile has no picture of this theme (it shows its fallback); 1: its picture is stale; 0: it has one.
    private func needsPicture(_ entry: Entry) -> Int {
        if entry.snapshot == nil || entry.snapshotTheme != self.theme.name {
            return 2
        }
        return entry.stale ? 1 : 0
    }

    /// Touch-down on a widget's tile: it gets a live page first (it may take another's place past the cap).
    public func promote(_ key: Key) {
        guard self.promoted != key else {
            return
        }
        self.promoted = key
        if self.window.contains(key), self.entries[key]?.page == nil {
            self.applyWindow()
        }
    }

    private func queueOffscreen(_ keys: [Key]) {
        for key in keys where !self.offscreenQueue.contains(key) {
            self.offscreenQueue.append(key)
        }
        self.runOffscreen()
    }

    private func runOffscreen() {
        // Not while the tab is away (an app or a card is up: its first load does not share the machine with these).
        guard !self.offscreenRunning, !self.pagesAway, !self.offscreenQueue.isEmpty else {
            return
        }
        if RelayHighFrameRate.isAnimating {
            DispatchQueue.main.asyncAfter(deadline: .now() + RelayHighFrameRate.quietIn + 0.02) { [weak self] in
                self?.runOffscreen()
            }
            return
        }
        let key = self.offscreenQueue.removeFirst()
        guard let entry = self.entries[key], entry.page == nil, self.needsPicture(entry) == 2, self.window.contains(key) else {
            self.runOffscreen()
            return
        }
        self.offscreenRunning = true
        let theme = self.theme
        let spec = entry.spec
        let size = entry.size
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The person's own tile, drawn where they will see it: its `relay.browse` runs (never shown, as a Hub card's
            // run), or a widget that reads a page draws its "no data" state into the picture (vitalik review
            // 2026-12-21: «Прогресс» past the live cap showed «нет связи» for two pages the phone reached fine).
            let shot = await self.offscreenSnapshot(app: key.app, spec: spec, size: key.size, frameSize: size, theme: theme, timeout: 6.0, stable: true, browse: RelayWidgetHost.offscreenBrowseWait)
            self.offscreenRunning = false
            self.count("offscreenRenders")
            if let image = shot.image, (shot.report["rendered"] as? Bool) == true, !RelaySnapshotSheet.looksNearlyBlank(image), theme == self.theme, let entry = self.entries[key], entry.size == size, entry.ready == nil, self.needsPicture(entry) == 2 {
                let version = shot.report["version"] as? String ?? ""
                let dataEtag = self.manager?.app(key.app)?.dataEtag ?? ""
                entry.snapshot = image
                entry.snapshotTheme = theme.name
                entry.snapshotMeta = SnapshotMeta(version: version, dataEtag: dataEtag, width: Double(size.width), height: Double(size.height), takenAt: Int64(Date().timeIntervalSince1970 * 1000.0), rev: RelayWidgetHost.snapshotRevision)
                entry.snapshotFresh = false
                entry.stale = false
                entry.tile?.updateSnapshot(image)
                self.storePicture(key, image: image, frame: size, version: version, dataEtag: dataEtag)
                self.note("\(key): offscreen picture (past the live cap)")
            } else {
                self.note("\(key): offscreen picture not kept (\(shot.report["reason"] ?? shot.report["ready"] ?? "?"))")
            }
            self.runOffscreen()
        }
    }

    // MARK: Ready and snapshots

    private func pageReady(_ key: Key, _ ready: RelayAppPage.WidgetReady) {
        guard let entry = self.entries[key], let page = entry.page else {
            return
        }
        let first = entry.ready == nil
        entry.ready = ready
        entry.readyVersion = page.pinned?.version
        self.count("ready.\(ready.how)")
        self.note("\(key): ready (\(ready.how), \(ready.ms) ms\(ready.overflowY ? ", overflows down" : "")\(ready.overflowX ? ", overflows sideways" : ""))")
        if first, let tile = entry.tile, self.showsLive(entry) {
            if entry.snapshot != nil {
                // The snapshot shows the widget at rest: the page takes its place when it rests too, not while its
                // first transition runs (a bar that grows from nothing under the fade).
                self.revealWhenSettled(entry)
            } else {
                entry.landed = false
                tile.revealLive(animated: false)
            }
        }
        self.scheduleSnapshot(entry, delay: 0.05)
    }

    /// The tile shows its snapshot over a ready page (after a load, a refresh, a morph that landed on it, the tab
    /// coming back): the page takes its place when it has settled, with a short cross-fade, and at the latest after
    /// `timeout`. A page that is not in its tile in the window stays behind its snapshot until it is
    /// (`bringPagesBack`).
    private func revealWhenSettled(_ entry: Entry, timeout: TimeInterval = 2.5) {
        guard let page = entry.page, entry.ready != nil else {
            return
        }
        entry.revealGeneration += 1
        let generation = entry.revealGeneration
        let key = entry.key
        Task { @MainActor [weak self] in
            _ = await page.widgetSettled(timeout: timeout)
            guard let self, let entry = self.entries[key], entry.page === page, entry.revealGeneration == generation, entry.ready != nil, let tile = entry.tile else {
                return
            }
            guard page.webView.window != nil, page.webView.superview === tile.webContainer else {
                return
            }
            entry.landed = false
            if self.showsLive(entry), !tile.liveShown {
                tile.revealLive(animated: true)
            }
            if !entry.snapshotFresh {
                self.scheduleSnapshot(entry, delay: 0.05)
            }
        }
    }

    /// Something may have changed what the page shows: its snapshot is taken again (`writeSnapshot`), and is not the
    /// page's picture until then.
    private func scheduleSnapshot(_ entry: Entry, delay: TimeInterval) {
        entry.snapshotWork?.cancel()
        entry.snapshotFresh = false
        entry.snapshotRequest += 1
        let key = entry.key
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let entry = self.entries[key] else { return }
                if self.isScrolling {
                    // WebKit's snapshot and the PNG are not free: after the scroll.
                    self.scheduleSnapshot(entry, delay: 0.5)
                    return
                }
                if RelayHighFrameRate.isAnimating {
                    // Nor during a card, drawer or morph animation.
                    self.scheduleSnapshot(entry, delay: RelayHighFrameRate.quietIn + 0.05)
                    return
                }
                Task { @MainActor in
                    await self.writeSnapshot(entry)
                    if self.policy == .snapshotOnly, !entry.spec.interactive, entry.snapshot != nil {
                        self.teardown(entry)
                    }
                }
            }
        }
        entry.snapshotWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The page is where WebKit draws all of it: in its tile, in the window. Not in the 1 pt holder (only what shows
    /// through the holder is drawn; the rest is whatever the tiles last held) and not outside the window.
    private func isOnScreen(_ entry: Entry) -> Bool {
        guard let page = entry.page, let tile = entry.tile else {
            return false
        }
        return tile.window != nil && page.webView.superview === tile.webContainer
    }

    /// Takes the page's snapshot when the page is on screen in its tile (`isOnScreen`) and has settled (at most
    /// `settleTimeout`: a page that never rests still gets a picture, but not one a tile shows in the page's place).
    /// Else the snapshot stays due (`snapshotPending`) until the page is back in its tile.
    private func writeSnapshot(_ entry: Entry, settleTimeout: TimeInterval = 2.5) async {
        guard let page = entry.page, entry.ready != nil else {
            return
        }
        guard self.isOnScreen(entry) else {
            entry.snapshotPending = true
            return
        }
        let request = entry.snapshotRequest
        let settled = await page.widgetSettled(timeout: settleTimeout)
        guard entry.page === page, entry.ready != nil else {
            return
        }
        guard self.isOnScreen(entry) else {
            entry.snapshotPending = true
            return
        }
        let theme = self.theme.name
        // The page has taken the theme (its colour scheme matches) before it is drawn as this theme's picture: a theme
        // switch reaches the page asynchronously, and a picture taken just before stored the other theme's colours.
        let dark = self.theme.isDark
        let pageDark = (try? await page.webView.callAsyncJavaScript("await new Promise((r) => requestAnimationFrame(r)); return matchMedia('(prefers-color-scheme: dark)').matches;", arguments: [:], in: nil, contentWorld: .page)) as? Bool
        guard page.widgetTheme == self.theme, pageDark == nil || pageDark == dark, theme == self.theme.name else {
            entry.snapshotPending = true
            entry.themeWaits += 1
            if entry.themeWaits <= 10 {
                self.scheduleSnapshot(entry, delay: 0.3)
            }
            return
        }
        entry.themeWaits = 0
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        configuration.rect = CGRect(origin: .zero, size: entry.size)
        let image: UIImage? = await withCheckedContinuation { continuation in
            page.webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
        // The theme changed, or the page left its tile, while WebKit drew it: not a picture to keep.
        guard let image, entry.page === page, entry.ready != nil, theme == self.theme.name, self.isOnScreen(entry) else {
            entry.snapshotPending = true
            return
        }
        entry.snapshot = image
        entry.snapshotTheme = theme
        entry.snapshotPending = false
        entry.snapshotFresh = settled && request == entry.snapshotRequest
        let meta = SnapshotMeta(version: page.pinned?.version ?? "", dataEtag: self.manager?.app(entry.key.app)?.dataEtag ?? "", width: Double(entry.size.width), height: Double(entry.size.height), takenAt: Int64(Date().timeIntervalSince1970 * 1000.0), rev: RelayWidgetHost.snapshotRevision)
        entry.snapshotMeta = meta
        entry.stale = false
        entry.tile?.updateSnapshot(image)
        self.count("snapshots")
        // Past the cap, tiles still without a picture take the slot this page no longer needs first.
        if self.window.contains(entry.key), self.window.contains(where: { key in self.entries[key].map { $0.page == nil && self.needsPicture($0) == 2 } ?? false }) {
            self.applyWindow()
        }
        let base = self.snapshotBase(entry.key, theme: theme)
        let json = try? JSONEncoder().encode(meta)
        // Encoding an L tile's PNG (1086 px square at 3x) takes the main thread ~10–20 ms: off it.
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

    func snapshotBase(_ key: Key, theme: String) -> URL {
        return self.directory.appendingPathComponent(key.app, isDirectory: true).appendingPathComponent("widgets", isDirectory: true).appendingPathComponent("\(key.widget)-\(key.size.rawValue)-\(theme)")
    }

    private func loadSnapshot(_ entry: Entry) {
        let base = self.snapshotBase(entry.key, theme: self.theme.name)
        entry.snapshotFresh = false
        let meta = (try? Data(contentsOf: base.appendingPathExtension("json"))).flatMap { try? JSONDecoder().decode(SnapshotMeta.self, from: $0) }
        guard meta?.rev == RelayWidgetHost.snapshotRevision, let data = try? Data(contentsOf: base.appendingPathExtension("png")), let image = UIImage(data: data, scale: UIScreen.main.scale) else {
            entry.snapshot = nil
            entry.snapshotMeta = nil
            entry.snapshotTheme = nil
            return
        }
        entry.snapshot = image
        entry.snapshotTheme = self.theme.name
        entry.snapshotMeta = meta
        let app = self.manager?.app(entry.key.app)
        if let meta = entry.snapshotMeta, meta.version != (app?.headVersion ?? meta.version) || meta.dataEtag != (app?.dataEtag ?? meta.dataEtag) {
            entry.stale = true
        }
        // Taken at another size than this slot (another device width, a landscape drawer's render): stale.
        if let meta = entry.snapshotMeta, abs(meta.width - Double(entry.size.width)) > 1.0 || abs(meta.height - Double(entry.size.height)) > 1.0 {
            entry.stale = true
        }
    }

    // MARK: Scrolling

    public func scrollingChanged(_ scrolling: Bool) {
        guard scrolling != self.isScrolling else {
            return
        }
        self.isScrolling = scrolling
        if self.policy == .snapshotWhileScrolling {
            self.swapForScrolling(scrolling)
        }
        if !scrolling {
            self.applyWindow()
        }
    }

    private func swapForScrolling(_ scrolling: Bool) {
        for entry in self.entries.values {
            guard let tile = entry.tile, entry.page != nil, !entry.spec.interactive, entry.snapshot != nil else {
                continue
            }
            if scrolling {
                tile.showSnapshot(entry.snapshot, animated: false)
                tile.setLiveHidden(true)
            } else {
                tile.setLiveHidden(false)
                if entry.ready != nil {
                    tile.revealLive(animated: true)
                }
            }
        }
        if !scrolling {
            // Pages that became ready meanwhile, or changed: refresh their snapshots.
            for entry in self.entries.values where entry.page != nil && entry.ready != nil && entry.tile != nil {
                self.scheduleSnapshot(entry, delay: 0.3)
            }
        }
    }

    // MARK: Changes

    private func scheduleReload(_ entry: Entry) {
        entry.reloadWork?.cancel()
        let key = entry.key
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let entry = self.entries[key], let page = entry.page else { return }
                entry.ready = nil
                entry.loadStarted = Date()
                entry.tile?.showSnapshot(entry.snapshot, animated: false)
                self.count("reloads")
                page.reloadToHead()
            }
        }
        entry.reloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// A new head of the app: its widgets reload behind their snapshots (120 ms debounce, as the app screen).
    func headDidChange(_ app: String) {
        for entry in self.entries.values where entry.key.app == app {
            if entry.page != nil {
                if entry.page?.pinned?.version != self.manager?.app(app)?.headVersion {
                    self.scheduleReload(entry)
                }
            } else {
                entry.stale = true
            }
        }
        self.applyWindow()
    }

    /// A live Hub card's run of this widget changed what it caches (docs/relay-hub-live.md §5): a ready page
    /// refreshes (`onRefresh` or a reload, behind its snapshot), any other renders again when it shows.
    public func sourceDidRefresh(app: String, widget: String) {
        for entry in self.entries.values where entry.key.app == app && entry.key.widget == widget {
            if entry.page != nil, entry.ready != nil {
                self.refresh(entry)
            } else {
                entry.stale = true
            }
        }
        self.applyWindow()
    }

    /// New data: a page that listens gets `relay:data`, any other reloads; the snapshot follows.
    func dataDidChange(_ app: String) {
        for entry in self.entries.values where entry.key.app == app {
            if let page = entry.page, entry.ready != nil {
                page.deliverDataToWidget()
                self.scheduleSnapshot(entry, delay: 0.8)
            } else {
                entry.stale = true
            }
        }
        self.applyWindow()
    }

    /// Refreshes a ready page (`relay.widget.onRefresh`, or a reload for a page without one) behind its snapshot, as
    /// every reload happens: while it draws again the page may be empty or half drawn ("waiting for data", a bar
    /// growing from nothing), for as long as its data takes. The page shows again when it has settled; if the
    /// refresh changed nothing, nothing shows. Only a page whose snapshot is its picture now is covered: any other
    /// snapshot would itself be a visible change.
    ///
    /// A page that is out of the window (its tile shows the snapshot, `tabWillLeaveWindow`) refreshes when it is back
    /// in its tile: a page that comes back into the window in the middle of a reload cannot draw, and WebKit waits
    /// its full 250 ms for it on the main thread.
    private func refresh(_ entry: Entry) {
        guard let page = entry.page, entry.ready != nil else {
            return
        }
        guard page.webView.window != nil else {
            entry.refreshPending = true
            return
        }
        entry.refreshPending = false
        if let tile = entry.tile, tile.liveShown, entry.snapshotFresh, entry.snapshot != nil {
            tile.showSnapshot(entry.snapshot, animated: false)
        }
        let key = entry.key
        page.refreshWidget { [weak self] outcome in
            guard let self, let entry = self.entries[key], entry.page === page else {
                return
            }
            if outcome == "reload" {
                // `pageReady` shows the page when it has loaded and settled.
                entry.landed = false
                entry.ready = nil
                entry.loadStarted = Date()
                entry.snapshotFresh = false
                entry.revealGeneration += 1
                entry.tile?.showSnapshot(entry.snapshot, animated: false)
                self.count("reloads")
            } else {
                entry.snapshotFresh = false
                if let tile = entry.tile, !tile.liveShown {
                    self.revealWhenSettled(entry)
                } else {
                    self.scheduleSnapshot(entry, delay: 0.3)
                }
            }
        }
    }

    /// The app's morph lands on this widget's tile: the picture that flies, and the tile shows the same one (its
    /// snapshot over the page) until the app's close has refreshed the widget, so the hand-over from the picture to
    /// the tile changes no pixel. Nil when the widget has no snapshot in the current theme (the glass then flies
    /// alone and the tile shows its page).
    public func landingPicture(_ key: Key) -> UIImage? {
        guard let entry = self.entries[key], let snapshot = entry.snapshot, entry.snapshotTheme == self.theme.name else {
            return nil
        }
        if let tile = entry.tile {
            entry.revealGeneration += 1
            tile.showSnapshot(snapshot, animated: false)
            entry.landed = true
        }
        return snapshot
    }

    /// The app was closed (it may have changed its storage): its widgets refresh.
    func appClosed(_ app: String) {
        for entry in self.entries.values where entry.key.app == app {
            if entry.page != nil, entry.ready != nil {
                self.refresh(entry)
            } else {
                // A page still loading shows itself when it is ready (`pageReady`); without a page the snapshot is
                // what the tile shows anyway.
                entry.landed = false
                entry.stale = true
            }
        }
        self.applyWindow()
    }

    /// The tab's view is leaving the window (a screen covers it, another tab shows): the tiles whose snapshot is
    /// their page's picture show it, and their pages leave the tiles, so they do not come back into the window with
    /// the tab's view (see the type's comment). Any other tile keeps its page.
    func tabWillLeaveWindow() {
        self.pagesAway = true
        for entry in self.entries.values {
            guard let tile = entry.tile, let page = entry.page, entry.ready != nil, entry.snapshotFresh, entry.snapshot != nil, page.webView.superview === tile.webContainer else {
                continue
            }
            entry.revealGeneration += 1
            tile.showSnapshot(entry.snapshot, animated: false)
            page.webView.removeFromSuperview()
            entry.parked = true
        }
    }

    /// The tab is the screen again: its pages come back (`bringPagesBack`), and widgets last loaded over a minute
    /// ago refresh (a "today" that rolled over).
    func tabAppeared() {
        let now = Date()
        for entry in self.entries.values {
            if entry.page != nil, let ready = entry.ready, now.timeIntervalSince(ready.at) > 60.0 {
                self.refresh(entry)
            }
        }
        self.bringPagesBack()
    }

    /// The tab is the screen and its view is in the window (asked for when either becomes true): the pages go back
    /// into their tiles, and each shows when it has settled. One page a turn of the run loop, starting on the next
    /// one: a page that comes back into a window may make WebKit wait for its process, which must not add up, nor
    /// fall into the frame the tab itself comes back.
    func bringPagesBack() {
        guard self.tabVisible, !self.bringingPagesBack else {
            return
        }
        self.bringingPagesBack = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let inWindow = self.entries.values.filter { $0.tile?.window != nil }
            guard self.tabVisible, !inWindow.isEmpty || !self.entries.values.contains(where: { $0.tile != nil }) else {
                // The view is not in the window yet: asked again when it is.
                self.bringingPagesBack = false
                return
            }
            self.pagesAway = false
            self.runOffscreen()
            // What was due while the tab was away, for the pages that stayed in their tiles: a refresh (the app was
            // closed), a snapshot (a theme change, new data). The pages that come back get theirs in `bringBack`.
            for entry in inWindow where entry.ready != nil && self.isOnScreen(entry) {
                if entry.refreshPending {
                    self.refresh(entry)
                } else if entry.snapshotPending {
                    self.scheduleSnapshot(entry, delay: 0.3)
                }
            }
            // A tile a morph landed on first: its widget is the one the person looks at.
            let keys = inWindow.filter { $0.page != nil && ($0.parked || $0.tile?.liveShown == false) }
                .sorted { ($0.landed ? 0 : 1, $0.key.description) < ($1.landed ? 0 : 1, $1.key.description) }.map(\.key)
            self.bringBack(keys, at: 0)
        }
    }

    private func bringBack(_ keys: [Key], at index: Int) {
        guard index < keys.count, self.tabVisible, !self.pagesAway else {
            self.bringingPagesBack = false
            return
        }
        let key = keys[index]
        let started = CACurrentMediaTime()
        if let entry = self.entries[key], let tile = entry.tile, tile.window != nil, let page = entry.page {
            entry.parked = false
            tile.adopt(page.webView)
        }
        // The next turn: the page is in the window, and WebKit has had its wait.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let ms = Int((CACurrentMediaTime() - started) * 1000.0)
            if ms > 50 {
                self.count("slowPageReturns")
                self.note("\(key): back in its tile, the turn took \(ms) ms")
            }
            if let entry = self.entries[key], let tile = entry.tile, let page = entry.page, page.webView.superview === tile.webContainer {
                if entry.refreshPending {
                    // The refresh shows the page when it has drawn again.
                    self.refresh(entry)
                } else if entry.ready != nil, !tile.liveShown {
                    self.revealWhenSettled(entry)
                }
                if entry.snapshotPending {
                    self.scheduleSnapshot(entry, delay: 0.1)
                }
            }
            self.bringBack(keys, at: index + 1)
        }
    }

    public func setTheme(_ theme: RelayWidgetTheme) {
        guard theme != self.theme else {
            return
        }
        self.theme = theme
        for entry in self.entries.values {
            entry.page?.updateWidgetTheme(theme)
            self.loadSnapshot(entry)
            if entry.snapshot == nil {
                entry.stale = true
            }
            if entry.page != nil, entry.ready != nil {
                self.scheduleSnapshot(entry, delay: 0.3)
            }
            if let tile = entry.tile {
                if let snapshot = entry.snapshot {
                    tile.updateSnapshot(snapshot)
                } else if let page = entry.page, entry.ready != nil, !tile.liveShown, self.showsLive(entry) {
                    // The tile shows the other theme's picture and there is none in this one: its page instead,
                    // which has the theme already (a parked page goes back into its tile for it).
                    entry.parked = false
                    entry.landed = false
                    entry.revealGeneration += 1
                    tile.adopt(page.webView)
                    tile.revealLive(animated: false)
                }
            }
        }
        self.applyWindow()
    }

    /// The app or a widget went away: pages, tiles and snapshots.
    func forget(app: String, widget: String? = nil) {
        for (key, entry) in self.entries where key.app == app && (widget == nil || key.widget == widget) {
            self.teardown(entry)
            entry.tile?.clear()
            self.entries[key] = nil
        }
        if widget == nil {
            // On the queue that writes them, so a snapshot still being written does not come back.
            let folder = self.directory.appendingPathComponent(app, isDirectory: true).appendingPathComponent("widgets", isDirectory: true)
            RelayWidgetHost.diskQueue.async {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    /// Everything off (the benchmark resets between runs).
    func tearDownAll() {
        for entry in self.entries.values {
            self.teardown(entry)
        }
        self.window = []
    }

    /// The tiles on screen and how many of them show their widget (live and ready, or a snapshot where no page is
    /// wanted): the benchmark waits for them to settle before it measures.
    func displayedSettled() -> (displayed: Int, settled: Int, live: Int, pages: Int) {
        let shown = self.entries.values.filter { $0.tile != nil }
        let settled = shown.filter { $0.ready != nil || ($0.page == nil && $0.snapshot != nil) }
        let live = self.entries.values.filter { $0.page != nil && self.window.contains($0.key) }.count
        return (shown.count, settled.count, live, self.liveCount)
    }

    /// The widget's current snapshot, for the morph's first frame.
    /// Only a picture of the current theme (the launcher's peek showed a dark picture in light, 2026-12-06).
    public func snapshot(_ key: Key) -> UIImage? {
        guard let entry = self.entries[key], entry.snapshotTheme == self.theme.name else {
            return nil
        }
        return entry.snapshot
    }

    /// The widget's snapshot only when it is of the app's current head and data. `snapshot` may be older (a tile shows
    /// its last picture while its page reloads after a push); surfaces that only show pictures (the Apps drawer, the
    /// launcher's peek) take this one and judge anything older stale, so they render it again. 2026-12-07: the drawer
    /// showed the DHL and Roveband widgets of the version before `relay_app_push` until Relay was relaunched.
    public func currentSnapshot(_ key: Key) -> UIImage? {
        guard let entry = self.entries[key], entry.snapshotTheme == self.theme.name, let image = entry.snapshot, let meta = entry.snapshotMeta else {
            return nil
        }
        let app = self.manager?.app(key.app)
        // Also too old a picture (a widget may change with time alone: the owner's watch, 19:05 at 21:00).
        if RelayWidgetHost.isStale(version: meta.version, dataEtag: meta.dataEtag, headVersion: app?.headVersion, appDataEtag: app?.dataEtag, takenAtMs: meta.takenAt) {
            return nil
        }
        return image
    }

    func liveWebView(_ key: Key) -> WKWebView? {
        guard let entry = self.entries[key], entry.ready != nil else {
            return nil
        }
        return entry.page?.webView
    }

    public func evaluate(_ key: Key, code: String) async throws -> Any? {
        guard let page = self.entries[key]?.page else {
            throw NSError(domain: "RelayWidgetHost", code: 1, userInfo: [NSLocalizedDescriptionKey: "no live page for \(key)"])
        }
        return try await page.webView.callAsyncJavaScript(code, arguments: [:], in: nil, contentWorld: .page)
    }

    // MARK: The live state (the agent's `app_log … live: true`)

    /// What the person sees of each of `app`'s tiles right now, for its bot (docs/relay-agent-browser.md, "Debugging
    /// an app's data refresh"): whether the tile is on screen, live or a picture (and how old the picture is), the live
    /// page's rendered text, its last errors and console lines. Only the app's own tiles, never the rest of the screen.
    /// A picture of one tile (the first on screen, else the first) when `picture` is set: the live page's own view, or
    /// the picture the tile shows. Nothing runs or reloads to answer.
    public func liveState(app: String, picture: Bool) async -> (tiles: [[String: Any]], jpeg: Data?) {
        let app = app.lowercased()
        let entries = self.entries.values.filter { $0.key.app == app }.sorted { a, b in
            let aOn = a.tile?.window != nil, bOn = b.tile?.window != nil
            return aOn != bOn ? aOn : a.key.description < b.key.description
        }
        var tiles: [[String: Any]] = []
        var jpeg: Data?
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        for entry in entries {
            let onScreen = entry.tile?.window != nil
            let live = entry.page != nil && entry.ready != nil && onScreen && (entry.tile?.liveShown ?? false)
            var item: [String: Any] = ["widget": entry.key.widget, "size": entry.key.size.rawValue, "on_screen": onScreen,
                                       "shows": live ? "live" : (entry.snapshot != nil ? "picture" : "nothing")]
            if let meta = entry.snapshotMeta {
                item["picture_taken_ago_s"] = max(0, Int((now - meta.takenAt) / 1000))
                item["picture_version"] = meta.version
            }
            if entry.stale {
                item["picture_stale"] = true
            }
            if let page = entry.page {
                item["version"] = page.pinned?.version ?? ""
                item["ready"] = entry.ready?.how ?? "not ready"
                let lines = page.console
                item["errors"] = Array(lines.filter { RelayAppPage.isErrorLine($0) }.suffix(10))
                item["console"] = Array(lines.suffix(12))
                if entry.ready != nil {
                    let text = try? await page.webView.callAsyncJavaScript("return (document.body && document.body.innerText) || ''", arguments: [:], in: nil, contentWorld: .page)
                    item["text"] = String(((text as? String) ?? "").prefix(2000))
                }
            } else {
                item["page"] = "none (the tile shows its last picture; its code is not running)"
            }
            if picture, jpeg == nil {
                var image: UIImage?
                if live, let webView = entry.page?.webView {
                    // Where it sits, without moving it: the person's tile keeps showing it.
                    let configuration = WKSnapshotConfiguration()
                    configuration.afterScreenUpdates = false
                    image = try? await webView.takeSnapshot(configuration: configuration)
                }
                image = image ?? entry.snapshot
                if let image, let data = RelayWidgetHost.opaque(image, dark: self.theme.isDark).jpegData(compressionQuality: 0.8) {
                    jpeg = data
                    item["picture"] = live ? "the live page" : "the picture the tile shows"
                }
            }
            tiles.append(item)
        }
        return (tiles, jpeg)
    }

    /// A transparent tile picture over the tab's glass tone, so a JPEG does not turn its background black.
    static func opaque(_ image: UIImage, dark: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).image { context in
            (dark ? UIColor(white: 0.12, alpha: 1.0) : UIColor(white: 0.94, alpha: 1.0)).setFill()
            context.fill(CGRect(origin: .zero, size: image.size))
            image.draw(at: .zero)
        }
    }

    /// DEBUG: ends the widget's web content process (WebKit's own test hook), to check the snapshot stays.
    public func killProcess(_ key: Key) -> Bool {
        guard let webView = self.entries[key]?.page?.webView else {
            return false
        }
        let selector = NSSelectorFromString("_killWebContentProcess")
        guard webView.responds(to: selector) else {
            return false
        }
        webView.perform(selector)
        return true
    }

    // MARK: Load reports (the agent's push)

    /// The report of each widget the app declares, at its placed size (or its default): rendered by the tab's live
    /// tile when there is one (its snapshot is taken again then), else once in an off-screen page in the holder,
    /// from which no snapshot is kept (`isOnScreen`).
    public func report(app: String, version: String?, placed: [String: (RelayWidgetSize, Bool)], specs: [RelayWidgetSpec], sizeFor: (RelayWidgetSize) -> CGSize, timeout: TimeInterval) async -> [[String: Any]] {
        // All pages start at once (each its own web process), then the report waits for them together.
        var jobs: [(spec: RelayWidgetSpec, size: RelayWidgetSize, key: Key, entry: Entry, rendered: String)] = []
        let started = Date()
        for spec in specs {
            let size = placed[spec.id]?.0 ?? spec.defaultSize
            let key = Key(app: app, widget: spec.id, size: size)
            let entry = self.entry(key, spec: spec, size: sizeFor(size))
            if entry.page == nil {
                self.ensurePage(entry)
            } else if let version, entry.page?.pinned?.version != version {
                self.scheduleReload(entry)
            }
            var rendered = "tile"
            if entry.tile?.window == nil {
                rendered = "offscreen"
                // A tile of a tab that is not on screen (the person is in a chat) holds its web view outside the
                // window, where WebKit throttles frames and timers and the page never gets ready: render it in the
                // holder, then give it back to its tile (found by campaign 14: "not ready within 4000 ms").
                if let page = entry.page, page.webView.window == nil {
                    self.hostHolder()
                    self.holder.addSubview(page.webView)
                }
            }
            jobs.append((spec, size, key, entry, rendered))
        }
        var out: [[String: Any]] = []
        for job in jobs {
            let entry = job.entry
            let spec = job.spec
            await self.waitReady(entry, version: version, until: started.addingTimeInterval(timeout))
            var item: [String: Any] = ["id": spec.id, "name": spec.name, "size": job.size.rawValue, "sizes": spec.sizes.map(\.rawValue), "interactive": spec.interactive, "shown_in_tab": placed[spec.id]?.1 ?? false, "rendered_by": job.rendered]
            if !spec.opensApp {
                // A widget-only app's widget, or `"opens": false`: a tap opens nothing.
                item["opens"] = false
            }
            if let page = entry.page, let ready = entry.ready {
                item["rendered"] = true
                item["version"] = page.pinned?.version ?? ""
                item["ready"] = ready.how
                item["ready_ms"] = ready.ms
                item["overflow"] = ["x": ready.overflowX, "y": ready.overflowY, "viewport": [Int(ready.viewport.width), Int(ready.viewport.height)], "content": [Int(ready.content.width), Int(ready.content.height)]]
                item["background"] = RelayWidgetHost.describeBackground(ready.background, html: ready.htmlBackground)
                let lines = page.console
                item["errors"] = lines.filter { RelayAppPage.isErrorLine($0) }.suffix(10).map { $0 }
                item["console"] = Array(lines.suffix(12))
                await self.writeSnapshot(entry, settleTimeout: 1.0)
            } else {
                item["rendered"] = false
                item["reason"] = entry.page == nil ? "the app's version is not on the device" : "not ready within \(Int(timeout * 1000)) ms"
                if let page = entry.page {
                    item["console"] = Array(page.console.suffix(12))
                    item["errors"] = page.console.filter { RelayAppPage.isErrorLine($0) }.suffix(10).map { $0 }
                }
            }
            out.append(item)
        }
        for job in jobs where job.rendered == "offscreen" {
            let entry = job.entry
            if let tile = entry.tile, let page = entry.page {
                if self.pagesAway, entry.snapshotFresh, entry.snapshot != nil {
                    // The tab is still out of the window: its tile keeps the picture (`tabWillLeaveWindow`).
                    tile.showSnapshot(entry.snapshot, animated: false)
                    page.webView.removeFromSuperview()
                    entry.parked = true
                } else {
                    entry.parked = false
                    tile.adopt(page.webView)
                }
            } else if !self.window.contains(job.key) {
                self.teardown(entry)
            }
        }
        return out
    }

    private func waitReady(_ entry: Entry, version: String?, until deadline: Date) async {
        while Date() < deadline {
            let reloadPending = entry.reloadWork.map { !$0.isCancelled } ?? false
            if entry.ready != nil, !reloadPending, version == nil || entry.page?.pinned?.version == version {
                return
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    static func describeBackground(_ body: String, html: String) -> String {
        func opaque(_ css: String) -> Bool {
            let value = css.replacingOccurrences(of: " ", with: "")
            if value.isEmpty || value == "transparent" || value.hasSuffix(",0)") {
                return false
            }
            if value.hasPrefix("rgba(") {
                let alpha = Double(value.dropLast().split(separator: ",").last ?? "0") ?? 0.0
                return alpha >= 0.95
            }
            return value.hasPrefix("rgb(")
        }
        if opaque(body) || opaque(html) {
            return "opaque (\(opaque(body) ? body : html)): the glass behind is hidden; make html and body transparent"
        }
        return "transparent"
    }

    /// Renders the app's widgets in light and dark at their sizes, each on a backdrop with a glass-like card and its
    /// label, into one JPEG (the `screenshot` of a push's report).
    public func contactSheet(app: String, specs: [RelayWidgetSpec], placed: [String: (RelayWidgetSize, Bool)], sizeFor: (RelayWidgetSize) -> CGSize, themes: [RelayWidgetTheme]) async -> Data? {
        guard let manager = self.manager, !specs.isEmpty else {
            return nil
        }
        struct Shot {
            var spec: RelayWidgetSpec
            var size: RelayWidgetSize
            var dark: Bool
            var image: UIImage?
        }
        var shots: [Shot] = []
        for spec in specs {
            let size = placed[spec.id]?.0 ?? spec.defaultSize
            let frame = CGRect(origin: .zero, size: sizeFor(size))
            for theme in themes {
                let page = RelayAppPage(manager: manager, appId: app, purpose: .widget(spec, size), widgetTheme: theme, frame: frame)
                var readyFired = false
                page.onWidgetReady = { _ in readyFired = true }
                self.hostHolder()
                self.holder.addSubview(page.webView)
                page.load()
                let deadline = Date().addingTimeInterval(5.0)
                while !readyFired && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                let configuration = WKSnapshotConfiguration()
                configuration.afterScreenUpdates = true
                let image: UIImage? = await withCheckedContinuation { continuation in
                    page.webView.takeSnapshot(with: configuration) { image, _ in
                        continuation.resume(returning: image)
                    }
                }
                page.webView.removeFromSuperview()
                shots.append(Shot(spec: spec, size: size, dark: theme.isDark, image: image))
            }
        }
        let pad: CGFloat = 16.0
        let columnWidth = (shots.map { sizeFor($0.size).width }.max() ?? 171.0) + pad * 2.0
        var rowHeights: [CGFloat] = []
        for spec in specs {
            let size = placed[spec.id]?.0 ?? spec.defaultSize
            rowHeights.append(sizeFor(size).height + 30.0 + pad)
        }
        let canvas = CGSize(width: columnWidth * CGFloat(themes.count), height: rowHeights.reduce(pad + 24.0, +))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2.0
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: canvas, format: format).image { context in
            for (column, theme) in themes.enumerated() {
                let rect = CGRect(x: CGFloat(column) * columnWidth, y: 0.0, width: columnWidth, height: canvas.height)
                let colors = theme.isDark ? [UIColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1.0), UIColor(red: 0.20, green: 0.10, blue: 0.24, alpha: 1.0)] : [UIColor(red: 0.86, green: 0.92, blue: 1.0, alpha: 1.0), UIColor(red: 0.98, green: 0.88, blue: 0.93, alpha: 1.0)]
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: [0.0, 1.0]) {
                    context.cgContext.saveGState()
                    context.cgContext.clip(to: rect)
                    context.cgContext.drawLinearGradient(gradient, start: rect.origin, end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
                    context.cgContext.restoreGState()
                }
                let title = theme.isDark ? "Dark" : "Light"
                (title as NSString).draw(at: CGPoint(x: rect.minX + pad, y: 6.0), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 13.0), .foregroundColor: theme.isDark ? UIColor.white : UIColor.black])
                var y = pad + 24.0
                for (index, spec) in specs.enumerated() {
                    let size = placed[spec.id]?.0 ?? spec.defaultSize
                    let glass = CGRect(origin: CGPoint(x: rect.minX + pad, y: y), size: sizeFor(size))
                    let path = UIBezierPath(roundedRect: glass, cornerRadius: RelayAppsGridMetrics.cornerRadius(size))
                    (theme.isDark ? UIColor(white: 1.0, alpha: 0.10) : UIColor(white: 1.0, alpha: 0.55)).setFill()
                    path.fill()
                    (theme.isDark ? UIColor(white: 1.0, alpha: 0.18) : UIColor(white: 0.0, alpha: 0.08)).setStroke()
                    path.lineWidth = 0.5
                    path.stroke()
                    if let shot = shots.first(where: { $0.spec.id == spec.id && $0.dark == theme.isDark })?.image {
                        context.cgContext.saveGState()
                        path.addClip()
                        shot.draw(in: glass)
                        context.cgContext.restoreGState()
                    }
                    let label = "\(spec.name) · \(size.rawValue.uppercased())\(spec.interactive ? " · interactive" : "")"
                    (label as NSString).draw(at: CGPoint(x: glass.minX, y: glass.maxY + 6.0), withAttributes: [.font: UIFont.systemFont(ofSize: 12.0, weight: .medium), .foregroundColor: theme.isDark ? UIColor(white: 0.85, alpha: 1.0) : UIColor(white: 0.2, alpha: 1.0)])
                    y += rowHeights[index]
                }
            }
        }
        return image.jpegData(compressionQuality: 0.82)
    }

    // MARK: Debug

    public func debugState() -> [String: Any] {
        let fm = FileManager.default
        return [
            "policy": self.policy.rawValue,
            "theme": self.theme.name,
            "liveLimit": self.liveLimit,
            "promoted": self.promoted?.description ?? "",
            "offscreenQueue": self.offscreenQueue.map(\.description),
            "tabVisible": self.tabVisible,
            "pagesAway": self.pagesAway,
            "tilesInWindow": self.entries.values.filter { $0.tile?.window != nil }.count,
            "scrolling": self.isScrolling,
            "window": self.window.map(\.description),
            "live": self.entries.values.filter { $0.page != nil && self.window.contains($0.key) }.map(\.key.description).sorted(),
            "lru": self.entries.values.filter { $0.page != nil && !self.window.contains($0.key) }.map(\.key.description).sorted(),
            "entries": self.entries.values.sorted { $0.key.description < $1.key.description }.map { entry -> [String: Any] in
                let base = self.snapshotBase(entry.key, theme: self.theme.name)
                var item: [String: Any] = [
                    "key": entry.key.description,
                    "live": entry.page != nil,
                    "ready": entry.ready?.how ?? "",
                    "readyMs": entry.ready?.ms ?? -1,
                    "version": entry.page?.pinned?.version ?? "",
                    "tile": entry.tile != nil,
                    "liveShown": entry.tile?.liveShown ?? false,
                    "parked": entry.parked,
                    "snapshotFresh": entry.snapshotFresh,
                    "pageIn": entry.page.map { $0.webView.superview == nil ? "nothing" : ($0.webView.superview === self.holder ? "holder" : "tile") } ?? "",
                    "pageInWindow": entry.page?.webView.window != nil,
                    "snapshot": entry.snapshot != nil,
                    "snapshotOnDisk": fm.fileExists(atPath: base.appendingPathExtension("png").path),
                    "snapshotVersion": entry.snapshotMeta?.version ?? "",
                    "stale": entry.stale,
                    "size": [Int(entry.size.width), Int(entry.size.height)],
                    "interactive": entry.spec.interactive
                ]
                if let ready = entry.ready {
                    item["overflow"] = ["x": ready.overflowX, "y": ready.overflowY, "content": [Int(ready.content.width), Int(ready.content.height)]]
                    item["background"] = RelayWidgetHost.describeBackground(ready.background, html: ready.htmlBackground)
                }
                if let page = entry.page {
                    item["console"] = Array(page.console.suffix(8))
                }
                return item
            },
            "stats": self.stats,
            "log": Array(self.log.suffix(40))
        ]
    }
}
