# Mattermost: the first reply in a DM thread starts a session with no history

Hermes `3e33ec2a9d` (2026-11-26). Patch: `mattermost-dm-thread-sessions.patch` (against
`plugins/platforms/mattermost/adapter.py` at that commit). Tests: `test_mattermost_thread_sessions.py`.

## Symptom

With `MATTERMOST_REPLY_MODE=thread`, a person sends the bot a top-level DM ("find me a handyman for X on site Y"). The
bot answers inside a new thread under that post. The person replies in that thread ("ok, log me in and copy my last
order"), and the bot answers as if it had never heard of X or Y: it asks which site they mean, or guesses one from
unrelated context. In the logs the reply's turn runs in a brand-new session with `history=0`.

It looks like a race ("the first message in a thread while the agent is busy"), but it isn't one. No interrupt,
queue or redirect is involved, and it happens just the same when the bot is idle.

## Cause

`MattermostAdapter._handle_ws_event` (adapter.py ~602-605 at HEAD):

```python
thread_id = post.get("root_id") or None
if not thread_id and self._reply_mode == "thread" and not is_dm and post_id:
    thread_id = post_id
```

- In a DM, a top-level post gets `thread_id=None`. Its session key is `agent:main:mattermost:dm:<channel>`, the DM's
  long-lived session.
- `_post_message` in thread mode (adapter.py ~212-217) still turns `reply_to` into `root_id`. So the answer opens a thread
  under the post.
- The person's reply has `root_id=<post>`. So `thread_id=<post>`, and `build_session_key` (gateway/session.py:722)
  gives `agent:main:mattermost:dm:<channel>:<post>`. No session with that key exists yet, so a new, empty one starts.
  It has neither the root post nor the bot's answer, which live in the DM session.
- Unlike Slack (`_hydrate_thread_context`, slack/adapter.py ~4392), the Mattermost adapter never backfills a thread.
  It doesn't set `MessageEvent.channel_context` or `reply_to_text`. So nothing brings that context back.

With flat replies (`reply_mode=off`), the same thing happens whenever a person replies in a thread themselves.

Side effect: the gateway's transcript echo for a top-level voice post goes to the DM root (no `root_id`), while the
answer goes into the thread.

## Evidence (production, 2026-12-03, times UTC)

| time | post / event | session |
|---|---|---|
| 17:32:13 | person: top-level voice post (root, no `root_id`) | `...:dm:<chan>`, the DM session started in Aug, `history=305` |
| 17:32:17 | bot: transcript echo, at the DM root | |
| 17:32:30 | bot: answer, `root_id=<root>` (thread opened) | |
| 17:33:56 | person: reply, `root_id=<root>` | **new** `...:dm:<chan>:<root>`, created 17:33:57, `history=0` |
| 17:34:07 | bot: asks which site, guessing the wrong one | same new session |

There was no interrupt, queued message or redirect in the logs between 17:30 and 17:40. All 7 DM threads in this
chat that day started like this (11 of the last 14 threads): the root post is in the DM session, and the thread
session's first message is the first reply.

## Repro (idle bot, any reply mode)

1. Send the bot a top-level DM: `Remember the code word PELICAN-1. Reply OK.` The bot answers `OK`.
2. Reply in that post's thread: `What code word did I give you?` The bot answers `NONE`. The log shows
   `conversation turn: session=<new> ... history=0`, and the session key ends in `:<root post id>`.

This reproduced twice on a dev server (flat mode). In the second run, the reply came while the bot was mid-turn on
the root post.

## Fix (the patch)

1. **Thread mode in DMs:** a top-level DM post is its own thread root, like a channel post (drop `and not is_dm`). The
   root post, the answer and every reply then share `...:dm:<chan>:<root>`. Trade-off: in thread mode each top-level DM
   starts a new conversation, not a continuation of one long DM session. That matches what the person sees, since the
   answer is in its own thread. Flat mode is unchanged.
2. **Thread backfill:** when a post has a `root_id` and the session store has no live entry for its key
   (`_thread_has_session`, the same check as Slack's `_has_active_session_for_thread`), the adapter reads
   `GET posts/{root}/thread`. It puts the earlier posts in `MessageEvent.channel_context`, which
   `run_inbound._prefix_inbound_sender_context` already prepends to the turn. The format is Slack's header,
   `[assistant]` for the bot's own posts and `[unverified]` for senders outside the allowlist; the trigger post is
   excluded. This covers flat mode, threads under older posts, and DMs keyed before part 1. It costs one request, and
   only on a thread's first turn. Commands (`/…`) skip it.

A smaller alternative to part 1 is to accept `dm_threads: shared` (gateway/session_dm_threads.py, which today applies
to Telegram only) for Mattermost. That would key DM thread replies on the DM session, so a deployment could choose it.

Tests: the unpatched adapter fails the first two tests (`FFPPP`); the patched one passes all five (`PPPPP`).
