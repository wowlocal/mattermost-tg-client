import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// How a forwarded message goes out (`MattermostAccountSync.forwardPlan`).
enum ForwardPlan: Equatable {
    /// Mattermost's forward: a post that is this permalink.
    case permalink(String)
    /// The server plugin's copy of this post's files and author (`ForwardCopies.swift`), posted as an ordinary post.
    case serverCopy(postId: String)
}

/// 4H: why a forward can't go where it was asked to (Mattermost's rule, web app 11.7): posts of private channels,
/// DMs and GMs can only be forwarded within their own channel, since nobody else could open the preview.
public enum MattermostForwardRestriction: Equatable {
    /// "This message is from a private channel and can only be shared with ~<channel>".
    case privateChannel
    /// "This message is from a private conversation and can only be shared with <participants>".
    case privateConversation
}

/// 4H: Telegram's Forward as Mattermost's forward. A forwarded message that shows its sender's name goes as the web
/// app's forward when everyone can open it: a post whose message is the forwarded post's permalink (`PermalinkForward`),
/// no files copied; every Mattermost client previews it, and Relay shows it as a forwarded message (`ForwardedPost`).
/// A post of a private channel, DM or GM forwarded to another chat goes as a copy marked with its author
/// (`RelayForwardMarker`, docs/relay-forward-copy.md) whose files the server plugin copies (`POST /v2/forward`, nothing is
/// uploaded again) when the server offers `forward_copy`; without it the picker refuses such forwards (Mattermost's rule)
/// and other paths (the share sheet) send a copy uploaded again. "Hide Sender Name" (Telegram's copy) goes as a copy.
public enum MattermostForwards {
    /// Whether messages of `sourcePeerId` may be forwarded (with their sender's name) to `targetPeerIds`; nil when
    /// they may. The forward picker asks before it forwards.
    public static func restriction(accountId: AccountRecordId, sourcePeerId: PeerId, targetPeerIds: [PeerId]) -> MattermostForwardRestriction? {
        guard let sync = MattermostSync.sync(accountId: accountId), let sourceChannelId = sync.channelId(forPeerId: sourcePeerId), let source = sync.channelState(sourceChannelId) else {
            return nil
        }
        if case .publicChannel = source.channel.type {
            return nil
        }
        // The server copies such forwards (docs/relay-forward-copy.md): anyone in the target can open them.
        if sync.forwardCopyAvailable() {
            return nil
        }
        guard targetPeerIds.contains(where: { $0 != sourcePeerId }) else {
            return nil
        }
        if case .privateChannel = source.channel.type {
            return .privateChannel
        }
        return .privateConversation
    }
}

extension MattermostAccountSync {
    /// How a forwarded message goes out, or nil to send it as a copy uploaded again: Telegram's forward with the sender's
    /// name (`forwardInfo`) of a stored post. A post everyone in `channelId` can open goes as Mattermost's forward (its
    /// permalink; a forward of a forward links the post it shows when that post is stored); a private channel's, DM's or
    /// GM's post into another chat goes as the server's copy of the forwarded post (`ForwardRoute`) when the server
    /// offers it (the server unwraps a permalink forward and keeps a copy's first author itself).
    func forwardPlan(of message: Message, channelId: String, transaction: Transaction) -> ForwardPlan? {
        guard message.forwardInfo != nil, let attribute = message.attributes.first(where: { $0 is ForwardSourceInfoAttribute }) as? ForwardSourceInfoAttribute else {
            return nil
        }
        var sourceId = attribute.messageId
        if let source = transaction.getMessage(sourceId), let inner = source.forwardInfo?.sourceMessageId {
            sourceId = inner
        }
        let serverCopy = self.forwardCopyAvailable()
        if let reference = self.postReference(for: sourceId), let sourceState = self.channelState(reference.channelId) {
            switch ForwardRoute.choose(sourceChannelType: sourceState.channel.type.rawValue, sourceChannelId: reference.channelId, targetChannelId: channelId, serverCopyAvailable: serverCopy) {
            case .permalink:
                return self.permalink(channelId: reference.channelId, postId: reference.postId).map { ForwardPlan.permalink($0) }
            case .serverCopy:
                break
            case .copy:
                MMLog.log("forward: \(reference.postId) of a \(sourceState.channel.type.rawValue) channel goes to another chat as a copy (no forward_copy)")
                return nil
            }
        } else if !serverCopy {
            return nil
        }
        // The server's copy of the post the message was forwarded from.
        guard let immediate = self.postReference(for: attribute.messageId) else {
            return nil
        }
        return .serverCopy(postId: immediate.postId)
    }

    /// The plan of a stored outgoing message (`forwardPlan(of:channelId:transaction:)`).
    func forwardPlan(of messageId: MessageId) async -> ForwardPlan? {
        guard let channelId = self.channelId(forPeerId: messageId.peerId) else {
            return nil
        }
        await self.ensureForwardCopyKnown()
        return await self.postbox.mmTransaction { transaction -> ForwardPlan? in
            guard let message = transaction.getMessage(messageId) else {
                return nil
            }
            return self.forwardPlan(of: message, channelId: channelId, transaction: transaction)
        }
    }

    /// Posts from `POST /posts/ids` (which never has embeds) that are plain forwards, fetched on their own so they
    /// keep their forwarded content (`ForwardedPost.lacksPreview`); the others as they are.
    func withForwardPreviews(_ posts: [Post]) async -> [Post] {
        var result = posts
        for (index, post) in posts.enumerated() where ForwardedPost.lacksPreview(post) {
            if let full = try? await self.client.post(id: post.id) {
                result[index] = full
            }
        }
        return result
    }
}
