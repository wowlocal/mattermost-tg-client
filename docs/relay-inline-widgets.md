# Relay inline widgets: templates the bot fills with data

Status: built (2026-12-05), branch `relay/inline-widgets` (from `relay/agent-browser`). Owner's request: "we also need
to add common inline widgets to agent so it can express itself while explaining changes visually when user asks in
chat. he can show what he means. build inline widgets alongside this redesign that would be in relay skills".

A bot explaining something visually should not write widget HTML each time. Telegram's own model loop does the same
(`~/prototypes/relay-3d/loom-study.md` §3): ready-made templates filled with data for the common shapes, a preview,
and a gate. Here the templates produce ordinary Telegram-format chat widgets (`docs/relay-telegram-widgets.md`), so
they render natively in Relay's bubble (twidget), in real Telegram, and in the Mac preview.

## 1. The set (12)

| Template | Shows | Live |
| --- | --- | --- |
| `before_after` | two states: lists (auto-marked added/removed), a wireframe of a screen, a text, two pictures | |
| `diff` | code lines (`patch` = git diff, or `lines`), settings old → new (`changes`), the files of a change (`files`) | |
| `steps` | a numbered guide or a history with statuses and times | |
| `details` | one object: main value (+ sparkline trend, delta), status pill, rows, an https link button | |
| `table` | ≤ 4 columns × 12 rows, options compared with a recommended column | |
| `chart` | bar (highlight, target, 2 series) or line (≤ 3 series, gaps) | |
| `progress` | a task's status, bar, current step, checklist, Stop button; updated in place | yes |
| `flow` | boxes and arrows top to bottom | |
| `sequence` | 2-4 lanes, messages between them in order | |
| `annotated` | an image with numbered callouts, or a wireframe whose blocks carry notes | |
| `choice` | 2-5 buttons that answer the bot, or a poll with live counts | yes |
| `code` | ≤ 28 highlighted lines with real line numbers | |

Any template but `choice` may carry up to two **action buttons** (`actions`, Telegram's `show_review` idea): a tap
comes to the bot as `act:<id>` and the card shows what was tapped.

Chosen with Fable (§5) against genui-principles (`~/Developer/genui-principles/dist/AGENTS.md`): FORM-2 (text by
default), SHOW-3/4/5 (the conclusion in words, the widget holds the rows, no echo), VIS-1/VIS-2 (status never by colour
alone, accent only on the main thing, no decor, no nested cards), sideways-table, choice-overload, dead-actions,
dead-end-widget. Map and callout cards were left out (no tiles without network; a callout is text in a frame:
`note_tone: warn` instead).

## 2. How it works

- **Code**: `tools/hermes-relay-browser/relay_browser/widget_templates.py` (schemas, validation, limits, the tools,
  the taps) and `widget_template_html.py` (one renderer per template). New files; `__init__.py` gains three lines that
  register them, `agent_bridge.py` one hook (`_template_tap`).
- **Tools** (toolset `relay_widgets`, plugin 0.21.0): `relay_widget_template(name, data, caption, preview?, post_id?)`
  and `relay_widget_templates(name?)`. A post goes through `relay_widget_post`, so the size checks, the thread, the
  phone's report and the snapshot picture are the same as for custom widgets.
- **Static templates** are rendered in Python to plain HTML/CSS and inline SVG; the only script is `ready()`. Nothing
  can break at run time, and Relay, Telegram and the Mac preview draw the same thing.
- **Live parts** (progress, choice, action buttons) keep a compact state in `public_data` (short keys, ≤ 1024 bytes,
  `tpl` names the template) and draw it with a small script. `post_id` updates a live template with its whole new
  data; the plugin keeps poll counts, a tapped Stop and a chosen answer across updates.
- **Taps without a model**: `answer_tap` decides a template's own taps in the widget worker before any completion: a
  poll vote replaces the voter's ballot (chat_data `{b: {tg_id: id}}`) and counts are recomputed; a choice or an
  action button is marked once (`c` / `done`) before the tap comes into the chat. Written with `if_update_at`, one
  re-read on `stale`.
- **The gate** (`build`): schema errors with the path, "did you mean", the schema and an example; cross-field checks
  (row widths, lanes, line numbers, https links, unique ids); a height estimate against the bubble's 600 px; the
  1024-byte state; the 32 KB file, with images shrunk (Pillow) into their share of the room. Nothing is posted on an
  error.
- **Caption**: static templates require one sentence that states the conclusion (not the title): it shows under the
  widget, in the chat list, in search and in clients without widgets. Live templates keep their title or question
  (a caption cannot change); a choice's caption lists its options.
- **Text fallback**: every result carries `text_fallback`, the same content as text.
- **Discovery**: plugin tools are deferred in Hermes (the model sees an 80-character catalog line), so the tool's
  first sentence names the shapes, and a `pre_llm_call` hook adds one line to a turn that asks to see, show, draw or
  compare something (English or Russian), naming the templates and that "how does X work" is a picture, not a live
  browser demo. In the first real-model round without it, the bot answered in ASCII and once started a live
  hand-off demo on the phone.
- **The Relay platform hint** (plugin 0.23.1, `relay_client.py`): Hermes's Mattermost platform prompt says markdown
  tables render, and the eval of 2026-12-06 saw the bot answer comparisons with them, never opening the skill. On
  every turn of a person who uses Relay, `pre_llm_call` adds one line: "This person uses Relay: markdown tables do not
  render. For a comparison, numbers over time or steps, use relay_widget_template (table / chart / steps) and caption
  the conclusion." Who uses Relay: `RELAY_BROWSER_RELAY_CLIENTS` = `all` (default: Mattermost does not tell a bot
  which client a person uses, and this plugin serves Relay bots), `auto` (for mixed servers: a post of theirs
  carried a `relay_*` prop, or the plugin lists one of their Relay devices from `GET /v1/layout?user_id=`, which the
  server answers only to a bot with an app for the person; looked up in the background, remembered in
  `relay_browser/relay_people.json`, a miss not retried for 6 h) or `off`. Never in a
  subagent or a fork (the background review, delegated tasks) and never on other platforms. The tool's description
  now opens with "Relay does not render markdown tables:". Hermes has no plugin API to keep one tool eager (not
  deferred) for a platform: plugin toolsets always defer unless the profile turns tool search off.
- **Eval follow-ups** (plugin 0.23.3, the final eval of 2026-12-06): a `sequence` taller than the bubble is first
  drawn compact (10 px labels, tighter rows; long tokens fill the line before breaking); if it still does not fit,
  the refusal names how many messages fit, the concrete fix and "retry now" (in INL-03 the bot gave up after a plain
  "too tall"); every too-tall refusal now says how many steps, rows, boxes or bars fit. The sequence SVG stops
  growing at 340 px, so its text keeps its size on a wide bubble. `steps` takes `current` again ("you are here")
  for a walkthrough, and the turn hint fires on "how do I set up / install / configure …", "walk me through", "step
  by step" (INL-07). A Hub tile posted without `expires_in` ends in 1 day and the result says so; `permanent: true`
  for one that never ends (HUB-01).
- **No `[SILENT]` after a widget** (plugin 0.23.4, the INL-03 confirmation run): the bot posted the widget, then
  answered `[SILENT]` as our tool note said, and Hermes posted "⚠️ The model returned only a silence marker for a
  message that needed a reply." That is core's rule, not a fault: on a human turn a bare marker is replaced by that
  notice (`gateway/response_filters.py` `silence_allowed`: only machinery turns, messages that expect no reply
  (unaddressed, or from a bot peer), a room's or platform's `allow_silence: true`, or a shared chat with warning
  notifications hidden may stay silent; `gateway/run_turn_persistence.py` swaps in `_unexpected_silence_reply()`),
  and an empty reply becomes a "no response" notice. None of those is the plugin's to set. Core keeps a line written beside the tool call, but a bare `[SILENT]` after a
  silent tool call has none. So the tool note, the turn hint and the skill now ask for one short line after a
  widget (a next step, a question, where to look first) and say `[SILENT]` on a person's message posts an error.
  `[SILENT]` stays for injected turns (widget taps, app tells), which are internal and may stay silent, and the
  turn hint no longer joins those turns (a tap whose caption says "compare" or "what changed" matched it).
- **Language**: the template's own words (Before/After, Done, …) follow most of the data's prose (English or
  Russian), or `lang`.

## 3. Platforms

- **iOS**: rendered natively by twidget in the chat bubble; no app change. To be checked on the simulator (§6).
- **Android**: Relay Android did not draw chat widgets at all (only the caption). Branch `relay-inline-widgets`
  (`~/Developer/relay-android-wt/inline-widgets`) maps a bot post's `props.relay_widget` to Telegram-Android's own
  `TL_messageMediaWidget` in `RelayConvert` (HTML zlib-compressed at level 9, anchors, both states), so the existing
  twidget renderer draws it, and `RelayWidgetQueries` answers the runtime's `messages.getBotWidgetQueryAnswer` with
  the plugin's `/v2/widget-queries` (as iOS does), so choices and buttons reach the bot. Checked on emulator-5554.
- **Mac**: `mac-render/render.mjs` now serves the widget as a navigation instead of `setContent`, which had dropped
  the theme variables (every Mac render of a chat widget drew in light colours, also in dark).

## 4. Tests

`tests/test_widget_templates.py` (56): every example builds within profile 1, Telegram's 4 KB zlib, the height, the
state limit and the widget pre-check; validation messages; captions; escaping (text and `</script>` in scripts);
auto-marks, numbers, diffs, tables, charts, code, sequence, callouts, actions; images (paths, budget, two images);
live state and updates (votes carried, Stop kept, wrong template refused); `answer_tap` and the worker counting a poll
without the model; the tools (post, preview, multimodal result, nothing posted on bad data); Mac renders of the live
templates and height estimates against real heights (skipped without node/playwright).

## 5. Review (Fable, 2026-12-05) and what changed

Taken: a height gate and lower limits (30 diff rows, 28 code lines, 8 steps); the caption as the conclusion; an
image budget shared by the images; no silent loss (sequence labels wrap to 3 lines or error, `highlight` checked
against file line numbers, `lines` need a +/−/space prefix, numbers grouped only from 10 000 or with a unit and never
in settings, callouts as fractions clamped inside, https-only links ≤ 256); compact live state with limits that fit;
the choice lifecycle (marked by the plugin, `closed`, disabled after the own tap); the guidance trigger rewritten
("default to text"); `diff.files` for changed files; action buttons; `sequence` split from `flow`; one `chart` for
bar and line; the sparkline moved into `details`; `steps` without a live "current"; progress with "Updated" and Stop;
visual fixes (badge inside blocks, series by dash as well as colour, code colours, table ✓, tone marks, 44 px choice
buttons, SVG max width, dedent and tab expansion); native-risk fixes (no-break leading spaces, SVG arrow instead of a
CSS triangle, 1 px borders, image width/height attributes, no absolute/float inside buttons); polls counted
deterministically.

Not taken: `props.relay_widget.fallback` (it needs a server plugin change; Android now draws the widget instead), a
separate `tree` template (it is `diff.files`), a callout card.

## 6. Checked on devices (2026-12-05)

- iOS simulator (carol): all 12 examples posted by the dev bot and rendered by the phone offscreen, light and dark.
- Android emulator (bob): all 12 rendered natively, light and dark; a choice tap reached the bot and the card turned
  "Answered".
- Real-model run (`relaybrowser` dev bot, worktree plugin): "show me what changed in my app layout" → `before_after`
  (first try); "how does the hand-off work … show me" → `sequence` (one gate correction: a label too long for its
  lane); "compare … side by side" → `table` (one gate correction: too wide for a phone); "thanks" → text. Each posted
  with a conclusion caption and `[SILENT]` (0.23.4 replaces that `[SILENT]` with one line; see §2).

## 7. Open

- The gate corrections cost one extra call in two of three runs; the examples could show shorter labels.
- Mac render: the line spacing of the `code` template differs slightly from twidget (fonts).
