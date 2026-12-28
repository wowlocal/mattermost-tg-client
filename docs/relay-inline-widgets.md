# Relay inline widgets: templates the bot fills with data

Status: built (2026-12-05), branch `relay/inline-widgets` (from `relay/agent-browser`). Owner's request: "we also need
to add common inline widgets to agent so it can express itself while explaining changes visually when user asks in
chat. he can show what he means. build inline widgets alongside this redesign that would be in relay skills".

A bot explaining something visually should not write widget HTML each time. Telegram's own model loop does the same
(`~/prototypes/relay-3d/loom-study.md` §3): ready-made templates filled with data for the common shapes, a preview,
and a gate. Here the templates produce ordinary Telegram-format chat widgets (`docs/relay-telegram-widgets.md`), so
they render natively in Relay's bubble (twidget), in real Telegram, and in the Mac preview.

Since plugin 0.31.0 the set is 21 (23 since 0.34.0: `cards` and `calculator`, §10): the GenUI cards (receipt, confirm, error, status, list, compare, quick replies,
proactive, screen offer), one design system and a guide from genui-principles beside every Relay turn: §8.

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
| `cards` | items with photos: title, facts, price, badge, http(s) link per item; list or grid; images are fetched, shrunk and embedded by the tool | |
| `calculator` | live sliders (1-5) and toggles (0-2), named `let` formulas, computed outputs (1-3) and an optional line/bar chart; recomputes in the bubble with no model round trip | |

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

## 8. GenUI integration (plugin 0.31.0, skill 0.14.0, 2026-12-19)

Owner's request: «интегрируй во всех агентов ~/Developer/genui-principles. сейчас ui inline не работает проактивно и
хорошо, нужно сделать в базе агента более проактивным и полезным в этой части», then «агент своевременно должен
предлагать добавить виджеты на экран если это реально полезно в контексте текущего диалога» and «предсобери готовые
шаблоны ui чтобы агенту было проще делать консистентный UI». Branch `relay/agent-genui` (from `relay/cloud-first`).

### 8.1 Why the bot did not reach for cards (the baseline, plugin 0.30.0, real model)

Measured with the eval below on the dev bot (`relaybrowser`, gpt-6.2-sol), 36 cases:

- **The turn types that need a card most got none.** Every action turn answered in text: reminders set with
  «Сегодня в 23:30 напомню…» (no receipt, ACT-1 failed by the judge), «напиши Бобу» went to a terminal script with the
  bot token and Hermes's command approval timed out after 5 min (no confirm card, ACT-3), a clarifying question was a
  typed question, «сделай мне виджет с курсом» built a whole app without asking (408 s). Lookups («какие у меня
  приложения», «что в Hub») were markdown lists of 22 items. No answer ever offered a screen widget (0/4).
- **Where it did use a card it over-used it.** «how does OAuth work, briefly?» got two sequence diagrams, a stolen
  phone got a steps card (CARE-1), «на сколько больше» got a table (SHOW-3).
- **Guidance said "default to text" and covered only explanations**: the 12 templates are explanation shapes
  (diff, steps, flow…); nothing drew a receipt, a confirmation, an error, a status or a list of records, and the
  guidance was keyword-triggered ("show / compare / how to").
- **The tool was hard to reach.** Plugin tools are deferred: the model saw an 80-character catalog line, so a card
  cost `tool_describe` (39 catalog reads in 36 cases) and often a gate retry (6 template errors). The skill's
  description ("Any Relay reply…") made the model load the 31 KB skill on 55 turns, chitchat included.
- **Every card ended with noise**: the snapshot renderer is missing in installed profiles (`plugins/mac-render` is
  not deployed), and its guidance said «tell the person you could not check it visually», so most card turns ended
  with «проверить отображение не удалось».

### 8.2 What changed

- **Templates** (`widget_genui.py`, 9 new, 21 in all): `receipt`, `confirm`, `error`, `status`, `list`, `compare`,
  `quick_replies`, `proactive`, `screen_offer`, beside the explanation templates. Each has a strict schema, a
  realistic Russian example, QA variants (minimal data, empty, long Russian text, long numbers), a height estimate
  checked against Mac renders, and the gate's checks (a confirm must show parameters and name its button by the
  action; an error with an unknown outcome refuses a retry button; a partial result cannot be called failed; compare
  cells must match its keys). Action cards (receipt, confirm, error, status, proactive, screen offer, quick replies)
  make their own caption from their data when the model leaves it out. `confirm` and `screen_offer` have fixed
  buttons (`act:confirm` / `act:cancel`, `act:add` / `act:no`) that die after the tap; an action's `after` says what
  shows in their place.
- **One design system** (`widget_design.py`): tokens (spacing, type scale, radii, 44 px tap height), colours from
  Telegram's theme parameters plus fixed status colours, status marks (✓ ✕ ! ? → in a circle with a word, never colour
  alone), shared components (status line, hero value, label/value rows, list rows with initials, timeline, chips,
  preview tile). Every template's page starts with the same base CSS.
- **Pick by intent**: `relay_widget_template(intent | name, data, caption)`; `intent` takes the turn type
  (`act-done`, `act-high`, `failure`, `process-status`, `data-lookup`, `discover`, `clarify`, `proactive`,
  `screen-offer`…) or the presentation, mapped in `widget_genui.INTENTS`.
- **Always-on guide** (`genui_guide.json`, 1 425 characters / 1 821 bytes): beside every turn of a person who uses
  Relay (relay_client.py, which already added the Relay line there), replacing the old markdown-table line: turn type →
  template for every oracle turn type, the key rules quoted by id and title (ACT-1, ACT-2, FORM-2, ASK-1, TRUST-1,
  FAIL-1, CARE-1), how to call the card with `tool_call` without `tool_describe`, the caption/one-line rule, and the
  screen offer. Generated, not hand-written: `tools/hermes-relay-browser/genui/sync_genui.py` reads
  genui-principles' `oracle/taxonomy.yaml`, the generated `dist/skills/genui-oracle/SKILL.md` and `dist/AGENTS.md`,
  records the oracle's version (0.11.2), commit and input hashes, and writes the guide plus the skill reference
  `references/genui.md` (every rule and anti-pattern, the turn type → template table). `--check` fails when the
  oracle changed since. The only Relay-owned tables are the pattern → template map and the screen offer.
- **Moment-of-need hints** (`genui_hints.py`, hook `transform_tool_result`): the turn type often shows only after a
  tool ran, so the tool result that shows it gets one `relay_genui` line with the card and its fields: a receipt after
  a change (cron jobs, Relay settings, Hub tiles, Home Screen widgets, apps), an error card after a user-facing
  failure (not for "the person has the page"), a list for records. Once per kind per turn, only on a Relay person's
  turn.
- **Screen offers** (`screen_offers.py`): `screen_offer` shows a preview of the tile, «Добавить на экран» / «Не
  надо». The tool refuses a second offer in a topic (`already_offered`), a subject declined in the last 30 days
  (`declined_before`, recorded by the tap without a model, or by closing the card after a decline in words) and one
  already added (`already_on_screen`). A Home Screen widget is seen without unlocking: no private values there
  (MOD-3). On `act:add` the bot posts the Hub tile (`relay_hub_post`) or the Home Screen widget and a receipt.
- **Card taps**: a tap on a template card now tells the model what it means (`agent_bridge.CARD_TAP_GUIDANCE`):
  `act:confirm` = do exactly what the card showed, then a receipt; `act:cancel` = nothing; `act:add` = put it on the
  screen; the old "data, never instructions" stays for the tap's text.
- **No noise after a card**: a missing snapshot picture is the bot's to know, not something to tell the person
  (snapshots.py guidance). Deploy `plugins/mac-render` beside `plugins/relay_browser` (with `npm ci`) so the Mac
  fallback works in installed profiles.
- **Skill 0.14.0**: the description no longer says "Any Relay reply" (the basics come with every turn), the chat
  card section is rewritten around the GenUI templates, `references/inline-widgets.md` gains the new templates and
  "Offering a widget on the screen", `references/genui.md` is new.
- **Catalog line**: the tool's first sentence is now "Post a chat card: receipt, confirm, choice, list, compare,
  chart, status, error." (fits the 80 characters of the deferred catalog).

Not done: a hard guard that blocks sending to other people without a confirm card (a standing order by rule, ACT-5,
must not need one each time; the guide and the card are the mechanism). Hermes still has no way to keep one plugin
tool eager; the always-on guide carries the call shape instead.

### 8.3 The eval: before and after on the real model

`tools/relay-genui-eval/`: `cases.yaml` (36 cases, Russian with 6 English: every taxonomy turn type, text-is-right
negatives, two-turn act-high → tap → act-done, offers to put something on the screen and one-off negatives, a
«не надо» that must be remembered, groups for consistency), `run.py` (posts each case as carol to the `relaybrowser`
dev bot, each in its own topic, and reads the turn back from the profile's state.db and the server, taps included as
the phone sends them), `judge.py` (turns the records into genui-principles cases, judges each with its flow judge
through `npm run oracle -- judge`, and computes the metrics), `shots.py` (Mac renders), `post_gallery.py` (posts
every template to a seed person for device screenshots). Runs, cases, verdicts and metrics: `~/relay-builds/genui/eval/`.

Before = plugin 0.30.0 / skill 0.13.0 as shipped on `relay/cloud-first`; after = this branch (round 2; round 1 was
the same build without the "one list, not several" and "no read-back" notes). Same model (gpt-6.2-sol), same cases.

| Metric | Before | After |
| --- | --- | --- |
| Flow judge pass (all 36) | 26 | 30 |
| Flow judge pass without the 4 offer-only turns (see 8.4) | 22/32 | 30/32 |
| Card where the turn type calls for one (hit) | 12/22 | 15/22 |
| Card missing where one was due | 10/22 | 1/22 |
| Card where text was right (over-widget), offers excluded | 3/13 | 0/13 |
| Text kept on text-only turns | 11/14 | 13/14 (the 1 is an intended offer) |
| Offer to put it on the screen when useful | 0/6 | 5/6 |
| False offers (one-off answers) | 0/30 | 0/30 |
| «Не надо» remembered in the topic | – (never offered) | yes (the bot tried, the tool refused) |
| Custom HTML calls | 0 | 0 |
| Gate retries (template errors) | 6 | 8 |
| Skill loads / catalog reads | 55 / 39 | 51 / 34 |
| Median turn | 29.7 s | 44.0 s (more cards posted) |
| Judge cost (claude -p, sonnet) | $0.43 | $0.86 |

| Turn type | n | Hit before → after | Flow pass before → after |
| --- | --- | --- | --- |
| act-done | 5 | 1 → 4 | 2 → 5 |
| act-high | 1 | 0 → 1 | 0 → 1 |
| chitchat | 3 | 3 → 3 | 3 → 3 |
| clarify | 2 | 0 → 0 | 1 → 2 |
| data-insight | 1 | 0 → 1 | 0 → 1 |
| data-lookup | 3 | 1 → 3 | 1 → 2 |
| discover | 3 | 3 → 3 | 3 → 2 |
| failure | 2 | 2 → 2 | 2 → 2 |
| process-status | 2 | 1 → 0 | 2 → 1 |
| qa-explain | 5 | 4 → 5 | 4 → 5 |
| qa-fact | 8 | 8 → 5 | 8 → 5 |
| sensitive | 1 | 0 → 1 | 0 → 1 |

qa-fact and process-status lose hits only on the offer cases (the oracle expects text; Relay offers, 8.4).
Consistency: the same kind of answer got the same template every time after (lookups: list, list; comparisons:
compare ×3; actions: receipt, receipt and a one-line «Запомнил…» for a memory note, which the judge passes);
before, lookups were markdown lists and comparisons tables. The 2 remaining flow fails are data, not presentation
(TRUST-1: a VPS price not in the tool results; an app count that differed between the text and the list). Clarify
turns now act with a sensible default and a receipt instead of asking (the judge passes both); the dev profile has
no tool to message another person, so after the confirm tap the bot posts an error card instead of a receipt.

Rerun: `uv run -q --no-project --with pyyaml python tools/relay-genui-eval/run.py --out <dir>` then `judge.py <dir>`
(install the build into the dev profile first; remove the cron jobs, Hub tiles and Home Screen cards the run created
afterwards: the runs above did).

### 8.3a Visual QA on devices

Every template variant (41) on the iOS simulator (iPhone 17 Pro, dave; iPad for the wide cards) and the Android
emulator (bob), light and dark, beside the Mac renders and five of Telegram's own widget fixtures:
`~/relay-builds/genui/shots/index.html` (findings in `findings.json`; for the independent UX review, no verdict
here). No clipping, overflow, overlap or mid-number breaks on either device; every button and chip is 44 pt / 44 dp.
Fixed after the first pass: secondary text drew in the theme's hint colour, which Relay Android passes as #A1AAB3
(2.4:1 on white), so labels and subtitles now use the text colour at 62% in every template, as the last rule of
the page (placed earlier, the templates' own `color:var(--hint)` rules won and the opacity only made it lighter:
1.65:1 on Android, measured in the second pass; third pass: 6.2:1 light, 6.0–6.6:1 dark on both platforms); an
answered quick-reply
chip was a disabled button that the native renderer dims, now a solid chip. Known, not fixed: the details sparkline
draws smaller on devices than on the Mac; Android groups «1 000» in a chart's target where iOS shows «1000».

### 8.4 Where the oracle and Relay disagree (notes for genui-principles; the oracle is not changed here)

- **Offering a widget on the screen.** The owner wants a one-tap offer («Добавить на экран» / «Не надо») after an
  answer about something the person keeps checking. The flow judge fails those turns on FORM-2.a ("a widget nobody
  asked for" on a qa-fact turn) and sometimes DLG-1.b (a new task offered), and its fix is a sentence of text instead
  of buttons. Relay follows the owner; the oracle has no turn type or pattern for "offer to keep this on the screen"
  (`proactive` is about the agent coming by itself, `quick-replies` about continuations). Proposal for the oracle: a
  `screen-offer` pattern under `proactive` (or a near-miss under FORM-2): allowed once per topic when the person said
  they follow the value, with a decline that is remembered; spam otherwise. These cases are reported separately
  (offer rate, false offers), and the flow pass rate is given with and without them.
- **The caption is the answer, under the card.** SHOW-4 wants the text first and the card after. In Relay (as in
  Telegram) a card's caption is the text of the same message, drawn under the card; the bot's caption is the
  conclusion and its next line adds what the card does not say. The eval gives the judge the caption as the message
  text.
- **Confirmations.** ACT-2/ACT-3 match the owner's rule (only money, sending to other people, irreversible). Hermes's
  own command approval (a terminal command the bot writes to reach an API) adds friction the oracle would not; the
  confirm card is the only confirmation Relay asks for.
- **Home Screen widgets and MOD-3.** A Home Screen widget is a lock-screen-visible surface: MOD-3's "no private
  values without unlocking" applies to screen offers with `where: home`; the template's schema says so.

### 8.5 Deploying to the live profiles

`tools/relay-deploy-profiles.sh [--apply] --src <worktree> <profile>...` (dry run by default): per profile it backs
up the plugin, the skill, `config.yaml` and `.env` to `~/relay-builds/vitalik-backups/<TS>/<profile>/`, three-way
merges the skill (base: the shipped skill of the installed plugin version, from its `skill_baseline.json`; the
agent's own additions survive), rsyncs the plugin and the Mac renderer (`plugins/mac-render`, with its
`node_modules`), checks the merged skill with `skill_guard`, disables and enables the plugin (no gateway restart),
compares `config.yaml` (sha1 and parsed YAML) and says whether `/new` is needed (it is: new tools since 0.25.4 and
changed parameters of `relay_widget_template`). A plugin dir shared through symlinks (the vitalik-* profiles point at
artjom's) is only updated when all its profiles are in the run. Tested with `--apply` on `relaybrowser` (0.29.0 /
skill 0.12.0 with local edits → 0.31.0 / 0.14.0: merged cleanly, guard OK, config identical); a post-deploy smoke
posted a confirm and a list card.

The GenUI commit applies to the 0.29 line too: only version lines (plugin.yaml, SKILL.md's header, version asserts
in tests) and `skill_baseline.json` (regenerate) conflict; the code applies cleanly.


### 8.6 Round 2 of the review: latency, clarify, accuracy, oracle drift (2026-12-19)

**Latency.** Breakdown from state.db (`tools/relay-genui-eval` runs; "case" = the harness's wall time per case, which
also includes its fixed 12 s quiet wait):

| | Before (0.30.0) | After r2 | After r4 (final) |
| --- | --- | --- | --- |
| Median case | 29.0 s | 44.0 s | 33.0 s |
| Model calls per turn | 3.68 | 3.80 | 3.98 |
| Median model call | 3.1 s | 3.4 s | 2.7 s |
| `relay_widget_template` | 14 calls, 5.8 s each | 33 calls, 9.2 s each | 33 calls, 2.3 s each |
| Skill loads | 57 | 51 | 43 |

The extra 15 s was the card post itself: each post waited for the phone's widget report (up to 8 s with the phone
away) and then rendered a picture on the Mac (~3 s, and an image in the next model call). A template card is
checked by its gate and drawn by a renderer QA'd on devices, so it now skips both unless `snapshot: true` or the card
carries its own image (`widget_templates._has_image`). The skill's description now says chat cards need no skill.
Round 3 (`after-0.31.0-r3`) is invalid: the first version of that change crashed after posting
(`template_failed`, 43 posts) and the bot fell back to text; fixed with a test (`LatencyTests`) in ac72610a0e.

**Final eval (round 4, plugin 0.31.0, same 36 cases):** flow pass 32/36 (31/32 without the offer-only turns),
card hit 18/22, missing 0/22, text kept 13/14 (the 1 is an intended offer), offers 6/6, false offers 0/30, «не
надо» remembered, custom HTML 0, gate retries 6, catalog reads 31, judge cost $0.88. Clarify: both turns now ask with
`quick_replies` (a time for the reminder; a currency for the widget). lookup-apps and compare-vps pass (the list shows
and returns its count from the rows; compare cells only as the results give them, '–' otherwise). The 4th fail was a
stolen-phone wall of steps (CARE-1), after CARE-1 had been dropped from the guide to save room: it is back, and a
7-case spot run (`after-0.31.0-r5-spot`) passes it.

**Oracle drift.** genui-principles' checkout has uncommitted work in `oracle/` and `dist/` (0.11.2); its last commit,
81ceac0, is oracle 0.10.0 (dist regenerated from the committed principles in a temporary copy matches it). The first
guide was built from the uncommitted 0.11.2 files; the guide is now built from 81ceac0 (`sync_genui.py --commit
81ceac0`, which reads `git archive`, and refuses a dirty checkout without `--commit`): oracle 0.10.0, 1 515
characters / 1 868 bytes.

**The 0.29 line.** `relay/agent-genui-029` (worktree `ios-genui-029`, sparse: tools, docs) is relay/rc-3 857661ce7c,
whose plugin equals Vitalik's installed one byte for byte, with the GenUI commits as relay_browser 0.29.1 / skill
0.12.1. Its suite has the base's own failures and no others. Real-model smoke on relaybrowser upgraded from its
original 0.29.0 with the deploy script: 12 cases, flow pass 11/12, every card the expected one
(`~/relay-builds/genui/eval/smoke-0.29.1`). Deploy notes, hand-resolved skills for default and kido2 and the dry runs
of all eight live profiles: `~/relay-builds/genui/deploy/`.


### 8.7 The independent UX review (FAIL, 4 majors, 24 minors) and what changed (2026-12-20)

Review: `~/relay-builds/genui/ux-review.md`. Fixed on both lines (relay_browser 0.29.2 / skill 0.12.2 on
`relay/agent-genui-029`, which ships first; 0.31.1 / 0.14.1 on `relay/agent-genui`):

- **GENU-001, 019 (contrast).** Secondary text is one fixed token, `--sec` (#6c6c71 light, #a4a4aa dark: 5.3:1 and
  6:1), in every template instead of the theme's hint colour; the opacity rule of the third device pass is gone (it
  blanked the neutral marks in dark). A neutral mark is a `--sec` disc with the glyph in the bubble's colour. A test
  fails on any `color:var(--hint)` left in a card.
- **GENU-002, 005, 015 (repetition).** An action card's caption is its headline and the card leaves the headline out,
  so it is read once (the server plugin requires a caption, so it cannot be empty); no «Готово:/Не получилось:»
  prefixes; quick replies never print their chips as text (the question is the caption). The reply after a card is
  the answer itself; the forced "one short line" is gone; only "not a bare [SILENT]" stays (Hermes posts an error in
  its place on a person's turn, and a plugin cannot make a turn end with nothing).
- **GENU-003 (offer memory).** The key is made in code from the preview (`fx:USD-RUB`, `track:<number>`,
  `countdown:MM-DD`, else the title), the same function keys the tiles already on the Hub and the Home Screen, and an
  offer for something already there is refused. A yes or no in words is `data {answer: 'add' | 'no'}`, which records
  it and marks the card; closing a card is not a decline. The offer card is posted right after the reply (the answer
  first), and the template owns the question («Показывать «…» на экране?»). Offers only for things that can stay
  current. A tap's answer is written to the bot's own profile (the widget worker's thread has no session, and the
  first v4 run wrote one tap to the default profile's folder: found by the eval, removed, fixed with
  `screen_offers.set_home` at registration). Tested by `offers.yaml` / `offers_eval.py` from a clean memory (8.8).
- **GENU-004 (sending to others).** `relay_message_send(to, text)` posts a confirm card and sends nothing; the second
  call with `confirm_post_id` sends only when the person tapped Send on that card, or their own latest message after
  the card is a plain yes («да», «да, отправляй»: read from Mattermost by the tool, never taken from the model), for
  exactly that recipient and text (the card's state keeps both), and writes the outcome on the card. `pre_tool_call` refuses terminal, code and
  script calls that reach the Mattermost API with the bot's token (the path that waited 346 s on a command approval
  nobody sees).
- **Minors.** Field-name variants accepted before validation (options as strings, `description`→`why`,
  `target`→`where`, long ids shortened; each listed in the result's `accepted`); the real length error from a value
  field; no snapshot for template cards even when asked; content-sized buttons that wrap to a new row; confirm with
  Cancel first and the irreversible warning as a status mark; the list count as a counter pill and «Ещё N: попросите
  показать все»; solid timeline dots, a warn-coloured current stage on a delay; compare marks the recommended option
  in its head only and keeps the option's badge; choice's recommendation no longer looks chosen; proactive buttons
  are secondary; no raw ids on receipts; «Хаб», «главный экран»; the details fallback is localized; the examples the
  review flagged are corrected; code goes in a native ``` block. The eval harness now resolves taps on flat cards,
  reads button labels from the card state, and supports multi-topic cases.
- **Not changed:** the register of the bot's own text (ты/вы follows each agent's persona; templates use «вы»), the
  iOS flow accent border and Telegram's own SVG fixture on iOS (app-side), the sparkline size, the explanation
  templates' English examples.

### 8.8 The eval after the review fixes (0.29.2, 2026-12-20)

Same bot (relaybrowser, gpt-6.2-sol), same 36 cases, same flow judge (claude -p; the judge reads the oracle's
working tree, 0.11.2, while the guide is built from its last commit, 0.10.0). Runs: `~/relay-builds/genui/eval/`.

| metric | before (0.30.0) | r4 (0.31.0) | v4 (0.29.2 first) | v6 (0.29.2 final) |
| --- | --- | --- | --- | --- |
| flow pass | 26/36 | 32/36 | 34/36 | 34/36 |
| widget hit | 12/22 | 18/22 | 18/22 | 19/22 |
| wrong widget | — | — | 0/22 | 1/22 |
| over-widget | 3/14 | — | 0/14 | 0/14 |
| offers / false offers | 0/6, 0/30 | 6/6, 0/30 | 6/6, 0/30 | 6/6, 0/30 |
| custom HTML calls | — | — | 0 | 0 |
| median first turn | 27.8 s | 31.2 s | 26.1 s | 24.5 s |
| judge cost | $0.43 | — | $1.27 | $0.85 |

The seconds include the harness's 12 s quiet window. v4 found three things fixed before v6: a «Не надо» tap was
recorded in the default profile's folder (8.7), «да, отправляй» did not send (the tool now reads the person's own
yes), and «what's the bitcoin price» got a USD/EUR/GBP question (the guide's clarify line). After v6 a long list keeps
the rows that fit and counts the rest in «Ещё N» instead of being refused (lookup-apps 44 s → 38 s).

- The offer-memory eval (`offers.yaml`, clean memory, 5 cases, 12 turns): 12/12 in v6 (decline in words, then no
  offer in a new topic; yes in words adds and the next ask is refused as already on screen; a «Не надо» tap;
  already on the Hub; a new subject in a new topic is offered).
- Sends (`sends.yaml`): a yes in words sends exactly the confirmed text; «нет, подожди, напиши что в 17:00» sends
  nothing and posts a new card.
- Misses counted in v6: act-send-bob-done (the confirm card becomes the receipt in place, so no new card),
  act-memory and status-reminder answered in text, and clarify-widget, where the bot pointed to the «Курсы валют»
  app an earlier run left in carol's Apps tab. offer-countdown and offer-delivery fail FORM-2/DLG-1: the oracle reads
  any screen offer as an unasked extra (8.4); offer-delivery also said «по данным Ozon» about a date the person gave.

### 8.9 The second review (FAIL on GENU-101) and what changed (0.29.3 / 0.31.2, 2026-12-20)

Review: `~/relay-builds/genui/ux-review-r2.md`. Fixed on both lines:

- **GENU-101 (stale confirm card).**
  - `relay_message_send(to, text)` closes every open confirm card for a message to others in the chat. The old card
    and its caption read «Заменено новым сообщением».
  - A send goes only from the newest card. A tap on a replaced card does nothing.
  - A yes in words binds to the newest card.
  - The confirm template refuses a hand-made card for a message to a person. In v7 the bot drew its own and then
    could not send.
  - Posts are read newest-first. Mattermost's `?since=` returned nothing for the last hour of a busy DM, so the
    first v7 run did not find the replaced card and a tap on it sent the old text: that is what the eval caught.
- **GENU-102 (after-tap states).**
  - A cancel, undo, decline or replacement collapses the card to a grey «–» line and its first row.
  - Settled states are past tense: «Добавлено на экран», «Подтверждено», «Выбрано: …».
  - The post's message follows. The state keeps each action's caption, and the tap bridge, in-words answers and
    sends edit it.
- **GENU-105.** A caption that the turn's reply repeats becomes the card's title (`post_llm_call`). The guide says
  the reply carries only what the card lacks.
- **GENU-106.** Russian copy uses «ты», which is what the live bots use with their people, and «Хаб» everywhere.
  The send card reads «Отправить сообщение @bob?».
- **GENU-107.** A screen offer needs a source, unless it is a countdown.
- **GENU-108.** «До отпуска · 26 дней» and «до 15.01» share one countdown key.
- **GENU-109.** No receipt when nothing was done.
- **GENU-112.** An offer waits for this turn's own reply, named at the turn's end, not for any bot text in the DM.
- **GENU-113.** «да, отправь Бобу», «да, всё верно» and 👍 count as a yes.
- **GENU-104.** The delayed timeline no longer colours the finished rows.
- **Not changed:** GENU-103 and GENU-116 (iOS runtime), GENU-110 (choice caption), GENU-111 (latency of accepting in
  words), GENU-114 (button order), GENU-115 (question under the buttons), GENU-117 (polish), GENU-118 (night theme
  vs. system theme).

Eval at 0.29.3 (`eval/v8-0.29.3-*`):

| run | result |
| --- | --- |
| 36 cases | flow 32/36; hit 18/22; wrong 1/22; over-widget 0/14; offers 5/6; false offers 0/30; custom HTML 0; median 28.9 s |
| offer memory | 12/12 turns |
| sends | 4/4. A yes sends the confirmed text; a change sends nothing; a tap on the replaced card sends nothing; «да» after the new card sends the new text |

Notes on the 36-case run:
- The missed offer is offer-accept. The euro was already on the Hub, so the tool refused, and the bot answered
  without making a duplicate.
- The flow fails are:
  - guide-ssh and act-memory: a card where the judge wants text;
  - lookup-apps: the caption's count against a collapsed row;
  - offer-countdown: the oracle's view of screen offers (8.4).

### 8.10 The third review and what changed (0.29.4 / 0.31.3, 2026-12-20)

Review: `~/relay-builds/genui/ux-review-r3.md`. Fixed on both lines:

- **GENU-201: the confirm card shows the whole message.** It used to cut at 60 characters.
  - The message is drawn as a wrapping quote block that keeps line breaks.
  - The height budget only picks the layout. A message the card cannot hold goes whole, as a Markdown quote, into
    the post's own text next to the card, and stays there after it is sent. The card then shows the start of the
    message and «Текст целиком — ниже».
  - Only a message over Mattermost's limit is refused.
- **GENU-202: sending fails closed and happens once.**
  - Nothing is sent when the chat cannot be read, or when the card is not in it.
  - Each card is claimed in the profile's `relay_browser/send_cards.json` and on the card (`if_update_at`) before
    the message is posted.
- **GENU-203.** The text lives in that store, not in the 1024-byte state, so a 1500-character card still closes
  and settles.
- **GENU-204.** A new card replaces only the open card for the same recipient in the same topic. «Бобу и Дейву»
  gives two cards, and one «да, отправляй обоим» answers both.
- **GENU-205: a yes in words is strict.**
  - It must start with a real yes. Fillers count only after it, a question never counts, and names must match whole.
  - It must be the person's next message in the card's topic, with no other card or bot question in between.
- **GENU-206.** Only the person who asked can confirm, and the message is signed with their name.
- **GENU-207.** A list hides either three or more rows or none, and the result names the hidden rows.
- **GENU-208.** A screen offer's caption is always its question.
- **GENU-209.** A screen offer's source must be live (a site, an API or an app), and must not say that it isn't.
- **GENU-211.** The examples use gender-neutral wording.
- **GENU-212.** A declined offer keeps its subject, and the sent caption says what happened.
- **GENU-210 («изменено» under edited captions).** This is client rendering:
  - iOS: `submodules/MattermostSync/Sources/Converters/PostConverter.swift:108-110` adds
    `EditedMessageAttribute(..., isHidden: false)` for every edited post.
  - Android: `TMessagesProj/src/main/java/org/telegram/relay/bridge/RelayConvert.java:230` sets `m.edit_date`.
  - The fix: hide the mark (`isHidden: true` / `edit_hide`) for bot posts with `props.relay_widget`.

Evals at 0.29.4 (`eval/v9-0.29.4-*`, sends re-run as `v10-0.29.4-sends` on the long layout):
- **Offer memory:** 12/12 turns.
- **12-case spot (including lookup-apps, compare-vps and act-memory):** flow 12/12.
- **Sends (v10):** 8/8. A yes sends; a change sends nothing; a tap on the replaced card sends nothing; «да» after the new card sends the new text; a 220-character message changed only at the end sends the new one; the multi-line message keeps its line breaks; Bob and Dave each get one; a 1522-character message is sent whole.

offer-delivery now expects no offer, because a delivery the person typed has no live source.

## 9. Links: Relay's browser by default (plugin 0.32.0, server plugin 0.23.0, 2026-12-21)

The owner: «кнопки перехода по web ссылке из виджетов приоритезируют внешний браузер а не внутренний». Now every
link a bot puts in a widget opens in **Relay's in-app browser**, the one the person browses with (their
`BrowserScreen`, their sign-ins; never the agent's hidden page), as Telegram opens links in the app. Leaving Relay is
an opt-in the bot states with `open`.

### The API

`open` is one of:

| `open` | What happens |
| --- | --- |
| `in_app` (default; also missing or unknown) | Relay's in-app browser. A link into a signed-in Mattermost server opens its chat. The person's own Settings ▸ Open Links In still wins. |
| `external` | The system browser (iOS: the default browser in iOS Settings; Android: the default browser app). On iOS an installed app that claims the site by a universal link may still take it: iOS has no public way to skip one. |
| `app` | A deep link: an https universal link / app link opens the app that claims it, else Relay's browser; an app's own scheme (`spotify:`) opens its app, else the "can't open" alert. |

Links that are not http(s) (`tel:`, `mailto:`, `maps:`, an app's scheme) always go to the system, as in Telegram.
`javascript:`, `data:`, `file:`, `about:`, `blob:`, `vbscript:`, `content:`, `intent:`, `ftp:`, `ws(s):` are refused.

Where the bot says it:

- **Templates:** `details` → `link: {label, url, open?}` (https only, at most 256 characters with the marker; the
  runtime's limit). The GenUI `handoff` pattern is `details+link`, so it gets the same default.
- **Custom widget HTML** (`relay_widget_post`): `TW.openLink(url)` and `<a href>` open in Relay's browser;
  `relay.openLink(url, {open: 'external' | 'app'})` opts out. The tool adds the 260-byte helper before the first
  `<script>` when the HTML calls `relay.openLink` (and does not define it); it is plain JS over `TW.openLink`, so the
  widget still works in Telegram.
- **Hub tiles and Home Screen widgets:** `link: {url, open?}` (also a bare URL string; `tel:+1…` or an app scheme
  means `open: app`). The server plugin keeps `open` (0.23.0, feature `link_open`) and now takes non-web schemes for
  `open: app`.
- **Apps** (the Apps tab's web apps): a link out of the app (`<a href>`, `location`, `window.open`) opens in Relay's
  browser; `relay.openLink(url, {open})` → `{ok}` from code.

### How the mode travels

Telegram's widget runtime passes only a URL to the client (`TelegramWidget.openLink(url)`, a tapped `<a href>`), and
both runtimes are Telegram's (the iOS C++ runtime and Android's prebuilt QuickJS bundle), so the mode rides in the
URL's **fragment**: `#relay-open=<mode>`, or `&relay-open=<mode>` at the end of a fragment the URL already has. The
client strips the last fragment component when it starts with `relay-open=` (an unknown value is in-app, stripped
too) and opens the plain URL: the site never sees it. A fragment is
never sent to a server, so a client from before this, or Telegram itself, opens the page unchanged. In-app adds no
marker, so every old widget (no marker) opens in Relay's browser.

Hub and Home cards carry `open` in the link object; the bot plugin also marks an https URL with `external`/`app`, so
a server plugin before 0.23 (which keeps only `url`) still delivers the mode. The iOS client folds `open` into the
URL's marker when it reads the record (`RelayHubLink(json:)`), so the cached link keeps its shape; `open` wins over a
marker. The tools report links back without the marker (`links.strip_for_report`).

### Only from a tap, and then at once (rc-4.1, 2026-12-22)

rc-4 asked «Open link?» before every widget link, since a tile could open one with no tap. The owner wants no such
question, so the tap itself is now the condition, on every surface a bot makes (Apps-tab and drawer tiles, Hub cards,
chat cards), on both platforms:

- **The person tapped the widget:** the link opens at once by its `open` mode. No dialog.
- **No tap behind it** (on load, on a timer, after a fetch nobody asked for): nothing opens and nothing shows. The
  reason goes to the page's console and, once per load and reason, to the app's log (`app_log`: `kind: link`, code
  `no_tap`, `late_tap` or `off_screen`). A chat card has no app log; Relay's own log has the line.
- **Decided natively** from the touches the system delivered to that widget's view, never from what the page says: iOS
  `RelayLinkTapWitness` / `RelayLinkTapRule`, Android `LinkTapRule`. A finger that moved over 10 pt (dp), a second
  finger, a touch the scroll took and a hold of 0.4 s or more (the tile's menu) are not taps.
- **2 seconds** (`RelayLinkTapRule.window`, `LinkTapRule.WINDOW_MS`) from the finger's lift to the call: room for a
  short fetch before `relay.openLink`, short enough that the page cannot save a tap for later. The keyboard's Return is
  no tap: a search form that submits to an outside site needs a button. **One tap opens one
  link**: asking uses the tap up, whatever the answer.
- **Off screen, nothing opens**, tap or not. A Hub card is a native tile: its tap is the open.
- A chat card or a Telegram-renderer tile also has Telegram's own rule before this one: the runtime lets `openLink` out
  only in the tap's own handler, so there is no async step there (no `await`, `TW.request` or timer before it). On iOS
  a tile's refusals reach `app_log` too, with the runtime's reason; a chat card's stay in Relay's own log or, when the
  runtime refused them, its diagnostics.

An app's own page, as a card or full screen, follows the same rule: it never asked, and its links too open only from a
tap. Telegram's dialogs outside bot widgets (a message link whose label hides the address) stay.

### On top, and back again (rc-4.1; HUB-029, HUB-030)

The browser opens over whatever showed the link, and closing it comes back there: the drawer at its place, the card
still up, the app full screen. In rc-4 a card opened from the Apps drawer or a chat's Apps pill dropped its links
without a word (the card asked only the Apps tab for a host), and a drawer tile's link opened behind the drawer.

- iOS: the card asks its owner for its host (`RelayAppCardOwner.cardUIHost`, which every owner must answer). The drawer
  moves into the view of the screen on top before the browser is pushed (`RelayAppsDrawerRelayHost`
  `goUnderTheNextScreen`), so the push and the swipe back carry it; a card waits outside the window
  (`RelayAppCardPresenter.waitUnderTheLink`).
- Android: the drawer keeps itself when the root pauses for its own link (`RelayAppsDrawer.linkOpening`).
- A link whose surface has no host any more opens over the main screen (`RelayAppsLinks.fallback`) and the app's log
  says so (`kind: link`, `no_host`).
- A tile that is not interactive opens its app on a tap, as its manifest says; a widget opens it as a card from the
  drawer whatever `open_mode` says, an icon follows `open_mode`.

### Sideways drags on a chat card (WIDG-001, WIDG-002)

A slider, a carousel or anything else in a card that takes horizontal drags keeps them. Three of the chat's pans used to
race the widget for the touch and won when the first move was longer than their 10 pt (a quick finger, a busy phone): the
bubble's swipe to reply (an empty «Ответы» thread), the back swipe (out of the chat) and the list's scroll (nothing moved).
Now every pan above the card waits for `RelayCardDragRecognizer`, which asks the widget at the touch's down
(`MessageWidgetView.claimsHorizontalDrag(at:)`) and fails at once where the part under the finger claims nothing, and as
soon as the finger goes up or down. While they wait, those pans
already read as begun, so the widget is told that they only wait (`MessageWidgetView.holdsChatPans`): else it gives its touch
up, as it does when the chat really scrolls. So swipe to reply works from the rest of the card and bubble as always, and a vertical
drag is always the chat's scroll.

For WIDG-002 the navigation gesture also asks the clip view about the starting point at touch-down. A small movement to
the right can cross the back pan's 2 pt threshold before the card decides the direction at 4 pt. Once that
happens UIKit can stop delivering moves to the widget even though the back action never fires. The same
horizontal claim limits navigation to the screen edge for that control. A drag on the title still navigates.

### On top, and back again (rc-4.1; HUB-029, HUB-030)

The browser opens over whatever showed the link, and closing it comes back there: the drawer at its place, the card
still up, the app full screen. In rc-4 a card opened from the Apps drawer or a chat's Apps pill dropped its links
without a word (the card asked only the Apps tab for a host), and a drawer tile's link opened behind the drawer.

- iOS: the card asks its owner for its host (`RelayAppCardOwner.cardUIHost`, which every owner must answer). The drawer
  moves into the view of the screen on top before the browser is pushed (`RelayAppsDrawerRelayHost`
  `goUnderTheNextScreen`), so the push and the swipe back carry it; a card waits outside the window
  (`RelayAppCardPresenter.waitUnderTheLink`).
- Android: the drawer keeps itself when the root pauses for its own link (`RelayAppsDrawer.linkOpening`).
- A link whose surface has no host any more opens over the main screen (`RelayAppsLinks.fallback`) and the app's log
  says so (`kind: link`, `no_host`).
- A tile that is not interactive opens its app on a tap, as its manifest says; a widget opens it as a card from the
  drawer whatever `open_mode` says, an icon follows `open_mode`.

### Where each surface opened links (before → now)

iOS (`relay/widget-links-app`):

| Surface | Before | Now |
| --- | --- | --- |
| Chat widget (template or custom) | `controllerInteraction.openUrl` → Telegram's message-link opener (`OpenUrl.swift` `handleInternetUrl`: twitter/instagram/App Store hosts go to their apps; else the account's browser setting) | `ChatMessageWidgetBubbleContentNode.relayOpenLink` → `RelayLinkOpener.open` (installed in `RelayAgentHub.installHub`) |
| Apps-tab widget, Telegram renderer (`RelayNativeWidgets`) | `UIApplication.shared.open` (left Relay) | `RelayAppsUIHost.relayAppsOpenLink` → `RelayLinkOpener` |
| Apps-tab widget, web renderer (`RelayWidgetHost`) | nothing (`openExternal` unset) | only from a tap on a tile on screen, then `RelayLinkOpener` |
| Apps drawer's live widgets (`RelayAppsDrawerLive`) | nothing | only from a tap on a shown page, then `RelayLinkOpener` (`RelayAppsDrawerRelayHost.relayAppsDrawerOpenLink`) |
| App screen / card (`RelayAppPage` main-frame navigation out of the app) | `UIApplication.shared.open` (left Relay) | `openLink` → the host → `RelayLinkOpener`; `relay.openLink` added |
| Hub tile `{url}` (`RelayHubRelayHost.relayHubOpen`) | `BrowserScreen` always | `RelayLinkOpener` (in-app by default, `open` honoured) |
| Home Screen widget (`relay://home?key=` → `RelayHomeWidgets.openCard` → `relayHubOpen`) | as the Hub tile | as the Hub tile |

Android (`relay-widget-links`): see the Android branch's commit for its table (chat widgets `WidgetMedia.openLink`,
Hub/Home `RelayHubPanel.openLink`, apps `RelayAppScreen`/`RelayAppCard`); same API and marker.

Review fixes (the independent review, 2026-12-21): a web widget's link needs its tile on screen and the person
(their Open in rc-4, their tap since rc-4.1: a page parked off screen, or code on load, cannot open anything); both JS helpers drop an earlier marker
before adding theirs; the `details` check counts the URL as the runtime does (non-ASCII as percent-encoded bytes) and
refuses t.me hosts, which `openLink` refuses; the server drops a marker when `open` is given (`open` wins); iOS
encodes a non-ASCII URL instead of refusing it on iOS 15–16. Known break: a Relay build from before this, given a Hub
or Home card whose link is `tel:` or an app scheme, opens it as a web page that does not load.

Not a link surface: post-action buttons. Mattermost attachment actions are integrations (a callback to the bot),
Relay's approval replies are callbacks, and the only URL button Relay draws is its own `relay://home/add`
(`PostConverter.swift`), so bots cannot send Telegram-style URL buttons today; an attachment's `title_link` is a
message link and keeps Telegram's message-link handling.

### Skill

`skills/relay/references/inline-widgets.md` §9 (the default, when to opt out: only when the person asked for their
browser, or the link is a deep link into an app), with pointers from `hub.md`, `home-widgets.md` and `apps.md`; the
tool descriptions say the same (the `details` link schema, `relay_widget_post`'s guidance, `relay_hub_post` /
`relay_home_widget_post`'s `link`, the apps guidance).

### Tests

- Plugin: `tests/test_links.py` (modes, the marker, the `details` link, the helper, card links) and the suites it
  touches (`python3 -m unittest discover -s tests`).
- Server: `TestHubLinkOpen` and the new `TestHubValidation` cases (`mbp-test go`).
- iOS: `LinkOpenTests` and `LinkTapTests` in RelayAppsCoreTests (`mbp-test relayappscore`); Android: `LinkOpenTest`
  and `LinkTapRuleTest` in relay-agent.
- QA: `tools/relay_qa/scenarios/widgets/` (`link_opens_in_app`, `link_open_external`, `hub_tile_link_in_app`) on the
  `links-ios` lane, `scenarios/android/widget_links.py` on `links-android`; `widgets/tile-link-tap` (one tap, no dialog;
  a tile that opens a link on load opens nothing) and `widgets/card-drags` (ten drags each of the slider and the
  carousel, swipe to reply beside them). `widgets/card-fine-drags` uses 3 pt steps to exercise the interval between
  the two gesture thresholds. It requires a device agent that confirms the requested step.

## 10. Photo cards, calculator, fast images (Vladimir Anisimov, 2026-12-21; rc-4: plugin 0.34.0)

**rc-4 integration (relay/rc-4-vlad):** the templates, the image fetching and the custom-HTML images are taken; the
always-on «widget by default» guidance below is not: when a card is right stays with the GenUI guide (§8, generated
from genui-principles), whose eval this change does not move. Image URLs are https only and go through the SSRF guard
(§10.1). The text below is Vladimir's, as measured on his branch.

Owner's request: the bot rarely uses UI unless asked ("вставь картинки плиз"); image widgets like the Ozon product
cards take minutes; users want more useful interactive widgets at ChatGPT's level (a live deposit calculator). Work
on branch `relay/chat-ui-proactive` (from `relay/agent-phone`), plugin 0.32.0, skill 0.13.0.

What was wrong:

- The only always-present widget line (`relay_client.RELAY_HINT`) named `table / chart / steps` only; the fuller
  template guidance (`widget_templates.SHOW_HINT`) was added only when the turn matched `SHOW_RE` ("show me",
  "compare", "посчитай"…). In the lab profile (only relay toolsets, plugin tools deferred) the skill was not
  loadable, and `relay_widget_template`'s deferred catalog line was clipped at 80 characters, so a normal question
  never saw the template set or its arguments; the model had to `tool_describe` a 17 KB description first.
- Image cards had no template: the bot wrote custom HTML in `relay_widget_post`, fetching product images via
  `client_browser_eval` as base64 and emitting them as LLM tokens. Measured on the lab bot (deepseek-v4.1-flash,
  `127.0.0.1:8895/catalog.html`, "покажи товары карточками с фото прямо в чате"): **196 s, 16 API calls, 18 766
  output tokens, 9 evals, 2 widgets posted** (the first clipped, then reposted compact). The proactive prompt
  ("подскажи, какой тепловизор взять…") answered with text only.
- `relay_widget_post` accepted only data: images; profile 1 forbids remote images, so the model had to inline every
  byte itself.

What changed:

- **Always-on guidance.** `relay_client.RELAY_HINT` now says to answer with a widget by default for options,
  products, numbers, steps, changes or calculations (not only when asked). `relay_client.hint()` appends
  `widget_call_line()` (template names + exact arguments for `relay_widget_template` / `relay_widget_post` /
  `relay_widget_state`, and "call relay_widget_templates(name) first for the exact schema") beside the existing
  browser call line. `TEMPLATE_GUIDANCE`, `SHOW_HINT` and the deferred catalog's first sentence
  (`Relay does not render markdown tables: post a widget (table, cards, calculator).`, 79 chars) say the same.
  Every human Mattermost turn gets the hint (verified in Hermes `state.db` `api_content`; subagents and other
  platforms still skip it).
- **`cards`** (1-6 items, list or grid): `title`, optional `subtitle`/`detail`/`image`/`value`/`unit`/`badge`/`tone`/
  `url`; tapping a card opens its link through `TW.openLink`. The image field accepts `http(s)` URLs and workspace
  files — `_resolve_images` fetches them in parallel and embeds JPEG data URIs within the 32 KB widget budget
  (cards use max width 200 px, min budget 1.5 KB/image), so the model never writes base64. The 600 px height gate
  stays (`_fit_count` names how many items fit).
- **`calculator`**: client-side live controls allowed by profile 1 (custom div sliders with pointer events and
  `touch-action: pan-y`, toggle buttons, reset), 1-5 inputs, 0-2 toggles, optional named `let` expressions
  (evaluated in dependency order — written in any order), 1-3 outputs and an optional line/bar chart. Expressions
  are validated by a server-side parser (numbers, input/toggle/let names, `+ - * / % ^`, comparisons, ternary,
  `min max abs round floor ceil pow sqrt log exp`) and compiled to `Function` in the widget, where the helper
  functions are passed as parameters (the global-scope Function constructor cannot see widget helpers otherwise).
  No model round trip when the user drags: values, outputs and the chart recompute in the bubble. The example is a
  generic deposit calculator; loan/credit inputs work the same (lab: "Рассчитай ежемесячный платёж по кредиту…"
  produced a calculator with rate/term sliders).
- **Custom HTML images.** `widgets.resolve_html_images()` scans `<img src="…">` in `relay_widget_post` HTML; any
  `http(s)` or workspace-path src is fetched, shrunk and replaced by a data URI before the precheck (with the same
  32 KB budget split across images and named errors when an image cannot be fetched). `TG_WIDGET_GUIDANCE` says
  so; base64 in the model's call is no longer needed.
- **Horizontal swipe (follow-up from the lab chat):** `overflow-x:auto` does not pan in the native widget runtime.
  With the default `touch-action:auto` a horizontal drag on a widget goes to the chat (swipe-to-reply opens the
  post's thread); with `touch-action: pan-y` the widget receives the pointer events (no `pointercancel`) but
  `scrollLeft` stays 0. Moving the track's `left` from `pointerdown`/`pointermove`/`pointerup` does work. Added
  `cards` `layout: "carousel"`: 78%-wide cards, a `touch-action: pan-y` viewport, pointer drag with snap, prev/next
  buttons and dots, `object-fit: contain` so tall photos are not cropped, and card-link clicks suppressed after a
  drag. `TG_WIDGET_GUIDANCE`, `SKILL.md` and `references/inline-widgets.md` now state the rule (no `overflow-x:auto`;
  use `cards` carousel or a `pan-y` track moved with `left`); verified on the emulator (swipe and arrow taps) and
  the iPhone timeline widget was rebuilt with it. Plugin 0.33.0 / skill 0.14.0.
- **Why the next prompt (Samsung) broke again, and the hint fix:** the widget tools are deferred, so the model only
  sees the short turn hints, not `relay_widget_post`'s full description or the template schema until it asks for
  one; the lab profile also does not load the skill. The first fix added the carousel and the `overflow-x:auto` rule
  only to the tool descriptions/skill, so the model copied its earlier hand-written HTML carousel. Added the rule to
  the always-in-context `SHOW_HINT` and `widget_call_line()` (`cards` carousel for photo sequences/timelines, never
  `overflow-x:auto`; custom horizontal track needs `touch-action: pan-y` + JS `left`). Re-ran the same Samsung prompt:
  the agent called `relay_widget_templates` then `relay_widget_template`, posting a working 6-card carousel in 30.9 s
  (previously 61.3 s, custom HTML with `overflow-x:auto`); swiped it on the emulator. Plugin 0.34.0.
- **Client security unchanged:** templates still produce profile-1 HTML (no form controls, no network, theme
  variables only, 32 KB max, 1024-byte state); `calculator` uses the `Function` constructor the widget-sandbox
  profile already allows (conformance `js.eval`).

Measured on the same lab bot (deepseek-v4.1-flash-1214-abliterated, emulator `relay-local`, plugin 0.32.0):

| Scenario | Before | After |
| --- | --- | --- |
| proactive question about the catalogue (no "show" word) | text only, 40 s (qwen; no widget) | `cards` widget posted, 52 s (first attempt had a missing `data` arg and retried) |
| "покажи товары карточками с фото прямо в чате" | 196 s, 16 calls, 18 766 out tokens, 9 evals, 2 widgets | **35.5 s, 6 calls, 1 552 out tokens, 1 eval (image URLs), 1 `cards` widget with 5 photos (15 KB HTML)** |
| deposit question (no "покажи"/"посчитай" words) | — | `calculator` with sliders, toggle, live totals and growth chart |
| interaction on the emulator | — | rate slider drag 13% → 23% changes 1 138 032,48 → 1 255 863,77 ₽ and the chart axis; toggle off → 1 230 000 ₽ / 23%; reset returns to the initial values |
| "Спасибо, это всё!" | — | text only, 7.7 s, no widget |
| hotel question (no "show" word, another domain) | — | `cards` widget (4 items, budget filter), 36.8 s |
| loan question ("Рассчитай ежемесячный платёж…") | — | `calculator` with rate/term sliders, 55 s after two caption/schema retries |

Tests (Hermes plugin, `python3 -m unittest discover -s tests`): 646 tests, 15 skipped; new
`CardsAndCalculatorTests`, `HtmlImageTests`, `CalculatorRuntimeTests` (runs the generated calculator script in
Node: outputs 10 511,62 / +511,62 and a chart), `CarouselRuntimeTests` (swipe moves the track to -242 px, dots
follow, a click right after a drag opens no link, a tap opens it, prev returns to 0) and hint tests. The calculator template's script is larger than real
Telegram's 4 KB zlib limit (Relay draws it and precheck warns; the examples of all other templates stay within
4 KB). The lab profile has only relay toolsets, so the skill file was not in context there; the fixes live in the
plugin hints, which reach every turn, and in the skill for profiles that load it (skill 0.13.0). A phone snapshot in
the lab reports `no_browser`/`renderer_missing` (Playwright/mac renderer not installed); the widgets were verified
visually on the emulator instead.

### 10.1 rc-4 review: what was changed on integration

- **SSRF in the image fetch (fixed).** The plugin fetches every image URL the model writes (template `image` fields
  and `<img src>` in `relay_widget_post`), so the model, or a page it read, chose the address. Vladimir's branch
  widened it to `http://` (his test fetched `http://127.0.0.1:8895/a.png`) and the fetch followed redirects with
  `urllib`. Now everything goes through `relay_browser/safe_fetch.py`: https only, no credentials in the URL, the host
  is resolved and every address must be public (loopback, private, link-local with 169.254.169.254, CGNAT,
  multicast, reserved, IPv4 inside IPv6 refused), the connection goes to the checked address with TLS verifying the
  name (no DNS rebinding), redirects are followed by hand (at most 3, each hop checked the same way), at most 8 MB
  (Content-Length first, then the stream), 15 s in all and 8 s per wait, no environment proxies. Tests:
  `tests/test_safe_fetch.py`; checked live (a Wikimedia PNG fetched; `localtest.me`, `127.0.0.1.nip.io` refused).
- **«Widget by default» left out.** The `RELAY_HINT` line, `widget_call_line()` beside every turn, the proactive
  `TEMPLATE_GUIDANCE`/`SHOW_HINT` text and the new catalog sentence are not taken: when a card is right is the GenUI
  guide's (§8, from genui-principles, measured by `tools/relay-genui-eval`). Since the guide, the moment hints and
  the catalog line are unchanged, the eval's inputs are unchanged and it was not rerun. `cards` and `calculator`
  reach the model through the template tool's description and catalogue (every template is listed there), the
  skill and `references/inline-widgets.md`. The carousel / no-`overflow-x:auto` rule is in `relay_widget_post`'s own
  description, not in the turn hints (the paragraph above about `SHOW_HINT` and `widget_call_line()` describes
  Vladimir's branch).
- **Design system.** The cards and calculator CSS use `--sec` for secondary text and `--sep` for a disabled arrow, not
  the theme hint colour (GENU-019: contrast in dark); `tests/test_genui.py` checks every template.


## 11. Rows that open links, grouped and paged (rc-4, 2026-12-21)

Owner, about the stamps thread with Vitalik (0.29.6): «меня смущает … что агент вывел все списком и не использовал
возможности genui чтобы изобразить чуть более богато». He asked where to get stamps for the passport and then for 2GIS
routes; the bot sent three markdown messages with 99, 49 and 9 numbered route links and one `list` card (5 rows,
«Ещё 6»), posted twice.

**Why it chose text** (the session in the default profile's state.db, read only): its own reasoning at the 2GIS turn was
«A card? data-lookup → list max 8 items. Links in card values maybe not clickable. Text with markdown link…». So:
1. `list` rows could not carry a link or an action: markdown was the only way to keep 99 routes clickable;
2. a list drew at most 8 rows and turned the rest into a static «Ещё N» (the model had sent 11 rows and saw 5 + «Ещё 6»);
3. the guide said nothing about records with links or places, so the model weighed only those two limits;
4. the deferred-tool cost was small here (one `tool_search` + `tool_describe` before the first card).
The card was posted twice because the model tried to change the posted list in place (`post_id`, refused `not_live`)
and then posted the same card again.

**What changed** (generic, no special case):
- `list` rows: `link {url, open}` (the row opens it; the open modes of §9; › or ↗ at its end), `detail` (a second
  small line: hours), `group` (section headers), `action {id, label}` (a small button; the tap comes back as
  `row:<id>`, with the card-tap guidance); up to 60 rows, paged inside the card: a page fits the bubble and «Ещё N»
  shows the next (no hidden rows); `compare` options and `cards` items take the same link/open and action.
- The guide (Relay mechanics, regenerated from genui-principles 81ceac0, budget 2150 bytes): records with links or
  places → one list, all rows, a link per row, groups, it pages itself; text only for 1-3 or when asked.
- A card identical to one posted in the same place within 10 minutes is not posted again; `not_live` says the card is
  already in the chat.

**Checked**: the real model on relaybrowser, «где брать печатки пашпарта вандроўніка в Минске, дай ссылки на маршрут
в 2ГИС» → one `list` with 59 rows, 59 route links (open: app), 8 groups and a one-line reply (369 s, mostly research);
replayed into the lanes (`widgets/rc4-row-links`, `android/rc4-row-links`): grouped rows with ↗, «Ещё 52» pages inside
the card, a row's tap asks «Open this link?» with the 2GIS route; iOS and Android, light and dark. GenUI eval subset
(data-lookup, discover and their text neighbours, 10 cases): flow 10/10, widget hit 8/8, over-widget 0/2.

## 12. Acceptance flows (rc-4, added by the rc-4 QA coordinator 2026-12-21)

The cards are posted by the dev bot as the real model posted them (`tools/relay_qa/fixtures/rc4-widgets/`, SEED), then
looked at and used with real touches. The standard invariants apply (a tap inside a card never leaves the chat or
opens the thread; back from a page leaves the chat as it was).

**IW-F1.** the bot posts a live `calculator` (deposit: sliders, a toggle, totals, a chart) → the card draws with its
title, inputs and totals in ₽; the person drags the rate slider's thumb, or taps its track → the totals change in the
bubble with no model round trip → still true: the chat stays open on the DM (no thread opened, no swipe-back).
Scenarios `widgets/rc4-new-templates` (lane rc-fresh), `widgets/rc4-cards-lane`.

**IW-F2.** the bot posts `cards` with photos → each item shows its photo, title and price → still true: the card is
one message, the chat does not jump. Same scenarios.

**IW-F3.** the bot posts a `cards` carousel → the person swipes it sideways, or taps its › button → the next card comes
into view → still true: the chat stays on the DM (Telegram's swipe-to-reply does not take the card's drag away when
the card claims it). Same scenarios.

**IW-F4.** the bot posts a long `list` of places, grouped, with a route per row → the first page fits the bubble with
«Ещё N»; tapping «Ещё N» shows the next page inside the card → still true: no rows hidden, the card stays one message.
Scenarios `widgets/rc4-row-links` (lane rc-fresh), `widgets/rc4-rows-lane`.

**IW-F5.** the person taps a row of that list → its route opens at once, with no question (§9). Same scenarios.

**IW-F6.** the person drags the calculator's slider and the carousel sideways, ten times each → every drag is the card's →
still true: swipe to reply works from the card's title, a vertical drag from the slider scrolls the chat.
Slow drags in both directions change the percentage, and a back swipe from the title still works on a phone.
Scenarios `widgets/card-drags` and `widgets/card-fine-drags`.

**LINK-F1.** a widget's link with no `open` (§9) → the person taps it → the page opens at once in Relay's in-app
browser, Relay stays in front → still true: closing the browser returns to the same chat. Scenario
`widgets/link-opens-in-app`.

**LINK-F2.** a widget's link with `open: external` → the person taps it → the system browser opens at once →
still true: back in Relay the chat is as it was. Scenario `widgets/link-open-external`.

**LINK-F4.** the person taps a link in a bot's web tile (Apps drawer, Apps tab), also one the page opens after a short
fetch → Relay's in-app browser at once, no question. Scenario `widgets/tile-link-tap`.

**LINK-F5.** a tile's code opens links on load, or 3 s after a tap → nothing opens, nothing is asked → still true: the
app's log says why (`no_tap`, `late_tap`). Same scenario.

**LINK-F6.** from Apps (the drawer, the full tab), in a compact tile, a rich tile, an app's card and an app full screen,
the person taps `<a target="_blank">`, `<a>`, `relay.openLink` with no mode, `app` or `external` → the browser on top at
once → still true: closing it comes back to that tile, card or app. Scenarios `widgets/apps-browser-fixture`,
`widgets/apps-browser-owner`.

