import Foundation
import RelayBrowserKit
import UIKit
import WebKit
import RelayAgentBrowser

// Parallel agent tasks (docs/relay-agent-tasks.md): one bot's line of work on the person's phone, keyed by the bot and
// the task id its commands carry. Each task has its own queue, its own page stack on the stage, its own executor (whose
// index map is the page's), and everything a command, a page or the person's control of it touches. The session keeps
// what is per account (claims, permissions per bot, the prompts, the chip, the cap).

/// A task's key: the bot's user id and the task id ("" for the bot's default task: an older bot, or a command without
/// a task).
public struct AgentTaskKey: Hashable, CustomStringConvertible {
    public let bot: String
    public let task: String

    public init(bot: String, task: String) {
        self.bot = bot
        self.task = task
    }

    /// `<bot user id>/<task id>` (the default task: `<bot>/`), as the DEBUG remotes and the notifications name it.
    public var id: String {
        return "\(self.bot)/\(self.task)"
    }

    public init?(id: String) {
        guard let slash = id.firstIndex(of: "/") else {
            return nil
        }
        self.bot = String(id[id.startIndex ..< slash])
        self.task = String(id[id.index(after: slash)...])
    }

    public var description: String {
        return self.id
    }

    /// The one task every command goes to while offscreen is off: the visible browser is the only page, as before
    /// tasks.
    static let account = AgentTaskKey(bot: "", task: "*")
}

/// One task's state (the per-task column of docs/relay-agent-tasks.md, "What stays per account, what becomes per task").
/// A record exists while the task has a live page or a queued or running command (or the person has its page).
@MainActor
final class AgentTask {
    let key: AgentTaskKey
    /// The task's label from its commands (`task_title`), if any.
    var title: String?
    /// The latest command of the task: every name on the cover, the bar, the cards, the chip and the notification is
    /// this bot's.
    var bot: AgentBrowserCommand
    /// The channel of its latest command (`channel_pages` counts pages per bot and channel).
    var channelId: String

    var queue: [AgentBrowserCommand] = []
    var runningCommand: AgentBrowserCommand?
    /// The running command started on a parked stage: its page wakes before it acts (`agentWakeParkedPage`).
    var pendingWakeId: String?
    var executing = false
    /// The epoch value this task runs under: one session-wide counter, set again when the task is stopped or closed,
    /// so a command that was running then neither reports success nor restarts the keep-awake.
    var epoch: Int
    var executingEpoch: Int?
    /// Why the epoch moved: "stopped" (the person), "closed" (`close {all}`, an eviction): what the running command
    /// answers.
    var endedBy: String?
    var cancelStoppedRun = false
    var runningOnOwnApp = false
    var takenOverDuringRun = false
    /// The new page this task needed could not be made: the cap is full and nothing could be evicted (`busy`).
    var capRefused: AgentBrowserSession.CapRefusal?
    /// Over its bot's share while another bot needs a page: evicted when its running command ends.
    var evictAfterCommand = false

    /// The page commands act on, and the openers under it (a popup's stack, oldest first).
    weak var browser: AgentPageHost?
    var pageStack: [WeakPage] = []

    struct WeakPage {
        weak var page: AgentPageHost?
    }

    private(set) lazy var host = AgentTaskHost(task: self)
    private(set) lazy var executor = AgentBrowserExecutor(host: self.host)
    weak var session: AgentBrowserSession?

    var bar: RelayAgentBrowserBar?
    /// The page whose bottom accessory the bar is (docs/relay-browser-v2.md, D3); nil when it floats.
    weak var dockedOn: AgentPageHost?
    var cover: RelayAgentBrowserCover?
    var glow: RelayAgentPageGlow?
    var urlObservation: NSKeyValueObservation?
    var requestCard: AgentRequestCard?

    // The person has the page (hand-over, Take over).
    var handOver: (id: String, bot: String, since: Date)?
    var handOverMessage: String?
    var handOverIndex: Int?
    var handOverCanDecline = false
    /// The hand-over asks to allow a consequential step (docs/relay-browser-v2.md, 2.4).
    var handOverConfirm: AgentConfirm?
    var takenOverSince: Date?
    var takeOverId: String?
    var refusedWhilePersonHasPage = 0
    var giveBack: (note: String, seconds: Int)?
    // Cloud-first (docs/relay-cloud-first.md).
    /// The hand-over's `done_url`: the page reaching it ends the hand-over for the person.
    var doneURL: String?
    /// The page's address when the hand-over began: reaching it again does not end the hand-over (done_url).
    var doneURLStart: String?
    /// The page is going back to the cloud: no command runs here meanwhile (they go as released in the commit).
    var returningToCloud = false
    var returningSnapshot: String?
    var uploadPercent: Int?
    var cloudReturnFailed = false
    var cloudReturnAttempt = 0
    var cloudReturnExpected = false
    var cloudReturnDeclined = false
    var personReturnWait: String? {
        if let id = self.handOver?.id { return id }
        guard let id = self.takeOverId else { return nil }
        return "pc-\(id.prefix(36))-\(self.bot.botUserId.prefix(8))"
    }
    /// The ends of the person's time with the page wait for the return's commit (so the bot's next command is held for
    /// the cloud, never run here).
    var deferPersonWaits = false
    var deferredWaits: [(wait: RelayAgentBrowserStore.PersonWait, state: String)] = []
    /// The agent's take_back of this hand-over waits for the return's outcome.
    var pendingTakeBack: (@MainActor (Bool) -> Void)?
    /// How the hand-over ended without the person's tap ("done_url", "agent"), told to the plugin.
    var endAuto: String?
    /// The plugin sent this task's command here only for the person's consent: after it, the page returns.
    var returnAfterConsent = false
    /// The plugin accepted the unopened command. Only the cloud may deliver its result.
    var yieldedOpenId: String?
    /// Why this task's page runs on the phone although the person's cloud browser is on (the row's second line).
    var cloudFallback: String?
    var personTimer: Foundation.Timer?
    weak var personControlPage: AgentPageHost?
    /// Since when the person has held the page without watching it (a forgotten hand-over ends after 30 minutes).
    var personHeldUnwatchedSince: Date?

    // Attention.
    var attentionPending = false
    var attentionNotified = false
    var attentionSince: Date?

    // The chip and the list.
    var activity = ""
    /// The language of this task's chrome, latched once a text of the conversation tells it (docs/relay-browser-v2.md,
    /// review 9); nil until then.
    var language: AgentLanguage?
    /// The last step shown («👆 Нажимаю «В корзину»»): the dock keeps it between commands.
    var lastStep = ""
    /// The task's last steps in the person's words (the dock's list), oldest first.
    var steps: [String] = []
    /// The current step's icon («⌨️»; the chat's line's between commands): the island's right side.
    var stepIcon = ""
    /// The hand-over whose expanded island the person swiped away (it stays compact until the next request).
    var islandCollapsed: String?
    /// When the task began (the chat's progress posts older than this are not its own).
    let startedAt = Date()
    /// The done panel shown for this feed (its summary and answer), so a repeated feed does not show it again.
    var doneShown: String?
    /// When the bot's turn ended (the done panel came): the status bar strip says «✓ Готово» for a moment.
    var finishedAt: Date?
    /// The person paused the agent by touching the page (a Take over from a tap, not the button): commands that come
    /// meanwhile wait a little for «Продолжить» (review 6) instead of being refused at once.
    var pausedByTouch = false
    var heldCommands: [AgentBrowserCommand] = []
    var heldTimers: [String: Foundation.Timer] = [:]
    /// A tap on the page between commands pauses the agent (review 5): the recognizer on the task's web view.
    var touchPause: AgentTouchPause?
    var thumbnail: UIImage?
    var thumbnailRequest: Int?
    var thumbnailTime: TimeInterval = 0

    // Keep-awake.
    var keepAwake: AgentKeepAwake.Token?
    var lastCommandEndedAt: Date?
    var keepAwakeTimer: Foundation.Timer?
    var idleCloseTimer: Foundation.Timer?
    /// The task's last activity (a command started or ended): the oldest evictable task goes first.
    var lastActivity = Date()
    /// When a command of the task last acted on the page, and a browser the person minimized meanwhile (offscreen off).
    var lastDriveAt: Date?
    weak var personMinimized: AgentPageHost?

    init(key: AgentTaskKey, command: AgentBrowserCommand, epoch: Int) {
        self.key = key
        self.bot = command
        self.channelId = command.channelId
        self.title = command.taskTitle
        self.epoch = epoch
    }

    var botName: String {
        return self.bot.botName
    }

    /// "Vitalik · flights", or "Vitalik".
    var label: String {
        if let title = self.title, !title.isEmpty {
            return "\(self.botName) · \(title)"
        }
        return self.botName
    }

    var personHas: Bool {
        return self.handOver != nil || self.takenOverSince != nil
    }

    /// The task's website pages: the one commands act on and the openers under it (never a bot's app).
    var pages: [AgentPageHost] {
        var pages = self.pageStack.compactMap { $0.page }
        if let browser = self.browser {
            pages.append(browser)
        }
        return pages.filter { $0.agentPageApp == nil }
    }

    func owns(_ page: AgentPageHost) -> Bool {
        return page === self.browser || self.pageStack.contains { $0.page === page }
    }

    func invalidateTimers() {
        self.heldTimers.values.forEach { $0.invalidate() }
        self.heldTimers.removeAll()
        self.keepAwakeTimer?.invalidate()
        self.keepAwakeTimer = nil
        self.idleCloseTimer?.invalidate()
        self.idleCloseTimer = nil
        self.personTimer?.invalidate()
        self.personTimer = nil
    }
}

/// The executor's host for one task (docs/relay-agent-tasks.md, "The executor's host is the task"): every callback acts
/// on this task's page and bot, never on "the running command" of the session.
@MainActor
final class AgentTaskHost: AgentBrowserHost {
    private unowned let task: AgentTask

    init(task: AgentTask) {
        self.task = task
    }

    private var session: AgentBrowserSession? {
        return self.task.session
    }

    func agentWebView(open: Bool, url: URL?) async -> WKWebView? {
        return await self.agentPageTarget(open: open, url: url)?.webView
    }

    func agentPageTarget(open: Bool, url: URL?) async -> AgentBrowserTarget? {
        return await self.session?.agentPageTarget(task: self.task, open: open, url: url)
    }

    func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool {
        return self.session?.agentHandOver(task: self.task, command: command, reason: reason) ?? false
    }

    func agentCloseBrowser() {
        self.session?.agentCloseBrowser(task: self.task)
    }

    func agentInterruption() -> String? {
        guard let session = self.session else {
            return "the browser is not available"
        }
        return session.agentInterruption(task: self.task)
    }

    func agentActivity(_ text: String) {
        self.session?.agentActivity(task: self.task, text)
    }

    func agentStep(_ activity: AgentBrowserActivity) -> String {
        return self.session?.agentStep(task: self.task, activity) ?? ""
    }

    func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval {
        return await self.session?.agentApproveEval(task: self.task, request) ?? .denied
    }

    func agentIsOwnApp(url: URL, botUserId: String) -> Bool {
        return self.session?.agentIsOwnApp(url: url, botUserId: botUserId) ?? false
    }

    func agentConsole() -> [String]? {
        return self.task.browser?.agentPageConsole()
    }

    func agentPendingHTTPAuth() -> String? {
        return self.session?.agentPendingHTTPAuth(task: self.task)
    }

    func agentWaitForPersonGesture() async -> Bool {
        return await self.session?.agentWaitForPersonGesture(task: self.task) ?? false
    }

    func agentWakeParkedPage() async -> Bool {
        return await self.session?.agentWakeParkedPage(task: self.task) ?? false
    }
}

/// One command per page (docs/relay-agent-tasks.md, "One command per page"): a command holds the lock of the page it
/// acts on for its whole run, so two tasks never drive one DOM (a bot's app two of its tasks use).
@MainActor
final class AgentPageLocks {
    private var held = Set<ObjectIdentifier>()
    private var waiters: [ObjectIdentifier: [CheckedContinuation<Void, Never>]] = [:]

    func acquire(_ page: AgentPageHost) async {
        let id = ObjectIdentifier(page)
        if !self.held.contains(id) {
            self.held.insert(id)
            return
        }
        await withCheckedContinuation { continuation in
            self.waiters[id, default: []].append(continuation)
        }
    }

    func release(_ page: AgentPageHost) {
        let id = ObjectIdentifier(page)
        if var queue = self.waiters[id], !queue.isEmpty {
            let next = queue.removeFirst()
            self.waiters[id] = queue.isEmpty ? nil : queue
            // The lock passes to the next waiter (still held).
            next.resume()
            return
        }
        self.held.remove(id)
    }

    func isHeld(_ page: AgentPageHost) -> Bool {
        return self.held.contains(ObjectIdentifier(page))
    }
}

/// A tap on the task's page between commands (docs/relay-browser-v2.md, D4 and review 5): a recognizer that never
/// cancels the page's own touches and fails as soon as the finger moves, so scrolling and pinching never pause.
@MainActor
final class AgentTouchPause: NSObject, UIGestureRecognizerDelegate {
    let recognizer: UITapGestureRecognizer
    weak var view: UIView?
    private let onTap: () -> Void

    init(view: UIView, onTap: @escaping () -> Void) {
        self.recognizer = UITapGestureRecognizer()
        self.view = view
        self.onTap = onTap
        super.init()
        self.recognizer.cancelsTouchesInView = false
        self.recognizer.delaysTouchesEnded = false
        self.recognizer.addTarget(self, action: #selector(self.tapped(_:)))
        self.recognizer.delegate = self
        view.addGestureRecognizer(self.recognizer)
    }

    func remove() {
        self.view?.removeGestureRecognizer(self.recognizer)
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        if recognizer.state == .ended {
            self.onTap()
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }
}
