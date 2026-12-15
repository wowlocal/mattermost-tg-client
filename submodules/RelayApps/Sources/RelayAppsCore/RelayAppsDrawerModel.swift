import Foundation
import UIKit

/// One tile of the Apps drawer (docs/relay-apps-drawer.md): an app's icon, the Browser, or a widget.
public struct RelayAppsDrawerItem: Equatable {
    public enum Kind: String {
        case app
        case widget
        case browser
    }

    /// `app:<id>`, `widget:<app>/<widget>` or `browser` (the relevance keys).
    public var key: String
    public var kind: Kind
    /// The app's name, or the widget's.
    public var name: String
    /// A widget's app's name (search matches it too).
    public var app: String?
    /// An app whose icon the person or its bot hid on the tab: only search finds it.
    public var hiddenIcon: Bool
    /// A tile relevance hides for now: only search finds it.
    public var relevanceHidden: Bool
    /// An app without a page (widgets only): nothing to open, so search does not list it.
    public var widgetOnly: Bool
    /// The tab's tile (with the size the tab gives a widget).
    public var gridItem: RelayAppsGridItem?

    public init(key: String, kind: Kind, name: String, app: String? = nil, hiddenIcon: Bool = false, relevanceHidden: Bool = false, widgetOnly: Bool = false, gridItem: RelayAppsGridItem? = nil) {
        self.key = key
        self.kind = kind
        self.name = name
        self.app = app
        self.hiddenIcon = hiddenIcon
        self.relevanceHidden = relevanceHidden
        self.widgetOnly = widgetOnly
        self.gridItem = gridItem
    }

    public static var browser: RelayAppsDrawerItem {
        return RelayAppsDrawerItem(key: "browser", kind: .browser, name: RelayAppsStrings.current.browser, gridItem: .browser)
    }

    /// An icon (an app or the Browser), as opposed to a widget.
    public var isIcon: Bool {
        return self.kind != .widget
    }

    /// A widget's size on the Apps tab (the drawer shows it at that size); S for anything else.
    public var widgetSize: RelayWidgetSize {
        if case let .widget(_, _, size)? = self.gridItem {
            return size
        }
        return .s
    }

    /// Shown without a search.
    public var isVisible: Bool {
        return !self.hiddenIcon && !self.relevanceHidden
    }
}

/// The drawer's sections (docs/relay-apps-drawer.md, "Content").
public struct RelayAppsDrawerSections: Equatable {
    /// The first 8 icons.
    public var suggested: [RelayAppsDrawerItem]
    /// The widgets of the first bands of the drawer's widget packing (`topBands`): whole bands from the first until
    /// they hold at least 2 widgets (two S side by side; an M and the S row under it; an L alone and the next band).
    public var topWidgets: [RelayAppsDrawerItem]
    /// The rest of the icons ("All apps · N" at full height); with a search, the matching icons.
    public var allApps: [RelayAppsDrawerItem]
    /// The rest of the widgets (the remaining bands; no band is split between the sections); with a search, the
    /// matching widgets.
    public var moreWidgets: [RelayAppsDrawerItem]
    public var appCount: Int
    public var widgetCount: Int
    /// "Pull up for all N apps and M widgets" at half height; nil when everything fits, or while searching.
    public var hint: String?
    /// Everything fits at half height (at most 8 icons, and every widget in Top): one detent, no hint.
    public var singleDetent: Bool
    /// Nothing to show (no apps, or nothing matches).
    public var empty: Bool
    /// The search field shows at full height: more than 16 visible apps (`RelayAppsDrawerModel.searchMinApps`); below
    /// that, full height starts with Suggested. Taken from the list without a query.
    public var searchable: Bool
}

/// The drawer's content, pure (docs/relay-apps-drawer.md; Android's `AppsDrawerModel` reads the same fixture,
/// infra/relay-browser/relevance/vectors/apps-drawer.json).
public enum RelayAppsDrawerModel {
    public static let suggestedCount = 8
    /// Top holds at least this many widgets (whole bands).
    public static let topWidgetCount = 2
    /// The drawer's grid columns (a phone in portrait: the tab's `RelayAppsGridMetrics.columns`).
    public static let columns = 4

    /// The drawer's widgets (in layout order) packed once, on their own, with the tab's packer (no holes where the tab
    /// has icons; the tab's sizes), and grouped in bands: runs of packer rows no widget spans out of (an L's rows
    /// together, two S side by side). Each widget's band, top first.
    public static func bandIndices(_ widgets: [RelayAppsDrawerItem], columns: Int = RelayAppsDrawerModel.columns) -> [Int] {
        let placements = RelayAppsGridPacker.pack(widgets.map(\.widgetSize.span), columns: columns)
        let bands = self.bands(placements)
        return placements.map { placement in bands.firstIndex(where: { $0.contains(placement.row) }) ?? 0 }
    }

    /// The packer's rows merged into bands, top first.
    public static func bands(_ placements: [RelayAppsGridPacker.Placement]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for rows in placements.map({ $0.row ..< $0.row + max(1, $0.rows) }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = ranges.last, rows.lowerBound < last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound ..< max(last.upperBound, rows.upperBound)
            } else {
                ranges.append(rows)
            }
        }
        return ranges
    }

    /// How many bands Top takes: whole bands from the first until they hold at least `topWidgetCount` widgets.
    public static func topBands(_ bandOf: [Int]) -> Int {
        guard let last = bandOf.max() else {
            return 0
        }
        var count = 0
        for band in 0 ... last {
            count += bandOf.filter { $0 == band }.count
            if count >= self.topWidgetCount {
                return band + 1
            }
        }
        return last + 1
    }
    /// The search field needs this many visible apps (icons, the Browser included; hidden and relevance-hidden ones
    /// do not count): more than four rows. The shared fixture carries it as `search_min_apps`.
    public static let searchMinApps = 17

    /// `items`: the Apps tab's composed list in order, followed by what only search finds (hidden icons,
    /// relevance-hidden tiles). `query`: the search field's text; search finds apps only (by name, hidden ones too).
    public static func sections(_ items: [RelayAppsDrawerItem], query: String?, columns: Int = RelayAppsDrawerModel.columns) -> RelayAppsDrawerSections {
        // The Browser is always there, first when the list does not place it (the Apps tab's rule).
        let items = (items.contains(where: { $0.kind == .browser }) || !items.contains(where: \.isVisible)) ? items : [RelayAppsDrawerItem.browser] + items
        let visible = items.filter(\.isVisible)
        let searchable = visible.filter(\.isIcon).count >= self.searchMinApps
        let needle = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !needle.isEmpty {
            let icons = items.filter { $0.isIcon && !$0.widgetOnly && $0.name.lowercased().contains(needle) }
            return RelayAppsDrawerSections(suggested: [], topWidgets: [], allApps: icons, moreWidgets: [], appCount: icons.count, widgetCount: 0, hint: nil, singleDetent: false, empty: icons.isEmpty, searchable: searchable)
        }
        let icons = visible.filter(\.isIcon)
        let widgets = visible.filter { !$0.isIcon }
        let bandOf = self.bandIndices(widgets, columns: columns)
        let topBands = self.topBands(bandOf)
        let top = widgets.indices.filter { bandOf[$0] < topBands }.map { widgets[$0] }
        let more = widgets.indices.filter { bandOf[$0] >= topBands }.map { widgets[$0] }
        let single = icons.count <= self.suggestedCount && more.isEmpty
        return RelayAppsDrawerSections(
            suggested: Array(icons.prefix(self.suggestedCount)),
            topWidgets: top,
            allApps: Array(icons.dropFirst(self.suggestedCount)),
            moreWidgets: more,
            appCount: icons.count,
            widgetCount: widgets.count,
            hint: single ? nil : self.hint(apps: icons.count, widgets: widgets.count),
            singleDetent: single,
            empty: visible.isEmpty,
            searchable: searchable
        )
    }

    public static func hint(apps: Int, widgets: Int) -> String {
        return RelayAppsStrings.current.pullUpHint(apps: apps, widgets: widgets)
    }

    /// The drawer's list for `manager`'s account, fresh: the tab's composition (computed once when the drawer opens,
    /// frozen while it is open), then the hidden icons and the relevance-hidden tiles for search.
    @MainActor
    public static func items(manager: RelayAppsManager, relevance: RelayAppsRelevance) -> [RelayAppsDrawerItem] {
        let composed = RelayAppsComposition.compose(manager: manager, relevance: relevance, verdicts: nil)
        var out: [RelayAppsDrawerItem] = []
        var seen = Set<String>()
        func add(_ item: RelayAppsGridItem, hiddenIcon: Bool = false, relevanceHidden: Bool = false) {
            guard let entry = self.item(item, manager: manager, hiddenIcon: hiddenIcon, relevanceHidden: relevanceHidden), !seen.contains(entry.key) else {
                return
            }
            seen.insert(entry.key)
            out.append(entry)
        }
        for item in composed.items {
            add(item)
        }
        // Search also finds what relevance hides and the icons the tab does not show (hidden by the person or the bot).
        let byKey = Dictionary(RelayAppsComposition.ordered(manager.layout, appExists: { manager.app($0) != nil }).map { (RelevanceEngine.target(of: $0)?.key ?? "browser", $0) }, uniquingKeysWith: { first, _ in first })
        for hidden in composed.hidden {
            if let item = byKey[hidden.key] {
                add(item, relevanceHidden: true)
            }
        }
        for app in manager.apps where manager.hasPage(app.id) {
            add(.app(app.id), hiddenIcon: true)
        }
        return out
    }

    @MainActor
    static func item(_ item: RelayAppsGridItem, manager: RelayAppsManager, hiddenIcon: Bool, relevanceHidden: Bool) -> RelayAppsDrawerItem? {
        switch item {
        case .browser:
            return RelayAppsDrawerItem(key: "browser", kind: .browser, name: RelayAppsStrings.current.browser, gridItem: item)
        case let .app(id):
            guard let app = manager.app(id) else { return nil }
            return RelayAppsDrawerItem(key: "app:\(id)", kind: .app, name: app.name, hiddenIcon: hiddenIcon, relevanceHidden: relevanceHidden, widgetOnly: !manager.hasPage(id), gridItem: item)
        case let .widget(appId, widget, _):
            guard let app = manager.app(appId), let spec = manager.layout.widget(appId, widget) else { return nil }
            return RelayAppsDrawerItem(key: "widget:\(appId)/\(widget)", kind: .widget, name: spec.name, app: app.name, relevanceHidden: relevanceHidden, gridItem: item)
        }
    }
}

/// The drawer's detents and snapping, pure (docs/relay-apps-drawer.md, "Detents"; Android's `AppsDrawerDetents` reads
/// the same fixture). y is the sheet's top edge from the window's top, in points; velocity in points per second, down
/// positive.
public struct RelayAppsDrawerDetents: Equatable {
    public enum Detent: String, CaseIterable {
        case full
        case half
        case closed
    }

    /// iOS's sheet decay: a release projects `velocity × projection` points on.
    public static let projection: CGFloat = 0.2
    public static let rubberCoefficient: CGFloat = 0.55
    /// The sheet closes when the projected top is below the lowest detent by this share of that detent's height.
    public static let closeShare: CGFloat = 0.25
    /// Content-based within 45–62 %; when the content through the first widget row needs more (an L), the cap widens
    /// to fit it, up to 80 % (the same as a clamp to 45–80 %; Android's AppsDrawerDetents has the same rule).
    public static let halfRange: ClosedRange<CGFloat> = 0.45 ... 0.80
    public static let halfFallback: CGFloat = 0.52
    public static let fullGap: CGFloat = 8.0

    public let height: CGFloat
    /// nil: no full detent (everything fits at half).
    public let fullY: CGFloat?
    /// nil: no half detent (compact height: full only).
    public let halfY: CGFloat?

    /// `contentHalf`: the content's height through the top widgets (nil: unknown, 52% of the height);
    /// `compactHeight`: landscape phone (full only); `singleDetent`: everything fits at half (half only).
    public init(height: CGFloat, safeTop: CGFloat, safeBottom: CGFloat, contentHalf: CGFloat?, compactHeight: Bool, singleDetent: Bool) {
        self.height = height
        let full = safeTop + RelayAppsDrawerDetents.fullGap
        if compactHeight {
            self.fullY = full
            self.halfY = nil
            return
        }
        let range = RelayAppsDrawerDetents.halfRange
        let halfHeight: CGFloat
        if let contentHalf {
            halfHeight = min(height * range.upperBound, max(height * range.lowerBound, contentHalf + safeBottom))
        } else {
            halfHeight = height * RelayAppsDrawerDetents.halfFallback
        }
        self.halfY = max(full, height - halfHeight)
        self.fullY = singleDetent ? nil : full
    }

    /// The open detents, top first.
    public var detents: [Detent] {
        return [self.fullY.map { _ in Detent.full }, self.halfY.map { _ in Detent.half }].compactMap { $0 }
    }

    /// The detent the sheet opens at: half, or full when there is no half.
    public var initial: Detent {
        return self.halfY != nil ? .half : .full
    }

    public func y(_ detent: Detent) -> CGFloat {
        switch detent {
        case .full:
            return self.fullY ?? self.halfY ?? self.height
        case .half:
            return self.halfY ?? self.fullY ?? self.height
        case .closed:
            return self.height
        }
    }

    private var lowestY: CGFloat {
        return self.halfY ?? self.fullY ?? self.height
    }

    private var topY: CGFloat {
        return self.fullY ?? self.halfY ?? self.height
    }

    /// A release below this (projected) closes the sheet.
    public var closeThreshold: CGFloat {
        return self.lowestY + (self.height - self.lowestY) * RelayAppsDrawerDetents.closeShare
    }

    /// Where a release at `y` with `velocity` goes: the projected position's nearest detent, closed below the close
    /// threshold; a downward release from full never skips half.
    public func target(from: Detent, y: CGFloat, velocity: CGFloat) -> Detent {
        let projected = y + velocity * RelayAppsDrawerDetents.projection
        var target: Detent
        if projected > self.closeThreshold {
            target = .closed
        } else {
            target = self.detents.min(by: { abs(self.y($0) - projected) < abs(self.y($1) - projected) }) ?? .closed
        }
        // From full a release never skips half (a flick, or a slow drag past the close threshold).
        if from == .full && target == .closed && self.halfY != nil && self.fullY != nil {
            target = .half
        }
        return target
    }

    /// The top edge shown for a drag to `y`: a rubber band above the top detent, none below.
    public func rubber(_ y: CGFloat) -> CGFloat {
        let top = self.topY
        guard y < top else {
            return y
        }
        let x = top - y
        let d = self.height
        return top - (1.0 - 1.0 / (x * RelayAppsDrawerDetents.rubberCoefficient / d + 1.0)) * d
    }
}
