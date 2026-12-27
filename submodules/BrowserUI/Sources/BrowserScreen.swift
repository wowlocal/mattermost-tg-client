import Foundation
import RelayBrowserKit
import LottieSettings
import UIKit
import SwiftSignalKit
import Display
import TelegramCore
import TelegramPresentationData
import ComponentFlow
import ViewControllerComponent
import AccountContext
import ContextUI
import UndoUI
import BundleIconComponent
import TelegramUIPreferences
import OpenInExternalAppUI
import MultilineTextComponent
import MinimizedContainer
import InstantPageUI
import NavigationStackComponent
import LottieComponent
import WebKit
import GlassBarButtonComponent

private let settingsTag = GenericComponentViewTag()

private final class BrowserScreenComponent: CombinedComponent {
    typealias EnvironmentType = ViewControllerComponentContainer.Environment
    
    let context: AccountContext
    let contentState: BrowserContentState?
    let presentationState: BrowserPresentationState
    let toolbarMode: BrowserToolbarMode
    let canShare: Bool
    let performAction: ActionSlot<BrowserScreen.Action>
    let performHoldAction: (UIView, ContextGesture?, BrowserScreen.Action) -> Void
    let panelCollapseFraction: CGFloat
    /// Relay's bottom chrome (docs/relay-browser-v2.md, 2.1): the header's controls in one bar at the bottom
    /// (`BrowserScreen.relayBottomChrome`, a web page on a phone, find in page closed); the header keeps only the
    /// status bar's backdrop.
    let relayBottomChrome: Bool
    /// The agent's panel is docked: its dot in the collapsed host capsule.
    let relayAgentDot: Bool
    /// ⧉ in the bar (`BrowserScreen.relayShowTabs` is set).
    let relayShowsTabs: Bool
    /// UI4-6: the person's open tabs, for ⧉.
    let relayTabCount: Int
    let relaySwipeResetToken: Int
    let relayStrings: AgentStrings
    /// The address is edited over the start page: the app's suggestions show instead of Telegram's address list
    /// (`BrowserScreen.relayTypingFactory`, docs/relay-browser-v2.md, 3.3).
    let relayStartTyping: Bool
    
    init(
        context: AccountContext,
        contentState: BrowserContentState?,
        presentationState: BrowserPresentationState,
        toolbarMode: BrowserToolbarMode,
        canShare: Bool,
        performAction: ActionSlot<BrowserScreen.Action>,
        performHoldAction: @escaping (UIView, ContextGesture?, BrowserScreen.Action) -> Void,
        panelCollapseFraction: CGFloat,
        relayBottomChrome: Bool = false,
        relayAgentDot: Bool = false,
        relayShowsTabs: Bool = false,
        relayTabCount: Int = 0,
        relaySwipeResetToken: Int = 0,
        relayStrings: AgentStrings = AgentStrings(.en),
        relayStartTyping: Bool = false
    ) {
        self.context = context
        self.contentState = contentState
        self.presentationState = presentationState
        self.toolbarMode = toolbarMode
        self.canShare = canShare
        self.performAction = performAction
        self.performHoldAction = performHoldAction
        self.panelCollapseFraction = panelCollapseFraction
        self.relayBottomChrome = relayBottomChrome
        self.relayAgentDot = relayAgentDot
        self.relayShowsTabs = relayShowsTabs
        self.relayTabCount = relayTabCount
        self.relaySwipeResetToken = relaySwipeResetToken
        self.relayStrings = relayStrings
        self.relayStartTyping = relayStartTyping
    }
    
    static func ==(lhs: BrowserScreenComponent, rhs: BrowserScreenComponent) -> Bool {
        if lhs.context !== rhs.context {
            return false
        }
        if lhs.contentState != rhs.contentState {
            return false
        }
        if lhs.presentationState != rhs.presentationState {
            return false
        }
        if lhs.toolbarMode != rhs.toolbarMode {
            return false
        }
        if lhs.canShare != rhs.canShare {
            return false
        }
        if lhs.panelCollapseFraction != rhs.panelCollapseFraction {
            return false
        }
        if lhs.relayBottomChrome != rhs.relayBottomChrome || lhs.relayAgentDot != rhs.relayAgentDot || lhs.relayShowsTabs != rhs.relayShowsTabs || lhs.relayTabCount != rhs.relayTabCount || lhs.relaySwipeResetToken != rhs.relaySwipeResetToken || lhs.relayStrings != rhs.relayStrings || lhs.relayStartTyping != rhs.relayStartTyping {
            return false
        }
        return true
    }
    
    final class State: ComponentState {
    }
    
    func makeState() -> State {
        return State()
    }
    
    static var body: Body {
        let navigationBar = Child(BrowserNavigationBarComponent.self)
        let sideColumnCloseButton = Child(GlassBarButtonComponent.self)
        let toolbar = Child(BrowserToolbarComponent.self)
        let relayBar = Child(RelayBrowserBottomBarComponent.self)
        let addressList = Child(BrowserAddressListComponent.self)
        
        let navigationBarExternalState = BrowserNavigationBarComponent.ExternalState()
        
        let moreButtonPlayOnce = ActionSlot<Void>()
        
        return { context in
            let environment = context.environment[ViewControllerComponentContainer.Environment.self].value
            let performAction = context.component.performAction
            let performHoldAction = context.component.performHoldAction
            
            let isTablet = environment.metrics.isTablet
            // Relay: not for the blank start page either (nothing to open elsewhere).
            let relayStartURL = context.component.contentState?.url ?? ""
            let canOpenIn = !(context.component.contentState?.url.hasPrefix("tonsite") ?? false) && !(context.component.contentState?.contentType == .webPage && (relayStartURL.isEmpty || relayStartURL == "about:blank"))
            
            var navigationContent: AnyComponentWithIdentity<BrowserNavigationBarEnvironment>?
            var navigationLeftItems: [AnyComponentWithIdentity<Empty>]
            var navigationRightItems: [AnyComponentWithIdentity<Empty>]
            var showsSideColumnClose = false
            if context.component.presentationState.isSearching {
                navigationContent = AnyComponentWithIdentity(
                    id: "search",
                    component: AnyComponent(
                        SearchBarContentComponent(
                            theme: environment.theme,
                            strings: environment.strings,
                            performAction: performAction
                        )
                    )
                )
                navigationLeftItems = []
                navigationRightItems = []
            } else {
                switch context.component.toolbarMode {
                case .webPage:
                    navigationContent = AnyComponentWithIdentity(
                        id: "addressBar",
                        component: AnyComponent(
                            AddressBarContentComponent(
                                theme: environment.theme,
                                strings: environment.strings,
                                metrics: environment.metrics,
                                url: context.component.contentState?.url ?? "",
                                isSecure: context.component.contentState?.isSecure ?? false,
                                isExpanded: context.component.presentationState.addressFocused,
                                readingProgress: context.component.contentState?.readingProgress ?? 0.0,
                                loadingProgress: context.component.contentState?.estimatedProgress,
                                performAction: performAction
                            )
                        )
                    )
                case .instantPage, .document, .markdown:
                    let title = context.component.contentState?.title ?? ""
                    navigationContent = AnyComponentWithIdentity(
                        id: "titleBar_\(title)",
                        component: AnyComponent(
                            TitleBarContentComponent(
                                theme: environment.theme,
                                title: title,
                                readingProgress: context.component.contentState?.readingProgress ?? 0.0,
                                loadingProgress: context.component.contentState?.estimatedProgress
                            )
                        )
                    )
                }
               
                if context.component.presentationState.addressFocused && !isTablet {
                    navigationLeftItems = []
                    navigationRightItems = []
                } else {
                    navigationLeftItems = [
                        AnyComponentWithIdentity(
                            id: "close",
                            component: AnyComponent(
                                Button(
                                    content: AnyComponent(
                                        BundleIconComponent(
                                            name: "Navigation/Close",
                                            tintColor: environment.theme.chat.inputPanel.panelControlColor
                                        )
                                    ),
                                    action: {
                                        performAction.invoke(.close)
                                    }
                                ).minSize(CGSize(width: 44.0, height: 44.0))
                            )
                        )
                    ]
                    if environment.sideColumnNavigationButtonFrame != nil {
                        // iPhone Duo: the close button goes in the side strip (added after the bar below), not in
                        // the bar's row.
                        navigationLeftItems.removeAll()
                        showsSideColumnClose = true
                    }

                    if isTablet {
//                        #if DEBUG
//                        navigationLeftItems.append(
//                            AnyComponentWithIdentity(
//                                id: "minimize",
//                                component: AnyComponent(
//                                    Button(
//                                        content: AnyComponent(
//                                            BundleIconComponent(
//                                                name: "Media Gallery/PictureInPictureButton",
//                                                tintColor: environment.theme.rootController.navigationBar.accentTextColor
//                                            )
//                                        ),
//                                        action: {
//                                            performAction.invoke(.close)
//                                        }
//                                    )
//                                )
//                            )
//                        )
//                        #endif
                        if context.component.toolbarMode != .markdown {
                            let canGoBack = context.component.contentState?.canGoBack ?? false
                            let canGoForward = context.component.contentState?.canGoForward ?? false
                            navigationLeftItems.append(
                                AnyComponentWithIdentity(
                                    id: "back",
                                    component: AnyComponent(
                                        Button(
                                            content: AnyComponent(
                                                BundleIconComponent(
                                                    name: "Instant View/Back",
                                                    tintColor: environment.theme.chat.inputPanel.panelControlColor.withAlphaComponent(canGoBack ? 1.0 : 0.4)
                                                )
                                            ),
                                            action: {
                                                performAction.invoke(.navigateBack)
                                            }
                                        ).minSize(CGSize(width: 44.0, height: 44.0))
                                    )
                                )
                            )
                            navigationLeftItems.append(
                                AnyComponentWithIdentity(
                                    id: "forward",
                                    component: AnyComponent(
                                        Button(
                                            content: AnyComponent(
                                                BundleIconComponent(
                                                    name: "Instant View/Forward",
                                                    tintColor: environment.theme.chat.inputPanel.panelControlColor.withAlphaComponent(canGoForward ? 1.0 : 0.4)
                                                )
                                            ),
                                            action: {
                                                performAction.invoke(.navigateForward)
                                            }
                                        ).minSize(CGSize(width: 44.0, height: 44.0))
                                    )
                                )
                            )
                        }
                    }
                    
                    navigationRightItems = [
                        AnyComponentWithIdentity(
                            id: "settings",
                            component: AnyComponent(
                                Button(
                                    content: AnyComponent(
                                        LottieComponent(
                                            content: LottieComponent.AppBundleContent(
                                                name: "anim_morewide"
                                            ),
                                            color: environment.theme.chat.inputPanel.panelControlColor,
                                            size: CGSize(width: 34.0, height: 34.0),
                                            playOnce: moreButtonPlayOnce,
                                            lottieSettings: context.component.context.lottieRenderingSettings
                                        )
                                    ),
                                    action: {
                                        performAction.invoke(.openSettings)
                                        moreButtonPlayOnce.invoke(Void())
                                    }
                                ).minSize(CGSize(width: 44.0, height: 44.0)).tagged(settingsTag)
                            )
                        )
                    ]
                    
                    if isTablet {
                        if context.component.toolbarMode != .markdown, BrowserScreen.relayShowTabs != nil {
                            // Relay on iPad: ⧉ (the tab overview) where Telegram has its bookmarks: the overview and its
                            // «+» were unreachable on iPad, and Relay's favourites replace the bookmarks (QA iPad).
                            navigationRightItems.insert(
                                AnyComponentWithIdentity(
                                    id: "relay-tabs",
                                    component: AnyComponent(
                                        Button(
                                            content: AnyComponent(
                                                Image(
                                                    image: UIImage(systemName: "square.on.square", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19.0, weight: .medium))?.withRenderingMode(.alwaysTemplate),
                                                    tintColor: environment.theme.chat.inputPanel.panelControlColor,
                                                    contentMode: .center
                                                )
                                            ),
                                            action: {
                                                performAction.invoke(.relayShowTabs)
                                            }
                                        ).minSize(CGSize(width: 44.0, height: 44.0))
                                    )
                                ),
                                at: 0
                            )
                        } else if context.component.toolbarMode != .markdown {
                            navigationRightItems.insert(
                                AnyComponentWithIdentity(
                                    id: "bookmarks",
                                    component: AnyComponent(
                                        Button(
                                            content: AnyComponent(
                                                BundleIconComponent(
                                                    name: "Instant View/Bookmark",
                                                    tintColor: environment.theme.chat.inputPanel.panelControlColor
                                                )
                                            ),
                                            action: {
                                                performAction.invoke(.openBookmarks)
                                            }
                                        ).minSize(CGSize(width: 44.0, height: 44.0))
                                    )
                                ),
                                at: 0
                            )
                        }
                        if context.component.canShare {
                            navigationRightItems.insert(
                                AnyComponentWithIdentity(
                                    id: "share",
                                    component: AnyComponent(
                                        Button(
                                            content: AnyComponent(
                                                BundleIconComponent(
                                                    name: "Instant View/Share",
                                                    tintColor: environment.theme.chat.inputPanel.panelControlColor
                                                )
                                            ),
                                            action: {
                                                performAction.invoke(.share)
                                            }
                                        ).minSize(CGSize(width: 44.0, height: 44.0))
                                    )
                                ),
                                at: 0
                            )
                        }
                        if canOpenIn {
                            navigationRightItems.append(
                                AnyComponentWithIdentity(
                                    id: "openIn",
                                    component: AnyComponent(
                                        Button(
                                            content: AnyComponent(
                                                BundleIconComponent(
                                                    name: "Instant View/Browser",
                                                    tintColor: environment.theme.chat.inputPanel.panelControlColor
                                                )
                                            ),
                                            action: {
                                                performAction.invoke(.openIn)
                                            }
                                        ).minSize(CGSize(width: 44.0, height: 44.0))
                                    )
                                )
                            )
                        }
                    }
                }
            }
            
            let collapseFraction = context.component.presentationState.isSearching ? 0.0 : context.component.panelCollapseFraction
            
            // Relay's bottom chrome: the header keeps only the status bar's height (its backdrop is the screen's, the
            // page's colour); everything else is in the bottom bar, the close button too (⋯ → Закрыть).
            let relayBottom = context.component.relayBottomChrome
            if relayBottom {
                navigationContent = nil
                navigationLeftItems = []
                navigationRightItems = []
                showsSideColumnClose = false
            }
            
            // Relay (pipeline BROW-046): the top bar's buttons (iPad keeps Telegram's top chrome) named for VoiceOver in
            // Telegram's language, with the bottom bar's identifiers.
            let relayCanGoBack = context.component.contentState?.canGoBack ?? false
            let relayCanGoForward = context.component.contentState?.canGoForward ?? false
            let relayItemAccessibility: [AnyHashable: BrowserNavigationBarComponent.ItemAccessibility] = [
                "close": .init(label: environment.strings.Common_Close, identifier: "relay-browser-close"),
                "back": .init(label: environment.strings.Common_Back, identifier: "relay-browser-back", enabled: relayCanGoBack),
                "forward": .init(label: context.component.relayStrings.goForward, identifier: "relay-browser-forward", enabled: relayCanGoForward),
                "settings": .init(label: context.component.relayStrings.menu, identifier: "relay-browser-menu"),
                "relay-tabs": .init(label: context.component.relayStrings.tabs, identifier: "relay-browser-tabs"),
                "bookmarks": .init(label: environment.strings.WebBrowser_Bookmarks_Title, identifier: "relay-browser-bookmarks"),
                "share": .init(label: environment.strings.WebBrowser_Share, identifier: "relay-browser-share"),
                "openIn": .init(label: environment.strings.Web_OpenExternal, identifier: "relay-browser-open-in")
            ]
            let navigationBar = navigationBar.update(
                component: BrowserNavigationBarComponent(
                    theme: environment.theme,
                    topInset: environment.statusBarHeight,
                    height: relayBottom ? 0.0 : environment.navigationHeight - environment.statusBarHeight + 8.0,
                    leftInset: environment.safeInsets.left,
                    rightInset: environment.safeInsets.right,
                    trailingButtonsInset: environment.navigationBarTrailingButtonsInset,
                    metrics: environment.metrics,
                    externalState: navigationBarExternalState,
                    leftItems: navigationLeftItems,
                    rightItems: navigationRightItems,
                    itemAccessibility: relayItemAccessibility,
                    centerItem: navigationContent,
                    collapseFraction: relayBottom ? 0.0 : collapseFraction,
                    activate: {
                        performAction.invoke(.expand)
                    }
                ),
                availableSize: context.availableSize,
                transition: context.transition
            )
            
            let toolbarContent: AnyComponentWithIdentity<Empty>?
            if context.component.presentationState.isSearching {
                toolbarContent = AnyComponentWithIdentity(
                    id: "search",
                    component: AnyComponent(
                        SearchToolbarContentComponent(
                            theme: environment.theme,
                            strings: environment.strings,
                            index: context.component.presentationState.searchResultIndex,
                            count: context.component.presentationState.searchResultCount,
                            isEmpty: context.component.presentationState.searchQueryIsEmpty,
                            performAction: performAction
                        )
                    )
                )
            } else {
                toolbarContent = AnyComponentWithIdentity(
                    id: "navigation",
                    component: AnyComponent(
                        NavigationToolbarContentComponent(
                            theme: environment.theme,
                            canGoBack: context.component.contentState?.canGoBack ?? false,
                            canGoForward: context.component.contentState?.canGoForward ?? false,
                            canOpenIn: canOpenIn,
                            canShare: context.component.canShare,
                            mode: context.component.toolbarMode,
                            performAction: performAction,
                            performHoldAction: performHoldAction
                        )
                    )
                )
            }
            
            let toolbarBottomInset: CGFloat
            if context.component.presentationState.isSearching && environment.inputHeight > 0.0 {
                toolbarBottomInset = environment.inputHeight
            } else {
                toolbarBottomInset = environment.safeInsets.bottom
            }
            
            // Relay: the bottom bar rides on the keyboard while its address is edited (as find in page does).
            let relayBarBottomInset: CGFloat = context.component.presentationState.addressFocused && environment.inputHeight > 0.0 ? environment.inputHeight : environment.safeInsets.bottom
            
            if isTablet && !context.component.presentationState.isSearching {
                
            } else if relayBottom {
                // Added after the address list (below), so the list opens above it, not over it.
            } else {
                // The bottom toolbar spans iPhone Duo's side strip; it keeps clear only of a corner block at the bottom.
                let toolbarSideInsets = environment.bottomEdgeSideInsets()
                let toolbar = toolbar.update(
                    component: BrowserToolbarComponent(
                        theme: environment.theme,
                        bottomInset: toolbarBottomInset,
                        leftInset: toolbarSideInsets.left,
                        rightInset: toolbarSideInsets.right,
                        item: toolbarContent,
                        collapseFraction: 0.0
                    ),
                    availableSize: context.availableSize,
                    transition: context.transition
                )
                context.add(toolbar
                    .position(CGPoint(x: context.availableSize.width / 2.0, y: context.availableSize.height - toolbar.size.height / 2.0 + toolbar.size.height * collapseFraction))
                    .appear(ComponentTransition.Appear { _, view, transition in
                        transition.animatePosition(view: view, from: CGPoint(x: 0.0, y: view.frame.height), to: CGPoint(), additive: true)
                    })
                    .disappear(ComponentTransition.Disappear { view, transition, completion in
                        transition.animatePosition(view: view, from: CGPoint(), to: CGPoint(x: 0.0, y: view.frame.height), additive: true, completion: { _ in
                            completion()
                        })
                    })
                )
            }
            
            if context.component.presentationState.addressFocused && !(context.component.relayStartTyping && !isTablet) {
                let controller = environment.controller
                let addressList = addressList.update(
                    component: BrowserAddressListComponent(
                        context: context.component.context,
                        theme: environment.theme,
                        strings: environment.strings,
                        insets: UIEdgeInsets(top: 0.0, left: environment.safeInsets.left, bottom: 0.0, right: environment.safeInsets.right),
                        metrics: environment.metrics,
                        addressBarFrame: navigationBarExternalState.centerItemFrame,
                        navigationBarHeight: navigationBar.size.height,
                        performAction: performAction,
                        presentInGlobalOverlay: { c in
                            controller()?.presentInGlobalOverlay(c)
                        },
                        relayBottomInset: relayBottom ? BrowserChromeInsets.relayBarHeight + relayBarBottomInset : nil
                    ),
                    availableSize: context.availableSize,
                    transition: context.transition
                )
                
                if isTablet {
                    context.add(addressList
                        .position(CGPoint(x: context.availableSize.width / 2.0, y: context.availableSize.height / 2.0))
                        .appear(.default(alpha: true))
                        .disappear(.default(alpha: true))
                    )
                } else {
                    context.add(addressList
                        .position(CGPoint(x: context.availableSize.width / 2.0, y: addressList.size.height / 2.0))
                        .clipsToBounds(true)
                        .appear(.default(alpha: true))
                        .disappear(.default(alpha: true))
                    )
                }
            }
            
            if relayBottom {
                // The row spans iPhone Duo's side strip, clear only of a bottom corner block, like the toolbar it
                // replaces.
                let relayBarSideInsets = environment.bottomEdgeSideInsets()
                let relayBar = relayBar.update(
                    component: RelayBrowserBottomBarComponent(
                        theme: environment.theme,
                        strings: environment.strings,
                        relayStrings: context.component.relayStrings,
                        metrics: environment.metrics,
                        lottieSettings: context.component.context.lottieRenderingSettings,
                        url: context.component.contentState?.url ?? "",
                        isSecure: context.component.contentState?.isSecure ?? false,
                        readingProgress: context.component.contentState?.readingProgress ?? 0.0,
                        loadingProgress: context.component.contentState?.estimatedProgress,
                        isEditing: context.component.presentationState.addressFocused,
                        canGoBack: context.component.contentState?.canGoBack ?? false,
                        showsTabs: context.component.relayShowsTabs,
                        // rc-3 BROW-073: ⌄, the sheet's swipe down as a button in thumb reach.
                        showsMinimize: (environment.controller() as? BrowserScreen)?.isMinimizable ?? true,
                        tabCount: context.component.relayTabCount,
                        agentDot: context.component.relayAgentDot,
                        collapseFraction: collapseFraction,
                        bottomInset: relayBarBottomInset,
                        leftInset: relayBarSideInsets.left,
                        rightInset: relayBarSideInsets.right,
                        moreTag: settingsTag,
                        performAction: performAction,
                        // Not at regular width (an unfolded iPhone Duo): no tab strip there (review nit).
                        tabNeighbor: BrowserScreen.relayTabNeighbor == nil || environment.metrics.widthClass == .regular ? nil : { next in
                            guard let screen = environment.controller() as? BrowserScreen else {
                                return nil
                            }
                            return BrowserScreen.relayTabNeighbor?(screen, next)
                        },
                        performHoldAction: { view, action in
                            performHoldAction(view, nil, action)
                        },
                        swipeResetToken: context.component.relaySwipeResetToken
                    ),
                    availableSize: context.availableSize,
                    transition: context.transition
                )
                context.add(relayBar
                    .position(CGPoint(x: context.availableSize.width / 2.0, y: context.availableSize.height - relayBar.size.height / 2.0))
                    .appear(ComponentTransition.Appear { _, view, transition in
                        transition.animatePosition(view: view, from: CGPoint(x: 0.0, y: view.frame.height), to: CGPoint(), additive: true)
                    })
                    .disappear(ComponentTransition.Disappear { view, transition, completion in
                        transition.animatePosition(view: view, from: CGPoint(), to: CGPoint(x: 0.0, y: view.frame.height), additive: true, completion: { _ in
                            completion()
                        })
                    })
                )
            }
            
            context.add(navigationBar
                .position(CGPoint(x: context.availableSize.width / 2.0, y: navigationBar.size.height / 2.0))
            )

            // iPhone Duo: the bar's close button, centred in the side strip's navigation button frame, above the bar.
            // It fades as the bar collapses, as it did in the bar.
            if showsSideColumnClose, let sideColumnFrame = environment.sideColumnNavigationButtonFrame {
                let sideColumnCloseButton = sideColumnCloseButton.update(
                    component: GlassBarButtonComponent(
                        size: CGSize(width: 44.0, height: 44.0),
                        backgroundColor: nil,
                        isDark: environment.theme.overallDarkAppearance,
                        state: .glass,
                        component: AnyComponentWithIdentity(id: "close", component: AnyComponent(
                            BundleIconComponent(name: "Navigation/Close", tintColor: environment.theme.chat.inputPanel.panelControlColor)
                        )),
                        action: { _ in
                            performAction.invoke(.close)
                        }
                    ),
                    availableSize: CGSize(width: 44.0, height: 44.0),
                    transition: context.transition
                )
                context.add(sideColumnCloseButton
                    .position(CGPoint(x: sideColumnFrame.midX, y: sideColumnFrame.midY))
                    .opacity(1.0 - collapseFraction)
                )
            }

            return context.availableSize
        }
    }
}

struct BrowserPresentationState: Equatable {
    struct FontState: Equatable {
        var size: Int32
        var isSerif: Bool
    }
    var fontState: FontState
    var isSearching: Bool
    var searchResultIndex: Int
    var searchResultCount: Int
    var searchQueryIsEmpty: Bool
    var addressFocused: Bool
}

public class BrowserScreen: ViewController, MinimizableController {
    enum Action {
        case close
        case reload
        case stop
        case navigateBack
        case navigateForward
        case share
        case minimize
        case openIn
        case openSettings
        case updateSearchActive(Bool)
        case updateSearchQuery(String)
        case scrollToPreviousSearchResult
        case scrollToNextSearchResult
        case decreaseFontSize
        case increaseFontSize
        case resetFontSize
        case updateFontIsSerif(Bool)
        case toggleInstantView(Bool)
        case addBookmark
        case openBookmarks
        case openAddressBar
        case closeAddressBar
        case navigateTo(String, Bool)
        case expand
        case saveToFiles
        /// Relay: ⧉ in the bottom bar (`BrowserScreen.relayShowTabs`).
        case relayShowTabs
        /// Relay: the address field's text changed while it is edited (the start page's suggestions follow it).
        case relayAddressQuery(String)
        /// Relay browser UI v4 (UI4-1): a swipe on the bottom address bar to the tab after (`true`) or before this one.
        case relaySwitchTab(Bool)
    }

    final class Node: ViewControllerTracingNode {
        private weak var controller: BrowserScreen?
        private let context: AccountContext
        
        private let contentContainerView = UIView()
        fileprivate let contentNavigationContainer = ComponentView<Empty>()
        private(set) var content: [BrowserContent] = []
        fileprivate var contentState: BrowserContentState?
        private var contentStateDisposable = MetaDisposable()
        
        private var presentationState: BrowserPresentationState
        
        private let performAction = ActionSlot<BrowserScreen.Action>()
        /// Relay browser UI v4: bumped when a committed bar swipe did not switch tabs.
        fileprivate var relaySwipeResetToken = 0

        /// Relay: focuses the address field (`BrowserScreen.relayFocusAddressOnAppear`).
        func relayOpenAddressBar() {
            self.performAction.invoke(.openAddressBar)
        }

        func relayCloseAddressBar() {
            self.performAction.invoke(.closeAddressBar)
        }
        
        fileprivate let componentHost = ComponentView<ViewControllerComponentContainer.Environment>()
        
        private var presentationData: PresentationData
        private var presentationDataDisposable: Disposable?
        private var validLayout: (ContainerViewLayout, CGFloat)?

        private var isMarkdownDocument: Bool {
            guard let controller = self.controller else {
                return false
            }
            if case .markdownDocument = controller.subject {
                return true
            } else {
                return false
            }
        }
        private var isMarkdownTopLevelContent: Bool {
            return self.isMarkdownDocument && self.content.count <= 1
        }

        private var isMarkdownInstantPageContent: Bool {
            return self.isMarkdownTopLevelContent && self.content.last is BrowserInstantPageContent
        }

        private var toolbarMode: BrowserToolbarMode {
            if self.isMarkdownInstantPageContent {
                return .markdown
            }
            switch self.contentState?.contentType {
            case .document:
                return .document
            case .webPage:
                return .webPage
            case .instantPage:
                return .instantPage
            case .none:
                if self.content.last is BrowserDocumentContent || self.content.last is BrowserPdfContent {
                    return .document
                } else {
                    return .instantPage
                }
            }
        }

        init(controller: BrowserScreen) {
            self.context = controller.context
            self.controller = controller
            self.presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
            
            self.presentationState = BrowserPresentationState(
                fontState: BrowserPresentationState.FontState(size: 100, isSerif: false),
                isSearching: false, 
                searchResultIndex: 0,
                searchResultCount: 0,
                searchQueryIsEmpty: true,
                addressFocused: false
            )
                                                
            super.init()
            
            self.pushContent(controller.subject, transition: .immediate)
            // RELAY: the empty start page (about:blank) is not a visit.
            var isBlankStart = false
            if case let .webPage(url) = controller.subject, url == "about:blank" {
                isBlankStart = true
            }
            if let content = self.content.last, !self.isMarkdownDocument, !isBlankStart {
                content.addToRecentlyVisited()
            }
            
            self.performAction.connect { [weak self] action in
                guard let self, let content = self.content.last, let url = self.contentState?.url else {
                    return
                }
                switch action {
                case .close:
                    // Relay: ✕ on a page an agent drives asks first (docs/relay-browser-v2.md, review 14).
                    if let controller = self.controller, BrowserScreen.relayCloseOverride?(controller) == true {
                        return
                    }
                    self.controller?.dismiss()
                case .reload:
                    content.reload()
                case .stop:
                    content.stop()
                case .navigateBack:
                    if content.currentState.canGoBack {
                        content.navigateBack()
                    } else {
                        self.popContent(transition: .spring(duration: 0.4))
                    }
                case .navigateForward:
                    content.navigateForward()
                case .share:
                    let presentationData = self.presentationData
                    let subject: ShareControllerSubject
                    var isDocument = false
                    if let controller = self.controller {
                        switch controller.subject {
                        case let .document(file, _), let .pdfDocument(file, _):
                            subject = .media(file.abstract, nil)
                            isDocument = true
                        case let .markdownDocument(file, _):
                            if self.isMarkdownTopLevelContent {
                                subject = .media(file.abstract, nil)
                                isDocument = true
                            } else if let content = self.content.last {
                                if let documentContent = content as? BrowserDocumentContent {
                                    subject = .media(documentContent.file.abstract, nil)
                                    isDocument = true
                                } else if let documentContent = content as? BrowserPdfContent {
                                    subject = .media(documentContent.file.abstract, nil)
                                    isDocument = true
                                } else {
                                    subject = .url(url)
                                }
                            } else {
                                subject = .url(url)
                            }
                        default:
                            if let content = self.content.last {
                                if let documentContent = content as? BrowserDocumentContent {
                                    subject = .media(documentContent.file.abstract, nil)
                                    isDocument = true
                                } else if let documentContent = content as? BrowserPdfContent {
                                    subject = .media(documentContent.file.abstract, nil)
                                    isDocument = true
                                } else {
                                    subject = .url(url)
                                }
                            } else {
                                subject = .url(url)
                            }
                        }
                    } else if let content = self.content.last {
                        if let documentContent = content as? BrowserDocumentContent {
                            subject = .media(documentContent.file.abstract, nil)
                            isDocument = true
                        } else if let documentContent = content as? BrowserPdfContent {
                            subject = .media(documentContent.file.abstract, nil)
                            isDocument = true
                        } else {
                            subject = .url(url)
                        }
                    } else {
                        subject = .url(url)
                    }
                    let shareController = self.context.sharedContext.makeShareController(context: self.context, params: ShareControllerParams(subject: subject, actionCompleted: { [weak self] in
                        self?.controller?.present(UndoOverlayController(presentationData: presentationData, content: .linkCopied(title: nil, text: presentationData.strings.Conversation_LinkCopied), elevatedLayout: false, animateInAsReplacement: false, action: { _ in return false }), in: .window(.root))
                    }, completed: { [weak self] peerIds in
                        guard let self else {
                            return
                        }
                        let _ = (self.context.engine.data.get(
                            EngineDataList(
                                peerIds.map(TelegramEngine.EngineData.Item.Peer.Peer.init)
                            )
                        )
                        |> deliverOnMainQueue).startStandalone(next: { [weak self] peerList in
                            guard let self else {
                                return
                            }

                            let peers = peerList.compactMap { $0 }
                            let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }

                            let text: String
                            var savedMessages = false
                            if peerIds.count == 1, let peerId = peerIds.first, peerId == self.context.account.peerId && !isDocument {
                                text = presentationData.strings.WebBrowser_LinkAddedToBookmarks
                                savedMessages = true
                            } else {
                                if peers.count == 1, let peer = peers.first {
                                    let peerName = peer.id == self.context.account.peerId ? presentationData.strings.DialogList_SavedMessages : peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
                                    text = isDocument ? presentationData.strings.WebBrowser_FileForwardTooltip_Chat_One(peerName).string : presentationData.strings.WebBrowser_LinkForwardTooltip_Chat_One(peerName).string
                                    savedMessages = peer.id == self.context.account.peerId
                                } else if peers.count == 2, let firstPeer = peers.first, let secondPeer = peers.last {
                                    let firstPeerName = firstPeer.id == self.context.account.peerId ? presentationData.strings.DialogList_SavedMessages : firstPeer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
                                    let secondPeerName = secondPeer.id == self.context.account.peerId ? presentationData.strings.DialogList_SavedMessages : secondPeer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
                                    text = isDocument ? presentationData.strings.WebBrowser_FileForwardTooltip_TwoChats_One(firstPeerName, secondPeerName).string : presentationData.strings.WebBrowser_LinkForwardTooltip_TwoChats_One(firstPeerName, secondPeerName).string
                                } else if let peer = peers.first {
                                    let peerName = peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
                                    text = isDocument ? presentationData.strings.WebBrowser_FileForwardTooltip_ManyChats_One(peerName, "\(peers.count - 1)").string : presentationData.strings.WebBrowser_LinkForwardTooltip_ManyChats_One(peerName, "\(peers.count - 1)").string
                                } else {
                                    text = ""
                                }
                            }

                            self.controller?.present(UndoOverlayController(presentationData: presentationData, content: .forward(savedMessages: savedMessages, text: text), elevatedLayout: false, animateInAsReplacement: true, action: { [weak self] action in
                                if savedMessages, let self, action == .info {
                                    let _ = (self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.context.account.peerId))
                                    |> deliverOnMainQueue).start(next: { [weak self] peer in
                                        guard let self, let peer else {
                                            return
                                        }
                                        guard let navigationController = self.controller?.navigationController as? NavigationController else {
                                            return
                                        }
                                        self.minimize()
                                        self.context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: self.context, chatLocation: .peer(peer), forceOpenChat: true))
                                    })
                                }
                                return false
                            }), in: .current)
                        })
                    }))
                    self.controller?.present(shareController, in: .window(.root))
                case .minimize:
                    if self.controller?.relayIsComingUp == true {
                        break
                    }
                    if let controller = self.controller, BrowserScreen.relayMinimizeOverride?(controller) == true {
                        break
                    }
                    self.minimize()
                case .openIn:
                    var processed = false
                    if let controller = self.controller {
                        switch controller.subject {
                        case let .document(file, canShare), let .pdfDocument(file, canShare), let .markdownDocument(file, canShare):
                            if case .markdownDocument = controller.subject, !self.isMarkdownTopLevelContent {
                                break
                            }
                            processed = true
                            controller.openDocument(file.media, canShare)
                        default:
                            break
                        }
                    }
                    if !processed {
                        self.context.sharedContext.applicationBindings.openUrl(url)
                    }
                case .openSettings:
                    self.openSettings()
                case let .updateSearchActive(active):
                    self.updatePresentationState(transition: .easeInOut(duration: 0.2), { state in
                        var updatedState = state
                        updatedState.isSearching = active
                        updatedState.searchQueryIsEmpty = true
                        return updatedState
                    })
                    if !active {
                        content.setSearch(nil, completion: nil)
                    }
                case let .updateSearchQuery(query):
                    content.setSearch(query, completion: { [weak self] count in
                        self?.updatePresentationState({ state in
                            var updatedState = state
                            updatedState.searchResultIndex = 0
                            updatedState.searchResultCount = count
                            updatedState.searchQueryIsEmpty = query.isEmpty
                            return updatedState
                        })
                    })
                case .scrollToPreviousSearchResult:
                    self.view.window?.endEditing(true)
                    content.scrollToPreviousSearchResult(completion: { [weak self] index, count in
                        self?.updatePresentationState({ state in
                            var updatedState = state
                            updatedState.searchResultIndex = index
                            updatedState.searchResultCount = count
                            return updatedState
                        })
                    })
                case .scrollToNextSearchResult:
                    self.view.window?.endEditing(true)
                    content.scrollToNextSearchResult(completion: { [weak self] index, count in
                        self?.updatePresentationState({ state in
                            var updatedState = state
                            updatedState.searchResultIndex = index
                            updatedState.searchResultCount = count
                            return updatedState
                        })
                    })
                case .decreaseFontSize:
                    self.updatePresentationState({ state in
                        var updatedState = state
                        switch state.fontState.size {
                        case 150:
                            updatedState.fontState.size = 125
                        case 125:
                            updatedState.fontState.size = 115
                        case 115:
                            updatedState.fontState.size = 100
                        case 100:
                            updatedState.fontState.size = 85
                        case 85:
                            updatedState.fontState.size = 75
                        case 75:
                            updatedState.fontState.size = 50
                        default:
                            updatedState.fontState.size = 50
                        }
                        return updatedState
                    })
                    content.updateFontState(self.presentationState.fontState)
                case .increaseFontSize:
                    self.updatePresentationState({ state in
                        var updatedState = state
                        switch state.fontState.size {
                        case 125:
                            updatedState.fontState.size = 150
                        case 115:
                            updatedState.fontState.size = 125
                        case 100:
                            updatedState.fontState.size = 115
                        case 85:
                            updatedState.fontState.size = 100
                        case 75:
                            updatedState.fontState.size = 85
                        case 50:
                            updatedState.fontState.size = 75
                        default:
                            updatedState.fontState.size = 150
                        }
                        return updatedState
                    })
                    content.updateFontState(self.presentationState.fontState)
                case .resetFontSize:
                    self.updatePresentationState({ state in
                        var updatedState = state
                        updatedState.fontState.size = 100
                        return updatedState
                    })
                    content.updateFontState(self.presentationState.fontState)
                case let .updateFontIsSerif(value):
                    self.updatePresentationState({ state in
                        var updatedState = state
                        updatedState.fontState.isSerif = value
                        return updatedState
                    })
                    content.updateFontState(self.presentationState.fontState)
                case let .toggleInstantView(enabled):
                    content.toggleInstantView(enabled)
                case .addBookmark:
                    if let content = self.content.last {
                        self.addBookmark(content.currentState.url, showArrow: true)
                    }
                case .openBookmarks:
                    self.openBookmarks()
                case .openAddressBar:
                    self.relayAddressQuery = ""
                    self.updatePresentationState(transition: .spring(duration: 0.4), { state in
                        var updatedState = state
                        updatedState.addressFocused = true
                        return updatedState
                    })
                case .closeAddressBar:
                    self.updatePresentationState(transition: .spring(duration: 0.4), { state in
                        var updatedState = state
                        updatedState.addressFocused = false
                        return updatedState
                    })
                case let .navigateTo(address, addToRecent):
                    self.relayStartPageLeavingSince = Date()
                    if let content = self.content.last as? BrowserWebContent {
                        content.navigateTo(address: address)
                        if addToRecent {
                            content.addToRecentlyVisited()
                        }
                    }
                    self.updatePresentationState(transition: .spring(duration: 0.4), { state in
                        var updatedState = state
                        updatedState.addressFocused = false
                        return updatedState
                    })
                case .expand:
                    if let content = self.content.last {
                        content.resetScrolling()
                    }
                case .saveToFiles:
                    if let content = self.content.last as? BrowserWebContent {
                        content.requestSaveToFiles()
                    }
                case .relayShowTabs:
                    if let controller = self.controller {
                        self.view.endEditing(true)
                        BrowserScreen.relayShowTabs?(controller)
                    }
                case let .relayAddressQuery(query):
                    self.relayAddressQuery = query
                    if let typing = self.relayTyping, !typing.isHidden {
                        typing.relayUpdate(query: query)
                    }
                case let .relaySwitchTab(next):
                    if let controller = self.controller {
                        self.view.endEditing(true)
                        if BrowserScreen.relaySwitchTab?(controller, next) != true {
                            // Nothing to switch to after all: the bar's strip comes back (review 5).
                            self.relaySwipeResetToken += 1
                            self.requestLayout(transition: .immediate)
                        }
                    }
                }
            }
            
            self.presentationDataDisposable = (controller.context.sharedContext.presentationData
            |> deliverOnMainQueue).start(next: { [weak self] presentationData in
                guard let self else {
                    return
                }
                self.presentationData = presentationData
                self.controller?.statusBar.statusBarStyle = presentationData.theme.rootController.statusBarStyle.style
                // Relay: the bottom chrome sets it again from the page's colour.
                self.relayStatusBarStyle = nil
                for content in self.content {
                    content.updatePresentationData(presentationData)
                }
                self.requestLayout(transition: .immediate)
            })
        }
        
        deinit {
            self.presentationDataDisposable?.dispose()
            self.contentStateDisposable.dispose()
        }
        
        override func didLoad() {
            super.didLoad()
            
            self.contentContainerView.clipsToBounds = true
            self.view.addSubview(self.contentContainerView)
            // Relay's bottom chrome: the status bar's backdrop in the page's colour (hidden otherwise).
            self.relayStatusBackdrop.isHidden = true
            self.relayStatusBackdrop.isUserInteractionEnabled = false
            self.view.addSubview(self.relayStatusBackdrop)
            // BROW-073: the sheet's top strip (hidden until a sheet with the bottom chrome lays it out).
            self.relaySheetGrabber.isHidden = true
            self.view.addSubview(self.relaySheetGrabber)
            // BROW-073: the person's fingers on the screen (the agent's page actions wait for them).
            self.view.addGestureRecognizer(self.relayTouchTracker)
        }

        /// Touches on the browser, watched without taking part (`RelayPersonTouchTracker`).
        let relayTouchTracker = RelayPersonTouchTracker()
        
        func updatePresentationState(transition: ComponentTransition = .immediate, _ f: (BrowserPresentationState) -> BrowserPresentationState) {
            self.presentationState = f(self.presentationState)
            self.requestLayout(transition: transition)
        }
        
        func pushContent(_ content: BrowserScreen.Subject, additionalContent: BrowserContent? = nil, transition: ComponentTransition) {
            let browserContent: BrowserContent
            switch content {
            case let .webPage(url):
                let webContent = BrowserWebContent(context: self.context, presentationData: self.presentationData, url: url, preferredConfiguration: self.controller?.preferredConfiguration)
                // Relay (docs/relay-agent-offscreen.md): an agent's page on the stage raises nothing over the person's
                // screen, and the pages it opens go on the stage too.
                webContent.relayHeadless = self.controller?.relayHeadless ?? false
                webContent.relayOpenOffscreen = { [weak self] url, configuration in
                    guard let controller = self?.controller else {
                        return nil
                    }
                    return BrowserScreen.relayOpenOffscreen?(controller, url, configuration)
                }
                webContent.cancelInteractiveTransitionGestures = { [weak self] in
                    if let self, let view = self.controller?.view {
                        cancelInteractiveTransitionGestures(view: view)
                    }
                }
                browserContent = webContent
                self.controller?.preferredConfiguration = nil
            case let .instantPage(webPage, anchor, sourceLocation, preloadedResouces):
                let instantPageContent = BrowserInstantPageContent(context: self.context, presentationData: self.presentationData, webPage: webPage, anchor: anchor, url: webPage.content.url ?? "", sourceLocation: sourceLocation, preloadedResouces: preloadedResouces, originalContent: additionalContent)
                instantPageContent.openPeer = { [weak self] peer in
                    guard let self else {
                        return
                    }
                    self.openPeer(peer)
                }
                instantPageContent.restoreContent = { [weak self, weak instantPageContent] content in
                    guard let self, let instantPageContent else {
                        return
                    }
                    self.pushBrowserContent(content, additionalContent: instantPageContent, transition: .easeInOut(duration: 0.3).withUserData(NavigationStackComponent<Empty>.CurlTransition.hide))
                }
                browserContent = instantPageContent
            case let .document(file, _):
                browserContent = BrowserDocumentContent(context: self.context, presentationData: self.presentationData, file: file)
            case let .pdfDocument(file, _):
                browserContent = BrowserPdfContent(context: self.context, presentationData: self.presentationData, file: file)
            case let .markdownDocument(file, _):
                if let (webPage, fileURL) = markdownWebpage(context: self.context, file: file) {
                    browserContent = BrowserInstantPageContent(
                        context: self.context,
                        presentationData: self.presentationData,
                        webPage: webPage,
                        anchor: nil,
                        url: fileURL.absoluteString,
                        sourceLocation: InstantPageSourceLocation(userLocation: .other, peerType: .otherPrivate),
                        preloadedResouces: nil
                    )
                } else {
                    browserContent = BrowserDocumentContent(context: self.context, presentationData: self.presentationData, file: file)
                }
            }
            browserContent.pushContent = { [weak self] content, additionalContent in
                guard let self else {
                    return
                }
                var transition: ComponentTransition
                if let _ = additionalContent {
                    transition = .easeInOut(duration: 0.3).withUserData(NavigationStackComponent<Empty>.CurlTransition.show)
                } else {
                    transition = .spring(duration: 0.4)
                }
                self.pushContent(content, additionalContent: additionalContent, transition: transition)
            }
            browserContent.openAppUrl = { [weak self] url in
                guard let self else {
                    return
                }
                if self.controller?.relayHeadless == true {
                    (self.content.last as? BrowserWebContent)?.relayNote("a link to \(url.prefix(120)) was not opened (offscreen)")
                    return
                }
                self.context.sharedContext.openExternalUrl(context: self.context, urlContext: .generic, url: url, forceExternal: false, presentationData: self.presentationData, navigationController: self.controller?.navigationController as? NavigationController, dismissInput: { [weak self] in
                    self?.view.window?.endEditing(true)
                })
            }
            browserContent.present = { [weak self] c, a in
                guard let self, let controller = self.controller else {
                    return
                }
                if controller.relayHeadless {
                    // Deny by default: nothing of a page nobody sees appears over the person's screen.
                    (self.content.last as? BrowserWebContent)?.relayNote("the page tried to show \(type(of: c)) (not shown offscreen)")
                    return
                }
                controller.present(c, in: .window(.root), with: a)
            }
            browserContent.presentInGlobalOverlay = { [weak self] c in
                guard let self, let controller = self.controller else {
                    return
                }
                if controller.relayHeadless {
                    (self.content.last as? BrowserWebContent)?.relayNote("the page tried to show \(type(of: c)) (not shown offscreen)")
                    return
                }
                controller.presentInGlobalOverlay(c)
            }
            browserContent.getNavigationController = { [weak self] in
                return self?.controller?.navigationController as? NavigationController
            }
            browserContent.minimize = { [weak self] in
                guard let self else {
                    return
                }
                self.minimize()
            }
            browserContent.close = { [weak self] in
                guard let self, let controller = self.controller else {
                    return
                }
                if controller.isMinimized {
                    BrowserScreen.relayEventHandler?(controller, .closing)
                    if let navigationController = controller.navigationController as? NavigationController, let minimizedContainer = navigationController.minimizedContainer {
                        minimizedContainer.removeController(controller)
                    }
                } else {
                    controller.dismiss()
                }
            }
            
            self.pushBrowserContent(browserContent, additionalContent: additionalContent, transition: transition)
        }
        
        func pushBrowserContent(_ browserContent: BrowserContent, additionalContent: BrowserContent? = nil, transition: ComponentTransition) {
            if let additionalContent, let index = self.content.firstIndex(where: { $0 === additionalContent }) {
                self.content[index] = browserContent
            } else {
                self.content.append(browserContent)
            }
            self.requestLayout(transition: transition)
            
            self.setupContentStateUpdates()
        }
        
        func popContent(transition: ComponentTransition) {
            guard self.content.count > 1 else {
                return
            }
            
            self.content.removeLast()
            self.requestLayout(transition: transition)
            
            self.setupContentStateUpdates()
        }
        
        func openPeer(_ peer: EnginePeer) {
            guard let controller = self.controller, let navigationController = controller.navigationController as? NavigationController else {
                return
            }
            self.minimize()
            self.context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: self.context, chatLocation: .peer(peer), animated: true))
        }
        
        func addBookmark(_ url: String, showArrow: Bool) {
            let _ = enqueueMessages(
                account: self.context.account,
                peerId: self.context.account.peerId,
                messages: [.message(
                    text: url,
                    attributes: [],
                    inlineStickers: [:],
                    mediaReference: nil,
                    threadId: nil,
                    replyToMessageId: nil,
                    replyToStoryId: nil,
                    localGroupingKey: nil,
                    correlationId: nil,
                    bubbleUpEmojiOrStickersets: []
                )]
            ).start()
            
            let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
            
            let lastController = self.controller?.navigationController?.viewControllers.last as? ViewController
            lastController?.present(UndoOverlayController(presentationData: presentationData, content: .forward(savedMessages: true, text: presentationData.strings.WebBrowser_LinkAddedToBookmarks), elevatedLayout: false, animateInAsReplacement: true, action: { [weak self] action in
                if let self, action == .info {
                    let _ = (self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.context.account.peerId))
                        |> deliverOnMainQueue).start(next: { [weak self] peer in
                        guard let self, let peer else {
                            return
                        }
                        guard let navigationController = self.controller?.navigationController as? NavigationController else {
                            return
                        }
                        self.minimize()
                        self.context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: self.context, chatLocation: .peer(peer), forceOpenChat: true))
                    })
                }
                return false
            }), in: .current)
        }
        
        private func setupContentStateUpdates() {
            for content in self.content {
                content.onScrollingUpdate = { _ in }
            }
            
            guard let content = self.content.last else {
                self.controller?.title = ""
                self.contentState = nil
                self.contentStateDisposable.set(nil)
                self.requestLayout(transition: .easeInOut(duration: 0.25))
                return
            }
            
            var previousState = BrowserContentState(title: "", url: "", estimatedProgress: 1.0, readingProgress: 0.0, contentType: .webPage, canGoBack: false, canGoForward: false, backList: [], forwardList: [])
            if self.content.count > 1 {
                for content in self.content.prefix(upTo: self.content.count - 1) {
                    var backList = previousState.backList
                    backList.append(BrowserContentState.HistoryItem(url: content.currentState.url, title: content.currentState.title, uuid: content.uuid))
                    previousState = previousState.withUpdatedBackList(backList)
                }
            }
            
            self.contentStateDisposable.set((content.state
            |> deliverOnMainQueue).startStrict(next: { [weak self] state in
                guard let self else {
                    return
                }
                var backList = state.backList
                backList.insert(contentsOf: previousState.backList, at: 0)
                
                var canGoBack = state.canGoBack
                if !backList.isEmpty {
                    canGoBack = true
                }
                
                let previousState = self.contentState
                let state = state.withUpdatedCanGoBack(canGoBack).withUpdatedBackList(backList)
                // Relay: a blank start page reads «Новая вкладка» in the minimized strip, not "about:blank" (QA B9).
                let relayBlank = state.url.isEmpty || state.url == "about:blank"
                self.controller?.title = relayBlank && self.controller?.relayWantsStartPage == true ? BrowserScreen.relayStrings().newTab : state.title
                self.contentState = state
                // Relay: the browsing context follows the page (docs/relay-agent-browser.md, "Browsing context").
                if previousState?.url != state.url || previousState?.title != state.title, let controller = self.controller {
                    BrowserScreen.relayEventHandler?(controller, .updated)
                }
                
                if !self.isUpdating {
                    let transition: ComponentTransition
                    if let previousState, previousState.withUpdatedReadingProgress(state.readingProgress) == state {
                        transition = .immediate
                    } else {
                        transition = .easeInOut(duration: 0.25)
                    }
                    self.requestLayout(transition: transition)
                }
            }))
                        
            content.onScrollingUpdate = { [weak self] update in
                self?.onContentScrollingUpdate(update)
            }
        }
        
        /// Relay: `animated: false` puts the browser into the strip at once, unseen (BROW-071: the bar swipe's switch has
        /// already covered it with the next tab).
        func minimize(topEdgeOffset: CGFloat? = nil, damping: CGFloat? = nil, initialVelocity: CGFloat? = nil, animated: Bool = true) {
            guard let controller = self.controller, let navigationController = controller.navigationController as? NavigationController else {
                return
            }
            navigationController.minimizeViewController(controller, topEdgeOffset: topEdgeOffset, damping: damping, velocity: initialVelocity, beforeMaximize: { _, completion in
                completion()
            }, setupContainer: { [weak self] current in
                let minimizedContainer: MinimizedContainerImpl?
                if let current = current as? MinimizedContainerImpl {
                    minimizedContainer = current
                } else if let context = self?.controller?.context {
                    minimizedContainer = MinimizedContainerImpl(sharedContext: context.sharedContext)
                } else {
                    minimizedContainer = nil
                }
                return minimizedContainer
            }, animated: animated, filterAnimated: animated)
        }
        
        func openBookmarks() {
            guard let url = self.contentState?.url else {
                return
            }
            let controller = BrowserBookmarksScreen(context: self.context, url: url, openUrl: { [weak self] url in
                if let self {
                    self.performAction.invoke(.navigateTo(url, true))
                }
            }, addBookmark: { [weak self] in
                self?.addBookmark(url, showArrow: false)
            })
            self.controller?.push(controller)
        }
        
        func openSettings() {
            guard let referenceView = self.componentHost.findTaggedView(tag: settingsTag) else {
                return
            }
            
            guard let controller = self.controller, let content = self.content.last else {
                return
            }
            
            if let webContent = content as? BrowserWebContent {
                webContent.requestInstantView()
            }

            self.view.endEditing(true)
            
            let settings = context.sharedContext.accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.webBrowserSettings])
            |> take(1)
            |> map { sharedData -> WebBrowserSettings in
                if let current = sharedData.entries[ApplicationSpecificSharedDataKeys.webBrowserSettings]?.get(WebBrowserSettings.self) {
                    return current
                } else {
                    return WebBrowserSettings.defaultSettings
                }
            }
            
            let source: ContextContentSource = .reference(BrowserReferenceContentSource(controller: controller, sourceView: referenceView))
            // Relay: the bottom bar's ⋯ has the lab's menu (rec-menu), minimize and close included.
            let relayMenu = self.relayBottomChromeShown
            
            let items: Signal<ContextController.Items, NoError> = combineLatest(
                queue: Queue.mainQueue(),
                settings,
                content.state
            )
            |> map { [weak self] settings, contentState -> ContextController.Items in
                guard let self, let layout = self.validLayout?.0 else {
                    return ContextController.Items(content: .list([]))
                }
                
                let performAction = self.performAction
                let fontItem = BrowserFontSizeContextMenuItem(
                    value: self.presentationState.fontState.size,
                    decrease: { [weak self] in
                        performAction.invoke(.decreaseFontSize)
                        if let self {
                            return self.presentationState.fontState.size
                        } else {
                            return 100
                        }
                    }, increase: { [weak self] in
                        performAction.invoke(.increaseFontSize)
                        if let self {
                            return self.presentationState.fontState.size
                        } else {
                            return 100
                        }
                    }, reset: {
                        performAction.invoke(.resetFontSize)
                    }
                )
                
                var defaultWebBrowser: String? = settings.defaultWebBrowser
                if defaultWebBrowser == nil || defaultWebBrowser == "inApp" || defaultWebBrowser == "inAppSafari" {
                    defaultWebBrowser = "safari"
                }
                
                let url = contentState.url
                let openInOptions = availableOpenInOptions(context: self.context, item: .url(url: url))
                let openInTitle: String
                let openInUrl: String
                if let option = openInOptions.first(where: { $0.identifier == defaultWebBrowser }) {
                    openInTitle = option.title
                    if case let .openUrl(url) = option.action() {
                        openInUrl = url
                    } else {
                        openInUrl = url
                    }
                } else {
                    openInTitle = "Safari"
                    openInUrl = url
                }
                
                let canOpenIn = !(self.contentState?.url.hasPrefix("tonsite") ?? false) && !(self.contentState?.contentType == .webPage && ((self.contentState?.url ?? "").isEmpty || self.contentState?.url == "about:blank"))
                let toolbarMode = self.toolbarMode
                var canShare = true
                if let controller = self.controller {
                    switch controller.subject {
                    case let .document(_, canShareValue), let .pdfDocument(_, canShareValue), let .markdownDocument(_, canShareValue):
                        canShare = canShareValue
                    default:
                        break
                    }
                }
                
                if relayMenu && contentState.contentType == .webPage {
                    return ContextController.Items(content: .list(self.relayMenuItems(contentState: contentState, fontItem: fontItem, canShare: canShare, canOpenIn: canOpenIn, openInTitle: openInTitle, openInUrl: openInUrl)))
                }
                
                var items: [ContextMenuItem] = []
                if contentState.contentType == .document, contentState.title.lowercased().hasSuffix(".pdf") {
                    
                } else {
                    items.append(.custom(fontItem, false))
                    items.append(.separator)

                    if case .webPage = contentState.contentType {
                        let isAvailable = contentState.hasInstantView
                        items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.WebBrowser_ShowInstantView, textColor: isAvailable ? .primary : .disabled, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Boost"), color: isAvailable ? theme.contextMenu.primaryColor : theme.contextMenu.primaryColor.withAlphaComponent(0.3)) }, action: isAvailable ? { (controller, action) in
                            performAction.invoke(.toggleInstantView(true))
                            action(.default)
                        } : nil)))
                    } else if case .instantPage = contentState.contentType, contentState.isInnerInstantViewEnabled {
                        items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.WebBrowser_HideInstantView, textColor: .primary, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Instant View/InstantViewOff"), color: theme.contextMenu.primaryColor) }, action: { (controller, action) in
                            performAction.invoke(.toggleInstantView(false))
                            action(.default)
                        })))
                    }
                }
                
                if toolbarMode != .markdown && [.webPage, .instantPage].contains(contentState.contentType) {
                    if !layout.metrics.isTablet && canOpenIn {
                        items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.InstantPage_OpenInBrowser(openInTitle).string, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Browser"), color: theme.contextMenu.primaryColor) }, action: { [weak self] (controller, action) in
                            if let self {
                                self.context.sharedContext.applicationBindings.openUrl(openInUrl)
                            }
                            action(.default)
                        })))
                    }
                }
                
                if !items.isEmpty {
                    items.append(.separator)
                }
                
                if case .webPage = contentState.contentType {
                    items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.WebBrowser_Reload, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Instant View/Settings/Reload"), color: theme.contextMenu.primaryColor) }, action: { (controller, action) in
                        performAction.invoke(.reload)
                        action(.default)
                    })))
                }
                
                // Relay: the blank start page has nothing to share, bookmark or open elsewhere (review 11).
                let relayBlank = contentState.contentType == .webPage && (contentState.url.isEmpty || contentState.url == "about:blank")
                if canShare && !layout.metrics.isTablet && !relayBlank {
                    items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.WebBrowser_Share, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Share"), color: theme.contextMenu.primaryColor) }, action: { (controller, action) in
                        performAction.invoke(.share)
                        action(.default)
                    })))
                }
                
                if [.webPage, .document].contains(contentState.contentType) {
                    items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.InstantPage_Search, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Instant View/Settings/Search"), color: theme.contextMenu.primaryColor) }, action: { (controller, action) in
                        performAction.invoke(.updateSearchActive(true))
                        action(.default)
                    })))
                }
                
                if toolbarMode != .markdown && [.webPage, .instantPage].contains(contentState.contentType) && !relayBlank {
                    items.append(.separator)
                    
                    if let favorites = BrowserScreen.relayFavorites, let browser = self.controller, contentState.contentType == .webPage {
                        // Relay: one concept, favourites (docs/relay-browser-v2.md, D6), instead of Telegram's bookmarks.
                        let url = contentState.url
                        let title = contentState.title
                        let isFavorite = favorites.contains(browser, url)
                        items.append(.action(ContextMenuActionItem(text: favorites.title(browser, isFavorite), icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Fave"), color: theme.contextMenu.primaryColor) }, action: { [weak browser] (_, action) in
                            action(.default)
                            if let browser {
                                favorites.toggle(browser, url, title)
                            }
                        })))
                    } else {
                        items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.WebBrowser_AddBookmark, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Fave"), color: theme.contextMenu.primaryColor) }, action: { (controller, action) in
                            performAction.invoke(.addBookmark)
                            action(.default)
                        })))
                    }
                    
                    if contentState.contentType == .webPage {
                        items.append(.action(ContextMenuActionItem(text: self.presentationData.strings.Conversation_SaveToFiles, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Save"), color: theme.contextMenu.primaryColor) }, action: { (controller, action) in
                            performAction.invoke(.saveToFiles)
                            action(.default)
                        })))
                    }
                }
                // Relay: forget what bots could learn about this browsing (docs/relay-agent-browser.md).
                if let clearHistory = self.relayClearHistoryItem() {
                    items.append(.separator)
                    items.append(clearHistory)
                }
                return ContextController.Items(content: .list(items))
            }
            
            let contextController = makeContextController(presentationData: self.presentationData, source: source, items: items)
            // BROW-055: dragged mostly below the screen, the ⋯ menu closes (only this menu: CHAT-029).
            contextController.relayDismissWhenScrolledAway = true
            contextController.dismissed = { [weak content] in
                if let webContent = content as? BrowserWebContent {
                    webContent.releaseInstantView()
                }
            }
            self.controller?.present(contextController, in: .window(.root))
        }
        
        /// Relay: "Clear Browsing History" (docs/relay-agent-browser.md), in Relay's words.
        private func relayClearHistoryItem() -> ContextMenuItem? {
            guard BrowserScreen.relayClearHistory != nil else {
                return nil
            }
            let relayStrings = BrowserScreen.relayStrings()
            return .action(ContextMenuActionItem(text: relayStrings.clearBrowsingHistory, textColor: .destructive, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Delete"), color: theme.contextMenu.destructiveColor) }, action: { [weak self] (_, action) in
                action(.default)
                guard let self, let controller = self.controller else {
                    return
                }
                BrowserScreen.relayClearHistory?(controller)
                controller.present(UndoOverlayController(presentationData: self.presentationData, content: .info(title: nil, text: relayStrings.browsingHistoryCleared, timeout: nil, customUndoText: nil), elevatedLayout: false, action: { _ in return false }), in: .current)
            }))
        }

        /// Relay's ⋯ in the bottom bar (docs/relay-browser-v2.md, 2.1; the lab's rec-menu): Свернуть в чат · Закрыть ·
        /// A− 100% A+ · Найти на странице · Режим чтения · Обновить · Поделиться · Открыть в Safari · В избранное /
        /// Убрать · Сохранить в Файлы · Очистить историю. Every item in the chrome's language (QA B16); close goes through
        /// `relayCloseOverride` and minimize through `relayMinimizeOverride` as the header's buttons did.
        private func relayMenuItems(contentState: BrowserContentState, fontItem: BrowserFontSizeContextMenuItem, canShare: Bool, canOpenIn: Bool, openInTitle: String, openInUrl: String) -> [ContextMenuItem] {
            let performAction = self.performAction
            let strings = self.presentationData.strings
            let relayStrings = BrowserScreen.relayStrings()
            let relayBlank = contentState.url.isEmpty || contentState.url == "about:blank"
            var items: [ContextMenuItem] = []

            // The menu goes first, then the browser (minimizing or closing under a dismissing menu).
            items.append(.action(ContextMenuActionItem(text: relayStrings.minimizeToChat, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Collapse"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                action(.default)
                Queue.mainQueue().after(0.2) {
                    performAction.invoke(.minimize)
                }
            })))
            items.append(.action(ContextMenuActionItem(text: relayStrings.menuClose, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Clear"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                action(.default)
                Queue.mainQueue().after(0.2) {
                    performAction.invoke(.close)
                }
            })))
            items.append(.separator)
            items.append(.custom(fontItem, false))
            items.append(.separator)

            items.append(.action(ContextMenuActionItem(text: relayStrings.findOnPage, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Instant View/Settings/Search"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                performAction.invoke(.updateSearchActive(true))
                action(.default)
            })))
            let isInstantViewAvailable = contentState.hasInstantView
            items.append(.action(ContextMenuActionItem(text: relayStrings.showInstantView, textColor: isInstantViewAvailable ? .primary : .disabled, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Boost"), color: isInstantViewAvailable ? theme.contextMenu.primaryColor : theme.contextMenu.primaryColor.withAlphaComponent(0.3)) }, action: isInstantViewAvailable ? { (_, action) in
                performAction.invoke(.toggleInstantView(true))
                action(.default)
            } : nil)))
            // Not in the lab's menu, but the bar has no other way to reload.
            if !relayBlank {
                items.append(.action(ContextMenuActionItem(text: relayStrings.reload, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Instant View/Settings/Reload"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                    performAction.invoke(.reload)
                    action(.default)
                })))
            }
            if canShare && !relayBlank {
                items.append(.action(ContextMenuActionItem(text: relayStrings.share, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Share"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                    performAction.invoke(.share)
                    action(.default)
                })))
            }
            if canOpenIn {
                items.append(.action(ContextMenuActionItem(text: relayStrings.openIn(openInTitle), icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Browser"), color: theme.contextMenu.primaryColor) }, action: { [weak self] (_, action) in
                    self?.context.sharedContext.applicationBindings.openUrl(openInUrl)
                    action(.default)
                })))
            }
            if !relayBlank {
                if let favorites = BrowserScreen.relayFavorites, let browser = self.controller {
                    let url = contentState.url
                    let title = contentState.title
                    let isFavorite = favorites.contains(browser, url)
                    items.append(.action(ContextMenuActionItem(text: favorites.title(browser, isFavorite), icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: isFavorite ? "Chat/Context Menu/Unfave" : "Chat/Context Menu/Fave"), color: theme.contextMenu.primaryColor) }, action: { [weak browser] (_, action) in
                        action(.default)
                        if let browser {
                            favorites.toggle(browser, url, title)
                        }
                    })))
                } else {
                    items.append(.action(ContextMenuActionItem(text: strings.WebBrowser_AddBookmark, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Fave"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                        performAction.invoke(.addBookmark)
                        action(.default)
                    })))
                }
                items.append(.action(ContextMenuActionItem(text: relayStrings.saveToFiles, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Save"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                    performAction.invoke(.saveToFiles)
                    action(.default)
                })))
            }
            if let clearHistory = self.relayClearHistoryItem() {
                items.append(.separator)
                items.append(clearHistory)
            }
            return items
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let result = super.hitTest(point, with: event)
            if result == self.componentHost.view {
                // Relay: the agent's panel and the start page lie under the chrome's (full-screen) host view; a touch
                // on them is theirs, not the page's.
                // BROW-073: the sheet's top strip is the touch's own (the modal container drags the sheet from it).
                for overlay in [self.relayAccessory, self.relayStartPage, self.relayTyping as UIView?, self.relaySheetGrabber as UIView?] {
                    guard let overlay, overlay.superview === self.view, !overlay.isHidden, overlay.alpha > 0.01, overlay.isUserInteractionEnabled else {
                        continue
                    }
                    if let hit = overlay.hitTest(self.view.convert(point, to: overlay), with: event) {
                        return hit
                    }
                }
            }
            if result == self.componentHost.view, let content = self.content.last {
                return content.hitTest(self.view.convert(point, to: content), with: event)
            }
            return result
        }
        
        private var scrollingPanelOffsetFraction: CGFloat = 0.0
        private var scrollingPanelOffsetToTopEdge: CGFloat = 0.0
        private var scrollingPanelOffsetToBottomEdge: CGFloat = .greatestFiniteMagnitude

        private var navigationBarHeight: CGFloat?
        private var toolbarHeight: CGFloat?
        func onContentScrollingUpdate(_ update: ContentScrollingUpdate) {
            var offsetDelta: CGFloat?
            offsetDelta = (update.absoluteOffsetToTopEdge ?? 0.0) - self.scrollingPanelOffsetToTopEdge
            if update.isReset {
                offsetDelta = 0.0
            }
            
            self.scrollingPanelOffsetToTopEdge = update.absoluteOffsetToTopEdge ?? 0.0
            self.scrollingPanelOffsetToBottomEdge = update.absoluteOffsetToBottomEdge ?? .greatestFiniteMagnitude
            
            if let topPanelHeight = self.navigationBarHeight, let bottomPanelHeight = self.toolbarHeight {
                var scrollingPanelOffsetFraction = self.scrollingPanelOffsetFraction
                
                if topPanelHeight > 0.0, let offsetDelta = offsetDelta {
                    let fractionDelta = -offsetDelta / topPanelHeight
                    scrollingPanelOffsetFraction = max(0.0, min(1.0, self.scrollingPanelOffsetFraction - fractionDelta))
                }
                
                if bottomPanelHeight > 0.0 && self.scrollingPanelOffsetToBottomEdge < bottomPanelHeight {
                    scrollingPanelOffsetFraction = min(scrollingPanelOffsetFraction, self.scrollingPanelOffsetToBottomEdge / bottomPanelHeight)
                } else if topPanelHeight > 0.0 && self.scrollingPanelOffsetToTopEdge < topPanelHeight {
                    scrollingPanelOffsetFraction = min(scrollingPanelOffsetFraction, self.scrollingPanelOffsetToTopEdge / topPanelHeight)
                }
                
                var transition = update.transition
                if !update.isInteracting {
                    if scrollingPanelOffsetFraction < 0.5 {
                        scrollingPanelOffsetFraction = 0.0
                    } else {
                        scrollingPanelOffsetFraction = 1.0
                    }
                    if case .none = transition.animation {
                    } else {
                        transition = transition.withAnimation(.curve(duration: 0.25, curve: .easeInOut))
                    }
                }
                
                if update.isReset {
                    scrollingPanelOffsetFraction = 0.0
                }
                
                if scrollingPanelOffsetFraction != self.scrollingPanelOffsetFraction {
                    self.scrollingPanelOffsetFraction = scrollingPanelOffsetFraction
                    self.requestLayout(transition: transition)
                }
            }
        }
        
        func navigateTo(_ item: BrowserContentState.HistoryItem) {
            if let _ = item.webItem {
                if let last = self.content.last {
                    last.navigateTo(historyItem: item)
                }
            } else if let uuid = item.uuid {
                var newContent = self.content
                while newContent.last?.uuid != uuid {
                    newContent.removeLast()
                }
                self.content = newContent
                self.requestLayout(transition: .spring(duration: 0.4))
            }
        }
        
        func performHoldAction(view: UIView, gesture: ContextGesture?, action: BrowserScreen.Action) {
            guard let controller = self.controller, let contentState = self.contentState else {
                return
            }
            
            let source: ContextContentSource = .reference(BrowserReferenceContentSource(controller: controller, sourceView: view))
            var items: [ContextMenuItem] = []
            switch action {
            case .navigateBack:
                for item in contentState.backList {
                    items.append(.action(ContextMenuActionItem(text: item.title, textLayout: .secondLineWithValue(item.url), icon: { _ in return nil }, action: { [weak self] (_, action) in
                        self?.navigateTo(item)
                        action(.default)
                    })))
                }
            case .navigateForward:
                for item in contentState.forwardList {
                    items.append(.action(ContextMenuActionItem(text: item.title, textLayout: .secondLineWithValue(item.url), icon: { _ in return nil }, action: { [weak self] (_, action) in
                        self?.navigateTo(item)
                        action(.default)
                    })))
                }
            case .relayShowTabs:
                // Relay browser UI v4 (UI4-4): ⧉ held, Safari's tab button menu in Telegram's context menu: a new tab
                // beside this one (the overview's «+») and closing this one (⋯'s «Закрыть», with its agent question).
                let relayStrings = BrowserScreen.relayStrings()
                let performAction = self.performAction
                if BrowserScreen.relayNewTab != nil {
                    items.append(.action(ContextMenuActionItem(text: relayStrings.newTab, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Add"), color: theme.contextMenu.primaryColor) }, action: { [weak controller] (_, action) in
                        action(.default)
                        Queue.mainQueue().after(0.2) {
                            if let controller {
                                BrowserScreen.relayNewTab?(controller)
                            }
                        }
                    })))
                }
                if let reopen = BrowserScreen.relayReopenClosedTab?(controller) {
                    items.append(.action(ContextMenuActionItem(text: relayStrings.reopenClosedTab, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Unarchive"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                        action(.default)
                        Queue.mainQueue().after(0.2) {
                            reopen()
                        }
                    })))
                }
                items.append(.action(ContextMenuActionItem(text: relayStrings.closeTab, icon: { theme in return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Clear"), color: theme.contextMenu.primaryColor) }, action: { (_, action) in
                    action(.default)
                    Queue.mainQueue().after(0.2) {
                        performAction.invoke(.close)
                    }
                })))
            default:
                return
            }
            if items.isEmpty {
                return
            }
            
            let contextController = makeContextController(presentationData: self.presentationData, source: source, items: .single(ContextController.Items(content: .list(items))))
            self.controller?.present(contextController, in: .window(.root))
        }
        
        private var isUpdating = false
        func requestLayout(transition: ComponentTransition) {
            if !self.isUpdating, let (layout, navigationBarHeight) = self.validLayout {
                self.containerLayoutUpdated(layout: layout, navigationBarHeight: navigationBarHeight, transition: transition)
            }
        }
        
        func containerLayoutUpdated(layout: ContainerViewLayout, navigationBarHeight: CGFloat, transition: ComponentTransition) {
            self.isUpdating = true
            defer {
                self.isUpdating = false
            }
            
            self.validLayout = (layout, navigationBarHeight)
            
            // The status height the navigation bar is laid out under (`navigationBarHeight` comes from it), so the
            // bar keeps its height beside iPhone Duo's status island; its right items clear the island.
            let environment = ViewControllerComponentContainer.Environment(
                statusBarHeight: layout.navigationBarStatusBarHeight ?? 0.0,
                fullStatusBarHeight: layout.statusBarHeight ?? 0.0,
                navigationHeight: navigationBarHeight,
                safeInsets: UIEdgeInsets(
                    top: layout.intrinsicInsets.top + layout.safeInsets.top,
                    left: layout.safeInsets.left,
                    bottom: layout.intrinsicInsets.bottom + layout.safeInsets.bottom,
                    right: layout.safeInsets.right
                ),
                reservedCorners: layout.reservedCorners,
                navigationBarTrailingButtonsInset: layout.navigationBarTrailingButtonsInset,
                // iPhone Duo: the close button goes in the side strip (see `BrowserScreenComponent`); nil elsewhere.
                sideColumnNavigationButtonFrame: layout.sideColumnNavigationButtonFrame,
                additionalInsets: layout.additionalInsets,
                inputHeight: layout.inputHeight ?? 0.0,
                metrics: layout.metrics,
                deviceMetrics: layout.deviceMetrics,
                orientation: layout.metrics.orientation,
                isVisible: true,
                theme: self.presentationData.theme,
                strings: self.presentationData.strings,
                dateTimeFormat: self.presentationData.dateTimeFormat,
                controller: { [weak self] in
                    return self?.controller
                }
            )
            
            var canShare = true
            if let controller = self.controller {
                switch controller.subject {
                case let .document(_, canShareValue), let .pdfDocument(_, canShareValue), let .markdownDocument(_, canShareValue):
                    canShare = canShareValue
                default:
                    break
                }
            }
            // Relay: the blank start page has nothing to share (review 11).
            if let state = self.contentState, state.contentType == .webPage, state.url.isEmpty || state.url == "about:blank" {
                canShare = false
            }
            let relayBottomChrome = self.relayUsesBottomChrome(layout: layout)
            let relaySheetGrabber = BrowserChromeInsets.relayShowsSheetGrabber(bottomChrome: relayBottomChrome, statusBar: layout.navigationBarStatusBarHeight ?? 0.0)

            let componentSize = self.componentHost.update(
                transition: transition,
                component: AnyComponent(
                    BrowserScreenComponent(
                        context: self.context,
                        contentState: self.contentState,
                        presentationState: self.presentationState,
                        toolbarMode: self.toolbarMode,
                        canShare: canShare,
                        performAction: self.performAction,
                        performHoldAction: { [weak self] view, gesture, action in
                            if let self {
                                self.performHoldAction(view: view, gesture: gesture, action: action)
                            }
                        },
                        panelCollapseFraction: self.scrollingPanelOffsetFraction,
                        relayBottomChrome: relayBottomChrome,
                        relayAgentDot: self.relayAccessoryShown,
                        relayShowsTabs: BrowserScreen.relayShowTabs != nil,
                        relayTabCount: relayBottomChrome ? (self.controller.flatMap { BrowserScreen.relayTabCount?($0) } ?? 0) : 0,
                        relaySwipeResetToken: self.relaySwipeResetToken,
                        relayStrings: BrowserScreen.relayStrings(),
                        relayStartTyping: self.relayStartTyping
                    )
                ),
                environment: {
                    environment
                },
                forceUpdate: false,
                containerSize: layout.size
            )
            if let componentView = self.componentHost.view {
                if componentView.superview == nil {
                    self.view.addSubview(componentView)
                    componentView.clipsToBounds = true
                }
                transition.setFrame(view: componentView, frame: CGRect(origin: .zero, size: componentSize))
            }
            transition.setFrame(view: self.contentContainerView, frame: CGRect(origin: .zero, size: layout.size))
                
            // RELAY: the agent dock under the top page (docs/relay-browser-v2.md, D3): shown on a web page while the
            // browser's own fields (address, find in page) do not have the keyboard.
            let accessoryFrameWidth = self.relayAccessoryWidth(layout: layout)
            var accessoryHeight: CGFloat = 0.0
            if let accessory = self.relayAccessory, self.relayAccessoryShown {
                accessoryHeight = ceil(accessory.sizeThatFits(CGSize(width: accessoryFrameWidth, height: .greatestFiniteMagnitude)).height)
            }
            let accessoryKeyboard = accessoryHeight > 0.0 ? (layout.inputHeight ?? 0.0) : 0.0

            var items: [AnyComponentWithIdentity<Empty>] = []
            for content in self.content {
                let isTop = content === self.content.last
                items.append(
                    AnyComponentWithIdentity(id: content.uuid, component: AnyComponent(
                        BrowserContentComponent(
                            content: content,
                            insets: UIEdgeInsets(
                                top: layout.navigationBarStatusBarHeight ?? 0.0,
                                left: layout.safeInsets.left,
                                bottom: layout.intrinsicInsets.bottom,
                                right: layout.safeInsets.right
                            ),
                            navigationBarHeight: navigationBarHeight,
                            scrollingPanelOffsetFraction: self.scrollingPanelOffsetFraction,
                            hasBottomPanel: !layout.metrics.isTablet || self.presentationState.isSearching,
                            accessoryHeight: isTop ? accessoryHeight : 0.0,
                            keyboardHeight: isTop ? accessoryKeyboard : 0.0,
                            relayBottomChrome: relayBottomChrome,
                            relaySheetGrabber: relaySheetGrabber
                        )
                    ))
                )
            }
            
            let _ = self.contentNavigationContainer.update(
                transition: transition,
                component: AnyComponent(
                    NavigationStackComponent(
                        items: items,
                        requestPop: { [weak self] in
                            guard let self else {
                                return
                            }
                            self.popContent(transition: .spring(duration: 0.4))
                        }
                    )
                ),
                environment: {},
                containerSize: layout.size
            )
            let navigationFrame = CGRect(origin: .zero, size: layout.size)
            if let view = self.contentNavigationContainer.view {
                if view.superview == nil {
                    self.contentContainerView.addSubview(view)
                }
                transition.setFrame(view: view, frame: navigationFrame)
            }
            
            self.navigationBarHeight = environment.navigationHeight
            self.toolbarHeight = 49.0
            // The strip first: the typing list below starts under it.
            self.relayLayoutSheetGrabber(layout: layout, isShown: relaySheetGrabber, transition: transition)
            self.relayLayoutOverlays(layout: layout, accessoryHeight: accessoryHeight, accessoryWidth: accessoryFrameWidth, transition: transition)
            self.relayLayoutStatusBackdrop(layout: layout, isShown: relayBottomChrome, transition: transition)
        }

        // MARK: Relay: the sheet's top strip (rc-3 BROW-073)

        /// The top of the sheet, dragged like Telegram's browser header (Relay's bottom chrome has none): at any scroll
        /// position, also while the agent has scrolled the page.
        private let relaySheetGrabber = RelayBrowserSheetGrabber()

        var relaySheetGrabberShown: Bool {
            return !self.relaySheetGrabber.isHidden
        }

        private func relayLayoutSheetGrabber(layout: ContainerViewLayout, isShown: Bool, transition: ComponentTransition) {
            guard isShown else {
                self.relaySheetGrabber.isHidden = true
                return
            }
            let top = layout.navigationBarStatusBarHeight ?? 0.0
            let frame = CGRect(x: 0.0, y: top, width: layout.size.width, height: BrowserChromeInsets.relaySheetGrabberHeight)
            self.relaySheetGrabber.isHidden = false
            transition.setFrame(view: self.relaySheetGrabber, frame: frame)
            self.relaySheetGrabber.update(color: self.relayPageTopColor(), label: BrowserScreen.relayStrings().minimize, size: frame.size)
            if self.relaySheetGrabber.onActivate == nil {
                self.relaySheetGrabber.onActivate = { [weak self] in
                    self?.performAction.invoke(.minimize)
                }
            }
        }

        // MARK: Relay: the bottom chrome (docs/relay-browser-v2.md, 2.1)

        /// The status bar's backdrop while the header is gone: the page's own colour under the clock.
        private let relayStatusBackdrop = UIView()
        private var relayStatusBarStyle: StatusBarStyle?

        /// Relay's bottom bar instead of Telegram's header and toolbar: a web page (Instant View, PDF, markdown and
        /// documents keep Telegram's chrome) on a phone (iPad keeps the top chrome, decision 15), find in page closed
        /// (it keeps Telegram's search field and arrows).
        func relayUsesBottomChrome(layout: ContainerViewLayout) -> Bool {
            return BrowserScreen.relayBottomChrome && !layout.metrics.isTablet && self.toolbarMode == .webPage && !self.presentationState.isSearching
        }

        var relayBottomChromeShown: Bool {
            guard let (layout, _) = self.validLayout else {
                return false
            }
            return self.relayUsesBottomChrome(layout: layout)
        }

        var relayChromeCollapse: CGFloat {
            return self.scrollingPanelOffsetFraction
        }

        /// How far an overlay laid out in this screen's layout (a toast) must rise above the layout's bottom inset to
        /// clear the bottom controls: Relay's bar (with the keyboard it rides on while the address is edited) or
        /// Telegram's toolbar, and the agent's dock over them (rc-3 AGEN-018).
        var relayOverlayBottomInset: CGFloat {
            guard let (layout, _) = self.validLayout else {
                return 0.0
            }
            var controls: CGFloat = 0.0
            if self.relayUsesBottomChrome(layout: layout) {
                // The bar's own bottom inset (the environment's: the layout's intrinsic and safe insets).
                let safeBottom = layout.intrinsicInsets.bottom + layout.safeInsets.bottom
                let keyboard = self.presentationState.addressFocused ? (layout.inputHeight ?? 0.0) : 0.0
                controls = BrowserChromeInsets.relayBarHeight + (keyboard > 0.0 ? keyboard : safeBottom)
            } else if !layout.metrics.isTablet || self.presentationState.isSearching {
                // Telegram's toolbar (56 pt over its inset), which slides away as the page scrolls.
                let safeBottom = layout.intrinsicInsets.bottom + layout.safeInsets.bottom
                let keyboard = self.presentationState.isSearching ? (layout.inputHeight ?? 0.0) : 0.0
                controls = (56.0 + (keyboard > 0.0 ? keyboard : safeBottom)) * (1.0 - self.scrollingPanelOffsetFraction)
            }
            if self.relayAccessoryShown, let accessory = self.relayAccessory, accessory.alpha > 0.0 {
                controls = max(controls, self.view.bounds.height - accessory.frame.minY)
            }
            let layoutBottom = max(layout.inputHeight ?? 0.0, layout.intrinsicInsets.bottom)
            return max(0.0, controls - layoutBottom)
        }

        /// The page's colour at its top: its `theme-color`, else the colour WebKit shows past its edge; the theme's on
        /// the blank start page.
        private func relayPageTopColor() -> UIColor {
            let fallback = self.presentationData.theme.list.plainBackgroundColor
            guard let webContent = self.content.last as? BrowserWebContent, !self.relayShowsStartPage else {
                return fallback
            }
            let url = self.contentState?.url ?? ""
            if url.isEmpty || url == "about:blank" {
                return fallback
            }
            if #available(iOS 15.0, *) {
                if let color = webContent.webView.themeColor {
                    return color
                }
                if let color = webContent.webView.underPageBackgroundColor {
                    return color
                }
            }
            return fallback
        }

        private func relayLayoutStatusBackdrop(layout: ContainerViewLayout, isShown: Bool, transition: ComponentTransition) {
            let height = layout.navigationBarStatusBarHeight ?? 0.0
            let style: StatusBarStyle
            if isShown && height > 0.0 {
                let color = self.relayPageTopColor()
                self.relayStatusBackdrop.isHidden = false
                self.relayStatusBackdrop.backgroundColor = color
                transition.setFrame(view: self.relayStatusBackdrop, frame: CGRect(x: 0.0, y: 0.0, width: layout.size.width, height: height))
                // The clock stays readable on the page's colour.
                var red: CGFloat = 0.0
                var green: CGFloat = 0.0
                var blue: CGFloat = 0.0
                var alpha: CGFloat = 0.0
                if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha), alpha > 0.5 {
                    style = 0.299 * red + 0.587 * green + 0.114 * blue > 0.6 ? .Black : .White
                } else {
                    style = self.presentationData.theme.rootController.statusBarStyle.style
                }
            } else {
                self.relayStatusBackdrop.isHidden = true
                style = self.presentationData.theme.rootController.statusBarStyle.style
            }
            if self.relayStatusBarStyle != style {
                self.relayStatusBarStyle = style
                self.controller?.statusBar.statusBarStyle = style
            }
        }

        // MARK: Relay: the agent dock and the start page (docs/relay-browser-v2.md, D3 and 1.7)

        /// Docked under the page: the agent's panel. Its frame is the browser's (CLAUDE.md, "View frame ownership").
        var relayAccessory: UIView? {
            didSet {
                guard oldValue !== self.relayAccessory else {
                    return
                }
                oldValue?.removeFromSuperview()
                if let accessory = self.relayAccessory {
                    accessory.alpha = 0.0
                    self.view.insertSubview(accessory, aboveSubview: self.contentContainerView)
                }
                self.requestLayout(transition: .spring(duration: 0.4))
            }
        }

        /// The start page over a blank page, made once by `BrowserScreen.relayStartPageFactory`.
        private var relayStartPage: UIView?
        private var relayStartPageMade = false

        /// The dock shows on a web page, not while the address field or find in page has the keyboard.
        var relayAccessoryShown: Bool {
            guard self.relayAccessory != nil, !self.presentationState.addressFocused, !self.presentationState.isSearching else {
                return false
            }
            return self.content.last is BrowserWebContent
        }

        /// A panel that grows upward keeps the band (docs/iphone-duo-layout.md): the web view's width, at most 520 pt
        /// wide (iPad).
        private func relayAccessoryWidth(layout: ContainerViewLayout) -> CGFloat {
            return min(520.0, max(0.0, layout.size.width - layout.safeInsets.left - layout.safeInsets.right))
        }

        /// Whether the top page is the blank start page (not an agent's page: those never show the start page).
        var relayShowsStartPage: Bool {
            return !self.presentationState.addressFocused && self.relayOnStartPage
        }

        /// The address is edited over the start page (Phase 3, 3.3): the app's suggestions instead of Telegram's list.
        var relayStartTyping: Bool {
            guard BrowserScreen.relayTypingFactory != nil, self.presentationState.addressFocused, let (layout, _) = self.validLayout, !layout.metrics.isTablet else {
                return false
            }
            return self.relayOnStartPage
        }

        /// The address field's text while it is edited.
        private(set) var relayAddressQuery = ""

        /// The suggestions while the address is edited over the start page, made once by
        /// `BrowserScreen.relayTypingFactory`.
        private var relayTyping: (UIView & RelayBrowserTypingView)?
        private var relayTypingMade = false

        var relayTypingView: (UIView & RelayBrowserTypingView)? {
            guard let typing = self.relayTyping, !typing.isHidden else {
                return nil
            }
            return typing
        }

        /// The blank start page is the top page, whether or not the address field is focused.
        private var relayOnStartPage: Bool {
            // Only a screen that asked for it (the Apps tab's Browser tile, the drawer): never a popup filled by its
            // opener, never an agent's page, never while the agent's panel is docked (docs/relay-browser-v2.md, review).
            guard let controller = self.controller, controller.relayWantsStartPage, !controller.relayHeadless, !controller.relayIsAgentPage, self.relayAccessory == nil, self.content.count == 1, let content = self.content.last as? BrowserWebContent else {
                return false
            }
            // A page was ever shown here (back to a blank page is not the start).
            if content.webView.backForwardList.currentItem != nil, content.webView.url?.absoluteString != "about:blank" {
                return false
            }
            let url = self.contentState?.url ?? ""
            if !url.isEmpty && url != "about:blank" {
                self.relayStartPageLeavingSince = nil
                return false
            }
            // A navigation from the start page has begun: it goes at once, and comes back if nothing loads in 4 s.
            if let since = self.relayStartPageLeavingSince {
                if content.webView.isLoading || Date().timeIntervalSince(since) < 4.0 {
                    return false
                }
                self.relayStartPageLeavingSince = nil
            }
            return true
        }

        private var relayStartPageLeavingSince: Date?

        func relayNavigate(url: String) {
            self.relayStartPageLeavingSince = Date()
            Queue.mainQueue().after(4.2) { [weak self] in
                self?.requestLayout(transition: .easeInOut(duration: 0.2))
            }
            self.performAction.invoke(.navigateTo(url, true))
            self.requestLayout(transition: .easeInOut(duration: 0.2))
        }

        private func relayLayoutOverlays(layout: ContainerViewLayout, accessoryHeight: CGFloat, accessoryWidth: CGFloat, transition: ComponentTransition) {
            // The page's frame now (the content laid out above): the dock sits on its bottom edge, the start page over it.
            var pageFrame: CGRect?
            if let webView = (self.content.last as? BrowserWebContent)?.webView, webView.superview != nil {
                pageFrame = webView.convert(webView.bounds, to: self.view)
            }
            if let accessory = self.relayAccessory {
                if accessoryHeight > 0.0, let pageFrame {
                    // Centred on the page (the band: iPhone Duo's side strip stays clear; iPad: at most 520 pt wide).
                    let width = min(pageFrame.width, accessoryWidth)
                    let frame = CGRect(x: pageFrame.minX + floor((pageFrame.width - width) / 2.0), y: pageFrame.maxY, width: width, height: accessoryHeight)
                    if accessory.alpha == 0.0 {
                        accessory.frame = frame.offsetBy(dx: 0.0, dy: accessoryHeight)
                    }
                    accessory.overrideUserInterfaceStyle = self.presentationData.theme.overallDarkAppearance ? .dark : .light
                    transition.setFrame(view: accessory, frame: frame)
                    transition.setAlpha(view: accessory, alpha: 1.0)
                } else {
                    transition.setAlpha(view: accessory, alpha: 0.0)
                }
            }
            // The blank page under the start page and its typing list is never shown (rc-2, owner): WebKit draws
            // about:blank white whatever the theme. The list ends at the bar, and the bar riding on the keyboard sat
            // over that white page: a white panel, and the field's glass turned light over it in the dark theme.
            if let webView = (self.content.last as? BrowserWebContent)?.webView {
                let hidden = self.relayOnStartPage
                if webView.isHidden != hidden {
                    webView.isHidden = hidden
                }
            }
            if self.relayShowsStartPage, let pageFrame {
                if !self.relayStartPageMade, let controller = self.controller {
                    self.relayStartPageMade = true
                    self.relayStartPage = BrowserScreen.relayStartPageFactory?(controller)
                    if let startPage = self.relayStartPage {
                        self.view.insertSubview(startPage, aboveSubview: self.contentContainerView)
                    }
                }
                if let startPage = self.relayStartPage {
                    startPage.overrideUserInterfaceStyle = self.presentationData.theme.overallDarkAppearance ? .dark : .light
                    startPage.isHidden = false
                    transition.setFrame(view: startPage, frame: pageFrame)
                }
            } else if let startPage = self.relayStartPage {
                startPage.isHidden = true
            }
            // The suggestions while the address is edited over the start page: from under the status bar to the bar
            // riding on the keyboard (the bar's row spans the screen; the list keeps the band).
            if self.relayStartTyping {
                if !self.relayTypingMade, let controller = self.controller {
                    self.relayTypingMade = true
                    self.relayTyping = BrowserScreen.relayTypingFactory?(controller)
                    if let typing = self.relayTyping {
                        // Shown below like every later time: with the current text and its frame (QA B6: made
                        // visible, the first focus skipped both and showed an empty sheet until the first letter).
                        typing.isHidden = true
                        self.view.insertSubview(typing, aboveSubview: self.contentContainerView)
                    }
                }
                if let typing = self.relayTyping {
                    let top = (layout.statusBarHeight ?? layout.safeInsets.top) + (self.relaySheetGrabberShown ? BrowserChromeInsets.relaySheetGrabberHeight : 0.0)
                    let bottomInset = (layout.inputHeight ?? 0.0) > 0.0 ? (layout.inputHeight ?? 0.0) : layout.intrinsicInsets.bottom
                    let bottom = layout.size.height - bottomInset - BrowserChromeInsets.relayBarHeight
                    let frame = CGRect(x: layout.safeInsets.left, y: top, width: max(0.0, layout.size.width - layout.safeInsets.left - layout.safeInsets.right), height: max(0.0, bottom - top))
                    typing.overrideUserInterfaceStyle = self.presentationData.theme.overallDarkAppearance ? .dark : .light
                    if typing.isHidden {
                        typing.isHidden = false
                        typing.relayUpdate(query: self.relayAddressQuery)
                        typing.frame = frame
                    } else {
                        transition.setFrame(view: typing, frame: frame)
                    }
                }
            } else if let typing = self.relayTyping {
                typing.isHidden = true
            }
        }
    }

    public enum Subject {
        case webPage(url: String)
        case instantPage(webPage: TelegramMediaWebpage, anchor: String?, sourceLocation: InstantPageSourceLocation, preloadedResources: [Any]?)
        case document(file: FileMediaReference, canShare: Bool)
        case pdfDocument(file: FileMediaReference, canShare: Bool)
        case markdownDocument(file: FileMediaReference, canShare: Bool)
        
        public var fileId: EngineMedia.Id? {
            switch self {
            case let .document(file, _), let .pdfDocument(file, _), let .markdownDocument(file, _):
                return file.media.fileId
            default:
                return nil
            }
        }
    }
    
    private let context: AccountContext
    public let subject: Subject
    private var preferredConfiguration: WKWebViewConfiguration?
    private var openPreviousOnClose = false
    
    public var openDocument: (TelegramMediaFile, Bool) -> Void = { _, _ in }
    
    private var validLayout: ContainerViewLayout?
    
    public static let supportedDocumentMimeTypes: [String] = [
        "text/plain",
        "text/rtf",
        "application/pdf",
        "application/msword",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "application/vnd.ms-excel",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.template",
        "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "text/markdown",
        "text/x-markdown",
        "text/x-web-markdown"
    ]
    
    public static let supportedDocumentExtensions: [String] = [
        "txt",
        "rtf",
        "pdf",
        "doc",
        "docx",
        "xls",
        "xlsx",
        "pptx",
        "md"
    ]
    
    public init(context: AccountContext, subject: Subject, preferredConfiguration: WKWebViewConfiguration? = nil, openPreviousOnClose: Bool = false) {
        var subject = subject
        if case let .webPage(url) = subject, let parsedUrl = URL(string: url) {
            if parsedUrl.host?.hasSuffix(".ton") == true {
                var urlComponents = URLComponents(string: url)
                urlComponents?.scheme = "tonsite"
                if let updatedUrl = urlComponents?.url?.absoluteString {
                    subject = .webPage(url: updatedUrl)
                }
            }
        }
        self.context = context
        self.subject = subject
        self.preferredConfiguration = preferredConfiguration
        self.openPreviousOnClose = openPreviousOnClose
        
        super.init(navigationBarPresentationData: nil)
        // Relay: VoiceOver reads the browser alone, not the chats under it, as Telegram's chat does (pipeline BROW-014):
        // Telegram's navigation hides what is below a controller that blocks the background.
        self.blocksBackgroundWhenInOverlay = true
        
        self._hasGlassStyle = true
        
        self.navigationPresentation = .modalInCompactLayout
        self.fillsScreenBesideStatusIsland = true
        // Used where the browser fills the screen (beside iPhone Duo's status island); a card ignores it.
        self.statusBar.statusBarStyle = context.sharedContext.currentPresentationData.with { $0 }.theme.rootController.statusBarStyle.style
        
        self.supportedOrientations = ViewControllerSupportedOrientations(regularSize: .all, compactSize: .allButUpsideDown)
        
        self.scrollToTop = { [weak self] in
            self?.node.content.last?.scrollToTop()
        }
    }
    
    required public init(coder: NSCoder) {
        preconditionFailure()
    }

    var node: Node {
        return self.displayNode as! Node
    }

    /// Relay Agent Browser (`docs/relay-agent-browser.md`): the web view of the page on top, nil before the screen
    /// has loaded or while an instant page or a document is on top.
    public var relayAgentWebView: WKWebView? {
        guard self.isNodeLoaded else {
            return nil
        }
        return (self.node.content.last as? BrowserWebContent)?.webView
    }

    /// Relay: the host whose HTTP sign-in dialog (Basic / Digest authentication) is waiting for the person over the
    /// page, if any. A load behind it does not finish until they answer.
    public var relayPendingHTTPAuthHost: String? {
        guard self.isNodeLoaded else {
            return nil
        }
        return (self.node.content.last as? BrowserWebContent)?.relayPendingHTTPAuthHost
    }

    /// Relay: open with the address field focused and the keyboard up (the Apps tab's Browser tile, on an empty
    /// page), once, when the screen first appears.
    public var relayFocusAddressOnAppear = false

    /// Relay (docs/relay-browser-v2.md, D3): docks `view` under the page (the agent's panel); nil removes it. The page
    /// gets shorter by its height (`sizeThatFits`) instead of being covered.
    public func relaySetBottomAccessory(_ view: UIView?) {
        guard self.isNodeLoaded else {
            self.relayPendingAccessory = view
            return
        }
        self.node.relayAccessory = view
    }

    private var relayPendingAccessory: UIView?

    /// Relay: the docked view's height changed (`sizeThatFits` answers differently): the page is laid out again.
    public func relayBottomAccessoryNeedsLayout() {
        guard self.isNodeLoaded else {
            return
        }
        self.node.requestLayout(transition: .spring(duration: 0.4))
    }

    /// Relay: whether the docked view is shown now (a web page on top, the address field and find in page closed).
    public var relayBottomAccessoryShown: Bool {
        return self.isNodeLoaded && self.node.relayAccessoryShown
    }

    /// Relay: the screen shows an agent's page (set by the app): no start page over it.
    public var relayIsAgentPage = false

    /// Relay browser UI v4: this browser's tab id for its lifetime (the tab order, the overview's cards).
    public let relayTabId = UUID().uuidString

    /// Relay: a browser opened to start browsing (the Apps tab's Browser tile, the drawer): its blank page shows the
    /// start page.
    public var relayWantsStartPage = false

    /// Relay (docs/relay-browser-v2.md, 1.7): the start page over a blank page (`about:blank`) instead of an empty
    /// page and the keyboard. Made once per screen; nil keeps the blank page (and the tile then focuses the address).
    public static var relayStartPageFactory: ((BrowserScreen) -> UIView?)?

    /// Relay: whether the start page is shown now.
    public var relayShowsStartPage: Bool {
        return self.isNodeLoaded && self.node.relayShowsStartPage
    }

    /// Relay: opens an address typed or chosen elsewhere (the start page's tiles) in this browser.
    public func relayOpen(url: String) {
        guard self.isNodeLoaded else { return }
        self.node.relayNavigate(url: url)
    }

    /// Relay: opens what the person typed as the address field would (an address, else a web search).
    public func relayOpen(typed text: String) {
        guard self.isNodeLoaded else { return }
        // The web content makes an address explicit itself (`navigateTo(address:)`).
        self.node.relayNavigate(url: relayBrowserAddress(text, explicit: { $0 }))
    }

    /// Relay: ends editing the address (the start page's suggestions opened something else, a bot's chat).
    public func relayCloseAddressBar() {
        guard self.isNodeLoaded else { return }
        self.node.relayCloseAddressBar()
    }

    /// Relay (docs/relay-browser-v2.md, 3.3): what shows while the address is edited over the start page, instead of
    /// Telegram's address list (which stays everywhere else). Made once per screen; nil keeps Telegram's list.
    public static var relayTypingFactory: ((BrowserScreen) -> (UIView & RelayBrowserTypingView)?)?

    /// Relay: the start page's suggestions shown now, and the address text they follow (the debug remote).
    public var relayTypingView: UIView? {
        return self.isNodeLoaded ? self.node.relayTypingView : nil
    }

    public var relayAddressQuery: String {
        return self.isNodeLoaded ? self.node.relayAddressQuery : ""
    }

    /// Relay (docs/relay-browser-v2.md, 2.1): a web page's controls in one bar at the bottom `‹ · [🔒 host] · ⧉ · ⋯`,
    /// collapsing to a host capsule as the page scrolls; the header keeps only the status bar's backdrop. Web pages on
    /// a phone only: Instant View, PDF, markdown and documents, iPad (decision 15) and find in page keep Telegram's
    /// chrome.
    public static var relayBottomChrome = true

    /// Relay: ⧉ in the bottom bar opens the agent's tabs (Phase 2: the session's task list; Phase 3: the tab overview).
    /// Nil hides the button.
    public static var relayShowTabs: ((BrowserScreen) -> Void)?

    /// Relay browser UI v4 (docs/relay-browser-ui-v4.md, UI4-1): the person's tab before (`false`) or after (`true`) this
    /// browser in the tab order, for the swipe on the bottom address bar; nil: none that way (the bar springs back).
    public static var relayTabNeighbor: ((BrowserScreen, Bool) -> RelayTabNeighbor?)?
    /// UI4-1: switches to that tab (Telegram's minimize, then the tab comes forward; past the last one a new tab).
    public static var relaySwitchTab: ((BrowserScreen, Bool) -> Bool)?
    /// UI4-4: «New Tab» in ⧉'s menu: a start page beside this one (the tab overview's «+»).
    public static var relayNewTab: ((BrowserScreen) -> Void)?
    /// UI4-4: «Reopen Closed Tab» in ⧉'s menu: the action, or nil when no tab of the person's was closed.
    public static var relayReopenClosedTab: ((BrowserScreen) -> (() -> Void)?)?
    /// UI4-6: the person's open tabs, drawn in ⧉ (Chrome, Safari's tab view); nil or 0: the plain icon.
    public static var relayTabCount: ((BrowserScreen) -> Int)?

    /// UI4-6: lays the chrome out again (the tab count after the tabs changed behind this browser).
    public func relayRefreshChrome() {
        if self.isNodeLoaded {
            self.node.requestLayout(transition: .immediate)
        }
    }

    /// Relay: the language of Relay's own words in the browser's chrome (the ⋯ menu's Relay items, the bar's labels),
    /// set by the app to the agent chrome's language (docs/relay-browser-v2.md, D1). The bottom bar's ⋯ menu is all in
    /// it (QA B16); Telegram's own screens (find in page, the address list) keep Telegram's strings.
    public static var relayStrings: () -> AgentStrings = {
        return AgentStrings(AgentLanguage.device(Locale.preferredLanguages))
    }

    /// Relay: whether the bottom chrome is shown now, and how far it is collapsed (0…1), for the debug remote.
    public var relayBottomChromeShown: Bool {
        return self.isNodeLoaded && self.node.relayBottomChromeShown
    }

    public var relayChromeCollapse: CGFloat {
        return self.isNodeLoaded ? self.node.relayChromeCollapse : 0.0
    }

    /// Relay (AGEN-018): what a toast presented in this screen adds to its bottom inset to sit above the browser's own
    /// bottom controls.
    public var relayOverlayBottomInset: CGFloat {
        return self.isNodeLoaded ? self.node.relayOverlayBottomInset : 0.0
    }

    /// Relay (rc-4 OTTE-017): the bars the page on top pins to the bottom of its viewport (a shop's checkout bar), in
    /// window coordinates; empty for the start page, an instant page or a document. Asking refreshes the measurement.
    public func relayPageBottomBarFrames() -> [CGRect] {
        guard self.isNodeLoaded, !self.relayShowsStartPage, let content = self.node.content.last as? BrowserWebContent else {
            return []
        }
        return content.relayPageBottomBarFrames()
    }

    /// Relay (docs/relay-browser-v2.md, review 14): ✕ on a page an agent drives. True when the app handled it (it asks
    /// «Свернуть / Остановить задачу»); false closes as usual.
    public static var relayCloseOverride: ((BrowserScreen) -> Bool)?

    /// Relay (docs/relay-browser-v2.md, D6): favourites replace Telegram's bookmarks in the ⋯ menu. `contains` says
    /// whether the page's site is one; `toggle` adds or removes it; `title` is the menu item's text for either state.
    public static var relayFavorites: (contains: (BrowserScreen, String) -> Bool, toggle: (BrowserScreen, String, String) -> Void, title: (BrowserScreen, Bool) -> String)?

    /// Relay browsing context (`docs/relay-agent-browser.md`, "Browsing context"): what a browser tells the app.
    public enum RelayEvent {
        /// The page's address or title changed.
        case updated
        /// The person minimized the browser (it stays alive in the minimized container).
        case minimized
        /// A minimized browser came back.
        case maximized
        /// The screen is going off screen (closed, minimized, or covered by another screen).
        case disappearing
        /// The browser is about to close.
        case closing
    }

    /// Every browser's events, for the app (one handler; it tells accounts apart by `relayAccountId`).
    public static var relayEventHandler: ((BrowserScreen, RelayEvent) -> Void)?
    /// Set by the app: "Clear Browsing History" in the browser's menu calls it.
    public static var relayClearHistory: ((BrowserScreen) -> Void)?

    public var relayAccountId: AccountRecordId {
        return self.context.account.id
    }

    /// The page shown: its address, title and kind (`web`, `instant`, `document`); nil before it has one.
    public var relayPage: (url: String, title: String, kind: String)? {
        guard self.isNodeLoaded, let state = self.node.contentState, !state.url.isEmpty else {
            return nil
        }
        let kind: String
        switch state.contentType {
        case .webPage:
            kind = "web"
        case .instantPage:
            kind = "instant"
        case .document:
            kind = "document"
        }
        return (state.url, state.title, kind)
    }

    /// Relay Agent Browser offscreen (docs/relay-agent-offscreen.md): the screen is an agent's page on the stage, not
    /// shown. Its pages raise nothing over the person's screen (`BrowserWebContent.relayHeadless`); set by the app
    /// when it stages the screen and cleared when the person watches it.
    public var relayHeadless = false {
        didSet {
            guard self.isNodeLoaded else {
                return
            }
            for content in self.node.content {
                (content as? BrowserWebContent)?.relayHeadless = self.relayHeadless
            }
        }
    }

    /// Set by the app: the person's minimize (the swipe down, the menu's Minimize) of a screen; true when the app
    /// handled it (the agent's page goes back offscreen) and the browser must not minimize.
    public static var relayMinimizeOverride: ((BrowserScreen) -> Bool)?
    /// Set by the app: a page on a headless screen opened a window; the app makes its screen on the stage (with
    /// WebKit's configuration, so the opener stays connected) and returns its web view, or nil.
    public static var relayOpenOffscreen: ((BrowserScreen, String, WKWebViewConfiguration) -> WKWebView?)?

    /// What the screen's pages raised while headless since the last call (JS dialogs answered, links not followed,
    /// prompts refused), for the agent's next result.
    public func relayTakeDialogs() -> [String] {
        guard self.isNodeLoaded else {
            return []
        }
        return self.node.content.flatMap { ($0 as? BrowserWebContent)?.relayTakeDialogs() ?? [] }
    }

    /// Relay: the agent's page is closed off the stage (docs/relay-agent-offscreen.md): its pages stop loading and
    /// playing now; they end when the screen is released.
    public func relayTearDown() {
        guard self.isNodeLoaded else {
            return
        }
        for content in self.node.content {
            (content as? BrowserWebContent)?.relayTearDown()
        }
    }

    /// Relay: the person has the agent's page (a hand-over, Take over), or the bot has it back: the agent page script's
    /// refusals are off while the person has it (docs/relay-agent-offscreen.md, "What a staged page can reach").
    public func relaySetPersonHasPage(_ value: Bool) {
        guard self.isNodeLoaded else {
            return
        }
        for content in self.node.content {
            (content as? BrowserWebContent)?.relayPersonHasPage = value
        }
    }

    /// Relay: Stop left the agent's page to the person (it stays shown as their browser): its documents from now on
    /// are ordinary pages again (no agent page script).
    public func relayReleaseAgentPage() {
        self.relayHeadless = false
        // The person's page from now on: a tab in the overview's «Ваши» (QA review 8).
        self.relayIsAgentPage = false
        guard self.isNodeLoaded else {
            return
        }
        for content in self.node.content {
            (content as? BrowserWebContent)?.relayReleaseAgentPage()
        }
    }

    /// Relay: brings a minimized browser back on top (the agent's `open` reuses it rather than pushing another).
    public func relayMaximize() {
        guard self.isMinimized, let navigationController = self.navigationController as? NavigationController else {
            return
        }
        navigationController.maximizeViewController(self, animated: true)
    }

    /// rc-3 BROW-073: the person's finger is on the browser, or the sheet is still moving after one (dragged,
    /// settling, minimizing): the agent's page actions wait (`AgentBrowserHost.agentWaitForPersonGesture`), so the
    /// person's gesture always wins over the agent's scroll.
    public var relayPersonIsTouching: Bool {
        guard self.isNodeLoaded, self.view.window != nil else {
            return false
        }
        let tracker = self.node.relayTouchTracker
        if tracker.isTouching || Date().timeIntervalSince(tracker.lastTouchEnded) < BrowserScreen.relayGestureSettle {
            return true
        }
        // Telegram's modal container drags the sheet with its own scroll view (`NavigationModalContainer`, tag 0x5C4011).
        var current = self.view.superview
        while let view = current {
            if let scrollView = view as? UIScrollView, scrollView.tag == 0x5C4011, scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
                return true
            }
            current = view.superview
        }
        return false
    }

    /// rc-3 BROW-073: the last swipe down took this screen off its sheet itself (`relayMinimizeOverride`, the agent's
    /// watched page back offscreen): the modal container keeps the screens under it (the person's own browser).
    public private(set) var minimizeLeftModalStack = false

    /// How long after the last finger lifts the sheet is taken to still be settling (its spring, the minimize).
    public static var relayGestureSettle: TimeInterval = 0.5

    /// Relay: minimizes the browser as the person's gesture does (the debug remote).
    public func relayMinimize() {
        guard !self.isMinimized, self.isNodeLoaded else {
            return
        }
        self.node.minimize()
    }

    /// Relay browser UI v4 (BROW-071): the bar swipe's tab switch. `other` (a tab in Telegram's minimized strip, or a
    /// new browser past the last tab) takes this browser's place in one sideways slide, as Safari's and Chrome's bar
    /// swipes do; this browser goes into the strip at once, unseen, so the strip and the tab order end as after
    /// Telegram's minimize. Before, the switch was that minimize and a maximize, resting on the chat list (~1.4 s).
    /// False when it cannot (not on top, the strip busy, iPad): the caller switches the old way.
    /// Whether this browser can slide to another tab now (compact width, on top, the strip idle): checked before a
    /// new tab is built for a slide, so none is built only to be thrown away (rc-3 review).
    public var relayCanSlide: Bool {
        guard !self.isMinimized, self.isNodeLoaded, let layout = self.validLayout, case .compact = layout.metrics.widthClass else {
            return false
        }
        guard let navigationController = self.navigationController as? NavigationController, navigationController.viewControllers.last === self else {
            return false
        }
        if let container = navigationController.minimizedContainer, !container.relayIsIdle {
            return false
        }
        return true
    }

    public func relaySlide(to other: BrowserScreen, forward: Bool) -> Bool {
        guard other !== self, self.relayCanSlide, let layout = self.validLayout, let navigationController = self.navigationController as? NavigationController else {
            return false
        }
        if other.isMinimized {
            guard navigationController.minimizedContainer?.controllers.contains(where: { $0 === other }) == true else {
                return false
            }
        } else if other.navigationController != nil {
            return false
        }
        // The page as it is now (the bar with the neighbour's capsule where the finger left it) leaves to the side.
        let snapshot = self.view.snapshotView(afterScreenUpdates: false)
        self.view.endEditing(true)

        // The tab comes forward on top of this one, in the same card (a card of its own would rise from the bottom),
        // then this one goes into the strip under it.
        if other.isMinimized {
            navigationController.maximizeViewController(other, animated: false)
        } else {
            navigationController.pushViewController(other, animated: false, completion: {})
        }
        guard navigationController.viewControllers.last === other else {
            return true
        }
        self.openPreviousOnClose = false
        // Its bar at rest for when it comes back (the committed swipe's strip would wait 1.5 s).
        self.node.relaySwipeResetToken += 1
        self.node.requestLayout(transition: .immediate)
        self.node.minimize(animated: false)

        // The slide: both pages move together, the next one from the side the finger went to.
        let width = layout.size.width
        let direction: CGFloat = forward ? -1.0 : 1.0
        let duration = 0.4
        let otherView: UIView = other.displayNode.view
        if let snapshot, let superview = otherView.superview {
            snapshot.frame = otherView.frame
            snapshot.isUserInteractionEnabled = false
            superview.insertSubview(snapshot, belowSubview: otherView)
            snapshot.layer.animatePosition(from: .zero, to: CGPoint(x: direction * width, y: 0.0), duration: duration, timingFunction: kCAMediaTimingFunctionSpring, removeOnCompletion: false, additive: true, completion: { [weak snapshot] _ in
                snapshot?.removeFromSuperview()
            })
        }
        otherView.layer.animatePosition(from: CGPoint(x: -direction * width, y: 0.0), to: .zero, duration: duration, timingFunction: kCAMediaTimingFunctionSpring, additive: true)
        return true
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if self.relayFocusAddressOnAppear, self.isNodeLoaded {
            self.relayFocusAddressOnAppear = false
            self.node.relayOpenAddressBar()
        }
    }
    
    override public func loadDisplayNode() {
        self.displayNode = Node(controller: self)
        // Relay: a dock set before the screen loaded (an agent's page on the stage).
        if let accessory = self.relayPendingAccessory {
            self.relayPendingAccessory = nil
            self.node.relayAccessory = accessory
        }

        super.displayNodeDidLoad()
    }
    
    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        self.validLayout = layout
        
        super.containerLayoutUpdated(layout, transition: transition)
        
        var navigationHeight = self.navigationLayout(layout: layout).navigationFrame.height
        if layout.metrics.isTablet, layout.size.width > layout.size.height {
            navigationHeight += 6.0
        }
        self.node.containerLayoutUpdated(layout: layout, navigationBarHeight: navigationHeight, transition: ComponentTransition(transition))
    }
    
    public func requestMinimize(topEdgeOffset: CGFloat?, initialVelocity: CGFloat?) {
        // Relay: the agent's page the person watches goes back offscreen instead (the agent goes on); only the
        // person's gesture and menu come here, not the browser's own minimizes (popups, links).
        if BrowserScreen.relayMinimizeOverride?(self) == true {
            self.minimizeLeftModalStack = true
            return
        }
        self.minimizeLeftModalStack = false
        self.openPreviousOnClose = false
        self.node.minimize(topEdgeOffset: topEdgeOffset, damping: 180.0, initialVelocity: initialVelocity)
    }
    
    private var didPlayAppearanceAnimation = false
    /// rc-4 BROW-085: when the screen last started to come up (shown, or maximized from Telegram's strip).
    private var relayCameUpAt: Double = 0.0
    /// The bar's ⌄ comes up exactly where the tab bar's browser button was: the second tap of a double tap on that
    /// button (a slow one, 0.7 s, lands once the page is up) must not minimize what the first one opened, so ⌄ waits.
    var relayIsComingUp: Bool {
        return CACurrentMediaTime() - self.relayCameUpAt < 1.0
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.relayCameUpAt = CACurrentMediaTime()
        
        if !self.didPlayAppearanceAnimation, let layout = self.validLayout, layout.metrics.isTablet {
            self.node.layer.animatePosition(from: CGPoint(x: 0.0, y: layout.size.height), to: .zero, duration: 0.4, timingFunction: kCAMediaTimingFunctionSpring, additive: true)
        }
    }
    
    public override func dismiss(completion: (() -> Void)? = nil) {
        BrowserScreen.relayEventHandler?(self, .closing)
        if let layout = self.validLayout, layout.metrics.isTablet {
            self.node.layer.animatePosition(from: .zero, to: CGPoint(x: 0.0, y: layout.size.height), duration: 0.4, timingFunction: kCAMediaTimingFunctionSpring, removeOnCompletion: false, additive: true, completion: { _ in
                super.dismiss(completion: completion)
            })
        } else {
            super.dismiss(completion: completion)
        }
    }
    
    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        BrowserScreen.relayEventHandler?(self, .disappearing)
        
        if self.openPreviousOnClose, let navigationController = self.navigationController as? NavigationController, let minimizedContainer = navigationController.minimizedContainer, let controller = minimizedContainer.controllers.last {
            navigationController.maximizeViewController(controller, animated: true)
        }
    }
    
    public var isMinimized = false {
        didSet {
            if oldValue != self.isMinimized {
                BrowserScreen.relayEventHandler?(self, self.isMinimized ? .minimized : .maximized)
            }
            if oldValue, !self.isMinimized {
                self.relayCameUpAt = CACurrentMediaTime()
            }
            if let webContent = self.node.content.last as? BrowserWebContent {
                if !self.isMinimized {
                    webContent.webView.setNeedsLayout()
                }
            }
        }
    }
    public var isMinimizable = true
    
    public var minimizedIcon: UIImage? {
        if let contentState = self.node.contentState {
            switch contentState.contentType {
            case .webPage:
                return contentState.favicon
            case .instantPage:
                return UIImage(bundleImageName: "Chat/Message/AttachedContentInstantIcon")?.withRenderingMode(.alwaysTemplate)
            case .document:
                return nil
            }
        }
        return nil
    }
        
    public var minimizedProgress: Float? {
        if let contentState = self.node.contentState {
            return Float(contentState.readingProgress)
        }
        return nil
    }
    
    public func makeContentSnapshotView() -> UIView? {
        // The New Tab UI is native. The hidden WebKit page below it is about:blank.
        // Its asynchronous snapshot used to land on top of the start page while the
        // tab sat in the tray, covering it with a white frame during restoration.
        if self.relayWantsStartPage,
           self.node.relayShowsStartPage || self.node.relayStartTyping || (self.node.content.last as? BrowserWebContent)?.webView.isHidden == true {
            return self.view.snapshotView(afterScreenUpdates: false)
        }
        if let contentSnapshot = self.node.content.last?.makeContentSnapshotView(), let layout = self.validLayout {
            if let wrapperView = self.view.snapshotView(afterScreenUpdates: false) {
                // Relay's bottom chrome: the page starts under the status bar, not under a header.
                let topInset = self.node.relayBottomChromeShown ? BrowserChromeInsets.relayContentTop(statusBar: layout.navigationBarStatusBarHeight ?? 0.0, sheetGrabber: self.node.relaySheetGrabberShown) : self.navigationLayout(layout: layout).navigationFrame.height
                contentSnapshot.frame = contentSnapshot.frame.offsetBy(dx: 0.0, dy: topInset)
                wrapperView.addSubview(contentSnapshot)
                return wrapperView
            } else {
                return contentSnapshot
            }
        } else {
            return self.view.snapshotView(afterScreenUpdates: false)
        }
    }
}

private final class BrowserReferenceContentSource: ContextReferenceContentSource {
    private let controller: ViewController
    private let sourceView: UIView

    init(controller: ViewController, sourceView: UIView) {
        self.controller = controller
        self.sourceView = sourceView
    }

    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: mainWindowScreenBounds)
    }
}

private final class BrowserContentComponent: Component {
    let content: BrowserContent
    let insets: UIEdgeInsets
    let navigationBarHeight: CGFloat
    let scrollingPanelOffsetFraction: CGFloat
    let hasBottomPanel: Bool
    /// Relay's bottom accessory (the agent dock, docs/relay-browser-v2.md D3) and the keyboard under it: the page
    /// ends above them. Zero without an accessory, which leaves every frame as before.
    let accessoryHeight: CGFloat
    let keyboardHeight: CGFloat
    /// Relay's bottom chrome (docs/relay-browser-v2.md, 2.1): the page starts under the status bar and ends above the
    /// bottom bar (RelayBrowserKit `BrowserChromeInsets.relayContentBottom`).
    let relayBottomChrome: Bool
    /// rc-3 BROW-073: the sheet's top strip (`RelayBrowserSheetGrabber`) is over the page's top.
    let relaySheetGrabber: Bool
    
    init(
        content: BrowserContent,
        insets: UIEdgeInsets,
        navigationBarHeight: CGFloat,
        scrollingPanelOffsetFraction: CGFloat,
        hasBottomPanel: Bool,
        accessoryHeight: CGFloat = 0.0,
        keyboardHeight: CGFloat = 0.0,
        relayBottomChrome: Bool = false,
        relaySheetGrabber: Bool = false
    ) {
        self.content = content
        self.insets = insets
        self.navigationBarHeight = navigationBarHeight
        self.scrollingPanelOffsetFraction = scrollingPanelOffsetFraction
        self.hasBottomPanel = hasBottomPanel
        self.accessoryHeight = accessoryHeight
        self.keyboardHeight = keyboardHeight
        self.relayBottomChrome = relayBottomChrome
        self.relaySheetGrabber = relaySheetGrabber
    }
    
    static func ==(lhs: BrowserContentComponent, rhs: BrowserContentComponent) -> Bool {
        if lhs.content.uuid != rhs.content.uuid {
            return false
        }
        if lhs.insets != rhs.insets {
            return false
        }
        if lhs.navigationBarHeight != rhs.navigationBarHeight {
            return false
        }
        if lhs.scrollingPanelOffsetFraction != rhs.scrollingPanelOffsetFraction {
            return false
        }
        if lhs.hasBottomPanel != rhs.hasBottomPanel {
            return false
        }
        if lhs.accessoryHeight != rhs.accessoryHeight || lhs.keyboardHeight != rhs.keyboardHeight {
            return false
        }
        if lhs.relayBottomChrome != rhs.relayBottomChrome || lhs.relaySheetGrabber != rhs.relaySheetGrabber {
            return false
        }
        return true
    }

    final class View: UIView {
        init() {
            super.init(frame: CGRect())
        }

        required init?(coder aDecoder: NSCoder) {
            preconditionFailure()
        }

        func update(component: BrowserContentComponent, availableSize: CGSize, transition: ComponentTransition) -> CGSize {
            if component.content.superview !== self {
                self.addSubview(component.content)
            }
            
            let collapsedHeight: CGFloat = 54.0
            var topInset: CGFloat = component.navigationBarHeight * (1.0 - component.scrollingPanelOffsetFraction) + (component.insets.top + collapsedHeight) * component.scrollingPanelOffsetFraction
            var fullTopInset: CGFloat = component.insets.top + component.navigationBarHeight
            // RELAY: one expression for the toolbar and the agent dock (RelayBrowserKit `BrowserChromeInsets`; with no
            // accessory it is the stock `(49 + bottom) * (1 - fraction)` and `49 + bottom`).
            var bottom = BrowserChromeInsets.contentBottom(hasBottomPanel: component.hasBottomPanel, safeBottom: component.insets.bottom, collapse: component.scrollingPanelOffsetFraction, accessory: component.accessoryHeight, keyboard: component.keyboardHeight)
            if component.relayBottomChrome {
                // RELAY: the bottom bar; the top keeps only the status bar.
                topInset = BrowserChromeInsets.relayContentTop(statusBar: component.insets.top, sheetGrabber: component.relaySheetGrabber)
                fullTopInset = topInset
                bottom = BrowserChromeInsets.relayContentBottom(safeBottom: component.insets.bottom, collapse: component.scrollingPanelOffsetFraction, accessory: component.accessoryHeight, keyboard: component.keyboardHeight)
            }
            let insets = UIEdgeInsets(top: topInset, left: component.insets.left, bottom: bottom.insets, right: component.insets.right)
            let fullInsets = UIEdgeInsets(top: fullTopInset, left: component.insets.left, bottom: bottom.full, right: component.insets.right)
            (component.content as? BrowserWebContent)?.relayAccessoryHeight = component.accessoryHeight
            (component.content as? BrowserWebContent)?.relayBottomChrome = component.relayBottomChrome
                        
            component.content.updateLayout(size: availableSize, insets: insets, fullInsets: fullInsets, safeInsets: component.insets, transition: transition)
            transition.setFrame(view: component.content, frame: CGRect(origin: .zero, size: availableSize))
            
            return availableSize
        }
    }

    func makeView() -> View {
        return View()
    }

    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<Empty>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, availableSize: availableSize, transition: transition)
    }
}

private func cancelInteractiveTransitionGestures(view: UIView) {
    if let gestureRecognizers = view.gestureRecognizers {
        for gesture in gestureRecognizers {
            if let gesture = gesture as? InteractiveTransitionGestureRecognizer {
                gesture.cancel()
            } else if let scrollView = gesture.view as? UIScrollView, gesture.isEnabled, scrollView.tag == 0x5C4011 {
                gesture.isEnabled = false
                gesture.isEnabled = true
            }
        }
    }
    if let superview = view.superview {
        cancelInteractiveTransitionGestures(view: superview)
    }
}
