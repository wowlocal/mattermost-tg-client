import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// Bot topics (docs/relay-bot-topics.md): a DM with a bot that answers in threads is shown as Telegram's bot forum
/// (user-managed, top tabs), one topic per Mattermost thread. This file keeps:
/// - which bot DMs are forums (learned reply style, stored evidence, the debug override; sticky once on), published to
///   `MattermostBackend` (main history without the root tag), Postbox (chat list rows) and the bots' peers (`hasForum`);
/// - the DM's messages in the forum layout (a topic root carries its own local id as thread id) when it switches;
/// - one `MessageHistoryThreadData` per topic (title, read state), written with the messages that change it;
/// - topic titles from the org.relaychat.browser plugin (loaded per DM, live by its WebSocket event);
/// - the DM's unread count: its unread root posts plus its topics' unread replies.
/// The rules themselves are `BotTopics` (MattermostSyncCore).
extension MattermostAccountSync {
    static let botTopicsOverrideCursor = "bot_topics_override"
    /// Channel ids of the DMs that became forums (sticky until the bot is seen answering flat or an override says off).
    static let botTopicsForumsCursor = "bot_topics_forums"
    static let topicTitleEvent = "custom_org.relaychat.browser_topic_title"
    /// The forum DMs as last decided (channel id → chat peer id), restored at start before the bootstrap writes peers.
    static let botTopicsCurrentCursor = "bot_topics_current"

    struct BotTopicsOverrides: Codable, Equatable {
        var global: BotTopics.Override = .auto
        /// Bot user id → override.
        var bots: [String: BotTopics.Override] = [:]
    }

    // MARK: Which DMs

    func isForumChannel(_ channelId: String) -> Bool {
        return self.state.with { $0.forumChannels.contains(channelId) }
    }

    /// Whether the bot's DM with the person is a forum (its peer gets `hasForum`). A DM's chat is the bot's user peer;
    /// the published set is there from the start (`restoreBotTopics`), before the bootstrap loads the channels.
    func isForumBot(userId: String) -> Bool {
        guard let peerId = self.userPeerId(userId) else {
            return false
        }
        return MattermostBackend.isForumPeer(accountPeerId: self.ownPeerId, peerId: peerId)
    }

    func botTopicsOverrides() -> BotTopicsOverrides {
        guard let raw = self.store.cursor(MattermostAccountSync.botTopicsOverrideCursor), let data = raw.data(using: .utf8), let value = try? JSONDecoder().decode(BotTopicsOverrides.self, from: data) else {
            return BotTopicsOverrides()
        }
        return value
    }

    func setBotTopicsOverride(_ value: BotTopics.Override, botUserId: String?) async {
        var overrides = self.botTopicsOverrides()
        if let botUserId {
            overrides.bots[botUserId] = value == .auto ? nil : value
        } else {
            overrides.global = value
        }
        if let data = try? JSONEncoder().encode(overrides), let raw = String(data: data, encoding: .utf8) {
            self.store.setCursor(MattermostAccountSync.botTopicsOverrideCursor, raw)
        }
        MMLog.log("bot topics: override \(botUserId ?? "all bots") → \(value.rawValue)")
        await self.refreshBotTopics(reason: "override")
    }

    private func storedForumChannels() -> Set<String> {
        guard let raw = self.store.cursor(MattermostAccountSync.botTopicsForumsCursor), let data = raw.data(using: .utf8), let value = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(value)
    }

    private func setStoredForumChannels(_ value: Set<String>) {
        if let data = try? JSONEncoder().encode(value.sorted()), let raw = String(data: data, encoding: .utf8) {
            self.store.setCursor(MattermostAccountSync.botTopicsForumsCursor, raw)
        }
    }

    /// Decides the forum DMs again (start, (re)connect, a learned style, the override, collapsed threads switched) and
    /// switches the DMs that changed.
    func refreshBotTopics(reason: String) async {
        // Before the bootstrap the channels and users are not all known: a DM missing from them would switch off.
        if reason != "bootstrap" && !self.state.with({ $0.isBootstrapped }) {
            return
        }
        let ownUserId = self.ownUserId
        let botDMs: [(channelId: String, botUserId: String, peerId: PeerId)] = self.state.with { state in
            var result: [(String, String, PeerId)] = []
            for (channelId, channelState) in state.channels where channelState.kind == .direct {
                guard let partner = channelState.channel.directMessagePartnerId(myUserId: ownUserId), partner != ownUserId, state.users[partner]?.isBot == true else {
                    continue
                }
                result.append((channelId, partner, channelState.peerId))
            }
            return result
        }
        let overrides = self.botTopicsOverrides()
        var sticky = self.storedForumChannels()
        var forums = Set<String>()
        if self.isCollapsedThreads {
            for dm in botDMs {
                let perBot = overrides.bots[dm.botUserId]
                let effective = perBot ?? overrides.global
                var style = self.agentStyle(botUserId: dm.botUserId)
                if style == nil, effective == .auto, let learned = await self.serverReplyStyle(channelId: dm.channelId, botUserId: dm.botUserId) {
                    // Not known on this device yet (a fresh install): the DM's newest answered turn on the server.
                    self.noteInferredStyle(learned, botUserId: dm.botUserId)
                    style = learned
                }
                if let decided = BotTopics.stickyDecision(effective: effective, style: style, isSticky: sticky.contains(dm.channelId)) {
                    if decided {
                        forums.insert(dm.channelId)
                    } else {
                        sticky.remove(dm.channelId)
                    }
                    continue
                }
                var evidence = false
                if style == nil {
                    // The stored history's newest answered turn (a flat answer leaves the DM plain).
                    evidence = await self.inferAgentStyle(peerId: dm.peerId) == .thread
                }
                if BotTopics.isForum(override: overrides.global, perBot: perBot, style: style, storedThreadEvidence: evidence) {
                    forums.insert(dm.channelId)
                }
            }
            // Sticky: a DM that became a forum by what the bot does stays one (an unknown style, a reinstall, a quiet bot do
            // not take the tabs away) until the bot is seen answering flat or an override turns it off. Forced ones are not
            // remembered.
            for dm in botDMs where forums.contains(dm.channelId) && (overrides.bots[dm.botUserId] ?? overrides.global) == .auto {
                sticky.insert(dm.channelId)
            }
            self.setStoredForumChannels(sticky)
        }
        let previous = self.state.with { state -> Set<String> in
            let previous = state.forumChannels
            state.forumChannels = forums
            return previous
        }
        let added = forums.subtracting(previous)
        let removed = previous.subtracting(forums)
        self.publishForumPeers()
        self.saveCurrentForums()
        if added.isEmpty && removed.isEmpty {
            await self.postbox.mmTransaction { transaction in
                transaction.setChatListTopMessageTagExceptions(self.forumPeerIds())
            }
            return
        }
        MMLog.log("bot topics (\(reason)): forums \(forums.sorted()), +\(added.sorted()) -\(removed.sorted())")
        let changedBots = botDMs.filter { added.contains($0.channelId) || removed.contains($0.channelId) }.map(\.botUserId)
        let users = self.state.with { state in changedBots.compactMap { state.users[$0] } }
        await self.postbox.mmTransaction { transaction in
            transaction.setChatListTopMessageTagExceptions(self.forumPeerIds())
            self.writeUsers(users, transaction: transaction)
        }
        for channelId in added {
            await self.switchForumLayout(channelId: channelId, isForum: true)
        }
        for channelId in removed {
            await self.switchForumLayout(channelId: channelId, isForum: false)
        }
        for channelId in added {
            self.addTask(Task { [weak self] in
                await self?.loadTopicTitles(channelId: channelId)
            })
        }
        if !removed.isEmpty {
            // The "N replies" buttons of the DMs that left forum mode come back from the threads list.
            await self.reloadAllThreads()
        }
    }

    /// The bot's reply style from the DM's newest page on the server (`BotTopics.replyStyle`), nil when it says nothing
    /// or the request fails.
    func serverReplyStyle(channelId: String, botUserId: String) async -> AgentReplyStyle? {
        // One request per DM per 10 minutes while it says nothing (a bot that never answers: Playbooks, Calls).
        let key = "\(self.account.id.int64):\(channelId)"
        let now = Date()
        let recentlyAsked = serverReplyStyleAsked.with { asked -> Bool in
            if let at = asked[key], now.timeIntervalSince(at) < 600 {
                return true
            }
            asked[key] = now
            return false
        }
        guard !recentlyAsked, let list = try? await self.client.posts(channelId: channelId, page: 0, perPage: 60) else {
            return nil
        }
        let posts = list.orderedPosts.map { post in
            BotTopics.StylePost(id: post.id, userId: post.userId, rootId: post.rootId, message: post.message, fromPlugin: post.props["from_plugin"]?.boolValue == true || post.props["from_plugin"]?.stringValue == "true", isSystem: !post.type.isEmpty)
        }
        return BotTopics.replyStyle(newestFirst: posts, botUserId: botUserId, ownUserId: self.ownUserId)
    }

    /// The forum DMs as last decided, before any chat opens: the main history, the chat list rows and the bots'
    /// `hasForum` flags stay as they were while the bootstrap runs.
    func restoreBotTopics() {
        guard let raw = self.store.cursor(MattermostAccountSync.botTopicsCurrentCursor), let data = raw.data(using: .utf8), let value = try? JSONDecoder().decode([String: Int64].self, from: data) else {
            return
        }
        self.state.with { $0.forumChannels = Set(value.keys) }
        let peerIds = Set(value.values.map { PeerId($0) })
        MattermostBackend.setForumPeers(peerIds, accountPeerId: self.ownPeerId)
        let _ = self.postbox.transaction { transaction in
            transaction.setChatListTopMessageTagExceptions(peerIds)
        }.start()
        MMLog.log("bot topics: \(value.count) forum DM(s) (last known)")
    }

    private func saveCurrentForums() {
        let value: [String: Int64] = self.state.with { state in
            var result: [String: Int64] = [:]
            for channelId in state.forumChannels {
                if let peerId = state.channels[channelId]?.peerId {
                    result[channelId] = peerId.toInt64()
                }
            }
            return result
        }
        if let data = try? JSONEncoder().encode(value), let raw = String(data: data, encoding: .utf8) {
            self.store.setCursor(MattermostAccountSync.botTopicsCurrentCursor, raw)
        }
    }

    private func forumPeerIds() -> Set<PeerId> {
        return self.state.with { state in
            Set(state.forumChannels.compactMap { state.channels[$0]?.peerId })
        }
    }

    func publishForumPeers() {
        MattermostBackend.setForumPeers(self.forumPeerIds(), accountPeerId: self.ownPeerId)
    }

    // MARK: Conversion

    /// Whether a top-level post of a forum DM is a topic root (`BotTopics.isTopicRoot`). `repliedRoots`: roots that
    /// replies being written right now point at (not in the id map's thread index yet).
    func isTopicRootPost(_ post: Post, channelId: String, repliedRoots: Set<String>) -> Bool {
        if !post.rootId.isEmpty {
            return false
        }
        let isOwn = post.userId == self.ownUserId
        var hasReplies = post.replyCount > 0 || repliedRoots.contains(post.id)
        if !hasReplies && !isOwn {
            hasReplies = !(self.store.threadReplies(rootPostIds: [post.id], channelId: channelId)[post.id] ?? []).filter({ !$0.isDeleted }).isEmpty || self.followedThread(rootPostId: post.id) != nil
        }
        return BotTopics.isTopicRoot(isOwn: isOwn, hasReplies: hasReplies, isSystem: !post.type.isEmpty, text: post.message)
    }

    /// Sets the forum fields of a conversion context of `channelId`.
    func applyForumContext(_ context: inout PostConversionContext, channelId: String, posts: [Post]) {
        guard self.isForumChannel(channelId) else {
            return
        }
        let repliedRoots = Set(posts.compactMap { $0.rootId.isEmpty ? nil : $0.rootId })
        context.forumTopics = true
        context.isTopicRoot = { [weak self] post in
            return self?.isTopicRootPost(post, channelId: channelId, repliedRoots: repliedRoots) ?? false
        }
    }

    /// After messages of a forum DM were written: the records of the topics they belong to (same transaction, so a
    /// new topic never shows without its record).
    func noteForumTopics(channelId: String, posts: [Post], transaction: Transaction) {
        guard self.isForumChannel(channelId) else {
            return
        }
        var roots = Set<String>()
        for post in posts {
            roots.insert(post.rootId.isEmpty ? post.id : post.rootId)
        }
        self.writeTopicRecords(channelId: channelId, rootPostIds: roots, transaction: transaction)
    }

    // MARK: Layout switch

    /// Brings a DM's stored messages into the forum layout (or back): topic roots in their own topic and without the
    /// "N replies" button; the topic records and the "topic list complete" marker; the DM's read count.
    func switchForumLayout(channelId: String, isForum: Bool) async {
        guard let channelState = self.channelState(channelId) else {
            return
        }
        let peerId = channelState.peerId
        let updated = await self.postbox.mmTransaction { transaction -> Int in
            let entries = self.store.allEntries(channelId: channelId)
            var postIdByLocalId: [Int32: String] = [:]
            var localIdByPostId: [String: Int32] = [:]
            for entry in entries where !entry.isDeleted {
                postIdByLocalId[entry.localId] = entry.postId
                localIdByPostId[entry.postId] = entry.localId
            }
            // Roots with replies stored (replies carry their root's local id as thread id).
            var repliedRootIds = Set<Int32>()
            transaction.withAllMessages(peerId: peerId, namespace: Namespaces.Message.Cloud, { message in
                if let threadId = message.threadId, let rootId = Int32(exactly: threadId), threadId != Int64(message.id.id), message.attributes.contains(where: { $0 is ReplyMessageAttribute }) {
                    repliedRootIds.insert(rootId)
                }
                return true
            })
            var updates: [(MessageId, Int64?, [MessageAttribute])] = []
            var topicRoots: [String] = []
            transaction.withAllMessages(peerId: peerId, namespace: Namespaces.Message.Cloud, { message in
                if message.attributes.contains(where: { $0 is ReplyMessageAttribute }) {
                    return true // a reply: already in its root's thread
                }
                guard let postId = postIdByLocalId[message.id.id] else {
                    return true
                }
                // A later part of a multi-file post (`<post id>#NN`) follows its first part.
                let basePostId = postId.split(separator: "#").first.map(String.init) ?? postId
                guard let baseLocalId = localIdByPostId[basePostId] else {
                    return true
                }
                var threadId = message.threadId
                var attributes = message.attributes
                if isForum {
                    let isOwn = !message.flags.contains(.Incoming)
                    let isTopic = BotTopics.isTopicRoot(isOwn: isOwn, hasReplies: repliedRootIds.contains(baseLocalId) || self.followedThread(rootPostId: basePostId) != nil, isSystem: message.media.contains(where: { $0 is TelegramMediaAction }), text: message.text)
                    threadId = isTopic ? Int64(baseLocalId) : nil
                    attributes.removeAll(where: { $0 is ReplyThreadMessageAttribute })
                    if isTopic && postId == basePostId {
                        topicRoots.append(basePostId)
                    }
                } else if threadId != nil {
                    threadId = nil
                }
                let attributesChanged = attributes.count != message.attributes.count
                if threadId != message.threadId || attributesChanged {
                    updates.append((message.id, threadId, attributes))
                }
                return true
            })
            for (id, threadId, attributes) in updates {
                transaction.updateMessage(id, update: { current in
                    return .update(StoreMessage.mmCopy(of: current, id: current.id, threadId: threadId, attributes: attributes))
                })
            }
            if isForum {
                self.writeTopicRecords(channelId: channelId, rootPostIds: Set(topicRoots), transaction: transaction)
                mattermostSetForumTopicListComplete(transaction: transaction, peerId: peerId, isComplete: true)
            } else {
                for threadId in repliedRootIds {
                    mattermostSetForumTopic(transaction: transaction, peerId: peerId, threadId: Int64(threadId), data: nil)
                }
                for (localId, _) in postIdByLocalId where mattermostForumTopic(transaction: transaction, peerId: peerId, threadId: Int64(localId)) != nil {
                    mattermostSetForumTopic(transaction: transaction, peerId: peerId, threadId: Int64(localId), data: nil)
                }
                mattermostSetForumTopicListComplete(transaction: transaction, peerId: peerId, isComplete: false)
            }
            self.applyServerReadState(channelId: channelId, transaction: transaction)
            return updates.count
        }
        MMLog.log("bot topics: \(channelId) \(isForum ? "is a forum" : "left forum mode") (\(updated) message(s) moved)")
    }

    /// After the id allocator renumbered part of a forum DM, the topic ids moved with their roots: rebuild.
    func forumDMRenumbered(channelId: String, transaction: Transaction) {
        guard self.isForumChannel(channelId), let channelState = self.channelState(channelId) else {
            return
        }
        let peerId = channelState.peerId
        var roots = Set<String>()
        for entry in self.store.allEntries(channelId: channelId) where !entry.isDeleted && !entry.postId.contains("#") {
            let threadId = Int64(entry.localId)
            if mattermostForumTopic(transaction: transaction, peerId: peerId, threadId: threadId) != nil {
                roots.insert(entry.postId)
            } else if let message = transaction.getMessage(MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: entry.localId)), message.threadId == threadId {
                roots.insert(entry.postId)
            }
        }
        self.writeTopicRecords(channelId: channelId, rootPostIds: roots, transaction: transaction)
    }

    // MARK: Records

    /// Writes (or removes) the topic record of each root, from the stored messages, the followed thread and the stored
    /// title, keeping what the person set locally (mute, pin, close, icon).
    func writeTopicRecords(channelId: String, rootPostIds: Set<String>, transaction: Transaction) {
        guard !rootPostIds.isEmpty, let channelState = self.channelState(channelId) else {
            return
        }
        let peerId = channelState.peerId
        let (titles, titlesLoaded) = self.state.with { ($0.topicTitles[channelId] ?? [:], $0.topicTitlesLoaded.contains(channelId)) }
        let rootEntries = self.store.entries(channelId: channelId, postIds: Array(rootPostIds))
        let repliesByRoot = self.store.threadReplies(rootPostIds: Array(rootPostIds), channelId: channelId)
        for rootPostId in rootPostIds {
            guard let rootEntry = rootEntries[rootPostId] else {
                continue
            }
            let threadId = Int64(rootEntry.localId)
            let rootMessageId = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: rootEntry.localId)
            // A reply is never a topic root (a renumber's scan may name one).
            if let message = transaction.getMessage(rootMessageId), message.attributes.contains(where: { ($0 as? ReplyMessageAttribute)?.messageId.peerId == peerId }) {
                continue
            }
            guard !rootEntry.isDeleted, let rootMessage = transaction.getMessage(rootMessageId) else {
                // The root was deleted (the topic was deleted): no record.
                if rootEntry.isDeleted, mattermostForumTopic(transaction: transaction, peerId: peerId, threadId: threadId) != nil {
                    mattermostSetForumTopic(transaction: transaction, peerId: peerId, threadId: threadId, data: nil)
                }
                continue
            }
            let replies = (repliesByRoot[rootPostId] ?? []).filter { !$0.isDeleted }
            let isOwn = !rootMessage.flags.contains(.Incoming)
            let followed = self.followedThread(rootPostId: rootPostId)
            let isTopic = BotTopics.isTopicRoot(isOwn: isOwn, hasReplies: !replies.isEmpty || (followed?.replyCount ?? 0) > 0, isSystem: rootMessage.media.contains(where: { $0 is TelegramMediaAction }), text: rootMessage.text)
            let existing = mattermostForumTopic(transaction: transaction, peerId: peerId, threadId: threadId)
            guard isTopic else {
                if existing != nil {
                    mattermostSetForumTopic(transaction: transaction, peerId: peerId, threadId: threadId, data: nil)
                }
                continue
            }
            // A bot's post that got its first reply becomes a topic: it moves into its own thread.
            if rootMessage.threadId != threadId {
                let partIds = self.store.entries(channelId: channelId, keyRange: rootEntry.key.partsRange).filter { !$0.isDeleted }.map(\.localId)
                for localId in Set([rootEntry.localId] + partIds) {
                    transaction.updateMessage(MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: localId), update: { current in
                        var attributes = current.attributes
                        attributes.removeAll(where: { $0 is ReplyThreadMessageAttribute })
                        return .update(StoreMessage.mmCopy(of: current, id: current.id, threadId: threadId, attributes: attributes))
                    })
                }
            }
            var messages: [BotTopics.Message] = [BotTopics.Message(localId: rootEntry.localId, createAt: rootEntry.createAt, isIncoming: rootMessage.flags.contains(.Incoming))]
            for reply in replies {
                guard let message = transaction.getMessage(MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: reply.localId)) else {
                    continue
                }
                messages.append(BotTopics.Message(localId: reply.localId, createAt: reply.createAt, isIncoming: message.flags.contains(.Incoming), isLaterPart: reply.postId.contains("#")))
            }
            let readState = BotTopics.readState(messages: messages, lastViewedAt: followed?.lastViewedAt, serverUnread: followed.map { $0.unreadReplies })
            var fileName: String?
            var mediaLabel: String?
            let russian = BotTopics.interfaceIsRussian
            for media in rootMessage.media {
                if let file = media as? TelegramMediaFile {
                    fileName = file.fileName
                    if file.isVoice {
                        mediaLabel = russian ? "Голосовое сообщение" : "Voice Message"
                    } else if file.isInstantVideo {
                        mediaLabel = russian ? "Видеосообщение" : "Video Message"
                    }
                    break
                } else if media is TelegramMediaImage {
                    mediaLabel = russian ? "Фото" : "Photo"
                    break
                }
            }
            var title = BotTopics.title(stored: titles[rootPostId], rootText: rootMessage.text, fileName: fileName, mediaLabel: mediaLabel)
            // Until the channel's titles have loaded (start, plugin unreachable) a record keeps the title it has, unless
            // a live event named this topic.
            if !titlesLoaded, titles[rootPostId] == nil, let existing, !existing.info.title.isEmpty {
                title = existing.info.title
            }
            let info = EngineMessageHistoryThread.Info(title: title, icon: existing?.info.icon, iconColor: existing?.info.iconColor ?? BotTopics.iconColor(rootPostId: rootPostId))
            let data = MessageHistoryThreadData(
                creationDate: rootMessage.timestamp,
                isOwnedByMe: isOwn,
                author: rootMessage.author?.id ?? peerId,
                info: info,
                incomingUnreadCount: readState.incomingUnreadCount,
                isMarkedUnread: (existing?.isMarkedUnread ?? false) && readState.incomingUnreadCount > 0,
                maxIncomingReadId: readState.maxIncomingReadId,
                maxKnownMessageId: readState.maxKnownMessageId,
                maxOutgoingReadId: readState.maxOutgoingReadId,
                isClosed: existing?.isClosed ?? false,
                isHidden: existing?.isHidden ?? false,
                notificationSettings: existing?.notificationSettings ?? TelegramPeerNotificationSettings.defaultSettings,
                isMessageFeeRemoved: existing?.isMessageFeeRemoved ?? false
            )
            if data != existing {
                mattermostSetForumTopic(transaction: transaction, peerId: peerId, threadId: threadId, data: data)
            }
        }
        mattermostSetForumTopicListComplete(transaction: transaction, peerId: peerId, isComplete: true)
    }

    /// The records of every topic of the forum DMs whose followed threads changed (`thread_updated`, read changes, a
    /// threads list reload), and the DMs' unread counts.
    func forumThreadsChanged(rootPostIds: Set<String>? = nil) async {
        let forums = self.state.with { $0.forumChannels }
        if forums.isEmpty {
            return
        }
        // Root post id → channel, for the followed threads of forum DMs.
        let byChannel: [String: Set<String>] = self.state.with { state in
            var result: [String: Set<String>] = [:]
            for teamThreads in state.threads.values {
                for (rootId, thread) in teamThreads.threads {
                    guard let channelId = thread.post?.channelId, forums.contains(channelId) else {
                        continue
                    }
                    if let rootPostIds, !rootPostIds.contains(rootId) {
                        continue
                    }
                    result[channelId, default: []].insert(rootId)
                }
            }
            return result
        }
        if byChannel.isEmpty && rootPostIds != nil {
            return
        }
        await self.postbox.mmTransaction { transaction in
            for (channelId, roots) in byChannel {
                self.writeTopicRecords(channelId: channelId, rootPostIds: roots, transaction: transaction)
                self.applyServerReadState(channelId: channelId, transaction: transaction)
            }
        }
    }

    /// A forum DM's unread count on top of its root posts: Σ its followed threads' unread replies.
    func forumUnreadReplies(channelId: String) -> Int32 {
        guard self.isForumChannel(channelId) else {
            return 0
        }
        return self.state.with { state in
            var total: Int64 = 0
            var seen = Set<String>()
            for teamThreads in state.threads.values {
                for (rootId, thread) in teamThreads.threads where thread.post?.channelId == channelId && seen.insert(rootId).inserted {
                    total += max(0, thread.unreadReplies)
                }
            }
            return Int32(clamping: total)
        }
    }

    // MARK: Reading

    /// A topic marked read from its menu or the chat list (TelegramCore `mattermostForumTopicMarkedRead`).
    func markForumTopicRead(peerId: PeerId, threadId: Int64) async {
        guard let reference = self.threadReference(peerId: peerId, threadId: threadId) else {
            return
        }
        // Past the thread's newest reply even when this device's clock runs behind the server's.
        let now = max(Int64(Date().timeIntervalSince1970 * 1000), (self.followedThread(rootPostId: reference.rootPostId)?.lastReplyAt ?? 0) + 1)
        do {
            try await self.client.markThreadRead(teamId: reference.teamId, threadId: reference.rootPostId, timestamp: now)
            self.state.with { state in
                for teamId in Array(state.threads.keys) {
                    if var item = state.threads[teamId]?.threads[reference.rootPostId] {
                        item.unreadReplies = 0
                        item.unreadMentions = 0
                        item.lastViewedAt = max(item.lastViewedAt, now)
                        state.threads[teamId]?.threads[reference.rootPostId] = item
                    }
                }
            }
            self.threadsChanged()
            await self.forumThreadsChanged(rootPostIds: [reference.rootPostId])
            MMLog.log("bot topics: topic \(reference.rootPostId) marked read")
        } catch {
            MMLog.log("bot topics: marking \(reference.rootPostId) read failed: \(error)")
        }
    }

    // MARK: Titles

    /// The titles of a forum DM's topics from the server plugin (`GET /v2/topics?channel_id=`).
    func loadTopicTitles(channelId: String) async {
        guard self.isForumChannel(channelId) else {
            return
        }
        let started = CFAbsoluteTimeGetCurrent()
        guard let response = await MattermostSync.agentBrowserRequest(accountId: self.account.id, method: "GET", path: "v2/topics?channel_id=\(channelId)", body: nil), response.status == 200 else {
            MMLog.log("bot topics: titles of \(channelId) not loaded (plugin 0.10.0+ needed)")
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any], let titles = object["titles"] as? [String: String] else {
            return
        }
        let previous = self.state.with { state -> [String: String] in
            let previous = state.topicTitles[channelId] ?? [:]
            // The loaded map, with the live events that arrived after the request went out on top.
            var merged = titles
            for (root, at) in state.topicTitleEventAt[channelId] ?? [:] where at >= started {
                merged[root] = previous[root]
            }
            state.topicTitles[channelId] = merged
            state.topicTitlesLoaded.insert(channelId)
            return previous
        }
        let current = self.state.with { $0.topicTitles[channelId] ?? [:] }
        let changed = Set(current.keys).union(previous.keys).filter { current[$0] != previous[$0] }
        // The first load also settles records that kept their old title while the titles were unknown.
        let roots = changed.isEmpty ? Set<String>() : changed
        if roots.isEmpty {
            return
        }
        await self.postbox.mmTransaction { transaction in
            self.writeTopicRecords(channelId: channelId, rootPostIds: roots, transaction: transaction)
        }
        MMLog.log("bot topics: \(titles.count) title(s) in \(channelId), \(changed.count) changed")
    }

    /// Every forum DM's titles, after a (re)connect (the plugin's events are not replayed).
    func reloadAllTopicTitles() async {
        for channelId in self.state.with({ $0.forumChannels }) {
            await self.loadTopicTitles(channelId: channelId)
        }
    }

    /// `custom_org.relaychat.browser_topic_title` {channel_id, root_id, title}.
    func applyTopicTitleEvent(_ event: WebSocketEvent) async {
        guard let channelId = event.data["channel_id"]?.stringValue, let rootId = event.data["root_id"]?.stringValue, !rootId.isEmpty else {
            return
        }
        let title = event.data["title"]?.stringValue ?? ""
        self.state.with { state in
            state.topicTitles[channelId, default: [:]][rootId] = title.isEmpty ? nil : title
            state.topicTitleEventAt[channelId, default: [:]][rootId] = CFAbsoluteTimeGetCurrent()
        }
        guard self.isForumChannel(channelId) else {
            return
        }
        await self.postbox.mmTransaction { transaction in
            self.writeTopicRecords(channelId: channelId, rootPostIds: [rootId], transaction: transaction)
        }
        MMLog.log("live: topic \(rootId) titled (\(title.count) characters)")
    }

    /// Renames a topic (the topic menu's Edit): the plugin stores it and tells every device; the record follows here
    /// at once.
    func renameForumTopic(peerId: PeerId, threadId: Int64, title: String, previousTitle: String?) async -> Bool {
        guard let reference = self.threadReference(peerId: peerId, threadId: threadId) else {
            return false
        }
        let body = try? JSONSerialization.data(withJSONObject: ["title": title])
        guard let response = await MattermostSync.agentBrowserRequest(accountId: self.account.id, method: "PUT", path: "v2/topics/\(reference.rootPostId)", body: body), response.status == 200 else {
            MMLog.log("bot topics: renaming \(reference.rootPostId) failed")
            // The local title written by the menu goes back to the one before the edit.
            await self.postbox.mmTransaction { transaction in
                if let previousTitle, var data = mattermostForumTopic(transaction: transaction, peerId: peerId, threadId: threadId) {
                    data.info = EngineMessageHistoryThread.Info(title: previousTitle, icon: data.info.icon, iconColor: data.info.iconColor)
                    mattermostSetForumTopic(transaction: transaction, peerId: peerId, threadId: threadId, data: data)
                } else {
                    self.writeTopicRecords(channelId: reference.channelId, rootPostIds: [reference.rootPostId], transaction: transaction)
                }
            }
            return false
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.state.with { state in
            state.topicTitles[reference.channelId, default: [:]][reference.rootPostId] = trimmed.isEmpty ? nil : trimmed
            state.topicTitleEventAt[reference.channelId, default: [:]][reference.rootPostId] = CFAbsoluteTimeGetCurrent()
        }
        await self.postbox.mmTransaction { transaction in
            self.writeTopicRecords(channelId: reference.channelId, rootPostIds: [reference.rootPostId], transaction: transaction)
        }
        return true
    }
}

public extension MattermostSync {
    /// Debug: bot topics on, off or automatic, for every bot DM (`bot` nil) or one bot (user id or username).
    static func setBotTopicsOverride(accountId: AccountRecordId, mode: String, bot: String?) async -> Bool {
        guard let sync = self.sync(accountId: accountId), let value = BotTopics.Override(rawValue: mode) else {
            return false
        }
        var botUserId: String?
        if let bot, !bot.isEmpty {
            botUserId = sync.state.with { state in
                if state.users[bot] != nil {
                    return bot
                }
                return state.userIdByUsername[bot.lowercased()]
            }
            if botUserId == nil {
                return false
            }
        }
        await sync.setBotTopicsOverride(value, botUserId: botUserId)
        return true
    }

    /// Debug: the forum DMs and their topics.
    static func botTopicsState(accountId: AccountRecordId) async -> [String: Any] {
        guard let sync = self.sync(accountId: accountId) else {
            return [:]
        }
        let overrides = sync.botTopicsOverrides()
        let forums = sync.state.with { $0.forumChannels }
        var chats: [[String: Any]] = []
        for channelId in forums.sorted() {
            guard let channelState = sync.channelState(channelId) else {
                continue
            }
            let peerId = channelState.peerId
            let topics: [[String: Any]] = await sync.postbox.mmTransaction { transaction in
                return transaction.getMessageHistoryThreadIndex(peerId: peerId, limit: 200).compactMap { item -> [String: Any]? in
                    guard let data = item.info.data.get(MessageHistoryThreadData.self) else {
                        return ["threadId": item.threadId, "record": false]
                    }
                    let root = sync.store.entries(channelId: channelId, fromLocalId: Int32(clamping: item.threadId), ascending: true, limit: 1).first
                    return ["threadId": item.threadId, "root": root?.postId ?? "", "title": data.info.title, "unread": data.incomingUnreadCount, "maxIncomingReadId": data.maxIncomingReadId, "maxKnown": data.maxKnownMessageId, "top": item.index.id.id]
                }
            }
            let (count, top): (Int32, [String: Any]) = await sync.postbox.mmTransaction { transaction in
                var top: [String: Any] = [:]
                if let index = transaction.getTopPeerMessageIndex(peerId: peerId), let message = transaction.getMessage(index.id) {
                    top["id"] = Int(index.id.id)
                    top["threadId"] = message.threadId.map { Int($0) } ?? 0
                    top["record"] = message.threadId.flatMap { mattermostForumTopic(transaction: transaction, peerId: peerId, threadId: $0) }?.info.title ?? ""
                    top["hasForum"] = ((transaction.getPeer(peerId) as? TelegramUser)?.botInfo?.flags.contains(.hasForum)) ?? false
                }
                return (transaction.getCombinedPeerReadState(peerId)?.count ?? 0, top)
            }
            chats.append(["channel": channelId, "peerId": peerId.toInt64(), "unread": count, "top": top, "topics": topics])
        }
        return ["override": overrides.global.rawValue, "bots": overrides.bots.mapValues(\.rawValue), "forums": chats]
    }
}

/// When each DM's style was last asked of the server (`serverReplyStyle`), by account and channel.
private let serverReplyStyleAsked = Atomic<[String: Date]>(value: [:])
