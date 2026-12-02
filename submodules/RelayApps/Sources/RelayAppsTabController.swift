import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import MattermostUI
import BrowserUI
import PresentationDataUtils

/// The Apps tab (docs/relay-agent-browser.md, "Bot apps" and "Widgets"): the Browser, the bot apps' icons and their
/// widgets inline on a 4-column grid, in a stable order the person keeps (`RelayAppsLayoutState`). Widgets are web
/// pages of their app over Relay's glass (`RelayWidgetHost`); a tap morphs the tile into the app (`RelayAppMorph`).
/// Touch and hold: Ask <bot>, Reset Data, Delete; on a widget also Size and Remove Widget, on an icon Show Widget.
/// The first tile is always Browser: Relay's in-app browser on an empty page with the address field focused.
public final class RelayAppsTabController: ViewController {
    private let context: AccountContext
    private let manager: RelayAppsManager
    private var presentationData: PresentationData
    private var presentationDataDisposable: Disposable?
    private var observer: Int?
    private(set) var items: [RelayAppsGridItem] = []
    private var collectionView: UICollectionView?
    private let gridLayout = RelayAppsGridLayout()
    private let backdropView = UIImageView()
    private var backdropKey = ""
    private let emptyLabel = UILabel()
    private let statusLabel = UILabel()
    private var ageTimer: Foundation.Timer?
    private var validLayout: ContainerViewLayout?
    private var lastWindowOffset: CGFloat = .nan
    private var prewarmed: (appId: String, path: String?, screen: RelayAppScreen, at: Date)?
    /// What sits behind widgets (the benchmark switches it).
    var glass: RelayTileGlass = .liquid
    /// The benchmark's grid while it runs (the real one comes back after).
    var benchItems: [RelayAppsGridItem]?
    #if DEBUG
    var benchmark: RelayScrollBenchmark?
    #endif

    public init(context: AccountContext) {
        self.context = context
        self.manager = RelayAppsManager.manager(accountId: context.account.id)
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentationData))
        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style
        self.title = "Apps"
        self.updateTabBarItem()
        self.items = self.currentItems()
        self.observer = self.manager.addObserver { [weak self] in
            self?.reload()
        }
        self.manager.widgets.setTheme(self.widgetTheme())
        self.manager.widgets.onOpen = { [weak self] key, path in
            self?.openWidget(app: key.app, widget: key.widget, path: path)
        }
        self.manager.widgets.onUsed = { [weak self] app in
            self?.manager.onWidgetUsed?(app)
        }
        self.presentationDataDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            guard let self else { return }
            self.presentationData = presentationData
            self.statusBar.statusBarStyle = presentationData.theme.rootController.statusBarStyle.style
            self.navigationBar?.updatePresentationData(NavigationBarPresentationData(presentationData: presentationData), transition: .immediate)
            self.updateTabBarItem()
            self.manager.widgets.setTheme(self.widgetTheme())
            self.applyTheme()
        })
        self.scrollToTop = { [weak self] in
            guard let collectionView = self?.collectionView else { return }
            collectionView.setContentOffset(CGPoint(x: 0.0, y: -collectionView.adjustedContentInset.top), animated: true)
        }
        // The tab is made at launch: bring the list in step once the account is up.
        self.manager.pull(reason: "launch")
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.presentationDataDisposable?.dispose()
        self.ageTimer?.invalidate()
        if let observer = self.observer {
            let manager = self.manager
            Queue.mainQueue().async {
                MainActor.assumeIsolated {
                    manager.removeObserver(observer)
                }
            }
        }
    }

    private func widgetTheme() -> RelayWidgetTheme {
        let theme = self.presentationData.theme
        return RelayWidgetTheme(isDark: theme.overallDarkAppearance, text: theme.list.itemPrimaryTextColor, secondary: theme.list.itemSecondaryTextColor, accent: theme.list.itemAccentColor)
    }

    private func updateTabBarItem() {
        let icons = relayTabBarIcons(.apps, theme: self.presentationData.theme)
        self.tabBarItem.title = "Apps"
        self.tabBarItem.image = icons.image
        self.tabBarItem.selectedImage = icons.selectedImage
        let badges = self.manager.apps.filter { self.manager.badge($0.id) != nil }.count
        self.tabBarItem.badgeValue = badges > 0 ? "\(badges)" : nil
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNodeDidLoad()
        self.gridLayout.items = self.items
        let collectionView = UICollectionView(frame: self.view.bounds, collectionViewLayout: self.gridLayout)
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
        // Below the navigation bar, which displayNodeDidLoad added; the backdrop under everything.
        self.view.insertSubview(collectionView, at: 0)
        self.view.insertSubview(self.backdropView, at: 0)
        self.collectionView = collectionView

        self.emptyLabel.numberOfLines = 0
        self.emptyLabel.textAlignment = .center
        self.emptyLabel.text = "No apps yet\n\nAsk a bot in a chat to build you one: a tracker, a dashboard, a small tool. It appears here, with its widgets, and updates as the bot works on it."
        self.view.addSubview(self.emptyLabel)
        self.statusLabel.font = .systemFont(ofSize: 13.0, weight: .medium)
        self.statusLabel.textAlignment = .center
        self.statusLabel.accessibilityIdentifier = "relay-apps-status"
        self.view.addSubview(self.statusLabel)
        #if DEBUG
        // The scroll benchmark (docs/relay-agent-browser.md, "Widgets"): touch and hold the tab's title.
        if let navigationBar = self.navigationBar {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(self.benchmarkPress(_:)))
            press.minimumPressDuration = 0.8
            navigationBar.view.addGestureRecognizer(press)
        }
        #endif
        self.applyTheme()
        self.reload()
    }

    private func applyTheme() {
        guard self.isNodeLoaded else { return }
        let theme = self.presentationData.theme
        self.displayNode.backgroundColor = theme.list.plainBackgroundColor
        self.emptyLabel.textColor = theme.list.itemSecondaryTextColor
        self.emptyLabel.font = .systemFont(ofSize: 16.0)
        self.statusLabel.textColor = theme.list.itemSecondaryTextColor
        self.backdropKey = ""
        self.updateBackdrop()
        self.collectionView?.reloadData()
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.manager.pull(reason: "tab")
        self.manager.widgets.tabVisible = true
        self.manager.widgets.tabAppeared()
        self.ageTimer?.invalidate()
        self.ageTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 20.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshVisible()
            }
        }
        self.updateWidgetWindow(force: true)
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.manager.widgets.tabVisible = false
        self.ageTimer?.invalidate()
        self.ageTimer = nil
    }

    /// The tiles: the layout's items whose app (and widget) still exist, or the benchmark's.
    private func currentItems() -> [RelayAppsGridItem] {
        if let bench = self.benchItems {
            return bench
        }
        let layout = self.manager.layout
        return layout.items.filter { item in
            switch item {
            case .browser:
                return true
            case let .app(id):
                return self.manager.app(id) != nil
            case let .widget(app, widget, _):
                return self.manager.app(app) != nil && layout.widget(app, widget) != nil
            }
        }
    }

    func reload() {
        #if DEBUG
        if self.benchmark != nil && self.benchItems == nil {
            return
        }
        #endif
        let items = self.currentItems()
        let changed = items != self.items
        self.items = items
        self.updateTabBarItem()
        guard self.isNodeLoaded else { return }
        if changed {
            self.gridLayout.items = items
            self.collectionView?.reloadData()
        } else {
            self.refreshVisible()
        }
        self.emptyLabel.isHidden = !self.manager.apps.isEmpty || self.benchItems != nil
        if self.manager.lastSyncFailed {
            self.statusLabel.text = "Offline · apps open from this device"
        } else {
            self.statusLabel.text = nil
        }
        self.updateBackdrop()
        if let layout = self.validLayout {
            self.containerLayoutUpdated(layout, transition: .immediate)
        }
        self.updateWidgetWindow(force: true)
    }

    /// Reconfigures the visible cells in place (the data's age, badges): no reload, so live widgets stay put.
    private func refreshVisible() {
        guard let collectionView = self.collectionView else { return }
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath), indexPath.item < self.items.count else { continue }
            self.configure(cell, self.items[indexPath.item], display: false)
        }
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.validLayout = layout
        let top = self.navigationLayout(layout: layout).navigationFrame.maxY
        let bounds = CGRect(origin: .zero, size: layout.size)
        let statusHeight: CGFloat = self.statusLabel.text == nil ? 0.0 : 28.0
        transition.updateFrame(view: self.statusLabel, frame: CGRect(x: 0.0, y: top + 4.0, width: layout.size.width, height: statusHeight))
        self.backdropView.frame = bounds
        if let collectionView = self.collectionView {
            transition.updateFrame(view: collectionView, frame: bounds)
            let bottom = layout.intrinsicInsets.bottom + layout.safeInsets.bottom
            self.gridLayout.sideInset = RelayAppsGridMetrics.gutter + max(layout.safeInsets.left, layout.safeInsets.right)
            // The insets are set by hand (`contentInsetAdjustmentBehavior = .never`), so a grid resting at the top
            // follows a new top inset; otherwise its first row starts under the navigation bar.
            let oldTop = collectionView.contentInset.top
            let restingAtTop = collectionView.contentOffset.y <= -oldTop + 0.5
            let newTop = top + statusHeight + 18.0
            collectionView.contentInset = UIEdgeInsets(top: newTop, left: 0.0, bottom: bottom + 24.0, right: 0.0)
            if restingAtTop, oldTop != newTop, !collectionView.isTracking, !collectionView.isDecelerating {
                collectionView.contentOffset = CGPoint(x: 0.0, y: -newTop)
            }
            collectionView.scrollIndicatorInsets = UIEdgeInsets(top: top, left: 0.0, bottom: bottom, right: 0.0)
        }
        let side = layout.safeInsets.left + 32.0
        let size = self.emptyLabel.sizeThatFits(CGSize(width: layout.size.width - side * 2.0, height: .greatestFiniteMagnitude))
        transition.updateFrame(view: self.emptyLabel, frame: CGRect(x: side, y: floor((layout.size.height - size.height) / 2.0), width: layout.size.width - side * 2.0, height: size.height))
        self.updateBackdrop()
    }

    // MARK: Backdrop

    /// Glass over a flat colour reads as grey: a soft gradient from the apps' colours, rendered once per theme, size
    /// and set of colours (pastel in light, deep in dark). Static on purpose: a moving backdrop makes every glass tile
    /// sample again every frame.
    private func updateBackdrop() {
        guard self.isNodeLoaded, let layout = self.validLayout else { return }
        let theme = self.presentationData.theme
        let colors = self.items.compactMap { item -> String? in
            if case let .app(id) = item {
                return self.manager.app(id)?.color ?? id
            }
            return nil
        }.prefix(3)
        let key = "\(theme.overallDarkAppearance)|\(Int(layout.size.width))x\(Int(layout.size.height))|\(colors.joined(separator: ","))"
        guard key != self.backdropKey else { return }
        self.backdropKey = key
        let palette = colors.isEmpty ? [UIColor.systemBlue, UIColor.systemPurple, UIColor.systemTeal] : colors.map { RelayAppCell.color($0.hasPrefix("#") ? $0 : nil, fallbackSeed: $0) }
        self.backdropView.image = RelayAppsTabController.backdropImage(size: layout.size, dark: theme.overallDarkAppearance, base: theme.list.plainBackgroundColor, colors: Array(palette))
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
        guard let collectionView = self.collectionView, self.isNodeLoaded else { return }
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
            let distance = frame.intersects(visible) ? 0.0 : min(abs(frame.minY - visible.maxY), abs(frame.maxY - visible.minY))
            keyed.append((RelayWidgetHost.Key(app: app, widget: widget, size: size), distance))
        }
        self.manager.widgets.setWindow(keyed.sorted { $0.1 < $1.1 }.map(\.0))
    }

    // MARK: Opening

    private func indexOf(_ item: RelayAppsGridItem) -> Int? {
        return self.items.firstIndex(of: item)
    }

    /// The tile's rect in the window (the tab fills the window), or nil when it is not on screen.
    private func tileSource(for item: RelayAppsGridItem) -> RelayAppMorph.Source? {
        guard let collectionView = self.collectionView, let index = self.indexOf(item), let slot = self.gridLayout.frame(at: index) else {
            return nil
        }
        let rect: CGRect
        var content: UIView?
        var radius: CGFloat = 14.0
        var glass = false
        if case let .widget(app, widget, size) = item, let frame = self.gridLayout.glassFrame(at: index, size: size) {
            rect = collectionView.convert(frame, to: self.view)
            radius = RelayAppsGridMetrics.cornerRadius(size)
            glass = true
            if let image = self.manager.widgets.snapshot(RelayWidgetHost.Key(app: app, widget: widget, size: size)) {
                let view = UIImageView(image: image)
                view.contentMode = .topLeft
                view.clipsToBounds = true
                view.layer.cornerRadius = radius
                view.layer.cornerCurve = .continuous
                content = view
            }
        } else {
            let icon = RelayAppsGridMetrics.iconSize
            rect = collectionView.convert(CGRect(x: slot.midX - icon / 2.0, y: slot.minY, width: icon, height: icon), to: self.view)
            if let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? RelayAppCell {
                let view = UIImageView(image: cell.iconImage())
                view.clipsToBounds = true
                view.layer.cornerRadius = radius
                view.layer.cornerCurve = .continuous
                content = view
            }
        }
        // On screen: below the navigation bar and above the tab bar.
        if let layout = self.validLayout {
            let top = self.navigationLayout(layout: layout).navigationFrame.maxY
            let bottom = layout.size.height - layout.intrinsicInsets.bottom - layout.safeInsets.bottom
            if rect.maxY < top + 10.0 || rect.minY > bottom - 10.0 {
                return nil
            }
        }
        return RelayAppMorph.Source(rect: rect, content: content, cornerRadius: radius, glass: glass)
    }

    /// Opens the app from a tile with the morph: the tile's picture (a snapshot view of the live tile), the tab's
    /// last frame behind, and the tile's current rect for the way back.
    private func open(_ item: RelayAppsGridItem, path: String?) {
        guard let appId = item.appId, self.manager.app(appId) != nil, let navigationController = self.navigationController as? NavigationController else { return }
        var source: RelayAppMorph.Source?
        var backdrop: UIView?
        if let collectionView = self.collectionView, let index = self.indexOf(item), let window = self.view.window {
            source = self.tileSource(for: item)
            let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0))
            if let widgetCell = cell as? RelayWidgetCell, let live = widgetCell.tile.snapshotView(afterScreenUpdates: false) {
                // What the person sees now, not the last written snapshot.
                source?.content = live
            } else if let appCell = cell as? RelayAppCell, let icon = appCell.iconView.snapshotView(afterScreenUpdates: false) {
                source?.content = icon
            }
            backdrop = window.snapshotView(afterScreenUpdates: false)
        }
        let screen: RelayAppScreen
        if let prewarmed = self.prewarmed, prewarmed.appId == appId, prewarmed.path == path, Date().timeIntervalSince(prewarmed.at) < 3.0 {
            screen = prewarmed.screen
        } else {
            screen = RelayAppScreen(context: self.context, appId: appId, path: path)
        }
        self.prewarmed = nil
        if let source {
            screen.morph = RelayAppMorph(source: source, backdrop: backdrop, target: { [weak self] in
                return self?.tileSource(for: item)
            })
            navigationController.pushViewController(screen, animated: false, completion: {})
        } else {
            navigationController.pushViewController(screen)
        }
    }

    /// A widget's page asked to open the app (a link, a tap outside an interactive widget's controls).
    private func openWidget(app: String, widget: String, path: String) {
        guard let item = self.items.first(where: { $0.widgetKey == "\(app)/\(widget)" }) else {
            return
        }
        self.open(item, path: path)
    }

    /// The Browser tile: Relay's in-app browser (the browser's own data store, so the person's sign-ins), on an
    /// empty page with the address field focused and the keyboard up. The agent's tools work on it like on any
    /// browser (the coordinator drives the topmost `BrowserScreen`).
    private func openBrowser() {
        guard let navigationController = self.navigationController as? NavigationController else { return }
        let browser = BrowserScreen(context: self.context, subject: .webPage(url: "about:blank"))
        browser.relayFocusAddressOnAppear = true
        navigationController.pushViewController(browser)
    }

    private func prewarm(_ item: RelayAppsGridItem) {
        guard let appId = item.appId, self.manager.app(appId) != nil, let host = self.view.window else { return }
        var path: String?
        if case let .widget(app, widget, _) = item {
            path = self.manager.layout.widget(app, widget)?.open
        }
        if let prewarmed = self.prewarmed, prewarmed.appId == appId, prewarmed.path == path {
            return
        }
        let screen = RelayAppScreen(context: self.context, appId: appId, path: path)
        screen.prewarm(in: host)
        self.prewarmed = (appId, path, screen, Date())
        // A touch-down that never became a tap (a long press's menu) lets it go.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self, weak screen] in
            MainActor.assumeIsolated {
                if let self, let screen, self.prewarmed?.screen === screen {
                    self.prewarmed = nil
                }
            }
        }
    }

    // MARK: Menus

    private func appMenuChildren(_ app: RelayAppSummary) -> [UIMenuElement] {
        return [
            UIAction(title: "Ask \(app.botName)", image: UIImage(systemName: "bubble.left")) { [weak self] _ in
                guard let self, let navigationController = self.navigationController as? NavigationController else { return }
                RelayAppsNavigation.openChat(context: self.context, app: app, navigationController: navigationController)
            },
            UIAction(title: "Reset Data", image: UIImage(systemName: "eraser")) { [weak self] _ in
                guard let self else { return }
                RelayAppsNavigation.confirm(context: self.context, on: self, title: "Reset \(app.name)?", message: "Clears what the app saved on this device (its local storage and databases). The app itself stays.", action: "Reset Data") { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.manager.resetStorage(app.id)
                        self.manager.widgets.appClosed(app.id)
                    }
                }
            },
            UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                guard let self else { return }
                RelayAppsNavigation.confirm(context: self.context, on: self, title: "Delete \(app.name)?", message: "Deletes the app, its widgets and its versions for you, on every device, and what it saved here.", action: "Delete") { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        _ = await self.manager.delete(app.id)
                    }
                }
            }
        ]
    }

    private func menu(for app: RelayAppSummary) -> UIMenu {
        var title = "\(app.name) · by \(app.botName)"
        if let head = app.headVersion {
            title += " · \(head)"
        }
        var children: [UIMenuElement] = []
        let placed = Set(self.manager.layout.items.compactMap(\.widgetKey))
        let hidden = self.manager.layout.widgets(app.id).filter { !placed.contains("\(app.id)/\($0.id)") }
        if !hidden.isEmpty {
            children.append(UIMenu(title: "Show Widget", image: UIImage(systemName: "plus.rectangle.on.rectangle"), children: hidden.map { spec in
                UIAction(title: spec.name) { [weak self] _ in
                    self?.manager.showWidget(app: app.id, widget: spec.id)
                }
            }))
        }
        children.append(contentsOf: self.appMenuChildren(app))
        return UIMenu(title: title, children: children)
    }

    private func widgetMenu(app: RelayAppSummary, spec: RelayWidgetSpec, size: RelayWidgetSize) -> UIMenu {
        var children: [UIMenuElement] = []
        if spec.sizes.count > 1 {
            children.append(UIMenu(title: "Size", image: UIImage(systemName: "square.resize"), children: spec.sizes.map { option in
                UIAction(title: option.title, state: option == size ? .on : .off) { [weak self] _ in
                    self?.manager.setWidgetSize(app: app.id, widget: spec.id, size: option)
                }
            }))
        }
        children.append(UIAction(title: "Remove Widget", image: UIImage(systemName: "minus.circle")) { [weak self] _ in
            self?.manager.removeWidget(app: app.id, widget: spec.id)
        })
        children.append(UIMenu(title: "", options: .displayInline, children: self.appMenuChildren(app)))
        return UIMenu(title: "\(spec.name) · \(app.name) · by \(app.botName)", children: children)
    }

    private func configure(_ cell: UICollectionViewCell, _ item: RelayAppsGridItem, display: Bool) {
        let theme = self.presentationData.theme
        switch item {
        case .browser:
            (cell as? RelayAppCell)?.configureBrowser(theme: theme)
        case let .app(id):
            guard let cell = cell as? RelayAppCell, let app = self.manager.app(id) else { return }
            cell.configure(app: app, badge: self.manager.badge(app.id), theme: theme)
            cell.menuProvider = { [weak self] in
                return self?.menu(for: app)
            }
        case let .widget(appId, widget, size):
            guard let cell = cell as? RelayWidgetCell, let app = self.manager.app(appId), let spec = self.manager.layout.widget(appId, widget) ?? self.benchSpec(appId, widget) else { return }
            let glassSize = self.gridLayout.metrics.glassSize(size)
            cell.configure(app: app, spec: spec, size: size, glassSize: glassSize, fresh: self.manager.layout.fresh.contains("\(appId)/\(widget)"), glass: self.glass, theme: theme)
            cell.menuProvider = { [weak self] in
                return self?.widgetMenu(app: app, spec: spec, size: size)
            }
            if display {
                let key = RelayWidgetHost.Key(app: appId, widget: widget, size: size)
                cell.tile.key = key
                cell.layoutIfNeeded()
                self.manager.widgets.display(key, spec: spec, size: glassSize, in: cell.tile)
            }
        }
    }

    private func benchSpec(_ app: String, _ widget: String) -> RelayWidgetSpec? {
        #if DEBUG
        return self.benchmark?.spec(app: app, widget: widget)
        #else
        return nil
        #endif
    }

    #if DEBUG
    public func debugOpenBrowser() {
        self.openBrowser()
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

    public var debugCollectionView: UICollectionView? {
        return self.collectionView
    }

    /// The tiles with their frames in the window (for AXe taps and swipes).
    public func debugTiles() -> [[String: Any]] {
        guard let collectionView = self.collectionView else { return [] }
        return self.items.enumerated().map { index, item -> [String: Any] in
            var out: [String: Any] = ["item": item.debugName]
            var frame = self.gridLayout.frame(at: index) ?? .zero
            if case let .widget(_, _, size) = item, let glass = self.gridLayout.glassFrame(at: index, size: size) {
                frame = glass
            }
            let rect = collectionView.convert(frame, to: self.view)
            out["frame"] = [Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)]
            return out
        }
    }

    /// Scrolls the tile into the middle of the screen (the campaign taps tiles by their accessibility frame).
    public func debugReveal(appId: String, widget: String?) -> Bool {
        guard let collectionView = self.collectionView else { return false }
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
        self.collectionView?.reloadData()
    }

    public func debugScroll(to y: CGFloat) {
        guard let collectionView = self.collectionView else { return }
        let maxY = max(-collectionView.adjustedContentInset.top, collectionView.contentSize.height + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
        collectionView.setContentOffset(CGPoint(x: 0.0, y: min(maxY, max(-collectionView.adjustedContentInset.top, y))), animated: false)
        self.updateWidgetWindow(force: true)
    }

    @objc private func benchmarkPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, self.benchmark == nil else { return }
        let presentationData = self.presentationData
        let alert = textAlertController(context: self.context, title: "Scroll benchmark", text: "Scrolls a test grid of widgets by itself and measures every frame, then shows the numbers and posts them to the server. Keep the phone still and do not touch the screen.\n\nQuick: 9 runs, about 3 minutes. Full: 37 runs, about 12 minutes.", actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .genericAction, title: "Full", action: { [weak self] in
                self?.startBenchmark(matrix: "full")
            }),
            TextAlertAction(type: .defaultAction, title: "Quick", action: { [weak self] in
                self?.startBenchmark(matrix: "quick")
            })
        ], actionLayout: .vertical)
        self.present(alert, in: .window(.root))
    }

    /// Starts the scroll benchmark (the long press, or the debug remote's `apps do=scrollbench`).
    @discardableResult
    public func startBenchmark(matrix: String) -> Bool {
        guard self.benchmark == nil, self.collectionView != nil else { return false }
        let benchmark = RelayScrollBenchmark(tab: self, manager: self.manager, matrix: matrix)
        self.benchmark = benchmark
        benchmark.onFinish = { [weak self] in
            self?.benchmark = nil
        }
        benchmark.start()
        return true
    }

    func benchApply(items: [RelayAppsGridItem]?, glass: RelayTileGlass) {
        self.benchItems = items
        self.glass = glass
        self.items = self.currentItems()
        self.gridLayout.items = self.items
        self.collectionView?.reloadData()
        self.collectionView?.layoutIfNeeded()
        self.lastWindowOffset = .nan
        self.debugScroll(to: -10000.0)
        self.updateWidgetWindow(force: true)
    }

    func benchWindowUpdate() {
        self.updateWidgetWindow()
    }
    #endif
}

extension RelayAppsTabController: UICollectionViewDataSource, UICollectionViewDelegate {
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
        self.prewarm(self.items[indexPath.item])
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard indexPath.item < self.items.count else { return }
        let item = self.items[indexPath.item]
        switch item {
        case .browser:
            self.openBrowser()
        case .app:
            self.open(item, path: nil)
        case let .widget(app, widget, _):
            self.open(item, path: self.manager.layout.widget(app, widget)?.open)
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        self.updateWidgetWindow()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        self.prewarmed = nil
        self.manager.widgets.scrollingChanged(true)
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            self.manager.widgets.scrollingChanged(false)
            self.updateWidgetWindow(force: true)
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        self.manager.widgets.scrollingChanged(false)
        self.updateWidgetWindow(force: true)
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        self.manager.widgets.scrollingChanged(false)
        self.updateWidgetWindow(force: true)
    }
}
