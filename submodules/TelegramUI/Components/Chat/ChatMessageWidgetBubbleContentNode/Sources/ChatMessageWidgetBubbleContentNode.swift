import Foundation
import UIKit
import LottieSettings
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import UndoUI
import MattermostSync
import MattermostSyncCore
import ChatControllerInteraction
import ChatMessageBubbleContentNode
import ChatMessageItemCommon
import MessageWidget
import WidgetCoreValues
import RelayTGWidgetKit
import RelayAppsCore
import ChatSwipeToReplyRecognizer

/// A Telegram-format widget in a bot's Mattermost post (docs/relay-telegram-widgets.md, §3.3), run by Telegram's
/// native widget runtime (`MessageWidgetRegistry`, one per node) and drawn inside the bubble above its caption (the
/// message's text node). Upstream's `ChatMessageWidgetBubbleContentNode` is the reference for the call sequence; this
/// one has none of upstream's newer chat hooks (resize anchors, previews, wallet, the date over
/// the widget). Main-thread passes make widgets (CoreList lays out on main); an off-main pass takes the placeholder or
/// the cached height and the widget comes with the next main-thread pass.
public final class ChatMessageWidgetBubbleContentNode: ChatMessageBubbleContentNode, RelayTGWidgetHosting {
    /// Opens a link the person tapped in a widget (docs/relay-inline-widgets.md, "Links"): Relay's in-app
    /// browser unless the link's open marker says the system browser or an app. Installed by Relay's adapter
    /// (`RelayLinkOpener`, which this module cannot depend on); without it, the chat's own link handling.
    public static var relayOpenLink: ((_ context: AccountContext, _ url: String, _ navigationController: NavigationController?) -> Void)?

    private static let path: [Int] = []

    private let registry: MessageWidgetRegistry
    private let clipView: UIView
    /// The person's taps on the widget: only they open its links.
    private let linkTaps = RelayLinkTapWitness()
    /// The bubble's swipe to reply, once it asks the widget first (`yieldSwipeToReply`).
    private weak var yieldingSwipe: ChatSwipeToReplyRecognizer?
    private var bridge: RelayTGWidgetBridge?
    private var bridgePostId: String?
    private var storageKey: RelayTGWidgetStorage.Key?
    private var laidOutUpdateAt: Int64 = 0
    private var availabilityObserver: NSObjectProtocol?
    private var sentinelObserver: NSObjectProtocol?
    /// Shown instead of a widget the sentinel turned off on this device (§3.6); a tap tries it again.
    private let crashLabel: UILabel
    private var crashKey: String?
    private static let crashPlaceholderHeight: CGFloat = 64.0

    override public var visibility: ListViewItemNodeVisibility {
        didSet {
            if case .visible = self.visibility {
                self.registry.setVisible(true)
            } else {
                self.registry.setVisible(false)
                if let storageKey = self.storageKey {
                    RelayTGWidgetStorage.shared.flush(storageKey)
                }
            }
        }
    }

    required public init(lottieSettings: LottieRenderingSettings) {
        self.registry = MessageWidgetRegistry()
        self.clipView = UIView()
        self.clipView.clipsToBounds = true
        self.crashLabel = UILabel()
        self.crashLabel.numberOfLines = 0
        self.crashLabel.textAlignment = .center
        self.crashLabel.font = UIFont.systemFont(ofSize: 14.0)
        self.crashLabel.isHidden = true

        super.init(lottieSettings: lottieSettings)

        // After a widget's snapshot is applied (its first height, a resize): the relayout reads the registry's height.
        self.registry.onLayoutChange = { [weak self] in
            guard let self, let item = self.item else {
                return
            }
            item.controllerInteraction.requestMessageUpdate(item.message.id, false, nil)
        }
        self.registry.onBridge = { [weak self] call, instance in
            self?.bridge?.handle(call, instance: instance)
        }
        self.availabilityObserver = NotificationCenter.default.addObserver(forName: MessageWidgetAvailability.didChangeNotification, object: nil, queue: .main, using: { [weak self] _ in
            guard let self, let item = self.item else {
                return
            }
            item.controllerInteraction.requestMessageUpdate(item.message.id, false, nil)
        })
        self.sentinelObserver = NotificationCenter.default.addObserver(forName: RelayTGWidgetSentinel.didChangeNotification, object: nil, queue: .main, using: { [weak self] _ in
            guard let self, let item = self.item else {
                return
            }
            item.controllerInteraction.requestMessageUpdate(item.message.id, false, nil)
        })
    }

    required public init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let availabilityObserver = self.availabilityObserver {
            NotificationCenter.default.removeObserver(availabilityObserver)
        }
        if let sentinelObserver = self.sentinelObserver {
            NotificationCenter.default.removeObserver(sentinelObserver)
        }
        // A widget's runtime is main-thread only; a node released off main hands the teardown to main.
        let registry = self.registry
        let bridge = self.bridge
        let storageKey = self.storageKey
        let teardown = {
            bridge?.cancelAll()
            registry.destroyAll()
            if let storageKey {
                RelayTGWidgetStorage.shared.flush(storageKey)
            }
        }
        if Thread.isMainThread {
            teardown()
        } else {
            Queue.mainQueue().async(teardown)
        }
    }

    override public func didLoad() {
        super.didLoad()
        self.view.insertSubview(self.clipView, at: 0)
        self.view.addSubview(self.crashLabel)
        self.clipView.addGestureRecognizer(self.linkTaps)
        // The back swipe begins after 2 pt, before the widget takes its drag at 4: it asks at the touch's down.
        self.clipView.interactiveTransitionGestureRecognizerTest = { [weak self] point in
            guard let self else {
                return false
            }
            return self.claimsHorizontalDrag(at: self.clipView.convert(point, to: self.view))
        }
    }

    // MARK: - Horizontal drags

    /// Whether the press at `point` (this view's) is on something in the widget that takes horizontal drags: a slider, a
    /// carousel, anything whose touch-action or scrolling claims them (SDK v1 §5.5).
    private func claimsHorizontalDrag(at point: CGPoint) -> Bool {
        guard !self.clipView.isHidden, self.clipView.frame.contains(point), self.registry.isLive(path: ChatMessageWidgetBubbleContentNode.path), let widgetView = self.clipView.subviews.first as? MessageWidgetView else {
            return false
        }
        return widgetView.claimsHorizontalDrag(at: self.view.convert(point, to: widgetView))
    }

    /// The bubble's swipe to reply asks the widget at the touch's down whether the drag is the widget's, as upstream's
    /// bubble does; without it the two race, and a fast first move gives the drag to the reply (WIDG-001). Elsewhere on
    /// the bubble, and on a part of the widget that claims nothing, it swipes as before. Set from here, so Telegram's
    /// bubble stays as it is.
    private func yieldSwipeToReply() {
        if let swipe = self.yieldingSwipe, let view = swipe.view, self.view.isDescendant(of: view) {
            return
        }
        var view = self.view.superview
        while let current = view {
            for recognizer in current.gestureRecognizers ?? [] {
                guard let swipe = recognizer as? ChatSwipeToReplyRecognizer else {
                    continue
                }
                let shouldBegin = swipe.shouldBegin
                swipe.shouldBegin = { [weak self, weak swipe] in
                    if let shouldBegin, !shouldBegin() {
                        return false
                    }
                    guard let self, let swipe else {
                        return true
                    }
                    return !self.claimsHorizontalDrag(at: swipe.location(in: self.view))
                }
                self.yieldingSwipe = swipe
                return
            }
            view = current.superview
        }
    }

    override public func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Before any recognizer hears of the touch; the bubble makes its recognizers after its content.
        self.yieldSwipeToReply()
        return super.hitTest(point, with: event)
    }

    /// The widget's flags as Telegram's server would compute them (§3.2): only a bot's own post asks, never in the
    /// background (v1), and a forward is a copy (v1 shows a forward's caption only, so a copy never gets here).
    static func widgetContext(item: ChatMessageBubbleContentItem, widget: RelayWidgetMessageAttribute) -> MessageWidgetContext {
        let message = item.message
        let authorIsBot = (message.author as? TelegramUser)?.botInfo != nil
        let chatType: MessageWidgetChatType
        switch message.peers[message.id.peerId] {
        case is TelegramUser, is TelegramSecretChat:
            chatType = .private
        case is TelegramGroup:
            chatType = .group
        default:
            chatType = .supergroup
        }
        let canQuery = widget.allowQueries && authorIsBot
        var viewer: MessageWidgetViewer?
        if canQuery, let own = MattermostSync.relayWidgetViewer(accountId: item.context.account.id) {
            viewer = MessageWidgetViewer(id: RelayWidgetProps.viewerId(userId: own.userId), username: own.username.isEmpty ? nil : own.username)
        }
        return MessageWidgetContext(isCopy: false, canQuery: canQuery, backgroundQuery: false, chatType: chatType, viewer: viewer)
    }

    /// The bubble's palette (sdk-v1 §5.1; upstream's `messageWidgetTheme`).
    static func palette(item: ChatMessageBubbleContentItem, incoming: Bool, layoutConstants: ChatMessageItemLayoutConstants) -> RelayTGWidgetPalette {
        let theme = item.presentationData.theme.theme
        let message = incoming ? theme.chat.message.incoming : theme.chat.message.outgoing
        let fill = bubbleColorComponents(theme: theme, incoming: incoming, wallpaper: !item.presentationData.theme.wallpaper.isEmpty).fill
        let background = RelayTGWidgetPalette.average(fill) ?? (theme.overallDarkAppearance ? .black : .white)
        return RelayTGWidgetPalette(
            dark: theme.overallDarkAppearance,
            background: background,
            text: message.primaryTextColor,
            secondaryText: message.secondaryTextColor,
            link: message.linkTextColor,
            accent: message.accentTextColor,
            button: message.polls.bar,
            buttonText: message.polls.barIconForeground,
            destructive: theme.list.itemDestructiveColor,
            fontSize: item.presentationData.fontSize.baseDisplaySize,
            lineHeight: 1.3,
            textInsets: layoutConstants.text.bubbleInsets
        )
    }

    override public func asyncLayoutContent() -> (_ item: ChatMessageBubbleContentItem, _ layoutConstants: ChatMessageItemLayoutConstants, _ preparePosition: ChatMessageBubblePreparePosition, _ messageSelection: Bool?, _ constrainedSize: CGSize, _ avatarInset: CGFloat) -> (ChatMessageBubbleContentProperties, CGSize?, CGFloat, (CGSize, ChatMessageBubbleContentPosition) -> (CGFloat, (CGFloat) -> (CGSize, (ListViewItemUpdateAnimation, Bool, ListViewItemApply?) -> Void))) {
        let registry = self.registry

        return { [weak self] item, layoutConstants, _, _, _, _ in
            let widget = item.message.relayWidget
            let anchors = MessageWidgetAnchors(width: widget?.width ?? 0, height: widget?.height ?? 0)
            let source = widget?.html ?? ""
            // The server's switch and widget bots, for this message's account (kept per account, §3.6); then the
            // sentinel: a widget that crashed Relay twice shows "Try again" instead.
            let allowedByServer = widget.map { RelayTGWidgetServerConfig.shared.renders(account: "\(item.context.account.id.int64)", bot: $0.authorId) } ?? false
            let crashed = allowedByServer && widget.map { RelayTGWidgetSentinel.shared.isDisabled(postId: $0.postId) } ?? false
            let renderable = widget != nil && allowedByServer && !crashed && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let heightKey = AnyHashable(item.message.stableId)
            let incoming = item.message.effectivelyIncoming(item.context.account.peerId)
            let contentProperties = ChatMessageBubbleContentProperties(hidesSimpleAuthorHeader: false, headerSpacing: 5.0, hidesBackground: .never, forceFullCorners: false, forceAlignment: .none)

            return (contentProperties, nil, CGFloat.greatestFiniteMagnitude, { constrainedSize, position in
                // Inside the bubble as a photo sits in one: the photo's insets, its corners.
                let insets = layoutConstants.image.bubbleInsets
                let maximumWidgetWidth = max(1.0, constrainedSize.width - insets.left - insets.right)
                let widgetWidth = MessageWidgetBubbleSize.width(anchors: anchors, maximumWidth: maximumWidgetWidth)

                let isMainThreadPass = Thread.isMainThread
                var reported: CGFloat?
                var cached: CGFloat?
                var failedToStart = false
                if isMainThreadPass, let widget {
                    RelayTGWidgets.bootstrap()
                    var bubbleIsVisible = false
                    if let self, case .visible = self.visibility {
                        bubbleIsVisible = true
                    }
                    registry.setVisible(bubbleIsVisible)
                    registry.stoppedLabel = RelayTGWidgets.stoppedLabel
                    registry.maxMessageLength = RelayTGWidgets.maxMessageLength
                    registry.locale = item.presentationData.strings.baseLanguageCode
                    let storageKey = RelayTGWidgetStorage.Key.post(account: "\(item.context.account.id.int64)", postId: widget.postId)
                    registry.storage = RelayTGWidgetStorage.shared.preload(storageKey)
                    registry.onStorageCommit = { commit in
                        RelayTGWidgetStorage.shared.commit(storageKey, commit)
                    }
                    if let self {
                        self.storageKey = storageKey
                        if self.bridgePostId != widget.postId {
                            self.bridge?.cancelAll()
                            self.bridge = RelayTGWidgetBridge(target: .post(postId: widget.postId), host: self)
                            self.bridgePostId = widget.postId
                        }
                    }
                    registry.beginPass(ownerId: heightKey, theme: ChatMessageWidgetBubbleContentNode.palette(item: item, incoming: incoming, layoutConstants: layoutConstants).theme)
                    registry.context = ChatMessageWidgetBubbleContentNode.widgetContext(item: item, widget: widget)
                    registry.state = MessageWidgetState(chatData: widget.chatData.map { Data($0.utf8) }, publicData: widget.publicData.map { Data($0.utf8) })
                    if renderable {
                        registry.maximumHeight = anchors.height > 0 ? MessageWidgetBubbleSize.height(anchors: anchors, reported: nil, cached: nil) : MessageWidgetBubbleSize.maximumHeight
                        RelayTGWidgetSentinel.shared.willBoot(postId: widget.postId)
                        if registry.size(path: ChatMessageWidgetBubbleContentNode.path, source: source, width: widgetWidth) != nil {
                            reported = registry.reportedHeight(path: ChatMessageWidgetBubbleContentNode.path, source: source)
                            if reported != nil {
                                RelayTGWidgetSentinel.shared.didReport(postId: widget.postId)
                            }
                        } else {
                            failedToStart = true
                            RelayTGWidgetSentinel.shared.didReport(postId: widget.postId)
                        }
                    }
                    registry.endPass()
                    if anchors.height <= 0, let reported {
                        MessageWidgetHeightCache.shared.set(reported, anchor: .top, for: heightKey)
                    }
                    cached = MessageWidgetHeightCache.shared.height(for: heightKey)
                } else if !isMainThreadPass {
                    cached = MessageWidgetHeightCache.shared.height(for: heightKey)
                }
                let showsWidget = renderable && !failedToStart
                let widgetHeight: CGFloat = showsWidget ? MessageWidgetBubbleSize.height(anchors: anchors, reported: reported, cached: cached) : 0.0
                let contentWidth = widgetWidth + insets.left + insets.right
                let crashHeight: CGFloat = crashed ? ChatMessageWidgetBubbleContentNode.crashPlaceholderHeight : 0.0

                return (contentWidth, { boundingWidth in
                    let layoutSize = CGSize(width: boundingWidth, height: showsWidget ? widgetHeight + insets.top + insets.bottom : (crashed ? crashHeight + insets.top + insets.bottom : 0.0))
                    let widgetFrame = CGRect(x: floor((boundingWidth - widgetWidth) / 2.0), y: insets.top, width: widgetWidth, height: widgetHeight)
                    // The photo's corners: the bubble's radius less the inset where the bubble's edge is, merged where the
                    // caption (or a neighbour) joins it.
                    var topRadius = layoutConstants.image.defaultCornerRadius
                    var bottomRadius = layoutConstants.image.defaultCornerRadius
                    if case let .linear(top, bottom) = position {
                        if case .Neighbour = top {
                            topRadius = layoutConstants.image.contentMergedCornerRadius
                        }
                        if case .Neighbour = bottom {
                            bottomRadius = layoutConstants.image.contentMergedCornerRadius
                        }
                    }

                    return (layoutSize, { [weak self] animation, _, _ in
                        guard let self else {
                            return
                        }
                        self.item = item
                        if let widget {
                            self.laidOutUpdateAt = widget.updateAt
                        }
                        animation.animator.updateFrame(layer: self.clipView.layer, frame: widgetFrame, completion: nil)
                        self.clipView.layer.cornerRadius = max(topRadius, bottomRadius)
                        if #available(iOS 13.0, *) {
                            self.clipView.layer.cornerCurve = .continuous
                        }
                        var corners: CACornerMask = []
                        if topRadius >= bottomRadius {
                            corners.formUnion([.layerMinXMinYCorner, .layerMaxXMinYCorner])
                        }
                        if bottomRadius >= topRadius {
                            corners.formUnion([.layerMinXMaxYCorner, .layerMaxXMaxYCorner])
                        }
                        self.clipView.layer.maskedCorners = corners
                        self.clipView.isHidden = !showsWidget
                        self.crashKey = crashed ? widget.map { "post:" + $0.postId } : nil
                        self.crashLabel.isHidden = !crashed
                        if crashed {
                            self.crashLabel.text = RelayTGWidgets.disabledAfterCrashLabel
                            self.crashLabel.textColor = incoming ? item.presentationData.theme.theme.chat.message.incoming.secondaryTextColor : item.presentationData.theme.theme.chat.message.outgoing.secondaryTextColor
                            self.crashLabel.frame = CGRect(x: widgetFrame.minX + 8.0, y: insets.top, width: max(1.0, widgetWidth - 16.0), height: crashHeight)
                        }

                        guard isMainThreadPass else {
                            return
                        }
                        if showsWidget, let live = registry.view(path: ChatMessageWidgetBubbleContentNode.path, source: source) {
                            for subview in self.clipView.subviews where subview !== live {
                                subview.removeFromSuperview()
                            }
                            if live.superview !== self.clipView {
                                self.clipView.addSubview(live)
                            }
                            live.frame = CGRect(origin: CGPoint(), size: CGSize(width: widgetWidth, height: max(widgetHeight, reported ?? 0.0)))
                        } else {
                            for subview in self.clipView.subviews {
                                subview.removeFromSuperview()
                            }
                        }
                        ChatMessageWidgetBubbleContentNode.noteLive(self)
                    })
                })
            })
        }
    }

    override public func tapActionAtPoint(_ point: CGPoint, gesture: TapLongTapOrDoubleTapGesture, isEstimating: Bool) -> ChatMessageBubbleContentTapAction {
        if !self.crashLabel.isHidden, let key = self.crashKey, self.crashLabel.frame.insetBy(dx: -8.0, dy: 0.0).contains(point) {
            // "Try again": the person's own choice to boot a widget that crashed Relay before.
            return ChatMessageBubbleContentTapAction(content: .custom({
                RelayTGWidgetSentinel.shared.enable(key: key)
            }))
        }
        // A live widget takes its own touches (widget-sandbox v0.1.2): every tap over it is the widget's, so the bubble's
        // recognizer fails there; a hold is the widget's only where its touch-action claims it, otherwise the menu.
        if !self.clipView.isHidden, self.clipView.frame.contains(point), self.registry.isLive(path: ChatMessageWidgetBubbleContentNode.path) {
            let widgetView = self.clipView.subviews.first as? MessageWidgetView
            let hold = widgetView.map { $0.pressClaimsHold(at: self.view.convert(point, to: $0), duringTouch: isEstimating) } ?? false
            return ChatMessageBubbleContentTapAction(content: .ignore, hasLongTapAction: hold)
        }
        return ChatMessageBubbleContentTapAction(content: .none)
    }

    override public func updateIsExtractedToContextPreview(_ value: Bool) {
        super.updateIsExtractedToContextPreview(value)
        if value {
            // The message's menu took the press: the widget's touch ends.
            (self.clipView.subviews.first as? MessageWidgetView)?.cancelTouches()
        }
    }

    override public func animateInsertion(_ currentTimestamp: Double, duration: Double) {
        self.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.2)
    }

    override public func animateAdded(_ currentTimestamp: Double, duration: Double) {
        self.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.2)
    }

    override public func animateRemoved(_ currentTimestamp: Double, duration: Double) {
        self.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.2, removeOnCompletion: false)
    }

    // MARK: - RelayTGWidgetHosting

    public func relayTGWidgetRequest(target: RelayTGWidgetTarget, data: Data, completion: @escaping (MessageWidgetRequestOutcome) -> Void) -> () -> Void {
        guard let item = self.item, case let .post(postId) = target, let text = String(data: data, encoding: .utf8) else {
            completion(.failed)
            return {}
        }
        return MattermostSync.relayWidgetQuery(accountId: item.context.account.id, postId: postId, data: text, completion: { outcome in
            switch outcome {
            case let .answered(result):
                completion(.answered(result.map { Data($0.utf8) }))
            case .timeout:
                completion(.timeout)
            case .rateLimited:
                completion(.rateLimited)
            case .failed:
                completion(.failed)
            }
        })
    }

    public func relayTGWidgetOpenLink(url: String) {
        let verdict = self.linkTaps.take()
        guard verdict == .open, let item = self.item else {
            Logger.shared.log("RelayWidget", "link not opened (\(verdict.rawValue)): \(RelayAppActivityLog.redact(url))")
            return
        }
        if let open = ChatMessageWidgetBubbleContentNode.relayOpenLink {
            open(item.context, url, item.controllerInteraction.navigationController())
        } else {
            item.controllerInteraction.openUrl(ChatControllerInteraction.OpenUrl(url: RelayLinkOpen.displayed(url), concealed: false))
        }
    }

    public func relayTGWidgetDidCopy(text: String) {
        self.item?.controllerInteraction.displayUndo(.copy(text: text))
    }

    // MARK: - DEBUG state

    private static var liveNodes: [WeakNode] = []

    private struct WeakNode {
        weak var node: ChatMessageWidgetBubbleContentNode?
    }

    private static func noteLive(_ node: ChatMessageWidgetBubbleContentNode) {
        ChatMessageWidgetBubbleContentNode.liveNodes.removeAll { $0.node == nil || $0.node === node }
        ChatMessageWidgetBubbleContentNode.liveNodes.append(WeakNode(node: node))
    }

    /// The widgets on screen now (the debug remote's `tgwidget do=state`): post, running, height, the applied
    /// `update_at`, errors and the bridge's log.
    public static func debugState() -> [[String: Any]] {
        var result: [[String: Any]] = []
        for entry in ChatMessageWidgetBubbleContentNode.liveNodes {
            guard let node = entry.node, let item = node.item, let widget = item.message.relayWidget else {
                continue
            }
            var row: [String: Any] = [
                "post_id": widget.postId,
                "message_id": item.message.id.id,
                "live": node.registry.isLive(path: ChatMessageWidgetBubbleContentNode.path),
                "update_at": node.laidOutUpdateAt,
                "frame": [node.clipView.frame.minX, node.clipView.frame.minY, node.clipView.frame.width, node.clipView.frame.height],
                "window_frame": { () -> [CGFloat] in
                    guard node.clipView.window != nil else {
                        return []
                    }
                    let r = node.clipView.convert(node.clipView.bounds, to: nil)
                    return [r.minX, r.minY, r.width, r.height]
                }(),
                "visible": { if case .visible = node.visibility { return true } else { return false } }(),
                "reported_height": node.registry.reportedHeight(path: ChatMessageWidgetBubbleContentNode.path, source: widget.html) ?? NSNull(),
            ]
            if let state = node.registry.runState(path: ChatMessageWidgetBubbleContentNode.path, source: widget.html) {
                row["failed_to_start"] = state.failedToStart
            }
            // The widget's view: the same id across state edits means the widget was not restarted.
            if let view = node.clipView.subviews.first {
                row["view_id"] = String(UInt(bitPattern: ObjectIdentifier(view).hashValue), radix: 16)
            }
            row["bridge"] = node.bridge?.log ?? []
            result.append(row)
        }
        return result
    }
}

extension RelayTGWidgetPalette {
    /// The colours' mean, channel by channel (a gradient bubble's one colour, sdk-v1 §5.1).
    static func average(_ colors: [UIColor]) -> UIColor? {
        guard !colors.isEmpty else {
            return nil
        }
        var sum: (CGFloat, CGFloat, CGFloat, CGFloat) = (0.0, 0.0, 0.0, 0.0)
        for color in colors {
            var r: CGFloat = 0.0, g: CGFloat = 0.0, b: CGFloat = 0.0, a: CGFloat = 0.0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            sum = (sum.0 + r, sum.1 + g, sum.2 + b, sum.3 + a)
        }
        let count = CGFloat(colors.count)
        return UIColor(red: sum.0 / count, green: sum.1 / count, blue: sum.2 / count, alpha: sum.3 / count)
    }
}
