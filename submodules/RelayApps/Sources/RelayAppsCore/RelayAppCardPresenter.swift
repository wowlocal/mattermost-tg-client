import Foundation
import UIKit

/// The expand-in-place card outside the Apps tab (docs/relay-nav-activity-hub.md §4.2): the same `RelayAppCardView`
/// the tab's grid uses, hosted over any view (Relay: the chat controller's), growing out of a source view (the
/// composer's Apps pill) and collapsing back into it. ⤢ (or a swipe up) hands the app view to `presentFullScreen`
/// (Relay pushes `RelayAppScreen` with it, no reload). One card at a time across the app.
@MainActor
public final class RelayAppCardPresenter {
    /// The card that is up over a chat, if any.
    public private(set) static weak var current: RelayAppCardPresenter?

    public let appId: String
    private let manager: RelayAppsManager
    private let theme: RelayAppsTheme
    private weak var sourceView: UIView?
    private let host: RelayAppCardHostView
    private let layoutProvider: @MainActor (_ bounds: CGSize) -> RelayAppsHostLayout
    private let presentFullScreen: @MainActor (RelayAppView) -> Void
    private let uiHost: @MainActor () -> RelayAppsUIHost?
    /// When a link of the app opened: the browser then takes the card's screen out of the window, and it comes back.
    private var linkOpenedAt: CFTimeInterval?
    /// Runs while the link's screen covers the card, and a little after: a swipe back that is cancelled puts the card in
    /// the window and takes it out again.
    private var awayTimer: Foundation.Timer?
    private var card: RelayAppCardView?
    /// Keeps the presenter alive while its card is up (the card holds its owner weakly).
    private var retainedSelf: RelayAppCardPresenter?
    private var sourcePicture = false
    private var sourceCornerRadius: CGFloat?
    private var sourceContent: (@MainActor () -> UIView?)?
    private var dimScale: CGFloat = 1.0
    /// The card went: collapsed into the source, or handed its app to the full screen.
    public var onFinish: (() -> Void)?

    /// Puts a card for `appId` (at `path`) over `container`, growing out of `sourceView`. `layout` gives the
    /// container's bars for its size (`top`: below the navigation bar; `bottom`: the safe area the card rests on).
    /// Nil when it cannot (no such app, no window): the caller opens the app full screen instead.
    @discardableResult
    /// `sourcePicture`: the card grows out of the source's picture with `sourceCornerRadius` (a tile: the Apps drawer),
    /// not only its rect (the composer's pill, whose picture would stretch to the card's width).
    /// `sourceContent`: that picture without corners of its own (the card rounds it with its glass at every frame);
    /// without it, a snapshot of the source view.
    /// `lighterDim`: over something that already dims the screen (the Apps drawer): a lighter dim over a blur.
    public static func present(manager: RelayAppsManager, appId: String, path: String? = nil, theme: RelayAppsTheme, container: UIView, sourceView: UIView?, sourcePicture: Bool = false, sourceCornerRadius: CGFloat? = nil, sourceContent: (@MainActor () -> UIView?)? = nil, lighterDim: Bool = false, layout: @escaping @MainActor (_ size: CGSize) -> RelayAppsHostLayout, uiHost: @escaping @MainActor () -> RelayAppsUIHost?, presentFullScreen: @escaping @MainActor (RelayAppView) -> Void) -> RelayAppCardPresenter? {
        guard manager.app(appId) != nil, manager.hasPage(appId), container.window != nil else {
            return nil
        }
        self.current?.collapseNow()
        // One view of the app: its card up in the Apps tab collapses first (docs/relay-nav-activity-hub.md §4.2).
        RelayAppsGridView.collapseCard(manager: manager, appId: appId)
        let presenter = RelayAppCardPresenter(manager: manager, appId: appId, theme: theme, container: container, sourceView: sourceView, layout: layout, uiHost: uiHost, presentFullScreen: presentFullScreen)
        presenter.sourcePicture = sourcePicture
        presenter.sourceCornerRadius = sourceCornerRadius
        presenter.sourceContent = sourceContent
        presenter.dimScale = lighterDim ? 0.55 : 1.0
        guard presenter.begin(path: path) else {
            return nil
        }
        self.current = presenter
        RelayAppsRecents.recents(for: manager).noteApp(appId)
        return presenter
    }

    private init(manager: RelayAppsManager, appId: String, theme: RelayAppsTheme, container: UIView, sourceView: UIView?, layout: @escaping @MainActor (CGSize) -> RelayAppsHostLayout, uiHost: @escaping @MainActor () -> RelayAppsUIHost?, presentFullScreen: @escaping @MainActor (RelayAppView) -> Void) {
        self.manager = manager
        self.appId = appId
        self.theme = theme
        self.sourceView = sourceView
        self.layoutProvider = layout
        self.presentFullScreen = presentFullScreen
        self.uiHost = uiHost
        self.host = RelayAppCardHostView(frame: container.bounds)
        self.host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(self.host)
    }

    private func begin(path: String?) -> Bool {
        guard let window = self.host.window else {
            self.host.removeFromSuperview()
            return false
        }
        let layout = self.layoutProvider(self.host.bounds.size)
        let cardHeight = self.manager.layout.manifests[self.appId]?.cardHeight
        let sideInset = RelayAppsGridMetrics.gutter
        let appView = RelayAppView(manager: self.manager, appId: self.appId, path: path, theme: self.theme)
        let rest = RelayAppCardGeometry.restRect(bounds: CGRect(origin: .zero, size: layout.size), top: layout.top, bottom: layout.bottom, sideInset: sideInset, cardHeight: cardHeight)
        appView.prewarm(in: window, size: rest.size)
        let item = RelayAppsGridItem.app(self.appId)
        let card = RelayAppCardView(appView: appView, item: item, source: self.source(), cardHeight: cardHeight, sideInset: sideInset, canGoFullScreen: true, owner: self)
        card.dimScale = self.dimScale
        card.blursUnder = self.dimScale < 1.0
        self.host.addSubview(card)
        self.card = card
        self.retainedSelf = self
        self.host.onLayout = { [weak self] in
            guard let self, let card = self.card else { return }
            card.update(layout: self.layoutProvider(self.host.bounds.size))
        }
        // The chat went away (popped, its tab switched, the app closed it): the card goes with it, or the presenter,
        // the card and its web view stayed alive and `current` still said up.
        self.host.onLeftWindow = { [weak self] in
            // After the hierarchy change that took it out, and only if it did not come straight back.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.host.window == nil else { return }
                    if self.awayTimer != nil {
                        // Still under the link's screen: the swipe back was cancelled.
                    } else if let openedAt = self.linkOpenedAt, CACurrentMediaTime() - openedAt < 15.0 {
                        self.waitUnderTheLink()
                    } else {
                        self.collapseNow()
                    }
                }
            }
        }
        card.begin(layout: layout)
        return true
    }

    /// The source view's rect and picture now (window coordinates); a small rect at the bottom centre without one.
    private func source() -> RelayAppMorph.Source {
        if let sourceView = self.sourceView, sourceView.window != nil {
            let rect = sourceView.convert(sourceView.bounds, to: nil)
            // No picture: the card scales its picture to the card's width, which stretched the pill for a frame. The glass
            // grows out of the pill's rect alone.
            let radius = self.sourceCornerRadius ?? min(rect.width, rect.height) / 2.0
            return RelayAppMorph.Source(rect: rect, content: self.sourcePicture ? (self.sourceContent.map { $0() } ?? sourceView.snapshotView(afterScreenUpdates: false)) : nil, cornerRadius: radius, glass: true)
        }
        let bounds = self.host.convert(self.host.bounds, to: nil)
        return RelayAppMorph.Source(rect: CGRect(x: bounds.midX - 30.0, y: bounds.maxY - 80.0, width: 60.0, height: 40.0), content: nil, cornerRadius: 20.0, glass: true)
    }

    public var isUp: Bool {
        return self.card != nil
    }

    /// Back into the source (tap outside, ✕, a swipe down do the same).
    public func collapse() {
        self.card?.collapse()
    }

    /// At once, without animation (the chat went away).
    public func collapseNow() {
        self.card?.collapseNow()
    }

    /// ⤢: the app full screen.
    @discardableResult
    public func goFullScreen() -> Bool {
        return self.card?.goFullScreen() ?? false
    }

    /// The link's screen covers the card: it waits there. The screen under it may go for good meanwhile (popped, its
    /// drawer closed): then the card goes too.
    private func waitUnderTheLink() {
        self.linkOpenedAt = nil
        self.awayTimer?.invalidate()
        var secondsBack = 0
        let timer = Foundation.Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.host.window != nil {
                    secondsBack += 1
                    if secondsBack >= 5 {
                        self.stopWaiting()
                    }
                    return
                }
                secondsBack = 0
                if self.host.superview?.superview == nil && self.host.superview?.next == nil {
                    self.collapseNow()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.awayTimer = timer
    }

    private func stopWaiting() {
        self.awayTimer?.invalidate()
        self.awayTimer = nil
    }

    private func finished() {
        self.stopWaiting()
        self.card = nil
        self.host.onLayout = nil
        self.host.onLeftWindow = nil
        self.host.removeFromSuperview()
        if RelayAppCardPresenter.current === self {
            RelayAppCardPresenter.current = nil
        }
        self.onFinish?()
        self.retainedSelf = nil
    }

    #if DEBUG
    public func debugState() -> [String: Any] {
        var state: [String: Any] = ["app": self.appId, "up": self.card != nil]
        if let card = self.card {
            state["state"] = card.state.rawValue
            state["marks"] = card.marks
            state["pageLoadMs"] = card.appView.debugLastLoadMs ?? NSNull()
            state["load"] = card.appView.debugLoadTimes(since: card.tappedAt)
            state["page"] = card.appView.debugPageGeometry
            if let window = card.window {
                let rest = card.convert(card.restRect, to: window)
                state["frame"] = [rest.minX, rest.minY, rest.width, rest.height].map { Double($0) }
            }
        }
        return state
    }
    #endif
}

extension RelayAppCardPresenter: RelayAppCardOwner {
    func cardTileTarget(_ item: RelayAppsGridItem) -> RelayAppMorph.Source? {
        guard let sourceView = self.sourceView, sourceView.window != nil else {
            return nil
        }
        return self.source()
    }

    func cardSetTileHidden(_ item: RelayAppsGridItem, _ hidden: Bool) {
        self.sourceView?.alpha = hidden ? 0.0 : 1.0
    }

    func cardDidFinish(_ card: RelayAppCardView) {
        guard card === self.card else { return }
        self.finished()
    }

    func cardPresentFullScreen(_ card: RelayAppCardView, appView: RelayAppView, morph: RelayAppMorph?) {
        self.presentFullScreen(appView)
    }

    func cardTheme() -> RelayAppsTheme {
        return self.theme
    }

    var cardUIHost: RelayAppsUIHost? {
        return self.uiHost()
    }

    func cardWillOpenLink() {
        self.linkOpenedAt = CACurrentMediaTime()
    }
}

/// The card's container over the host view: follows the host's size and tells the presenter (rotation, split view).
private final class RelayAppCardHostView: UIView {
    var onLayout: (() -> Void)?
    var onLeftWindow: (() -> Void)?
    private var lastSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        if self.bounds.size != self.lastSize {
            self.lastSize = self.bounds.size
            self.onLayout?()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if self.window == nil {
            self.onLeftWindow?()
        }
    }

    /// Touches outside the card's views go through to the chat (the card's dim covers the host while it is up).
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view === self ? nil : view
    }
}

extension RelayAppsGridView {
    /// The Apps tabs' grids (normally one per account), for a card opened elsewhere to collapse the tab's card of the
    /// same app first.
    static let instances = NSHashTable<RelayAppsGridView>.weakObjects()

    /// Collapses at once the card of `appId` that `manager`'s Apps tab has up, if any.
    @discardableResult
    static func collapseCard(manager: RelayAppsManager, appId: String) -> Bool {
        var collapsed = false
        for grid in self.instances.allObjects where grid.manager === manager {
            if let card = grid.card, card.appView.appId == appId {
                card.collapseNow()
                collapsed = true
            }
        }
        return collapsed
    }
}
