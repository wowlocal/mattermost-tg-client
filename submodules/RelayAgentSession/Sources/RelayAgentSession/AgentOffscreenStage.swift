import Foundation
import UIKit

/// Where the agent's pages live while nobody watches them (docs/relay-agent-offscreen.md, "The stage"): a full-size view
/// at the back of the host's window root container, under the opaque root, at alpha 0.01, with no touches and hidden
/// from accessibility. Measured (Relay Lab, iOS 27 simulator): a page there runs as a visible one (120 animation frames
/// and ~155 10 ms ticks per 2 s, `visibilityState` visible, lazy loading), its `takeSnapshot` is right, its viewport
/// is the stage's (the person's keyboard does not shrink it), and moving its view on screen and back does not reload
/// it. Never `isHidden` (snapshots come out transparent) and never out of the window (WebKit throttles the page).
///
/// A staged page never takes the keyboard: the host's web view refuses the first responder while it is staged
/// (docs/relay-agent-offscreen.md, "Focus"), so a focus the agent makes never starts an input session.
@MainActor
public final class AgentOffscreenStage {
    private final class StageView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            return nil
        }
    }

    public let view: UIView = StageView()
    /// Pages on the stage, bottom first (an opener, then the popup it opened).
    public private(set) var pages: [UIView] = []

    /// Between the agent's commands the stage is parked (PERF-002): at alpha 0 the render server leaves the pages out of
    /// every frame. At alpha 0.01 a staged page was composited into every frame anything on screen animated (the
    /// island's spinner, the otter): on the simulator the render server ran at ~25 % with a page held and the spinner
    /// turning, the same as the spinner alone (~7 %) once parked; a real site's own animations kept it busy too, for the
    /// 5 minutes a page stays after its task's last command. A command unparks it before it acts.
    /// The simulator runs a page at alpha 0 at full rate, as at 0.01 (docs/relay-agent-offscreen.md, the placement
    /// table), and `takeSnapshot` paints in the web process and is right there, so pictures of a parked page still come
    /// out. Not measured on a device: the WEB proxy carrier suspected WebKit treats zero alpha as off screen there; if so
    /// a parked page is throttled between commands (its timers slow, its `visibilityState` hidden until the next one).
    public var isParked: Bool = false {
        didSet {
            if self.isParked != oldValue {
                self.view.alpha = self.isParked ? 0.0 : 0.01
            }
        }
    }

    /// Whether `view` lies on a stage (a page the person does not see).
    public static func isStaged(_ view: UIView) -> Bool {
        var current = view.superview
        while let candidate = current {
            if candidate is StageView {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    public init() {
        self.view.alpha = 0.01
        self.view.isUserInteractionEnabled = false
        self.view.accessibilityElementsHidden = true
        self.view.isAccessibilityElement = false
        self.view.clipsToBounds = true
        self.view.backgroundColor = .clear
        self.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    /// Puts the stage at the back of `container` (the window's root container), full size. Called before every use:
    /// setting a window's root inserts the new root at index 0, which would leave the stage above it.
    public func install(in container: UIView) {
        if self.view.superview !== container {
            self.view.removeFromSuperview()
            container.insertSubview(self.view, at: 0)
        } else if container.subviews.first !== self.view {
            container.sendSubviewToBack(self.view)
        }
        self.view.frame = container.bounds
    }

    public var isInstalled: Bool {
        return self.view.window != nil
    }

    /// The stage's size: the size a page there lays out at.
    public var size: CGSize {
        return self.view.bounds.size
    }

    /// Adds a page's view on top of the stage, full size.
    public func add(_ page: UIView) {
        page.removeFromSuperview()
        page.frame = self.view.bounds
        page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.view.addSubview(page)
        self.pages.removeAll { $0 === page }
        self.pages.append(page)
    }

    public func remove(_ page: UIView) {
        if page.superview === self.view {
            page.removeFromSuperview()
        }
        self.pages.removeAll { $0 === page }
    }

    public func contains(_ page: UIView) -> Bool {
        return page.superview === self.view && self.pages.contains { $0 === page }
    }
}

/// Keeps the phone awake while agents work: counted holds, and the system's idle timer off while any is held
/// (docs/relay-agent-offscreen.md, "Sleep, lock and background"). The host decides how the count reaches the system:
/// Relay uses Telegram's own counted `pushIdleTimerExtension` (voice recording and calls use it too), so nobody
/// overwrites anybody's `isIdleTimerDisabled`; by default (the Lab) the idle timer is turned off at the first hold and
/// the value found is restored at the last release.
@MainActor
public final class AgentKeepAwake {
    public static let shared = AgentKeepAwake()

    /// Turns the idle timer off until the returned function is called (set by the host; nil: the default).
    public var systemHold: (() -> (() -> Void))?

    private var holds: [Int: (reason: String, since: Date)] = [:]
    private var next = 0
    private var release: (() -> Void)?

    /// Holds the phone awake until the returned token's `release` (or its deinit).
    public func acquire(_ reason: String) -> Token {
        self.next += 1
        let id = self.next
        self.holds[id] = (reason, Date())
        if self.holds.count == 1 {
            if let systemHold = self.systemHold {
                self.release = systemHold()
            } else {
                let previous = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
                self.release = {
                    UIApplication.shared.isIdleTimerDisabled = previous
                }
            }
        }
        return Token(owner: self, id: id)
    }

    fileprivate func end(_ id: Int) {
        guard self.holds.removeValue(forKey: id) != nil else {
            return
        }
        if self.holds.isEmpty {
            let release = self.release
            self.release = nil
            release?()
        }
    }

    /// Back in the foreground: other code writes `isIdleTimerDisabled` directly (Telegram's share sheet, chat
    /// imports, LegacyUI), so the default hold sets it again while held. A host hold (Relay's counted extension) is
    /// left to the host.
    public func reassert() {
        if !self.holds.isEmpty, self.systemHold == nil, !UIApplication.shared.isIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    public var isHeld: Bool {
        return !self.holds.isEmpty
    }

    /// For the DEBUG state.
    public var debugState: [String: Any] {
        return [
            "held": !self.holds.isEmpty,
            "holds": self.holds.values.map { "\($0.reason) \(Int(Date().timeIntervalSince($0.since)))s" },
            "idleTimerDisabled": UIApplication.shared.isIdleTimerDisabled
        ]
    }

    @MainActor
    public final class Token {
        private weak var owner: AgentKeepAwake?
        private let id: Int
        private var released = false

        fileprivate init(owner: AgentKeepAwake, id: Int) {
            self.owner = owner
            self.id = id
        }

        public func release() {
            guard !self.released else { return }
            self.released = true
            self.owner?.end(self.id)
        }

        deinit {
            // A token dropped without release still releases (on the main actor, where holds live).
            if !self.released, let owner = self.owner {
                let id = self.id
                Task { @MainActor in
                    owner.end(id)
                }
            }
        }
    }
}
