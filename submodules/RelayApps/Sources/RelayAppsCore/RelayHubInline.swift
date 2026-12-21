import Foundation
import UIKit

/// One compact Hub card's content (docs/relay-nav-activity-hub.md §5.2, "Inline cards"): a title and a one-line value
/// read from the widget's template fields (`stat`, `progress`, `list`; Android's `compactLine` has the same rules); a
/// title-only or custom html widget has no value line. Pure.
///
/// Why native cards and not the widget's picture at a compact height (the owner, TestFlight 32304: "not what we
/// designed"): the design's Hub is two columns of short cards ("Deploys · 3 green", "Budget · €1 240 left"). A 96 pt
/// picture squeezed to 52 pt is unreadable, and a picture cropped to its top shows only a title. The three templates
/// carry exactly a title and a value, so every templated widget reads as the design draws it, in both themes, with no
/// web view and nothing to wait for during the pull; a custom html widget keeps its title and still opens its link. The html stays what the Apps-style picture, `hub_snapshot` and the panel use.
public struct RelayHubCardContent: Equatable {
    public enum Glyph: String {
        case stat
        case progress
        case list
        case widget
    }

    public var title: String
    public var value: String
    public var glyph: Glyph
    /// `neutral`, `ok`, `warn`, `bad`, `info`.
    public var tone: String
    /// The bot's leading picture (`visual`), nil: none (no slot).
    public var visual: RelayHubCardVisual?

    public init(title: String, value: String, glyph: Glyph, tone: String, visual: RelayHubCardVisual? = nil) {
        self.title = title
        self.value = value
        self.glyph = glyph
        self.tone = tone
        self.visual = visual
    }

    /// The line in the value's style: the value, else the title (the half/full decision measures it).
    public var headline: String {
        return self.value.isEmpty ? self.title : self.value
    }

    /// At most this many steps and rows are read (the templates' limits).
    static let maxSteps = 6
    static let maxRows = 4
    /// Units written against the number ("42%", "21°", "20°C"); any other unit is set apart ("128 мс").
    static let tightUnits: Set<String> = ["%", "‰", "°", "°C", "°F", "°С"]

    /// The card's title and value line (the rules of infra/relay-browser/hub/compact-lines.json; Android's
    /// `HubTemplate.compactLine` the same).
    public static func make(title widgetTitle: String, slug: String, template: String?, fields: String?, data: String? = nil, visual: String? = nil) -> RelayHubCardContent {
        let object: [String: Any] = {
            guard let raw = template != nil ? (fields ?? data) : nil, let bytes = raw.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                return [:]
            }
            return parsed
        }()
        var (content, percent) = self.line(title: widgetTitle, slug: slug, template: template, object: object)
        content.visual = RelayHubCardVisual.make(visual: visual, template: template, fields: object, percent: percent)
        return content
    }

    /// The title and value line from the parsed fields, and a progress's percent (the ring's).
    private static func line(title widgetTitle: String, slug: String, template: String?, object: [String: Any]) -> (RelayHubCardContent, Double?) {
        let trimmedTitle = widgetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = trimmedTitle.isEmpty ? slug : trimmedTitle
        // `object`: the fields, else the data the server mirrors them into (as Android reads them); only for a template.
        let title = self.text(object["title"]) ?? fallbackTitle
        let tone = self.text(object["tone"]) ?? "neutral"
        let titleOnly = RelayHubCardContent(title: title, value: "", glyph: .widget, tone: tone)
        switch template {
        case "stat":
            // value + unit (no space for %, ‰, °), else value + caption; no value: the title alone.
            guard let value = self.text(object["value"]) else {
                return (titleOnly, nil)
            }
            var line = value
            if let unit = self.text(object["unit"]) {
                line = self.tightUnits.contains(unit) ? value + unit : value + " " + unit
            } else if let caption = self.text(object["caption"]) {
                line = value + " " + caption
            }
            return (RelayHubCardContent(title: title, value: line, glyph: .stat, tone: tone), nil)
        case "progress":
            // step · percent; the percent comes from the step when not given; a step out of range is clamped;
            // neither: the eta; nothing: the title alone.
            let steps = Array(((object["steps"] as? [Any]) ?? []).compactMap { self.text($0) }.prefix(self.maxSteps))
            var current: Int?
            if !steps.isEmpty, let raw = object["current"] as? NSNumber, !self.isBool(raw), !raw.doubleValue.isNaN {
                current = Int(min(Double(steps.count - 1), max(0.0, raw.doubleValue.rounded(.down))))
            }
            var percent: Double?
            if let raw = object["percent"] as? NSNumber, !self.isBool(raw), !raw.doubleValue.isNaN {
                percent = min(100.0, max(0.0, raw.doubleValue))
            } else if steps.count > 1, let current {
                percent = Double(current) * 100.0 / Double(steps.count - 1)
            }
            var parts: [String] = []
            if let current {
                parts.append(steps[current])
            }
            if let percent {
                parts.append("\(Int(percent.rounded()))%")
            }
            if parts.isEmpty, let eta = self.text(object["eta"]) {
                parts.append(eta)
            }
            if parts.isEmpty {
                return (titleOnly, nil)
            }
            return (RelayHubCardContent(title: title, value: parts.joined(separator: " · "), glyph: .progress, tone: tone), percent)
        case "list":
            // The first valid row: label · value, +N for the other valid rows (at most 4); rows without a label are
            // skipped; none: the title alone.
            let rows = Array(((object["rows"] as? [Any]) ?? []).compactMap { raw -> (label: String, value: String?)? in
                guard let row = raw as? [String: Any], let label = self.text(row["label"]) else {
                    return nil
                }
                return (label, self.text(row["value"]))
            }.prefix(self.maxRows))
            guard let first = rows.first else {
                return (titleOnly, nil)
            }
            var line = first.value.map { first.label + " · " + $0 } ?? first.label
            if rows.count > 1 {
                line += " +\(rows.count - 1)"
            }
            return (RelayHubCardContent(title: title, value: line, glyph: .list, tone: tone), nil)
        default:
            // A custom html widget or an unknown template: the title alone.
            return (titleOnly, nil)
        }
    }

    /// Text from server data: a trimmed string, or a finite number written in full (never in exponent form); NaN,
    /// infinities, booleans, empties and anything else: nil.
    static func text(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber:
            if self.isBool(number) || !number.doubleValue.isFinite {
                return nil
            }
            return self.numberText(number.doubleValue)
        default:
            return nil
        }
    }

    static func isBool(_ number: NSNumber) -> Bool {
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// A number in full: integers whole ("1240", "100000000000000000000"), others in their shortest form without
    /// trailing zeros ("2.5", "0.3333333333333333", as Java's BigDecimal.valueOf(n).toPlainString()), never in
    /// exponent form.
    static func numberText(_ value: Double) -> String {
        if value == value.rounded() {
            if abs(value) < 1e15 {
                return String(Int64(value))
            }
            return String(format: "%.0f", value)
        }
        let shortest = "\(value)"
        if !shortest.contains("e") {
            return shortest
        }
        // A tiny number: written out, then trailing zeros dropped.
        var text = String(format: "%.20f", value)
        while text.hasSuffix("0") {
            text.removeLast()
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        return text
    }

    /// A percent from server data, safe for any number: finite only, clamped to 0…100, then rounded ("50%").
    public static func percentText(_ value: Double?) -> String? {
        guard let value, value.isFinite else {
            return nil
        }
        return "\(Int(min(100.0, max(0.0, value)).rounded()))%"
    }

    public static func make(_ widget: RelayHubWidget) -> RelayHubCardContent {
        return self.make(title: widget.title, slug: widget.slug, template: widget.template, fields: widget.fields, data: widget.data, visual: widget.visual)
    }
}

/// The inline Hub's layout, pure (Android's `HubCardGrid` the same; vectors: compact-lines.json `grid`): compact cards
/// 56 pt tall, at most 8; half cards two to a row in order; a full card (a headline too long for half the row, option
/// B) takes its own row after the pair open when it comes; a half card with no half partner spans the row (never a
/// lone tile at the left).
public struct RelayHubInlineMetrics: Equatable {
    public static let cardHeight: CGFloat = 56.0
    public static let gap: CGFloat = 8.0
    public static let sideInset: CGFloat = 12.0
    public static let topInset: CGFloat = 4.0
    public static let bottomInset: CGFloat = 10.0
    public static let footerHeight: CGFloat = 30.0
    public static let cornerRadius: CGFloat = 14.0
    public static let maxCards = 8

    public var width: CGFloat

    public init(width: CGFloat) {
        self.width = width
    }

    /// The grid's width: the band's width less its side insets (the fit test's `grid`).
    public var grid: CGFloat {
        return max(0.0, self.width - RelayHubInlineMetrics.sideInset * 2.0)
    }

    /// The frames of `count` half cards in order (top-left origin), and the content's height.
    public func frames(count: Int, footer: Bool) -> (frames: [CGRect], height: CGFloat) {
        return self.frames(spans: Array(repeating: .half, count: max(0, count)), footer: footer)
    }

    /// The frames of the cards in order (top-left origin, at most 8), and the content's height (with a footer row
    /// when `footer`; 0 without cards).
    public func frames(spans: [RelayHubCardSpan], footer: Bool) -> (frames: [CGRect], height: CGFloat) {
        // `spans` are the tiles shown: the first 8, or all of them once "N more" was asked for.
        let grid = RelayHubInlineMetrics.gridFrames(spans: spans, grid: self.grid)
        guard !grid.frames.isEmpty else {
            // No card: nothing, or the footer alone (a muted bot's "1 bot muted · Unmute", the way back).
            return ([], footer ? RelayHubInlineMetrics.topInset + RelayHubInlineMetrics.footerHeight + RelayHubInlineMetrics.bottomInset : 0.0)
        }
        let frames = grid.frames.map { $0.offsetBy(dx: RelayHubInlineMetrics.sideInset, dy: RelayHubInlineMetrics.topInset) }
        var height = RelayHubInlineMetrics.topInset + grid.height + RelayHubInlineMetrics.bottomInset
        if footer {
            height += RelayHubInlineMetrics.footerHeight
        }
        return (frames, height)
    }

    /// The rows, as card indexes: half cards pair in order; a full card takes its own row, after the pair that is open
    /// when it comes (a half card waiting for a partner takes the next half card rather than standing alone); a half
    /// card with no half card after it takes the row alone. Nothing else moves (compact-lines.json `grid`).
    public static func rows(spans: [RelayHubCardSpan]) -> [[Int]] {
        var rows: [[Int]] = []
        var pending: Int?
        var deferred: [Int] = []
        for (index, span) in spans.enumerated() {
            if span == .full {
                if pending == nil {
                    rows.append([index])
                } else {
                    deferred.append(index)
                }
            } else if let first = pending {
                rows.append([first, index])
                rows.append(contentsOf: deferred.map { [$0] })
                pending = nil
                deferred = []
            } else {
                pending = index
            }
        }
        if let pending {
            rows.append([pending])
        }
        rows.append(contentsOf: deferred.map { [$0] })
        return rows
    }

    /// The cards' frames (in the cards' order) from the grid's origin: half = floor((grid - 8) / 2); the right card
    /// from half + 8 to the grid's whole width; rows 56 + 8 apart.
    public static func gridFrames(spans: [RelayHubCardSpan], grid: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        let whole = floor(grid)
        let half = floor((grid - self.gap) / 2.0)
        var frames = Array(repeating: CGRect.zero, count: spans.count)
        var y: CGFloat = 0.0
        for row in self.rows(spans: spans) {
            if row.count == 2 {
                frames[row[0]] = CGRect(x: 0.0, y: y, width: half, height: self.cardHeight)
                frames[row[1]] = CGRect(x: half + self.gap, y: y, width: whole - half - self.gap, height: self.cardHeight)
            } else {
                frames[row[0]] = CGRect(x: 0.0, y: y, width: whole, height: self.cardHeight)
            }
            y += self.cardHeight + self.gap
        }
        return (frames, spans.isEmpty ? 0.0 : y - self.gap)
    }
}

/// What the inline Hub asks of the chat list it is in: the list's scroll (a drag that starts on a card moves the list,
/// as a drag anywhere else does), and its close.
@MainActor
public protocol RelayHubInlineScroller: AnyObject {
    /// The list's offset from its top now (negative: the Hub is revealed by that much).
    func relayHubListOffset() -> CGFloat?
    /// Moves the list to `offset` from its top (negative: into the Hub), at once or animated.
    func relayHubSetListOffset(_ offset: CGFloat, animated: Bool)
    /// Folds the Hub away (the list back to its top).
    func relayHubCollapse()
}

/// The Hub on the chat list (docs/relay-nav-activity-hub.md §5.1, as redesigned after TestFlight 32304): not a panel
/// over the screen but a band of compact cards between the search field and the folder tabs, revealed by pulling the
/// list down, part of the list's own scroll as Telegram's stories row is (the list's temporary top inset is this
/// view's height). The chat list's navigation bar hosts it; the glue keeps its height and composition.
///
/// Composed when a reveal starts from closed and kept while it shows (nothing moves under the person's eyes); data
/// changes update the cards in place. A tap opens the widget's link (and folds the Hub); a long press is the tile's
/// menu (`RelayHubTileMenu`); a drag that starts on a card moves the list.
@MainActor
public final class RelayHubInlineView: UIView {
    public let store: RelayHubStore
    public weak var host: RelayHubPanelHost?
    public weak var scroller: RelayHubInlineScroller?
    public private(set) var theme: RelayAppsTheme
    public private(set) var composed: RelayHubComposed = .empty
    /// The height changed (a new composition, a width): the list's inset follows.
    public var heightChanged: (() -> Void)?
    /// A card's menu came up (true) or went (false): the panel keeps its tiles still meanwhile.
    public var menuShown: ((Bool) -> Void)?
    /// How much of the band shows (0 closed … its height open; more while rubber-banding).
    public private(set) var reveal: CGFloat = 0.0
    private var expanded = false
    private var cards: [String: RelayHubCardView] = [:]
    private let footerButton = UIButton(type: .system)
    private var observer: Int?
    private var menuUp = false
    private var pendingRefresh = false
    private var layoutWidth: CGFloat = 0.0
    /// The band is revealed whole (the live cards' reveal trigger fires when it becomes so).
    private var revealedWhole = false
    /// Each card's half/full span while the band shows: a live value that would change it takes effect at the next
    /// reveal, so no card jumps under the finger (docs/relay-hub-live.md §6).
    private var frozenSpans: [String: RelayHubCardSpan] = [:]

    public init(store: RelayHubStore, theme: RelayAppsTheme) {
        self.store = store
        self.theme = theme
        super.init(frame: .zero)
        self.accessibilityIdentifier = "relay-hub-inline"
        self.clipsToBounds = false
        self.footerButton.titleLabel?.font = .systemFont(ofSize: 13.0, weight: .regular)
        self.footerButton.accessibilityIdentifier = "relay-hub-inline-footer"
        self.footerButton.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.footerTapped)))
        self.addSubview(self.footerButton)
        self.observer = store.addObserver { [weak self] in
            self?.storeChanged()
        }
        self.composed = store.compose()
        self.rebuild()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        if let observer = self.observer {
            let store = self.store
            relayOnMain {
                store.removeObserver(observer)
            }
        }
    }

    /// The tiles shown: the composition's first 8; all of them, the ones behind "N more" too, once it was asked for.
    public var tiles: [RelayHubTile] {
        if self.expanded {
            return self.composed.tiles + self.composed.more
        }
        return Array(self.composed.tiles.prefix(RelayHubInlineMetrics.maxCards))
    }

    /// What "N more" counts: the composition's overflow and the cards past the first 8 (Smart Hub off too).
    public var moreCount: Int {
        return self.composed.tiles.count + self.composed.more.count - self.tiles.count
    }

    /// Anything to show: no cards and no footer means the pull behaves exactly as stock (no band). A footer alone
    /// ("1 bot muted · Unmute", "2 hidden for now") is a band too: it is the way back.
    public var hasContent: Bool {
        return !self.tiles.isEmpty || !self.footerParts.isEmpty
    }

    /// The footer's parts, joined with " · ": "N more" (accent), "N hidden for now", "N bots muted", "Unmute" (accent,
    /// semibold).
    private var footerParts: [(text: String, accent: Bool, bold: Bool)] {
        let S = RelayAppsStrings.current
        var parts: [(text: String, accent: Bool, bold: Bool)] = []
        if self.moreCount > 0 {
            parts.append((S.more(self.moreCount), true, false))
        }
        if !self.composed.hidden.isEmpty {
            parts.append((S.hiddenForNowCount(self.composed.hidden.count), false, false))
        }
        let muted = self.store.mutedBots.count
        if muted > 0 {
            parts.append((S.botsMuted(muted), false, false))
            parts.append((S.unmute, true, true))
        }
        return parts
    }

    private var footerText: String? {
        let parts = self.footerParts
        return parts.isEmpty ? nil : parts.map(\.text).joined(separator: " · ")
    }

    /// The band's height at `width` (0: nothing to show).
    public func contentHeight(width: CGFloat) -> CGFloat {
        guard self.hasContent else {
            return 0.0
        }
        return RelayHubInlineMetrics(width: width).frames(spans: self.spans(width: width), footer: self.footerText != nil).height
    }

    /// Each shown card's span at `width` (a headline too long for half the row takes the row).
    func spans(width: CGFloat) -> [RelayHubCardSpan] {
        let grid = RelayHubInlineMetrics(width: width).grid
        let showing = self.reveal > 0.5
        return self.tiles.map { tile in
            // Keyed by the width too: a measurement at another width (the list's inset) never fixes this one's.
            let key = "\(tile.id)@\(Int(width.rounded()))"
            if showing, let frozen = self.frozenSpans[key] {
                return frozen
            }
            let span = RelayHubCardFit.span(RelayHubCardContent.make(tile.widget), grid: grid)
            if showing {
                self.frozenSpans[key] = span
            }
            return span
        }
    }

    public func setTheme(_ theme: RelayAppsTheme) {
        guard theme != self.theme else {
            return
        }
        self.theme = theme
        self.rebuild()
    }

    /// The navigation bar shows `reveal` points of the band (the glue reads it for the haptic and the seen mark).
    public func setReveal(_ reveal: CGFloat) {
        let wasClosed = self.reveal <= 0.5
        self.reveal = reveal
        // VoiceOver reads the cards only while the band shows.
        self.accessibilityElementsHidden = reveal <= 0.5
        if wasClosed, reveal > 0.5 {
            // A reveal starts: what shows is composed now, and kept.
            self.recomposeNow()
        }
        if reveal <= 0.5, !wasClosed {
            self.expanded = false
            if self.pendingRefresh {
                self.pendingRefresh = false
                self.recomposeNow()
            }
        }
        let full = self.contentHeight(width: self.bounds.width)
        let wasWhole = self.revealedWhole
        self.revealedWhole = full > 0.0 && reveal >= full - 1.0
        if self.revealedWhole {
            self.store.markSeen()
            if !wasWhole {
                self.scheduleCardsSeen()
            }
            if !wasWhole {
                // Live cards that are due check their sources now (docs/relay-hub-live.md §3).
                RelayHubLiveRunner.existing(account: self.store.account)?.revealed()
            }
        }
        if reveal <= 0.5 {
            self.frozenSpans = [:]
        }
    }

    /// Composes again at once (a reveal starts, the person acted).
    public func recomposeNow() {
        let before = self.contentHeight(width: self.layoutWidth)
        self.composed = self.store.compose()
        self.store.noteShown(self.composed.tiles.map(\.id))
        self.rebuild()
        if self.contentHeight(width: self.layoutWidth) != before {
            self.heightChanged?()
        }
    }

    private func storeChanged() {
        if self.menuUp {
            self.pendingRefresh = true
            return
        }
        if self.reveal <= 0.5 {
            // Hidden: the next reveal shows the current state (and the band's height is right before it starts).
            self.recomposeNow()
            return
        }
        // Showing: the cards update in place; one that went (removed, muted, expired) leaves, and so does one its
        // verdict now hides (the bot's "only while it rains" rule over new data: rc-3, a rain card stayed on the band
        // with `now: 0` while the band stayed open).
        let now = Date()
        let fresh = self.store.compose()
        let hiddenNow = Set(fresh.hidden.map(\.widget.id))
        let refresh: (RelayHubTile) -> RelayHubTile? = { [store] tile in
            guard let widget = store.widget(tile.id), !widget.muted, !widget.isExpired(now: now), !hiddenNow.contains(tile.id) else {
                return nil
            }
            var tile = tile
            tile.widget = widget
            tile.stale = widget.isStale(now: now)
            return tile
        }
        let before = self.contentHeight(width: self.layoutWidth)
        // A card a bot posted while the band shows joins it at the end (nothing moves under the person's eyes), or,
        // when the budget is full, behind "N more"; before, it stayed out of sight (and out of the footer's count)
        // until the band was folded and pulled again, so a bot's "I put it in your Hub" found nothing there.
        // With "N more" open its cards show too: they keep their places.
        let showing = self.expanded ? self.composed.tiles + self.composed.more : self.composed.tiles
        let shown = Set(showing.map(\.id))
        var tiles = showing.compactMap(refresh)
        var more: [RelayHubTile] = []
        let units: (RelayHubTile) -> Int = { $0.size == .m ? 2 : 1 }
        var used = tiles.reduce(0) { $0 + units($1) }
        let unseen = self.store.freshIds
        for tile in fresh.tiles + fresh.more where !shown.contains(tile.id) {
            // Smart Hub's budget (none with it off, or without the engine); a new card shows anyway (SPEC §4).
            if !fresh.smart || fresh.capacity == 0 || self.expanded || unseen.contains(tile.id) || used + units(tile) <= fresh.capacity {
                tiles.append(tile)
                used += units(tile)
            } else {
                more.append(tile)
            }
        }
        let placed = Set(tiles.map(\.id))
        let joined = tiles.count > showing.count
        self.composed.tiles = tiles
        self.composed.more = more
        self.composed.hidden = fresh.hidden.filter { !placed.contains($0.widget.id) }
        self.rebuild()
        if self.contentHeight(width: self.layoutWidth) != before {
            self.heightChanged?()
        }
        // A card that joined, or one on screen that the bot just changed, is seen after its second on screen.
        if self.revealedWhole, joined || tiles.contains(where: { unseen.contains($0.id) }) {
            self.scheduleCardsSeen()
        }
        if !self.hasContent {
            self.scroller?.relayHubCollapse()
        }
    }

    /// New cards (SPEC §4, "Hub composition: new cards") count as seen after about a second on screen with the band
    /// open whole: from then on the relevance rules place them.
    private var seenWork: DispatchWorkItem?

    private func scheduleCardsSeen() {
        self.seenWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.revealedWhole, self.window != nil else {
                    return
                }
                let fresh = self.store.freshIds
                let ids = self.tiles.map(\.id).filter { fresh.contains($0) }
                if !ids.isEmpty {
                    self.store.markCardsSeen(ids)
                }
            }
        }
        self.seenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// The person acted (a menu item): composed again now and once more when the engine has applied the choice.
    func recompose() {
        self.recomposeNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.menuUp else {
                return
            }
            self.recomposeNow()
        }
    }

    private func rebuild() {
        let tiles = self.tiles
        let ids = Set(tiles.map(\.id))
        for (id, view) in self.cards where !ids.contains(id) {
            view.removeFromSuperview()
            self.cards[id] = nil
        }
        for tile in tiles {
            let view: RelayHubCardView
            if let existing = self.cards[tile.id] {
                view = existing
            } else {
                view = RelayHubCardView(inline: self)
                self.cards[tile.id] = view
                self.addSubview(view)
            }
            view.update(tile: tile, theme: self.theme)
        }
        if let text = self.footerText {
            let title = NSMutableAttributedString()
            for (index, part) in self.footerParts.enumerated() {
                if index > 0 {
                    title.append(NSAttributedString(string: " · ", attributes: [.font: UIFont.systemFont(ofSize: 13.0, weight: .regular), .foregroundColor: self.theme.secondaryText]))
                }
                title.append(NSAttributedString(string: part.text, attributes: [.font: UIFont.systemFont(ofSize: 13.0, weight: part.bold ? .semibold : .regular), .foregroundColor: part.accent ? self.theme.accent : self.theme.secondaryText]))
            }
            self.footerButton.setAttributedTitle(title, for: .normal)
            self.footerButton.accessibilityLabel = text
            self.footerButton.isHidden = false
        } else {
            self.footerButton.isHidden = true
        }
        self.setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.bounds.width
        if width != self.layoutWidth {
            let before = self.contentHeight(width: self.layoutWidth)
            self.frozenSpans = [:]
            self.layoutWidth = width
            if self.contentHeight(width: width) != before {
                self.heightChanged?()
            }
        }
        let tiles = self.tiles
        let spans = self.spans(width: width)
        let laid = RelayHubInlineMetrics(width: width).frames(spans: spans, footer: self.footerText != nil)
        for (index, tile) in tiles.enumerated() {
            if index < laid.frames.count {
                self.cards[tile.id]?.span = spans[index]
                // A lone half card spans the row too: its visual is the row's size, as on Android.
                self.cards[tile.id]?.wide = laid.frames[index].width >= RelayHubInlineMetrics(width: width).grid - 1.0
                self.cards[tile.id]?.frame = laid.frames[index]
                self.cards[tile.id]?.isHidden = false
            } else {
                self.cards[tile.id]?.isHidden = true
            }
        }
        if !self.footerButton.isHidden {
            let top = laid.height - RelayHubInlineMetrics.bottomInset - RelayHubInlineMetrics.footerHeight + 4.0
            self.footerButton.frame = CGRect(x: RelayHubInlineMetrics.sideInset, y: top, width: width - RelayHubInlineMetrics.sideInset * 2.0, height: RelayHubInlineMetrics.footerHeight)
        }
    }

    /// Touches between the cards go to the list underneath (its drag scrolls it, as anywhere on the list).
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let result = super.hitTest(point, with: event)
        return result === self ? nil : result
    }

    // MARK: Actions

    func cardTapped(_ tile: RelayHubTile) {
        guard self.reveal > 0.5 else {
            return
        }
        // A live card that needs the person on this device: its widget runs once with the page shown to them
        // (docs/relay-hub-live.md §6); the Hub stays where it is.
        if RelayHubLiveRunner.existing(account: self.store.account)?.tapped(tile.id) == true {
            return
        }
        self.scroller?.relayHubCollapse()
        self.host?.relayHubOpen(tile.widget)
    }

    func menu(for tile: RelayHubTile) -> UIMenu {
        return RelayHubTileMenu.menu(tile: tile, items: self.menuItems(for: tile))
    }

    func menuItems(for tile: RelayHubTile) -> [RelayHubTileMenu.Item] {
        return RelayHubTileMenu.compactItems(tile: tile, store: self.store, recompose: { [weak self] in
            self?.recompose()
        }, openChat: { [weak self] widget in
            self?.scroller?.relayHubCollapse()
            self?.host?.relayHubOpenChat(widget)
        }, setSmart: { [weak self] on in
            guard let self else {
                return
            }
            self.store.smartHub = on
            self.expanded = false
            self.recompose()
        })
    }

    func menuWillShow() {
        self.menuUp = true
        self.menuShown?(true)
    }

    func menuDidHide() {
        self.menuUp = false
        self.menuShown?(false)
        if self.pendingRefresh {
            self.pendingRefresh = false
            self.storeChanged()
        }
    }

    /// The footer: "N more" shows the rest; the hidden-for-now sheet and Unmute through an action sheet. In Relay one
    /// Telegram menu from the footer: Show N More, Hidden for Now ▸ (each card with its own visual ▸ its actions),
    /// Unmute <bot>.
    @objc private func footerTapped() {
        let muted = self.store.mutedBots
        let hidden = self.composed.hidden
        if self.moreCount > 0, hidden.isEmpty, muted.isEmpty {
            self.showMore()
            return
        }
        if RelayMenus.present != nil, !RelayMenus.uikitModalUp(over: self) {
            let presented = RelayMenus.showFromButton(self.footerButton) { [weak self] in
                return self?.footerMenu()
            }
            if presented {
                return
            }
        }
        guard let presenter = self.presentingController else {
            return
        }
        let S = RelayAppsStrings.current
        var actions: [RelayMenus.SheetAction] = []
        if self.moreCount > 0 {
            actions.append(RelayMenus.SheetAction(title: S.showMore(self.moreCount)) { [weak self] in
                self?.showMore()
            })
        }
        if !hidden.isEmpty {
            actions.append(RelayMenus.SheetAction(title: S.hiddenForNow) { [weak self] in
                self?.presentHidden()
            })
        }
        for bot in muted {
            actions.append(RelayMenus.SheetAction(title: S.unmute(bot.name)) { [weak self] in
                guard let self else {
                    return
                }
                Task { @MainActor in
                    await self.store.setMuted(bot: bot.bot, muted: false)
                }
            })
        }
        RelayMenus.showSheet(title: nil, actions: actions, presenter: presenter, anchor: self.footerButton)
    }

    private func showMore() {
        guard self.moreCount > 0 else {
            return
        }
        self.expanded = true
        self.rebuild()
        self.heightChanged?()
    }

    /// The footer's Telegram menu (Relay).
    private func footerMenu() -> UIMenu {
        let S = RelayAppsStrings.current
        if self.moreCount == 0, self.store.mutedBots.isEmpty, !self.composed.hidden.isEmpty {
            // Only hidden cards behind the footer: their list at once (no one-row menu to open first).
            return UIMenu(title: S.hiddenForNowTitle, children: self.hiddenRows())
        }
        var children: [UIMenuElement] = []
        if self.moreCount > 0 {
            let count = self.moreCount
            children.append(RelayMenus.action(title: S.showMore(count), image: UIImage(systemName: "rectangle.stack")) { [weak self] in
                self?.showMore()
            })
        }
        if !self.composed.hidden.isEmpty {
            children.append(RelayMenus.submenu(title: S.hiddenForNowTitle, subtitle: S.hiddenForNowCount(self.composed.hidden.count), image: UIImage(systemName: "moon.zzz"), children: self.hiddenRows()))
        }
        for bot in self.store.mutedBots {
            children.append(RelayMenus.action(title: S.unmute(bot.name), image: UIImage(systemName: "speaker.wave.2")) { [weak self] in
                guard let self else {
                    return
                }
                Task { @MainActor in
                    await self.store.setMuted(bot: bot.bot, muted: false)
                }
            })
        }
        return UIMenu(title: "", children: children)
    }

    /// The hidden cards as menu rows: the card's own visual, its title, when it comes back; each opens its actions.
    private func hiddenRows() -> [UIMenuElement] {
        let S = RelayAppsStrings.current
        return self.composed.hidden.map { item -> UIMenuElement in
            let id = item.widget.id
            var actions: [UIMenuElement] = []
            if item.snoozed {
                actions.append(RelayMenus.action(title: S.endSnooze, image: UIImage(systemName: "alarm")) { [weak self] in
                    self?.hiddenAction(id, .endSnooze)
                })
            }
            actions.append(RelayMenus.action(title: S.showNow, image: UIImage(systemName: "eye")) { [weak self] in
                self?.hiddenAction(id, .showNow)
            })
            actions.append(RelayMenus.action(title: S.alwaysShow, image: UIImage(systemName: "pin")) { [weak self] in
                self?.hiddenAction(id, .alwaysShow)
            })
            actions.append(RelayMenus.action(title: S.open, image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] in
                self?.hiddenAction(id, .open)
            })
            let title = item.widget.title.isEmpty ? item.widget.slug : item.widget.title
            let when = self.store.returnLabel(for: item) ?? item.reason
            let subtitle = [when, item.widget.botName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return RelayMenus.submenu(title: title, subtitle: subtitle, image: RelayHubCardVisualView.image(for: item.widget, theme: self.theme), children: actions)
        }
    }

    private func hiddenAction(_ id: String, _ action: RelayAppsHiddenSheet.Action) {
        switch action {
        case .showNow:
            self.store.showNow(id)
        case .alwaysShow:
            self.store.setAlwaysShow(id, true)
        case .endSnooze:
            self.store.endSnooze(id)
        case .open:
            if let widget = self.store.widget(id) {
                self.scroller?.relayHubCollapse()
                self.host?.relayHubOpen(widget)
                return
            }
        }
        self.recompose()
    }

    private func presentHidden() {
        if RelayMenus.present != nil, !RelayMenus.uikitModalUp(over: self) {
            let presented = RelayMenus.showFromButton(self.footerButton) { [weak self] in
                guard let self else { return nil }
                return UIMenu(title: RelayAppsStrings.current.hiddenForNowTitle, children: self.hiddenRows())
            }
            if presented {
                return
            }
        }
        guard let presenter = self.presentingController else {
            return
        }
        let rows = self.composed.hidden.map { item in
            return RelayAppsHiddenSheet.Row(key: item.widget.id, title: item.widget.title.isEmpty ? item.widget.slug : item.widget.title, bot: item.widget.botName, reason: item.reason, until: item.until, snoozed: item.snoozed, picture: self.store.host.picture(for: item.widget, dark: self.theme.isDark), returns: self.store.returnLabel(for: item))
        }
        let sheet = RelayAppsHiddenSheet(rows: rows, theme: self.theme)
        sheet.onAction = { [weak self] id, action in
            guard let self else {
                return
            }
            switch action {
            case .showNow:
                self.store.showNow(id)
            case .alwaysShow:
                self.store.setAlwaysShow(id, true)
            case .endSnooze:
                self.store.endSnooze(id)
            case .open:
                if let widget = self.store.widget(id) {
                    self.scroller?.relayHubCollapse()
                    self.host?.relayHubOpen(widget)
                    return
                }
            }
            self.recompose()
        }
        presenter.present(sheet, animated: true)
    }

    private var presentingController: UIViewController? {
        var responder: UIResponder? = self.next
        while let current = responder {
            if let controller = current as? UIViewController {
                return controller
            }
            responder = current.next
        }
        return nil
    }

    // MARK: The drag that starts on a card

    private var dragStartOffset: CGFloat?

    func cardPanned(_ recognizer: UIPanGestureRecognizer) {
        guard let scroller = self.scroller else {
            return
        }
        let height = self.contentHeight(width: self.bounds.width)
        switch recognizer.state {
        case .began:
            self.dragStartOffset = scroller.relayHubListOffset()
        case .changed:
            guard let start = self.dragStartOffset else {
                return
            }
            var offset = start - recognizer.translation(in: self).y
            if offset < -height {
                // Past the band: a rubber band, as the list's own.
                let over = -height - offset
                offset = -height - over * 0.35
            }
            scroller.relayHubSetListOffset(min(offset, 0.0), animated: false)
        case .ended, .cancelled, .failed:
            self.dragStartOffset = nil
            let velocity = recognizer.velocity(in: self).y
            let offset = scroller.relayHubListOffset() ?? 0.0
            let open = velocity > 300.0 || (velocity > -300.0 && -offset >= height * 0.5)
            scroller.relayHubSetListOffset(open ? -height : 0.0, animated: true)
        default:
            break
        }
    }

    // MARK: Debug

    public func debugState() -> [String: Any] {
        let height = self.contentHeight(width: self.bounds.width)
        let phase: String = self.reveal <= 0.5 ? "closed" : (self.reveal >= height - 1.0 ? "open" : "pulling")
        var out: [String: Any] = [
            "surface": "inline",
            "phase": phase,
            "reveal": self.reveal,
            "full_height": height,
            "expanded": self.expanded,
            "composed": self.composed.debugJSON,
            "tiles": self.tiles.compactMap { tile -> [String: Any]? in
                guard let view = self.cards[tile.id] else {
                    return nil
                }
                let frame = view.convert(view.bounds, to: nil)
                let content = RelayHubCardContent.make(tile.widget)
                return [
                    "id": tile.id,
                    "bot": tile.widget.bot,
                    "bot_name": tile.widget.botName,
                    "title": tile.widget.title,
                    "card_title": content.title,
                    "card_value": content.value,
                    "card_span": view.span.rawValue,
                    "card_visual": content.visual?.kind ?? "",
                    "card_units": RelayHubCardFit.units(content.headline),
                    "size": tile.size.rawValue,
                    "stale": tile.stale,
                    "moved": tile.moved,
                    "pinned": tile.pinned,
                    "section": tile.section,
                    "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
                    "center": ["x": frame.midX, "y": frame.midY],
                ]
            },
        ]
        if self.window != nil {
            let column = self.convert(self.bounds, to: nil)
            out["column"] = ["x": column.minX, "width": column.width]
        }
        if !self.footerButton.isHidden {
            let footer = self.footerButton.convert(self.footerButton.bounds, to: nil)
            out["footer"] = ["title": self.footerButton.accessibilityLabel ?? "", "frame": ["x": footer.minX, "y": footer.minY, "width": footer.width, "height": footer.height], "center": ["x": footer.midX, "y": footer.midY]] as [String: Any]
        }
        return out
    }

    public func menuTitles(_ id: String) -> [String]? {
        guard let tile = self.tiles.first(where: { $0.id == id }) else {
            return nil
        }
        return RelayHubPanel.titles(self.menu(for: tile).children)
    }

    public func debugTap(_ id: String) -> Bool {
        guard let tile = self.tiles.first(where: { $0.id == id }) else {
            return false
        }
        self.cardTapped(tile)
        return true
    }

    public func debugExpand() -> Bool {
        guard self.moreCount > 0 else {
            return false
        }
        self.showMore()
        return true
    }
}

/// One compact card (option B, owner 2026-12-07): the bot's optional visual (an emoji or a small chart from the
/// template's fields; none: no slot and the text starts at the padding), the title (small, secondary) and the value
/// line (15 bold), one line each; a card with no value line shows its title alone in the value's style. A headline
/// too long for half the row makes the card span the row (`span`). No bot avatar: the bot's name is in the menu's
/// header. Dimmed when stale. A tap opens the link, a long press is the menu, a vertical drag moves the list.
@MainActor
final class RelayHubCardView: UIView, UIGestureRecognizerDelegate {
    private weak var inline: RelayHubInlineView?
    private(set) var tile: RelayHubTile?
    private let visualView = RelayHubCardVisualView()
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let pinView = UIImageView(image: UIImage(systemName: "pin.fill"))
    /// A live card's trailing stamp ("14:05", "checked 14:05") or this device's needs-you label (docs/relay-hub-live.md §6).
    private let stampLabel = UILabel()
    private var stampDate: Date?
    private var needsText: String?
    private var theme: RelayAppsTheme = .system(dark: false)
    private var hasValue = true
    /// The fit decision (debug state), and whether the card has the whole row (a full card or a lone half one).
    var span: RelayHubCardSpan = .half
    var wide = false {
        didSet {
            if wide != oldValue {
                self.setNeedsLayout()
            }
        }
    }

    init(inline: RelayHubInlineView) {
        self.inline = inline
        super.init(frame: .zero)
        self.layer.cornerRadius = RelayHubInlineMetrics.cornerRadius
        self.layer.cornerCurve = .continuous
        self.visualView.isUserInteractionEnabled = false
        self.visualView.isHidden = true
        self.addSubview(self.visualView)
        self.titleLabel.font = .systemFont(ofSize: 12.0, weight: .regular)
        self.titleLabel.lineBreakMode = .byTruncatingTail
        self.addSubview(self.titleLabel)
        self.valueLabel.font = .systemFont(ofSize: CGFloat(RelayHubCardFit.fontSize), weight: .bold)
        self.valueLabel.lineBreakMode = .byTruncatingTail
        self.addSubview(self.valueLabel)
        self.pinView.contentMode = .scaleAspectFit
        self.pinView.isHidden = true
        self.addSubview(self.pinView)
        self.stampLabel.font = .monospacedDigitSystemFont(ofSize: 12.0, weight: .regular)
        self.stampLabel.textAlignment = .right
        self.stampLabel.isHidden = true
        self.stampLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.addSubview(self.stampLabel)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tapped)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panned(_:)))
        pan.delegate = self
        self.addGestureRecognizer(pan)
        // The long press: Telegram's context menu out of the lifted card (RelayMenus), while the band shows.
        self.menuTrigger = RelayMenuTrigger(view: self, preview: { [weak self] in
            guard let self else { return nil }
            return (self, self.layer.cornerRadius)
        }, menu: { [weak self] in
            guard let self, let tile = self.tile, let inline = self.inline, inline.reveal > 0.5 else {
                return nil
            }
            return inline.menu(for: tile)
        }, shown: { [weak self] shown in
            if shown {
                // The lifted copy is taken next: without the touch's darkening.
                self?.setHighlighted(false, animated: false)
                self?.inline?.menuWillShow()
            } else {
                self?.inline?.menuDidHide()
            }
        })
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    private var menuTrigger: RelayMenuTrigger?

    func update(tile: RelayHubTile, theme: RelayAppsTheme) {
        self.tile = tile
        self.theme = theme
        let content = RelayHubCardContent.make(tile.widget)
        self.accessibilityIdentifier = "relay-hub-card-\(tile.id)"
        // A live card: its stamp, or what this device needs the person for (a title-only card has no title row).
        self.stampDate = nil
        self.needsText = nil
        if tile.widget.live != nil, !content.value.isEmpty {
            if tile.widget.liveCard?.status == .needsPerson {
                self.needsText = "⚠ " + RelayHubLive.needsLabel(blockers: tile.widget.liveCard?.blockers ?? [])
            } else {
                self.stampDate = tile.widget.checkedAt
            }
        }
        var liveSpoken = ""
        if self.needsText != nil {
            liveSpoken = ", " + RelayAppsStrings.current.needsYouSpoken(RelayHubLive.needsLabel(blockers: tile.widget.liveCard?.blockers ?? []))
        } else if let checked = self.stampDate {
            liveSpoken = ", " + RelayAppsStrings.current.checkedAt(RelayHubLive.stampText(checked: checked, now: Date(), wide: false))
        }
        self.accessibilityLabel = "\(content.title), \(content.value)\(liveSpoken), \(RelayAppsStrings.current.from(tile.widget.botName))\(tile.stale ? ", " + RelayAppsStrings.current.notUpdatedLately : "")"
        self.backgroundColor = theme.isDark ? UIColor(white: 1.0, alpha: 0.09) : UIColor(white: 0.0, alpha: 0.05)
        self.visualView.update(visual: content.visual, tint: RelayHubCardVisualView.tint(tone: content.tone, theme: theme), dark: theme.isDark)
        self.visualView.isHidden = content.visual == nil
        self.hasValue = !content.value.isEmpty
        if self.hasValue {
            self.titleLabel.text = content.title
            self.valueLabel.text = content.value
        } else {
            // No value line: the title alone, in the value's style.
            self.titleLabel.text = nil
            self.valueLabel.text = content.title
        }
        self.titleLabel.isHidden = !self.hasValue
        self.titleLabel.textColor = theme.secondaryText
        self.valueLabel.textColor = theme.primaryText
        self.pinView.isHidden = !tile.pinned
        self.pinView.tintColor = theme.secondaryText
        self.stampLabel.isHidden = self.stampDate == nil && self.needsText == nil
        self.stampLabel.textColor = self.needsText != nil ? RelayHubCardVisualView.tint(tone: "warn", theme: theme) : theme.secondaryText
        self.alpha = tile.stale ? 0.55 : 1.0
        // VoiceOver: the tap opens the link; the long-press menu's items are its actions.
        if let inline = self.inline {
            self.accessibilityCustomActions = RelayHubTileMenu.Item.flatten(inline.menuItems(for: tile)).map { item in
                UIAccessibilityCustomAction(name: item.title) { _ in
                    item.handler()
                    return true
                }
            }
        }
        self.setNeedsLayout()
    }

    override func accessibilityActivate() -> Bool {
        guard let tile = self.tile else {
            return false
        }
        self.inline?.cardTapped(tile)
        return true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        let padding = RelayHubCardFit.padding
        var left = padding
        if !self.visualView.isHidden {
            let size = self.wide ? RelayHubCardFit.wideVisualSize : RelayHubCardFit.visualSize
            self.visualView.frame = CGRect(x: padding, y: floor((bounds.height - size) / 2.0), width: size, height: size)
            left = padding + size + RelayHubCardFit.visualGap
        }
        // The value line has the card's whole text width (the fit test's); the pin and a live card's stamp take room
        // from the title only (the stamp is never cut: the title is).
        let textWidth = max(0.0, bounds.width - left - padding)
        var stampWidth: CGFloat = 0.0
        // Where a live card's stamp goes: beside the title when both fit whole; else beside the value when that fits
        // (QA 2026-12-14: on a half card, and in the iPad's narrow column, "10:18 PM" took the title's room,
        // "Моск… 12:…"); else, a check time, not at all (the menu and VoiceOver still say it); a "needs you" text keeps
        // its place (by the title, else by the value), cut if neither has room.
        var stampOnValue = false
        let pinRoom: CGFloat = self.pinView.isHidden ? 0.0 : 15.0
        if !self.stampLabel.isHidden {
            if let needs = self.needsText {
                self.stampLabel.text = needs
            } else if let checked = self.stampDate {
                self.stampLabel.text = RelayHubLive.stampText(checked: checked, now: Date(), wide: self.wide)
            }
            var natural = ceil(self.stampLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 15.0)).width)
            let titleNatural = ceil(self.titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 15.0)).width)
            let valueNatural = ceil(self.valueLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 19.0)).width)
            if self.needsText == nil, let checked = self.stampDate, titleNatural + 6.0 + pinRoom + natural > textWidth, valueNatural + 8.0 + natural > textWidth {
                // No room for the time: how long ago, the shortest form ("5m", "5 мин", "now").
                self.stampLabel.text = RelayAppsStrings.current.age(sinceMs: Int64(checked.timeIntervalSince1970 * 1000.0))
                natural = ceil(self.stampLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 15.0)).width)
            }
            if titleNatural + 6.0 + pinRoom + natural <= textWidth || !self.hasValue {
                stampWidth = min(natural, textWidth * 0.6)
            } else if valueNatural + 8.0 + natural <= textWidth {
                stampWidth = natural
                stampOnValue = true
            } else if self.needsText != nil {
                stampWidth = min(natural, textWidth * 0.5)
            } else {
                self.stampLabel.frame = .zero
            }
        }
        let titleWidth = max(0.0, textWidth - (stampWidth > 0.0 || !self.pinView.isHidden ? pinRoom : 0.0) - (stampWidth > 0.0 && !stampOnValue ? stampWidth + 6.0 : 0.0))
        if self.hasValue {
            let top = floor((bounds.height - 15.0 - 2.0 - 19.0) / 2.0)
            self.titleLabel.frame = CGRect(x: left, y: top, width: titleWidth, height: 15.0)
            self.valueLabel.frame = CGRect(x: left, y: top + 17.0, width: stampOnValue ? textWidth - stampWidth - 8.0 : textWidth, height: 19.0)
            if stampWidth > 0.0 {
                self.stampLabel.frame = CGRect(x: bounds.width - padding - stampWidth, y: stampOnValue ? top + 19.0 : top, width: stampWidth, height: 15.0)
            }
        } else {
            self.valueLabel.frame = CGRect(x: left, y: floor((bounds.height - 19.0) / 2.0), width: textWidth, height: 19.0)
        }
        if stampWidth > 0.0 && !stampOnValue {
            // The pin before the stamp.
            self.pinView.frame = CGRect(x: self.stampLabel.frame.minX - 15.0, y: self.stampLabel.frame.minY + 2.0, width: 11.0, height: 11.0)
        } else {
            self.pinView.frame = CGRect(x: bounds.width - 20.0, y: 8.0, width: 11.0, height: 11.0)
        }
    }

    @objc private func tapped() {
        guard let tile = self.tile else {
            return
        }
        self.inline?.cardTapped(tile)
    }

    // MARK: Highlight (Telegram's list rows and tiles darken under the finger and fade back when it lifts)

    private var highlightView: UIView?

    private func setHighlighted(_ highlighted: Bool, animated: Bool = true) {
        if highlighted {
            let view: UIView
            if let current = self.highlightView {
                view = current
            } else {
                view = UIView()
                view.isUserInteractionEnabled = false
                view.layer.cornerCurve = .continuous
                self.insertSubview(view, at: 0)
                self.highlightView = view
            }
            view.frame = self.bounds
            view.layer.cornerRadius = self.layer.cornerRadius
            view.backgroundColor = self.theme.isDark ? UIColor(white: 1.0, alpha: 0.1) : UIColor(white: 0.0, alpha: 0.08)
            view.layer.removeAllAnimations()
            view.alpha = 1.0
        } else if let view = self.highlightView, view.alpha > 0.0 {
            if animated {
                UIView.animate(withDuration: 0.2) {
                    view.alpha = 0.0
                }
            } else {
                view.layer.removeAllAnimations()
                view.alpha = 0.0
            }
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if self.inline?.reveal ?? 0.0 > 0.5 {
            self.setHighlighted(true)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        self.setHighlighted(false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        self.setHighlighted(false)
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        self.inline?.cardPanned(recognizer)
    }

    /// Only a vertical drag is the list's (a horizontal one is nothing here).
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            // In the panel the cards move nothing (the sheet's swipe up closes it).
            guard self.inline?.scroller?.relayHubListOffset() != nil else {
                return false
            }
            let velocity = pan.velocity(in: self)
            return abs(velocity.y) > abs(velocity.x)
        }
        return true
    }
}

/// The card's visual: an emoji on a tinted square, or a spark, bars or a ring drawn in the tone's colour.
final class RelayHubCardVisualView: UIView {
    private var visual: RelayHubCardVisual?
    private var tint: UIColor = .systemBlue
    private var dark = false
    private let iconLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isOpaque = false
        self.backgroundColor = .clear
        self.contentMode = .redraw
        self.iconLabel.textAlignment = .center
        self.iconLabel.adjustsFontSizeToFitWidth = true
        self.iconLabel.minimumScaleFactor = 0.5
        self.addSubview(self.iconLabel)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// The card's visual as a picture (a menu row's icon: the Hidden for Now list), drawn in its colours; nil for a
    /// card without a visual.
    static func image(for widget: RelayHubWidget, theme: RelayAppsTheme, side: CGFloat = 26.0) -> UIImage? {
        let content = RelayHubCardContent.make(widget)
        guard let visual = content.visual else {
            return nil
        }
        let view = RelayHubCardVisualView(frame: CGRect(x: 0.0, y: 0.0, width: side, height: side))
        view.update(visual: visual, tint: RelayHubCardVisualView.tint(tone: content.tone, theme: theme), dark: theme.isDark)
        view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
        let image = renderer.image { context in
            view.layer.render(in: context.cgContext)
        }
        return image.withRenderingMode(.alwaysOriginal)
    }

    /// The tone's colour (neutral: the theme's accent), as the status dots.
    static func tint(tone: String, theme: RelayAppsTheme) -> UIColor {
        switch tone {
        case "ok": return .systemGreen
        case "warn": return .systemOrange
        case "bad": return .systemRed
        case "info": return .systemBlue
        default: return theme.accent
        }
    }

    func update(visual: RelayHubCardVisual?, tint: UIColor, dark: Bool) {
        self.visual = visual
        self.tint = tint
        self.dark = dark
        if case let .icon(text) = visual {
            self.iconLabel.text = text
            self.iconLabel.isHidden = false
        } else {
            self.iconLabel.text = nil
            self.iconLabel.isHidden = true
        }
        self.setNeedsLayout()
        self.setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.iconLabel.font = .systemFont(ofSize: floor(self.bounds.height * 0.62))
        self.iconLabel.frame = self.bounds.insetBy(dx: 2.0, dy: 2.0)
        self.setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let visual = self.visual, let context = UIGraphicsGetCurrentContext() else {
            return
        }
        let bounds = self.bounds
        switch visual {
        case .icon:
            let fill = self.tint.withAlphaComponent(self.dark ? 0.24 : 0.16)
            fill.setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: bounds.height * 0.3).fill()
        case let .spark(values):
            let box = bounds.insetBy(dx: 2.0, dy: 4.0)
            let step = values.count > 1 ? box.width / CGFloat(values.count - 1) : 0.0
            let points = values.enumerated().map { index, value in
                CGPoint(x: box.minX + CGFloat(index) * step, y: box.maxY - CGFloat(value) * box.height)
            }
            let path = UIBezierPath()
            for (index, point) in points.enumerated() {
                if index == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
            path.lineWidth = 2.0
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            self.tint.setStroke()
            path.stroke()
            if let last = points.last {
                self.tint.setFill()
                UIBezierPath(ovalIn: CGRect(x: last.x - 2.5, y: last.y - 2.5, width: 5.0, height: 5.0)).fill()
            }
        case let .bars(values):
            let box = bounds.insetBy(dx: 1.0, dy: 3.0)
            let gap: CGFloat = values.count > 6 ? 1.0 : 2.0
            let width = max(1.0, (box.width - gap * CGFloat(values.count - 1)) / CGFloat(values.count))
            for (index, value) in values.enumerated() {
                let height = max(2.0, CGFloat(value) * box.height)
                let bar = CGRect(x: box.minX + CGFloat(index) * (width + gap), y: box.maxY - height, width: width, height: height)
                self.tint.withAlphaComponent(index == values.count - 1 ? 1.0 : 0.55).setFill()
                UIBezierPath(roundedRect: bar, byRoundingCorners: [.topLeft, .topRight], cornerRadii: CGSize(width: min(2.0, width / 2.0), height: min(2.0, width / 2.0))).fill()
            }
        case let .ring(value):
            let line: CGFloat = 3.5
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let radius = min(bounds.width, bounds.height) / 2.0 - line / 2.0 - 1.0
            context.setLineWidth(line)
            context.setLineCap(.round)
            context.setStrokeColor(self.tint.withAlphaComponent(0.2).cgColor)
            context.addArc(center: center, radius: radius, startAngle: 0.0, endAngle: .pi * 2.0, clockwise: false)
            context.strokePath()
            if value > 0.0 {
                let start = -CGFloat.pi / 2.0
                context.setStrokeColor(self.tint.cgColor)
                context.addArc(center: center, radius: radius, startAngle: start, endAngle: start + CGFloat(value) * .pi * 2.0, clockwise: false)
                context.strokePath()
            }
        }
    }
}
