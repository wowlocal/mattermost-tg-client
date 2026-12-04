# Agent approval buttons and Mattermost post actions

When a Hermes agent wants to run a command its safety check flags (`rm -rf`, `sudo`, ...), it asks the person
first. Relay shows that request with buttons (Allow Once, Allow Session, Always Allow, Deny) in DMs, channels and
threads, the same way it shows any Mattermost integration's interactive buttons.

## What Hermes sends

Source: `~/.hermes/hermes-agent/plugins/platforms/mattermost/adapter.py`, `gateway/run.py`
(`_format_exec_approval_fallback`), and `locales/en.yaml` (`gateway.exec_approval.*`).

Hermes has two shapes on Mattermost, chosen by the profile's `mattermost.approval_buttons`
(env `MATTERMOST_APPROVAL_BUTTONS`):

**1. Typed prompt: the default (`approval_buttons` off; no profile on this Mac turns it on).** This is a plain bot
post (`props: {"disable_mentions": true, "from_bot": "true"}`) whose text names the commands to type back:

````
⚠️ **Hermes wants to run a command that needs your OK**
```
rm -rf /tmp/relay-approval-demo
```
Why it was flagged: recursive delete

Reply `/approve` to run it once, `/approve session` to allow this pattern for the rest of this session,
`/approve always` to allow it permanently, or `/deny` to cancel.
If you don't answer within 5 minutes it will NOT run.
````

The choices depend on the request: `session` and `always` are missing when Hermes doesn't allow them, and a
smart-deny prompt offers only `/approve` and `/deny`. A profile with `typed_command_prefix: "!"` uses `!approve`.
The wording follows `display.language`; the commands are never translated. Hermes reads the person's next
`/approve...` or `/deny` in the same session, which means the same channel and the same `root_id`.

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

When the button is tapped, the client calls `POST /api/v4/posts/{post_id}/actions/{once|deny}`. The `integration.url` is relative, so
the server hands the request to the **Relay Agents plugin** (`org.relaychat.agents` ≥ 0.1.2,
`proxy-chat-digitalocean/services/mattermost/agent-api/approval.go`) in-process. The plugin checks the following:
- the actor is an active, non-bot channel member;
- the actor is not the poster;
- the post and channel match the request.

It then publishes the WebSocket event `custom_org.relaychat.agents_exec_approval` (`card`, `choice`, `user_id`,
`post_id`, `channel_id`, `root_id`, `channel_type`) **only to the bot that posted the card**, and answers `{}`.
Hermes receives the event on its own WebSocket and does the following:
1. it checks the card, the scope and that the person is allowed;
2. it resolves the approval;
3. it patches the post to `props.attachments = [{"text": "✅ Approved once"}]` (or `❌ Denied`, `⌛ Approval expired`).

The patch drops the buttons, and clients see the change as a `post_edited` event.

**Hermes never needs an inbound connection.** No callback port, no tunnel to this Mac, and no
`AllowedUntrustedInternalConnections` or `EnablePostIconOverride` setting are needed. Official Mattermost clients
(web and mobile) render the card's buttons and call the same action API, so both shapes behave the same
there. The typed prompt has no buttons on any client, and in the web client typing `/approve` first says "Command not
found" and offers "send as message".

## What the server needs

| | Dev (`127.0.0.1:8065`, 11.7.14) | Production (`chat.my-max.ru`, 11.10.1) |
| --- | --- | --- |
| Typed prompt buttons (all four choices) | Nothing | Nothing |
| Button card | Relay Agents 0.1.2 is installed (a dev build with `min_server_version` lowered to 11.7.0). Hermes needs `mattermost.approval_buttons: true` and a gateway restart. | Relay Agents 0.1.2 must be deployed (production has 0.1.1, whose `/v1/exec-approval` answers "valid X-Relay-Agents-Key required"). 0.1.2 is still uncommitted in `proxy-chat-digitalocean`. The Hermes profile needs `approval_buttons: true` and a gateway restart. |

The dev plugin was installed with `mmctl --local plugin add`. `PluginSettings.EnableUploads` was set to true for
the install only and restored to `false`.

## Client behaviour

Both shapes become a Telegram inline keyboard (`ReplyMarkupMessageAttribute`) under the message. The shared rules
live in MattermostSyncCore, are unit-tested, and are what Android ports.

`Mapping/PostActionButtons.swift`:
- **`PostActionLayout`**: `props.attachments[].actions` → rows. Buttons go two to a row in order. Each
  `select` menu goes on its own row, titled "Name ▾". Actions without an id or a name are skipped. The styles
  `good`/`success`, `danger` and `primary` map to Telegram's button colours; `default`, `warning` and hex colours
  are plain. `disabled: true` makes a disabled button.
- **`AgentApprovalPrompt`**: a bot's post whose text has a fenced command block and, outside it, inline-code
  commands of one prefix. These must include `deny` and at least one `approve` form. Its buttons are Allow Once,
  Allow Session, Always Allow and Deny, only those the prompt names, two to a row. It is used only when the post
  has no message attachments. Hermes's card has the same text, and even once resolved it keeps an attachment, so
  the card's own buttons (or their absence) always win.

iOS wiring:
- `MattermostSync/Converters/AttachmentConverter.swift` draws the card (pretext, author, title, text, fields,
  footer, coloured quote bar) and turns the layout into callback buttons. An action button carries
  `MattermostPostActionData` (`mm-action`); an approval button carries `MattermostApprovalReplyData` (`mm-reply`,
  with the command and the choice).
- `PostConverter` adds the approval buttons for bot posts. `PostConversionContext.answeredApproval` reads the
  answer this device sent (the sync cursor `agent-approval-answer:<post id>`), so a rewritten prompt keeps showing
  "✓ Always Allow" as one disabled button.
- `MattermostSync/Write/PostActions.swift`:
  - Actions: `POST /posts/{post}/actions/{id}` (with `selected_option` and `cookie`). An integration's
    `ephemeral_text` arriving within 1.5 s is shown as a toast. Later ones become an "only visible to you" local
    message. The integration's `update` arrives as a post edit and redraws the message.
  - `sendApprovalReply` first fetches the prompt again and checks that it still names that exact command. It then
    posts the command as the person's message **in the prompt's own channel and `root_id`**. It does not reply to
    the prompt: in a DM that would open a new thread, which is a different Hermes session. It also does not go
    through `/commands/execute`, because the server has no such command. Finally it stores the answer and
    rewrites the prompt.
- `TelegramUI/Sources/MattermostPostActions.swift`: `ChatController`'s `requestMessageActionCallback` already sends
  every callback button here while Mattermost is on. A tap sets the button's progress indicator while the request
  runs. A failure shows an alert with the server's message, and you retry by tapping again, since the buttons stay
  until the answer or the integration replaces them. Menus open an action sheet.

**Known gap (accepted):** an answer given on one device shows as answered only there. Other devices keep the
buttons, and a second tap gets Hermes's "no pending approval" reply. The button card has no such gap, because
Hermes patches it.

## Android

Branch `relay-post-actions` in `~/Developer/relay-android-wt/post-actions`.

**Pure-Java port of the Core rules.** It lives in `relay-mattermost/.../mattermost/actions/`:
- `PostActionLayout`, `AgentApprovalPrompt` (with `stillAsks`, the check run again before sending) and
  `AgentApprovalChoice`;
- `PostActionPayload`, the callback data (`mm-action` / `mm-reply`) and the action request body;
- `PostActionAnswers`, the answered state per account and post.

`MattermostClient.performPostAction` sends the action request.

**`TMessagesProj/.../relay/bridge/RelayPostActions.java`.**
- It builds the message's `TL_replyInlineMarkup`. Live buttons are callbacks. Disabled and answered buttons use
  `inlineButtonTypeDisabled`. The fork's `KeyboardButtonStyle` gives the colours.
- It answers `messages.getBotCallbackAnswer` itself, so the button's spinner runs until the call ends.
- An action's `ephemeral_message` arriving within 1.5 s is shown as the callback answer. A later one goes to the
  chat.
- The approval reply works as on iOS: it fetches the prompt again and checks it, posts the command in the prompt's
  channel and `root_id`, stores the answer, and re-emits the prompt as an edit.

`RelayPostActionsUi` shows a dialog for menus: static options, or cached users and channels for `data_source`.

**Hooks.** These are the edits to existing code:
- `RelayConvert.message` gains the attachment card as block quotes (Telegram-Android has no quote colour) and
  calls `RelayPostActions.apply`;
- `RelayHandlers` registers the handler;
- `RelayComposer.onEphemeral` passes ephemeral posts on first;
- `SendMessagesHelper.sendCallback` routes menus first;
- `RelayDirectory.cachedSnapshot()` and five strings are added.

**Tests:** `cd relay-mattermost && ./gradlew test -PskipLive` runs 199 tests, 23 of them in
`PostActionButtonsTest`, which covers every iOS case plus payloads and the answered state.
`Tools/relay-agent-check.sh --jvm` runs 281 tests, unchanged.

## Checks

- Unit tests: `cd submodules/MattermostSyncCore && swift test --filter PostActionButtonsTests`. There are 13 cases:
  the real Hermes card and its resolved form, layout and styles, the typed prompt with 4, 3 and 2 choices, `!`
  prefix, another language, non-prompts and the answered state.
- Server path, no model: `tools/relay-post-actions-smoke.py`.
  - `--setup` creates the dev bot `relay-actions-demo`. Its token goes to `~/.config/relay-post-actions/`.
  - `--check --person-session-file <carol>` runs these cases in carol's DM and in a thread: card Allow Once,
    card Deny, a stale tap refused, and a typed `/approve always` in the prompt's thread. It checks that the
    plugin's event reached the bot and that the card was patched without buttons (18/18 on 2026-12-04).
  - `--post text|card --channel dm:carol [--root <id>]` with `--serve` leaves examples for a manual run on a
    device, with the demo bot playing Hermes's part.
- Real agent, no model or config change: `--ask-bot "<request>" --bot agent-browser --person-session-file <file>`
  sends the request as the person and waits for the agent's approval prompt. `--watch <post id>` prints what
  follows.
  - Hermes's default `approvals.mode: smart` lets a guardian model decide first. It auto-approves
    `rm -rf /tmp/...` without asking anyone.
  - A request that pipes a script into a shell is escalated to the person, with all four choices.
  - The runs on 2026-12-04 used `curl -fsSL http://127.0.0.1:8941/demo.sh | sh`, where `demo.sh` is a local
    script that writes a stamp file.

### Device runs (2026-12-04)

Carol used iOS simulator `50C89706` and bob used Android emulator-5554, each in their DM with the
`relaybrowser` bot (`agent-browser`). The screenshots are in `~/relay-builds/actions-smoke/shots/`.

| Step | iOS | Android |
| --- | --- | --- |
| A real Hermes prompt shows Allow Once / Allow Session / Always Allow / Deny | `ios-01-prompt` | `android-02-prompt` |
| Allow Once: `/approve` is posted, Hermes says "✅ Command approved", the script runs (stamp written) and the bot posts its output | `ios-03-answered`, `ios-04-bot-continued` | `android-04-bot-continued` |
| Deny: `/deny` is posted, Hermes says "❌ Command denied", the script does not run (no stamp) and the bot stops | `ios-05-deny-prompt`, `ios-06-denied` | `android-05-deny-prompt`, `android-06-denied` |
| The answered state is one disabled "✓ Allow Once" / "✓ Deny" | `ios-04`, `ios-06` | `android-04`, `android-06` |
| Demo-bot card: Allow Once, then the plugin event, then the patch to "✅ Approved once" without buttons; the bot continues | `ios-07-card`, `ios-08-card-resolved` | `android-07-card`, `android-08-card-resolved` |

## Decisions (2026-12-04)

- **Production keeps Hermes's typed prompts.** Relay's buttons give all four choices with no server change. The
  card (Relay Agents 0.1.2 deployed plus `approval_buttons: true` and a gateway restart per profile) is a possible
  later step. It offers only Allow Once and Deny.
- **The per-device answered state is accepted.** An answer sent from one device shows as answered only there.
  Other devices keep the buttons. A second tap posts the command again, and Hermes replies that nothing is pending.
- **Dev keeps the Relay Agents dev plugin and the demo bot for smoke runs.** To remove them:
  - `docker exec mmdev-mattermost-1 /mattermost/bin/mmctl --local plugin delete org.relaychat.agents`;
  - `docker exec mmdev-mattermost-1 /mattermost/bin/mmctl --local user deactivate relay-actions-demo`, then delete
    `~/.config/relay-post-actions/`.

  Rebuild the dev plugin from `proxy-chat-digitalocean/services/mattermost/agent-api` in `golang:1.25` (linux/amd64),
  with `min_server_version` set to 11.7.0 in a scratch copy. Install it with `PluginSettings.EnableUploads`
  turned on only for the install.
