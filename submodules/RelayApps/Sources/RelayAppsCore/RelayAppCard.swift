import Foundation
import UIKit

/// Where the expanded card rests (docs/relay-apps-layout.md, after the HybridGlassDemo's rich rect): as wide as the
/// grid (at most 560 pt, centred), its bottom 12 pt above the tab bar, its top at least 12 pt below the navigation
/// bar, its height the app's `card_height` or 72% of the space between the bars. A pure function of the host layout.
public enum RelayAppCardGeometry {
    public static let margin: CGFloat = 12.0
    public static let maxWidth: CGFloat = 560.0
    public static let cornerRadius: CGFloat = 28.0
    /// The default height: this share of the space between the bars.
    public static let defaultShare: CGFloat = 0.72

    /// `bounds`: the card container's; `top`/`bottom`: what the bars (and the keyboard) cover there; `sideInset`: the
    /// grid's; `cardHeight`: the manifest's.
    public static func restRect(bounds: CGRect, top: CGFloat, bottom: CGFloat, sideInset: CGFloat, cardHeight: Double?) -> CGRect {
        let minY = top + self.margin
        let maxY = bounds.height - bottom - self.margin
        let space = max(120.0, maxY - minY)
        if bounds.width >= 700.0 {
            // A wide window (iPad, the app on a Mac; docs/relay-apps-layout.md, "iPad"): centred, at most 640 pt
            // wide (560 below 1060) and 800 tall; centred vertically when there is room, else pinned as on a phone.
            // A narrow Stage Manager window gets the phone card.
            let width = min(bounds.width >= 1060.0 ? 640.0 : 560.0, bounds.width - sideInset * 2.0)
            let wanted = cardHeight.map { CGFloat($0) } ?? (space * self.defaultShare).rounded()
            let height = min(space, 800.0, max(min(200.0, space), wanted))
            let y = space >= 700.0 ? minY + floor((space - height) / 2.0) : maxY - height
            return CGRect(x: floor((bounds.width - width) / 2.0), y: y, width: width, height: height)
        }
        let width = max(100.0, min(self.maxWidth, bounds.width - sideInset * 2.0))
        let wanted = cardHeight.map { CGFloat($0) } ?? (space * self.defaultShare).rounded()
        let height = min(space, max(min(200.0, space), wanted))
        return CGRect(x: floor((bounds.width - width) / 2.0), y: max(min(minY, maxY - height), maxY - height), width: width, height: height)
    }
}

/// What the card asks of the Apps tab that expanded it.
@MainActor
protocol RelayAppCardOwner: AnyObject {
    /// The tile now (window coordinates and its picture), for the way back; nil when it is off screen.
    /// Item-based, not card-based: a full-screen morph that came from a card outlives the card.
    func cardTileTarget(_ item: RelayAppsGridItem) -> RelayAppMorph.Source?
    func cardSetTileHidden(_ item: RelayAppsGridItem, _ hidden: Bool)
    /// The card went (collapsed into the tile, or handed its app to the full screen).
    func cardDidFinish(_ card: RelayAppCardView)
    /// Full screen from the card: present `appView` with `morph` (the existing screen and its morph).
    func cardPresentFullScreen(_ card: RelayAppCardView, appView: RelayAppView, morph: RelayAppMorph?)
    func cardTheme() -> RelayAppsTheme
    /// Who opens the app's links, its bot's chat and its confirmations: every owner says, so a card shown somewhere new
    /// cannot lose them (HUB-029).
    var cardUIHost: RelayAppsUIHost? { get }
    /// A link of the app is about to open: what covers the card then is no reason to close it.
    func cardWillOpenLink()
}

/// The expanded card (docs/relay-apps-layout.md): a tile of the Apps tab grows in place into a card over the dimmed
/// tab, showing an ordinary `RelayAppView` (the app's page, its capsule with Full Screen) laid out at the card's size.
/// One `UIViewPropertyAnimator` moves the glass, the scale and mask of the app and the tile's picture; the dim follows
/// on the same clock. Only layer properties move: the app is laid out at the card's size before the first frame.
/// Tap outside, ✕ or a swipe down collapse it back into the tile's current rect; ⤢ hands the same app view (no
/// reload) to the full-screen screen with the existing morph, from the card's rect.
@MainActor
final class RelayAppCardView: UIView, RelayAppViewHost {
    enum State: String {
        /// Set up on the tile, waiting for the app's first load (the ready gate).
        case waiting
        case opening
        case open
        case closing
        /// Handed over (collapsed, or gone full screen).
        case closed
    }

    static let openDuration: TimeInterval = 0.40
    static let closeDuration: TimeInterval = 0.36
    /// DEBUG: slows the card down (`apps do=card-slow factor=`).
    static var slowFactor: Double = 1.0

    /// A spring with a little overshoot, like the demo's DivKit curve (it peaks at 1.01).
    static func openTiming() -> UITimingCurveProvider {
        return UISpringTimingParameters(dampingRatio: 0.82, initialVelocity: CGVector(dx: 0.0, dy: 0.0))
    }

    static func closeTiming() -> UITimingCurveProvider {
        return UICubicTimingParameters(controlPoint1: CGPoint(x: 0.2, y: 0.0), controlPoint2: CGPoint(x: 0.0, y: 1.0))
    }

    let appView: RelayAppView
    let item: RelayAppsGridItem
    private weak var owner: RelayAppCardOwner?
    private(set) var state: State = .waiting
    private let source: RelayAppMorph.Source
    private let cardHeight: Double?
    private let canGoFullScreen: Bool
    private let dim = UIView()
    private let holder = UIView()
    /// The grabber at the card's top (the swipe's band).
    private let grabber = UIView()
    /// The app's name on the controls' row (the band above the page held only the grabber and the controls).
    private let titleLabel = UILabel()
    /// The page starts under the controls' row (its safe area's top in the card).
    static let controlsRowHeight: CGFloat = 50.0
    /// The card's picture while its app goes full screen, until the morph's own picture is in place.
    private var handoffPicture: UIView?
    private let sideInset: CGFloat
    private let clipMask = RelayMorphMaskView()
    private var glass: RelayGlassSurface?
    /// The tile's picture, clipped to the glass's shape (`RelayMorphPicture`).
    private var picture: RelayMorphPicture?
    private var animator: UIViewPropertyAnimator?
    /// In this view's coordinates.
    private var sourceRect: CGRect = .zero
    private(set) var restRect: CGRect = .zero
    private var closeTarget: RelayAppMorph.Source?
    private var revealOnLoad = false
    private var hostLayout: RelayAppsHostLayout?
    private var keyboardTop: CGFloat?
    private var pan: UIPanGestureRecognizer?
    /// When the running close should have ended (`CACurrentMediaTime`); nil while the swipe scrubs it.
    private var closeDue: CFTimeInterval?
    let tappedAt = Date()
    /// ms since the tap: `start`, `first_load`, `open_done`, `close_start`, `close_done`, `fullscreen`.
    private(set) var marks: [String: Int] = [:]
    #if DEBUG
    static var lastMarks: [String: Int] = [:]
    static var lastProbe: [String: [String: Any]] = [:]
    private var probe: RelayCardFrameProbe?
    #endif

    init(appView: RelayAppView, item: RelayAppsGridItem, source: RelayAppMorph.Source, cardHeight: Double?, sideInset: CGFloat, canGoFullScreen: Bool, owner: RelayAppCardOwner) {
        self.appView = appView
        self.sideInset = sideInset
        self.item = item
        self.source = source
        self.cardHeight = cardHeight
        self.canGoFullScreen = canGoFullScreen
        self.owner = owner
        super.init(frame: .zero)
        self.accessibilityViewIsModal = true
        self.dim.backgroundColor = UIColor.black
        self.dim.alpha = 0.0
        self.dim.accessibilityLabel = RelayAppsStrings.current.close
        self.dim.accessibilityTraits = .button
        self.dim.isAccessibilityElement = true
        self.dim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.dimTapped)))
        self.underBlur.isUserInteractionEnabled = false
        self.addSubview(self.underBlur)
        self.addSubview(self.dim)
        self.holder.clipsToBounds = false
        self.holder.mask = self.clipMask
        self.holder.accessibilityIdentifier = "relay-app-card"
        // One picture when it fades (Relay's group opacity is off: the page's layers blended one by one).
        self.holder.layer.allowsGroupOpacity = true
        self.appView.layer.allowsGroupOpacity = true
        self.addSubview(self.holder)
        self.grabber.backgroundColor = UIColor(white: 0.5, alpha: 0.45)
        self.grabber.layer.cornerRadius = 2.5
        self.grabber.isUserInteractionEnabled = false
        self.grabber.isAccessibilityElement = false
        NotificationCenter.default.addObserver(self, selector: #selector(self.keyboardChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.keyboardChanged(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func mark(_ name: String) {
        if self.marks[name] == nil {
            self.marks[name] = Int(Date().timeIntervalSince(self.tappedAt) * 1000.0)
        }
    }

    private var isDark: Bool {
        return self.owner?.cardTheme().isDark ?? false
    }

    // MARK: Opening

    /// The card is in its container (laid out by `update(layout:)`): the first frame on the tile, then the open.
    func begin(layout: RelayAppsHostLayout) {
        self.hostLayout = layout
        let bounds = CGRect(origin: .zero, size: layout.size)
        self.frame = bounds
        self.restRect = self.computeRestRect(layout)
        self.sourceRect = self.convert(self.source.rect, from: nil)
        self.dim.frame = bounds
        self.underBlur.frame = bounds
        if self.source.glass {
            let glass = RelayGlass.make()
            glass.isUserInteractionEnabled = false
            self.insertSubview(glass, belowSubview: self.holder)
            self.glass = glass
        }
        // The app at the card's size before anything shows; its page is not told about the scale.
        self.appView.host = self
        self.holder.addSubview(self.appView)
        self.appView.attach()
        self.appView.cardFullScreen = { [weak self] in self?.goFullScreen() }
        self.appView.onCardLoad = { [weak self] in self?.appDidLoad() }
        self.appView.onLoadError = { [weak self] in self?.appLoadFailed() }
        self.appView.onRetryLoad = { [weak self] in
            // The page loads again: it shows when it has drawn (`appDidLoad`).
            self?.revealOnLoad = true
        }
        self.holder.addSubview(self.grabber)
        self.titleLabel.text = self.appView.manager.app(self.appView.appId)?.name
        self.titleLabel.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.titleLabel.textColor = self.isDark ? .white : .black
        self.titleLabel.lineBreakMode = .byTruncatingTail
        self.titleLabel.isAccessibilityElement = false
        // On the app's view: it shows and fades with the page (over the tile's picture it doubled the picture's text).
        self.appView.addSubview(self.titleLabel)
        // The swipe down (and up, to full screen) on the page's scroll view: WebKit's own touch handling comes first.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panned(_:)))
        pan.delegate = self
        self.appView.cardScrollView.addGestureRecognizer(pan)
        self.pan = pan
        self.layoutApp(size: self.restRect.size)
        self.appView.holdCardSafeArea(true)
        self.place(in: self.sourceRect, radius: self.source.cornerRadius)
        self.appView.alpha = 0.0
        if let content = self.source.content {
            let picture = RelayMorphPicture(content: content, shape: self.sourceRect, radius: self.source.cornerRadius, picture: self.sourceRect)
            self.addSubview(picture)
            self.picture = picture
        }
        self.owner?.cardSetTileHidden(self.item, true)
        self.mark("start")
        Task { @MainActor [weak self] in
            await self?.startWhenReady()
        }
    }

    private func computeRestRect(_ layout: RelayAppsHostLayout) -> CGRect {
        var bottom = layout.bottom
        if let keyboardTop = self.keyboardTop {
            bottom = max(bottom, layout.size.height - keyboardTop)
        }
        return RelayAppCardGeometry.restRect(bounds: CGRect(origin: .zero, size: layout.size), top: layout.top, bottom: bottom, sideInset: self.sideInset, cardHeight: self.cardHeight)
    }

    private func layoutApp(size: CGSize) {
        self.appView.frame = CGRect(origin: .zero, size: size)
        let hostLayout = RelayAppsHostLayout(size: size, safeInsets: .zero, top: 4.0, bottom: 0.0, topCornerRadius: RelayAppCardGeometry.cornerRadius, bottomCornerRadius: RelayAppCardGeometry.cornerRadius)
        self.appView.update(layout: hostLayout, setFrame: { $0.frame = $1 })
        self.appView.layoutIfNeeded()
        self.grabber.frame = CGRect(x: floor((size.width - 36.0) / 2.0), y: 6.0, width: 36.0, height: 5.0)
        // On the controls' row: the capsule is 88 × 34 at 12 pt from the right, 10 pt from the top.
        self.titleLabel.frame = CGRect(x: 20.0, y: 10.0, width: max(0.0, size.width - 20.0 - 88.0 - 24.0), height: 34.0)
    }

    /// The app (laid out at the card's size) scaled to `rect`'s width, its top-left on `rect`'s, the mask cut to `rect`;
    /// the glass on `rect`. Animatable.
    private func place(in rect: CGRect, radius: CGFloat) {
        let size = self.restRect.size
        let scale = max(0.01, rect.width / max(1.0, size.width))
        self.holder.bounds = CGRect(origin: .zero, size: size)
        self.holder.transform = CGAffineTransform(scaleX: scale, y: scale)
        self.holder.center = CGPoint(x: rect.minX + size.width * scale / 2.0, y: rect.minY + size.height * scale / 2.0)
        let maskSize = CGSize(width: size.width, height: rect.height / scale)
        self.clipMask.frame = CGRect(origin: .zero, size: maskSize)
        self.clipMask.update(size: maskSize, topRadius: radius / scale, bottomRadius: radius / scale)
        if let glass = self.glass {
            glass.frame = rect
            glass.updateGlass(size: rect.size, cornerRadius: radius, isDark: self.isDark)
        }
        // The picture keeps the glass's shape: one tile, no corner of the glass beside the picture's.
        self.picture?.setShape(rect, radius: radius)
    }

    /// The tile's picture at the card's width, at its top.
    private func pictureRect(from tile: CGRect, in card: CGRect) -> CGRect {
        let scale = card.width / max(1.0, tile.width)
        return CGRect(x: card.minX, y: card.minY, width: card.width, height: tile.height * scale)
    }

    /// The demo's dim (0.6 there over a busy feed); a little lighter over the soft Apps backdrop.
    private var dimAlpha: CGFloat {
        return (self.isDark ? 0.55 : 0.4) * self.dimScale
    }

    /// Navigation: a card over the Apps drawer dims less (the drawer already dims the screen under it).
    var dimScale: CGFloat = 1.0
    /// Navigation: a card over the Apps drawer also blurs it, so no edge of the sheet or of a tile under the light dim
    /// lines up with the card's (the sheet's corner beside the card's read as a double corner).
    var blursUnder = false
    private let underBlur = UIVisualEffectView(effect: nil)

    /// The dim (and the blur over the drawer) on or off; animatable.
    private func setDimmed(_ on: Bool) {
        self.dim.alpha = on ? self.dimAlpha : 0.0
        if self.blursUnder {
            self.underBlur.effect = on ? UIBlurEffect(style: self.isDark ? .systemUltraThinMaterialDark : .systemUltraThinMaterialLight) : nil
        }
    }

    private func startWhenReady() async {
        let started = Date()
        while self.appView.hasLoadedOnce == false, Date().timeIntervalSince(started) < RelayAppMorph.readyGate {
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        guard self.state == .waiting else {
            return
        }
        self.runOpen()
    }

    private func runOpen() {
        self.state = .opening
        let ready = self.appView.hasLoadedOnce
        if UIAccessibility.isReduceMotionEnabled {
            self.runOpenWithoutMotion(ready: ready)
            return
        }
        RelayHighFrameRate.hold(for: RelayAppCardView.openDuration * RelayAppCardView.slowFactor + 0.15)
        self.revealOnLoad = !ready
        let rest = self.restRect
        let tile = self.sourceRect
        // Not drawn yet: the picture rests under the title row and controls that come in over it (not under their text).
        let pictureEnd = self.pictureRect(from: tile, in: rest).offsetBy(dx: 0.0, dy: ready ? 0.0 : RelayAppCardView.controlsRowHeight)
        #if DEBUG
        self.probe = RelayCardFrameProbe(name: "open")
        #endif
        if !ready {
            self.appView.setPageVisible(false)
        }
        if !ready, let picture = self.picture {
            // The page has not drawn yet: its title row and controls come in with the card anyway, over the tile's
            // picture (now under the app's view), which goes when the page draws (`revealApp`). The card showed only
            // the enlarged picture for seconds.
            if let glass = self.glass {
                self.insertSubview(picture, aboveSubview: glass)
            } else {
                self.insertSubview(picture, belowSubview: self.holder)
            }
        }
        let animator = UIViewPropertyAnimator(duration: RelayAppCardView.openDuration * RelayAppCardView.slowFactor, timingParameters: RelayAppCardView.openTiming())
        animator.addAnimations {
            self.place(in: rest, radius: RelayAppCardGeometry.cornerRadius)
            self.setDimmed(true)
            self.picture?.setPicture(pictureEnd)
            // Never text over text: the picture goes first, the page comes as it does (at most 30 % of the page while
            // the picture is over 30 %).
            UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: [.allowUserInteraction]) {
                if ready {
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.2) {
                        self.picture?.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.15, relativeDuration: 0.25) {
                        self.appView.alpha = 1.0
                    }
                } else {
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.35) {
                        self.appView.alpha = 1.0
                    }
                }
            }
        }
        animator.addCompletion { [weak self] position in
            guard let self, position == .end else { return }
            self.finishOpen()
        }
        self.animator = animator
        animator.startAnimation()
    }

    /// Reduce Motion: the card fades in where it rests.
    private func runOpenWithoutMotion(ready: Bool) {
        self.revealOnLoad = !ready
        self.place(in: self.restRect, radius: RelayAppCardGeometry.cornerRadius)
        self.picture?.setPicture(self.pictureRect(from: self.sourceRect, in: self.restRect))
        self.holder.alpha = 0.0
        self.glass?.alpha = 0.0
        self.appView.alpha = ready ? 1.0 : 0.0
        let animator = UIViewPropertyAnimator(duration: 0.25, curve: .easeOut) {
            self.setDimmed(true)
            self.holder.alpha = 1.0
            self.glass?.alpha = 1.0
            if ready {
                self.picture?.alpha = 0.0
            }
        }
        animator.addCompletion { [weak self] _ in
            self?.finishOpen()
        }
        self.animator = animator
        animator.startAnimation()
    }

    /// A wide window: the card rests away from its tile, so the tile shows again (dimmed) under it rather than leave
    /// a hole in the grid; it hides again while the card flies back into it.
    private var restsAwayFromTile: Bool {
        return self.bounds.width >= 700.0 && RelayAppCardView.isTabletLike
    }

    /// An iPad, or the app on a Mac (a Plus/Max iPhone in landscape is regular too, but stays a phone here).
    static var isTabletLike: Bool {
        return UIDevice.current.userInterfaceIdiom == .pad || ProcessInfo.processInfo.isiOSAppOnMac
    }

    /// The page starts at its top in the card (a page laid out first at another size can come up scrolled, seen on
    /// the iPad's centred card); once more a moment later, for a page that settles after its first draw. Never while
    /// the person scrolls.
    private func scrollPageToTop(again: Bool = true) {
        let scroll = self.appView.cardScrollView
        let top = -scroll.adjustedContentInset.top
        // Either way: WebKit at times puts a page that loads after the card's safe area was set 50 pt down (offset -50,
        // its own inset for the title row), so the page sat a row lower in some opens than in others.
        if !scroll.isTracking, !scroll.isDragging, !scroll.isDecelerating, abs(scroll.contentOffset.y - top) > 0.5 {
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: top), animated: false)
        }
        if again {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.state == .open else { return }
                self.scrollPageToTop(again: false)
            }
        }
    }

    private func finishOpen() {
        self.animator = nil
        self.state = .open
        self.mark("open_done")
        self.scrollPageToTop()
        if self.restsAwayFromTile {
            self.owner?.cardSetTileHidden(self.item, false)
        }
        // A rotation or the keyboard during the open: the card moves to where it rests now.
        if let layout = self.hostLayout {
            let rest = self.computeRestRect(layout)
            if rest != self.restRect {
                self.restRect = rest
                UIView.animate(withDuration: 0.25) {
                    self.layoutApp(size: rest.size)
                    self.place(in: rest, radius: RelayAppCardGeometry.cornerRadius)
                }
            }
        }
        if !self.revealOnLoad {
            self.picture?.removeFromSuperview()
            self.picture = nil
        } else {
            // The tile's picture and its spinner stay until the page draws; a page that never loads gets the error with
            // Retry (after 4 s the empty page showed before: a blank glass card with only the title, 2026-12-06).
            DispatchQueue.main.asyncAfter(deadline: .now() + RelayAppView.loadErrorTimeout) { [weak self] in
                guard let self, self.revealOnLoad, self.state == .open, !self.appView.hasLoadedOnce else { return }
                self.appView.showLoadError()
            }
        }
        #if DEBUG
        self.endProbe("open")
        #endif
        // Esc (a hardware keyboard: iPad, Mac) needs the card in the responder chain; not on a phone, and never
        // taking the focus from a field of the page.
        if self.window != nil, RelayAppCardView.isTabletLike, !self.appView.isFirstResponderInside {
            self.becomeFirstResponder()
        }
        // The widget pages behind the dim rest (their snapshots show) while the card is up.
        self.appView.manager.widgets.tabWillLeaveWindow()
        UIAccessibility.post(notification: .screenChanged, argument: self.appView)
    }

    // Esc on a hardware keyboard (iPad, the app on a Mac) collapses the card.
    override var canBecomeFirstResponder: Bool {
        return self.state == .open || self.state == .opening
    }

    override var keyCommands: [UIKeyCommand]? {
        return [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(self.escapePressed))]
    }

    @objc private func escapePressed() {
        self.collapse()
    }

    override func accessibilityPerformEscape() -> Bool {
        self.collapse()
        return true
    }

    /// The app drew for the first time after the open started without it.
    func appDidLoad() {
        self.mark("first_load")
        if self.revealOnLoad, self.state == .opening || self.state == .open {
            self.revealApp()
        } else if self.state == .opening || self.state == .open {
            self.scrollPageToTop()
        }
    }

    /// The page failed or timed out: its error shows (in the app's view); the tile's picture goes.
    private func appLoadFailed() {
        self.revealOnLoad = false
        let picture = self.picture
        UIView.animate(withDuration: 0.2, animations: {
            picture?.alpha = 0.0
        }, completion: { [weak self] _ in
            guard let self, self.picture === picture else { return }
            self.picture?.removeFromSuperview()
            self.picture = nil
        })
    }

    private func revealApp() {
        self.revealOnLoad = false
        self.scrollPageToTop()
        let picture = self.picture
        // The picture goes first, then the page comes: never one's text over the other's.
        UIView.animateKeyframes(withDuration: 0.3, delay: 0.0, options: [], animations: {
            UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.45) {
                self.appView.alpha = 1.0
                picture?.alpha = 0.0
            }
            // The page starts as the picture drops under ~25 % (at most one near-blank frame between them; the page
            // stays under 30 % while the picture is over 30 %).
            UIView.addKeyframe(withRelativeStartTime: 0.34, relativeDuration: 0.5) {
                self.appView.setPageVisible(true)
            }
        }, completion: { [weak self] _ in
            guard let self, self.state == .open, self.picture === picture else { return }
            self.picture?.removeFromSuperview()
            self.picture = nil
        })
    }

    // MARK: Layout while it is up

    /// The tab was laid out again (a rotation, the bars): the card moves to its new place at rest.
    func update(layout: RelayAppsHostLayout) {
        self.hostLayout = layout
        let bounds = CGRect(origin: .zero, size: layout.size)
        self.frame = bounds
        self.dim.frame = bounds
        self.underBlur.frame = bounds
        guard self.state == .open else {
            return
        }
        let rest = self.computeRestRect(layout)
        guard rest != self.restRect else {
            return
        }
        self.restRect = rest
        self.layoutApp(size: rest.size)
        self.place(in: rest, radius: RelayAppCardGeometry.cornerRadius)
    }

    @objc private func keyboardChanged(_ notification: Notification) {
        guard let layout = self.hostLayout, self.window != nil else {
            return
        }
        if notification.name == UIResponder.keyboardWillHideNotification {
            self.keyboardTop = nil
        } else if let end = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
            let local = self.convert(end, from: nil)
            self.keyboardTop = local.minY < self.bounds.height ? local.minY : nil
        }
        guard self.state == .open else {
            return
        }
        let rest = self.computeRestRect(layout)
        guard rest != self.restRect else {
            return
        }
        self.restRect = rest
        let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        UIView.animate(withDuration: duration, delay: 0.0, options: [.beginFromCurrentState]) {
            self.layoutApp(size: rest.size)
            self.place(in: rest, radius: RelayAppCardGeometry.cornerRadius)
        }
    }

    // MARK: Collapsing

    @objc private func dimTapped() {
        self.collapse()
    }

    /// Back into the tile (its rect now), the picture fading in over the last 35%; or, when it is off screen, a scale
    /// down and fade. Also stops an open on its way out.
    func collapse() {
        switch self.state {
        case .waiting:
            self.handOver()
        case .opening:
            self.animator?.stopAnimation(true)
            self.animator = nil
            if let animator = self.makeCloseAnimator(interactive: false) {
                self.closeDue = CACurrentMediaTime() + animator.duration + RelayInteractiveAnimator.watchdogMargin
                animator.startAnimation()
            }
        case .open:
            // Started once the set-up frame is on screen: its first frame is the card at rest (an 88 ms gap showed).
            if let animator = self.makeCloseAnimator(interactive: false) {
                self.closeDue = CACurrentMediaTime() + animator.duration + RelayInteractiveAnimator.watchdogMargin + 0.1
                CATransaction.flush()
                RelayAfterFrames.run(after: 1) {
                    animator.startAnimation()
                }
            }
        case .closing:
            // A close past its time and not under the finger (its animator never completed): a tap outside still
            // closes the card. Never a card that ignores every tap (apps-hang 2026-12-21).
            guard !self.isPanning, self.closeDue.map({ CACurrentMediaTime() > $0 }) ?? true else {
                return
            }
            self.appView.manager.note("card close past its time: finished")
            if let animator = self.animator {
                RelayInteractiveAnimator.finishNow(animator, at: .end)
            }
            if self.state == .closing {
                self.animator = nil
                self.handOver()
            }
        case .closed:
            break
        }
    }

    /// The swipe is under the finger now.
    private var isPanning: Bool {
        guard let pan = self.pan else { return false }
        return pan.state == .began || pan.state == .changed
    }

    /// Instantly, no animation (the tab went away, the app was deleted).
    func collapseNow() {
        guard self.state != .closed else { return }
        self.animator?.stopAnimation(true)
        self.animator = nil
        self.handOver()
    }

    /// `interactive`: the swipe scrubs it (the fades follow the shrink's progress). Otherwise the fades run on their own
    /// clock: as keyframes of the shrink's front-loaded curve the page vanished and the plate appeared within ~4 frames.
    private func makeCloseAnimator(interactive: Bool = true) -> UIViewPropertyAnimator? {
        guard self.state == .open || self.state == .opening else {
            return nil
        }
        // Where things are now (an open stopped half way): the presentation values become the model's.
        for view in [self.holder, self.picture, self.glass, self.dim, self.appView].compactMap({ $0 }) {
            if let presentation = view.layer.presentation() {
                view.layer.opacity = presentation.opacity
            }
        }
        self.state = .closing
        self.revealOnLoad = false
        self.mark("close_start")
        if self.restsAwayFromTile {
            self.owner?.cardSetTileHidden(self.item, true)
        }
        self.endEditing(true)
        let target = self.owner?.cardTileTarget(self.item).map { target -> RelayAppMorph.Source in
            var local = target
            local.rect = self.convert(target.rect, from: nil)
            return local
        }
        self.closeTarget = target
        if let target, let content = target.content, self.picture == nil {
            let picture = RelayMorphPicture(content: content, shape: self.restRect, radius: RelayAppCardGeometry.cornerRadius, picture: self.pictureRect(from: target.rect, in: self.restRect))
            picture.alpha = 0.0
            self.addSubview(picture)
            self.picture = picture
        }
        #if DEBUG
        self.probe = RelayCardFrameProbe(name: "close")
        #endif
        RelayHighFrameRate.hold(for: RelayAppCardView.closeDuration * RelayAppCardView.slowFactor + 0.6)
        let reduce = UIAccessibility.isReduceMotionEnabled
        let animator = UIViewPropertyAnimator(duration: RelayAppCardView.closeDuration * RelayAppCardView.slowFactor, timingParameters: RelayAppCardView.closeTiming())
        animator.addAnimations {
            self.setDimmed(false)
            if reduce {
                self.holder.alpha = 0.0
                self.glass?.alpha = 0.0
                self.picture?.alpha = 0.0
            } else if let target {
                self.place(in: target.rect, radius: target.cornerRadius)
                self.picture?.setPicture(target.rect)
                // The live page (its controls with it) and the grabber fade out early in the shrink, then the tile's
                // picture fades in: a crossfade late in the shrink showed both, the page's text through the picture's.
                if interactive {
                    UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: [.allowUserInteraction]) {
                        UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.25) {
                            self.appView.alpha = 0.0
                            self.grabber.alpha = 0.0
                            self.titleLabel.alpha = 0.0
                        }
                        UIView.addKeyframe(withRelativeStartTime: 0.2, relativeDuration: 0.3) {
                            self.picture?.alpha = 1.0
                        }
                    }
                }
            } else {
                let rest = self.restRect
                let small = rest.insetBy(dx: rest.width * 0.08, dy: rest.height * 0.08)
                self.place(in: small, radius: RelayAppCardGeometry.cornerRadius)
                self.holder.alpha = 0.0
                self.glass?.alpha = 0.0
            }
        }
        animator.addCompletion { [weak self] position in
            guard let self else { return }
            self.animator = nil
            if position == .end {
                self.handOver()
            } else {
                // The swipe went back: the card stays.
                self.state = .open
                if self.restsAwayFromTile {
                    self.owner?.cardSetTileHidden(self.item, false)
                }
                self.picture?.removeFromSuperview()
                self.picture = nil
                self.appView.alpha = 1.0
                self.grabber.alpha = 1.0
                self.titleLabel.alpha = 1.0
                self.holder.alpha = 1.0
                self.glass?.alpha = 1.0
                #if DEBUG
                self.endProbe("close")
                #endif
            }
        }
        if !interactive, !reduce, target != nil {
            let slow = RelayAppCardView.slowFactor
            // One after the other, overlapping only below 30 % each (an overlap at full strength showed both texts in a
            // frame, pass 7).
            UIView.animate(withDuration: 0.11 * slow, delay: 0.0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.appView.alpha = 0.0
                self.grabber.alpha = 0.0
                self.titleLabel.alpha = 0.0
            }
            // The picture starts as the page drops under ~25 % (ease-out: from ~45 ms), easing in so it stays under 30 %
            // while the page is over it; no empty glass between them (4 frames of it at 90 ms, pass-7 frame check).
            UIView.animate(withDuration: 0.16 * slow, delay: 0.04 * slow, options: [.curveEaseIn, .allowUserInteraction]) {
                self.picture?.alpha = 1.0
            }
        }
        self.animator = animator
        return animator
    }

    /// The end of the way back: the real tile shows, the card and its app go, in one turn of the run loop.
    private func handOver() {
        // Once (a close finished by its watchdog may still hear from its animator).
        guard self.state != .closed else { return }
        self.state = .closed
        self.mark("close_done")
        #if DEBUG
        self.endProbe("close")
        RelayAppCardView.lastMarks = self.marks
        #endif
        self.owner?.cardSetTileHidden(self.item, false)
        self.removePan()
        self.appView.closeFromCard()
        self.removeFromSuperview()
        // The pages come back (and those loaded over a minute ago refresh, as when the tab comes back).
        self.appView.manager.widgets.tabAppeared()
        self.owner?.cardDidFinish(self)
    }

    // MARK: Swipe down

    private func removePan() {
        if let pan = self.pan {
            pan.view?.removeGestureRecognizer(pan)
            self.pan = nil
        }
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self).y
        let distance = max(200.0, self.restRect.height * 0.7)
        switch recognizer.state {
        case .began:
            if recognizer.velocity(in: self).y < 0.0 {
                // Up from the grabber's band: full screen.
                self.goFullScreen()
                return
            }
            if self.state == .open, let animator = self.makeCloseAnimator() {
                self.closeDue = nil
                animator.pauseAnimation()
            }
        case .changed:
            guard self.state == .closing, let animator = self.animator else { return }
            RelayHighFrameRate.hold(for: 0.3)
            animator.fractionComplete = max(0.0, min(0.99, translation / distance))
        case .ended, .cancelled, .failed:
            guard self.state == .closing, let animator = self.animator else { return }
            let velocity = recognizer.velocity(in: self).y
            let fraction = animator.fractionComplete
            let finish = recognizer.state == .ended && (velocity > 500.0 || (fraction > 0.3 && velocity > -150.0))
            self.appView.manager.note("card swipe \(recognizer.state == .ended ? "ended" : "cancelled") at \(Int(fraction * 100))% v=\(Int(velocity)) → \(finish ? "collapse" : "stay")")
            // At 0 % (the finger back where it started, or no move after the swipe began) a reversed continue never
            // completed and the card stayed `.closing`: RelayInteractiveAnimator finishes it there.
            let factor = max(0.25, finish ? 1.0 - fraction : fraction)
            self.closeDue = CACurrentMediaTime() + animator.duration * Double(factor) + RelayInteractiveAnimator.watchdogMargin
            RelayInteractiveAnimator.end(animator, finish: finish, durationFactor: factor)
        default:
            break
        }
    }

    // MARK: Full screen

    /// ⤢ (or a swipe up on the grabber, or the agent's app_open): the same app view (no reload) goes full screen
    /// with the existing morph, from the card's rect and picture; its way back lands on the tile. The card's picture
    /// stays until the morph's own is in place, and its dim until the app covers the tab. Without a window (the tab
    /// is not shown) the screen comes without a morph.
    @discardableResult
    func goFullScreen() -> Bool {
        guard let owner = self.owner else {
            return false
        }
        switch self.state {
        case .waiting, .opening:
            // The agent's app_open while the card is still opening: it lands at rest at once, then goes.
            self.animator?.stopAnimation(true)
            self.animator = nil
            self.place(in: self.restRect, radius: RelayAppCardGeometry.cornerRadius)
            self.setDimmed(true)
            self.appView.alpha = 1.0
            self.revealOnLoad = false
            self.finishOpen()
        case .open:
            break
        case .closing, .closed:
            return false
        }
        self.mark("fullscreen")
        self.endEditing(true)
        // The page's scroll view goes with the app: the card's swipe stays here.
        self.removePan()
        guard let window = self.window else {
            self.state = .closed
            self.owner?.cardSetTileHidden(self.item, false)
            self.titleLabel.removeFromSuperview()
            self.appView.removeFromSuperview()
            self.appView.prepareForFullScreen(morph: nil)
            owner.cardPresentFullScreen(self, appView: self.appView, morph: nil)
            self.removeFromSuperview()
            owner.cardDidFinish(self)
            return true
        }
        let cardInWindow = self.convert(self.restRect, to: window)
        let picture = self.holder.snapshotView(afterScreenUpdates: false)
        if let handoff = self.holder.snapshotView(afterScreenUpdates: false) {
            handoff.frame = self.holder.frame
            handoff.transform = self.holder.transform
            handoff.center = self.holder.center
            self.insertSubview(handoff, aboveSubview: self.holder)
            self.handoffPicture = handoff
        }
        // The morph outlives the card (the way back, much later, lands on the tile): its closures hold the grid and the
        // item, never the card.
        let item = self.item
        let morph = RelayAppMorph(source: RelayAppMorph.Source(rect: cardInWindow, content: picture, cornerRadius: RelayAppCardGeometry.cornerRadius, glass: self.glass != nil), target: { [weak owner] in
            return owner?.cardTileTarget(item)
        }, setTileHidden: { [weak owner, weak self] hidden in
            if hidden, let self, let handoff = self.handoffPicture {
                // The morph's picture is in place: the card's goes in the same turn of the run loop.
                handoff.removeFromSuperview()
                self.handoffPicture = nil
                self.glass?.removeFromSuperview()
            }
            owner?.cardSetTileHidden(item, hidden)
        })
        morph.onOpened = { [weak self] in
            guard let self else { return }
            self.handoffPicture?.removeFromSuperview()
            self.removeFromSuperview()
            self.owner?.cardDidFinish(self)
        }
        self.state = .closed
        self.titleLabel.removeFromSuperview()
        self.appView.removeFromSuperview()
        self.appView.prepareForFullScreen(morph: morph)
        self.holder.isHidden = true
        owner.cardPresentFullScreen(self, appView: self.appView, morph: morph)
        // A screen that never shows (the navigation refused it): the card does not stay over the tab.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.superview != nil else { return }
            self.handoffPicture?.removeFromSuperview()
            self.owner?.cardSetTileHidden(self.item, false)
            self.removeFromSuperview()
            self.owner?.cardDidFinish(self)
        }
        #if DEBUG
        RelayAppCardView.lastMarks = self.marks
        #endif
        return true
    }

    // MARK: RelayAppViewHost (the card is the app view's host while it is in the card)

    func relayAppViewDismiss(_ appView: RelayAppView, animated: Bool) {
        // ✕, Delete App, the agent's close.
        if animated {
            self.collapse()
        } else {
            self.collapseNow()
        }
    }

    func relayAppViewShowUnderlay(_ appView: RelayAppView) -> Bool {
        return false
    }

    func relayAppViewHideUnderlay(_ appView: RelayAppView) {
    }

    func relayAppsAskBot(_ app: RelayAppSummary) {
        let host = self.owner?.cardUIHost
        self.collapseNow()
        host?.relayAppsAskBot(app)
    }

    func relayAppsConfirm(title: String, message: String, action: String, perform: @escaping () -> Void) {
        self.owner?.cardUIHost?.relayAppsConfirm(title: title, message: message, action: action, perform: perform)
    }

    func relayAppsOpenLink(_ url: String, open: RelayLinkOpen?) {
        // The browser goes over whatever shows the card, and the card is there when it closes.
        self.owner?.cardWillOpenLink()
        RelayAppsLinks.open(url, open: open, app: self.appView.appId, manager: self.appView.manager, host: self.owner?.cardUIHost)
    }

    // MARK: DEBUG

    var debugState: [String: Any] {
        func list(_ rect: CGRect) -> [Int] {
            return [Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)]
        }
        return ["state": self.state.rawValue, "item": self.item.debugName, "rest": list(self.window.map { self.convert(self.restRect, to: $0) } ?? self.restRect), "tile": list(self.window.map { self.convert(self.sourceRect, to: $0) } ?? self.sourceRect), "marks": self.marks, "fullScreen": self.canGoFullScreen]
    }

    #if DEBUG
    private func endProbe(_ name: String) {
        if let probe = self.probe {
            RelayAppCardView.lastProbe[name] = probe.finish()
            self.probe = nil
        }
    }

    /// DEBUG: a swipe down on the card, as the pan does it (`apps do=card-swipe`).
    func debugSwipe(fraction: CGFloat, release: Bool) {
        guard self.state == .open, let animator = self.makeCloseAnimator() else { return }
        self.closeDue = nil
        animator.pauseAnimation()
        animator.fractionComplete = fraction
        if release {
            RelayInteractiveAnimator.end(animator, finish: true, durationFactor: max(0.25, 1.0 - fraction))
        }
    }
    #endif
}

extension RelayAppCardView: UIGestureRecognizerDelegate {
    /// The swipe starts on the card's top band (the grabber; down collapses, up goes full screen), or anywhere on the
    /// page going down while its scroll view rests at the top; the page's own scrolling keeps working otherwise.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan === self.pan else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        guard self.state == .open else { return false }
        let velocity = pan.velocity(in: self)
        guard abs(velocity.y) > abs(velocity.x) else { return false }
        if pan.location(in: self.appView).y < 56.0 {
            return true
        }
        let scroll = self.appView.cardScrollView
        return velocity.y > 0.0 && scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 1.0
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        return gestureRecognizer === self.pan && other === self.appView.cardScrollView.panGestureRecognizer
    }
}

#if DEBUG
/// DEBUG: frame times of one card animation (a `CADisplayLink` on the main run loop): frames, the longest, and those
/// over 1.5× the display's frame duration (a dropped frame at 120 Hz or 60 Hz alike).
@MainActor
final class RelayCardFrameProbe: NSObject {
    private let name: String
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var frames = 0
    private var maxMs = 0.0
    private var long = 0
    private var durations: [Double] = []
    private var expected = 0.0
    private let started = CACurrentMediaTime()

    init(name: String) {
        self.name = name
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(self.tick(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80.0, maximum: 120.0, preferred: 120.0)
        }
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let frame = link.targetTimestamp - link.timestamp
        if frame > 0.0 {
            self.expected = frame * 1000.0
        }
        if let last = self.last {
            let ms = (now - last) * 1000.0
            self.durations.append(ms)
            self.maxMs = max(self.maxMs, ms)
            if ms > max(1.0, self.expected) * 1.5 {
                self.long += 1
            }
        }
        self.last = now
        self.frames += 1
    }

    func finish() -> [String: Any] {
        self.link?.invalidate()
        self.link = nil
        let sorted = self.durations.sorted()
        let p95 = sorted.isEmpty ? 0.0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let total = (CACurrentMediaTime() - self.started) * 1000.0
        return ["frames": self.frames, "ms": Int(total.rounded()), "fps": total > 0 ? (Double(self.frames) * 1000.0 / total * 10.0).rounded() / 10.0 : 0.0, "frameMs": (self.expected * 100.0).rounded() / 100.0, "maxFrameMs": (self.maxMs * 100.0).rounded() / 100.0, "p95FrameMs": (p95 * 100.0).rounded() / 100.0, "longFrames": self.long]
    }
}
#endif
