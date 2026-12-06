import Foundation
import UIKit
import Display
import TelegramPresentationData
import RelayAppsCore
import ChatListHeaderComponent

/// The Hub on the chat list (docs/relay-nav-activity-hub.md, §5.1): the pull and the title hint.
///
/// - **Pull.** The chat list's own drag hooks (the unused stories expansion's) feed `RelayHubPullController`; on the
///   main list (every folder) the panel drops from under the navigation bar. Its 70 pt threshold is also where the
///   hidden archive is revealed while the Hub exists (`archiveThreshold`): one threshold, one haptic.
/// - **Hint.** Up to three stacked bot avatars left of the title (where Telegram draws collapsed story avatars), with a
///   dot when a widget changed since the Hub was last opened; a tap opens the Hub. Absent without the `hub` feature or
///   widgets.
/// The node is not main-actor isolated (AsyncDisplayKit), but every call comes on the main thread: the Hub's
/// main-actor API is entered with `MainActor.assumeIsolated`.
final class RelayHubChatListGlue {
    private weak var node: ChatListControllerNode?
    private let isEligible: () -> Bool
    private var pullController: RelayHubPullController?
    private var hint: RelayHubTitleHintView?
    /// A needs-you widget's reason under the title (priority 90 or more).
    private var hintLabel: RelayHubHintLabelView?
    private var observer: NSObjectProtocol?
    var theme: PresentationTheme?

    init(node: ChatListControllerNode, isEligible: @escaping () -> Bool) {
        self.node = node
        self.isEligible = isEligible
        let name = MainActor.assumeIsolated {
            return RelayHubBridge.didChange
        }
        self.observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            self?.updateHint()
        }
    }

    deinit {
        if let observer = self.observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The pull past the top at which the hidden archive is revealed: the Hub's threshold while it exists.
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
    private var pull: RelayHubPullController {
        if let current = self.pullController {
            return current
        }
        let pull = RelayHubPullController(source: self.node?.view, isAvailable: { [weak self] in
            return self?.isAvailable ?? false
        }, geometry: { [weak self] in
            return self?.geometry()
        })
        self.pullController = pull
        return pull
    }

    func dragBegan() {
        MainActor.assumeIsolated {
            self.pull.dragBegan()
        }
    }

    func dragChanged(distance: CGFloat, archiveRevealPending: Bool) {
        MainActor.assumeIsolated {
            self.pull.dragChanged(distance: distance, hapticPlayedElsewhere: archiveRevealPending)
        }
    }

    func dragEnded() {
        MainActor.assumeIsolated {
            _ = self.pull.dragEnded()
        }
    }

    /// The pull is past the top (DEBUG).
    var pullState: [String: Any] {
        return MainActor.assumeIsolated {
            return ["dragging": self.pullController?.dragging ?? false, "distance": self.pullController?.distance ?? 0.0, "locked": self.pullController?.locked ?? false, "threshold": RelayHubPullController.threshold, "archive_threshold": self.archiveThreshold]
        }
    }

    /// The panel hangs from the bottom of the chat list's navigation bar, as wide as the chat list's column.
    func geometry() -> (top: CGFloat, column: CGRect)? {
        guard let node = self.node, node.isNodeLoaded, node.view.window != nil else {
            return nil
        }
        let column = node.view.convert(node.view.bounds, to: nil)
        var top = column.minY + node.view.safeAreaInsets.top + 44.0
        if let bar = node.navigationBarView.view, bar.window != nil {
            // The header's visible bottom (title, search, filter tabs): when the list has scrolled the search field
            // away the bar's view keeps its full height, so its bounds' bottom would leave a row of the list (the
            // archive) showing above the panel (review MUST 24).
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

    /// The hint's tap (also the debug remote's).
    func openFromHint() {
        MainActor.assumeIsolated {
            guard let geometry = self.geometry() else {
                return
            }
            if let openAt = RelayHubPresenter.openAt, let source = self.hint ?? self.node?.view {
                openAt(source, geometry.top, geometry.column)
            } else {
                RelayHubBridge.open(self.hint)
            }
        }
    }

    /// Places the hint left of the title (and again shortly after, once the title has laid out).
    func updateHint() {
        self.placeHint()
        DispatchQueue.main.async { [weak self] in
            self?.placeHint()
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
        if self.isEligible() {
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
        let bots = self.isAvailable ? RelayHubBridge.hintBotIds() : []
        guard !bots.isEmpty else {
            RelayHubDebugLog.note("hint: hidden (eligible \(self.isEligible()), available \(RelayHubBridge.isAvailable()))")
            self.hint?.isHidden = true
            self.hintLabel?.isHidden = true
            return
        }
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
        hint.isHidden = false
        let theme = self.theme
        hint.update(bots: bots, unseen: RelayHubBridge.hasUnseenChanges(), ringColor: theme?.rootController.navigationBar.opaqueBackgroundColor ?? .white, dotColor: theme?.list.itemAccentColor ?? .systemBlue)
        let titleFrame = anchor.text
        let width = RelayHubTitleHintView.width(count: bots.count)
        let height = RelayHubTitleHintView.avatarSize
        let midY = titleFrame.height > 1.0 ? titleFrame.midY : titleView.bounds.midY
        hint.frame = CGRect(x: titleFrame.minX - 8.0 - width, y: floor(midY - height / 2.0), width: width, height: height)
        self.placeLabel(in: titleView, under: titleFrame)
        RelayHubDebugLog.note("hint: \(bots.count) bots at \(Int(hint.frame.minX)),\(Int(hint.frame.minY)) in a title \(Int(titleView.bounds.width)) wide (text at \(Int(titleFrame.minX)), window \(titleView.window != nil))")
    }

    @MainActor
    private func placeLabel(in container: UIView, under titleFrame: CGRect) {
        guard let text = RelayHubPresenter.hintLabel?(), !text.isEmpty else {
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
            return (header, titleView.convert(titleView.titleNode.frame, to: header))
        }
        if let content = header.titleContentView, content.window != nil, !content.isHidden, content.bounds.width > 1.0 {
            return (header, content.convert(content.bounds, to: header))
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
        guard let title = node.controller?.tabBarItem.title, let row = candidates.min(by: { $0.frame.minY < $1.frame.minY }) else {
            return nil
        }
        let size = (title as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 17.0, weight: .semibold)])
        return (header, CGRect(x: floor(centre - size.width / 2.0), y: floor(row.frame.midY - size.height / 2.0), width: ceil(size.width), height: ceil(size.height)))
    }

    /// The hint's frame in the window (DEBUG).
    var hintFrame: CGRect? {
        guard let hint = self.hint, hint.superview != nil, !hint.isHidden else {
            return nil
        }
        return hint.convert(hint.bounds, to: nil)
    }
}
