import Foundation
import UIKit
import RelayAppsCore
import RelayBrowserKit

// The agent's presence while its page runs offscreen (docs/relay-agent-offscreen.md, "The chip, the cards and the
// request card"): a chip over the host's screens (tap: watch the page), question cards that drop from the top, and the
// attention state (a pulsing ring, an edge glow, one haptic) when the bot needs the person. Nothing here blocks: the
// overlay lets every touch outside the chip and the cards through.

/// What the chip shows.
public struct AgentPresenceState: Equatable {
    public var botName: String
    /// The page's host ("github.com"), empty before the page has an address.
    public var site: String
    /// What the agent does now ("Typing in Search…"), or idle text.
    public var activity: String
    /// A command runs (the dot pulses).
    public var working: Bool
    /// The phone is kept awake for the agent.
    public var awake: Bool
    /// The bot needs the person: its message. Nil otherwise.
    public var attention: String?
    /// A question card was put away and waits (a badge on the chip).
    public var pendingQuestion: Bool
    /// The person has the page (Take over).
    public var personHasPage: Bool
    /// The task's key (`<bot>/<task>`), its title (docs/relay-agent-tasks.md), and whether its bot is always allowed
    /// (the menu offers "Stop all of <bot>'s tasks and forget").
    public var key: String = ""
    public var title: String?
    public var forgettable = false
    /// The task's page runs in the cloud browser (docs/relay-cloud-handoff.md): the cloud glyph, "in the cloud", and
    /// the menu's Bring back and Keep on phone.
    public var inCloud = false
    /// Relay's words for the task, in its conversation's language (docs/relay-browser-v2.md, D1).
    public var strings = AgentStrings(.en)

    public init(botName: String, site: String = "", activity: String = "", working: Bool = false, awake: Bool = false, attention: String? = nil, pendingQuestion: Bool = false, personHasPage: Bool = false) {
        self.botName = botName
        self.site = site
        self.activity = activity
        self.working = working
        self.awake = awake
        self.attention = attention
        self.pendingQuestion = pendingQuestion
        self.personHasPage = personHasPage
    }

    /// "Vitalik · flights", or "Vitalik".
    public var label: String {
        if let title = self.title, !title.isEmpty {
            return "\(self.botName) · \(title)"
        }
        return self.botName
    }

    /// The task's state in a word or two (the list, VoiceOver).
    public var stateWord: String {
        if self.attention != nil {
            return self.strings.stateNeedsYou
        }
        if self.personHasPage {
            return self.strings.stateYouHavePage
        }
        if self.inCloud {
            return self.strings.stateInCloud
        }
        return self.working ? self.strings.stateWorking : self.strings.stateIdle
    }

    /// The second line without the site: the request, the state, or the step.
    public var activityLine: String {
        if let attention = self.attention {
            return self.strings.needsYou(attention)
        }
        if self.personHasPage {
            return self.strings.youHaveThePage
        }
        if self.inCloud {
            return self.activity.isEmpty ? self.strings.inCloud : self.activity
        }
        return self.activity.isEmpty ? (self.working ? self.strings.workingEllipsis : (self.awake ? self.strings.thinking : self.strings.idle)) : self.activity
    }

    /// The second line of a row: "github.com · Typing in Search…".
    public var siteLine: String {
        let activity = self.activityLine
        return self.site.isEmpty ? activity : "\(self.site) · \(activity)"
    }

    /// A row's VoiceOver label: "Smoke bot · shop, working on 127.0.0.1. Double-tap to watch."
    public var rowAccessibilityLabel: String {
        return "\(self.label), \(self.stateWord)\(self.site.isEmpty ? "" : " " + self.strings.onSite(self.site))."
    }

    /// One line for the DEBUG state and VoiceOver.
    public var text: String {
        var line = "\(self.label)"
        if !self.site.isEmpty {
            line += self.personHasPage ? self.strings.spokenYouHave(self.site) : (self.inCloud ? self.strings.spokenInCloud(self.site) : self.strings.spokenBrowsing(self.site))
        }
        if let attention = self.attention {
            line += " · " + self.strings.needsYou(attention)
        } else if !self.activity.isEmpty {
            line += " · \(self.activity)"
        }
        if self.awake {
            line += self.strings.spokenKeepingAwake
        }
        if self.pendingQuestion {
            line += self.strings.spokenQuestionWaiting
        }
        return line
    }
}

/// The chip's long-press menu.
public enum AgentPresenceMenuAction {
    case watch
    case takeOver
    case stop
    case stopAndForget
    /// A task in the cloud: its site comes back to the phone.
    case bringBack
    /// Its site stays on the phone from now on (also in Settings › Cloud browser).
    case keepOnPhone
}

extension AgentPresenceState {
    /// The label with the cloud glyph after it while the page is in the cloud.
    public func attributedLabel(_ text: String, font: UIFont, color: UIColor) -> NSAttributedString {
        let string = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        if self.inCloud, let glyph = UIImage(systemName: "cloud.fill", withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))?.withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal) {
            let attachment = NSTextAttachment(image: glyph)
            string.append(NSAttributedString(string: " "))
            string.append(NSAttributedString(attachment: attachment))
        }
        return string
    }

    /// The menu of a task in the cloud: Watch, Bring back to phone, Keep on phone, Stop.
    @MainActor
    public func cloudMenuActions(_ perform: @escaping (AgentPresenceMenuAction) -> Void) -> [UIAction] {
        return [
            RelayMenus.action(title: self.strings.watch, image: UIImage(systemName: "eye")) { perform(.watch) },
            RelayMenus.action(title: self.strings.bringBack, image: UIImage(systemName: "iphone.and.arrow.forward")) { perform(.bringBack) },
            RelayMenus.action(title: "Keep \(self.site.isEmpty ? "This Site" : self.site) on Phone", image: UIImage(systemName: "iphone")) { perform(.keepOnPhone) },
            RelayMenus.action(title: self.strings.stop, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { perform(.stop) }
        ]
    }
}

/// A full-screen layer over the host's content that lets touches through except on the chip and the cards. The host
/// adds it above its screens (Relay: a Telegram overlay controller on the window's root; the Lab: a window of its own)
/// and tells it the safe area and how much of the bottom is taken (tab bar, keyboard).
public final class AgentPresenceOverlay: UIView {
    public let chip = AgentPresenceChip()
    /// The one indicator (docs/relay-browser-v2.md, 3.2) that replaces the chip, its stack and the "more" pill while
    /// `AgentBrowserSession.usesIsland` is on.
    public let island = RelayIslandView()
    /// Where the island goes: the host's top geometry (status height, iPhone Duo's corner blocks, the Dynamic Island).
    /// Nil: worked out from the safe area.
    public var islandGeometry: RelayIslandLayout.Geometry? {
        didSet {
            if oldValue != self.islandGeometry {
                self.setNeedsLayout()
            }
        }
    }
    /// The island is shown (its model's mode is not hidden).
    public private(set) var islandVisible = false
    private let glow = AgentEdgeGlowView()
    private var cards: [AgentPromptCard] = []
    /// Cards waiting for the one shown (one question at a time, docs/relay-agent-tasks.md "Prompts").
    private var queuedCards: [AgentPromptCard] = []
    private var putAway: [AgentPromptCard] = []
    /// The edges of the other tasks behind the chip (two tasks or more).
    private let stackEdges = [UIView(), UIView()]
    private let morePill = AgentMorePill()
    private let toast = UILabel()
    private var toastUntil: Date?
    private let dim = UIControl()
    private var list: AgentTaskListView?
    private var listAnchor: AgentTaskListAnchor = .chip
    /// A row's menu or its tap (`.watch`), by task key.
    public var onRowAction: ((String, AgentPresenceMenuAction) -> Void)?
    /// The list's footer: Stop all.
    public var onStopAll: (() -> Void)?
    /// The list closed by a tap outside it (or escape).
    public var onListDismissed: (() -> Void)?
    /// The "more" pill's tap (while the person watches a task): the list.
    public var onMorePill: (() -> Void)?
    /// Where the pill's top goes (window points): under the watched page's header. Nil: under the status bar.
    public var morePillTop: CGFloat? {
        didSet {
            if oldValue != self.morePillTop {
                self.setNeedsLayout()
            }
        }
    }
    private var safeInsets = UIEdgeInsets.zero
    private var bottomTaken: CGFloat = 0.0
    /// Where the chip rests: its edge and its centre's height as a share of the free height (remembered by the host).
    public private(set) var chipEdgeIsLeading = false
    public private(set) var chipHeightShare: CGFloat = 0.62
    public var onChipMoved: ((Bool, CGFloat) -> Void)?
    /// The chip is shown (false while the person watches the page, or no bot has it).
    public var chipVisible = false {
        didSet {
            self.chip.isHidden = !self.chipVisible
            self.setNeedsLayout()
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = .clear
        self.accessibilityIdentifier = "relay-agent-presence"
        self.glow.isUserInteractionEnabled = false
        self.glow.alpha = 0.0
        // Needs you is orange everywhere (the dock, the island, the start page's card); the window's tint made the
        // glow blue (QA B15).
        self.glow.tintColor = RelayIslandView.needColor
        self.addSubview(self.glow)
        for (index, edge) in self.stackEdges.enumerated() {
            // Visibly cards behind the front one: a step darker each, with an outline.
            let light: CGFloat = index == 0 ? 0.86 : 0.78
            let dark: CGFloat = index == 0 ? 0.26 : 0.32
            edge.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: dark, alpha: 1.0) : UIColor(white: light, alpha: 1.0) }
            edge.layer.cornerRadius = 20.0
            edge.layer.cornerCurve = .continuous
            edge.layer.borderWidth = 1.0
            edge.layer.borderColor = UIColor.separator.cgColor
            edge.layer.shadowColor = UIColor.black.cgColor
            edge.layer.shadowOpacity = 0.18
            edge.layer.shadowRadius = 5.0
            edge.isUserInteractionEnabled = false
            edge.isHidden = true
            edge.accessibilityElementsHidden = true
            self.addSubview(edge)
        }
        self.chip.isHidden = true
        self.addSubview(self.chip)
        self.island.isHidden = true
        self.addSubview(self.island)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.panChip(_:)))
        self.chip.addGestureRecognizer(pan)
        self.morePill.isHidden = true
        self.morePill.addAction(UIAction { [weak self] _ in self?.onMorePill?() }, for: .touchUpInside)
        self.addSubview(self.morePill)
        self.toast.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.toast.textColor = .label
        self.toast.textAlignment = .center
        self.toast.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.2, alpha: 0.96) : UIColor(white: 1.0, alpha: 0.97) }
        self.toast.layer.cornerRadius = 15.0
        self.toast.layer.masksToBounds = true
        self.toast.alpha = 0.0
        self.toast.isUserInteractionEnabled = false
        self.toast.accessibilityIdentifier = "relay-agent-toast"
        self.addSubview(self.toast)
        self.dim.backgroundColor = UIColor(white: 0.0, alpha: 0.22)
        self.dim.isHidden = true
        self.dim.accessibilityIdentifier = "relay-agent-task-list-dim"
        self.dim.isAccessibilityElement = false
        self.dim.addAction(UIAction { [weak self] _ in self?.dismissList() }, for: .touchUpInside)
        self.insertSubview(self.dim, belowSubview: self.morePill)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// Only the chip and the cards take touches.
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for view in self.subviews.reversed() where view !== self.glow && !view.isHidden && view.alpha > 0.01 && view.isUserInteractionEnabled {
            let local = self.convert(point, to: view)
            if let hit = view.hitTest(local, with: event) {
                return hit
            }
        }
        return nil
    }

    public func setChipPlace(leading: Bool, heightShare: CGFloat) {
        self.chipEdgeIsLeading = leading
        self.chipHeightShare = min(max(heightShare, 0.0), 1.0)
        self.setNeedsLayout()
    }

    /// The host's geometry: the safe area and the bottom it keeps for itself (tab bar, composer, keyboard).
    public func updateGeometry(safeInsets: UIEdgeInsets, bottomTaken: CGFloat) {
        guard safeInsets != self.safeInsets || bottomTaken != self.bottomTaken else {
            return
        }
        self.safeInsets = safeInsets
        self.bottomTaken = bottomTaken
        self.setNeedsLayout()
    }

    /// Shows the island with `model` (hidden when its mode is), animating between compact and expanded.
    public func updateIsland(_ model: RelayIslandModel, strings: AgentStrings) {
        let visible = model.mode != .hidden
        let modeChanged = model.mode != self.island.model.mode
        let wasVisible = self.islandVisible
        self.islandVisible = visible
        self.island.update(model, strings: strings)
        guard visible else {
            if wasVisible {
                UIView.animate(withDuration: 0.2, animations: { self.island.alpha = 0.0 }, completion: { _ in
                    if !self.islandVisible {
                        self.island.isHidden = true
                    }
                })
            }
            return
        }
        self.island.isHidden = false
        if !wasVisible {
            self.layoutIsland()
            self.island.alpha = 0.0
            self.island.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
            UIView.animate(withDuration: 0.35, delay: 0.0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0.0) {
                self.island.alpha = 1.0
                self.island.transform = .identity
            }
        } else if modeChanged {
            UIView.animate(withDuration: 0.35, delay: 0.0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0.0) {
                self.island.alpha = 1.0
                self.layoutIsland()
                self.island.layoutIfNeeded()
            }
        } else {
            self.island.alpha = 1.0
            self.layoutIsland()
        }
    }

    private var islandRefresh: DispatchWorkItem?

    /// Calls `refresh` once after `seconds` (the last call wins): the island stops spinning when a task's recent
    /// command is long enough ago.
    public func scheduleIslandRefresh(after seconds: TimeInterval, _ refresh: @escaping () -> Void) {
        self.islandRefresh?.cancel()
        let item = DispatchWorkItem(block: refresh)
        self.islandRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// The geometry the island is placed with: the host's, else from the safe area (a Dynamic Island on a portrait
    /// phone whose status area is at least 51 pt).
    public var effectiveIslandGeometry: RelayIslandLayout.Geometry {
        if let geometry = self.islandGeometry {
            return geometry
        }
        let bounds = self.bounds
        return RelayIslandLayout.Geometry(width: bounds.width, statusHeight: self.safeInsets.top, safeLeft: self.safeInsets.left, safeRight: self.safeInsets.right, hasDynamicIsland: self.safeInsets.top >= 51.0 && bounds.width < bounds.height && UIDevice.current.userInterfaceIdiom == .phone)
    }

    private func layoutIsland() {
        guard self.islandVisible, self.island.transform.isIdentity else {
            return
        }
        let geometry = self.effectiveIslandGeometry
        let frame: CGRect
        if self.island.model.mode == .expanded {
            frame = RelayIslandLayout.expandedFrame(geometry)
        } else {
            let widths = self.island.compactContentWidths
            frame = RelayIslandLayout.compactFrame(geometry, leading: widths.leading, trailing: widths.trailing)
        }
        self.island.frame = frame
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.glow.frame = bounds
        self.layoutIsland()
        let size = self.chip.sizeThatFits(CGSize(width: min(bounds.width - 32.0, 300.0), height: 60.0))
        let top = self.safeInsets.top + 60.0
        let bottom = bounds.height - max(self.bottomTaken, self.safeInsets.bottom) - 12.0 - size.height
        let y = top + max(0.0, bottom - top) * self.chipHeightShare
        let x = self.chipEdgeIsLeading ? self.safeInsets.left + 10.0 : bounds.width - self.safeInsets.right - 10.0 - size.width
        if self.chip.dragging == nil {
            self.chip.frame = CGRect(x: x, y: min(y, max(top, bottom)), width: size.width, height: size.height)
        }
        self.layoutStackEdges()
        let pillSize = self.morePill.sizeThatFits(CGSize(width: 200.0, height: 32.0))
        // Below the watched browser's header (its controls stay free), at the trailing side.
        let pillTop = max(self.safeInsets.top + 52.0, self.morePillTop ?? 0.0)
        self.morePill.frame = CGRect(x: bounds.width - self.safeInsets.right - 12.0 - pillSize.width, y: pillTop, width: pillSize.width, height: pillSize.height)
        let toastWidth = min(bounds.width - 32.0, self.toast.sizeThatFits(CGSize(width: 400.0, height: 30.0)).width + 28.0)
        self.toast.frame = CGRect(x: (bounds.width - toastWidth) / 2.0, y: self.safeInsets.top + 8.0, width: toastWidth, height: 30.0)
        self.dim.frame = bounds
        if let list = self.list {
            let width = min(bounds.width - 24.0 - self.safeInsets.left - self.safeInsets.right, 380.0)
            let height = min(list.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height, bounds.height - self.safeInsets.top - max(self.bottomTaken, self.safeInsets.bottom) - 40.0)
            let x = (bounds.width - width) / 2.0
            var y: CGFloat
            switch self.listAnchor {
            case .pill:
                y = self.morePill.frame.maxY + 8.0
            case .chip:
                let anchor = self.chip.isHidden ? CGRect(x: x, y: bounds.midY, width: width, height: 0.0) : self.chip.frame
                y = anchor.midY > bounds.midY ? anchor.minY - 8.0 - height : anchor.maxY + 8.0
            }
            y = max(self.safeInsets.top + 8.0, min(y, bounds.height - max(self.bottomTaken, self.safeInsets.bottom) - 8.0 - height))
            list.frame = CGRect(x: x, y: y, width: width, height: height)
        }
        var cardTop = self.safeInsets.top + 6.0
        for card in self.cards {
            let width = min(bounds.width - 16.0 - self.safeInsets.left - self.safeInsets.right, 440.0)
            let height = card.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            if !card.isSwipingAway {
                card.frame = CGRect(x: (bounds.width - width) / 2.0, y: cardTop, width: width, height: height)
            }
            cardTop += height + 8.0
        }
    }

    @objc private func panChip(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            self.chip.dragging = self.chip.center
        case .changed:
            guard let start = self.chip.dragging else { return }
            let move = pan.translation(in: self)
            self.chip.center = CGPoint(x: start.x + move.x, y: start.y + move.y)
            self.layoutStackEdges()
        default:
            guard self.chip.dragging != nil else { return }
            self.chip.dragging = nil
            let size = self.chip.bounds.size
            let top = self.safeInsets.top + 60.0
            let bottom = self.bounds.height - max(self.bottomTaken, self.safeInsets.bottom) - 12.0 - size.height
            let leading = self.chip.center.x < self.bounds.midX
            let share = max(0.0, min(1.0, (self.chip.frame.minY - top) / max(1.0, bottom - top)))
            self.chipEdgeIsLeading = leading
            self.chipHeightShare = share
            self.onChipMoved?(leading, share)
            UIView.animate(withDuration: 0.25, delay: 0.0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0.0) {
                self.layoutSubviews()
            }
        }
    }

    // MARK: The stack, the list, the pill, the toast (docs/relay-agent-tasks.md, "The chip and the list")

    private func layoutStackEdges() {
        let frame = self.chip.frame
        let shown = !self.chip.isHidden && self.chip.stackCount >= 2
        for (index, edge) in self.stackEdges.enumerated() {
            let depth = CGFloat(index + 1)
            edge.isHidden = !shown || (index == 1 && self.chip.stackCount < 3)
            edge.frame = frame.insetBy(dx: 10.0 * depth, dy: 0.0).offsetBy(dx: 0.0, dy: -8.0 * depth)
            edge.alpha = 1.0
        }
        // Behind the chip.
        for edge in self.stackEdges.reversed() {
            self.insertSubview(edge, belowSubview: self.chip)
        }
    }

    /// Shows the task list (modal: a tap outside only closes it), anchored to the chip or to the "more" pill.
    public func showList(_ rows: [AgentPresenceRow], anchor: AgentTaskListAnchor) {
        let list: AgentTaskListView
        if let existing = self.list {
            list = existing
        } else {
            list = AgentTaskListView()
            list.onRow = { [weak self] key, action in
                self?.onRowAction?(key, action)
            }
            list.onStopAll = { [weak self] in
                self?.onStopAll?()
            }
            list.onEscape = { [weak self] in
                self?.dismissList()
            }
            self.list = list
            self.addSubview(list)
            UIAccessibility.post(notification: .screenChanged, argument: list)
        }
        self.listAnchor = anchor
        list.update(rows)
        self.dim.isHidden = false
        self.bringSubviewToFront(self.dim)
        self.bringSubviewToFront(list)
        self.setNeedsLayout()
        self.layoutIfNeeded()
    }

    public func hideList() {
        guard let list = self.list else {
            return
        }
        self.list = nil
        self.dim.isHidden = true
        UIView.animate(withDuration: 0.15, animations: { list.alpha = 0.0 }, completion: { _ in list.removeFromSuperview() })
    }

    private func dismissList() {
        guard self.list != nil else {
            return
        }
        self.hideList()
        self.onListDismissed?()
    }

    public var isListShown: Bool {
        return self.list != nil
    }

    public func updateRowThumbnail(key: String, image: UIImage) {
        self.list?.setThumbnail(key: key, image: image)
    }

    /// The pill while the person watches a task and others are live ("2 more"; the accent dot when one needs them).
    public func setMorePill(count: Int, accent: Bool, strings: AgentStrings? = nil) {
        self.morePill.isHidden = count <= 0
        self.morePill.update(count: count, accent: accent, strings: strings ?? AgentStrings(AgentBrowserSession.chromeLanguage))
        self.setNeedsLayout()
    }

    public var morePillText: String {
        return self.morePill.isHidden ? "" : (self.morePill.accessibilityLabel ?? "")
    }

    /// A short note at the top ("Closed Vitalik · flights to make room").
    public func showToast(_ text: String, seconds: TimeInterval) {
        self.toast.text = text
        self.toastUntil = Date().addingTimeInterval(seconds)
        self.setNeedsLayout()
        self.layoutIfNeeded()
        UIView.animate(withDuration: 0.2) { self.toast.alpha = 1.0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, let until = self.toastUntil, until <= Date().addingTimeInterval(0.05) else { return }
            self.toastUntil = nil
            UIView.animate(withDuration: 0.3) { self.toast.alpha = 0.0 }
        }
    }

    public var toastShown: Bool {
        return self.toastUntil.map { $0 > Date() } ?? false
    }

    public var listDebugText: String {
        return self.list?.debugText ?? ""
    }

    // MARK: Attention

    /// The bot needs the person: the chip's ring pulses and the screen's edges glow until `attention(false)`. The
    /// haptic is the caller's (once per request).
    public func attention(_ on: Bool) {
        self.chip.attention(on)
        if on {
            self.glow.start()
            UIView.animate(withDuration: 0.4) { self.glow.alpha = 1.0 }
        } else {
            UIView.animate(withDuration: 0.3, animations: { self.glow.alpha = 0.0 }, completion: { _ in
                if self.glow.alpha == 0.0 {
                    self.glow.stop()
                }
            })
        }
    }

    public var attentionShown: Bool {
        return self.glow.alpha > 0.0
    }

    // MARK: Cards

    /// Shows a question card at the top (one at a time; the next waits for this one's answer).
    public func show(_ card: AgentPromptCard) {
        card.onSwipedAway = { [weak self, weak card] in
            guard let self, let card else { return }
            self.cards.removeAll { $0 === card }
            self.putAway.append(card)
            card.removeFromSuperview()
            self.chip.setBadge(!self.putAway.isEmpty)
            self.setNeedsLayout()
            self.showQueuedCard()
            self.onCardsChanged?()
        }
        card.onFinished = { [weak self, weak card] in
            guard let self, let card else { return }
            self.cards.removeAll { $0 === card }
            self.queuedCards.removeAll { $0 === card }
            self.putAway.removeAll { $0 === card }
            self.chip.setBadge(!self.putAway.isEmpty)
            defer {
                self.showQueuedCard()
            }
            UIView.animate(withDuration: 0.25, animations: {
                card.alpha = 0.0
                card.transform = CGAffineTransform(translationX: 0.0, y: -30.0)
            }, completion: { _ in
                card.removeFromSuperview()
            })
            self.setNeedsLayout()
            self.onCardsChanged?()
        }
        if !self.cards.isEmpty {
            // One question at a time: this one waits for the one shown.
            if !self.queuedCards.contains(where: { $0 === card }) {
                self.queuedCards.append(card)
            }
            return
        }
        self.cards.append(card)
        self.addSubview(card)
        self.layoutSubviews()
        card.transform = CGAffineTransform(translationX: 0.0, y: -card.frame.maxY)
        UIView.animate(withDuration: 0.35, delay: 0.0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.0) {
            card.transform = .identity
        }
    }

    private func showQueuedCard() {
        guard self.cards.isEmpty, !self.queuedCards.isEmpty else {
            return
        }
        let next = self.queuedCards.removeFirst()
        if !next.isFinished {
            self.show(next)
        } else {
            self.showQueuedCard()
        }
    }

    /// Cards waiting behind the one shown.
    public var queuedCardCount: Int {
        return self.queuedCards.count
    }

    /// A card was put away or answered: the session shows the chip while a put-away card waits, page or not.
    public var onCardsChanged: (() -> Void)?

    /// A question card the person swiped away waits: the chip brings it back.
    public var hasPutAwayCards: Bool {
        return !self.putAway.isEmpty
    }

    /// Brings put-away cards back (the chip's tap while one waits).
    @discardableResult
    public func restorePutAwayCards() -> Bool {
        guard !self.putAway.isEmpty else {
            return false
        }
        let cards = self.putAway
        self.putAway.removeAll()
        self.chip.setBadge(false)
        for card in cards {
            card.resetSwipe()
            self.show(card)
        }
        return true
    }

    public var visibleCards: [AgentPromptCard] {
        return self.cards
    }

    public var debugText: String {
        var parts: [String] = []
        if !self.chip.isHidden {
            parts.append("chip: \(self.chip.accessibilityLabel ?? "")")
        }
        if self.islandVisible {
            parts.append("island: \(self.island.debugText)")
        }
        for card in self.cards {
            parts.append("card: \(card.debugText)")
        }
        if !self.queuedCards.isEmpty {
            parts.append("queued: \(self.queuedCards.count)")
        }
        if !self.putAway.isEmpty {
            parts.append("put away: \(self.putAway.count)")
        }
        if !self.morePill.isHidden {
            parts.append("more: \(self.morePill.accessibilityLabel ?? "")")
        }
        if let list = self.list {
            parts.append("list: \(list.debugText)")
        }
        if self.toastShown {
            parts.append("toast: \(self.toast.text ?? "")")
        }
        if self.attentionShown {
            parts.append("attention")
        }
        return parts.joined(separator: " | ")
    }
}

/// The chip: a live thumbnail of the page, the bot and the site, what it does, an "Awake" glyph. Tap: watch.
public final class AgentPresenceChip: UIControl {
    public var onTap: (() -> Void)?
    /// The menu's choice, with the key of the task the chip showed when the menu opened (not the front one at the
    /// tap: another task may have come to the front meanwhile).
    public var onMenu: ((AgentPresenceMenuAction, String) -> Void)?
    /// Whether the menu offers Stop and Forget (an always-allowed bot).
    public var forgettable = false
    var dragging: CGPoint?

    private let thumbnail = UIImageView()
    private let dot = UIView()
    private let titleLabel = UILabel()
    private let activityLabel = UILabel()
    private let awakeView = UIImageView(image: UIImage(systemName: "bolt.fill"))
    private let badge = UIView()
    private let countLabel = UILabel()
    private let ring = CAShapeLayer()
    private var presence = AgentPresenceState(botName: "")
    /// The tasks in the stack (front first), two or more: the count and the stack's VoiceOver label.
    private var stack: [AgentPresenceState] = []
    public var stackCount: Int {
        return self.stack.count
    }

    public init() {
        super.init(frame: .zero)
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.16, alpha: 0.96) : UIColor(white: 1.0, alpha: 0.97) }
        self.layer.cornerRadius = 22.0
        self.layer.cornerCurve = .continuous
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.18
        self.layer.shadowRadius = 10.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 3.0)
        self.accessibilityIdentifier = "relay-agent-chip"
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.accessibilityHint = AgentStrings(AgentBrowserSession.chromeLanguage).chipHint

        self.thumbnail.contentMode = .scaleAspectFill
        self.thumbnail.clipsToBounds = true
        self.thumbnail.layer.cornerRadius = 6.0
        self.thumbnail.backgroundColor = .tertiarySystemFill
        self.thumbnail.isUserInteractionEnabled = false
        self.addSubview(self.thumbnail)
        self.dot.layer.cornerRadius = 4.0
        self.dot.isUserInteractionEnabled = false
        self.addSubview(self.dot)
        self.titleLabel.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.titleLabel.textColor = .label
        self.activityLabel.font = .systemFont(ofSize: 12.0)
        self.activityLabel.textColor = .secondaryLabel
        self.addSubview(self.titleLabel)
        self.addSubview(self.activityLabel)
        self.awakeView.tintColor = .systemOrange
        self.awakeView.contentMode = .scaleAspectFit
        self.awakeView.isHidden = true
        self.addSubview(self.awakeView)
        self.badge.backgroundColor = .systemRed
        self.badge.layer.cornerRadius = 5.0
        self.badge.isHidden = true
        self.addSubview(self.badge)
        self.countLabel.font = .systemFont(ofSize: 11.0, weight: .bold)
        self.countLabel.textColor = .white
        self.countLabel.textAlignment = .center
        self.countLabel.backgroundColor = .systemGray
        self.countLabel.layer.cornerRadius = 9.0
        self.countLabel.layer.masksToBounds = true
        self.countLabel.isHidden = true
        self.countLabel.isUserInteractionEnabled = false
        self.addSubview(self.countLabel)

        self.ring.fillColor = UIColor.clear.cgColor
        self.ring.lineWidth = 2.5
        self.ring.opacity = 0.0
        self.layer.addSublayer(self.ring)

        self.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
        // Touch and hold: Watch, Take Over, Stop in Telegram's context menu (RelayMenus; QA B21), UIKit's in the Lab.
        self.menuTrigger = RelayMenuTrigger(view: self, preview: { [weak self] in
            guard let self else { return nil }
            return (self, self.bounds.height / 2.0)
        }, menu: { [weak self] in
            return self?.makeMenu()
        })
    }

    private var menuTrigger: RelayMenuTrigger?

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func update(_ state: AgentPresenceState) {
        self.presence = state
        if state.title != nil {
            // A titled task: "Vitalik · flights" over "github.com · Typing in Search…" (the real site always shows).
            self.titleLabel.text = state.label
            if state.inCloud {
                self.titleLabel.attributedText = state.attributedLabel(state.label, font: self.titleLabel.font, color: self.titleLabel.textColor)
            }
            self.activityLabel.text = state.siteLine
            self.activityLabel.textColor = state.attention != nil ? self.tintColor : .secondaryLabel
        } else {
            self.titleLabel.text = state.site.isEmpty ? state.botName : "\(state.botName) · \(state.site)"
            if state.inCloud {
                self.titleLabel.attributedText = state.attributedLabel(self.titleLabel.text ?? "", font: self.titleLabel.font, color: self.titleLabel.textColor)
            }
            self.activityLabel.text = state.activityLine
            self.activityLabel.textColor = state.attention != nil ? self.tintColor : .secondaryLabel
        }
        self.dot.backgroundColor = state.attention != nil ? self.tintColor : (state.working ? .systemBlue : .systemGray)
        self.awakeView.isHidden = !state.awake
        self.updateAccessibility()
        self.setNeedsLayout()
    }

    /// The stack (front first): two or more tasks show a count, and VoiceOver hears them all.
    public func setStack(_ states: [AgentPresenceState], accent: Bool) {
        self.stack = states.count >= 2 ? states : []
        self.countLabel.isHidden = self.stack.isEmpty
        self.countLabel.text = "\(self.stack.count)"
        self.countLabel.backgroundColor = accent ? self.tintColor : .systemGray
        self.updateAccessibility()
        self.setNeedsLayout()
        self.superview?.setNeedsLayout()
    }

    private func updateAccessibility() {
        if self.stack.count >= 2 {
            let parts = self.stack.map { state -> String in
                let what = state.stateWord
                return [state.botName, state.title ?? (state.site.isEmpty ? nil : state.site), what].compactMap { $0 }.joined(separator: ", ")
            }
            self.accessibilityLabel = self.presence.strings.agentTasksSpoken(self.stack.count) + parts.joined(separator: "; ") + "."
            self.accessibilityHint = self.presence.strings.showThemHint
        } else {
            self.accessibilityLabel = self.presence.text
            self.accessibilityHint = self.presence.strings.doubleTapToWatch
        }
        self.accessibilityLanguage = self.presence.strings.language.rawValue
    }

    public func setThumbnail(_ image: UIImage?) {
        self.thumbnail.image = image
    }

    public var hasThumbnail: Bool {
        return self.thumbnail.image != nil
    }

    func setBadge(_ on: Bool) {
        self.badge.isHidden = !on
        var presence = self.presence
        presence.pendingQuestion = on
        self.update(presence)
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        let text = max(self.titleLabel.sizeThatFits(CGSize(width: 400, height: 20)).width, self.activityLabel.sizeThatFits(CGSize(width: 400, height: 20)).width)
        let width = min(size.width, 8.0 + 30.0 + 10.0 + 8.0 + 6.0 + text + (self.presence.awake ? 20.0 : 0.0) + 14.0)
        return CGSize(width: max(width, 150.0), height: 52.0)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.thumbnail.frame = CGRect(x: 8.0, y: 6.0, width: 30.0, height: 40.0)
        self.dot.frame = CGRect(x: 48.0, y: 14.0, width: 8.0, height: 8.0)
        let trailing: CGFloat = self.presence.awake ? 34.0 : 14.0
        self.titleLabel.frame = CGRect(x: 62.0, y: 8.0, width: bounds.width - 62.0 - trailing, height: 18.0)
        self.activityLabel.frame = CGRect(x: 48.0, y: 27.0, width: bounds.width - 48.0 - trailing, height: 17.0)
        self.awakeView.frame = CGRect(x: bounds.width - 28.0, y: (bounds.height - 16.0) / 2.0, width: 16.0, height: 16.0)
        self.badge.frame = CGRect(x: bounds.width - 12.0, y: -2.0, width: 10.0, height: 10.0)
        let countWidth = max(18.0, self.countLabel.sizeThatFits(CGSize(width: 40.0, height: 18.0)).width + 8.0)
        self.countLabel.frame = CGRect(x: bounds.width - countWidth + 4.0, y: -6.0, width: countWidth, height: 18.0)
        self.ring.frame = bounds
        self.ring.path = UIBezierPath(roundedRect: bounds.insetBy(dx: -3.0, dy: -3.0), cornerRadius: 25.0).cgPath
        self.ring.strokeColor = self.tintColor.cgColor
    }

    func attention(_ on: Bool) {
        self.ring.removeAllAnimations()
        self.layer.removeAnimation(forKey: "attention")
        guard on else {
            self.ring.opacity = 0.0
            self.layer.shadowColor = UIColor.black.cgColor
            self.layer.shadowOpacity = 0.18
            return
        }
        self.ring.opacity = 1.0
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.25
        pulse.duration = 0.6
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        self.ring.add(pulse, forKey: "pulse")
        self.layer.shadowColor = self.tintColor.cgColor
        let shadow = CABasicAnimation(keyPath: "shadowOpacity")
        shadow.fromValue = 0.25
        shadow.toValue = 0.8
        shadow.duration = 0.6
        shadow.autoreverses = true
        shadow.repeatCount = .infinity
        self.layer.add(shadow, forKey: "attention")
    }
}

extension AgentPresenceChip {
    func makeMenu() -> UIMenu? {
        do {
            // The task is the one shown now, when the menu opens.
            let key = self.presence.key
            if self.presence.inCloud {
                return UIMenu(children: self.presence.cloudMenuActions { [weak self] action in self?.onMenu?(action, key) })
            }
            var actions: [UIMenuElement] = [
                RelayMenus.action(title: self.presence.strings.watch, image: UIImage(systemName: "eye")) { [weak self] in self?.onMenu?(.watch, key) },
                RelayMenus.action(title: self.presence.strings.takeOver, image: UIImage(systemName: "hand.raised")) { [weak self] in self?.onMenu?(.takeOver, key) },
                RelayMenus.action(title: "\(self.presence.strings.stop) · \(self.presence.label)", image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] in self?.onMenu?(.stop, key) }
            ]
            if self.forgettable {
                actions.append(RelayMenus.action(title: self.stack.count >= 2 ? "Stop all of \(self.presence.botName)'s tasks and forget" : "Stop and Forget Permission", image: UIImage(systemName: "xmark.circle"), attributes: .destructive) { [weak self] in self?.onMenu?(.stopAndForget, key) })
            }
            return UIMenu(children: actions)
        }
    }
}

/// A thin glow along the screen's edges, breathing slowly, while the bot needs the person.
final class AgentEdgeGlowView: UIView {
    private let shape = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.shape.fillColor = UIColor.clear.cgColor
        self.shape.lineWidth = 3.0
        self.shape.shadowRadius = 12.0
        self.shape.shadowOpacity = 1.0
        self.shape.shadowOffset = .zero
        self.layer.addSublayer(self.shape)
        self.accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.shape.frame = self.bounds
        // Rounded like a modern phone's screen (no public API gives the display's radius; square on a phone with a
        // home button, where the bottom inset is 0).
        let radius: CGFloat = (self.window?.safeAreaInsets.bottom ?? 0.0) > 0.0 ? 48.0 : 0.0
        self.shape.path = UIBezierPath(roundedRect: self.bounds.insetBy(dx: 1.5, dy: 1.5), cornerRadius: max(radius - 1.5, 0.0)).cgPath
        self.shape.strokeColor = self.tintColor.withAlphaComponent(0.55).cgColor
        self.shape.shadowColor = self.tintColor.cgColor
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        self.setNeedsLayout()
    }

    func start() {
        self.setNeedsLayout()
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 0.9
        breathe.toValue = 0.3
        breathe.duration = 1.4
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        self.shape.add(breathe, forKey: "breathe")
    }

    func stop() {
        self.shape.removeAllAnimations()
    }
}

/// A question as a card at the top (the permission, the code): a title, a detail, optional code lines and buttons;
/// swiping it up puts it away for now (the chip keeps a badge). It answers once.
public final class AgentPromptCard: UIView {
    public struct Button {
        public var title: String
        public var identifier: String
        public var primary: Bool
        public var destructive: Bool
        /// Touch and hold: these extra choices (Always Allow).
        public var menu: [(title: String, identifier: String, action: () -> Void)]
        public var action: () -> Void

        public init(title: String, identifier: String, primary: Bool = false, destructive: Bool = false, menu: [(title: String, identifier: String, action: () -> Void)] = [], action: @escaping () -> Void) {
            self.title = title
            self.identifier = identifier
            self.primary = primary
            self.destructive = destructive
            self.menu = menu
            self.action = action
        }
    }

    var onSwipedAway: (() -> Void)?
    var onFinished: (() -> Void)?
    private(set) var isSwipingAway = false
    private var finished = false
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let codeLabel = UILabel()
    private var buttons: [UIButton] = []
    private var menuTriggers: [RelayMenuTrigger] = []
    public let kind: String
    /// Taps on the buttons count only after this: a card that drops in while the person is about to tap the screen
    /// under it never takes that tap as an answer.
    private var armedAt = Date().addingTimeInterval(0.7)

    public init(kind: String, title: String, detail: String, code: String? = nil, codeStrings: AgentStrings = AgentStrings(.en), buttons: [Button]) {
        self.kind = kind
        super.init(frame: .zero)
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.14, alpha: 0.98) : UIColor(white: 1.0, alpha: 0.98) }
        self.layer.cornerRadius = 20.0
        self.layer.cornerCurve = .continuous
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.2
        self.layer.shadowRadius = 16.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 6.0)
        self.layer.borderWidth = 1.0
        self.layer.borderColor = self.tintColor.withAlphaComponent(0.5).cgColor
        self.accessibilityIdentifier = "relay-agent-card-\(kind)"

        self.titleLabel.text = AgentText.clean(title, max: 120)
        self.titleLabel.font = RelayTextSize.font(16.0, weight: .semibold)
        self.titleLabel.numberOfLines = 2
        self.titleLabel.textColor = .label
        self.addSubview(self.titleLabel)
        self.detailLabel.text = AgentText.clean(detail, max: 450)
        self.detailLabel.font = RelayTextSize.font(14.0)
        self.detailLabel.textColor = .secondaryLabel
        // The whole explanation, in any language: Russian ran past 4 lines and cut the sentence about password fields
        // (rc-1 QA BROW-056) before the person chose.
        self.detailLabel.numberOfLines = 8
        self.addSubview(self.detailLabel)
        if let code, !code.isEmpty {
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
            var preview = lines.prefix(3).joined(separator: "\n")
            if lines.count > 3 {
                preview += "\n" + codeStrings.moreCodeLines(lines.count - 3)
            }
            self.codeLabel.text = preview
            self.codeLabel.font = .monospacedSystemFont(ofSize: RelayTextSize.size(12.0), weight: .regular)
            self.codeLabel.textColor = .label
            self.codeLabel.numberOfLines = 4
            self.codeLabel.backgroundColor = .tertiarySystemFill
            self.codeLabel.layer.cornerRadius = 8.0
            self.codeLabel.clipsToBounds = true
            self.addSubview(self.codeLabel)
        }
        for spec in buttons {
            var configuration: UIButton.Configuration = spec.primary ? .filled() : .gray()
            configuration.title = spec.title
            configuration.cornerStyle = .large
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = RelayTextSize.font(15.0, weight: .semibold)
                return attributes
            }
            if spec.destructive {
                configuration.baseForegroundColor = .systemRed
            }
            let button = UIButton(configuration: configuration)
            button.accessibilityIdentifier = spec.identifier
            let action = spec.action
            button.addAction(UIAction { [weak self] _ in
                guard let self, Date() >= self.armedAt else { return }
                action()
            }, for: .touchUpInside)
            if !spec.menu.isEmpty {
                // Touch and hold: the extra choices (a tap still answers with the button's own action), in Telegram's
                // context menu (RelayMenus; QA B21), the button's UIKit menu in the Relay Lab.
                let items = spec.menu
                let makeMenu: () -> UIMenu = { [weak self] in
                    return UIMenu(children: items.map { item in
                        let action = RelayMenus.action(title: item.title) { [weak self] in
                            guard let self, Date() >= self.armedAt else { return }
                            item.action()
                        }
                        action.accessibilityIdentifier = item.identifier
                        return action
                    })
                }
                if RelayMenus.present != nil {
                    self.menuTriggers.append(RelayMenuTrigger(view: button, menu: makeMenu))
                } else {
                    button.menu = makeMenu()
                    button.showsMenuAsPrimaryAction = false
                }
            }
            self.buttons.append(button)
            self.addSubview(button)
        }
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(self.pan(_:)))
        self.addGestureRecognizer(swipe)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    private var codeHeight: CGFloat {
        return self.codeLabel.superview == nil ? 0.0 : CGFloat(min(4, (self.codeLabel.text ?? "").split(separator: "\n").count)) * 15.0 + 12.0
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = size.width - 32.0
        let title = self.titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        let detail = self.detailLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        let code = self.codeHeight
        return CGSize(width: size.width, height: 16.0 + title + 4.0 + detail + (code > 0 ? code + 10.0 : 0.0) + 14.0 + 44.0 + 14.0)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let inner = self.bounds.width - 32.0
        var y: CGFloat = 16.0
        let title = self.titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        self.titleLabel.frame = CGRect(x: 16.0, y: y, width: inner, height: title)
        y += title + 4.0
        let detail = self.detailLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        self.detailLabel.frame = CGRect(x: 16.0, y: y, width: inner, height: detail)
        y += detail
        if self.codeHeight > 0 {
            y += 10.0
            self.codeLabel.frame = CGRect(x: 16.0, y: y, width: inner, height: self.codeHeight)
            y += self.codeHeight
        }
        y += 14.0
        let count = CGFloat(max(1, self.buttons.count))
        let width = (inner - 10.0 * (count - 1.0)) / count
        for (index, button) in self.buttons.enumerated() {
            button.frame = CGRect(x: 16.0 + CGFloat(index) * (width + 10.0), y: y, width: width, height: 44.0)
        }
        self.layer.borderColor = self.tintColor.withAlphaComponent(0.5).cgColor
    }

    /// The question's detail changed (another command of the same bot waits on it: the sites it names).
    public func update(detail: String) {
        self.detailLabel.text = AgentText.clean(detail, max: 450)
        self.setNeedsLayout()
        self.superview?.setNeedsLayout()
    }

    /// Answered (or taken back by the session): the card goes.
    public func finish() {
        guard !self.finished else { return }
        self.finished = true
        self.onFinished?()
    }

    public var isFinished: Bool {
        return self.finished
    }

    func resetSwipe() {
        self.armedAt = Date().addingTimeInterval(0.7)
        self.isSwipingAway = false
        self.transform = .identity
        self.alpha = 1.0
    }

    @objc private func pan(_ pan: UIPanGestureRecognizer) {
        let move = pan.translation(in: self.superview)
        switch pan.state {
        case .changed:
            self.isSwipingAway = true
            self.transform = CGAffineTransform(translationX: 0.0, y: min(0.0, move.y))
        case .ended, .cancelled:
            if move.y < -40.0 || pan.velocity(in: self.superview).y < -500.0 {
                UIView.animate(withDuration: 0.2, animations: {
                    self.transform = CGAffineTransform(translationX: 0.0, y: -self.frame.maxY - 20.0)
                }, completion: { _ in
                    self.onSwipedAway?()
                })
            } else {
                self.isSwipingAway = false
                UIView.animate(withDuration: 0.2) { self.transform = .identity }
            }
        default:
            break
        }
    }

    public var debugText: String {
        let buttons = self.buttons.map { "[\($0.configuration?.title ?? "")]" }.joined(separator: " ")
        return "\(self.titleLabel.text ?? "") — \(self.detailLabel.text ?? "") \(buttons)"
    }
}
