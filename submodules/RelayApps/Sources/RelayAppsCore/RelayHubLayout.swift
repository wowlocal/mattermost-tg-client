import Foundation
import CoreGraphics

/// The person's arrangement of the Hub on this device (docs/relay-nav-activity-hub.md, §5.3), kept in
/// `relay-hub/<account>/layout.json`: the widgets they moved, in order, and the sizes they chose. A bot's replace keeps
/// the widget's id, so its position and size stay.
public struct RelayHubLayoutState: Codable, Equatable {
    /// The ids the person moved, the last moved first (Move to Top puts an id at the front).
    public var order: [String] = []
    /// When the person last moved a widget: widgets created after it are new and go on top of the moved ones.
    public var orderedAt: Date?
    /// The person's size overrides (used only while the bot allows that size).
    public var sizes: [String: RelayHubSize] = [:]
    /// The person's Smart Hub switch (nil: on).
    public var smart: Bool?
    /// The tiles shown at the last appearance (relevance stickiness).
    public var lastShown: [String]?
    /// What the person has seen of each card (its content key, `RelayHubStore.seenKey`): a card whose key differs is
    /// new and shows until seen (SPEC §4, "Hub composition: new cards"). Nil until the first list on this device,
    /// which is not news.
    public var seen: [String: String]?

    public init(order: [String] = [], orderedAt: Date? = nil, sizes: [String: RelayHubSize] = [:]) {
        self.order = order
        self.orderedAt = orderedAt
        self.sizes = sizes
    }

    public mutating func moveToTop(_ id: String, now: Date) {
        self.order.removeAll { $0 == id }
        self.order.insert(id, at: 0)
        self.orderedAt = now
    }

    /// Nil goes back to the bot's size.
    public mutating func setSize(_ size: RelayHubSize?, for id: String) {
        self.sizes[id] = size
    }

    /// Forgets the ids that are no longer anywhere in the person's Hub (removed, expired and purged).
    public mutating func prune(keeping ids: Set<String>) {
        self.order.removeAll { !ids.contains($0) }
        self.sizes = self.sizes.filter { ids.contains($0.key) }
        self.seen = self.seen?.filter { ids.contains($0.key) }
    }
}

/// One tile as the panel shows it.
public struct RelayHubTile: Equatable {
    public var widget: RelayHubWidget
    /// The person's size when the bot allows it, else the bot's.
    public var size: RelayHubSize
    public var stale: Bool
    /// The person moved it (its place is theirs, not the relevance score's).
    public var moved: Bool
    public var verdict: RelayWidgetRelevanceVerdict
    /// Always Show (the relevance engine's pin on this device): first, never squeezed out; a pin glyph in the corner.
    public var pinned: Bool = false
    /// The verdict's reason when a rule placed the tile (the menu's title line).
    public var reason: String?
    /// `pinned`, `smart`, `manual` (Smart Hub off), or `static` (no engine).
    public var section: String = "static"

    public var id: String {
        return self.widget.id
    }
}

/// Why a widget is not in the panel (the DEBUG state, `hub_snapshot`'s report).
public enum RelayHubHiddenReason: String {
    case muted
    case expired
    case relevance
}

public enum RelayHubArrangement {
    /// The score of a widget its provider did not score (the relevance spec: no spec = priority 50).
    public static let defaultScore: Double = 50.0

    /// The visible tiles, in order: widgets new since the person's last move (by score, then newest) on top, then the
    /// moved ones in the person's order, then every other widget by relevance score (unscored = 50), then newest
    /// `created_at`.
    /// Muted, expired and relevance-hidden widgets are left out.
    public static func tiles(widgets: [RelayHubWidget], layout: RelayHubLayoutState, relevance: RelayWidgetRelevance, now: Date) -> [RelayHubTile] {
        var verdicts: [String: RelayWidgetRelevanceVerdict] = [:]
        var visible: [RelayHubWidget] = []
        for widget in widgets {
            guard self.hiddenReason(widget, relevance: relevance, now: now, verdict: &verdicts[widget.id]) == nil else {
                continue
            }
            visible.append(widget)
        }
        let moved = Set(layout.order)
        let byId = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let unmoved = visible.filter { !moved.contains($0.id) }
        let isNew: (RelayHubWidget) -> Bool = { widget in
            guard let orderedAt = layout.orderedAt else {
                return false
            }
            return widget.createdAt > orderedAt
        }
        // A widget without a score ranks as the relevance spec's default priority (50).
        let ranked: ([RelayHubWidget]) -> [RelayHubWidget] = { list in
            return list.sorted { a, b in
                let sa = verdicts[a.id]?.score ?? RelayHubArrangement.defaultScore
                let sb = verdicts[b.id]?.score ?? RelayHubArrangement.defaultScore
                if sa != sb {
                    return sa > sb
                }
                if a.createdAt != b.createdAt {
                    return a.createdAt > b.createdAt
                }
                return a.id < b.id
            }
        }
        var ordered: [RelayHubWidget] = ranked(unmoved.filter(isNew))
        ordered += layout.order.compactMap { byId[$0] }
        ordered += ranked(unmoved.filter { !isNew($0) })
        return ordered.map { widget in
            return RelayHubTile(widget: widget, size: self.size(of: widget, layout: layout), stale: widget.isStale(now: now), moved: moved.contains(widget.id), verdict: verdicts[widget.id] ?? .visible)
        }
    }

    public static func size(of widget: RelayHubWidget, layout: RelayHubLayoutState) -> RelayHubSize {
        if let chosen = layout.sizes[widget.id], widget.sizes.contains(chosen) {
            return chosen
        }
        return widget.size
    }

    /// Why the widget is left out, nil when it shows. `verdict` gets the provider's answer when it was asked.
    public static func hiddenReason(_ widget: RelayHubWidget, relevance: RelayWidgetRelevance, now: Date, verdict: inout RelayWidgetRelevanceVerdict?) -> RelayHubHiddenReason? {
        if widget.muted {
            return .muted
        }
        if widget.isExpired(now: now) {
            return .expired
        }
        let answer = relevance.relevance(of: RelayWidgetRelevanceSubject(surface: .hub, id: widget.id, bot: widget.bot, title: widget.title, relevance: widget.relevance, createdAt: widget.createdAt, updatedAt: widget.updatedAt), now: now)
        verdict = answer
        return answer.visible ? nil : .relevance
    }

    /// When the arrangement changes by the clock alone after `now`: a widget expires or goes stale, or a provider
    /// asked to be asked again.
    public static func nextChange(widgets: [RelayHubWidget], relevance: RelayWidgetRelevance, now: Date) -> Date? {
        var dates: [Date] = []
        for widget in widgets where !widget.muted {
            if let date = widget.nextClockChange(after: now) {
                dates.append(date)
            }
            if !widget.isExpired(now: now), let recheck = relevance.relevance(of: RelayWidgetRelevanceSubject(surface: .hub, id: widget.id, bot: widget.bot, title: widget.title, relevance: widget.relevance, createdAt: widget.createdAt, updatedAt: widget.updatedAt), now: now).recheckAt, recheck > now {
                dates.append(recheck)
            }
        }
        return dates.min()
    }
}

/// The panel's geometry: two columns with `inset` at the sides and `spacing` between, tiles 96 pt high. On a 402 pt
/// phone: s = 171 × 96, m = 362 × 96.
public struct RelayHubMetrics: Equatable {
    public static let tileHeight: CGFloat = 96.0
    public static let inset: CGFloat = 20.0
    public static let spacing: CGFloat = 20.0
    public static let rowSpacing: CGFloat = 12.0
    public static let cornerRadius: CGFloat = 22.0

    public var width: CGFloat

    public init(width: CGFloat) {
        self.width = width
    }

    public var contentWidth: CGFloat {
        return max(0.0, self.width - RelayHubMetrics.inset * 2.0)
    }

    public func tileSize(_ size: RelayHubSize) -> CGSize {
        switch size {
        case .m:
            return CGSize(width: self.contentWidth, height: RelayHubMetrics.tileHeight)
        case .s:
            return CGSize(width: floor((self.contentWidth - RelayHubMetrics.spacing) / 2.0), height: RelayHubMetrics.tileHeight)
        }
    }

    /// The tiles' frames in order (a flow: `m` takes a row, two `s` share one, an `s` before an `m` sits alone on the
    /// left), and the height they take.
    public func frames(_ sizes: [RelayHubSize]) -> (frames: [CGRect], height: CGFloat) {
        var frames: [CGRect] = []
        var y: CGFloat = 0.0
        var halfOpen = false
        for size in sizes {
            let tile = self.tileSize(size)
            switch size {
            case .m:
                if halfOpen {
                    y += RelayHubMetrics.tileHeight + RelayHubMetrics.rowSpacing
                    halfOpen = false
                }
                frames.append(CGRect(origin: CGPoint(x: RelayHubMetrics.inset, y: y), size: tile))
                y += RelayHubMetrics.tileHeight + RelayHubMetrics.rowSpacing
            case .s:
                if halfOpen {
                    frames.append(CGRect(origin: CGPoint(x: RelayHubMetrics.inset + self.contentWidth - tile.width, y: y), size: tile))
                    y += RelayHubMetrics.tileHeight + RelayHubMetrics.rowSpacing
                    halfOpen = false
                } else {
                    frames.append(CGRect(origin: CGPoint(x: RelayHubMetrics.inset, y: y), size: tile))
                    halfOpen = true
                }
            }
        }
        if halfOpen {
            y += RelayHubMetrics.tileHeight + RelayHubMetrics.rowSpacing
        }
        return (frames, max(0.0, y - RelayHubMetrics.rowSpacing))
    }
}
