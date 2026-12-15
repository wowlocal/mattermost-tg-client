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
        }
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
            self?.wavesLayer.isInWindow = value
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
