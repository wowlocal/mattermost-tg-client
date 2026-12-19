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

/// Where the straw and the brain are in the mascot image (normalized; `~/relay-builds/mascot/out/otter-geometry.json`).
private enum OtterImageGeometry {
    static let aspect: CGFloat = 695.0 / 718.0
    static let strawCup = CGPoint(x: 0.6964, y: 0.6)
    static let strawMouth = CGPoint(x: 0.6128, y: 0.3784)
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
    private let brainLayer = CALayer()
    private let glintLayer = CAGradientLayer()
    private let glintMask = CALayer()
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

        self.mascotContainer.anchorPoint = CGPoint(x: 0.5, y: 1.0)
        self.clipView.layer.addSublayer(self.mascotContainer)
        self.mascotLayer.contents = UIImage(bundleImageName: "Relay/Otter")?.cgImage
        self.mascotLayer.contentsGravity = .resizeAspect
        self.mascotContainer.addSublayer(self.mascotLayer)
        self.brainLayer.contents = UIImage(bundleImageName: "Relay/OtterBrain")?.cgImage
        self.brainLayer.contentsGravity = .resizeAspect
        self.brainLayer.opacity = 0.0
        self.mascotContainer.addSublayer(self.brainLayer)
        self.glintLayer.colors = [UIColor(white: 1.0, alpha: 0.0).cgColor, UIColor(white: 1.0, alpha: 0.75).cgColor, UIColor(white: 1.0, alpha: 0.0).cgColor]
        self.glintLayer.startPoint = CGPoint(x: 0.0, y: 0.35)
        self.glintLayer.endPoint = CGPoint(x: 1.0, y: 0.65)
        self.glintLayer.locations = [-0.3, -0.15, 0.0]
        self.glintMask.contents = UIImage(bundleImageName: "Relay/OtterGlasses")?.cgImage
        self.glintMask.contentsGravity = .resizeAspect
        self.glintLayer.mask = self.glintMask
        self.mascotContainer.addSublayer(self.glintLayer)
        self.beadLayer.backgroundColor = UIColor(rgb: 0xff8fc8).cgColor
        self.beadLayer.cornerRadius = 2.5
        self.beadLayer.shadowColor = UIColor(rgb: 0xff4fa8).cgColor
        self.beadLayer.shadowRadius = 3.0
        self.beadLayer.shadowOpacity = 0.9
        self.beadLayer.shadowOffset = .zero
        self.beadLayer.opacity = 0.0
        self.mascotContainer.addSublayer(self.beadLayer)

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
        self.applyBadge(previous: .idle)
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

        // The mascot is framed as a video frame: a little wider than the window, standing on its bottom edge.
        let mascotWidth = (size.width * 1.05).rounded()
        let mascotHeight = (mascotWidth * OtterImageGeometry.aspect).rounded()
        self.mascotContainer.bounds = bounds
        self.mascotContainer.position = CGPoint(x: size.width / 2.0, y: size.height)
        let mascotFrame = CGRect(x: floor((size.width - mascotWidth) / 2.0), y: size.height - mascotHeight + 2.0, width: mascotWidth, height: mascotHeight)
        self.mascotLayer.frame = mascotFrame
        self.brainLayer.frame = mascotFrame
        self.glintLayer.frame = mascotFrame
        self.glintMask.frame = CGRect(origin: CGPoint(), size: mascotFrame.size)
        self.beadLayer.bounds = CGRect(x: 0.0, y: 0.0, width: 5.0, height: 5.0)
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
        let frame = self.mascotLayer.frame
        return CGPoint(x: frame.minX + normalized.x * frame.width, y: frame.minY + normalized.y * frame.height)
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
        self.applyRim(animated: true)
        self.applyBadge(previous: previous)
        self.updateAccessibility()
        if self.isShown {
            self.restartMotion()
            if mood == .done && previous != .done && animationsEnabled {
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

    private func applyBadge(previous: RelayOtterMood) {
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
        if let text {
            self.badgeLabel.text = text
            self.badgeView.backgroundColor = color
            if self.badgeView.alpha < 1.0 {
                self.badgeView.alpha = 1.0
                self.badgeView.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.2)
                self.badgeView.layer.animateSpring(from: 0.3 as NSNumber, to: 1.0 as NSNumber, keyPath: "transform.scale", duration: 0.5)
            }
        } else if self.badgeView.alpha > 0.0 {
            self.badgeView.alpha = 0.0
            self.badgeView.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.2)
            self.badgeView.layer.animateScale(from: 1.0, to: 0.5, duration: 0.2)
        }
    }

    private func stopMotion() {
        self.freezeWork?.cancel()
        self.freezeWork = nil
        self.isFrozen = false
        self.sipWork?.cancel()
        self.sipWork = nil
        self.glintWork?.cancel()
        self.glintWork = nil
        for key in ["breath", "bounce", "bob", "bobY"] {
            self.mascotContainer.removeAnimation(forKey: key)
        }
        self.brainLayer.removeAnimation(forKey: "pulse")
        self.rimLayer.removeAnimation(forKey: "pulse")
        for bar in self.barLayers {
            bar.removeAnimation(forKey: "level")
            bar.opacity = 0.0
            // A freeze left them at their level's rest (PERF-003): full height again for the still, energy-saving look.
            bar.setValue(1.0, forKeyPath: "transform.scale.y")
        }
        self.brainLayer.opacity = 0.0
    }

    /// The mood's looping motion from the start (a mood change, a new size, shown again).
    private func restartMotion() {
        self.stopMotion()
        guard self.isNodeLoaded, self.isShown else {
            return
        }
        let mood = self.mood
        // Energy saving (Telegram's `fullTranslucency` off): the state shows by colour and badge only.
        if !self.animationsEnabled {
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
            let bounce = CAKeyframeAnimation(keyPath: "transform.translation.y")
            bounce.values = [0.0, -9.0, 0.0, -4.0, 0.0, 0.0]
            bounce.keyTimes = [0.0, 0.16, 0.32, 0.42, 0.52, 1.0]
            bounce.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .linear)]
            bounce.duration = 2.0
            bounce.repeatCount = .infinity
            RelayOtterWindowNode.limitFrameRate(bounce)
            self.mascotContainer.add(bounce, forKey: "bounce")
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
        guard self.isNodeLoaded, self.isShown, self.animationsEnabled else {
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
        self.sipWork?.cancel()
        self.sipWork = nil
        self.glintWork?.cancel()
        self.glintWork = nil
        let loops: [(CALayer, String)] = [(self.mascotContainer, "breath"), (self.mascotContainer, "bounce"), (self.mascotContainer, "bob"), (self.mascotContainer, "bobY"), (self.brainLayer, "pulse"), (self.rimLayer, "pulse")] + self.barLayers.map { ($0, "level") }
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
        path.values = [NSValue(cgPoint: self.strawPoint(OtterImageGeometry.strawCup)), NSValue(cgPoint: self.strawPoint(OtterImageGeometry.strawMouth))]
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
            sweep.fromValue = [-0.3, -0.15, 0.0]
            sweep.toValue = [1.0, 1.15, 1.3]
            sweep.duration = 0.75
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.glintLayer.add(sweep, forKey: "glint")
            self.scheduleGlint(after: Double.random(in: 6.0 ... 10.0))
        }
        self.glintWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The happy jump of `done`, once.
    private func jump() {
        let jump = CAKeyframeAnimation(keyPath: "transform.translation.y")
        jump.values = [0.0, -16.0, 0.0, -5.0, 0.0]
        jump.keyTimes = [0.0, 0.3, 0.6, 0.8, 1.0]
        jump.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
        jump.duration = 0.8
        self.mascotContainer.add(jump, forKey: "jump")
        let stretch = CAKeyframeAnimation(keyPath: "transform.scale.x")
        stretch.values = [1.0, 0.97, 1.05, 0.99, 1.0]
        stretch.keyTimes = [0.0, 0.3, 0.6, 0.8, 1.0]
        stretch.duration = 0.8
        self.mascotContainer.add(stretch, forKey: "stretch")
    }

    /// The sheet came back into it: a small pop, as the PiP taking the player.
    func receive() {
        self.layer.animateSpring(from: 0.82 as NSNumber, to: 1.0 as NSNumber, keyPath: "transform.scale", duration: 0.5, damping: 60.0)
    }
}
