import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// A chat as agent control names it (docs/relay-agent-control.md): the Mattermost channel and the app's peer.
public struct RelayAgentChat: Equatable {
    public let channelId: String
    public let peerId: PeerId
    /// What the chat list shows: the channel's display name, the DM partner's name.
    public let title: String
    /// `~name` for channels, `@username` for DMs.
    public let handle: String
    public let teamName: String?
}

/// Lookups agent control needs from the sync (callable from any thread).
public extension MattermostSync {
    /// The chats a reference names: a channel id, `~name` (any team), `@username` (the DM), or words of a title
    /// (every chat whose title contains them, case- and ё-insensitive). Empty when none.
    static func agentChats(accountId: AccountRecordId, reference: String) -> [RelayAgentChat] {
        guard let sync = self.sync(accountId: accountId) else {
            return []
        }
        let state = sync.state.with { $0 }
        let teamNames = Dictionary(uniqueKeysWithValues: state.teams.map { ($0.id, $0.name) })
        func chat(_ s: MattermostAccountSync.ChannelState) -> RelayAgentChat {
            var title = s.channel.displayName
            var handle = "~" + s.channel.name
            if s.kind == .direct || s.kind == .saved {
                let partner = s.channel.name.components(separatedBy: "__").first(where: { $0 != sync.ownUserId }) ?? sync.ownUserId
                if let user = state.users[partner] {
                    let full = [user.firstName, user.lastName].filter { !$0.isEmpty }.joined(separator: " ")
                    title = !user.nickname.isEmpty ? user.nickname : (!full.isEmpty ? full : user.username)
                    handle = "@" + user.username
                }
            }
            return RelayAgentChat(channelId: s.channel.id, peerId: s.peerId, title: title, handle: handle,
                                  teamName: teamNames[s.teamId])
        }
        let ref = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if ref.isEmpty {
            return []
        }
        if let s = state.channels[ref] {
            return [chat(s)]
        }
        let all = state.channels.values.filter { $0.channel.deleteAt == 0 }.map(chat)
        if ref.hasPrefix("~") || ref.hasPrefix("@") {
            let lower = ref.lowercased()
            return all.filter { $0.handle.lowercased() == lower }
        }
        func fold(_ s: String) -> String {
            return s.lowercased().replacingOccurrences(of: "ё", with: "е")
        }
        let words = fold(ref).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let exact = all.filter { fold($0.title) == fold(ref) }
        if !exact.isEmpty {
            return exact
        }
        return all.filter { candidate in
            let title = fold(candidate.title)
            return !words.isEmpty && words.allSatisfy { title.contains($0) }
        }
    }

    /// The Mattermost channel of a chat.
    static func agentChannelId(accountId: AccountRecordId, peerId: PeerId) -> String? {
        return self.sync(accountId: accountId)?.channelId(forPeerId: peerId)
    }

    /// The chat of a channel.
    static func agentChat(accountId: AccountRecordId, channelId: String) -> RelayAgentChat? {
        return self.agentChats(accountId: accountId, reference: channelId).first
    }

    /// The Mattermost post id of a stored message, nil for one not on the server.
    static func agentPostId(accountId: AccountRecordId, messageId: MessageId) -> String? {
        guard let sync = self.sync(accountId: accountId), messageId.namespace == Namespaces.Message.Cloud,
              let channelId = sync.channelId(forPeerId: messageId.peerId) else {
            return nil
        }
        guard let entry = sync.store.entries(channelId: channelId, fromLocalId: messageId.id, ascending: true, limit: 1).first,
              entry.localId == messageId.id, !entry.isDeleted else {
            return nil
        }
        return entry.postId
    }

    /// A link target for a route of this account (agent navigation opens posts, threads and DMs as links do).
    static func agentLinkTarget(accountId: AccountRecordId, route: MattermostLinkRoute) -> MattermostLinkTarget {
        return MattermostLinkTarget(accountId: accountId, route: route)
    }

    /// The user peer for a user id or `@username`, nil when unknown here.
    static func agentUserPeerId(accountId: AccountRecordId, user: String) -> PeerId? {
        guard let sync = self.sync(accountId: accountId) else {
            return nil
        }
        var id = user
        if user.hasPrefix("@") {
            guard let found = sync.state.with({ $0.userIdByUsername[String(user.dropFirst()).lowercased()] }) else {
                return nil
            }
            id = found
        }
        return sync.userPeerId(id)
    }

    /// The server's post search (as chat search runs it): up to `limit` posts, newest first, as messages here.
    static func agentSearchPosts(accountId: AccountRecordId, query: String, limit: Int) async -> [MessageId] {
        guard let sync = self.sync(accountId: accountId) else {
            return []
        }
        let page = await sync.searchMessages(location: .general(scope: .everywhere, groupId: nil, tags: nil, minDate: nil, maxDate: nil, folderId: nil, communityId: nil), query: query, page: 0)
        return Array(page.messageIds.prefix(limit))
    }
}

/// A bot the person has a DM with (agent control's «which agent»).
public struct RelayAgentBotChat: Equatable {
    public let botUserId: String
    public let channelId: String
    public let peerId: PeerId
    public let title: String
    public let lastPostAt: Int64
}

public extension MattermostSync {
    /// The person's DMs with bots, the newest conversation first.
    static func agentBotChats(accountId: AccountRecordId) -> [RelayAgentBotChat] {
        guard let sync = self.sync(accountId: accountId) else {
            return []
        }
        let state = sync.state.with { $0 }
        var out: [RelayAgentBotChat] = []
        for s in state.channels.values where s.kind == .direct && s.channel.deleteAt == 0 {
            guard let partner = s.channel.name.components(separatedBy: "__").first(where: { $0 != sync.ownUserId }),
                  let user = state.users[partner], user.isBot, user.deleteAt == 0 else {
                continue
            }
            let full = [user.firstName, user.lastName].filter { !$0.isEmpty }.joined(separator: " ")
            let title = !user.nickname.isEmpty ? user.nickname : (!full.isEmpty ? full : user.username)
            out.append(RelayAgentBotChat(botUserId: user.id, channelId: s.channel.id, peerId: s.peerId, title: title,
                                         lastPostAt: s.channel.lastPostAt))
        }
        return out.sorted { $0.lastPostAt > $1.lastPostAt }
    }
}
