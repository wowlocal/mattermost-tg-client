import Foundation
import RelayBrowserKit
import UIKit
import RelayAppsCore
import WebKit
import RelayAgentBrowser
import RelayCloudHandoff

// The offscreen half of the session (docs/relay-agent-offscreen.md, docs/relay-agent-tasks.md): the tasks' pages on the
// stage, watching one of them, the chip with its stack and the task list, the question cards, attention, the cap and
// eviction, keep-awake and the background.

/// The permission question for one bot, with every command (of any of its tasks) waiting on it: one answer answers
/// them all; a waiter's cancel, Stop or deadline removes only that waiter. It is Telegram's alert
/// (docs/relay-consent-alert.md); one is up at a time, the oldest question first.
@MainActor
final class ConsentPrompt {
    struct Waiter {
        let id: String
        let task: AgentTaskKey
        let site: String?
        let resume: (RelayAgentConsentAnswer) -> Void
    }

    let bot: String
    let botName: String
    let since = Date()
    /// The alert while it is up (nil: it waits behind another bot's).
    var alert: AgentConsentAlert?
    /// The alert's language, fixed when it comes up: its text follows the waiters, never a second language.
    var strings: AgentStrings?
    var waiters: [Waiter] = []

    init(bot: String, botName: String) {
        self.bot = bot
        self.botName = botName
    }

    /// The sites the waiters want to open, in order, without repeats.
    var sites: [String] {
        var seen: [String] = []
        for waiter in self.waiters {
            if let site = waiter.site, !seen.contains(site) {
                seen.append(site)
            }
        }
        return seen
    }
}

/// One code question (eval). One is shown at a time; the others wait, each with its own deadline.
@MainActor
final class EvalPrompt {
    let id: String
    let task: AgentTaskKey
    let request: AgentEvalRequest
    let theme: AgentSheetTheme
    var card: AgentPromptCard?
    var sheet: RelayAgentEvalSheet?
    var shown = false
    var resume: ((RelayAgentEvalAnswer) -> Void)?

    init(task: AgentTaskKey, request: AgentEvalRequest, theme: AgentSheetTheme) {
        self.id = request.commandId
        self.task = task
        self.request = request
        self.theme = theme
    }
}

extension AgentBrowserSession {
    /// Offscreen is on and the host supports it.
    var offscreenActive: Bool {
        return self.offscreenEnabled && self.offscreenScreens != nil && self.presenceHost != nil
    }

    // MARK: Prompts (docs/relay-agent-tasks.md, "Prompts")

    /// Asks the person whether the command's bot may use the browser: the bot's alert, shared by every command of the
    /// bot waiting for the same answer.
    func askConsent(_ task: AgentTask, _ command: AgentBrowserCommand) async -> RelayAgentConsentAnswer {
        guard let presentation = self.presentation, presentation.sheetTheme != nil else {
            return .deny
        }
        let bot = command.botUserId
        let site: String? = command.string("url").flatMap { URL(string: $0)?.host ?? URL(string: "https://" + $0)?.host }
        let prompt: ConsentPrompt
        let isNew: Bool
        if let existing = self.consentPrompts[bot] {
            prompt = existing
            isNew = false
        } else {
            prompt = ConsentPrompt(bot: bot, botName: command.botName)
            self.consentPrompts[bot] = prompt
            isNew = true
        }
        let answer: RelayAgentConsentAnswer = await withCheckedContinuation { continuation in
            prompt.waiters.append(ConsentPrompt.Waiter(id: command.id, task: task.key, site: site, resume: { continuation.resume(returning: $0) }))
            if isNew {
                self.showNextConsent()
            } else {
                // The alert names every site its waiters open: the person sees them all before allowing.
                prompt.alert?.update(text: self.consentAlertText(prompt))
            }
            // The strip says «Нужны вы» while a question waits.
            self.updatePresence()
            // The bot stops waiting at its deadline: only this waiter goes.
            let wait = max(1.0, command.deadline.timeIntervalSinceNow)
            let id = command.id
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.resolveConsentWaiter(bot: bot, id: id, .deny)
            }
        }
        return answer
    }

    /// The alert's text: the bot, the sites its waiters open, this device, and the cloud when it may continue.
    func consentAlertText(_ prompt: ConsentPrompt) -> String {
        let sites = prompt.sites
        var cloud = false
        if let handoff = self.cloud, handoff.isOn {
            // Kept on the phone is per site (dns-shop.ru), the waiters name hosts (www.dns-shop.ru).
            let kept = handoff.cache.settings.keptOnPhone
            cloud = !sites.contains { kept.contains($0) || kept.contains(CloudSite.site(ofHost: $0)) }
        }
        return (prompt.strings ?? self.consentStrings(prompt)).consentAlertText(bot: prompt.botName, sites: sites, isPad: UIDevice.current.userInterfaceIdiom == .pad, cloud: cloud)
    }

    /// The permission question in the language of the conversation that asked it (its first task's).
    func consentStrings(_ prompt: ConsentPrompt) -> AgentStrings {
        if let key = prompt.waiters.first?.task, let task = self.tasks[key] {
            return self.strings(task)
        }
        return AgentStrings(AgentBrowserSession.chromeLanguage)
    }

    /// The oldest question waiting comes up as the alert, unless one is up already.
    func showNextConsent() {
        guard !self.consentPrompts.values.contains(where: { $0.alert != nil }), let prompt = self.consentPrompts.values.min(by: { $0.since < $1.since }) else {
            return
        }
        guard let presentation = self.presentation else {
            self.answerConsentPrompt(bot: prompt.bot, .deny)
            return
        }
        let strings = self.consentStrings(prompt)
        prompt.strings = strings
        let alert = AgentConsentAlert(title: strings.consentAlertTitle, text: self.consentAlertText(prompt), allowTitle: strings.allow, alwaysAllowTitle: strings.alwaysAllow, cancelTitle: strings.cancel)
        let bot = prompt.bot
        alert.onAnswer = { [weak self] answer in
            self?.answerConsentPrompt(bot: bot, answer)
        }
        prompt.alert = alert
        self.note("consent alert for \(prompt.botName)")
        if !presentation.presentConsentAlert(alert) {
            // Nothing can be shown now: as without a presentation, the question is answered no.
            self.answerConsentPrompt(bot: bot, .deny)
        }
    }

    /// The person answered the bot's question: every waiter gets the answer, and the next bot's question comes up.
    func answerConsentPrompt(bot: String, _ answer: RelayAgentConsentAnswer) {
        guard let prompt = self.consentPrompts.removeValue(forKey: bot) else {
            return
        }
        let waiters = prompt.waiters
        prompt.waiters.removeAll()
        prompt.alert?.close()
        prompt.alert = nil
        self.updatePresence()
        for waiter in waiters {
            waiter.resume(answer)
        }
        self.showNextConsentSoon()
    }

    /// The next question once the last one has faded (Telegram's alert leaves in 0.2 s; two dims never overlap), and
    /// never between the answers of a Stop all.
    private func showNextConsentSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.showNextConsent()
        }
    }

    /// One waiter leaves (its deadline, its cancel, its task's Stop); the question goes when none is left.
    func resolveConsentWaiter(bot: String, id: String, _ answer: RelayAgentConsentAnswer) {
        guard let prompt = self.consentPrompts[bot], let index = prompt.waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = prompt.waiters.remove(at: index)
        if prompt.waiters.isEmpty {
            self.consentPrompts[bot] = nil
            prompt.alert?.close()
            prompt.alert = nil
            self.updatePresence()
            self.showNextConsentSoon()
        } else {
            prompt.alert?.update(text: self.consentAlertText(prompt))
        }
        waiter.resume(answer)
    }

    /// Asks the person whether the bot's code may run (`eval`): queued behind the code question shown.
    func askEval(_ task: AgentTask, _ request: AgentEvalRequest, theme: AgentSheetTheme) async -> RelayAgentEvalAnswer {
        let prompt = EvalPrompt(task: task.key, request: request, theme: theme)
        return await withCheckedContinuation { continuation in
            prompt.resume = { continuation.resume(returning: $0) }
            self.evalPrompts.append(prompt)
            self.showNextEval()
            // The bot stops waiting at its deadline: only this question goes.
            let wait = max(1.0, request.deadline.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak prompt] in
                guard let self, let prompt else { return }
                prompt.sheet?.answer(.deny)
                self.resolveEval(prompt, .deny)
            }
        }
    }

    /// The first code question goes up (a card offscreen: Don't Allow, or Review, which opens the code sheet; the sheet
    /// itself otherwise).
    private func showNextEval() {
        guard let prompt = self.evalPrompts.first, !prompt.shown, let presentation = self.presentation else {
            return
        }
        prompt.shown = true
        let request = prompt.request
        let theme = prompt.theme
        let presentSheet: () -> Void = { [weak self, weak prompt] in
            guard let self, let prompt, prompt.sheet == nil else { return }
            let strings = (AgentBrowserSession.telegramLanguage ?? AgentLanguage.detect(request.purpose)).map(AgentStrings.init) ?? AgentStrings(AgentBrowserSession.chromeLanguage)
            let sheet = RelayAgentEvalSheet(theme: theme, botName: request.botName, origin: request.origin, purpose: request.purpose, code: request.code, world: request.world, strings: strings)
            sheet.onAnswer = { [weak self, weak prompt] answer in
                guard let self, let prompt else { return }
                self.resolveEval(prompt, answer)
            }
            prompt.sheet = sheet
            presentation.presentSheet(sheet)
            self.updatePresence()
        }
        guard self.offscreenActive else {
            presentSheet()
            return
        }
        let overlay = self.presenceOverlay()
        let site = AgentEvalSites.displayOrigin(request.origin)
        let cardStrings = (AgentBrowserSession.telegramLanguage ?? AgentLanguage.detect(request.purpose)).map(AgentStrings.init) ?? AgentStrings(AgentBrowserSession.chromeLanguage)
        let card = AgentPromptCard(kind: "eval", title: cardStrings.evalCardTitle(request.botName, site: site), detail: cardStrings.botSays + request.purpose, code: request.code, codeStrings: cardStrings, buttons: [
            AgentPromptCard.Button(title: cardStrings.dontAllow, identifier: "relay-agent-card-eval-deny", action: { [weak self, weak prompt] in
                guard let self, let prompt else { return }
                self.resolveEval(prompt, .deny)
            }),
            AgentPromptCard.Button(title: cardStrings.review, identifier: "relay-agent-card-eval-review", primary: true, action: { [weak prompt] in
                guard let prompt else { return }
                prompt.card?.finish()
                prompt.card = nil
                presentSheet()
            })
        ])
        prompt.card = card
        overlay.show(card)
        self.updatePresence()
    }

    /// A code question is answered (or its deadline came, its command was cancelled, its task stopped): it goes, and
    /// the next one comes up.
    func resolveEval(_ prompt: EvalPrompt, _ answer: RelayAgentEvalAnswer) {
        guard let index = self.evalPrompts.firstIndex(where: { $0 === prompt }) else {
            return
        }
        self.evalPrompts.remove(at: index)
        prompt.card?.finish()
        prompt.card = nil
        if let sheet = prompt.sheet {
            prompt.sheet = nil
            sheet.onAnswer = nil
            sheet.answer(answer)
        }
        let resume = prompt.resume
        prompt.resume = nil
        resume?(answer)
        self.updatePresence()
        self.showNextEval()
    }

    /// A command's questions go (its cancel).
    func denyPrompts(commandId: String) {
        for prompt in Array(self.consentPrompts.values) where prompt.waiters.contains(where: { $0.id == commandId }) {
            self.resolveConsentWaiter(bot: prompt.bot, id: commandId, .deny)
        }
        for prompt in self.evalPrompts where prompt.id == commandId {
            self.resolveEval(prompt, .deny)
        }
    }

    /// A task's questions go (its Stop, its close).
    func denyPrompts(task: AgentTask) {
        for prompt in Array(self.consentPrompts.values) {
            for waiter in prompt.waiters where waiter.task == task.key {
                self.resolveConsentWaiter(bot: prompt.bot, id: waiter.id, .deny)
            }
        }
        for prompt in self.evalPrompts where prompt.task == task.key {
            self.resolveEval(prompt, .deny)
        }
    }

    /// Every question goes (Stop all, an account switch).
    func denyAllPrompts() {
        for bot in Array(self.consentPrompts.keys) {
            self.answerConsentPrompt(bot: bot, .deny)
        }
        for prompt in self.evalPrompts {
            self.resolveEval(prompt, .deny)
        }
    }

    /// A question waits on the person: a permission alert up or queued, or a code card put away. The strip says
    /// «Нужны вы» meanwhile.
    var hasPendingQuestion: Bool {
        return !self.consentPrompts.isEmpty || (self.presence?.hasPutAwayCards ?? false)
    }

    func hasPrompt(of task: AgentTask) -> Bool {
        return self.consentPrompts.values.contains { $0.waiters.contains { $0.task == task.key } } || self.evalPrompts.contains { $0.task == task.key }
    }

    // MARK: Pages

    /// The page a command of the task works on (offscreen): the task's page while it is alive, else the bot's own app
    /// when the person has it on top; never the person's own browser, never another task's page.
    func currentPage(_ task: AgentTask, for command: AgentBrowserCommand) -> AgentPageHost? {
        guard self.offscreenActive else {
            return self.screens?.topPage() ?? task.browser
        }
        if let browser = task.browser {
            return browser
        }
        if let top = self.screens?.topPage(), let app = top.agentPageApp, app.botUserId == command.botUserId {
            return top
        }
        return nil
    }

    /// An agent page is alive: on the stage, watched, or on its way back to the stage (an unwatch's animation).
    func isAgentPageAlive(_ page: AgentPageHost) -> Bool {
        if page.agentPageApp != nil {
            return self.screens?.isShown(page) ?? false
        }
        guard let offscreen = self.offscreenScreens else {
            return false
        }
        return self.stage.contains(page.agentPageContainerView) || offscreen.isWatched(page) || offscreen.isInTransit(page)
    }

    /// A command that comes while its task's page moves back to the stage waits for it (at most 2 s), so it acts on the
    /// page in its place rather than on one between two windows.
    func waitForAgentPageInTransit(_ task: AgentTask) async {
        guard self.offscreenActive, let offscreen = self.offscreenScreens else {
            return
        }
        for _ in 0 ..< 40 {
            guard let page = task.browser, offscreen.isInTransit(page) else {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Every task's page in transit (tests, the DEBUG remotes).
    func waitForAgentPageInTransit() async {
        for task in self.orderedTasks {
            await self.waitForAgentPageInTransit(task)
        }
    }

    /// The task's page went away (the person closed it, the host let it go): forget it.
    func dropClosedAgentPage(_ task: AgentTask) {
        guard self.offscreenActive, let page = task.browser else {
            return
        }
        if !self.isAgentPageAlive(page) {
            self.debugEvents.append("offscreen: the page of task \(task.key.id) is gone")
            task.browser = nil
            self.removeBar(task)
            self.removeCover(task)
            self.updatePresence()
        }
    }

    func dropClosedAgentPage() {
        for task in self.orderedTasks {
            self.dropClosedAgentPage(task)
        }
    }

    /// `agentWebView` offscreen: the task's page (made on the stage when a command opens one, through the cap), or
    /// the bot's app.
    func offscreenWebView(_ task: AgentTask, open: Bool, url: URL?) async -> AgentBrowserTarget? {
        if !self.stage.pages.isEmpty, let container = self.screens?.windowContainerView {
            // Still at the back (a new root goes in at index 0).
            self.stage.install(in: container)
        }
        await self.waitForAgentPageInTransit(task)
        self.dropClosedAgentPage(task)
        let command = task.runningCommand ?? task.bot
        if let page = self.currentPage(task, for: command), !(url != nil && page.agentPageApp != nil) {
            if page !== task.browser {
                self.removeBar(task)
                self.removeCover(task)
            }
            task.browser = page
            self.showBar(task, on: page)
            if let webView = page.agentPageWebView {
                self.updateCover(task)
                self.updatePresence()
                return (webView, false)
            }
        }
        guard open, let offscreen = self.offscreenScreens, let container = self.screens?.windowContainerView else {
            return nil
        }
        if let refusal = await self.makeRoom(for: task) {
            task.capRefused = refusal
            return nil
        }
        self.stage.install(in: container)
        let start = url ?? offscreen.personBrowserURL ?? URL(string: "https://duckduckgo.com/")!
        guard let page = offscreen.makeOffscreenBrowser(url: start, stage: self.stage) else {
            return nil
        }
        self.debugEvents.append("offscreen: opened the page of task \(task.key.id) on the stage (\(start.host ?? ""))")
        task.browser = page
        self.evicted[task.key] = nil
        for _ in 0 ..< 60 {
            if let webView = page.agentPageWebView {
                // A tap on the status bar scrolls what the person sees, never the staged page.
                webView.scrollView.scrollsToTop = false
                self.showBar(task, on: page)
                self.updateCover(task)
                self.updatePresence()
                return (webView, url != nil)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return page.agentPageWebView.map { ($0, url != nil) }
    }

    /// Closes the task's pages: the one commands act on and the openers under it (an app the bot drives is the
    /// person's and stays). They are forgotten first, so a page's own close event (`agentPageClosed`) finds nothing to
    /// bring back. `keepWatched`: a page the person is looking at stays as their own browser (Stop).
    func closeTaskPages(_ task: AgentTask, keepWatched: Bool) {
        var pages: [AgentPageHost] = task.pageStack.compactMap { $0.page }
        task.pageStack.removeAll()
        if let browser = task.browser, browser.agentPageApp == nil {
            pages.append(browser)
            task.browser = nil
            self.removeBar(task)
            self.removeCover(task)
            self.removeRequestCard(task)
        }
        guard let offscreen = self.offscreenScreens else {
            return
        }
        for page in pages.reversed() where page.agentPageApp == nil {
            if keepWatched, offscreen.isWatched(page) {
                offscreen.releaseAgentPage(page)
                page.agentPageWebView?.scrollView.scrollsToTop = true
                self.debugEvents.append("offscreen: the watched page stays as the person's browser")
            } else {
                offscreen.closeAgentPage(page, stage: self.stage)
            }
        }
        if !pages.isEmpty {
            self.debugEvents.append("offscreen: closed the pages of task \(task.key.id) (\(pages.count))")
        }
    }

    /// Every task's pages (tests and the DEBUG remotes).
    func closeAgentPages(keepWatched: Bool) {
        for task in self.orderedTasks {
            self.closeTaskPages(task, keepWatched: keepWatched)
        }
    }

    /// The account is no longer the one on screen (another account is active), or the session stops: its agent pages
    /// close, its questions are answered no, the person's time with a page ends, the chip goes and the phone may sleep.
    /// Saved permissions stay as they are (this is not Stop).
    public func suspendOffscreen(reason: String) {
        self.suspended = true
        self.allowedBots.removeAll()
        self.siteGrants.removeAll()
        self.stopMarked.removeAll()
        self.denyAllPrompts()
        for task in self.orderedTasks {
            self.epochCounter += 1
            task.epoch = self.epochCounter
            task.endedBy = "stopped"
            if task.personHas {
                self.endPersonControl(task, state: "browser_closed")
            }
            self.closeTaskPages(task, keepWatched: false)
            task.lastCommandEndedAt = nil
            self.updateKeepAwake(task)
            self.dropTaskIfDone(task)
        }
        self.listShown = false
        if let presence = self.presence {
            presence.hideList()
            presence.setMorePill(count: 0, accent: false)
            presence.chipVisible = false
            self.presenceHost?.hidePresence(presence)
        }
        self.debugEvents.append("offscreen: suspended (\(reason))")
    }

    /// The account is on screen again: its commands are claimed again.
    public func resumeOffscreen() {
        guard self.suspended else {
            return
        }
        self.suspended = false
        self.debugEvents.append("offscreen: resumed")
    }

    /// A page the person watches and types on is theirs for that moment: the bot's input there is refused
    /// (`person_typing`) rather than mixed into what they type.
    func refuseWhilePersonTypes(_ task: AgentTask, _ command: AgentBrowserCommand) async -> AgentBrowserResult? {
        guard self.offscreenActive, AgentBrowserSession.inputActions.contains(command.action), let page = task.browser, page.agentPageApp == nil, self.offscreenScreens?.isWatched(page) == true, let webView = page.agentPageWebView else {
            return nil
        }
        guard await AgentPage(webView: webView).personIsTyping() else {
            return nil
        }
        self.debugEvents.append("offscreen: refused \(command.action): the person is typing on the watched page")
        var result = AgentBrowserResult.failure("person_typing", "the person is typing on this page (they are watching it); your \(command.action) was not done so it does not mix with what they type. Wait a little and try again, or ask them in the chat.")
        result.url = webView.url?.absoluteString
        result.title = webView.title
        return result
    }

    /// The person has the task's page now: what the host refuses on an agent's page (the share sheet, passkeys,
    /// payments, the clipboard) is theirs to use while they have it **and** watch it (docs/relay-agent-tasks.md, "The
    /// chip and the list"); back on the stage the refusals return.
    func givePersonThePage(_ task: AgentTask, _ page: AgentPageHost) {
        guard self.offscreenActive, page.agentPageApp == nil else {
            return
        }
        if let previous = task.personControlPage, previous !== page {
            self.offscreenScreens?.setPersonHasPage(previous, false)
        }
        task.personControlPage = page
        self.updateRefusals(task)
    }

    /// The refusals of a person-held page follow whether it is watched.
    func updateRefusals(_ task: AgentTask) {
        guard let page = task.personControlPage, let offscreen = self.offscreenScreens else {
            return
        }
        offscreen.setPersonHasPage(page, task.personHas && offscreen.isWatched(page))
    }

    /// Actions that would type into a field the person may be typing in. Not `click`: a tap never mixes text, and
    /// refusing it left the bot stuck on a page the person had just used.
    static let inputActions: Set<String> = ["type", "press", "select", "set_checked"]

    /// The person gave the page back or put it away: their last typing there no longer refuses the bot's.
    func resetPersonInput(_ task: AgentTask) {
        guard let webView = task.browser?.agentPageWebView else {
            return
        }
        let page = AgentPage(webView: webView)
        Task { @MainActor in
            await page.resetPersonInput()
        }
    }

    /// Whether a command's result ends the person's task with the agent: the phone may sleep at once rather than after
    /// the gap. A step that failed on the page (a stale index, a field that took no text) does not: the bot's next
    /// command follows within seconds.
    static func endsTask(action: String, result: AgentBrowserResult) -> Bool {
        if action == "close" || action == "hand_over" {
            return true
        }
        let ending: Set<String> = ["denied", "stopped", "page_frozen", "page_crashed", "no_browser", "timeout", "cancelled", "not_allowed", "unavailable", "person_in_control", "app_restarted", "busy"]
        return ending.contains(result.error ?? "")
    }

    /// The host's notes about the page since the last command (`takeDialogs`) go into the result: as `dialogs`, and a
    /// note with a code (`[file_input_blocked]`, `[page_crashed]`) fails the result with that code.
    static func applyPageNotes(_ lines: [String], to result: inout AgentBrowserResult) {
        var codes: [String] = []
        let clean = lines.map { line -> String in
            guard line.hasPrefix("["), let end = line.firstIndex(of: "]") else {
                return line
            }
            let code = String(line[line.index(after: line.startIndex) ..< end])
            if !code.isEmpty, code.allSatisfy({ $0.isLetter || $0 == "_" }) {
                codes.append(code)
                return String(line[line.index(after: end)...]).trimmingCharacters(in: .whitespaces)
            }
            return line
        }
        result.extra["dialogs"] = clean
        result.outcome += " While nobody watched, the page raised (answered on the phone): " + clean.joined(separator: "; ") + "."
        guard !codes.isEmpty else {
            return
        }
        result.extra["blocked"] = codes
        if codes.contains("page_crashed") {
            result.ok = false
            result.error = "page_crashed"
            result.outcome = "The page crashed (its web content process ended) and was reloaded, or left blank if it kept crashing; what you did may be lost. Take a snapshot before going on. " + result.outcome
        } else if codes.contains("file_input_blocked") {
            result.ok = false
            result.error = "file_input_blocked"
            result.outcome = "The page opened a file picker; it was not shown because nobody watches this page and only the person may choose their files. Hand the page over (hand_over with a message saying which file to choose) instead. " + result.outcome
        }
    }

    // MARK: Popups

    /// How deep a task's page stack may go (the page and two windows over it): a 4th window is refused like a popup
    /// blocker's, and the bot's next result says so.
    static let maxStackDepth = 3

    /// Whether `opener` (a task's top page) may open another window.
    public func canOpenPopup(over opener: AgentPageHost) -> Bool {
        guard let task = self.owner(of: opener) else {
            return true
        }
        return task.pageStack.count + 1 < AgentBrowserSession.maxStackDepth
    }

    /// A window the page tried to open was refused (`canOpenPopup` false): the bot's next result says so.
    public func popupRefused(over opener: AgentPageHost, url: String) {
        guard let task = self.owner(of: opener) else {
            return
        }
        self.taskNotes[task.key, default: []].append("a window the page tried to open (\(url.prefix(120))) was blocked: this task already has \(AgentBrowserSession.maxStackDepth) windows open; close one (close, or the page's own close button) first")
        self.debugEvents.append("offscreen: refused a 4th window for task \(task.key.id)")
    }

    func takeTaskNotes(_ task: AgentTask) -> [String] {
        return self.taskNotes.removeValue(forKey: task.key) ?? []
    }

    // MARK: Watching

    /// The page is one of a task's (the one commands act on, or an opener under a popup), not an app: what it loads is
    /// the bot's browsing, never the person's (an OAuth callback landing in the opener while the popup is in front
    /// included).
    public func isAgentPage(_ page: AgentPageHost) -> Bool {
        guard self.offscreenActive, page.agentPageApp == nil else {
            return false
        }
        return self.owner(of: page) != nil
    }

    /// A task's page opened a window (a sign-in popup) on the stage: the task's commands act on it until it closes,
    /// then on the opener again. A popup of the watched page stays with it.
    public func agentPageOpened(_ page: AgentPageHost, opener: AgentPageHost) {
        guard let task = self.orderedTasks.first(where: { $0.browser === opener }) else {
            return
        }
        task.pageStack.append(AgentTask.WeakPage(page: opener))
        self.removeBar(task)
        self.removeCover(task)
        task.browser = page
        self.showBar(task, on: page)
        self.debugEvents.append("offscreen: the page of task \(task.key.id) opened a window; commands act on it")
        self.updatePresence()
    }

    /// A page of a task's closed itself (a popup's `window.close()`, ✕ while watched): the opener is the task's page
    /// again, if there is one.
    public func agentPageClosed(_ page: AgentPageHost) {
        for task in self.orderedTasks {
            task.pageStack.removeAll { $0.page == nil || $0.page === page }
            guard task.browser === page else {
                continue
            }
            self.removeBar(task)
            self.removeCover(task)
            self.removeRequestCard(task)
            task.browser = task.pageStack.popLast()?.page
            if let opener = task.browser {
                self.showBar(task, on: opener)
                self.debugEvents.append("offscreen: the window closed; commands act on its opener")
            } else if task.personHas {
                self.endPersonControl(task, state: "browser_closed")
            }
            self.dropTaskIfDone(task)
        }
        self.updatePresence()
    }

    /// The host put the watched page back on the stage itself (it left the navigation some other way).
    public func agentPageWentOffscreen(_ page: AgentPageHost) {
        if let task = self.owner(of: page) {
            self.removeRequestCard(task)
            self.updateRefusals(task)
        }
        page.agentPageWebView?.scrollView.scrollsToTop = false
        self.updatePresence()
    }

    /// The focus task's page's web view (offscreen or watched), for DEBUG tools.
    public var agentPageWebView: WKWebView? {
        guard let page = self.focusTask()?.browser, page.agentPageApp == nil else {
            return nil
        }
        return page.agentPageWebView
    }

    /// The page web view of a task by key (DEBUG tools).
    public func agentPageWebView(task id: String) -> WKWebView? {
        guard let page = self.task(id: id)?.browser, page.agentPageApp == nil else {
            return nil
        }
        return page.agentPageWebView
    }

    /// The task whose page the person watches now (any page of its stack), if any.
    func watchedTask() -> AgentTask? {
        guard self.offscreenActive, let offscreen = self.offscreenScreens else {
            return nil
        }
        return self.orderedTasks.first { task in task.pages.contains { offscreen.isWatched($0) } }
    }

    /// Whether the person watches an agent's page now.
    public var isWatchingAgentPage: Bool {
        return self.watchedTask() != nil
    }

    /// The task the chip shows in front: the one needing the person (the oldest request), else the one working most
    /// recently.
    func frontTask() -> AgentTask? {
        let live = self.presenceTasks()
        if let needing = live.filter({ $0.attentionPending || $0.handOver != nil }).min(by: { ($0.attentionSince ?? $0.handOver?.since ?? .distantFuture) < ($1.attentionSince ?? $1.handOver?.since ?? .distantFuture) }) {
            return needing
        }
        return live.max { $0.lastActivity < $1.lastActivity }
    }

    /// The tasks the chip and the list show: those with a website page.
    func presenceTasks() -> [AgentTask] {
        return self.orderedTasks.filter { task in
            guard let page = task.browser else { return false }
            return page.agentPageApp == nil
        }
    }

    /// The chip's tap with one task, a row's tap, a notification's tap: the task's page, shown as the host's browser,
    /// with its bar (and the request card during a hand-over). The attention ends: the person opened it. Another task
    /// watched meanwhile goes back on the stage first and settles (at most 1.5 s).
    @discardableResult
    public func watchAgentPage() -> Bool {
        guard let task = self.frontTask() ?? self.focusTask() else {
            return false
        }
        return self.watch(task)
    }

    /// Watches a task by key (`<bot>/<task>`); false when there is no such task or it has no page.
    @discardableResult
    public func watchAgentPage(task id: String) -> Bool {
        guard let task = self.task(id: id) else {
            return false
        }
        return self.watch(task)
    }

    @discardableResult
    func watch(_ task: AgentTask) -> Bool {
        guard self.offscreenActive, let page = task.browser, page.agentPageApp == nil, let offscreen = self.offscreenScreens else {
            return false
        }
        self.hideList()
        if offscreen.isWatched(page) {
            return true
        }
        if let other = self.watchedTask(), other !== task {
            // One page is watched at a time: the other goes back and settles, then this one is pushed.
            self.unwatch(other)
            Task { @MainActor [weak self, weak task] in
                guard let self else { return }
                for _ in 0 ..< 30 {
                    guard let otherPage = other.browser, offscreen.isInTransit(otherPage) else { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if let task {
                    _ = self.watchNow(task)
                }
            }
            return true
        }
        return self.watchNow(task)
    }

    private func watchNow(_ task: AgentTask) -> Bool {
        guard let page = task.browser, page.agentPageApp == nil, let offscreen = self.offscreenScreens else {
            return false
        }
        if offscreen.isWatched(page) {
            return true
        }
        guard offscreen.watch(page, stage: self.stage) else {
            return false
        }
        self.debugEvents.append("offscreen: the person watches task \(task.key.id)")
        page.agentPageWebView?.scrollView.scrollsToTop = true
        task.bar?.showsMinimize = true
        self.stopAttention(task)
        if task.handOver != nil {
            self.showRequestCard(task)
        }
        self.updateRefusals(task)
        self.updatePresence()
        // Again once the push has settled: the pill goes under the page's header.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.updatePresence()
        }
        return true
    }

    /// The watched page goes back offscreen (the bar's ⌄, the browser's minimize): the agent goes on.
    public func unwatchAgentPage() {
        guard let task = self.watchedTask() else {
            return
        }
        self.unwatch(task)
    }

    func unwatch(_ task: AgentTask) {
        guard self.offscreenActive, let offscreen = self.offscreenScreens, let page = task.pages.first(where: { offscreen.isWatched($0) }) else {
            return
        }
        self.removeRequestCard(task)
        self.resetPersonInput(task)
        offscreen.unwatch(page, stage: self.stage)
        page.agentPageWebView?.scrollView.scrollsToTop = false
        if task.personControlPage === page {
            // Back on the stage, a person-held page refuses again what an agent's page refuses.
            offscreen.setPersonHasPage(page, false)
        }
        self.debugEvents.append("offscreen: task \(task.key.id) went back offscreen")
        self.updatePresence()
    }

    // MARK: The chip and the list

    func presenceOverlay() -> AgentPresenceOverlay {
        if let presence = self.presence {
            return presence
        }
        let overlay = AgentPresenceOverlay(frame: UIScreen.main.bounds)
        overlay.chip.onTap = { [weak self] in
            guard let self, let presence = self.presence else { return }
            // A put-away question first; else with one task, watch it; else the list.
            if presence.restorePutAwayCards() {
                return
            }
            let live = self.presenceTasks()
            if live.count <= 1, self.cloudRemoteStates().isEmpty {
                self.watchAgentPage()
            } else {
                self.showList()
            }
        }
        overlay.chip.onMenu = { [weak self] action, key in
            // A task in the cloud (the hand-off's menu).
            if self?.cloudPerform(action, key: key) == true {
                return
            }
            // The task the menu was opened on; the front task only if the chip named none.
            guard let self, let task = self.task(id: key) ?? (key.isEmpty ? self.frontTask() : nil) else { return }
            self.perform(action, on: task)
        }
        overlay.onRowAction = { [weak self] id, action in
            if self?.cloudPerform(action, key: id) == true {
                return
            }
            guard let self, let task = self.task(id: id) else { return }
            self.perform(action, on: task)
        }
        overlay.onStopAll = { [weak self] in
            self?.hideList()
            self?.stop(forget: false)
        }
        overlay.onListDismissed = { [weak self] in
            self?.listShown = false
            self?.updatePresence()
        }
        overlay.onMorePill = { [weak self] in
            self?.showList()
        }
        if let place = self.presenceHost?.chipPlace {
            overlay.setChipPlace(leading: place.leading, heightShare: place.heightShare)
        }
        overlay.onChipMoved = { [weak self] leading, share in
            self?.presenceHost?.chipPlace = (leading, share)
        }
        overlay.onCardsChanged = { [weak self] in
            self?.updatePresence()
        }
        overlay.island.onTap = { [weak self] in
            self?.islandTapped()
        }
        overlay.island.onOpen = { [weak self] in
            self?.islandTapped()
        }
        overlay.island.onCollapse = { [weak self] in
            self?.collapseIsland()
        }
        overlay.island.menuProvider = { [weak self] in
            return self?.islandMenu()
        }
        self.presence = overlay
        return overlay
    }

    private func perform(_ action: AgentPresenceMenuAction, on task: AgentTask) {
        switch action {
        case .watch:
            self.watch(task)
        case .takeOver:
            self.watch(task)
            self.takeOver(task)
        case .stop:
            self.hideList()
            self.stop(task)
        case .stopAndForget:
            self.hideList()
            self.stopBot(task.bot.botUserId, forget: true)
        case .keepOnPhone:
            self.cloudKeepOnPhone(task)
        case .bringBack:
            break
        }
    }

    /// Opens the task list (the chip's tap with two tasks or more; the "more" pill while watching).
    @discardableResult
    public func showList() -> Bool {
        guard self.offscreenActive, !self.presenceTasks().isEmpty || !self.cloudRemoteStates().isEmpty else {
            return false
        }
        self.listShown = true
        self.updatePresence()
        for task in self.presenceTasks() {
            self.refreshThumbnail(task, force: true)
        }
        return true
    }

    public func hideList() {
        guard self.listShown else {
            return
        }
        self.listShown = false
        self.presence?.hideList()
        self.updatePresence()
    }

    /// One task as the chip and a row show it.
    func presenceState(_ task: AgentTask) -> AgentPresenceState {
        var state = AgentPresenceState(botName: task.botName)
        state.key = task.key.id
        state.title = task.title
        // The site as the person tells pages apart: the host, with the port when it is not the default.
        if let url = task.browser?.agentPageWebView?.url, let host = url.host {
            state.site = url.port.map { "\(host):\($0)" } ?? host
        }
        state.working = task.executing
        state.activity = task.executing ? task.activity : (task.cloudFallback.map { self.strings(task).cloudFallback($0) } ?? "")
        state.awake = task.keepAwake != nil
        state.attention = task.handOver != nil ? task.handOverMessage : nil
        state.personHasPage = task.takenOverSince != nil
        state.forgettable = self.permissions.alwaysAllowed.contains(task.bot.botUserId)
        state.strings = self.strings(task)
        return state
    }

    /// The chip, the list, the "more" pill, the cards and the overlay follow the session: the chip shows while a task
    /// has an offscreen page and none is watched (or a question waits); while one is watched, the pill names the
    /// others.
    func updatePresence() {
        // The Live Activity follows every task, watched or not, with or without a presence host: before the guards.
        self.activityChanged(.changed)
        let active = self.islandActive
        if self.lastIslandActive != active {
            self.lastIslandActive = active
            AgentBrowserSession.islandActiveChanged?(self)
        }
        guard let host = self.presenceHost else {
            _ = AgentBrowserSession.islandStatusBar?(self, RelayIslandModel(tasks: []), self.islandStrings())
            return
        }
        guard self.offscreenActive else {
            _ = AgentBrowserSession.islandStatusBar?(self, RelayIslandModel(tasks: []), self.islandStrings())
            if let presence = self.presence {
                host.hidePresence(presence)
            }
            return
        }
        self.cloudFollowPages()
        let live = self.presenceTasks()
        // Tasks whose pages the cloud holds (docs/relay-cloud-handoff.md): in the chip's stack and the list, after these.
        let remote = self.cloudRemoteStates()
        let watched = self.watchedTask()
        // A question the person swiped away waits behind the chip, with or without a page (the first command's
        // permission comes before any page): the chip is how it comes back.
        let waitingQuestion = self.presence?.hasPutAwayCards ?? false
        // Phase 3 (docs/relay-browser-v2.md, 3.2): the island replaces the chip, its stack and the "more" pill.
        let usesIsland = AgentBrowserSession.usesIsland
        let chipShown = !usesIsland && (((!live.isEmpty || !remote.isEmpty) && watched == nil) || waitingQuestion)
        let others = live.filter { $0 !== watched }
        let pillCount = watched != nil && !usesIsland ? others.count : 0
        // The code questions' cards (the permission question is an alert of its own, docs/relay-consent-alert.md).
        let cards = !self.evalPrompts.isEmpty
        let anyAttention = self.orderedTasks.contains { $0.attentionPending }
        var island = usesIsland ? self.islandModel(remoteStates: remote) : RelayIslandModel(tasks: [])
        // QA 2026-12-14: the app shows it as Telegram's in-call status bar (the navigation bars move down, nothing is
        // covered) where it can; the floating island stays only where it can't (a call holds that bar).
        var shownAsStatusBar = false
        if usesIsland, AgentBrowserSession.islandStatusBar?(self, island, self.islandStrings()) == true {
            island = RelayIslandModel(tasks: [])
            shownAsStatusBar = true
        } else if !usesIsland {
            _ = AgentBrowserSession.islandStatusBar?(self, RelayIslandModel(tasks: []), self.islandStrings())
        }
        if !chipShown, !cards, pillCount == 0, island.mode == .hidden, !waitingQuestion, !(self.presence?.attentionShown ?? false), !anyAttention, !(self.presence?.toastShown ?? false) {
            self.listShown = false
            if let presence = self.presence {
                presence.hideList()
                presence.chipVisible = false
                presence.setMorePill(count: 0, accent: false)
                presence.updateIsland(island, strings: self.islandStrings())
                host.hidePresence(presence)
            }
            if shownAsStatusBar {
                // The strip still follows the tasks (working → waiting) as the island does.
                self.scheduleIslandRefresh(remote: remote)
            }
            return
        }
        let overlay = self.presenceOverlay()
        if let front = self.frontTask() ?? live.first {
            var state = self.presenceState(front)
            state.pendingQuestion = waitingQuestion
            if waitingQuestion, live.isEmpty || watched != nil {
                state.activity = state.strings.waitingForAnswer
            }
            overlay.chip.update(state)
            overlay.chip.forgettable = state.forgettable
            if let image = front.thumbnail {
                overlay.chip.setThumbnail(image)
            }
        } else if let first = remote.first, !waitingQuestion {
            overlay.chip.update(first)
            overlay.chip.forgettable = first.forgettable
        }
        let stackStates = ([self.frontTask()].compactMap { $0 } + live.filter { $0 !== self.frontTask() }).map { self.presenceState($0) } + remote
        overlay.chip.setStack(stackStates, accent: live.filter { $0.attentionPending || $0.handOver != nil }.count > 0 && live.count > 1)
        overlay.chipVisible = chipShown && !self.listShown
        overlay.setMorePill(count: pillCount, accent: others.contains { $0.attentionPending || $0.handOver != nil }, strings: self.islandStrings())
        overlay.updateIsland(island, strings: self.islandStrings())
        self.scheduleIslandRefresh(remote: remote)
        if let watched, let webView = watched.browser?.agentPageWebView, webView.window != nil {
            // The page starts under the browser's header: its top plus the scroll view's top inset.
            let frame = webView.convert(webView.bounds, to: nil)
            overlay.morePillTop = frame.minY + webView.scrollView.adjustedContentInset.top + 8.0
        } else {
            overlay.morePillTop = nil
        }
        if self.listShown, !live.isEmpty || !remote.isEmpty {
            overlay.showList(live.map { task -> AgentPresenceRow in
                AgentPresenceRow(state: self.presenceState(task), thumbnail: task.thumbnail, watched: task === watched)
            } + remote.map { AgentPresenceRow(state: $0, thumbnail: nil, watched: false) }, anchor: watched == nil ? .chip : .pill)
        } else {
            self.listShown = false
            overlay.hideList()
        }
        host.showPresence(overlay)
    }

    /// The task's picture after each of its commands (a small `takeSnapshot`, ~30–50 ms): only for the front card and,
    /// while the list is open, its rows.
    func refreshThumbnail(_ task: AgentTask, force: Bool = false) {
        guard self.offscreenActive, let presence = self.presence, let webView = task.browser?.agentPageWebView else {
            return
        }
        guard force || self.listShown || (presence.chipVisible && self.frontTask() === task) else {
            return
        }
        let epoch = task.epoch
        let now = ProcessInfo.processInfo.systemUptime
        guard task.thumbnailRequest != epoch, force || task.thumbnail == nil || now - task.thumbnailTime >= 0.6 else { return }
        task.thumbnailTime = now
        task.thumbnailRequest = epoch
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        configuration.snapshotWidth = 90
        webView.takeSnapshot(with: configuration) { [weak self, weak task, weak webView] image, _ in
            MainActor.assumeIsolated {
                guard let task, task.thumbnailRequest == epoch else { return }
                task.thumbnailRequest = nil
                guard let self, let image, let webView, task.epoch == epoch,
                      task.browser?.agentPageWebView === webView else { return }
                task.thumbnail = image
                if self.frontTask() === task {
                    self.presence?.chip.setThumbnail(image)
                }
                if self.listShown {
                    self.presence?.updateRowThumbnail(key: task.key.id, image: image)
                }
            }
        }
    }

    /// The person is told a page was evicted: the chip says so for 4 s and VoiceOver announces it.
    func announceEviction(_ task: AgentTask) {
        let text = self.strings(task).closedToMakeRoom(task.label)
        self.presenceOverlay().showToast(text, seconds: 4.0)
        UIAccessibility.post(notification: .announcement, argument: text)
        self.updatePresence()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) { [weak self] in
            self?.updatePresence()
        }
    }

    // MARK: Attention

    /// The task's bot needs the person and its page is offscreen: the chip glows, the screen's edges glow, one haptic,
    /// and a notification when Relay is in the background (now or later, once). The glow is an OR over tasks.
    func startAttention(_ task: AgentTask) {
        guard !task.attentionPending else {
            return
        }
        task.attentionPending = true
        task.attentionNotified = false
        task.attentionSince = Date()
        let overlay = self.presenceOverlay()
        self.updatePresence()
        overlay.attention(true)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        self.debugEvents.append("attention: \(task.label) needs the person (haptic)")
        UIAccessibility.post(notification: .announcement, argument: self.strings(task).notifyNeedsYouTitle(task.label))
        // The glow is not forever: after this the chip still says "Needs you", quietly.
        let id = task.handOver?.id
        DispatchQueue.main.asyncAfter(deadline: .now() + self.attentionTimeout) { [weak self, weak task] in
            guard let self, let task, task.handOver?.id == id else { return }
            self.debugEvents.append("attention: timed out")
            self.stopAttention(task)
        }
        if AgentBrowserSession.applicationState() == .background {
            self.notifyAttention(task)
        }
    }

    func notifyAttention(_ task: AgentTask) {
        guard task.attentionPending, !task.attentionNotified, let host = self.presenceHost, let handOver = task.handOver else {
            return
        }
        task.attentionNotified = true
        let strings = self.strings(task)
        host.notifyPerson(id: "relay-agent-\(handOver.id)", title: strings.notifyNeedsYouTitle(task.label), body: task.handOverMessage ?? strings.notifyNeedsYouBody, userInfo: ["relayAgentAccount": self.account.rawValue, "relayAgentTask": task.key.id])
        self.debugEvents.append("attention: notification posted for task \(task.key.id)")
    }

    func stopAttention(_ task: AgentTask) {
        guard task.attentionPending else {
            return
        }
        task.attentionPending = false
        task.attentionSince = nil
        if !self.orderedTasks.contains(where: { $0.attentionPending }) {
            self.presence?.attention(false)
        }
        if let handOver = task.handOver {
            self.presenceHost?.withdrawNotification(id: "relay-agent-\(handOver.id)")
        }
    }

    /// The person opened a notification about a task (Relay's notification response): it is watched; when it is
    /// gone, the list opens.
    @discardableResult
    public func openFromNotification(task id: String) -> Bool {
        if let task = self.task(id: id), task.browser != nil {
            self.debugEvents.append("notification: watching task \(id)")
            return self.watch(task)
        }
        self.debugEvents.append("notification: task \(id) is gone; the list opens")
        return self.showList()
    }

    // MARK: The request card

    func showRequestCard(_ task: AgentTask) {
        guard task.requestCard == nil, let handOver = task.handOver, let page = task.browser, let webView = page.agentPageWebView else {
            return
        }
        if task.bar == nil {
            self.showBar(task, on: page)
        }
        if let bar = task.bar, bar.isDocked, task.dockedOn === page {
            // Docked under the page (docs/relay-browser-v2.md, 1.1): the dock is the request («Ваш ход», the message,
            // «Готово» / «Не могу»), nothing covers the page, and the field is spotlit above it.
            bar.isHidden = false
            bar.showHandOver(reason: task.handOverMessage ?? "", canDecline: task.handOverCanDecline, confirm: task.handOverConfirm, site: webView.url?.host ?? "")
            let bot = handOver.bot
            Task { @MainActor [weak self, weak bar] in
                guard let image = await self?.presenceHost?.botAvatar(botUserId: bot) else { return }
                bar?.setAvatar(image)
            }
            self.pointAtHandOverElement(task)
            return
        }
        let container = page.agentPageContainerView
        let card = AgentRequestCard(botName: task.label, message: task.handOverMessage ?? "", site: webView.url?.host ?? "", canDecline: task.handOverCanDecline, avatar: nil, strings: self.strings(task))
        card.onDone = { [weak self, weak task] in
            guard let self, let task else { return }
            self.finishHandOver(task)
        }
        card.onCant = { [weak self, weak task] in
            guard let self, let task else { return }
            self.declineHandOver(task)
        }
        card.onStop = { [weak self, weak task] in
            guard let self, let task else { return }
            self.stop(task)
        }
        card.onPlacementChanged = { [weak card, weak container, weak webView] in
            guard let card, let container, let webView else { return }
            UIView.animate(withDuration: 0.25) {
                card.layout(in: container, pageFrame: webView.convert(webView.bounds, to: container), bottomInset: 0.0)
            }
        }
        container.addSubview(card)
        card.layout(in: container, pageFrame: webView.convert(webView.bounds, to: container), bottomInset: 0.0)
        // Again once the page's screen has finished appearing (a push moves the web view under it).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak card] in
            card?.onPlacementChanged?()
        }
        task.requestCard = card
        // The bar's hand-over form would say the same: the card has the actions.
        task.bar?.isHidden = true
        let bot = handOver.bot
        Task { @MainActor [weak self, weak card] in
            guard let image = await self?.presenceHost?.botAvatar(botUserId: bot) else { return }
            card?.setAvatar(image)
        }
        self.pointAtHandOverElement(task)
    }

    func removeRequestCard(_ task: AgentTask) {
        task.requestCard?.removeFromSuperview()
        task.requestCard = nil
        task.bar?.isHidden = false
        if let webView = task.browser?.agentPageWebView {
            let page = AgentPage(webView: webView)
            Task { @MainActor in
                await page.clearSpotlight()
            }
        }
    }

    /// Spotlights the element the bot pointed at (its index from the last observation: an orange ring and a dim) and
    /// brings it into the middle of the page, which ends above the dock (docs/relay-browser-v2.md, 1.4). A target the
    /// page script cannot reach (a frame of another site) gets the old ring; the dock carries the message either way.
    func pointAtHandOverElement(_ task: AgentTask) {
        guard let index = task.handOverIndex, let webView = task.browser?.agentPageWebView else {
            return
        }
        let page = AgentPage(webView: webView)
        Task { @MainActor [weak task] in
            // A question to allow a step rings the button in the agent's purple; a hand-over the field in orange.
            let color = task?.handOverConfirm != nil ? AgentPage.ringColor : "#FF9F0A"
            if !(await page.spotlight(index, color: color)) {
                await page.scrollIntoView(index)
                await page.highlight(index)
            }
            // The card goes to the other half from the element, so it never covers what the person must use.
            if let span = await page.elementSpan(index), let card = task?.requestCard {
                card.place(atBottom: (span.top + span.bottom) / 2.0 < 0.5)
            }
        }
    }

    /// The request card's text (DEBUG): the watched task's, else any.
    public var requestCardText: String? {
        return (self.watchedTask()?.requestCard ?? self.orderedTasks.compactMap { $0.requestCard }.first)?.debugText
    }

    // MARK: The cap and eviction (docs/relay-agent-tasks.md, "The cap and eviction")

    /// N now: the build's constant (or the DEBUG override), one lower for 10 minutes after a memory warning.
    public var effectiveMaxLivePages: Int {
        var cap = self.maxLivePagesOverride ?? AgentBrowserSession.maxLivePages
        if let until = self.memoryWarningUntil, until > Date() {
            cap -= 1
        }
        return max(1, cap)
    }

    /// The tasks with a live website page (popups count with their stack).
    func liveTasks() -> [AgentTask] {
        return self.orderedTasks.filter { $0.browser != nil && $0.browser?.agentPageApp == nil }
    }

    /// A live task that may be closed to make room: no command of it runs or waits, no question of it is up, the person
    /// does not have its page, no page of its stack is watched or in transit, and its last command ended at least
    /// `evictableAfter` ago.
    func isEvictable(_ task: AgentTask) -> Bool {
        guard task.browser != nil, task.runningCommand == nil, task.queue.isEmpty, !task.personHas, !self.hasPrompt(of: task) else {
            return false
        }
        if let offscreen = self.offscreenScreens, task.pages.contains(where: { offscreen.isWatched($0) || offscreen.isInTransit($0) }) {
            return false
        }
        let last = task.lastCommandEndedAt ?? task.lastActivity
        return Date().timeIntervalSince(last) >= self.evictableAfter
    }

    /// Why a page cannot be made: the bot is at its own cap (`bot_limit`: N − 1 while another bot has a live page),
    /// or the phone is full and nothing can be evicted (`device_full`).
    enum CapRefusal: String {
        case botLimit = "bot_limit"
        case deviceFull = "device_full"
    }

    /// The per-bot cap now: N − 1 while another bot has a live page (one bot never takes every slot from another);
    /// a bot alone may use all N.
    func perBotCap(for bot: String, among live: [AgentTask]) -> Int {
        let cap = self.effectiveMaxLivePages
        let othersLive = live.contains { $0.bot.botUserId != bot }
        return cap > 1 && othersLive ? cap - 1 : cap
    }

    /// How the page `task` needs can be made.
    enum RoomPlan {
        case free
        case evict(AgentTask)
        /// A page of a bot over its share (more than N − 1 while another bot needs one): closed now if no command of
        /// it runs, else when its command ends (at most `overShareWait`).
        case evictOverShare(AgentTask)
        case refused(CapRefusal)
    }

    /// May give up its page to a bot that needs one while its own bot holds more than N − 1 (no idle rule): not
    /// person-held, not watched or in transit, no question up. A running command is waited for.
    func mayYieldOverShare(_ task: AgentTask) -> Bool {
        guard task.browser != nil, task.browser?.agentPageApp == nil, !task.personHas, !self.hasPrompt(of: task) else {
            return false
        }
        if let offscreen = self.offscreenScreens, task.pages.contains(where: { offscreen.isWatched($0) || offscreen.isInTransit($0) }) {
            return false
        }
        return true
    }

    /// The page `task` needs: there is room, an evictable task can give it, or a bot over its share gives one
    /// (docs/relay-agent-tasks.md, "The cap and eviction").
    func roomPlan(for task: AgentTask) -> RoomPlan {
        guard task.browser == nil || task.browser?.agentPageApp != nil else {
            return .free
        }
        let cap = self.effectiveMaxLivePages
        let live = self.liveTasks().filter { $0 !== task }
        let bot = task.bot.botUserId
        let own = live.filter { $0.bot.botUserId == bot }
        let needGlobal = live.count >= cap
        let needBot = own.count >= self.perBotCap(for: bot, among: live)
        if !needGlobal, !needBot {
            return .free
        }
        let oldest: (AgentTask, AgentTask) -> Bool = { ($0.lastCommandEndedAt ?? $0.lastActivity) < ($1.lastCommandEndedAt ?? $1.lastActivity) }
        let victim: AgentTask?
        if needBot {
            // The bot at its own cap can only give up one of its own pages.
            victim = own.filter { self.isEvictable($0) }.min(by: oldest)
        } else {
            // The phone is full: the bot holding the most pages gives one up first (the requester's own on a tie),
            // its oldest evictable one.
            let held = Dictionary(grouping: live, by: { $0.bot.botUserId }).mapValues { $0.count }
            let evictable = live.filter { self.isEvictable($0) }
            victim = evictable.min { a, b in
                let ha = held[a.bot.botUserId] ?? 0, hb = held[b.bot.botUserId] ?? 0
                if ha != hb {
                    return ha > hb
                }
                let oa = a.bot.botUserId == bot, ob = b.bot.botUserId == bot
                if oa != ob {
                    return oa
                }
                return oldest(a, b)
            }
        }
        if let victim {
            return .evict(victim)
        }
        if needBot {
            return .refused(.botLimit)
        }
        // The per-bot limit, enforced lazily: a bot that took more than N − 1 pages while alone gives up its least
        // recently used one beyond N − 1 now that another bot needs a page, busy or not (its command is waited for).
        let lru: (AgentTask, AgentTask) -> Bool = { $0.lastActivity < $1.lastActivity }
        let perBot = cap > 1 ? cap - 1 : cap
        let overShare = Dictionary(grouping: live.filter { $0.bot.botUserId != bot }, by: { $0.bot.botUserId }).values
            .filter { $0.count > perBot }
            .compactMap { $0.filter { self.mayYieldOverShare($0) }.min(by: lru) }
        if let over = overShare.min(by: lru) {
            return .evictOverShare(over)
        }
        return .refused(.deviceFull)
    }

    func canMakeRoom(for task: AgentTask) -> CapRefusal? {
        if case .refused(let refusal) = self.roomPlan(for: task) {
            return refusal
        }
        return nil
    }

    /// Makes room, re-planning until there is (the caller then makes its page in the same main-actor turn): another task
    /// may take a slot freed while this one waited for an over-share command, so each eviction is followed by a fresh
    /// look. The over-share wait is `overShareWait` in all.
    func makeRoom(for task: AgentTask) async -> CapRefusal? {
        let deadline = Date().addingTimeInterval(self.overShareWait)
        while true {
            switch self.roomPlan(for: task) {
            case .free:
                return nil
            case .evict(let victim):
                self.evictTask(victim)
            case .evictOverShare(let victim):
                // Evicts (at once, after its command, or at the deadline), or finds it may not: then the next plan
                // leaves it out.
                _ = await self.evictOverShare(victim, wait: max(0.0, deadline.timeIntervalSinceNow))
            case .refused(let refusal):
                return refusal
            }
        }
    }

    /// Closes a page of a bot over its share: at once when no command of it runs, else when the running one ends (its
    /// queue stays: the next command hears `task_closed: evicted`), or after `overShareWait` regardless.
    private func evictOverShare(_ victim: AgentTask, wait: TimeInterval) async -> Bool {
        self.debugEvents.append("cap: task \(victim.key.id) is over its bot's share; evicting it\(victim.runningCommand != nil ? " when its command ends" : "")")
        guard victim.runningCommand != nil else {
            self.evictTask(victim)
            return true
        }
        victim.evictAfterCommand = true
        let end = Date().addingTimeInterval(wait)
        while victim.browser != nil, victim.evictAfterCommand, Date() < end {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if victim.evictAfterCommand {
            victim.evictAfterCommand = false
            guard victim.browser != nil else {
                return true
            }
            guard self.mayYieldOverShare(victim) else {
                return false
            }
            self.evictTask(victim)
        }
        return victim.browser == nil
    }

    /// Closes an evictable task's pages to make room; its next command hears `task_closed: evicted` with its last
    /// address. The bot's permission stays (for the idle close window).
    func evictTask(_ task: AgentTask) {
        let url = task.browser?.agentPageWebView?.url?.absoluteString ?? ""
        self.evicted[task.key] = (url: url, at: Date())
        self.botEvictedAt[task.bot.botUserId] = Date()
        self.epochCounter += 1
        task.epoch = self.epochCounter
        task.endedBy = "closed"
        self.closeTaskPages(task, keepWatched: false)
        task.lastCommandEndedAt = nil
        self.updateKeepAwake(task)
        self.debugEvents.append("cap: evicted task \(task.key.id) (\(url)) to make room")
        self.announceEviction(task)
        self.dropTaskIfDone(task)
        // Old memory goes.
        self.evicted = self.evicted.filter { Date().timeIntervalSince($0.value.at) < 600.0 }
    }

    /// `busy` with its `reason`: `bot_limit` (this bot has as many pages as one bot may while another bot browses:
    /// it should finish or close one of its own) or `device_full` (the phone runs N pages and none can close now: try
    /// again later). Counts only: never other bots' names, titles or sites.
    func busyResult(_ reason: CapRefusal, bot: String) -> AgentBrowserResult {
        let cap = self.effectiveMaxLivePages
        let live = self.liveTasks()
        var result: AgentBrowserResult
        switch reason {
        case .botLimit:
            let own = live.filter { $0.bot.botUserId == bot }.count
            let othersLive = live.contains { $0.bot.botUserId != bot }
            let limit = othersLive ? "as many as one bot may while another bot is browsing there" : "as many as the phone allows (\(cap))"
            result = .failure("busy", "you already have \(own) pages open on the person's phone, \(limit); finish or close one of your other jobs (close, or close {all: true}) before opening another")
            result.extra["your_pages"] = own
        case .deviceFull:
            result = .failure("busy", "the person's phone is running as many browser tasks as it allows (\(cap)); try again in a minute")
            result.extra["retry_after_s"] = 30
        }
        result.extra["reason"] = reason.rawValue
        result.extra["tasks_running"] = live.count
        return result
    }

    /// A memory warning: every evictable page closes, and N is one lower for 10 minutes.
    public func handleMemoryWarning() {
        self.memoryWarningUntil = Date().addingTimeInterval(600.0)
        var closed = 0
        for task in self.liveTasks() where self.isEvictable(task) {
            self.evictTask(task)
            closed += 1
        }
        self.debugEvents.append("memory warning: closed \(closed) idle page\(closed == 1 ? "" : "s"); N is \(self.effectiveMaxLivePages) for 10 minutes")
    }

    // MARK: Keep awake

    /// Holds the phone awake while the task works: a command claimed, queued or running, or the last one ended less
    /// than `keepAwakeGap` ago; never while the person has its page, in the background, or after the task ended. Each
    /// task holds its own token (`AgentKeepAwake` counts them).
    func updateKeepAwake(_ task: AgentTask) {
        let active = AgentBrowserSession.applicationState() != .background
        let recent = task.lastCommandEndedAt.map { Date().timeIntervalSince($0) < self.keepAwakeGap } ?? false
        // The whole run: a command acting on the page, and the model's thinking between commands (the gap). A command
        // waiting for the permission does not start it: a bot the person has not allowed never keeps the screen on.
        // A command still running after Stop does not count: Stop ends the task at once.
        let working = (task.executing && task.executingEpoch == task.epoch) || recent
        // Also in Low Power Mode: the owner's explicit wish (a lock mid-task loses the task), bounded by the gap.
        let wanted = working && active && !task.personHas && self.tasks[task.key] === task
        if wanted, task.keepAwake == nil {
            task.keepAwake = AgentKeepAwake.shared.acquire("agent \(task.label)")
            self.awakeLog.append("\(AgentBrowserSession.clock()) awake: held (\(task.key.id))")
        } else if !wanted, let token = task.keepAwake {
            token.release()
            task.keepAwake = nil
            self.awakeLog.append("\(AgentBrowserSession.clock()) awake: released (\(task.key.id), \(!active ? "background" : task.personHas ? "the person has the page" : "idle"))")
        }
        if self.awakeLog.count > 40 {
            self.awakeLog.removeFirst(self.awakeLog.count - 40)
        }
        task.keepAwakeTimer?.invalidate()
        task.keepAwakeTimer = nil
        if wanted, task.runningCommand == nil, task.queue.isEmpty, let ended = task.lastCommandEndedAt {
            let left = max(0.5, self.keepAwakeGap - Date().timeIntervalSince(ended) + 0.1)
            task.keepAwakeTimer = Foundation.Timer.scheduledTimer(withTimeInterval: left, repeats: false) { [weak self, weak task] _ in
                MainActor.assumeIsolated {
                    guard let self, let task else { return }
                    self.updateKeepAwake(task)
                    self.updatePresence()
                }
            }
        }
    }

    func updateKeepAwake() {
        for task in self.orderedTasks {
            self.updateKeepAwake(task)
        }
    }

    static func clock() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }

    /// A task page nobody drove for `idlePageClose` closes (unless the person has it or watches it).
    func scheduleIdleClose(_ task: AgentTask) {
        task.idleCloseTimer?.invalidate()
        guard self.offscreenActive, task.browser != nil else {
            return
        }
        task.idleCloseTimer = Foundation.Timer.scheduledTimer(withTimeInterval: self.idlePageClose, repeats: false) { [weak self, weak task] _ in
            MainActor.assumeIsolated {
                guard let self, let task, task.runningCommand == nil, task.queue.isEmpty, !task.personHas, !self.hasPrompt(of: task), self.watchedTask() !== task, let page = task.browser, page.agentPageApp == nil else {
                    return
                }
                self.debugEvents.append("offscreen: closed the page of task \(task.key.id) after \(Int(self.idlePageClose))s without commands")
                self.agentCloseBrowser(task: task)
                self.dropTaskIfDone(task)
            }
        }
    }

    // MARK: Background

    func observeLifecycle() {
        guard self.lifecycleObservers.isEmpty else {
            return
        }
        let center = NotificationCenter.default
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.beginBackgroundTaskIfWorking()
                self?.activityChanged(.resignActive)
            }
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Task pages that move to the cloud continue there: their notification is the hand-off's.
                let moving = self.cloudCommitOnHide()
                let working = self.orderedTasks.filter { ($0.executing || $0.keepAwake != nil) && !moving.contains($0.key) }
                self.beginBackgroundTaskIfWorking()
                self.updateKeepAwake()
                // The Live Activity says what is true now (paused, or in the cloud) before the notifications below,
                // which it replaces while it is live (docs/relay-live-activity.md, review 1 and 8).
                self.activityMoving = moving
                self.activityHiddenAt = Date()
                self.activityChanged(.background)
                for task in self.orderedTasks {
                    self.notifyAttention(task)
                }
                let attention = self.orderedTasks.contains { $0.attentionPending }
                if !working.isEmpty, !attention, let host = self.presenceHost, self.offscreenActive {
                    // iOS suspends Relay and the pages within seconds: say so once, rather than let the tasks die
                    // quietly.
                    if working.count == 1, let task = working.first {
                        let strings = self.strings(task)
                        host.notifyPerson(id: "relay-agent-paused", title: strings.notifyPausedTitle(task.label), body: strings.notifyPausedBody(site: task.browser?.agentPageWebView?.url?.host), userInfo: ["relayAgentAccount": self.account.rawValue, "relayAgentTask": task.key.id])
                    } else {
                        let strings = working.first.map { self.strings($0) } ?? AgentStrings(AgentBrowserSession.chromeLanguage)
                        let names = working.map { task -> String in
                            guard let host = task.browser?.agentPageWebView?.url?.host else {
                                return task.label
                            }
                            return "\(task.label) (\(host))"
                        }
                        host.notifyPerson(id: "relay-agent-paused", title: strings.notifyPausedManyTitle(working.count), body: strings.notifyPausedManyBody(names), userInfo: ["relayAgentAccount": self.account.rawValue])
                    }
                    self.debugEvents.append("background: paused notification posted (\(working.count) task\(working.count == 1 ? "" : "s"))")
                }
                let running = self.orderedTasks.compactMap { $0.runningCommand?.action }
                self.awakeLog.append("\(AgentBrowserSession.clock()) background (running: \(running.isEmpty ? "none" : running.joined(separator: ",")), queued: \(self.orderedTasks.reduce(0) { $0 + $1.queue.count }))")
            }
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.awakeLog.append("\(AgentBrowserSession.clock()) active")
                self.activityMoving = []
                self.activityHiddenAt = nil
                self.activityChanged(.active)
                self.presenceHost?.withdrawNotification(id: "relay-agent-paused")
                // Another writer of isIdleTimerDisabled (Telegram's share sheet, imports) may have reset it.
                AgentKeepAwake.shared.reassert()
                self.updateKeepAwake()
                for task in self.orderedTasks {
                    self.runNext(task)
                }
                // Commands queued in the background and dropped meanwhile left the stage live (PERF-002).
                self.updateStageParking()
                self.endBackgroundTaskIfIdle()
            }
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMemoryWarning()
            }
        })
    }

    /// Relay leaves the foreground mid-command: a background task lets the commands finish and their results go out.
    func beginBackgroundTaskIfWorking() {
        let running = self.orderedTasks.contains { $0.runningCommand != nil }
        guard self.backgroundTask == .invalid, running || self.deliveriesInFlight > 0 else {
            return
        }
        self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Relay agent command") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.awakeLog.append("\(AgentBrowserSession.clock()) background task expired")
                self.endBackgroundTask()
            }
        }
        self.awakeLog.append("\(AgentBrowserSession.clock()) background task began")
    }

    func endBackgroundTaskIfIdle() {
        guard self.backgroundTask != .invalid, !self.orderedTasks.contains(where: { $0.runningCommand != nil }), self.deliveriesInFlight == 0 else {
            return
        }
        self.awakeLog.append("\(AgentBrowserSession.clock()) background task ended: commands done and delivered")
        self.endBackgroundTask()
    }

    func endBackgroundTask() {
        guard self.backgroundTask != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(self.backgroundTask)
        self.backgroundTask = .invalid
    }

    // MARK: DEBUG

    func offscreenDebugState() -> [String: Any] {
        let focus = self.focusTask()
        var state: [String: Any] = [
            "offscreen": self.offscreenActive,
            "keepAwake": AgentKeepAwake.shared.debugState.merging(["session": self.orderedTasks.contains { $0.keepAwake != nil }, "gap": self.keepAwakeGap, "log": self.awakeLog]) { _, new in new },
            "attention": self.orderedTasks.contains { $0.attentionPending },
            "attentionNotified": self.orderedTasks.contains { $0.attentionNotified },
            "backgroundTask": self.backgroundTask != .invalid,
            "suspended": self.suspended,
            "stagedPageFocus": "refused by the host's web view while staged"
        ]
        if let page = focus?.browser, page.agentPageApp == nil, self.offscreenActive {
            state["stage"] = (self.offscreenScreens?.isWatched(page) ?? false) ? "watched" : (self.stage.contains(page.agentPageContainerView) ? "offscreen" : ((self.offscreenScreens?.isInTransit(page) ?? false) ? "in_transit" : "gone"))
            state["openers"] = focus?.pageStack.compactMap { $0.page }.count ?? 0
        } else {
            state["stage"] = focus?.browser == nil ? "none" : "app"
        }
        state["stagePages"] = self.stage.pages.count
        state["stageParked"] = self.stage.isParked
        state["stageWakes"] = self.stageWakes
        if let presence = self.presence, presence.superview != nil, presence.islandVisible {
            let geometry = presence.effectiveIslandGeometry
            state["island"] = ["mode": presence.island.model.mode.rawValue, "text": presence.island.debugText, "frame": [presence.island.frame.minX, presence.island.frame.minY, presence.island.frame.width, presence.island.frame.height].map { Double($0) }, "statusHeight": Double(geometry.statusHeight), "dynamicIsland": geometry.hasDynamicIsland, "band": [Double(geometry.band.minX), Double(geometry.band.maxX)]] as [String: Any]
        } else {
            state["island"] = ["mode": "hidden", "text": "hidden"]
        }
        if let presence = self.presence {
            state["presence"] = presence.debugText
            state["chipVisible"] = presence.chipVisible && presence.superview != nil
            state["taskList"] = presence.listDebugText
            state["morePill"] = presence.morePillText
        }
        if let message = focus?.handOverMessage {
            state["handOverMessage"] = message
        }
        if let card = focus?.requestCard ?? self.orderedTasks.compactMap({ $0.requestCard }).first {
            state["requestCard"] = card.debugText
        }
        return state
    }

    func tasksDebugState() -> [String: Any] {
        let offscreen = self.offscreenScreens
        let watched = self.watchedTask()
        let front = self.frontTask()
        let tasks: [[String: Any]] = self.orderedTasks.map { task in
            let page = task.browser
            var entry: [String: Any] = [
                "key": task.key.id,
                "bot": task.bot.botUserId,
                "botName": task.botName,
                "task": task.key.task,
                "title": task.title ?? "",
                "language": task.language?.rawValue ?? "",
                "url": page?.agentPageWebView?.url?.absoluteString ?? "",
                "live": page != nil,
                "evictable": self.isEvictable(task),
                "idleS": Int(Date().timeIntervalSince(task.lastCommandEndedAt ?? task.lastActivity)),
                "watched": task === watched,
                "front": task === front,
                "personHas": task.personHas,
                "handOverId": task.handOver?.id ?? "",
                "takenOver": task.takenOverSince != nil,
                "attention": task.attentionPending,
                "queue": task.queue.count,
                "running": task.runningCommand?.action ?? "",
                "epoch": task.epoch,
                "keepAwake": task.keepAwake != nil,
                "openers": task.pageStack.compactMap { $0.page }.count,
                "bar": task.bar?.debugText ?? "",
                "requestCard": task.requestCard?.debugText ?? ""
            ]
            if let page, page.agentPageApp == nil, let offscreen {
                entry["stage"] = offscreen.isWatched(page) ? "watched" : (self.stage.contains(page.agentPageContainerView) ? "offscreen" : (offscreen.isInTransit(page) ? "in_transit" : "gone"))
            }
            return entry
        }
        return [
            "tasks": tasks,
            "maxLivePages": self.effectiveMaxLivePages,
            "maxLivePagesBuild": AgentBrowserSession.maxLivePages,
            "evictableAfter": self.evictableAfter,
            "memoryWarning": self.memoryWarningUntil.map { $0 > Date() } ?? false,
            "keepAwakeHolds": self.orderedTasks.filter { $0.keepAwake != nil }.count,
            "evicted": self.evicted.filter { Date().timeIntervalSince($0.value.at) < 600.0 }.map { ["key": $0.key.id, "url": $0.value.url, "ageS": Int(Date().timeIntervalSince($0.value.at))] },
            "listShown": self.listShown,
            "pageLocks": self.orderedTasks.compactMap { $0.browser }.filter { self.pageLocks.isHeld($0) }.count
        ]
    }
}

// MARK: The browser v2 surfaces (docs/relay-browser-v2.md, 1.7 and review 14)

extension AgentBrowserSession {
    /// The live agent pages for the start page's «Сейчас идёт»: what needs the person, what runs, what waits.
    public func startPageTasks() -> [StartPageModel.LiveTask] {
        return self.orderedTasks.compactMap { task -> StartPageModel.LiveTask? in
            guard let page = task.browser, page.agentPageApp == nil else {
                return nil
            }
            let site = page.agentPageWebView?.url?.host ?? ""
            let state: StartPageModel.LiveTask.State
            var line = ""
            if task.handOver != nil {
                state = .needsYou
                line = task.handOverMessage ?? ""
            } else if task.takenOverSince != nil {
                state = .personHasPage
            } else if task.executing || task.runningCommand != nil {
                state = .working
                line = task.activity
            } else {
                state = .waiting
                // Between commands: the last step it took.
                line = task.activity
            }
            return StartPageModel.LiveTask(id: task.key.id, bot: task.botName, title: task.title ?? "", site: site, state: state, line: line)
        }
    }

    /// The bot of the most recent agent task (the start page's «Попросить …»): its user id and name.
    public func latestTaskBot() -> (userId: String, name: String)? {
        guard let task = self.orderedTasks.last(where: { !$0.bot.botUserId.isEmpty }) else {
            return nil
        }
        return (task.bot.botUserId, task.botName)
    }

    /// «Открыть» on the start page: the task's page in front (watched offscreen, or its minimized browser back).
    @discardableResult
    public func openTask(id: String) -> Bool {
        guard let task = self.task(id: id), let page = task.browser else {
            return false
        }
        if self.offscreenActive, page.agentPageApp == nil, self.owner(of: page) != nil {
            return self.watch(task)
        }
        if self.screens?.isMinimized(page) == true {
            self.screens?.maximize(page)
            return true
        }
        return false
    }

    /// The live task whose page this is (✕ asks «Свернуть / Остановить задачу» on it), with its words.
    public func pageTask(_ page: AgentPageHost) -> (id: String, label: String, strings: AgentStrings, watched: Bool)? {
        guard let task = self.orderedTasks.first(where: { $0.owns(page) }), task.endedBy == nil else {
            return nil
        }
        // A page an agent drives now: a command runs or waits, one ended within the keep-awake gap, or it waits on the
        // person. A task idle for longer closes like any page.
        let recent = task.lastCommandEndedAt.map { Date().timeIntervalSince($0) < self.keepAwakeGap } ?? false
        guard task.executing || task.runningCommand != nil || !task.queue.isEmpty || recent || task.personHas else {
            return nil
        }
        return (task.key.id, task.label, self.strings(task), self.offscreenScreens?.isWatched(page) == true)
    }
}

// MARK: The chat's progress line in the dock (docs/relay-browser-v2.md, 2.2)

/// What the task's conversation shows on its progress line (the bot's `relay_progress` post), as the app read it from
/// the chat: the dock's narration, its steps and, once the turn ended, the summary and the bot's answer.
public struct AgentProgressFeed: Equatable {
    public var running: Bool
    public var failed: Bool
    /// The current step («💬 Ищу RTX 5070 подешевле…»), nil when none.
    public var current: String?
    /// The non-housekeeping steps, oldest first.
    public var steps: [String]
    /// «✓ 9 шагов · 4 мин» once finished.
    public var summary: String
    /// The bot's answer after the turn, empty when none yet.
    public var answer: String

    public init(running: Bool, failed: Bool, current: String?, steps: [String], summary: String, answer: String) {
        self.running = running
        self.failed = failed
        self.current = current
        self.steps = steps
        self.summary = summary
        self.answer = answer
    }
}

extension AgentBrowserSession {
    /// The tasks whose panel is docked on a page now: the app reads their chats' progress posts for them.
    public func dockedTasks() -> [(id: String, channelId: String, since: Date, conversation: AgentBrowserCommand.Conversation?)] {
        return self.orderedTasks.compactMap { task in
            guard task.bar != nil, task.dockedOn != nil else { return nil }
            return (task.key.id, task.channelId, task.startedAt, task.bot.conversation)
        }
    }

    /// The task's chat says this (newest progress post of its conversation since the task began).
    public func updateProgress(task id: String, _ feed: AgentProgressFeed) {
        guard let task = self.task(id: id), let bar = task.bar else {
            return
        }
        if feed.running {
            task.doneShown = nil
            task.finishedAt = nil
            if !feed.steps.isEmpty {
                bar.update(steps: feed.steps)
            }
            // Between commands the chat's line is the freshest (a narration, a search); during one, the device's step.
            if !task.executing, !task.personHas, let current = feed.current, !current.isEmpty {
                bar.update(activity: current + "…")
                // The island shows the chat's icon too («⏳ Жду отклики мастеров»).
                if let space = current.firstIndex(of: " "), current.distance(from: current.startIndex, to: space) <= 4 {
                    task.stepIcon = String(current[..<space])
                    self.updatePresence()
                }
            }
            return
        }
        // The turn ended: the done panel, unless the agent still has the page (a hand-over, a command, the person).
        let key = feed.summary + "\u{1}" + feed.answer
        guard task.doneShown != key, !task.executing, task.runningCommand == nil, task.queue.isEmpty, !task.personHas else {
            return
        }
        task.doneShown = key
        task.finishedAt = Date()
        bar.showDone(summary: feed.summary, answer: feed.answer, failed: feed.failed)
        // QA 2026-12-14: the island must not keep the last step's icon (👆, ⌨️) once the agent is done with the page.
        task.stepIcon = feed.failed ? "⚠️" : "✓"
        self.updateGlow(task)
        self.updatePresence()
    }

    /// «В чат» on the done panel opens the task's conversation (set by the app).
    public static var openChat: ((AgentBrowserSession, String) -> Void)?
}

// MARK: The island (docs/relay-browser-v2.md, 3.2)

extension AgentBrowserSession {
    /// The island replaces the chip, its stack, the "more" pill and (in Relay) the background tabs' capsule. Off: the
    /// Phase 1–2 chip comes back (the app's capsule too).
    public static var usesIsland = true
    /// Set by the app: its background tabs for the island («▶2») — how many, and the front one's glyph.
    public static var islandBackground: ((AgentBrowserSession) -> (count: Int, icon: String))?
    /// Set by the app: the background tabs' items in the island's long-press menu.
    public static var islandMenuExtras: ((AgentBrowserSession) -> [UIMenuElement])?
    /// Set by the app: the tab overview (3.1); true when it opened. Nil, or false: the task list as before.
    public static var showOverview: ((AgentBrowserSession) -> Bool)?
    /// Set by the app: whether its tab overview is shown now.
    public static var overviewShown: ((AgentBrowserSession) -> Bool)?
    /// Set by the app: the island is about to show a task's page (the overview, if open, goes first).
    public static var islandWillOpenTask: ((AgentBrowserSession) -> Void)?
    /// Whether the tab overview is on (its off switch): the island's «Все вкладки» shows only then.
    public static var overviewAvailable: ((AgentBrowserSession) -> Bool)?
    /// The island came or went (the app's background capsule follows it).
    public static var islandActiveChanged: ((AgentBrowserSession) -> Void)?

    /// A command ran this recently: the island's avatar still spins (commands come a few seconds apart).
    static let islandWorkingWindow: TimeInterval = 20.0

    func islandWorking(_ task: AgentTask, now: Date = Date()) -> Bool {
        if task.executing || task.runningCommand != nil || !task.queue.isEmpty {
            return true
        }
        return task.lastCommandEndedAt.map { now.timeIntervalSince($0) < AgentBrowserSession.islandWorkingWindow } ?? false
    }

    /// The island's state: every agent page the person is not looking at, then the cloud's, and the app's background
    /// tabs.
    func islandModel(remoteStates: [AgentPresenceState]? = nil) -> RelayIslandModel {
        // While the tab overview covers the watched page, that page is away too (rec-tabs: its request expanded).
        let watched = (AgentBrowserSession.overviewShown?(self) ?? false) ? nil : self.watchedTask()
        var tasks: [RelayIslandModel.Task] = []
        for task in self.presenceTasks() where task !== watched {
            let state: StartPageModel.LiveTask.State
            if task.handOver != nil {
                state = .needsYou
            } else if task.takenOverSince != nil {
                state = .personHasPage
            } else if self.islandWorking(task) {
                state = .working
            } else {
                state = .waiting
            }
            let site = task.browser?.agentPageWebView?.url?.host ?? ""
            let collapsed = task.handOver != nil && task.islandCollapsed == task.handOver?.id
            tasks.append(RelayIslandModel.Task(id: task.key.id, bot: task.botName, title: task.title ?? "", site: site, state: state, icon: task.stepIcon, message: task.handOverMessage ?? "", collapsed: collapsed, finishedAt: state == .waiting ? task.finishedAt : nil))
        }
        for remote in remoteStates ?? self.cloudRemoteStates() {
            // Idle pages stay reachable in the browser overview, without a working strip.
            guard remote.attention != nil || remote.working || remote.cloudFinishedAt != nil else { continue }
            let state: StartPageModel.LiveTask.State = remote.attention != nil ? .needsYou : (remote.working ? .working : .waiting)
            tasks.append(RelayIslandModel.Task(id: remote.key, bot: remote.botName, title: remote.title ?? "", site: remote.site, state: state, icon: "☁️", message: remote.attention ?? "", finishedAt: remote.cloudFinishedAt))
        }
        tasks += AgentBrowserSession.debugIslandTasks
        let background: (count: Int, icon: String) = AgentBrowserSession.islandBackground?(self) ?? (count: 0, icon: "")
        return RelayIslandModel(tasks: tasks, backgroundCount: background.count, backgroundIcon: background.icon, pendingQuestion: self.hasPendingQuestion)
    }

    /// Debug remote only (`agent-browser do=island-demo`): tasks the island draws as if they were live, so its looks
    /// can be shown over any screen without a bot. Empty in the app.
    public static var debugIslandTasks: [RelayIslandModel.Task] = []

    func islandStrings() -> AgentStrings {
        let watched = self.watchedTask()
        if let front = self.frontTask(), front !== watched {
            return self.strings(front)
        }
        return AgentStrings(AgentBrowserSession.chromeLanguage)
    }

    /// While a task's avatar spins only because a command ended recently, the island is drawn again when that ends.
    private func scheduleIslandRefresh(remote: [AgentPresenceState]) {
        self.stripRefreshTask?.cancel()
        self.stripRefreshTask = nil
        let now = Date()
        var ends = self.presenceTasks().compactMap { task -> Date? in
            guard !task.executing, task.runningCommand == nil, task.queue.isEmpty, let ended = task.lastCommandEndedAt else { return nil }
            let end = ended.addingTimeInterval(AgentBrowserSession.islandWorkingWindow)
            return end > now ? end : nil
        }
        ends.append(contentsOf: remote.compactMap { $0.cloudRefreshAt })
        guard let next = ends.min() else {
            return
        }
        guard let presence = self.presence else {
            // No overlay (the island is drawn as the status bar strip): a plain timer.
            let delay = max(0, next.timeIntervalSince(now)) + 0.1
            self.stripRefreshTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                self?.stripRefreshTask = nil
                self?.updatePresence()
            }
            return
        }
        presence.scheduleIslandRefresh(after: max(0, next.timeIntervalSince(now)) + 0.1) { [weak self] in
            self?.updatePresence()
        }
    }

    /// Set by the app: shows the island's model as the status bar strip Telegram uses for a call, instead of the
    /// floating island (which covered navigation titles); true when it does. Called with a hidden model to remove it.
    public static var islandStatusBar: ((AgentBrowserSession, RelayIslandModel, AgentStrings) -> Bool)?

    /// The status bar strip was tapped: as the island's tap.
    public func islandStatusBarTapped() {
        if self.presence == nil, self.presenceHost != nil {
            _ = self.presenceOverlay()
        }
        self.islandTapped()
    }

    /// Tap: a question put away first; the request waiting on the person; the only task; else the tab overview (the
    /// task list without one).
    func islandTapped() {
        guard let presence = self.presence else {
            return
        }
        if presence.restorePutAwayCards() {
            return
        }
        let model = self.islandModel()
        if let front = model.front, front.state == .needsYou || (model.tasks.count == 1 && model.backgroundCount == 0) {
            if self.openIslandTask(front.id) {
                return
            }
            // The task's page is gone (or never was here): the task list, as with several.
        }
        if AgentBrowserSession.showOverview?(self) == true {
            return
        }
        if model.tasks.count == 1, let front = model.front {
            self.openIslandTask(front.id)
        } else if !model.tasks.isEmpty {
            self.showList()
        }
    }

    @discardableResult
    private func openIslandTask(_ id: String) -> Bool {
        if let task = self.task(id: id) {
            AgentBrowserSession.islandWillOpenTask?(self)
            self.watch(task)
            return true
        }
        if self.cloudRemoteStates().contains(where: { $0.key == id }) {
            AgentBrowserSession.islandWillOpenTask?(self)
            return self.cloudPerform(.watch, key: id)
        }
        return false
    }

    /// Swiped up: the request's island goes compact (✋ stays) until the next request.
    func collapseIsland() {
        for task in self.presenceTasks() where task.handOver != nil {
            task.islandCollapsed = task.handOver?.id
        }
        self.updatePresence()
    }

    /// Touch and hold: each task's Watch / Take over / Stop (the chip's menu), the cloud's, the app's background tabs,
    /// «Все вкладки», «Остановить все».
    func islandMenu() -> UIMenu? {
        let strings = self.islandStrings()
        var children: [UIMenuElement] = []
        for task in self.presenceTasks() {
            let state = self.presenceState(task)
            let key = task.key.id
            let taskStrings = state.strings
            let actions: [UIMenuElement] = [
                RelayMenus.action(title: taskStrings.watch, image: UIImage(systemName: "eye")) { [weak self] in
                    guard let self, let task = self.task(id: key) else { return }
                    // The page opens under the overview otherwise (the island stays over it).
                    AgentBrowserSession.islandWillOpenTask?(self)
                    self.perform(.watch, on: task)
                },
                RelayMenus.action(title: taskStrings.takeOver, image: UIImage(systemName: "hand.raised")) { [weak self] in
                    guard let self, let task = self.task(id: key) else { return }
                    AgentBrowserSession.islandWillOpenTask?(self)
                    self.perform(.takeOver, on: task)
                },
                RelayMenus.action(title: taskStrings.stop, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] in
                    guard let self, let task = self.task(id: key) else { return }
                    self.perform(.stop, on: task)
                }
            ]
            let title = state.site.isEmpty ? state.label : "\(state.label) · \(state.site)"
            children.append(UIMenu(title: title, options: .displayInline, children: actions))
        }
        for remote in self.cloudRemoteStates() {
            let key = remote.key
            children.append(UIMenu(title: remote.label, options: .displayInline, children: remote.cloudMenuActions { [weak self] action in
                guard let self else { return }
                if action == .watch {
                    AgentBrowserSession.islandWillOpenTask?(self)
                }
                _ = self.cloudPerform(action, key: key)
            }))
        }
        let extras = AgentBrowserSession.islandMenuExtras?(self) ?? []
        if !extras.isEmpty {
            children.append(UIMenu(title: "", options: .displayInline, children: extras))
        }
        var footer: [UIMenuElement] = []
        if AgentBrowserSession.overviewAvailable?(self) ?? (AgentBrowserSession.showOverview != nil) {
            footer.append(RelayMenus.action(title: strings.allTabs, image: UIImage(systemName: "square.on.square")) { [weak self] in
                guard let self else { return }
                _ = AgentBrowserSession.showOverview?(self)
            })
        }
        if !self.presenceTasks().isEmpty {
            footer.append(RelayMenus.action(title: strings.stopAll, image: UIImage(systemName: "xmark.octagon"), attributes: .destructive) { [weak self] in
                self?.stopAllAgentTasks()
            })
        }
        if !footer.isEmpty {
            children.append(UIMenu(title: "", options: .displayInline, children: footer))
        }
        return children.isEmpty ? nil : UIMenu(children: children)
    }

    /// The app's background tabs changed: the island follows.
    public func refreshIsland() {
        self.updatePresence()
    }

    /// Whether the island shows (the app's background capsule then stays away): on, and the offscreen presence is.
    public var islandActive: Bool {
        return AgentBrowserSession.usesIsland && self.offscreenActive
    }

    /// The island's state for DEBUG tools: its mode and words, hidden when not shown.
    public var islandDebugText: (mode: String, text: String) {
        guard let presence = self.presence, presence.superview != nil, presence.islandVisible else {
            return ("hidden", "hidden")
        }
        return (presence.island.model.mode.rawValue, presence.island.debugText)
    }

    /// The island's tap, from DEBUG tools.
    public func debugTapIsland() -> Bool {
        guard let presence = self.presence, presence.islandVisible else {
            return false
        }
        self.islandTapped()
        return true
    }

    /// Puts the overlay (and the island in it) back on top of what the host presented since (the tab overview).
    public func raisePresence() {
        guard let presence = self.presence, let host = self.presenceHost, presence.superview != nil else {
            return
        }
        host.hidePresence(presence)
        host.showPresence(presence)
    }
}

// MARK: The tab overview (docs/relay-browser-v2.md, 3.1)

extension AgentBrowserSession {
    /// «Задачи агента»: every live agent page (the start page's tasks) and the cloud's.
    public func overviewTasks() -> [StartPageModel.LiveTask] {
        var tasks = self.startPageTasks()
        for remote in self.cloudRemoteStates() {
            let state: StartPageModel.LiveTask.State = remote.attention != nil ? .needsYou : (remote.working ? .working : .waiting)
            tasks.append(StartPageModel.LiveTask(id: remote.key, bot: remote.botName, title: remote.title ?? "", site: remote.site, state: state, line: remote.attention ?? remote.activity, inCloud: true))
        }
        return tasks
    }

    /// The task whose page `page` is (its card is the current one), if any.
    public func taskId(owning page: AgentPageHost) -> String? {
        return self.orderedTasks.first { $0.owns(page) }?.key.id
    }

    /// A card's tap: the task's page in front (watched), or the cloud task's.
    @discardableResult
    public func openOverviewTask(id: String) -> Bool {
        if self.task(id: id) != nil {
            return self.openTask(id: id)
        }
        return self.cloudPerform(.watch, key: id)
    }

    /// A card's ✕: that task stops (its page closes).
    public func stopOverviewTask(id: String) {
        if let task = self.task(id: id) {
            self.stop(task)
            self.updatePresence()
        } else {
            _ = self.cloudPerform(.stop, key: id)
        }
    }

    /// A card's Take over (its long-press menu).
    public func takeOverOverviewTask(id: String) {
        if let task = self.task(id: id) {
            self.perform(.takeOver, on: task)
        }
    }

    /// «Стоп» on the agents' group and «Остановить все» in the island's menu: as the task list's Stop All.
    public func stopAllAgentTasks() {
        self.hideList()
        self.stop(forget: false)
    }

    /// A picture of the task's page for its card: the top of the page at `width` points, nil without a page.
    public func overviewThumbnail(id: String, width: CGFloat, aspect: CGFloat, completion: @escaping (UIImage?) -> Void) {
        guard let webView = self.task(id: id)?.browser?.agentPageWebView, webView.bounds.width > 0.0 else {
            completion(nil)
            return
        }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        configuration.rect = CGRect(x: 0.0, y: 0.0, width: webView.bounds.width, height: min(webView.bounds.height, webView.bounds.width * aspect))
        configuration.snapshotWidth = NSNumber(value: Double(width))
        webView.takeSnapshot(with: configuration) { image, _ in
            completion(image)
        }
    }
}
