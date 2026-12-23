import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import ContextUI
import UndoUI
import TabBarUI
import MattermostSync
import MattermostSyncCore
import RelayBrowserKit
import RelayAgentSessionRelay
import BrowserUI
import RelayApps

// The floating otter (docs/relay-otter.md): the agent's face in a window like Telegram's in-app video PiP, on every
// screen. It is a top-level overlay of the main window (as `OverlayMediaControllerImpl`), snaps, flings and tucks as
// the PiP does (`RelayOtterGeometry`, a port of `OverlayMediaControllerNode`), keeps clear of the tab bar, the chat's
// composer, Telegram's minimized bar and the keyboard, and shows the agent's state (`RelayOtterMood`). A tap opens
// the agent's sheet; the sheet's swipe-down collapses back into it.

// MARK: - The overlay controller

final class RelayOtterController: ViewController {
    var otterNode: RelayOtterControllerNode {
        return self.displayNode as! RelayOtterControllerNode
    }

    init() {
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadDisplayNode() {
        self.displayNode = RelayOtterControllerNode()
        self.displayNodeDidLoad()
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.otterNode.containerLayoutUpdated(layout, transition: transition)
    }
}

private final class RelayOtterControllerView: UITracingLayerView {
    var hitTestImpl: ((CGPoint, UIEvent?) -> UIView?)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        return self.hitTestImpl?(point, event)
    }
}

/// The overlay's node: only the window takes touches; everything else passes through to the app.
final class RelayOtterControllerNode: ASDisplayNode, ASGestureRecognizerDelegate {
    let windowNode = RelayOtterWindowNode()

    private(set) var layout: ContainerViewLayout?
    /// What must not be covered (in this node's coordinates, the window's) and the top limit; set by `RelayOtter`.
    private var obstructions: [CGRect] = []
    private var topLimit: CGFloat = 0.0
    private(set) var place = RelayOtterGeometry.Place.initial
    private(set) var scale: CGFloat = 1.0
    /// Shown as far as the app is concerned (on, an agent, nothing in front of everything).
    private var wanted = false
    /// Shown on screen now (also needs room in its corner).
    private(set) var isShown = false
    private(set) var isDragging = false
    private var dragStart = CGPoint()
    private var pinchStartScale: CGFloat = 1.0
    /// While it flies off for «Скрыть выдру».
    private var isLeaving = false
    /// Its own long-press menu is up.
    var isInteractionSuspended = false

    var tapped: (() -> Void)?
    var longPressed: (() -> Void)?
    var placeChanged: ((RelayOtterGeometry.Place, CGFloat) -> Void)?

    override init() {
        super.init()
        self.setViewBlock({
            return RelayOtterControllerView()
        })
        self.addSubnode(self.windowNode)
        self.windowNode.alpha = 0.0
    }

    override func didLoad() {
        super.didLoad()
        (self.view as? RelayOtterControllerView)?.hitTestImpl = { [weak self] point, event in
            // While its own menu is up the window takes nothing: a tap on it falls to the menu's dim and closes the
            // menu, as a tap on a context menu's source does in Telegram (review fix).
            guard let self, self.isShown, !self.isLeaving, !self.isInteractionSuspended else {
                return nil
            }
            let frame = self.windowNode.frame
            guard frame.contains(point) else {
                return nil
            }
            return self.windowNode.view
        }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panGesture(_:)))
        pan.delegate = self.wrappedGestureRecognizerDelegate
        self.windowNode.view.addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(self.pinchGesture(_:)))
        pinch.delegate = self.wrappedGestureRecognizerDelegate
        self.windowNode.view.addGestureRecognizer(pinch)
        let long = UILongPressGestureRecognizer(target: self, action: #selector(self.longPressGesture(_:)))
        long.minimumPressDuration = 0.4
        self.windowNode.view.addGestureRecognizer(long)
        let tap = UITapGestureRecognizer(target: self, action: #selector(self.tapGesture(_:)))
        tap.require(toFail: long)
        self.windowNode.view.addGestureRecognizer(tap)
        // A place restored before the window had a view (a relaunch with it tucked).
        self.windowNode.updateTuckEdge(left: self.place.tucked ? self.place.corner.isLeft : nil, adjusting: false)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // A held press that then moves is either the menu or a drag, never both (review fix).
        let exclusive: (UIGestureRecognizer) -> Bool = { $0 is UIPinchGestureRecognizer || $0 is UILongPressGestureRecognizer }
        return !(exclusive(gestureRecognizer) || exclusive(otherGestureRecognizer))
    }

    func restore(place: RelayOtterGeometry.Place, scale: CGFloat) {
        self.place = place
        self.scale = RelayOtterGeometry.clampScale(scale)
        self.windowNode.updateTuckEdge(left: place.tucked ? place.corner.isLeft : nil, adjusting: false)
        self.relayout(transition: .immediate)
    }

    /// rc-3 OTTE-014: in a chat, an otter in a bottom corner sits in the same side's top corner for the visit (as
    /// Telegram's PiP keeps clear of the newest messages and the composer): the saved place does not change. nil: the
    /// saved place. A drag during the visit ends it (`draggedThisVisit`).
    private(set) var visitPlace: RelayOtterGeometry.Place?
    /// The person dragged the window since the current chat visit began: their place wins until they leave.
    var draggedThisVisit = false

    /// Where the window sits now: the visit's place, else the saved one.
    var effectivePlace: RelayOtterGeometry.Place {
        return self.visitPlace ?? self.place
    }

    func setVisitPlace(_ place: RelayOtterGeometry.Place?) {
        guard place != self.visitPlace else {
            return
        }
        self.visitPlace = place
        // Telegram's PiP moving between corners: one spring.
        self.relayout(transition: .animated(duration: 0.35, curve: .spring))
    }

    var isRegular: Bool {
        guard let layout = self.layout else {
            return false
        }
        return layout.metrics.widthClass == .regular && layout.metrics.heightClass == .regular
    }

    var windowSize: CGSize {
        return RelayOtterGeometry.windowSize(regular: self.isRegular, scale: self.scale)
    }

    func geometryBounds() -> RelayOtterGeometry.Bounds? {
        guard let layout = self.layout else {
            return nil
        }
        let size = self.windowSize
        // The overlay's layout can come without the bottom safe area (rc-3 iPad: the bottom-right default sat on the
        // home indicator), so the window's own safe area counts too.
        let bottomSafe = max(layout.safeInsets.bottom, layout.intrinsicInsets.bottom, self.isNodeLoaded ? (self.view.window?.safeAreaInsets.bottom ?? 0.0) : 0.0)
        let screenBottom = layout.size.height - max(bottomSafe, 4.0)
        var obstructions = self.obstructions
        if let inputHeight = layout.inputHeight, inputHeight > 0.0 {
            obstructions.append(CGRect(x: 0.0, y: layout.size.height - inputHeight, width: layout.size.width, height: inputHeight))
        }
        let leftSpan = RelayOtterGeometry.span(left: true, width: size.width, size: layout.size, leftInset: layout.safeInsets.left, rightInset: layout.safeInsets.right)
        let rightSpan = RelayOtterGeometry.span(left: false, width: size.width, size: layout.size, leftInset: layout.safeInsets.left, rightInset: layout.safeInsets.right)
        // Below the navigation bar: Telegram's PiP uses status bar + 44; the glass bar's round buttons reach 52 pt
        // under the status bar (measured on the chat list's compose button), so the window starts under them.
        let top = max(self.topLimit, (layout.statusBarHeight ?? layout.safeInsets.top) + 52.0)
        return RelayOtterGeometry.Bounds(size: layout.size, top: top, leftInset: layout.safeInsets.left, rightInset: layout.safeInsets.right,
                                         bottomLeft: RelayOtterGeometry.bottomLimit(span: leftSpan, obstructions: obstructions, screenBottom: screenBottom),
                                         bottomRight: RelayOtterGeometry.bottomLimit(span: rightSpan, obstructions: obstructions, screenBottom: screenBottom))
    }

    func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        self.layout = layout
        self.relayout(transition: transition)
    }

    /// From `RelayOtter`'s reading of the screen: what not to cover, the top limit, whether it may show.
    func update(obstructions: [CGRect], top: CGFloat, wanted: Bool, transition: ContainedViewLayoutTransition) {
        let changed = obstructions != self.obstructions || top != self.topLimit || wanted != self.wanted
        self.obstructions = obstructions
        self.topLimit = top
        self.wanted = wanted
        if changed {
            self.relayout(transition: transition)
        }
    }

    /// The window's frame for its place now.
    func targetFrame() -> CGRect? {
        guard let bounds = self.geometryBounds() else {
            return nil
        }
        return RelayOtterGeometry.frame(self.effectivePlace, size: self.windowSize, bounds: bounds)
    }

    var hasRoom: Bool {
        guard let bounds = self.geometryBounds() else {
            return false
        }
        let place = self.effectivePlace
        return place.tucked || RelayOtterGeometry.hasRoom(place.corner, size: self.windowSize, bounds: bounds)
    }

    private func relayout(transition: ContainedViewLayoutTransition) {
        guard let bounds = self.geometryBounds(), !self.isLeaving else {
            return
        }
        let size = self.windowSize
        let place = self.effectivePlace
        let shown = self.wanted && (place.tucked || RelayOtterGeometry.hasRoom(place.corner, size: size, bounds: bounds))
        if !self.isDragging {
            let frame = RelayOtterGeometry.frame(place, size: size, bounds: bounds)
            if self.windowNode.frame.isEmpty || !self.isShown {
                // Appearing: no slide from an old place.
                self.windowNode.frame = frame
            } else {
                transition.updateFrame(node: self.windowNode, frame: frame)
            }
            self.windowNode.update(size: size, transition: self.windowNode.frame.size == size ? transition : .immediate)
        }
        self.setShown(shown)
    }

    private func setShown(_ shown: Bool) {
        guard shown != self.isShown else {
            return
        }
        self.isShown = shown
        self.windowNode.setShown(shown)
        let transition = ContainedViewLayoutTransition.animated(duration: 0.2, curve: .easeInOut)
        transition.updateAlpha(node: self.windowNode, alpha: shown ? 1.0 : 0.0)
        if shown {
            self.windowNode.layer.animateScale(from: 0.85, to: 1.0, duration: 0.3, timingFunction: kCAMediaTimingFunctionSpring)
        }
        self.windowNode.view.accessibilityElementsHidden = !shown
    }

    /// Before the sheet comes up from it: the window shrinks away into the sheet.
    func shrinkAway() {
        guard self.isShown else {
            return
        }
        self.isShown = false
        self.windowNode.setShown(false)
        self.windowNode.alpha = 0.0
        self.windowNode.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.2)
        self.windowNode.layer.animateScale(from: 1.0, to: 0.6, duration: 0.25)
    }

    /// «Скрыть выдру»: it flies off its side, then `completion`.
    func leave(completion: @escaping () -> Void) {
        guard let bounds = self.geometryBounds(), self.isShown else {
            completion()
            return
        }
        self.isLeaving = true
        let from = self.windowNode.frame
        // Off its side from where it shows (a tucked window flies off from its edge too; review fix).
        let to = RelayOtterGeometry.frame(RelayOtterGeometry.Place(corner: self.effectivePlace.corner, tucked: false), size: self.windowSize, bounds: bounds, hidden: true)
        self.windowNode.frame = to
        self.windowNode.layer.animateFrame(from: from, to: to, duration: 0.3, timingFunction: kCAMediaTimingFunctionSpring, completion: { [weak self] _ in
            guard let self else {
                return
            }
            self.isLeaving = false
            self.isShown = false
            self.windowNode.setShown(false)
            self.windowNode.alpha = 0.0
            completion()
        })
    }

    // MARK: Gestures (OverlayMediaControllerNode.panGesture / pinchGesture)

    @objc private func panGesture(_ recognizer: UIPanGestureRecognizer) {
        guard let layout = self.layout else {
            return
        }
        switch recognizer.state {
        case .began:
            self.isDragging = true
            self.draggedThisVisit = true
            self.dragStart = self.windowNode.frame.origin
            self.windowNode.wake()
        case .changed:
            let translation = recognizer.translation(in: self.view)
            var frame = self.windowNode.frame
            frame.origin = self.dragStart.offsetBy(dx: translation.x, dy: translation.y)
            self.windowNode.updateTuckEdge(left: RelayOtterGeometry.dragEdgeIsLeft(center: CGPoint(x: frame.midX, y: frame.midY), width: layout.size.width), adjusting: true)
            self.windowNode.frame = frame
        case .ended, .cancelled:
            self.isDragging = false
            guard let bounds = self.geometryBounds() else {
                return
            }
            let previous = self.windowNode.frame
            let center = CGPoint(x: previous.midX, y: previous.midY)
            var (corner, tuck) = RelayOtterGeometry.release(center: center, velocity: recognizer.velocity(in: self.view), bounds: bounds)
            // A corner without room (keyboard up in landscape) takes the top of that side.
            if !tuck && !RelayOtterGeometry.hasRoom(corner, size: self.windowSize, bounds: bounds) {
                corner = RelayOtterGeometry.Corner(left: corner.isLeft, top: true)
            }
            self.place = RelayOtterGeometry.Place(corner: corner, tucked: tuck)
            // Where the person put it wins over the chat's visit place (OTTE-014).
            self.visitPlace = nil
            self.windowNode.updateTuckEdge(left: tuck ? corner.isLeft : nil, adjusting: false)
            let target = RelayOtterGeometry.frame(self.place, size: self.windowSize, bounds: bounds)
            self.windowNode.frame = target
            self.windowNode.layer.animateFrame(from: previous, to: target, duration: 0.3, timingFunction: kCAMediaTimingFunctionSpring)
            self.placeChanged?(self.place, self.scale)
        default:
            break
        }
    }

    @objc private func pinchGesture(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            self.pinchStartScale = self.scale
            self.windowNode.isResizing = true
            self.windowNode.wake()
        case .changed:
            let updated = RelayOtterGeometry.clampScale(self.pinchStartScale * recognizer.scale)
            if updated != self.scale {
                self.scale = updated
                self.relayout(transition: .immediate)
            }
        case .ended, .cancelled:
            self.windowNode.isResizing = false
            self.placeChanged?(self.place, self.scale)
        default:
            break
        }
    }

    @objc private func tapGesture(_ recognizer: UITapGestureRecognizer) {
        guard case .ended = recognizer.state else {
            return
        }
        self.windowNode.wake()
        if self.place.tucked {
            // The PiP: a tap on the tucked window brings it back.
            self.untuck()
            return
        }
        self.tapped?()
    }

    func untuck() {
        guard self.place.tucked else {
            return
        }
        self.place.tucked = false
        self.windowNode.updateTuckEdge(left: nil, adjusting: true)
        self.relayout(transition: .animated(duration: 0.3, curve: .spring))
        self.placeChanged?(self.place, self.scale)
    }

    @objc private func longPressGesture(_ recognizer: UILongPressGestureRecognizer) {
        if case .began = recognizer.state, !self.isDragging {
            self.windowNode.wake()
            self.longPressed?()
        }
    }

    func setPlace(_ place: RelayOtterGeometry.Place, scale: CGFloat? = nil, animated: Bool) {
        self.place = place
        if let scale {
            self.scale = RelayOtterGeometry.clampScale(scale)
        }
        self.windowNode.updateTuckEdge(left: place.tucked ? place.corner.isLeft : nil, adjusting: false)
        self.relayout(transition: animated ? .animated(duration: 0.3, curve: .spring) : .immediate)
        self.placeChanged?(self.place, self.scale)
    }
}

// MARK: - The coordinator

private final class RelayOtterMenuSource: ContextReferenceContentSource {
    private let view: UIView
    private let actionsPosition: ContextControllerReferenceViewInfo.ActionsPosition

    /// `above`: the menu opens above the window (a bottom corner), as the Apps button's menu over the tab bar; below
    /// it otherwise. rc-3 (bottom-right default): the menu opened over the window and the window hid its rows.
    init(view: UIView, above: Bool) {
        self.view = view
        self.actionsPosition = above ? .top : .bottom
    }

    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.view, contentAreaInScreenSpace: mainWindowScreenBounds, actionsPosition: self.actionsPosition)
    }
}

@MainActor
final class RelayOtter {
    static let shared = RelayOtter()

    static let enabledKey = "relay.otter.enabled"
    private static let cornerKey = "relay.otter.corner"
    private static let tuckedKey = "relay.otter.tucked"
    private static let scaleKey = "relay.otter.scale"

    /// «Плавающая выдра» (`relay.otter`), on by default.
    static var enabled: Bool {
        return (UserDefaults.standard.object(forKey: RelayOtter.enabledKey) as? Bool) ?? RelayOtterDefaults.enabled
    }

    weak var app: AuthorizedApplicationContext?
    private(set) var controller: RelayOtterController?
    private weak var window: Window1?
    private var accountId: AccountRecordId?
    private var bot: RelayAgentBotChat?
    /// The person's DMs with agent bots (rc-4, the owner: «когда мы зашли в виталика нет смысла показывать floating
    /// кнопку»): inside one of them, or one of its threads or topics, the chat itself shows what the agent does.
    private var agentChatPeerIds = Set<EnginePeer.Id>()
    private var botCheckAt = Date.distantPast
    private var moodState = RelayOtterMoodState()
    private(set) var mood: RelayOtterMood = .idle
    private var moodGeneration = 0
    private var typingDisposable: Disposable?
    private var postsDisposable: Disposable?
    private var timer: SwiftSignalKit.Timer?
    private weak var menu: ContextController?
    private let haptic = HapticFeedback()
    /// After a tap the sheet takes a moment to come up (its topic is looked up first): the window stays away
    /// meanwhile instead of blinking back.
    private var awayUntil = Date.distantPast
    /// Why it is not shown (the debug state): "", "off", "no-agent", "sheet", "menu", "alert", "media", "call",
    /// "camera", "attach", "no-room".
    private(set) var hiddenReason = "off"
    private var lastAnimationsEnabled = true
    weak var hiddenToast: UndoOverlayController?

    /// Logged out: subscriptions and the timer stop, the window goes away.
    private func stop() {
        self.typingDisposable?.dispose()
        self.typingDisposable = nil
        self.postsDisposable?.dispose()
        self.postsDisposable = nil
        self.timer?.invalidate()
        self.timer = nil
        self.accountId = nil
        self.bot = nil
        RelayAgentSheetHost.shared.resetForAccountChange()
    }

    /// Installs the window on the app's main window (once per window) and follows this account's agent.
    func install(app: AuthorizedApplicationContext) {
        self.app = app
        let controller: RelayOtterController
        if let current = self.controller {
            controller = current
        } else {
            controller = RelayOtterController()
            self.controller = controller
            let node = controller.otterNode
            node.tapped = { [weak self] in
                self?.tapped()
            }
            node.longPressed = { [weak self] in
                self?.openMenu()
            }
            node.placeChanged = { place, scale in
                UserDefaults.standard.set(place.corner.rawValue, forKey: RelayOtter.cornerKey)
                UserDefaults.standard.set(place.tucked, forKey: RelayOtter.tuckedKey)
                UserDefaults.standard.set(Double(scale), forKey: RelayOtter.scaleKey)
            }
            let corner = UserDefaults.standard.string(forKey: RelayOtter.cornerKey).flatMap(RelayOtterGeometry.Corner.init(rawValue:)) ?? RelayOtterGeometry.Place.initial.corner
            let tucked = UserDefaults.standard.bool(forKey: RelayOtter.tuckedKey)
            let scale = (UserDefaults.standard.object(forKey: RelayOtter.scaleKey) as? Double).map { CGFloat($0) } ?? 1.0
            node.restore(place: RelayOtterGeometry.Place(corner: corner, tucked: tucked), scale: scale)
        }
        let window = app.mainWindow
        if !window.topLevelOverlayControllers.contains(where: { $0 === controller }) {
            // Above every screen, under Telegram's video PiP (its controller comes first; a playing video wins its
            // corner) and its in-app notifications.
            var overlays = window.topLevelOverlayControllers
            let index = overlays.firstIndex(where: { $0 === app.notificationController }) ?? overlays.count
            if let mediaIndex = overlays.firstIndex(where: { $0 is OverlayMediaControllerImpl }), mediaIndex < index {
                overlays.insert(controller, at: mediaIndex)
            } else {
                overlays.insert(controller, at: index)
            }
            window.topLevelOverlayControllers = overlays
        }
        self.window = window
        if self.accountId != app.context.account.id {
            // Another account: its agent, its sheet (a sheet of the previous account must never come back here; review
            // fix).
            if self.accountId != nil {
                RelayAgentSheetHost.shared.resetForAccountChange()
            }
            self.accountId = app.context.account.id
            self.bot = nil
            self.botCheckAt = .distantPast
            self.moodState = RelayOtterMoodState()
            self.botTyping = false
            self.subscribe(context: app.context)
        }
        RelayAgentStatusBar.otterObserver = { root, kind in
            MainActor.assumeIsolated {
                guard root === RelayOtter.shared.app?.rootController else {
                    return
                }
                RelayOtter.shared.noteStrip(kind)
            }
        }
        if self.timer == nil {
            let timer = SwiftSignalKit.Timer(timeout: 0.25, repeat: true, completion: {
                MainActor.assumeIsolated {
                    RelayOtter.shared.tick()
                }
            }, queue: Queue.mainQueue())
            self.timer = timer
            timer.start()
        }
        self.tick()
    }

    // MARK: Moods

    private func subscribe(context: AccountContext) {
        self.typingDisposable?.dispose()
        self.typingDisposable = (context.account.allPeerInputActivities()
        |> deliverOnMainQueue).startStrict(next: { activities in
            MainActor.assumeIsolated {
                guard let bot = RelayOtter.shared.bot else {
                    return
                }
                let typing = activities.contains(where: { space, list in
                    return space.peerId == bot.peerId && list.contains(where: { $0.0 == bot.peerId })
                })
                RelayOtter.shared.moodState.noteTyping(typing, now: Date())
                // Every chat's typing comes here: only the bot starting to type wakes the window (PERF-003).
                let started = typing && !RelayOtter.shared.botTyping
                RelayOtter.shared.botTyping = typing
                RelayOtter.shared.updateMood(wake: started)
            }
        })
        self.postsDisposable?.dispose()
        self.postsDisposable = (MattermostSync.agentPostEvents(accountId: context.account.id)
        |> deliverOnMainQueue).startStrict(next: { event in
            MainActor.assumeIsolated {
                guard let bot = RelayOtter.shared.bot, event.channelId == bot.channelId, event.botUserId == bot.botUserId else {
                    return
                }
                let now = Date()
                if let progress = event.progress {
                    if !progress.isFinished {
                        RelayOtter.shared.moodState.noteProgress(now: now)
                    }
                } else if AgentProgressText.kind(of: event.message) == .answer {
                    RelayOtter.shared.moodState.noteAnswer(now: now)
                } else {
                    RelayOtter.shared.moodState.noteProgress(now: now)
                }
                RelayOtter.shared.updateMood(wake: true)
            }
        })
    }

    func noteStrip(_ kind: RelayAgentStrip.Kind?) {
        // The strip is told about at every presence update (toasts, the cloud's checks): only a new kind is an event.
        let changed = kind != self.moodState.strip
        self.moodState.noteStrip(kind, now: Date())
        self.updateMood(wake: changed)
    }

    /// The bot was typing at the last activity update (a start wakes the window).
    private var botTyping = false

    /// Looping motion only with Telegram's full translucency (energy saving off) and without Reduce Motion.
    private var animationsEnabled: Bool {
        let energy = self.app?.context.sharedContext.energyUsageSettings.fullTranslucency ?? true
        return energy && !UIAccessibility.isReduceMotionEnabled
    }

    /// `wake`: an event of the agent's (its strip, a progress or answer post, it started typing) plays the looping
    /// motion again for a while even when the mood stays (PERF-003); a mood change always does.
    private func updateMood(wake: Bool = false) {
        let now = Date()
        let mood = self.moodState.mood(now: now)
        let animationsEnabled = self.animationsEnabled
        self.mood = mood
        self.controller?.otterNode.windowNode.setMood(mood, animationsEnabled: animationsEnabled)
        if wake {
            self.controller?.otterNode.windowNode.wake()
        }
        self.moodGeneration += 1
        let generation = self.moodGeneration
        if let next = self.moodState.nextChange(now: now) {
            let delay = max(0.05, next.timeIntervalSince(now) + 0.02)
            Queue.mainQueue().after(delay) {
                MainActor.assumeIsolated {
                    if RelayOtter.shared.moodGeneration == generation {
                        RelayOtter.shared.updateMood()
                    }
                }
            }
        }
    }

    // MARK: Reading the screen

    /// Four times a second (and on demand): whether it may show, and what it must keep clear of.
    func tick() {
        guard let app = self.app, let controller = self.controller, controller.isNodeLoaded else {
            // Logged out (the authorized app is gone): nothing to follow until the next install.
            self.stop()
            return
        }
        guard UIApplication.shared.applicationState == .active, controller.view.window != nil else {
            return
        }
        let context = app.context
        if self.controller?.otterNode.windowNode.mood == self.mood, self.lastAnimationsEnabled != self.animationsEnabled {
            // Energy saving or Reduce Motion changed: the same mood, still or moving.
            self.lastAnimationsEnabled = self.animationsEnabled
            self.updateMood()
        }
        if let menu = self.menu, menu.isViewLoaded, menu.view.window != nil {
            controller.otterNode.isInteractionSuspended = true
        } else {
            controller.otterNode.isInteractionSuspended = false
        }
        if !RelayOtter.enabled && !controller.otterNode.isShown {
            self.hiddenReason = "off"
            controller.otterNode.update(obstructions: [], top: 0.0, wanted: false, transition: .immediate)
            return
        }
        if self.bot == nil || Date().timeIntervalSince(self.botCheckAt) > 5.0 {
            self.botCheckAt = Date()
            let bot = RelayAgentSheetHost.agentBot(context: context)
            self.agentChatPeerIds = Set(MattermostSync.agentBotChats(accountId: context.account.id).map { $0.peerId })
            if bot?.botUserId != self.bot?.botUserId {
                self.bot = bot
                self.updateMood()
            }
            let node = controller.otterNode.windowNode
            node.agentName = bot?.title ?? ""
            let ru = RelayAgentControl.lang(context) == "ru"
            node.ru = ru
            if node.isNodeLoaded {
                // VoiceOver: the long-press menu's rows as the window's actions.
                node.view.accessibilityCustomActions = [
                    UIAccessibilityCustomAction(name: ru ? "Спросить про этот экран" : "Ask About This Screen", actionHandler: { _ in
                        MainActor.assumeIsolated { RelayOtter.shared.askAboutScreen() }
                        return true
                    }),
                    UIAccessibilityCustomAction(name: ru ? "Сказать голосом" : "Speak", actionHandler: { _ in
                        MainActor.assumeIsolated { RelayOtter.shared.speak() }
                        return true
                    }),
                    UIAccessibilityCustomAction(name: ru ? "Скрыть выдру" : "Hide Otter", actionHandler: { _ in
                        MainActor.assumeIsolated { RelayOtter.shared.hideFromMenu() }
                        return true
                    }),
                    UIAccessibilityCustomAction(name: ru ? "Настройки" : "Settings", actionHandler: { _ in
                        MainActor.assumeIsolated { RelayOtter.shared.openSettings() }
                        return true
                    }),
                ]
            }
        }
        let reason = self.hideReason(context: context, app: app)
        var (top, obstructions) = self.readObstructions(app: app)
        if let chatTop = self.updateChatVisit(app: app) {
            top = max(top, chatTop)
        }
        controller.otterNode.update(obstructions: obstructions, top: top, wanted: reason == nil, transition: .animated(duration: 0.3, curve: .spring))
        if let reason {
            self.hiddenReason = reason
        } else {
            self.hiddenReason = controller.otterNode.isShown ? "" : "no-room"
        }
    }

    /// The chat being visited (rc-3 OTTE-014): its visit place and the top of its history (window coordinates).
    private weak var visitChat: ChatControllerImpl?
    private var visitChatTop: CGFloat?

    /// The chat on top of the root stack, on screen (not the agent's sheet), and where its history's visible top is in
    /// the window: under its navigation bar and pinned or header panels.
    private static func chatOnTop(_ app: AuthorizedApplicationContext) -> (ChatControllerImpl, CGFloat, CGRect)? {
        let root = app.rootController
        let shown = root.viewControllers.filter { controller in
            guard controller.isViewLoaded, controller.view.window != nil, !controller.view.isHidden else {
                return false
            }
            if let sheet = controller as? ChatControllerImpl, sheet.relayAgentSheet {
                return false
            }
            return true
        }
        guard let chat = shown.last as? ChatControllerImpl, chat.isNodeLoaded else {
            return nil
        }
        let frame = RelayOtter.frameInWindow(chat.view)
        return (chat, frame.minY + chat.chatDisplayNode.relayHistoryTop, frame)
    }

    /// rc-3 OTTE-014 (the coordinator's decision, replacing OTTE-011's room under the newest message): in a chat an
    /// otter in a bottom corner moves to the same side's top corner, just under the navigation bar and the pinned or
    /// header panels, and only covers older messages there, which scroll under it as under Telegram's PiP. The newest
    /// message, the composer and the scroll-to-bottom button stay clear. It goes back when the person leaves the chat;
    /// a drag during the visit wins until then. Returns the top limit a chat sets (nil: no chat on top).
    private func updateChatVisit(app: AuthorizedApplicationContext) -> CGFloat? {
        guard let node = self.controller?.otterNode else {
            return nil
        }
        var visit = RelayOtter.chatOnTop(app)
        // rc-4: no visit to an agent's chat (the otter is hidden there and stays in its corner, so it comes back without
        // a jump).
        if let (chat, _, _) = visit, let peerId = chat.chatLocation.peerId, self.agentChatPeerIds.contains(peerId) {
            visit = nil
        }
        // iPad split view: only the side whose window lies over the chat's column (review: a bottom-left otter over the
        // chat list sprang to the top over the list).
        if let (_, _, chatFrame) = visit, !node.isDragging {
            let window = node.windowNode.frame
            if !(chatFrame.minX < window.maxX - 1.0 && window.minX < chatFrame.maxX - 1.0) {
                visit = nil
            }
        }
        if visit?.0 !== self.visitChat {
            self.visitChat = visit?.0
            node.draggedThisVisit = false
        }
        guard let (chat, measuredTop, _) = visit else {
            self.visitChatTop = nil
            node.setVisitPlace(nil)
            return nil
        }
        var chatTop = measuredTop
        // While the agent's sheet is up (its collapse into the otter takes the window's frame) the chat under it may be
        // scaled down: its history top is kept from before (review: the card flew a little low, then the otter hopped).
        if RelayOtter.agentSheetOnStack(app), chat === self.visitChat, let previous = self.visitChatTop {
            chatTop = previous
        }
        self.visitChatTop = chatTop
        let place = node.place
        if place.tucked || place.corner.isTop || node.draggedThisVisit || node.isDragging {
            node.setVisitPlace(nil)
        } else {
            node.setVisitPlace(RelayOtterGeometry.Place(corner: RelayOtterGeometry.Corner(left: place.corner.isLeft, top: true), tucked: false))
        }
        return chatTop + 8.0
    }

    private func hideReason(context: AccountContext, app: AuthorizedApplicationContext) -> String? {
        if !RelayOtter.enabled {
            return "off"
        }
        if self.bot == nil {
            return "no-agent"
        }
        // The agent's sheet anywhere on the root stack, the host's or not (rc-3 OTTE-004: reopened from the otter, the
        // sheet came back up while the host no longer counted it, and the otter faded in over it 1.2 s later).
        if RelayAgentSheetHost.shared.isOnStack || Date() < self.awayUntil || RelayOtter.agentSheetOnStack(app) {
            return "sheet"
        }
        // rc-4: inside an agent's chat (its DM, a thread or topic of it; on the iPad the chat in the detail column) the
        // chat shows what the agent does: the otter fades out where it is and fades back in when the person leaves. A
        // browser or the agent's sheet opened from there follow their own rules (the chat is no longer on top).
        // The last switch or checkmark must stay reachable while editing this agent.
        if let page = app.rootController.viewControllers.last?.viewIfLoaded?.accessibilityIdentifier,
           ["relay-agent-memory", "relay-agent-skills", "relay-agent-models"].contains(page) {
            return "agent-settings"
        }
        if RelayAppsDrawerRelayHost.open != nil {
            return "apps-drawer"
        }
        if self.isInAgentChat(app) {
            return "agent-chat"
        }
        // The walk agent control's never-yank rule shares (RelayScreenDescriptor.attentionHolder): menus in the root's
        // overlay containers included (review 1).
        let ownMenu = self.menu
        let own = self.controller
        return RelayScreenDescriptor.attentionHolder(context: context, app: app, ignoring: { $0 === ownMenu || $0 === own })
    }

    private func isInAgentChat(_ app: AuthorizedApplicationContext) -> Bool {
        guard !self.agentChatPeerIds.isEmpty, let (chat, _, _) = RelayOtter.chatOnTop(app), let peerId = chat.chatLocation.peerId else {
            return false
        }
        return self.agentChatPeerIds.contains(peerId)
    }

    static func agentSheetOnStack(_ app: AuthorizedApplicationContext) -> Bool {
        return app.rootController.viewControllers.contains(where: { ($0 as? ChatControllerImpl)?.relayAgentSheet == true })
    }

    /// The browser's bottom controls by identifier (the bar's buttons and address, the agent's bar).
    /// rc-3 BROW-073: ⌄ (`relay-browser-minimize`) too, also on the collapsed bar where it is the only button.
    static let browserBottomControls: Set<String> = ["relay-browser-minimize", "relay-browser-tabs", "relay-browser-menu", "relay-browser-address", "relay-browser-back", "relay-agent-browser-bar"]

    /// The highest top of visible views with these identifiers whose top is below `below` (window coordinates), not
    /// looking into web views (their tree is the page's).
    static func bottomControlsTop(in view: UIView, identifiers: Set<String>, below: CGFloat) -> CGFloat? {
        var result: CGFloat?
        func visit(_ view: UIView, depth: Int) {
            guard depth < 14, !view.isHidden, view.alpha > 0.01 else {
                return
            }
            if let id = view.accessibilityIdentifier, identifiers.contains(id), view.window != nil {
                let frame = view.convert(view.bounds, to: nil)
                if frame.height > 1.0, frame.minY > below {
                    result = min(result ?? frame.minY, frame.minY)
                }
                return
            }
            if String(describing: type(of: view)).hasPrefix("WK") {
                return
            }
            for subview in view.subviews {
                visit(subview, depth: depth + 1)
            }
        }
        visit(view, depth: 0)
        return result
    }

    /// Shown: neither it nor any view above it hidden or transparent.
    static func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let item = current {
            if item.isHidden || item.alpha < 0.01 {
                return false
            }
            current = item.superview
        }
        return true
    }

    private static func frameInWindow(_ view: UIView) -> CGRect {
        return view.convert(view.bounds, to: nil)
    }

    /// The top limit and what must not be covered, in window coordinates: the tab bar of the visible tab root, every
    /// visible chat's input panel, Relay's browser bar, Telegram's minimized bar (the keyboard comes with the layout).
    private func readObstructions(app: AuthorizedApplicationContext) -> (CGFloat, [CGRect]) {
        let root = app.rootController
        guard root.isViewLoaded, let window = root.view.window else {
            return (0.0, [])
        }
        let height = window.bounds.height
        let stack = root.viewControllers.compactMap { $0 as? ViewController }
        var rects: [CGRect] = []
        func covered(_ point: CGPoint, after index: Int) -> Bool {
            guard index + 1 < stack.count else {
                return false
            }
            for later in stack[(index + 1)...] {
                // The agent's sheet never covers what the otter avoids: while it is being parked into the otter it is
                // still on the stack for a moment, and counting it dropped the tab bar and composer from the zones, so
                // the card flew to the screen's bottom edge (rc-3 review of OTTE-006).
                if let sheet = later as? ChatControllerImpl, sheet.relayAgentSheet {
                    continue
                }
                if later.isViewLoaded, later.view.window != nil, !later.view.isHidden, RelayOtter.frameInWindow(later.view).contains(point) {
                    return true
                }
            }
            return false
        }
        for (index, controller) in stack.enumerated() {
            guard controller.isViewLoaded, controller.view.window != nil else {
                continue
            }
            if let tabs = controller as? TabBarControllerImpl, let minY = tabs.relayBottomChromeMinY {
                let local = CGRect(x: 0.0, y: minY, width: tabs.view.bounds.width, height: max(1.0, tabs.view.bounds.height - minY))
                let rect = tabs.view.convert(local, to: nil)
                if !covered(CGPoint(x: rect.midX, y: rect.minY + 10.0), after: index) {
                    rects.append(rect)
                }
            } else if let chat = controller as? ChatControllerImpl, !chat.relayAgentSheet {
                if let rect = RelayOtter.composerRect(chat, height: height), !covered(CGPoint(x: rect.midX, y: rect.minY + 10.0), after: index) {
                    rects.append(rect)
                }
            } else if let browser = controller as? BrowserScreen {
                // The browser's bottom controls: Relay's bar (‹ · host · ⧉ · ⋯), Telegram's toolbar, and the agent's
                // bar over them («Взять управление», «Стоп») — the height its toasts rise by (AGEN-018) over the
                // browser's own bottom inset. rc-3 OTTE-002 / BROW-069: the bar alone over the root's safe area (0 on
                // the iPhone, the home indicator is in the intrinsic inset) left the otter on ⧉, ⋯ and «Стоп».
                let frame = RelayOtter.frameInWindow(browser.view)
                let rootLayout = root.validLayout
                var height = BrowserChromeInsets.relayBarHeight + max(rootLayout?.safeInsets.bottom ?? 0.0, rootLayout?.intrinsicInsets.bottom ?? 0.0)
                if let layout = browser.currentlyAppliedLayout {
                    let layoutBottom = max(layout.inputHeight ?? 0.0, layout.intrinsicInsets.bottom, layout.safeInsets.bottom)
                    height = max(height, browser.relayOverlayBottomInset + layoutBottom)
                }
                // What is drawn there, in case a control reaches higher than the layout says.
                if let top = RelayOtter.bottomControlsTop(in: browser.view, identifiers: RelayOtter.browserBottomControls, below: frame.maxY - height - 120.0) {
                    height = max(height, frame.maxY - top)
                }
                let rect = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
                if !covered(CGPoint(x: rect.midX, y: rect.minY + 10.0), after: index) {
                    rects.append(rect)
                    // rc-4 OTTE-017: what the page itself pins to its bottom (a shop's «Перейти к оформлению», a form's
                    // Send) is the page's own bar: the otter keeps above it too, over the part of the width it spans.
                    // Bars in the page's upper half are not bottom bars (a page zoomed in, a pinned header).
                    for bar in browser.relayPageBottomBarFrames() {
                        let spanned = bar.intersection(frame)
                        guard !spanned.isNull, spanned.height > 1.0, spanned.minY > frame.minY + frame.height * 0.5, spanned.minY < rect.minY else {
                            continue
                        }
                        rects.append(CGRect(x: spanned.minX, y: spanned.minY, width: spanned.width, height: frame.maxY - spanned.minY))
                    }
                }
            }
        }
        // Telegram's bars in the tab bar's place (the chat list search's filter strip: rc-3 OTTE-012), where they show
        // and no screen pushed later covers them.
        for view in RelayBottomChrome.views {
            guard view.window === window, RelayOtter.isVisible(view) else {
                continue
            }
            let frame = RelayOtter.frameInWindow(view)
            guard frame.height > 1.0, frame.minY > height * 0.5 else {
                continue
            }
            let probe = CGPoint(x: frame.midX, y: frame.midY)
            let coveredByLater = stack.contains(where: { controller in
                // As in `covered`: the agent's sheet being parked never counts (rc-3 review).
                if let sheet = controller as? ChatControllerImpl, sheet.relayAgentSheet {
                    return false
                }
                guard !(controller is TabBarController), controller.isViewLoaded, controller.view.window != nil, !view.isDescendant(of: controller.view) else {
                    return false
                }
                return RelayOtter.frameInWindow(controller.view).contains(probe) && !controller.view.isHidden
            })
            if !coveredByLater {
                rects.append(CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: max(1.0, height - frame.minY)))
            }
        }
        // The tab overview (over everything, presented on the window): its bottom bar («+», the count, «Готово»), which
        // the otter covered once the browser under it was closed (rc-3 BROW-069).
        app.context.sharedContext.mainWindow?.forEachViewController({ controller in
            guard let controller = controller as? ViewController, String(describing: type(of: controller)) == "RelayTabOverviewController",
                  controller.isViewLoaded, controller.view.window != nil else {
                return true
            }
            if let done = RelayAgentSheetHost.findView(in: controller.view, identifier: "relay-tab-overview-done"), done.alpha > 0.01 {
                let bar = done.superview ?? done
                let minY = RelayOtter.frameInWindow(bar).minY
                if minY < height {
                    rects.append(CGRect(x: 0.0, y: minY, width: window.bounds.width, height: height - minY))
                }
            }
            return true
        }, excludeNavigationSubControllers: true)
        // A toast of agent control (or the otter's own) sits right above the bottom chrome with its Undo on the right:
        // the window keeps above it too (review fix).
        if RelayAgentControl.shared.hasVisibleToast || (self.hiddenToast?.view.window != nil) {
            rects += rects.map { CGRect(x: $0.minX, y: $0.minY - 76.0, width: $0.width, height: 76.0) }
            if rects.isEmpty {
                rects.append(CGRect(x: 0.0, y: height - 76.0 - (root.validLayout?.safeInsets.bottom ?? 0.0), width: window.bounds.width, height: 76.0))
            }
        }
        if let container = root.minimizedContainer, let layout = root.validLayout {
            let barHeight = container.collapsedHeight(layout: layout)
            if barHeight > 0.0 {
                rects.append(CGRect(x: 0.0, y: height - barHeight, width: window.bounds.width, height: barHeight))
            }
        }
        // Below a call's or the agent's bar at the top (the navigation bars move down by it).
        var top: CGFloat = 0.0
        if let node = root.forceInCallStatusBarNode, node.isNodeLoaded, node.view.window != nil {
            let barView = node.supernode?.view ?? node.view
            top = RelayOtter.frameInWindow(barView).maxY + 52.0
        }
        return (top, rects)
    }

    /// A chat's composer, from the top of its input panel (and the reply/attachment panels over it) to the bottom.
    private static func composerRect(_ chat: ChatControllerImpl, height: CGFloat) -> CGRect? {
        guard chat.isNodeLoaded else {
            return nil
        }
        let node = chat.chatDisplayNode
        var minY: CGFloat?
        var frame = CGRect()
        if let panel = node.inputPanelNode, panel.isNodeLoaded, panel.view.window != nil, panel.alpha > 0.01, !panel.isHidden {
            frame = RelayOtter.frameInWindow(panel.view)
            minY = frame.minY
        }
        let background = node.inputPanelBackgroundNode
        if background.isNodeLoaded, background.view.window != nil, background.frame.height > 1.0 {
            let backgroundFrame = RelayOtter.frameInWindow(background.view)
            if backgroundFrame.minY < height - 1.0 {
                minY = min(minY ?? backgroundFrame.minY, backgroundFrame.minY)
                frame = frame.isEmpty ? backgroundFrame : frame.union(backgroundFrame)
            }
        }
        // The chat's scroll-to-bottom and mention buttons sit just above the composer on the right (review fix).
        let navigate = node.navigateButtons
        if let current = minY, navigate.isNodeLoaded, navigate.view.window != nil, navigate.alpha > 0.01, !navigate.isHidden {
            let navigateFrame = RelayOtter.frameInWindow(navigate.view)
            if navigateFrame.height > 1.0, navigateFrame.minY < current, navigateFrame.maxY > current - 120.0 {
                frame = frame.union(CGRect(x: navigateFrame.minX, y: current, width: navigateFrame.width, height: 1.0))
                minY = navigateFrame.minY
            }
        }
        guard let minY, minY < height else {
            return nil
        }
        return CGRect(x: frame.minX, y: minY, width: max(frame.width, 1.0), height: max(1.0, height - minY))
    }

    // MARK: The person

    private func tapped() {
        guard let app = self.app else {
            return
        }
        self.awayUntil = Date().addingTimeInterval(1.2)
        self.controller?.otterNode.shrinkAway()
        RelayAgentSheetHost.shared.open(context: app.context, app: app, quoted: nil)
    }

    /// The sheet's chat as it collapses into the window (its picture, where it was on screen, the swipe's speed).
    func receiveCollapse(_ flight: RelayCardFlight) {
        guard let controller = self.controller, controller.isNodeLoaded else {
            return
        }
        self.awayUntil = .distantPast
        self.tick()
        let node = controller.otterNode
        guard let target = node.targetFrame() else {
            return
        }
        node.windowNode.receive()
        guard RelayOtter.enabled, node.hasRoom else {
            return
        }
        // The card shrinks into the window, as Telegram's player into its PiP: a clipping frame goes from the card to
        // the window while the card's picture inside it scales to the window's width from its top (review fix: a
        // uniform scale of the whole card spilled above and below the window).
        flight.fly(to: target, fromRadius: 16.0, toRadius: RelayOtterWindowNode.cornerRadius, in: controller.view, below: node.windowNode.view)
    }

    /// The window's frame on screen while it shows (the sheet collapses into it), nil otherwise.
    var frameInWindow: CGRect? {
        guard let node = self.controller?.otterNode, node.isShown else {
            return nil
        }
        return node.windowNode.frame
    }

    private func openMenu() {
        guard let app = self.app, let controller = self.controller, controller.isNodeLoaded else {
            return
        }
        let context = app.context
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let ru = RelayAgentControl.lang(context) == "ru"
        self.haptic.impact(.medium)
        var items: [ContextMenuItem] = []
        items.append(.action(ContextMenuActionItem(text: ru ? "Спросить про этот экран" : "Ask About This Screen", icon: { theme in
            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Bots"), color: theme.contextMenu.primaryColor)
        }, action: { _, f in
            f(.default)
            Queue.mainQueue().after(0.2) {
                MainActor.assumeIsolated {
                    RelayOtter.shared.askAboutScreen()
                }
            }
        })))
        // rc-4: the otter is the only agent entry (the round slot left of the tab bar is the browser now); the old agent
        // button's «hold to speak» lives here.
        items.append(.action(ContextMenuActionItem(text: ru ? "Сказать голосом" : "Speak", icon: { theme in
            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/VoiceChat"), color: theme.contextMenu.primaryColor)
        }, action: { _, f in
            f(.default)
            Queue.mainQueue().after(0.2) {
                MainActor.assumeIsolated {
                    RelayOtter.shared.speak()
                }
            }
        })))
        items.append(.action(ContextMenuActionItem(text: ru ? "Скрыть выдру" : "Hide Otter", icon: { theme in
            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Unfave"), color: theme.contextMenu.primaryColor)
        }, action: { _, f in
            f(.default)
            Queue.mainQueue().after(0.2) {
                MainActor.assumeIsolated {
                    RelayOtter.shared.hideFromMenu()
                }
            }
        })))
        items.append(.action(ContextMenuActionItem(text: ru ? "Настройки" : "Settings", icon: { theme in
            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Settings"), color: theme.contextMenu.primaryColor)
        }, action: { _, f in
            f(.default)
            Queue.mainQueue().after(0.2) {
                MainActor.assumeIsolated {
                    RelayOtter.shared.openSettings()
                }
            }
        })))
        let menu = makeContextController(presentationData: presentationData, source: .reference(RelayOtterMenuSource(view: controller.otterNode.windowNode.view, above: !controller.otterNode.effectivePlace.corner.isTop)), items: .single(ContextController.Items(content: .list(items))), gesture: nil)
        self.menu = menu
        if let front = RelayScreenDescriptor.visibleControllers(app: app).first {
            front.presentInGlobalOverlay(menu)
        } else {
            context.sharedContext.mainWindow?.presentInGlobalOverlay(menu)
        }
    }

    /// «Спросить про этот экран»: the sheet with this screen as its context and the question typed, ready to send.
    func askAboutScreen() {
        guard let app = self.app else {
            return
        }
        let ru = RelayAgentControl.lang(app.context) == "ru"
        self.awayUntil = Date().addingTimeInterval(1.2)
        self.controller?.otterNode.shrinkAway()
        RelayAgentSheetHost.shared.open(context: app.context, app: app, quoted: nil, prefill: ru ? "Что на этом экране?" : "What's on this screen?")
    }

    /// «Сказать голосом» (rc-4): the sheet with the voice recorder running, about the screen under it.
    func speak() {
        guard let app = self.app else {
            return
        }
        self.awayUntil = Date().addingTimeInterval(1.2)
        self.controller?.otterNode.shrinkAway()
        RelayAgentSheetHost.shared.open(context: app.context, app: app, quoted: nil, record: true)
    }

    /// «Скрыть выдру»: off its edge, the setting off, and Telegram's toast to bring it back.
    func hideFromMenu() {
        guard let app = self.app else {
            return
        }
        let context = app.context
        let leave: (@escaping () -> Void) -> Void = { completion in
            if let node = RelayOtter.shared.controller?.otterNode {
                node.leave(completion: completion)
            } else {
                completion()
            }
        }
        leave {
            MainActor.assumeIsolated {
                RelayOtter.shared.setEnabled(false)
                RelayOtter.shared.showHiddenToast(context: context)
            }
        }
    }

    private func showHiddenToast(context: AccountContext) {
        let ru = RelayAgentControl.lang(context) == "ru"
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        RelayAgentControl.shared.presentToast(context: context, followSheet: false) { placement in
            // «Выдра спряталась · Вернуть», one line as Telegram's «Chat archived · Undo» (rc-3 OTTE-009: a hint with a
            // path that did not exist ran to five lines on the iPad; the way back is in the otter's settings row).
            let toast = UndoOverlayController(presentationData: presentationData, content: .info(title: nil, text: ru ? "Выдра спряталась" : "Otter hidden", timeout: nil, customUndoText: ru ? "Вернуть" : "Undo"), elevatedLayout: placement.elevated, position: placement.position, appearance: placement.appearance, action: { action in
                if case .undo = action {
                    MainActor.assumeIsolated {
                        RelayOtter.shared.setEnabled(true)
                    }
                    return true
                }
                return false
            }, additionalView: RelayAgentControl.shared.holdOverlays ? { RelayHoldView() } : nil)
            toast.tag = "relay-otter-hidden-toast"
            RelayOtter.shared.hiddenToast = toast
            return toast
        }
    }

    func openSettings() {
        guard let app = self.app else {
            return
        }
        RelayRouteExecutor.shared.openPage(context: app.context, app: app, page: "agent", path: "relay:agent")
    }

    /// The setting's one writer (the Settings switch, the menu, the toast, the agent through the registry, the
    /// tab-bar button): saved, and the window comes or goes at once. One handle for the conversation at a time: a
    /// sheet in the otter is closed (its draft stays, as Telegram keeps a closed chat's draft) when the otter goes, and
    /// a sheet in Telegram's minimized bar leaves the bar when the otter comes (review fix).
    func setEnabled(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: RelayOtter.enabledKey)
        if value {
            self.haptic.impact(.light)
            RelayAgentSheetHost.shared.otterCame()
        } else {
            RelayAgentSheetHost.shared.otterWentAway()
        }
        // rc-4: the tab bar's browser button lists «Показать выдру» while the otter is off (its menu is read on the
        // long press; refreshed here with the agent's picture).
        if let context = self.app?.context {
            RelayAgentSheetHost.shared.refreshTabBarButton(context: context)
        }
        self.tick()
    }

    // MARK: Debug remote (setup only)

    #if DEBUG
    func debug(command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        let node = self.controller?.otterNode
        switch command["do"] as? String ?? "state" {
        case "place":
            let corner = (command["corner"] as? String).flatMap(RelayOtterGeometry.Corner.init(rawValue:)) ?? RelayOtterGeometry.Place.initial.corner
            let tucked = (command["tucked"] as? String ?? "0") == "1"
            node?.setPlace(RelayOtterGeometry.Place(corner: corner, tucked: tucked), animated: false)
        case "mood":
            let value = command["mood"] as? String ?? "auto"
            self.moodState.forced = RelayOtterMood(rawValue: value)
            self.updateMood()
        case "enable":
            // Setup for other areas' scenarios that need Telegram's minimized bar (the otter off).
            self.setEnabled((command["on"] as? String ?? "1") != "0")
        case "reset":
            // Through the setting's one writer, as a real toggle (a sheet left in Telegram's bar leaves it when the
            // otter comes: one handle at a time).
            self.setEnabled(RelayOtterDefaults.enabled)
            self.moodState.forced = nil
            node?.setPlace(.initial, scale: 1.0, animated: false)
            self.updateMood()
        default:
            break
        }
        self.tick()
        var state: [String: Any] = ["enabled": RelayOtter.enabled, "visible": node?.isShown ?? false, "hidden": self.hiddenReason,
                                    "mood": self.mood.rawValue, "agent": self.bot?.title ?? ""]
        if let node {
            state["corner"] = node.place.corner.rawValue
            state["tucked"] = node.place.tucked
            state["scale"] = Double(node.scale)
            let f = node.windowNode.frame
            state["frame"] = [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)]
            if let bounds = node.geometryBounds() {
                state["bottom"] = ["left": Double(bounds.bottomLeft), "right": Double(bounds.bottomRight), "top": Double(bounds.top)]
            }
        }
        state["parked"] = RelayAgentSheetHost.shared.isParked
        if let node = self.controller?.otterNode {
            // OTTE-014: where it sits now (a chat's visit place, else the saved corner), and the chat's history top.
            state["shownCorner"] = node.effectivePlace.corner.rawValue
            state["visit"] = node.visitPlace != nil
            state["draggedThisVisit"] = node.draggedThisVisit
        }
        state["chatTop"] = self.visitChatTop.map { Double($0) } ?? -1.0
        state["chatInsets"] = [Double]()
        state["sheetOnStack"] = RelayAgentSheetHost.shared.isOnStack
        state["sheetEvents"] = RelayAgentSheetHost.shared.debugEvents
        if let app = self.app {
            state["stack"] = app.rootController.viewControllers.map { controller -> String in
                let name = String(describing: type(of: controller))
                return (controller as? ChatControllerImpl)?.relayAgentSheet == true ? name + "(agent sheet)" : name
            }
        }
        completion(true, nil, state)
    }
    #endif
}

/// The agent sheet's card on its way into the otter or the iPad's agent button (rc-3 OTTE-006): its picture, where it
/// was when the finger let go, and how fast it was moving down then.
@MainActor
struct RelayCardFlight {
    let snapshot: UIView
    let from: CGRect
    /// Points per second, downwards, at the release.
    let velocity: CGFloat
    let window: UIWindow

    /// Telegram's minimize spring (`NavigationController.minimizeViewController`: mass 5, stiffness 900), started with
    /// the swipe's speed along the way to the target, so the card goes on from the release instead of starting from
    /// rest. One spring for the frame, the corners and the picture's scale, so they stay together.
    func fly(to target: CGRect, fromRadius: CGFloat, toRadius: CGFloat, in container: UIView, below: UIView?) {
        guard !self.from.isEmpty, !target.isEmpty else {
            return
        }
        let dx = target.midX - self.from.midX
        let dy = target.midY - self.from.midY
        let distanceSquared = dx * dx + dy * dy
        // CASpringAnimation's initial velocity is in whole distances per second: the swipe's speed projected on the way.
        let initialVelocity = distanceSquared > 1.0 ? max(0.0, min(30.0, self.velocity * dy / distanceSquared)) : 0.0
        func spring(_ keyPath: String, _ from: Any, _ to: Any) -> CASpringAnimation {
            let animation = CASpringAnimation(keyPath: keyPath)
            animation.mass = 5.0
            animation.stiffness = 900.0
            animation.damping = 124.0
            animation.initialVelocity = initialVelocity
            animation.fromValue = from
            animation.toValue = to
            animation.duration = animation.settlingDuration
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.isRemovedOnCompletion = true
            return animation
        }
        let clip = UIView(frame: target)
        clip.clipsToBounds = true
        clip.layer.cornerRadius = toRadius
        clip.layer.cornerCurve = .continuous
        clip.isUserInteractionEnabled = false
        let snapshot = self.snapshot
        snapshot.isUserInteractionEnabled = false
        snapshot.layer.anchorPoint = CGPoint()
        snapshot.bounds = CGRect(origin: CGPoint(), size: self.from.size)
        snapshot.layer.position = CGPoint()
        let scale = target.width / max(1.0, self.from.width)
        snapshot.layer.transform = CATransform3DMakeScale(scale, scale, 1.0)
        clip.addSubview(snapshot)
        if let below, below.superview === container {
            container.insertSubview(clip, belowSubview: below)
        } else {
            container.addSubview(clip)
        }
        let position = spring("position", NSValue(cgPoint: CGPoint(x: self.from.midX, y: self.from.midY)), NSValue(cgPoint: CGPoint(x: target.midX, y: target.midY)))
        let duration = position.duration
        clip.layer.add(position, forKey: "position")
        clip.layer.add(spring("bounds", NSValue(cgRect: CGRect(origin: CGPoint(), size: self.from.size)), NSValue(cgRect: CGRect(origin: CGPoint(), size: target.size))), forKey: "bounds")
        clip.layer.add(spring("cornerRadius", fromRadius as NSNumber, toRadius as NSNumber), forKey: "cornerRadius")
        snapshot.layer.add(spring("transform.scale", 1.0 as NSNumber, scale as NSNumber), forKey: "scale")
        // The picture hands over to the window over the second half of the way (the window takes it with a bounce).
        let fadeDuration = min(0.3, duration * 0.5)
        clip.layer.animateAlpha(from: 1.0, to: 0.0, duration: fadeDuration, delay: max(0.0, min(0.4, duration) - fadeDuration * 0.5), removeOnCompletion: false, completion: { [weak clip] _ in
            clip?.removeFromSuperview()
        })
    }
}
