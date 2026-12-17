import Foundation

/// The person's own tabs in one stable order (docs/relay-browser-ui-v4.md, UI4-1): the order a swipe on the bottom
/// address bar walks and «Ваши» in the tab overview lists. Safari's model: a new tab goes to the end, switching never
/// reorders, a closed tab leaves its place. The ids are the overview's own-tab ids (`RelayTabOverviewController.ownId`).
///
/// Telegram's minimized strip reorders on every minimize (the last minimized is the newest), so the order cannot be read
/// from it: it is kept here and synced with the browsers that are alive.
public struct TabStrip: Equatable, Sendable {
    public private(set) var order: [String]

    public init(order: [String] = []) {
        self.order = order
    }

    /// Forgets the tabs that are gone and appends the new ones at the end, in the order given. `keep`: tabs that are not
    /// listed now but still exist (a browser between Telegram's strip and the navigation while it minimizes or comes
    /// back): they keep their place, or the order would change under the person's finger.
    public mutating func sync(live: [String], keep: Set<String> = []) {
        let alive = Set(live).union(keep)
        var order = self.order.filter { alive.contains($0) }
        var known = Set(order)
        for id in live where !known.contains(id) {
            order.append(id)
            known.insert(id)
        }
        self.order = order
    }

    /// A closed tab leaves the order at once (not at the next sync).
    public mutating func remove(_ id: String) {
        self.order.removeAll { $0 == id }
    }

    /// `ids` in the strip's order (unknown ones at the end, in the order given).
    public func ordered(_ ids: [String]) -> [String] {
        let rank = Dictionary(self.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.enumerated().sorted { lhs, rhs in
            let l = rank[lhs.element] ?? (self.order.count + lhs.offset)
            let r = rank[rhs.element] ?? (self.order.count + rhs.offset)
            return l < r
        }.map { $0.element }
    }

    public enum Direction: Hashable, Sendable {
        /// The tab to the left: the finger moves right.
        case previous
        /// The tab to the right: the finger moves left.
        case next
    }

    public enum Neighbor: Hashable, Sendable {
        case tab(String)
        /// Past the last tab: a new tab on the start page (Safari's swipe left on the last tab).
        case newTab
        /// Nothing that way: the bar springs back.
        case none
    }

    /// The tab a swipe from `current` reaches. A current tab that is not in the strip (an agent's page) has none:
    /// the swipe is the person's own tabs only. The start page past the last tab only when that tab is not a start page
    /// itself (`currentIsBlank`): swiping left from an empty new tab does not stack more empty tabs.
    /// `among`: the tabs that can be shown now (nil: all); the others are skipped.
    public func neighbor(of current: String, _ direction: Direction, currentIsBlank: Bool = false, among: Set<String>? = nil) -> Neighbor {
        let order = self.order.filter { $0 == current || among?.contains($0) ?? true }
        guard let index = order.firstIndex(of: current) else {
            return .none
        }
        switch direction {
        case .previous:
            return index > 0 ? .tab(order[index - 1]) : .none
        case .next:
            if index + 1 < order.count {
                return .tab(order[index + 1])
            }
            return currentIsBlank ? .none : .newTab
        }
    }

    // MARK: The gesture

    /// A horizontal swipe on the bar switches when it went a third of the way or was flicked (Safari's feel), and only
    /// toward a neighbor; `translation` and `velocity` are the finger's (positive: to the right).
    public static func commits(translation: Double, velocity: Double, width: Double) -> Direction? {
        guard width > 0 else {
            return nil
        }
        let flick = 500.0
        let distance = width / 3.0
        if translation < 0, translation < -distance || (velocity < -flick && translation < -12.0) {
            return velocity > flick ? nil : .next
        }
        if translation > 0, translation > distance || (velocity > flick && translation > 12.0) {
            return velocity < -flick ? nil : .previous
        }
        return nil
    }

    /// The bar's offset for a finger at `translation`: 1:1 toward a neighbor, rubber-banded (UIScrollView's constant)
    /// where there is none.
    public static func offset(translation: Double, hasNeighbor: Bool, width: Double) -> Double {
        if hasNeighbor || width <= 0 {
            return translation
        }
        let sign: Double = translation < 0 ? -1.0 : 1.0
        let x = abs(translation)
        let c = 0.55
        return sign * (1.0 - 1.0 / (x * c / width + 1.0)) * width
    }

    /// A swipe up on the bar opens the tab overview (Safari) past 44 pt or on a flick; `translation` and `velocity`
    /// are negative upward.
    public static func opensOverview(translation: Double, velocity: Double) -> Bool {
        return translation < -44.0 || (velocity < -600.0 && translation < -10.0)
    }
}
