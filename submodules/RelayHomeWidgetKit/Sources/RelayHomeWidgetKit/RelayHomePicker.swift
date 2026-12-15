import Foundation

/// The Edit Widget list and its default (docs/relay-home-widgets.md, D3). Pure.
public enum RelayHomePicker {
    /// Home cards first (newest first), then Hub cards (newest first), then Apps widgets grouped by app (app, then
    /// widget title).
    public static func order(_ items: [RelayHomeItem]) -> [RelayHomeItem] {
        func rank(_ item: RelayHomeItem) -> Int {
            switch item.kind {
            case .card:
                return item.placement == "home" ? 0 : 1
            case .app:
                return 2
            }
        }
        return items.sorted { a, b in
            let ra = rank(a)
            let rb = rank(b)
            if ra != rb {
                return ra < rb
            }
            if ra == 2 {
                let appA = a.app ?? ""
                let appB = b.app ?? ""
                if appA != appB {
                    return appA < appB
                }
                if a.title != b.title {
                    return a.title.localizedStandardCompare(b.title) == .orderedAscending
                }
                return a.key < b.key
            }
            if a.updatedAt != b.updatedAt {
                return a.updatedAt > b.updatedAt
            }
            return a.key < b.key
        }
    }

    /// The widget's default source: the one the person just chose to add in Relay (still in the catalog), else the
    /// newest home card, else none (the unconfigured state).
    public static func defaultKey(catalog: RelayHomeCatalog, pending: String?) -> String? {
        if let pending, catalog.item(pending) != nil {
            return pending
        }
        return self.order(catalog.items).first(where: { $0.kind == .card && $0.placement == "home" })?.key
    }
}
