import Foundation
import UIKit

/// The tile → app morph (docs/relay-agent-browser.md, "Widgets"), after the HybridGlassDemo's 360 ms
/// `cubic-bezier(0.2, 0, 0, 1)`: one `UIViewPropertyAnimator` moves the glass, scales the app (laid out at full size
/// from the first frame) from the tile's rect, grows its rounded mask, and cross-fades the tile's picture into the
/// app over the first 35%. Glass and content share one clock, so they cannot drift apart.
///
/// Three rules keep it in place wherever the host puts its views (a minimized browser makes Relay's shorter than the
/// window; a rotation or a keyboard changes them while the app is open):
/// - Rects are in window coordinates, measured from the live tile when they are used, and the app view converts them
///   into its own once it is in the window. Nothing assumes a view fills the window.
/// - The app flies over the live tab, not over a picture of it: the host keeps what the app covers under the app view
///   for the morph (`RelayAppViewHost.relayAppViewShowUnderlay`).
/// - The tile has one picture at a time: the real tile is hidden while its picture flies (`setTileHidden`), and shown
///   again in the same turn of the run loop that removes the picture.
///
/// The app is pushed (not animated) on the root navigation stack, as every app screen is: the agent's tools, the
/// browsing context, Ask <bot> and the browsers a bot opens over it all see an ordinary app screen.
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
    /// How long the morph waits for the app's first load before it starts anyway (the snapshot then flies alone and
    /// the app fades in when it is ready).
    public static let readyGate: TimeInterval = 0.12
    /// DEBUG: slows the morph down (the frames of the test, at ×10).
    public static var slowFactor: Double = 1.0

    public static func timing() -> UICubicTimingParameters {
        return UICubicTimingParameters(controlPoint1: CGPoint(x: 0.2, y: 0.0), controlPoint2: CGPoint(x: 0.0, y: 1.0))
    }

    /// The tile at the tap.
    public let source: Source
    /// The tile now, for the way back: asked once the tab is under the app again (and again if the layout changes
    /// on the way). Nil when the tile is not on screen: the app then scales away and fades.
    public let target: () -> Source?
    /// Hides the real tile's glass and picture (not its name) while its picture flies, and shows them again.
    public let setTileHidden: (Bool) -> Void
    let tappedAt: Date
    /// Called once when the app covers the tab (the open finished, or the morph was abandoned): a card that went
    /// full screen removes its dim then (docs/relay-apps-layout.md).
    public var onOpened: (() -> Void)?
    /// How long this morph waits for the app's first load (`readyGate`); the Apps drawer's starts at once (its plate
    /// sat still before it grew).
    public var waitsForLoad: TimeInterval = RelayAppMorph.readyGate
    /// What covered the tab where the morph starts (the Apps drawer, as a picture of it) and its rect in window
    /// coordinates: it goes under the morph's plate in the app's view and fades over the first 150 ms, so the plate
    /// grows above it (it grew under the fading drawer before: a seam at the sheet's top edge, the drawer's labels
    /// over the plate). The owner removes the real view when `setTileHidden(true)` comes (the plate's first frame).
    public var backdrop: UIView?
    public var backdropRect: CGRect = .zero
    /// Inside the fade's animation block: fades the backdrop's parts (a blur's effect must animate itself, not under
    /// a fading parent). Nil: the backdrop's alpha goes to 0.
    public var backdropFade: (() -> Void)?
    /// Timing marks (ms since the tap): `push`, `morph_start`, `first_load`, `open_done`, `close_start`, `close_done`.
    public private(set) var marks: [String: Int] = [:]
    #if DEBUG
    /// DEBUG: the tile as the grid sees it now (`RelayAppsGridView.debugMorphTile`), for the geometry dump and the
    /// hand-over probe.
    public var debugTile: (() -> [String: Any])?
    #endif

    public init(source: Source, target: @escaping () -> Source?, setTileHidden: @escaping (Bool) -> Void) {
        self.source = source
        self.target = target
        self.setTileHidden = setTileHidden
        self.tappedAt = Date()
    }

    func mark(_ name: String) {
        if self.marks[name] == nil {
            self.marks[name] = Int(Date().timeIntervalSince(self.tappedAt) * 1000.0)
        }
    }

    /// The last morph's marks (DEBUG state).
    public static var lastMarks: [String: Int] = [:]
    #if DEBUG
    /// DEBUG: where the last morph put things, in window coordinates, at its start (`open`) and at the start of the
    /// way back (`close`): the window, the app view, the rect the grid gave, the tile's rect from the grid's layout
    /// (computed apart from it), the grid view, the glass and the picture.
    public static var lastGeometry: [String: [String: Any]] = [:]
    /// DEBUG: the last morph's hand-over probes (`RelayMorphProbe`), `open` and `close`.
    public static var lastProbe: [String: [String: Any]] = [:]
    #endif
}

/// Asks for the display's highest frame rate (ProMotion: 120 Hz) while a card or a morph moves
/// (docs/relay-apps-layout.md). A `UIViewPropertyAnimator` carries no frame-rate hint (Telegram's own animations set
/// one on their CAAnimations), so a `CADisplayLink` with an 80–120 Hz range is held for the animation's length; in
/// release builds too.
@MainActor
public final class RelayHighFrameRate: NSObject {
    private static let shared = RelayHighFrameRate()
    private var link: CADisplayLink?
    private var until: CFTimeInterval = 0.0

    /// Holds the high rate for `seconds` from now (a later call extends it).
    public static func hold(for seconds: TimeInterval) {
        self.shared.hold(seconds)
    }

    /// A card, drawer or morph animation runs, or ended less than 300 ms ago (every one holds the high rate for its
    /// length): picture renders, live-tile snapshots and page creation or teardown wait for it (each costs the main
    /// thread frames; Android's pass-7 finding, the same rule).
    public static var isAnimating: Bool {
        return CACurrentMediaTime() < self.shared.until + 0.3
    }

    /// Seconds until `isAnimating` ends (0 when it has).
    public static var quietIn: TimeInterval {
        return max(0.0, self.shared.until + 0.3 - CACurrentMediaTime())
    }

    private func hold(_ seconds: TimeInterval) {
        self.until = max(self.until, CACurrentMediaTime() + seconds)
        guard self.link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(self.tick(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80.0, maximum: 120.0, preferred: 120.0)
        }
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        if link.timestamp > self.until {
            link.invalidate()
            self.link = nil
        }
    }
}

/// Runs a block once `frames` display frames have passed: an animation that starts after its set-up was presented
/// begins at its first frame on screen (a close whose set-up laid out the tab started its first visible frame ~40 %
/// along). The display link retains this object until it fires.
@MainActor
final class RelayAfterFrames: NSObject {
    private var link: CADisplayLink?
    private var remaining: Int
    private let block: () -> Void

    private init(frames: Int, block: @escaping () -> Void) {
        self.remaining = max(1, frames)
        self.block = block
    }

    static func run(after frames: Int, _ block: @escaping () -> Void) {
        let waiter = RelayAfterFrames(frames: frames, block: block)
        let link = CADisplayLink(target: waiter, selector: #selector(RelayAfterFrames.tick(_:)))
        link.add(to: .main, forMode: .common)
        waiter.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        self.remaining -= 1
        if self.remaining <= 0 {
            link.invalidate()
            self.link = nil
            self.block()
        }
    }
}

/// Ends an interactive animator (paused and scrubbed by a pan) when the finger lifts: `finish` runs it on to its end,
/// otherwise back to its start. UIKit never runs the completion of a paused animator continued toward the end it
/// already sits at (fraction 0 reversed, fraction 1 forward): it stays active for good. A slow short drag on an
/// expanded card ended at 0 % and was reversed there, so the card stayed `.closing` with every tap outside, swipe and
/// ⤢ ignored and the Apps drawer frozen under it (the owner's «дедлочит rich виджет … из apps», 2026-12-21). At that
/// end it is finished at once; otherwise it is continued, and a watchdog finishes it should its completion still not
/// have come a moment after its duration. Every interactive animator ends through here.
@MainActor
enum RelayInteractiveAnimator {
    /// How close to an end counts as at it.
    nonisolated static let atEndTolerance: CGFloat = 0.001
    /// The watchdog's margin past the animator's remaining duration.
    nonisolated static let watchdogMargin: TimeInterval = 0.6

    /// Whether continuing would never complete: the animator sits at the end it would run toward.
    nonisolated static func sitsAtTarget(fraction: CGFloat, finish: Bool) -> Bool {
        return finish ? fraction >= 1.0 - self.atEndTolerance : fraction <= self.atEndTolerance
    }

    static func end(_ animator: UIViewPropertyAnimator, finish: Bool, durationFactor: CGFloat) {
        let fraction = animator.fractionComplete
        animator.isReversed = !finish
        let position: UIViewAnimatingPosition = finish ? .end : .start
        if self.sitsAtTarget(fraction: fraction, finish: finish) {
            self.finishNow(animator, at: position)
            return
        }
        animator.continueAnimation(withTimingParameters: nil, durationFactor: durationFactor)
        let limit = animator.duration * Double(durationFactor) + self.watchdogMargin
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak animator] in
            MainActor.assumeIsolated {
                guard let animator, animator.state == .active else { return }
                self.finishNow(animator, at: position)
            }
        }
    }

    /// Finishes an active animator at `position` now, running its completion with it.
    static func finishNow(_ animator: UIViewPropertyAnimator, at position: UIViewAnimatingPosition) {
        guard animator.state == .active else { return }
        animator.stopAnimation(false)
        animator.finishAnimation(at: position)
    }
}

/// The morph's mask: a rounded rect whose top and bottom corners have their own radii (at full size the top corners
/// are the display's, the bottom ones too unless something sits below the view). Two halves that overlap in the
/// middle, so frames and radii animate like any view's.
final class RelayMorphMaskView: UIView {
    private let topHalf = UIView()
    private let bottomHalf = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        for (view, corners) in [(self.topHalf, CACornerMask([.layerMinXMinYCorner, .layerMaxXMinYCorner])), (self.bottomHalf, CACornerMask([.layerMinXMaxYCorner, .layerMaxXMaxYCorner]))] {
            view.backgroundColor = .black
            view.layer.cornerCurve = .continuous
            view.layer.maskedCorners = corners
            self.addSubview(view)
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// Lays the mask out for `size` (the owner sets the mask's frame to it). Animatable.
    func update(size: CGSize, topRadius: CGFloat, bottomRadius: CGFloat) {
        let half = size.height / 2.0
        let overlap = min(2.0, half)
        let limit = max(0.0, min(size.width / 2.0, half - overlap))
        self.topHalf.frame = CGRect(x: 0.0, y: 0.0, width: size.width, height: half + overlap)
        self.topHalf.layer.cornerRadius = min(max(0.0, topRadius), limit)
        self.bottomHalf.frame = CGRect(x: 0.0, y: half - overlap, width: size.width, height: size.height - half + overlap)
        self.bottomHalf.layer.cornerRadius = min(max(0.0, bottomRadius), limit)
    }
}

#if DEBUG
/// DEBUG: checks the morph's hand-over on every display frame. A frame is good when the tile has exactly one
/// picture: the one that flies (the app view is in the window and morphing) or the real tile (in the window, on
/// screen, not hidden), never both and never neither; while the app is open it covers the tab and nothing is checked.
/// It also keeps the longest frame, which is where a stall of the main thread shows (WebKit waits for a page that
/// comes back into the window).
///
/// One probe per morph phase (`open`, `close`); the result goes to `RelayAppMorph.lastProbe` when it stops.
@MainActor
final class RelayMorphProbe: NSObject {
    struct Sample {
        /// `waiting`, `opening`, `open`, `closing`, or `gone` (the app view left the window).
        var phase: String
        /// The app view shows the tile's picture or the app itself, morphing.
        var flying: Bool
    }

    private static var running: [String: RelayMorphProbe] = [:]

    private let name: String
    private let morph: RelayAppMorph
    private let sample: () -> Sample
    private var link: CADisplayLink?
    private let started = CACurrentMediaTime()
    private var lastTick: CFTimeInterval?
    private var frames = 0
    private var firstFrameMs = 0.0
    private var maxFrameMs = 0.0
    private var longFrames = 0
    private var violations: [[String: Any]] = []
    private var violationCount = 0
    private var phases: [String: Int] = [:]
    private var remainingAfterEnd: Int?

    /// Starts a probe for `name` (`open` or `close`), replacing one still running for it.
    static func start(_ name: String, morph: RelayAppMorph, sample: @escaping () -> Sample) {
        self.running[name]?.finish()
        RelayAppMorph.lastProbe[name] = nil
        let probe = RelayMorphProbe(name: name, morph: morph, sample: sample)
        self.running[name] = probe
        let link = CADisplayLink(target: probe, selector: #selector(probe.tick(_:)))
        link.add(to: .main, forMode: .common)
        probe.link = link
    }

    /// A new morph: the last one's results go, and a probe of it that still runs stops without one.
    static func reset() {
        for probe in self.running.values {
            probe.link?.invalidate()
            probe.link = nil
        }
        self.running = [:]
        RelayAppMorph.lastProbe = [:]
        RelayAppMorph.lastGeometry = [:]
    }

    /// The phase ended: `frames` more samples, then the result.
    static func end(_ name: String, after frames: Int) {
        if let probe = self.running[name], probe.remainingAfterEnd == nil {
            probe.remainingAfterEnd = frames
        }
    }

    private init(name: String, morph: RelayAppMorph, sample: @escaping () -> Sample) {
        self.name = name
        self.morph = morph
        self.sample = sample
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if let last = self.lastTick {
            let ms = (now - last) * 1000.0
            self.maxFrameMs = max(self.maxFrameMs, ms)
            if ms > max(34.0, link.duration * 2500.0) {
                self.longFrames += 1
            }
        } else {
            self.firstFrameMs = (now - self.started) * 1000.0
        }
        self.lastTick = now
        self.frames += 1
        let sample = self.sample()
        let tile = self.morph.debugTile?() ?? [:]
        let real = (tile["inWindow"] as? Bool ?? false) && (tile["onScreen"] as? Bool ?? false) && !(tile["hidden"] as? Bool ?? false)
        self.phases[sample.phase, default: 0] += 1
        // An app that scales away without a tile (it is off screen) has no picture to hand over.
        let expectsTile = tile["onScreen"] as? Bool ?? false
        let good = sample.phase == "open" || sample.flying != real || (!expectsTile && !sample.flying)
        if !good {
            self.violationCount += 1
            if self.violations.count < 12 {
                self.violations.append(["frame": self.frames, "ms": Int((now - self.started) * 1000.0), "phase": sample.phase, "flying": sample.flying, "tile": real])
            }
        }
        if sample.phase == "gone", self.remainingAfterEnd == nil {
            // The screen went without telling (it was deallocated): a second of the tab, then the result.
            self.remainingAfterEnd = 60
        }
        if let remaining = self.remainingAfterEnd {
            if remaining <= 0 || self.frames > 6000 {
                self.finish()
            } else {
                self.remainingAfterEnd = remaining - 1
            }
        } else if self.frames > 6000 {
            self.finish()
        }
    }

    private func finish() {
        self.link?.invalidate()
        self.link = nil
        if RelayMorphProbe.running[self.name] === self {
            RelayMorphProbe.running[self.name] = nil
        }
        RelayAppMorph.lastProbe[self.name] = [
            "frames": self.frames,
            "violations": self.violationCount,
            "violationFrames": self.violations,
            "phases": self.phases,
            "firstFrameMs": Int(self.firstFrameMs.rounded()),
            "maxFrameMs": Int(self.maxFrameMs.rounded()),
            "longFrames": self.longFrames
        ]
    }
}
#endif
