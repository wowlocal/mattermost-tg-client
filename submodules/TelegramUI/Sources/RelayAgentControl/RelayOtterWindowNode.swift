import Foundation
import UIKit
import AsyncDisplayKit
import Display
import LegacyComponents
import AppBundle
import RelayBrowserKit

// The floating otter's window (docs/relay-otter.md, decisions 2 and 6): Telegram's PiP window (its shadow, its tucked
// blur and pull arrow from `OverlayVideoDecoration`) holding the agent's face on a dark neon glass, with procedural
// moods. Every motion is a Core Animation layer animation on this node's own layers; timers only schedule the
// occasional sip and glint, and stop while the window is not shown.

private let otterShadowImage = UIImage(bundleImageName: "Chat/Message/OverlayPlainVideoShadow")?.precomposed().resizableImage(withCapInsets: UIEdgeInsets(top: 22.0, left: 25.0, bottom: 26.0, right: 25.0), resizingMode: .stretch)

/// Normalized coordinates on the square illustration. The tail and paws
/// overlap the torso inside the fur, so the joints stay covered in flight.
private enum OtterImageGeometry {
    static let strawCup = CGPoint(x: 0.709, y: 0.459)
    static let strawBend = CGPoint(x: 0.687, y: 0.283)
    static let strawMouth = CGPoint(x: 0.637, y: 0.245)

    static func path(_ vertices: [(CGFloat, CGFloat)], in side: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for (i, p) in vertices.enumerated() {
            let point = CGPoint(x: side * p.0, y: side * p.1)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }

    static func lenses(_ side: CGFloat) -> CGPath {
        let path = CGMutablePath()
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: side * x, y: side * y) }
        path.move(to: p(0.436, 0.122))
        path.addCurve(to: p(0.564, 0.107), control1: p(0.446, 0.101), control2: p(0.533, 0.085))
        path.addCurve(to: p(0.472, 0.182), control1: p(0.569, 0.159), control2: p(0.538, 0.18))
        path.addCurve(to: p(0.436, 0.122), control1: p(0.453, 0.184), control2: p(0.441, 0.147))
        path.closeSubpath()
        path.move(to: p(0.621, 0.095))
        path.addCurve(to: p(0.698, 0.072), control1: p(0.636, 0.078), control2: p(0.678, 0.07))
        path.addCurve(to: p(0.71, 0.145), control1: p(0.712, 0.088), control2: p(0.718, 0.13))
        path.addCurve(to: p(0.621, 0.095), control1: p(0.67, 0.17), control2: p(0.625, 0.13))
        path.closeSubpath()
        return path
    }
}

/// The window's view: VoiceOver and the accessibility tree get the part that is on screen (a tucked window shows
/// only its 40 pt edge; a frame mostly off screen is dropped from the tree).
private final class RelayOtterWindowView: UIView {
    override var accessibilityFrame: CGRect {
        get {
            let frame = UIAccessibility.convertToScreenCoordinates(self.bounds, in: self)
            guard let screen = self.window?.screen.bounds else {
                return frame
            }
            let visible = frame.intersection(screen)
            return visible.isNull ? frame : visible
        }
        set {
        }
    }
}

final class RelayOtterWindowNode: ASDisplayNode {
    static let cornerRadius: CGFloat = 14.0  // 18 at relay/otter's first, larger size (RelayOtterDefaults)

    static let cyan = UIColor(rgb: 0x4fe3ff)
    static let violet = UIColor(rgb: 0x7d63ff)
    static let orange = UIColor(rgb: 0xff8a00)
    static let green = UIColor(rgb: 0x34c759)

    private let shadowView = UIImageView()
    private let clipView = UIView()
    private let backgroundLayer = CAGradientLayer()
    private let cyanGlowLayer = CAGradientLayer()
    private let magentaGlowLayer = CAGradientLayer()
    /// The mascot and what moves with it, anchored at the bottom centre (breathing, bounces).
    private let mascotContainer = CALayer()
    private let mascotLayer = CALayer()
    private let poseLayer = CALayer()
    private let tailLayer = CALayer()
    private let leftPaw = CALayer()
    private let rightPaw = CALayer()
    private let groundShadow = CAGradientLayer()
    private let brainLayer = CAGradientLayer()
    private let glintLayer = CAGradientLayer()
    private let glintMask = CAShapeLayer()
    private let beadLayer = CALayer()
    private var barLayers: [CALayer] = []
    private let rimLayer = CAShapeLayer()
    private let badgeView = UIView()
    private let badgeLabel = UILabel()
    private var tuckBlurView: UIVisualEffectView?
    private var tuckArrowView: TGEmbedPIPPullArrowView?
    private var tuckEdgeIsLeft: Bool?

    private(set) var mood: RelayOtterMood = .idle
    private var size = CGSize()
    private var animationsEnabled = true
    private var isShown = false
    private var sipWork: DispatchWorkItem?
    private var glintWork: DispatchWorkItem?
    /// PERF-003: the looping motion settles on its rest pose `RelayOtterWindowNode.playTime` after it last started or
    /// was woken (a mood change, a touch, the app becoming active), so an otter left alone renders no frames.
    static let playTime: TimeInterval = 8.0
    private var freezeWork: DispatchWorkItem?
    private(set) var isFrozen = false
    private var activeObserver: NSObjectProtocol?

    override init() {
        super.init()
        self.setViewBlock({
            return RelayOtterWindowView()
        })
    }

    deinit {
        if let activeObserver = self.activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    override func didLoad() {
        super.didLoad()
        self.activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // Back from the background the loops may be gone: start them again rather than only moving the freeze.
            self?.wake(restart: true)
        }

        self.view.isAccessibilityElement = true
        self.view.accessibilityIdentifier = "relay-otter"
        self.view.accessibilityTraits = .button

        self.shadowView.image = otterShadowImage
        self.view.addSubview(self.shadowView)

        self.clipView.clipsToBounds = true
        self.clipView.layer.cornerRadius = RelayOtterWindowNode.cornerRadius
        self.clipView.layer.cornerCurve = .continuous
        self.clipView.isUserInteractionEnabled = false
        self.view.addSubview(self.clipView)

        // The neon glass: navy into violet, a cyan light from the top left and a magenta one from the bottom right
        // (the reference's city lights), the same in light and dark themes (a video window).
        self.backgroundLayer.colors = [UIColor(rgb: 0x0b1030).cgColor, UIColor(rgb: 0x1a1446).cgColor, UIColor(rgb: 0x2a1458).cgColor]
        self.backgroundLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        self.backgroundLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        self.clipView.layer.addSublayer(self.backgroundLayer)
        for (layer, color) in [(self.cyanGlowLayer, UIColor(rgb: 0x00e5ff)), (self.magentaGlowLayer, UIColor(rgb: 0xff2bd6))] {
            layer.type = .radial
            layer.colors = [color.withAlphaComponent(0.42).cgColor, color.withAlphaComponent(0.0).cgColor]
            layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            layer.endPoint = CGPoint(x: 1.0, y: 1.0)
            self.clipView.layer.addSublayer(layer)
        }

        self.groundShadow.type = .radial
        self.groundShadow.startPoint = CGPoint(x: 0.5, y: 0.5)
        self.groundShadow.endPoint = CGPoint(x: 1.0, y: 1.0)
        self.groundShadow.colors = [UIColor(white: 0, alpha: 0.72).cgColor, UIColor(white: 0, alpha: 0).cgColor]
        self.clipView.layer.addSublayer(self.groundShadow)
        self.mascotContainer.anchorPoint = CGPoint(x: 0.5, y: 1.0)
        self.clipView.layer.addSublayer(self.mascotContainer)
        self.poseLayer.anchorPoint = CGPoint(x: 0.54, y: 1.0)
        self.mascotContainer.addSublayer(self.poseLayer)
        let art = UIImage(bundleImageName: "Relay/Otter")?.cgImage
        for layer in [self.tailLayer, self.leftPaw, self.rightPaw, self.mascotLayer] {
            layer.contents = art
            layer.contentsGravity = .resizeAspect
            layer.minificationFilter = .trilinear
            layer.mask = CAShapeLayer()
            self.poseLayer.addSublayer(layer)
        }

        self.brainLayer.type = .radial
        self.brainLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        self.brainLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        self.brainLayer.colors = [UIColor(rgb: 0xffc7e9).cgColor, UIColor(rgb: 0xff4ba9).withAlphaComponent(0.5).cgColor, UIColor(rgb: 0xff4ba9).withAlphaComponent(0.0).cgColor]
        self.brainLayer.opacity = 0.0
        self.poseLayer.addSublayer(self.brainLayer)

        self.glintLayer.colors = [UIColor(white: 1.0, alpha: 0.0).cgColor, UIColor(white: 1.0, alpha: 0.82).cgColor, UIColor(white: 1.0, alpha: 0.0).cgColor]
        self.glintLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        self.glintLayer.endPoint = CGPoint(x: 1.0, y: 0.32)
        self.glintLayer.locations = [0.2, 0.26, 0.32]
        self.glintLayer.mask = self.glintMask
        self.poseLayer.addSublayer(self.glintLayer)

        self.beadLayer.backgroundColor = UIColor(rgb: 0xff8fc8).cgColor
        self.beadLayer.cornerRadius = 2.5
        self.beadLayer.shadowColor = UIColor(rgb: 0xff4fa8).cgColor
        self.beadLayer.shadowRadius = 3.0
        self.beadLayer.shadowOpacity = 0.9
        self.beadLayer.shadowOffset = .zero
        self.beadLayer.opacity = 0.0
        self.poseLayer.addSublayer(self.beadLayer)

        for _ in 0 ..< 3 {
            let bar = CALayer()
            bar.backgroundColor = UIColor(white: 1.0, alpha: 0.95).cgColor
            bar.cornerRadius = 1.5
            bar.anchorPoint = CGPoint(x: 0.5, y: 1.0)
            bar.opacity = 0.0
            self.clipView.layer.addSublayer(bar)
            self.barLayers.append(bar)
        }

        self.rimLayer.fillColor = UIColor.clear.cgColor
        self.rimLayer.lineWidth = 1.5
        self.rimLayer.shadowOffset = .zero
        self.rimLayer.shadowRadius = 6.0
        self.view.layer.addSublayer(self.rimLayer)

        self.badgeView.isUserInteractionEnabled = false
        self.badgeView.accessibilityIdentifier = "relay-otter-badge"
        self.badgeView.layer.cornerRadius = 11.0
        self.badgeView.layer.borderWidth = 1.5
        self.badgeView.layer.borderColor = UIColor.white.cgColor
        self.badgeView.alpha = 0.0
        self.badgeLabel.textColor = .white
        self.badgeLabel.font = Font.with(size: 14.0, design: .round, weight: .bold)
        self.badgeLabel.textAlignment = .center
        self.badgeView.addSubview(self.badgeLabel)
        self.view.addSubview(self.badgeView)

        self.applyRim(animated: false)
        self.applyBadge()
        self.updateAccessibility()
    }

    // MARK: Layout

    func update(size: CGSize, transition: ContainedViewLayoutTransition) {
        guard self.isNodeLoaded else {
            return
        }
        let previous = self.size
        self.size = size
        CATransaction.begin()
        if !transition.isAnimated {
            CATransaction.setDisableActions(true)
        }
        let bounds = CGRect(origin: CGPoint(), size: size)
        transition.updateFrame(view: self.shadowView, frame: CGRect(x: -3.0, y: -2.0, width: size.width + 6.0, height: size.height + 6.0))
        transition.updateFrame(view: self.clipView, frame: bounds)
        self.backgroundLayer.frame = bounds
        self.cyanGlowLayer.frame = CGRect(x: -size.width * 0.5, y: -size.height * 0.5, width: size.width * 1.2, height: size.height * 1.1)
        self.magentaGlowLayer.frame = CGRect(x: size.width * 0.3, y: size.height * 0.35, width: size.width * 1.2, height: size.height * 1.1)

        let side = size.height * CGFloat(RelayOtterMotion.size)
        let ground = size.height * CGFloat(RelayOtterMotion.ground)
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        self.groundShadow.frame = CGRect(x: 0.115 * size.width, y: ground - side * 0.074, width: 0.78 * size.width, height: side * 0.105)
        self.mascotContainer.bounds = CGRect(x: 0, y: 0, width: size.width, height: ground)
        self.mascotContainer.position = CGPoint(x: size.width / 2.0, y: ground)
        self.poseLayer.bounds = square
        self.poseLayer.position = CGPoint(x: (size.width - side) * 0.30 + side * 0.54, y: ground)

        func part(_ layer: CALayer, _ x: CGFloat, _ y: CGFloat, _ shape: [(CGFloat, CGFloat)]) {
            layer.anchorPoint = CGPoint(x: x, y: y)
            layer.bounds = square
            layer.position = CGPoint(x: x * side, y: y * side)
            guard let mask = layer.mask as? CAShapeLayer else { return }
            mask.frame = square
            mask.contentsScale = self.view.contentScaleFactor
            mask.path = OtterImageGeometry.path(shape, in: side)
        }
        part(self.tailLayer, 0.316, 0.835, [(0, 0.74), (0.32, 0.74), (0.35, 0.91), (0.34, 1), (0, 1)])
        part(self.leftPaw, 0.408, 0.93, [(0.319, 0.908), (0.52, 0.908), (0.52, 1), (0.319, 1)])
        part(self.rightPaw, 0.755, 0.927, [(0.673, 0.91), (0.86, 0.91), (0.86, 1), (0.673, 1)])
        part(self.mascotLayer, 0.5, 0.5, [(0, 0), (1, 0), (1, 0.94), (0.688, 0.94), (0.66, 0.955), (0.504, 0.955), (0.313, 0.938), (0.278, 0.767), (0, 0.74)])
        self.brainLayer.frame = CGRect(x: side * 0.592, y: side * 0.461, width: side * 0.237, height: side * 0.218)
        self.glintLayer.frame = square
        self.glintMask.frame = square
        self.glintMask.contentsScale = self.view.contentScaleFactor
        self.glintMask.path = OtterImageGeometry.lenses(side)
        self.beadLayer.bounds = CGRect(x: 0, y: 0, width: side * 0.043, height: side * 0.043)
        self.beadLayer.cornerRadius = self.beadLayer.bounds.width / 2
        self.beadLayer.position = self.strawPoint(OtterImageGeometry.strawCup)

        for (index, bar) in self.barLayers.enumerated() {
            bar.bounds = CGRect(x: 0.0, y: 0.0, width: 3.0, height: 12.0)
            bar.position = CGPoint(x: 11.0 + CGFloat(index) * 5.0, y: size.height - 10.0)
        }

        let rimPath = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), cornerRadius: RelayOtterWindowNode.cornerRadius - 0.75).cgPath
        self.rimLayer.frame = bounds
        self.rimLayer.path = rimPath
        // The glow follows the rim only: a filled shadow path would tint the whole window.
        self.rimLayer.shadowPath = rimPath.copy(strokingWithWidth: 3.0, lineCap: .round, lineJoin: .round, miterLimit: 0.0)

        transition.updateFrame(view: self.badgeView, frame: CGRect(x: size.width - 22.0 - 6.0, y: 6.0, width: 22.0, height: 22.0))
        self.badgeLabel.frame = CGRect(x: 0.0, y: 0.0, width: 22.0, height: 22.0)

        if let blur = self.tuckBlurView {
            blur.frame = bounds
            blur.layer.cornerRadius = RelayOtterWindowNode.cornerRadius
        }
        if let arrow = self.tuckArrowView, let left = self.tuckEdgeIsLeft {
            self.placeArrow(arrow, left: left)
        }
        CATransaction.commit()
        if previous != size, !previous.width.isZero, !self.isResizing {
            // Bounces and bars are laid out for the old size: restart the mood's motion at the new one.
            self.restartMotion()
        }
    }

    /// While pinched: the motion restarts once at the end, not on every step (review fix).
    var isResizing = false {
        didSet {
            if oldValue && !self.isResizing {
                self.restartMotion()
            }
        }
    }

    private func strawPoint(_ normalized: CGPoint) -> CGPoint {
        let side = self.poseLayer.bounds.width
        return CGPoint(x: normalized.x * side, y: normalized.y * side)
    }

    // MARK: Tucked (Telegram's PiP: OverlayVideoDecoration.updateMinimizedEdge)

    private func placeArrow(_ arrow: TGEmbedPIPPullArrowView, left: Bool) {
        let arrowX: CGFloat
        if left {
            arrow.transform = .identity
            arrowX = self.size.width - 40.0 + floor((40.0 - arrow.bounds.size.width) / 2.0)
        } else {
            arrow.transform = CGAffineTransform(scaleX: -1.0, y: 1.0)
            arrowX = floor((40.0 - arrow.bounds.size.width) / 2.0)
        }
        arrow.frame = CGRect(origin: CGPoint(x: arrowX, y: floor((self.size.height - arrow.bounds.size.height) / 2.0)), size: arrow.bounds.size)
    }

    /// The side it is tucked on (or being dragged past: `adjusting`), nil when it is not.
    func updateTuckEdge(left: Bool?, adjusting: Bool) {
        guard self.isNodeLoaded else {
            return
        }
        if self.tuckEdgeIsLeft == left {
            self.tuckArrowView?.setAngled(!adjusting, animated: true)
            return
        }
        self.tuckEdgeIsLeft = left
        if self.isShown {
            self.restartMotion()
        }
        if let left {
            if self.tuckBlurView == nil {
                let blur = UIVisualEffectView(effect: nil)
                blur.isUserInteractionEnabled = false
                blur.clipsToBounds = true
                blur.layer.cornerRadius = RelayOtterWindowNode.cornerRadius
                blur.layer.cornerCurve = .continuous
                blur.frame = CGRect(origin: CGPoint(), size: self.size)
                blur.isHidden = true
                self.view.insertSubview(blur, belowSubview: self.badgeView)
                self.tuckBlurView = blur
            }
            if self.tuckArrowView == nil {
                let arrow = TGEmbedPIPPullArrowView(frame: CGRect(origin: CGPoint(), size: CGSize(width: 8.0, height: 38.0)))
                arrow.alpha = 0.0
                self.tuckBlurView?.contentView.addSubview(arrow)
                self.tuckArrowView = arrow
            }
            if let arrow = self.tuckArrowView {
                self.placeArrow(arrow, left: left)
                arrow.setAngled(!adjusting, animated: true)
            }
            self.tuckBlurView?.isHidden = false
        }
        let effect: UIBlurEffect? = left != nil ? UIBlurEffect(style: .light) : nil
        // As OverlayVideoDecoration: a blur effect can only be animated by UIKit's animation block.
        UIView.animate(withDuration: 0.35, animations: {
            self.tuckBlurView?.effect = effect
            self.tuckArrowView?.alpha = left != nil ? 1.0 : 0.0
        }, completion: { [weak self] finished in
            if finished, left == nil {
                self?.tuckBlurView?.isHidden = true
            }
        })
        self.updateAccessibility()
    }

    // MARK: Accessibility

    var agentName = "" {
        didSet {
            self.updateAccessibility()
        }
    }
    var ru = true {
        didSet {
            self.updateAccessibility()
        }
    }

    private func updateAccessibility() {
        guard self.isNodeLoaded else {
            return
        }
        self.view.accessibilityLabel = self.agentName.isEmpty ? (self.ru ? "Агент" : "Agent") : self.agentName
        var value = self.mood.rawValue
        if self.mood == .needsYou || self.mood == .done {
            // The badge («!» or ✓) is part of the window's element (a child of an accessibility element is not read).
            value += " badge"
        }
        if self.tuckEdgeIsLeft != nil {
            value += " tucked"
        }
        self.view.accessibilityValue = value
        self.view.accessibilityHint = self.ru ? "Нажмите, чтобы поговорить; удерживайте для меню" : "Tap to talk; hold for the menu"
    }

    // MARK: Moods

    /// Shown on screen or not: the looping motion and the timers run only while it is.
    func setShown(_ shown: Bool) {
        guard self.isShown != shown else {
            return
        }
        self.isShown = shown
        if shown {
            self.restartMotion()
        } else {
            self.stopMotion()
        }
    }

    func setMood(_ mood: RelayOtterMood, animationsEnabled: Bool) {
        let changed = mood != self.mood || animationsEnabled != self.animationsEnabled
        let previous = self.mood
        self.mood = mood
        self.animationsEnabled = animationsEnabled
        guard self.isNodeLoaded, changed else {
            return
        }
        self.applyRim(animated: animationsEnabled)
        self.applyBadge()
        self.updateAccessibility()
        if self.isShown {
            self.restartMotion(settle: animationsEnabled && (mood == .idle || mood == .thinking || mood == .speaking))
            if mood == .done && previous != .done && animationsEnabled && self.tuckEdgeIsLeft == nil && !self.isResizing {
                self.jump()
            }
        }
    }

    private func rimColor(_ mood: RelayOtterMood) -> UIColor {
        switch mood {
        case .idle, .speaking:
            return RelayOtterWindowNode.cyan
        case .thinking:
            return RelayOtterWindowNode.violet
        case .needsYou:
            return RelayOtterWindowNode.orange
        case .done:
            return RelayOtterWindowNode.green
        }
    }

    private func applyRim(animated: Bool) {
        let color = self.rimColor(self.mood)
        let alpha: CGFloat = self.mood == .idle ? 0.55 : 0.95
        let stroke = color.withAlphaComponent(alpha).cgColor
        if animated, let previous = self.rimLayer.strokeColor {
            self.rimLayer.animate(from: previous, to: stroke, keyPath: "strokeColor", timingFunction: CAMediaTimingFunctionName.easeInEaseOut.rawValue, duration: 0.3)
            if let previousShadow = self.rimLayer.shadowColor {
                self.rimLayer.animate(from: previousShadow, to: color.cgColor, keyPath: "shadowColor", timingFunction: CAMediaTimingFunctionName.easeInEaseOut.rawValue, duration: 0.3)
            }
        }
        self.rimLayer.strokeColor = stroke
        self.rimLayer.shadowColor = color.cgColor
        self.rimLayer.shadowOpacity = self.mood == .idle ? 0.35 : 0.7
    }

    private func applyBadge() {
        let text: String?
        let color: UIColor
        switch self.mood {
        case .needsYou:
            text = "!"
            color = RelayOtterWindowNode.orange
        case .done:
            text = "✓"
            color = RelayOtterWindowNode.green
        default:
            text = nil
            color = .clear
        }
        // A new run can arrive while the check is still transparent. Hide
        // the badge itself before cancelling its flight. A fade from the
        // model opacity would display a finished check on an active run.
        let wasHidden = self.badgeView.isHidden || self.badgeView.alpha == 0
        UIView.performWithoutAnimation {
            self.badgeView.isHidden = text == nil
            self.badgeView.layer.removeAllAnimations()
            self.badgeLabel.text = text
            self.badgeView.backgroundColor = color
            self.badgeView.alpha = text == nil ? 0 : 1
        }
        if wasHidden, self.mood == .needsYou, self.animationsEnabled {
            self.badgeView.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.2)
            self.badgeView.layer.animateSpring(from: 0.3 as NSNumber, to: 1.0 as NSNumber, keyPath: "transform.scale", duration: 0.5)
        }
    }

    private func stopMotion(settle: Bool = false) {
        self.stopJump(settle: settle)
        self.beadLayer.removeAnimation(forKey: "sip")
        self.beadLayer.removeAnimation(forKey: "sipFade")
        self.glintLayer.removeAnimation(forKey: "glint")
        self.freezeWork?.cancel()
        self.freezeWork = nil
        self.isFrozen = false
        self.sipWork?.cancel()
        self.sipWork = nil
        self.glintWork?.cancel()
        self.glintWork = nil
        for key in ["breath", "squash", "bob", "bobY"] {
            self.mascotContainer.removeAnimation(forKey: key)
            self.mascotContainer.removeAnimation(forKey: key + "-settle")
        }
        self.brainLayer.removeAnimation(forKey: "pulse-settle")
        self.rimLayer.removeAnimation(forKey: "pulse-settle")
        self.brainLayer.removeAnimation(forKey: "pulse")
        self.rimLayer.removeAnimation(forKey: "pulse")
        for bar in self.barLayers {
            bar.removeAnimation(forKey: "level")
            bar.removeAnimation(forKey: "level-settle")
            bar.opacity = 0.0
            // A freeze left them at their level's rest (PERF-003): full height again for the still, energy-saving look.
            bar.setValue(1.0, forKeyPath: "transform.scale.y")
        }
        self.brainLayer.opacity = 0.0
    }

    /// The mood's looping motion from the start (a mood change, a new size, shown again).
    private func restartMotion(settle: Bool = false) {
        self.stopMotion(settle: settle)
        guard self.isNodeLoaded, self.isShown else {
            return
        }
        let mood = self.mood
        // Energy saving (Telegram's `fullTranslucency` off): the state shows by colour and badge only.
        if !self.animationsEnabled || self.tuckEdgeIsLeft != nil {
            self.brainLayer.opacity = mood == .thinking ? 0.7 : 0.0
            for bar in self.barLayers {
                bar.opacity = mood == .speaking ? 1.0 : 0.0
            }
            return
        }
        self.scheduleFreeze()
        switch mood {
        case .idle, .done:
            self.addBreathing(duration: 1.6)
            self.scheduleSip(after: Double.random(in: 2.5 ... 5.0))
            self.scheduleGlint(after: Double.random(in: 1.5 ... 4.0))
        case .thinking:
            self.addBreathing(duration: 0.9)
            self.addPulse(self.brainLayer, from: 0.25, to: 0.9, duration: 0.6, keyPath: "opacity")
            self.addPulse(self.rimLayer, from: 0.35, to: 0.95, duration: 0.9, keyPath: "shadowOpacity")
            self.scheduleSip(after: 0.2)
        case .speaking:
            // From the rest pose (0) both ways and back: a wake from the frozen pose starts with no tick (PERF-003).
            let bob = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            bob.values = [0.0, 0.022, 0.0, -0.022, 0.0]
            bob.keyTimes = [0.0, 0.25, 0.5, 0.75, 1.0]
            bob.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
            bob.duration = 0.68
            bob.repeatCount = .infinity
            RelayOtterWindowNode.limitFrameRate(bob)
            self.mascotContainer.add(bob, forKey: "bob")
            let bobY = CABasicAnimation(keyPath: "transform.translation.y")
            bobY.fromValue = 0.0
            bobY.toValue = -1.5
            bobY.duration = 0.17
            bobY.autoreverses = true
            bobY.repeatCount = .infinity
            bobY.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            RelayOtterWindowNode.limitFrameRate(bobY)
            self.mascotContainer.add(bobY, forKey: "bobY")
            for (index, bar) in self.barLayers.enumerated() {
                bar.opacity = 1.0
                let level = CAKeyframeAnimation(keyPath: "transform.scale.y")
                level.values = [0.3, 1.0, 0.45, 0.85, 0.3]
                level.keyTimes = [0.0, 0.25, 0.5, 0.75, 1.0]
                level.duration = 0.55 + Double(index) * 0.12
                level.repeatCount = .infinity
                level.beginTime = CACurrentMediaTime() + Double(index) * 0.07
                RelayOtterWindowNode.limitFrameRate(level)
                bar.add(level, forKey: "level")
            }
            self.addPulse(self.rimLayer, from: 0.45, to: 1.0, duration: 0.45, keyPath: "shadowOpacity")
        case .needsYou:
            self.jump(attention: true)
            self.addPulse(self.rimLayer, from: 0.4, to: 1.0, duration: 0.8, keyPath: "shadowOpacity")
        }
    }

    /// The looping motions run as long as the window shows (idle breathing included): at the display's rate (120 Hz on
    /// ProMotion) the render server composited the screen, a staged agent page included, without a pause (PERF-002:
    /// ~16–25 % of the simulator's render server with the app idle, ~0 % without the otter). Breathing, bobbing and
    /// pulsing read the same at 30 frames a second.
    static func limitFrameRate(_ animation: CAAnimation) {
        if #available(iOS 15.0, *) {
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15.0, maximum: 30.0, preferred: 30.0)
        }
    }

    /// Plays again for `playTime`: a frozen otter restarts its mood's motion from the rest pose (every loop starts there),
    /// a moving one keeps going and freezes later.
    func wake(restart: Bool = false) {
        guard self.isNodeLoaded, self.isShown, self.animationsEnabled, self.tuckEdgeIsLeft == nil else {
            return
        }
        if self.isFrozen || restart {
            self.restartMotion()
        } else if self.freezeWork != nil {
            self.scheduleFreeze()
        }
    }

    private func scheduleFreeze() {
        self.freezeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.freeze()
        }
        self.freezeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + RelayOtterWindowNode.playTime, execute: work)
    }

    /// Settles every loop on its rest pose over 0.45 s (eased out from wherever it is, no snap) and stops the sips and
    /// glints; the mood still shows by the rim's colour and the badge. A sip or the jump under way finishes by itself.
    private func freeze() {
        self.freezeWork = nil
        guard self.isNodeLoaded, self.isShown, !self.isFrozen else {
            return
        }
        self.isFrozen = true
        if self.mood == .needsYou { self.stopJump(settle: true) }
        self.sipWork?.cancel()
        self.sipWork = nil
        self.glintWork?.cancel()
        self.glintWork = nil
        let loops: [(CALayer, String)] = [(self.mascotContainer, "breath"), (self.mascotContainer, "bob"), (self.mascotContainer, "bobY"), (self.brainLayer, "pulse"), (self.rimLayer, "pulse")] + self.barLayers.map { ($0, "level") }
        for (layer, key) in loops {
            guard let animation = layer.animation(forKey: key) as? CAPropertyAnimation, let keyPath = animation.keyPath else {
                continue
            }
            let current = layer.presentation()?.value(forKeyPath: keyPath)
            layer.removeAnimation(forKey: key)
            // An opacity loop rests where it starts (the brain dim, the rim's glow low), and so do the speaking bars
            // (their level's first value), so waking starts them with no jump; the mascot's transforms rest at the
            // model's, where their loops start.
            if let basic = animation as? CABasicAnimation, let from = basic.fromValue, keyPath == "opacity" || keyPath == "shadowOpacity" {
                layer.setValue(from, forKeyPath: keyPath)
            } else if key == "level", let keyframes = animation as? CAKeyframeAnimation, let first = keyframes.values?.first {
                layer.setValue(first, forKeyPath: keyPath)
            }
            guard let current else {
                continue
            }
            let settle = CABasicAnimation(keyPath: keyPath)
            settle.fromValue = current
            settle.toValue = layer.value(forKeyPath: keyPath)
            settle.duration = 0.45
            settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(settle, forKey: key + "-settle")
        }
    }

    private func addBreathing(duration: Double) {
        let breath = CABasicAnimation(keyPath: "transform.scale.y")
        breath.fromValue = 1.0
        breath.toValue = 1.015
        breath.duration = duration
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        RelayOtterWindowNode.limitFrameRate(breath)
        self.mascotContainer.add(breath, forKey: "breath")
    }

    private func addPulse(_ layer: CALayer, from: Float, to: Float, duration: Double, keyPath: String) {
        let pulse = CABasicAnimation(keyPath: keyPath)
        pulse.fromValue = from
        pulse.toValue = to
        pulse.duration = duration
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        RelayOtterWindowNode.limitFrameRate(pulse)
        layer.add(pulse, forKey: "pulse")
    }

    private func scheduleSip(after delay: Double) {
        self.sipWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isShown, self.animationsEnabled else {
                return
            }
            self.sip()
            switch self.mood {
            case .thinking:
                self.scheduleSip(after: 1.1)
            case .idle, .done:
                self.scheduleSip(after: Double.random(in: 7.0 ... 11.0))
            default:
                break
            }
        }
        self.sipWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// A sip: a pink bead runs up the straw into the mouth, the cheeks squash.
    func sip() {
        let duration = self.mood == .thinking ? 0.45 : 0.6
        let path = CAKeyframeAnimation(keyPath: "position")
        let straw = UIBezierPath()
        straw.move(to: self.strawPoint(OtterImageGeometry.strawCup))
        straw.addLine(to: self.strawPoint(OtterImageGeometry.strawBend))
        straw.addQuadCurve(to: self.strawPoint(OtterImageGeometry.strawMouth), controlPoint: self.strawPoint(CGPoint(x: 0.682, y: 0.266)))
        path.path = straw.cgPath
        path.calculationMode = .paced
        path.duration = duration
        path.timingFunction = CAMediaTimingFunction(name: .easeIn)
        self.beadLayer.add(path, forKey: "sip")
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.15, 0.8, 1.0]
        fade.duration = duration
        self.beadLayer.add(fade, forKey: "sipFade")
        let squash = CAKeyframeAnimation(keyPath: "transform.scale.x")
        squash.values = [1.0, 1.012, 1.0]
        squash.keyTimes = [0.0, 0.5, 1.0]
        squash.duration = duration
        squash.beginTime = CACurrentMediaTime() + duration * 0.6
        self.mascotContainer.add(squash, forKey: "squash")
    }

    private func scheduleGlint(after delay: Double) {
        self.glintWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isShown, self.animationsEnabled, self.mood == .idle || self.mood == .done else {
                return
            }
            let sweep = CABasicAnimation(keyPath: "locations")
            sweep.fromValue = self.glintLayer.locations
            sweep.toValue = [0.76, 0.82, 0.88]
            sweep.duration = 0.75
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.glintLayer.add(sweep, forKey: "glint")
            self.scheduleGlint(after: Double.random(in: 6.0 ... 10.0))
        }
        self.glintWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// One clock for the hips, feet, tail, contact shadow and the check.
    /// Core Animation interpolates between samples, even on a busy chat list.
    private func jump(attention: Bool = false) {
        let duration = attention ? 2.0 : RelayOtterMotion.duration
        let steps = Int((duration * 90).rounded(.up))
        let poses = (0 ... steps).map { RelayOtterMotion(seconds: duration * Double($0) / Double(steps), attention: attention) }
        let h = self.size.height
        func play(_ layer: CALayer, _ key: String, _ values: [Any]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.duration = duration
            animation.calculationMode = .linear
            if attention {
                animation.repeatCount = .infinity
                RelayOtterWindowNode.limitFrameRate(animation)
            }
            layer.add(animation, forKey: "flight." + key)
        }

        play(self.poseLayer, "transform", poses.map { pose -> NSValue in
            let transform = CGAffineTransform(translationX: h * CGFloat(pose.drift), y: -h * CGFloat(pose.lift))
                .rotated(by: CGFloat(pose.tilt)).scaledBy(x: CGFloat(pose.width), y: CGFloat(pose.height))
            return NSValue(caTransform3D: CATransform3DMakeAffineTransform(transform))
        })
        play(self.tailLayer, "transform.rotation.z", poses.map { $0.tail })
        play(self.leftPaw, "transform.rotation.z", poses.map { $0.feet * 0.26 })
        play(self.rightPaw, "transform.rotation.z", poses.map { -$0.feet * 0.24 })
        play(self.groundShadow, "transform.scale.x", poses.map { $0.shadowSize })
        play(self.groundShadow, "opacity", poses.map { $0.shadowOpacity })
        if !attention {
            play(self.badgeView.layer, "transform.scale", poses.map { $0.badgeScale })
            play(self.badgeView.layer, "opacity", poses.map { $0.badgeOpacity })
            let shine = CABasicAnimation(keyPath: "locations")
            shine.fromValue = self.glintLayer.locations
            shine.toValue = [0.76, 0.82, 0.88]
            shine.beginTime = CACurrentMediaTime() + 0.20
            shine.duration = 0.41
            self.glintLayer.add(shine, forKey: "glint")
        }
    }

    private func stopJump(settle: Bool) {
        let parts: [(CALayer, String)] = [
            (self.poseLayer, "transform"), (self.tailLayer, "transform.rotation.z"),
            (self.leftPaw, "transform.rotation.z"), (self.rightPaw, "transform.rotation.z"),
            (self.groundShadow, "transform.scale.x"), (self.groundShadow, "opacity"),
            (self.badgeView.layer, "transform.scale"), (self.badgeView.layer, "opacity")
        ]
        for (layer, key) in parts {
            let flight = "flight." + key
            let returning = "rest." + key
            layer.removeAnimation(forKey: returning)
            guard layer.animation(forKey: flight) != nil else { continue }
            let current = layer.presentation()?.value(forKeyPath: key)
            layer.removeAnimation(forKey: flight)
            guard settle, layer !== self.badgeView.layer, let current else { continue }
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = current
            animation.toValue = layer.value(forKeyPath: key)
            animation.duration = 0.18
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(animation, forKey: returning)
        }
    }

    /// The sheet came back into it: a small pop, as the PiP taking the player.
    func receive() {
        guard self.animationsEnabled, self.tuckEdgeIsLeft == nil else { return }
        self.layer.animateSpring(from: 0.82 as NSNumber, to: 1.0 as NSNumber, keyPath: "transform.scale", duration: 0.5, damping: 60.0)
    }
}
