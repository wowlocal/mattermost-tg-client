import Foundation
import UIKit
import Display
import TelegramPresentationData
import RelayAppsCore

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
            top = bar.convert(bar.bounds, to: nil).maxY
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
        guard let node = self.node, let titleView = node.controller?.findTitleView() else {
            self.hint?.removeFromSuperview()
            return
        }
        let bots = self.isAvailable ? RelayHubBridge.hintBotIds() : []
        guard !bots.isEmpty else {
            self.hint?.isHidden = true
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
        let titleFrame = titleView.titleNode.frame
        let width = RelayHubTitleHintView.width(count: bots.count)
        let height = RelayHubTitleHintView.avatarSize
        let midY = titleFrame.height > 1.0 ? titleFrame.midY : titleView.bounds.midY
        hint.frame = CGRect(x: titleFrame.minX - 8.0 - width, y: floor(midY - height / 2.0), width: width, height: height)
    }

    /// The hint's frame in the window (DEBUG).
    var hintFrame: CGRect? {
        guard let hint = self.hint, hint.superview != nil, !hint.isHidden else {
            return nil
        }
        return hint.convert(hint.bounds, to: nil)
    }
}
