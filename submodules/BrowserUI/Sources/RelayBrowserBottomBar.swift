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
import RelayBrowserKit

/// Relay's bottom chrome (docs/relay-browser-v2.md, 2.1): one bar `‹ · [🔒 host] · ⧉ · ⋯` at the bottom of a web page
/// instead of Telegram's header and toolbar. The address is Telegram's `AddressBarContentComponent` (the same editing,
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
        agentDot: Bool,
        collapseFraction: CGFloat,
        bottomInset: CGFloat,
        leftInset: CGFloat,
        rightInset: CGFloat,
        moreTag: AnyObject,
        performAction: ActionSlot<BrowserScreen.Action>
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
        self.agentDot = agentDot
        self.collapseFraction = collapseFraction
        self.bottomInset = bottomInset
        self.leftInset = leftInset
        self.rightInset = rightInset
        self.moreTag = moreTag
        self.performAction = performAction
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
        if lhs.isEditing != rhs.isEditing || lhs.canGoBack != rhs.canGoBack || lhs.showsTabs != rhs.showsTabs || lhs.agentDot != rhs.agentDot {
            return false
        }
        if lhs.collapseFraction != rhs.collapseFraction || lhs.bottomInset != rhs.bottomInset || lhs.leftInset != rhs.leftInset || lhs.rightInset != rhs.rightInset {
            return false
        }
        if lhs.moreTag !== rhs.moreTag {
            return false
        }
        return true
    }

    /// The row's geometry, also used by the screen to lay the address list out above the bar.
    static let buttonSize: CGFloat = 44.0
    static let sideInset: CGFloat = 16.0
    static let spacing: CGFloat = 8.0
    /// The host capsule's scale once collapsed (44 pt → `BrowserChromeInsets.relayCapsuleHeight`), as Telegram's header
    /// shrinks its address.
    static let collapsedScale: CGFloat = BrowserChromeInsets.relayCapsuleHeight / 44.0

    final class View: UIView {
        private let edgeEffect = ComponentView<Empty>()
        private let back = ComponentView<Empty>()
        private let tabs = ComponentView<Empty>()
        private let more = ComponentView<Empty>()
        private let address = ComponentView<BrowserNavigationBarEnvironment>()
        private let activateButton = HighlightTrackingButton()
        private let morePlayOnce = ActionSlot<Void>()

        private var component: RelayBrowserBottomBarComponent?

        override init(frame: CGRect) {
            super.init(frame: frame)
            self.activateButton.addTarget(self, action: #selector(self.activatePressed), for: .touchUpInside)
            self.activateButton.isAccessibilityElement = true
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
            let result = super.hitTest(point, with: event)
            if result === self {
                return nil
            }
            return result
        }

        func update(component: RelayBrowserBottomBarComponent, availableSize: CGSize, transition: ComponentTransition) -> CGSize {
            self.component = component

            let size = CGSize(width: availableSize.width, height: BrowserChromeInsets.relayBarHeight + component.bottomInset)
            let fraction = component.isEditing ? 0.0 : max(0.0, min(1.0, component.collapseFraction))
            let buttonSize = RelayBrowserBottomBarComponent.buttonSize
            let sideInset = RelayBrowserBottomBarComponent.sideInset
            let spacing = RelayBrowserBottomBarComponent.spacing
            let textColor = component.theme.chat.inputPanel.panelControlColor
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

            // ‹
            let canGoBack = component.canGoBack
            let backSize = self.back.update(
                transition: transition,
                component: AnyComponent(GlassBarButtonComponent(
                    size: CGSize(width: buttonSize, height: buttonSize),
                    backgroundColor: nil,
                    isDark: component.theme.overallDarkAppearance,
                    state: .glass,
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
            let backFrame = CGRect(origin: CGPoint(x: bandMinX + sideInset, y: rowCenterY - backSize.height / 2.0), size: backSize)
            self.place(self.back.view, frame: backFrame, alpha: buttonsAlpha, scale: buttonsScale, label: component.strings.Common_Back, identifier: "relay-browser-back", enabled: canGoBack, transition: transition)

            // ⋯
            let moreSize = self.more.update(
                transition: transition,
                component: AnyComponent(GlassBarButtonComponent(
                    size: CGSize(width: buttonSize, height: buttonSize),
                    backgroundColor: nil,
                    isDark: component.theme.overallDarkAppearance,
                    state: .glass,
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
                        backgroundColor: nil,
                        isDark: component.theme.overallDarkAppearance,
                        state: .glass,
                        component: AnyComponentWithIdentity(id: "tabs", component: AnyComponent(
                            Image(
                                image: UIImage(systemName: "square.on.square", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19.0, weight: .medium))?.withRenderingMode(.alwaysTemplate),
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
                    self.addSubview(addressView)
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
                self.addSubview(view)
            }
            transition.setBounds(view: view, bounds: CGRect(origin: .zero, size: frame.size))
            transition.setPosition(view: view, position: frame.center)
            transition.setScale(view: view, scale: scale)
            transition.setAlpha(view: view, alpha: alpha)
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
