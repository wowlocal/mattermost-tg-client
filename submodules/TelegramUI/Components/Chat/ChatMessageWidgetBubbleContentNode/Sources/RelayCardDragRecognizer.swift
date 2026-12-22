import Foundation
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Keeps a sideways drag for the part of a chat card that takes it: a slider, a carousel (docs/relay-inline-widgets.md,
/// WIDG-001). Every pan above the card (the bubble's swipe to reply, the list's scroll, the back swipe) begins only once
/// this recognizer has failed. It fails at the touch's down where nothing under the finger claims sideways drags, so there
/// the chat's gestures are as always, and as soon as the finger goes up or down, so the list scrolls. Otherwise it waits
/// for the whole touch, and the widget's own recognizer takes the drag at 4 pt. Without it they raced: a first move past
/// 10 pt (a quick finger, a busy phone) reached the chat's pans before the widget had claimed anything.
///
/// It never recognizes, so it takes nothing from the widget or from the bubble's taps and holds.
final class RelayCardDragRecognizer: UIGestureRecognizer {
    /// `MessageWidgetTouchRecognizer.claimDistance`: where the widget decides the direction, by the same rule.
    private static let decisionDistance: CGFloat = 4.0

    /// Whether the press at a point (in the recognizer's view) is on something that claims sideways drags.
    private let claims: (CGPoint) -> Bool
    private var start: CGPoint?

    init(claims: @escaping (CGPoint) -> Bool) {
        self.claims = claims
        super.init(target: nil, action: nil)
        self.cancelsTouchesInView = false
        self.delaysTouchesBegan = false
        self.delaysTouchesEnded = false
    }

    override func shouldBeRequiredToFail(by otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard otherGestureRecognizer is UIPanGestureRecognizer, let view = self.view, let other = otherGestureRecognizer.view else {
            return false
        }
        return other !== view && view.isDescendant(of: other)
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        return false
    }

    /// The widget's recognizer begins on the drag: failing then would let the waiting pans go.
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        return false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard self.start == nil, let touch = touches.first else {
            return
        }
        if self.claims(touch.location(in: self.view)) {
            self.start = touch.location(in: nil)
        } else {
            self.state = .failed
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let start = self.start, self.numberOfTouches == 1, let touch = touches.first, !self.isSideways else {
            return
        }
        let point = touch.location(in: nil)
        let (dx, dy) = (abs(point.x - start.x), abs(point.y - start.y))
        guard max(dx, dy) >= RelayCardDragRecognizer.decisionDistance else {
            return
        }
        if dx >= dy {
            self.isSideways = true
            self.resetWaitingPans()
        } else {
            self.state = .failed
        }
    }

    private var isSideways = false

    /// A pan above that this same move took past its own threshold already says `.began` while it waits for this recognizer
    /// (its action was never sent). The widget, which hears of the move next, would read that as the chat dragging and give
    /// up its touch, so the pan starts over: disabling it drops the touch.
    private func resetWaitingPans() {
        var view = self.view?.superview
        while let current = view, !(current is UIWindow) {
            for recognizer in current.gestureRecognizers ?? [] where recognizer is UIPanGestureRecognizer && recognizer.isEnabled && (recognizer.state == .began || recognizer.state == .changed) {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
            view = current.superview
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if self.numberOfTouches <= touches.count {
            self.state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        self.state = .failed
    }

    override func reset() {
        super.reset()
        self.start = nil
        self.isSideways = false
    }
}
