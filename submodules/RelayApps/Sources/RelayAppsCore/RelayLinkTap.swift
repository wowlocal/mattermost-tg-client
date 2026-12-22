import Foundation
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// When a link a bot put in a widget may open (docs/relay-inline-widgets.md §9, "Only from a tap"): the person tapped
/// that widget a moment ago, and the widget is on screen. Then it opens at once, with no question; else nothing opens
/// and the reason goes to the app's log. Decided from the touches UIKit delivered (`RelayLinkTapWitness`), never from
/// what the page says.
public struct RelayLinkTapRule: Equatable {
    /// How long after the finger lifted a tap may still open its link: a page may fetch something before it calls
    /// `relay.openLink`. Android's `LinkTapRule.WINDOW_MS` is the same.
    public static let window: TimeInterval = 2.0
    /// A finger that moved further than this scrolled or dragged: no tap.
    public static let slop: CGFloat = 10.0
    /// A finger held this long is a hold, not a tap: the tile's menu comes up then (`RelayMenuTrigger`), and lifting the
    /// finger over it must not open a link. Android's `LinkTapRule.HOLD_MS` is the same.
    public static let hold: TimeInterval = 0.4

    public enum Verdict: String, Equatable {
        case open
        /// No tap on the widget, or an earlier link already used it (one tap opens one link).
        case noTap = "no_tap"
        /// The tap was more than `window` ago.
        case lateTap = "late_tap"
        case offScreen = "off_screen"

        /// For the app's log, which the bot reads.
        public var reason: String {
            switch self {
            case .open:
                return "opened"
            case .noTap:
                return "no tap behind it: a link opens only when the person taps the page that has it, one link per tap"
            case .lateTap:
                return "too long after the tap: call openLink within \(Int(RelayLinkTapRule.window)) s of it"
            case .offScreen:
                return "the page is not on screen"
            }
        }
    }

    private var tapAt: TimeInterval?

    public init() {
    }

    /// A finger that stayed in place lifted (any monotonic clock, the same for `take`): a tap unless it was held.
    public mutating func lifted(now: TimeInterval, downAt: TimeInterval) {
        if now - downAt < RelayLinkTapRule.hold {
            self.tapAt = now
        }
    }

    /// The widget asks to open a link: the answer uses the tap up, whatever it is.
    public mutating func take(now: TimeInterval, onScreen: Bool) -> Verdict {
        let tapAt = self.tapAt
        self.tapAt = nil
        guard onScreen else {
            return .offScreen
        }
        guard let tapAt else {
            return .noTap
        }
        return now - tapAt <= RelayLinkTapRule.window ? .open : .lateTap
    }
}

/// Sees the taps on one widget's view without taking part in them: it never recognizes, prevents nothing and cannot be
/// prevented (the widget's own recognizer and the bubble's end on the same touch).
public final class RelayLinkTapWitness: UIGestureRecognizer {
    private var rule = RelayLinkTapRule()
    private var finger: (touch: UITouch, start: CGPoint, at: TimeInterval)?
    private var notATap = false

    public init() {
        super.init(target: nil, action: nil)
        self.cancelsTouchesInView = false
        self.delaysTouchesBegan = false
        self.delaysTouchesEnded = false
    }

    /// Whether a link the widget asks to open now has the person's tap behind it; uses the tap up.
    public func take() -> RelayLinkTapRule.Verdict {
        return self.rule.take(now: CACurrentMediaTime(), onScreen: self.view.map(RelayLinkTapWitness.isOnScreen) ?? false)
    }

    /// Some of the view is in its window, inside every ancestor that clips, and nothing above hides it.
    static func isOnScreen(_ view: UIView) -> Bool {
        return view.window.map { self.isShown(view, in: $0) } ?? false
    }

    static func isShown(_ view: UIView, in root: UIView) -> Bool {
        var rect = view.bounds
        var current = view
        while true {
            if current.isHidden || current.alpha < 0.02 {
                return false
            }
            if current.clipsToBounds || current === root {
                rect = rect.intersection(current.bounds)
            }
            if rect.isNull || rect.width < 1.0 || rect.height < 1.0 {
                return false
            }
            guard current !== root, let superview = current.superview else {
                return current === root
            }
            rect = current.convert(rect, to: superview)
            current = superview
        }
    }

    override public func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if self.finger == nil && !self.notATap && touches.count == 1, let touch = touches.first {
            self.finger = (touch, touch.location(in: nil), touch.timestamp)
        } else {
            self.finger = nil
            self.notATap = true
        }
    }

    override public func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        self.dropIfMoved(touches)
    }

    override public func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        self.dropIfMoved(touches)
        if let finger = self.finger, touches.contains(finger.touch) {
            self.rule.lifted(now: finger.touch.timestamp, downAt: finger.at)
        }
        if self.numberOfTouches <= touches.count {
            self.state = .failed
        }
    }

    override public func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        self.state = .failed
    }

    private func dropIfMoved(_ touches: Set<UITouch>) {
        guard let finger = self.finger, touches.contains(finger.touch) else {
            return
        }
        let point = finger.touch.location(in: nil)
        if hypot(point.x - finger.start.x, point.y - finger.start.y) > RelayLinkTapRule.slop {
            self.finger = nil
            self.notATap = true
        }
    }

    override public func reset() {
        super.reset()
        self.finger = nil
        self.notATap = false
    }

    override public func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        return false
    }

    override public func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        return false
    }
}
