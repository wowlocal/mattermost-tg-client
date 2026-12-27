import Foundation

/// What the Apps tab shows, in its order (docs/relay-apps-layout.md, the relevance design §2.5), out of the grid so the
/// Apps drawer (docs/relay-apps-drawer.md) shows the same list: the stored layout's tiles whose app (and widget) still
/// exist, the widgets first when a bot's layout asked for it (`widgets_first`), then the relevance composition (hidden
/// tiles leave, pinned and promoted ones come to the front, demoted ones go last). The stored layout never changes.
public enum RelayAppsComposition {
    /// The stored tiles that still exist, in the layout's order (`widgets_first`: the widgets, then the icons and the
    /// Browser, each in its order). Pure.
    public static func ordered(_ layout: RelayAppsLayoutState, appExists: (String) -> Bool) -> [RelayAppsGridItem] {
        let items = layout.items.filter { item in
            switch item {
            case .browser:
                return true
            case let .app(id):
                return appExists(id)
            case let .widget(app, widget, _):
                return appExists(app) && layout.widget(app, widget) != nil
            }
        }
        if layout.widgetsFirst == true {
            return items.filter { $0.widgetKey != nil } + items.filter { $0.widgetKey == nil }
        }
        return items
    }

    /// The composed list of `manager`'s Apps tab. `verdicts`: those the caller keeps while it is looked at (nil: take
    /// them now; the result carries the ones used).
    @MainActor
    public static func compose(manager: RelayAppsManager, relevance: RelayAppsRelevance, verdicts: [String: RelevanceVerdict]?) -> RelayAppsRelevance.AppsComposition {
        let ordered = self.ordered(manager.layout, appExists: { manager.app($0) != nil })
        let verdicts = verdicts ?? relevance.appsVerdicts(for: ordered)
        return relevance.composeApps(ordered, layout: manager.layout, verdicts: verdicts)
    }
}
