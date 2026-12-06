import Foundation
import UIKit

/// What the Hub's panel asks of its host (Relay: `RelayHubRelayHost`): the navigation a tile leads to.
@MainActor
public protocol RelayHubPanelHost: AnyObject {
    /// A tile's tap: its link (the chat, a post, an app full screen, a web page). The panel is closing already.
    func relayHubOpen(_ widget: RelayHubWidget)
    /// The menu's Open Chat with <bot>. The panel is closing already.
    func relayHubOpenChat(_ widget: RelayHubWidget)
    /// The panel went away (any way).
    func relayHubPanelDidClose(_ panel: RelayHubPanel)
}

/// The Hub's panel (docs/relay-nav-activity-hub.md, §5.1–5.3): a sheet that drops from under a navigation bar over a
/// dimmed screen, with the person's tiles in two columns (`RelayHubMetrics`) and, when bots are muted, a footer that
/// unmutes them. While the finger pulls it the tiles show pictures; once it has settled open, the visible tiles run
/// live (`RelayHubWidgetHost`, at most 8). Closed by a tap on the dim, a swipe up, the escape gesture, or the host.
@MainActor
public final class RelayHubPanel: UIView, UIScrollViewDelegate {
    public enum Phase: String {
        case pulling
        case opening
        case open
        case closing
        case closed
    }

    public let store: RelayHubStore
    public weak var host: RelayHubPanelHost?
    public private(set) var phase: Phase = .pulling
    public private(set) var theme: RelayAppsTheme

    /// Window-space geometry the panel hangs from.
    private var top: CGFloat
    private var column: CGRect

    private let dimView = UIView()
    /// Clips the sheet under the bar; touches outside the sheet go through it to the dim.
    private let clipView = RelayHubPassthroughView()
    private let sheetView = UIView()
    private let backgroundView = UIVisualEffectView(effect: nil)
    private let tintView = UIView()
    private let scrollView = UIScrollView()
    private let footerButton = UIButton(type: .system)
    /// "2 more": the tiles that did not fit the budget (relevance), shown on a tap.
    private let moreButton = UIButton(type: .system)
    /// "3 hidden for now": the Hidden for Now sheet.
    private let hiddenButton = UIButton(type: .system)
    /// "Smart Hub: On": the switch.
    private let smartButton = UIButton(type: .system)
    /// The Smart Hub row's switch: its state; the whole row takes the tap (a control's tracking does not survive
    /// Relay's window, so the row's tap recognizer flips it).
    private let smartSwitch = UISwitch()
    /// The panel's content at this appearance: composed once (at the pull's touch-down) and kept while open; only the
    /// person's own actions recompose it (relevance design §5.3: nothing moves under the person's eyes).
    public private(set) var composed: RelayHubComposed = .empty
    private var expanded = false
    private let handleView = UIView()
    /// Over the sheet while a tile's menu is up, as dark as the dim beside it: the menu's glass then has one backdrop
    /// (no seam at the sheet's bottom edge); the lifted tile stays bright above it.
    private let menuShade = UIView()
    private var tileViews: [String: RelayHubTileView] = [:]
    private var observer: Int?
    private var visibleHeight: CGFloat = 0.0
    private var liveTimer: Foundation.Timer?
    /// The menu of a tile is up: the tiles are not rebuilt under it.
    private var menuUp = false
    private var rebuildPending = false

    public init(store: RelayHubStore, theme: RelayAppsTheme, top: CGFloat, column: CGRect, frame: CGRect) {
        self.store = store
        self.theme = theme
        self.top = top
        self.column = column
        super.init(frame: frame)
        self.accessibilityIdentifier = "relay-hub-panel"
        self.accessibilityViewIsModal = true

        self.dimView.backgroundColor = UIColor(white: 0.0, alpha: 1.0)
        self.dimView.alpha = 0.0
        self.dimView.accessibilityIdentifier = "relay-hub-dim"
        self.dimView.accessibilityLabel = "Close Hub"
        // Gesture recognizers, not control events: Relay's window cancels a control's tracking (measured on the iPad
        // simulator: a tap on a UIControl dim never closed the panel, a tile's tap recognizer always fired).
        self.dimView.isAccessibilityElement = true
        self.dimView.accessibilityTraits = .button
        self.dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.dimTapped)))
        self.addSubview(self.dimView)

        self.clipView.clipsToBounds = true
        self.addSubview(self.clipView)
        self.clipView.addSubview(self.sheetView)

        self.sheetView.clipsToBounds = true
        self.sheetView.layer.cornerRadius = 28.0
        self.sheetView.layer.cornerCurve = .continuous
        self.sheetView.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        self.sheetView.addSubview(self.backgroundView)
        self.backgroundView.contentView.addSubview(self.tintView)

        self.scrollView.alwaysBounceVertical = false
        self.scrollView.showsVerticalScrollIndicator = false
        self.scrollView.delegate = self
        self.scrollView.accessibilityIdentifier = "relay-hub-scroll"
        self.sheetView.addSubview(self.scrollView)

        self.footerButton.titleLabel?.font = .systemFont(ofSize: 13.0, weight: .regular)
        self.footerButton.accessibilityIdentifier = "relay-hub-unmute"
        self.footerButton.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.footerTapped)))
        self.scrollView.addSubview(self.footerButton)
        for (button, id, action) in [(self.moreButton, "relay-hub-more", #selector(self.moreTapped)), (self.hiddenButton, "relay-hub-hidden", #selector(self.hiddenTapped)), (self.smartButton, "relay-hub-smart", #selector(self.smartTapped))] {
            button.titleLabel?.font = .systemFont(ofSize: 13.0, weight: .regular)
            button.accessibilityIdentifier = id
            button.addGestureRecognizer(UITapGestureRecognizer(target: self, action: action))
            button.isHidden = true
            self.scrollView.addSubview(button)
        }
        self.smartButton.contentHorizontalAlignment = .leading
        self.smartButton.titleLabel?.font = .systemFont(ofSize: 15.0, weight: .regular)
        self.smartButton.accessibilityTraits = [.button]
        self.smartSwitch.isUserInteractionEnabled = false
        self.smartSwitch.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        self.smartButton.addSubview(self.smartSwitch)

        self.handleView.layer.cornerRadius = 2.5
        self.handleView.isUserInteractionEnabled = false
        self.sheetView.addSubview(self.handleView)
        self.menuShade.backgroundColor = .black
        self.menuShade.alpha = 0.0
        self.menuShade.isUserInteractionEnabled = false
        self.sheetView.addSubview(self.menuShade)

        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(self.swipedUp))
        swipe.direction = .up
        self.sheetView.addGestureRecognizer(swipe)
        let dimSwipe = UISwipeGestureRecognizer(target: self, action: #selector(self.swipedUp))
        dimSwipe.direction = .up
        self.dimView.addGestureRecognizer(dimSwipe)

        self.applyTheme()
        self.observer = store.addObserver { [weak self] in
            self?.storeChanged()
        }
        self.composed = store.compose()
        store.noteShown(self.composed.tiles.map(\.id))
        self.rebuild(animated: false)
        self.isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.liveTimer?.invalidate()
        if let observer = self.observer {
            let store = self.store
            relayOnMain {
                store.removeObserver(observer)
            }
        }
    }

    // MARK: Geometry

    private var metrics: RelayHubMetrics {
        return RelayHubMetrics(width: self.column.width)
    }

    private var contentTop: CGFloat {
        return 14.0
    }

    /// The footer's rows, in order: "N more", "N hidden for now", "N bots muted · Unmute", "Smart Hub".
    private var footerRows: [UIButton] {
        var rows: [UIButton] = []
        if !self.expanded && !self.composed.more.isEmpty {
            rows.append(self.moreButton)
        }
        if !self.composed.hidden.isEmpty {
            rows.append(self.hiddenButton)
        }
        if !self.store.mutedBots.isEmpty {
            rows.append(self.footerButton)
        }
        if self.store.hasRelevance {
            rows.append(self.smartButton)
        }
        return rows
    }

    private var footerHeight: CGFloat {
        let count = self.footerRows.count
        return count == 0 ? 0.0 : CGFloat(count) * 34.0 + 10.0
    }

    /// The tiles on the panel: the composition's, and the ones behind "N more" once it was tapped.
    private var tiles: [RelayHubTile] {
        return self.composed.tiles + (self.expanded ? self.composed.more : [])
    }

    /// The sheet's height when open: its tiles and footer, at most what fits above the bottom 15 % of the screen.
    private var fullHeight: CGFloat {
        let frames = self.metrics.frames(self.tiles.map(\.size))
        // The bottom: the grabber (5 pt) with 10 pt below it.
        let content = self.contentTop + frames.height + (self.tiles.isEmpty ? 0.0 : 16.0) + self.footerHeight + 22.0
        let available = max(120.0, self.bounds.height - self.localTop - self.bounds.height * 0.15)
        return min(content, available)
    }

    private var localTop: CGFloat {
        return self.convert(CGPoint(x: 0.0, y: self.top), from: nil).y
    }

    private var localColumn: CGRect {
        return self.convert(self.column, from: nil)
    }

    public func update(top: CGFloat, column: CGRect) {
        self.top = top
        self.column = column
        self.setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        self.layoutPanel()
    }

    private func layoutPanel() {
        let bounds = self.bounds
        let top = self.localTop
        let column = self.localColumn
        self.dimView.frame = bounds
        self.clipView.frame = CGRect(x: 0.0, y: top, width: bounds.width, height: max(0.0, bounds.height - top))
        let full = self.fullHeight
        let visible = self.visibleHeight
        // The sheet slides down from behind the bar: its bottom edge follows the finger; past full height it stretches.
        let sheetHeight = max(full, visible)
        self.sheetView.frame = CGRect(x: column.minX, y: visible - sheetHeight, width: column.width, height: sheetHeight)
        self.backgroundView.frame = self.sheetView.bounds
        self.tintView.frame = self.backgroundView.bounds
        self.menuShade.frame = self.sheetView.bounds
        self.scrollView.frame = CGRect(x: 0.0, y: max(0.0, sheetHeight - full), width: column.width, height: full)
        self.handleView.frame = CGRect(x: floor((column.width - 36.0) / 2.0), y: sheetHeight - 10.0 - 5.0, width: 36.0, height: 5.0)
        let fraction = min(1.0, visible / max(1.0, min(full, RelayHubPullController.threshold * 2.0)))
        self.dimView.alpha = 0.32 * fraction
        self.layoutTiles()
    }

    private func layoutTiles() {
        let metrics = self.metrics
        let frames = metrics.frames(self.tiles.map(\.size))
        for (index, tile) in self.tiles.enumerated() {
            guard let view = self.tileViews[tile.id], index < frames.frames.count else {
                continue
            }
            let frame = frames.frames[index].offsetBy(dx: 0.0, dy: self.contentTop)
            if view.bounds.size != frame.size {
                view.frame = frame
                view.setNeedsLayout()
            } else {
                view.frame = frame
            }
        }
        var y = self.contentTop + frames.height + (self.tiles.isEmpty ? 0.0 : 16.0)
        let rows = self.footerRows
        for button in [self.moreButton, self.hiddenButton, self.footerButton, self.smartButton] {
            button.isHidden = !rows.contains(button)
        }
        for button in rows {
            button.frame = CGRect(x: RelayHubMetrics.inset, y: y, width: metrics.contentWidth, height: 32.0)
            y += 34.0
        }
        let switchSize = self.smartSwitch.frame.size
        self.smartSwitch.center = CGPoint(x: metrics.contentWidth - switchSize.width / 2.0, y: 16.0)
        if !rows.isEmpty {
            y += 10.0
        }
        self.scrollView.contentSize = CGSize(width: self.column.width, height: y + 14.0)
    }

    // MARK: Content

    /// The store changed (data, a removal, a mute, a bot's update): the shown tiles take their widgets' new state in
    /// place; a tile whose widget went (removed, muted, expired) leaves; nothing new comes in and nothing moves until
    /// the next appearance.
    private func storeChanged() {
        if self.menuUp {
            self.rebuildPending = true
            return
        }
        self.refreshFromStore()
        self.rebuild(animated: self.phase == .open)
    }

    private func refreshFromStore() {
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
        self.composed.tiles = self.composed.tiles.compactMap(refresh)
        self.composed.more = self.composed.more.compactMap(refresh)
        self.composed.hidden = self.composed.hidden.filter { self.store.widget($0.widget.id).map { !$0.muted } ?? false }
    }

    /// The person acted (a menu item, Show Now, the switch): the panel composes again at once (the expected
    /// consequence of their own action), and once more shortly after, when the engine has applied the choice.
    func recompose() {
        let apply: () -> Void = { [weak self] in
            guard let self, self.phase == .open || self.phase == .opening else {
                return
            }
            self.composed = self.store.compose()
            self.store.noteShown(self.composed.tiles.map(\.id))
            self.rebuild(animated: true)
        }
        apply()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: apply)
    }

    private func rebuild(animated: Bool) {
        let tiles = self.tiles
        let ids = Set(tiles.map(\.id))
        for (id, view) in self.tileViews where !ids.contains(id) {
            self.store.host.undisplay(id)
            view.removeFromSuperview()
            self.tileViews[id] = nil
        }
        for tile in tiles {
            let view: RelayHubTileView
            if let existing = self.tileViews[tile.id] {
                view = existing
            } else {
                view = RelayHubTileView(panel: self)
                self.tileViews[tile.id] = view
                self.scrollView.addSubview(view)
            }
            view.update(tile: tile, theme: self.theme)
            if !view.isLive {
                view.setPicture(self.store.host.picture(for: tile.widget, dark: self.theme.isDark))
            }
        }
        self.updateFooter()
        if animated {
            UIView.animate(withDuration: 0.3, delay: 0.0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0.0, options: [.allowUserInteraction, .beginFromCurrentState], animations: {
                if self.phase == .open {
                    self.visibleHeight = self.fullHeight
                }
                self.layoutPanel()
            })
        } else {
            if self.phase == .open {
                self.visibleHeight = self.fullHeight
            }
            self.setNeedsLayout()
        }
        if self.phase == .open {
            self.updateLive()
        }
        if self.phase == .open, tiles.isEmpty, self.composed.more.isEmpty, self.composed.hidden.isEmpty, self.store.mutedBots.isEmpty {
            // The last widget went (removed, expired, muted from elsewhere): nothing left to show.
            self.close(animated: true)
        }
    }

    private func updateFooter() {
        let set: (UIButton, String) -> Void = { button, text in
            button.setTitle(text, for: .normal)
            button.accessibilityLabel = text
        }
        if !self.composed.more.isEmpty {
            set(self.moreButton, "\(self.composed.more.count) more")
        }
        if !self.composed.hidden.isEmpty {
            set(self.hiddenButton, "\(self.composed.hidden.count) hidden for now ›")
        }
        let muted = self.store.mutedBots
        if !muted.isEmpty {
            // "1 bot muted · " quiet, "Unmute" in the accent: the action.
            let lead = "\(muted.count) bot\(muted.count == 1 ? "" : "s") muted · "
            let font = UIFont.systemFont(ofSize: 13.0, weight: .regular)
            let title = NSMutableAttributedString(string: lead, attributes: [.font: font, .foregroundColor: self.theme.secondaryText])
            title.append(NSAttributedString(string: "Unmute", attributes: [.font: UIFont.systemFont(ofSize: 13.0, weight: .semibold), .foregroundColor: self.theme.accent]))
            self.footerButton.setAttributedTitle(title, for: .normal)
            self.footerButton.accessibilityLabel = lead + "Unmute"
        }
        // A switch row: "Smart Hub" and its switch.
        set(self.smartButton, "Smart Hub")
        self.smartSwitch.setOn(self.store.smartHub, animated: self.phase == .open)
        self.smartButton.accessibilityValue = self.store.smartHub ? "On" : "Off"
    }

    /// "N more": the tiles that did not fit come in below (the panel grows).
    @objc private func moreTapped() {
        guard !self.expanded, !self.composed.more.isEmpty else {
            return
        }
        self.expanded = true
        self.rebuild(animated: true)
    }

    /// "N hidden for now": the sheet of the widgets relevance (or a scene, or the person) took off, with the bots'
    /// reasons and when they come back; Show Now, Always Show, End Snooze, Open.
    @objc private func hiddenTapped() {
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
                    self.close(animated: true)
                    self.host?.relayHubOpen(widget)
                    return
                }
            }
            self.recompose()
        }
        self.presentedSheet = sheet
        self.menuWillShow()
        presenter.present(sheet, animated: true)
        self.menuDidHideAfter(sheet)
    }

    /// The Hidden for Now sheet while it is up (the debug remote acts on it).
    private weak var presentedSheet: UIViewController?

    /// The Smart Hub row: flips the switch (off: every widget in the person's order).
    @objc private func smartTapped() {
        self.setSmart(!self.store.smartHub)
    }

    public func setSmart(_ on: Bool) {
        self.store.smartHub = on
        self.expanded = false
        self.recompose()
    }

    /// The footer's Unmute: a sheet listing the muted bots (and Unmute All for several), presented through the
    /// panel's controller.
    @objc private func footerTapped() {
        let muted = self.store.mutedBots
        guard !muted.isEmpty, let presenter = self.presentingController else {
            return
        }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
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
        if muted.count > 1 {
            sheet.addAction(UIAlertAction(title: "Unmute All", style: .default) { [weak self] _ in
                guard let self else {
                    return
                }
                Task { @MainActor in
                    for bot in muted {
                        await self.store.setMuted(bot: bot.bot, muted: false)
                    }
                }
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = self.footerButton
            popover.sourceRect = self.footerButton.bounds
        }
        self.menuWillShow()
        presenter.present(sheet, animated: true)
        self.menuDidHideAfter(sheet)
    }

    /// The controller that owns a view above the panel (Relay: `RelayHubPanelHostController`).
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

    private func menuDidHideAfter(_ sheet: UIViewController) {
        // The tiles are not rebuilt under the sheet; once it goes (any action), they are.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak sheet] in
            guard let self else {
                return
            }
            if sheet?.presentingViewController != nil {
                self.menuDidHideAfter(sheet!)
            } else {
                self.menuDidHide()
            }
        }
    }

    private func applyTheme() {
        let style: UIUserInterfaceStyle = self.theme.isDark ? .dark : .light
        self.backgroundView.overrideUserInterfaceStyle = style
        self.backgroundView.effect = UIBlurEffect(style: self.theme.isDark ? .systemChromeMaterialDark : .systemChromeMaterialLight)
        self.tintView.backgroundColor = self.theme.background.withAlphaComponent(0.55)
        for button in [self.footerButton, self.moreButton, self.hiddenButton, self.smartButton] {
            button.tintColor = self.theme.accent
            button.setTitleColor(self.theme.secondaryText, for: .normal)
        }
        // The actions read as actions: the accent for "N more" and "N hidden for now ›", the primary text for the
        // Smart Hub row (its switch carries the accent).
        self.moreButton.setTitleColor(self.theme.accent, for: .normal)
        self.hiddenButton.setTitleColor(self.theme.accent, for: .normal)
        self.smartButton.setTitleColor(self.theme.primaryText, for: .normal)
        self.smartSwitch.onTintColor = self.theme.accent
        self.handleView.backgroundColor = self.theme.secondaryText.withAlphaComponent(0.35)
    }

    public func setTheme(_ theme: RelayAppsTheme) {
        guard theme != self.theme else {
            return
        }
        self.theme = theme
        self.applyTheme()
        self.rebuild(animated: false)
    }

    // MARK: Pull and open

    /// The finger pulls the list `distance` points: the sheet's bottom follows it (pictures only).
    public func setPull(distance: CGFloat, locked: Bool) {
        guard self.phase == .pulling else {
            return
        }
        let full = self.fullHeight
        // Rubber band past the full height.
        let visible = distance <= full ? distance : full + (distance - full) * 0.35
        self.visibleHeight = visible
        self.layoutPanel()
    }

    /// Snaps open (after a locked pull, or at once from a tap): live views boot once it has settled.
    public func open(animated: Bool, completion: (() -> Void)? = nil) {
        guard self.phase == .pulling || self.phase == .closed else {
            return
        }
        self.phase = .opening
        self.isUserInteractionEnabled = true
        self.store.markSeen()
        let finish: () -> Void = { [weak self] in
            guard let self, self.phase == .opening else {
                return
            }
            self.phase = .open
            self.updateLive()
            UIAccessibility.post(notification: .screenChanged, argument: self.tileViews.values.first ?? self)
            completion?()
        }
        guard animated else {
            self.visibleHeight = self.fullHeight
            self.layoutPanel()
            finish()
            return
        }
        UIView.animate(withDuration: 0.42, delay: 0.0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.3, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            self.visibleHeight = self.fullHeight
            self.layoutPanel()
        }, completion: { _ in
            finish()
        })
    }

    /// Springs back up and goes (a pull released before the threshold, a tap on the dim, a swipe up, a tile's link).
    public func close(animated: Bool, completion: (() -> Void)? = nil) {
        guard self.phase != .closing, self.phase != .closed else {
            completion?()
            return
        }
        self.phase = .closing
        self.isUserInteractionEnabled = false
        self.liveTimer?.invalidate()
        self.liveTimer = nil
        // Pictures of the live tiles' last frames go back in before the views leave (so the sheet does not blank).
        for view in self.tileViews.values {
            view.freeze()
        }
        let finish: () -> Void = { [weak self] in
            guard let self else {
                return
            }
            self.phase = .closed
            self.store.host.undisplayAll()
            self.removeFromSuperview()
            self.host?.relayHubPanelDidClose(self)
            completion?()
        }
        guard animated else {
            self.visibleHeight = 0.0
            finish()
            return
        }
        UIView.animate(withDuration: 0.3, delay: 0.0, options: [.curveEaseIn, .beginFromCurrentState], animations: {
            self.visibleHeight = 0.0
            self.layoutPanel()
        }, completion: { _ in
            finish()
        })
    }

    @objc private func dimTapped() {
        self.close(animated: true)
    }

    @objc private func swipedUp() {
        self.close(animated: true)
    }

    public override func accessibilityPerformEscape() -> Bool {
        self.close(animated: true)
        return true
    }

    // MARK: Live views

    /// The tiles inside the sheet's visible part run live; the others show pictures.
    private func updateLive() {
        guard self.phase == .open, self.window != nil else {
            return
        }
        let visibleRect = CGRect(origin: self.scrollView.contentOffset, size: self.scrollView.bounds.size)
        var shown = 0
        for tile in self.tiles {
            guard let view = self.tileViews[tile.id] else {
                continue
            }
            if view.frame.intersects(visibleRect), shown < RelayHubWidgetHost.maxLive {
                shown += 1
                if !view.isLive, let live = self.store.host.display(tile.widget, size: view.bounds.size) {
                    view.setLive(live)
                }
            } else if view.isLive {
                view.freeze()
                self.store.host.undisplay(tile.id)
            }
        }
        // A live view hides its tile's picture once it drew (no blank in between).
        self.liveTimer?.invalidate()
        let timer = Foundation.Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                var waiting = false
                for view in self.tileViews.values where view.isLive && !view.liveDrawn {
                    if let id = view.tile?.id, self.store.host.isRunning(id) {
                        view.liveDidDraw()
                    } else {
                        waiting = true
                    }
                }
                if !waiting {
                    timer.invalidate()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.liveTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak timer] in
            timer?.invalidate()
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        self.updateLive()
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            self.updateLive()
        }
    }

    // MARK: The tiles' actions

    func tileTapped(_ tile: RelayHubTile) {
        guard self.phase == .open else {
            return
        }
        let widget = tile.widget
        self.close(animated: true)
        self.host?.relayHubOpen(widget)
    }

    func menu(for tile: RelayHubTile) -> UIMenu {
        let widget = tile.widget
        var children: [UIMenuElement] = []
        if self.store.hasRelevance {
            // Relevance (design §5.2), above Size: the person's choices about this widget.
            let pinned = self.store.isPinned(widget.id)
            children.append(UIAction(title: pinned ? "Stop Always Showing" : "Always Show", image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { [weak self] _ in
                self?.store.setAlwaysShow(widget.id, !pinned)
                self?.recompose()
            })
            let options: [(String, RelevancePerson.SnoozeOption)] = [("1 Hour", .hour), ("Until Tomorrow", .tomorrow), ("A Week", .week)]
            children.append(UIMenu(title: "Hide for Now", image: UIImage(systemName: "moon.zzz"), children: options.map { title, option in
                UIAction(title: title) { [weak self] _ in
                    self?.store.hideForNow(widget.id, option)
                    self?.recompose()
                }
            }))
            children.append(UIAction(title: "Show Less Like This", image: UIImage(systemName: "hand.thumbsdown")) { [weak self] _ in
                self?.store.showLess(widget.id)
                self?.recompose()
            })
        }
        children.append(UIAction(title: "Move to Top", image: UIImage(systemName: "arrow.up.to.line")) { [weak self] _ in
            self?.store.moveToTop(widget.id)
            self?.recompose()
        })
        if widget.canResize {
            let options = RelayHubSize.allCases.filter { widget.sizes.contains($0) }
            children.append(UIMenu(title: "Size", image: UIImage(systemName: "square.resize"), children: options.map { size in
                UIAction(title: size.title, state: tile.size == size ? .on : .off) { [weak self] _ in
                    self?.store.setSize(size, for: widget.id)
                    self?.recompose()
                }
            }))
        }
        children.append(UIAction(title: "Open Chat with \(widget.botName)", image: UIImage(systemName: "bubble.left")) { [weak self] _ in
            guard let self else {
                return
            }
            self.close(animated: true)
            self.host?.relayHubOpenChat(widget)
        })
        // One order on both platforms (X5): ... Open Chat, Mute <bot>, Remove; destructive last, only Remove red.
        let destructive = UIMenu(title: "", options: .displayInline, children: [
            UIAction(title: "Mute \(widget.botName)", image: UIImage(systemName: "speaker.slash")) { [weak self] _ in
                guard let self else {
                    return
                }
                Task { @MainActor in
                    await self.store.setMuted(bot: widget.bot, muted: true)
                }
            },
            UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                guard let self else {
                    return
                }
                Task { @MainActor in
                    await self.store.remove(widget.id)
                }
            },
        ])
        children.append(destructive)
        // The title line: the verdict's reason when a rule placed the tile ("Shown: beans run out in about 3 days").
        let name = "\(widget.title.isEmpty ? widget.slug : widget.title) · \(widget.botName)"
        let title = tile.reason.map { "\(name)\nShown: \($0)" } ?? name
        return UIMenu(title: title, children: children)
    }

    /// The menu's titles (Debug remote): "Size ▸ Small|Wide" for the submenu.
    public func menuTitles(_ id: String) -> [String]? {
        guard let tile = self.tiles.first(where: { $0.id == id }) else {
            return nil
        }
        return RelayHubPanel.titles(self.menu(for: tile).children)
    }

    static func titles(_ elements: [UIMenuElement]) -> [String] {
        var out: [String] = []
        for element in elements {
            if let menu = element as? UIMenu {
                if menu.title.isEmpty {
                    out += self.titles(menu.children)
                } else {
                    out.append("\(menu.title) ▸ \(menu.children.map(\.title).joined(separator: "|"))")
                }
            } else {
                out.append(element.title)
            }
        }
        return out
    }

    func menuWillShow() {
        self.menuUp = true
        self.sheetView.bringSubviewToFront(self.menuShade)
        UIView.animate(withDuration: 0.25) {
            self.menuShade.alpha = self.dimView.alpha
        }
    }

    func menuDidHide() {
        self.menuUp = false
        UIView.animate(withDuration: 0.25) {
            self.menuShade.alpha = 0.0
        }
        if self.rebuildPending {
            self.rebuildPending = false
            // What changed under the menu (a mute, a removal, data) applies now.
            self.refreshFromStore()
            self.rebuild(animated: true)
        }
    }

    // MARK: Debug

    /// The tiles with their frames in window coordinates (for AXe taps).
    public func debugTiles() -> [[String: Any]] {
        return self.tiles.compactMap { tile -> [String: Any]? in
            guard let view = self.tileViews[tile.id] else {
                return nil
            }
            let frame = view.convert(view.bounds, to: nil)
            return [
                "id": tile.id,
                "bot": tile.widget.bot,
                "title": tile.widget.title,
                "size": tile.size.rawValue,
                "stale": tile.stale,
                "moved": tile.moved,
                "pinned": tile.pinned,
                "section": tile.section,
                "priority": tile.verdict.score.map { Int($0) } ?? NSNull(),
                "reason": tile.reason ?? NSNull(),
                "live": view.isLive,
                "live_drawn": view.liveDrawn,
                "picture": view.hasPicture,
                "fallback": view.showsFallback,
                "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
                "center": ["x": frame.midX, "y": frame.midY],
                "on_screen": frame.intersects(self.clipView.convert(self.clipView.bounds, to: nil)),
            ]
        }
    }

    public func debugState() -> [String: Any] {
        let sheet = self.sheetView.convert(self.sheetView.bounds, to: nil)
        let footer = self.footerButton.convert(self.footerButton.bounds, to: nil)
        var out: [String: Any] = [
            "phase": self.phase.rawValue,
            "top": self.top,
            "column": ["x": self.column.minX, "width": self.column.width],
            "visible_height": self.visibleHeight,
            "full_height": self.fullHeight,
            "sheet": ["x": sheet.minX, "y": sheet.minY, "width": sheet.width, "height": sheet.height],
            "dim_alpha": self.dimView.alpha,
            "tiles": self.debugTiles(),
        ]
        if !self.footerButton.isHidden {
            out["footer"] = ["title": self.footerButton.currentAttributedTitle?.string ?? self.footerButton.title(for: .normal) ?? "", "frame": ["x": footer.minX, "y": footer.minY, "width": footer.width, "height": footer.height], "center": ["x": footer.midX, "y": footer.midY]] as [String: Any]
        }
        let row: (UIButton) -> [String: Any]? = { button in
            guard !button.isHidden else {
                return nil
            }
            let frame = button.convert(button.bounds, to: nil)
            return ["title": button.currentAttributedTitle?.string ?? button.title(for: .normal) ?? "", "center": ["x": frame.midX, "y": frame.midY]]
        }
        out["more_row"] = row(self.moreButton) ?? NSNull()
        out["hidden_row"] = row(self.hiddenButton) ?? NSNull()
        out["smart_row"] = row(self.smartButton).map { row -> [String: Any] in
            var row = row
            row["on"] = self.smartSwitch.isOn
            return row
        } ?? NSNull()
        out["expanded"] = self.expanded
        out["composed"] = self.composed.debugJSON
        return out
    }

    /// "N more" (Debug remote).
    public func debugExpand() -> Bool {
        guard !self.expanded, !self.composed.more.isEmpty else {
            return false
        }
        self.moreTapped()
        return true
    }

    /// The Hidden for Now sheet's row action, as the person's (Debug remote): `show-now`, `always-show`,
    /// `end-snooze`.
    public func debugHiddenAction(_ id: String, _ action: String) -> Bool {
        guard self.composed.hidden.contains(where: { $0.widget.id == id }) else {
            return false
        }
        switch action {
        case "show-now":
            self.store.showNow(id)
        case "always-show":
            self.store.setAlwaysShow(id, true)
        case "end-snooze":
            self.store.endSnooze(id)
        default:
            return false
        }
        self.recompose()
        return true
    }

    /// A tile's tap, as the person's (Debug remote).
    public func debugTap(_ id: String) -> Bool {
        guard let tile = self.tiles.first(where: { $0.id == id }) else {
            return false
        }
        self.tileTapped(tile)
        return true
    }
}

/// One tile: glass, the widget (its picture, its live view, or its title when it cannot run), the bot's avatar in the
/// corner; dimmed when stale. A tap opens its link; a long press is its menu.
@MainActor
final class RelayHubTileView: UIView, UIContextMenuInteractionDelegate {
    private weak var panel: RelayHubPanel?
    private(set) var tile: RelayHubTile?
    private let glass: RelayGlassSurface
    private let contentView = UIView()
    private let pictureView = UIImageView()
    private let titleLabel = UILabel()
    private let avatarView = UIImageView()
    /// Always Show: a small pin in the corner.
    /// Always Show: the Apps tiles' pin (white `pin.fill` on a small dark translucent circle) straddling the
    /// top-trailing corner, as on Android (the bot avatar stays bottom-trailing). It pokes 8 pt outside the tile, so
    /// it sits on the tile view itself (which does not clip), above the glass; the sheet's content starts 14 pt down
    /// and 20 pt in, so the scroll view does not cut it either.
    private let pinView = RelayTilePin()
    private var liveView: UIView?
    private(set) var liveDrawn = false
    private var avatarBot: String?
    private var theme: RelayAppsTheme = .system(dark: false)

    var isLive: Bool {
        return self.liveView != nil
    }

    var hasPicture: Bool {
        return self.pictureView.image != nil
    }

    var showsFallback: Bool {
        return !self.titleLabel.isHidden
    }

    init(panel: RelayHubPanel) {
        self.panel = panel
        self.glass = RelayGlass.make()
        super.init(frame: .zero)
        self.addSubview(self.glass)
        self.contentView.clipsToBounds = true
        self.contentView.layer.cornerRadius = RelayHubMetrics.cornerRadius
        self.contentView.layer.cornerCurve = .continuous
        self.contentView.isUserInteractionEnabled = false
        self.addSubview(self.contentView)
        self.pictureView.contentMode = .scaleAspectFill
        self.contentView.addSubview(self.pictureView)
        self.titleLabel.numberOfLines = 2
        self.titleLabel.font = .systemFont(ofSize: 15.0, weight: .semibold)
        self.contentView.addSubview(self.titleLabel)
        self.avatarView.clipsToBounds = true
        self.avatarView.layer.cornerRadius = 9.0
        self.avatarView.isUserInteractionEnabled = false
        self.addSubview(self.avatarView)
        self.pinView.accessibilityLabel = "Always shown"
        self.addSubview(self.pinView)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tapped)))
        self.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(tile: RelayHubTile, theme: RelayAppsTheme) {
        let previous = self.tile
        self.tile = tile
        self.theme = theme
        self.accessibilityIdentifier = "relay-hub-tile-\(tile.id)"
        self.accessibilityLabel = "\(tile.widget.title.isEmpty ? tile.widget.slug : tile.widget.title), \(tile.widget.botName)\(tile.stale ? ", not updated lately" : "")"
        self.titleLabel.text = tile.widget.title.isEmpty ? tile.widget.slug : tile.widget.title
        self.titleLabel.textColor = theme.primaryText
        self.contentView.alpha = tile.stale ? 0.45 : 1.0
        self.pinView.isHidden = !tile.pinned
        // The ring matches the sheet behind the tiles (the pin straddles the tile's corner).
        self.pinView.ring = theme.background
        if let previous, previous.widget.revisionKey != tile.widget.revisionKey || previous.size != tile.size, self.liveView != nil {
            // A new html or size: the live view is made again (the host drops the old one).
            self.freeze()
            if let panel = self.panel {
                panel.store.host.undisplay(tile.id)
            }
        }
        if self.avatarBot != tile.widget.bot {
            self.avatarBot = tile.widget.bot
            self.avatarView.image = nil
            let bot = tile.widget.bot
            RelayHubPresenter.avatar?(bot, 18.0) { [weak self] image in
                guard let self, self.avatarBot == bot else {
                    return
                }
                self.avatarView.image = image
            }
        }
        self.updateFallback()
        self.setNeedsLayout()
    }

    func setPicture(_ image: UIImage?) {
        self.pictureView.image = image
        self.pictureView.isHidden = image == nil
        self.updateFallback()
    }

    func setLive(_ view: UIView) {
        self.liveView?.removeFromSuperview()
        self.liveView = view
        self.liveDrawn = false
        view.frame = self.contentView.bounds
        self.contentView.addSubview(view)
        self.updateFallback()
    }

    func liveDidDraw() {
        self.liveDrawn = true
        self.pictureView.isHidden = true
        self.updateFallback()
    }

    /// The live view leaves; its last frame stays as the picture.
    func freeze() {
        guard let live = self.liveView else {
            return
        }
        if self.liveDrawn, let image = (live as? RelayNativeWidgetView)?.snapshotImage() {
            self.pictureView.image = image
        }
        self.pictureView.isHidden = self.pictureView.image == nil
        live.removeFromSuperview()
        self.liveView = nil
        self.liveDrawn = false
        self.updateFallback()
    }

    private func updateFallback() {
        // The title when neither a picture nor a drawn live view shows the widget.
        self.titleLabel.isHidden = self.pictureView.image != nil || self.liveDrawn
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.glass.frame = bounds
        self.glass.updateGlass(size: bounds.size, cornerRadius: RelayHubMetrics.cornerRadius, isDark: self.theme.isDark)
        self.contentView.frame = bounds
        self.pictureView.frame = bounds
        self.liveView?.frame = bounds
        self.titleLabel.frame = bounds.insetBy(dx: 14.0, dy: 12.0)
        self.avatarView.frame = CGRect(x: bounds.width - 18.0 - 8.0, y: bounds.height - 18.0 - 8.0, width: 18.0, height: 18.0)
        self.pinView.frame = RelayTilePin.frame(in: bounds, inset: RelayTilePin.tileInset)
    }

    /// When the touch went down: a hold the menu did not take (it was still animating, a moving tile) is not a tap.
    private var touchBegan: CFTimeInterval = 0.0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        self.touchBegan = CACurrentMediaTime()
        super.touchesBegan(touches, with: event)
    }

    @objc private func tapped() {
        guard let tile = self.tile, CACurrentMediaTime() - self.touchBegan < 0.45 else {
            return
        }
        self.panel?.tileTapped(tile)
    }

    // MARK: UIContextMenuInteractionDelegate

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let tile = self.tile, let panel = self.panel, panel.phase == .open else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak panel] _ in
            return panel?.menu(for: tile)
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        self.panel?.menuWillShow()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        if let animator {
            animator.addCompletion { [weak self] in
                self?.panel?.menuDidHide()
            }
        } else {
            self.panel?.menuDidHide()
        }
    }
}

/// The chat list's title hint (§5.1): up to three stacked bot avatars left of the title, and a dot when a widget
/// changed since the Hub was last opened. A tap opens the Hub.
@MainActor
public final class RelayHubTitleHintView: UIControl {
    public static let avatarSize: CGFloat = 22.0
    private static let overlap: CGFloat = 8.0
    private var avatarViews: [UIImageView] = []
    private let dotView = UIView()
    private var bots: [String] = []
    private var ringColor: UIColor = .white

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.dotView.backgroundColor = .systemBlue
        // The unseen dot: 8 pt with a 1.5 pt ring in the bar's colour, separating it from the avatar (as on Android).
        self.dotView.layer.cornerRadius = 5.5
        self.dotView.layer.borderWidth = 1.5
        self.dotView.isUserInteractionEnabled = false
        self.addSubview(self.dotView)
        self.isAccessibilityElement = true
        self.accessibilityIdentifier = "relay-hub-hint"
        self.accessibilityLabel = "Hub"
        self.accessibilityTraits = .button
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// The width it takes for `count` avatars.
    public static func width(count: Int) -> CGFloat {
        guard count > 0 else {
            return 0.0
        }
        return RelayHubTitleHintView.avatarSize + CGFloat(count - 1) * (RelayHubTitleHintView.avatarSize - RelayHubTitleHintView.overlap)
    }

    public func update(bots: [String], unseen: Bool, ringColor: UIColor, dotColor: UIColor) {
        self.ringColor = ringColor
        self.dotView.backgroundColor = dotColor
        self.dotView.layer.borderColor = ringColor.cgColor
        self.dotView.isHidden = !unseen
        self.accessibilityValue = unseen ? "updated" : nil
        if bots != self.bots {
            self.bots = bots
            for view in self.avatarViews {
                view.removeFromSuperview()
            }
            self.avatarViews = bots.map { bot in
                let view = UIImageView()
                view.clipsToBounds = true
                view.layer.cornerRadius = RelayHubTitleHintView.avatarSize / 2.0
                view.layer.borderWidth = 1.5
                view.backgroundColor = UIColor.systemGray4
                view.isUserInteractionEnabled = false
                RelayHubPresenter.avatar?(bot, RelayHubTitleHintView.avatarSize) { [weak view] image in
                    view?.image = image
                }
                return view
            }
            // The newest bot on top (first in the list, drawn last).
            for view in self.avatarViews.reversed() {
                self.insertSubview(view, belowSubview: self.dotView)
            }
        }
        for view in self.avatarViews {
            view.layer.borderColor = ringColor.cgColor
        }
        self.setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let size = RelayHubTitleHintView.avatarSize
        let y = floor((self.bounds.height - size) / 2.0)
        for (index, view) in self.avatarViews.enumerated() {
            view.frame = CGRect(x: CGFloat(index) * (size - RelayHubTitleHintView.overlap), y: y, width: size, height: size)
        }
        let width = RelayHubTitleHintView.width(count: self.avatarViews.count)
        self.dotView.frame = CGRect(x: width - 8.5, y: y - 2.5, width: 11.0, height: 11.0)
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        return self.bounds.insetBy(dx: -8.0, dy: -8.0).contains(point)
    }
}

/// The hint's short label under the chat list's title: a needs-you widget's reason (priority 90 or more), so it
/// reaches the person without a pull (relevance design §2.6, owner decision 4). A tap opens the Hub.
@MainActor
public final class RelayHubHintLabelView: UIControl {
    private let label = UILabel()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.label.font = .systemFont(ofSize: 11.0, weight: .semibold)
        self.label.textAlignment = .center
        self.label.lineBreakMode = .byTruncatingTail
        self.label.isUserInteractionEnabled = false
        self.addSubview(self.label)
        self.isAccessibilityElement = true
        self.accessibilityIdentifier = "relay-hub-hint-label"
        self.accessibilityTraits = .button
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public var text: String? {
        return self.label.text
    }

    public func update(text: String, color: UIColor) {
        self.label.text = text
        self.label.textColor = color
        self.accessibilityLabel = "Hub: \(text)"
        self.setNeedsLayout()
    }

    /// The width the label wants, at most `limit`.
    public func fittingWidth(limit: CGFloat) -> CGFloat {
        return min(limit, ceil(self.label.sizeThatFits(CGSize(width: limit, height: 14.0)).width))
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        self.label.frame = self.bounds
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        return self.bounds.insetBy(dx: -6.0, dy: -6.0).contains(point)
    }
}
