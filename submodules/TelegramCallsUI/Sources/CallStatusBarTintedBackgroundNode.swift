import Foundation
import UIKit
import AsyncDisplayKit
import Display

// MATTERMOST: Relay's agent strip (docs/relay-agent-status-strip.md) is drawn as Telegram's call bar: the same
// waves (`CallStatusBarWavesLayer`) and their motion, in the agent's colours instead of a call's state.

/// The call bar's background, in any two colours: the gradient and the morphing waves that hang `bottomOverflow` below
/// the bar, as `CallStatusBarNodeImpl` draws them.
public final class CallStatusBarTintedBackgroundNode: ASDisplayNode {
    /// How far the waves draw below the node's bounds (`CallStatusBarNode.bottomOverhang` of a bar using this).
    public static var bottomOverflow: CGFloat {
        return CallStatusBarWavesLayer.bottomOverflow
    }

    private let wavesLayer: CallStatusBarWavesLayer
    private let hierarchyTrackingNode: HierarchyTrackingNode
    private let initialTimestamp = CACurrentMediaTime()
    private var colors: (UIColor, UIColor)

    public var isDarkAppearance: Bool = false {
        didSet {
            self.wavesLayer.isDarkAppearance = self.isDarkAppearance
        }
    }

    /// Off: a still bar without waves (Telegram's energy-saving setting).
    public var animationsEnabled: Bool = true {
        didSet {
            self.wavesLayer.isFlat = !self.animationsEnabled
            if !self.animationsEnabled {
                self.stopWaves()
            }
        }
    }

    /// PERF-004: off, the waves move only in bursts (`playWaves(for:)`) and rest as a still frame in between, with no
    /// display link and no drawing. On (the default), they move as long as the bar shows, as a call's bar.
    public var wavesMoveContinuously: Bool = true {
        didSet {
            self.wavesLayer.movesContinuously = self.wavesMoveContinuously
        }
    }

    /// Whether the node is in a window now (the waves never move outside one).
    public private(set) var isInWindow = false

    /// A burst asked for before the node reached a window (the strip is filled in, then put on the bar): played when
    /// it gets there soon after, else dropped.
    private var pendingBurst: (duration: Double, requestedAt: Double)?

    /// Moves the waves for `duration` s, then lets them settle; only with `wavesMoveContinuously` off and animations
    /// on. Out of a window it waits up to a second for the node to get there.
    public func playWaves(for duration: Double) {
        guard !self.wavesMoveContinuously, self.animationsEnabled else {
            return
        }
        if self.isInWindow {
            self.pendingBurst = nil
            self.wavesLayer.playMotion(for: duration)
        } else {
            self.pendingBurst = (duration, CACurrentMediaTime())
        }
    }

    /// Stops a burst at once; the waves stay as they are.
    public func stopWaves() {
        self.pendingBurst = nil
        self.wavesLayer.stopMotion()
    }

    /// Whether the waves are moving now (continuously, or in a burst).
    public var wavesAreMoving: Bool {
        return self.isInWindow && self.animationsEnabled && self.wavesLayer.isMoving
    }

    public init(colors: (UIColor, UIColor)) {
        self.colors = colors
        self.wavesLayer = CallStatusBarWavesLayer(colors: colors)

        var updateInHierarchy: ((Bool) -> Void)?
        self.hierarchyTrackingNode = HierarchyTrackingNode({ value in
            updateInHierarchy?(value)
        })

        super.init()

        self.addSubnode(self.hierarchyTrackingNode)
        self.isOpaque = false
        self.isUserInteractionEnabled = false

        updateInHierarchy = { [weak self] value in
            guard let self else {
                return
            }
            self.isInWindow = value
            self.wavesLayer.isInWindow = value
            if value {
                if let pending = self.pendingBurst {
                    self.pendingBurst = nil
                    if CACurrentMediaTime() - pending.requestedAt < 1.0 {
                        self.playWaves(for: pending.duration)
                    }
                }
            } else if !self.wavesMoveContinuously {
                // Off-screen: a burst under way ends here, and does not resume when the bar comes back.
                self.wavesLayer.stopMotion()
            }
        }
    }

    override public func didLoad() {
        super.didLoad()

        self.layer.addSublayer(self.wavesLayer)
    }

    /// The gradient's colours; animated as a call's state change is, except right after the node was made.
    public func update(colors: (UIColor, UIColor)) {
        if self.colors.0.argb == colors.0.argb && self.colors.1.argb == colors.1.argb {
            return
        }
        self.colors = colors
        self.wavesLayer.updateColors(colors, animated: CACurrentMediaTime() - self.initialTimestamp > 0.1)
    }

    override public func layout() {
        super.layout()

        let wavesFrame = CGRect(origin: CGPoint(), size: CGSize(width: self.bounds.width, height: self.bounds.height + CallStatusBarWavesLayer.bottomOverflow))
        if self.wavesLayer.frame != wavesFrame {
            self.wavesLayer.frame = wavesFrame
            self.wavesLayer.update(barHeight: self.bounds.height)
        }
    }
}
