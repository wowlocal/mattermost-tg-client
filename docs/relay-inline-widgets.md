# Relay inline widgets: templates the bot fills with data

Status: built (2026-12-05), branch `relay/inline-widgets` (from `relay/agent-browser`). Owner's request: "we also need
to add common inline widgets to agent so it can express itself while explaining changes visually when user asks in
chat. he can show what he means. build inline widgets alongside this redesign that would be in relay skills".

A bot explaining something visually should not write widget HTML each time. Telegram's own model loop does the same
(`~/prototypes/relay-3d/loom-study.md` §3): ready-made templates filled with data for the common shapes, a preview,
and a gate. Here the templates produce ordinary Telegram-format chat widgets (`docs/relay-telegram-widgets.md`), so
they render natively in Relay's bubble (twidget), in real Telegram, and in the Mac preview.

## 1. The set (14)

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

## 8. 2026-12-21: proactive widgets, photo cards, calculator, fast images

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
