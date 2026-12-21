import Foundation
import UIKit
import AsyncDisplayKit
import Display
import ComponentFlow
import SwiftSignalKit
import TelegramPresentationData
import AccountContext
import BundleIconComponent
import MultilineTextComponent
import UrlEscaping
import GlassBackgroundComponent
import GlassBarButtonComponent
import EdgeEffect

/// rc-3 BROW-077: the night theme's glass of Relay's bottom bar (the address capsule and ⌄ ‹ ⧉ ⋯), or nil in the day
/// theme. Telegram keeps dark glass dark over light content by clamping the luma its backdrop samples
/// (GlassBackgroundView's lumaMin/lumaMax). On iOS 27 UIGlassEffect adapts in the render server, with no backdrop view
/// in the app for that hook to reach, so over a light web page the bar went a light grey under the theme's white
/// glyphs and looked disabled. Tinting the glass with Telegram's own dark glass panel fill (GlassBackgroundView's
/// legacy `.panel` fill in the night theme) keeps it dark over any page, as over the start page.
func relayBarGlassTint(_ theme: PresentationTheme) -> UIColor? {
    guard theme.overallDarkAppearance else {
        return nil
    }
    return UIColor(white: 0.11, alpha: 0.85)
}

final class AddressBarContentComponent: Component {
    public typealias EnvironmentType = BrowserNavigationBarEnvironment
    
    let theme: PresentationTheme
    let strings: PresentationStrings
    let metrics: LayoutMetrics
    let url: String
    let isSecure: Bool
    let isExpanded: Bool
    let readingProgress: CGFloat
    let loadingProgress: Double?
    let performAction: ActionSlot<BrowserScreen.Action>
    /// Relay's bottom bar (docs/relay-browser-v2.md, 2.1): a lock before a secure host, and the agent's dot in the
    /// collapsed host capsule while its panel is docked. Both off in Telegram's top bar.
    let showsLock: Bool
    let agentDot: Bool
    
    init(
        theme: PresentationTheme,
        strings: PresentationStrings,
        metrics: LayoutMetrics,
        url: String,
        isSecure: Bool,
        isExpanded: Bool,
        readingProgress: CGFloat,
        loadingProgress: Double?,
        performAction: ActionSlot<BrowserScreen.Action>,
        showsLock: Bool = false,
        agentDot: Bool = false
    ) {
        self.theme = theme
        self.strings = strings
        self.metrics = metrics
        self.url = url
        self.isSecure = isSecure
        self.isExpanded = isExpanded
        self.readingProgress = readingProgress
        self.loadingProgress = loadingProgress
        self.performAction = performAction
        self.showsLock = showsLock
        self.agentDot = agentDot
    }
    
    static func ==(lhs: AddressBarContentComponent, rhs: AddressBarContentComponent) -> Bool {
        if lhs.theme !== rhs.theme {
            return false
        }
        if lhs.strings !== rhs.strings {
            return false
        }
        if lhs.metrics != rhs.metrics {
            return false
        }
        if lhs.url != rhs.url {
            return false
        }
        if lhs.isSecure != rhs.isSecure {
            return false
        }
        if lhs.isExpanded != rhs.isExpanded {
            return false
        }
        if lhs.readingProgress != rhs.readingProgress {
            return false
        }
        if lhs.loadingProgress != rhs.loadingProgress {
            return false
        }
        if lhs.showsLock != rhs.showsLock || lhs.agentDot != rhs.agentDot {
            return false
        }
        return true
    }

    final class View: UIView, UITextFieldDelegate {
        private final class TextField: UITextField {
            override func textRect(forBounds bounds: CGRect) -> CGRect {
                return bounds.integral
            }
            
            override var canBecomeFirstResponder: Bool {
                var canBecomeFirstResponder = super.canBecomeFirstResponder
                if !canBecomeFirstResponder && self.alpha.isZero {
                    canBecomeFirstResponder = true
                }
                return canBecomeFirstResponder
            }
        }
        
        private struct Params: Equatable {
            var theme: PresentationTheme
            var strings: PresentationStrings
            var size: CGSize
            var isActive: Bool
            var title: String
            var isSecure: Bool
            var collapseFraction: CGFloat
            var isTablet: Bool
            var readingProgress: CGFloat
            var loadingProgress: Double?
            var showsLock: Bool = false
            var agentDot: Bool = false
            
            static func ==(lhs: Params, rhs: Params) -> Bool {
                if lhs.theme !== rhs.theme {
                    return false
                }
                if lhs.strings !== rhs.strings {
                    return false
                }
                if lhs.size != rhs.size {
                    return false
                }
                if lhs.isActive != rhs.isActive {
                    return false
                }
                if lhs.title != rhs.title {
                    return false
                }
                if lhs.isSecure != rhs.isSecure {
                    return false
                }
                if lhs.collapseFraction != rhs.collapseFraction {
                    return false
                }
                if lhs.isTablet != rhs.isTablet {
                    return false
                }
                if lhs.readingProgress != rhs.readingProgress {
                    return false
                }
                if lhs.loadingProgress != rhs.loadingProgress {
                    return false
                }
                if lhs.showsLock != rhs.showsLock || lhs.agentDot != rhs.agentDot {
                    return false
                }
                return true
            }
        }
        
        private let activated: (Bool) -> Void = { _ in }
        private let deactivated: (Bool) -> Void = { _ in }
            
        private let backgroundView: GlassBackgroundView
        
        private let clearIconView: UIImageView
        private let clearIconButton: HighlightTrackingButton
        
        private let cancelButton = ComponentView<Empty>()
        
        private var placeholderContent = ComponentView<Empty>()
        private var titleContent = ComponentView<Empty>()
        
        private let clippingView = UIView()
        private var loadingProgress = ComponentView<Empty>()
        private var readingProgressView = UIView()
        /// Relay (rc-4 BROW-081): the reading progress is drawn over the glass, not in it. In the glass's content view
        /// its fill turned the glass's blur off under it (iOS 27): over Relay's bottom bar the page text ran sharp
        /// through the capsule's read part, up to a hard edge where the blur began.
        private let readingProgressClip = UIView()
        // Relay's bottom bar: the lock before the host, the agent's dot in the collapsed capsule.
        private var relayLockView: UIImageView?
        private var relayDotView: UIView?
        
        private var textFrame: CGRect?
        private var textField: TextField?
                
        private var tapRecognizer: UITapGestureRecognizer?
        
        private var params: Params?
        private var component: AddressBarContentComponent?
        
        public var wantsDisplayBelowKeyboard: Bool {
            return self.textField != nil
        }
        
        init() {
            self.backgroundView = GlassBackgroundView()
            
            self.clearIconView = UIImageView()
            self.clearIconButton = HighlightableButton()
            self.clearIconView.isHidden = false
            self.clearIconButton.isHidden = false
                                    
            super.init(frame: CGRect())
            
            self.clippingView.clipsToBounds = true
            
            self.addSubview(self.backgroundView)
            self.backgroundView.contentView.addSubview(self.clippingView)
            self.readingProgressClip.clipsToBounds = true
            self.readingProgressClip.isUserInteractionEnabled = false
            self.addSubview(self.readingProgressClip)
            self.readingProgressClip.addSubview(self.readingProgressView)
            
            self.backgroundView.contentView.addSubview(self.clearIconView)
            self.backgroundView.contentView.addSubview(self.clearIconButton)
            
            self.clipsToBounds = true
            
            let tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(self.tapGesture(_:)))
            self.tapRecognizer = tapRecognizer
            self.addGestureRecognizer(tapRecognizer)
                        
            self.clearIconButton.highligthedChanged = { [weak self] highlighted in
                if let strongSelf = self {
                    if highlighted {
                        strongSelf.clearIconView.layer.removeAnimation(forKey: "opacity")
                        strongSelf.clearIconView.alpha = 0.4
                    } else {
                        strongSelf.clearIconView.alpha = 1.0
                        strongSelf.clearIconView.layer.animateAlpha(from: 0.4, to: 1.0, duration: 0.2)
                    }
                }
            }
            self.clearIconButton.addTarget(self, action: #selector(self.clearPressed), for: .touchUpInside)
        }
        
        required public init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
        
        @objc private func tapGesture(_ recognizer: UITapGestureRecognizer) {
            if case .ended = recognizer.state, let component = self.component, !component.isExpanded {
                component.performAction.invoke(.openAddressBar)
            }
        }

        private func activateTextInput() {
            self.activated(true)
            if let textField = self.textField {
                textField.becomeFirstResponder()
                Queue.mainQueue().after(0.3, {
                    textField.selectAll(nil)
                })
            }
        }
        
        private func deactivateTextInput() {
            self.textField?.endEditing(true)
        }
        
        @objc private func cancelPressed() {
            self.deactivated(self.textField?.isFirstResponder ?? false)
            
            self.component?.performAction.invoke(.closeAddressBar)
        }
        
        @objc private func clearPressed() {
            guard let textField = self.textField else {
                return
            }
            textField.text = ""
            self.textFieldChanged(textField)
        }
                
        public func textFieldDidBeginEditing(_ textField: UITextField) {
        }
        
        public func textFieldDidEndEditing(_ textField: UITextField) {
        }
                
        public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            if let component = self.component {
                // RELAY: words that are not an address search the web (relayBrowserAddress).
                let finalUrl = relayBrowserAddress(textField.text ?? "", explicit: explicitUrl)
                component.performAction.invoke(.navigateTo(finalUrl, true))
            }
            textField.endEditing(true)
            return false
        }
        
        @objc private func textFieldChanged(_ textField: UITextField) {
            let text = textField.text ?? ""
            // RELAY: the start page's suggestions follow the typed text (docs/relay-browser-v2.md, 3.3).
            self.component?.performAction.invoke(.relayAddressQuery(text))
            
            self.clearIconView.isHidden = text.isEmpty
            self.clearIconButton.isHidden = text.isEmpty
            self.placeholderContent.view?.isHidden = !text.isEmpty
            
            if let params = self.params {
                self.update(theme: params.theme, strings: params.strings, size: params.size, isActive: params.isActive, title: params.title, isSecure: params.isSecure, collapseFraction: params.collapseFraction, isTablet: params.isTablet, readingProgress: params.readingProgress, loadingProgress: params.loadingProgress, showsLock: params.showsLock, agentDot: params.agentDot, transition: .immediate)
            }
        }
        
        /// Relay's browser: its bottom bar (phone), or Telegram's top bar in Relay (iPad, where the tab overview hook is
        /// set).
        private var isRelayBar: Bool {
            return self.component?.showsLock == true || BrowserScreen.relayShowTabs != nil
        }

        func update(
            component: AddressBarContentComponent,
            availableSize: CGSize,
            environment: Environment<BrowserNavigationBarEnvironment>,
            transition: ComponentTransition
        ) -> CGSize {
            let collapseFraction = environment[BrowserNavigationBarEnvironment.self].fraction
            
            let wasExpanded = self.component?.isExpanded ?? false
            self.component = component
            
            if !wasExpanded && component.isExpanded {
                self.activateTextInput()
            }
            if wasExpanded && !component.isExpanded {
                self.deactivateTextInput()
            }
            let isActive = self.textField?.isFirstResponder ?? false
            
            // RELAY: the blank start page shows no address (docs/relay-browser-v2.md, 1.7).
            let title = component.url == "about:blank" ? "" : getDisplayUrl(component.url, hostOnly: true)
            if self.isRelayBar {
                // Relay (BROW-046): the resting capsule is a button for VoiceOver (the iPad's top bar; the phone's
                // bottom bar sets the same); while editing, its text field is the element.
                self.isAccessibilityElement = !component.isExpanded
                self.accessibilityLabel = BrowserScreen.relayStrings().addressBar
                self.accessibilityTraits = .button
                self.accessibilityValue = title.isEmpty ? nil : title
                self.accessibilityIdentifier = "relay-browser-address"
            }
            self.update(
                theme: component.theme,
                strings: component.strings,
                size: availableSize,
                isActive: isActive,
                title: title.lowercased(),
                isSecure: component.isSecure,
                collapseFraction: collapseFraction,
                isTablet: component.metrics.isTablet,
                readingProgress: component.readingProgress,
                loadingProgress: component.loadingProgress,
                showsLock: component.showsLock && component.isSecure && !title.isEmpty,
                agentDot: component.agentDot,
                transition: transition
            )
            
            return availableSize
        }
        
        public func update(
            theme: PresentationTheme,
            strings: PresentationStrings,
            size: CGSize,
            isActive: Bool,
            title: String,
            isSecure: Bool,
            collapseFraction: CGFloat,
            isTablet: Bool,
            readingProgress: CGFloat,
            loadingProgress: Double?,
            showsLock: Bool = false,
            agentDot: Bool = false,
            transition: ComponentTransition
        ) {
            let params = Params(
                theme: theme,
                strings: strings,
                size: size,
                isActive: isActive,
                title: title,
                isSecure: isSecure,
                collapseFraction: collapseFraction,
                isTablet: isTablet,
                readingProgress: readingProgress,
                loadingProgress: loadingProgress,
                showsLock: showsLock,
                agentDot: agentDot
            )
            
            if self.params == params {
                return
            }
            
            let isActiveWithText = self.component?.isExpanded ?? false
            
            if self.params?.theme !== theme {
                self.clearIconView.image = generateTintedImage(image: UIImage(bundleImageName: "Components/Search Bar/Clear"), color: .white)?.withRenderingMode(.alwaysTemplate)
                self.clearIconView.tintColor = theme.rootController.navigationSearchBar.inputClearButtonColor
            }
            
            self.params = params
            
            let sideInset: CGFloat = 10.0
            let inputHeight: CGFloat = 44.0
            let topInset: CGFloat = (size.height - inputHeight) / 2.0
            
            // Relay's bottom bar: an empty page (the start page) shows the placeholder in the capsule, not an empty one.
            // The iPad's top bar too (pipeline BROW-046: an empty pill there).
            let relayPlaceholderTitle = self.isRelayBar && title.isEmpty
            let titleSize = self.titleContent.update(
                transition: transition,
                component: AnyComponent(
                    MultilineTextComponent(
                        text: .plain(NSAttributedString(string: relayPlaceholderTitle ? BrowserScreen.relayStrings().searchOrAddress : title, font: Font.regular(17.0), textColor: relayPlaceholderTitle ? theme.rootController.navigationSearchBar.inputPlaceholderTextColor : theme.rootController.navigationSearchBar.inputTextColor)),
                        horizontalAlignment: .center,
                        truncationType: .start,
                        maximumNumberOfLines: 1
                    )
                ),
                environment: {},
                containerSize: CGSize(width: max(1.0, size.width - 36.0 - (showsLock ? 16.0 : 0.0)), height: size.height)
            )

            // Relay: room before the title for the lock (expanded) or the agent's dot (collapsed); zero in Telegram's bar.
            let relayLockWidth: CGFloat = showsLock ? 16.0 : 0.0
            let relayDotWidth: CGFloat = agentDot ? 14.0 : 0.0
            let relayLeadWidth = relayLockWidth * (1.0 - collapseFraction) + relayDotWidth * collapseFraction

            let expandedBackgroundWidth = size.width - 14.0 * 2.0
            let collapsedBackgroundWidth = titleSize.width + 32.0 + relayDotWidth
            var backgroundSize = CGSize(width: expandedBackgroundWidth * (1.0 - collapseFraction) + collapsedBackgroundWidth * collapseFraction, height: 44.0)
                        
            let cancelButtonSpacing: CGFloat = 8.0
            let cancelSize = self.cancelButton.update(
                transition: transition,
                component: AnyComponent(
                    GlassBarButtonComponent(
                        size: CGSize(width: 44.0, height: 44.0),
                        backgroundColor: nil,
                        isDark: theme.overallDarkAppearance,
                        state: .glass,
                        component: AnyComponentWithIdentity(id: "close", component: AnyComponent(
                            BundleIconComponent(name: "Navigation/Close", tintColor: theme.chat.inputPanel.panelControlColor)
                        )),
                        action: { [weak self] _ in
                            self?.cancelPressed()
                        }
                    )
                ),
                environment: {},
                containerSize: CGSize(width: 44.0, height: 44.0)
            )
           
            if isActiveWithText && !isTablet {
                backgroundSize.width -= cancelSize.width + cancelButtonSpacing + 4.0
            }
            // rc-3 BROW-077: in Relay's bottom bar the night theme's capsule is tinted glass (see relayBarGlassTint).
            let backgroundTint: GlassBackgroundView.TintColor
            if self.component?.showsLock == true, let tint = relayBarGlassTint(theme) {
                backgroundTint = .init(kind: .custom(style: .default, color: tint))
            } else {
                backgroundTint = .init(kind: .panel)
            }
            self.backgroundView.update(size: backgroundSize, cornerRadius: backgroundSize.height * 0.5, isDark: theme.overallDarkAppearance, tintColor: backgroundTint, isInteractive: true, transition: transition)

            
            var backgroundFrame = CGRect(origin: CGPoint(x: floor((size.width - backgroundSize.width) / 2.0), y: topInset), size: backgroundSize)
            if isActiveWithText && !isTablet {
                backgroundFrame.origin.x = 16.0
            }
            transition.setFrame(view: self.backgroundView, frame: backgroundFrame)
            
            transition.setFrame(view: self.clippingView, frame: CGRect(origin: .zero, size: backgroundFrame.size))
            transition.setCornerRadius(layer: self.clippingView.layer, cornerRadius: backgroundFrame.size.height * 0.5)
            transition.setFrame(view: self.readingProgressClip, frame: backgroundFrame)
            transition.setCornerRadius(layer: self.readingProgressClip.layer, cornerRadius: backgroundFrame.size.height * 0.5)
            
            let textX: CGFloat = sideInset
            let textFrame = CGRect(origin: CGPoint(x: textX, y: 0.0), size: CGSize(width: backgroundFrame.maxX - textX, height: backgroundFrame.height))
                                
            let placeholderSize = self.placeholderContent.update(
                transition: transition,
                component: AnyComponent(
                    Text(text: self.isRelayBar ? BrowserScreen.relayStrings().searchOrAddress : strings.WebBrowser_AddressPlaceholder, font: Font.regular(17.0), color: theme.rootController.navigationSearchBar.inputPlaceholderTextColor)
                ),
                environment: {},
                containerSize: size
            )
            if let placeholderContentView = self.placeholderContent.view {
                if placeholderContentView.superview == nil {
                    placeholderContentView.alpha = 0.0
                    placeholderContentView.isHidden = true
                    self.backgroundView.contentView.addSubview(placeholderContentView)
                }
                let placeholderContentFrame = CGRect(origin: CGPoint(x: textFrame.minX, y: backgroundFrame.size.height / 2.0 - placeholderSize.height / 2.0), size: placeholderSize)
                transition.setFrame(view: placeholderContentView, frame: placeholderContentFrame)
                transition.setAlpha(view: placeholderContentView, alpha: isActiveWithText ? 1.0 : 0.0)
            }
            
            let titleContentFrame = CGRect(origin: CGPoint(x: isActiveWithText ? textFrame.minX : backgroundFrame.width / 2.0 - (titleSize.width + relayLeadWidth) / 2.0 + relayLeadWidth, y: backgroundFrame.height / 2.0 - titleSize.height / 2.0), size: titleSize)
            if let titleContentView = self.titleContent.view {
                if titleContentView.superview == nil {
                    self.backgroundView.contentView.addSubview(titleContentView)
                }
                transition.setPosition(view: titleContentView, position: titleContentFrame.center)
                titleContentView.bounds = CGRect(origin: .zero, size: titleContentFrame.size)
                transition.setAlpha(view: titleContentView, alpha: isActiveWithText ? 0.0 : 1.0)
            }
            self.updateRelayMarks(theme: theme, showsLock: showsLock, agentDot: agentDot, titleFrame: titleContentFrame, collapseFraction: collapseFraction, isActive: isActiveWithText, transition: transition)
                        
            if let image = self.clearIconView.image {
                let iconFrame = CGRect(origin: CGPoint(x: backgroundFrame.width - image.size.width - 4.0, y: floor((backgroundFrame.height - image.size.height) / 2.0)), size: image.size)
                transition.setFrame(view: self.clearIconView, frame: iconFrame)
                transition.setFrame(view: self.clearIconButton, frame: iconFrame.insetBy(dx: -8.0, dy: -10.0))
                transition.setAlpha(view: self.clearIconView, alpha: isActiveWithText ? 1.0 : 0.0)
                self.clearIconButton.isUserInteractionEnabled = isActiveWithText
            }
            
            if let cancelButtonView = self.cancelButton.view {
                if cancelButtonView.superview == nil {
                    self.addSubview(cancelButtonView)
                }
                transition.setFrame(view: cancelButtonView, frame: CGRect(origin: CGPoint(x: backgroundFrame.maxX + cancelButtonSpacing, y: floor((size.height - cancelSize.height) / 2.0)), size: cancelSize))
                transition.setAlpha(view: cancelButtonView, alpha: isActiveWithText && !isTablet ? 1.0 : 0.0)
            }
                        
            let textFieldFrame = CGRect(origin: CGPoint(x: sideInset, y: 0.0), size: CGSize(width: backgroundFrame.width - sideInset, height: backgroundFrame.height))
            
            let textField: TextField
            if let current = self.textField {
                textField = current
            } else {
                textField = TextField(frame: textFieldFrame)
                textField.autocapitalizationType = .none
                textField.autocorrectionType = .no
                textField.keyboardType = .URL
                textField.returnKeyType = .go
                self.backgroundView.contentView.insertSubview(textField, belowSubview: self.clearIconView)
                self.textField = textField
                
                textField.delegate = self
                textField.addTarget(self, action: #selector(self.textFieldChanged(_:)), for: .editingChanged)
            }
            
            // RELAY: the empty start page (the Apps tab's Browser tile) shows an empty field, not "about:blank".
            let rawAddress = self.component?.url ?? ""
            let address = rawAddress == "about:blank" ? "" : getDisplayUrl(rawAddress, trim: false)
            if address.isEmpty, (textField.text ?? "").isEmpty {
                self.clearIconView.isHidden = true
                self.clearIconButton.isHidden = true
            }
            if textField.text != address {
                textField.text = address
                self.clearIconView.isHidden = address.isEmpty
                self.clearIconButton.isHidden = address.isEmpty
            }
            // The placeholder follows the field as it is now (rc-2, owner): it was shown only after an edit or a new
            // address, so the empty field over the start page (the text was never set) had none.
            self.placeholderContent.view?.isHidden = !(textField.text ?? "").isEmpty
            // The keyboard in the theme's colours, as Telegram's search fields have it.
            let keyboardAppearance = theme.rootController.keyboardColor.keyboardAppearance
            if textField.keyboardAppearance != keyboardAppearance {
                textField.keyboardAppearance = keyboardAppearance
                if textField.isFirstResponder {
                    textField.reloadInputViews()
                }
            }
            
            // Relay (BROW-042): the typing bar's field, its clear button and the ✕ named for VoiceOver in Telegram's
            // language, with identifiers like the resting bar's (BROW-011); controls not shown are not read.
            let relayPlaceholder = self.isRelayBar ? BrowserScreen.relayStrings().searchOrAddress : strings.WebBrowser_AddressPlaceholder
            textField.accessibilityLabel = relayPlaceholder
            textField.accessibilityIdentifier = "relay-browser-address-field"
            textField.accessibilityElementsHidden = !isActiveWithText
            self.clearIconButton.accessibilityLabel = strings.WebSearch_RecentSectionClear
            self.clearIconButton.accessibilityIdentifier = "relay-browser-address-clear"
            self.clearIconButton.accessibilityElementsHidden = !isActiveWithText
            self.clearIconButton.isAccessibilityElement = isActiveWithText
            if let cancelButtonView = self.cancelButton.view {
                // Only while it shows (an element view ignores its own accessibilityElementsHidden; on iPad it never shows).
                let cancelShown = isActiveWithText && !isTablet
                cancelButtonView.isAccessibilityElement = cancelShown
                cancelButtonView.accessibilityElementsHidden = !cancelShown
                cancelButtonView.accessibilityLabel = strings.Common_Close
                cancelButtonView.accessibilityTraits = .button
                cancelButtonView.accessibilityIdentifier = cancelShown ? "relay-browser-address-cancel" : nil
            }

            textField.textColor = theme.rootController.navigationSearchBar.inputTextColor
            transition.setFrame(view: textField, frame: CGRect(origin: CGPoint(x: sideInset, y: -UIScreenPixel), size: CGSize(width: backgroundFrame.width - sideInset - 32.0, height: backgroundFrame.height)))
            transition.setAlpha(view: textField, alpha: isActiveWithText ? 1.0 : 0.0)
            textField.isUserInteractionEnabled = isActiveWithText
            
            
            let loadingProgressInset: CGFloat = 12.0
            let loadingProgressSize = CGSize(width: backgroundSize.width - loadingProgressInset * 2.0, height: 2.0)
            let _ = self.loadingProgress.update(
                transition: transition,
                component: AnyComponent(LoadingProgressComponent(
                    color: theme.rootController.navigationBar.accentTextColor,
                    height: loadingProgressSize.height,
                    value: params.loadingProgress ?? 0.0
                )),
                environment: {},
                containerSize: loadingProgressSize
            )
            if let loadingProgressView = self.loadingProgress.view {
                if loadingProgressView.superview == nil {
                    self.clippingView.addSubview(loadingProgressView)
                }
                transition.setFrame(view: loadingProgressView, frame: CGRect(origin: CGPoint(x: loadingProgressInset, y: backgroundSize.height - loadingProgressSize.height), size: loadingProgressSize))
                transition.setAlpha(view: loadingProgressView, alpha: isActiveWithText ? 0.0 : 1.0)
            }
            
            self.readingProgressView.backgroundColor =  theme.rootController.navigationBar.primaryTextColor.withMultipliedAlpha(0.07)
            self.readingProgressView.frame = CGRect(origin: .zero, size: CGSize(width: backgroundSize.width * params.readingProgress, height: backgroundSize.height))
            transition.setAlpha(view: self.readingProgressView, alpha: isActiveWithText ? 0.0 : 1.0)
        }

        /// Relay's bottom bar: the lock before a secure host (fades as the bar collapses) and the agent's purple dot in
        /// the collapsed capsule (docs/relay-browser-v2.md, 2.1). Neither exists in Telegram's top bar.
        private func updateRelayMarks(theme: PresentationTheme, showsLock: Bool, agentDot: Bool, titleFrame: CGRect, collapseFraction: CGFloat, isActive: Bool, transition: ComponentTransition) {
            if showsLock {
                let lockView: UIImageView
                if let current = self.relayLockView {
                    lockView = current
                } else {
                    lockView = UIImageView(image: UIImage(systemName: "lock.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.0, weight: .semibold)))
                    lockView.contentMode = .center
                    self.relayLockView = lockView
                    self.backgroundView.contentView.addSubview(lockView)
                }
                lockView.tintColor = theme.rootController.navigationSearchBar.inputPlaceholderTextColor
                let lockFrame = CGRect(x: titleFrame.minX - 16.0, y: titleFrame.midY - 8.0, width: 12.0, height: 16.0)
                transition.setFrame(view: lockView, frame: lockFrame)
                transition.setAlpha(view: lockView, alpha: isActive ? 0.0 : max(0.0, 1.0 - collapseFraction * 2.0))
            } else if let lockView = self.relayLockView {
                self.relayLockView = nil
                lockView.removeFromSuperview()
            }
            if agentDot {
                let dotView: UIView
                if let current = self.relayDotView {
                    dotView = current
                } else {
                    dotView = UIView()
                    dotView.backgroundColor = UIColor(red: 0x7B / 255.0, green: 0x61 / 255.0, blue: 0xFF / 255.0, alpha: 1.0)
                    dotView.layer.cornerRadius = 3.5
                    dotView.isUserInteractionEnabled = false
                    self.relayDotView = dotView
                    self.backgroundView.contentView.addSubview(dotView)
                }
                transition.setFrame(view: dotView, frame: CGRect(x: titleFrame.minX - 13.0, y: titleFrame.midY - 3.5, width: 7.0, height: 7.0))
                transition.setAlpha(view: dotView, alpha: isActive ? 0.0 : collapseFraction)
            } else if let dotView = self.relayDotView {
                self.relayDotView = nil
                dotView.removeFromSuperview()
            }
        }
    }

    func makeView() -> View {
        return View()
    }

    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<BrowserNavigationBarEnvironment>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, environment: environment, transition: transition)
    }
}
