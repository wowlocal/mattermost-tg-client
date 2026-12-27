import Foundation

/// What a surface shows, from the stored arrangement and the verdicts (design §2.5, §2.6). Pure: it never rewrites the
/// stored layout, and the same inputs give the same answer. Verdicts are keyed by the items' own keys; a missing one
/// is "no spec" (shown, priority 50). The person's choices are already in the verdicts (`RelevancePersonState.apply`);
/// a pinned item is also flagged on the item, and a pin wins here too.
public enum RelevanceCompose {
    /// A tile that left a surface, for "Hidden for now" (§5.1).
    public struct Hidden: Equatable {
        public var key: String
        public var reason: String?
        /// When it can come back (ms), from the verdict's `until`.
        public var until: Double?
        public var by: RelevanceVerdict.By

        public init(key: String, reason: String?, until: Double?, by: RelevanceVerdict.By) {
            self.key = key
            self.reason = reason
            self.until = until
            self.by = by
        }
    }

    // MARK: - The Apps tab (§2.5)

    public struct AppsTile: Equatable {
        /// The verdicts' key for this tile (`RelevanceTarget.key`).
        public var key: String
        public var pinned: Bool
        /// Never hidden or moved (the Browser).
        public var fixed: Bool
        /// The person's Size choice on this device.
        public var personSize: String?
        /// The layout's size.
        public var size: String?
        /// The sizes the widget declares.
        public var sizes: [String]

        public init(key: String, pinned: Bool = false, fixed: Bool = false, personSize: String? = nil, size: String? = nil, sizes: [String] = []) {
            self.key = key
            self.pinned = pinned
            self.fixed = fixed
            self.personSize = personSize
            self.size = size
            self.sizes = sizes
        }
    }

    public struct AppsOptions: Equatable {
        /// Promoted tiles lifted to the front: two on a phone, four on a tablet (owner decision 2).
        public var promote: Int
        /// The tab menu's "Suggestions on top": off, rules only hide and resize.
        public var suggestionsOnTop: Bool

        public init(promote: Int = 2, suggestionsOnTop: Bool = true) {
            self.promote = promote
            self.suggestionsOnTop = suggestionsOnTop
        }

        public static let phone = AppsOptions(promote: 2)
        public static let tablet = AppsOptions(promote: 4)
    }

    public struct AppsPlaced: Equatable {
        public var key: String
        public var size: String?
        public var priority: Int
        public var reason: String?
        public var pinned: Bool
        /// Lifted to the front.
        public var promoted: Bool
        /// Sent to the end.
        public var demoted: Bool
    }

    public struct AppsResult: Equatable {
        /// In display order.
        public var tiles: [AppsPlaced]
        public var hidden: [Hidden]
    }

    /// `items` in the stored layout's order. A hidden, unpinned tile leaves the grid (the grid closes the gap); of the
    /// visible unpinned tiles with priority 70 or more the best `promote` move to the front, after the Browser and a
    /// leading run of pinned tiles; tiles with priority 30 or less move to the end in layout order; everything else
    /// keeps its stored place. Size: the person's, else the verdict's (if declared), else the layout's.
    public static func apps(_ items: [AppsTile], verdicts: [String: RelevanceVerdict], options: AppsOptions = .phone) -> AppsResult {
        var hidden: [Hidden] = []
        var body: [(index: Int, tile: AppsPlaced, lead: Bool)] = []
        var promotedAll: [(index: Int, tile: AppsPlaced, rank: Int)] = []
        var demoted: [AppsPlaced] = []
        for (index, item) in items.enumerated() {
            let v = verdicts[item.key] ?? .noSpec
            let verdictSize = v.size.flatMap { item.sizes.contains($0) ? $0 : nil }
            let size = item.personSize ?? verdictSize ?? item.size
            var tile = AppsPlaced(key: item.key, size: size, priority: v.priority, reason: v.reason, pinned: item.pinned, promoted: false, demoted: false)
            if item.fixed || item.pinned {
                if item.fixed {
                    tile.size = item.size
                }
                body.append((index, tile, true))
                continue
            }
            if !v.show {
                hidden.append(Hidden(key: item.key, reason: v.reason, until: v.until, by: v.by))
                continue
            }
            if options.suggestionsOnTop && options.promote > 0 && v.isPromoted {
                promotedAll.append((index, tile, v.orderPriority))
            } else if options.suggestionsOnTop && v.isDemoted {
                tile.demoted = true
                demoted.append(tile)
            } else {
                body.append((index, tile, false))
            }
        }
        promotedAll.sort { $0.rank != $1.rank ? $0.rank > $1.rank : $0.index < $1.index }
        let promoted = promotedAll.prefix(options.promote).map { entry -> AppsPlaced in
            var tile = entry.tile
            tile.promoted = true
            return tile
        }
        // Promoted tiles that found no place at the front stay where the layout has them.
        for entry in promotedAll.dropFirst(options.promote) {
            body.append((entry.index, entry.tile, false))
        }
        body.sort { $0.index < $1.index }
        var lead = 0
        while lead < body.count && body[lead].lead {
            lead += 1
        }
        let tiles = body[..<lead].map(\.tile) + promoted + body[lead...].map(\.tile) + demoted
        return AppsResult(tiles: tiles, hidden: hidden)
    }

    /// The visible keys, highest priority first, then in the given order (the bot-DM Apps menu's widgets and the Apps
    /// button's peeks, §2.5).
    public static func ranked(_ keys: [String], verdicts: [String: RelevanceVerdict]) -> [String] {
        return keys.enumerated()
            .compactMap { entry -> (Int, String, Int)? in
                let v = verdicts[entry.element] ?? .noSpec
                return v.show ? (entry.offset, entry.element, v.orderPriority) : nil
            }
            .sorted { $0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0 }
            .map(\.1)
    }

    // MARK: - The Hub (§2.6)

    /// Half-row units of a Hub size: s = 1, m = 2, l = 4.
    public static func hubUnits(_ size: String) -> Int {
        switch size {
        case "m": return 2
        case "l": return 4
        default: return 1
        }
    }

    private static let largestFirst = ["l", "m", "s"]

    public struct HubTile: Equatable {
        public enum Position: String, Equatable {
            case top
            case bottom
        }

        /// The verdicts' key for this tile.
        public var id: String
        public var bot: String
        /// The bot's slug (what its scenes name).
        public var slug: String
        public var sizes: [String]
        /// The bot's size.
        public var size: String
        public var pinned: Bool
        public var personSize: String?
        /// Removed by the person, or its bot muted (§2.4 row 1): above everything, not listed anywhere.
        public var removed: Bool
        /// The bot's `position`: the tie-break among equal priorities.
        public var position: Position?
        /// New to the person: the bot created it or changed its content since the person last saw it (SPEC §4, "Hub
        /// composition: new cards"). Shown, right after the pins, whatever its rank and the budget, until seen.
        public var fresh: Bool

        public init(id: String, bot: String, slug: String, sizes: [String], size: String, pinned: Bool = false, personSize: String? = nil, removed: Bool = false, position: Position? = nil, fresh: Bool = false) {
            self.id = id
            self.bot = bot
            self.slug = slug
            self.sizes = sizes
            self.size = size
            self.pinned = pinned
            self.personSize = personSize
            self.removed = removed
            self.position = position
            self.fresh = fresh
        }
    }

    public struct HubOptions: Equatable {
        /// The budget in half-row units: 6 on a phone, 8 on a tablet; Compact 4, Large 10.
        public var capacity: Int
        /// "Smart Hub": off, the person's order with no ranking, budget, resizing, back-fill or scenes; a hide verdict
        /// (the bot's rule, its group, the person's own Hide for Now) still hides (SPEC §4, "Smart Hub off").
        public var smart: Bool
        /// The ids shown at the last open: they get `sticky` for ordering, so near-equal widgets do not swap.
        public var previous: [String]
        public var sticky: Int
        /// Each bot's active scene (from `RelevanceEngine.activeScenes`).
        public var scenes: [String: RelevanceActiveScene]
        /// Back-fill half-row holes (`backfill`); off only to show the order before it.
        public var backfill: Bool

        public init(capacity: Int = 6, smart: Bool = true, previous: [String] = [], sticky: Int = 10, scenes: [String: RelevanceActiveScene] = [:], backfill: Bool = true) {
            self.capacity = capacity
            self.smart = smart
            self.previous = previous
            self.sticky = sticky
            self.scenes = scenes
            self.backfill = backfill
        }

        public static let phoneCapacity = 6
        public static let tabletCapacity = 8
        public static let compactCapacity = 4
        public static let largeCapacity = 10
    }

    public struct HubPlaced: Equatable {
        public enum Section: String, Equatable {
            case pinned
            case smart
            /// Smart Hub off.
            case manual
        }

        public var id: String
        public var bot: String
        public var size: String
        public var section: Section
        public var priority: Int
        public var reason: String?
    }

    public struct HubResult: Equatable {
        /// The panel, in order.
        public var tiles: [HubPlaced]
        /// What did not fit, behind "N more".
        public var more: [HubPlaced]
        /// "Hidden for now" in the Edit sheet.
        public var hidden: [Hidden]
        /// Units used (pins can take it past the capacity).
        public var units: Int
        /// The bots of the first three tiles (the hint's stacked avatars).
        public var hintBots: [String]
        /// The reason of the most urgent visible widget with priority 90 or more (the hint's label, owner decision 4).
        public var hintLabel: String?
    }

    /// `items` in the person's order (pinned ones in their pinned order). Pins first, at the person's sizes, never
    /// squeezed out; then every other visible widget by priority (rounded to 5, +`sticky` if shown last time; ties:
    /// the bot's position, the scene's slot order, the person's order) into the remaining units, a tile that does not
    /// fit trying its smaller sizes before going to More. A bot's active scene makes its slots that bot's candidates
    /// (slot order and sizes, the scene's priority as their base) and hides its other widgets ("Not part of …") unless
    /// their own priority is 90 or more; a widget's own hide wins inside a scene.
    public static func hub(_ items: [HubTile], verdicts: [String: RelevanceVerdict], options: HubOptions = HubOptions()) -> HubResult {
        let live = items.filter { !$0.removed }
        var tiles: [HubPlaced] = []
        var more: [HubPlaced] = []
        var hidden: [Hidden] = []
        if !options.smart {
            for item in live {
                if let v = verdicts[item.id], !v.show {
                    hidden.append(Hidden(key: item.id, reason: v.reason, until: v.until, by: v.by))
                    continue
                }
                tiles.append(HubPlaced(id: item.id, bot: item.bot, size: item.personSize ?? item.size, section: .manual, priority: 50, reason: nil))
            }
            return self.finish(tiles: tiles, more: more, hidden: hidden, verdicts: verdicts)
        }
        var used = 0
        for item in live where item.pinned {
            let v = verdicts[item.id] ?? .noSpec
            let size = item.personSize ?? item.size
            tiles.append(HubPlaced(id: item.id, bot: item.bot, size: size, section: .pinned, priority: v.priority, reason: v.reason))
            used += self.hubUnits(size)
        }
        struct Candidate {
            var item: HubTile
            var priority: Int
            var reason: String?
            var want: String?
            var rank: Int
            var position: Int
            var tie: (Int, Int)
        }
        // A scene's widgets keep their slot order: they share the place of the first of them in the person's order.
        var sceneBase: [String: Int] = [:]
        for (index, item) in live.enumerated() where !item.pinned {
            if let scene = options.scenes[item.bot], let slots = scene.slots, slots.contains(where: { $0.widget == item.slug }), sceneBase[item.bot] == nil {
                sceneBase[item.bot] = index
            }
        }
        var candidates: [Candidate] = []
        for (index, item) in live.enumerated() where !item.pinned {
            let v = verdicts[item.id] ?? .noSpec
            if !v.show {
                hidden.append(Hidden(key: item.id, reason: v.reason, until: v.until, by: v.by))
                continue
            }
            var priority = v.priority
            var want = v.size
            var tie = (index, 0)
            if v.by != .showNow, let scene = options.scenes[item.bot], let slots = scene.slots {
                if let slotIndex = slots.firstIndex(where: { $0.widget == item.slug }) {
                    let slot = slots[slotIndex]
                    if v.priority < RelevanceVerdict.hintPriority {
                        priority = slot.priority ?? scene.priority
                    }
                    want = slot.size ?? want
                    tie = (sceneBase[item.bot] ?? index, slotIndex)
                } else if v.priority < RelevanceVerdict.hintPriority {
                    hidden.append(Hidden(key: item.id, reason: RelayAppsStrings.current.notPartOf(scene.name), until: scene.until, by: .scene))
                    continue
                }
            }
            let rounded = priority - priority % 5
            let rank = rounded + (options.previous.contains(item.id) ? options.sticky : 0)
            let position = item.position == .top ? 0 : item.position == .bottom ? 2 : 1
            candidates.append(Candidate(item: item, priority: priority, reason: v.reason, want: want, rank: rank, position: position, tie: tie))
        }
        candidates.sort { a, b in
            // New cards first, whatever their rank (ranked among themselves as usual): the person has not seen them yet.
            if a.item.fresh != b.item.fresh {
                return a.item.fresh
            }
            if a.rank != b.rank {
                return a.rank > b.rank
            }
            if a.position != b.position {
                return a.position < b.position
            }
            if a.tie != b.tie {
                return a.tie < b.tie
            }
            return a.item.id < b.item.id
        }
        for c in candidates {
            let declared = c.item.sizes.isEmpty ? [c.item.size] : c.item.sizes
            let want = c.item.personSize ?? (c.want.flatMap { declared.contains($0) ? $0 : nil } ?? c.item.size)
            var sizes: [String]
            if c.item.personSize != nil {
                sizes = [want]
            } else {
                let from = self.largestFirst.firstIndex(of: want) ?? self.largestFirst.count - 1
                sizes = self.largestFirst[from...].filter { declared.contains($0) }
                if sizes.isEmpty {
                    sizes = [want]
                }
            }
            if let fit = sizes.first(where: { used + self.hubUnits($0) <= options.capacity }) {
                tiles.append(HubPlaced(id: c.item.id, bot: c.item.bot, size: fit, section: .smart, priority: c.priority, reason: c.reason))
                used += self.hubUnits(fit)
            } else if c.item.fresh {
                // A new card shows even past the budget (its smallest size): the others make room behind "N more".
                let fit = sizes.last ?? want
                tiles.append(HubPlaced(id: c.item.id, bot: c.item.bot, size: fit, section: .smart, priority: c.priority, reason: c.reason))
                used += self.hubUnits(fit)
            } else {
                more.append(HubPlaced(id: c.item.id, bot: c.item.bot, size: sizes.last ?? want, section: .smart, priority: c.priority, reason: c.reason))
            }
        }
        return self.finish(tiles: options.backfill ? self.backfill(tiles) : tiles, more: more, hidden: hidden, verdicts: verdicts)
    }

    /// Back-fill (SPEC §4, "Hub composition"; Smart Hub on only): the panel flows two `s` to a row and gives any other
    /// size a row of its own, so an `s` at the start of a row followed by a wider tile leaves a half-row hole. The first
    /// `s` after the hole that may move is pulled up into it: an unpinned tile never passes a pinned one (the pinned
    /// section fills only from pinned `s` tiles, in their order), other sizes never move, and a tile moves at most once,
    /// only into that one hole.
    public static func backfill(_ tiles: [HubPlaced]) -> [HubPlaced] {
        var out = tiles
        var moved = Set<String>()
        var i = 0
        while i < out.count {
            guard out[i].size == "s" else {
                i += 1
                continue
            }
            // An `s` starts a row here.
            if i + 1 < out.count, out[i + 1].size != "s" {
                var passedPinned = false
                var j = i + 1
                while j < out.count {
                    let tile = out[j]
                    if tile.size == "s", !moved.contains(tile.id), tile.section == .pinned || !passedPinned {
                        break
                    }
                    if tile.section == .pinned {
                        passedPinned = true
                    }
                    j += 1
                }
                if j < out.count {
                    let tile = out.remove(at: j)
                    out.insert(tile, at: i + 1)
                    moved.insert(tile.id)
                }
            }
            // Two `s` share the row; else the hole stays.
            i += (i + 1 < out.count && out[i + 1].size == "s") ? 2 : 1
        }
        return out
    }

    private static func finish(tiles: [HubPlaced], more: [HubPlaced], hidden: [Hidden], verdicts: [String: RelevanceVerdict]) -> HubResult {
        var bots: [String] = []
        for tile in tiles.prefix(3) where !bots.contains(tile.bot) {
            bots.append(tile.bot)
        }
        var label: String?
        var best = RelevanceVerdict.hintPriority - 1
        for tile in tiles + more {
            guard let v = verdicts[tile.id], v.show, v.priority > best, let reason = v.reason, !reason.isEmpty else { continue }
            best = v.priority
            label = reason
        }
        return HubResult(tiles: tiles, more: more, hidden: hidden, units: tiles.reduce(0) { $0 + self.hubUnits($1.size) }, hintBots: bots, hintLabel: label)
    }
}
