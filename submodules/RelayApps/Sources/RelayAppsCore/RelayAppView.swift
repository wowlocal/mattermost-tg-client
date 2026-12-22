import Foundation
import UIKit
import WebKit
import RelayAgentBrowser

/// A bot app, full screen (docs/relay-agent-browser.md, "Bot apps"): the web view and a small capsule in the corner
/// (⋯: ask the bot, reload, reset data, delete; ✕: close). A new head from the bot reloads it within about a second
/// (bursts of pushes coalesce), keeping the scroll position; new data reaches the page as a `relay:data` event. It
/// morphs out of its tile on the Apps tab and back into it (`morph`, set before it is shown).
///
/// The view fills its host's view (Relay's `RelayAppScreen`, the Lab's app screen). The host calls `attach()` when its
/// view loads, lays it out (`update(layout:setFrame:)`), forwards its appearance, keeps the tab under the view while
/// it morphs, and removes the screen when asked (`RelayAppViewHost`).
@MainActor
public final class RelayAppView: UIView, RelayAppOpenScreen, AgentPageHost {
    public let appId: String
    public let manager: RelayAppsManager
    let page: RelayAppPage
    public weak var host: RelayAppViewHost?
    public private(set) var theme: RelayAppsTheme
    private let capsule = RelayAppCapsule()
    private var reloadWork: DispatchWorkItem?
    private var dataWork: DispatchWorkItem?
    private var observer: Int?
    /// When the latest head change reached the screen, for the load report's timing.
    private(set) var headChangedAt: Date?
    /// Set before the host shows it: the screen morphs out of a tile of the Apps tab and back into it (RelayAppMorph).
    public var morph: RelayAppMorph?
    /// The app and its capsule: what the morph scales and masks.
    private let contentContainer = UIView()
    private let morphMask = RelayMorphMaskView()
    private var morphDim: UIView?
    private var morphGlass: RelayGlassSurface?
    /// The picture of what covered the tab (the drawer) under the plate (`RelayAppMorph.backdrop`).
    private var morphBackdrop: UIView?
    /// The tile's picture, clipped to the glass's shape (`RelayMorphPicture`).
    private var morphSourceView: RelayMorphPicture?
    private var morphAnimator: UIViewPropertyAnimator?
    /// When the running way back should have ended (`CACurrentMediaTime`); nil while the edge swipe scrubs it.
    private var closeDue: CFTimeInterval?
    /// The edge swipe scrubs the way back it paused (from its `.began` to its end): only that animator is its own, never
    /// the open's or a ✕ close's.
    private var edgePanDrivesClose = false
    private var morphState: MorphState = .none
    /// The tile's rect at the tap, in this view's coordinates (set when the morph is set up).
    private var openRect: CGRect = .zero
    /// Where a running way back lands, in this view's coordinates; nil when the app scales away without a tile.
    private var closeTarget: RelayAppMorph.Source?
    /// The host's view has appeared with this view in it (the view is in the window and laid out from then on).
    private var hasAppeared = false
    /// The app was not loaded when the morph started: it fades in at its first load.
    private var revealOnLoad = false
    private var validLayout: RelayAppsHostLayout?
    private var prewarmHolder: UIView?
    private var closeNotified = false
    /// The host's view loaded with this view in it (Relay: the screen's `isViewLoaded`).
    public private(set) var isAttached = false
    /// In an expanded card on the Apps tab (docs/relay-apps-layout.md): ⤢ goes full screen (nil: not in a card).
    var cardFullScreen: (() -> Void)? {
        didSet {
            self.applyPresentation()
        }
    }
    /// The card hosting this view hears of the page's first load.
    var onCardLoad: (() -> Void)?

    private enum MorphState {
        case none
        /// Attached with a morph; it is set up when the host's view has appeared (`beginMorphIfReady`).
        case pending
        /// Set up on the tile's rect, waiting for the app's first load (the ready gate).
        case waiting
        case opening
        case open
        /// On the way back into the tile (or scaling away), or an open that was closed on its way out and runs back.
        case closing
        /// Handed over: the tile is the tab's again and the screen is going.
        case closed
    }

    public init(manager: RelayAppsManager, appId: String, path: String? = nil, theme: RelayAppsTheme) {
        self.appId = appId
        self.manager = manager
        self.theme = theme
        self.page = RelayAppPage(manager: manager, appId: appId, purpose: .show)
        self.page.startPath = path
        super.init(frame: .zero)
        self.page.openLink = { [weak self] url in
            // The screen's (or the card's) host opens it: Relay's browser unless the link says otherwise.
            RelayAppsLinks.open(url, app: appId, manager: self?.manager, host: self?.host)
        }
        self.page.onLoad = { [weak self] report in
            guard let self else { return }
            if report.failed != nil, !self.page.webView.isLoading {
                // The page did not load (not a navigation another one replaced): an error with Retry, never a blank
                // card or screen.
                self.showLoadError()
                return
            }
            self.hideLoadError()
            self.morph?.mark("first_load")
            self.sendPresentation()
            self.manager.markSeen(self.appId)
            self.capsule.update(app: self.manager.app(self.appId), version: self.page.pinned?.version)
            // The load event comes before WebKit has drawn the page: the tile's picture (the card's, the morph's plate)
            // stays until its first frame is on screen (an empty, black web view showed for ~120 ms in the dark).
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.page.waitForFirstPaint(timeout: 0.6)
                let first = !self.hasPainted
                self.hasPainted = true
                if first {
                    self.morph?.mark("first_paint")
                }
                self.onCardLoad?()
                if self.revealOnLoad, self.morphState == .open {
                    self.revealApp()
                } else if self.revealOnLoad, self.morphState == .opening {
                    // Not inside the growing plate: from 80 % of the growth (`finishOpen` reveals it at the latest).
                    self.revealWhenGrown()
                }
            }
        }
        self.observer = self.manager.addObserver { [weak self] in
            guard let self else { return }
            self.capsule.update(app: self.manager.app(self.appId), version: self.page.pinned?.version)
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        let manager = self.manager
        let observer = self.observer
        let appId = self.appId
        // A screen only prewarmed (touch-down, then a scroll) was never shown: nothing to refresh.
        let attached = self.isAttached
        let notified = self.closeNotified || !attached
        let holder = self.prewarmHolder
        let morph = self.morph
        relayOnMain {
            holder?.removeFromSuperview()
            // However the screen went (the navigation dropped it in the middle of a morph), its tile shows again.
            morph?.setTileHidden(false)
            if let observer {
                manager.removeObserver(observer)
            }
            if !notified {
                manager.screenClosed(appId)
            }
            // The app's kept relay.browse pages go with its last screen.
            if manager.openScreens(appId: appId).isEmpty {
                manager.native.closePages(appId: appId, key: nil)
            }
        }
    }

    public var screenHost: AnyObject? {
        return self.host
    }

    public var app: RelayAppSummary? {
        return self.manager.app(self.appId)
    }

    /// The version the page shows (its load's pinned snapshot).
    public var shownVersion: String? {
        return self.page.pinned?.version
    }

    /// Page loads since the screen opened.
    public var loadCount: Int {
        return self.page.loads
    }

    /// The host's view should not start the navigation's own edge swipe: the morph's edge pan scrubs the way back
    /// (Relay: `disablesInteractiveTransitionGestureRecognizer` on the screen's view).
    public var ownsEdgePan: Bool {
        return self.morph != nil
    }

    /// Starts loading the app off screen before it is shown (touch-down on its tile), so the morph usually starts on
    /// a loaded page. `host`: a view in the window (WebKit throttles pages outside one). `size`: the page's size when
    /// shown (an expanded card's), else the window's.
    public func prewarm(in host: UIView, size: CGSize? = nil) {
        guard !self.page.loadRequested, !self.isAttached else {
            return
        }
        let holder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
        holder.clipsToBounds = true
        holder.alpha = 0.01
        holder.isUserInteractionEnabled = false
        holder.accessibilityElementsHidden = true
        host.insertSubview(holder, at: 0)
        self.page.webView.frame = size.map { CGRect(origin: .zero, size: $0) } ?? host.window?.bounds ?? host.bounds
        holder.addSubview(self.page.webView)
        self.prewarmHolder = holder
        self.page.load()
    }

    /// The host's view loaded with this view in it: the app is open from now on (registered when shown, not when
    /// made: a screen prewarmed on touch-down is not an open app for load reports, the agent's app_open and data
    /// events).
    public func attach() {
        guard !self.isAttached else {
            return
        }
        self.isAttached = true
        self.backgroundColor = self.morph == nil ? self.theme.background : .clear
        self.manager.register(self)
        self.contentContainer.backgroundColor = self.theme.background
        // Relay's Info.plist turns group opacity off (UIViewGroupOpacity NO): a fading app then blended each layer on its
        // own (the page's text ghosting over the tab). It fades as one picture.
        self.contentContainer.layer.allowsGroupOpacity = true
        self.addSubview(self.contentContainer)
        self.contentContainer.addSubview(self.page.webView)
        self.prewarmHolder?.removeFromSuperview()
        self.prewarmHolder = nil
        self.page.webView.isOpaque = false
        self.page.webView.backgroundColor = self.theme.background
        // The page's `prefers-color-scheme` (and the default text colour, `RelayAppPage.colorSchemeScript`) is Relay's.
        self.page.webView.overrideUserInterfaceStyle = self.theme.isDark ? .dark : .light
        self.contentContainer.addSubview(self.capsule)
        if self.morph != nil {
            self.morphState = .pending
            // Nothing of the app shows before the morph is set up: until then the tab shows through.
            self.contentContainer.alpha = 0.0
            let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(self.edgePan(_:)))
            pan.edges = .left
            self.addGestureRecognizer(pan)
        }
        self.capsule.onClose = { [weak self] in
            self?.close()
        }
        self.capsule.onFullScreen = { [weak self] in
            self?.cardFullScreen?()
        }
        self.capsule.menuProvider = { [weak self] in
            return self?.makeMenu()
        }
        self.capsule.update(app: self.app, version: nil)
        if !self.page.loadRequested {
            self.page.load()
        }
    }

    /// The host's view appeared (every time it does). The first time starts the morph of a morphing screen: the
    /// view is in the window now, so the tile's rect can be converted into it.
    public func didAppear() {
        self.manager.markSeen(self.appId)
        self.manager.onScreenAppearance?(self.appId, true)
        self.hasAppeared = true
        self.beginMorphIfReady()
    }

    public func didDisappear() {
        self.manager.onScreenAppearance?(self.appId, false)
    }

    /// Lays the app out in `layout.size` (the view's own bounds; the host sets the view's frame first). The capsule
    /// sits below `layout.top` in the trailing corner.
    public func update(layout: RelayAppsHostLayout, setFrame: RelayFrameSetter) {
        self.validLayout = layout
        let bounds = CGRect(origin: .zero, size: layout.size)
        if self.morphState == .none || self.morphState == .open {
            self.contentContainer.bounds = bounds
            self.contentContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        setFrame(self.page.webView, bounds)
        let size = self.capsule.preferredSize
        setFrame(self.capsule, CGRect(x: layout.size.width - layout.safeInsets.right - 12.0 - size.width, y: layout.top + 6.0, width: size.width, height: size.height))
        self.morphDim?.frame = bounds
        switch self.morphState {
        case .pending:
            self.beginMorphIfReady()
        case .closing:
            self.retargetClose()
        case .none, .waiting, .opening, .open, .closed:
            break
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if self.window == nil {
            self.abandonMorph()
        }
    }

    // MARK: The expanded card (docs/relay-apps-layout.md)

    /// The page drew at least once.
    #if DEBUG
    /// The page's last load: started to finished (the card's wait for it).
    var debugLastLoadMs: Int? {
        return self.page.lastLoad?.durationMs
    }

    /// Since `since` (the tap): when the load was asked for, when WebKit started it, when it finished (ms; nil: not
    /// yet), and whether it failed. A slow first load is told apart: asked late, started late (the web process), or
    /// slow to finish (the page).
    func debugLoadTimes(since: Date) -> [String: Any] {
        let ms: (Date?) -> Any = { date in date.map { Int($0.timeIntervalSince(since) * 1000.0) } ?? NSNull() }
        var out: [String: Any] = ["asked": ms(self.page.loadRequestedAt), "started": ms(self.page.lastLoad?.started), "finished": ms(self.page.lastLoad?.finished), "painted": self.hasPainted]
        if let failed = self.page.lastLoad?.failed {
            out["failed"] = failed
        }
        out["error"] = self.loadErrorView != nil
        return out
    }

    /// The page's scroll geometry (the card's page sat 50 pt low at times).
    var debugPageGeometry: [String: Any] {
        let scroll = self.page.webView.scrollView
        func list(_ i: UIEdgeInsets) -> [Double] { [Double(i.top), Double(i.left), Double(i.bottom), Double(i.right)] }
        return ["contentInset": list(scroll.contentInset), "adjusted": list(scroll.adjustedContentInset), "scrollSafe": list(scroll.safeAreaInsets), "webSafe": list(self.page.webView.safeAreaInsets), "offsetY": Double(scroll.contentOffset.y), "behavior": scroll.contentInsetAdjustmentBehavior.rawValue]
    }
    #endif

    /// The card hides the page until it has drawn (its title row and controls show over the tile's picture meanwhile),
    /// so the page never draws over the picture.
    func setPageVisible(_ visible: Bool) {
        self.page.webView.alpha = visible ? 1.0 : 0.0
    }

    /// The page loaded and drew its first frame (`waitForFirstPaint` after the load).
    private(set) var hasPainted = false

    /// How long an open waits for the page's first load before it shows the error (the tile's picture and a spinner
    /// meanwhile; it fell back to the empty page after 4 s before, a blank card, 2026-12-06).
    static let loadErrorTimeout: TimeInterval = 12.0
    private var loadErrorView: RelayAppLoadErrorView?
    /// The page failed or timed out and the error shows (the card drops its picture then).
    var onLoadError: (() -> Void)?
    /// Retry was tapped: the page loads again (the card waits for it as at the open).
    var onRetryLoad: (() -> Void)?
    /// Loads since Retry was tapped, for the next timeout.
    private var retryGeneration = 0

    /// The error state over the page: the app's name, "Couldn't load", Retry.
    func showLoadError() {
        if let view = self.loadErrorView {
            view.setLoading(false)
            return
        }
        let view = RelayAppLoadErrorView(title: self.app?.name ?? self.appId, theme: self.theme) { [weak self] in
            self?.retryLoad()
        }
        view.frame = self.contentContainer.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.contentContainer.insertSubview(view, belowSubview: self.capsule)
        self.loadErrorView = view
        self.setPageVisible(false)
        if self.revealOnLoad, self.morphState == .open || self.morphState == .opening {
            // The morph's plate goes; the error shows on the app's background.
            self.revealOnLoad = false
            self.removeMorphLayers()
            self.contentContainer.alpha = 1.0
        }
        view.alpha = 0.0
        UIView.animate(withDuration: 0.2) {
            view.alpha = 1.0
        }
        self.onLoadError?()
    }

    private func hideLoadError() {
        guard let view = self.loadErrorView else {
            return
        }
        self.loadErrorView = nil
        self.setPageVisible(true)
        UIView.animate(withDuration: 0.2, animations: {
            view.alpha = 0.0
        }, completion: { _ in
            view.removeFromSuperview()
        })
    }

    private func retryLoad() {
        self.loadErrorView?.setLoading(true)
        self.retryGeneration += 1
        let generation = self.retryGeneration
        self.onRetryLoad?()
        self.page.load()
        DispatchQueue.main.asyncAfter(deadline: .now() + RelayAppView.loadErrorTimeout) { [weak self] in
            guard let self, self.retryGeneration == generation, self.loadErrorView != nil else { return }
            self.showLoadError()
        }
    }

    var hasLoadedOnce: Bool {
        return self.hasPainted
    }

    /// Something in the page has the keyboard focus (a field).
    var isFirstResponderInside: Bool {
        return self.page.webView.findFirstResponderView() != nil
    }

    /// The page's scroll view (the card's swipe down starts only when it rests at the top).
    var cardScrollView: UIScrollView {
        return self.page.webView.scrollView
    }

    /// In the card: no safe area (the card never reaches the display's edges, and a scaled view gets none).
    func holdCardSafeArea(_ hold: Bool) {
        // The page starts under the card's controls' row (its title and the capsule).
        (self.page.webView as? RelayAppWebView)?.heldSafeAreaInsets = hold ? UIEdgeInsets(top: RelayAppCardView.controlsRowHeight, left: 0.0, bottom: 0.0, right: 0.0) : nil
    }

    /// The card's look (the page on the card's glass, ⤢ in the capsule) or the screen's.
    private func applyPresentation() {
        let card = self.cardFullScreen != nil
        self.capsule.setCard(card)
        if self.isAttached, self.morph == nil || self.morphState == .open {
            let background = card ? UIColor.clear : self.theme.background
            self.backgroundColor = background
            self.contentContainer.backgroundColor = background
            self.page.webView.backgroundColor = background
        }
        self.sendPresentation()
    }

    /// Tells the page whether it is in a card (`relay.presentation`, `<html class="relay-card">`, a
    /// `relay:presentation` event): the same page goes full screen later.
    private func sendPresentation() {
        let value = self.cardFullScreen != nil ? "card" : "screen"
        let script = "(function(p){var r=window.relay||{};r.presentation=p;try{document.documentElement.classList.toggle('relay-card',p==='card')}catch(e){};try{window.dispatchEvent(new CustomEvent('relay:presentation',{detail:{presentation:p}}))}catch(e){}})('\(value)')"
        self.page.webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// The card collapsed into its tile: the app is closed (no host left to dismiss).
    func closeFromCard() {
        self.cardFullScreen = nil
        self.onCardLoad = nil
        if !self.closeNotified {
            self.closeNotified = true
            self.manager.screenClosed(self.appId)
        }
        self.removeFromSuperview()
        self.host = nil
    }

    /// The card hands this view (attached, its page loaded) to the full-screen screen, which morphs it out of the
    /// card: as `attach()` sets up a morphing screen, for a view that is attached already. Nil `morph`: no morph (the
    /// tab is off screen); the screen comes with the navigation's own transition.
    func prepareForFullScreen(morph: RelayAppMorph?) {
        self.page.webView.alpha = 1.0
        self.cardFullScreen = nil
        self.onCardLoad = nil
        self.holdCardSafeArea(false)
        self.transform = .identity
        self.alpha = 1.0
        self.morph = morph
        self.contentContainer.backgroundColor = self.theme.background
        self.page.webView.backgroundColor = self.theme.background
        guard morph != nil else {
            self.morphState = .none
            self.backgroundColor = self.theme.background
            self.contentContainer.alpha = 1.0
            return
        }
        self.backgroundColor = .clear
        self.morphState = .pending
        self.hasAppeared = false
        self.contentContainer.alpha = 0.0
        if !(self.gestureRecognizers ?? []).contains(where: { $0 is UIScreenEdgePanGestureRecognizer }) {
            let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(self.edgePan(_:)))
            pan.edges = .left
            self.addGestureRecognizer(pan)
        }
    }

    // MARK: Morph (RelayAppMorph)

    private var isDark: Bool {
        return self.theme.isDark
    }

    private func makeGlass(frame: CGRect, cornerRadius: CGFloat) -> RelayGlassSurface {
        let glass = RelayGlass.make()
        glass.frame = frame
        glass.isUserInteractionEnabled = false
        glass.updateGlass(size: frame.size, cornerRadius: cornerRadius, isDark: self.isDark)
        return glass
    }

    /// Starts a morphing screen's morph once the host's view has appeared and is laid out. The host puts the tab
    /// under this view; without it there is nothing to fly over and the app is simply there.
    private func beginMorphIfReady() {
        guard self.morphState == .pending, self.hasAppeared, self.window != nil, let layout = self.validLayout, let morph = self.morph else {
            return
        }
        guard self.host?.relayAppViewShowUnderlay(self) ?? false else {
            self.morphState = .open
            self.contentContainer.alpha = 1.0
            self.backgroundColor = self.theme.background
            morph.onOpened?()
            morph.onOpened = nil
            return
        }
        self.morphState = .waiting
        self.setUpMorph(morph, bounds: CGRect(origin: .zero, size: layout.size))
        Task { @MainActor [weak self] in
            await self?.startMorphWhenReady()
        }
    }

    /// The first frame: over the live tab, the glass and the app (full size, scaled into the tile's rect and masked
    /// to it) with the tile's picture over them, exactly where the tile is; the tile itself is hidden from this
    /// frame on.
    private func setUpMorph(_ morph: RelayAppMorph, bounds: CGRect) {
        let source = morph.source
        let rect = self.convert(source.rect, from: nil)
        self.openRect = rect
        self.addMorphDim(bounds: bounds, alpha: 0.0)
        if let backdrop = morph.backdrop {
            backdrop.frame = self.convert(morph.backdropRect, from: nil)
            backdrop.isUserInteractionEnabled = false
            backdrop.layer.allowsGroupOpacity = true
            self.insertSubview(backdrop, at: 0)
            self.morphBackdrop = backdrop
            morph.backdrop = nil
        }
        if source.glass {
            let glass = self.makeGlass(frame: rect, cornerRadius: source.cornerRadius)
            self.insertSubview(glass, belowSubview: self.contentContainer)
            self.morphGlass = glass
        }
        self.placeContainer(in: rect, cornerRadius: source.cornerRadius, bounds: bounds)
        self.contentContainer.mask = self.morphMask
        self.contentContainer.alpha = 0.0
        if let content = source.content {
            let picture = RelayMorphPicture(content: content, shape: rect, radius: source.cornerRadius, picture: rect)
            self.addSubview(picture)
            self.morphSourceView = picture
        }
        morph.setTileHidden(true)
        self.holdSafeArea(atRest: false)
        #if DEBUG
        RelayMorphProbe.reset()
        self.recordGeometry("open", rect: rect)
        RelayMorphProbe.start("open", morph: morph, sample: { [weak self] in
            return self?.probeSample() ?? RelayMorphProbe.Sample(phase: "gone", flying: false)
        })
        #endif
    }

    /// The list colour over the tab: it fades in as the app opens and out on the way back.
    private func addMorphDim(bounds: CGRect, alpha: CGFloat) {
        let dimView = self.morphDim ?? UIView()
        dimView.frame = bounds
        dimView.isUserInteractionEnabled = false
        dimView.backgroundColor = self.theme.background
        dimView.alpha = alpha
        self.insertSubview(dimView, belowSubview: self.contentContainer)
        self.morphDim = dimView
    }

    /// The app scaled so its width is the tile's, its top-left on the tile's, and the mask cut to the tile.
    private func placeContainer(in rect: CGRect, cornerRadius: CGFloat, bounds: CGRect) {
        let scale = max(0.01, rect.width / max(1.0, bounds.width))
        self.contentContainer.bounds = bounds
        self.contentContainer.transform = CGAffineTransform(scaleX: scale, y: scale)
        self.contentContainer.center = CGPoint(x: rect.minX + bounds.width * scale / 2.0, y: rect.minY + bounds.height * scale / 2.0)
        let maskSize = CGSize(width: bounds.width, height: rect.height / scale)
        self.morphMask.frame = CGRect(origin: .zero, size: maskSize)
        self.morphMask.update(size: maskSize, topRadius: cornerRadius / scale, bottomRadius: cornerRadius / scale)
        self.morphSourceView?.setShape(rect, radius: cornerRadius)
    }

    /// The app at full size, its mask with the host's corners (the display's, where the view reaches them).
    private func placeContainerFull(bounds: CGRect) {
        self.contentContainer.transform = .identity
        self.contentContainer.bounds = bounds
        self.contentContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
        self.morphMask.frame = bounds
        self.morphMask.update(size: bounds.size, topRadius: self.validLayout?.topCornerRadius ?? 0.0, bottomRadius: self.validLayout?.bottomCornerRadius ?? 0.0)
        self.morphSourceView?.setShape(bounds, radius: self.validLayout?.topCornerRadius ?? 0.0)
    }

    /// The glass behind the app at full size.
    private func placeGlassFull(bounds: CGRect) {
        guard let glass = self.morphGlass else {
            return
        }
        glass.frame = bounds
        glass.updateGlass(size: bounds.size, cornerRadius: max(0.0, self.validLayout?.topCornerRadius ?? 0.0), isDark: self.isDark)
    }

    /// The tile's picture at the app's width, at the top: where it is when the app is full screen.
    private static func fullWidthRect(for rect: CGRect, bounds: CGRect) -> CGRect {
        let scale = bounds.width / max(1.0, rect.width)
        return CGRect(x: 0.0, y: 0.0, width: bounds.width, height: rect.height * scale)
    }

    /// The anti-flicker gate: the morph starts when the app finished its first load, or after 120 ms anyway.
    private func startMorphWhenReady() async {
        guard let morph = self.morph else {
            return
        }
        morph.mark("push")
        let started = Date()
        while !self.hasPainted, Date().timeIntervalSince(started) < morph.waitsForLoad {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard self.morphState == .waiting else {
            return
        }
        self.runOpenMorph()
    }

    private func runOpenMorph() {
        guard let morph = self.morph else {
            return
        }
        self.morphState = .opening
        morph.mark("morph_start")
        RelayHighFrameRate.hold(for: RelayAppMorph.duration * RelayAppMorph.slowFactor + 0.1)
        if let backdrop = self.morphBackdrop {
            // The debug state's proof that the morph carries the drawer's own blur (in its window, as it starts).
            if let blur = backdrop.subviews.compactMap({ $0 as? UIVisualEffectView }).first {
                blur.layoutIfNeeded()
                RelayAppsDrawerBackdrop.lastMorph = RelayAppsDrawerBackdrop.describe(blur)
            }
            // The drawer's picture fades under the growing plate (its sheet as one picture, its blur by its effect).
            let fade = morph.backdropFade
            morph.backdropFade = nil
            UIView.animate(withDuration: 0.15 * RelayAppMorph.slowFactor, delay: 0.0, options: [.curveEaseOut], animations: {
                if let fade {
                    fade()
                } else {
                    backdrop.alpha = 0.0
                }
            }, completion: { [weak self, weak backdrop] _ in
                backdrop?.removeFromSuperview()
                if self?.morphBackdrop === backdrop {
                    self?.morphBackdrop = nil
                }
            })
        }
        let ready = self.hasPainted
        self.revealOnLoad = !ready
        let bounds = self.bounds
        let sourceRect = self.openRect
        let animator = UIViewPropertyAnimator(duration: RelayAppMorph.duration * RelayAppMorph.slowFactor, timingParameters: RelayAppMorph.timing())
        animator.addAnimations {
            self.placeContainerFull(bounds: bounds)
            self.morphDim?.alpha = 1.0
            self.placeGlassFull(bounds: bounds)
            self.morphSourceView?.setPicture(RelayAppView.fullWidthRect(for: sourceRect, bounds: bounds))
            if ready {
                // The page shows only once the plate has (nearly) grown: a crossfade while it grew showed the page's
                // text inside a translucent plate over the tab and the drawer.
                UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                    // The plate goes, then the page comes: never text over text (the page at most 30 % while the
                    // plate is over 30 %).
                    UIView.addKeyframe(withRelativeStartTime: 0.8, relativeDuration: 0.1) {
                        self.morphSourceView?.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.86, relativeDuration: 0.14) {
                        self.contentContainer.alpha = 1.0
                    }
                }
            }
        }
        animator.addCompletion { [weak self] _ in
            self?.finishOpen()
        }
        self.morphAnimator = animator
        animator.startAnimation()
    }

    /// Closed on its way out of the tile (`close`): from wherever it is, everything goes back onto the tile, the
    /// tile's picture over the app again, then the hand-over. The tile is still hidden and the tab still under the
    /// app. Not the open's animator reversed: the app's fade-in at its first load is not part of it, and a card
    /// that landed showing the app instead of the widget was the result.
    private func runBackIntoTile() {
        guard let morph = self.morph, let opening = self.morphAnimator else {
            return
        }
        let fraction = opening.fractionComplete
        // Stops where it is, without its completion.
        opening.stopAnimation(true)
        for view in [self.contentContainer, self.morphSourceView].compactMap({ $0 }) {
            let opacity = CGFloat((view.layer.presentation() ?? view.layer).opacity)
            view.layer.removeAnimation(forKey: "opacity")
            view.alpha = opacity
        }
        self.morphState = .closing
        self.revealOnLoad = false
        morph.mark("close_start")
        let bounds = self.bounds
        let rect = self.openRect
        let radius = morph.source.cornerRadius
        let animator = UIViewPropertyAnimator(duration: RelayAppMorph.duration * RelayAppMorph.slowFactor * Double(max(0.5, min(1.0, fraction))), timingParameters: RelayAppMorph.timing())
        animator.addAnimations {
            self.morphDim?.alpha = 0.0
            self.placeLanding(RelayAppMorph.Source(rect: rect, content: nil, cornerRadius: radius, glass: self.morphGlass != nil), bounds: bounds)
            if self.morphSourceView != nil {
                UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.4) {
                        self.contentContainer.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.3, relativeDuration: 0.4) {
                        self.morphSourceView?.alpha = 1.0
                    }
                }
            }
        }
        animator.addCompletion { [weak self] _ in
            guard let self else { return }
            self.morphAnimator = nil
            self.handOver()
        }
        self.morphAnimator = animator
        self.closeDue = CACurrentMediaTime() + animator.duration + RelayInteractiveAnimator.watchdogMargin
        animator.startAnimation()
    }

    /// The app is open: it covers the tab, so the tile shows again and the host may take the tab away.
    private func finishOpen() {
        self.morphAnimator = nil
        self.morphState = .open
        if self.revealOnLoad, self.hasPainted {
            // It drew during the growth and waited for the plate to grow (`revealWhenGrown`).
            self.morphDim?.removeFromSuperview()
            self.revealApp()
        } else if self.revealOnLoad {
            // The app has not drawn yet: the tile's picture (and the glass behind it) stays on the app's background
            // until it has (`revealApp`), instead of an empty screen. A load that never ends does not keep it.
            self.morphDim?.removeFromSuperview()
            DispatchQueue.main.asyncAfter(deadline: .now() + RelayAppView.loadErrorTimeout) { [weak self] in
                // No load at all by then: the error with Retry (the empty page showed after 4 s before).
                guard let self, self.revealOnLoad, self.morphState == .open, !self.hasPainted else { return }
                self.showLoadError()
            }
        } else if self.revealing {
            // The page's reveal (from 80 % of the growth) is still fading in: it removes the plate when it ends. Cutting
            // it here jumped from the half-faded plate to the page in one frame (a hard cut, seen at 10x; at 1x too
            // whenever the page drew during the growth).
            self.morphDim?.removeFromSuperview()
        } else {
            self.removeMorphLayers()
            self.contentContainer.alpha = 1.0
        }
        self.contentContainer.mask = nil
        self.placeContainerFull(bounds: self.bounds)
        self.releaseSafeArea()
        self.backgroundColor = self.theme.background
        self.morph?.setTileHidden(false)
        self.host?.relayAppViewHideUnderlay(self)
        self.morph?.mark("open_done")
        self.morph?.onOpened?()
        self.morph?.onOpened = nil
        if let morph = self.morph {
            RelayAppMorph.lastMarks = morph.marks
        }
        #if DEBUG
        RelayMorphProbe.end("open", after: 2)
        #endif
    }

    private func removeMorphLayers() {
        self.morphBackdrop?.removeFromSuperview()
        self.morphBackdrop = nil
        self.morphDim?.removeFromSuperview()
        self.morphGlass?.removeFromSuperview()
        self.morphGlass = nil
        self.morphSourceView?.removeFromSuperview()
        self.morphSourceView = nil
    }

    /// The app drew while the plate grows: it fades in once the growth is at 80 % (or when the open finishes).
    private func revealWhenGrown() {
        guard self.revealOnLoad else {
            return
        }
        if self.morphState == .open {
            self.revealApp()
            return
        }
        guard self.morphState == .opening, let animator = self.morphAnimator else {
            return
        }
        if animator.fractionComplete >= 0.8 {
            self.revealApp()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                self?.revealWhenGrown()
            }
        }
    }

    /// The app drew for the first time after its morph started without it: it fades in over the tile's picture.
    /// When the morph is over by then, the picture and the glass were kept only for this and go with the fade.
    /// `revealApp`'s fade runs (`finishOpen` leaves the plate to it).
    private var revealing = false

    private func revealApp() {
        self.revealOnLoad = false
        self.revealing = true
        let picture = self.morphSourceView
        let glass = self.morphGlass
        UIView.animateKeyframes(withDuration: 0.3 * RelayAppMorph.slowFactor, delay: 0.0, options: [], animations: {
            // The plate goes, then the page comes (never text over text).
            UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.45) {
                picture?.alpha = 0.0
            }
            // From the plate under ~25 %: at most one near-blank frame (the page under 30 % while the plate is over).
            UIView.addKeyframe(withRelativeStartTime: 0.34, relativeDuration: 0.5) {
                self.contentContainer.alpha = 1.0
            }
        }, completion: { [weak self] _ in
            guard let self else { return }
            self.revealing = false
            // Still the layers of that open (not of a way back that started meanwhile).
            guard self.morphState == .open, self.morphSourceView === picture, self.morphGlass === glass else { return }
            self.removeMorphLayers()
            self.contentContainer.alpha = 1.0
        })
    }

    /// Keeps the page's safe area at what the web view has at full size, for as long as the app is scaled: UIKit
    /// gives a view under a transformed ancestor none, and the page would lay itself out again (`RelayAppWebView`).
    /// `atRest`: the web view is at full size now, so its own insets are the ones; else (the first frame of the
    /// open, already scaled) they are worked out from the window's and where this view is in it.
    private func holdSafeArea(atRest: Bool) {
        guard let webView = self.page.webView as? RelayAppWebView, let window = self.window else {
            return
        }
        if atRest {
            webView.heldSafeAreaInsets = webView.safeAreaInsets
        } else {
            let frame = self.convert(self.bounds, to: nil)
            let safe = window.safeAreaInsets
            webView.heldSafeAreaInsets = UIEdgeInsets(
                top: max(0.0, safe.top - frame.minY),
                left: max(0.0, safe.left - frame.minX),
                bottom: max(0.0, frame.maxY - (window.bounds.height - safe.bottom)),
                right: max(0.0, frame.maxX - (window.bounds.width - safe.right))
            )
        }
    }

    private func releaseSafeArea() {
        (self.page.webView as? RelayAppWebView)?.heldSafeAreaInsets = nil
    }

    /// The tile now, with its rect in this view's coordinates. The host has the tab under this view (and laid out
    /// for the host's layout as it is now), so the rect is where the tile will be when the app is gone.
    private func landingTarget(_ morph: RelayAppMorph) -> RelayAppMorph.Source? {
        guard self.window != nil, var target = morph.target() else {
            return nil
        }
        target.rect = self.convert(target.rect, from: nil)
        return target
    }

    /// The way back into the tile (its rect now), or a scale-down toward the centre when the tile is gone. Paused for
    /// the edge pan, which scrubs it. Nil when the host cannot put the tab under the app: the screen then goes with
    /// the host's own transition.
    private func makeCloseAnimator() -> UIViewPropertyAnimator? {
        guard let morph = self.morph, self.morphState == .open, self.isAttached, self.window != nil, let host = self.host, host.relayAppViewShowUnderlay(self) else {
            return nil
        }
        self.morphState = .closing
        morph.mark("close_start")
        RelayHighFrameRate.hold(for: RelayAppMorph.duration * RelayAppMorph.slowFactor + 0.6)
        // An app that never drew still has the open's picture over it (`finishOpen`).
        self.revealOnLoad = false
        self.removeMorphLayers()
        self.holdSafeArea(atRest: true)
        let bounds = self.bounds
        let target = self.landingTarget(morph)
        self.closeTarget = target
        self.backgroundColor = .clear
        self.addMorphDim(bounds: bounds, alpha: 1.0)
        self.placeContainerFull(bounds: bounds)
        self.contentContainer.mask = self.morphMask
        self.contentContainer.alpha = 1.0
        if let target, target.glass {
            let glass = self.makeGlass(frame: bounds, cornerRadius: max(0.0, self.validLayout?.topCornerRadius ?? 0.0))
            self.insertSubview(glass, belowSubview: self.contentContainer)
            self.morphGlass = glass
        }
        if let target, let content = target.content {
            let picture = RelayMorphPicture(content: content, shape: bounds, radius: self.validLayout?.topCornerRadius ?? 0.0, picture: RelayAppView.fullWidthRect(for: target.rect, bounds: bounds))
            picture.alpha = 0.0
            self.addSubview(picture)
            self.morphSourceView = picture
        }
        if target != nil {
            // From here to the hand-over the tile's only picture is the one that flies.
            morph.setTileHidden(true)
        }
        #if DEBUG
        self.recordGeometry("close", rect: target?.rect)
        RelayMorphProbe.start("close", morph: morph, sample: { [weak self] in
            return self?.probeSample() ?? RelayMorphProbe.Sample(phase: "gone", flying: false)
        })
        #endif
        // The host's whole view (an agent's bar on it too), as the screen's view did.
        (self.superview ?? self).endEditing(true)
        let animator = UIViewPropertyAnimator(duration: RelayAppMorph.duration * RelayAppMorph.slowFactor, timingParameters: RelayAppMorph.timing())
        animator.addAnimations {
            // The list colour under the page stays until the page is (nearly) gone: the page's text never shows over
            // the tab's rows (it ghosted over the chats for ~5 frames, pass 7).
            UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                UIView.addKeyframe(withRelativeStartTime: 0.33, relativeDuration: 0.67) {
                    self.morphDim?.alpha = 0.0
                }
            }
            if let target {
                self.placeLanding(target, bounds: bounds)
                UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                    // The page dissolves early (under 30 % within the first third), then the tile's picture comes:
                    // never the page's text over the picture's or over the tab.
                    UIView.addKeyframe(withRelativeStartTime: 0.05, relativeDuration: 0.25) {
                        self.contentContainer.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.25, relativeDuration: 0.25) {
                        self.morphSourceView?.alpha = 1.0
                    }
                }
            } else {
                let scale: CGFloat = 0.85
                self.contentContainer.transform = CGAffineTransform(scaleX: scale, y: scale)
                let radius = max(self.validLayout?.topCornerRadius ?? 0.0, 24.0) / scale
                self.morphMask.update(size: bounds.size, topRadius: radius, bottomRadius: radius)
                UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                    // Under 30 % within the first third, over the list colour (above).
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.3) {
                        self.contentContainer.alpha = 0.0
                    }
                }
            }
        }
        animator.addCompletion { [weak self] position in
            guard let self else { return }
            self.morphAnimator = nil
            self.closeTarget = nil
            if position == .end {
                self.handOver()
            } else {
                // The edge pan went back: the app stays.
                self.morphState = .open
                self.removeMorphLayers()
                self.contentContainer.mask = nil
                self.contentContainer.alpha = 1.0
                self.placeContainerFull(bounds: self.bounds)
                self.releaseSafeArea()
                self.backgroundColor = self.theme.background
                self.morph?.setTileHidden(false)
                self.host?.relayAppViewHideUnderlay(self)
                #if DEBUG
                RelayMorphProbe.end("close", after: 2)
                #endif
            }
        }
        self.morphAnimator = animator
        return animator
    }

    /// The app, its glass and the tile's picture on the tile's rect (the end of the way back).
    private func placeLanding(_ target: RelayAppMorph.Source, bounds: CGRect) {
        self.placeContainer(in: target.rect, cornerRadius: target.cornerRadius, bounds: bounds)
        if let glass = self.morphGlass {
            glass.frame = target.rect
            glass.updateGlass(size: target.rect.size, cornerRadius: target.cornerRadius, isDark: self.isDark)
        }
        self.morphSourceView?.setPicture(target.rect)
    }

    /// The host's layout changed on the way back (a rotation, the keyboard going away under a minimized browser):
    /// the tab under the app was laid out again, so the tile is somewhere else and the way back turns to it.
    private func retargetClose() {
        guard let morph = self.morph, let animator = self.morphAnimator, let previous = self.closeTarget, let target = self.landingTarget(morph), target.rect != previous.rect else {
            return
        }
        self.closeTarget = target
        let bounds = self.bounds
        animator.addAnimations {
            self.placeLanding(target, bounds: bounds)
        }
        #if DEBUG
        self.recordGeometry("close", rect: target.rect)
        #endif
    }

    /// The end of the way back. The real tile shows again, and the picture and the screen go, in this one turn of
    /// the run loop: no frame has two tiles or none. The tab is under the app already, so the dismissal (not
    /// animated) moves nothing.
    private func handOver() {
        // Once (a way back finished by its watchdog may still hear from its animator).
        guard self.morphState != .closed else { return }
        #if DEBUG
        self.recordGeometry("landed", rect: self.morphGlass?.frame ?? self.morphSourceView?.frame)
        #endif
        self.morphState = .closed
        if let morph = self.morph {
            morph.mark("close_done")
            RelayAppMorph.lastMarks = morph.marks
        }
        self.removeMorphLayers()
        self.contentContainer.alpha = 0.0
        self.finishClose(animated: false)
    }

    /// The view left the window in the middle of a morph (the navigation dropped the screen, or covered it): nothing
    /// flies any more. The tile shows again at once, and the app is simply open if the screen comes back.
    private func abandonMorph() {
        switch self.morphState {
        case .waiting, .opening, .closing:
            break
        case .none, .pending, .open, .closed:
            return
        }
        let animator = self.morphAnimator
        self.morphAnimator = nil
        self.morphState = .open
        self.edgePanDrivesClose = false
        self.closeTarget = nil
        self.revealOnLoad = false
        animator?.stopAnimation(true)
        self.removeMorphLayers()
        self.contentContainer.mask = nil
        self.contentContainer.alpha = 1.0
        if let layout = self.validLayout {
            self.placeContainerFull(bounds: CGRect(origin: .zero, size: layout.size))
        }
        self.releaseSafeArea()
        self.backgroundColor = self.theme.background
        self.morph?.setTileHidden(false)
        self.host?.relayAppViewHideUnderlay(self)
        self.morph?.onOpened?()
        self.morph?.onOpened = nil
        #if DEBUG
        RelayMorphProbe.end("open", after: 30)
        RelayMorphProbe.end("close", after: 90)
        #endif
    }

    #if DEBUG
    /// Where the morph put things, in the window's coordinates (`RelayAppMorph.lastGeometry`): `rect` is the rect
    /// it used (the tile's at the tap, the landing rect, the glass at the landing), `tile` the tile's rect from the
    /// grid's layout, `grid` the grid view and `appView` this view.
    private func recordGeometry(_ phase: String, rect: CGRect?) {
        func list(_ rect: CGRect) -> [Double] {
            return [rect.minX, rect.minY, rect.width, rect.height].map { (Double($0) * 100.0).rounded() / 100.0 }
        }
        var out: [String: Any] = [:]
        if let window = self.window {
            out["window"] = list(window.bounds)
            out["appView"] = list(self.convert(self.bounds, to: nil))
            if let rect {
                out["rect"] = list(self.convert(rect, to: nil))
            }
        }
        let tile = self.morph?.debugTile?() ?? [:]
        for key in ["rect": "tile", "grid": "grid", "hidden": "tileHidden", "onScreen": "tileOnScreen", "inWindow": "tileInWindow"] {
            if let value = tile[key.key] {
                out[key.value] = value
            }
        }
        if let layout = self.validLayout {
            out["corners"] = [Double(layout.topCornerRadius), Double(layout.bottomCornerRadius)]
        }
        RelayAppMorph.lastGeometry[phase] = out
    }

    /// What the hand-over probe samples on a display frame.
    private func probeSample() -> RelayMorphProbe.Sample {
        guard self.window != nil else {
            return RelayMorphProbe.Sample(phase: "gone", flying: false)
        }
        func opacity(_ view: UIView?) -> Float {
            guard let view, !view.isHidden else { return 0.0 }
            return (view.layer.presentation() ?? view.layer).opacity
        }
        switch self.morphState {
        case .open:
            return RelayMorphProbe.Sample(phase: "open", flying: true)
        case .waiting, .opening, .closing:
            let flying = opacity(self.morphSourceView) > 0.01 || opacity(self.contentContainer) > 0.01 || self.morphGlass != nil
            return RelayMorphProbe.Sample(phase: "\(self.morphState)", flying: flying)
        case .none, .pending, .closed:
            return RelayMorphProbe.Sample(phase: "\(self.morphState)", flying: false)
        }
    }
    #endif

    @objc private func edgePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        let width = max(1.0, self.bounds.width)
        let x = recognizer.translation(in: self).x
        switch recognizer.state {
        case .began:
            if let animator = self.makeCloseAnimator() {
                self.closeDue = nil
                self.edgePanDrivesClose = true
                animator.pauseAnimation()
            } else if self.morphState == .open {
                // No tab to go back into (the host could not put it under the app): the host's own transition.
                self.finishClose(animated: true)
            }
        case .changed:
            guard self.edgePanDrivesClose else { return }
            self.morphAnimator?.fractionComplete = max(0.0, min(1.0, x / width))
        case .ended, .cancelled, .failed:
            guard self.edgePanDrivesClose else { return }
            self.edgePanDrivesClose = false
            guard let animator = self.morphAnimator else { return }
            let velocity = recognizer.velocity(in: self).x
            let fraction = animator.fractionComplete
            let finish = recognizer.state == .ended && (velocity > 400.0 || (fraction > 0.35 && velocity > -200.0))
            let factor = max(0.2, finish ? 1.0 - fraction : fraction)
            self.closeDue = CACurrentMediaTime() + animator.duration * Double(factor) + RelayInteractiveAnimator.watchdogMargin
            // At 0 % back, or at 100 % on (the finger at the screen's edge), a continue never completed: the app sat
            // `.closing`, its ✕ and swipes ignored (apps-hang 2026-12-21). RelayInteractiveAnimator finishes it there.
            RelayInteractiveAnimator.end(animator, finish: finish, durationFactor: factor)
        default:
            break
        }
    }

    /// DEBUG: the morph's state and marks.
    public var morphDebugState: [String: Any] {
        return ["state": "\(self.morphState)", "marks": self.morph?.marks ?? [:], "hasMorph": self.morph != nil, "backdrop": RelayAppsDrawerBackdrop.lastMorph]
    }

    // MARK: Changes from the manager

    /// A new head: reload shortly (pushes in a burst reload once).
    public func headDidChange() {
        self.headChangedAt = Date()
        self.reloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.page.pinned?.version != self.manager.app(self.appId)?.headVersion else {
                    return
                }
                self.manager.note("reload \(self.appId) → \(self.manager.app(self.appId)?.head ?? "")")
                self.page.reloadToHead()
            }
        }
        self.reloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    public func dataDidChange() {
        self.dataWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.page.dispatchDataEvent()
            }
        }
        self.dataWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
        self.capsule.update(app: self.app, version: self.page.pinned?.version)
    }

    /// Reset data with the app open: cleared in the page, then reloaded.
    public func resetStorageInPlace() async {
        let result = await self.page.clearStorageInPage()
        self.manager.note("reset \(self.appId) in page: \(result.map { "\($0)" } ?? "failed")")
        self.page.reloadToHead()
    }

    // MARK: Menu

    private func makeMenu() -> UIMenu {
        let app = self.app
        let botName = app?.botName ?? "the bot"
        var title = app?.name ?? self.appId
        if let version = self.page.pinned?.version {
            title += " · \(version)"
        }
        if let updated = app?.dataUpdatedAt, updated > 0 {
            title += " · " + RelayAppsStrings.current.dataShort(sinceMs: updated)
        }
        return UIMenu(title: title, children: relayBackgroundTabsMenu(self.manager.native.backgroundTabs, appId: self.appId) + relayAppTaskMenu(agent: self.manager.agent, appId: self.appId) + [
            RelayMenus.action(title: RelayAppsStrings.current.ask(botName), image: UIImage(systemName: "bubble.left")) { [weak self] in
                self?.askBot()
            },
            RelayMenus.action(title: RelayAppsStrings.current.reload, image: UIImage(systemName: "arrow.clockwise")) { [weak self] in
                self?.page.reloadToHead()
            },
            RelayMenus.action(title: RelayAppsStrings.current.resetData, image: UIImage(systemName: "eraser")) { [weak self] in
                self?.confirmReset()
            },
            RelayMenus.action(title: RelayAppsStrings.current.deleteApp, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] in
                self?.confirmDelete()
            }
        ])
    }

    private func askBot() {
        guard let app = self.app else {
            return
        }
        self.host?.relayAppsAskBot(app)
    }

    private func confirmReset() {
        let name = self.app?.name ?? self.appId
        self.host?.relayAppsConfirm(title: RelayAppsStrings.current.resetTitle(name), message: RelayAppsStrings.current.resetMessage, action: RelayAppsStrings.current.resetData) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.manager.resetStorage(self.appId)
            }
        }
    }

    private func confirmDelete() {
        let name = self.app?.name ?? self.appId
        self.host?.relayAppsConfirm(title: RelayAppsStrings.current.deleteTitle(name), message: RelayAppsStrings.current.deleteAppMessage, action: RelayAppsStrings.current.delete) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                if await self.manager.delete(self.appId) {
                    self.close()
                }
            }
        }
    }

    /// Closes the screen: the morph back into its tile when it came from one, else the host's own transition.
    public func close() {
        if self.morph != nil {
            switch self.morphState {
            case .open:
                if let animator = self.makeCloseAnimator() {
                    self.closeDue = CACurrentMediaTime() + animator.duration + RelayInteractiveAnimator.watchdogMargin + 0.1
                    // The first frame at full size and opacity: the set-up (the tab laid out under the app) is
                    // committed first, and the animation starts on the next turn (started in the same turn, its first
                    // frame on screen was already ~40 % faded and at 90 % scale).
                    CATransaction.flush()
                    RelayAfterFrames.run(after: 2) {
                        animator.startAnimation()
                    }
                    return
                }
            case .opening:
                if self.morphAnimator != nil {
                    self.runBackIntoTile()
                    return
                }
            case .waiting:
                // Not moving yet: the tile's picture sits on the tile.
                self.handOver()
                return
            case .closing:
                // A way back past its time and not under the finger (its animator never completed): ✕ still closes
                // the app, never one that ignores it.
                guard !self.edgePanDrivesClose, self.closeDue.map({ CACurrentMediaTime() > $0 }) ?? true else {
                    return
                }
                self.manager.note("way back past its time: finished")
                if let animator = self.morphAnimator {
                    RelayInteractiveAnimator.finishNow(animator, at: .end)
                }
                if self.morphState == .closing {
                    self.morphAnimator = nil
                    self.handOver()
                }
                return
            case .closed:
                return
            case .none, .pending:
                break
            }
        }
        self.finishClose(animated: true)
    }

    private func finishClose(animated: Bool) {
        // Whatever the morph was doing (a close in the middle of the way out), the tile shows again.
        self.morph?.setTileHidden(false)
        if !self.closeNotified {
            self.closeNotified = true
            self.manager.screenClosed(self.appId)
        }
        self.host?.relayAppViewDismiss(self, animated: animated)
        #if DEBUG
        RelayMorphProbe.end("open", after: 30)
        RelayMorphProbe.end("close", after: 90)
        #endif
    }

    // MARK: AgentPageHost (Relay's screen answers with its own view as the container; the Lab uses this one)

    public var agentPageWebView: WKWebView? {
        return self.isAttached ? self.page.webView : nil
    }

    public var agentPageContainerView: UIView {
        return self
    }

    public var agentPageApp: (id: String, botUserId: String)? {
        return (self.appId, self.app?.botUserId ?? "")
    }

    public func agentPageConsole() -> [String]? {
        return self.page.console
    }

    public func agentPageClose() {
        self.close()
    }

    // MARK: Load reports (the agent's push)

    /// Waits up to `timeout` for the page to show `version` (reloading it if it shows another), and describes the
    /// load: version, timing, errors and the console tail.
    public func loadReport(version: String, timeout: TimeInterval) async -> [String: Any] {
        let started = Date()
        if self.page.pinned?.version != version || self.page.current != nil {
            if self.page.current == nil, self.manager.app(self.appId)?.headVersion == version, self.reloadWork == nil || self.reloadWork?.isCancelled == true {
                self.headDidChange()
            }
        }
        let report = await self.page.waitForLoad(version: version, timeout: timeout)
        var result: [String: Any] = ["open": true, "app": self.appId]
        guard let report else {
            result["reloaded"] = false
            result["shown_version"] = self.page.pinned?.version ?? ""
            result["detail"] = "the open app did not finish loading \(version) within \(Int(timeout * 1000)) ms"
            result["console"] = Array(self.page.console.suffix(30))
            return result
        }
        result["reloaded"] = true
        result["version"] = report.version
        result["load_ms"] = report.durationMs
        if let changed = self.headChangedAt {
            result["update_to_loaded_ms"] = Int((report.finished ?? Date()).timeIntervalSince(changed) * 1000.0)
        }
        result["waited_ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
        result["errors"] = report.errors
        if let failed = report.failed {
            result["failed"] = failed
        }
        result["console"] = Array(self.page.console.suffix(30))
        result["title"] = self.page.webView.title ?? ""
        return result
    }
}

/// The corner capsule: ⋯ (the menu) and ✕; in an expanded card ⋯ and ⤢ (full screen) in ✕'s place (the card
/// closes with a tap beside it or a swipe down).
final class RelayAppCapsule: UIView {
    var onClose: (() -> Void)?
    var onFullScreen: (() -> Void)?
    private(set) var isCard = false
    var menuProvider: (() -> UIMenu?)?
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let moreButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
    private let divider = UIView()

    let preferredSize = CGSize(width: 88.0, height: 34.0)

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.layer.cornerRadius = 17.0
        self.layer.cornerCurve = .continuous
        self.clipsToBounds = true
        self.layer.borderWidth = 0.5
        self.layer.borderColor = UIColor(white: 0.5, alpha: 0.25).cgColor
        self.addSubview(self.blur)
        let configuration = UIImage.SymbolConfiguration(pointSize: 15.0, weight: .semibold)
        self.moreButton.setImage(UIImage(systemName: "ellipsis", withConfiguration: configuration), for: .normal)
        self.moreButton.tintColor = .label
        // Relay: Telegram's context menu from the button (RelayMenus); the Relay Lab: UIKit's button menu.
        self.moreButton.showsMenuAsPrimaryAction = RelayMenus.present == nil
        self.moreButton.addAction(UIAction { [weak self] _ in
            guard let self, RelayMenus.present != nil else { return }
            RelayMenus.showFromButton(self.moreButton) { [weak self] in
                return self?.menuProvider?()
            }
        }, for: .touchUpInside)
        self.moreButton.accessibilityIdentifier = "relay-app-more"
        self.moreButton.accessibilityLabel = RelayAppsStrings.current.moreLabel
        self.moreButton.menu = RelayMenus.present != nil ? nil : UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.menuProvider?()?.children ?? [])
        }])
        self.closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: configuration), for: .normal)
        self.closeButton.tintColor = .label
        self.closeButton.accessibilityIdentifier = "relay-app-close"
        self.closeButton.accessibilityLabel = RelayAppsStrings.current.close
        self.closeButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.isCard {
                self.onFullScreen?()
            } else {
                self.onClose?()
            }
        }, for: .touchUpInside)
        self.divider.backgroundColor = UIColor(white: 0.5, alpha: 0.35)
        self.addSubview(self.moreButton)
        self.addSubview(self.divider)
        self.addSubview(self.closeButton)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// In a card: ⤢ instead of ✕.
    func setCard(_ card: Bool) {
        guard card != self.isCard else { return }
        self.isCard = card
        let configuration = UIImage.SymbolConfiguration(pointSize: 15.0, weight: .semibold)
        self.closeButton.setImage(UIImage(systemName: card ? "arrow.up.left.and.arrow.down.right" : "xmark", withConfiguration: configuration), for: .normal)
        self.closeButton.accessibilityIdentifier = card ? "relay-app-fullscreen" : "relay-app-close"
        self.closeButton.accessibilityLabel = card ? RelayAppsStrings.current.fullScreen : RelayAppsStrings.current.close
    }

    func update(app: RelayAppSummary?, version: String?) {
        var title = app?.name ?? ""
        if let version {
            title += " \(version)"
        }
        // Relay shows Telegram's menu on the tap: no UIKit menu on a long press either.
        self.moreButton.menu = RelayMenus.present != nil ? nil : UIMenu(title: title, children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.menuProvider?()?.children ?? [])
        }])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.blur.frame = self.bounds
        let half = floor(self.bounds.width / 2.0)
        self.moreButton.frame = CGRect(x: 0.0, y: 0.0, width: half, height: self.bounds.height)
        self.closeButton.frame = CGRect(x: half, y: 0.0, width: self.bounds.width - half, height: self.bounds.height)
        self.divider.frame = CGRect(x: half - 0.25, y: 8.0, width: 0.5, height: self.bounds.height - 16.0)
    }
}

private extension UIView {
    func findFirstResponderView() -> UIView? {
        if self.isFirstResponder {
            return self
        }
        for subview in self.subviews {
            if let found = subview.findFirstResponderView() {
                return found
            }
        }
        return nil
    }
}

/// An app that did not load (failed, or nothing within `RelayAppView.loadErrorTimeout`): its name, "Couldn't load" and
/// Retry, on the app's background; a spinner while a retry loads.
final class RelayAppLoadErrorView: UIView {
    private let titleLabel = UILabel()
    private let messageLabel = UILabel()
    private let button = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retry: () -> Void

    init(title: String, theme: RelayAppsTheme, retry: @escaping () -> Void) {
        self.retry = retry
        super.init(frame: .zero)
        self.accessibilityIdentifier = "relay-app-load-error"
        self.titleLabel.text = title
        self.titleLabel.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.titleLabel.textColor = theme.primaryText
        self.titleLabel.textAlignment = .center
        self.messageLabel.text = RelayAppsStrings.current.couldntLoad
        self.messageLabel.font = .systemFont(ofSize: 15.0)
        self.messageLabel.textColor = theme.secondaryText
        self.messageLabel.textAlignment = .center
        self.button.setTitle(RelayAppsStrings.current.retry, for: .normal)
        self.button.titleLabel?.font = .systemFont(ofSize: 15.0, weight: .semibold)
        self.button.setTitleColor(.white, for: .normal)
        self.button.backgroundColor = theme.accent
        self.button.layer.cornerRadius = 17.0
        self.button.addTarget(self, action: #selector(self.retryTapped), for: .touchUpInside)
        self.spinner.color = theme.secondaryText
        self.spinner.hidesWhenStopped = true
        for view in [self.titleLabel, self.messageLabel, self.button, self.spinner] as [UIView] {
            self.addSubview(view)
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func setLoading(_ loading: Bool) {
        self.button.isHidden = loading
        self.messageLabel.text = loading ? RelayAppsStrings.current.loading : RelayAppsStrings.current.couldntLoad
        if loading {
            self.spinner.startAnimating()
        } else {
            self.spinner.stopAnimating()
        }
        self.setNeedsLayout()
    }

    @objc private func retryTapped() {
        self.retry()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.bounds.width - 48.0
        let title = self.titleLabel.sizeThatFits(CGSize(width: width, height: 60.0))
        let message = self.messageLabel.sizeThatFits(CGSize(width: width, height: 40.0))
        let label = self.button.titleLabel?.sizeThatFits(CGSize(width: width, height: 40.0)) ?? .zero
        let button = CGSize(width: ceil(label.width) + 44.0, height: 34.0)
        let total = title.height + 6.0 + message.height + 18.0 + max(button.height, 34.0)
        var y = floor((self.bounds.height - total) / 2.0)
        self.titleLabel.frame = CGRect(x: 24.0, y: y, width: width, height: title.height)
        y += title.height + 6.0
        self.messageLabel.frame = CGRect(x: 24.0, y: y, width: width, height: message.height)
        y += message.height + 18.0
        self.button.frame = CGRect(x: floor((self.bounds.width - button.width) / 2.0), y: y, width: button.width, height: max(button.height, 34.0))
        self.spinner.center = self.button.center
    }
}
