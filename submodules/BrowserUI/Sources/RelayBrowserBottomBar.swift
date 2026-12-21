import Foundation
import UIKit
import Display
import ComponentFlow
import TelegramPresentationData
import BundleIconComponent
import GlassBarButtonComponent
import LottieComponent
import LottieSettings
import EdgeEffect
import UIKitRuntimeUtils
import RelayBrowserKit

/// Relay's bottom chrome (docs/relay-browser-v2.md, 2.1): one bar `⌄ · ‹ · [🔒 host] · ⧉ · ⋯` at the bottom of a web
/// page instead of Telegram's header and toolbar. ⌄ (rc-3 BROW-073) minimizes the sheet as its swipe down does, and stays
/// on the collapsed bar beside the host capsule. The address is Telegram's `AddressBarContentComponent` (the same editing,
/// `relayBrowserAddress`, reading and loading progress). As the page scrolls down (`collapseFraction` → 1, the header's
/// `scrollingPanelOffsetFraction`) the buttons fade and the address shrinks to the host capsule, with the agent's dot
/// while its panel is docked; a tap on the capsule brings the bar back. While the address is edited the bar rides on
/// the keyboard (`bottomInset` is then the keyboard's height) and the address takes the whole row.
///
/// The bar's frame is its parent's (CLAUDE.md, "View frame ownership"): it lays its row out against its own bounds,
/// `BrowserChromeInsets.relayBarHeight` over `bottomInset`.
final class RelayBrowserBottomBarComponent: Component {
    let theme: PresentationTheme
    let strings: PresentationStrings
    let relayStrings: AgentStrings
    let metrics: LayoutMetrics
    let lottieSettings: LottieRenderingSettings
    let url: String
    let isSecure: Bool
    let readingProgress: CGFloat
    let loadingProgress: Double?
    let isEditing: Bool
    let canGoBack: Bool
    let showsTabs: Bool
    /// rc-3 BROW-073: ⌄ at the bar's leading end (`.minimize`, the sheet's swipe down), on the collapsed bar too.
    let showsMinimize: Bool
    /// UI4-6: the person's open tabs, drawn in ⧉ (0: the plain icon).
    let tabCount: Int
    let agentDot: Bool
    let collapseFraction: CGFloat
    /// The safe area under the bar, or the keyboard while the address is edited.
    let bottomInset: CGFloat
    /// iPhone Duo: the row spans the strip, clear only of a bottom corner block (`bottomEdgeSideInsets()`).
    let leftInset: CGFloat
    let rightInset: CGFloat
    /// The ⋯ button's tag: the menu is anchored on it (`BrowserScreen.Node.openSettings`).
    let moreTag: AnyObject
    let performAction: ActionSlot<BrowserScreen.Action>
    /// Relay browser UI v4 (docs/relay-browser-ui-v4.md, UI4-1): the person's tab before (`false`) or after (`true`) this
    /// one, for the swipe on the address capsule; nil: no swipe (not part of `==`, a lookup).
    let tabNeighbor: ((Bool) -> RelayTabNeighbor?)?
    /// UI4-3/UI4-4: touch and hold on ‹ (`.navigateBack`: the back list) and ⧉ (`.relayShowTabs`: the tab menu), in
    /// Telegram's context menu (not part of `==`).
    let performHoldAction: ((UIView, BrowserScreen.Action) -> Void)?
    /// Changes when a committed swipe did not switch (the screen's `relaySwipeResetToken`).
    let swipeResetToken: Int

    init(
        theme: PresentationTheme,
        strings: PresentationStrings,
        relayStrings: AgentStrings,
        metrics: LayoutMetrics,
        lottieSettings: LottieRenderingSettings,
        url: String,
        isSecure: Bool,
        readingProgress: CGFloat,
        loadingProgress: Double?,
        isEditing: Bool,
        canGoBack: Bool,
        showsTabs: Bool,
        showsMinimize: Bool = false,
        tabCount: Int = 0,
        agentDot: Bool,
        collapseFraction: CGFloat,
        bottomInset: CGFloat,
        leftInset: CGFloat,
        rightInset: CGFloat,
        moreTag: AnyObject,
        performAction: ActionSlot<BrowserScreen.Action>,
        tabNeighbor: ((Bool) -> RelayTabNeighbor?)? = nil,
        performHoldAction: ((UIView, BrowserScreen.Action) -> Void)? = nil,
        swipeResetToken: Int = 0
    ) {
        self.theme = theme
        self.strings = strings
        self.relayStrings = relayStrings
        self.metrics = metrics
        self.lottieSettings = lottieSettings
        self.url = url
        self.isSecure = isSecure
        self.readingProgress = readingProgress
        self.loadingProgress = loadingProgress
        self.isEditing = isEditing
        self.canGoBack = canGoBack
        self.showsTabs = showsTabs
        self.showsMinimize = showsMinimize
        self.tabCount = tabCount
        self.agentDot = agentDot
        self.collapseFraction = collapseFraction
        self.bottomInset = bottomInset
        self.leftInset = leftInset
        self.rightInset = rightInset
        self.moreTag = moreTag
        self.performAction = performAction
        self.tabNeighbor = tabNeighbor
        self.performHoldAction = performHoldAction
        self.swipeResetToken = swipeResetToken
    }

    static func ==(lhs: RelayBrowserBottomBarComponent, rhs: RelayBrowserBottomBarComponent) -> Bool {
        if lhs.theme !== rhs.theme || lhs.strings !== rhs.strings || lhs.relayStrings != rhs.relayStrings {
            return false
        }
        if lhs.metrics != rhs.metrics || lhs.lottieSettings != rhs.lottieSettings {
            return false
        }
        if lhs.url != rhs.url || lhs.isSecure != rhs.isSecure || lhs.readingProgress != rhs.readingProgress || lhs.loadingProgress != rhs.loadingProgress {
            return false
        }
        if lhs.isEditing != rhs.isEditing || lhs.canGoBack != rhs.canGoBack || lhs.showsTabs != rhs.showsTabs || lhs.showsMinimize != rhs.showsMinimize || lhs.tabCount != rhs.tabCount || lhs.agentDot != rhs.agentDot {
            return false
        }
        if lhs.collapseFraction != rhs.collapseFraction || lhs.bottomInset != rhs.bottomInset || lhs.leftInset != rhs.leftInset || lhs.rightInset != rhs.rightInset {
            return false
        }
        if lhs.moreTag !== rhs.moreTag || lhs.swipeResetToken != rhs.swipeResetToken {
            return false
        }
        return true
    }

    /// The row's geometry, also used by the screen to lay the address list out above the bar.
    static let buttonSize: CGFloat = 44.0
    static let sideInset: CGFloat = 16.0
    static let spacing: CGFloat = 8.0
    /// rc-4 BROW-075: ⌄ stands apart from the page's navigation (‹ and the address), as Telegram keeps its minimize
    /// arrow apart (FullscreenControlsComponent: ⌄ alone at the leading end): two glass chevrons 8 pt apart read as one
    /// back/forward pair.
    static let minimizeSpacing: CGFloat = 20.0
    /// The host capsule's scale once collapsed (44 pt → `BrowserChromeInsets.relayCapsuleHeight`), as Telegram's header
    /// shrinks its address.
    static let collapsedScale: CGFloat = BrowserChromeInsets.relayCapsuleHeight / 44.0

    final class View: UIView {
        private let edgeEffect = ComponentView<Empty>()
        private let minimize = ComponentView<Empty>()
        private let back = ComponentView<Empty>()
        private let tabs = ComponentView<Empty>()
        private let more = ComponentView<Empty>()
        private let address = ComponentView<BrowserNavigationBarEnvironment>()
        private let activateButton = HighlightTrackingButton()
        private let morePlayOnce = ActionSlot<Void>()
        /// UI4-1/UI4-2: the row (buttons and the address) follows a swipe up; the strip (the address and the next tab's
        /// address beside it) follows a swipe sideways. Both fill the bar's bounds and take no touches themselves.
        private let row = UIView()
        private let strip = UIView()
        /// The neighbor tab's address capsule, slid in from the side while the person swipes (Safari's bar).
        private let peek = ComponentView<BrowserNavigationBarEnvironment>()
        private let peekActions = ActionSlot<BrowserScreen.Action>()
        private var peekShown: (neighbor: RelayTabNeighbor, side: CGFloat, collapsed: Bool)?

        private var component: RelayBrowserBottomBarComponent?

        private enum Swipe {
            case tabs(previous: RelayTabNeighbor?, next: RelayTabNeighbor?)
            case overview
        }
        private var panRecognizer: UIPanGestureRecognizer?
        private var backHold: UILongPressGestureRecognizer?
        private var tabsHold: UILongPressGestureRecognizer?
        private var swipe: Swipe?
        private var swipePastThreshold = false
        /// A committed tab swipe: the strip stays where it landed while the browser is put away.
        private var swipeCommitted = false
        private var swipeResetWork: DispatchWorkItem?
        /// The address capsule's frame in the row with the bar expanded, the base for the peek and the commit.
        private var restAddressFrame = CGRect.zero
        private var lastFraction: CGFloat = 0.0
        /// The bar's collapse when the swipe began (BROW-070: the collapsed capsule swipes too); a change ends the swipe.
        private var swipeFraction: CGFloat = 0.0
        private var buttonsAlpha: CGFloat = 1.0
        private var hapticFeedback: HapticFeedback?

        override init(frame: CGRect) {
            super.init(frame: frame)
            self.row.isAccessibilityElement = false
            self.addSubview(self.row)
            self.strip.isAccessibilityElement = false
            self.row.addSubview(self.strip)
            self.activateButton.addTarget(self, action: #selector(self.activatePressed), for: .touchUpInside)
            self.activateButton.isAccessibilityElement = true

            let pan = UIPanGestureRecognizer(target: self, action: #selector(self.handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            self.addGestureRecognizer(pan)
            self.panRecognizer = pan
            // The bar's sideways swipe is the tabs' (UI4-1): Telegram's swipe back keeps only the screen's edge here, as
            // over any control with horizontal gestures (it closed the browser from the bar before). Collapsed too
            // (BROW-070: from the small capsule the swipe back still closed the tab).
            self.interactiveTransitionGestureRecognizerTest = { [weak self] _ in
                guard let self, let component = self.component else {
                    return false
                }
                return component.tabNeighbor != nil && !component.isEditing
            }
        }

        required init?(coder: NSCoder) {
            preconditionFailure()
        }

        @objc private func activatePressed() {
            self.component?.performAction.invoke(.expand)
        }

        /// Only the bar's own controls take touches: around them (the collapsed bar floats over the page) they go on to
        /// the page.
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            // ⌄ keeps a 44 pt target when the collapsed bar draws it at the capsule's size (BROW-073).
            if let minimizeView = self.minimize.view, minimizeView.isUserInteractionEnabled, !minimizeView.isHidden, minimizeView.alpha > 0.5, self.isUserInteractionEnabled, !self.isHidden {
                let center = minimizeView.convert(CGPoint(x: minimizeView.bounds.midX, y: minimizeView.bounds.midY), to: self)
                let half = RelayBrowserBottomBarComponent.buttonSize / 2.0
                if CGRect(x: center.x - half, y: center.y - half, width: half * 2.0, height: half * 2.0).contains(point) {
                    let local = minimizeView.convert(point, from: self)
                    let clamped = CGPoint(x: max(1.0, min(minimizeView.bounds.width - 1.0, local.x)), y: max(1.0, min(minimizeView.bounds.height - 1.0, local.y)))
                    if let result = minimizeView.hitTest(clamped, with: event) {
                        return result
                    }
                }
            }
            let result = super.hitTest(point, with: event)
            if result === self || result === self.row || result === self.strip {
                return nil
            }
            return result
        }

        // MARK: Gestures (docs/relay-browser-ui-v4.md, UI4-1 to UI4-4)

        /// The bar's pan: sideways walks the person's tabs (UI4-1), upward opens the tab overview (UI4-2); downward is
        /// left to the page. Not while the address is edited, the bar is collapsing or a switch is under way. The
        /// collapsed capsule walks the tabs too (Safari's small bar; BROW-070), without the swipe up.
        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = self.panRecognizer, gestureRecognizer === pan else {
                return super.gestureRecognizerShouldBegin(gestureRecognizer)
            }
            let expanded = self.lastFraction <= 0.01
            let collapsed = self.lastFraction >= 0.99
            guard let component = self.component, !component.isEditing, expanded || collapsed, !self.swipeCommitted else {
                return false
            }
            let velocity = pan.velocity(in: self)
            if abs(velocity.x) > abs(velocity.y) {
                return component.tabNeighbor != nil
            }
            return expanded && velocity.y < 0.0 && component.showsTabs
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let component = self.component else {
                return
            }
            let translation = recognizer.translation(in: self)
            let velocity = recognizer.velocity(in: self)
            let width = Double(max(1.0, self.bounds.width))
            switch recognizer.state {
            case .began:
                self.swipeResetWork?.cancel()
                // A spring from the last release may still run: the finger takes over from where it is (review 1: the
                // spring's end, already identity, kept a later reset from writing the layer, and the bar stuck).
                for layer in [self.strip.layer, self.row.layer] {
                    if let presentation = layer.presentation() {
                        layer.transform = presentation.transform
                    }
                    layer.removeAllAnimations()
                }
                for view in [self.minimize.view, self.back.view, self.tabs.view, self.more.view] {
                    if let layer = view?.layer, layer.animation(forKey: "opacity") != nil {
                        layer.opacity = layer.presentation()?.opacity ?? layer.opacity
                        layer.removeAnimation(forKey: "opacity")
                    }
                }
                self.swipeFraction = self.lastFraction
                if abs(velocity.x) > abs(velocity.y) {
                    self.swipe = .tabs(previous: component.tabNeighbor?(false), next: component.tabNeighbor?(true))
                } else {
                    self.swipe = .overview
                }
                self.swipePastThreshold = false
                if self.hapticFeedback == nil {
                    self.hapticFeedback = HapticFeedback()
                }
                self.hapticFeedback?.prepareTap()
            case .changed:
                switch self.swipe {
                case let .tabs(previous, next):
                    let neighbor = translation.x < 0.0 ? next : previous
                    let side: CGFloat = translation.x < 0.0 ? 1.0 : -1.0
                    let offset = CGFloat(TabStrip.offset(translation: Double(translation.x), hasNeighbor: neighbor != nil, width: width))
                    self.showPeek(neighbor, side: side)
                    self.strip.layer.transform = CATransform3DMakeTranslation(offset, 0.0, 0.0)
                    // The side buttons make room for the capsules sliding past them.
                    self.setButtonsAlpha(1.0 - min(1.0, abs(offset) / max(1.0, self.restAddressFrame.width * 0.5)))
                    self.crossed(neighbor != nil && TabStrip.commits(translation: Double(translation.x), velocity: 0.0, width: width) != nil)
                case .overview:
                    let offset = CGFloat(TabStrip.offset(translation: Double(min(0.0, translation.y)), hasNeighbor: false, width: 160.0))
                    self.row.layer.transform = CATransform3DMakeTranslation(0.0, offset, 0.0)
                    self.crossed(TabStrip.opensOverview(translation: Double(translation.y), velocity: 0.0))
                case nil:
                    break
                }
            case .ended, .cancelled, .failed:
                let ended = recognizer.state == .ended
                let swipe = self.swipe
                self.swipe = nil
                switch swipe {
                case let .tabs(previous, next):
                    var direction = ended ? TabStrip.commits(translation: Double(translation.x), velocity: Double(velocity.x), width: width) : nil
                    if (direction == .next && next == nil) || (direction == .previous && previous == nil) {
                        direction = nil
                    }
                    if let direction {
                        self.commitTabSwipe(next: direction == .next)
                    } else {
                        self.resetSwipe(animated: true)
                    }
                case .overview:
                    let opens = ended && TabStrip.opensOverview(translation: Double(translation.y), velocity: Double(velocity.y))
                    if opens && !self.swipePastThreshold {
                        self.hapticFeedback?.tap()
                    }
                    ComponentTransition.spring(duration: 0.4).setTransform(layer: self.row.layer, transform: CATransform3DIdentity)
                    if opens {
                        component.performAction.invoke(.relayShowTabs)
                    }
                case nil:
                    break
                }
                self.swipePastThreshold = false
            default:
                break
            }
        }

        /// Telegram's tick as the finger crosses the point where letting go acts (swipe to reply has the same).
        private func crossed(_ past: Bool) {
            if past != self.swipePastThreshold {
                self.swipePastThreshold = past
                if past {
                    self.hapticFeedback?.tap()
                }
            }
        }

        /// The distance between two capsules' frames: the capsule is drawn 14 pt inside its frame, 16 pt apart; on the
        /// collapsed bar the capsules are as small as the address (BROW-070).
        private var peekDistance: CGFloat {
            return (self.restAddressFrame.width - 28.0 + 16.0) * self.swipeScale
        }

        /// The address capsule's scale for a swipe: 1 on the full bar, `collapsedScale` on the collapsed one.
        private var swipeScale: CGFloat {
            return self.swipeFraction >= 0.99 ? RelayBrowserBottomBarComponent.collapsedScale : 1.0
        }

        private func showPeek(_ neighbor: RelayTabNeighbor?, side: CGFloat) {
            guard let component = self.component, let neighbor, self.restAddressFrame.width > 1.0 else {
                self.peek.view?.isHidden = true
                self.peekShown = nil
                return
            }
            let collapsed = self.swipeFraction >= 0.99
            if let shown = self.peekShown, shown.neighbor == neighbor, shown.side == side, shown.collapsed == collapsed {
                self.peek.view?.isHidden = false
                return
            }
            self.peekShown = (neighbor, side, collapsed)
            // Drawn as the capsule is now: the full bar's, or the collapsed host capsule (BROW-070).
            let environment = BrowserNavigationBarEnvironment(fraction: collapsed ? 1.0 : 0.0)
            let _ = self.peek.update(
                transition: .immediate,
                component: AnyComponent(AddressBarContentComponent(
                    theme: component.theme,
                    strings: component.strings,
                    metrics: component.metrics,
                    url: neighbor.url,
                    isSecure: neighbor.isSecure,
                    isExpanded: false,
                    readingProgress: 0.0,
                    loadingProgress: nil,
                    performAction: self.peekActions,
                    showsLock: true,
                    agentDot: false
                )),
                environment: { environment },
                containerSize: self.restAddressFrame.size
            )
            if let peekView = self.peek.view {
                if peekView.superview == nil {
                    peekView.isUserInteractionEnabled = false
                    self.strip.addSubview(peekView)
                }
                peekView.isHidden = false
                peekView.layer.transform = CATransform3DIdentity
                peekView.bounds = CGRect(origin: .zero, size: self.restAddressFrame.size)
                // Beside the address as it is now (collapsed: centred on the band, lower, smaller).
                let base = collapsed ? (self.address.view?.center ?? self.restAddressFrame.center) : self.restAddressFrame.center
                peekView.center = CGPoint(x: base.x + side * self.peekDistance, y: base.y)
                if collapsed {
                    peekView.layer.transform = CATransform3DMakeScale(self.swipeScale, self.swipeScale, 1.0)
                }
                // Only a picture of the other tab: not an element (the address component names itself on update).
                peekView.isAccessibilityElement = false
                peekView.accessibilityElementsHidden = true
                peekView.accessibilityIdentifier = "relay-browser-address-peek"
            }
        }

        private func setButtonsAlpha(_ alpha: CGFloat) {
            self.buttonsAlpha = alpha
            for view in [self.minimize.view, self.back.view, self.tabs.view, self.more.view] {
                if let view, view.isUserInteractionEnabled {
                    view.alpha = alpha
                }
            }
        }

        /// The peek slides to the capsule's place, then the browser switches (Telegram's minimize and maximize); the
        /// strip stays there while this browser goes away, and comes back once it is out of sight.
        private func commitTabSwipe(next: Bool) {
            // The tabs may have changed since the finger went down (review 5): no tab that way now, no switch.
            guard let component = self.component, component.tabNeighbor?(next) != nil else {
                self.resetSwipe(animated: true)
                return
            }
            self.swipeCommitted = true
            if !self.swipePastThreshold {
                self.hapticFeedback?.tap()
            }
            let target = (next ? -1.0 : 1.0) * self.peekDistance
            ComponentTransition.spring(duration: 0.35).setTransform(layer: self.strip.layer, transform: CATransform3DMakeTranslation(target, 0.0, 0.0))
            component.performAction.invoke(.relaySwitchTab(next))
            let work = DispatchWorkItem { [weak self] in
                self?.resetSwipe(animated: true)
            }
            self.swipeResetWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        }

        private func resetSwipe(animated: Bool) {
            self.swipeCommitted = false
            self.swipeResetWork?.cancel()
            self.swipeResetWork = nil
            let transition: ComponentTransition = animated ? .spring(duration: 0.4) : .immediate
            transition.setTransform(layer: self.strip.layer, transform: CATransform3DIdentity, completion: { [weak self] _ in
                guard let self, self.swipe == nil, !self.swipeCommitted else {
                    return
                }
                self.peek.view?.isHidden = true
                self.peekShown = nil
            })
            self.buttonsAlpha = 1.0
            for view in [self.minimize.view, self.back.view, self.tabs.view, self.more.view] {
                if let view, view.isUserInteractionEnabled {
                    transition.setAlpha(view: view, alpha: 1.0)
                }
            }
        }

        @objc private func handleHold(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began, let component = self.component, let view = recognizer.view else {
                return
            }
            if recognizer === self.backHold {
                if component.canGoBack {
                    component.performHoldAction?(view, .navigateBack)
                }
            } else if recognizer === self.tabsHold {
                component.performHoldAction?(view, .relayShowTabs)
            }
        }

        private func installHold(on view: UIView?, _ existing: inout UILongPressGestureRecognizer?) {
            guard let view, existing == nil || existing?.view !== view else {
                return
            }
            let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(self.handleHold(_:)))
            recognizer.minimumPressDuration = 0.4
            view.addGestureRecognizer(recognizer)
            existing = recognizer
        }

        func update(component: RelayBrowserBottomBarComponent, availableSize: CGSize, transition: ComponentTransition) -> CGSize {
            // The browser did not switch after a committed swipe (review 5): the strip comes back at once.
            if let previous = self.component, previous.swipeResetToken != component.swipeResetToken, self.swipeCommitted {
                self.component = component
                self.resetSwipe(animated: true)
            }
            self.component = component

            let size = CGSize(width: availableSize.width, height: BrowserChromeInsets.relayBarHeight + component.bottomInset)
            let fraction = component.isEditing ? 0.0 : max(0.0, min(1.0, component.collapseFraction))
            self.lastFraction = fraction
            // The row and the strip fill the bar; their transforms are the gestures' (UI4-1, UI4-2).
            for container in [self.row, self.strip] {
                container.bounds = CGRect(origin: .zero, size: size)
                container.center = CGPoint(x: size.width / 2.0, y: size.height / 2.0)
            }
            // Editing, or the bar collapsing or expanding, ends a swipe in progress (a swipe on the collapsed capsule
            // goes on while it stays collapsed: BROW-070).
            let swiping = self.swipe != nil || self.swipeCommitted
            let midway = fraction > 0.01 && fraction < 0.99
            if component.isEditing || midway || (swiping && abs(fraction - self.swipeFraction) > 0.01) {
                self.panRecognizer?.isEnabled = false
                self.panRecognizer?.isEnabled = true
                if swiping {
                    self.swipe = nil
                    self.resetSwipe(animated: false)
                }
            }
            if component.isEditing || fraction > 0.01 {
                self.row.layer.transform = CATransform3DIdentity
            }
            let buttonSize = RelayBrowserBottomBarComponent.buttonSize
            let sideInset = RelayBrowserBottomBarComponent.sideInset
            let spacing = RelayBrowserBottomBarComponent.spacing
            let textColor = component.theme.chat.inputPanel.panelControlColor
            // rc-3 BROW-077: the night theme's buttons are tinted glass, as the address capsule (relayBarGlassTint).
            let nightTint = relayBarGlassTint(component.theme)
            let performAction = component.performAction

            // The row: 6 pt under the bar's top edge; the capsule, collapsed, reaches into the home indicator's area.
            let expandedCenterY: CGFloat = (BrowserChromeInsets.relayBarHeight - buttonSize) / 2.0 + buttonSize / 2.0
            let capsuleHeight = BrowserChromeInsets.relayCapsuleHeight
            let collapsedCenterY = size.height - BrowserChromeInsets.relayCapsuleBottom(safeBottom: component.bottomInset) - capsuleHeight / 2.0
            let rowCenterY = expandedCenterY * (1.0 - fraction) + collapsedCenterY * fraction

            let bandMinX = component.leftInset
            let bandMaxX = size.width - component.rightInset

            // The blur under the bar, as Telegram's toolbar has; gone with the bar.
            let edgeEffectSize = CGSize(width: size.width, height: size.height)
            let _ = self.edgeEffect.update(
                transition: transition,
                component: AnyComponent(EdgeEffectComponent(
                    color: .clear,
                    blur: true,
                    alpha: 1.0,
                    size: edgeEffectSize,
                    edge: .bottom,
                    edgeSize: edgeEffectSize.height
                )),
                environment: {},
                containerSize: edgeEffectSize
            )
            if let edgeEffectView = self.edgeEffect.view {
                if edgeEffectView.superview == nil {
                    edgeEffectView.isUserInteractionEnabled = false
                    self.insertSubview(edgeEffectView, at: 0)
                }
                transition.setFrame(view: edgeEffectView, frame: CGRect(origin: .zero, size: edgeEffectSize))
                transition.setAlpha(view: edgeEffectView, alpha: 1.0 - fraction)
            }

            let buttonsAlpha: CGFloat = component.isEditing ? 0.0 : 1.0 - fraction
            let buttonsScale: CGFloat = component.isEditing ? 0.01 : 1.0 - 0.35 * fraction

            // ⌄ (BROW-073): the sheet's swipe down as a button, Telegram's minimize arrow (its full-screen mini apps' row).
            // On the collapsed bar it stays, at the capsule's size and height, at the leading end: always one tap away,
            // also while the agent has scrolled the page (the bar collapses as the page goes down).
            var leadingMaxX = bandMinX + sideInset - spacing
            if component.showsMinimize {
                let minimizeSize = self.minimize.update(
                    transition: transition,
                    component: AnyComponent(GlassBarButtonComponent(
                        size: CGSize(width: buttonSize, height: buttonSize),
                        backgroundColor: nightTint,
                        isDark: component.theme.overallDarkAppearance,
                        state: nightTint != nil ? .tintedGlass : .glass,
                        component: AnyComponentWithIdentity(id: "minimize", component: AnyComponent(
                            BundleIconComponent(name: "Instant View/MinimizeArrow", tintColor: textColor)
                        )),
                        action: { _ in
                            performAction.invoke(.minimize)
                        }
                    )),
                    environment: {},
                    containerSize: CGSize(width: buttonSize, height: buttonSize)
                )
                // Expanded: in the row; collapsed: its centre on the capsule's line, its leading edge where the row's was.
                let collapsedScale = RelayBrowserBottomBarComponent.collapsedScale
                let expandedCenter = CGPoint(x: bandMinX + sideInset + minimizeSize.width / 2.0, y: rowCenterY)
                let collapsedCenter = CGPoint(x: bandMinX + sideInset + minimizeSize.width * collapsedScale / 2.0, y: rowCenterY)
                let center = CGPoint(x: expandedCenter.x * (1.0 - fraction) + collapsedCenter.x * fraction, y: rowCenterY)
                let minimizeFrame = CGRect(x: center.x - minimizeSize.width / 2.0, y: center.y - minimizeSize.height / 2.0, width: minimizeSize.width, height: minimizeSize.height)
                let minimizeAlpha: CGFloat = component.isEditing ? 0.0 : 1.0
                let minimizeScale: CGFloat = component.isEditing ? 0.01 : 1.0 - (1.0 - collapsedScale) * fraction
                self.place(self.minimize.view, frame: minimizeFrame, alpha: minimizeAlpha, scale: minimizeScale, label: component.relayStrings.minimize, identifier: "relay-browser-minimize", transition: transition)
                leadingMaxX = bandMinX + sideInset + minimizeSize.width + (RelayBrowserBottomBarComponent.minimizeSpacing - spacing)
            } else if let minimizeView = self.minimize.view {
                transition.setAlpha(view: minimizeView, alpha: 0.0)
                minimizeView.isUserInteractionEnabled = false
                minimizeView.isAccessibilityElement = false
            }

            // ‹
            let canGoBack = component.canGoBack
            let backSize = self.back.update(
                transition: transition,
                component: AnyComponent(GlassBarButtonComponent(
                    size: CGSize(width: buttonSize, height: buttonSize),
                    backgroundColor: nightTint,
                    isDark: component.theme.overallDarkAppearance,
                    state: nightTint != nil ? .tintedGlass : .glass,
                    component: AnyComponentWithIdentity(id: "back", component: AnyComponent(
                        BundleIconComponent(name: "Navigation/Back", tintColor: canGoBack ? textColor : textColor.withAlphaComponent(0.4))
                    )),
                    action: { _ in
                        if canGoBack {
                            performAction.invoke(.navigateBack)
                        }
                    }
                )),
                environment: {},
                containerSize: CGSize(width: buttonSize, height: buttonSize)
            )
            let backFrame = CGRect(origin: CGPoint(x: leadingMaxX + spacing, y: rowCenterY - backSize.height / 2.0), size: backSize)
            self.place(self.back.view, frame: backFrame, alpha: buttonsAlpha, scale: buttonsScale, label: component.strings.Common_Back, identifier: "relay-browser-back", enabled: canGoBack, transition: transition)
            // UI4-3: touch and hold ‹ lists the pages back, as Telegram's own browser toolbar does.
            if component.performHoldAction != nil {
                self.installHold(on: self.back.view, &self.backHold)
            }

            // ⋯
            let moreSize = self.more.update(
                transition: transition,
                component: AnyComponent(GlassBarButtonComponent(
                    size: CGSize(width: buttonSize, height: buttonSize),
                    backgroundColor: nightTint,
                    isDark: component.theme.overallDarkAppearance,
                    state: nightTint != nil ? .tintedGlass : .glass,
                    component: AnyComponentWithIdentity(id: "more", component: AnyComponent(
                        LottieComponent(
                            content: LottieComponent.AppBundleContent(name: "anim_morewide"),
                            color: textColor,
                            size: CGSize(width: 34.0, height: 34.0),
                            playOnce: self.morePlayOnce,
                            lottieSettings: component.lottieSettings
                        )
                    )),
                    action: { [weak self] _ in
                        performAction.invoke(.openSettings)
                        self?.morePlayOnce.invoke(Void())
                    },
                    tag: component.moreTag
                )),
                environment: {},
                containerSize: CGSize(width: buttonSize, height: buttonSize)
            )
            let moreFrame = CGRect(origin: CGPoint(x: bandMaxX - sideInset - moreSize.width, y: rowCenterY - moreSize.height / 2.0), size: moreSize)
            self.place(self.more.view, frame: moreFrame, alpha: buttonsAlpha, scale: buttonsScale, label: component.relayStrings.menu, identifier: "relay-browser-menu", transition: transition)

            // ⧉ (`BrowserScreen.relayShowTabs`; none without the hook)
            var trailingMinX = moreFrame.minX
            if component.showsTabs {
                let tabsSize = self.tabs.update(
                    transition: transition,
                    component: AnyComponent(GlassBarButtonComponent(
                        size: CGSize(width: buttonSize, height: buttonSize),
                        backgroundColor: nightTint,
                        isDark: component.theme.overallDarkAppearance,
                        state: nightTint != nil ? .tintedGlass : .glass,
                        component: AnyComponentWithIdentity(id: "tabs", component: AnyComponent(
                            Image(
                                image: component.tabCount > 0 ? relayTabCountIcon(component.tabCount) : UIImage(systemName: "square.on.square", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19.0, weight: .medium))?.withRenderingMode(.alwaysTemplate),
                                tintColor: textColor,
                                contentMode: .center
                            )
                        )),
                        action: { _ in
                            performAction.invoke(.relayShowTabs)
                        }
                    )),
                    environment: {},
                    containerSize: CGSize(width: buttonSize, height: buttonSize)
                )
                let tabsFrame = CGRect(origin: CGPoint(x: moreFrame.minX - spacing - tabsSize.width, y: rowCenterY - tabsSize.height / 2.0), size: tabsSize)
                self.place(self.tabs.view, frame: tabsFrame, alpha: buttonsAlpha, scale: buttonsScale, label: component.relayStrings.tabs, identifier: "relay-browser-tabs", transition: transition)
                self.tabs.view?.accessibilityValue = component.tabCount > 0 ? component.relayStrings.tabsCount(component.tabCount) : nil
                // UI4-4: touch and hold ⧉: New Tab / Close Tab (Safari's tab button).
                if component.performHoldAction != nil {
                    self.installHold(on: self.tabs.view, &self.tabsHold)
                }
                trailingMinX = tabsFrame.minX
            } else if let tabsView = self.tabs.view {
                transition.setAlpha(view: tabsView, alpha: 0.0)
                tabsView.isUserInteractionEnabled = false
            }

            // [🔒 host]: the address component draws its capsule 14 pt inside its frame.
            let addressInset: CGFloat = 14.0
            let addressFrame: CGRect
            if component.isEditing {
                addressFrame = CGRect(x: bandMinX, y: expandedCenterY - buttonSize / 2.0, width: bandMaxX - bandMinX, height: buttonSize)
            } else {
                let minX = backFrame.maxX + spacing - addressInset
                let maxX = trailingMinX - spacing + addressInset
                addressFrame = CGRect(x: minX, y: rowCenterY - buttonSize / 2.0, width: max(1.0, maxX - minX), height: buttonSize)
            }
            if !component.isEditing && fraction <= 0.01 {
                self.restAddressFrame = addressFrame
            }
            let addressEnvironment = BrowserNavigationBarEnvironment(fraction: fraction)
            let _ = self.address.update(
                transition: transition,
                component: AnyComponent(AddressBarContentComponent(
                    theme: component.theme,
                    strings: component.strings,
                    metrics: component.metrics,
                    url: component.url,
                    isSecure: component.isSecure,
                    isExpanded: component.isEditing,
                    readingProgress: component.readingProgress,
                    loadingProgress: component.loadingProgress,
                    performAction: performAction,
                    showsLock: true,
                    agentDot: component.agentDot
                )),
                environment: { addressEnvironment },
                containerSize: addressFrame.size
            )
            if let addressView = self.address.view {
                if addressView.superview == nil {
                    self.strip.addSubview(addressView)
                }
                // Collapsed, the capsule is centred on the band (iPhone Duo: clear of the side strip).
                let bandCenterX = bandMinX + (bandMaxX - bandMinX) / 2.0
                let centerX = addressFrame.midX * (1.0 - fraction) + bandCenterX * fraction
                transition.setBounds(view: addressView, bounds: CGRect(origin: .zero, size: addressFrame.size))
                transition.setPosition(view: addressView, position: CGPoint(x: centerX, y: addressFrame.midY))
                transition.setScale(view: addressView, scale: 1.0 - (1.0 - RelayBrowserBottomBarComponent.collapsedScale) * fraction)
                addressView.accessibilityLabel = component.relayStrings.addressBar
                // A button for VoiceOver until it is tapped; while editing, its text field is the element (pipeline
                // BROW-011: the bar's controls were plain groups).
                addressView.isAccessibilityElement = !component.isEditing
                addressView.accessibilityTraits = .button
                let blank = component.url.isEmpty || component.url == "about:blank"
                addressView.accessibilityValue = component.isEditing || blank ? nil : component.url
                addressView.accessibilityIdentifier = "relay-browser-address"
            }

            // Collapsed: a tap on the capsule (or around it) brings the bar back.
            if fraction >= 1.0 {
                if self.activateButton.superview == nil {
                    self.addSubview(self.activateButton)
                }
                let top = collapsedCenterY - capsuleHeight / 2.0 - 8.0
                self.activateButton.frame = CGRect(x: bandMinX, y: top, width: bandMaxX - bandMinX, height: size.height - top)
                self.activateButton.accessibilityLabel = component.relayStrings.showBar
                self.activateButton.accessibilityIdentifier = "relay-browser-show-bar"
            } else {
                self.activateButton.removeFromSuperview()
            }

            return size
        }

        private func place(_ view: UIView?, frame: CGRect, alpha: CGFloat, scale: CGFloat, label: String, identifier: String, enabled: Bool = true, transition: ComponentTransition) {
            guard let view else {
                return
            }
            if view.superview == nil {
                self.row.addSubview(view)
            }
            transition.setBounds(view: view, bounds: CGRect(origin: .zero, size: frame.size))
            transition.setPosition(view: view, position: frame.center)
            transition.setScale(view: view, scale: scale)
            transition.setAlpha(view: view, alpha: alpha * (self.swipe != nil ? self.buttonsAlpha : 1.0))
            view.isUserInteractionEnabled = alpha > 0.5
            // A button for VoiceOver with its own identifier (pipeline BROW-011: they were plain groups).
            view.isAccessibilityElement = alpha > 0.5
            view.accessibilityLabel = label
            view.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
            view.accessibilityIdentifier = identifier
        }
    }

    func makeView() -> View {
        return View(frame: CGRect())
    }

    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<Empty>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, transition: transition)
    }
}

/// Relay (docs/relay-browser-v2.md, 3.3): the start page's suggestions while the address is edited over it
/// (`BrowserScreen.relayTypingFactory`). The browser owns the frame and tells it the typed text.
public protocol RelayBrowserTypingView: AnyObject {
    func relayUpdate(query: String)
}

/// Relay browser UI v4 (docs/relay-browser-ui-v4.md, UI4-1): the tab a swipe on the bottom address bar reaches, drawn as
/// its address capsule sliding in. A new tab past the last one has no address (the capsule reads «Поиск или адрес»).
public struct RelayTabNeighbor: Equatable {
    public var url: String
    public var isSecure: Bool
    public var isNewTab: Bool

    public init(url: String, isSecure: Bool, isNewTab: Bool) {
        self.url = url
        self.isSecure = isSecure
        self.isNewTab = isNewTab
    }
}

@MainActor private var relayTabCountIcons: [Int: UIImage] = [:]

/// UI4-6: ⧉ with the number of the person's tabs in it (Chrome's tab button, the Frankenbrowser's «2»), a template image
/// tinted like the bar's other icons. 100 and more read «∞».
@MainActor func relayTabCountIcon(_ count: Int) -> UIImage? {
    if let image = relayTabCountIcons[count] {
        return image
    }
    let text = count > 99 ? "∞" : "\(count)"
    let image = generateImage(CGSize(width: 24.0, height: 24.0), rotatedContext: { size, context in
        context.clear(CGRect(origin: .zero, size: size))
        let lineWidth: CGFloat = 1.8
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: 2.0 + lineWidth / 2.0, dy: 2.0 + lineWidth / 2.0)
        context.setStrokeColor(UIColor.black.cgColor)
        context.setLineWidth(lineWidth)
        context.addPath(UIBezierPath(roundedRect: rect, cornerRadius: 5.5).cgPath)
        context.strokePath()
        let font = Font.with(size: text.count > 1 ? 11.0 : 13.0, design: .round, weight: .bold)
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.black])
        let bounds = string.boundingRect(with: size, options: .usesLineFragmentOrigin, context: nil)
        UIGraphicsPushContext(context)
        string.draw(at: CGPoint(x: (size.width - bounds.width) / 2.0, y: (size.height - bounds.height) / 2.0))
        UIGraphicsPopContext()
    })?.withRenderingMode(.alwaysTemplate)
    if let image {
        relayTabCountIcons[count] = image
    }
    return image
}
