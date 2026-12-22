import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import AccountContext
import TelegramCallsUI
import RelayAgentSession
import RelayBrowserKit

// MATTERMOST (docs/relay-agent-status-strip.md): the agent's state is Telegram's call bar. The floating island covered
// navigation titles and buttons (CHAT-010, BROW-024, BROW-044, BROW-045, BROW-053); Telegram shows an activity that runs
// away from its screen (a call) as a strip in the status bar that moves the navigation bars down
// (`NavigationController.setForceInCallStatusBar`, `CallStatusBarNodeImpl`). The agent's strip is that bar, drawn with
// the call bar's own waves (`CallStatusBarTintedBackgroundNode`) in the agent's colours. During a call the call keeps
// the bar and the strip becomes a thin row under it (`setInCallStatusBarAccessory`), as Telegram stacks its media and
// live-location panels under a call. The floating island is only a debug fallback (`enabled` off).

/// The strip's view: VoiceOver's double tap opens the task directly. The default activation touches the element's
/// centre, which on a phone lies in the system status bar, where touches never reach the app (a person taps the
/// strip's line of text, as Telegram's call bar).
private final class RelayAgentStatusBarView: UIView {
    var activate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        guard let activate = self.activate else {
            return false
        }
        activate()
        return true
    }
}

/// The strip: Telegram's call bar layout (24 pt of content at the bottom of the bar, 13 pt white, centred; or, as the
/// row under a call, centred in the row), violet while the agent works, orange when it needs the person.
final class RelayAgentStatusBarNode: CallStatusBarNode {
    enum Placement {
        /// The status bar itself (no call).
        case bar
        /// The row under a call's bar.
        case row
    }

    /// The row's height: Telegram's minimized media panel (`MediaNavigationAccessoryHeaderNode.minimizedHeight`).
    static let rowHeight: CGFloat = 37.0

    static let agentColors = (UIColor(rgb: 0x7d63ff), UIColor(rgb: 0xa48fff))
    static let attentionColors = (UIColor(rgb: 0xff8a00), UIColor(rgb: 0xffb340))

    /// PERF-004: an agent task keeps the strip up for minutes, and Telegram's waves redrawn 60 times a second for all
    /// that time cost ~43 % of a core on the simulator (render server, its log stream, the app's Metal drawing). The
    /// waves play as a call's bar does only when something happens, then settle into a still frame with nothing drawn:
    /// `burst` when the strip appears or its state changes (working, needs you, done, the task it names), `stepBurst`
    /// for the agent's next step, at most once every `stepBurstRest`.
    static let burst: Double = 2.5
    static let stepBurst: Double = 1.5
    static let stepBurstRest: Double = 30.0

    let placement: Placement
    private let backgroundNode: CallStatusBarTintedBackgroundNode
    private let titleNode = ImmediateTextNode()
    private var currentSize: CGSize?
    private(set) var strip: RelayAgentStrip?
    /// The step the waves last played for (the front task's step icon).
    private var step: String?
    private var lastBurstAt: Double = -.infinity
    private var observers: [NSObjectProtocol] = []
    var tapped: (() -> Void)?

    init(placement: Placement) {
        self.placement = placement
        self.backgroundNode = CallStatusBarTintedBackgroundNode(colors: RelayAgentStatusBarNode.agentColors)
        self.backgroundNode.wavesMoveContinuously = false
        super.init()
        self.setViewBlock({
            return RelayAgentStatusBarView()
        })
        self.addSubnode(self.backgroundNode)
        self.titleNode.displaysAsynchronously = false
        self.titleNode.maximumNumberOfLines = 1
        self.titleNode.truncationType = .end
        self.titleNode.isUserInteractionEnabled = false
        self.addSubnode(self.titleNode)

        // In the background and in Low Power Mode the waves do not move at all: a burst under way stops where it is.
        let center = NotificationCenter.default
        self.observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.backgroundNode.stopWaves()
                }
            },
            center.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if ProcessInfo.processInfo.isLowPowerModeEnabled {
                        self?.backgroundNode.stopWaves()
                    }
                }
            }
        ]
    }

    deinit {
        for observer in self.observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The app in front and Low Power Mode off.
    static var mayPlayWaves: Bool {
        let active = MainActor.assumeIsolated {
            UIApplication.shared.applicationState == .active
        }
        return active && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// Whether the waves move now (the debug remote's state).
    var wavesAreMoving: Bool {
        return self.backgroundNode.wavesAreMoving
    }

    override var bottomOverhang: CGFloat {
        return CallStatusBarTintedBackgroundNode.bottomOverflow
    }

    override func didLoad() {
        super.didLoad()
        self.view.accessibilityIdentifier = "relay-agent-status-bar"
        self.view.isAccessibilityElement = true
        self.view.accessibilityTraits = .button
        (self.view as? RelayAgentStatusBarView)?.activate = { [weak self] in
            self?.tapped?()
        }
        if self.placement == .row {
            // The bar's own touches go to the window's `inCallNavigate` (StatusBar); the row under a call has its own.
            self.view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tapGesture(_:))))
        }
        self.updateAccessibility()
    }

    @objc private func tapGesture(_ recognizer: UITapGestureRecognizer) {
        if case .ended = recognizer.state {
            self.tapped?()
        }
    }

    func update(strip: RelayAgentStrip, step: String, hint: String, isDark: Bool, animationsEnabled: Bool) {
        let previous = self.strip
        let previousStep = self.step
        self.strip = strip
        self.step = step
        self.backgroundNode.isDarkAppearance = isDark
        self.backgroundNode.animationsEnabled = animationsEnabled
        self.backgroundNode.update(colors: strip.tint == .attention ? RelayAgentStatusBarNode.attentionColors : RelayAgentStatusBarNode.agentColors)
        // The waves play when something happens, as a call's bar does when its state changes; otherwise they rest.
        let now = CACurrentMediaTime()
        var burst: Double?
        if previous == nil || previous?.kind != strip.kind || previous?.text != strip.text {
            burst = RelayAgentStatusBarNode.burst
        } else if previousStep != step, now - self.lastBurstAt >= RelayAgentStatusBarNode.stepBurstRest {
            burst = RelayAgentStatusBarNode.stepBurst
        }
        if let burst, RelayAgentStatusBarNode.mayPlayWaves {
            self.lastBurstAt = now
            self.backgroundNode.playWaves(for: burst)
        }
        // As the call bar: the state in semibold («Агент работает»), what it is about in regular («· DNS · корзина»).
        let text = NSMutableAttributedString()
        if let range = strip.text.range(of: " · ") {
            text.append(NSAttributedString(string: String(strip.text[..<range.lowerBound]), font: Font.semibold(13.0), textColor: .white))
            text.append(NSAttributedString(string: String(strip.text[range.lowerBound...]), font: Font.regular(13.0), textColor: .white))
        } else {
            text.append(NSAttributedString(string: strip.text, font: Font.semibold(13.0), textColor: .white))
        }
        self.titleNode.attributedText = text
        self.hint = hint
        self.updateAccessibility()
        if let size = self.currentSize {
            self.update(size: size)
        }
    }

    private var hint = ""

    private func updateAccessibility() {
        guard self.isNodeLoaded, let strip = self.strip else {
            return
        }
        self.view.accessibilityLabel = strip.text
        self.view.accessibilityValue = strip.kind.rawValue
        self.view.accessibilityHint = self.hint
    }

    override func update(size: CGSize) {
        self.currentSize = size
        self.backgroundNode.frame = CGRect(origin: CGPoint(), size: size)
        let contentHeight: CGFloat = self.placement == .bar ? 24.0 : size.height
        let titleSize = self.titleNode.updateLayout(CGSize(width: max(1.0, size.width - 40.0), height: contentHeight))
        self.titleNode.frame = CGRect(origin: CGPoint(x: floor((size.width - titleSize.width) / 2.0), y: size.height - contentHeight + floor((contentHeight - titleSize.height) / 2.0)), size: titleSize)
    }
}

#if DEBUG
/// DEBUG remote only (`agent-browser do=fake-call on=1`): a bar drawn as Telegram's call bar while a call is active
/// (blue, the peer's name and the timer), put on the bar the way `SharedAccountContext` puts a call's, so the strip's
/// behaviour during a call can be seen without placing one.
final class RelayDebugFakeCallStatusBarNode: CallStatusBarNode {
    private let backgroundNode = CallStatusBarTintedBackgroundNode(colors: (UIColor(rgb: 0x007fff), UIColor(rgb: 0x00affe)))
    private let titleNode = ImmediateTextNode()

    override init() {
        super.init()
        self.addSubnode(self.backgroundNode)
        self.titleNode.displaysAsynchronously = false
        let text = NSMutableAttributedString(string: "QA Call ", attributes: [.font: Font.semibold(13.0), .foregroundColor: UIColor.white])
        text.append(NSAttributedString(string: "00:42", font: Font.with(size: 13.0, design: .regular, weight: .regular, traits: [.monospacedNumbers]), textColor: .white))
        self.titleNode.attributedText = text
        self.addSubnode(self.titleNode)
    }

    override func didLoad() {
        super.didLoad()
        self.view.accessibilityIdentifier = "relay-debug-fake-call-bar"
        self.view.isAccessibilityElement = true
        self.view.accessibilityLabel = "QA Call 00:42"
    }

    override var bottomOverhang: CGFloat {
        return CallStatusBarTintedBackgroundNode.bottomOverflow
    }

    override func update(size: CGSize) {
        self.backgroundNode.frame = CGRect(origin: CGPoint(), size: size)
        let contentHeight: CGFloat = 24.0
        let titleSize = self.titleNode.updateLayout(CGSize(width: size.width - 40.0, height: contentHeight))
        self.titleNode.frame = CGRect(origin: CGPoint(x: floor((size.width - titleSize.width) / 2.0), y: size.height - contentHeight + floor((contentHeight - titleSize.height) / 2.0)), size: titleSize)
    }
}

#endif

@MainActor
public enum RelayAgentStatusBar {
    /// The text of the strip (the debug remote's state reports it too).
    static func text(_ model: RelayIslandModel, strings: AgentStrings) -> String {
        return RelayAgentStrip.make(model, strings: strings, now: Date())?.text ?? ""
    }

    /// The strip is how the agent's state shows (owner, rc-1: option C). Off only through the debug remote
    /// `agent-browser do=island-strip on=0` (kept in UserDefaults `relay.agent.islandStatusBar`): the floating island
    /// comes back, as a fallback for comparing the two.
    static var enabled: Bool {
        get { (UserDefaults.standard.object(forKey: "relay.agent.islandStatusBar") as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "relay.agent.islandStatusBar") }
    }

    /// The strip on the bar (no call holds it), and the row under a call's bar.
    private static var barNode: RelayAgentStatusBarNode?
    private static var rowNode: RelayAgentStatusBarNode?
    /// The navigation controller whose status bar holds the strip.
    private static weak var controller: NavigationController?
    private static var callOngoing = false
    private static var callDisposable: Disposable?
    private static var tapped: (() -> Void)?
    private static weak var session: AgentBrowserSession?
    private static weak var hookedWindow: Window1?
    private static weak var context: AccountContext?
    /// What the strip says now (nil: no strip), and in which language its hint is.
    private static var wanted: (strip: RelayAgentStrip, step: String, hint: String)?
    private static var syncTimer: SwiftSignalKit.Timer?
    private static var refreshGeneration = 0
    /// The floating otter (TelegramUI, docs/relay-otter.md): told the strip's kind on every change of the agent's
    /// state (nil: no strip), the same model the strip draws.
    public static var otterObserver: ((NavigationController, RelayAgentStrip.Kind?) -> Void)?
    #if DEBUG
    /// DEBUG remote: the fake call's bar while it is up.
    private static var fakeCallNode: RelayDebugFakeCallStatusBarNode?
    #endif

    /// Agent control (docs/relay-agent-control.md): a call's bar (a real call's, or the debug fake call's) holds the
    /// status bar now, so the agent's navigation shows a banner instead of jumping.
    public static var callBarIsUp: Bool {
        guard let node = self.controller?.forceInCallStatusBarNode else {
            return false
        }
        return node !== self.barNode
    }

    /// Whether the bar shows the agent's strip itself (a tap on it opens the task), not a call's.
    private static var barIsOurs: Bool {
        guard let controller = self.controller, let barNode = self.barNode else {
            return false
        }
        return controller.forceInCallStatusBarNode === barNode
    }

    /// A call's bar (or anything else's) holds the status bar now.
    private static func barIsForeign(_ controller: NavigationController) -> Bool {
        guard let node = controller.forceInCallStatusBarNode else {
            return false
        }
        return node !== self.barNode
    }

    /// Puts the strip where it belongs: nothing when not wanted; the row under the bar while a call's bar holds it;
    /// the bar itself otherwise. Called on every change of the agent's state, of the call and of the bar.
    private static func sync(animated: Bool = true) {
        let transition: ContainedViewLayoutTransition = animated ? .animated(duration: 0.3, curve: .easeInOut) : .immediate
        guard let controller = self.controller else {
            return
        }
        guard let wanted = self.wanted else {
            if self.barIsOurs {
                controller.setForceInCallStatusBar(nil, transition: transition)
            }
            self.barNode = nil
            if self.rowNode != nil {
                controller.setInCallStatusBarAccessory(nil, height: 0.0, transition: transition)
                self.rowNode = nil
            }
            self.updateSyncTimer()
            return
        }
        let presentationData = self.context?.sharedContext.currentPresentationData.with { $0 }
        let isDark = presentationData?.theme.overallDarkAppearance ?? false
        let animationsEnabled = self.context?.sharedContext.energyUsageSettings.fullTranslucency ?? true
        if self.barIsForeign(controller) {
            // A call holds the bar: the strip is the row under it.
            self.barNode = nil
            let row = self.rowNode ?? RelayAgentStatusBarNode(placement: .row)
            row.tapped = {
                MainActor.assumeIsolated {
                    RelayAgentStatusBar.tapped?()
                }
            }
            row.update(strip: wanted.strip, step: wanted.step, hint: wanted.hint, isDark: isDark, animationsEnabled: animationsEnabled)
            if self.rowNode !== row {
                self.rowNode = row
                controller.setInCallStatusBarAccessory(row, height: RelayAgentStatusBarNode.rowHeight, transition: transition)
            }
        } else {
            if self.rowNode != nil {
                controller.setInCallStatusBarAccessory(nil, height: 0.0, transition: transition)
                self.rowNode = nil
            }
            // A fresh node each time the bar goes up (Display's StatusBar keeps the node it was given).
            let bar = self.barIsOurs ? self.barNode! : RelayAgentStatusBarNode(placement: .bar)
            bar.tapped = {
                MainActor.assumeIsolated {
                    RelayAgentStatusBar.tapped?()
                }
            }
            bar.update(strip: wanted.strip, step: wanted.step, hint: wanted.hint, isDark: isDark, animationsEnabled: animationsEnabled)
            if !self.barIsOurs {
                self.barNode = bar
                controller.setForceInCallStatusBar(bar, transition: transition)
            }
        }
        self.updateSyncTimer()
    }

    /// While a call runs, its bar comes and goes on its own (the call screen open, minimized, ended): look again
    /// twice a second, only then.
    private static func updateSyncTimer() {
        let needed = self.wanted != nil && (self.callOngoing || self.rowNode != nil)
        if needed, self.syncTimer == nil {
            let timer = SwiftSignalKit.Timer(timeout: 0.5, repeat: true, completion: {
                MainActor.assumeIsolated {
                    RelayAgentStatusBar.sync()
                }
            }, queue: Queue.mainQueue())
            self.syncTimer = timer
            timer.start()
        } else if !needed, let timer = self.syncTimer {
            self.syncTimer = nil
            timer.invalidate()
        }
    }

    /// Draws the strip again when it changes by itself («✓ Готово» ends).
    private static func scheduleRefresh(_ model: RelayIslandModel, now: Date) {
        self.refreshGeneration += 1
        guard let next = RelayAgentStrip.nextChange(model, now: now) else {
            return
        }
        let generation = self.refreshGeneration
        let delay = max(0.05, next.timeIntervalSince(now) + 0.05)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard RelayAgentStatusBar.refreshGeneration == generation else {
                return
            }
            RelayAgentStatusBar.session?.refreshIsland()
        }
    }

    #if DEBUG
    /// DEBUG remote (`agent-browser do=fake-call on=1|0`): a call's bar without a call, put on the bar as
    /// `SharedAccountContext` does; the strip treats it as a call.
    static func debugFakeCall(_ on: Bool, rootController: NavigationController?) -> Bool {
        guard let controller = self.controller ?? rootController else {
            return false
        }
        self.controller = controller
        if on {
            let node = self.fakeCallNode ?? RelayDebugFakeCallStatusBarNode()
            self.fakeCallNode = node
            controller.setForceInCallStatusBar(node)
            self.callOngoing = true
        } else if let node = self.fakeCallNode {
            self.fakeCallNode = nil
            if controller.forceInCallStatusBarNode === node {
                controller.setForceInCallStatusBar(nil)
            }
            self.callOngoing = false
        }
        self.sync()
        return true
    }

    /// DEBUG: where the strip is («bar», «row», «none») and what it says.
    static var debugState: [String: Any] {
        let placement = self.rowNode != nil ? "row" : (self.barIsOurs ? "bar" : "none")
        let node = self.rowNode ?? (self.barIsOurs ? self.barNode : nil)
        return ["enabled": self.enabled, "placement": placement, "text": self.wanted?.strip.text ?? "", "kind": self.wanted?.strip.kind.rawValue ?? "", "callOngoing": self.callOngoing, "fakeCall": self.fakeCallNode != nil, "wavesMoving": node?.wavesAreMoving ?? false]
    }
    #endif

    /// Installs the hook (once per process; the main navigation controller comes from the session's coordinator).
    /// A tap on the bar reaches the window's `inCallNavigate` (StatusBar → NavigationController → Window1), which opens
    /// a call: while the bar shows the agent's strip, it opens the agent's task instead.
    static func install(context: AccountContext, mainWindow: Window1?, rootController: @escaping (AgentBrowserSession) -> NavigationController?) {
        self.context = context
        if let mainWindow, self.hookedWindow !== mainWindow {
            self.hookedWindow = mainWindow
            let previous = mainWindow.inCallNavigate
            mainWindow.inCallNavigate = {
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard RelayAgentStatusBar.barIsOurs, let tapped = RelayAgentStatusBar.tapped else {
                        return false
                    }
                    tapped()
                    return true
                }
                if !handled {
                    previous?()
                }
            }
        }
        if self.callDisposable == nil, let callManager = context.sharedContext.callManager {
            // A call owns the bar (SharedAccountContext sets its node, which takes the bar's place in Display's
            // StatusBar); the strip moves to the row under it, and back to the bar when the call's bar has gone.
            self.callDisposable = (combineLatest(callManager.currentCallSignal, callManager.currentGroupCallSignal)
            |> map { call, groupCall -> Bool in
                return call != nil || groupCall != nil
            }
            |> distinctUntilChanged
            |> deliverOnMainQueue).start(next: { ongoing in
                MainActor.assumeIsolated {
                    #if DEBUG
                    RelayAgentStatusBar.callOngoing = ongoing || RelayAgentStatusBar.fakeCallNode != nil
                    #else
                    RelayAgentStatusBar.callOngoing = ongoing
                    #endif
                    RelayAgentStatusBar.sync()
                }
            })
        }
        AgentBrowserSession.islandStatusBar = { session, model, strings in
            return MainActor.assumeIsolated {
                // The floating otter mirrors the same state (docs/relay-otter.md), whether the strip shows or not.
                // Only a session with a root (the account on screen) speaks for it: another session's empty model must
                // not wipe the state (review fix).
                if let root = rootController(session) {
                    let otterKind = model.mode == .hidden ? nil : RelayAgentStrip.make(model, strings: strings, now: Date())?.kind
                    self.otterObserver?(root, otterKind)
                }
                guard self.enabled else {
                    // The fallback: the floating island; the strip goes.
                    self.wanted = nil
                    self.sync()
                    return false
                }
                guard let navigationController = rootController(session) else {
                    // No root yet: nothing to draw on, and no island either.
                    return true
                }
                self.session = session
                if let controller = self.controller, controller !== navigationController {
                    // Another account's root now: the strip moves with it.
                    self.wanted = nil
                    self.sync(animated: false)
                }
                self.controller = navigationController
                self.tapped = { [weak session] in
                    session?.islandStatusBarTapped()
                }
                let now = Date()
                if model.mode == .hidden {
                    self.wanted = nil
                } else if let strip = RelayAgentStrip.make(model, strings: strings, now: now) {
                    // The step the strip's task is on (its icon changes with each command): a new one replays the
                    // waves now and then (PERF-004).
                    let step = model.tasks.first(where: { $0.id == strip.taskId })?.icon ?? ""
                    self.wanted = (strip, step, strings.stripHint)
                } else {
                    self.wanted = nil
                }
                self.scheduleRefresh(model, now: now)
                self.sync()
                return true
            }
        }
    }
}
