import Foundation
import UIKit
import WebKit

/// The Apps drawer's live widgets (docs/relay-apps-drawer.md, "Interactive widgets"). The drawer shows
/// pictures, but a picture has no controls: an interactive widget's button did nothing there while it worked on the
/// Apps tab (the owner's phone-price `dns-cart`, `"opens": false`, 2026-12-07: the tap reached only the tile, which
/// opens nothing). So each interactive web widget the drawer shows gets a page of the drawer's own once the sheet
/// settles (never during its opening move): the tab's `RelayWidgetHost` pages stay where they are. The tile shows its
/// picture until the page is ready and settled, then the page, which takes the taps (`relay.agent.task`, its
/// confirmation, `relay.widget.*` all as on the tab). At most `maxLive`; all go when the drawer closes.
///
/// Since 2026-12-21 every web widget the drawer shows may get a page, not only the interactive ones: a picture is a
/// moment, and a widget that changes with time alone (the owner's single-hand watch: 19:05 in the drawer at 21:00,
/// while the same widget opened read 21:00) needs no new head or data to be wrong. Interactive ones come first; a
/// page of a widget that is not interactive takes no touches (a tap on its tile opens it, as on its picture).
@MainActor
final class RelayAppsDrawerLiveWidgets {
    nonisolated static let maxLive = 4
    /// The tiles on screen at once can be more than `maxLive` (a full drawer of S squares): each of them gets a page,
    /// up to this many (a full drawer on an iPhone Air shows 9 tiles, partly), so none on screen stands still in time.
    nonisolated static let maxOnScreen = 10

    nonisolated static func limit(onScreen: Int) -> Int {
        return max(RelayAppsDrawerLiveWidgets.maxLive, min(onScreen, RelayAppsDrawerLiveWidgets.maxOnScreen))
    }

    /// A tile the drawer shows: its key, and whether it is interactive and drawn by a web page (not Telegram's
    /// renderer, whose widgets the drawer shows as pictures).
    struct Candidate: Equatable {
        var key: RelayWidgetHost.Key
        var interactive: Bool
        var web: Bool
    }

    /// The keys that get a live page: the web widgets, the first `limit`; a `promoted` one (touched while it showed
    /// its picture, as the tab's `promote`) first, then `onScreen` (the tiles the list shows now), then the rest in the
    /// drawer's order; within each, interactive ones before the others (a picture of them does nothing at a tap).
    nonisolated static func liveKeys(_ shown: [Candidate], promoted: RelayWidgetHost.Key? = nil, onScreen: Set<RelayWidgetHost.Key> = [], limit: Int = RelayAppsDrawerLiveWidgets.maxLive) -> [RelayWidgetHost.Key] {
        var keys: [RelayWidgetHost.Key] = []
        let rest = shown.filter { $0.key != promoted }
        let visible = rest.filter { onScreen.contains($0.key) }
        let hidden = rest.filter { !onScreen.contains($0.key) }
        let interactiveFirst: ([Candidate]) -> [Candidate] = { list in
            return list.filter { $0.interactive } + list.filter { !$0.interactive }
        }
        let ordered = shown.filter { $0.key == promoted } + interactiveFirst(visible) + interactiveFirst(hidden)
        for candidate in ordered where candidate.web && !keys.contains(candidate.key) {
            guard keys.count < limit else { break }
            keys.append(candidate.key)
        }
        return keys
    }

    final class Entry {
        let key: RelayWidgetHost.Key
        let spec: RelayWidgetSpec
        let page: RelayAppPage
        /// The page said it is ready (`relay.widget.ready()` or the automatic ready).
        var ready = false
        /// Ready and settled: the tile shows the page.
        var shown = false
        var dataEtag: String?
        var headVersion: String?
        /// The page as it was, over it while it refreshes (`appClosed`).
        var still: UIView?

        init(key: RelayWidgetHost.Key, spec: RelayWidgetSpec, page: RelayAppPage) {
            self.key = key
            self.spec = spec
            self.page = page
        }
    }

    private weak var manager: RelayAppsManager?
    private(set) var entries: [RelayWidgetHost.Key: Entry] = [:]
    private var observer: Int?
    /// The page is ready and settled: its tile shows it now.
    var onShown: ((RelayWidgetHost.Key) -> Void)?
    /// The page asked to open its app (a tap outside its controls, a link, `relay.widget.open`).
    var onOpen: ((RelayWidgetHost.Key, String) -> Void)?
    /// A shown page opens a link out of its app (a link, `relay.openLink`; docs/relay-inline-widgets.md, "Links").
    var onLink: ((RelayWidgetHost.Key, String) -> Void)?
    private(set) var log: [String] = []

    init(manager: RelayAppsManager) {
        self.manager = manager
    }

    private func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime, .withFractionalSeconds])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 30 {
            self.log.removeFirst(self.log.count - 30)
        }
    }

    func entry(_ key: RelayWidgetHost.Key) -> Entry? {
        return self.entries[key]
    }

    /// The pages for these keys (made when missing, in `holder` until a tile adopts them); any other page goes.
    func update(_ wanted: [(key: RelayWidgetHost.Key, spec: RelayWidgetSpec, size: CGSize)], holder: UIView) {
        let keys = Set(wanted.map(\.key))
        for (key, entry) in self.entries where !keys.contains(key) || entry.spec != wanted.first(where: { $0.key == key })?.spec {
            self.drop(entry)
        }
        guard let manager = self.manager else { return }
        if self.observer == nil, !wanted.isEmpty {
            // Registered with the first page (a drawer that never settles registers nothing), gone in `tearDownAll`.
            self.observer = manager.addObserver { [weak self] in
                self?.managerChanged()
            }
        }
        for item in wanted where self.entries[item.key] == nil {
            guard manager.headSnapshot(item.key.app) != nil else { continue }
            let page = RelayAppPage(manager: manager, appId: item.key.app, purpose: .widget(item.spec, item.key.size), widgetTheme: manager.widgets.theme, frame: CGRect(origin: .zero, size: item.size))
            let entry = Entry(key: item.key, spec: item.spec, page: page)
            entry.dataEtag = manager.data(item.key.app)?.etag
            entry.headVersion = manager.app(item.key.app)?.headVersion
            let key = item.key
            page.onWidgetReady = { [weak self] _ in
                self?.pageReady(key)
            }
            page.onWidgetOpen = { [weak self] path in
                guard let self else { return }
                self.noteUsed(key, .tap)
                self.onOpen?(key, path)
            }
            page.openLink = { [weak self] url in
                // The page saw the person's tap (`RelayAppPage.leaveApp`); one still loading or parked opens nothing.
                guard let self, let entry = self.entries[key] else { return }
                guard entry.shown else {
                    entry.page.noteLinkNotOpened(url, .offScreen)
                    return
                }
                self.noteUsed(key, .tap)
                self.onLink?(key, url)
            }
            page.onWidgetUsed = { [weak self] in
                self?.used(key)
            }
            page.onProcessTerminated = { [weak self] in
                guard let self, let entry = self.entries[key] else { return }
                self.note("\(key): web process ended")
                entry.ready = false
                entry.shown = false
                self.onShown?(key)
            }
            self.entries[key] = entry
            // A widget that is not interactive is looked at: its tile takes the taps (it opens, as on its picture).
            page.webView.isUserInteractionEnabled = item.spec.interactive
            holder.addSubview(page.webView)
            page.load()
            self.note("\(key): page made (\(self.entries.count) live)")
        }
    }

    private func pageReady(_ key: RelayWidgetHost.Key) {
        guard let entry = self.entries[key], !entry.ready else { return }
        entry.ready = true
        let page = entry.page
        Task { @MainActor [weak self] in
            // As the tab: the page takes the picture's place when it has drawn (at most 2.5 s).
            _ = await page.widgetSettled(timeout: 2.5)
            guard let self, let entry = self.entries[key], entry.page === page, entry.ready else { return }
            entry.shown = true
            self.uncover(entry)
            self.note("\(key): shown")
            self.onShown?(key)
        }
    }

    /// The person used the widget's control: as the tab counts it (the browsing context's "used the app",
    /// relevance's engagement, the drawer's recents; a widget-only app's NEW badge goes).
    private func used(_ key: RelayWidgetHost.Key) {
        guard let manager = self.manager else { return }
        self.noteUsed(key, .action)
        manager.onWidgetUsed?(key.app)
        RelayAppsRecents.recents(for: manager).noteWidget(app: key.app, widget: key.widget)
        if !manager.hasPage(key.app) {
            manager.markSeen(key.app)
        }
    }

    private func noteUsed(_ key: RelayWidgetHost.Key, _ use: RelevanceEngagement.Use) {
        guard let manager = self.manager else { return }
        RelayAppsRelevance.existing(account: manager.account)?.noteUsed(app: key.app, widget: key.widget, use)
    }

    /// The bot pushed data while the drawer is up: a listening page gets `relay:data` (or reloads), as on the tab; a
    /// new version of the app reloads the page.
    private func managerChanged() {
        guard let manager = self.manager else { return }
        for entry in self.entries.values where entry.ready {
            let head = manager.app(entry.key.app)?.headVersion
            if head != entry.headVersion {
                entry.headVersion = head
                entry.dataEtag = manager.data(entry.key.app)?.etag
                entry.page.reloadToHead()
                continue
            }
            let etag = manager.data(entry.key.app)?.etag
            if etag != entry.dataEtag {
                entry.dataEtag = etag
                entry.page.deliverDataToWidget()
            }
        }
    }

    /// The app's card closed over the drawer: the app may have changed what its widgets read (its storage), so its live
    /// pages refresh, as the tab's do (`RelayWidgetHost.appClosed`): `relay.widget.onRefresh`, or a reload, under a
    /// still of the page until it has drawn again (rc-4 APPS-002: the card counted to 5, its tile stayed at 4).
    func appClosed(_ app: String) {
        for entry in self.entries.values where entry.key.app == app && entry.ready {
            let key = entry.key
            let page = entry.page
            self.uncover(entry)
            if entry.shown, page.webView.window != nil, let still = page.webView.snapshotView(afterScreenUpdates: false) {
                still.frame = page.webView.bounds
                still.isUserInteractionEnabled = false
                page.webView.addSubview(still)
                entry.still = still
            }
            page.refreshWidget { [weak self] outcome in
                guard let self, let entry = self.entries[key], entry.page === page else { return }
                self.note("\(key): refreshed after its card (\(outcome))")
                if outcome == "reload" {
                    // `pageReady` again once it has loaded: it takes the still away when the page has settled.
                    entry.ready = false
                }
                Task { @MainActor [weak self] in
                    if outcome == "reload" {
                        // A page that never reports ready must not stay under its still.
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                    } else {
                        _ = await page.widgetSettled(timeout: 2.5)
                    }
                    guard let self, let entry = self.entries[key], entry.page === page else { return }
                    self.uncover(entry)
                }
            }
        }
    }

    private func uncover(_ entry: Entry) {
        entry.still?.removeFromSuperview()
        entry.still = nil
    }

    func setTheme(_ theme: RelayWidgetTheme) {
        for entry in self.entries.values {
            entry.page.updateWidgetTheme(theme)
        }
    }

    private func drop(_ entry: Entry) {
        let page = entry.page
        page.onWidgetReady = nil
        page.onWidgetOpen = nil
        page.onWidgetUsed = nil
        page.openLink = nil
        page.onProcessTerminated = nil
        page.webView.stopLoading()
        page.webView.removeFromSuperview()
        self.entries[entry.key] = nil
        self.note("\(entry.key): page gone")
    }

    func tearDownAll() {
        for entry in Array(self.entries.values) {
            self.drop(entry)
        }
        if let observer = self.observer {
            self.manager?.removeObserver(observer)
            self.observer = nil
        }
    }

    func evaluate(_ key: RelayWidgetHost.Key, code: String) async throws -> Any? {
        guard let page = self.entries[key]?.page else {
            throw NSError(domain: "RelayAppsDrawerLiveWidgets", code: 1, userInfo: [NSLocalizedDescriptionKey: "no live page for \(key) in the drawer"])
        }
        return try await page.webView.callAsyncJavaScript(code, arguments: [:], in: nil, contentWorld: .page)
    }
}
