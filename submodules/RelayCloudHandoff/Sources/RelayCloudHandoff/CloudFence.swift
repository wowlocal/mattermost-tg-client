import Foundation

/// The commit's time budget from the hide (the lab's runner and a quick app switch both need the commit request out
/// within about 4 s; JavaScript in a backgrounded web view may not answer at all): each phase ends by its mark, and
/// the request leaves by `request` whatever a phase is still waiting for.
public struct CloudCommitBudget: Equatable {
    /// The running command's grace ends here (then `interrupted`).
    public static let grace: TimeInterval = 1.5
    /// The page's pause script must have answered by then, after the grace (else its JS sleeps: cookies only).
    public static let pauseAnswer: TimeInterval = 0.3
    /// The pages' final deltas (settle, storage, cookies) end here.
    public static let pages: TimeInterval = 3.5
    /// The commit request leaves by then.
    public static let request: TimeInterval = 4.0

    public let hide: Date

    public init(hide: Date) {
        self.hide = hide
    }

    public var graceEnd: Date {
        return self.hide.addingTimeInterval(CloudCommitBudget.grace)
    }

    public var pagesEnd: Date {
        return self.hide.addingTimeInterval(CloudCommitBudget.pages)
    }

    /// Seconds left until `mark` (never below `floor`).
    public func left(until mark: Date, now: Date = Date(), floor: TimeInterval = 0.05) -> TimeInterval {
        return max(floor, mark.timeIntervalSince(now))
    }

    /// The settle's limit: what is left for the pages less what the storage delta needs (0.8 s), at most 1 s; 0 when
    /// there is no time for it.
    public func settleLimit(now: Date = Date()) -> TimeInterval {
        return min(1.0, max(0.0, self.pagesEnd.timeIntervalSince(now) - 0.8))
    }
}

/// The decisions of a hand-off (docs/relay-cloud-handoff.md, "What moves, and when"): which task pages may move, when a
/// page on the phone is fenced (paused: every load blocked, fetch/XHR held) and when it is let go again, and what the
/// phone does with a site the cloud holds when Relay is open again (the lazy return). Pure; the session applies them.
public enum CloudFence {
    /// The content rule list that blocks every load of a fenced page (finding 9).
    public static let ruleListIdentifier = "relay-cloud-fence-v1"
    public static let blockEverythingRules = "[{\"trigger\":{\"url-filter\":\".*\"},\"action\":{\"type\":\"block\"}}]"

    /// A page whose sync socket has been down this long fences itself (finding 2).
    public static let socketDownFence: TimeInterval = 2.0
    /// A site the cloud took over comes back after this long without a command (finding 14).
    public static let idleReturn: TimeInterval = 180.0
    /// A site that refused the cloud stays on the phone this long.
    public static let refusalMemory: TimeInterval = 24 * 3600.0
    /// A command running at the hide gets this long to finish and deliver; then it is `interrupted`. (The commit's own
    /// budget caps it: CloudCommitBudget.)
    public static let runningCommandGrace: TimeInterval = 5.0

    // MARK: Committable

    /// What the session knows of a task page at the hide.
    public struct PageFacts: Equatable {
        public var hasLivePage = true
        /// A hand-over or Take over.
        public var personHasPage = false
        /// A consent or eval question of the task is up.
        public var questionUp = false
        /// Watched or unwatched right now (the page moves between the stage and the screen).
        public var inTransit = false
        /// The task has openers under its page (a popup's stack).
        public var hasPopupStack = false
        /// The page is a bot app (`relayapp://`), a widget page or a `relay.browse` page.
        public var isAppOrWidget = false
        public var site: String?
        /// The person keeps the site on the phone (Settings, or the row's Keep on phone).
        public var keptOnPhone = false
        /// When the site last refused the cloud.
        public var refusedAt: Date?
        /// The budgets kept it on the phone ("too much page data").
        public var overBudget: String?
        /// The shadow has the page: at least one sync went through and none is owed in full.
        public var synced = false

        public init() {
        }
    }

    public enum Committability: Equatable {
        case committable
        case kept(String)

        public var isCommittable: Bool {
            return self == .committable
        }
    }

    /// The committable rule (finding 5): a live page, and none of: the person has it, a question is up, it is in
    /// transit, it has a popup stack, it is a bot app or widget, its site is kept on the phone or refused the cloud
    /// in the last 24 hours, its data is over budget, the shadow does not have it.
    public static func committability(_ facts: PageFacts, now: Date = Date()) -> Committability {
        guard facts.hasLivePage, let site = facts.site, !site.isEmpty else {
            return .kept("no page")
        }
        if facts.isAppOrWidget {
            return .kept("a bot app's page")
        }
        if facts.personHasPage {
            return .kept("you have the page")
        }
        if facts.questionUp {
            return .kept("a question is waiting for you")
        }
        if facts.inTransit {
            return .kept("the page was moving on screen")
        }
        if facts.hasPopupStack {
            return .kept("the page has a popup open")
        }
        if facts.keptOnPhone {
            return .kept("you keep \(site) on the phone")
        }
        if let refused = facts.refusedAt, now.timeIntervalSince(refused) < CloudFence.refusalMemory {
            return .kept("the site wouldn't continue in the cloud")
        }
        if let overBudget = facts.overBudget {
            return .kept(overBudget)
        }
        if !facts.synced {
            return .kept("the cloud has not got the page yet")
        }
        return .committable
    }

    // MARK: One holder per site

    /// A task page and its own verdict.
    public struct SitePage: Equatable {
        public var key: String
        public var site: String?
        public var verdict: Committability

        public init(key: String, site: String?, verdict: Committability) {
            self.key = key
            self.site = site
            self.verdict = verdict
        }
    }

    public struct SiteDecision: Equatable {
        /// Site → the task keys that move with it.
        public var commit: [String: [String]] = [:]
        /// Task key → why it stays on the phone.
        public var kept: [String: String] = [:]

        public init() {
        }

        public var committedKeys: Set<String> {
            return Set(self.commit.values.joined())
        }
    }

    /// The hold is per site (finding 1), so a site moves only when every live task page on it is committable: if one
    /// must stay (the person has its page, a question is up, …), the whole site stays and its other tasks stay on the
    /// phone with it. A page with no site (no page, `about:blank`) holds no site and decides nothing.
    public static func commitBySite(_ pages: [SitePage]) -> SiteDecision {
        var decision = SiteDecision()
        var bySite: [String: [SitePage]] = [:]
        for page in pages {
            guard let site = page.site, !site.isEmpty else {
                if case let .kept(reason) = page.verdict {
                    decision.kept[page.key] = reason
                } else {
                    decision.kept[page.key] = "no page"
                }
                continue
            }
            bySite[site, default: []].append(page)
        }
        for (site, sitePages) in bySite {
            let staying = sitePages.compactMap { page -> String? in
                if case let .kept(reason) = page.verdict {
                    return reason
                }
                return nil
            }
            if let first = staying.first {
                for page in sitePages {
                    if case let .kept(reason) = page.verdict {
                        decision.kept[page.key] = reason
                    } else {
                        decision.kept[page.key] = "another task on \(site) stays on the phone (\(first))"
                    }
                }
            } else {
                decision.commit[site] = sitePages.map { $0.key }.sorted()
            }
        }
        return decision
    }

    // MARK: A page that closes

    /// How long a closing page's last delta may hold its close.
    public static let closingDeltaWait: TimeInterval = 2.0

    /// A followed page that closes (task end, the bot's close, Stop, eviction) sends its last state first (storage and
    /// cookies, read while it lives, at most `closingDeltaWait`), so a write just before the close (a refresh-token
    /// rotation in the bot's last step) is in the shadow. Not when it is fenced or its site's route is not this phone's
    /// (the cloud holds the newer state), nor without a socket (no acknowledgement can come).
    public static func sendsLastStateOnClose(followed: Bool, fenced: Bool, route: CloudRoute?, deviceId: String, connected: Bool) -> Bool {
        guard followed, !fenced, connected else {
            return false
        }
        guard let route else {
            return true
        }
        return route.heldBy(device: deviceId)
    }

    // MARK: A commit with no answer

    public enum CommitOutcome: Equatable {
        /// The plugin committed the site from this device: its released commands are the plugin's now.
        case landed
        /// The site is this phone's (no route, or a phone route): the commit did not land; the commands are this
        /// device's again and the pages go on.
        case notLanded
    }

    /// What the routes say of a site whose commit got no answer (a timeout, a 5xx): committed by this device, or taken
    /// over since, means it landed; no route or a phone route means it did not; committed by another device (this one's
    /// commit was refused) did not either.
    public static func commitOutcome(route: CloudRoute?, deviceId: String) -> CommitOutcome {
        guard let route else {
            return .notLanded
        }
        switch route.state {
        case .phone:
            return .notLanded
        case .committed:
            return route.device == deviceId ? .landed : .notLanded
        case .moving, .cloud:
            return .landed
        }
    }

    // MARK: Open → phone (the lazy return)

    public enum ReturnAction: Equatable {
        /// No route (or this phone's): nothing to do; a page fenced here may resume.
        case resumeHere
        /// Committed by this device and not taken over: `POST /v2/cloud/unfence`, nothing reloads.
        case unfence
        /// The cloud has it: bring it back for this reason.
        case bringBack(CloudBringBackReason)
        /// The cloud has it (or is taking it over) and keeps it for now: a remote task.
        case stay
        /// Another of the person's devices holds it: this phone's copy waits.
        case elsewhere
    }

    /// What the phone does with a site's route when Relay is active (on becoming active, at launch, on every route
    /// event and every idle check): un-fence a committed site at once; keep a site the cloud took over until Bring back
    /// (`personAsked`), a hand-over, the task's end, or 180 s without a command.
    public static func returnAction(route: CloudRoute?, deviceId: String, now: Date, personAsked: Bool = false) -> ReturnAction {
        guard let route else {
            return .resumeHere
        }
        switch route.state {
        case .phone:
            return route.heldBy(device: deviceId) ? .resumeHere : .elsewhere
        case .committed:
            return route.device == deviceId || route.device.isEmpty ? .unfence : .elsewhere
        case .moving:
            // The takeover runs (at most 20 s): Bring back waits for it to land.
            return personAsked ? .bringBack(.person) : .stay
        case .cloud:
            if personAsked {
                return .bringBack(.person)
            }
            if route.tasks.contains(where: { $0.handover != nil }) {
                return .bringBack(.handover)
            }
            if route.tasks.isEmpty {
                return .bringBack(.taskEnd)
            }
            let last = route.tasks.compactMap { $0.lastCommandAt }.max() ?? route.since ?? 0
            if last > 0, now.timeIntervalSince1970 * 1000.0 - Double(last) >= CloudFence.idleReturn * 1000.0 {
                return .bringBack(.idle)
            }
            return .stay
        }
    }

    // MARK: The socket fence

    public enum SocketAction: Equatable {
        case none
        /// Pause the synced pages (the same rule list as a commit).
        case fence
        /// Fenced by the socket: ask who holds the sites before resuming.
        case checkRoutes
    }

    /// A synced page whose socket has been down 2 s fences itself; once fenced it asks the plugin who holds its site
    /// (`routesChecked`: asked since the socket went down) and resumes only when the answer is the phone.
    public static func socketAction(socketDownSince: Date?, now: Date, hasSyncedPages: Bool, fencedBySocket: Bool, routesChecked: Bool) -> SocketAction {
        guard hasSyncedPages, let down = socketDownSince else {
            return .none
        }
        if fencedBySocket {
            return routesChecked ? .none : .checkRoutes
        }
        if routesChecked {
            // Resumed after the plugin said the phone holds the sites: stays so until the socket is back and down again.
            return .none
        }
        return now.timeIntervalSince(down) >= CloudFence.socketDownFence ? .fence : .none
    }
}
