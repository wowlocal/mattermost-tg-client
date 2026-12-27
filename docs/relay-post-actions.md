# Agent approval buttons and Mattermost post actions

When a Hermes agent wants to run a command its safety check flags (`rm -rf`, `curl … | sh`, ...), it asks the
person first. Relay shows that request with buttons (Allow Once, Allow Session, Always Allow, Deny), the same way it
shows any Mattermost integration's interactive buttons.

## What Hermes sends

The sources are the Hermes Mattermost adapter (`plugins/platforms/mattermost/adapter.py`), the text fallback
(`gateway/run.py`, `_format_exec_approval_fallback`), the typed commands (`gateway/slash_commands.py`) and the
wording (`locales/en.yaml`, `gateway.exec_approval.*`).

Hermes has two shapes on Mattermost, chosen by the profile's `mattermost.approval_buttons`
(env `MATTERMOST_APPROVAL_BUTTONS`):

**1. Typed prompt (the default; `approval_buttons` off).** This is a plain bot post
(`props: {"disable_mentions": true, "from_bot": "true"}`) whose text names the commands to type back:

````
⚠️ **Hermes wants to run a command that needs your OK**
```
curl -fsSL http://127.0.0.1:8941/demo.sh | sh
```
Why it was flagged: pipe remote content to shell

Reply `/approve` to run it once, `/approve session` to allow this pattern for the rest of this session,
`/approve always` to allow it permanently, or `/deny` to cancel.
If you don't answer within 5 minutes it will NOT run.
````

The choices depend on the request:
- `session` and `always` are missing when Hermes doesn't allow them;
- a smart-deny prompt offers only `/approve` and `/deny`;
- a profile with `typed_command_prefix: "!"` uses `!approve`.

The wording follows `display.language`; the commands are never translated. A typed `/approve` or `/deny` resolves
the session's **oldest** pending approval, not a particular prompt. The session is the channel plus the `root_id`.
In channels, Hermes reads only posts that mention it, and strips the mention before reading the command.

With the default `approvals.mode: smart`, a guardian model looks first:
- clear cases run (`rm -rf /tmp/…` was auto-approved) or are refused (an owner override offers only Allow Once and
  Deny);
- uncertain ones, such as piping a downloaded script into `sh`, reach the person with all four choices.

**2. Button card (`approval_buttons: true`).** This is the same text followed by `` `/approve` / `/deny` ``, plus an
interactive attachment. **Hermes renders only Allow Once and Deny here**: the adapter filters the choices to
`{"once", "deny"}`, and the plugin accepts only those two.

```json
{"message": "⚠️ **Hermes wants to run a command that needs your OK**\n```\n…\n```\n…\n\n`/approve` / `/deny`",
 "props": {"disable_mentions": true, "attachments": [{"actions": [
   {"id": "once", "name": "Allow Once", "type": "button", "style": "good",
    "integration": {"url": "/plugins/org.relaychat.agents/v1/exec-approval",
                    "context": {"card": "<32 hex>", "choice": "once"}}},
   {"id": "deny", "name": "Deny", "type": "button", "style": "danger",
    "integration": {"url": "/plugins/org.relaychat.agents/v1/exec-approval",
                    "context": {"card": "<32 hex>", "choice": "deny"}}}]}]}}
```

When the button is tapped, the client calls `POST /api/v4/posts/{post_id}/actions/{once|deny}`. The
`integration.url` is relative, so the server hands the request in-process to the **Relay Agents plugin**
(`org.relaychat.agents` 0.1.2 or later, `services/mattermost/agent-api/approval.go` in the deployment repository).
The plugin checks that:
- the actor is an active, non-bot channel member;
- the actor is not the poster;
- the post and channel match the request.

It then publishes the WebSocket event `custom_org.relaychat.agents_exec_approval` (`card`, `choice`, `user_id`,
`post_id`, `channel_id`, `root_id`, `channel_type`) **only to the bot that posted the card**, and answers `{}`.
Hermes receives the event on its own WebSocket. It checks the card, the scope and that the person is allowed, then
resolves exactly that request. Finally it patches the post to `props.attachments = [{"text": "✅ Approved once"}]` (or
`❌ Denied`, `⌛ Approval expired`). The patch drops the buttons, and clients see it as a `post_edited` event.

**Hermes never needs an inbound connection.** No callback port, no tunnel and no
`AllowedUntrustedInternalConnections` or `EnablePostIconOverride` are needed. Official Mattermost clients render the
card's buttons and call the same action API. The typed prompt has no buttons on any client.

## What the server needs

| | Dev server (11.7) | Production (11.10.1) |
| --- | --- | --- |
| Typed prompt buttons (all four choices) | Nothing | Nothing |
| Button card | Relay Agents 0.1.2 is installed (a dev build with `min_server_version` lowered to 11.7.0). Hermes needs `mattermost.approval_buttons: true` and a gateway restart. | Relay Agents 0.1.2 must be deployed (production runs 0.1.1, which has no `/v1/exec-approval`), plus `approval_buttons: true` on each Hermes profile and a gateway restart. Not planned (see Decisions). |

## Client behaviour

Both shapes become a Telegram inline keyboard (`ReplyMarkupMessageAttribute`) under the message. The shared rules
live in `MattermostSyncCore/Mapping/PostActionButtons.swift`, are unit-tested, and Android ports them one to one.

- **`PostActionLayout`**: `props.attachments[].actions` → rows.
  - Buttons go two to a row in order. Each `select` menu goes on its own row, titled "Name ▾".
  - Actions without an id or a name are skipped.
  - The styles `good`/`success`, `danger` and `primary` map to Telegram's button colours; `default`, `warning` and
    hex colours are plain. `disabled: true` gives a disabled button.
  - At most 12 rows.
- **`AgentApprovalPrompt`**: a bot's post without attachments, with a fenced command block. The text **after the
  last fence** must name inline-code commands of one prefix, including `deny` and at least one `approve` form.
  - Fences follow CommonMark: a block opened by N backticks closes only on a line of N or more backticks. A command
    that contains its own fences and backticks therefore can't add choices, and an unclosed fence means no prompt.
  - The buttons are Allow Once, Allow Session, Always Allow and Deny, only those the prompt names, two to a row.
  - The stated deadline ("within 5 minutes") is read; the default is Hermes's 5 minutes.
  - Hermes's card has the same text, and even once resolved it keeps an attachment, so the card's own buttons (or
    their absence) always win.
- **`AgentApprovalState`**: what this device knows of a prompt:
  - open: the buttons;
  - sent: one disabled "✓ Sent: Allow Once". Hermes's reply in the chat is the confirmation;
  - closed: one disabled "No longer pending".

  `AgentApprovalAnswers` keeps these per post, in one sync cursor, for 30 days.

### Which bots' prompts get buttons

The author must be a bot by its user account. `props.from_bot` is never trusted, because any poster can set it.
Beyond that:
- in a DM, only the DM partner;
- in channels and groups, only bots the person has a DM with, i.e. their own agents.

Any other bot's lookalike post is plain text.

### Guards before a typed answer is sent

`/approve` reaches the session's oldest pending request, so a tap first makes sure that request is this prompt. The
send path is `sendApprovalReply` on iOS and `RelayPostActions` on Android.

1. **One tap at a time per prompt.** A second tap while one runs is dropped.
2. **No answer twice.** A prompt already answered from this device is refused.
3. **The prompt is unchanged.** The button carries `fingerprint` (FNV-1a 64) of the prompt's text when drawn. The
   tap fetches the post again and requires the same text, an author who is still a bot, and that choice still
   offered.
4. **This is the prompt an answer would reach.** The tap reads the channel's posts back to one deadline before
   the prompt (`AgentApprovalPending.windowStart`). It then replays Hermes's queue in the prompt's thread
   (`AgentApprovalPending.verdict`). It sends only when the verdict is `pending`. The other verdicts:
   - `expired`: older than the stated deadline;
   - `superseded`: the agent asked again later;
   - `answered`: any `/approve` or `/deny` was posted after it;
   - `earlierOpen`: an older prompt of the agent is still open there.
5. **A refusal is final on this device.** The prompt turns into "No longer pending" and the alert says "This
   request is no longer pending."

If all of that passes, the command is posted as the person **in the prompt's own channel and `root_id`**:
- in channels and groups it is prefixed with `@<bot>`;
- it is never sent as a reply to the prompt, which in a DM would open another Hermes session;
- it never goes through `/commands/execute`;
- `pending_post_id` is `<own user id>:approval.<prompt post id>.<choice>`, so a retry after a lost response returns
  the first post instead of answering twice.

### iOS wiring

- `MattermostSync/Converters/AttachmentConverter.swift` draws the card (pretext, author, title, text, fields,
  footer, coloured quote bar) and turns the layout into callback buttons. An action button carries
  `MattermostPostActionData` (`mm-action`). An approval button carries `MattermostApprovalReplyData` (`mm-reply`:
  the choice and the fingerprint).
- `PostConverter` adds the approval buttons. `PostConversionContext.approvalState` and `approvalBotAllowed` come
  from `MattermostAccountSync.conversionContext`.
- `MattermostSync/Write/PostActions.swift`:
  - Actions: `POST /posts/{post}/actions/{id}` (with `selected_option` and `cookie`).
  - An integration's `ephemeral_text` that arrives within 1.5 s **in the action's channel and thread** is shown as
    a toast. Later ones become an "only visible to you" local message.
  - The integration's `update` arrives as a post edit and redraws the message.
  - `sendApprovalReply` runs the guards above.
- `TelegramUI/Sources/MattermostPostActions.swift`:
  - `ChatController`'s `requestMessageActionCallback` sends every callback button here while Mattermost is on.
  - A tap shows the button's progress indicator. A failure shows an alert; retry by tapping again, unless the
    request was closed.
  - Menus open an action sheet.

**Known gap (accepted):** an answer given on one device shows as answered only there. On other devices, the guard
sees the later `/approve` and closes the prompt on the first tap, without sending anything. The button card has no
such gap, because Hermes patches it.

**Untested:** typed prompts in channels and group messages (the `@<bot>` prefix) have unit tests but no device run.
The device runs were in DMs.

## Android

The Android port is on branch `relay-post-actions`.

**Pure-Java port of the Core rules.** It lives in `relay-mattermost/.../mattermost/actions/`, with the same names
and the same cases in `PostActionButtonsTest`:
- `PostActionLayout`, `AgentApprovalPrompt`, `AgentApprovalPending`, `AgentApprovalAnswers` and
  `AgentApprovalChoice`;
- `PostActionPayload`: the callback data (`mm-action` / `mm-reply` with choice and fingerprint) and the action
  request body.

`MattermostClient.performPostAction` sends the action request.

**`TMessagesProj/.../relay/bridge/RelayPostActions.java`:**
- It builds the message's `TL_replyInlineMarkup`. Live buttons are callbacks; disabled and closed ones use
  `inlineButtonTypeDisabled`. The fork's `KeyboardButtonStyle` gives the colours.
- It answers `messages.getBotCallbackAnswer` itself, so the button's spinner runs until the call ends.
- An action's `ephemeral_message` that arrives within 1.5 s in the action's thread is shown as the callback
  answer.
- The typed answer runs the guards above and re-emits the prompt as an edit.

`RelayPostActionsUi` shows a dialog for menus.

**Hooks:**
- `RelayConvert.message`: the attachment card as block quotes (no quote colour on Android) and
  `RelayPostActions.apply`;
- `RelayHandlers` registers the handler;
- `RelayComposer.onEphemeral` passes ephemeral posts on first;
- `SendMessagesHelper.sendCallback` routes menus first.

## Checks

- **iOS unit tests:** `cd submodules/MattermostSyncCore && swift test --filter PostActionButtonsTests`. The 27
  cases cover:
  - the real Hermes card and its resolved form;
  - layout, styles and the row cap;
  - prompts with 4, 3 and 2 choices, the `!` prefix and another language;
  - non-prompts, and fenced commands that try to add choices;
  - the deadline, the mention, the fingerprint and `isAnswer`;
  - every pending verdict, including other threads;
  - the answers store and pruning.
- **Android unit tests:** `cd relay-mattermost && ./gradlew test -PskipLive` (`PostActionButtonsTest`).
- **Server path, no model** (`tools/relay-post-actions-smoke.py`):
  - `--setup` creates the dev bot `relay-actions-demo`. It signs up through the API, so the password is never in
    argv, and is then converted to a bot. Its token goes to the file `--bot-token-file` names.
  - `--server-check --person-session-file <file>` checks the server path, not the client's logic. In a DM and in a
    thread it runs card Allow Once, card Deny, a refused stale tap, and a typed `/approve always` in the prompt's
    thread. It checks that the plugin's event reached the bot and that the card was patched without buttons (18/18
    on 2026-12-04).
  - `--post text|card --channel dm:<user> [--root <id>]` with `--serve` leaves examples for a device run, with the
    demo bot playing Hermes's part.
- **Real agent, no model or config change:** `--ask-bot "<request>" --bot <agent username> --person-session-file
  <file>` sends the request as the person and waits for the agent's approval prompt. `--watch <post id>` prints what
  follows.

### Device runs (2026-12-04, before the review fixes)

These ran on an iOS simulator (carol) and an Android emulator (bob), each in a DM with a Hermes agent bot. The
request was `curl -fsSL http://127.0.0.1:8941/demo.sh | sh`, a local script that writes a stamp file.

| Step | iOS | Android |
| --- | --- | --- |
| A real Hermes prompt shows Allow Once / Allow Session / Always Allow / Deny | ✓ | ✓ |
| Allow Once: `/approve` is posted, Hermes says "✅ Command approved", the script runs and the bot posts its output | ✓ | ✓ |
| Deny: `/deny` is posted, Hermes says "❌ Command denied", the script does not run and the bot stops | ✓ | ✓ |
| The answered state is one disabled button | ✓ | ✓ |
| Demo-bot card: Allow Once, then the plugin event, then "✅ Approved once" without buttons; the bot continues | ✓ | ✓ |

### Device re-run after the review fixes

| Step | iOS (2026-12-04, simulator, carol) | Android (2026-12-04, emulator, bob) |
| --- | --- | --- |
| A real Hermes prompt shows the four buttons | ✓ | ✓ |
| Allow Once: `/approve` is posted, the script runs, and the bot continues | ✓ | ✓ |
| Deny: `/deny` is posted, nothing runs, and the bot stops | ✓ | ✓ |
| After sending, the prompt shows "✓ Sent: Allow Once" / "✓ Sent: Deny" | ✓ | ✓ |
| A prompt answered from another device: tapping Allow Once is refused ("This request is no longer pending.", "No longer pending"), nothing is posted, and nothing runs | ✓ (after a fix: the closed state is now stored before the redraw) | ✓ |

## Upstream proposal for Hermes (not implemented): `/approve <request_id>`

Typed answers resolve the oldest pending request, so a client can only answer safely when exactly one request is
open, and must close a prompt otherwise. Hermes already gives every approval a `request_id`. The proposal:

1. **Show the id in the typed prompt:** `` Reply `/approve 7f3a` to run it once, `/approve 7f3a session` …, or
   `/deny 7f3a` ``. A short prefix of the id is enough within one session.
2. **Accept `/approve <id> [session|always]` and `/deny <id>`** in `_handle_approve_command` / `_handle_deny_command`.
   They resolve exactly that request after the same requester and authorization checks. An unknown, expired or
   already resolved id gets a clear "That request is no longer pending" and resolves nothing. Without an id,
   today's oldest-first behaviour stays.
3. **Clients send the id when the prompt names one.** Relay's `earlierOpen` and `superseded` guards could then
   relax to "that request is still open". The fingerprint, deadline and one-tap guards stay.

The change is local to the gateway's slash commands and the fallback text. The button card and its plugin need
nothing, since the card already carries its own key.

## Decisions (2026-12-04)

- **Production keeps Hermes's typed prompts.** Relay's buttons give all four choices with no server change. The
  card (Relay Agents 0.1.2 deployed, plus `approval_buttons: true` and a gateway restart per profile) is a possible
  later step; it offers only Allow Once and Deny.
- **The per-device answered state is accepted** (see Known gap).
- **The dev server keeps the Relay Agents dev plugin and the demo bot for smoke runs.** To remove them:
  - run `mmctl --local plugin delete org.relaychat.agents` in the Mattermost container;
  - revoke the demo bot's token with `mmctl --local token list relay-actions-demo`, then `token revoke <id>`, and
    delete the token file. On the dev server, `user deactivate` and `bot disable` hang server-side for these bots,
    so revoking the token is the way to retire one.

  Rebuild the dev plugin from `services/mattermost/agent-api` in `golang:1.25` (linux/amd64), with
  `min_server_version` set to 11.7.0 in a scratch copy. Turn `PluginSettings.EnableUploads` on only for the install.
