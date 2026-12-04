# Thread follow: going to the bot's thread, and showing that it works

Owner's request (2026-12-04): "we need to route user to message thread as soon as the message arrives because bots
are responding in thread. important to show agent feedback so user knows that it answers and we need to wait for
it".

Hermes bots in thread mode (`MATTERMOST_REPLY_MODE=thread`, Vitalik in production) answer a person's top-level DM post
in a thread under it. With collapsed reply threads (CRT) on, those replies are hidden from the DM: the person's post
only gets an "N Replies" button, so people stayed in the DM and missed the answer, or had to open the thread by hand.

## What Hermes sends (read from the Hermes agent's source on this Mac, 2026-12-04; not edited)

| What | Wire | Where in Hermes |
|---|---|---|
| Typing | `POST /users/{bot}/typing {"channel_id"}` every 2 s for the whole turn (`_keep_typing`), **no `parent_id`**, also in thread mode. Mattermost shows it in the DM, not in the thread. Paused while an approval waits. | `plugins/platforms/mattermost/adapter.py` `send_typing`; `gateway/platforms/base.py` `_keep_typing` |
| Progress | **One** post, edited as tools run, lines like `📖 client_browser_page_text...`, `🐍 Running code import re…`, `💻 terminal` + a code block. In thread mode it carries `root_id` = the person's post (`_resolve_progress_thread_id` falls back to the event's message id for Mattermost), flat otherwise. | `gateway/run_turn_progress.py`, `gateway/run.py` `_resolve_progress_thread_id` |
| Answer | A separate post (maybe several chunks), `root_id` = the person's post in thread mode (`_reply_anchor_for_event` → `reply_to`). | `adapter.py` `_post_message` |
| Voice | A transcript echo `🎙️ "…"` before the turn's work. | gateway |
| Reactions | None (the Mattermost adapter has no `_add_reaction`). | |
| Sessions | A top-level DM post runs in the DM's session; a reply in the thread starts a thread session (`dm:<channel>:<root>`), told the thread's earlier posts by `relay_browser/thread_context.py`. | `adapter.py` `_handle_ws_event` |

Agent-browser plugin notes ("CJ gave the page back") come from the bot too, flat, with `props.from_plugin`.

**The dev bot answers flat.** The `relaybrowser` profile (the `agent-browser` bot on mmdev) sets no
`MATTERMOST_REPLY_MODE`, so the adapter's default `off` applies: its answers in carol's DM have no `root_id`
(checked in the DM's history, 2026-12-04). The production profiles set `thread`. See "Verification".

## Behaviour

**Which DMs.** A DM whose partner is a Mattermost bot (`is_bot`), while CRT is on (otherwise replies show in the DM
anyway). Never a person, a group message or a channel. Whether the bot answers in threads is learned per bot and
kept in the sync store (cursor `agent_reply_styles`):

- *thread* when the bot replies under one of the person's own recent posts;
- *flat* only when a turn ends that way: the bot's answer (not a progress line, not a plugin note) arrived top-level
  within 10 minutes of the person's newest post, and the turn then stayed without any reply in its thread for the
  silence window (30 s). One top-level post teaches nothing by itself (a stray notice from a thread bot stays a
  notice); a later thread reply in the same turn cancels it;
- unknown at first: then the stored DM decides (a bot reply in the thread of an own post means *thread*).

Slash commands (`/…`) are no turn and teach nothing. No server or Hermes change is needed.

**When the thread opens.** Only for a post sent from this device just now (its Local message under 5 s old). For a
bot known to answer in threads, right after the server confirms the person's text post (Send → confirmation at most
1.5 s, typically 100–300 ms). Otherwise (style unknown, a media post, a slow confirmation) on the bot's first reply in
that thread, if it comes within 90 s of the send. Posts from another device, and sends queued offline or resent after a
relaunch, never open anything. Either way only once per post, and only when the person is still on that DM screen,
the app is active, nothing is on top of it or moving (a context menu, the attach sheet, an alert or action sheet, a
push, pop or swipe back), and the person isn't typing a follow-up, recording, selecting or searching. The keyboard stays
up if it was up, so follow-ups go to the thread.

*When a check refuses the open* (the person started typing, a menu is open, …), nothing opens later for that post:
the open is decided once, at its moment, and the post's replies button shows the bot's work instead.

**Follow-ups.** When the person replies in one of the DM's threads (the current one, or an older one), that thread
becomes the turn: the bot's typing and "replying…" follow it there. Nothing opens (the person is already there), a
follow-up never reads "No reply yet", and it teaches no style.

*Why right after Send, not on the bot's first reply:* the owner asked for "as soon as the message arrives". At the
moment of Send the composer is empty, so nothing the person does is interrupted. Waiting for the first reply moves the
screen 1–5 s later, exactly when the person may be typing a follow-up, and such a follow-up would land top-level in
the DM and start a separate Hermes turn and session. The first-reply rule is the fallback when we can't know in
advance (first contact) or when the person may already be doing something else (slow or media sends).

Backing out of the thread is respected: no second open for that post. Notification taps on replies already open
the thread (CRT, 3B). Swipe-to-reply in the DM already opens the thread (3B).

## Feedback

| Where | While the bot works | End |
|---|---|---|
| Thread title (subtitle) | "Vitalik is working" with Telegram's typing dots: the bot's channel typing is mirrored into the thread of its newest turn | Clears with the answer (typing ticks within 3 s after an answer are the loop winding down and are ignored) |
| DM title, chat list | A bot's typing reads "working" instead of "typing" | Hermes stops typing |
| The person's post in the DM | The replies button reads "Vitalik is replying…" with a spinner, also before the first reply (0 replies) | "N Replies" with the unread dot; "No reply yet" when the bot went silent (30 s without typing or progress, or 30 s with no sign of life after Send) without any reply. Never for a bot that answers flat; for a bot whose style isn't known yet, only after a sign of life, so bots that never answer leave no trace |
| Thread, bot answered flat | | A toast "Vitalik replied in the chat" with Show (back to the DM, at the answer) |
| VoiceOver | "Thread with Vitalik" when the thread opens | "Vitalik replied" |

The progress post stays as Hermes posts it (one post that grows); compacting it is later work (below).

After a WebSocket drop nothing is shown from memory: a turn shows again only on fresh evidence (typing, a progress
post or edit). A footer state written by an earlier run of the app (killed mid-turn) carries another session id and
is ignored. All timing uses the device's receive time, never the server's `create_at`.

## Review (Fable 5.2, 2026-12-04)

Fable reviewed the first design from a brief (no code). Adopted:

- **D2 timing kept: open right after Send**, with two guards added: a cap on Send → confirmation (1.5 s) and the
  first-reply rule for media and slow sends; never on a failed or pending send.
- **Stricter flat learning:** flat only from a turn that ends with no thread reply and a flat answer; posts with no
  waiting root, plugin posts and slash commands teach nothing.
- **v1 indicators:** thread subtitle, the DM footer even at 0 replies, the raw progress post untouched, the chat
  list's typing row; no extra "Answered" state (the answer is the confirmation); a "replied in the chat" notice for
  flat answers; "working" wording for bots.
- **Cut:** the floating status pill / title accessory bar (duplicates the subtitle); compact progress rendering
  deferred (detecting it by emoji lines is fragile; it should key on a Hermes prop).
- **Edge cases taken:** back-out respected, no "working" from memory after a reconnect, root deleted mid-turn ends the
  turn, channel typing attributed only to the newest turn, sends from other devices never open.

Not adopted, and why: "touched anything since Send" is approximated by the screen checks (frontmost, empty composer,
no recording, selection or search) rather than a touch log; the empty-thread placeholder does not apply (a Mattermost
thread view always shows its root on top, so it is never empty).

## Code review (independent reviewer, before the first commit)

Fixed from its findings: the 1 s tick loop could stay stopped after a sync restart (its flag is per account, the loop
per sync) and could miss a wake-up while stopping; two reconciles could land out of order and leave a stale footer
(now the phases, the root ids and the writes are all read in one Postbox transaction, compared with what the root
carries); a late echo of an older post could replace the newer turn; a send queued offline or resent after a relaunch
could open the thread minutes after the tap (now only a Local message under 5 s old); "replying…" / "No reply yet"
showed for flat bots and bots that never answer; a progress flush after the answer brought "working" back; a slash
command left the previous turn live.

A second review (merge after fixes) led to: the first-reply open only within 90 s of this device's send, never for
another device's (coordinator's decision); the person's reply in a thread makes that thread the turn; "flat" learned
only when a turn ends flat (`AgentTurns.settle`); "working" in the chat list for bots on iOS too; the open refused
while a menu, sheet, alert or a navigation transition is on screen; the turns resume on every (re)connect. Android
also re-checks the screen when its thread-open round trip returns.

## Implementation (iOS)

| Piece | Where |
|---|---|
| Progress / transcript / answer classifier (port of `is_status_post`) | `MattermostSyncCore/Sources/MattermostSyncCore/Agents/AgentProgressText.swift` |
| Turns: learned styles, open decisions, phases, typing attribution (pure, tested) | `MattermostSyncCore/Sources/MattermostSyncCore/Agents/AgentTurns.swift`, `Tests/.../AgentTurnsTests.swift` |
| Wiring: bot DM detection, style inference and persistence, typing mirror, the 1 s reconcile that writes the footer state, events for the chat screens | `MattermostSync/Sources/Sync/AgentThreadFollow.swift`; hooks in `EventApplier` (posted, edited, deleted, typing) and `PostSender` (Send → confirmation time) |
| Footer state on the root | TelegramCore `Mattermost/RelayAgentTurnAttribute.swift` (registered in `AccountManager`), `Account.mattermostRemoveRemoteInputActivity` |
| Opening the thread, the flat-answer toast, VoiceOver | TelegramUI `RelayThreadFollow.swift`; `ChatController` (a disposable, `viewDidAppear`, `deinit`: three lines) |
| "Vitalik is replying…" / "No reply yet" on the replies button | `ChatMessageCommentFooterContentNode`, `hasCommentButton` (`ChatMessageItem`) |
| "working" / "Vitalik is working" | `ChatTitleComponent` |
| Strings | `Relay.Agent.*` in `Telegram/Telegram-iOS/Relay.strings` |
| Smoke | `tools/relay_thread_follow_smoke.py` (also `tools/relay-agent-browser-smoke.py --thread-follow`) |

`ChatControllerNode.swift` is untouched (the `relay/no-premium` branch edits it).

## Tests

`swift test --filter 'AgentTurnsTests|AgentProgressTextTests'` in `submodules/MattermostSyncCore` (Hermes
progress lines, answers that merely start with an emoji, transcript echoes; open after Send, slow/media/other-device
sends, first contact, flat bots, thread evidence winning back, slash commands ending the turn, late echoes, the echo
before the confirmation, typing mirroring and its wind-down, interim answers, progress edits and the flush after the
answer, silence, connection loss, older roots, deleted roots, the footer per style). 21 tests.

## Verification

On mmdev with carol (simulator) and bob (Android emulator), CRT on for both (server `default_on`, no override).
The thread case uses the scripted `tgw-smoke` bot (Hermes on the wire, no model); the flat case uses it and the real
dev bot `relaybrowser`, which answers flat (no profile change, no gateway restart).

```sh
# preflight (read-only)
tools/relay_thread_follow_smoke.py --preflight --bot-token-file <tgw-smoke token> --person carol
# iOS: install over the existing Relay (data kept), then the five cases with screenshots
../install-threadfollow-sim.sh <carol's simulator>
tools/relay-agent-browser-smoke.py --thread-follow --udid <carol's simulator> --axe <AXe> \
    --bot-token-file <tgw-smoke token> --person carol --out <dir>
# Android: adb install -r <APK> (data kept), then the bot alone while bob sends from the app
tools/relay_thread_follow_smoke.py --serve thread --bot-token-file <tgw-smoke token> --person bob --serve-for 600
```

**Results (2026-12-04).** Screenshots are kept with the build outputs, outside the repository (`threadfollow-shots/`
in the Relay build store: `ios-run2/` for carol on the iPhone simulator, `android/` for bob on the Android
emulator); the file names below refer to them.

| Case | iOS (carol) | Android (bob) |
|---|---|---|
| flat: the scripted bot answers in the DM | stays in the DM, title "working", answer flat, no footer (3/3) | same (`a12`, `a13`) |
| first: the bot's first thread reply | opens 4.6 s after Send, on the progress post (2/2) | opens on the first reply, keyboard kept (`a02`–`a04`) |
| known: open after Send | opens 1.6 s after Send (the check polls; the app logs the open within ms of the confirmation), before the bot's first post; "Widget Smoke is working"; the indicator clears with the answer (3/3, `05`–`07`) | opens 3 ms after the confirmation (`a06`, `a07`) |
| away: back to the DM mid-turn | "Widget Smoke is replying…" with a spinner, then "2 Replies"; no second open (3/3, `08`, `09`) | same (`a08`, `a09`) |
| flatanswer: thread open, the bot answers in the DM | "Widget Smoke replied in the chat" (2/2, `10`) | the same bulletin with Show (`a11`) |
| real dev bot `relaybrowser` (flat), "reply with the single word ok" | stays in the DM, title "working", answer "ok" flat, no footer (`11`, `12`) | not run (the flat path is the scripted bot's) |

Found and fixed during the run: a thread opened with no reply yet showed Telegram's "No replies yet" under the post
while the title said the bot was working (iOS: left out while the bot works; Android: "Widget Smoke is working on a
reply…"); the DM title kept "working" up to 8 s after the answer (iOS: the answer ends it; Android's Telegram code
already drops a user's typing with their message: `13`, `14`). The first iOS run failed on the harness (the keyboard
capitalizes "tf" and splits "flatanswer", so the person's post wasn't found and the scripted bot posted flat), not on
the app.

**Re-check after the second review (2026-12-04).** iOS smoke, all five cases in one run: 13/13 (`ios-run3/`): the
known-bot open 0.6 s after Send, the first-reply open 4.3 s after it, the flat case waiting for "flat" to settle.
Android, the open delayed 3 s by the debug hook (`thread-open-delay`, then turned off): the control send opens after
the delay; typing during it, opening the attach sheet, or going back each leave the person where they are, silently
("not shown (the person moved on during the round trip)" in the log) (`android-m1/`).

## Proposed Hermes change (not made: Hermes is read-only here)

Typing in the thread would make the client's mirroring unnecessary and show Mattermost's own clients the bot typing
in the thread. Two small changes in `plugins/platforms/mattermost/adapter.py`:

```python
def status_metadata_for_turn(self, chat_id, anchor, metadata):
    # helpers.typing_metadata_for_turn hook: in thread mode a turn's typing belongs to the thread it answers in.
    if self._reply_mode != "thread" or not anchor:
        return metadata
    merged = dict(metadata or {})
    merged.setdefault("thread_id", anchor)
    return merged

async def send_typing(self, chat_id, metadata=None):
    body = {"channel_id": chat_id}
    root = isinstance(metadata, dict) and (metadata.get("thread_id") or metadata.get("root_id"))
    if self._reply_mode == "thread" and root:
        body["parent_id"] = await self._resolve_root_id(str(root))  # worth caching per turn: typing ticks every 2 s
    await self._api_post(f"users/{self._bot_user_id}/typing", body)
```

`POST /users/{id}/typing` takes `parent_id` (Mattermost API v4). A prop on the progress post
(`props.hermes_progress: true`) would replace the emoji-line heuristic and allow a compact rendering.

## Owner decisions

Settled (2026-12-04, through the coordinator):

- "working" for every bot's typing (chat list and DM title too), as implemented.
- Auto-open without a setting.
- No Hermes change now; the proposal above stays for later.
- Thread mode stays in Hermes: the owner wants threads.
- The dev bot (`relaybrowser`) keeps its flat replies: no profile change, no gateway restart. The thread case is
  verified with the scripted `tgw-smoke` bot, the flat case with both.

Open:

- **Progress-post pushes.** The progress post is a reply in the thread: it can push "📖 client_browser_page_text…"
  before the answer pushes again. Left as is until the owner decides (accept, filter in the notification extension,
  or mark it in Hermes).
