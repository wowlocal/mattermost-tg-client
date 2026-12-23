import Foundation
import UIKit
import WebKit

/// What the Apps drawer asks of its host (Relay: `RelayAppsDrawerRelayHost`).
@MainActor
public protocol RelayAppsDrawerHost: RelayAppsUIHost {
    /// Push the app screen for `appView` (its morph set: pushed without the navigation's slide).
    func relayAppsDrawerPresent(_ appView: RelayAppView, animated: Bool)
    /// The Browser tile: the in-app browser (the drawer closes).
    func relayAppsDrawerOpenBrowser()
    /// The drawer is gone (closed, or removed under an app that went full screen).
    func relayAppsDrawerDidClose(_ drawer: RelayAppsDrawerView)
    func relayAppsDrawerMenu(_ drawer: RelayAppsDrawerView, visible: Bool)
}

public extension RelayAppsDrawerHost {
    func relayAppsDrawerMenu(_ drawer: RelayAppsDrawerView, visible: Bool) {}
}

/// The Apps drawer (docs/relay-apps-drawer.md): a sheet over the current screen, opened by a tap on the round Apps
/// button on phones. Half height shows Suggested (the first 8 icons of the Apps tab's composed order) and the top 2
/// widgets; a pull (or any upward drag on the content) grows it to full height with search, every app and every widget.
/// The list is the tab's, taken once when the drawer opens and frozen while it is open. Widgets are pictures, except
/// interactive ones, which get a live page of the drawer's own once the sheet settles (`RelayAppsDrawerLiveWidgets`):
/// their controls work here as on the tab.
///
/// One pan drives the sheet: the collection view's own (and the header's). Below the top detent every drag moves the
/// sheet and the list stays at its top; at the top detent the list scrolls, and a downward drag that reaches the list's
/// top hands over to the sheet within the same gesture. Momentum never moves the sheet; a downward release from full
/// never skips half (`RelayAppsDrawerDetents`).
@MainActor
public final class RelayAppsDrawerView: UIView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UIGestureRecognizerDelegate, UITextFieldDelegate {
    public enum Phase: String {
        case opening
        case open
        case closing
        case closed
    }

    private enum DragMode {
        case none
        case sheet
        case scroll
    }

    static let headerHeight: CGFloat = 97.0
    /// The header at full height without a search field (16 apps or fewer): the handle and the title only.
    static let compactHeaderHeight: CGFloat = 55.0
    static let iconRowHeight: CGFloat = 92.0
    static let sectionHeaderHeight: CGFloat = 34.0

    public weak var host: RelayAppsDrawerHost?
    public let manager: RelayAppsManager
    let relevance: RelayAppsRelevance
    private var widgetMenuVisible = false
    private var pendingWidgetLayout = false
    public let pictures: RelayAppsDrawerPictures
    private var theme: RelayAppsTheme
    /// The tab's list when the drawer opened (frozen).
    public private(set) var items: [RelayAppsDrawerItem]
    public private(set) var sections: RelayAppsDrawerSections
    /// The search field shows at full height (more than 16 visible apps).
    public let searchable: Bool
    public private(set) var query = ""
    public private(set) var phase: Phase = .closed
    public private(set) var detent: RelayAppsDrawerDetents.Detent = .closed
    private var detents: RelayAppsDrawerDetents?
    private var sheetY: CGFloat = 0.0
    private var keyboardHeight: CGFloat = 0.0
    private var validSize: CGSize?

    private let dim = UIView()
    /// The backdrop's blur (RelayAppsDrawerBackdrop: a plain Gaussian, no tint).
    private let blur = RelayAppsDrawerBackdrop.makeBlur()
    /// The sheet's top hairline (its edge over a white list in the light theme).
    private let hairline = CAShapeLayer()
    private let sheet = UIView()
    private let gradient = CAGradientLayer()
    private let header = RelayAppsDrawerHeaderView()
    private let handle = UIView()
    private let titleLabel = UILabel()
    private let hintLabel = UILabel()
    private let searchField = UITextField()
    private let emptyLabel = UILabel()
    private let layout = RelayAppsDrawerLayout()
    private let collectionView: UICollectionView
    private var headerPan: UIPanGestureRecognizer?

    private var dragMode: DragMode = .none
    private var lastTranslation: CGFloat = 0.0
    private var card: RelayAppCardPresenter?
    /// The drawer fades away under an app's morph (`fadeOutForMorph`).
    private var fadingForMorph = false
    /// A full-screen open's morph carries the drawer's picture; the drawer goes at the plate's first frame.
    private var morphBackdropPending = false
    private var animator: UIViewPropertyAnimator?
    /// The detent the last settled position was (the "from" of a release).
    private var settledDetent: RelayAppsDrawerDetents.Detent = .closed
    /// DEBUG: what the last tap did.
    public private(set) var lastAction: [String: Any] = [:]
    /// Interactive widgets' live pages (their tiles take the taps once a page shows).
    private let live: RelayAppsDrawerLiveWidgets
    /// Where a live page loads until its tile adopts it (in the window, so it runs; invisible, no touches).
    private let liveHolder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
    /// The interactive widget touched last while it showed its picture: it gets a page first (as the tab's
    /// `promote`), so its next touch reaches its controls even past the cap.
    private var livePromoted: RelayWidgetHost.Key?
    /// Each app's head and data etag as the pictures were last judged against: a change while the drawer is up (a push
    /// with the drawer open, or under an app opened from it) renders that app's widgets again.
    private var appStates: [String: String] = [:]
    private var appsObserver: Int?

    public init(manager: RelayAppsManager, theme: RelayAppsTheme) {
        self.manager = manager
        self.relevance = RelayAppsRelevance.relevance(for: manager)
        self.pictures = RelayAppsDrawerPictures(manager: manager)
        self.theme = theme
        self.items = RelayAppsDrawerModel.items(manager: manager, relevance: self.relevance)
        self.sections = RelayAppsDrawerModel.sections(self.items, query: nil)
        self.searchable = self.sections.searchable
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: self.layout)
        self.live = RelayAppsDrawerLiveWidgets(manager: manager)
        super.init(frame: .zero)
        self.liveHolder.clipsToBounds = true
        self.liveHolder.isUserInteractionEnabled = false
        self.liveHolder.accessibilityElementsHidden = true
        self.liveHolder.alpha = 0.01
        self.addSubview(self.liveHolder)
        self.live.onShown = { [weak self] key in
            self?.liveShown(key)
        }
        self.live.onOpen = { [weak self] key, path in
            self?.liveAskedToOpen(key, path: path)
        }
        self.live.onLink = { [weak self] key, url in
            RelayAppsLinks.open(url, app: key.app, manager: self?.manager, host: self?.host)
        }
        self.pictures.tileSize = { [weak self] key in
            return self?.portraitTileSize(key.size) ?? .zero
        }
        self.accessibilityViewIsModal = true
        self.accessibilityIdentifier = "relay-apps-drawer"

        self.dim.backgroundColor = UIColor.black
        self.dim.alpha = 0.0
        self.dim.isAccessibilityElement = false
        self.dim.accessibilityElementsHidden = true
        self.dim.accessibilityViewIsModal = false
        self.blur.accessibilityElementsHidden = true
        self.dim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.dimTapped)))
        self.blur.isUserInteractionEnabled = false
        self.addSubview(self.blur)
        self.addSubview(self.dim)

        self.sheet.layer.cornerRadius = 30.0
        self.sheet.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        self.sheet.clipsToBounds = true
        self.sheet.layer.insertSublayer(self.gradient, at: 0)
        self.hairline.fillColor = nil
        self.hairline.lineWidth = 0.5
        self.hairline.strokeColor = RelayAppsDrawerBackdrop.hairlineColor(dark: theme.isDark).cgColor
        self.sheet.layer.addSublayer(self.hairline)
        self.addSubview(self.sheet)

        self.handle.layer.cornerRadius = 2.5
        self.handle.isUserInteractionEnabled = false
        self.header.addSubview(self.handle)
        self.titleLabel.text = RelayAppsStrings.current.apps
        self.titleLabel.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.titleLabel.textAlignment = .center
        self.header.addSubview(self.titleLabel)
        self.hintLabel.font = .systemFont(ofSize: 12.0)
        self.hintLabel.textAlignment = .center
        self.header.addSubview(self.hintLabel)
        self.searchField.font = .systemFont(ofSize: 15.0)
        self.searchField.layer.cornerRadius = 12.0
        self.searchField.leftView = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 12.0, height: 1.0))
        self.searchField.leftViewMode = .always
        self.searchField.clearButtonMode = .whileEditing
        self.searchField.returnKeyType = .search
        self.searchField.autocorrectionType = .no
        self.searchField.delegate = self
        self.searchField.alpha = 0.0
        self.searchField.isHidden = true
        self.searchField.addTarget(self, action: #selector(self.searchChanged), for: .editingChanged)
        self.searchField.accessibilityIdentifier = "relay-apps-drawer-search"
        self.header.addSubview(self.searchField)
        self.header.drawer = self
        self.sheet.addSubview(self.header)
        let headerPan = UIPanGestureRecognizer(target: self, action: #selector(self.headerPanned(_:)))
        self.header.addGestureRecognizer(headerPan)
        self.headerPan = headerPan

        self.layout.sections = { [weak self] in
            return self?.layoutSections() ?? []
        }
        self.collectionView.backgroundColor = .clear
        self.collectionView.alwaysBounceVertical = true
        self.collectionView.contentInsetAdjustmentBehavior = .never
        self.collectionView.keyboardDismissMode = .interactive
        self.collectionView.dataSource = self
        self.collectionView.delegate = self
        self.collectionView.register(RelayAppsDrawerIconCell.self, forCellWithReuseIdentifier: "icon")
        self.collectionView.register(RelayAppsDrawerWidgetCell.self, forCellWithReuseIdentifier: "widget")
        self.collectionView.register(RelayAppsDrawerSectionHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "header")
        self.collectionView.panGestureRecognizer.addTarget(self, action: #selector(self.contentPanned(_:)))
        self.sheet.addSubview(self.collectionView)

        self.emptyLabel.font = .systemFont(ofSize: 15.0)
        self.emptyLabel.textAlignment = .center
        self.emptyLabel.numberOfLines = 0
        self.sheet.addSubview(self.emptyLabel)

        self.pictures.onPicture = { [weak self] key, image in
            self?.pictureArrived(key, image)
        }
        self.pictures.isLive = { [weak self] key in
            return self?.live.entry(key) != nil
        }
        self.appStates = RelayAppsDrawerView.appStates(manager)
        self.appsObserver = manager.addObserver { [weak self] in
            self?.appsChanged()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(self.keyboardChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.keyboardChanged(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        self.applyTheme()
        self.updateTexts()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public func setTheme(_ theme: RelayAppsTheme) {
        self.theme = theme
        self.applyTheme()
        self.live.setTheme(theme.widgetTheme)
        self.collectionView.reloadData()
    }

    private var textColor: UIColor {
        return self.theme.isDark ? .white : self.theme.primaryText
    }

    private var secondaryColor: UIColor {
        return self.theme.isDark ? UIColor(white: 1.0, alpha: 0.55) : self.theme.secondaryText
    }

    private func applyTheme() {
        // The mock's frosted gradient; a light variant for the light theme.
        if self.theme.isDark {
            // Effectively opaque (0.96 let an avatar under the header ghost through, +4.5 luma; Fable).
            self.gradient.colors = [UIColor(red: 48 / 255, green: 62 / 255, blue: 78 / 255, alpha: 0.995).cgColor, UIColor(red: 32 / 255, green: 30 / 255, blue: 52 / 255, alpha: 0.995).cgColor]
            self.handle.backgroundColor = UIColor(white: 1.0, alpha: 0.35)
            self.searchField.backgroundColor = UIColor(white: 1.0, alpha: 0.1)
        } else {
            self.gradient.colors = [UIColor(red: 246 / 255, green: 247 / 255, blue: 251 / 255, alpha: 0.995).cgColor, UIColor(red: 232 / 255, green: 234 / 255, blue: 243 / 255, alpha: 0.995).cgColor]
            self.handle.backgroundColor = UIColor(white: 0.0, alpha: 0.2)
            self.searchField.backgroundColor = UIColor(white: 0.0, alpha: 0.06)
        }
        RelayAppsDrawerBackdrop.configure(self.blur)
        self.setDim(self.dimLevel)
        self.hairline.strokeColor = RelayAppsDrawerBackdrop.hairlineColor(dark: self.theme.isDark).cgColor
        self.titleLabel.textColor = self.textColor
        self.hintLabel.textColor = self.secondaryColor
        self.emptyLabel.textColor = self.secondaryColor
        self.searchField.textColor = self.textColor
        self.searchField.tintColor = self.theme.accent
        self.searchField.attributedPlaceholder = NSAttributedString(string: RelayAppsStrings.current.searchApps(self.sections.appCount), attributes: [.foregroundColor: self.secondaryColor])
        self.searchField.keyboardAppearance = self.theme.isDark ? .dark : .light
    }

    private func updateTexts() {
        let all = RelayAppsDrawerModel.sections(self.items, query: nil)
        self.hintLabel.text = all.hint ?? ""
        self.searchField.attributedPlaceholder = NSAttributedString(string: RelayAppsStrings.current.searchApps(all.appCount), attributes: [.foregroundColor: self.secondaryColor])
        if self.sections.empty {
            self.emptyLabel.text = self.query.isEmpty ? RelayAppsStrings.current.noAppsYet : RelayAppsStrings.current.nothingMatches(self.query)
        } else {
            self.emptyLabel.text = nil
        }
    }

    // MARK: Layout

    private var dimLevel: CGFloat = 0.0

    public override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        self.dim.frame = self.bounds
        self.blur.frame = self.bounds
        guard size.width > 0.0, size.height > 0.0 else {
            return
        }
        if self.validSize != size {
            self.validSize = size
            self.layout.invalidateLayout()
            self.updateDetents()
            if let detents = self.detents, self.detent != .closed, !detents.detents.contains(self.detent) {
                // Landscape keeps full only (and back: the detent the sheet opens at).
                self.detent = detents.initial
                self.settledDetent = detents.initial
                self.updateSearchVisibility(animated: false)
            }
            if self.phase == .open || self.phase == .opening, self.animator == nil {
                self.sheetY = self.detents?.y(self.detent) ?? size.height
            }
        }
        self.layoutSheet()
    }

    /// The window's safe area: the drawer's own view sits in a controller outside the controller hierarchy, whose
    /// safe area UIKit leaves at zero.
    var safeInsets: UIEdgeInsets {
        return self.window?.safeAreaInsets ?? self.safeAreaInsets
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        self.validSize = nil
        self.setNeedsLayout()
        // An app opened from the drawer does not wait for the web stack to start.
        if self.window != nil {
            self.manager.warmProcess.hold("drawer")
        } else {
            self.manager.warmProcess.release("drawer")
        }
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        // The detents depend on the safe area (full = its top + 8): computed again with the real one.
        self.validSize = nil
        self.setNeedsLayout()
    }

    /// DEBUG: the debug remote's overrides (`nav do=drawer-debug`): Reduce Motion and a compact height (landscape)
    /// without the system settings or a rotation. nil: the system's.
    public static var debugReduceMotion: Bool?
    public static var debugCompactHeight: Bool?

    private var isCompactHeight: Bool {
        return RelayAppsDrawerView.debugCompactHeight ?? (self.traitCollection.verticalSizeClass == .compact)
    }

    private var reduceMotion: Bool {
        return RelayAppsDrawerView.debugReduceMotion ?? UIAccessibility.isReduceMotionEnabled
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // UIKit may rebuild a visual effect's filters on a trait change: the plain Gaussian again.
        RelayAppsDrawerBackdrop.configure(self.blur)
        if previousTraitCollection?.verticalSizeClass != self.traitCollection.verticalSizeClass {
            // Landscape and back: the detents change (compact height: full only).
            self.validSize = nil
            self.setNeedsLayout()
        }
    }

    /// The detents for this size: half through the top widgets (the content's own height), clamped.
    private func updateDetents() {
        let size = self.bounds.size
        let safe = self.safeInsets
        self.collectionView.frame = CGRect(x: 0.0, y: RelayAppsDrawerView.headerHeight, width: size.width, height: max(1.0, size.height - RelayAppsDrawerView.headerHeight))
        self.collectionView.layoutIfNeeded()
        let all = RelayAppsDrawerModel.sections(self.items, query: nil)
        var contentHalf: CGFloat?
        let lastSection = all.topWidgets.isEmpty ? 0 : 1
        let lastCount = lastSection == 1 ? all.topWidgets.count : all.suggested.count
        // Half shows the content through the first widget row (a band of the tab's rows: an L whole, two S side by
        // side), the top widgets at their own sizes; a second top widget in a row of its own is below, a scroll away.
        let bottom = (0 ..< lastCount).compactMap { self.layout.layoutAttributesForItem(at: IndexPath(item: $0, section: lastSection))?.frame.maxY }.max()
        let firstRow = lastSection == 1 ? (self.layout.firstBandBottom.count > 1 ? self.layout.firstBandBottom[1] : nil) ?? bottom : bottom
        var allContent: CGFloat?
        if self.query.isEmpty, lastCount > 0, let firstRow, let bottom {
            contentHalf = RelayAppsDrawerView.headerHeight + firstRow + 16.0
            allContent = RelayAppsDrawerView.headerHeight + bottom + 16.0
        } else if all.empty {
            contentHalf = RelayAppsDrawerView.headerHeight + 120.0
            allContent = contentHalf
        }
        // One detent only when everything really fits at half: on a short phone (or a large text size) eight icons and
        // two widgets overflow the cap, and then the full detent stays so the rest can be pulled up.
        let fits = allContent.map { $0 + safe.bottom <= size.height * RelayAppsDrawerDetents.halfRange.upperBound } ?? false
        if all.singleDetent, fits {
            contentHalf = allContent
        }
        self.detents = RelayAppsDrawerDetents(height: size.height, safeTop: safe.top, safeBottom: safe.bottom, contentHalf: contentHalf, compactHeight: self.isCompactHeight, singleDetent: all.singleDetent && fits)
    }

    private func layoutSheet() {
        let size = self.bounds.size
        guard let detents = self.detents else {
            return
        }
        let top = detents.fullY ?? detents.halfY ?? 0.0
        let sheetHeight = size.height - top
        self.sheet.frame = CGRect(x: 0.0, y: self.sheetY, width: size.width, height: max(sheetHeight, size.height - self.sheetY))
        self.gradient.frame = self.sheet.bounds
        self.hairline.frame = self.sheet.bounds
        self.hairline.path = RelayAppsDrawerBackdrop.hairlinePath(width: size.width, cornerRadius: self.sheet.layer.cornerRadius)
        let width = size.width
        let headerHeight = self.currentHeaderHeight
        self.header.frame = CGRect(x: 0.0, y: 0.0, width: width, height: headerHeight)
        self.handle.frame = CGRect(x: floor((width - 40.0) / 2.0), y: 8.0, width: 40.0, height: 5.0)
        self.titleLabel.frame = CGRect(x: 16.0, y: 21.0, width: width - 32.0, height: 24.0)
        // The list's own inset (section headers and tiles start at 20 pt).
        self.hintLabel.frame = CGRect(x: 20.0, y: 51.0, width: width - 40.0, height: 38.0)
        self.searchField.frame = CGRect(x: 20.0, y: 51.0, width: width - 40.0, height: 38.0)
        let listHeight = self.sheet.bounds.height - headerHeight
        self.collectionView.frame = CGRect(x: 0.0, y: headerHeight, width: width, height: max(1.0, listHeight))
        self.updateListFade()
        // The part of the list below the screen's edge (at half) counts as covered.
        let hidden = max(0.0, self.sheet.frame.maxY - size.height)
        let bottom = max(self.safeInsets.bottom, self.keyboardHeight) + hidden + 16.0
        if self.collectionView.contentInset.bottom != bottom {
            self.collectionView.contentInset.bottom = bottom
            self.collectionView.verticalScrollIndicatorInsets.bottom = bottom
        }
        self.emptyLabel.frame = CGRect(x: 24.0, y: headerHeight + 24.0, width: width - 48.0, height: 80.0)
        let level = max(0.0, min(1.0, (size.height - self.sheetY) / max(1.0, size.height - (detents.halfY ?? detents.fullY ?? 0.0))))
        self.setDim(level)
    }

    /// `level`: 0 closed … 1 at half (and above), following the sheet (RelayAppsDrawerBackdrop's values).
    private func setDim(_ level: CGFloat) {
        self.dimLevel = level
        self.dim.alpha = RelayAppsDrawerBackdrop.dimAlpha(dark: self.theme.isDark, level: level)
        self.blur.alpha = RelayAppsDrawerBackdrop.blurAlpha(level: level)
    }

    // MARK: Opening and closing

    /// The drawer is in its container: it rises to its first detent (half; full on a landscape phone).
    /// False when it cannot lay out (no detents): the host tears it down instead of leaving an invisible drawer.
    @discardableResult
    public func open(animated: Bool) -> Bool {
        self.layoutIfNeeded()
        guard let detents = self.detents else {
            return false
        }
        self.phase = .opening
        self.sheetY = self.bounds.height
        self.layoutSheet()
        self.move(to: detents.initial, velocity: 0.0, animated: animated)
        UIAccessibility.post(notification: .screenChanged, argument: self.header)
        return true
    }

    /// Closes (animated: slides down; Reduce Motion: fades).
    public func close(animated: Bool) {
        guard self.phase != .closing, self.phase != .closed else {
            return
        }
        self.move(to: .closed, velocity: 0.0, animated: animated)
    }

    /// Gone at once (an app went full screen over it, a push it did not start).
    public func removeNow() {
        guard self.phase != .closed else {
            return
        }
        self.animator?.stopAnimation(true)
        self.animator = nil
        self.finishClose()
    }

    private func finishClose() {
        self.phase = .closed
        self.detent = .closed
        self.pictures.cancel()
        if let appsObserver = self.appsObserver {
            self.manager.removeObserver(appsObserver)
            self.appsObserver = nil
        }
        self.live.tearDownAll()
        self.card?.collapseNow()
        self.card = nil
        self.endEditing(true)
        self.removeFromSuperview()
        self.host?.relayAppsDrawerDidClose(self)
    }

    /// Each move (and a drag that catches the sheet) bumps it: a finish of an older move does nothing (Reduce Motion's
    /// two-step crossfade finished after a newer move had started).
    private var moveGeneration = 0

    private func move(to target: RelayAppsDrawerDetents.Detent, velocity: CGFloat, animated: Bool) {
        guard let detents = self.detents else {
            return
        }
        self.moveGeneration += 1
        let generation = self.moveGeneration
        let wasFull = self.detent == .full
        if target == .closed {
            self.phase = .closing
        }
        self.detent = target
        if target == .full {
            // The list may move up into the hint's line with the sheet (no search field): the hint goes at once.
            self.hintLabel.alpha = 0.0
        }
        if wasFull && target != .full {
            // Leaving full: the search goes (resigned and cleared).
            self.searchField.resignFirstResponder()
            if !self.query.isEmpty {
                self.searchField.text = ""
                self.setQuery("")
            }
        }
        let y = detents.y(target)
        self.animator?.stopAnimation(true)
        self.animator = nil
        let finish: () -> Void = { [weak self] in
            guard let self, generation == self.moveGeneration else { return }
            self.animator = nil
            if target == .closed {
                self.finishClose()
            } else {
                self.phase = .open
                self.settledDetent = target
                self.updateSearchVisibility(animated: true)
                self.refreshPictures()
                self.updateLivePages()
                self.header.accessibilityValue = target == .full ? RelayAppsStrings.current.fullHeight : RelayAppsStrings.current.halfHeight
            }
        }
        guard animated else {
            self.sheetY = y
            self.layoutSheet()
            self.updateSearchVisibility(animated: false)
            finish()
            return
        }
        if self.reduceMotion {
            // A crossfade, no slide.
            let animator = UIViewPropertyAnimator(duration: 0.18, curve: .easeOut) {
                self.sheet.alpha = 0.0
                if target == .closed {
                    self.setDim(0.0)
                }
            }
            animator.addCompletion { [weak self] _ in
                guard let self else { return }
                self.sheetY = y
                self.layoutSheet()
                if target == .closed {
                    finish()
                    return
                }
                UIView.animate(withDuration: 0.18, animations: {
                    self.sheet.alpha = 1.0
                }, completion: { _ in
                    finish()
                })
            }
            self.animator = animator
            animator.startAnimation()
            return
        }
        let distance = max(1.0, abs(y - self.sheetY))
        let initial = CGVector(dx: 0.0, dy: min(30.0, abs(velocity) / distance))
        let animator = UIViewPropertyAnimator(duration: 0.4, timingParameters: UISpringTimingParameters(dampingRatio: target == .closed ? 1.0 : 0.88, initialVelocity: initial))
        RelayHighFrameRate.hold(for: 0.45)
        animator.addAnimations {
            self.sheetY = y
            self.layoutSheet()
        }
        animator.addCompletion { _ in
            finish()
        }
        self.animator = animator
        animator.startAnimation()
    }

    /// At full height without search the hint's line goes too: the list starts right under the title.
    private var currentHeaderHeight: CGFloat {
        return (self.detent == .full && !self.searchable) ? RelayAppsDrawerView.compactHeaderHeight : RelayAppsDrawerView.headerHeight
    }

    private func updateSearchVisibility(animated: Bool) {
        let full = self.detent == .full && self.searchable
        let wasHeight = self.header.frame.height
        if wasHeight > self.currentHeaderHeight {
            // The list moves up into the hint's line: the hint goes at once, not over the list's first header.
            self.hintLabel.alpha = 0.0
        }
        if wasHeight != self.currentHeaderHeight {
            if animated {
                UIView.animate(withDuration: 0.2) {
                    self.layoutSheet()
                }
            } else {
                self.layoutSheet()
            }
        }
        if full {
            self.searchField.isHidden = false
        }
        // Hidden from VoiceOver at once when leaving full (it fades out visually).
        self.searchField.accessibilityElementsHidden = !full
        let apply = {
            self.searchField.alpha = full ? 1.0 : 0.0
            self.hintLabel.alpha = self.detent == .full ? 0.0 : 1.0
        }
        if animated {
            UIView.animate(withDuration: 0.2, animations: apply, completion: { _ in
                self.searchField.isHidden = !full
            })
        } else {
            apply()
            self.searchField.isHidden = !full
        }
    }

    @objc private func dimTapped() {
        guard self.card == nil else { return }
        self.close(animated: true)
    }

    public override func accessibilityPerformEscape() -> Bool {
        if let card = self.card, card.isUp {
            card.collapse()
        } else {
            self.close(animated: true)
        }
        return true
    }

    /// The detent for the debug remote and VoiceOver's adjust.
    public func setDetent(_ target: RelayAppsDrawerDetents.Detent, animated: Bool) -> Bool {
        guard let detents = self.detents, target == .closed || detents.detents.contains(target) else {
            return false
        }
        self.move(to: target, velocity: 0.0, animated: animated)
        return true
    }

    fileprivate func accessibilityStep(up: Bool) {
        guard let detents = self.detents else { return }
        if up {
            if detents.fullY != nil, self.detent != .full {
                self.move(to: .full, velocity: 0.0, animated: true)
            }
        } else if self.detent == .full, detents.halfY != nil {
            self.move(to: .half, velocity: 0.0, animated: true)
        } else {
            self.close(animated: true)
        }
    }

    // MARK: Dragging

    private var topY: CGFloat {
        guard let detents = self.detents else { return 0.0 }
        return detents.fullY ?? detents.halfY ?? 0.0
    }

    private var listTop: CGFloat {
        return -self.collectionView.adjustedContentInset.top
    }

    @objc private func headerPanned(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            self.beginSheetDrag()
            self.lastTranslation = recognizer.translation(in: self).y
        case .changed:
            let translation = recognizer.translation(in: self).y
            self.dragSheet(by: translation - self.lastTranslation)
            self.lastTranslation = translation
        case .ended, .cancelled, .failed:
            self.endSheetDrag(velocity: recognizer.state == .ended ? recognizer.velocity(in: self).y : 0.0)
        default:
            break
        }
    }

    @objc private func contentPanned(_ recognizer: UIPanGestureRecognizer) {
        guard self.card == nil, self.phase == .open || self.phase == .opening || self.dragMode != .none else {
            return
        }
        switch recognizer.state {
        case .began:
            self.lastTranslation = recognizer.translation(in: self).y
            if self.sheetY > self.topY + 0.5 {
                // Below the top detent: any drag on the content moves the sheet; the list stays at its top.
                self.beginSheetDrag()
            } else {
                self.dragMode = .scroll
            }
        case .changed:
            let translation = recognizer.translation(in: self).y
            let delta = translation - self.lastTranslation
            self.lastTranslation = translation
            switch self.dragMode {
            case .sheet:
                self.collectionView.contentOffset.y = self.listTop
                self.dragSheet(by: delta)
            case .scroll:
                // The list is at its top and the finger goes down: the sheet takes over, in this gesture only.
                if delta > 0.0, self.collectionView.contentOffset.y <= self.listTop + 0.5 {
                    self.beginSheetDrag()
                    self.collectionView.contentOffset.y = self.listTop
                    self.dragSheet(by: delta)
                }
            case .none:
                break
            }
        case .ended, .cancelled, .failed:
            if self.dragMode == .sheet {
                self.collectionView.contentOffset.y = self.listTop
                self.endSheetDrag(velocity: recognizer.state == .ended ? recognizer.velocity(in: self).y : 0.0)
            }
            self.dragMode = .none
        default:
            break
        }
    }

    private func beginSheetDrag() {
        guard self.card == nil else { return }
        self.moveGeneration += 1
        // A Reduce Motion crossfade caught half way.
        self.sheet.alpha = 1.0
        if let animator = self.animator {
            // Caught mid-flight: the sheet stays where it is drawn.
            if let presentation = self.sheet.layer.presentation() {
                self.sheetY = presentation.frame.minY
            }
            animator.stopAnimation(true)
            self.animator = nil
            self.layoutSheet()
        }
        self.dragMode = .sheet
        self.rawY = self.sheetY
        self.phase = .open
    }

    /// The finger moved by `delta`: the raw position follows it, the drawn one rubber-bands above the top detent.
    private var rawY: CGFloat = 0.0

    private func dragSheet(by delta: CGFloat) {
        guard let detents = self.detents else { return }
        self.rawY += delta
        self.sheetY = min(self.bounds.height, detents.rubber(self.rawY))
        self.layoutSheet()
    }

    private func endSheetDrag(velocity: CGFloat) {
        guard let detents = self.detents else { return }
        let from: RelayAppsDrawerDetents.Detent = self.settledDetent == .closed ? detents.initial : self.settledDetent
        let target = detents.target(from: from, y: self.sheetY, velocity: velocity)
        self.dragMode = .none
        self.move(to: target, velocity: velocity, animated: true)
    }

    public func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // The sheet's drag: no momentum for the list (and never for the sheet).
        if self.dragMode == .sheet || self.sheetY > self.topY + 0.5 {
            targetContentOffset.pointee = CGPoint(x: 0.0, y: self.listTop)
        }
    }

    /// The list fades out under the header (a row scrolled away showed its descenders cut at the header's edge). The
    /// mask is in the scroll view's bounds, so it follows the offset.
    private let listFade = CAGradientLayer()

    private func updateListFade() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bounds = self.collectionView.bounds
        guard self.collectionView.contentOffset.y > self.listTop + 0.5 else {
            // At the top nothing is under the header: no fade over the first section's title.
            if self.collectionView.layer.mask != nil {
                self.collectionView.layer.mask = nil
            }
            CATransaction.commit()
            return
        }
        let fade: CGFloat = 14.0
        self.listFade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor]
        self.listFade.locations = [0.0, NSNumber(value: Double(fade / max(1.0, bounds.height))), 1.0]
        self.listFade.frame = bounds
        if self.collectionView.layer.mask !== self.listFade {
            self.collectionView.layer.mask = self.listFade
        }
        CATransaction.commit()
    }

    /// The list came to rest (full height): the interactive widgets now on screen get the live pages first, so the
    /// button a person scrolled to works at the first tap. Before, pages went to the first four in the drawer's order,
    /// and a widget further down showed its picture: the first tap on its button only made its page (QA 2026-12-14:
    /// «Добавить в корзину» did nothing until tapped again).
    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if scrollView === self.collectionView, self.phase == .open, self.card == nil, self.visibleWebTileLacksPage() {
            self.updateLivePages()
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate, scrollView === self.collectionView, self.phase == .open, self.card == nil, self.visibleWebTileLacksPage() {
            self.updateLivePages()
        }
    }

    /// A web widget on screen still shows its picture (no churn of pages when every one it shows has its page
    /// already). Any web widget, not only interactive ones: every web tile on screen is live, up to
    /// `RelayAppsDrawerLiveWidgets.maxOnScreen` (a clock scrolled into view must not stand still either).
    private func visibleWebTileLacksPage() -> Bool {
        for cell in self.collectionView.visibleCells {
            guard let cell = cell as? RelayAppsDrawerWidgetCell, let key = cell.key, self.live.entry(key) == nil,
                  let spec = self.manager.layout.widget(key.app, key.widget), !self.manager.usesNativeWidget(app: key.app, spec: spec) else {
                continue
            }
            return true
        }
        return false
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView === self.collectionView {
            self.updateListFade()
        }
        // Below the top detent the list never moves (any drag is the sheet's).
        if self.sheetY > self.topY + 0.5, scrollView.contentOffset.y != self.listTop, scrollView.isDragging || scrollView.isDecelerating {
            scrollView.contentOffset.y = self.listTop
        }
    }

    // MARK: Search

    @objc private func searchChanged() {
        self.setQuery(self.searchField.text ?? "")
    }

    private func setQuery(_ query: String) {
        self.query = query
        self.sections = RelayAppsDrawerModel.sections(self.items, query: query)
        self.updateTexts()
        self.collectionView.reloadData()
        self.collectionView.contentOffset.y = self.listTop
        if self.phase == .open {
            // The widgets a search lists (or lists no more) get or lose their pages now, not at the next settle.
            self.updateLivePages()
        }
    }

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    /// Debug remote: types `query` (the drawer goes full first).
    /// False when the drawer has no search field (16 apps or fewer).
    @discardableResult
    public func search(_ query: String) -> Bool {
        guard self.searchable else {
            return false
        }
        if self.detent != .full, self.detents?.fullY != nil {
            self.move(to: .full, velocity: 0.0, animated: false)
        }
        self.searchField.text = query
        self.setQuery(query)
        return true
    }

    @objc private func keyboardChanged(_ notification: Notification) {
        guard self.window != nil else { return }
        if notification.name == UIResponder.keyboardWillHideNotification {
            self.keyboardHeight = 0.0
        } else if let end = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
            let local = self.convert(end, from: nil)
            self.keyboardHeight = max(0.0, self.bounds.height - local.minY)
        }
        self.layoutSheet()
    }

    // MARK: The list

    /// Sections: 0 Suggested (icons), 1 top widgets, 2 All apps (icons), 3 More widgets.
    private func itemsIn(_ section: Int) -> [RelayAppsDrawerItem] {
        switch section {
        case 0:
            return self.sections.suggested
        case 1:
            return self.sections.topWidgets
        case 2:
            return self.sections.allApps
        default:
            return self.sections.moreWidgets
        }
    }

    private func title(of section: Int) -> String? {
        let items = self.itemsIn(section)
        guard !items.isEmpty else { return nil }
        if !self.query.isEmpty {
            return section == 2 ? RelayAppsStrings.current.appsCount(items.count) : (section == 3 ? RelayAppsStrings.current.widgetsCount(items.count) : nil)
        }
        switch section {
        case 0:
            return RelayAppsStrings.current.suggested
        case 2:
            // The remainder after Suggested ("All apps · 11" over three icons read as a miscount).
            return self.sections.suggested.isEmpty ? RelayAppsStrings.current.allApps(self.sections.appCount) : RelayAppsStrings.current.moreApps(items.count)
        case 3:
            return RelayAppsStrings.current.moreWidgets
        default:
            return nil
        }
    }

    public func numberOfSections(in collectionView: UICollectionView) -> Int {
        return 4
    }

    public func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return self.itemsIn(section).count
    }

    /// The tab's tile of `size` on this device in portrait (where the pictures are rendered and stored: the tab's own
    /// files, so the drawer shows what the tab shows).
    private func portraitTileSize(_ size: RelayWidgetSize) -> CGSize {
        let screen = self.window?.screen.bounds ?? UIScreen.main.bounds
        let width = max(100.0, min(screen.width, screen.height) - RelayAppsGridMetrics.gutter * 2.0)
        return RelayAppsGridMetrics(width: width).glassSize(size)
    }

    /// The layout's sections: icons, or widgets from one packing of all the widgets in layout order, on their own,
    /// with the tab's packer and metrics (no holes where the tab has icons; the tab's sizes): Top its first whole
    /// bands, More widgets the rest (RelayAppsDrawerLayout stacks each section's bands).
    private func layoutSections() -> [RelayAppsDrawerLayout.Section] {
        let width = self.collectionView.bounds.width
        // Layout order (the sections keep it within each; a band's later widget can sit beside an earlier one).
        let shown = Set((self.sections.topWidgets + self.sections.moreWidgets).map(\.key))
        let all = self.items.filter { !$0.isIcon && shown.contains($0.key) }
        var tiles: [String: RelayAppsDrawerLayout.Tile] = [:]
        for (index, tile) in RelayAppsDrawerLayout.packed(all.map(\.widgetSize), width: width).enumerated() {
            tiles[all[index].key] = tile
        }
        return (0 ..< 4).map { section in
            let items = self.itemsIn(section)
            let header = self.title(of: section) == nil ? 0.0 : RelayAppsDrawerView.sectionHeaderHeight
            if section == 1 || section == 3 {
                // Every widget is in the packing (a search lists none); one alone is packed by itself.
                let missing = items.filter { tiles[$0.key] == nil }
                let alone = RelayAppsDrawerLayout.packed(missing.map(\.widgetSize), width: width)
                var next = 0
                return RelayAppsDrawerLayout.Section(header: header, icons: 0, widgets: items.map { item in
                    if let tile = tiles[item.key] {
                        return tile
                    }
                    defer { next += 1 }
                    return alone[next]
                })
            }
            return RelayAppsDrawerLayout.Section(header: header, icons: items.count, widgets: nil)
        }
    }

    public func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let view = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "header", for: indexPath)
        (view as? RelayAppsDrawerSectionHeader)?.set(title: self.title(of: indexPath.section)?.uppercased() ?? "", color: self.secondaryColor)
        view.accessibilityIdentifier = "relay-apps-drawer-section-\(indexPath.section)"
        return view
    }

    public func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let item = self.itemsIn(indexPath.section)[indexPath.item]
        if item.isIcon {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "icon", for: indexPath) as! RelayAppsDrawerIconCell
            var badge: String?
            var image: UIImage?
            if case let .app(id) = item.gridItem, let app = self.manager.app(id) {
                image = RelayAppIcon.image(app, size: 60.0)
                badge = self.manager.badge(id)
            } else {
                image = RelayAppsDrawerIconCell.browserImage(dark: self.theme.isDark)
            }
            cell.set(image: image, name: item.name, badge: badge, color: self.textColor)
            cell.accessibilityIdentifier = "relay-apps-drawer-\(item.key)"
            return cell
        }
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "widget", for: indexPath) as! RelayAppsDrawerWidgetCell
        var picture: UIImage?
        var placeholder: UIImage?
        if let gridItem = item.gridItem, let key = self.pictures.key(for: gridItem) {
            picture = self.pictures.picture(key).image
            cell.key = key
            if picture == nil {
                // Its own size has no picture yet: another size's, fit (never cropped), M, then L, then S; its own
                // replaces it when it arrives.
                for size in [RelayWidgetSize.m, .l, .s] where size != key.size {
                    if let other = self.pictures.picture(RelayWidgetHost.Key(app: key.app, widget: key.widget, size: size)).image {
                        picture = other
                        break
                    }
                }
            }
        }
        if picture == nil, case let .widget(app, _, _) = item.gridItem, let summary = self.manager.app(app) {
            placeholder = RelayAppIcon.image(summary, size: 44.0)
        }
        cell.menuProvider = { [weak self, weak cell] in
            guard let self, let cell, self.phase == .open, self.card == nil, !self.widgetMenuVisible,
                  let key = cell.key, let app = self.manager.app(key.app),
                  let spec = self.manager.layout.widget(key.app, key.widget) else { return nil }
            return self.widgetMenu(app: app, spec: spec, size: cell.widgetSize)
        }
        cell.onMenu = { [weak self] shown in
            guard let self else { return }
            self.widgetMenuVisible = shown
            self.accessibilityViewIsModal = !shown
            self.host?.relayAppsDrawerMenu(self, visible: shown)
            if shown {
                self.searchField.resignFirstResponder()
            } else if self.pendingWidgetLayout {
                self.widgetMenuChanged()
            }
        }
        cell.widgetSize = item.widgetSize
        cell.set(picture: picture, placeholder: placeholder, label: RelayAppsStrings.current.widgetLabel(item.name, app: item.app.flatMap { self.manager.app($0)?.name } ?? item.app ?? ""), caption: item.name, captionColor: self.textColor, isDark: self.theme.isDark)
        cell.accessibilityIdentifier = "relay-apps-drawer-\(item.key)"
        self.attachLive(cell)
        return cell
    }

    private func pictureArrived(_ key: RelayWidgetHost.Key, _ image: UIImage) {
        for cell in self.collectionView.visibleCells {
            if let cell = cell as? RelayAppsDrawerWidgetCell, cell.key == key {
                cell.set(picture: image, placeholder: nil, label: cell.accessibilityLabel ?? "", caption: nil, captionColor: self.textColor, isDark: self.theme.isDark)
            }
        }
    }

    static func appStates(_ manager: RelayAppsManager) -> [String: String] {
        return Dictionary(manager.apps.map { ($0.id, "\($0.head ?? "")|\($0.dataEtag ?? "")") }, uniquingKeysWith: { a, _ in a })
    }

    /// A new head or new data of an app whose widgets the drawer shows: their pictures render again (the older picture
    /// shows until the new one arrives).
    private func appsChanged() {
        guard self.phase != .closed else {
            return
        }
        let states = RelayAppsDrawerView.appStates(self.manager)
        let changed = states.keys.filter { states[$0] != self.appStates[$0] && self.appStates[$0] != nil }
        self.appStates = states
        guard !changed.isEmpty else {
            return
        }
        for app in changed {
            self.pictures.appChanged(app)
        }
        self.appChangeCount += 1
        if self.phase == .open {
            self.refreshPictures()
        }
    }

    /// DEBUG: how many head or data changes the open drawer re-rendered for.
    private var appChangeCount = 0

    /// After the sheet settles: the shown widgets whose picture is missing or old render again, one at a time.
    private func refreshPictures() {
        let shown = self.detent == .full ? self.sections.topWidgets + self.sections.moreWidgets : self.sections.topWidgets
        // Each at its own size class, at the portrait grid's tile for it (the tab's own slot and files): never the
        // landscape geometry, never another size's picture squeezed into this one.
        let keys = shown.compactMap { $0.gridItem.flatMap { self.pictures.key(for: $0) } }
        self.pictures.refresh(keys, frameFor: { [weak self] key in
            return self?.portraitTileSize(key.size) ?? .zero
        })
    }

    // MARK: Interactive widgets (live pages)

    /// After the sheet settles: the interactive web widgets it shows (Top at half; More widgets too at full) get
    /// their pages, the first `RelayAppsDrawerLiveWidgets.maxLive`; the others' pages go.
    private func updateLivePages() {
        let shown = self.detent == .full ? self.sections.topWidgets + self.sections.moreWidgets : self.sections.topWidgets
        var specs: [RelayWidgetHost.Key: RelayWidgetSpec] = [:]
        let candidates = shown.compactMap { item -> RelayAppsDrawerLiveWidgets.Candidate? in
            guard case let .widget(app, widget, _)? = item.gridItem, let gridItem = item.gridItem, let key = self.pictures.key(for: gridItem), let spec = self.manager.layout.widget(app, widget) else {
                return nil
            }
            specs[key] = spec
            return RelayAppsDrawerLiveWidgets.Candidate(key: key, interactive: spec.interactive, web: !self.manager.usesNativeWidget(app: app, spec: spec))
        }
        // On-screen tiles first (then the drawer's order): the pages follow the person's scroll.
        let visibleRect = CGRect(origin: self.collectionView.contentOffset, size: self.collectionView.bounds.size)
        var onScreen = Set<RelayWidgetHost.Key>()
        for cell in self.collectionView.visibleCells {
            if let cell = cell as? RelayAppsDrawerWidgetCell, let key = cell.key, cell.frame.intersects(visibleRect) {
                onScreen.insert(key)
            }
        }
        // Every web tile on screen is live (time moves in it), up to `maxOnScreen`; at least `maxLive` overall.
        let limit = RelayAppsDrawerLiveWidgets.limit(onScreen: onScreen.count)
        let keys = RelayAppsDrawerLiveWidgets.liveKeys(candidates, promoted: self.livePromoted, onScreen: onScreen, limit: limit)
        self.live.update(keys.compactMap { key in specs[key].map { (key: key, spec: $0, size: self.portraitTileSize(key.size)) } }, holder: self.liveHolder)
        for cell in self.collectionView.visibleCells {
            if let cell = cell as? RelayAppsDrawerWidgetCell {
                self.attachLive(cell)
            }
        }
    }

    /// The cell's live page (adopted, shown once ready and settled), or none (a page it had goes back to the holder).
    private func attachLive(_ cell: RelayAppsDrawerWidgetCell, animated: Bool = false) {
        guard let key = cell.key, let entry = self.live.entry(key) else {
            if let webView = cell.releaseLive() {
                self.liveHolder.addSubview(webView)
            }
            return
        }
        if let webView = cell.liveWebView, webView !== entry.page.webView, let released = cell.releaseLive() {
            self.liveHolder.addSubview(released)
        }
        cell.adoptLive(entry.page.webView)
        cell.showLive(entry.shown, animated: animated)
    }

    private func liveShown(_ key: RelayWidgetHost.Key) {
        for cell in self.collectionView.visibleCells {
            if let cell = cell as? RelayAppsDrawerWidgetCell, cell.key == key {
                self.attachLive(cell, animated: true)
            }
        }
    }

    /// A live widget asked to open its app (a tap outside its controls, a link, `relay.widget.open`): its card, as a
    /// tap on its picture opens it (the page itself declines for a widget that opens nothing).
    private func liveAskedToOpen(_ key: RelayWidgetHost.Key, path: String) {
        guard !self.widgetMenuVisible, self.card == nil, self.phase == .open, self.manager.hasPage(key.app), self.manager.layout.widget(key.app, key.widget)?.opensApp != false else {
            return
        }
        let cell = self.collectionView.visibleCells.first { ($0 as? RelayAppsDrawerWidgetCell)?.key == key } as? RelayAppsDrawerWidgetCell
        RelayAppsRecents.recents(for: self.manager).noteWidget(app: key.app, widget: key.widget)
        self.searchField.resignFirstResponder()
        self.openWidgetDestination(appId: key.app, path: path, source: cell, radius: RelayAppsGridMetrics.cornerRadius(cell?.widgetSize ?? key.size))
    }

    /// A tile whose live page takes the touches (an interactive widget's): its taps are the page's (the cell neither
    /// highlights nor opens the card). Any other live tile is the button its picture was: a tap opens its card.
    private func isLiveShown(_ indexPath: IndexPath) -> Bool {
        guard let cell = self.collectionView.cellForItem(at: indexPath) as? RelayAppsDrawerWidgetCell else {
            return false
        }
        return cell.liveTakesTouches
    }

    public func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        return !self.widgetMenuVisible && !self.isLiveShown(indexPath)
    }

    public func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        return !self.widgetMenuVisible && !self.isLiveShown(indexPath)
    }

    public func collectionView(_ collectionView: UICollectionView, didHighlightItemAt indexPath: IndexPath) {
        // An interactive widget still showing its picture (past the cap, or its page not made yet): its page now. This
        // touch is a picture's (its card, or nothing); the next one reaches its controls.
        let items = self.itemsIn(indexPath.section)
        guard self.phase == .open, indexPath.item < items.count, case let .widget(app, widget, _)? = items[indexPath.item].gridItem,
              let gridItem = items[indexPath.item].gridItem, let key = self.pictures.key(for: gridItem), self.live.entry(key) == nil,
              let spec = self.manager.layout.widget(app, widget), spec.interactive, !self.manager.usesNativeWidget(app: app, spec: spec) else {
            return
        }
        self.livePromoted = key
        self.updateLivePages()
    }

    /// DEBUG: JS in the drawer's live page of a widget (`widget:<app>/<widget>`).
    public func debugEvaluateWidget(key: String, code: String) async throws -> Any? {
        for section in 0 ..< 4 {
            if let item = self.itemsIn(section).first(where: { $0.key == key }), let gridItem = item.gridItem, let widgetKey = self.pictures.key(for: gridItem) {
                return try await self.live.evaluate(widgetKey, code: code)
            }
        }
        throw NSError(domain: "RelayAppsDrawerView", code: 1, userInfo: [NSLocalizedDescriptionKey: "no widget \(key) in the drawer"])
    }

    // MARK: Taps

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard !self.widgetMenuVisible, self.itemsIn(indexPath.section).indices.contains(indexPath.item) else { return }
        let item = self.itemsIn(indexPath.section)[indexPath.item]
        self.open(item, from: collectionView.cellForItem(at: indexPath))
    }

    /// An icon by its open mode (the card over the drawer, or full screen with the morph), a widget's card, the
    /// Browser (the drawer closes).
    private func open(_ item: RelayAppsDrawerItem, from cell: UICollectionViewCell?) {
        guard self.card == nil, self.phase == .open else { return }
        self.searchField.resignFirstResponder()
        switch item.gridItem {
        case .browser:
            self.lastAction = ["action": "browser"]
            self.host?.relayAppsDrawerOpenBrowser()
            self.removeNow()
        case let .app(id):
            guard self.manager.hasPage(id) else {
                // A widget-only app: nothing to open.
                self.manager.showAllWidgets(app: id)
                self.lastAction = ["action": "none", "app": id, "reason": "widget-only app"]
                return
            }
            RelayAppsRecents.recents(for: self.manager).noteApp(id)
            let source = (cell as? RelayAppsDrawerIconCell)?.iconView ?? cell
            if self.manager.openMode(id, icon: true) == .expand {
                self.openCard(appId: id, path: nil, source: source, radius: 15.0)
            } else {
                self.openFullScreen(appId: id, path: nil, source: source, radius: 15.0)
            }
        case let .widget(app, widget, _):
            let spec = self.manager.layout.widget(app, widget)
            guard self.manager.hasPage(app), spec?.opensApp != false else {
                self.lastAction = ["action": "none", "widget": "\(app)/\(widget)", "reason": "the widget opens nothing"]
                return
            }
            RelayAppsRecents.recents(for: self.manager).noteWidget(app: app, widget: widget)
            self.openWidgetDestination(appId: app, path: spec?.open, source: cell, radius: RelayAppsGridMetrics.cornerRadius((cell as? RelayAppsDrawerWidgetCell)?.widgetSize ?? .s))
        case nil:
            break
        }
    }

    private func openCard(appId: String, path: String?, source: UIView?, radius: CGFloat) {
        let presenter = RelayAppCardPresenter.present(manager: self.manager, appId: appId, path: path, theme: self.theme, container: self, sourceView: source, sourcePicture: true, sourceCornerRadius: radius, sourceContent: { [weak source] in
            return RelayAppsDrawerView.flatPicture(source)
        }, lighterDim: true, layout: { [weak self] size in
            // Resting on the safe areas (the drawer covers the bars).
            let safe = self?.safeInsets ?? .zero
            return RelayAppsHostLayout(size: size, safeInsets: safe, top: safe.top, bottom: safe.bottom, topCornerRadius: 0.0, bottomCornerRadius: 0.0)
        }, uiHost: { [weak self] in
            return self?.host
        }, presentFullScreen: { [weak self] appView in
            guard let self else { return }
            // ⤢ in the card: the same app view full screen; the drawer goes when the app covers it.
            let previous = appView.morph?.onOpened
            appView.morph?.onOpened = { [weak self] in
                previous?()
                self?.removeNow()
            }
            self.host?.relayAppsDrawerPresent(appView, animated: appView.morph == nil)
            if appView.morph == nil {
                self.removeNow()
            } else {
                self.fadeOutForMorph()
            }
        })
        guard let presenter else {
            self.openFullScreen(appId: appId, path: path, source: source, radius: radius)
            return
        }
        self.lastAction = ["action": "card", "app": appId, "path": path ?? NSNull()]
        self.card = presenter
        self.pictures.paused = true
        self.manager.warmProcess.opened()
        self.setFrozen(true)

        presenter.onFinish = { [weak self] in
            guard let self else { return }
            self.card = nil
            self.pictures.paused = false
            self.setFrozen(false)
            // The app may have changed its storage: its tiles show it at once, as on the tab.
            self.live.appClosed(appId)
            self.pictures.appClosed(appId)
            if self.phase == .open {
                self.refreshPictures()
            }
        }
    }

    private func openFullScreen(appId: String, path: String?, source: UIView?, radius: CGFloat) {
        self.lastAction = ["action": "fullscreen", "app": appId, "path": path ?? NSNull()]
        // The app's first load does not share the machine with the drawer's picture renders.
        self.pictures.paused = true
        let appView = RelayAppView(manager: self.manager, appId: appId, path: path, theme: self.theme)
        guard let source, source.window != nil else {
            self.host?.relayAppsDrawerPresent(appView, animated: true)
            self.removeNow()
            return
        }
        let rect = source.convert(source.bounds, to: nil)
        let morph = RelayAppMorph(source: RelayAppMorph.Source(rect: rect, content: RelayAppsDrawerView.flatPicture(source), cornerRadius: radius, glass: false), target: { [weak source] in
            // The way back lands on the tile while the drawer is still there; after it, the app scales away.
            guard let source, source.window != nil else { return nil }
            return RelayAppMorph.Source(rect: source.convert(source.bounds, to: nil), content: RelayAppsDrawerView.flatPicture(source), cornerRadius: radius, glass: false)
        }, setTileHidden: { [weak self, weak source] hidden in
            if hidden, let self, self.morphBackdropPending {
                // The plate's first frame: the drawer's picture is under it in the app's view now (the morph's
                // backdrop); the real drawer goes in this same turn, so no frame has both.
                self.morphBackdropPending = false
                self.removeNow()
            } else if !hidden {
                source?.alpha = 1.0
            }
        })
        morph.onOpened = { [weak self] in
            // The app covers the drawer: it goes without an animation; back returns to the screen under it.
            self?.removeNow()
        }
        morph.waitsForLoad = 0.0
        // The drawer as a picture under the morph's plate (the plate grew under the fading drawer before: a seam at
        // the sheet's top edge, the drawer's labels over the plate, its tiles' glass dropping in one frame).
        if let backdrop = self.morphBackdrop() {
            morph.backdrop = backdrop.view
            morph.backdropFade = backdrop.fade
            morph.backdropRect = self.convert(self.bounds, to: nil)
            self.morphBackdropPending = true
            self.isUserInteractionEnabled = false
        }
        appView.morph = morph
        self.host?.relayAppsDrawerPresent(appView, animated: false)
        if !self.morphBackdropPending {
            self.fadeOutForMorph()
        } else {
            // Should the morph never start, the drawer still goes (as `fadeOutForMorph`'s fallback).
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 * max(1.0, RelayAppMorph.slowFactor)) { [weak self] in
                guard let self, self.phase != .closed, self.morphBackdropPending else { return }
                self.removeNow()
            }
        }
    }

    /// The app's morph runs in its screen, under the drawer: the drawer fades out as it starts (it went only when the
    /// app covered it, and the morph flew behind the sheet). It goes for good when the app is open (`onOpened`).
    private func fadeOutForMorph() {
        self.isUserInteractionEnabled = false
        // Over the morph's first 150 ms while it grows (a cut left the plate still for a moment; a later, slower fade
        // ghosted the drawer's tiles over the screen under it).
        // The blur fades by its own alpha (under a fading parent, this view's alpha, a visual effect dropped in one
        // frame and the drawer jumped to ~40 %; a new effect would bring the stock tint back: RelayAppsDrawerBackdrop).
        // The sheet and the dim fade, as one picture each.
        self.fadingForMorph = true
        self.sheet.layer.allowsGroupOpacity = true
        UIView.animate(withDuration: 0.15 * RelayAppMorph.slowFactor, delay: 0.0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.blur.alpha = 0.0
            self.dim.alpha = 0.0
            self.sheet.alpha = 0.0
        }
        // The morph's `onOpened` removes it; should that never come (the screen did not appear, the morph never
        // started), an invisible drawer would keep the Apps button's tap and VoiceOver's modal until a relaunch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 * max(1.0, RelayAppMorph.slowFactor)) { [weak self] in
            guard let self, self.phase != .closed, self.fadingForMorph else { return }
            self.removeNow()
        }
    }

    /// The drawer for the morph's backdrop: a live blur like its own (a snapshot of a visual effect comes out empty:
    /// the blur dropped in one frame), its dim, and a picture of the sheet; `fade` takes them away together.
    private func morphBackdrop() -> (view: UIView, fade: () -> Void)? {
        guard let sheet = self.sheet.snapshotView(afterScreenUpdates: false) else {
            return nil
        }
        let container = UIView(frame: self.bounds)
        // The drawer's own backdrop (the same factory): the morph never jumps to another blur.
        let blur = RelayAppsDrawerBackdrop.makeBlur()
        blur.frame = self.blur.frame
        blur.alpha = self.blur.alpha
        let dim = UIView(frame: self.dim.frame)
        dim.backgroundColor = self.dim.backgroundColor
        dim.alpha = self.dim.alpha
        sheet.frame = self.sheet.frame
        sheet.layer.allowsGroupOpacity = true
        for view in [blur, dim, sheet] as [UIView] {
            view.isUserInteractionEnabled = false
            container.addSubview(view)
        }
        return (container, {
            // The blur's alpha (its filter is fixed; a new effect would bring the stock tint back).
            blur.alpha = 0.0
            dim.alpha = 0.0
            sheet.alpha = 0.0
        })
    }

    /// A tile's or an icon's picture without its corners: the card and the morph clip it to their own shape at every
    /// frame (`RelayMorphPicture`); a snapshot of the rounded tile, scaled up, had corners larger than the card's.
    static func flatPicture(_ source: UIView?) -> UIView? {
        if let cell = source as? RelayAppsDrawerWidgetCell {
            return cell.flatPicture()
        }
        if let icon = source as? UIImageView, let cell = icon.superview?.superview as? RelayAppsDrawerIconCell {
            return cell.flatPicture()
        }
        return source?.snapshotView(afterScreenUpdates: false)
    }

    private func setFrozen(_ frozen: Bool) {
        self.collectionView.panGestureRecognizer.isEnabled = !frozen
        self.headerPan?.isEnabled = !frozen
        self.collectionView.accessibilityElementsHidden = frozen
        self.header.accessibilityElementsHidden = frozen
    }

    // MARK: Debug

    public enum DebugAccessibilityAction {
        case increment
        case decrement
        case close
        case escape
    }

    /// Debug remote: what VoiceOver's adjust, the Close action and the escape gesture do.
    public func debugAccessibility(_ action: DebugAccessibilityAction) {
        switch action {
        case .increment:
            self.header.accessibilityIncrement()
        case .decrement:
            self.header.accessibilityDecrement()
        case .close:
            for customAction in self.header.accessibilityCustomActions ?? [] where customAction.name == RelayAppsStrings.current.close {
                if let target = customAction.target as? NSObject {
                    _ = target.perform(customAction.selector)
                }
            }
        case .escape:
            _ = self.accessibilityPerformEscape()
        }
    }

    /// Debug remote: the detents again after an override changed (`nav do=drawer-debug`).
    public func debugRelayout() {
        self.validSize = nil
        self.setNeedsLayout()
        self.layoutIfNeeded()
    }

    /// Debug remote (`nav do=drawer-tap id=<key>`): a tap on the tile with that key, as a finger does.
    /// The card over the drawer goes back into its tile, as a tap on its dim does. False without a card.
    public func debugCollapseCard() -> Bool {
        guard let card = self.card else {
            return false
        }
        card.collapse()
        return true
    }

    public func debugTap(key: String) -> Bool {
        for section in 0 ..< 4 {
            if let index = self.itemsIn(section).firstIndex(where: { $0.key == key }) {
                let indexPath = IndexPath(item: index, section: section)
                self.collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
                self.collectionView.layoutIfNeeded()
                self.open(self.itemsIn(section)[index], from: self.collectionView.cellForItem(at: indexPath))
                return true
            }
        }
        return false
    }

    public func debugState() -> [String: Any] {
        #if DEBUG
        let cardState: [String: Any] = self.card?.debugState() ?? ["up": false]
        #else
        // RelayAppCardPresenter.debugState() exists only in Debug builds.
        let cardState: [String: Any] = ["up": self.card != nil]
        #endif
        var state: [String: Any] = [
            "phase": self.phase.rawValue,
            "detent": self.detent.rawValue,
            "sheetY": Double(self.sheetY),
            "query": self.query,
            "suggested": self.sections.suggested.map(\.key),
            "topWidgets": self.sections.topWidgets.map(\.key),
            "allApps": self.sections.allApps.map(\.key),
            "moreWidgets": self.sections.moreWidgets.map(\.key),
            "appCount": self.sections.appCount,
            "widgetCount": self.sections.widgetCount,
            "hint": self.hintLabel.text ?? "",
            "searchShown": !self.searchField.isHidden && self.searchField.alpha > 0.5,
            "searchable": self.searchable,
            "searchMinApps": RelayAppsDrawerModel.searchMinApps,
            "empty": self.sections.empty,
            "reduceMotion": self.reduceMotion,
            "compactHeight": self.isCompactHeight,
            "accessibility": ["modal": self.accessibilityViewIsModal, "label": self.header.accessibilityLabel ?? "", "value": self.header.accessibilityValue ?? "", "adjustable": self.header.accessibilityTraits.contains(.adjustable), "actions": (self.header.accessibilityCustomActions ?? []).map(\.name)] as [String: Any],
            "picturesRefreshed": self.pictures.refreshed,
            "appChanges": self.appChangeCount,
            "picturesLog": self.pictures.log,
            "pictureRejections": RelayAppsDrawerPictures.rejectionCount,
            "pictureCaptureCounts": RelayAppsDrawerPictures.captureCounts,
            "pictureRetries": RelayAppsDrawerPictures.retries,
            "pictureFallbackMs": RelayAppsDrawerPictures.fallbackMs,
            "pictureRejectionLog": RelayAppsDrawerPictures.rejectionLog,
            "lastAction": self.lastAction,
            "liveWidgets": self.live.entries.values.map { ["key": $0.key.description, "ready": $0.ready, "shown": $0.shown] as [String: Any] },
            "liveLog": self.live.log,
            "card": cardState,
            "backdrop": RelayAppsDrawerBackdrop.describe(self.blur).merging(["dim": Double(self.dim.alpha)], uniquingKeysWith: { _, new in new }),
        ]
        if let detents = self.detents {
            state["detents"] = ["full": detents.fullY.map { Double($0) } ?? NSNull(), "half": detents.halfY.map { Double($0) } ?? NSNull(), "closed": Double(detents.height)] as [String: Any]
        }
        if let window = self.window {
            let sheet = self.sheet.convert(self.sheet.bounds, to: window)
            state["sheetFrame"] = [sheet.minX, sheet.minY, sheet.width, sheet.height].map { Double($0) }
            let header = self.header.convert(self.header.bounds, to: window)
            state["headerFrame"] = [header.minX, header.minY, header.width, header.height].map { Double($0) }
            var tiles: [[String: Any]] = []
            for indexPath in self.collectionView.indexPathsForVisibleItems.sorted() {
                guard let cell = self.collectionView.cellForItem(at: indexPath) else { continue }
                let item = self.itemsIn(indexPath.section)[indexPath.item]
                let frame = cell.convert(cell.bounds, to: window)
                guard frame.intersects(window.bounds) else { continue }
                var tile: [String: Any] = ["key": item.key, "name": item.name, "frame": [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) }]
                if let widget = cell as? RelayAppsDrawerWidgetCell {
                    tile["picture"] = widget.hasPicture
                    tile["size"] = widget.widgetSize.rawValue
                    let pictureSize = widget.pictureSize
                    tile["pictureW"] = Double(pictureSize.width)
                    tile["pictureH"] = Double(pictureSize.height)
                    tile["pictureFit"] = widget.pictureFit
                    if let key = widget.key {
                        tile["pictureStale"] = self.pictures.picture(key).stale
                    }
                    if let key = widget.key, let entry = self.live.entry(key) {
                        tile["live"] = true
                        tile["liveReady"] = entry.shown && widget.liveShown
                        if let webView = widget.liveWebView, webView.superview != nil {
                            let live = webView.convert(webView.bounds, to: window)
                            tile["liveFrame"] = [live.minX, live.minY, live.width, live.height].map { Double($0) }
                        }
                    } else {
                        tile["live"] = false
                    }
                }
                tiles.append(tile)
            }
            state["tiles"] = tiles
        }
        return state
    }
}

/// The header: the handle, the title, the hint or the search field; for VoiceOver the sheet itself (its height as
/// the value, adjustable; Close).
final class RelayAppsDrawerHeaderView: UIView {
    weak var drawer: RelayAppsDrawerView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isAccessibilityElement = true
        self.accessibilityIdentifier = "relay-apps-drawer-header"
        self.accessibilityLabel = RelayAppsStrings.current.apps
        self.accessibilityHint = RelayAppsStrings.current.changeHeightHint
        self.accessibilityTraits = .adjustable
        self.accessibilityValue = RelayAppsStrings.current.halfHeight
        self.accessibilityCustomActions = [UIAccessibilityCustomAction(name: RelayAppsStrings.current.close, target: self, selector: #selector(self.closeAction))]
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func accessibilityIncrement() {
        self.drawer?.accessibilityStep(up: true)
    }

    override func accessibilityDecrement() {
        self.drawer?.accessibilityStep(up: false)
    }

    @objc private func closeAction() -> Bool {
        self.drawer?.close(animated: true)
        return true
    }
}

final class RelayAppsDrawerSectionHeader: UICollectionReusableView {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.label.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.label.accessibilityTraits = .header
        self.addSubview(self.label)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func set(title: String, color: UIColor) {
        self.label.text = title
        self.label.textColor = color
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.label.frame = CGRect(x: 20.0, y: self.bounds.height - 24.0, width: self.bounds.width - 40.0, height: 18.0)
    }
}

final class RelayAppsDrawerIconCell: UICollectionViewCell {
    let iconView = UIImageView()
    private let nameLabel = UILabel()
    private let badgeLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.iconView.contentMode = .scaleAspectFit
        self.iconView.layer.cornerRadius = 15.0
        self.iconView.clipsToBounds = true
        self.contentView.addSubview(self.iconView)
        self.nameLabel.font = .systemFont(ofSize: 12.0)
        self.nameLabel.textAlignment = .center
        self.nameLabel.lineBreakMode = .byTruncatingTail
        self.contentView.addSubview(self.nameLabel)
        // The Apps tab's badge (RelayAppCell): green caps NEW, blue for anything else.
        self.badgeLabel.font = .systemFont(ofSize: 9.0, weight: .bold)
        self.badgeLabel.textColor = .white
        self.badgeLabel.textAlignment = .center
        self.badgeLabel.layer.cornerRadius = 8.0
        self.badgeLabel.clipsToBounds = true
        self.contentView.addSubview(self.badgeLabel)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    static func browserImage(dark: Bool) -> UIImage {
        let bounds = CGRect(x: 0.0, y: 0.0, width: 60.0, height: 60.0)
        return UIGraphicsImageRenderer(bounds: bounds).image { _ in
            UIColor(red: 123 / 255, green: 128 / 255, blue: 138 / 255, alpha: 1.0).setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: 15.0).fill()
            if let globe = UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 28.0, weight: .regular))?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                globe.draw(at: CGPoint(x: (60.0 - globe.size.width) / 2.0, y: (60.0 - globe.size.height) / 2.0))
            }
        }
    }

    /// The icon for the card and the morph: its colour filling their shape, the glyph at the icon's own size in the
    /// middle. The 60 pt image scaled to the card's width was pixelated, and its own corners left wedges of glass.
    func flatPicture() -> UIView {
        return RelayMorphPicture.iconField(color: self.iconView.image.flatMap(RelayAppsDrawerIconCell.fieldColor) ?? .systemGray, glyph: self.iconView.image, size: self.iconView.bounds.size)
    }

    /// The icon's background colour: one pixel inside its left edge, half way down.
    static func fieldColor(_ image: UIImage) -> UIColor? {
        guard let cg = image.cgImage, cg.width > 4, cg.height > 4,
              let pixel = cg.cropping(to: CGRect(x: max(1, cg.width / 12), y: cg.height / 2, width: 1, height: 1)) else {
            return nil
        }
        var data = [UInt8](repeating: 0, count: 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn, data[3] > 200 else {
            return nil
        }
        return UIColor(red: CGFloat(data[0]) / 255.0, green: CGFloat(data[1]) / 255.0, blue: CGFloat(data[2]) / 255.0, alpha: 1.0)
    }

    func set(image: UIImage?, name: String, badge: String?, color: UIColor) {
        self.iconView.image = image
        self.iconView.alpha = 1.0
        self.nameLabel.text = name
        self.nameLabel.textColor = color
        self.badgeLabel.text = badge.map { RelayAppsStrings.current.badge($0).uppercased() }
        self.badgeLabel.backgroundColor = badge == "New" ? UIColor.systemGreen : UIColor.systemBlue
        self.badgeLabel.isHidden = badge == nil
        self.accessibilityLabel = name
        self.accessibilityValue = badge.map(RelayAppsStrings.current.badge)
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.contentView.bounds.width
        self.iconView.frame = CGRect(x: floor((width - 60.0) / 2.0), y: 4.0, width: 60.0, height: 60.0)
        self.nameLabel.frame = CGRect(x: 2.0, y: 69.0, width: width - 4.0, height: 16.0)
        let badgeWidth = max(16.0, ceil(self.badgeLabel.sizeThatFits(CGSize(width: width, height: 16.0)).width) + 10.0)
        self.badgeLabel.frame = CGRect(x: self.iconView.frame.maxX - badgeWidth + 8.0, y: -2.0, width: badgeWidth, height: 16.0)
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: 0.12) {
                self.iconView.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
            }
        }
    }
}

final class RelayAppsDrawerWidgetCell: UICollectionViewCell {
    var menuProvider: (() -> UIMenu?)?
    var onMenu: ((Bool) -> Void)?
    private var menuTrigger: RelayMenuTrigger?

    var key: RelayWidgetHost.Key?
    /// The tile's size class (its corner radius; the tile's frame comes from the layout).
    var widgetSize: RelayWidgetSize = .s {
        didSet {
            self.setNeedsLayout()
        }
    }
    private let glass: RelayGlassSurface
    /// The picture fit to the tile's width, top-aligned (never centre-cropped: a picture of another shape loses only
    /// its bottom).
    private let pictureView = RelayFitWidthImageView()
    private let placeholderView = UIImageView()
    /// The widget's name under the placeholder (a lone icon in an empty tile said nothing).
    private let captionLabel = UILabel()
    private(set) var hasPicture = false
    /// An interactive widget's live page (`RelayAppsDrawerLiveWidgets`): over the glass, under the picture until it
    /// shows; then the picture goes and the page takes the touches.
    private let liveContainer = UIView()
    private(set) weak var liveWebView: WKWebView?
    private(set) var liveShown = false

    /// The picture's size in points (zero without one) and how it is drawn (exact, width, height, none).
    var pictureSize: CGSize {
        return self.pictureView.image?.size ?? .zero
    }

    var pictureFit: String {
        return self.pictureView.fitName
    }

    override init(frame: CGRect) {
        self.glass = RelayGlass.make()
        super.init(frame: frame)
        self.glass.isUserInteractionEnabled = false
        self.contentView.addSubview(self.glass)
        self.liveContainer.clipsToBounds = true
        self.liveContainer.layer.cornerCurve = .continuous
        self.liveContainer.isUserInteractionEnabled = false
        self.contentView.addSubview(self.liveContainer)
        self.pictureView.clipsToBounds = true
        self.pictureView.layer.cornerRadius = RelayAppsGridMetrics.cornerRadius(.s)
        self.pictureView.layer.cornerCurve = .continuous
        self.contentView.addSubview(self.pictureView)
        self.placeholderView.contentMode = .center
        self.contentView.addSubview(self.placeholderView)
        self.captionLabel.font = .systemFont(ofSize: 13.0, weight: .medium)
        self.captionLabel.textAlignment = .center
        self.captionLabel.lineBreakMode = .byTruncatingTail
        self.captionLabel.isAccessibilityElement = false
        self.contentView.addSubview(self.captionLabel)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        // A single recognizer on the cell covers its snapshot and any live web content.
        self.menuTrigger = RelayMenuTrigger(view: self, interactiveWidget: true, preview: { [weak self] in
            guard let self else { return nil }
            return (self.contentView, RelayAppsGridMetrics.cornerRadius(self.widgetSize))
        }, menu: { [weak self] in self?.menuProvider?() },
           shown: { [weak self] visible in
               guard let self else { return }
               self.liveContainer.isUserInteractionEnabled = !visible && self.liveTakesTouches
               self.onMenu?(visible)
           })
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        self.key = nil
        self.menuProvider = nil
    }

    func set(picture: UIImage?, placeholder: UIImage?, label: String, caption: String?, captionColor: UIColor, isDark: Bool) {
        self.pictureView.image = picture
        self.placeholderView.image = picture == nil ? placeholder : nil
        self.captionLabel.text = picture == nil ? caption : nil
        self.captionLabel.textColor = captionColor.withAlphaComponent(0.7)
        self.captionLabel.isHidden = picture != nil
        self.hasPicture = picture != nil
        self.accessibilityLabel = label
        self.glass.updateGlass(size: self.bounds.size, cornerRadius: RelayAppsGridMetrics.cornerRadius(self.widgetSize), isDark: isDark)
        self.applyLive()
        self.setNeedsLayout()
    }

    // MARK: Live page

    func adoptLive(_ webView: WKWebView) {
        if webView.superview !== self.liveContainer {
            webView.removeFromSuperview()
            self.liveContainer.addSubview(webView)
        }
        webView.frame = self.liveContainer.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.liveWebView = webView
    }

    /// The page leaves the tile (another tile's now, or gone); returned when this tile still had it.
    func releaseLive() -> WKWebView? {
        let webView = self.liveWebView.flatMap { $0.superview === self.liveContainer ? $0 : nil }
        webView?.removeFromSuperview()
        self.liveWebView = nil
        self.liveShown = false
        self.applyLive()
        return webView
    }

    func showLive(_ shown: Bool, animated: Bool) {
        let shown = shown && self.liveWebView?.superview === self.liveContainer
        guard shown != self.liveShown else { return }
        self.liveShown = shown
        if animated {
            UIView.transition(with: self.contentView, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction], animations: {
                self.applyLive()
            })
        } else {
            self.applyLive()
        }
    }

    /// The live page shows and is the tile's content for touch (an interactive widget's).
    var liveTakesTouches: Bool {
        return self.liveShown && (self.liveWebView?.isUserInteractionEnabled ?? false)
    }

    /// Live: the page shows and takes the touches; VoiceOver reaches its controls, as on the tab.
    private func applyLive() {
        let live = self.liveShown
        if live {
            // The page shows under a finger that pressed the picture: the press's shrink goes.
            self.contentView.transform = .identity
        }
        // A page that takes touches (an interactive widget's) is the tile's content for touch and VoiceOver; a page
        // that is only looked at (any other web widget's, shown live so time does not stand still in it) leaves both
        // to the tile, which opens the widget as its picture did.
        let takesTouches = self.liveTakesTouches
        self.liveContainer.isUserInteractionEnabled = takesTouches
        self.pictureView.alpha = live ? 0.0 : 1.0
        self.placeholderView.alpha = live ? 0.0 : 1.0
        self.captionLabel.alpha = live ? 0.0 : 1.0
        self.isAccessibilityElement = !takesTouches
        self.accessibilityTraits = takesTouches ? [] : .button
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.contentView.bounds
        self.glass.frame = bounds
        let radius = RelayAppsGridMetrics.cornerRadius(self.widgetSize)
        self.glass.updateGlass(size: bounds.size, cornerRadius: radius, isDark: self.traitCollection.userInterfaceStyle == .dark)
        self.pictureView.layer.cornerRadius = radius
        self.pictureView.frame = bounds
        self.liveContainer.layer.cornerRadius = radius
        self.liveContainer.frame = bounds
        self.placeholderView.frame = bounds
        self.captionLabel.frame = CGRect(x: 12.0, y: bounds.height - 34.0, width: bounds.width - 24.0, height: 20.0)
    }

    override var isHighlighted: Bool {
        didSet {
            // A live page takes its own touches (no press); a press that began on the picture still ends.
            guard !self.liveTakesTouches || !self.isHighlighted else { return }
            UIView.animate(withDuration: 0.12) {
                self.contentView.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.96, y: 0.96) : .identity
            }
        }
    }

    /// The picture without corners (a widget's picture is drawn for glass: the card's glass is behind it, as the
    /// tile's is), or the placeholder centred on nothing.
    func flatPicture() -> UIView {
        if let image = self.pictureView.image {
            return RelayMorphPicture.flat(image)
        }
        let view = UIView(frame: self.contentView.bounds)
        if let placeholder = self.placeholderView.image {
            let icon = UIImageView(image: placeholder)
            icon.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            icon.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
            view.addSubview(icon)
        }
        return view
    }
}

extension RelayAppsDrawerView: RelayWidgetMenuSource {
    var widgetMenuHost: RelayAppsUIHost? { self.host }
    func relevanceTitle(_ target: RelevanceTarget) -> String? { nil }
    func applyRelevanceNow() { self.widgetMenuChanged() }

    // Incoming updates keep the drawer order frozen. An explicit menu choice is the exception.
    func widgetMenuChanged() {
        self.pendingWidgetLayout = true
        guard !self.widgetMenuVisible, self.phase == .open, self.card == nil else { return }
        self.pendingWidgetLayout = false
        let offset = self.collectionView.contentOffset.y
        self.items = RelayAppsDrawerModel.items(manager: self.manager, relevance: self.relevance)
        self.setQuery(self.query)
        self.validSize = nil
        self.setNeedsLayout()
        self.layoutIfNeeded()
        self.collectionView.layoutIfNeeded()
        let bottom = self.collectionView.contentSize.height - self.collectionView.bounds.height + self.collectionView.adjustedContentInset.bottom
        self.collectionView.contentOffset.y = max(self.listTop, min(offset, bottom))
        self.updateLivePages()
        self.refreshPictures()
    }

    func opens(_ item: RelayAppsGridItem) -> Bool {
        guard case let .widget(app, widget, _) = item else { return false }
        return self.manager.hasPage(app) && self.manager.layout.widget(app, widget)?.opensApp != false
    }

    func openApp(_ app: String, from item: RelayAppsGridItem) {
        guard case let .widget(_, widget, _) = item else { return }
        self.openMenuCard(app, widget, path: nil)
    }

    func openWidget(app: String, widget: String, path: String) {
        self.openMenuCard(app, widget, path: path)
    }

    private func openWidgetDestination(appId: String, path: String?, source: UIView?, radius: CGFloat) {
        if self.manager.openMode(appId, icon: false) == .expand {
            self.openCard(appId: appId, path: path, source: source, radius: radius)
        } else {
            self.openFullScreen(appId: appId, path: path, source: source, radius: radius)
        }
    }

    private func openMenuCard(_ app: String, _ widget: String, path: String?) {
        guard self.phase == .open, self.card == nil, self.manager.hasPage(app) else { return }
        let cell = self.collectionView.visibleCells.compactMap { $0 as? RelayAppsDrawerWidgetCell }
            .first { $0.key?.app == app && $0.key?.widget == widget }
        RelayAppsRecents.recents(for: self.manager).noteWidget(app: app, widget: widget)
        self.openWidgetDestination(appId: app, path: path, source: cell, radius: RelayAppsGridMetrics.cornerRadius(cell?.widgetSize ?? .s))
    }
}
