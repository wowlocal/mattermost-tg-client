import Foundation
import UIKit
import Display
import TelegramPresentationData
import RelayAppsCore
import ChatListHeaderComponent
import ChatListTitleView
import StoryPeerListComponent
import SwiftSignalKit
import AccountContext
import TelegramCore

/// The Hub on the chat list (docs/relay-nav-activity-hub.md, §5.1): the inline band and the title hint.
///
/// - **Band.** `RelayHubInlineView` in the navigation bar's stories slot (`ChatListNavigationBar.relayHubView`):
///   pulling the main list down past its top reveals it 1:1, the list's temporary top inset being the band's height
///   (as for Telegram's stories row), and a release snaps it open or closed. No cards: no band, the pull is stock.
///   It replaced a panel that dropped over the list (the owner, TestFlight 32304).
/// - **Hint.** Up to three stacked bot avatars left of the title (where Telegram draws collapsed story avatars), with a
///   dot when a widget changed since the Hub was last opened; a tap reveals the band. Absent without the `hub` feature
///   or widgets.
/// The node is not main-actor isolated (AsyncDisplayKit), but every call comes on the main thread: the Hub's
/// main-actor API is entered with `MainActor.assumeIsolated`.
final class RelayHubChatListGlue {
    private weak var node: ChatListControllerNode?
    private let isEligible: () -> Bool
    private var hint: RelayHubTitleHintView?
    /// A needs-you widget's reason under the title (priority 90 or more).
    private var hintLabel: RelayHubHintLabelView?
    private var observer: NSObjectProtocol?
    private var inlineAdapter: RelayHubChatListInline?
    /// The snap point was passed in this drag (its haptic played).
    private var pastSnap = false
    var theme: PresentationTheme?
    /// HUB-024: a Relay passcode is set (Telegram's title is then its lock button), from the same signal the chat
    /// list's title reads (`accessChallengeData().data.isLockable`).
    private var passcodeSet = false
    private var passcodeDisposable: Disposable?
    /// PERF-001: every chat-list update lays the list out, and each layout placed the hint twice, composing the Hub
    /// (relevance verdicts for every card) several times per placement, also while a chat covered the list. Off screen
    /// the hint is only marked stale and placed when the list is back; the follow-up placement is one per run-loop
    /// turn; an unchanged placement is not redone.
    private var hintStale = false
    private var followUpPending = false
    private var lastPlacement: HintPlacement?
    /// The theme the last placement drew with (compared by identity: an address alone can be reused by a new theme).
    private weak var lastPlacementTheme: PresentationTheme?

    private struct HintPlacement: Equatable {
        var container: ObjectIdentifier
        var state: RelayHubHintState
        var titleFrame: CGRect
        var containerWidth: CGFloat
    }

    init(node: ChatListControllerNode, isEligible: @escaping () -> Bool) {
        self.node = node
        self.isEligible = isEligible
        let name = MainActor.assumeIsolated {
            return RelayHubBridge.didChange
        }
        self.observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            self?.updateHint()
            self?.installInline()
        }
    }

    deinit {
        self.passcodeDisposable?.dispose()
        if let observer = self.observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The pull past the band at which the hidden archive is revealed.
    var archiveThreshold: CGFloat {
        return MainActor.assumeIsolated {
            return self.isAvailable ? RelayHubPullController.threshold : 40.0
        }
    }

    @MainActor
    private var isAvailable: Bool {
        return self.isEligible() && RelayHubBridge.isAvailable()
    }

    @MainActor
    private var adapter: RelayHubChatListInline? {
        if let current = self.inlineAdapter {
            if RelayHubPresenter.inlineIsCurrent?(current.view) ?? true {
                return current
            }
            // Another account's store (a logout and a login in this run): a band for the current one.
            current.view.setReveal(0.0)
            if RelayHubPresenter.inline === current {
                RelayHubPresenter.inline = nil
            }
            self.inlineAdapter = nil
        }
        guard let node = self.node, let view = RelayHubPresenter.makeInline?() else {
            return nil
        }
        let adapter = RelayHubChatListInline(node: node, view: view, glue: self)
        self.inlineAdapter = adapter
        return adapter
    }

    /// The band's height on the list now (nil: no band, the pull is stock).
    var inlineHeight: CGFloat? {
        return MainActor.assumeIsolated {
            return self.inlineHeightOnMain
        }
    }

    /// The stories row shows here (the slot is the row's then).
    @MainActor
    private var storiesShow: Bool {
        guard let controller = self.node?.controller, let subscriptions = controller.orderedStorySubscriptions else {
            return false
        }
        return shouldDisplayStoriesInChatListHeader(storySubscriptions: subscriptions, isHidden: controller.location == .chatList(groupId: .archive))
    }

    @MainActor
    fileprivate var inlineHeightOnMain: CGFloat? {
        guard self.isAvailable, !self.storiesShow, let node = self.node, let adapter = self.adapter else {
            return nil
        }
        let height = adapter.view.contentHeight(width: node.bounds.width)
        return height > 0.0 ? height : nil
    }

    /// Puts the band in the navigation bar (or takes it out), at its current height.
    func installInline() {
        MainActor.assumeIsolated {
            self.installInlineOnMain()
        }
    }

    @MainActor
    fileprivate func installInlineOnMain() {
        guard let node = self.node, let bar = node.navigationBarView.view as? ChatListNavigationBar.View else {
            return
        }
        let height = self.inlineHeightOnMain
        if let height, let adapter = self.adapter {
            RelayHubPresenter.inline = adapter
            if bar.relayHubView !== adapter.view {
                bar.relayHubView = adapter.view
                bar.relayHubRevealChanged = RelayHubChatListGlue.revealHandler(adapter)
            }
            if bar.relayHubHeight != height {
                let previous = bar.relayHubHeight
                let wasOpen = previous > 0.0 && bar.relayHubReveal >= previous - 1.0
                bar.relayHubHeight = height
                // A band that shows follows its new height: the list's inset, the bar's layout now, and a band that
                // was open whole stays open whole ("N more", a card that went, a data change).
                let container = node.mainContainerNode
                let list = container.currentItemNode
                if container.tempTopInset > 0.0 {
                    container.tempTopInset = height
                } else if list.tempTopInset > 0.0 {
                    list.tempTopInset = height
                }
                bar.relayHubRelayout()
                if wasOpen {
                    let _ = list.scrollToOffsetFromTop(-height, animated: true)
                }
            }
        } else if bar.relayHubView != nil {
            let wasShowing = bar.relayHubReveal > 0.0
            bar.relayHubView = nil
            bar.relayHubHeight = 0.0
            bar.relayHubRevealChanged = nil
            self.inlineAdapter?.view.setReveal(0.0)
            if RelayHubPresenter.inline === self.inlineAdapter {
                RelayHubPresenter.inline = nil
            }
            // The band went while it showed (Edit, search, a folder tab, the last card): no gap stays above the list.
            if wasShowing, !self.storiesShow {
                node.scrollToTopIfStoriesAreExpanded()
            }
            bar.relayHubRelayout()
        }
    }

    /// The navigation bar's reveal callback (not actor-isolated: the bar calls it on the main thread).
    private static func revealHandler(_ adapter: RelayHubChatListInline) -> (CGFloat) -> Void {
        return { [weak adapter] reveal in
            MainActor.assumeIsolated {
                adapter?.view.setReveal(reveal)
            }
        }
    }

    /// This drag began with the band open whole: only then does a further pull reveal the archive (a second pull).
    private var dragBeganOpen = true

    func dragBegan() {
        self.pastSnap = false
        MainActor.assumeIsolated {
            let bar = self.node?.navigationBarView.view as? ChatListNavigationBar.View
            if let bar, bar.relayHubView != nil, bar.relayHubHeight > 0.0 {
                self.dragBeganOpen = bar.relayHubReveal >= bar.relayHubHeight - 1.0
            } else {
                self.dragBeganOpen = true
            }
        }
    }

    /// The archive may be revealed in this drag: no band, or the band was open whole when it began (the pull that
    /// opens the band never also reveals the archive; a second pull, past the open band, does).
    var archiveAllowedInThisDrag: Bool {
        return self.dragBeganOpen
    }

    /// The pull reveals `reveal` points of the band: one haptic where a release would snap it open.
    func dragChanged(reveal: CGFloat) {
        MainActor.assumeIsolated {
            guard let height = self.inlineHeightOnMain else {
                return
            }
            let past = reveal >= height * 0.5
            if past != self.pastSnap {
                self.pastSnap = past
                if past {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
        }
    }

    func dragEnded() {
    }

    /// A release in the band: open past half its height.
    func shouldSnapOpen(reveal: CGFloat, height: CGFloat) -> Bool {
        return reveal >= height * 0.5
    }

    /// The pull's state (DEBUG).
    var pullState: [String: Any] {
        return MainActor.assumeIsolated {
            let bar = self.node?.navigationBarView.view as? ChatListNavigationBar.View
            return ["inline": bar?.relayHubView != nil, "reveal": bar?.relayHubReveal ?? 0.0, "height": bar?.relayHubHeight ?? 0.0, "archive_threshold": self.archiveThreshold]
        }
    }

    /// The bar's bottom and the list's column (for an open from elsewhere while the list is on screen).
    func geometry() -> (top: CGFloat, column: CGRect)? {
        guard let node = self.node, node.isNodeLoaded, node.view.window != nil else {
            return nil
        }
        let column = node.view.convert(node.view.bounds, to: nil)
        var top = column.minY + node.view.safeAreaInsets.top + 44.0
        if let bar = node.navigationBarView.view, bar.window != nil {
            var height = bar.bounds.height
            if let header = bar as? ChatListNavigationBar.View, let clipped = header.clippedScrollOffset {
                height -= max(0.0, clipped)
            }
            top = bar.convert(CGPoint(x: 0.0, y: bar.bounds.minY + height), to: nil).y
        }
        return (top, column)
    }

    /// Opens the Hub from the hint.
    @objc private func hintTapped() {
        self.openFromHint()
    }

    /// The hint's tap (also the debug remote's): the band, revealed by scrolling the list.
    func openFromHint() {
        MainActor.assumeIsolated {
            RelayHubDebugLog.note("hint: tapped")
            self.installInlineOnMain()
            if let adapter = self.inlineAdapter, adapter.openInline() {
                return
            }
            RelayHubBridge.open(self.hint)
        }
    }

    /// Places the hint left of the title (and again shortly after, once the title has laid out).
    func updateHint() {
        self.placeHint()
        guard !self.followUpPending else {
            return
        }
        self.followUpPending = true
        DispatchQueue.main.async { [weak self] in
            self?.followUpPending = false
            self?.placeHint()
        }
    }

    /// The list is on screen again: a hint that went stale while it was covered is placed now. Called from
    /// `didEnterHierarchy`, which runs before the view has its window: the immediate placement finds none and it is the
    /// follow-up placement (next run-loop turn) that places the hint, so keep this going through `updateHint`.
    func listAppeared() {
        if self.hintStale {
            self.updateHint()
        }
    }

    private func placeHint() {
        MainActor.assumeIsolated {
            self.placeHintOnMain()
        }
    }

    @MainActor
    private func placeHintOnMain() {
        guard let node = self.node else {
            return
        }
        // Covered (a chat pushed over the list, another tab): nobody sees the hint; it is placed when the list is back.
        guard node.isNodeLoaded, node.view.window != nil else {
            self.hintStale = true
            return
        }
        self.hintStale = false
        let eligible = self.isEligible()
        if eligible {
            // An open from elsewhere (the launcher, the debug remote) while the list is on screen hangs from it.
            RelayHubPresenter.chatListGeometry = { [weak self] in
                return self?.geometry()
            }
        }
        guard let anchor = self.titleAnchor(node) else {
            RelayHubDebugLog.note("hint: no title")
            self.hint?.removeFromSuperview()
            self.hintLabel?.removeFromSuperview()
            return
        }
        let titleView = anchor.container
        let state = eligible ? RelayHubBridge.hintState() : .none
        let bots = state.isAvailable ? state.botIds : []
        guard !bots.isEmpty else {
            self.lastPlacement = nil
            RelayHubDebugLog.note("hint: hidden (eligible \(eligible), available \(state.isAvailable))")
            self.hint?.isHidden = true
            self.hintLabel?.isHidden = true
            return
        }
        let placement = HintPlacement(container: ObjectIdentifier(titleView), state: state, titleFrame: anchor.text, containerWidth: titleView.bounds.width)
        if placement == self.lastPlacement, self.lastPlacementTheme === self.theme, let hint = self.hint, hint.superview === titleView, !hint.isHidden {
            // Nothing moved: only kept above a content view the header may have made since.
            titleView.bringSubviewToFront(hint)
            if let label = self.hintLabel, label.superview === titleView, !label.isHidden {
                titleView.bringSubviewToFront(label)
            }
            return
        }
        self.lastPlacement = placement
        self.lastPlacementTheme = self.theme
        let hint: RelayHubTitleHintView
        if let current = self.hint {
            hint = current
        } else {
            hint = RelayHubTitleHintView(frame: .zero)
            hint.addTarget(self, action: #selector(self.hintTapped), for: .touchUpInside)
            self.hint = hint
        }
        if hint.superview !== titleView {
            titleView.addSubview(hint)
        }
        // Above the header's content views: the header hit-tests its subviews from the top, and a content view made
        // after the hint (the title's, on a theme or a state change) spans the title row and took the hint's taps.
        titleView.bringSubviewToFront(hint)
        (node.navigationBarView.view as? ChatListNavigationBar.View)?.relayHubHintView = hint
        hint.isHidden = false
        // Telegram's title tap wins while it does something (the passcode lock, the re-login): the hint stays a
        // picture there (its dot), and the Hub is the tab bar's button. Asked at each touch: the passcode is turned on
        // in Settings while the list is off screen, and a hint placed before that kept taking the title's tap.
        // The title view on screen, wherever the header keeps it (its primary or secondary content): the one under
        // the hint's container that is visible and in a window.
        if self.passcodeDisposable == nil, let context = node.controller?.context {
            self.passcodeDisposable = (context.sharedContext.accountManager.accessChallengeData()
            |> deliverOnMainQueue).start(next: { [weak self] view in
                self?.passcodeSet = view.data.isLockable
            })
        }
        hint.yieldsToTitle = { [weak self, weak hint] in
            if self?.passcodeSet == true {
                return true
            }
            guard let container = hint?.superview else {
                return false
            }
            var stack: [UIView] = [container]
            while let view = stack.popLast() {
                if let title = view as? ChatListTitleView {
                    if !title.isHidden, title.alpha > 0.01, title.window != nil, title.relayTitleOwnsTap {
                        return true
                    }
                    continue
                }
                if view.isHidden || view.alpha < 0.01 {
                    continue
                }
                stack.append(contentsOf: view.subviews)
            }
            return false
        }
        let theme = self.theme
        hint.update(bots: bots, unseen: state.hasUnseenChanges, ringColor: theme?.rootController.navigationBar.opaqueBackgroundColor ?? .white, dotColor: theme?.list.itemAccentColor ?? .systemBlue)
        let titleFrame = anchor.text
        // Over the title's text (rc-2: no avatars left of it), with room for the unseen dot after it.
        let height = RelayHubTitleHintView.height
        let midY = titleFrame.height > 1.0 ? titleFrame.midY : titleView.bounds.midY
        hint.frame = CGRect(x: titleFrame.minX, y: floor(midY - height / 2.0), width: titleFrame.width + RelayHubTitleHintView.dotRoom, height: height)
        self.placeLabel(in: titleView, under: titleFrame, text: state.label)
        RelayHubDebugLog.note("hint: \(bots.count) bots at \(Int(hint.frame.minX)),\(Int(hint.frame.minY)) in a title \(Int(titleView.bounds.width)) wide (text at \(Int(titleFrame.minX)), window \(titleView.window != nil))")
    }

    @MainActor
    private func placeLabel(in container: UIView, under titleFrame: CGRect, text: String?) {
        guard let text, !text.isEmpty else {
            self.hintLabel?.isHidden = true
            return
        }
        let label: RelayHubHintLabelView
        if let current = self.hintLabel {
            label = current
        } else {
            label = RelayHubHintLabelView(frame: .zero)
            label.addTarget(self, action: #selector(self.hintTapped), for: .touchUpInside)
            self.hintLabel = label
        }
        if label.superview !== container {
            container.addSubview(label)
        }
        container.bringSubviewToFront(label)
        label.isHidden = false
        label.update(text: text, color: self.theme?.list.itemAccentColor ?? .systemBlue)
        let width = label.fittingWidth(limit: max(80.0, container.bounds.width - 48.0))
        label.frame = CGRect(x: floor(titleFrame.midX - width / 2.0), y: titleFrame.maxY + 1.0, width: width, height: 14.0)
    }

    /// Where the title's text is, in the header's coordinates: Telegram's status title view when the header has one
    /// (connecting, a proxy), else the header's plain title text (Relay's "Chats"), the visible text nearest the
    /// header's centre. The hint goes on the header itself: its hit test reaches its own subviews, while the title's
    /// content view passes only its buttons and title views.
    @MainActor
    private func titleAnchor(_ node: ChatListControllerNode) -> (container: UIView, text: CGRect)? {
        guard let header = node.controller?.chatListHeaderView() else {
            return nil
        }
        if let titleView = node.controller?.findTitleView(), titleView.window != nil, titleView.titleNode.frame.width > 1.0 {
            if titleView.relayLayoutChanged == nil {
                // "Chats" ↔ "Connecting…" (with its spinner) moves the text: the hint follows.
                titleView.relayLayoutChanged = { [weak self] in
                    self?.updateHint()
                }
            }
            return (header, titleView.convert(titleView.relayContentFrame, to: header))
        }
        if let content = header.titleContentView, content.window != nil, !content.isHidden, content.bounds.width > 1.0 {
            return (header, content.convert(content.bounds, to: header))
        }
        // The main list's title is drawn by the stories row (the header always has one there, empty in Relay): its
        // text moves right of the centre to make room for the passcode padlock (HUB-025: the hint, laid out against
        // a centred estimate, put its dot on the last letter of «Чаты»).
        if let storyList = header.storyPeerListView(), storyList.window != nil, !storyList.isHidden, storyList.alpha > 0.01 {
            if storyList.relayTitleSettled == nil {
                // «Соединение…» ↔ «Чаты» animates the title on the row's own timer: the hint follows when it ends.
                storyList.relayTitleSettled = { [weak self] in
                    self?.updateHint()
                }
            }
            let frame = storyList.relayTitleFrame()
            if frame.width > 1.0, frame.height > 1.0 {
                return (header, storyList.convert(frame, to: header))
            }
        }
        // The plain title: the text that reads the tab's title ("Chats"), else the visible text nearest the centre
        // that is not in a button row.
        let wanted = node.controller?.tabBarItem.title?.lowercased()
        let centre = header.bounds.midX
        var candidates: [(view: ImmediateTextView, frame: CGRect, text: String)] = []
        var stack: [UIView] = [header]
        while let view = stack.popLast() {
            if view.isHidden || view.alpha < 0.01 || view is RelayHubTitleHintView {
                continue
            }
            if let text = view as? ImmediateTextView, let string = text.attributedText?.string, !string.isEmpty, text.bounds.width > 1.0 {
                candidates.append((text, text.convert(text.bounds, to: header), string))
            }
            stack.append(contentsOf: view.subviews)
        }
        let matching = candidates.first(where: { wanted != nil && $0.text.lowercased() == wanted })
        RelayHubDebugLog.note("hint: title candidates " + candidates.map { "\($0.text)@\(Int($0.frame.midX))" }.joined(separator: ", ") + " → \(matching?.text ?? "estimated")")
        if let matching {
            return (header, matching.frame)
        }
        // Not found as text (drawn another way): the title is centred in the header's first row, beside its buttons.
        // The network title when known ("Connecting…" with its spinner left of the text), else the tab's.
        let network = node.controller?.relayHubTitle
        guard let title = network?.text ?? node.controller?.tabBarItem.title, let row = candidates.min(by: { $0.frame.minY < $1.frame.minY }) else {
            return nil
        }
        let size = (title as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 17.0, weight: .semibold)])
        var frame = CGRect(x: floor(centre - size.width / 2.0), y: floor(row.frame.midY - size.height / 2.0), width: ceil(size.width), height: ceil(size.height))
        if network?.activity == true {
            // ChatListTitleView: the text moves right by half the indicator's room (22 + 6), the 22 pt indicator 4 pt
            // before it.
            frame.origin.x += 14.0
            frame = CGRect(x: frame.minX - 26.0, y: frame.minY, width: frame.width + 26.0, height: frame.height)
        }
        return (header, frame)
    }

    /// The hint's frame in the window (DEBUG).
    var hintFrame: CGRect? {
        guard let hint = self.hint, hint.superview != nil, !hint.isHidden else {
            return nil
        }
        return hint.convert(hint.bounds, to: nil)
    }
}

/// The band's link to the chat list: the list's scroll (the hint's open, a drag that starts on a card), and the
/// control the host and the debug remote use.
@MainActor
final class RelayHubChatListInline: RelayHubInlineScroller, RelayHubInlineControl {
    private weak var node: ChatListControllerNode?
    private weak var glue: RelayHubChatListGlue?
    let view: RelayHubInlineView

    init(node: ChatListControllerNode, view: RelayHubInlineView, glue: RelayHubChatListGlue) {
        self.node = node
        self.view = view
        self.glue = glue
        view.scroller = self
        view.heightChanged = { [weak glue] in
            glue?.installInlineOnMain()
        }
    }

    var inlineAvailable: Bool {
        return self.glue?.inlineHeightOnMain != nil
    }

    var inlineView: RelayHubInlineView? {
        return self.view
    }

    var listOffset: CGFloat? {
        return self.relayHubListOffset()
    }

    /// To the top with the band revealed, as Telegram's own `scrollToStories` (`ChatListNode.scrollToPosition`): from
    /// a list scrolled a little or far (its top not loaded) alike, the list's inset set on the list itself.
    @discardableResult
    func openInline() -> Bool {
        guard let height = self.glue?.inlineHeightOnMain, let list = self.node?.mainContainerNode.currentItemNode else {
            return false
        }
        self.glue?.installInlineOnMain()
        // From a scrolled list the reveal came to rest at the list's top with the band folded (rc-1 QA HUB-021: the
        // first tap only scrolled up, the second opened the band). Scroll to the top first, then reveal from there,
        // as the second tap did.
        var scrolled = false
        if case let .known(value) = list.visibleContentOffset(), value > 4.0 {
            scrolled = true
        } else if case .unknown = list.visibleContentOffset() {
            scrolled = true
        }
        if scrolled {
            list.scrollToPosition(.top(adjustForTempInset: false), animated: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak list] in
                list?.scrollToPosition(.topRevealing(height: height), animated: true)
            }
        } else {
            list.scrollToPosition(.topRevealing(height: height), animated: true)
        }
        return true
    }

    func closeInline() {
        self.relayHubCollapse()
    }

    private func prepareInset(_ height: CGFloat) {
        guard let container = self.node?.mainContainerNode else {
            return
        }
        container.currentItemNode.startedScrollingAtUpperBound = true
        if container.tempTopInset != height {
            container.tempTopInset = height
        }
    }

    // MARK: RelayHubInlineScroller

    func relayHubListOffset() -> CGFloat? {
        guard let list = self.node?.mainContainerNode.currentItemNode, case let .known(value) = list.visibleContentOffset() else {
            return nil
        }
        return value
    }

    func relayHubSetListOffset(_ offset: CGFloat, animated: Bool) {
        guard let list = self.node?.mainContainerNode.currentItemNode else {
            return
        }
        if offset < 0.0, let height = self.glue?.inlineHeightOnMain {
            self.prepareInset(height)
        }
        let _ = list.scrollToOffsetFromTop(offset, animated: animated)
    }

    func relayHubCollapse() {
        guard let list = self.node?.mainContainerNode.currentItemNode, let offset = self.relayHubListOffset(), offset < 0.0 else {
            return
        }
        let _ = list.scrollToOffsetFromTop(0.0, animated: true)
    }
}