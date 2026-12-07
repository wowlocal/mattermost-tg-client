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

    public init(title: String, value: String, glyph: Glyph, tone: String) {
        self.title = title
        self.value = value
        self.glyph = glyph
        self.tone = tone
    }

    public static func make(title widgetTitle: String, slug: String, template: String?, fields: String?, data: String? = nil) -> RelayHubCardContent {
        let fallbackTitle = widgetTitle.isEmpty ? slug : widgetTitle
        let object: [String: Any] = {
            // The fields, else the data the server mirrors them into (as Android reads them).
            guard let raw = template != nil ? (fields ?? data) : nil, let bytes = raw.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                return [:]
            }
            return parsed
        }()
        let text: (Any?) -> String? = { value in
            switch value {
            case let string as String:
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() || !number.doubleValue.isFinite {
                    return nil
                }
                return RelayHubCardContent.numberText(number)
            default:
                return nil
            }
        }
        let title = text(object["title"]) ?? fallbackTitle
        let tone = text(object["tone"]) ?? "neutral"
        switch template {
        case "stat":
            // Value and unit ("3 green"), else value and caption ("€1240 left"); exactly Android's compactLine (a unit is
            // always set apart: a bot that wants "64%" sends value "64%").
            guard let value = text(object["value"]) else {
                return RelayHubCardContent(title: title, value: "", glyph: .stat, tone: tone)
            }
            var line = value
            if let unit = text(object["unit"]) {
                line = value + " " + unit
            } else if let caption = text(object["caption"]) {
                line = value + " " + caption
            }
            return RelayHubCardContent(title: title, value: line, glyph: .stat, tone: tone)
        case "progress":
            // "step · 50%".
            var parts: [String] = []
            if let steps = object["steps"] as? [Any], let current = RelayHubCardContent.index((object["current"] as? NSNumber)?.doubleValue, count: steps.count), let step = text(steps[current]) {
                parts.append(step)
            }
            if let percent = RelayHubCardContent.percentText((object["percent"] as? NSNumber)?.doubleValue) {
                parts.append(percent)
            }
            if parts.isEmpty, let eta = text(object["eta"]) {
                parts.append(eta)
            }
            return RelayHubCardContent(title: title, value: parts.joined(separator: " · "), glyph: .progress, tone: tone)
        case "list":
            // "first label · value +N".
            let rows = (object["rows"] as? [[String: Any]]) ?? []
            var value = ""
            if let row = rows.first, let label = text(row["label"]) {
                value = label
                if let rowValue = text(row["value"]) {
                    value += " · " + rowValue
                }
                if rows.count > 1 {
                    value += " +\(rows.count - 1)"
                }
            }
            return RelayHubCardContent(title: title, value: value, glyph: .list, tone: tone)
        default:
            // A title-only or custom html widget: its title alone.
            return RelayHubCardContent(title: fallbackTitle, value: "", glyph: .widget, tone: "neutral")
        }
    }

    /// A percent from server data, safe for any number: finite only, clamped to 0…100, then rounded ("50%"). A bot's
    /// 1e20 made `Int(percent.rounded())` trap, on every launch (the band composes at each navigation bar update).
    public static func percentText(_ value: Double?) -> String? {
        guard let value, value.isFinite else {
            return nil
        }
        return "\(Int(min(100.0, max(0.0, value)).rounded()))%"
    }

    /// An index from server data into `count` items: finite and in range only (never a trapping conversion).
    public static func index(_ value: Double?, count: Int) -> Int? {
        guard let value, value.isFinite, count > 0 else {
            return nil
        }
        let floored = value.rounded(.down)
        guard floored >= 0.0, floored < Double(count) else {
            return nil
        }
        return Int(floored)
    }

    /// A number as text: integers without a fraction ("3", "1240"), others as written ("2.5"); never a trap.
    static func numberText(_ number: NSNumber) -> String {
        let value = number.doubleValue
        if value.isFinite, value == value.rounded(), abs(value) < 1e15 {
            return String(Int64(value))
        }
        return number.stringValue
    }

    public static func make(_ widget: RelayHubWidget) -> RelayHubCardContent {
        return self.make(title: widget.title, slug: widget.slug, template: widget.template, fields: widget.fields, data: widget.data)
    }
}

/// The inline Hub's layout, pure (Android's the same): compact cards two to a row, 56 pt tall, at most 8; an odd last
/// card spans the row (never a lone tile at the left).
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

    /// The frames of `count` cards in order (top-left origin), and the content's height (with a footer row when
    /// `footer`; 0 with neither).
    public func frames(count: Int, footer: Bool) -> (frames: [CGRect], height: CGFloat) {
        let count = min(count, RelayHubInlineMetrics.maxCards)
        let inner = max(0.0, self.width - RelayHubInlineMetrics.sideInset * 2.0)
        let half = floor((inner - RelayHubInlineMetrics.gap) / 2.0)
        var frames: [CGRect] = []
        for index in 0 ..< count {
            let row = index / 2
            let y = RelayHubInlineMetrics.topInset + CGFloat(row) * (RelayHubInlineMetrics.cardHeight + RelayHubInlineMetrics.gap)
            if index == count - 1, index % 2 == 0 {
                frames.append(CGRect(x: RelayHubInlineMetrics.sideInset, y: y, width: inner, height: RelayHubInlineMetrics.cardHeight))
            } else {
                let x = RelayHubInlineMetrics.sideInset + (index % 2 == 0 ? 0.0 : inner - half)
                frames.append(CGRect(x: x, y: y, width: half, height: RelayHubInlineMetrics.cardHeight))
            }
        }
        let rows = (count + 1) / 2
        var height: CGFloat = 0.0
        if rows > 0 {
            height = RelayHubInlineMetrics.topInset + CGFloat(rows) * RelayHubInlineMetrics.cardHeight + CGFloat(rows - 1) * RelayHubInlineMetrics.gap + RelayHubInlineMetrics.bottomInset
            if footer {
                height += RelayHubInlineMetrics.footerHeight
            }
        }
        return (frames, height)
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
    /// How much of the band shows (0 closed … its height open; more while rubber-banding).
    public private(set) var reveal: CGFloat = 0.0
    private var expanded = false
    private var cards: [String: RelayHubCardView] = [:]
    private let footerButton = UIButton(type: .system)
    private var observer: Int?
    private var menuUp = false
    private var pendingRefresh = false
    private var layoutWidth: CGFloat = 0.0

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

    /// Anything to show: no cards and no footer means the pull behaves exactly as stock (no band).
    public var hasContent: Bool {
        return !self.tiles.isEmpty
    }

    private var footerText: String? {
        var parts: [String] = []
        if self.moreCount > 0 {
            parts.append("\(self.moreCount) more")
        }
        if !self.composed.hidden.isEmpty {
            parts.append("\(self.composed.hidden.count) hidden for now")
        }
        let muted = self.store.mutedBots.count
        if muted > 0 {
            parts.append("\(muted) bot\(muted == 1 ? "" : "s") muted · Unmute")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The band's height at `width` (0: nothing to show).
    public func contentHeight(width: CGFloat) -> CGFloat {
        guard self.hasContent else {
            return 0.0
        }
        return RelayHubInlineMetrics(width: width).frames(count: self.tiles.count, footer: self.footerText != nil).height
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
        if full > 0.0, reveal >= full - 1.0 {
            self.store.markSeen()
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
        // Showing: the cards update in place; one that went (removed, muted, expired) leaves.
        let now = Date()
        let refresh: (RelayHubTile) -> RelayHubTile? = { [store] tile in
            guard let widget = store.widget(tile.id), !widget.muted, !widget.isExpired(now: now) else {
                return nil
            }
            var tile = tile
            tile.widget = widget
            tile.stale = widget.isStale(now: now)
            return tile
        }
        let before = self.contentHeight(width: self.layoutWidth)
        self.composed.tiles = self.composed.tiles.compactMap(refresh)
        self.composed.more = self.composed.more.compactMap(refresh)
        self.composed.hidden = self.composed.hidden.filter { self.store.widget($0.widget.id).map { !$0.muted } ?? false }
        self.rebuild()
        if self.contentHeight(width: self.layoutWidth) != before {
            self.heightChanged?()
        }
        if !self.hasContent {
            self.scroller?.relayHubCollapse()
        }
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
            let title = NSMutableAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 13.0, weight: .regular), .foregroundColor: self.theme.secondaryText])
            if let range = text.range(of: "Unmute") {
                title.addAttributes([.foregroundColor: self.theme.accent, .font: UIFont.systemFont(ofSize: 13.0, weight: .semibold)], range: NSRange(range, in: text))
            }
            if let range = text.range(of: " more") {
                title.addAttributes([.foregroundColor: self.theme.accent], range: NSRange(text.startIndex ..< range.upperBound, in: text))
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
            self.layoutWidth = width
            if self.contentHeight(width: width) != before {
                self.heightChanged?()
            }
        }
        let tiles = self.tiles
        let laid = RelayHubInlineMetrics(width: width).frames(count: tiles.count, footer: self.footerText != nil)
        for (index, tile) in tiles.enumerated() {
            if index < laid.frames.count {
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
    }

    func menuDidHide() {
        self.menuUp = false
        if self.pendingRefresh {
            self.pendingRefresh = false
            self.storeChanged()
        }
    }

    /// The footer: "N more" shows the rest; the hidden-for-now sheet and Unmute through an action sheet.
    @objc private func footerTapped() {
        let muted = self.store.mutedBots
        let hidden = self.composed.hidden
        if self.moreCount > 0, hidden.isEmpty, muted.isEmpty {
            self.showMore()
            return
        }
        guard let presenter = self.presentingController else {
            return
        }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        if self.moreCount > 0 {
            sheet.addAction(UIAlertAction(title: "Show \(self.moreCount) More", style: .default) { [weak self] _ in
                self?.showMore()
            })
        }
        if !hidden.isEmpty {
            sheet.addAction(UIAlertAction(title: "Hidden for Now…", style: .default) { [weak self] _ in
                self?.presentHidden()
            })
        }
        for bot in muted {
            sheet.addAction(UIAlertAction(title: "Unmute \(bot.name)", style: .default) { [weak self] _ in
                guard let self else {
                    return
                }
                Task { @MainActor in
                    await self.store.setMuted(bot: bot.bot, muted: false)
                }
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = self.footerButton
            popover.sourceRect = self.footerButton.bounds
        }
        presenter.present(sheet, animated: true)
    }

    private func showMore() {
        guard self.moreCount > 0 else {
            return
        }
        self.expanded = true
        self.rebuild()
        self.heightChanged?()
    }

    private func presentHidden() {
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
                    "title": tile.widget.title,
                    "card_title": content.title,
                    "card_value": content.value,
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

/// One compact card: the bot's avatar (a tone-tinted glyph until it loads), the title (small, secondary) and the value
/// line (15 bold); a card with no value line shows its title alone in the value's style. Dimmed when stale. A tap opens the link, a long press is the menu, a vertical drag moves the list.
@MainActor
final class RelayHubCardView: UIView, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate {
    private weak var inline: RelayHubInlineView?
    private(set) var tile: RelayHubTile?
    private let iconView = UIView()
    private let glyphView = UIImageView()
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let pinView = UIImageView(image: UIImage(systemName: "pin.fill"))
    private let avatarView = UIImageView()
    private var avatarBot: String?
    private var theme: RelayAppsTheme = .system(dark: false)
    private var hasValue = true

    init(inline: RelayHubInlineView) {
        self.inline = inline
        super.init(frame: .zero)
        self.layer.cornerRadius = RelayHubInlineMetrics.cornerRadius
        self.layer.cornerCurve = .continuous
        self.iconView.layer.cornerRadius = 15.0
        self.iconView.layer.cornerCurve = .continuous
        self.iconView.isUserInteractionEnabled = false
        self.addSubview(self.iconView)
        self.glyphView.contentMode = .center
        self.glyphView.tintColor = .white
        self.iconView.addSubview(self.glyphView)
        self.avatarView.clipsToBounds = true
        self.avatarView.layer.cornerRadius = 15.0
        self.avatarView.isUserInteractionEnabled = false
        self.addSubview(self.avatarView)
        self.titleLabel.font = .systemFont(ofSize: 12.0, weight: .regular)
        self.titleLabel.lineBreakMode = .byTruncatingTail
        self.addSubview(self.titleLabel)
        self.valueLabel.font = .systemFont(ofSize: 15.0, weight: .bold)
        self.valueLabel.lineBreakMode = .byTruncatingTail
        self.addSubview(self.valueLabel)
        self.pinView.contentMode = .scaleAspectFit
        self.pinView.isHidden = true
        self.addSubview(self.pinView)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tapped)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panned(_:)))
        pan.delegate = self
        self.addGestureRecognizer(pan)
        self.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(tile: RelayHubTile, theme: RelayAppsTheme) {
        self.tile = tile
        self.theme = theme
        let content = RelayHubCardContent.make(tile.widget)
        self.accessibilityIdentifier = "relay-hub-card-\(tile.id)"
        self.accessibilityLabel = "\(content.title), \(content.value), \(tile.widget.botName)\(tile.stale ? ", not updated lately" : "")"
        self.backgroundColor = theme.isDark ? UIColor(white: 1.0, alpha: 0.09) : UIColor(white: 0.0, alpha: 0.05)
        let tint: UIColor
        switch content.tone {
        case "ok": tint = .systemGreen
        case "warn": tint = .systemOrange
        case "bad": tint = .systemRed
        case "info": tint = .systemBlue
        default: tint = theme.accent
        }
        self.iconView.backgroundColor = tint
        let symbol: String
        switch content.glyph {
        case .stat: symbol = "chart.bar.fill"
        case .progress: symbol = "clock.arrow.circlepath"
        case .list: symbol = "list.bullet"
        case .widget: symbol = "square.grid.2x2.fill"
        }
        self.glyphView.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.0, weight: .semibold))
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
        if self.avatarBot != tile.widget.bot {
            self.avatarBot = tile.widget.bot
            self.avatarView.image = nil
            let bot = tile.widget.bot
            RelayHubPresenter.avatar?(bot, 30.0) { [weak self] image in
                guard let self, self.avatarBot == bot else {
                    return
                }
                self.avatarView.image = image
                self.iconView.isHidden = image != nil
            }
        }
        self.iconView.isHidden = self.avatarView.image != nil
        self.titleLabel.textColor = theme.secondaryText
        self.valueLabel.textColor = theme.primaryText
        self.pinView.isHidden = !tile.pinned
        self.pinView.tintColor = theme.secondaryText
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
        let icon: CGFloat = 30.0
        self.iconView.frame = CGRect(x: 10.0, y: floor((bounds.height - icon) / 2.0), width: icon, height: icon)
        self.glyphView.frame = self.iconView.bounds
        self.avatarView.frame = self.iconView.frame
        let left = self.iconView.frame.maxX + 10.0
        let right: CGFloat = self.pinView.isHidden ? 10.0 : 24.0
        let textWidth = max(0.0, bounds.width - left - right)
        if self.hasValue {
            let top = floor((bounds.height - 15.0 - 2.0 - 19.0) / 2.0)
            self.titleLabel.frame = CGRect(x: left, y: top, width: textWidth, height: 15.0)
            self.valueLabel.frame = CGRect(x: left, y: top + 17.0, width: textWidth, height: 19.0)
        } else {
            self.valueLabel.frame = CGRect(x: left, y: floor((bounds.height - 19.0) / 2.0), width: textWidth, height: 19.0)
        }
        self.pinView.frame = CGRect(x: bounds.width - 20.0, y: 8.0, width: 11.0, height: 11.0)
    }

    @objc private func tapped() {
        guard let tile = self.tile else {
            return
        }
        self.inline?.cardTapped(tile)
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

    // MARK: UIContextMenuInteractionDelegate

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let tile = self.tile, let inline = self.inline, inline.reveal > 0.5 else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak inline] _ in
            return inline?.menu(for: tile)
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        self.inline?.menuWillShow()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        if let animator {
            animator.addCompletion { [weak self] in
                self?.inline?.menuDidHide()
            }
        } else {
            self.inline?.menuDidHide()
        }
    }
}
