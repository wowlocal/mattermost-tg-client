# Bot topics: a bot's DM as Telegram's native bot forum

Owner's pick (2026-12-05): "Native bot topics, user-managed, top tabs" for bot conversations, "go ahead add it to
ios and android". Mockups and the analysis of the native mode: `~/prototypes/relay-bot-threads/index.html`.

A DM with a bot that answers in threads is shown as Telegram's bot forum in its user-managed form
(`BotUserInfoFlags.hasForum` + `.forumManagedByUser`): the topic strip on top (the person can move it to the side or
bottom with Telegram's own layout button), "New Chat" first, then one tab per topic. One topic is one Mattermost
thread and one Hermes session. Everything on screen is Telegram's existing UI; the work is in the bridge.

## Mapping

| Telegram | Mattermost | Hermes |
|---|---|---|
| Bot DM with `hasForum` + `forumManagedByUser` | DM with a bot whose learned reply style is *thread* (`agent_reply_styles`, thread follow), or the debug override | bot in `MATTERMOST_REPLY_MODE=thread` |
| Topic, its thread id | Thread rooted at a top-level post; thread id = the **root's local message id** (as Relay's reply-thread views already use) | one session, `…:dm:<channel>:<root>` |
| Message in a topic | the root (thread id = its own id) and every reply (thread id = root's) | |
| Message in no topic ("New Chat" feed only) | a bot's top-level post without replies: notifications, cron output, plugin notes | |
| Send from "New Chat" | a new top-level post; its local id becomes the topic | a new session |
| Send inside a topic | a reply with `root_id` | continues that session |
| Topic title | placeholder: first 16 characters of the root (Telegram's own rule); set by the bot or the person through the server plugin (below) | `relay_topic_title` tool, or automatic |
| Topic unread badge | the thread's `unread_replies` (collapsed reply threads) | |
| Topic order | the topic's newest message (Postbox's thread index sorts by it) | |
| Delete topic | delete the root post (removes the thread) | |

Which roots are topics: every top-level post of the person, and every top-level post (of anyone) that has replies.
A bot's top-level post without replies stays outside topics. When someone replies to it, it becomes a topic. A slash
command posted as text ("/new") is no topic (unless answered in its thread). Messages typed into "New Thread" while the
new topic's root is in flight become replies in that topic. No "replying…" footer in forum DMs; the "replied in the
chat" notice for a flat answer stays. Chat-list "Mark as Read" also marks the DM's topics read. Own messages in a
topic count as read by the bot (outgoing read mark = newest).

## What the bridge synthesizes (iOS: MattermostSync; Android: the TL bridge)

1. **Forum DMs.** A set of channel ids kept in the sync state: bot DMs whose bot's learned style is *thread*, plus the
   ids forced by the debug override (Debug menu "Bot topics": auto / on for every bot DM / off). Unknown style: the
   stored DM decides as thread follow does (a bot reply in the thread of an own post means *thread*). A change of the
   set re-renders that DM (below) and rewrites the bot's peer.
2. **Peer flags.** `PeerConverter.user` adds `.hasForum` + `.forumManagedByUser` to the bot's `BotUserInfo` while its
   DM is a forum DM. Every forum check in Telegram's code keys on these flags (panel, send path, chat list row).
3. **Thread ids.** In a forum DM a topic root gets `threadId` = its own local id, a reply gets its root's local id
   (unchanged), a non-topic post `nil`. Roots lose the "N Replies" button (`ReplyThreadMessageAttribute`): the topic
   shows the replies inline.
4. **The "New Chat" feed.** Relay's main history of a chat is the `.mattermostRootPost` tag view while collapsed
   reply threads are on. A forum DM's main history is untagged (all messages: Telegram's "New Chat" feed, every
   topic's messages under topic headers plus the flat posts) and its chat list row previews its newest message of any
   kind, with that message's topic line. Channel pages already carry replies (Relay fetches them without
   `collapsedThreads`), so the feed needs no new loading. (Review: see below.)
5. **Thread records.** One `MessageHistoryThreadData` per topic (`transaction.setMessageHistoryThreadInfo`), written
   from the root and the thread's state:
   - `info`: title (stored title, else the first 16 characters of the root's text, else "New Thread"), no icon,
     icon colour from the root id (stable);
   - `creationDate`, `author` = the root's author, `isOwnedByMe` = the person wrote the root;
   - `incomingUnreadCount` = the followed thread's `unread_replies` (0 when not followed or read);
   - `maxIncomingReadId` = the newest local id in the thread created at or before the thread's `last_viewed_at`
     (never ≤ 1, see the review);
     `maxKnownMessageId` / `maxOutgoingReadId` = the thread's newest local id;
   - `isClosed` false, notification settings default (mute stays local).
   Postbox's thread index then gives the strip its order (newest activity first), the "has topics" check and the
   chat list row's topic line. Records are written when a root/reply is stored, on `thread_updated`,
   `thread_read_changed` and the threads list reload, and after a title change. A deleted root removes its record.
6. **Creating a topic** (`ChatController` sends from "New Chat" with `threadId = newTopicThreadId`; upstream then
   calls `messages.createForumTopic` before sending). Mattermost has no such call and the topic *is* the post, so
   `PendingMessageManager` (a `// MATTERMOST:` branch) skips `createNewTopic`: the first waiting message is sent
   straight away as a top-level post; PostSender's Local → Cloud rewrite gives it `threadId` = its new local id; the
   manager then emits Telegram's own `willMove`/`didMove(newTopicThreadId → id)` events, so the open "New Thread"
   view moves into the topic in place, as upstream does. Messages typed into "New Thread" before the root is
   confirmed wait (`waitingForNewTopic`) and are moved into the topic as replies once it exists (upstream's move).
   A failed root post fails the message as any failed send (upstream left this path as a TODO).
7. **Header "New Topic"** (title + icon prompt) is not offered: there is no empty thread in Mattermost; a topic is
   created by sending from "New Chat".
8. **Reading.** A topic view already marks its Mattermost thread read (`AccountContext.applyMaxReadIndex` →
   `markThreadViewed`); the record is updated from `thread_read_changed`. The "New Chat" feed marks the channel
   viewed as the DM did. Topic menu "Mark as Read" marks the thread read.
9. **Topic menu.** Pin, reorder and mute stay local. Edit (tab long-press) → title through the server plugin (the icon
   stays local). Delete → the root post, offered on the person's own topics only (the server refuses a bot's post).
   Close is not offered (upstream offers it for channels only). Calls that would wait on Telegram's network forever
   get `// MATTERMOST:` answers.
10. **Thread follow** becomes per topic: in a forum DM nothing opens (the person is already in the topic, or in "New
    Chat" which moves into the new topic by itself); the bot's channel typing is mirrored into the topic of its
    newest turn (as it is into reply threads today), so "Vitalik is working" shows in the topic's title, and the
    topic's tab shows Telegram's typing indicator if the strip draws one (else the title only). Non-forum bot DMs keep
    today's auto-open and footer.
11. **Old history.** Switching a DM to forum re-renders it once: existing threads become topics (records from the
    threads list), flat posts stay in the feed. Switching back restores the CRT layout.
12. **Paging.** Topic views are Postbox thread views filled by the existing thread hole filler (`GET /posts/{root}/thread`
    with paging); the feed is the tag view filled from channel pages; the strip shows the topics whose newest message is
    stored, so a topic older than the loaded history appears once the threads list (`GET …/threads`, up to 500)
    writes its root.

## Reopening a bot DM (2026-12-07)

A bot forum DM opened plainly (from the chat list, a search result, a link to the chat; not to a message, a topic, a
bot start or a preview) reopens in the topic the person was last in, and in "New Chat" when they were last there.
Before, it always opened in "New Chat", although the topic bar showed the last topic first, so a follow-up typed at
once started a new topic by mistake (demo: «в хабе ок, а виджет в apps…» became its own topic instead of a reply in the
MFA topic). iOS: `RelayBotTopicMemory` (TelegramUI), per account and chat for the app session, noted whenever the
chat's thread changes and when the chat goes away; a topic that no longer exists opens "New Chat". A "New Thread"
still being created counts as "New Chat" until it moves into its topic. Smoke: `tools/relay_demo_fixes_smoke.py
--cases topics`.

## Bot commands in a bot's DM (2026-12-07)

Hermes reads `/approve`, `/deny`, `/stop`, `/new`, `/status`… as messages. A slash command still runs on the server
first (`/away` in a bot's DM sets away), but one the server doesn't know (`not_found`) goes out as a message, as
typed, in the topic or thread it was typed in, without the "Unknown Command" dialog (other chats keep it). The
composer's `/` suggestions in a bot's DM list the Hermes commands first (`SlashCommand.hermesCommands`), then the
server's; a server command of the same name is offered by the server only. Smoke: `tools/relay_demo_fixes_smoke.py
--cases slash`.

## Titles

Smallest mechanism that serves both the bot and the person, and survives reinstalls: **the server plugin stores
topic titles** (`org.relaychat.browser`, `infra/relay-browser`).

- `PUT /plugins/org.relaychat.browser/v2/topics/{root_id}` `{"title": "…"}` by a member of the root's channel (the
  bot or the person). Stored in the plugin KV, one value per channel (`topics:<channel_id>` → root → title, who, when; title ≤ 64
  chars, empty removes). Broadcast `custom_org.relaychat.browser_topic_title` `{channel_id, root_id, title}` to the channel.
- `GET /plugins/org.relaychat.browser/v2/topics?channel_id=…` → `{channel_id, titles: {root_id: title}}` for a channel
  the caller is in. A PUT can answer 409 `busy` (six compare-and-set attempts lost); clients don't retry.
- Relay loads a forum DM's titles when the DM becomes a forum and after every (re)connect, applies the event live,
  and writes the title into the thread record. Renaming in Relay's topic menu calls the same `PUT`.

Hermes side (our plugin `tools/hermes-relay-browser/relay_browser`, never Hermes core):
- **Automatic title:** on the first turn of a topic (a person's top-level DM post while the adapter's reply mode is
  `thread`), a background cheap completion (`ctx.llm.complete_structured`, auxiliary task
  `relay_browser_topic_title`, so it can go to a cheaper model) turns the person's message into a 2–5 word title and
  `PUT`s it. It runs beside the turn, so the title usually lands before the answer.
- **Tool `relay_topic_title(title)`:** the bot renames the current topic (the current thread, else the turn's post)
  when the subject changes or the person asks. In toolset `relay_browser`.
- **Sessions (plugin 0.24.2, `topic_sessions.py`):** each topic is one session from its first post, so topics run side
  by side and only a post in the same topic can redirect that topic's run. Before, a topic's first post ran in the DM's
  shared session (the adapter makes a top-level DM post a thread root in channels only), so a new topic arriving while
  another topic's first turn ran was folded into it ("↪ Redirected current run", 2026-12-07: PlayStation, VkusVill,
  Profi.ru and Drinkit tangled). No plugin hook runs before the adapter's key (`pre_gateway_dispatch` fires in the
  runner, after the adapter's busy check), so the plugin wraps `BasePlatformAdapter.handle_message` for its own
  profile's Mattermost adapter and sets a top-level DM post's `thread_id` to the post itself in reply mode `thread`,
  as the adapter does for channel posts. Live on plugin load, no gateway restart; `RELAY_BROWSER_TOPIC_SESSIONS=off`
  turns it off. A top-level `/stop` or `/new` is now its own topic: send it inside the topic it is for. The core fix
  it stands in for: `tools/hermes-relay-browser/upstream/mattermost-dm-thread-sessions.patch`.

## Android

Telegram-Android 13.2.2 (our base) has the bot-forum UI: `TLRPC.User.bot_forum_view` / `bot_forum_can_manage_topics`,
`TopicsTabsView` with "New Chat", create-on-send in `BotForumHelper` (`messages.createForumTopic` then the send with
`reply_to` = the topic). The bridge answers the forum requests in-process: user flags in `RelayUsers.toTlUser`
(also `bot = true` for bots), `getForumTopics` / `getForumTopicsByID` from thread records, `createForumTopic`
answered locally (see the platform note below), `getReplies` with `msg_id` = topic for topic views (existing
thread history), `readDiscussion` (existing), `editForumTopic` → server plugin, topic `forum_topic` flag on
`reply_to` of messages in topics. Same rules for which DMs, which roots, titles, unread and thread follow.

Platform notes (Fable): a provisional topic id does not work (every bridge lookup is by local id), so Relay's branch
in `BotForumHelper` skips `createForumTopic`, sends the message as a root and completes the topic with the root's real
id. A message is in a topic only with `reply_to.forum_topic`, so roots get `{forum_topic, reply_to_top_id = own id}`
and `getReplies` for a topic includes its root; the CRT hooks are off for forum DMs.

## Not changed

Ordinary Telegram chats, human DMs, group messages and channels; bot DMs whose bot answers flat (the dev bot
`relaybrowser`) unless the debug override forces them; widgets, approval buttons, rich text and tables render as
messages anywhere, so inside topics too.

## Review (Fable 5.2, 2026-12-05) and what changed

Fable read the design against the code (no run). Adopted:

- **Topic list marker.** The strip stays "loading" (and asks Telegram's network) until the chat's thread list has a
  valid index boundary: a forum DM gets `validIndexBoundary = (0, 0, 1)` as `ForumChannels.swift:713` writes it.
- **The root is not drawn twice.** Relay's thread views insert the root as a head (`ChatHistoryEntriesForView`); in a
  forum DM the root is already in its topic, so the head (and its reply-count row) is skipped there.
- **Create order.** `willMove` freezes the "New Thread" list *before* the root is posted (upstream moves before it
  sends), `didMove` follows the Local → Cloud rewrite; the new topic's thread hole is removed as upstream does. An
  album is one post: the whole group is the root. A failed root fails the messages waiting for it and moves the view
  back to "New Thread" so it is not left frozen.
- **The feed by the tracker, not the tag.** Instead of tagging every message: `MattermostBackend` keeps the forum
  peers; their main history has no root-post tag (`mainHistoryTag` nil) and the chat list's top message is their
  newest message of any kind (Postbox's top-message tag exceptions become a set). The tag keeps its meaning.
- **Unread like a normal DM.** Postbox's thread-based count for forums counts unread topics among the newest 20 and
  never a flat post. Mattermost bot forums are not thread-based (seed `peerSummaryIsThreadBased`): the chat's count
  is its unread root posts plus Σ `unread_replies` of its threads, so cron output badges the chat as before. Topic
  tabs keep their own counts from the records.
- **Reading "New Chat" leaves topics alone.** Upstream's read of a forum chat clears up to 100 topic records locally
  (`ApplyMaxReadIndexInteractively`); in a Mattermost forum the feed marks the channel viewed only. A topic's "Mark
  as Read" marks its Mattermost thread read.
- **Read anchors.** A record never says `maxIncomingReadId ≤ 1` (the view would open at the oldest message): nothing
  unread → the newest id; unread with nothing read stored → the root's id.
- **Records with the messages.** A topic's record is written in the transaction that writes its messages, merged with
  the stored one (local mute, pin, close survive), and rebuilt for a forum DM after the id allocator renumbers it.
- **Sticky forum mode, CRT required.** A DM stays a forum once it is one (an unknown style after a reinstall, a quiet
  bot or the debug override's `auto` do not take the tabs away). Collapsed reply threads must be on. *QA 2026-12-14:*
  stickiness ends when the bot's learned style becomes **flat** (a turn the bot answered top-level and never in the
  thread, settled): before, the dev bot's DM (made a forum by its app-task threads) kept opening a topic per message
  while every progress block and answer went to "New Chat", so the topic the person was in stayed empty. A thread-mode
  Hermes answers in the thread, so it never settles flat.
- **Slash commands** from "New Chat" go out top-level, never as a topic.
- **Menu.** Rename → server plugin (a failed rename puts the stored title back); delete → the root post (the replies
  leave with the server's confirmation); pin, reorder, mute local. Close is answered locally (upstream asks the network
  first); the header's "New Topic" (no empty thread in Mattermost) is not offered.
- **Hermes.** The adapter computes the turn's session key when it hands the message to the gateway
  (`gateway/platforms/base.py`), before the gateway runs `pre_gateway_dispatch`; setting `thread_id` in the hook would
  register the turn's callbacks under one key and release them under another. **Not done**: a topic's first turn stays in the DM's session, and `thread_context.py` keeps telling the
  topic's later turns its earlier posts (today's behaviour). The real fix is one line in the adapter (make a top-level
  DM post its own thread root in thread mode, as it does for channels: `adapter.py` `_handle_ws_event`), proposed,
  not made. The automatic title runs in a thread that keeps the turn's context (profile scope).
- **Android** gets its own pass (below).

Not adopted: "New Thread" jumping to the newest own topic when `didMove` is missed (the subscriber is in place before
the send starts); per-topic "working" from progress-post edits when two topics run at once (later: typing stays
attributed to the newest turn).


## Implementation (iOS)

| Piece | Where |
|---|---|
| Rules (which DMs, which roots, thread ids, titles, icon colour, read state), tested | `MattermostSyncCore/Sources/MattermostSyncCore/Agents/BotTopics.swift`, `Tests/…/BotTopicsTests.swift` |
| Forum DMs (sticky set, override), layout switch, topic records, titles, DM unread count, renumbering, debug API | `MattermostSync/Sources/Sync/BotTopicsSync.swift`; hooks in `PageWriter` (write, renumber), `OwnPosts` (send rewrite), `EventApplier` (deleted), `Threads` (thread events, reloads, reads), `Bootstrapper`, `CollapsedThreads`, `AgentThreadFollow` (style learned, no auto-open in forums), `RelayAgentBrowser` (title event), `MattermostAccountSync` (peers, read state, connect) |
| Bots' `hasForum` + `forumManagedByUser` | `PeerConverter.user(…, forumBot:)` |
| Topic roots in their own topic, no "N replies" in forums | `PostConverter` (`forumTopics`, `isTopicRoot`) |
| Forum peers: main history untagged, chat list row's newest message | `MattermostBackend.setForumPeers/mainHistoryTag`, Postbox `setChatListTopMessageTagExceptions` |
| Count like a DM | seed `peerSummaryIsThreadBased` (TelegramCore) |
| Topic records, list marker | TelegramCore `Mattermost/MattermostForumTopics.swift` |
| Create = the root's send, freeze/move events, album, failure | `PendingMessageManager` (`mattermostNewTopic*`) |
| Reads: feed leaves topics alone; topic and chat-list "Mark as Read" → thread read | `ApplyMaxReadIndexInteractively`, `MattermostChatObserver.forumTopicMarkedRead` |
| Menu: rename (plugin), close (local), delete (root post); header "New Topic" hidden | `ForumChannels.swift`, `TelegramEnginePeers.removeForumChannelThread`, `ChatControllerOpenPeer` |
| No duplicate root head in a topic | `ChatHistoryEntriesForView` |
| Slash commands from "New Chat" top-level | `ChatController` send path |
| "Working" spinner on the topic's tab | `ChatSideTopicsPanel` (`isWorking` from the chat's thread input activities) |
| Debug remote: `bot-topics mode=auto\|on\|off [bot=<username>]`, `bot-topics-state`, `topic thread=<id>\|index=<n>` | `TelegramUI/Sources/RelayDebugThreads.swift` |
| Server plugin: titles store + event | `infra/relay-browser/server/topics.go` (0.10.0), `topics_test.go` |
| Hermes plugin: automatic title, `relay_topic_title` | `tools/hermes-relay-browser/relay_browser/topics.py` (0.17.0), `tests/test_topics.py`; skill `relay` §4 |
| Scripted bot | `tools/relay_bot_topics_smoke.py` (`serve`, `seed`, `flat`, `titles`) |

## Verification (2026-12-05)

mmdev, carol on the iOS simulator (debug build, whole-.app copy over the installed Relay), bob on the Android emulator;
the scripted bot `tgw-smoke` (`tools/relay_bot_topics_smoke.py`: thread answers, typing, progress post, title through
the plugin); server plugin 0.10.0 on mmdev only.

```sh
tools/relay_bot_topics_smoke.py ios --udid <sim> --axe <AXe> --bot-token-file <tgw-smoke token> --person carol \
    --out <dir> --force --other-bot agent-browser --human bob
```

iOS, final build: 12/12 (`ios-run4/` in the Relay build store's `bot-topics-shots/`): the DM is a forum, old threads
show as topics, a send from "New Chat" is a top-level post and the chat moves into the new topic ~1 s after Send, the
tab shows the 16-character placeholder, then the spinner and "working" while the bot works, the answer in the topic,
the bot's title; a second topic gets a second tab; back in the first, a follow-up is a reply in its thread; replies in
the first topic while the person is in the second count 2 on its tab; the chat list row shows the latest topic's line;
the flat bot and a human DM are plain DMs. Rename from the tab's menu stored on the server (`13-renamed.png`).

Found and fixed on the device: the chat list row had no topic line, because Postbox drops a forum topic from rows that
count like regular chats (`chatListKeepsTopicLineOfRegularChats`), and Relay's team folders tag every row, which hides
the line too (`ChatListItem`).

Android: `docs/relay/BOT-TOPICS.md` in relay-android (all done-criteria on emulator-5554, smoke 6/6).

## Cross-platform comparison (Fable 5.2, 2026-12-05)

Same on both: which DMs, roots, thread ids, titles (placeholder, plugin, reconnect), read mark rule, unread counts,
the chat-list badge, reading "New Chat", thread follow, renumbering, non-forum chats. Fixed on iOS after it: rename
reachable from the tab menu, delete only for own topics, the slash rule for stored roots, titles kept until a
channel's titles load, no footer in forums. Accepted platform differences: spinner (iOS) vs typing dots (Android) on
the tab, the row's line style, Android keeps `bot = false`, Android has no topic "Mark as Read" item (the chat list's
marks topics on both), Android remembers a DM forced on by the override. Open on Android: two quick sends from "New
Chat" make two topics (iOS queues the second as a reply); a failed rename keeps the typed title until a reload; pins
may not survive a topic reload.
