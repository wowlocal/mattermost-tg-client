import Foundation
import UIKit

// The Hub composed by relevance (relevance design §2.6, §5; P4): when the account's relevance engine runs and the
// person's Smart Hub is on, the panel is `RelevanceCompose.hub` over the engine's verdicts and the bots' active scenes:
// pinned tiles first in the person's order, then every visible widget by priority into a slot budget (6 half-row units
// on a phone, 8 on a tablet), the rest behind "N more", and "Hidden for now" with the bots' reasons. Smart Hub off (or no
// engine: the Lab, a plugin without relevance) is the nav design's static Hub (`RelayHubArrangement`).

/// What the Hub needs from the relevance engine (Relay: the account's `RelayAppsRelevance`; tests: a fake).
@MainActor
public protocol RelayHubRelevanceSource: AnyObject {
    /// Verdicts by the Hub's widget ids (`<bot>.<slug>`); a missing one is "no spec".
    func hubVerdicts(for ids: [String]) -> [String: RelevanceVerdict]
    /// Each bot's active Hub scene.
    func hubScenes() -> [String: RelevanceActiveScene]
    /// The person's pinned Hub widgets on this device, in their order (widget ids).
    var hubPins: [String] { get }
    func hubPin(_ id: String, at index: Int?)
    func hubUnpin(_ id: String)
    func hubSnooze(_ id: String, _ option: RelevancePerson.SnoozeOption)
    func hubEndSnooze(_ id: String)
    func hubShowLess(_ id: String)
    func hubShowNow(_ id: String)
    /// "back …" for a hidden widget (relevance SPEC §5): nil when it will not show again at `until`.
    func hubReturnLabel(_ id: String, until: Date?, reason: String?) -> String?
}

extension RelayHubRelevanceSource {
    public func hubReturnLabel(_ id: String, until: Date?, reason: String?) -> String? {
        return nil
    }
}

/// The account's engine as the Hub's source.
@MainActor
final class RelayAppsRelevanceHubSource: RelayHubRelevanceSource {
    let relevance: RelayAppsRelevance

    init(relevance: RelayAppsRelevance) {
        self.relevance = relevance
    }

    func hubVerdicts(for ids: [String]) -> [String: RelevanceVerdict] {
        return self.relevance.engine.hubVerdicts(for: ids)
    }

    func hubScenes() -> [String: RelevanceActiveScene] {
        return self.relevance.engine.activeScenes()
    }

    var hubPins: [String] {
        return self.relevance.engine.person.state.pins.compactMap { key -> String? in
            guard case let .hub(id)? = RelevanceTarget(key: key) else {
                return nil
            }
            return id
        }
    }

    func hubPin(_ id: String, at index: Int?) {
        self.relevance.engine.person.pin(.hub(id: id), at: index)
    }

    func hubUnpin(_ id: String) {
        self.relevance.unpin(.hub(id: id))
    }

    func hubSnooze(_ id: String, _ option: RelevancePerson.SnoozeOption) {
        self.relevance.snooze(.hub(id: id), option)
    }

    func hubEndSnooze(_ id: String) {
        self.relevance.endSnooze(.hub(id: id))
    }

    func hubShowLess(_ id: String) {
        self.relevance.showLess(.hub(id: id))
    }

    func hubShowNow(_ id: String) {
        self.relevance.showNow(.hub(id: id))
    }

    func hubReturnLabel(_ id: String, until: Date?, reason: String?) -> String? {
        return self.relevance.engine.returnLabel(.hub(id: id), surface: .hub, until: until.map { $0.timeIntervalSince1970 * 1000 }, reason: reason)
    }
}

/// A Hub widget relevance (or a scene) took off the panel: "Hidden for now".
public struct RelayHubHiddenTile: Equatable {
    public var widget: RelayHubWidget
    public var reason: String?
    public var until: Date?
    /// `rule`, `snooze`, `scene`, `person`, `group`.
    public var by: String

    public var snoozed: Bool {
        return self.by == RelevanceVerdict.By.snooze.rawValue
    }
}

/// The panel's content at one appearance.
public struct RelayHubComposed: Equatable {
    /// The panel, in order.
    public var tiles: [RelayHubTile]
    /// What did not fit, behind "N more".
    public var more: [RelayHubTile]
    public var hidden: [RelayHubHiddenTile]
    /// Half-row units used and the budget (0: no budget, the static Hub).
    public var units: Int
    public var capacity: Int
    /// Composed by the engine (Smart Hub on and an engine running).
    public var smart: Bool
    /// The bots of the first three tiles (the hint's avatars).
    public var hintBots: [String]
    /// The reason of the most urgent visible widget with priority 90 or more (the hint's label).
    public var hintLabel: String?
    /// The bots' active scenes (id and name), for the debug state.
    public var scenes: [String: String]

    public static let empty = RelayHubComposed(tiles: [], more: [], hidden: [], units: 0, capacity: 0, smart: false, hintBots: [], hintLabel: nil, scenes: [:])

    /// Anything to show (the pull, the hint, the menu row exist).
    public var isEmpty: Bool {
        return self.tiles.isEmpty && self.more.isEmpty
    }
}

public enum RelayHubComposer {
    /// The slot budget of this device: 6 half-row units on a phone, 8 on a tablet.
    @MainActor
    public static var deviceCapacity: Int {
        return UIDevice.current.userInterfaceIdiom == .pad ? RelevanceCompose.HubOptions.tabletCapacity : RelevanceCompose.HubOptions.phoneCapacity
    }

    /// The engine's composition. `pins`: the person's pinned widget ids in order; `previous`: the tiles shown at the
    /// last appearance (they get the stickiness bonus).
    public static func compose(widgets: [RelayHubWidget], layout: RelayHubLayoutState, pins: [String], verdicts: [String: RelevanceVerdict], scenes: [String: RelevanceActiveScene], capacity: Int, smart: Bool, previous: [String], fresh: Set<String> = [], now: Date) -> RelayHubComposed {
        // The person's order: the static Hub's (their moves, then newest), every live widget (not muted, not expired).
        let base = RelayHubArrangement.tiles(widgets: widgets, layout: layout, relevance: RelayDefaultWidgetRelevance(), now: now)
        let byId = Dictionary(base.map { ($0.id, $0.widget) }, uniquingKeysWith: { a, _ in a })
        let pinned = pins.filter { byId[$0] != nil }
        let pinnedSet = Set(pinned)
        let ordered = pinned.compactMap { byId[$0] } + base.map(\.widget).filter { !pinnedSet.contains($0.id) }
        let items = ordered.map { widget -> RelevanceCompose.HubTile in
            var personSize: String?
            if let chosen = layout.sizes[widget.id], widget.sizes.contains(chosen) {
                personSize = chosen.rawValue
            }
            return RelevanceCompose.HubTile(id: widget.id, bot: widget.bot, slug: widget.slug, sizes: widget.sizes.map(\.rawValue), size: widget.size.rawValue, pinned: pinnedSet.contains(widget.id), personSize: personSize, fresh: fresh.contains(widget.id))
        }
        let result = RelevanceCompose.hub(items, verdicts: verdicts, options: .init(capacity: capacity, smart: smart, previous: previous, scenes: scenes))
        let tile: (RelevanceCompose.HubPlaced) -> RelayHubTile? = { placed in
            guard let widget = byId[placed.id] else {
                return nil
            }
            // The Hub draws s and m: a large hint is drawn wide.
            let size = RelayHubSize(rawValue: placed.size) ?? (placed.size == "l" ? .m : widget.size)
            let verdict = verdicts[placed.id]
            return RelayHubTile(widget: widget, size: size, stale: widget.isStale(now: now), moved: placed.section == .pinned, verdict: RelayWidgetRelevanceVerdict(visible: true, score: Double(placed.priority), recheckAt: verdict?.untilDate, reason: placed.reason), pinned: placed.section == .pinned, reason: verdict?.by == .rule ? placed.reason : nil, section: placed.section.rawValue)
        }
        let hidden = result.hidden.compactMap { item -> RelayHubHiddenTile? in
            guard let widget = byId[item.key] else {
                return nil
            }
            return RelayHubHiddenTile(widget: widget, reason: item.reason, until: item.until.map { Date(timeIntervalSince1970: $0 / 1000.0) }, by: item.by.rawValue)
        }
        return RelayHubComposed(tiles: result.tiles.compactMap(tile), more: result.more.compactMap(tile), hidden: hidden, units: result.units, capacity: capacity, smart: smart, hintBots: result.hintBots, hintLabel: smart ? result.hintLabel : nil, scenes: scenes.mapValues(\.name))
    }

    /// The static Hub (Smart Hub off, or no engine): `RelayHubArrangement` with the store's provider, no budget.
    public static func arranged(widgets: [RelayHubWidget], layout: RelayHubLayoutState, relevance: RelayWidgetRelevance, now: Date) -> RelayHubComposed {
        let tiles = RelayHubArrangement.tiles(widgets: widgets, layout: layout, relevance: relevance, now: now)
        var hidden: [RelayHubHiddenTile] = []
        for widget in widgets where !widget.muted && !widget.isExpired(now: now) {
            var verdict: RelayWidgetRelevanceVerdict?
            if RelayHubArrangement.hiddenReason(widget, relevance: relevance, now: now, verdict: &verdict) == .relevance {
                hidden.append(RelayHubHiddenTile(widget: widget, reason: verdict?.reason, until: verdict?.recheckAt, by: RelevanceVerdict.By.rule.rawValue))
            }
        }
        var bots: [String] = []
        for tile in tiles.sorted(by: { $0.widget.updatedAt > $1.widget.updatedAt }) where !bots.contains(tile.widget.bot) {
            bots.append(tile.widget.bot)
            if bots.count == 3 {
                break
            }
        }
        return RelayHubComposed(tiles: tiles, more: [], hidden: hidden, units: tiles.reduce(0) { $0 + ($1.size == .m ? 2 : 1) }, capacity: 0, smart: false, hintBots: bots, hintLabel: nil, scenes: [:])
    }
}

extension RelayHubComposed {
    /// The debug remote's `hub do=compose`.
    public var debugJSON: [String: Any] {
        let tile: (RelayHubTile) -> [String: Any] = { tile in
            return ["id": tile.id, "slug": tile.widget.slug, "bot": tile.widget.bot, "size": tile.size.rawValue, "section": tile.section, "priority": tile.verdict.score.map { Int($0) } ?? 50, "reason": tile.reason ?? NSNull(), "pinned": tile.pinned, "stale": tile.stale]
        }
        return [
            "smart": self.smart,
            "capacity": self.capacity,
            "units": self.units,
            "tiles": self.tiles.map(tile),
            "more": self.more.map(tile),
            "hidden": self.hidden.map { ["id": $0.widget.id, "slug": $0.widget.slug, "reason": $0.reason ?? NSNull(), "by": $0.by, "until": $0.until.map { Int64($0.timeIntervalSince1970 * 1000.0) } ?? NSNull()] as [String: Any] },
            "hint_bots": self.hintBots,
            "hint_label": self.hintLabel ?? NSNull(),
            "scenes": self.scenes,
        ]
    }
}
