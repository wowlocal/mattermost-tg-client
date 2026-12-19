import Foundation
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// rc-3 BROW-073: the top of Relay's browser sheet. Relay's bottom chrome (docs/relay-browser-v2.md, 2.1) has no
/// header, so on a sheet the page reached the card's top edge and a drag there scrolled the page: the sheet came down
/// only with the page at its top (Telegram's over-pull), never while the agent had scrolled it down. This strip, in the
/// page's top colour with Telegram's sheet grabber, is not a scroll view, so Telegram's modal container drags the sheet
/// from it at any scroll position, as from Telegram's own browser header (`NavigationModalContainer.hitTest`). The
/// page starts under it (`BrowserChromeInsets.relayContentTop(statusBar:sheetGrabber:)`); a tap on it does nothing.
final class RelayBrowserSheetGrabber: UIView {
    private let pill = UIView()
    /// VoiceOver's activation: the same minimize as the drag (`.minimize`).
    var onActivate: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.pill.isUserInteractionEnabled = false
        self.pill.layer.cornerRadius = 2.5
        self.addSubview(self.pill)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.accessibilityIdentifier = "relay-browser-grabber"
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(color: UIColor, label: String, size: CGSize) {
        self.backgroundColor = color
        // The pill reads on the page's colour: dark on a light page, light on a dark one (the grabber of Telegram's
        // sheets, 36 × 5, 6 pt from the top).
        var red: CGFloat = 1.0
        var green: CGFloat = 1.0
        var blue: CGFloat = 1.0
        var alpha: CGFloat = 1.0
        let light: Bool
        if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha), alpha > 0.5 {
            light = 0.299 * red + 0.587 * green + 0.114 * blue > 0.6
        } else {
            light = true
        }
        self.pill.backgroundColor = light ? UIColor(white: 0.0, alpha: 0.2) : UIColor(white: 1.0, alpha: 0.3)
        let pillSize = CGSize(width: 36.0, height: 5.0)
        self.pill.frame = CGRect(x: floor((size.width - pillSize.width) / 2.0), y: 6.0, width: pillSize.width, height: pillSize.height)
        self.accessibilityLabel = label
    }

    override func accessibilityActivate() -> Bool {
        self.onActivate?()
        return self.onActivate != nil
    }
}

/// rc-3 BROW-073: whether the person has a finger on the browser (the page, the bar, the sheet's strip), watched
/// without taking part: it never recognizes, never prevents or delays another gesture and cancels no touch. The
/// agent's page actions wait while it reads true (`BrowserScreen.relayPersonIsTouching`), so a scroll of the agent's
/// never moves the page under the person's drag.
final class RelayPersonTouchTracker: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private var touches = Set<ObjectIdentifier>()
    private(set) var lastTouchEnded = Date.distantPast

    init() {
        super.init(target: nil, action: nil)
        self.cancelsTouchesInView = false
        self.delaysTouchesBegan = false
        self.delaysTouchesEnded = false
        self.delegate = self
    }

    var isTouching: Bool {
        return !self.touches.isEmpty
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            self.touches.insert(ObjectIdentifier(touch))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        self.end(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        self.end(touches)
    }

    private func end(_ touches: Set<UITouch>) {
        for touch in touches {
            self.touches.remove(ObjectIdentifier(touch))
        }
        if self.touches.isEmpty {
            self.lastTouchEnded = Date()
            // Done with this sequence: `reset` follows, and the next touch starts a new one.
            self.state = .failed
        }
    }

    override func reset() {
        super.reset()
        if !self.touches.isEmpty {
            // Ended without its touches (the view left the window): the settle window still starts now.
            self.lastTouchEnded = Date()
        }
        self.touches.removeAll()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        return false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }
}
