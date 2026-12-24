import Foundation
import UIKit

/// The pull that opens the Hub (docs/relay-nav-activity-hub.md, §5.1), shared by the chat list and the Apps grid: the
/// surface feeds it how far its list is pulled past the top while the finger drags; the panel drops from under the
/// navigation bar following the finger (pictures, not live widgets); past `threshold` it locks with one haptic, and a
/// release while locked opens it (snap), otherwise it springs back. Pulling back above `threshold - hysteresis`
/// unlocks. On the chat list the same threshold reveals the hidden archive (`hapticPlayedElsewhere`: one haptic).
@MainActor
public final class RelayHubPullController {
    public static let threshold: CGFloat = 70.0
    public static let hysteresis: CGFloat = 20.0

    public enum Event: Equatable {
        /// The panel follows the finger.
        case progress(distance: CGFloat, locked: Bool)
        /// It locked (the haptic was played unless the archive's reveal played it).
        case locked
        case unlocked
        /// The finger lifted: open, or spring back.
        case ended(open: Bool)
    }

    /// The surface's view (its window and navigation bar place the panel).
    public weak var source: UIView?
    /// Whether a pull may open the Hub now (Relay: `RelayHubBridge.isAvailable`).
    public var isAvailable: () -> Bool
    /// Where the panel hangs from and how wide it is, in window coordinates: the bottom of the surface's navigation
    /// bar, and its column (the chat list's column; the Apps tab's centred column, at most 640 pt).
    public var geometry: () -> (top: CGFloat, column: CGRect)?
    /// Tests: the events, instead of a panel.
    public var onEvent: ((Event) -> Void)?
    public var playsHaptic = true

    public private(set) var distance: CGFloat = 0.0
    public private(set) var locked = false
    public private(set) var dragging = false
    private var session: RelayHubPullSession?
    private var haptic: UIImpactFeedbackGenerator?

    public init(source: UIView?, isAvailable: (() -> Bool)? = nil, geometry: @escaping () -> (top: CGFloat, column: CGRect)?) {
        self.source = source
        self.isAvailable = isAvailable ?? {
            return MainActor.assumeIsolated {
                return RelayHubBridge.isAvailable()
            }
        }
        self.geometry = geometry
    }

    /// The finger started dragging the list.
    public func dragBegan() {
        RelayHubDebugLog.note("pull: drag began")
        self.dragging = true
        self.distance = 0.0
        self.locked = false
        if self.playsHaptic {
            self.haptic = UIImpactFeedbackGenerator(style: .medium)
            self.haptic?.prepare()
        }
    }

    /// The list is pulled `distance` points past its top (0 when not). `hapticPlayedElsewhere`: the archive's reveal
    /// plays its own haptic at this same threshold.
    public func dragChanged(distance rawDistance: CGFloat, hapticPlayedElsewhere: Bool = false) {
        guard self.dragging else {
            return
        }
        let distance = max(0.0, rawDistance)
        self.distance = distance
        if self.session == nil {
            guard distance > 0.5 else {
                return
            }
            guard self.isAvailable() else {
                RelayHubDebugLog.note("pull: not available")
                return
            }
            if self.onEvent == nil {
                guard let source = self.source, let geometry = self.geometry(), let begin = RelayHubPresenter.beginPull else {
                    RelayHubDebugLog.note("pull: no source, geometry or presenter")
                    return
                }
                self.session = begin(source, geometry.top, geometry.column)
                if self.session == nil {
                    RelayHubDebugLog.note("pull: the presenter refused")
                    return
                }
                RelayHubDebugLog.note("pull: began (top \(Int(geometry.top)), column \(Int(geometry.column.minX))+\(Int(geometry.column.width)))")
            } else {
                self.session = RelayHubPullSession()
            }
        }
        if !self.locked, distance >= RelayHubPullController.threshold {
            self.locked = true
            if !hapticPlayedElsewhere {
                self.haptic?.impactOccurred()
            }
            self.onEvent?(.locked)
        } else if self.locked, distance < RelayHubPullController.threshold - RelayHubPullController.hysteresis {
            self.locked = false
            self.onEvent?(.unlocked)
        }
        self.session?.update?(distance, self.locked)
        self.onEvent?(.progress(distance: distance, locked: self.locked))
    }

    /// The finger lifted. True when the Hub opens.
    @discardableResult
    public func dragEnded() -> Bool {
        guard self.dragging else {
            return false
        }
        self.dragging = false
        let open = self.locked && self.session != nil
        if self.session != nil {
            RelayHubDebugLog.note("pull: ended at \(Int(self.distance)) pt, \(open ? "opens" : "springs back")")
        }
        self.session?.end?(open)
        self.session = nil
        self.locked = false
        self.distance = 0.0
        self.haptic = nil
        self.onEvent?(.ended(open: open))
        return open
    }
}

/// One pull's panel: what the presenter gave the controller.
public final class RelayHubPullSession {
    public var update: ((_ distance: CGFloat, _ locked: Bool) -> Void)?
    public var end: ((_ open: Bool) -> Void)?

    public init(update: ((_ distance: CGFloat, _ locked: Bool) -> Void)? = nil, end: ((_ open: Bool) -> Void)? = nil) {
        self.update = update
        self.end = end
    }
}

/// Where the surfaces reach the Hub's panel; the Hub's host (Relay: `RelayHubRelayHost`) sets these for the account on
/// screen.
@MainActor
public enum RelayHubPresenter {
    /// Starts a pull's panel over `source`'s screen, hanging from `top` in `column` (window coordinates). Nil: no pull.
    public static var beginPull: ((_ source: UIView, _ top: CGFloat, _ column: CGRect) -> RelayHubPullSession?)?
    /// Opens the panel at once (a tap on the title hint) hanging from `top` in `column`.
    public static var openAt: ((_ source: UIView, _ top: CGFloat, _ column: CGRect) -> Void)?
    /// The panel is up.
    public static var isOpen: () -> Bool = { false }
    /// The hint's short label (relevance owner decision 4): the reason of the most urgent visible widget with
    /// priority 90 or more, nil when none.
    public static var hintLabel: (() -> String?)?
    /// The chat list's panel geometry (its column, under its bar), for an open from elsewhere while it is on screen.
    public static var chatListGeometry: (() -> (top: CGFloat, column: CGRect)?)?
    /// Bot avatars (the title hint, the tiles' corners): the image of a bot user, round, at `size` points.
    public static var avatar: ((_ bot: String, _ size: CGFloat, _ completion: @escaping @MainActor (UIImage?) -> Void) -> Void)?
    /// Makes the chat list's inline Hub (the host's store, theme and link handling). Nil: no Hub host.
    public static var makeInline: (() -> RelayHubInlineView?)?
    /// Whether a band made earlier still shows the current host's store (false after the account changed: a logout
    /// and a login in the same run left the band on the old account's store, QA 2026-12-14, so new cards never came
    /// and Remove went nowhere). Nil: no host.
    public static var inlineIsCurrent: ((RelayHubInlineView) -> Bool)?
    /// The chat list on screen's inline Hub: open it (scroll to reveal), close it, its view.
    public static weak var inline: RelayHubInlineControl?
}

/// The chat list's inline Hub, as the host and the debug remote reach it.
@MainActor
public protocol RelayHubInlineControl: AnyObject {
    /// The inline Hub can show here now (the main list on screen, cards to show).
    var inlineAvailable: Bool { get }
    var inlineView: RelayHubInlineView? { get }
    /// The chat list's offset from its top (negative: into the band), for the debug state.
    var listOffset: CGFloat? { get }
    /// Scrolls the list to reveal the band (the hint's tap, the launcher's Hub row). False: not available.
    @discardableResult
    func openInline() -> Bool
    func closeInline()
}

/// Hosts the Hub's panel: a detached controller whose view goes over the screen (Relay: on the root navigation's
/// view). UIKit presents a view's context menus and button menus from the nearest controller that owns a view above
/// it; Relay's `NavigationController` refuses `present` (it traps), so the panel needs a controller of its own, which
/// hands presentations to the window's root as Display's `ViewController` does. Its view lets touches through where
/// the panel has none (it covers the screen only while the panel is up anyway).
public final class RelayHubPanelHostController: UIViewController {
    private var panelModal = false
    private var alerts = Set<UUID>()

    public func setPanelModal(_ modal: Bool) {
        self.panelModal = modal
        self.view.accessibilityViewIsModal = modal && self.alerts.isEmpty
        self.view.accessibilityElementsHidden = !self.alerts.isEmpty
    }

    /// The context menu can finish dismissing after its action has
    /// already presented an alert. Wait for both before refocusing Apps.
    public func beginAlert() -> () -> Void {
        let id = UUID()
        self.alerts.insert(id)
        self.setPanelModal(self.panelModal)
        return { [weak self] in
            guard let self, self.alerts.remove(id) != nil else { return }
            self.setPanelModal(self.panelModal)
        }
    }

    private final class Weak {
        weak var controller: RelayHubPanelHostController?

        init(_ controller: RelayHubPanelHostController) {
            self.controller = controller
        }
    }

    private static var made: [Weak] = []

    /// The host whose view is up over the screen now (the Apps drawer's, the Hub panel's), newest first. A question
    /// for the person while one is up must present through it: Display's window presentations (`.window(.root)`)
    /// land under it (the drawer covered the automatic-purchases question, 2026-12-07).
    public static var covering: RelayHubPanelHostController? {
        self.made.removeAll { $0.controller == nil }
        return self.made.reversed().lazy.compactMap(\.controller).first { $0.isViewLoaded && $0.view.window != nil && $0.view.superview != nil }
    }

    public override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        RelayHubPanelHostController.made.removeAll { $0.controller == nil }
        RelayHubPanelHostController.made.append(Weak(self))
    }

    public required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public override func loadView() {
        self.view = RelayHubPassthroughView()
    }

    public override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)? = nil) {
        if var root = self.view.window?.rootViewController, root !== self {
            // Over whatever the root presents already (UIKit refuses a second presentation from the same controller).
            while let presented = root.presentedViewController, !presented.isBeingDismissed {
                root = presented
            }
            root.present(viewControllerToPresent, animated: flag, completion: completion)
        } else {
            super.present(viewControllerToPresent, animated: flag, completion: completion)
        }
    }
}

final class RelayHubPassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let result = super.hitTest(point, with: event)
        return result === self ? nil : result
    }
}

/// What the Hub's surfaces did lately (the debug remote's `hub do=state` `surfaces`): the pulls, the hint.
@MainActor
public enum RelayHubDebugLog {
    public private(set) static var notes: [String] = []
    private static var last: String?
    /// One formatter: `ISO8601DateFormatter.string(from:timeZone:formatOptions:)` builds an ICU formatter per call, and
    /// the hint's notes come at every layout of the chat list (PERF-001).
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withTime, .withColonSeparatorInTime, .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter
    }()

    public static func note(_ text: String) {
        guard text != self.last else {
            return
        }
        self.last = text
        let stamp = self.formatter.string(from: Date())
        self.notes.append("\(stamp) \(text)")
        if self.notes.count > 40 {
            self.notes.removeFirst(self.notes.count - 40)
        }
    }
}
