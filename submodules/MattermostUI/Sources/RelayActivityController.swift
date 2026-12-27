import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import AccountContext
import PresentationDataUtils
import ComponentFlow
import GlassBackgroundComponent
import HorizontalTabsComponent

// MATTERMOST: the Activity tab (docs/relay-nav-activity-hub.md §2). One root tab for what happened to the person:
// a segment control under the title (Threads · Mentions), each segment an existing screen hosted as a child without
// its own navigation bar. Segments are data (`RelayActivitySegment`), so another one (Reactions) is one more entry.
// The tab's badge is the segments' badges summed, "@N" when one of them is a mention.

/// A segment's count, accented ("@") when it stands for mentions.
public struct RelayActivityBadge: Equatable {
    public var count: Int
    public var isAccent: Bool

    public init(count: Int, isAccent: Bool) {
        self.count = count
        self.isAccent = isAccent
    }

    public var text: String {
        return self.isAccent ? "@\(self.count)" : "\(self.count)"
    }

    /// The tab's badge: the segments' counts summed, accented when any of them is; nil at zero.
    public static func sum(_ badges: [RelayActivityBadge?]) -> RelayActivityBadge? {
        var count = 0
        var isAccent = false
        for badge in badges.compactMap({ $0 }) where badge.count > 0 {
            count += badge.count
            isAccent = isAccent || badge.isAccent
        }
        return count > 0 ? RelayActivityBadge(count: count, isAccent: isAccent) : nil
    }
}

/// One segment of the Activity tab.
public final class RelayActivitySegment {
    public let id: String
    public let title: String
    /// The screen shown under the segment control (its navigation bar is hidden; pushes go on the root stack).
    public let controller: ViewController
    public let badge: Signal<RelayActivityBadge?, NoError>
    /// The Threads segment's team switch: a menu button in the navigation bar while the segment is shown.
    public let teamSwitch: MattermostThreadsTeamSwitch?
    /// The segment became the visible one (a list may refresh).
    public let didSelect: (() -> Void)?

    public init(id: String, title: String, controller: ViewController, badge: Signal<RelayActivityBadge?, NoError>, teamSwitch: MattermostThreadsTeamSwitch? = nil, didSelect: (() -> Void)? = nil) {
        self.id = id
        self.title = title
        self.controller = controller
        self.badge = badge
        self.teamSwitch = teamSwitch
        self.didSelect = didSelect
    }
}

public final class RelayActivityController: ViewController {
    private static let lastSegmentKey = "relay.activity.segment"
    private static let segmentsRowHeight: CGFloat = 52.0

    private let context: AccountContext
    public let segments: [RelayActivitySegment]
    private var presentationData: PresentationData
    private var presentationDataDisposable: Disposable?
    private let badgesDisposable = DisposableSet()
    private var badges: [String: RelayActivityBadge] = [:]
    public private(set) var selectedSegmentId: String
    private var currentChild: ViewController?
    private var segmentsView: RelayActivitySegmentsView?
    private var validLayout: ContainerViewLayout?
    private var isVisible = false

    public init(context: AccountContext, segments: [RelayActivitySegment]) {
        precondition(!segments.isEmpty)
        self.context = context
        self.segments = segments
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let stored = UserDefaults.standard.string(forKey: RelayActivityController.lastSegmentKey)
        self.selectedSegmentId = segments.first(where: { $0.id == stored })?.id ?? segments[0].id

        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentationData))

        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style
        self.title = self.presentationData.strings.Relay_Activity_Title
        self.navigationItem.backBarButtonItem = UIBarButtonItem(title: self.presentationData.strings.Common_Back, style: .plain, target: nil, action: nil)
        self.updateTabBarItem()

        for segment in segments {
            // The child's own bar stays hidden: the Activity's bar and segment row are above it.
            segment.controller.displayNavigationBar = false
            segment.teamSwitch?.updated = { [weak self] in
                self?.updateNavigationButton()
            }
            self.badgesDisposable.add((segment.badge
            |> deliverOnMainQueue).startStrict(next: { [weak self] badge in
                guard let self else {
                    return
                }
                self.badges[segment.id] = badge
                self.updateTabBarItem()
                self.segmentsView?.update(segments: self.segmentItems(), selectedId: self.selectedSegmentId, theme: self.presentationData.theme, animated: true)
            }))
        }

        self.presentationDataDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            guard let self else {
                return
            }
            self.presentationData = presentationData
            self.title = presentationData.strings.Relay_Activity_Title
            self.statusBar.statusBarStyle = presentationData.theme.rootController.statusBarStyle.style
            self.navigationBar?.updatePresentationData(NavigationBarPresentationData(presentationData: presentationData), transition: .immediate)
            self.updateTabBarItem()
            if self.isNodeLoaded {
                self.displayNode.backgroundColor = presentationData.theme.list.plainBackgroundColor
            }
            self.segmentsView?.update(segments: self.segmentItems(), selectedId: self.selectedSegmentId, theme: presentationData.theme, animated: false)
        })

        // Re-tap of the tab: the visible segment scrolls to its top.
        self.scrollToTop = { [weak self] in
            self?.currentChild?.scrollToTop?()
        }
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.presentationDataDisposable?.dispose()
        self.badgesDisposable.dispose()
    }

    override public var shouldAutomaticallyForwardAppearanceMethods: Bool {
        return false
    }

    public var totalBadge: RelayActivityBadge? {
        return RelayActivityBadge.sum(self.segments.map { self.badges[$0.id] })
    }

    public func badge(segmentId: String) -> RelayActivityBadge? {
        return self.badges[segmentId]
    }

    public var currentController: ViewController? {
        return self.currentChild
    }

    private func updateTabBarItem() {
        let icons = relayTabBarIcons(.activity, theme: self.presentationData.theme)
        self.tabBarItem.title = self.presentationData.strings.Relay_Activity_Title
        self.tabBarItem.image = icons.image
        self.tabBarItem.selectedImage = icons.selectedImage
        self.tabBarItem.badgeValue = self.totalBadge?.text
    }

    private func segmentItems() -> [RelayActivitySegmentsView.Item] {
        return self.segments.map { segment in
            return RelayActivitySegmentsView.Item(id: segment.id, title: segment.title, badge: self.badges[segment.id].flatMap { $0.count > 0 ? $0 : nil })
        }
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNodeDidLoad()
        self.displayNode.backgroundColor = self.presentationData.theme.list.plainBackgroundColor

        let segmentsView = RelayActivitySegmentsView(selected: { [weak self] id in
            self?.selectSegment(id: id, animated: true)
        })
        self.view.addSubview(segmentsView)
        self.segmentsView = segmentsView
        segmentsView.update(segments: self.segmentItems(), selectedId: self.selectedSegmentId, theme: self.presentationData.theme, animated: false)
        self.setChild(self.segments.first(where: { $0.id == self.selectedSegmentId })?.controller)
        self.updateNavigationButton()
    }

    /// Shows the segment `id` (a tap on it, the debug remote).
    @discardableResult
    public func selectSegment(id: String, animated: Bool) -> Bool {
        guard let segment = self.segments.first(where: { $0.id == id }) else {
            return false
        }
        if self.selectedSegmentId != id {
            self.selectedSegmentId = id
            UserDefaults.standard.set(id, forKey: RelayActivityController.lastSegmentKey)
            if self.isNodeLoaded {
                self.setChild(segment.controller)
            }
        }
        segment.didSelect?()
        self.segmentsView?.update(segments: self.segmentItems(), selectedId: id, theme: self.presentationData.theme, animated: animated)
        self.updateNavigationButton()
        return true
    }

    private func setChild(_ controller: ViewController?) {
        guard controller !== self.currentChild else {
            return
        }
        if let previous = self.currentChild {
            if self.isVisible {
                previous.viewWillDisappear(false)
            }
            previous.willMove(toParent: nil)
            previous.displayNode.removeFromSupernode()
            previous.removeFromParent()
            previous.didMove(toParent: nil)
            if self.isVisible {
                previous.viewDidDisappear(false)
            }
        }
        self.currentChild = controller
        guard let controller else {
            return
        }
        controller.willMove(toParent: self)
        self.addChild(controller)
        self.displayNode.insertSubnode(controller.displayNode, at: 0)
        controller.didMove(toParent: self)
        if let layout = self.validLayout {
            self.layoutChild(controller, layout: layout, transition: .immediate)
        }
        if self.isVisible {
            controller.viewWillAppear(false)
            controller.viewDidAppear(false)
        }
    }

    /// The Threads segment's team: a menu button with the team's name.
    private func updateNavigationButton() {
        let segment = self.segments.first(where: { $0.id == self.selectedSegmentId })
        if let teamSwitch = segment?.teamSwitch, !teamSwitch.teams().isEmpty {
            let teams = teamSwitch.teams()
            let name = teams.first(where: { $0.id == teamSwitch.selectedTeamId() })?.name ?? teams[0].name
            let item = UIBarButtonItem(title: name, style: .plain, target: self, action: #selector(self.teamButtonPressed))
            item.accessibilityLabel = self.presentationData.strings.Relay_Activity_TeamAccessibility(name).string
            self.navigationItem.setRightBarButton(item, animated: false)
        } else {
            self.navigationItem.setRightBarButton(nil, animated: false)
        }
    }

    @objc private func teamButtonPressed() {
        self.presentTeamMenu()
    }

    /// The team menu of the Threads segment (the button's tap, the debug remote's `nav do=team`).
    public func presentTeamMenu() {
        guard let teamSwitch = self.segments.first(where: { $0.id == self.selectedSegmentId })?.teamSwitch else {
            return
        }
        let presentationData = self.presentationData
        let actionSheet = ActionSheetController(presentationData: presentationData)
        let selected = teamSwitch.selectedTeamId()
        var items: [ActionSheetItem] = []
        for team in teamSwitch.teams() {
            let title = team.id == selected ? "✓ " + team.name : team.name
            items.append(ActionSheetButtonItem(title: title, color: .accent, action: { [weak actionSheet] in
                actionSheet?.dismissAnimated()
                teamSwitch.select(team.id)
            }))
        }
        actionSheet.setItemGroups([
            ActionSheetItemGroup(items: items),
            ActionSheetItemGroup(items: [
                ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, color: .accent, font: .bold, action: { [weak actionSheet] in
                    actionSheet?.dismissAnimated()
                })
            ])
        ])
        self.present(actionSheet, in: .window(.root))
    }

    /// Selects a team of the Threads segment without the menu (debug remote).
    public func selectTeam(id: String) -> Bool {
        guard let teamSwitch = self.segments.first(where: { $0.teamSwitch != nil })?.teamSwitch, teamSwitch.teams().contains(where: { $0.id == id }) else {
            return false
        }
        teamSwitch.select(id)
        return true
    }

    public var selectedTeamName: String? {
        guard let teamSwitch = self.segments.first(where: { $0.id == self.selectedSegmentId })?.teamSwitch else {
            return nil
        }
        return teamSwitch.teams().first(where: { $0.id == teamSwitch.selectedTeamId() })?.name
    }

    /// The tab bar made this the selected tab (it moves the tab's controller into itself only then; a pop of a pushed
    /// screen does not). Opened from its badge: the segment that has unread, when the one last used has none. Only
    /// here, not on every appearance, or coming back from a mention's chat would land on Threads.
    override public func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard parent != nil else {
            return
        }
        if (self.badges[self.selectedSegmentId]?.count ?? 0) == 0, let unread = self.segments.first(where: { (self.badges[$0.id]?.count ?? 0) > 0 }) {
            // `setChild` gives the new child its appearance calls itself when the tab is already visible.
            self.selectSegment(id: unread.id, animated: false)
        }
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.isVisible = true
        self.currentChild?.viewWillAppear(animated)
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.currentChild?.viewDidAppear(animated)
        self.segments.first(where: { $0.id == self.selectedSegmentId })?.didSelect?()
    }

    override public func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.currentChild?.viewWillDisappear(animated)
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.isVisible = false
        self.currentChild?.viewDidDisappear(animated)
    }

    override public var additionalNavigationBarHeight: CGFloat {
        return RelayActivityController.segmentsRowHeight
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.validLayout = layout
        let navigationFrame = self.navigationLayout(layout: layout).navigationFrame
        let rowHeight = RelayActivityController.segmentsRowHeight
        if let segmentsView = self.segmentsView {
            let rowFrame = CGRect(x: layout.safeInsets.left, y: navigationFrame.maxY - rowHeight, width: layout.size.width - layout.safeInsets.left - layout.safeInsets.right, height: rowHeight)
            transition.updateFrame(view: segmentsView, frame: rowFrame)
            segmentsView.layoutRow(theme: self.presentationData.theme)
            // Above the navigation bar's node, which `displayNodeDidLoad` added.
            self.view.bringSubviewToFront(segmentsView)
        }
        if let child = self.currentChild {
            self.layoutChild(child, layout: layout, transition: transition)
        }
    }

    private func layoutChild(_ child: ViewController, layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        let top = self.navigationLayout(layout: layout).navigationFrame.maxY
        var childLayout = layout
        childLayout.size.height = max(0.0, layout.size.height - top)
        childLayout.statusBarHeight = nil
        childLayout.safeInsets.top = 0.0
        childLayout.intrinsicInsets.top = 0.0
        transition.updateFrame(view: child.view, frame: CGRect(origin: CGPoint(x: 0.0, y: top), size: childLayout.size))
        child.containerLayoutUpdated(childLayout, transition: transition)
    }

    #if DEBUG
    /// Debug: the segment control's frame in the window (AXe taps), with each segment's id, title and badge.
    public func debugSegments() -> [[String: Any]] {
        var result: [[String: Any]] = []
        let frames = self.segmentsView?.itemFramesInWindow() ?? [:]
        for segment in self.segments {
            var entry: [String: Any] = ["id": segment.id, "title": segment.title, "selected": segment.id == self.selectedSegmentId]
            if let badge = self.badges[segment.id] {
                entry["badge"] = badge.count
                entry["badgeText"] = badge.count > 0 ? badge.text : ""
                entry["accent"] = badge.isAccent
            } else {
                entry["badge"] = 0
            }
            if let frame = frames[segment.id] {
                entry["frame"] = [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) }
            }
            result.append(entry)
        }
        return result
    }
    #endif
}

/// The segment control: a glass capsule with Telegram's horizontal tabs, a badge per segment.
private final class RelayActivitySegmentsView: UIView {
    struct Item: Equatable {
        var id: String
        var title: String
        var badge: RelayActivityBadge?
    }

    private let selected: (String) -> Void
    private let backgroundContainer = GlassBackgroundContainerView()
    private let backgroundView = GlassBackgroundView()
    private let tabs = ComponentView<Empty>()
    private var items: [Item] = []
    private var selectedId: String?
    private var theme: PresentationTheme?
    private var animateNext = false

    init(selected: @escaping (String) -> Void) {
        self.selected = selected
        super.init(frame: .zero)
        self.addSubview(self.backgroundContainer)
        self.backgroundContainer.contentView.addSubview(self.backgroundView)
        self.accessibilityIdentifier = "relay-activity-segments"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(segments: [Item], selectedId: String, theme: PresentationTheme, animated: Bool) {
        let changed = segments != self.items || selectedId != self.selectedId || theme !== self.theme
        self.items = segments
        self.selectedId = selectedId
        self.theme = theme
        if changed {
            self.animateNext = self.animateNext || animated
            self.layoutRow(theme: theme)
        }
    }

    func layoutRow(theme: PresentationTheme) {
        guard self.bounds.width > 0.0, let selectedId = self.selectedId else {
            return
        }
        let transition: ComponentTransition = self.animateNext ? .spring(duration: 0.4) : .immediate
        self.animateNext = false
        let mapped = self.items.map { item -> HorizontalTabsComponent.Tab in
            let id = item.id
            return HorizontalTabsComponent.Tab(
                id: AnyHashable(id),
                content: .title(HorizontalTabsComponent.Tab.Title(text: item.title, entities: [], enableAnimations: false)),
                badge: item.badge.map { HorizontalTabsComponent.Tab.Badge(title: "\($0.count)", isAccent: $0.isAccent) },
                action: { [weak self] in
                    self?.selected(id)
                },
                contextAction: nil,
                deleteAction: nil
            )
        }
        let size = self.tabs.update(
            transition: transition,
            component: AnyComponent(HorizontalTabsComponent(
                context: nil,
                theme: theme,
                tabs: mapped,
                selectedTab: AnyHashable(selectedId),
                isEditing: false,
                layout: .fit
            )),
            environment: {},
            containerSize: CGSize(width: max(1.0, self.bounds.width - 32.0), height: 44.0)
        )
        let frame = CGRect(x: floor((self.bounds.width - size.width) / 2.0), y: floor((self.bounds.height - size.height) / 2.0), width: size.width, height: size.height)
        transition.setFrame(view: self.backgroundContainer, frame: frame)
        self.backgroundContainer.update(size: frame.size, isDark: theme.overallDarkAppearance, transition: transition)
        transition.setFrame(view: self.backgroundView, frame: CGRect(origin: .zero, size: frame.size))
        self.backgroundView.update(size: frame.size, cornerRadius: frame.height * 0.5, isDark: theme.overallDarkAppearance, tintColor: .init(kind: .panel), transition: transition)
        if let tabsView = self.tabs.view as? HorizontalTabsComponent.View {
            if tabsView.superview == nil {
                self.backgroundView.contentView.addSubview(tabsView)
                tabsView.setOverlayContainerView(overlayContainerView: self)
            }
            transition.setFrame(view: tabsView, frame: CGRect(origin: .zero, size: frame.size))
        }
    }

    /// Each segment's frame in the window: the control split evenly (the tabs' own frames are private).
    func itemFramesInWindow() -> [String: CGRect] {
        guard let window = self.window, !self.items.isEmpty else {
            return [:]
        }
        let control = self.backgroundContainer.convert(self.backgroundContainer.bounds, to: window)
        let width = control.width / CGFloat(self.items.count)
        var result: [String: CGRect] = [:]
        for (index, item) in self.items.enumerated() {
            result[item.id] = CGRect(x: control.minX + width * CGFloat(index), y: control.minY, width: width, height: control.height)
        }
        return result
    }
}
