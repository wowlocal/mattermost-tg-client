import Foundation
import UIKit
import AsyncDisplayKit
import Display
import TelegramPresentationData
import ComponentFlow
import ComponentDisplayAdapters
import TabBarComponent
import TabBarLayout
import GlassControls
import GlassBackgroundComponent

final class TabBarControllerNode: ASDisplayNode {
    private struct Params: Equatable {
        let layout: ContainerViewLayout
        let toolbar: Toolbar?
        let isTabBarHidden: Bool
        let currentControllerSearchState: ViewController.TabBarSearchState?
        /// The side placement depends on it, and with it the bottom inset the tab gets.
        let itemCount: Int
        
        init(
            layout: ContainerViewLayout,
            toolbar: Toolbar?,
            isTabBarHidden: Bool,
            currentControllerSearchState: ViewController.TabBarSearchState?,
            itemCount: Int
        ) {
            self.layout = layout
            self.toolbar = toolbar
            self.isTabBarHidden = isTabBarHidden
            self.currentControllerSearchState = currentControllerSearchState
            self.itemCount = itemCount
        }
    }
    
    private struct LayoutResult {
        let params: Params
        let bottomInset: CGFloat?
        
        init(params: Params, bottomInset: CGFloat?) {
            self.params = params
            self.bottomInset = bottomInset
        }
    }
    
    private final class View: UIView {
        var onLayout: (() -> Void)?
        
        override func layoutSubviews() {
            super.layoutSubviews()
            
            self.onLayout?()
        }
    }
    
    private var theme: PresentationTheme
    private var strings: PresentationStrings
    private let itemSelected: (Int, Bool, [ASDisplayNode]) -> Void
    private let itemHasDoubleTapAction: (Int) -> Bool
    private let itemDoubleTapped: (Int) -> Void
    private let contextAction: (Int, ContextExtractedContentContainingView, ContextGesture) -> Void
    
    private let tabBarView = ComponentView<Empty>()
    
    private let disabledOverlayNode: ASDisplayNode
    private var toolbar: ComponentView<Empty>?
    private let toolbarActionSelected: (ToolbarActionOption) -> Void
    private let disabledPressed: () -> Void
    private let activateSearch: () -> Void
    private let deactivateSearch: () -> Void
    
    private(set) var tabBarItems: [TabBarNodeItem] = []
    private(set) var selectedIndex: Int = 0

    private weak var currentController: ViewController?
    
    private var layoutResult: LayoutResult?
    /// What the last layout pass applied to the bar; its placement is nil while the bar is horizontal.
    private var appliedPlacement: TabBarAppliedPlacement?
    private var isUpdateRequested: Bool = false
    private var isChangingSelectedIndex: Bool = false
    
    func setCurrentController(_ controller: ViewController?) -> () -> Void {
        guard controller !== self.currentController else {
            return {}
        }
        
        let previousNode = self.currentController?.displayNode
        self.currentController = controller
        if let currentControllerNode = self.currentController?.displayNode {
            if let previousNode {
                self.insertSubnode(currentControllerNode, aboveSubnode: previousNode)
            } else {
                self.insertSubnode(currentControllerNode, at: 0)
            }
            if let tabBarView = self.tabBarView.view {
                self.view.bringSubviewToFront(tabBarView)
            }
        }
        
        return { [weak self, weak previousNode] in
            if previousNode !== self?.currentController?.displayNode {
                previousNode?.removeFromSupernode()
            }
        }
    }

    var currentSearchNode: ASDisplayNode? {
        if let tabBarComponentView = self.tabBarView.view as? TabBarComponent.View {
            return tabBarComponentView.currentSearchNode
        }
        return nil
    }
    
    init(theme: PresentationTheme, strings: PresentationStrings, itemSelected: @escaping (Int, Bool, [ASDisplayNode]) -> Void, itemHasDoubleTapAction: @escaping (Int) -> Bool, itemDoubleTapped: @escaping (Int) -> Void, contextAction: @escaping (Int, ContextExtractedContentContainingView, ContextGesture) -> Void, swipeAction: @escaping (Int, TabBarItemSwipeDirection) -> Void, toolbarActionSelected: @escaping (ToolbarActionOption) -> Void, disabledPressed: @escaping () -> Void, activateSearch: @escaping () -> Void, deactivateSearch: @escaping () -> Void) {
        self.theme = theme
        self.strings = strings
        self.itemSelected = itemSelected
        self.itemHasDoubleTapAction = itemHasDoubleTapAction
        self.itemDoubleTapped = itemDoubleTapped
        self.contextAction = contextAction
        self.disabledOverlayNode = ASDisplayNode()
        self.disabledOverlayNode.backgroundColor = theme.rootController.tabBar.backgroundColor.withAlphaComponent(0.5)
        self.disabledOverlayNode.alpha = 0.0
        self.toolbarActionSelected = toolbarActionSelected
        self.disabledPressed = disabledPressed
        self.activateSearch = activateSearch
        self.deactivateSearch = deactivateSearch

        super.init()
        
        self.setViewBlock({
            return View(frame: CGRect())
        })
        
        (self.view as? View)?.onLayout = { [weak self] in
            guard let self else {
                return
            }
            if self.isUpdateRequested {
                self.isUpdateRequested = false
                if let layoutResult = self.layoutResult {
                    let _ = self.updateImpl(params: layoutResult.params, transition: .immediate)
                }
            }
        }
        
        self.backgroundColor = theme.list.plainBackgroundColor
        
        //self.addSubnode(self.tabBarNode)
        //self.addSubnode(self.disabledOverlayNode)
    }
    
    override func didLoad() {
        super.didLoad()
        
        self.disabledOverlayNode.view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.disabledTapGesture(_:))))
    }
    
    @objc private func disabledTapGesture(_ recognizer: UITapGestureRecognizer) {
        if case .ended = recognizer.state {
            self.disabledPressed()
        }
    }
    
    func updateTheme(_ theme: PresentationTheme) {
        self.theme = theme
        self.backgroundColor = theme.list.plainBackgroundColor
        
        self.disabledOverlayNode.backgroundColor = theme.rootController.tabBar.backgroundColor.withAlphaComponent(0.5)
        self.requestUpdate()
    }
    
    func updateIsTabBarEnabled(_ value: Bool, transition: ContainedViewLayoutTransition) {
        transition.updateAlpha(node: self.disabledOverlayNode, alpha: value ? 0.0 : 1.0)
    }
    
    /// MATTERMOST: agent control's round button left of a horizontal bar on a phone (docs/relay-agent-control.md,
    /// option A's root entry), mirroring the Apps circle on the right.
    var relayLeadingAccessory: RelayTabBarLeadingAccessory? {
        didSet {
            // rc-4: the button comes and goes with the otter (one agent entry at a time): the bar and the button move
            // with one spring, the button fading and scaling in or out, so the bar does not jump.
            if (oldValue == nil) != (self.relayLeadingAccessory == nil), let layoutResult = self.layoutResult {
                let _ = self.updateImpl(params: layoutResult.params, transition: .animated(duration: 0.4, curve: .spring))
            } else {
                self.requestUpdate()
            }
        }
    }
    private var relayLeadingView: RelayTabBarLeadingButtonView?

    /// MATTERMOST (docs/relay-otter.md): the top of the horizontal bar and its round buttons, in this node's
    /// coordinates, while the bar shows; nil for a hidden bar or the vertical side bar (nothing at the bottom).
    var relayBottomChromeMinY: CGFloat? {
        guard !self.tabBarHidden, let layout = self.layoutResult?.params.layout, self.sidePlacement(for: layout) == nil, let barView = self.tabBarView.view, !barView.isHidden, barView.alpha > 0.01 else {
            return nil
        }
        var minY = barView.frame.minY
        if let leading = self.relayLeadingView, leading.superview != nil, !leading.isHidden {
            minY = min(minY, leading.frame.minY)
        }
        return minY
    }

    var tabBarHidden = false {
        didSet {
            if self.tabBarHidden != oldValue {
                self.requestUpdate()
            }
        }
    }
    
    /// Where the bar goes in `layout` when it is vertical, nil for the horizontal bar. Every path that lays
    /// out a tab asks this, so they agree on whether the bar's inset applies.
    func sidePlacement(for layout: ContainerViewLayout) -> TabBarSidePlacement? {
        return tabBarSidePlacement(layout: layout, itemCount: self.tabBarItems.count)
    }
    
    /// The bottom inset the current tab gets, or nil to leave the tab's own.
    func containerLayoutUpdated(_ layout: ContainerViewLayout, toolbar: Toolbar?, transition: ContainedViewLayoutTransition) -> CGFloat? {
        let params = Params(layout: layout, toolbar: toolbar, isTabBarHidden: self.tabBarHidden, currentControllerSearchState: self.currentController?.tabBarSearchState, itemCount: self.tabBarItems.count)
        if let layoutResult = self.layoutResult, layoutResult.params == params {
            return layoutResult.bottomInset
        } else {
            let bottomInset = self.updateImpl(params: params, transition: transition)
            self.layoutResult = LayoutResult(params: params, bottomInset: bottomInset)
            return bottomInset
        }
    }
    
    private func requestUpdate() {
        self.isUpdateRequested = true
        self.view.setNeedsLayout()
    }
    
    private func updateImpl(params: Params, transition: ContainedViewLayoutTransition) -> CGFloat? {
        var panelsBottomInset: CGFloat = params.layout.insets(options: []).bottom
        if params.layout.metrics.widthClass == .regular, let inputHeight = params.layout.inputHeight, inputHeight != 0.0 {
            panelsBottomInset = inputHeight + 8.0
        }
        if panelsBottomInset == 0.0 {
            panelsBottomInset = 8.0
        } else {
            panelsBottomInset = max(panelsBottomInset, 8.0)
        }

        var tabBarBottomInset: CGFloat = panelsBottomInset
        if let currentController = self.currentController {
            if let tabBarSearchState = currentController.tabBarSearchState, tabBarSearchState.isActive, let inputHeight = params.layout.inputHeight, inputHeight != 0.0 {
                tabBarBottomInset = max(tabBarBottomInset, inputHeight + 8.0)
            }
        }

        var sideInset: CGFloat = 12.0
        if tabBarBottomInset <= 28.0 {
            sideInset = 20.0
        }
        
        let sidePlacement = self.sidePlacement(for: params.layout)
        let previousAppliedPlacement = self.tabBarView.view == nil ? nil : self.appliedPlacement
        let appliedPlacement = TabBarAppliedPlacement(placement: sidePlacement, containerSize: params.layout.size, isHidden: self.tabBarHidden)
        self.appliedPlacement = appliedPlacement
        // Folding or unfolding switches the axis without animation. A rotation that moves the vertical bar
        // fades it from its old place to its new one instead of moving it across the screen.
        var transition = transition
        var tabBarFrameTransition = transition
        var crossfadeDuration: Double?
        switch tabBarPlacementChange(from: previousAppliedPlacement, to: appliedPlacement) {
        case .animate:
            break
        case .immediate:
            transition = .immediate
            tabBarFrameTransition = .immediate
        case .crossfade:
            tabBarFrameTransition = .immediate
            if case let .animated(duration, _) = transition {
                crossfadeDuration = duration
            }
        }
        
        var selectedId: AnyHashable?
        if self.selectedIndex < self.tabBarItems.count {
            selectedId = ObjectIdentifier(self.tabBarItems[self.selectedIndex].item)
        }
        var tabBarTransition = ComponentTransition(transition)
        if self.isChangingSelectedIndex {
            self.isChangingSelectedIndex = false
            tabBarTransition = .spring(duration: 0.4)
        }
        if self.tabBarView.view == nil {
            tabBarTransition = .immediate
        }
        // MATTERMOST: the agent's round button left of a horizontal bar, on iPhone and iPad alike (the iPad's bar sits
        // under the chat list column, also in split view; rc-2 UX AGEN-003). A vertical side bar has no room for it.
        let leading: RelayTabBarLeadingAccessory? = sidePlacement == nil ? self.relayLeadingAccessory : nil
        let leadingExtra: CGFloat = leading != nil ? tabBarAccessoryDiameter(isCompact: tabBarIsCompact(layout: params.layout, sidePlacement: sidePlacement)) + tabBarAccessorySpacing : 0.0
        let tabBarSize = self.tabBarView.update(
            transition: tabBarTransition,
            component: AnyComponent(TabBarComponent(
                theme: self.theme,
                strings: self.strings,
                items: self.tabBarItems.map { item in
                    let itemId = AnyHashable(ObjectIdentifier(item.item))
                    
                    let index = self.tabBarItems.firstIndex(where: { AnyHashable(ObjectIdentifier($0.item)) == itemId }) ?? 0
                    
                    return TabBarComponent.Item(
                        content: .tabBarItem(item.item),
                        action: { [weak self] isLongTap in
                            guard let self else {
                                return
                            }
                            if let index = self.tabBarItems.firstIndex(where: { AnyHashable(ObjectIdentifier($0.item)) == itemId }) {
                                self.itemSelected(index, isLongTap, [])
                            }
                        },
                        doubleTapAction: self.itemHasDoubleTapAction(index) ? { [weak self] in
                            guard let self else {
                                return
                            }
                            if let index = self.tabBarItems.firstIndex(where: { AnyHashable(ObjectIdentifier($0.item)) == itemId }) {
                                self.itemDoubleTapped(index)
                            }
                        } : nil,
                        contextAction: { [weak self] gesture, sourceView in
                            guard let self else {
                                return
                            }
                            if let index = self.tabBarItems.firstIndex(where: { AnyHashable(ObjectIdentifier($0.item)) == itemId }) {
                                self.contextAction(index, sourceView, gesture)
                            }
                        }
                    )
                },
                search: sidePlacement != nil ? nil : self.currentController?.tabBarSearchState.flatMap { tabBarSearchState in
                    return TabBarComponent.Search(
                        isActive: tabBarSearchState.isActive,
                        activate: { [weak self] in
                            guard let self else {
                                return
                            }
                            self.activateSearch()
                        },
                        deactivate: { [weak self] in
                            guard let self else {
                                return
                            }
                            self.deactivateSearch()
                        }
                    )
                },
                selectedId: selectedId,
                outerInsets: UIEdgeInsets(top: 0.0, left: sideInset, bottom: tabBarBottomInset, right: sideInset),
                axis: sidePlacement == nil ? .horizontal : .vertical,
                isCompact: tabBarIsCompact(layout: params.layout, sidePlacement: sidePlacement),
                // MATTERMOST: Relay's Apps tab is drawn as the round button right of a horizontal bar
                // (docs/relay-nav-activity-hub.md §1); an ordinary item on the side bar.
                accessoryItemId: self.tabBarItems.first(where: { $0.item.tabBarIsAccessory }).map { AnyHashable(ObjectIdentifier($0.item)) },
                // On a phone (compact width) the button's tap may open something else (Relay's Apps drawer); a wide
                // window's tap selects the tab.
                accessoryTapAction: params.layout.metrics.widthClass == .compact ? self.tabBarItems.first(where: { $0.item.tabBarIsAccessory })?.item.tabBarAccessoryTap : nil
            )),
            environment: {},
            containerSize: sidePlacement?.frame.size ?? CGSize(width: params.layout.size.width - sideInset * 2.0 - leadingExtra, height: 100.0)
        )
        var tabBarFrame: CGRect
        if let sidePlacement {
            tabBarFrame = self.tabBarHidden ? sidePlacement.hiddenFrame(containerWidth: params.layout.size.width) : sidePlacement.frame
        } else {
            tabBarFrame = CGRect(origin: CGPoint(x: floor((params.layout.size.width - tabBarSize.width) * 0.5), y: params.layout.size.height - (self.tabBarHidden ? 0.0 : (tabBarSize.height + tabBarBottomInset))), size: tabBarSize)
        }
        // MATTERMOST: the agent button and the bar are centred together, the button on the left.
        if let leading, sidePlacement == nil {
            let groupX = floor((params.layout.size.width - tabBarSize.width - leadingExtra) * 0.5)
            tabBarFrame.origin.x = groupX + leadingExtra
            let diameter = tabBarSize.height
            let buttonFrame = CGRect(x: groupX, y: tabBarFrame.minY, width: diameter, height: diameter)
            // BROW-082: the button view itself is never faded or scaled. Its native glass (UIGlassEffect) set up under
            // an ancestor whose alpha was 0 never appeared (the bare glyph of every cold launch); it came only when the
            // view left the window and came back. The glass comes and goes as Telegram's own glass buttons do
            // (ChatListHeaderComponent's right buttons): created invisible, then materialized by UIKit's effect animation
            // on the same spring as the bar; the glyph scales and fades with it.
            let button: RelayTabBarLeadingButtonView
            if let current = self.relayLeadingView {
                button = current
            } else {
                button = RelayTabBarLeadingButtonView()
                self.relayLeadingView = button
                self.view.addSubview(button)
                button.frame = buttonFrame
                if transition.isAnimated {
                    button.update(accessory: leading, theme: self.theme, size: buttonFrame.size, isVisible: false, transition: .immediate)
                }
            }
            tabBarFrameTransition.updateFrame(view: button, frame: buttonFrame)
            button.update(accessory: leading, theme: self.theme, size: buttonFrame.size, isVisible: params.toolbar == nil, transition: ComponentTransition(transition))
        } else if let button = self.relayLeadingView {
            self.relayLeadingView = nil
            if transition.isAnimated, let accessory = button.currentAccessory {
                let componentTransition = ComponentTransition(transition)
                button.update(accessory: accessory, theme: self.theme, size: button.bounds.size, isVisible: false, transition: componentTransition)
                componentTransition.attachAnimation(view: button, id: "remove", completion: { [weak button] _ in
                    button?.removeFromSuperview()
                })
            } else {
                button.removeFromSuperview()
            }
        }
        
        if let tabBarComponentView = self.tabBarView.view {
            if tabBarComponentView.superview == nil {
                self.view.addSubview(tabBarComponentView)
            }
            let tabBarAlpha: CGFloat = params.toolbar == nil ? 1.0 : 0.0
            if let crossfadeDuration, let previousAppliedPlacement, let previousPlacement = previousAppliedPlacement.placement {
                if !previousAppliedPlacement.isHidden && tabBarComponentView.alpha > 0.0, let snapshotView = tabBarComponentView.snapshotView(afterScreenUpdates: false) {
                    snapshotView.frame = previousPlacement.movedFrame(from: previousAppliedPlacement.containerSize, to: params.layout.size)
                    self.view.insertSubview(snapshotView, aboveSubview: tabBarComponentView)
                    snapshotView.layer.animateAlpha(from: 1.0, to: 0.0, duration: crossfadeDuration * 0.5, removeOnCompletion: false, completion: { [weak snapshotView] _ in
                        snapshotView?.removeFromSuperview()
                    })
                }
                if !self.tabBarHidden && tabBarAlpha > 0.0 {
                    tabBarComponentView.layer.animateAlpha(from: 0.0, to: tabBarAlpha, duration: crossfadeDuration * 0.5, delay: crossfadeDuration * 0.5)
                }
            }
            tabBarFrameTransition.updateFrame(view: tabBarComponentView, frame: tabBarFrame)
            transition.updateAlpha(layer: tabBarComponentView.layer, alpha: tabBarAlpha)
        }
        
        tabBarFrameTransition.updateFrame(node: self.disabledOverlayNode, frame: tabBarFrame)
        
        let toolbarHeight = 44.0
        let toolbarFrame: CGRect
        if sidePlacement != nil {
            toolbarFrame = tabBarSideToolbarFrame(layout: params.layout, sideMargin: sideInset, bottomInset: panelsBottomInset, height: toolbarHeight)
        } else {
            toolbarFrame = CGRect(origin: CGPoint(x: sideInset, y: params.layout.size.height - panelsBottomInset - toolbarHeight), size: CGSize(width: params.layout.size.width - sideInset * 2.0, height: toolbarHeight))
        }
        
        if let toolbarData = params.toolbar {
            let toolbar: ComponentView<Empty>
            var toolbarTransition = ComponentTransition(transition)
            if let current = self.toolbar {
                toolbar = current
            } else {
                toolbar = ComponentView()
                self.toolbar = toolbar
                toolbarTransition = .immediate
            }
            
            let _ = toolbar.update(
                transition: toolbarTransition,
                component: AnyComponent(GlassControlPanelComponent(
                    theme: self.theme,
                    leftItem: toolbarData.leftAction.flatMap { value in
                        return GlassControlPanelComponent.Item(
                            items: [GlassControlGroupComponent.Item(
                                id: "left_" + value.title,
                                content: .text(value.title),
                                action: value.isEnabled ? { [weak self] in
                                    guard let self else {
                                        return
                                    }
                                    self.toolbarActionSelected(.left)
                                } : nil
                            )],
                            background: .panel
                        )
                    },
                    centralItem: toolbarData.middleAction.flatMap { value in
                        return GlassControlPanelComponent.Item(
                            items: [GlassControlGroupComponent.Item(
                                id: "right_" + value.title,
                                content: .text(value.title),
                                action: value.isEnabled ? { [weak self] in
                                    guard let self else {
                                        return
                                    }
                                    self.toolbarActionSelected(.middle)
                                } : nil
                            )],
                            background: .panel
                        )
                    },
                    rightItem: toolbarData.rightAction.flatMap { value in
                        return GlassControlPanelComponent.Item(
                            items: [GlassControlGroupComponent.Item(
                                id: "right_" + value.title,
                                content: .text(value.title),
                                action: value.isEnabled ? { [weak self] in
                                    guard let self else {
                                        return
                                    }
                                    self.toolbarActionSelected(.right)
                                } : nil
                            )],
                            background: .panel
                        )
                    },
                    centerAlignmentIfPossible: true
                )),
                environment: {},
                containerSize: toolbarFrame.size
            )
            
            if let toolbarView = toolbar.view {
                if toolbarView.superview == nil {
                    self.view.addSubview(toolbarView)
                    toolbarView.alpha = 0.0
                }
                toolbarTransition.setFrame(view: toolbarView, frame: toolbarFrame)
                ComponentTransition(transition).setAlpha(view: toolbarView, alpha: 1.0)
            }
        } else if let toolbar = self.toolbar {
            self.toolbar = nil
            if let toolbarView = toolbar.view {
                ComponentTransition(transition).setAlpha(view: toolbarView, alpha: 0.0, completion: { [weak toolbarView] _ in
                    toolbarView?.removeFromSuperview()
                })
            }
        }
        
        if sidePlacement != nil {
            // The content already keeps clear of the strip through the side safe inset; only the edit
            // toolbar at the bottom needs an inset.
            return params.toolbar != nil ? panelsBottomInset + toolbarHeight : nil
        }
        return params.layout.size.height - tabBarFrame.minY
    }
    
    func frameForControllerTab(at index: Int) -> CGRect? {
        guard let tabBarView = self.tabBarView.view as? TabBarComponent.View else {
            return nil
        }
        guard let itemFrame = tabBarView.frameForItem(at: index) else {
            return nil
        }
        return self.view.convert(itemFrame, from: tabBarView)
    }
    
    func isPointInsideContentArea(point: CGPoint) -> Bool {
        guard let tabBarView = self.tabBarView.view else {
            return false
        }
        if let sidePlacement = self.appliedPlacement?.placement {
            switch sidePlacement.edge {
            case .left:
                return point.x > tabBarView.frame.maxX
            case .right:
                return point.x < tabBarView.frame.minX
            }
        }
        if point.y < tabBarView.frame.minY {
            return true
        }
        return false
    }
    
    func updateTabBarItems(items: [TabBarNodeItem]) {
        self.tabBarItems = items
        self.requestUpdate()
    }
    
    func updateSelectedIndex(index: Int) {
        self.selectedIndex = index
        self.isChangingSelectedIndex = true
        self.requestUpdate()
    }
}


/// MATTERMOST: agent control's round button left of the tab bar (docs/relay-agent-control.md, option A): the agent's
/// avatar on Telegram's glass, the Apps circle's size; tap opens the agent's sheet, long press opens it recording.
public struct RelayTabBarLeadingAccessory {
    public let image: UIImage?
    public let label: String
    public let tap: () -> Void
    public let longPress: (() -> Void)?
    /// rc-4: the slot holds the browser button: a template glyph tinted as the bar's icons (not a round avatar).
    public let isGlyph: Bool
    public let identifier: String

    public init(image: UIImage?, label: String, tap: @escaping () -> Void, longPress: (() -> Void)?, isGlyph: Bool = false, identifier: String = "relay-agent-entry-tabbar") {
        self.image = image
        self.label = label
        self.tap = tap
        self.longPress = longPress
        self.isGlyph = isGlyph
        self.identifier = identifier
    }
}

final class RelayTabBarLeadingButtonView: UIView {
    private let backgroundView = GlassBackgroundView()
    private let imageView = UIImageView()
    private var accessory: RelayTabBarLeadingAccessory?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.addSubview(self.backgroundView)
        self.backgroundView.contentView.addSubview(self.imageView)
        self.imageView.contentMode = .scaleAspectFill
        self.imageView.clipsToBounds = true
        self.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.onTap)))
        let long = UILongPressGestureRecognizer(target: self, action: #selector(self.onLongPress(_:)))
        long.minimumPressDuration = 0.4
        self.addGestureRecognizer(long)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.accessibilityIdentifier = "relay-agent-entry-tabbar"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func onTap() {
        self.accessory?.tap()
    }

    @objc private func onLongPress(_ recognizer: UILongPressGestureRecognizer) {
        if case .began = recognizer.state {
            self.accessory?.longPress?()
        }
    }

    override func accessibilityActivate() -> Bool {
        self.accessory?.tap()
        return true
    }

    var currentAccessory: RelayTabBarLeadingAccessory? {
        return self.accessory
    }

    /// `isVisible: false` dematerializes the glass and hides the glyph (the button on its way in or out, or under a
    /// toolbar); the view's own alpha and transform stay 1 and identity, which the native glass needs.
    func update(accessory: RelayTabBarLeadingAccessory, theme: PresentationTheme, size: CGSize, isVisible: Bool, transition: ComponentTransition) {
        self.accessory = accessory
        self.accessibilityLabel = accessory.label
        self.accessibilityIdentifier = accessory.identifier
        self.isUserInteractionEnabled = isVisible
        self.accessibilityElementsHidden = !isVisible
        self.backgroundView.frame = CGRect(origin: CGPoint(), size: size)
        self.backgroundView.update(size: size, cornerRadius: size.height * 0.5, isDark: theme.overallDarkAppearance, tintColor: .init(kind: .panel), isInteractive: true, isVisible: isVisible, transition: transition)
        let imageFrame: CGRect
        if accessory.isGlyph {
            // As the Apps circle's icon on the other side: the glyph at its own size, in the colour of the bar's
            // unselected icons (TabBarComponent's ItemComponent: tabBar.textColor; iconColor is the legacy grey).
            let side: CGFloat = 30.0
            imageFrame = CGRect(x: floor((size.width - side) * 0.5), y: floor((size.height - side) * 0.5), width: side, height: side)
            self.imageView.layer.cornerRadius = 0.0
            self.imageView.contentMode = .scaleAspectFit
            self.imageView.tintColor = theme.rootController.tabBar.textColor
            self.imageView.image = accessory.image?.withRenderingMode(.alwaysTemplate)
        } else {
            let side = floor(size.height * 0.62)
            imageFrame = CGRect(x: floor((size.width - side) * 0.5), y: floor((size.height - side) * 0.5), width: side, height: side)
            self.imageView.layer.cornerRadius = side * 0.5
            self.imageView.contentMode = .scaleAspectFill
            self.imageView.image = accessory.image
        }
        self.imageView.bounds = CGRect(origin: CGPoint(), size: imageFrame.size)
        self.imageView.center = CGPoint(x: imageFrame.midX, y: imageFrame.midY)
        transition.setAlpha(view: self.imageView, alpha: isVisible ? 1.0 : 0.0)
        transition.setScale(view: self.imageView, scale: isVisible ? 1.0 : 0.4)
    }
}
