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
            guard distance > 0.5, self.isAvailable() else {
                return
            }
            if self.onEvent == nil {
                guard let source = self.source, let geometry = self.geometry(), let begin = RelayHubPresenter.beginPull else {
                    return
                }
                self.session = begin(source, geometry.top, geometry.column)
                if self.session == nil {
                    return
                }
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
    /// Bot avatars (the title hint, the tiles' corners): the image of a bot user, round, at `size` points.
    public static var avatar: ((_ bot: String, _ size: CGFloat, _ completion: @escaping @MainActor (UIImage?) -> Void) -> Void)?
}
