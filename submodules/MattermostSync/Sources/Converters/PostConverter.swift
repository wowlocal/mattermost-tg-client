import Foundation
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// Where a channel's messages live in Postbox.
enum ChatKind: Equatable {
    /// Public/private channel or group message (`CloudChannel`, group).
    case channel
    /// DM with another user (that user's `CloudUser` peer).
    case direct
    /// Self-DM (the own user's peer: Saved Messages).
    case saved
}

/// Everything `PostConverter` needs to know besides the post. Built inside a Postbox transaction.
struct PostConversionContext {
    var ownUserId: String
    /// Channels only (not DMs, GMs or Saved Messages): mentions of the user get the "@" badge tag.
    var showsMentionBadge: Bool = false
    var ownUsername: String
    var accountPeerId: PeerId
    var chatPeerId: PeerId
    var kind: ChatKind
    var serverURL: String
    /// `last_viewed_at` of the channel (ms): newer incoming mentions get the unseen-mention tag.
    var lastViewedAt: Int64
    var userPeerId: (String) -> PeerId?
    var usernamePeerId: (String) -> PeerId?
    var userDisplayName: (String) -> String?
    /// Post id → current local id in this channel.
    var localId: (String) -> Int32?
    var mediaId: (String) -> Int64
    /// The author shown instead of the poster (webhook and bot `override_username`), see `OverridePeers`.
    var authorOverride: (Post) -> PeerId? = { _ in nil }
    /// Collapsed reply threads (3B): replies don't count as unread or as mentions in their chat (their thread
    /// does), and roots with replies carry the "N replies" button (`ReplyThreadMessageAttribute.commentsPeerId`).
    var collapsedThreads: Bool = false
    /// The stored reply summary of a root (by local id): channel pages and `since=` lists say `reply_count: 0` for
    /// every root, so a root rewritten from them keeps what threads told us.
    var existingReplyThread: (Int32) -> ReplyThreadMessageAttribute? = { _ in nil }
    /// Link previews, emoticons and inline LaTeX as the server and the user have them (3E).
    var richContent = RichContentSettings()
    /// Voice and video messages (5A, 5B): whether the stored message (by local id) was played on this device.
    /// Mattermost keeps no listened state, so a rewrite of the post keeps the local one.
    var existingConsumed: (Int32) -> Bool? = { _ in nil }
    /// Voice messages (5A): the waveform computed here for a file whose marker has none (`computedVoiceWaveform`, `Write/VoiceMessages.swift`).
    var computedWaveform: (String) -> Data? = { _ in nil }
    /// 4H: the stored message of a forwarded post (channel id, post id), for the forward header's tap.
    var forwardedMessageId: (String, String) -> MessageId? = { _, _ in nil }
    /// Whether a user is a bot: only a bot's post is drawn as a widget (docs/relay-telegram-widgets.md, §3.1).
    var isBot: (String) -> Bool = { _ in false }
    /// Whether a user is a voice bot the calls plugin lists (`voice_bots`): only its posts are drawn as call
    /// transcripts (docs/relay-agent-voice.md), never another bot's that happens to carry the props.
    var isVoiceBot: (String) -> Bool = { _ in false }
    /// The stored widget of a message (by local id): an older post (a catch-up page landing after a newer WebSocket
    /// edit) never rolls the widget's state back (§3.2, "Ordering").
    var existingWidget: (Int32) -> RelayWidgetMessageAttribute? = { _ in nil }
    /// The stored progress of a message (by local id): an older post never rolls a finished turn back
    /// (docs/relay-agent-progress.md, "Ordering").
    var existingProgress: (Int32) -> RelayProgressMessageAttribute? = { _ in nil }
    /// The person's choices for progress posts (Settings › Agent progress).
    var progressSettings = AgentProgressSettings()
    /// What this device knows of a bot's typed approval prompt (by post id): open, sent or closed.
    var approvalState: (String) -> AgentApprovalState = { _ in .open }
    /// Whether a bot's typed prompts get buttons: the partner of this DM, or (in channels and groups) a bot the
    /// person has a DM with, i.e. one of their agents.
    var approvalBotAllowed: (String) -> Bool = { _ in false }
    /// Bot topics (docs/relay-bot-topics.md): the DM is shown as the bot's forum. Its topic roots carry their own local
    /// id as thread id, and roots have no "N replies" button (the topic shows the replies).
    var forumTopics: Bool = false
    /// Bot topics: whether a top-level post is a topic root (the person's, or one with replies).
    var isTopicRoot: (Post) -> Bool = { _ in false }
}

/// The messages of one post (one per mapped part, in part order) and the custom emoji files their text
/// references (stored in Postbox's media table, so `Message.associatedMedia` resolves them offline).
struct ConvertedPost {
    var messages: [StoreMessage] = []
    var customEmojiFiles: [TelegramMediaFile] = []
}

/// Mattermost posts → Postbox `StoreMessage`s (design: "Writing a page of posts", step 3).
enum PostConverter {
    /// A post as its messages (`PostLayout`). `localIds` maps part index → local id; parts without an id
    /// (tombstoned) are skipped.
    static func storeMessages(post: Post, localIds: [Int: Int32], context: PostConversionContext) -> ConvertedPost {
        var result = ConvertedPost()
        let layout = PostLayout(post: post)
        let isIncoming = post.userId != context.ownUserId
        // 4H: a plain forward (`ForwardedPost`) shows the forwarded post (text, files, attachments) under a
        // "Forwarded from" header; reactions, replies, pin and thread are the forward's own.
        let forwarded = ForwardedPost.original(of: post)
        let content = forwarded?.post ?? post
        // A forward the server copied (docs/relay-forward-copy.md): the post's own text and files, under the original's
        // "Forwarded from" header.
        let copiedForward = forwarded == nil ? post.props[RelayForwardMarker.propsKey].flatMap { RelayForwardMarker(propsValue: $0.foundationObject) } : nil
        let flags: StoreMessageFlags = isIncoming ? [.Incoming] : []
        let authorId = context.authorOverride(post) ?? context.userPeerId(post.userId)

        // Threads: channel messages use thread 1 like Telegram's supergroups, replies the local id of their
        // root (in DMs too, so their threads open as thread views); Saved Messages use the own peer id as thread.
        var threadId: Int64?
        switch context.kind {
        case .channel:
            threadId = 1
        case .saved:
            threadId = context.accountPeerId.toInt64()
        case .direct:
            threadId = nil
        }
        var commonAttributes: [MessageAttribute] = []
        if DirectMessageReadReceipt.isEligible(isDirect: context.kind == .direct, rootId: post.rootId, type: post.type, silent: post.props["silent_notification"]?.boolValue == true, forceNotification: post.props["force_notification"]?.boolValue == true) {
            commonAttributes.append(MattermostReadReceiptEligibleAttribute())
        }
        if context.forumTopics, context.kind == .direct, post.rootId.isEmpty, let ownLocalId = localIds[0] ?? localIds.values.min(), context.isTopicRoot(post) {
            // Bot topics: a topic root is in its own topic (Telegram's forum topics list their first message too).
            threadId = BotTopics.threadId(rootLocalId: nil, ownLocalId: ownLocalId, isTopicRoot: true)
        }
        if !post.rootId.isEmpty, let rootLocalId = context.localId(post.rootId) {
            let rootMessageId = MessageId(peerId: context.chatPeerId, namespace: Namespaces.Message.Cloud, id: rootLocalId)
            if context.kind != .saved {
                threadId = Int64(rootLocalId)
            }
            commonAttributes.append(ReplyMessageAttribute(messageId: rootMessageId, threadMessageId: context.kind != .saved ? rootMessageId : nil, quote: nil, isQuote: false, innerSubject: nil))
        }
        // An agent's progress post in plain words (docs/relay-agent-progress.md): a bot's own post (never a forward's
        // original) with `props.relay_progress`; its text is drawn from the props, not from its fallback message.
        var progress: (props: RelayProgressProps, raw: String, updateAt: Int64)?
        if forwarded == nil, post.type.isEmpty, context.isBot(post.userId), let value = post.props[RelayProgressProps.propsKey]?.foundationObject {
            let raw = (value as? String) ?? ((try? JSONSerialization.data(withJSONObject: value)).flatMap { String(data: $0, encoding: .utf8) } ?? "")
            if let props = RelayProgressProps(propsValue: raw) {
                progress = (props, raw, post.updateAt)
                if let localId = localIds[layout.textPartIndex], let existing = context.existingProgress(localId), existing.postId == post.id, existing.updateAt > post.updateAt, let stored = RelayProgressProps(propsValue: existing.props) {
                    progress = (stored, existing.props, existing.updateAt)
                }
            }
        }
        // A voice call's transcript (an agent's call, docs/livekit-calls-native-ui.md "Voice bots"): a bot's own post with
        // `props.relay_voice_transcript`, drawn from the props (an unknown version keeps the markdown fallback).
        var transcript: RelayVoiceTranscript?
        if forwarded == nil, progress == nil, post.type.isEmpty, context.isBot(post.userId), context.isVoiceBot(post.userId), let value = post.props[RelayVoiceTranscript.propsKey]?.foundationObject {
            transcript = RelayVoiceTranscript(propsValue: value)
        }
        if post.editAt > 0 {
            // A progress post is edited all the time: that is how it shows the steps, not an edit to mark. A bot's widget
            // card is updated the same way (its caption patched on a tap, GENU-210): Telegram shows no «edited» there.
            var hasWidgetProps = false
            if let value = post.props[RelayWidgetProps.propsKey], value != .null {
                hasWidgetProps = true
            }
            let hidden = EditedMark.isHidden(isBotAuthor: forwarded == nil && context.isBot(post.userId), hasProgress: progress != nil, hasWidgetProps: hasWidgetProps)
            commonAttributes.append(EditedMessageAttribute(date: mmSeconds(post.editAt), isHidden: hidden))
        }

        // The primary message's extras: reply count, reactions, pinned flag.
        var primaryAttributes: [MessageAttribute] = []
        var primaryTags: MessageTags = []
        if post.rootId.isEmpty && !context.forumTopics {
            let existing = localIds[0].flatMap { context.existingReplyThread($0) }
            if post.replyCount > 0 {
                var latestUsers = Array((post.participants ?? []).reversed().prefix(3).compactMap { context.userPeerId($0.id) })
                if latestUsers.isEmpty, let existing = existing {
                    latestUsers = existing.latestUsers
                }
                primaryAttributes.append(PostConverter.replyThreadAttribute(count: Int32(clamping: post.replyCount), latestUsers: latestUsers, context: context))
            } else if let existing = existing, existing.count > 0 {
                primaryAttributes.append(PostConverter.replyThreadAttribute(count: existing.count, latestUsers: existing.latestUsers, context: context))
            }
        }
        if let reactions = reactionsAttribute(post.metadata?.reactions ?? [], context: context) {
            primaryAttributes.append(reactions)
        }
        if post.isPinned {
            primaryTags.insert(.pinned)
        }

        // Text and the media of each part.
        var text = ""
        var textAttributes: [MessageAttribute] = []
        var textTags: MessageTags = []
        var media: [[Media]] = Array(repeating: [], count: layout.count)
        var partTags: [MessageTags] = Array(repeating: [], count: layout.count)
        var hasWidget = false
        if post.type == RelayCallRecord.postType {
            // A Relay call record: Telegram's call service message (an unreadable record shows the plugin's text).
            if let record = RelayCallRecord(postType: post.type, propsValue: post.props[RelayCallRecord.propsKey]?.foundationObject) {
                media[0].append(PostConverter.callAction(record, channelId: post.channelId))
            } else {
                let service = self.serviceMessage(post: post, context: context)
                media[0].append(service.action)
                if let words = service.words {
                    primaryAttributes.append(words)
                }
            }
        } else if post.type.hasPrefix("system_") {
            let service = self.serviceMessage(post: post, context: context)
            media[0].append(service.action)
            if let words = service.words {
                primaryAttributes.append(words)
            }
        } else {
            var builder = FormattedTextBuilder()
            builder.markdownOptions = context.richContent.markdownOptions
            builder.appendMarkdown(content.message)
            let attachments = AttachmentConverter.convert(props: content.props, images: content.metadata?.images ?? [:], serverURL: context.serverURL, imageProxy: context.richContent.imageProxy, builder: &builder)
            if let markup = attachments.replyMarkup {
                primaryAttributes.append(markup)
            } else if forwarded == nil, context.isBot(post.userId), let homeButton = PostConverter.homeWidgetButton(post: post, message: content.message) {
                // Home Screen widgets (docs/relay-home-widgets.md, review decision 12): the bot's card gets «На экран
                // «Домой»» under its announcement (`relay_home` props); the link opens the add sheet.
                primaryAttributes.append(ReplyMarkupMessageAttribute(rows: [ReplyMarkupRow(buttons: [homeButton])], flags: [.inline], placeholder: nil))
            } else if forwarded == nil, context.isBot(post.userId), context.approvalBotAllowed(post.userId), let prompt = AgentApprovalPrompt.parse(message: content.message, attachments: content.props["attachments"]?.foundationObject) {
                // An agent's typed approval prompt (docs/relay-post-actions.md): its commands as buttons.
                let rows = AttachmentConverter.rows(prompt.rows(state: context.approvalState(post.id)), fingerprint: AgentApprovalPrompt.fingerprint(content.message))
                primaryAttributes.append(ReplyMarkupMessageAttribute(rows: rows, flags: [.inline], placeholder: nil))
            }
            var formatted = builder.formatted
            if let transcript {
                // The app's language (Telegram's language setting, as Relay's other client-drawn words); before the app
                // has published it, the fallback message's script decides.
                let russian: Bool
                if let ui = RelayProgressProps.uiLanguage {
                    russian = ui.lowercased().hasPrefix("ru")
                } else {
                    russian = post.message.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) })
                }
                let rendered = RelayVoiceTranscriptBlock.render(transcript, russian: russian)
                formatted = FormattedText(text: rendered.text, entities: rendered.entities)
            }
            if let progress {
                let rendered = AgentProgressBlock.render(progress.props, settings: context.progressSettings)
                formatted = FormattedText(text: rendered.text, entities: rendered.entities)
                textAttributes.append(RelayProgressMessageAttribute(postId: post.id, props: progress.raw, updateAt: progress.updateAt, isFinished: progress.props.isFinished, hidden: rendered.hidden))
            }
            text = formatted.text
            let customEmojiNames = Set((content.metadata?.emojis ?? []).map { $0.name.lowercased() })
            var entities: [MessageTextEntity] = []
            for entity in formatted.entities {
                if case let .customEmoji(name) = entity.type {
                    // Only the server's custom emoji become images; other `:name:` stays text, as on Mattermost.
                    guard customEmojiNames.contains(name) else {
                        continue
                    }
                    let file = MattermostReactionImages.file(for: ":\(name):")
                    result.customEmojiFiles.append(file)
                    entities.append(MessageTextEntity(range: entity.range, type: .CustomEmoji(stickerPack: nil, fileId: file.fileId.id)))
                    continue
                }
                if let converted = textEntity(entity, context: context) {
                    entities.append(converted)
                }
                if case let .collapsedQuote(lines) = entity.type {
                    // Telegram's expandable quote shows 3 lines collapsed; TextFormat sets this quote's own count.
                    entities.append(MessageTextEntity(range: entity.range, type: .Custom(type: MattermostCustomEntity.collapsedLines(lines))))
                }
                // The Links tab (`.webPage` tag) lists messages with links, as Telegram's tagging does.
                switch entity.type {
                case .url, .textUrl:
                    textTags.insert(.webPage)
                default:
                    break
                }
            }
            // Attachment icons (4F: `author_icon`, `footer_icon`, `thumb_url`) as inline custom emoji images.
            for icon in builder.icons {
                let file = MattermostReactionImages.iconFile(url: icon.url, round: icon.round)
                result.customEmojiFiles.append(file)
                entities.append(MessageTextEntity(range: icon.range, type: .CustomEmoji(stickerPack: nil, fileId: file.fileId.id)))
            }
            if content.type == "me", !text.isEmpty {
                entities.insert(MessageTextEntity(range: 0 ..< (text as NSString).length, type: .Italic), at: 0)
            }
            if !entities.isEmpty {
                textAttributes.append(TextEntitiesMessageAttribute(entities: entities))
            }
            // An own post with block structure keeps its markdown: an edit starts from it (RelayMarkdownSourceMessageAttribute).
            if !isIncoming, forwarded == nil, RichEditSource.hasBlockStructure(post.message) {
                textAttributes.append(RelayMarkdownSourceMessageAttribute(markdown: post.message))
            }
            // Mention badges only in channels: DMs and GMs show the unread count alone (Mattermost counts every
            // DM/GM message as a mention).
            // With collapsed reply threads a mention in a reply counts in its thread, not in the chat.
            let countsInChat = !(context.collapsedThreads && !post.rootId.isEmpty)
            // A forward's text is the forwarded post's: the server notified nobody for its mentions (4H).
            if isIncoming && countsInChat && forwarded == nil && context.showsMentionBadge && post.createAt > context.lastViewedAt && mentionsMe(formatted, kind: context.kind, ownUsername: context.ownUsername) {
                textTags.insert(.unseenPersonalMessage)
            }

            // A Relay voice message (5A): the marker in `props` and one audio file; a video message (5B): its marker
            // and one video file.
            let voice = PostConverter.voiceMarker(post: content, layout: layout)
            let roundVideo = voice == nil ? PostConverter.videoMessageMarker(post: content, layout: layout) : nil
            // Relay's metadata of the post's video files (5B), by file id.
            let videos = VideoFilesMarker.entries(propsValue: content.props[VideoFilesMarker.propsKey]?.foundationObject)
            for (index, part) in layout.parts.enumerated() {
                guard let file = part.file else {
                    continue
                }
                let waveform = voice != nil && voice?.waveform == nil ? context.computedWaveform(file.id) : nil
                let converted = MediaConverter.media(for: file, mediaId: context.mediaId(file.id), voice: voice, waveform: waveform, roundVideo: roundVideo, video: videos[file.id])
                media[index].append(converted.media)
                partTags[index].formUnion(converted.tags)
                if (voice != nil || roundVideo != nil) && isIncoming, let localId = localIds[index] {
                    // The "not played" dot: local to the device, never synced (Mattermost has no listened state).
                    primaryAttributes.append(ConsumableContentMessageAttribute(consumed: context.existingConsumed(localId) ?? false))
                }
            }
            // A Telegram-format widget (docs/relay-telegram-widgets.md, §3.2): a bot's own post (never a forward's
            // original, never an override's author) whose text part carries no file; the text is its caption.
            if forwarded == nil, context.isBot(post.userId), layout.parts[layout.textPartIndex].file == nil, let props = RelayWidgetProps(propsValue: post.props[RelayWidgetProps.propsKey]?.foundationObject) {
                var widget = RelayWidgetMessageAttribute(postId: post.id, html: props.html, width: props.width, height: props.height, chatData: props.chatData, publicData: props.publicData, allowQueries: props.allowQueries, updateAt: post.updateAt, authorId: post.userId)
                if let localId = localIds[layout.textPartIndex], let existing = context.existingWidget(localId), existing.postId == post.id, existing.updateAt > post.updateAt {
                    widget = existing
                }
                textAttributes.append(widget)
                if props.captionAbove && !text.isEmpty {
                    textAttributes.append(InvertMediaMessageAttribute())
                }
                hasWidget = true
            }
            if layout.parts[0].file == nil, let image = attachments.image {
                // An attachment image (no files): the photo under the attachment text, as Mattermost shows it.
                media[0].append(MediaConverter.urlImage(url: image.url, width: image.width, height: image.height, mediaId: context.mediaId("url:" + image.url)))
                partTags[0].formUnion([.photoOrVideo, .photo])
                if !text.isEmpty {
                    textAttributes.append(InvertMediaMessageAttribute())
                }
            } else if !hasWidget, progress == nil, transcript == nil, media[layout.textPartIndex].isEmpty, !text.isEmpty, let preview = LinkPreviewConverter.webpage(post: content, context: context) {
                // A link preview (3E) on the text message when it carries no file or attachment image: Telegram
                // shows one media per message.
                media[layout.textPartIndex].append(preview.webpage)
                textAttributes.append(preview.attribute)
                textTags.insert(.webPage)
            }
        }

        for (index, part) in layout.parts.enumerated() {
            guard let localId = localIds[index] else {
                continue
            }
            var attributes = commonAttributes
            var tags = partTags[index]
            var partText = ""
            if index == layout.textPartIndex {
                partText = text
                attributes.append(contentsOf: textAttributes)
                tags.formUnion(textTags)
            }
            if index == 0 {
                attributes.append(contentsOf: primaryAttributes)
                tags.formUnion(primaryTags)
            }
            // A root post (every part of it): the history of a chat with collapsed reply threads.
            if post.rootId.isEmpty && context.kind != .saved {
                tags.insert(.mattermostRootPost)
            }
            var messageFlags = flags
            if isIncoming && (index != 0 || (context.collapsedThreads && !post.rootId.isEmpty)) {
                // Mattermost counts a post once (the album's other messages don't count as unread), and with
                // collapsed reply threads a reply counts in its thread only.
                messageFlags.insert(.NotCountedAsUnread)
            }
            result.messages.append(StoreMessage(
                id: MessageId(peerId: context.chatPeerId, namespace: Namespaces.Message.Cloud, id: localId),
                customStableId: nil,
                globallyUniqueId: nil,
                groupingKey: part.groupingKey,
                threadId: threadId,
                timestamp: mmSeconds(post.createAt),
                flags: messageFlags,
                tags: tags,
                globalTags: [],
                localTags: [],
                forwardInfo: forwarded.map { PostConverter.forwardInfo($0, context: context) } ?? copiedForward.map { PostConverter.forwardInfo($0, postCreateAt: post.createAt, context: context) },
                authorId: authorId,
                text: partText,
                attributes: attributes,
                media: media[index]
            ))
        }
        return result
    }

    /// «На экран «Домой»» for a bot post carrying `relay_home: {bot, slug}` (the browser plugin's announcement of a home
    /// card): a URL button to `relay://home/add`. Its title here is a fallback: the chat draws it in the app's current
    /// language (ChatMessageActionButtonsNode, HOME-001).
    static func homeWidgetButton(post: Post, message: String) -> ReplyMarkupButton? {
        guard let props = post.props["relay_home"]?.foundationObject as? [String: Any], let slug = props["slug"] as? String, !slug.isEmpty else {
            return nil
        }
        let bot = (props["bot"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? post.userId
        var components = URLComponents()
        components.scheme = "relay"
        components.host = "home"
        components.path = "/add"
        components.queryItems = [URLQueryItem(name: "bot", value: bot), URLQueryItem(name: "slug", value: slug)]
        guard let url = components.url?.absoluteString else {
            return nil
        }
        // The app's language (Telegram's language setting, as Relay's other client-drawn words), not the post's: a
        // Russian app showed «Add to Home Screen» under an English card title (rc-2 UX HOME-001). Before the app has
        // published it, the post's script decides.
        let russian: Bool
        if let ui = RelayProgressProps.uiLanguage {
            russian = ui.lowercased().hasPrefix("ru")
        } else {
            russian = message.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) })
        }
        return ReplyMarkupButton(title: russian ? "На экран «Домой»" : "Add to Home Screen", titleWhenForwarded: nil, action: .url(url), style: nil)
    }

    /// 4H: the "Forwarded from" header of a plain forward: the forwarded post's author and date. When the forwarded
    /// post is stored (its channel loaded), tapping the header opens it there; otherwise it opens the author's profile
    /// (an author the sync doesn't know is shown by name only).
    static func forwardInfo(_ forwarded: ForwardedPost.Original, context: PostConversionContext) -> StoreMessageForwardInfo {
        let authorId = context.authorOverride(forwarded.post) ?? context.userPeerId(forwarded.post.userId)
        let source = context.forwardedMessageId(forwarded.preview.channelId, forwarded.post.id)
        return StoreMessageForwardInfo(
            authorId: authorId,
            sourceId: nil,
            sourceMessageId: source,
            date: mmSeconds(forwarded.post.createAt),
            authorSignature: authorId == nil ? (context.userDisplayName(forwarded.post.userId) ?? forwarded.preview.channelDisplayName) : nil,
            psaType: nil,
            flags: []
        )
    }

    /// The "Forwarded from" header of a forward the server copied (`RelayForwardMarker`): the original's author (by name
    /// when the sync doesn't know them) and date; tapping it opens the original when it is stored.
    static func forwardInfo(_ marker: RelayForwardMarker, postCreateAt: Int64, context: PostConversionContext) -> StoreMessageForwardInfo {
        // A webhook's or bot's override name is the author shown, not the account that posted.
        let authorId = marker.fromOverride ? nil : context.userPeerId(marker.fromUserId)
        let source = marker.fromChannelId.isEmpty ? nil : context.forwardedMessageId(marker.fromChannelId, marker.originalPostId)
        let name = marker.fromOverride ? marker.displayName : (context.userDisplayName(marker.fromUserId) ?? marker.displayName)
        return StoreMessageForwardInfo(
            authorId: authorId,
            sourceId: nil,
            sourceMessageId: source,
            date: mmSeconds(marker.originalCreateAt > 0 ? marker.originalCreateAt : postCreateAt),
            authorSignature: authorId == nil ? (name.isEmpty ? nil : name) : nil,
            psaType: nil,
            flags: []
        )
    }

    /// The voice marker of a post that shows as a voice message (5A): the marker and exactly one audio file.
    static func voiceMarker(post: Post, layout: PostLayout) -> VoiceMessageMarker? {
        guard let value = post.props[VoiceMessageMarker.propsKey], let marker = VoiceMessageMarker(propsValue: value.foundationObject) else {
            return nil
        }
        let files = layout.parts.compactMap { $0.file }.map { (name: $0.name, mimeType: $0.mimeType) }
        return VoiceMessageFile.isVoicePost(marker: marker, files: files) ? marker : nil
    }

    /// The marker of a post that shows as a video message (5B): the marker and exactly one video file.
    static func videoMessageMarker(post: Post, layout: PostLayout) -> VideoMessageMarker? {
        guard let value = post.props[VideoMessageMarker.propsKey], let marker = VideoMessageMarker(propsValue: value.foundationObject) else {
            return nil
        }
        let files = layout.parts.compactMap { $0.file }.map { (name: $0.name, mimeType: $0.mimeType) }
        return VideoMessageFile.isVideoMessagePost(marker: marker, files: files) ? marker : nil
    }

    /// The reply count and latest repliers of a root post ("N replies"). With collapsed reply threads on,
    /// `commentsPeerId` is the chat itself: TelegramUI then shows the count as a button that opens the thread
    /// (`hasCommentButton`) instead of the small count next to the time.
    static func replyThreadAttribute(count: Int32, latestUsers: [PeerId], context: PostConversionContext) -> ReplyThreadMessageAttribute {
        return ReplyThreadMessageAttribute(count: count, latestUsers: latestUsers, commentsPeerId: context.collapsedThreads ? context.chatPeerId : nil, maxMessageId: nil, maxReadMessageId: nil)
    }

    /// A Relay call record (`custom_relay_call`) as Telegram's call message: a 1:1 call (`direct`; incoming or outgoing
    /// follows the post's author, the caller) or a group call (`group`/`channel`: "started"/"ended (duration)").
    static func callAction(_ record: RelayCallRecord, channelId: String) -> TelegramMediaAction {
        let callId = record.telegramCallId
        if record.isDirect {
            let discardReason: PhoneCallDiscardReason?
            switch record.discardReason {
            case .missed?:
                discardReason = .missed
            case .busy?:
                discardReason = .busy
            case .hangup?:
                discardReason = .hangup
            case .disconnect?:
                discardReason = .disconnect
            case nil:
                discardReason = nil
            }
            return TelegramMediaAction(action: .phoneCall(callId: callId, discardReason: discardReason, duration: record.durationSeconds, isVideo: record.video))
        }
        // An ended group call that nobody answered still ends: Telegram shows "ended" only with a duration. The id and
        // access hash are those of the chat's `CachedChannelData.activeCall` (`RelayCalls.swift`), so tapping the
        // message of a running call joins it.
        let duration: Int32? = record.isEnded ? (record.durationSeconds ?? 0) : nil
        return TelegramMediaAction(action: .groupPhoneCall(callId: callId, accessHash: RelayCallRecord.telegramCallId(channelId), scheduleDate: nil, duration: duration))
    }

    /// A system post as a service message (centered bubble): Telegram's custom-text action, with the users
    /// as mention entities (tapping one opens the profile) and quoted values (a new header) in bold.
    static func serviceAction(post: Post, context: PostConversionContext) -> TelegramMediaAction {
        return self.serviceMessage(post: post, context: context).action
    }

    /// The service message of a system post: the action worded in Telegram's interface language at sync (for readers
    /// that know only the action: previews outside the app, search), and the wording in both languages Relay speaks
    /// (`RelayServiceTextMessageAttribute`), which the chat and the chat list draw in Telegram's language of the
    /// moment, as Telegram words its own service messages when drawn (CHAT-028: messages synced while Telegram was
    /// English stayed English after a switch to Russian).
    static func serviceMessage(post: Post, context: PostConversionContext) -> (action: TelegramMediaAction, words: RelayServiceTextMessageAttribute?) {
        guard let action = ServiceAction.from(type: post.type, userId: post.userId, message: post.message, props: stringProps(post.props)) else {
            return (TelegramMediaAction(action: .customText(text: post.message, entities: [], additionalAttributes: nil)), nil)
        }
        let english = self.serviceWords(action, russian: false, context: context)
        let russian = self.serviceWords(action, russian: true, context: context)
        let current = ServiceAction.interfaceIsRussian ? russian : english
        return (TelegramMediaAction(action: .customText(text: current.text, entities: current.entities, additionalAttributes: nil)), RelayServiceTextMessageAttribute(english: english, russian: russian))
    }

    private static func serviceWords(_ action: ServiceAction, russian: Bool, context: PostConversionContext) -> RelayServiceTextMessageAttribute.Variant {
        let formatted = action.formattedText(name: { reference in
            if let userId = reference.userId, let name = context.userDisplayName(userId) {
                return name
            }
            if let username = reference.username {
                return "@\(username)"
            }
            return russian ? "Кто-то" : "Someone"
        }, russian: russian)
        var entities: [MessageTextEntity] = []
        for mention in formatted.mentions {
            var peerId: PeerId?
            if let userId = mention.user.userId {
                peerId = context.userPeerId(userId)
            }
            if peerId == nil, let username = mention.user.username {
                peerId = context.usernamePeerId(username)
            }
            if let peerId = peerId {
                entities.append(MessageTextEntity(range: mention.range, type: .TextMention(peerId: peerId)))
            }
            // Names in bold, like Telegram's own service messages (a mention alone keeps the regular font there).
            entities.append(MessageTextEntity(range: mention.range, type: .Bold))
        }
        for range in formatted.emphasized {
            entities.append(MessageTextEntity(range: range, type: .Bold))
        }
        // Markdown inside values (a new header with links, code, mentions) is rendered, not shown raw.
        for entity in formatted.entities {
            if let converted = textEntity(entity, context: context) {
                entities.append(converted)
            }
        }
        return RelayServiceTextMessageAttribute.Variant(text: formatted.text, entities: entities)
    }

    /// Reactions grouped by emoji, in order of their first use. Every reacting user is listed in
    /// `recentPeers`, which is also the source of truth for live `reaction_added/removed` updates.
    static func reactionsAttribute(_ reactions: [Reaction], context: PostConversionContext) -> ReactionsMessageAttribute? {
        let live = reactions.filter { $0.deleteAt == 0 }.sorted(by: { $0.createAt < $1.createAt })
        if live.isEmpty {
            return nil
        }
        var recentPeers: [ReactionsMessageAttribute.RecentPeer] = []
        for reaction in live {
            guard let peerId = context.userPeerId(reaction.userId) else {
                continue
            }
            recentPeers.append(ReactionsMessageAttribute.RecentPeer(
                value: reactionValue(reaction.emojiName),
                isLarge: false,
                isUnseen: false,
                isMy: reaction.userId == context.ownUserId,
                peerId: peerId,
                timestamp: mmSeconds(reaction.createAt)
            ))
        }
        return reactionsAttribute(recentPeers: recentPeers)
    }

    static func reactionsAttribute(recentPeers: [ReactionsMessageAttribute.RecentPeer]) -> ReactionsMessageAttribute? {
        if recentPeers.isEmpty {
            return nil
        }
        var order: [MessageReaction.Reaction] = []
        var counts: [MessageReaction.Reaction: Int32] = [:]
        var mine: [MessageReaction.Reaction] = []
        for peer in recentPeers {
            if counts[peer.value] == nil {
                order.append(peer.value)
            }
            counts[peer.value, default: 0] += 1
            if peer.isMy && !mine.contains(peer.value) {
                mine.append(peer.value)
            }
        }
        let messageReactions = order.map { value in
            return MessageReaction(value: value, count: counts[value] ?? 0, chosenOrder: mine.firstIndex(of: value))
        }
        return ReactionsMessageAttribute(canViewList: true, isTags: false, reactions: messageReactions, recentPeers: recentPeers, topPeers: [])
    }

    /// Built-in emoji become their Unicode value; custom emoji keep `:name:` until they get files (Phase 2).
    static func reactionValue(_ emojiName: String) -> MessageReaction.Reaction {
        return .builtin(EmojiTable.unicode(forName: emojiName) ?? ":\(emojiName):")
    }

    private static func mentionsMe(_ formatted: FormattedText, kind: ChatKind, ownUsername: String) -> Bool {
        if kind == .direct {
            return true
        }
        for entity in formatted.entities {
            switch entity.type {
            case let .mention(username):
                if username == ownUsername {
                    return true
                }
            case .specialMention:
                if kind == .channel {
                    return true
                }
            default:
                break
            }
        }
        return false
    }

    /// Mattermost markdown as Telegram text and entities (a channel header on its profile, 3D-2).
    static func formattedMarkdown(_ markdown: String, context: PostConversionContext) -> (text: String, entities: [MessageTextEntity]) {
        let formatted = MattermostMarkdown.parse(markdown)
        return (formatted.text, formatted.entities.compactMap { self.textEntity($0, context: context) })
    }

    private static func textEntity(_ entity: TextEntity, context: PostConversionContext) -> MessageTextEntity? {
        let type: MessageTextEntityType
        switch entity.type {
        case .bold:
            type = .Bold
        case .italic:
            type = .Italic
        case .strikethrough:
            type = .Strikethrough
        case .underline:
            type = .Underline
        case .code:
            type = .Code
        case let .pre(language):
            type = .Pre(language: language)
        case let .textUrl(url):
            type = .TextUrl(url: url)
        case .url:
            type = .Url
        case .email:
            type = .Email
        case let .mention(username):
            // A known user opens their profile locally; Telegram's `.Mention` would resolve the name online.
            if let peerId = context.usernamePeerId(username) {
                type = .TextMention(peerId: peerId)
            } else {
                type = .Bold
            }
        case let .channelMention(name):
            type = .TextUrl(url: "\(context.serverURL)/_redirect/channels/\(name)")
        case .specialMention:
            type = .Bold
        case .blockQuote:
            type = .BlockQuote(isCollapsed: false)
        case .hashtag:
            type = .Hashtag
        case .customEmoji:
            return nil
        case let .heading(level):
            // Larger text (TextFormat renders the custom entity); the `.bold` entity over the same range stays.
            type = .Custom(type: MattermostCustomEntity.heading(level: level))
        case let .quoteColor(rgb):
            // An attachment's colour bar (4F): TextFormat colours the block quote over the same range.
            type = .Custom(type: MattermostCustomEntity.quoteColor(rgb: rgb))
        case .collapsedQuote:
            // An agent's progress (docs/relay-agent-progress.md); the line count goes in a custom entity beside it.
            type = .BlockQuote(isCollapsed: true)
        case .secondary:
            type = .Custom(type: MattermostCustomEntity.secondary)
        }
        return MessageTextEntity(range: entity.range, type: type)
    }

    static func stringProps(_ props: [String: JSONValue]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in props {
            if let string = value.scalarString {
                result[key] = string
            }
        }
        return result
    }
}

extension StoreMessage {
    /// Rebuilds a stored message under a new id (renumbering) or with changed thread references.
    static func mmCopy(of message: Message, id: MessageId, threadId: Int64?, attributes: [MessageAttribute], flags: StoreMessageFlags? = nil, tags: MessageTags? = nil, media: [Media]? = nil) -> StoreMessage {
        return StoreMessage(
            id: id,
            customStableId: nil,
            globallyUniqueId: message.globallyUniqueId,
            groupingKey: message.groupingKey,
            threadId: threadId,
            timestamp: message.timestamp,
            flags: flags ?? StoreMessageFlags(message.flags),
            tags: tags ?? message.tags,
            globalTags: message.globalTags,
            localTags: message.localTags,
            forwardInfo: message.forwardInfo.flatMap(StoreMessageForwardInfo.init),
            authorId: message.author?.id,
            text: message.text,
            attributes: attributes,
            media: media ?? message.media
        )
    }
}
