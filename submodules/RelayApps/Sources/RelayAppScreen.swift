import Foundation
import UIKit
import WebKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import PresentationDataUtils
import MattermostSync
import RelayAgentBrowser
import ComponentFlow
import GlassBackgroundComponent
import UIKitRuntimeUtils

/// A bot app, full screen (docs/relay-agent-browser.md, "Bot apps"): the web view and a small capsule in the
/// corner (⋯: ask the bot, reload, reset data, delete; ✕: close). A new head from the bot reloads it within about a
/// second (bursts of pushes coalesce), keeping the scroll position; new data reaches the page as a `relay:data`
/// event. The agent's browser tools act on it like on the browser (`AgentPageHost`).
public final class RelayAppScreen: ViewController, AgentPageHost {
    private let context: AccountContext
    public let appId: String
    private let manager: RelayAppsManager
    let page: RelayAppPage
    private var presentationData: PresentationData
    private let capsule = RelayAppCapsule()
    private var reloadWork: DispatchWorkItem?
    private var dataWork: DispatchWorkItem?
    private var observer: Int?
    /// When the latest head change reached the screen, for the load report's timing.
    private(set) var headChangedAt: Date?
    /// Set before the push: the screen morphs out of a tile of the Apps tab and back into it (RelayAppMorph).
    public var morph: RelayAppMorph?
    /// The app and its capsule: what the morph scales and masks.
    private let contentContainer = UIView()
    private let morphMask = UIView()
    private var morphDim: UIView?
    private var morphGlass: GlassBackgroundView?
    private var morphSourceView: UIView?
    private var morphAnimator: UIViewPropertyAnimator?
    private var morphState: MorphState = .none
    /// The app was not loaded when the morph started: it fades in at its first load.
    private var revealOnLoad = false
    private var validLayout: ContainerViewLayout?
    private var prewarmHolder: UIView?
    private var closeNotified = false

    private enum MorphState {
        case none
        case pending
        case waiting
        case opening
        case open
        case closing
    }

    public init(context: AccountContext, appId: String, path: String? = nil) {
        self.context = context
        self.appId = appId
        self.manager = RelayAppsManager.manager(accountId: context.account.id)
        self.page = RelayAppPage(manager: self.manager, appId: appId, purpose: .show)
        self.page.startPath = path
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style
        self.page.openExternal = { url in
            UIApplication.shared.open(url)
        }
        self.page.onLoad = { [weak self] _ in
            guard let self else { return }
            self.morph?.mark("first_load")
            if self.revealOnLoad {
                self.revealOnLoad = false
                UIView.animate(withDuration: 0.2 * RelayAppMorph.slowFactor) {
                    self.contentContainer.alpha = 1.0
                    self.morphSourceView?.alpha = 0.0
                }
            }
            self.manager.markSeen(self.appId)
            self.capsule.update(app: self.manager.app(self.appId), version: self.page.pinned?.version)
        }
        self.observer = self.manager.addObserver { [weak self] in
            guard let self else { return }
            self.capsule.update(app: self.manager.app(self.appId), version: self.page.pinned?.version)
        }
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        let manager = self.manager
        let observer = self.observer
        let appId = self.appId
        // A screen only prewarmed (touch-down, then a scroll) was never shown: nothing to refresh.
        let notified = self.closeNotified || !self.isViewLoaded
        let holder = self.prewarmHolder
        Queue.mainQueue().async {
            MainActor.assumeIsolated {
                holder?.removeFromSuperview()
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

    /// Starts loading the app off screen before the push (touch-down on its tile), so the morph usually starts on a
    /// loaded page. `host`: a view in the window (WebKit throttles pages outside one).
    public func prewarm(in host: UIView) {
        guard !self.page.loadRequested, !self.isViewLoaded else {
            return
        }
        let holder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
        holder.clipsToBounds = true
        holder.alpha = 0.01
        holder.isUserInteractionEnabled = false
        holder.accessibilityElementsHidden = true
        host.insertSubview(holder, at: 0)
        self.page.webView.frame = host.window?.bounds ?? host.bounds
        holder.addSubview(self.page.webView)
        self.prewarmHolder = holder
        self.page.load()
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = self.morph == nil ? self.presentationData.theme.list.plainBackgroundColor : .clear
        self.displayNodeDidLoad()
        // Registered when shown, not when made: a screen prewarmed on touch-down is not an open app (load reports,
        // the agent's app_open, data events).
        self.manager.register(self)
        self.contentContainer.backgroundColor = self.presentationData.theme.list.plainBackgroundColor
        self.view.addSubview(self.contentContainer)
        self.contentContainer.addSubview(self.page.webView)
        self.prewarmHolder?.removeFromSuperview()
        self.prewarmHolder = nil
        self.page.webView.isOpaque = false
        self.page.webView.backgroundColor = self.presentationData.theme.list.plainBackgroundColor
        self.contentContainer.addSubview(self.capsule)
        if self.morph != nil {
            self.morphState = .pending
            // The morph's own edge pan scrubs the way back; the navigation's slide would not match it.
            self.view.disablesInteractiveTransitionGestureRecognizer = true
            let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(self.edgePan(_:)))
            pan.edges = .left
            self.view.addGestureRecognizer(pan)
        }
        self.capsule.onClose = { [weak self] in
            self?.close()
        }
        self.capsule.menuProvider = { [weak self] in
            return self?.makeMenu()
        }
        self.capsule.update(app: self.app, version: nil)
        if !self.page.loadRequested {
            self.page.load()
        }
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.manager.markSeen(self.appId)
        self.manager.onScreenAppearance?(self.appId, true)
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.manager.onScreenAppearance?(self.appId, false)
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.validLayout = layout
        let bounds = CGRect(origin: .zero, size: layout.size)
        if self.morphState == .none || self.morphState == .open {
            self.contentContainer.bounds = bounds
            self.contentContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        transition.updateFrame(view: self.page.webView, frame: bounds)
        let top = max(layout.statusBarHeight ?? 0.0, layout.safeInsets.top)
        let size = self.capsule.preferredSize
        transition.updateFrame(view: self.capsule, frame: CGRect(x: layout.size.width - layout.safeInsets.right - 12.0 - size.width, y: top + 6.0, width: size.width, height: size.height))
        if self.morphState == .pending {
            self.morphState = .waiting
            self.setUpMorph(bounds: bounds)
            Task { @MainActor [weak self] in
                await self?.startMorphWhenReady()
            }
        }
    }

    // MARK: Morph (RelayAppMorph)

    private var screenCornerRadius: CGFloat {
        return max(0.0, self.validLayout?.deviceMetrics.screenCornerRadius ?? 0.0)
    }

    private var isDark: Bool {
        return self.presentationData.theme.overallDarkAppearance
    }

    /// The first frame: the tab behind, the glass and the app (full size, scaled into the tile's rect and masked to
    /// it), with the tile's picture over it.
    private func setUpMorph(bounds: CGRect) {
        guard let morph = self.morph else {
            return
        }
        let source = morph.source
        self.addMorphBackdrop(bounds: bounds, dim: 0.0)
        if source.glass {
            let glass = GlassBackgroundView(frame: source.rect)
            glass.isUserInteractionEnabled = false
            glass.update(size: source.rect.size, cornerRadius: source.cornerRadius, isDark: self.isDark, tintColor: .init(kind: .panel), transition: .immediate)
            self.view.insertSubview(glass, belowSubview: self.contentContainer)
            self.morphGlass = glass
        }
        self.placeContainer(in: source.rect, cornerRadius: source.cornerRadius, bounds: bounds)
        self.contentContainer.mask = self.morphMask
        self.contentContainer.alpha = 0.0
        if let content = source.content {
            content.frame = source.rect
            content.isUserInteractionEnabled = false
            self.view.addSubview(content)
            self.morphSourceView = content
        }
    }

    private func addMorphBackdrop(bounds: CGRect, dim: CGFloat) {
        if let backdrop = self.morph?.backdrop {
            backdrop.frame = bounds
            backdrop.isUserInteractionEnabled = false
            self.view.insertSubview(backdrop, at: 0)
        }
        let dimView = self.morphDim ?? UIView()
        dimView.frame = bounds
        dimView.isUserInteractionEnabled = false
        dimView.backgroundColor = self.presentationData.theme.list.plainBackgroundColor
        dimView.alpha = dim
        self.view.insertSubview(dimView, belowSubview: self.contentContainer)
        self.morphDim = dimView
    }

    /// The app scaled so its width is the tile's, its top-left on the tile's, and the mask cut to the tile.
    private func placeContainer(in rect: CGRect, cornerRadius: CGFloat, bounds: CGRect) {
        let scale = max(0.01, rect.width / max(1.0, bounds.width))
        self.contentContainer.bounds = bounds
        self.contentContainer.transform = CGAffineTransform(scaleX: scale, y: scale)
        self.contentContainer.center = CGPoint(x: rect.minX + bounds.width * scale / 2.0, y: rect.minY + bounds.height * scale / 2.0)
        self.morphMask.backgroundColor = .black
        self.morphMask.layer.cornerCurve = .continuous
        self.morphMask.frame = CGRect(x: 0.0, y: 0.0, width: bounds.width, height: rect.height / scale)
        self.morphMask.layer.cornerRadius = cornerRadius / scale
    }

    private func placeContainerFull(bounds: CGRect) {
        self.contentContainer.transform = .identity
        self.contentContainer.bounds = bounds
        self.contentContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
        self.morphMask.frame = bounds
        self.morphMask.layer.cornerRadius = self.screenCornerRadius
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
        while self.page.lastLoad == nil, Date().timeIntervalSince(started) < RelayAppMorph.readyGate {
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
        let ready = self.page.lastLoad != nil
        self.revealOnLoad = !ready
        let bounds = self.view.bounds
        let radius = self.screenCornerRadius
        let sourceRect = morph.source.rect
        let animator = UIViewPropertyAnimator(duration: RelayAppMorph.duration * RelayAppMorph.slowFactor, timingParameters: RelayAppMorph.timing())
        animator.addAnimations {
            self.placeContainerFull(bounds: bounds)
            self.morphDim?.alpha = 1.0
            if let glass = self.morphGlass {
                glass.frame = bounds
                glass.update(size: bounds.size, cornerRadius: radius, isDark: self.isDark, tintColor: .init(kind: .panel), transition: .immediate)
            }
            self.morphSourceView?.frame = RelayAppScreen.fullWidthRect(for: sourceRect, bounds: bounds)
            if ready {
                UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.35) {
                        self.contentContainer.alpha = 1.0
                        self.morphSourceView?.alpha = 0.0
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

    private func finishOpen() {
        self.morphAnimator = nil
        self.morphState = .open
        self.removeMorphLayers()
        if !self.revealOnLoad {
            self.contentContainer.alpha = 1.0
        }
        self.contentContainer.mask = nil
        self.placeContainerFull(bounds: self.view.bounds)
        self.displayNode.backgroundColor = self.presentationData.theme.list.plainBackgroundColor
        self.morph?.mark("open_done")
        if let morph = self.morph {
            RelayAppMorph.lastMarks = morph.marks
        }
    }

    private func removeMorphLayers() {
        self.morph?.backdrop?.removeFromSuperview()
        self.morphDim?.removeFromSuperview()
        self.morphGlass?.removeFromSuperview()
        self.morphGlass = nil
        self.morphSourceView?.removeFromSuperview()
        self.morphSourceView = nil
    }

    /// The way back into the tile (its rect now), or a scale-down toward the centre when the tile is gone. Paused for
    /// the edge pan, which scrubs it.
    private func makeCloseAnimator() -> UIViewPropertyAnimator? {
        guard let morph = self.morph, self.morphState == .open, self.isViewLoaded else {
            return nil
        }
        self.morphState = .closing
        morph.mark("close_start")
        let bounds = self.view.bounds
        let target = morph.target()
        self.displayNode.backgroundColor = .clear
        self.addMorphBackdrop(bounds: bounds, dim: 1.0)
        self.placeContainerFull(bounds: bounds)
        self.contentContainer.mask = self.morphMask
        self.contentContainer.alpha = 1.0
        if let target, target.glass {
            let glass = GlassBackgroundView(frame: bounds)
            glass.isUserInteractionEnabled = false
            glass.update(size: bounds.size, cornerRadius: self.screenCornerRadius, isDark: self.isDark, tintColor: .init(kind: .panel), transition: .immediate)
            self.view.insertSubview(glass, belowSubview: self.contentContainer)
            self.morphGlass = glass
        }
        if let target, let content = target.content {
            content.frame = RelayAppScreen.fullWidthRect(for: target.rect, bounds: bounds)
            content.alpha = 0.0
            content.isUserInteractionEnabled = false
            self.view.addSubview(content)
            self.morphSourceView = content
        }
        self.view.endEditing(true)
        let animator = UIViewPropertyAnimator(duration: RelayAppMorph.duration * RelayAppMorph.slowFactor, timingParameters: RelayAppMorph.timing())
        animator.addAnimations {
            self.morphDim?.alpha = 0.0
            if let target {
                self.placeContainer(in: target.rect, cornerRadius: target.cornerRadius, bounds: bounds)
                if let glass = self.morphGlass {
                    glass.frame = target.rect
                    glass.update(size: target.rect.size, cornerRadius: target.cornerRadius, isDark: self.isDark, tintColor: .init(kind: .panel), transition: .immediate)
                }
                self.morphSourceView?.frame = target.rect
                UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.65, relativeDuration: 0.35) {
                        self.contentContainer.alpha = 0.0
                        self.morphSourceView?.alpha = 1.0
                    }
                }
            } else {
                let scale: CGFloat = 0.85
                self.contentContainer.transform = CGAffineTransform(scaleX: scale, y: scale)
                self.morphMask.layer.cornerRadius = max(self.screenCornerRadius, 24.0) / scale
                UIView.animateKeyframes(withDuration: 0.0, delay: 0.0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.3, relativeDuration: 0.7) {
                        self.contentContainer.alpha = 0.0
                    }
                }
            }
        }
        animator.addCompletion { [weak self] position in
            guard let self else { return }
            self.morphAnimator = nil
            if position == .end {
                self.morph?.mark("close_done")
                if let morph = self.morph {
                    RelayAppMorph.lastMarks = morph.marks
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + RelayAppMorph.closeLinger * RelayAppMorph.slowFactor) {
                    self.finishClose(animated: false)
                }
            } else {
                // The edge pan went back: the app stays.
                self.morphState = .open
                self.removeMorphLayers()
                self.contentContainer.mask = nil
                self.contentContainer.alpha = 1.0
                self.placeContainerFull(bounds: self.view.bounds)
                self.displayNode.backgroundColor = self.presentationData.theme.list.plainBackgroundColor
            }
        }
        self.morphAnimator = animator
        return animator
    }

    @objc private func edgePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        let width = max(1.0, self.view.bounds.width)
        let x = recognizer.translation(in: self.view).x
        switch recognizer.state {
        case .began:
            if let animator = self.makeCloseAnimator() {
                animator.pauseAnimation()
            }
        case .changed:
            self.morphAnimator?.fractionComplete = max(0.0, min(1.0, x / width))
        case .ended, .cancelled, .failed:
            guard let animator = self.morphAnimator else { return }
            let velocity = recognizer.velocity(in: self.view).x
            let fraction = animator.fractionComplete
            let finish = recognizer.state == .ended && (velocity > 400.0 || (fraction > 0.35 && velocity > -200.0))
            animator.isReversed = !finish
            animator.continueAnimation(withTimingParameters: nil, durationFactor: max(0.2, finish ? 1.0 - fraction : fraction))
        default:
            break
        }
    }

    /// DEBUG: the morph's state and marks.
    public var morphDebugState: [String: Any] {
        return ["state": "\(self.morphState)", "marks": self.morph?.marks ?? [:], "hasMorph": self.morph != nil]
    }

    // MARK: Changes from the manager

    /// A new head: reload shortly (pushes in a burst reload once).
    func headDidChange() {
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

    func dataDidChange() {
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
    func resetStorageInPlace() async {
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
            title += " · data \(relayAppAge(sinceMs: updated))"
        }
        return UIMenu(title: title, children: [
            UIAction(title: "Ask \(botName)", image: UIImage(systemName: "bubble.left")) { [weak self] _ in
                self?.askBot()
            },
            UIAction(title: "Reload", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.page.reloadToHead()
            },
            UIAction(title: "Reset Data", image: UIImage(systemName: "eraser")) { [weak self] _ in
                self?.confirmReset()
            },
            UIAction(title: "Delete App", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.confirmDelete()
            }
        ])
    }

    private func askBot() {
        guard let app = self.app, let navigationController = self.navigationController as? NavigationController else {
            return
        }
        RelayAppsNavigation.openChat(context: self.context, app: app, navigationController: navigationController)
    }

    private func confirmReset() {
        let name = self.app?.name ?? self.appId
        RelayAppsNavigation.confirm(context: self.context, on: self, title: "Reset \(name)?", message: "Clears what the app saved on this device (its local storage and databases). The app itself stays.", action: "Reset Data") { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.manager.resetStorage(self.appId)
            }
        }
    }

    private func confirmDelete() {
        let name = self.app?.name ?? self.appId
        RelayAppsNavigation.confirm(context: self.context, on: self, title: "Delete \(name)?", message: "Deletes the app and its versions for you, on every device, and what it saved here.", action: "Delete") { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                if await self.manager.delete(self.appId) {
                    self.close()
                }
            }
        }
    }

    private func close() {
        if self.morph != nil {
            if self.morphState == .open, let animator = self.makeCloseAnimator() {
                animator.startAnimation()
                return
            }
            if self.morphState == .closing {
                return
            }
        }
        self.finishClose(animated: true)
    }

    private func finishClose(animated: Bool) {
        if !self.closeNotified {
            self.closeNotified = true
            self.manager.screenClosed(self.appId)
        }
        if let navigationController = self.navigationController as? NavigationController {
            navigationController.filterController(self, animated: animated)
        } else {
            self.dismiss()
        }
    }

    // MARK: AgentPageHost

    public var agentPageWebView: WKWebView? {
        return self.isViewLoaded ? self.page.webView : nil
    }

    public var agentPageContainerView: UIView {
        return self.view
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

/// The corner capsule: ⋯ (the menu) and ✕.
final class RelayAppCapsule: UIView {
    var onClose: (() -> Void)?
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
        self.moreButton.showsMenuAsPrimaryAction = true
        self.moreButton.accessibilityIdentifier = "relay-app-more"
        self.moreButton.accessibilityLabel = "More"
        self.moreButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.menuProvider?()?.children ?? [])
        }])
        self.closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: configuration), for: .normal)
        self.closeButton.tintColor = .label
        self.closeButton.accessibilityIdentifier = "relay-app-close"
        self.closeButton.accessibilityLabel = "Close"
        self.closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        self.divider.backgroundColor = UIColor(white: 0.5, alpha: 0.35)
        self.addSubview(self.moreButton)
        self.addSubview(self.divider)
        self.addSubview(self.closeButton)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(app: RelayAppSummary?, version: String?) {
        var title = app?.name ?? ""
        if let version {
            title += " \(version)"
        }
        self.moreButton.menu = UIMenu(title: title, children: [UIDeferredMenuElement.uncached { [weak self] completion in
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

/// Opening a bot's chat and confirming destructive actions, shared by the app screen and the Apps tab.
enum RelayAppsNavigation {
    @MainActor
    static func openChat(context: AccountContext, app: RelayAppSummary, navigationController: NavigationController) {
        guard let peerId = MattermostSync.relayCallChannel(accountId: context.account.id, channelId: app.channelId)?.peerId else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
        |> deliverOnMainQueue).startStandalone(next: { peer in
            guard let peer else {
                return
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer)))
        })
    }

    @MainActor
    static func confirm(context: AccountContext, on controller: ViewController, title: String, message: String, action: String, perform: @escaping () -> Void) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let alert = textAlertController(context: context, title: title, text: message, actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: action, action: perform)
        ])
        controller.present(alert, in: .window(.root))
    }
}
