import Foundation
import UIKit
import WebKit

/// The Apps tab's content (docs/relay-agent-browser.md, "Bot apps" and "Widgets"): the Browser, the bot apps' icons
/// and their widgets inline on a 4-column grid, in a stable order the person keeps (`RelayAppsLayoutState`). Widgets
/// are web pages of their app over the host's glass (`RelayWidgetHost`); a tap morphs the tile into the app
/// (`RelayAppMorph`, `RelayAppView`). Touch and hold: Ask <bot>, Reset Data, Delete; on a widget also Size and Remove
/// Widget, on an icon Show Widget. The first tile is always Browser (the host's browser).
///
/// The host (Relay's `RelayAppsTabController`, the Lab's Apps screen) owns the bars and the navigation: it lays the
/// view out (`update(layout:setFrame:)`), forwards its appearance and presents what the grid opens
/// (`RelayAppsGridHost`).
@MainActor
public final class RelayAppsGridView: UIView {
    public let manager: RelayAppsManager
    public weak var host: RelayAppsGridHost? {
        didSet {
            self.manager.nativeWidgets.uiHost = self.host
        }
    }
    public private(set) var theme: RelayAppsTheme
    private var observer: Int?
    private(set) var items: [RelayAppsGridItem] = []
    private let collectionView: UICollectionView
    private let gridLayout: RelayAppsGridLayout
    private let backdropView = UIImageView()
    private var backdropKey = ""
    private let emptyLabel = UILabel()
    private let statusLabel = UILabel()
    private var ageTimer: Foundation.Timer?
    private var validLayout: RelayAppsHostLayout?
    private var lastWindowOffset: CGFloat = .nan
    private var lastGridWidth: CGFloat?
    private var prewarmed: (appId: String, path: String?, view: RelayAppView, at: Date)?
    /// The tile whose picture a morph flies: its glass and widget (or its icon) are hidden in the grid meanwhile.
    private var morphHiddenItem: RelayAppsGridItem? {
        didSet {
            self.updateLayoutDeferral()
        }
    }
    /// The expanded card (docs/relay-apps-layout.md), while one is up.
    private(set) var card: RelayAppCardView? {
        didSet {
            self.collectionView.isScrollEnabled = self.card == nil
            self.updateLayoutDeferral()
        }
    }
    private var resizeReload: DispatchWorkItem?
    private var reloadedGridWidth: CGFloat?
    private let bottomEdge = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let bottomEdgeMask = CAGradientLayer()
    /// A tile's long-press menu is up.
    private var menuShown = false {
        didSet {
            self.updateLayoutDeferral()
        }
    }
    /// The manager's `rendererGeneration` the cells were made with: a change makes them again.
    private var seenRendererGeneration = 0
    /// What sits behind widgets (the benchmark switches it).
    var glass: RelayTileGlass = .liquid
    /// The benchmark's grid while it runs (the real one comes back after).
    var benchItems: [RelayAppsGridItem]?
    /// The Hub's pull on this grid (docs/relay-nav-activity-hub.md §5.1), set by the host.
    public var hubPull: RelayHubPullController?
    /// Widget relevance (design §2.5): the verdicts the tab shows, taken when it appears and after the person's own
    /// actions, so nothing moves while the person looks (§5.3).
    let relevance: RelayAppsRelevance
    private var relevanceVerdicts: [String: RelevanceVerdict]?
    /// "Hidden for now" (§5.1), and the tiles a rule promoted or the person pinned.
    private(set) var hiddenForNow: [RelevanceCompose.Hidden] = []
    private var pinnedKeys: Set<String> = []
    private var relevanceObservers: [NSObjectProtocol] = []
    private let hiddenRow = UIButton(type: .system)
    private var hiddenRowHeight: CGFloat = 0.0
    #if DEBUG
    var benchmark: RelayScrollBenchmark?
    #endif

    public init(manager: RelayAppsManager, theme: RelayAppsTheme) {
        self.manager = manager
        self.theme = theme
        self.relevance = RelayAppsRelevance.relevance(for: manager)
        let gridLayout = RelayAppsGridLayout()
        self.gridLayout = gridLayout
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: gridLayout)
        super.init(frame: .zero)
        self.items = self.currentItems()
        RelayAppsGridView.instances.add(self) // Navigation: a card over a chat collapses this tab's card of the app first.
        self.observer = manager.addObserver { [weak self] in
            self?.reload()
        }
        manager.widgets.setTheme(theme.widgetTheme)
        manager.nativeWidgets.setTheme(theme)
        self.seenRendererGeneration = manager.rendererGeneration
        manager.widgets.onOpen = { [weak self] key, path in
            self?.openWidget(app: key.app, widget: key.widget, path: path)
        }
        manager.widgets.onLink = { [weak self] url, opened in
            // The whole address first (sdk-v1 §5.2), as for a Telegram-renderer widget (RelayNativeWidgets).
            guard let host = self?.host else { return }
            host.relayAppsConfirm(title: RelayAppsStrings.current.openLinkTitle, message: RelayLinkOpen.displayed(url), action: RelayAppsStrings.current.open) { [weak host] in
                opened()
                host?.relayAppsOpenLink(url, open: nil)
            }
        }
        // The agent's app_open on an app whose card is up: the card goes full screen (one view of the app).
        manager.promoteCard = { [weak self] appId in
            guard let card = self?.card, card.appView.appId == appId else { return false }
            return card.goFullScreen()
        }
        manager.widgets.onUsed = { [weak self] app in
            guard let self else { return }
            self.manager.onWidgetUsed?(app)
            // Its controls are the only use a widget-only app gets: its NEW badges go.
            if !self.manager.hasPage(app) {
                self.manager.markSeen(app)
            }
        }

        self.gridLayout.items = self.items
        let collectionView = self.collectionView
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.alwaysBounceVertical = true
        collectionView.backgroundColor = .clear
        collectionView.register(RelayAppCell.self, forCellWithReuseIdentifier: "app")
        collectionView.register(RelayWidgetCell.self, forCellWithReuseIdentifier: "widget")
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.delaysContentTouches = false
        collectionView.accessibilityIdentifier = "relay-apps-grid"
        self.backdropView.contentMode = .scaleToFill
        // The backdrop under everything.
        self.addSubview(self.backdropView)
        self.addSubview(collectionView)

        self.emptyLabel.numberOfLines = 0
        self.emptyLabel.textAlignment = .center
        self.emptyLabel.text = RelayAppsStrings.current.appsEmpty
        self.addSubview(self.emptyLabel)
        self.statusLabel.font = .systemFont(ofSize: 13.0, weight: .medium)
        self.statusLabel.textAlignment = .center
        self.statusLabel.accessibilityIdentifier = "relay-apps-status"
        self.addSubview(self.statusLabel)
        self.bottomEdge.isUserInteractionEnabled = false
        self.bottomEdgeMask.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.85).cgColor, UIColor.black.cgColor]
        self.bottomEdgeMask.locations = [0.0, 0.55, 1.0]
        self.bottomEdge.layer.mask = self.bottomEdgeMask
        self.insertSubview(self.bottomEdge, aboveSubview: self.collectionView)
        self.hiddenRow.titleLabel?.font = .systemFont(ofSize: 15.0, weight: .medium)
        self.hiddenRow.accessibilityIdentifier = "relay-apps-hidden-row"
        self.hiddenRow.isHidden = true
        self.hiddenRow.addTarget(self, action: #selector(self.hiddenRowTapped), for: .touchUpInside)
        self.collectionView.addSubview(self.hiddenRow)
        let center = NotificationCenter.default
        // Verdicts that moved while the tab is away are taken now; on screen they wait for the next appearance.
        self.relevanceObservers.append(center.addObserver(forName: RelayAppsRelevance.didChange, object: self.relevance, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window == nil || !self.manager.widgets.tabVisible else { return }
                self.relevanceVerdicts = nil
            }
        })
        // The person's own action (relay.widget.done, a dismiss or snooze from the widget): after the "done" beat.
        let beat = RelayAppsRelevance.doneBeat
        self.relevanceObservers.append(center.addObserver(forName: RelayAppsRelevance.personActed, object: self.relevance, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + beat) {
                MainActor.assumeIsolated {
                    self?.applyRelevanceNow()
                }
            }
        })
        self.applyTheme()
        self.reload()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.ageTimer?.invalidate()
        for observer in self.relevanceObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = self.observer {
            let manager = self.manager
            relayOnMain {
                manager.removeObserver(observer)
            }
        }
    }

    // MARK: The host's calls

    public func setTheme(_ theme: RelayAppsTheme) {
        guard theme != self.theme else {
            return
        }
        self.theme = theme
        self.manager.widgets.setTheme(theme.widgetTheme)
        self.manager.nativeWidgets.setTheme(theme)
        self.applyTheme()
    }

    private func applyTheme() {
        let theme = self.theme
        self.backgroundColor = theme.background
        self.emptyLabel.textColor = theme.secondaryText
        self.emptyLabel.font = .systemFont(ofSize: 16.0)
        self.statusLabel.textColor = theme.secondaryText
        self.backdropKey = ""
        self.updateBackdrop()
        self.collectionView.reloadData()
    }

    /// The tab will show: a pull, the widgets go live, the data's age refreshes every 20 s.
    public func willAppear() {
        // Verdicts apply when the surface appears (design §5.3).
        self.relevanceVerdicts = nil
        self.reload()
        self.manager.pull(reason: "tab")
        self.manager.widgets.tabVisible = true
        // A card that stayed up across a tab switch keeps the pages behind its dim resting.
        if self.card == nil {
            self.manager.widgets.tabAppeared()
        }
        self.manager.nativeWidgets.setTabVisible(true)
        self.ageTimer?.invalidate()
        self.ageTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 20.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshVisible()
            }
        }
        self.updateWidgetWindow(force: true)
    }

    public func didDisappear() {
        self.manager.widgets.tabVisible = false
        self.manager.nativeWidgets.setTabVisible(false)
        self.ageTimer?.invalidate()
        self.ageTimer = nil
    }

    /// The widgets' pages do not travel with this view out of the window and back (`RelayWidgetHost`): the tiles show
    /// their snapshots meanwhile, under a morph too, and the pages come back when the tab is the screen again.
    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil, self.window != nil {
            self.manager.widgets.tabWillLeaveWindow()
            // Native widgets pause while the tab is away (an app, a chat, another tab): no frames, 1 Hz timers.
            self.manager.nativeWidgets.setInWindow(false)
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        self.manager.nativeWidgets.setInWindow(self.window != nil)
        // An app opened from the tab does not wait for the web stack to start.
        if self.window != nil {
            self.manager.warmProcess.hold("tab")
        } else {
            self.manager.warmProcess.release("tab")
        }
        if self.window != nil {
            // After `willAppear`, when the host announced the appearance before the view was in the window.
            if self.card == nil {
                self.manager.widgets.bringPagesBack()
            }
        }
    }

    public func scrollToTop() {
        // The Apps tab's item tapped again: a card collapses first.
        if let card = self.card {
            card.collapse()
            return
        }
        self.collectionView.setContentOffset(CGPoint(x: 0.0, y: -self.collectionView.adjustedContentInset.top), animated: true)
    }

    /// The tiles: the layout's items whose app (and widget) still exist, or the benchmark's.
    private func currentItems() -> [RelayAppsGridItem] {
        if let bench = self.benchItems {
            return bench
        }
        // The composition is RelayAppsComposition's (the Apps drawer shows the same list); the tab keeps its verdicts
        // while it is looked at.
        let composed = RelayAppsComposition.compose(manager: self.manager, relevance: self.relevance, verdicts: self.relevanceVerdicts)
        if self.relevanceVerdicts == nil {
            self.relevanceVerdicts = composed.verdicts
        }
        self.hiddenForNow = composed.hidden
        self.pinnedKeys = composed.pinned
        return composed.items
    }

    /// The person acted (the tile menu, Hidden for now, the widget's own done): the tab shows the result now.
    func applyRelevanceNow() {
        self.relevanceVerdicts = nil
        self.reload()
    }

    private func layoutHiddenRow() {
        let count = self.hiddenForNow.count
        self.hiddenRow.isHidden = count == 0 || self.benchItems != nil
        guard !self.hiddenRow.isHidden else {
            self.hiddenRowHeight = 0.0
            return
        }
        self.hiddenRow.setTitle(RelayAppsStrings.current.hiddenForNowRow(count), for: .normal)
        self.hiddenRow.setTitleColor(self.theme.secondaryText, for: .normal)
        self.hiddenRowHeight = 44.0
        let height = self.gridLayout.collectionViewContentSize.height
        self.hiddenRow.frame = CGRect(x: 0.0, y: height + 8.0, width: self.collectionView.bounds.width, height: 36.0)
    }

    @objc private func hiddenRowTapped() {
        self.presentHiddenSheet()
    }

    /// "Hidden for now" (design §5.1): each hidden tile with its reason and when it returns; Show Now, Always Show,
    /// End Snooze.
    func presentHiddenSheet() {
        let sheet = RelayAppsHiddenSheet(rows: self.hiddenRows(), theme: self.theme)
        sheet.onAction = { [weak self] key, action in
            guard let self, let target = RelevanceTarget(key: key) else { return }
            switch action {
            case .showNow:
                self.relevance.showNow(target)
            case .alwaysShow:
                self.relevance.pin(target)
            case .endSnooze:
                self.relevance.endSnooze(target)
            case .open:
                if case let .widget(app, widget) = target, let spec = self.manager.layout.widget(app, widget) {
                    self.openWidget(app: app, widget: widget, path: spec.open)
                } else if case let .icon(app) = target {
                    self.openApp(app, from: .app(app))
                }
            }
            self.applyRelevanceNow()
        }
        var top = self.window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        top?.present(sheet, animated: true)
    }

    func hiddenRows() -> [RelayAppsHiddenSheet.Row] {
        return self.hiddenForNow.map { hidden in
            var title = hidden.key
            var subtitle = ""
            var picture: UIImage?
            switch RelevanceTarget(key: hidden.key) {
            case let .widget(app, widget)?:
                let spec = self.manager.layout.widget(app, widget)
                title = "\(spec?.name ?? widget) · \(self.manager.app(app)?.name ?? app)"
                subtitle = self.manager.app(app).map { RelayAppsStrings.current.by($0.botName) } ?? ""
                if let size = self.manager.layout.items.first(where: { $0.widgetKey == "\(app)/\(widget)" }).flatMap({ item -> RelayWidgetSize? in
                    if case let .widget(_, _, size) = item { return size }
                    return nil
                }) {
                    picture = self.manager.widgets.snapshot(RelayWidgetHost.Key(app: app, widget: widget, size: size))
                }
                if picture == nil {
                    // Not on the tab now (hidden since launch): the native host's picture, or the drawer's picture
                    // file, at the placed size or S.
                    let summary = self.manager.app(app)
                    for size in [self.manager.layout.items.lazy.compactMap { item -> RelayWidgetSize? in
                        if case let .widget(a, w, size) = item, a == app, w == widget { return size }
                        return nil
                    }.first, RelayWidgetSize.s].compactMap({ $0 }) {
                        let key = RelayWidgetHost.Key(app: app, widget: widget, size: size)
                        picture = self.manager.nativeWidgets.snapshot(key) ?? self.manager.widgets.storedPicture(key, headVersion: summary?.headVersion, dataEtag: summary?.dataEtag).image
                        if picture != nil {
                            break
                        }
                    }
                }
            case let .icon(app)?:
                title = self.manager.app(app)?.name ?? app
                subtitle = self.manager.app(app).map { RelayAppsStrings.current.by($0.botName) } ?? ""
            default:
                break
            }
            let returns = RelevanceTarget(key: hidden.key).flatMap { self.relevance.engine.returnLabel($0, surface: .apps, until: hidden.until, reason: hidden.reason) }
            return RelayAppsHiddenSheet.Row(key: hidden.key, title: title, bot: subtitle, reason: hidden.reason, until: hidden.until.map { Date(timeIntervalSince1970: $0 / 1000) }, snoozed: hidden.by == .snooze, picture: picture, returns: returns)
        }
    }

    func reload() {
        #if DEBUG
        if self.benchmark != nil && self.benchItems == nil {
            return
        }
        #endif
        // The card's app was deleted (here, elsewhere, by the bot): it goes.
        if let card = self.card, self.manager.app(card.appView.appId) == nil {
            card.collapseNow()
        }
        let items = self.currentItems()
        // A widget changed renderer (the menu, the DEBUG override, a new head): its cell is made again.
        let changed = items != self.items || self.seenRendererGeneration != self.manager.rendererGeneration
        self.seenRendererGeneration = self.manager.rendererGeneration
        self.items = items
        if changed {
            self.gridLayout.items = items
            self.collectionView.reloadData()
        } else {
            self.refreshVisible()
        }
        self.emptyLabel.text = RelayAppsStrings.current.appsEmpty // the interface language may have changed
        self.emptyLabel.isHidden = !self.manager.apps.isEmpty || self.benchItems != nil
        if self.manager.lastSyncFailed {
            self.statusLabel.text = RelayAppsStrings.current.offlineStatus
        } else {
            self.statusLabel.text = nil
        }
        self.updateBackdrop()
        if let layout = self.validLayout {
            self.update(layout: layout, setFrame: { $0.frame = $1 })
        }
        self.layoutHiddenRow()
        self.updateWidgetWindow(force: true)
    }

    /// Reconfigures the visible cells in place (the data's age, badges): no reload, so live widgets stay put.
    private func refreshVisible() {
        let collectionView = self.collectionView
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath), indexPath.item < self.items.count else { continue }
            self.configure(cell, self.items[indexPath.item], display: false)
        }
    }

    /// Lays the grid out in `layout.size` (the view's own bounds): the status line under `layout.top`, the grid
    /// scrolling under the bars.
    public func update(layout: RelayAppsHostLayout, setFrame: RelayFrameSetter) {
        self.validLayout = layout
        let top = layout.top
        let bounds = CGRect(origin: .zero, size: layout.size)
        let statusHeight: CGFloat = self.statusLabel.text == nil ? 0.0 : 28.0
        setFrame(self.statusLabel, CGRect(x: 0.0, y: top + 4.0, width: layout.size.width, height: statusHeight))
        self.backdropView.frame = bounds
        let collectionView = self.collectionView
        let gridFrame = bounds
        setFrame(collectionView, gridFrame)
        // The same rule as the window's (Display: wider than 690 and taller than 650 is regular).
        self.manager.tabWidthClass = layout.size.width > 690.0 && layout.size.height > 650.0 ? "regular" : "compact"
        // Under the floating tab bar the tiles fade into a soft blur instead of running into it.
        let edgeHeight = layout.bottom + 28.0
        setFrame(self.bottomEdge, CGRect(x: 0.0, y: layout.size.height - edgeHeight, width: layout.size.width, height: edgeHeight))
        self.bottomEdgeMask.frame = CGRect(origin: .zero, size: CGSize(width: layout.size.width, height: edgeHeight))
        let bottom = layout.bottom
        let sideInset = RelayAppsGridMetrics.gutter + max(layout.safeInsets.left, layout.safeInsets.right)
        self.gridLayout.sideInset = sideInset
        // The tiles' sizes follow the grid's width, and a cell is configured with its tile's size: on a new width
        // (a rotation) the cells are made again, or the tiles keep their old size until something else reloads them.
        let gridWidth = gridFrame.width - sideInset * 2.0
        if let previous = self.lastGridWidth, previous != gridWidth {
            // A live resize (Stage Manager, a Mac window) changes the width every frame: the frames follow at once,
            // the cells (whose tiles are configured with their size) are made again once it settles.
            self.gridLayout.invalidateLayout()
            if self.resizeReload == nil {
                // One change (a rotation): at once. A live resize keeps changing: once more when it settles.
                collectionView.reloadData()
                self.reloadedGridWidth = gridWidth
            }
            self.resizeReload?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.resizeReload = nil
                if self.reloadedGridWidth != self.lastGridWidth {
                    self.reloadedGridWidth = self.lastGridWidth
                    self.collectionView.reloadData()
                }
            }
            self.resizeReload = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
        self.lastGridWidth = gridWidth
        // The insets are set by hand (`contentInsetAdjustmentBehavior = .never`), so a grid resting at the top
        // follows a new top inset; otherwise its first row starts under the navigation bar.
        let oldTop = collectionView.contentInset.top
        let restingAtTop = collectionView.contentOffset.y <= -oldTop + 0.5
        let newTop = top + statusHeight + 18.0
        self.layoutHiddenRow()
        collectionView.contentInset = UIEdgeInsets(top: newTop, left: 0.0, bottom: bottom + 24.0 + self.hiddenRowHeight, right: 0.0)
        if restingAtTop, oldTop != newTop, !collectionView.isTracking, !collectionView.isDecelerating {
            collectionView.contentOffset = CGPoint(x: 0.0, y: -newTop)
        }
        collectionView.scrollIndicatorInsets = UIEdgeInsets(top: top, left: 0.0, bottom: bottom, right: 0.0)
        self.card?.update(layout: layout)
        let side = layout.safeInsets.left + 32.0
        let size = self.emptyLabel.sizeThatFits(CGSize(width: layout.size.width - side * 2.0, height: .greatestFiniteMagnitude))
        setFrame(self.emptyLabel, CGRect(x: side, y: floor((layout.size.height - size.height) / 2.0), width: layout.size.width - side * 2.0, height: size.height))
        self.updateBackdrop()
    }

    // MARK: Backdrop

    /// Glass over a flat colour reads as grey: a soft gradient from the apps' colours, rendered once per theme, size
    /// and set of colours (pastel in light, deep in dark). Static on purpose: a moving backdrop makes every glass tile
    /// sample again every frame.
    private func updateBackdrop() {
        guard let layout = self.validLayout else { return }
        let theme = self.theme
        let colors = self.items.compactMap { item -> String? in
            if case let .app(id) = item {
                return self.manager.app(id)?.color ?? id
            }
            return nil
        }.prefix(3)
        let key = "\(theme.isDark)|\(Int(layout.size.width))x\(Int(layout.size.height))|\(colors.joined(separator: ","))"
        guard key != self.backdropKey else { return }
        self.backdropKey = key
        let palette = colors.isEmpty ? [UIColor.systemBlue, UIColor.systemPurple, UIColor.systemTeal] : colors.map { RelayAppCell.color($0.hasPrefix("#") ? $0 : nil, fallbackSeed: $0) }
        self.backdropView.image = RelayAppsGridView.backdropImage(size: layout.size, dark: theme.isDark, base: theme.background, colors: Array(palette))
    }

    static func backdropImage(size: CGSize, dark: Bool, base: UIColor, colors: [UIColor]) -> UIImage? {
        guard size.width > 0.0, size.height > 0.0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        // A small image, scaled up: the blobs are blurry by nature.
        let small = CGSize(width: 60.0, height: max(60.0, (60.0 * size.height / size.width).rounded()))
        return UIGraphicsImageRenderer(size: small, format: format).image { context in
            base.setFill()
            context.fill(CGRect(origin: .zero, size: small))
            let centers = [CGPoint(x: 0.15, y: 0.18), CGPoint(x: 0.9, y: 0.45), CGPoint(x: 0.3, y: 0.85)]
            for (index, color) in colors.prefix(3).enumerated() {
                var h: CGFloat = 0.0, s: CGFloat = 0.0, b: CGFloat = 0.0, a: CGFloat = 0.0
                color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                let tone = dark ? UIColor(hue: h, saturation: min(1.0, s * 0.9), brightness: 0.42, alpha: 0.55) : UIColor(hue: h, saturation: s * 0.45, brightness: 1.0, alpha: 0.55)
                let center = CGPoint(x: centers[index].x * small.width, y: centers[index].y * small.height)
                let radius = small.width * 0.75
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [tone.cgColor, tone.withAlphaComponent(0.0).cgColor] as CFArray, locations: [0.0, 1.0]) {
                    context.cgContext.drawRadialGradient(gradient, startCenter: center, startRadius: 0.0, endCenter: center, endRadius: radius, options: [])
                }
            }
        }
    }

    // MARK: Widgets' live window

    /// The widgets within the viewport ±0.5 screen, nearest first, become live (at most 8, RelayWidgetHost).
    private func updateWidgetWindow(force: Bool = false) {
        let collectionView = self.collectionView
        let offset = collectionView.contentOffset.y
        if !force, !self.lastWindowOffset.isNaN, abs(offset - self.lastWindowOffset) < 40.0 {
            return
        }
        self.lastWindowOffset = offset
        let visible = CGRect(x: 0.0, y: offset + collectionView.adjustedContentInset.top, width: collectionView.bounds.width, height: collectionView.bounds.height - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom)
        let band = visible.insetBy(dx: 0.0, dy: -visible.height * 0.5)
        var keyed: [(RelayWidgetHost.Key, CGFloat)] = []
        for (index, item) in self.items.enumerated() {
            guard case let .widget(app, widget, size) = item, let frame = self.gridLayout.frame(at: index), frame.intersects(band) else { continue }
            // A native widget has no web page to keep live (`RelayNativeWidgetHost`).
            if let spec = self.spec(app, widget), self.manager.usesNativeWidget(app: app, spec: spec) {
                continue
            }
            let distance = frame.intersects(visible) ? 0.0 : min(abs(frame.minY - visible.maxY), abs(frame.maxY - visible.minY))
            keyed.append((RelayWidgetHost.Key(app: app, widget: widget, size: size), distance))
        }
        // A regular-width screen (the iPad dashboard) keeps every visible widget live, up to 12.
        let visibleCount = keyed.filter { $0.1 == 0.0 }.count
        self.manager.widgets.liveLimit = RelayWidgetHost.liveCap(visible: visibleCount, regular: self.traitCollection.horizontalSizeClass == .regular)
        self.manager.widgets.setWindow(keyed.sorted { $0.1 < $1.1 }.map(\.0))
    }

    // MARK: Opening

    private func indexOf(_ item: RelayAppsGridItem) -> Int? {
        return self.items.firstIndex(of: item)
    }

    /// Which picture of a tile the morph flies.
    private enum MorphPicture {
        /// At the tap: what the person sees now (a snapshot view of the live tile).
        case current
        /// On the way back: the picture the tile itself shows when the morph lands on it.
        case landing
    }

    /// The part of a tile that the morph flies: a widget's glass tile, an app's icon. Nil when its cell is not loaded.
    private func morphView(for item: RelayAppsGridItem) -> UIView? {
        guard let index = self.indexOf(item) else {
            return nil
        }
        let cell = self.collectionView.cellForItem(at: IndexPath(item: index, section: 0))
        if let cell = cell as? RelayWidgetCell {
            return cell.tile
        }
        return (cell as? RelayAppCell)?.iconView
    }

    /// On screen: below the navigation bar and above the tab bar (`rect` in this view's coordinates).
    private func isOnScreen(_ rect: CGRect) -> Bool {
        guard let layout = self.validLayout else {
            return true
        }
        return rect.maxY >= layout.top + 10.0 && rect.minY <= layout.size.height - layout.bottom - 10.0
    }

    /// The tile for the morph: its rect in the window's coordinates, measured from the live tile now, and its
    /// picture. Nil when this view is not in a window (the Apps tab is not what is under the app) or the tile is not
    /// on screen.
    private func tileSource(for item: RelayAppsGridItem, picture: MorphPicture) -> RelayAppMorph.Source? {
        guard self.window != nil else {
            return nil
        }
        // The host may have laid the tab out a moment ago (it comes back under the app for the way back).
        self.collectionView.layoutIfNeeded()
        guard let view = self.morphView(for: item), let superview = view.superview, self.isOnScreen(view.convert(view.bounds, to: self)) else {
            return nil
        }
        // As it is drawn: a tile still springing back from its highlight is a little smaller than its frame.
        let transform = (view.layer.presentation() ?? view.layer).affineTransform()
        let scale = max(0.5, min(1.0, (transform.a * transform.a + transform.c * transform.c).squareRoot()))
        let center = superview.convert(view.center, to: nil)
        let drawn = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
        let rect = CGRect(x: center.x - drawn.width / 2.0, y: center.y - drawn.height / 2.0, width: drawn.width, height: drawn.height)
        var content: UIView?
        var radius: CGFloat = 14.0
        var glass = false
        if case let .widget(app, widget, size) = item {
            radius = RelayAppsGridMetrics.cornerRadius(size)
            glass = true
            let key = RelayWidgetHost.Key(app: app, widget: widget, size: size)
            if self.manager.nativeWidgets.isDisplayed(key) {
                // A native widget: the live tile as it is drawn now, and on the way back the live widget's own
                // picture, which is what the tile shows when the morph lands (nothing reloads behind it).
                switch picture {
                case .current:
                    content = (view as? RelayWidgetTileView)?.flatPicture() ?? self.manager.nativeWidgets.snapshot(key).map { RelayAppsGridView.pictureView($0, radius: radius) }
                case .landing:
                    content = self.manager.nativeWidgets.snapshot(key).map { RelayAppsGridView.pictureView($0, radius: radius) }
                }
            } else {
                switch picture {
                case .current:
                    content = (view as? RelayWidgetTileView)?.flatPicture() ?? self.manager.widgets.snapshot(key).map { RelayAppsGridView.pictureView($0, radius: radius) }
                case .landing:
                    content = self.manager.widgets.landingPicture(key).map { RelayAppsGridView.pictureView($0, radius: radius) }
                }
            }
        } else if let cell = superview.superview as? RelayAppCell {
            switch picture {
            case .current:
                content = view.snapshotView(afterScreenUpdates: false) ?? RelayAppsGridView.pictureView(cell.iconImage(), radius: radius)
            case .landing:
                content = RelayAppsGridView.pictureView(cell.iconImage(), radius: radius)
            }
        }
        return RelayAppMorph.Source(rect: rect, content: content, cornerRadius: radius * scale, glass: glass)
    }

    /// An image as the morph's picture of a tile: it fills the view (the morph resizes it).
    private static func pictureView(_ image: UIImage, radius: CGFloat) -> UIView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleToFill
        view.clipsToBounds = true
        view.layer.cornerRadius = radius
        view.layer.cornerCurve = .continuous
        return view
    }

    /// Hides `item`'s tile while a morph flies its picture, or shows it again. One tile at a time: a new morph's
    /// tile takes the place of one that was never shown again.
    private func setMorphHidden(_ item: RelayAppsGridItem, _ hidden: Bool) {
        let previous = self.morphHiddenItem
        if hidden {
            self.morphHiddenItem = item
        } else if previous == item {
            self.morphHiddenItem = nil
        } else {
            return
        }
        for changed in [previous, item].compactMap({ $0 }) {
            if let index = self.indexOf(changed), let cell = self.collectionView.cellForItem(at: IndexPath(item: index, section: 0)) {
                self.applyMorphHidden(cell, changed)
            }
        }
    }

    private func applyMorphHidden(_ cell: UICollectionViewCell, _ item: RelayAppsGridItem) {
        let hidden = item == self.morphHiddenItem
        (cell as? RelayWidgetCell)?.setMorphHidden(hidden)
        (cell as? RelayAppCell)?.setMorphHidden(hidden)
    }

    /// Opens the app from a tile with the morph: the tile's picture flies out of the tile's rect over the live tab
    /// (the app view asks its host to keep the tab under it) while the tile itself is hidden.
    private func open(_ item: RelayAppsGridItem, path: String?) {
        guard let appId = item.appId, self.manager.app(appId) != nil, let host = self.host else { return }
        guard self.opens(item) else {
            // A widget-only app, or a widget that says `"opens": false`: nothing to open (the press's bounce was
            // the feedback). A widget-only app's icon (shown while none of its widgets is on the tab) brings them back.
            switch item {
            case let .app(id):
                self.manager.showAllWidgets(app: id)
                self.manager.markSeen(id)
            case let .widget(app, widget, _):
                self.manager.widgetSeen(app: app, widget: widget)
            case .browser:
                break
            }
            return
        }
        let icon: Bool
        if case .app = item {
            icon = true
        } else {
            icon = false
        }
        if self.manager.openMode(appId, icon: icon) == .expand, self.expand(item, appId: appId, path: path) {
            return
        }
        self.present(appId, from: item, path: path, host: host)
    }

    // MARK: The expanded card (docs/relay-apps-layout.md)

    private var cardContainer: UIView {
        return self.host?.relayAppsCardContainer() ?? self
    }

    /// The card's rect at rest for this layout (a pure function of it), for the prewarm.
    private func cardRestSize(_ appId: String) -> CGSize? {
        guard let layout = self.validLayout else { return nil }
        return RelayAppCardGeometry.restRect(bounds: CGRect(origin: .zero, size: layout.size), top: layout.top, bottom: layout.bottom, sideInset: self.gridLayout.sideInset, cardHeight: self.manager.layout.manifests[appId]?.cardHeight).size
    }

    /// Expands `item` in place into a card over the tab. False when it cannot (its tile is not on screen, no
    /// layout yet, a card is up for another tile): the app then opens full screen.
    private func expand(_ item: RelayAppsGridItem, appId: String, path: String?) -> Bool {
        guard self.card == nil, let layout = self.validLayout, let source = self.tileSource(for: item, picture: .current) else {
            if let card = self.card, card.item == item {
                return true
            }
            return false
        }
        let appView: RelayAppView
        if let prewarmed = self.prewarmed, prewarmed.appId == appId, prewarmed.path == path, Date().timeIntervalSince(prewarmed.at) < 3.0 {
            appView = prewarmed.view
        } else {
            appView = RelayAppView(manager: self.manager, appId: appId, path: path, theme: self.theme)
            if let size = self.cardRestSize(appId), let window = self.window {
                appView.prewarm(in: window, size: size)
            }
        }
        self.prewarmed = nil
        let card = RelayAppCardView(appView: appView, item: item, source: source, cardHeight: self.manager.layout.manifests[appId]?.cardHeight, sideInset: self.gridLayout.sideInset, canGoFullScreen: true, owner: self)
        let container = self.cardContainer
        container.addSubview(card)
        self.card = card
        card.begin(layout: layout)
        return true
    }

    /// Defers a bot's new layout while something on the tab is up (docs/relay-apps-layout.md).
    private func updateLayoutDeferral() {
        self.manager.layoutApplyDeferred = self.card != nil || self.morphHiddenItem != nil || self.menuShown
    }

    /// Pushes the app screen morphing out of `item`'s tile (without a morph when the tile is not on screen).
    private func present(_ appId: String, from item: RelayAppsGridItem, path: String?, host: RelayAppsGridHost) {
        let source = self.tileSource(for: item, picture: .current)
        let appView: RelayAppView
        if let prewarmed = self.prewarmed, prewarmed.appId == appId, prewarmed.path == path, Date().timeIntervalSince(prewarmed.at) < 3.0 {
            appView = prewarmed.view
        } else {
            appView = RelayAppView(manager: self.manager, appId: appId, path: path, theme: self.theme)
        }
        self.prewarmed = nil
        if let source {
            let morph = RelayAppMorph(source: source, target: { [weak self] in
                return self?.tileSource(for: item, picture: .landing)
            }, setTileHidden: { [weak self] hidden in
                self?.setMorphHidden(item, hidden)
            })
            #if DEBUG
            morph.debugTile = { [weak self] in
                return self?.debugMorphTile(item) ?? [:]
            }
            #endif
            appView.morph = morph
            host.relayAppsPresent(appView, animated: false)
        } else {
            host.relayAppsPresent(appView, animated: true)
        }
    }

    /// Whether a tap on the tile opens its app: not for a widget-only app (`"page": false`) or a widget that says
    /// `"opens": false` (docs/relay-agent-browser.md, "Widget-only apps").
    private func opens(_ item: RelayAppsGridItem) -> Bool {
        switch item {
        case .browser:
            return true
        case let .app(id):
            return self.manager.hasPage(id)
        case let .widget(app, widget, _):
            return self.manager.hasPage(app) && self.spec(app, widget)?.opensApp != false
        }
    }

    /// "Open <app>" in a widget's menu when the app's icon is hidden: the app at its start, morphing out of the tile
    /// (also for a widget that says `"opens": false`: the menu item is the person asking for the app).
    private func openApp(_ app: String, from item: RelayAppsGridItem) {
        guard self.manager.hasPage(app), let host = self.host, self.manager.app(app) != nil else { return }
        self.present(app, from: item, path: nil, host: host)
    }

    /// A widget's page asked to open the app (a link, a tap outside an interactive widget's controls).
    private func openWidget(app: String, widget: String, path: String) {
        guard let item = self.items.first(where: { $0.widgetKey == "\(app)/\(widget)" }) else {
            return
        }
        self.open(item, path: path)
    }

    private func prewarm(_ item: RelayAppsGridItem) {
        guard let appId = item.appId, self.manager.app(appId) != nil, self.opens(item), let window = self.window else { return }
        var path: String?
        if case let .widget(app, widget, _) = item {
            path = self.manager.layout.widget(app, widget)?.open
        }
        if let prewarmed = self.prewarmed, prewarmed.appId == appId, prewarmed.path == path {
            return
        }
        let appView = RelayAppView(manager: self.manager, appId: appId, path: path, theme: self.theme)
        let icon: Bool
        if case .app = item {
            icon = true
        } else {
            icon = false
        }
        // An app that will expand in place is laid out at the card's size from the start.
        appView.prewarm(in: window, size: self.manager.openMode(appId, icon: icon) == .expand ? self.cardRestSize(appId) : nil)
        self.prewarmed = (appId, path, appView, Date())
        // A touch-down that never became a tap (a long press's menu) lets it go.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self, weak appView] in
            MainActor.assumeIsolated {
                if let self, let appView, self.prewarmed?.view === appView {
                    self.prewarmed = nil
                }
            }
        }
    }

    // MARK: Menus

    private func appMenuChildren(_ app: RelayAppSummary) -> [UIMenuElement] {
        return relayBackgroundTabsMenu(self.manager.native.backgroundTabs, appId: app.id) + relayAppTaskMenu(agent: self.manager.agent, appId: app.id) + [
            RelayMenus.action(title: RelayAppsStrings.current.ask(app.botName), image: UIImage(systemName: "bubble.left")) { [weak self] in
                self?.host?.relayAppsAskBot(app)
            },
            RelayMenus.action(title: RelayAppsStrings.current.resetData, image: UIImage(systemName: "eraser")) { [weak self] in
                guard let self else { return }
                self.host?.relayAppsConfirm(title: RelayAppsStrings.current.resetTitle(app.name), message: RelayAppsStrings.current.resetMessage, action: RelayAppsStrings.current.resetData) { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.manager.resetStorage(app.id)
                        self.manager.widgets.appClosed(app.id)
                    }
                }
            },
            RelayMenus.action(title: RelayAppsStrings.current.delete, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] in
                guard let self else { return }
                self.host?.relayAppsConfirm(title: RelayAppsStrings.current.deleteTitle(app.name), message: RelayAppsStrings.current.deleteMessage, action: RelayAppsStrings.current.delete) { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        _ = await self.manager.delete(app.id)
                    }
                }
            }
        ]
    }

    /// The tile menu's relevance items (design §5.2): Always Show, Hide for Now ▸, Show Less Like This.
    private func relevanceMenu(_ target: RelevanceTarget, widget: Bool) -> UIMenu {
        var children: [UIMenuElement] = []
        if self.relevance.isPinned(target) {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.stopAlwaysShowing, image: UIImage(systemName: "pin.slash")) { [weak self] in
                self?.relevance.unpin(target)
                self?.applyRelevanceNow()
            })
        } else {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.alwaysShow, image: UIImage(systemName: "pin")) { [weak self] in
                self?.relevance.pin(target)
                self?.applyRelevanceNow()
            })
        }
        let options: [(String, RelevancePerson.SnoozeOption)] = [(RelayAppsStrings.current.oneHour, .hour), (RelayAppsStrings.current.untilTomorrow, .tomorrow), (RelayAppsStrings.current.aWeek, .week)]
        children.append(UIMenu(title: RelayAppsStrings.current.hideForNow, image: UIImage(systemName: "clock.arrow.circlepath"), children: options.map { title, option in
            RelayMenus.action(title: title) { [weak self] in
                self?.relevance.snooze(target, option)
                self?.applyRelevanceNow()
            }
        }))
        if widget {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.showLess, image: UIImage(systemName: "hand.thumbsdown")) { [weak self] in
                self?.relevance.showLess(target)
                self?.applyRelevanceNow()
            })
        }
        return UIMenu(title: "", options: .displayInline, children: children)
    }

    /// The menu's title line: why a rule placed the tile ("Shown: …").
    private func relevanceTitle(_ target: RelevanceTarget) -> String? {
        guard let v = self.relevanceVerdicts?[target.key], v.by == .rule, v.show, let reason = v.reason, !reason.isEmpty else {
            return nil
        }
        return RelayAppsStrings.current.shown(reason)
    }

    private func menu(for app: RelayAppSummary) -> UIMenu {
        var title = "\(app.name) · \(RelayAppsStrings.current.by(app.botName))"
        if let head = app.headVersion {
            title += " · \(head)"
        }
        if let reason = self.relevanceTitle(.icon(app: app.id)) {
            title += "\n\(reason)"
        }
        var children: [UIMenuElement] = [self.relevanceMenu(.icon(app: app.id), widget: false)]
        let placed = Set(self.manager.layout.items.compactMap(\.widgetKey))
        let hidden = self.manager.layout.widgets(app.id).filter { !placed.contains("\(app.id)/\($0.id)") }
        if !hidden.isEmpty {
            children.append(UIMenu(title: RelayAppsStrings.current.showWidget, image: UIImage(systemName: "plus.rectangle.on.rectangle"), children: hidden.map { spec in
                RelayMenus.action(title: spec.name) { [weak self] in
                    self?.manager.showWidget(app: app.id, widget: spec.id)
                }
            }))
        }
        // Hide Icon (docs/relay-agent-browser.md, "Hidden app icons"): only while a widget of the app that opens it
        // is on the tab; without one the icon would come straight back.
        if self.manager.hasPage(app.id), !self.manager.iconHidden(app.id), self.manager.layout.hasIconStandIn(app.id) {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.hideIcon, image: UIImage(systemName: "eye.slash")) { [weak self] in
                self?.manager.setIconChoice(app: app.id, shown: false)
            })
        }
        if self.manager.hasPage(app.id) {
            children.append(self.tapOpensMenu(app.id, icon: true))
        }
        children.append(contentsOf: self.moveMenu(.app(app.id)))
        children.append(contentsOf: self.appMenuChildren(app))
        return UIMenu(title: title, children: children)
    }

    /// Tap Opens ▸ Card / Full Screen: the person's choice for the app's tiles on this device (docs/relay-apps-layout.md).
    private func tapOpensMenu(_ app: String, icon: Bool) -> UIMenu {
        let mode = self.manager.openMode(app, icon: icon)
        return UIMenu(title: RelayAppsStrings.current.tapOpens, image: UIImage(systemName: "rectangle.expand.vertical"), children: [
            RelayMenus.action(title: RelayAppsStrings.current.card, image: UIImage(systemName: "rectangle.inset.filled"), state: mode == .expand ? .on : .off) { [weak self] in
                self?.manager.setOpenMode(app: app, mode: .expand)
            },
            RelayMenus.action(title: RelayAppsStrings.current.fullScreen, image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"), state: mode == .fullscreen ? .on : .off) { [weak self] in
                self?.manager.setOpenMode(app: app, mode: .fullscreen)
            }
        ])
    }

    /// Move to Top: the person's way to reorder (a bot's layout arranges the rest).
    private func moveMenu(_ item: RelayAppsGridItem) -> [UIMenuElement] {
        func position(_ items: [RelayAppsGridItem]) -> (index: Int, top: Int)? {
            let top = items.first == .browser ? 1 : 0
            guard let index = items.firstIndex(where: { $0 == item || ($0.widgetKey != nil && $0.widgetKey == item.widgetKey) }), index > top else {
                return nil
            }
            return (index, top)
        }
        guard position(self.manager.layout.items) != nil else {
            return []
        }
        return [RelayMenus.action(title: RelayAppsStrings.current.moveToTop, image: UIImage(systemName: "arrow.up.to.line")) { [weak self] in
            // Where the tile is now (a pull may have moved things while the menu was up).
            guard let self, let at = position(self.manager.layout.items) else { return }
            self.manager.moveTile(from: at.index, to: at.top)
        }]
    }

    private func widgetMenu(app: RelayAppSummary, spec: RelayWidgetSpec, size: RelayWidgetSize) -> UIMenu {
        var children: [UIMenuElement] = [self.relevanceMenu(.widget(app: app.id, widget: spec.id), widget: true)]
        if spec.sizes.count > 1 {
            children.append(UIMenu(title: RelayAppsStrings.current.size, image: UIImage(systemName: "square.resize"), children: spec.sizes.map { option in
                RelayMenus.action(title: option.title, state: option == size ? .on : .off) { [weak self] in
                    self?.manager.setWidgetSize(app: app.id, widget: spec.id, size: option)
                }
            }))
        }
        let native = self.manager.usesNativeWidget(app: app.id, spec: spec)
        let iconHidden = self.manager.hasPage(app.id) && self.manager.iconHidden(app.id)
        if native, spec.interactive, self.opens(.widget(app: app.id, widget: spec.id, size: size)) {
            // An interactive native widget takes its taps: the app opens from here (and from its name below).
            children.append(RelayMenus.action(title: RelayAppsStrings.current.openApp(app.name), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] in
                self?.openWidget(app: app.id, widget: spec.id, path: spec.open)
            })
        } else if iconHidden {
            // No icon on the tab: the app opens from here too (at its start, as the icon would).
            children.append(RelayMenus.action(title: RelayAppsStrings.current.openApp(app.name), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] in
                self?.openApp(app.id, from: .widget(app: app.id, widget: spec.id, size: size))
            })
        }
        if iconHidden {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.showIcon, image: UIImage(systemName: "app.badge")) { [weak self] in
                self?.manager.setIconChoice(app: app.id, shown: true)
            })
        }
        if RelayNativeWidgets.canSwitch(spec) {
            // The renderer switch (docs/relay-telegram-widgets.md §4.2): only widgets with both entries.
            let target = native ? "web" : "telegram"
            children.append(RelayMenus.action(title: native ? RelayAppsStrings.current.renderWithWeb : RelayAppsStrings.current.renderWithTelegram, image: UIImage(systemName: native ? "globe" : "paperplane")) { [weak self] in
                self?.manager.setWidgetRenderer(app: app.id, widget: spec.id, renderer: target)
            })
        }
        if self.opens(.widget(app: app.id, widget: spec.id, size: size)) {
            children.append(self.tapOpensMenu(app.id, icon: false))
        }
        children.append(contentsOf: self.moveMenu(.widget(app: app.id, widget: spec.id, size: size)))
        children.append(RelayMenus.action(title: RelayAppsStrings.current.removeWidget, image: UIImage(systemName: "minus.circle")) { [weak self] in
            self?.manager.removeWidget(app: app.id, widget: spec.id)
        })
        children.append(UIMenu(title: "", options: .displayInline, children: self.appMenuChildren(app)))
        var title = "\(spec.name) · \(app.name) · \(RelayAppsStrings.current.by(app.botName))"
        if let reason = self.relevanceTitle(.widget(app: app.id, widget: spec.id)) {
            title += "\n\(reason)"
        }
        return UIMenu(title: title, children: children)
    }

    private func configure(_ cell: UICollectionViewCell, _ item: RelayAppsGridItem, display: Bool) {
        let theme = self.theme
        self.applyMorphHidden(cell, item)
        switch item {
        case .browser:
            (cell as? RelayAppCell)?.configureBrowser(theme: theme)
        case let .app(id):
            guard let cell = cell as? RelayAppCell, let app = self.manager.app(id) else { return }
            cell.configure(app: app, badge: self.manager.badge(app.id), theme: theme, widgetOnly: !self.manager.hasPage(app.id))
            cell.setPinned(self.pinnedKeys.contains(RelevanceTarget.icon(app: id).key))
            cell.menuProvider = { [weak self] in
                return self?.menu(for: app)
            }
            cell.onMenu = { [weak self] shown in
                self?.menuShown = shown
            }
        case let .widget(appId, widget, size):
            guard let cell = cell as? RelayWidgetCell, let app = self.manager.app(appId), let spec = self.manager.layout.widget(appId, widget) ?? self.benchSpec(appId, widget) else { return }
            let glassSize = self.gridLayout.metrics.glassSize(size)
            cell.configure(app: app, spec: spec, size: size, glassSize: glassSize, fresh: self.manager.layout.fresh.contains("\(appId)/\(widget)"), glass: self.glass, theme: theme, opens: self.opens(item))
            cell.setPinned(self.pinnedKeys.contains(RelevanceTarget.widget(app: appId, widget: widget).key))
            cell.menuProvider = { [weak self] in
                return self?.widgetMenu(app: app, spec: spec, size: size)
            }
            cell.onMenu = { [weak self] shown in
                self?.menuShown = shown
            }
            if display {
                let key = RelayWidgetHost.Key(app: appId, widget: widget, size: size)
                if self.manager.usesNativeWidget(app: appId, spec: spec) {
                    // Telegram's runtime draws it (`tg_entry`): the web host lets the tile go first.
                    self.manager.widgets.undisplay(cell.tile)
                    cell.tile.key = key
                    cell.layoutIfNeeded()
                    if self.manager.nativeWidgets.display(key, spec: spec, size: glassSize, in: cell.tile) {
                        return
                    }
                    // It could not start natively: the web entry instead.
                }
                self.manager.nativeWidgets.undisplay(cell.tile)
                cell.tile.key = key
                cell.layoutIfNeeded()
                self.manager.widgets.display(key, spec: spec, size: glassSize, in: cell.tile)
            }
        }
    }

    /// A widget's spec: its head's, or the benchmark's test widget.
    private func spec(_ app: String, _ widget: String) -> RelayWidgetSpec? {
        return self.manager.layout.widget(app, widget) ?? self.benchSpec(app, widget)
    }

    private func benchSpec(_ app: String, _ widget: String) -> RelayWidgetSpec? {
        #if DEBUG
        return self.benchmark?.spec(app: app, widget: widget)
        #else
        return nil
        #endif
    }

    #if DEBUG
    /// Debug remote: the Browser tile.
    public func debugOpenBrowser() {
        self.host?.relayAppsOpenBrowser()
    }

    /// Debug remote: a tap on the tile, as the UI does it (with the morph when the tile is on screen).
    public func debugOpen(appId: String, widget: String? = nil) -> Bool {
        let item: RelayAppsGridItem?
        if let widget {
            item = self.items.first { $0.widgetKey == "\(appId)/\(widget)" }
        } else {
            item = self.items.first { $0 == .app(appId) }
        }
        guard let item else { return false }
        var path: String?
        if case let .widget(app, widget, _) = item {
            path = self.manager.layout.widget(app, widget)?.open
        }
        self.open(item, path: path)
        return true
    }

    /// The card (docs/relay-apps-layout.md): its state, rects (window coordinates), marks and the last frame probes.
    /// The card's page, for the debug remote's `card-js` (and its scroll view's offset and insets).
    public var debugCardWebView: WKWebView? {
        return self.card?.appView.page.webView
    }

    public func debugCardState() -> [String: Any] {
        var out: [String: Any] = ["up": self.card != nil, "lastMarks": RelayAppCardView.lastMarks, "probe": RelayAppCardView.lastProbe, "slowFactor": RelayAppCardView.slowFactor, "scrollEnabled": self.collectionView.isScrollEnabled]
        if let card = self.card {
            out["card"] = card.debugState
        }
        return out
    }

    /// `card-collapse` (as a tap on the dim), `card-fullscreen` (⤢), `card-swipe fraction= release=`.
    public func debugCard(_ action: String, fraction: CGFloat = 0.5, release: Bool = true) -> Bool {
        guard let card = self.card else { return false }
        switch action {
        case "collapse":
            card.collapse()
        case "fullscreen":
            return card.goFullScreen()
        case "swipe":
            card.debugSwipe(fraction: fraction, release: release)
        default:
            return false
        }
        return true
    }

    public static func debugSetCardSlow(_ factor: Double) {
        RelayAppCardView.slowFactor = max(0.1, min(40.0, factor))
    }

    /// The person's Move to Top / a move by index, as the menu does it.
    public func debugMove(appId: String, widget: String?, to: Int) -> Bool {
        let items = self.manager.layout.items
        guard let from = items.firstIndex(where: { widget != nil ? $0.widgetKey == "\(appId)/\(widget!)" : $0 == .app(appId) }) else { return false }
        self.manager.moveTile(from: from, to: max(0, min(items.count - 1, to)))
        return true
    }

    public var debugCollectionView: UICollectionView? {
        return self.collectionView
    }

    /// The long-press menu of a tile (an icon, or a widget with `widget`), as titles: a submenu as "Size ▸ Small|Medium",
    /// an inline section's items in place. Nil when the tab has no such tile.
    public func debugMenu(appId: String, widget: String?) -> [String]? {
        guard let app = self.manager.app(appId) else { return nil }
        let menu: UIMenu
        if let widget {
            guard let item = self.items.first(where: { $0.widgetKey == "\(appId)/\(widget)" }), case let .widget(_, _, size) = item, let spec = self.spec(appId, widget) else { return nil }
            menu = self.widgetMenu(app: app, spec: spec, size: size)
        } else {
            guard self.items.contains(.app(appId)) else { return nil }
            menu = self.menu(for: app)
        }
        func titles(_ elements: [UIMenuElement]) -> [String] {
            return elements.flatMap { element -> [String] in
                if let sub = element as? UIMenu {
                    if sub.options.contains(.displayInline) || sub.title.isEmpty {
                        return titles(sub.children)
                    }
                    return ["\(sub.title) ▸ " + sub.children.compactMap { ($0 as? UIAction)?.title ?? ($0 as? UIMenu)?.title }.joined(separator: "|")]
                }
                return [(element as? UIAction)?.title ?? ""]
            }
        }
        return titles(menu.children)
    }

    /// The layout's frame of the part of a tile the morph flies (a widget's glass, an app's icon), in the collection
    /// view's content coordinates.
    private func debugMorphFrame(_ index: Int, _ item: RelayAppsGridItem) -> CGRect {
        let slot = self.gridLayout.frame(at: index) ?? .zero
        if case let .widget(_, _, size) = item, let glass = self.gridLayout.glassFrame(at: index, size: size) {
            return glass
        }
        let icon = RelayAppsGridMetrics.iconSize
        return CGRect(x: slot.minX + floor((slot.width - icon) / 2.0), y: slot.minY, width: icon, height: icon)
    }

    /// The tiles with their frames in the window's coordinates (for AXe taps and swipes): a widget's glass, an
    /// icon's whole slot.
    /// The debug remote's `relevance` (design §7.4): the composed tiles, Hidden for now, the frozen verdicts.
    public func debugRelevance() -> [String: Any] {
        let tiles: [String] = self.items.map { item in
            switch item {
            case .browser: return "browser"
            case let .app(id): return "app:\(id)"
            case let .widget(app, widget, size): return "widget:\(app)/\(widget):\(size.rawValue)"
            }
        }
        let frame = self.hiddenRow.isHidden ? nil : self.hiddenRow.convert(self.hiddenRow.bounds, to: nil)
        return [
            "tiles": tiles,
            "pinned": Array(self.pinnedKeys).sorted(),
            "hidden": self.hiddenRows().map { row in
                ["key": row.key, "title": row.title, "reason": row.reason ?? NSNull(), "until": row.until.map { Int64($0.timeIntervalSince1970 * 1000) as Any } ?? NSNull(), "returns": row.returns ?? NSNull(), "snoozed": row.snoozed] as [String: Any]
            },
            "hiddenRow": frame.map { [$0.minX, $0.minY, $0.width, $0.height].map { Double($0) } as Any } ?? NSNull(),
            "frozen": self.relevanceVerdicts != nil
        ]
    }

    /// Takes the verdicts again, as when the tab appears.
    public func debugApplyRelevance() {
        self.applyRelevanceNow()
    }

    /// A Hidden-for-now row's action, as the sheet's (`showNow`, `alwaysShow`, `endSnooze`, `open`), or `present`
    /// to show the sheet.
    public func debugHidden(key: String, action: String) -> Bool {
        if action == "present" {
            self.presentHiddenSheet()
            return true
        }
        if action == "dismiss" {
            var top = self.window?.rootViewController
            while let presented = top?.presentedViewController {
                if presented is RelayAppsHiddenSheet {
                    presented.dismiss(animated: false)
                    return true
                }
                top = presented
            }
            return false
        }
        guard let target = RelevanceTarget(key: key), self.hiddenForNow.contains(where: { $0.key == key }) else {
            return false
        }
        switch action {
        case "showNow": self.relevance.showNow(target)
        case "alwaysShow": self.relevance.pin(target)
        case "endSnooze": self.relevance.endSnooze(target)
        default: return false
        }
        self.applyRelevanceNow()
        return true
    }

    public func debugTiles() -> [[String: Any]] {
        let collectionView = self.collectionView
        return self.items.enumerated().map { index, item -> [String: Any] in
            var out: [String: Any] = ["item": item.debugName]
            var frame = self.gridLayout.frame(at: index) ?? .zero
            if case let .widget(_, _, size) = item, let glass = self.gridLayout.glassFrame(at: index, size: size) {
                frame = glass
            }
            let rect = collectionView.convert(frame, to: self.window == nil ? self : nil)
            out["frame"] = [Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)]
            return out
        }
    }

    /// The tile of a morph, for its geometry dump and its hand-over probe: whether the grid is in the window, the
    /// tile is on screen and hidden for the morph, and (in the window's coordinates) the tile's rect from the
    /// layout (computed apart from the tile view the morph measures) and this view's frame.
    func debugMorphTile(_ item: RelayAppsGridItem) -> [String: Any] {
        func list(_ rect: CGRect) -> [Double] {
            return [rect.minX, rect.minY, rect.width, rect.height].map { (Double($0) * 100.0).rounded() / 100.0 }
        }
        var out: [String: Any] = ["inWindow": self.window != nil, "hidden": self.morphHiddenItem == item, "onScreen": false]
        guard let index = self.indexOf(item) else {
            return out
        }
        let frame = self.debugMorphFrame(index, item)
        out["onScreen"] = self.isOnScreen(self.collectionView.convert(frame, to: self))
        if self.window != nil {
            out["rect"] = list(self.collectionView.convert(frame, to: nil))
            out["grid"] = list(self.convert(self.bounds, to: nil))
        }
        return out
    }

    /// Scrolls the tile into the middle of the screen (the campaign taps tiles by their accessibility frame).
    public func debugReveal(appId: String, widget: String?) -> Bool {
        let collectionView = self.collectionView
        let index = self.items.firstIndex { item in
            if let widget {
                return item.widgetKey == "\(appId)/\(widget)"
            }
            return item == .app(appId)
        }
        guard let index, let frame = self.gridLayout.frame(at: index) else { return false }
        let visibleHeight = collectionView.bounds.height - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom
        self.debugScroll(to: frame.midY - collectionView.adjustedContentInset.top - visibleHeight / 2.0)
        return true
    }

    public func debugSetGlass(_ glass: RelayTileGlass) {
        self.glass = glass
        self.collectionView.reloadData()
    }

    public func debugScroll(to y: CGFloat) {
        let collectionView = self.collectionView
        let maxY = max(-collectionView.adjustedContentInset.top, collectionView.contentSize.height + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
        collectionView.setContentOffset(CGPoint(x: 0.0, y: min(maxY, max(-collectionView.adjustedContentInset.top, y))), animated: false)
        self.updateWidgetWindow(force: true)
    }

    /// Starts the scroll benchmark (Relay: a long press on the tab's title, or the debug remote's
    /// `apps do=scrollbench`). False when one runs already.
    @discardableResult
    public func startBenchmark(matrix: String) -> Bool {
        guard self.benchmark == nil else { return false }
        let benchmark = RelayScrollBenchmark(grid: self, manager: self.manager, matrix: matrix)
        self.benchmark = benchmark
        benchmark.onFinish = { [weak self] in
            self?.benchmark = nil
        }
        benchmark.start()
        return true
    }

    public var benchmarkRunning: Bool {
        return self.benchmark != nil
    }

    func benchApply(items: [RelayAppsGridItem]?, glass: RelayTileGlass) {
        self.benchItems = items
        self.glass = glass
        self.items = self.currentItems()
        self.gridLayout.items = self.items
        self.collectionView.reloadData()
        self.collectionView.layoutIfNeeded()
        self.lastWindowOffset = .nan
        self.debugScroll(to: -10000.0)
        self.updateWidgetWindow(force: true)
    }

    func benchWindowUpdate() {
        self.updateWidgetWindow()
    }
    #endif
}

extension RelayAppsGridView: UICollectionViewDataSource, UICollectionViewDelegate {
    public func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return self.items.count
    }

    public func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let item = self.items[indexPath.item]
        let cell: UICollectionViewCell
        if case .widget = item {
            cell = collectionView.dequeueReusableCell(withReuseIdentifier: "widget", for: indexPath)
        } else {
            cell = collectionView.dequeueReusableCell(withReuseIdentifier: "app", for: indexPath)
        }
        self.configure(cell, item, display: false)
        return cell
    }

    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard indexPath.item < self.items.count else { return }
        let item = self.items[indexPath.item]
        if case .widget = item {
            self.configure(cell, item, display: true)
        }
    }

    public func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let cell = cell as? RelayWidgetCell {
            self.manager.nativeWidgets.undisplay(cell.tile)
            self.manager.widgets.undisplay(cell.tile)
        }
    }

    public func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        // An interactive widget's taps belong to its page (which opens the app itself for a tap outside its controls).
        if indexPath.item < self.items.count, case let .widget(app, widget, _) = self.items[indexPath.item], self.manager.layout.widget(app, widget)?.interactive == true {
            return false
        }
        return true
    }

    public func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        return self.collectionView(collectionView, shouldSelectItemAt: indexPath)
    }

    public func collectionView(_ collectionView: UICollectionView, didHighlightItemAt indexPath: IndexPath) {
        guard indexPath.item < self.items.count else { return }
        let item = self.items[indexPath.item]
        if case let .widget(app, widget, size) = item, self.spec(app, widget)?.interactive == true {
            // An interactive widget shown as a picture (past the live cap) gets its page now: this tap opens the
            // app as a picture's tap does, the next one reaches the widget.
            self.manager.widgets.promote(RelayWidgetHost.Key(app: app, widget: widget, size: size))
        }
        self.prewarm(item)
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard indexPath.item < self.items.count else { return }
        let item = self.items[indexPath.item]
        switch item {
        case .browser:
            self.host?.relayAppsOpenBrowser()
        case .app:
            self.open(item, path: nil)
        case let .widget(app, widget, _):
            self.open(item, path: self.manager.layout.widget(app, widget)?.open)
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        self.updateWidgetWindow()
        if let pull = self.hubPull, pull.dragging {
            pull.dragChanged(distance: -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top))
        }
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        self.hubPull?.dragBegan()
        self.prewarmed = nil
        self.manager.widgets.scrollingChanged(true)
        self.manager.nativeWidgets.scrollingChanged(true)
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        self.hubPull?.dragEnded()
        if !decelerate {
            self.manager.widgets.scrollingChanged(false)
            self.manager.nativeWidgets.scrollingChanged(false)
            self.updateWidgetWindow(force: true)
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        self.manager.widgets.scrollingChanged(false)
        self.manager.nativeWidgets.scrollingChanged(false)
        self.updateWidgetWindow(force: true)
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        self.manager.widgets.scrollingChanged(false)
        self.manager.nativeWidgets.scrollingChanged(false)
        self.updateWidgetWindow(force: true)
    }
}

extension RelayAppsGridView: RelayAppCardOwner {
    func cardTileTarget(_ item: RelayAppsGridItem) -> RelayAppMorph.Source? {
        return self.tileSource(for: item, picture: .landing)
    }

    func cardSetTileHidden(_ item: RelayAppsGridItem, _ hidden: Bool) {
        self.setMorphHidden(item, hidden)
    }

    func cardDidFinish(_ card: RelayAppCardView) {
        if self.card === card {
            self.card = nil
        }
    }

    func cardPresentFullScreen(_ card: RelayAppCardView, appView: RelayAppView, morph: RelayAppMorph?) {
        guard let host = self.host else { return }
        #if DEBUG
        if let morph {
            let item = card.item
            morph.debugTile = { [weak self] in
                return self?.debugMorphTile(item) ?? [:]
            }
        }
        #endif
        host.relayAppsPresent(appView, animated: morph == nil)
    }

    func cardTheme() -> RelayAppsTheme {
        return self.theme
    }
}
