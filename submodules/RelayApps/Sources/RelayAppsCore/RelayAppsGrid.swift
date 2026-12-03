import Foundation
import UIKit

/// One tile of the Apps tab (docs/relay-agent-browser.md, "Widgets"): the Browser, an app's icon, or one of an app's
/// widgets at a size.
public enum RelayAppsGridItem: Hashable, Codable {
    case browser
    case app(String)
    case widget(app: String, widget: String, size: RelayWidgetSize)

    /// Columns × rows of the icon grid.
    public var span: (columns: Int, rows: Int) {
        switch self {
        case .browser, .app:
            return (1, 1)
        case let .widget(_, _, size):
            return size.span
        }
    }

    public var appId: String? {
        switch self {
        case .browser:
            return nil
        case let .app(id):
            return id
        case let .widget(app, _, _):
            return app
        }
    }

    /// `<app>/<widget>` for a widget (its place in the layout does not depend on its size).
    public var widgetKey: String? {
        if case let .widget(app, widget, _) = self {
            return "\(app)/\(widget)"
        }
        return nil
    }

    var debugName: String {
        switch self {
        case .browser:
            return "browser"
        case let .app(id):
            return "app:\(id)"
        case let .widget(app, widget, size):
            return "widget:\(app)/\(widget):\(size.rawValue)"
        }
    }
}

/// The grid's geometry (design: 4 columns, 20 pt gutters; S/M/L map onto the home-screen grid exactly).
public struct RelayAppsGridMetrics: Equatable {
    public static let gutter: CGFloat = 20.0
    public static let iconSize: CGFloat = 60.0
    public static let iconRowHeight: CGFloat = 97.0
    public static let rowGap: CGFloat = 16.0
    public static let labelHeight: CGFloat = 22.0

    public let width: CGFloat
    public let columns: Int
    public let columnWidth: CGFloat

    /// `width`: the content width (the view's width less the side insets and gutters).
    public init(width: CGFloat) {
        self.width = width
        // Wide screens (iPad, landscape) get 8 columns: two phone grids side by side, so S/M/L keep their shape.
        self.columns = width > 700.0 ? 8 : 4
        self.columnWidth = floor((width - RelayAppsGridMetrics.gutter * CGFloat(self.columns - 1)) / CGFloat(self.columns) * 2.0) / 2.0
    }

    public func spanWidth(_ columns: Int) -> CGFloat {
        return self.columnWidth * CGFloat(columns) + RelayAppsGridMetrics.gutter * CGFloat(columns - 1)
    }

    public func rowsHeight(_ rows: Int) -> CGFloat {
        return RelayAppsGridMetrics.iconRowHeight * CGFloat(rows) + RelayAppsGridMetrics.rowGap * CGFloat(rows - 1)
    }

    /// The glass of a widget: S is square (2c+g), M as wide as the grid and as tall as S, L square at full width;
    /// the name sits below it.
    public func glassSize(_ size: RelayWidgetSize) -> CGSize {
        let small = self.spanWidth(2)
        switch size {
        case .s:
            return CGSize(width: small, height: small)
        case .m:
            return CGSize(width: self.spanWidth(4), height: small)
        case .l:
            return CGSize(width: self.spanWidth(4), height: small * 2.0 + RelayAppsGridMetrics.gutter)
        }
    }

    public static func cornerRadius(_ size: RelayWidgetSize) -> CGFloat {
        return size == .s ? 22.0 : 24.0
    }
}

/// A deterministic first-fit over an occupancy grid, row by row, in the items' order: S starts at an even column,
/// M and L at a multiple of 4, and icons fill any free cell, so "S + four icons" packs into a 4×2 block as on iOS.
public enum RelayAppsGridPacker {
    public struct Placement: Equatable {
        public var column: Int
        public var row: Int
        public var columns: Int
        public var rows: Int
    }

    public static func pack(_ spans: [(columns: Int, rows: Int)], columns: Int) -> [Placement] {
        var occupied: [[Bool]] = []
        func free(_ column: Int, _ row: Int, _ w: Int, _ h: Int) -> Bool {
            if column + w > columns {
                return false
            }
            for r in row ..< row + h {
                if r >= occupied.count {
                    continue
                }
                for c in column ..< column + w where occupied[r][c] {
                    return false
                }
            }
            return true
        }
        func mark(_ column: Int, _ row: Int, _ w: Int, _ h: Int) {
            while occupied.count < row + h {
                occupied.append(Array(repeating: false, count: columns))
            }
            for r in row ..< row + h {
                for c in column ..< column + w {
                    occupied[r][c] = true
                }
            }
        }
        var result: [Placement] = []
        for span in spans {
            let w = min(span.columns, columns)
            let h = max(1, span.rows)
            // Where a tile of this width may start.
            let step = w >= 4 ? 4 : (w >= 2 ? 2 : 1)
            var row = 0
            var placed: Placement?
            while placed == nil {
                var column = 0
                while column + w <= columns {
                    if free(column, row, w, h) {
                        placed = Placement(column: column, row: row, columns: w, rows: h)
                        break
                    }
                    column += step
                }
                row += 1
            }
            mark(placed!.column, placed!.row, w, h)
            result.append(placed!)
        }
        return result
    }
}

/// The tab's order, kept on the device (`relay-apps/<account>/layout.json`): the items in order and each widget's
/// size, the widgets the person removed, and every app's widgets as its head declares them (so the tab never reads
/// a version's files to lay itself out). New apps and widgets go in at the top once (after the Browser) and then stay
/// where they are; a bot's push no longer reshuffles the tab (it was sorted by `updatedAt` before).
public struct RelayAppsLayoutState: Codable, Equatable {
    public struct AppWidgets: Codable, Equatable {
        public var version: String
        public var widgets: [RelayWidgetSpec]
        /// `RelayAppManifest.parserRevision` of the parse (nil: before revision 2): an older one is read again.
        public var parser: Int?
        /// False: a widget-only app (`"page": false`); nil (older files) or true: it has a page.
        public var page: Bool?

        public init(version: String, widgets: [RelayWidgetSpec], parser: Int?, page: Bool? = nil) {
            self.version = version
            self.widgets = widgets
            self.parser = parser
            self.page = page
        }
    }

    public var version = 1
    public var items: [RelayAppsGridItem] = []
    /// `<app>/<widget>` the person removed (Remove Widget); Show Widget brings one back.
    public var removed: Set<String> = []
    /// Widgets added since the person last opened their app (the NEW badge on the tile).
    public var fresh: Set<String> = []
    public var manifests: [String: AppWidgets] = [:]

    public init() {
    }

    /// Whether the app has a page to open (false: a widget-only app, `"page": false`). An app whose head is not read
    /// yet has one.
    public func hasPage(_ app: String) -> Bool {
        return self.manifests[app]?.page != false
    }

    /// A widget-only app shows its icon only while none of its widgets is on the tab (the person removed them all):
    /// the icon is then the way back to them (a tap shows them again; its menu has Show Widget and Delete).
    public func showsIcon(_ app: String) -> Bool {
        return self.hasPage(app) || !self.items.contains { $0.appId == app && $0.widgetKey != nil }
    }

    /// Brings the items in step with the apps and their widgets. `apps`: the apps, newest first (the order new ones
    /// take). True when anything changed.
    @discardableResult
    public mutating func reconcile(apps: [(id: String, updatedAt: Int64)]) -> Bool {
        let before = self
        let ids = Set(apps.map(\.id))
        let firstLaunch = self.items.isEmpty
        // Apps and widgets that are gone.
        self.items.removeAll { item in
            switch item {
            case .browser:
                return false
            case let .app(id):
                return !ids.contains(id)
            case let .widget(app, widget, _):
                guard ids.contains(app), let spec = self.manifests[app]?.widgets.first(where: { $0.id == widget }) else {
                    return true
                }
                return self.removed.contains("\(app)/\(widget)") || spec.sizes.isEmpty
            }
        }
        self.manifests = self.manifests.filter { ids.contains($0.key) }
        self.removed = self.removed.filter { key in ids.contains(String(key.split(separator: "/").first ?? "")) }
        self.fresh = self.fresh.filter { key in self.items.contains { $0.widgetKey == key } }
        // A size the widget no longer declares falls back to its default.
        self.items = self.items.map { item in
            if case let .widget(app, widget, size) = item, let spec = self.manifests[app]?.widgets.first(where: { $0.id == widget }), !spec.sizes.contains(size) {
                return .widget(app: app, widget: widget, size: spec.defaultSize)
            }
            return item
        }
        if !self.items.contains(.browser) {
            self.items.insert(.browser, at: 0)
        }
        // New things go in at the top, after the Browser: the newest app's tiles first, each app's widgets before
        // its icon. On the first launch (no layout yet) the order is today's: newest first.
        var inserted: [RelayAppsGridItem] = []
        for app in apps {
            for spec in self.manifests[app.id]?.widgets ?? [] {
                let key = "\(app.id)/\(spec.id)"
                if self.removed.contains(key) || self.items.contains(where: { $0.widgetKey == key }) {
                    continue
                }
                inserted.append(.widget(app: app.id, widget: spec.id, size: spec.defaultSize))
                if !firstLaunch {
                    self.fresh.insert(key)
                }
            }
            if !self.items.contains(.app(app.id)), !inserted.contains(.app(app.id)) {
                inserted.append(.app(app.id))
            }
        }
        if !inserted.isEmpty {
            let at = (self.items.firstIndex(of: .browser) ?? -1) + 1
            self.items.insert(contentsOf: inserted, at: at)
        }
        self.fixWidgetOnlyIcons()
        return self != before
    }

    /// A widget-only app's icon: out while one of its widgets is on the tab, in (where its last widget was, or at
    /// the top) while none is.
    mutating func fixWidgetOnlyIcons(at preferred: [String: Int] = [:]) {
        for (app, manifest) in self.manifests where manifest.page == false {
            let hasIcon = self.items.contains(.app(app))
            let wantsIcon = self.showsIcon(app)
            if hasIcon, !wantsIcon {
                self.items.removeAll { $0 == .app(app) }
            } else if !hasIcon, wantsIcon {
                let top = (self.items.firstIndex(of: .browser) ?? -1) + 1
                let at = min(max(top, preferred[app] ?? top), self.items.count)
                self.items.insert(.app(app), at: at)
            }
        }
    }

    /// The widgets of an app as its head declares them.
    public func widgets(_ app: String) -> [RelayWidgetSpec] {
        return self.manifests[app]?.widgets ?? []
    }

    public func widget(_ app: String, _ widget: String) -> RelayWidgetSpec? {
        return self.manifests[app]?.widgets.first { $0.id == widget }
    }

    public mutating func setSize(app: String, widget: String, size: RelayWidgetSize) {
        self.items = self.items.map { item in
            if case .widget(app, widget, _) = item {
                return .widget(app: app, widget: widget, size: size)
            }
            return item
        }
    }

    public mutating func removeWidget(app: String, widget: String) {
        self.removed.insert("\(app)/\(widget)")
        self.fresh.remove("\(app)/\(widget)")
        let at = self.items.firstIndex { $0.widgetKey == "\(app)/\(widget)" }
        self.items.removeAll { $0.widgetKey == "\(app)/\(widget)" }
        // A widget-only app's last widget: its icon takes the widget's place.
        self.fixWidgetOnlyIcons(at: at.map { [app: $0] } ?? [:])
    }

    /// Show Widget: back at the top.
    public mutating func showWidget(app: String, widget: String) {
        let key = "\(app)/\(widget)"
        self.removed.remove(key)
        guard let spec = self.widget(app, widget), !self.items.contains(where: { $0.widgetKey == key }) else {
            return
        }
        // A widget-only app's widget comes back where its icon was (the icon goes); any other at the top.
        let at = self.hasPage(app) ? nil : self.items.firstIndex(of: .app(app))
        self.items.insert(.widget(app: app, widget: widget, size: spec.defaultSize), at: at ?? (self.items.firstIndex(of: .browser) ?? -1) + 1)
        self.fixWidgetOnlyIcons()
    }

    /// A tap on a widget-only app's icon (shown because none of its widgets is on the tab): all of them come back.
    public mutating func showAllWidgets(app: String) {
        var at = self.items.firstIndex(of: .app(app)) ?? (self.items.firstIndex(of: .browser) ?? -1) + 1
        for spec in self.widgets(app) {
            let key = "\(app)/\(spec.id)"
            self.removed.remove(key)
            if self.items.contains(where: { $0.widgetKey == key }) {
                continue
            }
            self.items.insert(.widget(app: app, widget: spec.id, size: spec.defaultSize), at: min(at, self.items.count))
            at += 1
        }
        self.fixWidgetOnlyIcons()
    }

    public mutating func markSeen(app: String) {
        self.fresh = self.fresh.filter { !$0.hasPrefix("\(app)/") }
    }
}
