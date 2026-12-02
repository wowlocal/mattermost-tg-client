import Foundation
import UIKit

/// The tile → app morph (docs/relay-agent-browser.md, "Widgets"), after the HybridGlassDemo's 360 ms
/// `cubic-bezier(0.2, 0, 0, 1)`: one `UIViewPropertyAnimator` moves the glass, scales the app (laid out at full size
/// from the first frame) from the tile's rect, grows its rounded mask, and cross-fades the tile's picture into the
/// app over the first 35%. Glass and content share one clock, so they cannot drift apart.
///
/// The app is pushed (not animated) on the root navigation stack, as every app screen is, and draws the tab's last
/// frame (a snapshot) behind itself while it morphs: the agent's tools, the browsing context, Ask <bot> and the
/// browsers a bot opens over it all see an ordinary app screen.
public final class RelayAppMorph {
    public struct Source {
        /// In window coordinates.
        public var rect: CGRect
        /// The tile's picture: a snapshot view of the live widget or the icon.
        public var content: UIView?
        public var cornerRadius: CGFloat
        /// A widget (glass behind it) or an icon.
        public var glass: Bool

        public init(rect: CGRect, content: UIView?, cornerRadius: CGFloat, glass: Bool) {
            self.rect = rect
            self.content = content
            self.cornerRadius = cornerRadius
            self.glass = glass
        }
    }

    public static let duration: TimeInterval = 0.36
    /// The demo's `closeLingerSeconds`: the tile shows again before the screen goes.
    public static let closeLinger: TimeInterval = 0.1
    /// How long the morph waits for the app's first load before it starts anyway (the snapshot then flies alone and
    /// the app fades in when it is ready).
    public static let readyGate: TimeInterval = 0.12
    /// DEBUG: slows the morph down (the frames of the test, at ×10).
    public static var slowFactor: Double = 1.0

    public static func timing() -> UICubicTimingParameters {
        return UICubicTimingParameters(controlPoint1: CGPoint(x: 0.2, y: 0.0), controlPoint2: CGPoint(x: 0.0, y: 1.0))
    }

    public let source: Source
    /// The tab's last frame (`snapshotView(afterScreenUpdates: false)` of the window).
    public let backdrop: UIView?
    /// The tile's rect now (for the way back); nil when it is not on screen any more.
    public let target: () -> Source?
    let tappedAt: Date
    /// Timing marks (ms since the tap): `push`, `morph_start`, `first_load`, `open_done`, `close_start`, `close_done`.
    public private(set) var marks: [String: Int] = [:]

    public init(source: Source, backdrop: UIView?, target: @escaping () -> Source?) {
        self.source = source
        self.backdrop = backdrop
        self.target = target
        self.tappedAt = Date()
    }

    func mark(_ name: String) {
        if self.marks[name] == nil {
            self.marks[name] = Int(Date().timeIntervalSince(self.tappedAt) * 1000.0)
        }
    }

    /// The last morph's marks (DEBUG state).
    public static var lastMarks: [String: Int] = [:]
}
