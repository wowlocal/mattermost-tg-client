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

    /// The widest a block of four columns gets on a wide screen: the iPad dashboard grid (docs/relay-apps-layout.md
    /// "iPad presentation"), whose widgets grow to fill the window.
    public static let maxBlockWidth: CGFloat = 600.0

    /// `width`: the content width (the view's width less the side insets). Wide screens (iPad, the app on a Mac) get
    /// blocks of 4 columns side by side, one phone grid each, so S/M/L keep their proportions: 4 under 700 pt, 8 to
    /// 1060, 12 to 1420, then 16; the grid is at most `blocks × 600` (plus gutters) wide and centred
    /// (docs/relay-apps-layout.md, "iPad presentation").
    public init(width: CGFloat) {
        let blocks = RelayAppsGridMetrics.blocks(width: width)
        let gutter = RelayAppsGridMetrics.gutter
        let used = min(width, CGFloat(blocks) * RelayAppsGridMetrics.maxBlockWidth + CGFloat(blocks - 1) * gutter)
        self.width = used
        self.columns = blocks * 4
        self.columnWidth = floor((used - gutter * CGFloat(self.columns - 1)) / CGFloat(self.columns) * 2.0) / 2.0
    }

    /// Blocks of four columns for a content width: 1 below 700 pt, then one more per 360 pt, at most 4.
    public static func blocks(width: CGFloat) -> Int {
        if width < 700.0 {
            return 1
        }
        return max(2, min(4, Int(floor((width + RelayAppsGridMetrics.gutter) / 360.0))))
    }

    public func spanWidth(_ columns: Int) -> CGFloat {
        return self.columnWidth * CGFloat(columns) + RelayAppsGridMetrics.gutter * CGFloat(columns - 1)
    }

    /// `rows` icon rows and the gaps between them (a widget's slot is `frames`', its glass `glassSize`).
    public func rowsHeight(_ rows: Int) -> CGFloat {
        return RelayAppsGridMetrics.iconRowHeight * CGFloat(rows) + RelayAppsGridMetrics.rowGap * CGFloat(rows - 1)
    }

    /// The side of an S widget: two columns and a gutter (171 on a 402 pt phone, whose grid is 362 wide).
    public var unit: CGFloat {
        return self.spanWidth(2)
    }

    /// The glass of a widget, with the home screen's proportions (docs/relay-apps-layout.md; Android's GridPacker and
    /// infra/relay-browser/relevance/vectors/tile-geometry.json have the same numbers): S `unit` square (171×171 on a
    /// 402 pt phone); M four columns by `unit` (362×171, about 2.1:1); L four columns by two units and a row gap
    /// (362×358, so two S stacked line up with an L beside them). A widget has no name under it, so it does not grow
    /// into a label's height (it was 171×210 when its slot was two icon rows).
    public func glassSize(_ size: RelayWidgetSize) -> CGSize {
        let span = size.span
        let units = CGFloat(max(1, span.rows / 2))
        return CGSize(width: self.spanWidth(span.columns), height: self.unit * units + RelayAppsGridMetrics.rowGap * (units - 1.0))
    }

    /// The height of one packer row under a widget: two of them and a row gap make the S square.
    public var widgetRowHeight: CGFloat {
        return (self.unit - RelayAppsGridMetrics.rowGap) / 2.0
    }

    /// Each packed row's top and height (`RelayAppsGridPacker` rows, `rowGap` between them), sized to what is in it:
    /// an icon needs `iconRowHeight` (the icon and its name), a widget `widgetRowHeight`; a row takes the larger. So a
    /// row of widgets only is exactly the widgets' height (the freed label space is less scrolling); an S beside four
    /// icons sits square at the top of the two icon rows' slot (210 on a phone), as iOS's widgets line up with icons,
    /// not their names; on a tablet, where the unit is taller than two icon rows, the icon rows beside it grow.
    public func rows(_ placements: [RelayAppsGridPacker.Placement]) -> (tops: [CGFloat], heights: [CGFloat]) {
        let count = placements.map { $0.row + $0.rows }.max() ?? 0
        var heights = Array(repeating: CGFloat(0.0), count: count)
        for placement in placements {
            let need = placement.rows == 1 ? RelayAppsGridMetrics.iconRowHeight : self.widgetRowHeight
            for row in placement.row ..< placement.row + placement.rows {
                heights[row] = max(heights[row], need)
            }
        }
        var tops: [CGFloat] = []
        var y: CGFloat = 0.0
        for row in 0 ..< count {
            if row > 0 {
                y += RelayAppsGridMetrics.rowGap
            }
            if heights[row] == 0.0 {
                heights[row] = self.widgetRowHeight
            }
            tops.append(y)
            y += heights[row]
        }
        return (tops, heights)
    }

    /// The slots of `placements`, the grid's left edge at `left` (y from the grid's top). A widget's glass sits at the
    /// top of its slot (`glassSize`); the slot is taller only beside icons.
    public func frames(_ placements: [RelayAppsGridPacker.Placement], left: CGFloat) -> [CGRect] {
        let rows = self.rows(placements)
        let columnPitch = self.columnWidth + RelayAppsGridMetrics.gutter
        return placements.map { placement in
            let top = rows.tops[placement.row]
            let last = placement.row + placement.rows - 1
            let bottom = rows.tops[last] + rows.heights[last]
            return CGRect(x: left + CGFloat(placement.column) * columnPitch, y: top, width: self.spanWidth(placement.columns), height: bottom - top)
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
        /// False: the manifest hides the app's icon tile (`"show_icon": false`); nil or true: it shows it.
        public var showIcon: Bool?
        /// The manifest's `"open_mode"` (docs/relay-apps-layout.md): `fullscreen`, or nil (`expand`, the default).
        public var openMode: RelayAppOpenMode?
        /// The manifest's `"card_height"` in points (240…900), nil: the default card.
        public var cardHeight: Double?

        public init(version: String, widgets: [RelayWidgetSpec], parser: Int?, page: Bool? = nil, showIcon: Bool? = nil, openMode: RelayAppOpenMode? = nil, cardHeight: Double? = nil) {
            self.version = version
            self.widgets = widgets
            self.parser = parser
            self.page = page
            self.showIcon = showIcon
            self.openMode = openMode
            self.cardHeight = cardHeight
        }
    }

    public var version = 1
    public var items: [RelayAppsGridItem] = []
    /// `<app>/<widget>` the person removed (Remove Widget); Show Widget brings one back.
    public var removed: Set<String> = []
    /// Widgets added since the person last opened their app (the NEW badge on the tile).
    public var fresh: Set<String> = []
    public var manifests: [String: AppWidgets] = [:]
    /// The person's Hide Icon / Show Icon per app (true: shown), on this device. Optional, as the next one, so a
    /// layout file written before them still decodes.
    public var iconChoice: [String: Bool]?
    /// The bot's `show_icon` from the app's record (`PATCH /v1/apps/{id}`), as the last pull saw it.
    public var botShowIcon: [String: Bool]?
    /// Open mode per app on this device (docs/relay-apps-layout.md): the person's Tap Opens. Absent: the bot's,
    /// the manifest's, the tile's default.
    public var openModeChoice: [String: RelayAppOpenMode]?
    /// The bot's `open_mode` from the app's record, as the last pull saw it (a change drops the person's choice).
    public var botOpenMode: [String: String]?
    /// Per bot, the layout revision this device applied last (`RelayAppsBotLayout.rev`).
    public var appliedLayoutRevs: [String: Int]?
    /// Per bot: the person changed the tab after that bot's last revision was applied (reported to the bots).
    public var changedSinceLayouts: [String: Bool]?
    /// Open modes the bots' applied revisions set for this device (`open_modes`, docs/relay-apps-layout.md "2b"):
    /// over the app record's, under the person's choice.
    public var layoutOpenMode: [String: String]?
    /// The dashboard order (widgets first, then icons) an applied revision asked for on this device.
    public var widgetsFirst: Bool?

    /// The person changed the tab after some bot's layout.
    public var changedSinceLayout: Bool {
        return self.changedSinceLayouts?.values.contains(true) ?? false
    }

    /// A change the person made: every bot whose layout this device applied hears of it.
    public mutating func personChanged() {
        guard let revs = self.appliedLayoutRevs, !revs.isEmpty else { return }
        var changed = self.changedSinceLayouts ?? [:]
        for bot in revs.keys {
            changed[bot] = true
        }
        self.changedSinceLayouts = changed
    }

    public init() {
    }

    /// Whether the app has a page to open (false: a widget-only app, `"page": false`). An app whose head is not read
    /// yet has one.
    public func hasPage(_ app: String) -> Bool {
        return self.manifests[app]?.page != false
    }

    /// Whether the app's icon tile is meant to be hidden (docs/relay-agent-browser.md, "Hidden app icons"): always for
    /// a widget-only app; else the person's choice on this device, else the bot's `show_icon` on the app's record,
    /// else the manifest's `"show_icon"`.
    public func iconHidden(_ app: String) -> Bool {
        if !self.hasPage(app) {
            return true
        }
        if let choice = self.iconChoice?[app] {
            return !choice
        }
        if let bot = self.botShowIcon?[app] {
            return !bot
        }
        return self.manifests[app]?.showIcon == false
    }

    /// A widget of the app that stands in for its icon is on the tab: for an app with a page, one that opens the app
    /// (not `"opens": false`); for a widget-only app, any (its icon would only bring the widgets back).
    public func hasIconStandIn(_ app: String) -> Bool {
        let page = self.hasPage(app)
        return self.items.contains { item in
            guard case let .widget(owner, widget, _) = item, owner == app else {
                return false
            }
            return !page || self.widget(app, widget)?.opensApp != false
        }
    }

    /// An app whose icon is hidden still shows it while no widget standing in for it is on the tab (the person
    /// removed them, or the ones left say `"opens": false`): the icon is then the way to the app (a widget-only app's
    /// brings its widgets back; its menu has Show Widget and Delete).
    public func showsIcon(_ app: String) -> Bool {
        return !self.iconHidden(app) || !self.hasIconStandIn(app)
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
        if let choice = self.iconChoice {
            let kept = choice.filter { ids.contains($0.key) }
            self.iconChoice = kept.isEmpty ? nil : kept
        }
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
            // A new app's icon comes in after its new widgets; an app already on the tab gets its icon from fixIcons
            // (right after its last widget), so a returning icon does not jump to the top.
            if !self.items.contains(where: { $0.appId == app.id }), !inserted.contains(.app(app.id)) {
                inserted.append(.app(app.id))
            }
        }
        if !inserted.isEmpty {
            let at = self.topIndex
            self.items.insert(contentsOf: inserted, at: at)
        }
        self.fixIcons()
        return self != before
    }

    /// Puts each app's icon tile in or out as `showsIcon` says: out while it is hidden and one of the app's widgets is
    /// on the tab; in at `preferred` (where its last widget was), else right after the app's last widget, else at
    /// the top.
    mutating func fixIcons(at preferred: [String: Int] = [:]) {
        for app in self.manifests.keys.sorted() {
            let hasIcon = self.items.contains(.app(app))
            let wantsIcon = self.showsIcon(app)
            if hasIcon, !wantsIcon {
                self.items.removeAll { $0 == .app(app) }
            } else if !hasIcon, wantsIcon {
                let top = self.topIndex
                let afterWidgets = self.items.lastIndex { $0.appId == app && $0.widgetKey != nil }.map { $0 + 1 }
                let at = min(max(top, preferred[app] ?? afterWidgets ?? top), self.items.count)
                self.items.insert(.app(app), at: at)
            }
        }
    }

    /// The person's Hide Icon (false) / Show Icon (true), or nil to follow the bot and the manifest again.
    public mutating func setIconChoice(app: String, shown: Bool?) {
        var choice = self.iconChoice ?? [:]
        choice[app] = shown
        self.iconChoice = choice.isEmpty ? nil : choice
        self.fixIcons()
    }

    /// The bot's `show_icon` per app from the app list (absent: not set).
    public mutating func setBotShowIcon(_ values: [String: Bool]) {
        let next = values.isEmpty ? nil : values
        if next != self.botShowIcon {
            // A value that changed is the bot's newer instruction: the choice on this device (the person's, or a
            // layout's) for that app goes (docs/relay-apps-layout.md), so a layout never shadows show_icon.
            let before = self.botShowIcon ?? [:]
            if var choice = self.iconChoice {
                for app in Set(before.keys).union(values.keys) where before[app] != values[app] {
                    choice[app] = nil
                }
                self.iconChoice = choice.isEmpty ? nil : choice
            }
            self.botShowIcon = next
            self.fixIcons()
        }
    }

    /// The top of the tab, where new tiles go: right after the Browser while it is first (where it stays unless a
    /// bot's layout placed it elsewhere), else the very first place (docs/relay-apps-layout.md).
    public var topIndex: Int {
        return self.items.first == .browser ? 1 : 0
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
        // The last widget of an app whose icon is hidden: its icon takes the widget's place.
        self.fixIcons(at: at.map { [app: $0] } ?? [:])
    }

    /// Show Widget: back at the top.
    public mutating func showWidget(app: String, widget: String) {
        let key = "\(app)/\(widget)"
        self.removed.remove(key)
        guard let spec = self.widget(app, widget), !self.items.contains(where: { $0.widgetKey == key }) else {
            return
        }
        // The widget of an app whose icon is hidden comes back where its icon was (the icon goes); any other at the top.
        let at = self.iconHidden(app) ? self.items.firstIndex(of: .app(app)) : nil
        self.items.insert(.widget(app: app, widget: widget, size: spec.defaultSize), at: at ?? self.topIndex)
        self.fixIcons()
    }

    /// A tap on a widget-only app's icon (shown because none of its widgets is on the tab): all of them come back.
    public mutating func showAllWidgets(app: String) {
        var at = self.items.firstIndex(of: .app(app)) ?? self.topIndex
        for spec in self.widgets(app) {
            let key = "\(app)/\(spec.id)"
            self.removed.remove(key)
            if self.items.contains(where: { $0.widgetKey == key }) {
                continue
            }
            self.items.insert(.widget(app: app, widget: spec.id, size: spec.defaultSize), at: min(at, self.items.count))
            at += 1
        }
        self.fixIcons()
    }

    public mutating func markSeen(app: String) {
        self.fresh = self.fresh.filter { !$0.hasPrefix("\(app)/") }
    }

    // MARK: Open mode and the bot's layout (docs/relay-apps-layout.md)

    /// What a tap on one of the app's tiles does: the choice on this device (the person's "Tap Opens"), else the
    /// open mode a bot's revision set for this device, else the bot's on the app's record (`open_mode`), else the
    /// manifest's `open_mode`, else by the tile: a widget expands in place, an icon opens the app full screen.
    public func openMode(_ app: String, icon: Bool) -> RelayAppOpenMode {
        if let choice = self.openModeChoice?[app] {
            return choice
        }
        if let device = self.layoutOpenMode?[app].flatMap({ RelayAppOpenMode(rawValue: $0) }) {
            return device
        }
        if let bot = self.botOpenMode?[app].flatMap({ RelayAppOpenMode(rawValue: $0) }) {
            return bot
        }
        if let manifest = self.manifests[app]?.openMode {
            return manifest
        }
        return icon ? .fullscreen : .expand
    }

    /// The person's Tap Opens ▸ Card / Full Screen (nil: the bot's and the manifest's again).
    public mutating func setOpenModeChoice(app: String, mode: RelayAppOpenMode?) {
        var choice = self.openModeChoice ?? [:]
        choice[app] = mode
        self.openModeChoice = choice.isEmpty ? nil : choice
    }

    /// The bot's `open_mode` per app from the app list (absent: not set). A value that changed since the last pull
    /// is the bot's newer instruction: the person's choice for that app goes (docs/relay-apps-layout.md).
    public mutating func setBotOpenMode(_ values: [String: String]) {
        let next = values.isEmpty ? nil : values
        guard next != self.botOpenMode else {
            return
        }
        let before = self.botOpenMode ?? [:]
        for app in Set(before.keys).union(values.keys) where before[app] != values[app] {
            self.setOpenModeChoice(app: app, mode: nil)
        }
        self.botOpenMode = next
    }

    /// Moves the tile at `from` to `to` (indices of `items`): Move to Top, VoiceOver's Move Earlier / Later.
    public mutating func move(from: Int, to: Int) {
        guard from != to, self.items.indices.contains(from), self.items.indices.contains(to) else {
            return
        }
        let item = self.items.remove(at: from)
        self.items.insert(item, at: to)
    }

    /// Each bot's revision for this device (docs/relay-apps-layout.md "2b"): the most specific of its revisions whose
    /// target is this device (`device:<id>`), its form (`phone` / `tablet`) or everyone.
    public static func effective(_ layouts: [RelayAppsBotLayout], device: String, form: String) -> [RelayAppsBotLayout] {
        var best: [String: (Int, RelayAppsBotLayout)] = [:]
        for layout in layouts {
            let target = layout.target ?? "all"
            let rank: Int
            if target == "all" || target.isEmpty {
                rank = 0
            } else if target == form {
                rank = 1
            } else if target == "device:" + device {
                rank = 2
            } else {
                continue
            }
            if let current = best[layout.bot], (current.0, current.1.rev) >= (rank, layout.rev) {
                continue
            }
            best[layout.bot] = (rank, layout)
        }
        return best.values.map(\.1)
    }

    /// The bots' layout revisions for this device (`effective`) that it has not applied yet and can apply now, oldest
    /// `set_at` first: newer than the one applied for that bot, and every app of it that is on this device has its
    /// head's manifest read (else its widgets would be unknown and skipped).
    public func applicable(_ layouts: [RelayAppsBotLayout], heads: [String: String], device: String = "", form: String = "phone") -> [RelayAppsBotLayout] {
        return RelayAppsLayoutState.effective(layouts, device: device, form: form).filter { layout in
            guard layout.rev > (self.appliedLayoutRevs?[layout.bot] ?? 0) else {
                return false
            }
            for app in layout.apps {
                if let head = heads[app], self.manifests[app]?.version != head {
                    return false
                }
            }
            return true
        }.sorted { ($0.setAt ?? 0, $0.bot) < ($1.setAt ?? 0, $1.bot) }
    }

    /// Applies a bot's layout revision as if the person had arranged the tab that way (last writer wins): its
    /// `tiles` in its order first, then the other bots' tiles in their order; its `hidden` widgets are removed and its
    /// hidden icons hidden (an app with a page none of whose shown widgets opens it keeps its icon: `fixIcons`). A
    /// tile of its apps that it names in neither (a widget added since) is left where it is. Tiles that are not on this
    /// device (an app not pulled yet, a widget a newer version dropped) are skipped. `apps`: the apps on the device.
    public mutating func apply(_ layout: RelayAppsBotLayout, apps: Set<String>) {
        let ruled = Set(layout.apps)
        // The open modes it sets for this device replace that bot's earlier ones; a changed one drops the person's
        // choice for that app (as a changed record does).
        var modes = self.layoutOpenMode ?? [:]
        for app in ruled.union((layout.openModes ?? [:]).keys) {
            let next = layout.openModes?[app]
            if modes[app] != next {
                if next != nil {
                    self.setOpenModeChoice(app: app, mode: nil)
                }
                modes[app] = next
            }
        }
        self.layoutOpenMode = modes.isEmpty ? nil : modes
        if let first = layout.widgetsFirst {
            self.widgetsFirst = first
        }
        if layout.tilesKept == true, (self.appliedLayoutRevs?[layout.bot] ?? 0) >= (layout.baseRev ?? 0) {
            // Open modes (and widgets_first) only: the arrangement stays the person's. (A device that has not applied
            // the tiles it carries along, `baseRev`, applies them below.)
            var revs = self.appliedLayoutRevs ?? [:]
            revs[layout.bot] = layout.rev
            self.appliedLayoutRevs = revs
            return
        }
        var named: [RelayAppsGridItem] = []
        for tile in layout.tiles {
            guard let item = self.gridItem(tile, apps: apps), !named.contains(where: { $0 == item || ($0.widgetKey != nil && $0.widgetKey == item.widgetKey) }) else {
                continue
            }
            named.append(item)
            switch item {
            case let .app(id):
                var choice = self.iconChoice ?? [:]
                choice[id] = true
                self.iconChoice = choice
            case let .widget(app, widget, _):
                self.removed.remove("\(app)/\(widget)")
            case .browser:
                break
            }
        }
        var hiddenKeys = Set<String>()
        for tile in layout.hidden {
            guard let app = tile.app, apps.contains(app) else { continue }
            switch tile.tile {
            case "app":
                if self.hasPage(app) {
                    var choice = self.iconChoice ?? [:]
                    choice[app] = false
                    self.iconChoice = choice
                    hiddenKeys.insert("app:\(app)")
                }
            case "widget":
                if let widget = tile.widget, self.widget(app, widget) != nil {
                    let key = "\(app)/\(widget)"
                    self.removed.insert(key)
                    self.fresh.remove(key)
                    hiddenKeys.insert(key)
                }
            default:
                break
            }
        }
        // Everything else stays in its order after the named tiles: other bots' tiles, and this bot's tiles it named
        // in neither list.
        let rest = self.items.filter { item in
            if named.contains(item) {
                return false
            }
            switch item {
            case .browser:
                return true
            case let .app(id):
                return !hiddenKeys.contains("app:\(id)")
            case let .widget(app, widget, _):
                return !hiddenKeys.contains("\(app)/\(widget)") && !named.contains(where: { $0.widgetKey == "\(app)/\(widget)" })
            }
        }
        // The Browser stays first unless the bot placed it.
        if named.contains(.browser) {
            self.items = named + rest
        } else {
            self.items = [.browser] + named + rest.filter { $0 != .browser }
        }
        // An app of the layout's whose icon must stay (nothing shown opens it) goes right after the named tiles.
        let afterNamed = named.count + (named.contains(.browser) ? 0 : 1)
        var preferred: [String: Int] = [:]
        for app in ruled {
            preferred[app] = afterNamed
        }
        self.fixIcons(at: preferred)
        var revs = self.appliedLayoutRevs ?? [:]
        revs[layout.bot] = layout.rev
        self.appliedLayoutRevs = revs
        var changed = self.changedSinceLayouts ?? [:]
        changed[layout.bot] = false
        self.changedSinceLayouts = changed
    }

    private func gridItem(_ tile: RelayAppsBotLayout.Tile, apps: Set<String>) -> RelayAppsGridItem? {
        switch tile.tile {
        case "browser":
            return .browser
        case "app":
            guard let app = tile.app, apps.contains(app), self.hasPage(app) else { return nil }
            return .app(app)
        case "widget":
            guard let app = tile.app, let widget = tile.widget, apps.contains(app), let spec = self.widget(app, widget) else { return nil }
            let size = tile.size.flatMap { RelayWidgetSize(rawValue: $0) }.flatMap { spec.sizes.contains($0) ? $0 : nil } ?? spec.defaultSize
            return .widget(app: app, widget: widget, size: size)
        default:
            return nil
        }
    }

    /// The tab as the device reports it to the bots (`PUT /v1/layout/device`).
    public func reportTiles() -> [RelayAppsBotLayout.Tile] {
        return self.items.map { item in
            switch item {
            case .browser:
                return RelayAppsBotLayout.Tile(tile: "browser")
            case let .app(id):
                return RelayAppsBotLayout.Tile(tile: "app", app: id)
            case let .widget(app, widget, size):
                return RelayAppsBotLayout.Tile(tile: "widget", app: app, widget: widget, size: size.rawValue)
            }
        }
    }
}

/// What a tap on an app's tiles does (docs/relay-apps-layout.md): expand in place into a card over the Apps tab, or
/// the app full screen.
public enum RelayAppOpenMode: String, Codable, CaseIterable {
    case expand
    case fullscreen
}

/// One bot's layout of the person's Apps tab, as the plugin keeps it (`GET /v1/apps` → `layouts`, plugin 0.12.0).
public struct RelayAppsBotLayout: Codable, Equatable {
    public struct Tile: Codable, Equatable, Hashable {
        /// `browser`, `app` or `widget`.
        public var tile: String
        public var app: String?
        public var widget: String?
        public var size: String?

        public init(tile: String, app: String? = nil, widget: String? = nil, size: String? = nil) {
            self.tile = tile
            self.app = app
            self.widget = widget
            self.size = size
        }
    }

    public var rev: Int
    public var bot: String
    public var setAt: Int64?
    /// Which devices it is for (plugin 0.12.1): `all` (or absent), `phone`, `tablet`, `device:<id>`.
    public var target: String?
    /// Its tiles shown, in order.
    public var tiles: [Tile]
    /// Its other tiles, hidden.
    public var hidden: [Tile]
    /// Its apps when it was set.
    public var apps: [String]
    /// Open modes on the devices it applies to.
    public var openModes: [String: String]?
    /// The dashboard order on those devices (nil: unchanged).
    public var widgetsFirst: Bool?
    /// The plugin made it (a new tablet; the bot's generate).
    public var generated: Bool?
    /// Open modes and widgets_first only: devices keep their arrangement.
    public var tilesKept: Bool?
    /// With `tilesKept`: the revision whose tiles it carries (a device below it applies them).
    public var baseRev: Int?

    public init(rev: Int, bot: String, setAt: Int64? = nil, target: String? = nil, tiles: [Tile], hidden: [Tile] = [], apps: [String], openModes: [String: String]? = nil, widgetsFirst: Bool? = nil, tilesKept: Bool? = nil, baseRev: Int? = nil) {
        self.baseRev = baseRev
        self.rev = rev
        self.bot = bot
        self.setAt = setAt
        self.target = target
        self.tiles = tiles
        self.hidden = hidden
        self.apps = apps
        self.openModes = openModes
        self.widgetsFirst = widgetsFirst
        self.tilesKept = tilesKept
    }
}
