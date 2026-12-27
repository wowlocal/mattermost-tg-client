import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// MattermostSync for one account: the replacement for Telegram's sync (`docs/design/mattermost-sync.md`).
///
/// Concurrency: network work runs in Swift tasks; every unit of work that touches the ID map or Postbox runs
/// inside one Postbox transaction (`Postbox.mmTransaction`), which does its ID-map changes first and then
/// writes Postbox. Postbox runs transactions one at a time, so these units never interleave. In-memory state
/// (`SyncState`) is behind a lock because it is read from tasks as well.
public final class MattermostAccountSync: @unchecked Sendable {
    let account: Account
    let client: MattermostClient
    let store: MattermostSyncStore
    let server: MattermostServerInfo
    let ownPeerId: PeerId
    /// `maxId` stays below `Int32.max`, the end of Postbox's hole range.
    let allocator: MessageIdAllocator
    let perPage = 60

    var postbox: Postbox {
        return self.account.postbox
    }

    struct ChannelState {
        var channel: Channel
        var member: ChannelMember
        var kind: ChatKind
        var peerId: PeerId
        var teamId: String
        /// Mention badge count, kept from the member counters plus live mentions.
        var mentionCount: Int32

        /// The "@" mention badge: channels only. Mattermost counts every DM and GM message as a mention, so
        /// DMs and GMs show the unread count alone (product decision, docs/PROGRESS.md 2D).
        var showsMentionBadge: Bool {
            return MentionTotals.showsMentionBadge(isChannel: self.kind == .channel, isGroupMessage: self.channel.type == .groupMessage)
        }

        /// The server counters; with collapsed reply threads the `_root` ones (replies count in their threads).
        func counters(collapsedThreads: Bool) -> ChannelReadCounters {
            return ChannelReadCounters(
                lastViewedAt: self.member.lastViewedAt,
                totalMessageCount: self.channel.totalMsgCount,
                totalMessageCountRoot: self.channel.totalMsgCountRoot,
                memberMessageCount: self.member.msgCount,
                memberMessageCountRoot: self.member.msgCountRoot,
                mentionCount: Int64(self.mentionCount),
                mentionCountRoot: Int64(self.mentionCount),
                collapsedThreads: collapsedThreads
            )
        }
    }

    struct SyncState {
        var me: User?
        var teams: [Team] = []
        var channels: [String: ChannelState] = [:]
        var channelIdByPeerId: [PeerId: String] = [:]
        var users: [String: User] = [:]
        var userIdByUsername: [String: String] = [:]
        /// Channels whose newest page came back empty (no posts at all).
        var emptyChannels: Set<String> = []
        /// Tag spaces without holes per channel: `.pinned` once the pinned posts are loaded, media tags once
        /// requested (they show the loaded history only, see `fillHole`).
        var completeTagSpaces: [String: MessageTags] = [:]
        var isBootstrapped = false
        /// The first bootstrap also loaded every channel's newest page.
        var newestPagesLoaded = false
        /// Local ids reserved for a jump (permalink) before their post is written: they stay holes, so the
        /// chat's `.aroundId` request loads them with their neighbours.
        var reservedJumpIds: [String: Set<Int32>] = [:]
        /// Each team's Favorites category (channel ids, in order): the pinned chats of the team's folder.
        var favoritesByTeam: [String: [String]] = [:]
        /// The pinned peers last written to (or pushed from) each team folder, to tell the user's pin changes
        /// in a folder from our own writes.
        var folderPins: [String: [PeerId]] = [:]
        /// Collapsed reply threads (3B, `CollapsedThreads.swift`): the server's setting and whether they are on
        /// for this user.
        var collapsedThreadsSetting: CollapsedThreadsSetting = .disabled
        var collapsedThreads = false
        /// Followed threads per team (`Threads.swift`).
        var threads: [String: MattermostTeamThreads] = [:]
        /// Phase 3D-2 (`ChannelAccess.swift`): the user's roles per team, and the roles (by name) of the user's
        /// system, team and channel roles, for what the user may do with each channel.
        var teamRoles: [String: String] = [:]
        var roles: [String: Role] = [:]
        var rolesLoaded = false
        /// Phase 3C: public channels found by search that the user hasn't joined (`PeerSearch.swift`).
        var previewChannels: [PeerId: Channel] = [:]
        /// Phase 3C: the saved ("flagged") posts (`SavedPosts.swift`); nil until loaded.
        var savedPostIds: Set<String>?
        /// Phase 3E: link previews, emoticons, inline LaTeX, image proxy (`RichContent.swift`).
        var richContent = RichContentSettings()
        /// Phase 3E: the server's `SiteURL` (permalinks; links to it open in the app, `MattermostLinks.swift`).
        var siteURL: String?
        /// 4H: how users are named (`DisplayNames.swift`): `username`, `nickname_full_name` or `full_name`.
        var nameFormat: String = UserDisplayName.usernameFormat
        /// 4H: the server's `EnableConfirmNotificationsToChannel` (`ChannelMentions.swift`).
        var confirmChannelMentions = true
        /// The members each public or private channel's picture shows, and when they were chosen (`ChannelPictures.swift`).
        var channelPictureUserIds: [String: [String]] = [:]
        var channelPicturesCheckedAt: [String: Int64] = [:]
        /// Bot topics (`BotTopicsSync.swift`): the bot DMs shown as the bot's forum, and their topic titles (channel →
        /// root post id → title) from the org.relaychat.browser plugin.
        var forumChannels: Set<String> = []
        var topicTitles: [String: [String: String]] = [:]
        /// Channels whose titles were loaded since the start (a live event alone doesn't make a channel's map whole),
        /// and when each live title event arrived (a load that started earlier doesn't undo it).
        var topicTitlesLoaded: Set<String> = []
        var topicTitleEventAt: [String: [String: Double]] = [:]
        /// Relay calls (`RelayCalls.swift`): the bots a person can call (the calls plugin's `voice_bots`), as last
        /// known; restored at start so their DMs keep the Call button before the plugin answers.
        var voiceBots: Set<String> = []
    }

    let state = MMLocked(SyncState())
    private let updatingCount = MMLocked<Int>(0)
    private let disposables = DisposableSet()
    private let tasks = MMLocked<[Task<Void, Never>]>([])
    private(set) var socket: MattermostWebSocket?
    private var holeFiller: HoleFiller?
    /// Member lists for Telegram's member UI (Phase 3D, `MemberLists.swift`); TelegramCore keeps it weakly.
    private var memberProvider: MemberListProvider?
    private var readStatePusher: ReadStatePusher?
    let bootstrapped = ValuePromise<Bool>(false, ignoreRepeated: true)

    // Write path (Phase 2A).
    private(set) var sender: PostSender!
    var operationRunners: [AnyObject] = []
    /// Counts WebSocket connections; retries of offline requests wake up when it changes.
    let connectionGeneration = MMLocked<Int>(0)
    let isConnected = MMLocked<Bool>(false)
    let receiptInterests = MMLocked(ReceiptPollInterests())
    let receiptScans = MMLocked<[String: ReceiptRootScan]>([:])
    let receiptScheduler = MMLocked(DirectMessageReceiptPollScheduler())
    let presenceActive = MMLocked<Bool>(false)
    var presenceReporter: PresenceActivityReporter?
    let presenceIntent = MMLocked(PresenceActivityIntent())
    var socketLifecycle: AccountSocketLifecycle?
    let socketIntent = MMLocked(AccountSocketIntent())
    /// Set by `stop()` (logout, session expiry); a stopped sync is never restarted.
    private let stoppedFlag = MMLocked<Bool>(false)
    var isStopped: Bool {
        return self.stoppedFlag.current
    }
    /// `user_typing` throttle per chat (the server's `TimeBetweenUserTypingUpdatesMilliseconds`).
    let typingInterval = MMLocked<Double>(5.0)
    let typingSent = MMLocked<[PeerActivitySpace: (time: Double, updateId: Int32)]>([:])
    /// File searches for the media tabs, per channel (`loadChannelFiles`); kept once done.
    let fileSearches = MMLocked<[String: Task<Void, Error>]>([:])
    /// Changes of the followed threads (`Threads.swift`), for the threads list and its badge.
    let threadsVersion = MMLocked<Int>(0)
    let threadsVersionPromise = ValuePromise<Int>(0, ignoreRepeated: true)
    /// Changes of the channels' mention counts (`applyMentionCount`), for the Activity tab's Mentions counter
    /// (`MattermostMentionsAPI.swift`).
    let mentionsVersion = MMLocked<Int>(0)
    let mentionsVersionPromise = ValuePromise<Int>(0, ignoreRepeated: true)
    /// Changes of the saved posts (`SavedPosts.swift`), for the saved posts list and the message menu.
    let savedPostsVersion = MMLocked<Int>(0)
    let savedPostsVersionPromise = ValuePromise<Int>(0, ignoreRepeated: true)
    /// New posts that mention the user (4F): an open Recent Mentions list adds them at the top.
    let newMentionsPipe = ValuePipe<[(postId: String, messageId: MessageId)]>()
    /// Message search, people search and pinning for Telegram's search UI (Phase 3C); TelegramCore keeps it weakly.
    private var searchProvider: SearchProvider?
    /// Threads whose read state is being pushed.
    let threadReadsInFlight = MMLocked<Set<String>>([])
    /// The user directory's team scope (3D-2): `""` for the whole server, a team id with the server's
    /// `RestrictDirectMessage: team`; nil until the client config was read.
    let directoryScope = MMLocked<String?>(nil)
    /// What the `AvailableReactions` list holds (`SyntheticConfiguration`).
    let reactionList = MMLocked<(customNames: [String], usedEmoji: [String], listed: Set<String>)>(([], [], []))
    /// Phase 3F: the own status and the client config values the profile screens need.
    let ownProfile = MattermostOwnProfileState()
    /// Phase 4B: the running catch-up, joined by later requests (a reconnect, the app becoming active, a
    /// background refresh) instead of starting another (`CatchUp.swift`).
    let catchUpInFlight = MMLocked<Task<Void, Never>?>(nil)
    /// Phase 4B (`ChatObserver.swift`): when each channel's member count was last asked for; channels the last
    /// catch-up skipped (nil until loaded from the store); stale channels being caught up because they opened.
    let memberCountsRequested = MMLocked<[String: Double]>([:])
    let staleChannels = MMLocked<StaleChannels?>(nil)
    let staleCatchUpsInFlight = MMLocked<Set<String>>([])
    /// Threads reloads per team in flight (`reloadThreadsCoalesced`): true when another run was asked for.
    let threadReloads = MMLocked<[String: Bool]>([:])
    /// Phase 4B: the WebSocket waits out its backoff (`reconnectSoon`); when the last early reconnect was asked for.
    let isWaitingToReconnect = MMLocked<Bool>(false)
    private let lastEarlyReconnect = MMLocked<Double>(0)
    /// The connection story for diagnostics (`ConnectionTimeline`): bootstrap attempts, socket states, foreground
    /// returns, path changes. In the debug state and the log (`connection: …`).
    let connectionTimeline = MMLocked<ConnectionTimeline>(ConnectionTimeline(startedAt: CFAbsoluteTimeGetCurrent()))
    /// The bootstrap's retry wait ends early (foreground, network back, the server answered): set by `wakeBootstrap`.
    private let bootstrapWake = MMLocked<Bool>(false)
    private let isBootstrapped = MMLocked<Bool>(false)
    private var chatObserver: ChatObserver?

    init(account: Account, client: MattermostClient, store: MattermostSyncStore, server: MattermostServerInfo) {
        self.account = account
        self.client = client
        self.store = store
        self.server = server
        self.ownPeerId = account.peerId
        var configuration = MessageIdAllocator.Configuration(maxId: Int32.max - 1)
        #if DEBUG
        // Debug only: a small id space (`RELAY_DEBUG_ID_SPACE=300000`) forces renumbering, to exercise
        // `applyRenumber` against real history.
        if let value = ProcessInfo.processInfo.environment["RELAY_DEBUG_ID_SPACE"].flatMap({ Int32($0) }), value >= 1024 {
            configuration = MessageIdAllocator.Configuration(firstId: value / 2, maxId: value)
            MMLog.log("debug: id space limited to 1...\(value)")
        }
        #endif
        self.allocator = MessageIdAllocator(configuration: configuration)
    }

    deinit {
        self.disposables.dispose()
        for task in self.tasks.current {
            task.cancel()
        }
    }

    func start() {
        MMLog.log("account \(self.account.id.int64): starting sync for \(self.server.url) as \(self.server.userId)")
        self.startPresenceActivity()
        MattermostResourceClients.shared.register(postbox: self.postbox, client: self.client)
        // Collapsed reply threads as last known, before any chat opens (the bootstrap checks the server).
        self.restoreCollapsedThreads()
        // Bot topics: the forum DMs as last known (BotTopicsSync.swift).
        self.restoreBotTopics()
        // Relay calls: the voice bots as last known (RelayCalls.swift), before the bootstrap writes the users.
        self.restoreRelayVoiceBots()
        self.restoreRichContent()
        // Agent progress: a change of the person's choices re-renders progress posts (AgentProgressSettingsSync.swift).
        self.observeAgentProgressSettings()
        // 4H: users named as last known.
        self.restoreNameFormat()
        // Channel pictures as last chosen, so the bootstrap writes the channels with them.
        self.restoreChannelPictures()
        self.account.network.mattermostSetConnectionState(isConnected: false, isNetworkAvailable: true)

        // Write path: sending/editing through PendingMessageManager, then the operation consumers.
        let sender = PostSender(sync: self)
        self.sender = sender
        self.account.mattermostSetMessageSender(sender)

        let memberProvider = MemberListProvider(sync: self)
        self.memberProvider = memberProvider
        self.account.mattermostSetMemberProvider(memberProvider)

        let searchProvider = SearchProvider(sync: self)
        self.searchProvider = searchProvider
        self.account.mattermostSetSearchProvider(searchProvider)

        // Phase 4B: peer views and opened chats (member counts, stale channels), instead of Telegram's requests.
        let chatObserver = ChatObserver(sync: self)
        self.chatObserver = chatObserver
        self.account.mattermostSetChatObserver(chatObserver)

        let holeFiller = HoleFiller(sync: self)
        self.holeFiller = holeFiller
        holeFiller.start()
        let readStatePusher = ReadStatePusher(sync: self)
        self.readStatePusher = readStatePusher
        readStatePusher.start()

        self.addTask(Task { [weak self] in
            guard let self = self else {
                return
            }
            await self.run()
        })
    }

    private func run() async {
        // Ephemeral answers last until a reload in Mattermost (4F).
        await self.removeEphemeralMessages()
        await self.writeSyntheticConfiguration()
        // Bootstrap until it succeeds (the server may be unreachable at launch). The WebSocket starts after it, so
        // until then the app shows "Connecting…".
        var attempt = 0
        while !Task.isCancelled {
            let started = CFAbsoluteTimeGetCurrent()
            // A wake that arrives while this attempt runs (the app came back from Settings) cuts the next wait short.
            self.bootstrapWake.with { $0 = false }
            self.noteConnection("bootstrap", "attempt \(attempt + 1)")
            do {
                try await self.bootstrap()
                self.noteConnection("bootstrap", "done in \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - started)) s")
                break
            } catch {
                attempt += 1
                let delay = min(30.0, pow(2.0, Double(min(attempt, 5))))
                MMLog.log("bootstrap failed (\(error)); retrying in \(Int(delay)) s")
                self.noteConnection("bootstrap", "failed after \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - started)) s (\(error)); retrying in \(Int(delay)) s")
                await self.waitBeforeBootstrapRetry(delay)
            }
        }
        if Task.isCancelled {
            return
        }
        self.isBootstrapped.with { $0 = true }
        self.bootstrapped.set(true)
        // The consumers need the channel map that the bootstrap wrote.
        self.startOperationConsumers()
        self.startSocket()
        self.startOutgoingReadPolling()
        // Whether the server copies forwards (docs/relay-forward-copy.md), before the first forward picker asks.
        self.addTask(Task { [weak self] in
            await self?.refreshForwardCopyFeature()
        })
        await self.refreshSyntheticConfiguration()
        // Phase 3F: own status, profile fields and notification preferences for Settings.
        await self.refreshOwnProfile()
    }

    /// Waits `delay` seconds before the next bootstrap attempt, or less when `wakeBootstrap` is called meanwhile.
    private func waitBeforeBootstrapRetry(_ delay: Double) async {
        let deadline = CFAbsoluteTimeGetCurrent() + delay
        while !Task.isCancelled, CFAbsoluteTimeGetCurrent() < deadline {
            if self.bootstrapWake.with({ value -> Bool in
                let woken = value
                value = false
                return woken
            }) {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// The bootstrap (before the WebSocket starts) retries now instead of waiting out its backoff (up to 30 s).
    func wakeBootstrap(reason: String) {
        guard !self.isStopped, !self.isBootstrapped.current else {
            return
        }
        self.bootstrapWake.with { $0 = true }
        self.noteConnection("bootstrap", "retry now (\(reason))")
    }

    /// Records a step of the connection story (`ConnectionTimeline`) and logs it. `connected` true ends an outage,
    /// false starts one.
    func noteConnection(_ kind: String, _ detail: String, connected: Bool? = nil, log: Bool = true) {
        let line = self.connectionTimeline.with { timeline in
            return timeline.record(kind, detail, at: CFAbsoluteTimeGetCurrent(), connected: connected)
        }
        if log {
            MMLog.log("connection: \(line)")
        }
    }

    func addTask(_ task: Task<Void, Never>) {
        self.tasks.with { $0.append(task) }
    }

    /// Waits until the bootstrap has written the chats (the sender needs the channel map).
    func waitUntilBootstrapped() async {
        while !self.state.with({ $0.isBootstrapped }) && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    func addDisposable(_ disposable: Disposable) {
        self.disposables.add(disposable)
    }

    // MARK: Notices

    /// A user-facing message about a failed write (shown as a toast by the app, see `MattermostSync.notices`).
    func notice(_ text: String) {
        MMLog.log("notice: \(text)")
        MattermostSync.noticePipe(accountId: self.account.id).putNext(text)
    }

    // MARK: Updating state ("Updating…" in the title)

    func beginUpdating() {
        let count = self.updatingCount.with { value -> Int in
            value += 1
            return value
        }
        if count == 1 {
            self.account.externalIsUpdating.set(.single(true))
        }
    }

    func endUpdating() {
        let count = self.updatingCount.with { value -> Int in
            value = max(0, value - 1)
            return value
        }
        if count == 0 {
            self.account.externalIsUpdating.set(.single(false))
        }
    }

    // MARK: WebSocket

    private func startSocket() {
        let socket = self.client.makeWebSocket()
        self.socket = socket
        self.addTask(Task { [weak self] in
            for await state in socket.connectionStates() {
                guard let self = self else {
                    return
                }
                self.handleConnectionState(state)
            }
        })
        self.addTask(Task { [weak self] in
            for await event in socket.events() {
                guard let self = self else {
                    return
                }
                await self.handleEvent(event)
            }
        })
        self.socketLifecycle = AccountSocketLifecycle(connect: { await socket.connect() }, disconnect: { await socket.disconnect() }, reconnect: { await socket.reconnectNow() }, verify: { [weak self] in
            let state = await socket.state
            if case .connecting = state { return }
            if await socket.isConnected {
                do { try await socket.ping(timeout: 3) }
                catch {
                    guard self?.socketIntent.current.required == true else { return }
                    await socket.reconnectNow()
                }
            } else if self?.socketIntent.current.required == true {
                await socket.reconnectNow()
            }
        })
        self.updateSocketIntent()
    }

    private func handleConnectionState(_ state: WebSocketConnectionState) {
        switch state {
        case let .connected(info):
            MMLog.log("websocket connected (connection \(info.connectionId), resumed: \(info.resumed))")
            self.noteConnection("ws", "connected (resumed: \(info.resumed))", connected: true)
            self.isConnected.with { $0 = true }
            self.isWaitingToReconnect.with { $0 = false }
            self.connectionGeneration.with { $0 += 1 }
            self.addTask(Task { [weak self] in await self?.reportPresenceActivity() })
            self.account.network.mattermostSetConnectionState(isConnected: true, isNetworkAvailable: true)
            // Agent turns (AgentThreadFollow.swift): back on the indicators after a reconnect.
            self.addTask(Task { [weak self] in await self?.agentResume() })
            // Bot topics: the forum DMs, and their titles (the plugin's events are not replayed).
            self.addTask(Task { [weak self] in
                await self?.refreshBotTopics(reason: "connected")
                await self?.reloadAllTopicTitles()
            })
            // Relay calls: the plugin's events are not replayed, so every (re)connect reloads the live calls, and the
            // voice bots (the plugin sends no event when its settings change).
            self.addTask(Task { [weak self] in
                await self?.refreshRelayCalls(reason: info.resumed ? "resumed connection" : "new connection")
                await self?.refreshRelayVoiceBots(reason: info.resumed ? "resumed connection" : "new connection")
            })
            if !info.resumed {
                self.addTask(Task { [weak self] in
                    await self?.catchUp()
                    // Phase 3C: saved posts may have changed while the socket was away.
                    await self?.loadSavedPostIds()
                    // Phase 3F: so may the own status (auto away, a DND that ended, another device).
                    await self?.refreshOwnProfile()
                })
            }
        case let .connecting(attempt):
            self.noteConnection("ws", "connecting, attempt \(attempt)", connected: false)
            self.isConnected.with { $0 = false }
            self.isWaitingToReconnect.with { $0 = false }
            self.account.network.mattermostSetConnectionState(isConnected: false, isNetworkAvailable: true)
        case let .waitingToReconnect(attempt, delay):
            self.noteConnection("ws", "waiting \(String(format: "%.1f", delay)) s before attempt \(attempt)", connected: false)
            self.isConnected.with { $0 = false }
            self.isWaitingToReconnect.with { $0 = true }
            self.account.network.mattermostSetConnectionState(isConnected: false, isNetworkAvailable: true)
        case .disconnected:
            self.noteConnection("ws", "disconnected", connected: false)
            self.isConnected.with { $0 = false }
            self.account.network.mattermostSetConnectionState(isConnected: false, isNetworkAvailable: true)
        case .unauthorized:
            self.noteConnection("ws", "unauthorized", connected: false)
            self.isConnected.with { $0 = false }
            MMLog.log("websocket: the server rejected the session token")
            self.account.network.mattermostSetConnectionState(isConnected: false, isNetworkAvailable: true)
            MattermostSync.sessionExpired(accountId: self.account.id, reason: "the WebSocket was rejected")
        }
    }

    /// Phase 4B: the app became active after `seconds` in the background (suspended, its WebSocket possibly dead
    /// without knowing it). A connection that doesn't answer a ping within 3 s, or one waiting for its next attempt,
    /// reconnects now; the reconnect resumes (missed events replayed) or catches up.
    func appBecameActive(afterBackground seconds: Double) {
        guard !self.isStopped else { return }
        MMLog.log("foreground: active after \(Int(seconds)) s; scheduling socket verification")
        self.noteConnection("foreground", "after \(Int(seconds)) s away, connected: \(self.isConnected.current); checking the socket")
        self.wakeBootstrap(reason: "foreground")
        self.updateSocketIntent(verify: true)
    }

    /// Phase 4G: reconnect now, whatever the socket's state (the certificate pins changed: the open connection was
    /// accepted under the old ones).
    func reconnectNow(reason: String) {
        guard !self.isStopped else { return }
        MMLog.log("websocket: reconnect requested (\(reason))")
        self.noteConnection("ws", "reconnect requested (\(reason))")
        self.updateSocketIntent(reconnect: true)
    }

    /// Phase 4B: the server answered a REST request, or the network path came back, while the WebSocket waits out
    /// its backoff (up to a minute after a long outage): reconnect now, at most every 5 s.
    func reconnectSoon(reason: String, wakesBootstrap: Bool = true) {
        if wakesBootstrap {
            // Before the WebSocket exists the bootstrap's retry wait is what holds "Connecting…".
            self.wakeBootstrap(reason: reason)
        }
        guard !self.isStopped, self.isWaitingToReconnect.current else {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let due = self.lastEarlyReconnect.with { last -> Bool in
            if now - last < 5.0 {
                return false
            }
            last = now
            return true
        }
        if !due {
            return
        }
        MMLog.log("websocket: reconnecting now (\(reason))")
        self.noteConnection("ws", "reconnecting early (\(reason))")
        self.updateSocketIntent(reconnect: true)
    }

    /// Stops everything `start()` started (logout, session expiry). The object is not reused; a new session
    /// gets a new `MattermostAccountSync`.
    func stop() {
        self.stoppedFlag.with { $0 = true }
        let tasks = self.tasks.with { tasks -> [Task<Void, Never>] in
            let current = tasks
            tasks.removeAll()
            return current
        }
        for task in tasks {
            task.cancel()
        }
        self.disposables.dispose()
        self.holeFiller = nil
        self.readStatePusher = nil
        // Write path (2A): the operation consumers stop when released. Sends handed to this sync's sender wait
        // for the next running sync of the account (a re-login) and go out with it (`PostSender.activeSync`).
        self.operationRunners = []
        self.isConnected.with { $0 = false }
        self.updateSocketIntent()
        Task { [weak self] in await self?.reportPresenceActivity() }
        self.account.network.mattermostSetConnectionState(isConnected: false, isNetworkAvailable: true)
        if self.updatingCount.with({ $0 }) > 0 {
            self.account.externalIsUpdating.set(.single(false))
        }
    }

    // MARK: Lookups (callable from any thread)

    func channelState(_ channelId: String) -> ChannelState? {
        return self.state.with { $0.channels[channelId] }
    }

    func channelId(forPeerId peerId: PeerId) -> String? {
        return self.state.with { $0.channelIdByPeerId[peerId] }
    }

    var ownUserId: String {
        return self.server.userId
    }

    var ownUsername: String {
        return self.state.with { $0.me?.username ?? "" }
    }

    /// The peer of a known user (written to Postbox), or nil.
    func userPeerId(_ userId: String) -> PeerId? {
        if userId == self.ownUserId {
            return self.ownPeerId
        }
        guard let peer = self.store.peer(mattermostId: userId), peer.kind == .user else {
            return nil
        }
        return MattermostPeerIds.userPeerId(peer.peerId)
    }

    func storeRef() -> StoreRef {
        return StoreRef(base: self.store)
    }

    // MARK: Users

    /// Fetches and writes the users among `ids` that are not known yet.
    func ensureUsers(_ ids: Set<String>) async {
        let missing = self.state.with { state in ids.filter { !$0.isEmpty && state.users[$0] == nil } }
        if missing.isEmpty {
            return
        }
        do {
            // At most 100 ids per request (a bootstrap batch can reference several hundred users).
            let ids = Array(missing)
            var users: [User] = []
            for start in stride(from: 0, to: ids.count, by: 100) {
                users.append(contentsOf: try await self.client.users(ids: Array(ids[start ..< min(ids.count, start + 100)])))
            }
            await self.postbox.mmTransaction { transaction in
                self.writeUsers(users, transaction: transaction)
            }
        } catch {
            MMLog.log("could not load users \(missing.sorted()): \(error)")
        }
    }

    /// Writes users as peers with cached data (every user needs cached data, or their chats never open).
    func writeUsers(_ users: [User], transaction: Transaction) {
        if users.isEmpty {
            return
        }
        var peers: [Peer] = []
        var usersByPeerId: [PeerId: User] = [:]
        for user in users {
            let peerId: PeerId
            if user.id == self.ownUserId {
                peerId = self.ownPeerId
            } else if let peer = self.store.allocatePeer(mattermostId: user.id, kind: .user, teamId: nil) {
                peerId = MattermostPeerIds.userPeerId(peer.peerId)
            } else {
                continue
            }
            // 4H: named as the user's display setting has them (`DisplayNames.swift`).
            peers.append(PeerConverter.user(user, peerId: peerId, names: self.peerNames(for: user), forumBot: user.isBot && self.isForumBot(userId: user.id)))
            usersByPeerId[peerId] = user
            // Phase 3F: the custom status emoji (the name's emoji status) needs its file stored to render.
            if let file = PeerConverter.customStatusEmojiFile(user) {
                transaction.storeMediaIfNotPresent(media: file)
            }
        }
        updatePeersCustom(transaction: transaction, peers: peers, update: { _, updated in
            return updated
        })
        transaction.updatePeerCachedData(peerIds: Set(usersByPeerId.keys), update: { peerId, current in
            let about = usersByPeerId[peerId].flatMap { user -> String? in
                if user.isBot {
                    return user.botDescription.isEmpty ? nil : user.botDescription
                }
                return user.position.isEmpty ? nil : user.position
            }
            return (current as? CachedUserData ?? CachedUserData())
                .withUpdatedAbout(about)
                .withUpdatedBusinessIntro(nil)
                .withUpdatedPeerStatusSettings(PeerStatusSettings())
                // Phase 3C: Mattermost pins posts in DMs and the self-DM too (the message menu's Pin).
                .withUpdatedCanPinMessages(true)
                // Relay calls: active users can be called (voice and video) from their DM, the calls plugin's voice
                // bots by voice only; other bots and deactivated users cannot, nor the own user (Saved Messages).
                .withUpdatedVoiceCallsAvailable(self.isRelayCallable(peerId: peerId, user: usersByPeerId[peerId]))
                .withUpdatedVideoCallsAvailable(self.isRelayVideoCallable(peerId: peerId, user: usersByPeerId[peerId]))
                .withUpdatedCallsPrivate(false)
        })
        let changed = self.state.with { state -> (ids: Set<String>, usernames: Set<String>) in
            var changed: (ids: Set<String>, usernames: Set<String>) = ([], [])
            for user in users {
                // What a group message's or channel's title and picture show of a member (ChannelPictures.swift).
                if let previous = state.users[user.id], previous.username == user.username, previous.firstName == user.firstName, previous.lastName == user.lastName, previous.nickname == user.nickname, previous.isBot == user.isBot, previous.lastPictureUpdate == user.lastPictureUpdate {
                } else {
                    changed.ids.insert(user.id)
                    changed.usernames.insert(user.username.lowercased())
                }
                state.users[user.id] = user
                state.userIdByUsername[user.username.lowercased()] = user.id
            }
            return changed
        }
        self.refreshPicturedChats(changedUserIds: changed.ids, changedUsernames: changed.usernames, transaction: transaction)
        if users.contains(where: { $0.customStatus?.expiryDate != nil }) {
            self.scheduleCustomStatusExpiry()
        }
    }

    /// Whether a user's DM offers a voice call (`CachedUserData.voiceCallsAvailable`): a person, or a bot the calls
    /// plugin lists in `voice_bots` (its agent answers).
    func isRelayCallable(peerId: PeerId, user: User?) -> Bool {
        guard let user, peerId != self.ownPeerId, !user.isDeactivated else {
            return false
        }
        if user.isBot {
            return self.isRelayVoiceBot(userId: user.id)
        }
        return true
    }

    /// Whether a user's DM offers a video call (`CachedUserData.videoCallsAvailable`): people only, a voice bot has
    /// no camera to answer with.
    func isRelayVideoCallable(peerId: PeerId, user: User?) -> Bool {
        guard let user, !user.isBot else {
            return false
        }
        return self.isRelayCallable(peerId: peerId, user: user)
    }

    func writePresences(_ statuses: [UserStatus], transaction: Transaction) {
        let now = Date()
        var presences: [PeerId: PeerPresence] = [:]
        for status in statuses where status.userId != self.ownUserId {
            guard let peerId = self.userPeerId(status.userId) else {
                continue
            }
            presences[peerId] = PeerConverter.presence(status: status.status, lastActivityAt: status.lastActivityAt, dndEndTime: status.dndEndTime, now: now)
        }
        // Phase 3F: the own status (Settings), from the same request.
        if let own = statuses.first(where: { $0.userId == self.ownUserId }) {
            self.ownProfile.values.with { $0.status = own }
            presences[self.ownPeerId] = PeerConverter.presence(status: own.status, lastActivityAt: own.lastActivityAt, dndEndTime: own.dndEndTime, now: now)
        }
        if !presences.isEmpty {
            transaction.updatePeerPresencesInternal(presences: presences, merge: { _, updated in
                return updated
            })
        }
    }

    // MARK: Channels

    /// Writes a channel (or DM) the user is a member of: peer, cached data, chat-list inclusion, mute
    /// state and the read state from the server counters. DM partners must already be written.
    @discardableResult
    func writeChannel(_ channel: Channel, member: ChannelMember, teamId: String, transaction: Transaction) -> ChannelState? {
        let kind: ChatKind
        let peerId: PeerId
        switch channel.type {
        case .directMessage:
            guard let partnerId = channel.directMessagePartnerId(myUserId: self.ownUserId) else {
                MMLog.log("DM \(channel.id) without a partner (\(channel.name))")
                return nil
            }
            self.store.setDirectChannel(channelId: channel.id, userId: partnerId)
            if partnerId == self.ownUserId {
                kind = .saved
                peerId = self.ownPeerId
            } else {
                guard let userPeerId = self.userPeerId(partnerId) else {
                    MMLog.log("DM \(channel.id): partner \(partnerId) unknown")
                    return nil
                }
                kind = .direct
                peerId = userPeerId
            }
        default:
            kind = .channel
            guard let peer = self.store.allocatePeer(mattermostId: channel.id, kind: channel.type == .groupMessage ? .groupMessage : .channel, teamId: channel.teamId.isEmpty ? nil : channel.teamId) else {
                return nil
            }
            peerId = MattermostPeerIds.channelPeerId(peer.peerId)
            let access = self.channelAccess(channel: channel, member: member, teamId: teamId)
            updatePeersCustom(transaction: transaction, peers: [self.channelPeer(channel, peerId: peerId, access: access)], update: { _, updated in
                return updated
            })
            let about = channel.purpose.isEmpty ? channel.header : channel.purpose
            transaction.updatePeerCachedData(peerIds: [peerId], update: { _, current in
                return (current as? CachedChannelData ?? CachedChannelData())
                    .withUpdatedAbout(about.isEmpty ? nil : about)
                    .withUpdatedParticipantsSummary(CachedChannelParticipantsSummary(memberCount: nil, adminCount: nil, bannedCount: nil, kickedCount: nil))
            })
        }

        // Every chat needs an inclusion: rows sort by `last_post_at` until messages load, and a channel without
        // one would also wait for Telegram's channel polling.
        let groupId: PeerGroupId = channel.isArchived ? Namespaces.PeerGroup.archive : .root
        transaction.updatePeerChatListInclusion(peerId, inclusion: .ifHasMessagesOrOneOf(groupId: groupId, pinningIndex: nil, minTimestamp: self.chatListMinTimestamp(channel)))

        let muted = member.notifyProps["mark_unread"] == "mention"
        // A mute for a time made on this device keeps its end (the plugin unmutes the server then): the sync must not
        // turn it into a mute for good.
        var muteUntil = Int32.max
        if muted, let current = transaction.getPeerNotificationSettings(id: peerId) as? TelegramPeerNotificationSettings,
           case let .muted(until) = current.muteState, until > Int32(Date().timeIntervalSince1970) {
            muteUntil = until
        }
        let notificationSettings = TelegramPeerNotificationSettings.defaultSettings.withUpdatedMuteState(muted ? .muted(until: muteUntil) : .unmuted)
        transaction.updateCurrentPeerNotificationSettings([peerId: notificationSettings])

        let channelState = ChannelState(channel: channel, member: member, kind: kind, peerId: peerId, teamId: teamId, mentionCount: self.memberMentionCount(member))
        self.state.with { state in
            state.channels[channel.id] = channelState
            state.channelIdByPeerId[peerId] = channel.id
        }
        self.applyServerReadState(channelId: channel.id, transaction: transaction)
        return channelState
    }

    /// Resets the read state and the mention badge from the server counters, resolving the max ids against
    /// the ID map (design: read state before messages, max ids once posts are known).
    func applyServerReadState(channelId: String, transaction: Transaction) {
        guard let channelState = self.channelState(channelId) else {
            return
        }
        let readState = ReadStateMapper.readState(channelId: channelId, store: self.storeRef(), counters: channelState.counters(collapsedThreads: self.isCollapsedThreads))
        transaction.resetIncomingReadStates([channelState.peerId: [Namespaces.Message.Cloud: .idBased(
            maxIncomingReadId: readState.maxIncomingReadId,
            maxOutgoingReadId: channelState.kind == .direct ? self.outgoingReadMaxId(channelId: channelId) : 0,
            maxKnownId: readState.maxKnownId,
            // Bot topics: a forum DM also counts its topics' unread replies (`BotTopicsSync.swift`).
            count: readState.unreadCount + self.forumUnreadReplies(channelId: channelId),
            markedUnread: false
        )]])
        // Before the count: removing a tag lowers the stored count.
        self.clearReadMentionTags(peerId: channelState.peerId, maxReadId: readState.maxIncomingReadId, transaction: transaction)
        self.applyMentionCount(channelState.mentionCount, peerId: channelState.peerId, transaction: transaction)
    }

    func applyMentionCount(_ count: Int32, peerId: PeerId, transaction: Transaction) {
        let showsBadge = self.state.with { state -> Bool in
            guard let channelId = state.channelIdByPeerId[peerId], let channelState = state.channels[channelId] else {
                return true
            }
            return channelState.showsMentionBadge
        }
        // `maxId` at the top of the id space: tagged messages added later don't count themselves again; live
        // mentions update the count explicitly.
        transaction.replaceMessageTagSummary(peerId: peerId, threadId: nil, tagMask: .unseenPersonalMessage, namespace: Namespaces.Message.Cloud, customTag: nil, count: showsBadge ? max(0, count) : 0, maxId: Int32.max - 1)
        // Every change of a channel's count lands here, after the state has it: the Mentions counter reads again.
        self.mentionsVersionPromise.set(self.mentionsVersion.with { value -> Int in
            value += 1
            return value
        })
    }

    /// Read mentions stop being mentions. Telegram drops the tag when a mention is consumed
    /// (`ConsumablePersonalMentionMessageAttribute`), which Relay's messages don't carry, so a tag stayed for good
    /// and the chat's @ button jumped to the oldest mention ever received instead of the first unread one.
    func clearReadMentionTags(peerId: PeerId, maxReadId: Int32, transaction: Transaction) {
        let readIds = transaction.getMessageIndicesWithTag(peerId: peerId, threadId: nil, namespace: Namespaces.Message.Cloud, tag: .unseenPersonalMessage).map(\.id).filter { $0.id <= maxReadId }
        for id in readIds {
            transaction.updateMessage(id, update: { current in
                var tags = current.tags
                tags.remove(.unseenPersonalMessage)
                return .update(StoreMessage.mmCopy(of: current, id: current.id, threadId: current.threadId, attributes: current.attributes, tags: tags))
            })
        }
    }

    /// Context for converting posts of `channelId` inside a transaction.
    func conversionContext(channelId: String, entries: [String: MessageIdEntry]) -> PostConversionContext? {
        guard let channelState = self.channelState(channelId) else {
            return nil
        }
        let store = self.store
        var context = PostConversionContext(
            ownUserId: self.ownUserId,
            showsMentionBadge: channelState.showsMentionBadge,
            ownUsername: self.ownUsername.lowercased(),
            accountPeerId: self.ownPeerId,
            chatPeerId: channelState.peerId,
            kind: channelState.kind,
            serverURL: self.server.url,
            lastViewedAt: channelState.member.lastViewedAt,
            userPeerId: { [weak self] userId in
                return self?.userPeerId(userId)
            },
            usernamePeerId: { [weak self] username in
                guard let self = self, let userId = self.state.with({ $0.userIdByUsername[username.lowercased()] }) else {
                    return nil
                }
                return self.userPeerId(userId)
            },
            userDisplayName: { [weak self] userId in
                // 4H: as the user's display setting names users (a permalink preview's title).
                guard let self, let user = self.state.with({ $0.users[userId] }) else {
                    return nil
                }
                return self.displayName(of: user)
            },
            localId: { postId in
                if let entry = entries[postId] {
                    return entry.isDeleted ? nil : entry.localId
                }
                if let entry = store.entries(channelId: channelId, postIds: [postId])[postId], !entry.isDeleted {
                    return entry.localId
                }
                return nil
            },
            mediaId: { fileId in
                return store.allocateMediaId(fileId: fileId)
            },
            collapsedThreads: self.isCollapsedThreads,
            richContent: self.richContent,
            forwardedMessageId: { [weak self] channelId, postId in
                // 4H: a forward's header opens the forwarded post where it is stored.
                guard let self, let channelState = self.channelState(channelId), let entry = store.entries(channelId: channelId, postIds: [postId])[postId], !entry.isDeleted else {
                    return nil
                }
                return MessageId(peerId: channelState.peerId, namespace: Namespaces.Message.Cloud, id: entry.localId)
            }
        )
        context.approvalState = { [weak self] postId in
            return self?.approvalAnswers().state(postId: postId) ?? .open
        }
        let ownUserId = self.ownUserId
        let isDirect = channelState.kind == .direct
        let partnerId = isDirect ? channelState.channel.directMessagePartnerId(myUserId: ownUserId) : nil
        context.approvalBotAllowed = { [weak self] userId in
            if isDirect {
                return userId == partnerId
            }
            // Channels and groups: only the person's own agents (bots they have a DM with).
            return self?.state.with { state in
                state.channels.values.contains(where: { $0.kind == .direct && $0.channel.directMessagePartnerId(myUserId: ownUserId) == userId })
            } ?? false
        }
        return context
    }
}

/// A value-type `MessageIdStore` forwarding to the account's store, for the allocator's generic API.
struct StoreRef: MessageIdStore {
    let base: MattermostSyncStore

    func entries(channelId: String, postIds: [String]) -> [String: MessageIdEntry] {
        return self.base.entries(channelId: channelId, postIds: postIds)
    }

    func entries(channelId: String, keyRange: ClosedRange<PostOrderKey>) -> [MessageIdEntry] {
        return self.base.entries(channelId: channelId, keyRange: keyRange)
    }

    func entries(channelId: String, olderThan key: PostOrderKey?, limit: Int) -> [MessageIdEntry] {
        return self.base.entries(channelId: channelId, olderThan: key, limit: limit)
    }

    func entries(channelId: String, newerThan key: PostOrderKey?, limit: Int) -> [MessageIdEntry] {
        return self.base.entries(channelId: channelId, newerThan: key, limit: limit)
    }

    func entries(channelId: String, fromLocalId localId: Int32, ascending: Bool, limit: Int) -> [MessageIdEntry] {
        return self.base.entries(channelId: channelId, fromLocalId: localId, ascending: ascending, limit: limit)
    }

    func islands(channelId: String) -> [HistoryIsland] {
        return self.base.islands(channelId: channelId)
    }

    func unmappedTombstones(channelId: String, among postIds: [String]) -> Set<String> {
        return self.base.unmappedTombstones(channelId: channelId, among: postIds)
    }

    mutating func apply(_ changes: MessageIdChangeSet) {
        self.base.apply(changes)
    }
}
