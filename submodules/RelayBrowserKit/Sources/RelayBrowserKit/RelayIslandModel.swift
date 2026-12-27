import Foundation
import CoreGraphics

/// The one indicator (docs/relay-browser-v2.md, 3.2): a Dynamic-Island-like capsule at the top centre that replaces the
/// agent's chip and the background tabs' capsule. Pure: what it shows (compact or expanded, which avatar, icon and
/// count) and where (just under the status bar and the Dynamic Island, never over a navigation bar's buttons).
public struct RelayIslandModel: Hashable, Sendable {
    public enum Mode: String, Hashable, Sendable {
        case hidden
        /// The avatar (with a spinner while the agent works), the step's icon, ▶N background tabs.
        case compact
        /// «Нужны вы · Запись МИД · Минск», the message, «Открыть».
        case expanded
    }

    /// One agent task the person is not looking at.
    public struct Task: Hashable, Sendable {
        public var id: String
        public var bot: String
        public var title: String
        public var site: String
        public var state: StartPageModel.LiveTask.State
        /// The current step's icon («⌨️», «⏳»), empty when none yet.
        public var icon: String
        /// The hand-over message while it needs the person.
        public var message: String
        /// The person swiped this request's expanded island away: it stays compact (with ✋) until the next one.
        public var collapsed: Bool
        /// When the bot's turn ended (the done panel, «✓»), while the task waits with its page kept; nil otherwise.
        public var finishedAt: Date?

        public init(id: String, bot: String, title: String, site: String, state: StartPageModel.LiveTask.State, icon: String = "", message: String = "", collapsed: Bool = false, finishedAt: Date? = nil) {
            self.id = id
            self.bot = bot
            self.title = title
            self.site = site
            self.state = state
            self.icon = icon
            self.message = message
            self.collapsed = collapsed
            self.finishedAt = finishedAt
        }
    }

    public var tasks: [Task]
    public var backgroundCount: Int
    /// The front background tab's glyph (an app's emoji, else 📻 while one plays, else 🌐).
    public var backgroundIcon: String
    /// A bot's question card was swiped away and waits: the island stays (❓) so its tap brings it back.
    public var pendingQuestion: Bool

    public init(tasks: [Task], backgroundCount: Int = 0, backgroundIcon: String = "", pendingQuestion: Bool = false) {
        self.tasks = tasks
        self.backgroundCount = backgroundCount
        self.backgroundIcon = backgroundIcon
        self.pendingQuestion = pendingQuestion
    }

    /// The task the island speaks for: the first one waiting on the person, else a working one, else the first.
    public var front: Task? {
        return self.tasks.first { $0.state == .needsYou } ?? self.tasks.first { $0.state == .working } ?? self.tasks.first
    }

    public var mode: Mode {
        if let front = self.front {
            return front.state == .needsYou && !front.collapsed ? .expanded : .compact
        }
        return self.backgroundCount > 0 || self.pendingQuestion ? .compact : .hidden
    }

    /// The avatar's letter (the bot's initial); empty when only background tabs are shown.
    public var avatarLetter: String {
        guard let front = self.front else {
            return ""
        }
        return front.bot.first.map { String($0).uppercased() } ?? "•"
    }

    public var spinning: Bool {
        return self.front?.state == .working
    }

    public var needsYou: Bool {
        return self.front?.state == .needsYou
    }

    /// The right side's glyph: ✋ for the person, the step's icon while working, ⏳ while the bot waits.
    public var icon: String {
        guard let front = self.front else {
            return self.pendingQuestion ? "❓" : ""
        }
        switch front.state {
        case .needsYou, .personHasPage:
            return "✋"
        case .working:
            return front.icon.isEmpty ? "⚙️" : front.icon
        case .waiting:
            return front.icon.isEmpty ? "⏳" : front.icon
        }
    }

    /// «▶2»; empty without background tabs.
    public var backgroundBadge: String {
        return self.backgroundCount > 0 ? "▶\(self.backgroundCount)" : ""
    }

    /// The expanded island's first line: «Нужны вы · Запись МИД · Минск».
    public func title(_ strings: AgentStrings) -> String {
        guard let front = self.front else {
            return ""
        }
        let name = !front.title.isEmpty ? front.title : (!front.site.isEmpty ? front.site : front.bot)
        return "\(strings.needsYou) · \(name)"
    }

    public var message: String {
        return self.front?.message ?? ""
    }

    /// One line for the DEBUG state: "expanded: Нужны вы · Запись МИД · Минск — Введи код… [Открыть]",
    /// "compact: В ⌨️ ▶2", "compact: 🌐 ▶2", "hidden".
    public func text(_ strings: AgentStrings) -> String {
        switch self.mode {
        case .hidden:
            return "hidden"
        case .expanded:
            return "expanded: \(self.title(strings)) — \(self.message) [\(strings.open)]"
        case .compact:
            let left = self.front == nil ? (self.backgroundIcon.isEmpty ? "🌐" : self.backgroundIcon) : self.avatarLetter + (self.spinning ? "(spin)" : "")
            return "compact: " + [left, self.icon, self.backgroundBadge].filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    /// VoiceOver: «Виталик · Запись МИД, нужны вы. 2 фоновые вкладки».
    public func accessibilityLabel(_ strings: AgentStrings) -> String {
        var parts: [String] = []
        if let front = self.front {
            let name = front.title.isEmpty ? front.bot : "\(front.bot) · \(front.title)"
            let state: String
            switch front.state {
            case .needsYou:
                state = front.message.isEmpty ? strings.stateNeedsYou : strings.needsYou(front.message)
            case .working:
                state = strings.stateWorking
            case .waiting:
                state = strings.stateWaiting
            case .personHasPage:
                state = strings.stateYouHavePage
            }
            parts.append("\(name), \(state)")
        }
        if self.backgroundCount > 0 {
            parts.append(strings.backgroundTabsCount(self.backgroundCount))
        }
        return parts.joined(separator: ". ")
    }
}

/// Where the island goes (window points): just under the status bar (and the Dynamic Island, where there is one), at
/// the top centre of the band between the side insets and iPhone Duo's corner blocks (docs/iphone-duo-layout.md).
/// Not inside the status band: iOS 26/27 draws the status bar, and the Dynamic Island's glass, over whatever an app puts
/// there (measured on the iOS 27 simulator: the lobes came out blurred under the clock). The expanded island stays
/// narrower than the band by a navigation bar's button columns, so the back button and the trailing buttons stay free
/// (docs/relay-browser-v2.md, the review's nit); it covers the bar's title while it is expanded.
public enum RelayIslandLayout {
    /// The Dynamic Island's hardware cut-out on every phone that has one (iPhone 14 Pro … 17 Pro): 126 × 37 pt, 11 pt
    /// from the top, centred.
    public static let hardwareWidth: CGFloat = 126.0
    public static let hardwareTop: CGFloat = 11.0
    public static let hardwareHeight: CGFloat = 37.0
    /// A navigation bar's button columns: the back button (a 44 pt circle 16 pt from the edge) and the trailing ones.
    public static let buttonColumn: CGFloat = 64.0
    public static let gap: CGFloat = 4.0
    public static let compactHeight: CGFloat = 36.0
    public static let expandedMaxWidth: CGFloat = 372.0
    /// Expanded: one row (avatar; the title on up to two lines over the message; «Открыть»), as the lab wraps it.
    public static let expandedHeight: CGFloat = 64.0

    public struct Geometry: Hashable, Sendable {
        public var width: CGFloat
        /// The height above the navigation bars (the status bar's, iPhone Duo's compact 16 beside its status island).
        public var statusHeight: CGFloat
        public var safeLeft: CGFloat
        public var safeRight: CGFloat
        /// The widths of the corner blocks at the top-left and top-right (iPhone Duo), 0 when none.
        public var topLeftBlock: CGFloat
        public var topRightBlock: CGFloat
        /// A Dynamic Island at the top centre (portrait).
        public var hasDynamicIsland: Bool

        public init(width: CGFloat, statusHeight: CGFloat, safeLeft: CGFloat = 0.0, safeRight: CGFloat = 0.0, topLeftBlock: CGFloat = 0.0, topRightBlock: CGFloat = 0.0, hasDynamicIsland: Bool) {
            self.width = width
            self.statusHeight = statusHeight
            self.safeLeft = safeLeft
            self.safeRight = safeRight
            self.topLeftBlock = topLeftBlock
            self.topRightBlock = topRightBlock
            self.hasDynamicIsland = hasDynamicIsland
        }

        /// The band the island centres on: between the side insets and the top corner blocks.
        public var band: (minX: CGFloat, maxX: CGFloat) {
            return (max(self.safeLeft, self.topLeftBlock), self.width - max(self.safeRight, self.topRightBlock))
        }

        /// The island's top: under the status bar and under the Dynamic Island.
        public var top: CGFloat {
            let island = self.hasDynamicIsland ? RelayIslandLayout.hardwareTop + RelayIslandLayout.hardwareHeight : 0.0
            return max(self.statusHeight, island) + RelayIslandLayout.gap
        }
    }

    /// The compact island for content `leading` and `trailing` points wide (each with its own padding).
    public static func compactFrame(_ geometry: Geometry, leading: CGFloat, trailing: CGFloat) -> CGRect {
        let band = geometry.band
        let width = min(leading + trailing, band.maxX - band.minX)
        return CGRect(x: floor((band.minX + band.maxX - width) / 2.0), y: geometry.top, width: width, height: compactHeight)
    }

    /// The expanded island: never over a navigation bar's button columns.
    public static func expandedFrame(_ geometry: Geometry) -> CGRect {
        let band = geometry.band
        let width = max(0.0, min(expandedMaxWidth, band.maxX - band.minX - 2.0 * buttonColumn))
        return CGRect(x: floor((band.minX + band.maxX - width) / 2.0), y: geometry.top, width: width, height: expandedHeight)
    }
}
