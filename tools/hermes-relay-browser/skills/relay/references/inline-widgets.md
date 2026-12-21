# Inline widgets: show what you mean

`relay_widget_template(name, data, caption)` posts a ready-made chat widget filled with your data: no HTML, no
script. It draws natively in the person's chat (light and dark, phone width) and comes back with a picture of how it
looks and a `text_fallback` (the same content as text). `relay_widget_templates()` lists the templates;
`relay_widget_templates(name)` gives one's schema, example data and an example caption. Wrong data posts nothing and
comes back with the errors, the schema and the example: fix it and call again. After two failed tries, answer in
text.

## 1. Show or tell?

**Show when showing beats telling — prefer a widget by default, without waiting to be asked for a picture.** Use a
template when one of these holds:

- **They ask to see it**: "show me", "draw", "visually", "compare them side by side", "what does it look like".
- **Options, products or items to choose from**: items with photos, prices or links (`cards`), attributes compared
  (`table`), even when they did not say "show" or "compare". Relay does not render markdown tables: never send one.
- **The answer is numbers or a trend**: numbers over time (`chart`), one item's facts or a metric (`details`), even
  unasked.
- **A calculation the person can adjust**: deposits, loans, savings, budgets, unit conversions, calorie or cost
  estimates (`calculator`; live sliders/toggles, computed outputs, optional chart — the formulas are expressions in
  the data, so nothing is hardcoded to one scenario).
- **You report a change you just made**: a file or settings you edited (`diff`), a layout or a list you changed
  (`before_after`).
- **A multi-step guide they will follow** (set up, migrate, release): `steps`.
- **A task that runs across turns** (`progress`), or **an answer you need from a short list** (`choice`).

For photos pass each image as an `https` (or `http`) URL or a workspace path in the data; the tool fetches, shrinks
and embeds it. Never write base64 bytes yourself.

Text, not a widget: small talk, thanks, a single fact or number, a short "how does X work", anything sensitive (an
error that worries them, money trouble). "How does the hand-off work?" is text unless they ask to see it. If they ask
for text, give text. One widget per reply.

| Don't | Do |
| --- | --- |
| "Thanks!" → a details card | "You're welcome." |
| A widget, then a reply that lists its rows again | The caption says the conclusion; the reply adds one short line: a next step or a question |
| A widget, then `[SILENT]` (or no reply) | One short line: a bare `[SILENT]` on a person's message posts an error |
| "Here it is:" as the caption | "Notes moved into the app list and Water is new." |
| Made-up numbers to fill a chart | Only values you read, ran or were told |

## 2. Caption and reply

- **The caption is your conclusion, in one sentence.** It shows under the widget, in the chat list, in search and in
  clients that draw no widgets. Static templates refuse a missing caption or one that only repeats the title. Live
  templates (progress, choice) keep their title or question, because a caption cannot change later.
- **Your reply does not repeat the caption or the rows.** Say only what the widget does not: the next step, or one
  question, in one short line. Always write that line: on a person's message a bare `[SILENT]` makes Hermes post a
  "returned only a silence marker" error instead, and an empty reply a "no response" error. `[SILENT]` is only for
  injected turns (a widget tap, an app event).

## 3. Which template

| They want to understand | Template | Notes |
| --- | --- | --- |
| A change to code | `diff` | `patch` takes `git diff` output as is (the reliable way); `lines` need a `+`, `-` or space in front of every line. At most ~30 lines: show the hunk that matters. |
| A change to settings | `diff` with `changes` | `[{key, before, after}]`; `before` absent = added, `after` absent = removed. Values show exactly as given. |
| Which files a change touched | `diff` with `files` | `[{path, mark: added/modified/deleted/renamed, added, removed}]`. |
| Products, places or other items with photos | `cards` | `items` 1-6 with `title`, optional `subtitle`, `detail`, `image` (URL or workspace path), `value`, `unit`, `badge`, `tone` (ok/warn/bad) and `url` (opens on tap); `layout: "grid"` for two columns (default is a compact list) or `layout: "carousel"` for large cards swiped sideways with prev/next arrows and dots (for a sequence; the only horizontal swipe that works — see §6) |
| A what-if or calculation the person can adjust | `calculator` | `inputs` 1-5 (numeric sliders with `min`, `max`, `step`, `value`, `unit`), optional `toggles` 0-2 (`value` true/false), optional `let` names, `outputs` 1-3 (`expr`, `unit`, `format: number|int`, `tone`, `signed`) and an optional `chart` (`kind: line` with `x` = a numeric input id and `n` over 0..value, or `kind: bar` with `labels` and `i`); expressions use `+ - * / % ^ ( ) ? :`, comparisons and `min max abs round floor ceil pow sqrt log exp`; everything recomputes live in the bubble with no model round trip; call `relay_widget_templates("calculator")` for the exact schema |
| A change to a layout, a list or a text | `before_after` | Plain string lists are compared for you (only before = removed, only after = added); your own `mark` wins. A screen layout is `rows`: a wireframe, rows of blocks with labels and relative widths `w`. |
| Where something is on a screen | `annotated` | An `image` with `callouts` (`x`, `y` as fractions 0..1), or a wireframe (`rows`) whose blocks carry a `note`. |
| Who talks to whom, in order | `sequence` | 2-4 `lanes`, `messages` `{from, to, label, style: "return"}`; a message to the same lane is a note. A long one is drawn compact by itself; if it still does not fit, the error says how many messages fit: merge, shorten or split and retry at once. |
| Stages a thing goes through | `flow` | `nodes` top to bottom, `via` labels the arrow into a node. |
| A guide or a history | `steps` | `status` done/current/todo/failed/skipped, or none for a numbered guide; `time` for a history. "How do I…", "set up…", "walk me through…": post the usual steps now (`current` on the step they are at), then ask what differs; do not ask first. |
| Options compared | `table` | Options are columns (at most 4 columns, ~40 characters across); `recommended` marks yours with ✓. |
| Magnitudes | `chart` (bar) | `labels` + `series[0].values`; `highlight` one bar (the others go grey), `target` draws a line; 2 series = before/after numbers. |
| A trend | `chart` with `kind: "line"` | 1-3 named series over `labels` (dates). |
| One object, or one metric and its trend | `details` | `value` (+ `trend` sparkline, `delta`), `status` with a tone, rows, an https `link` button. |
| A task you are doing | `progress` | Live: post once, update in place at milestones, end at `done` or `failed`. Give it a Stop button: `actions: [{"id": "stop", "label": "Stop"}]`. |
| A decision you need | `choice` | 2-5 options; `recommended` is the only filled button. `mode: "poll"` for a group vote (counted for you). |
| The lines an explanation is about | `code` | At most 28 lines; `start_line` keeps the file's numbers, `highlight` takes those numbers. |

Any template but `choice` can carry up to two **action buttons** (`actions`), for "here is what I would change:
[Apply] [Not now]". The first is the main one.

## 4. Good data

- **Short labels.** The bubble is about 320 px wide: wireframe blocks up to ~12 characters, bar labels and step
  titles up to ~30. Put the rest in `detail` or `note`. A bubble shows at most 600 px; the tool refuses taller data
  and says how much to cut.
- **Few items.** Keep what matters: the schema refuses more than a phone shows well.
- **Titles name the thing** ("Apps tab layout"), never the widget ("Before/after widget").
- **Language**: write the data in the person's language; the template's own words (Before/After, Done...) follow
  most of the text, or set `lang`.
- `note_tone: "warn"` marks the note as a warning (!).

Examples (each with the caption it needs):

```json
{"name": "before_after", "caption": "Notes moved into the app list and Water is new.",
 "data": {"title": "Apps tab layout",
  "before": {"rows": [[{"label": "Weather", "w": 2}, {"label": "Notes"}], [{"label": "Tracker"}, {"label": "Todo"}]]},
  "after":  {"rows": [[{"label": "Weather", "w": 2}], [{"label": "Tracker"}, {"label": "Todo"}, {"label": "Water"}]]}}}
```

```json
{"name": "sequence", "caption": "I ask the server, your phone takes the page, and I continue when you tap Done.",
 "data": {"title": "Handing the page over", "lanes": ["Bot", "Server", "Phone"], "messages": [
  {"from": "Bot", "to": "Server", "label": "hand_over(reason)"},
  {"from": "Server", "to": "Phone", "label": "push: take the page"},
  {"from": "Phone", "to": "Phone", "label": "person signs in, taps Done"},
  {"from": "Phone", "to": "Server", "label": "done", "style": "return"},
  {"from": "Server", "to": "Bot", "label": "[relay_browser] message", "style": "return"}]}}
```

```json
{"name": "table", "caption": "Push is instant and cheaper on battery; polling also works offline.",
 "data": {"title": "Two ways to sync", "columns": ["", "Push", "Polling"],
  "rows": [["Delay", "< 1 s", "up to 60 s"], ["Battery", "low", "medium"], ["Offline", "no", "yes"]],
  "recommended": 1}}
```

```json
{"name": "diff", "caption": "I turned on compact tiles and removed the old beta flag.",
 "data": {"title": "Settings", "changes": [{"key": "tiles", "before": "regular", "after": "compact"},
                                           {"key": "beta_flag", "before": true}],
  "actions": [{"id": "keep", "label": "Keep"}, {"id": "undo", "label": "Undo"}]}}
```

```json
{"name": "cards", "caption": "GW340 is the best value; P3 adds manual focus and macro for twice the price.",
 "data": {"title": "Thermal cameras for iPhone", "items": [
  {"title": "GOYOJO GW340", "subtitle": "256×192 · fixed focus", "value": "13 922 ₽", "badge": "Best value",
   "image": "https://example.com/gw340.jpg", "url": "https://example.com/gw340"},
  {"title": "Thermal Master P3", "subtitle": "256×192 · manual focus", "value": "35 020 ₽",
   "image": "https://example.com/p3.jpg", "url": "https://example.com/p3"}]}}
```

```json
{"name": "calculator", "caption": "At 5% over 12 months with monthly compounding, $10,000 grows to about $10,512.",
 "data": {"title": "Deposit growth",
  "inputs": [{"id": "amount", "label": "Starting amount", "value": 10000, "min": 1000, "max": 100000, "step": 1000, "unit": "$"},
             {"id": "rate", "label": "Annual rate", "value": 5, "min": 1, "max": 15, "step": 0.25, "unit": "%"},
             {"id": "months", "label": "Term", "value": 12, "min": 1, "max": 60, "step": 1, "unit": "mo", "format": "int"},
             {"id": "monthly", "label": "Monthly top-up", "value": 0, "min": 0, "max": 2000, "step": 50, "unit": "$"}],
  "toggles": [{"id": "cap", "label": "Monthly compounding", "value": true}],
  "let": {"r": "rate/1200", "g": "pow(1+r,months)",
          "dep": "cap ? amount*g + monthly*(g-1)/r : amount + monthly*months + amount*r*months + monthly*r*months*(months-1)/2"},
  "outputs": [{"label": "Balance at the end", "expr": "dep", "unit": "$"},
              {"label": "Interest earned", "expr": "dep - (amount + monthly*months)", "unit": "$", "tone": "ok", "signed": true}],
  "chart": {"x": "months", "unit": "$", "series": [{"label": "With interest", "expr": "cap ? amount*pow(1+r,n) + monthly*(pow(1+r,n)-1)/r : amount + monthly*n + amount*r*n + monthly*r*n*(n-1)/2", "area": true}]}}}
```

```json
{"name": "choice", "data": {"question": "Which layout should I apply?", "recommended": "wide", "options": [
  {"id": "compact", "label": "Compact", "detail": "4 small tiles"},
  {"id": "wide", "label": "Wide", "detail": "Weather full width"}]}}
```

## 5. After posting

- **Look at the picture** that comes back (light and dark). Wrong or cut off? Fix the data and post again (say
  which one is current). `rendered_on: mac` means the phone was away: the layout is right, fonts may differ.
- **A tap on a choice or a button** arrives as `[relay_widget] … tapped … choice:<id>` (or `act:<id>`). The card
  already shows the answer and takes no more taps: just act on it. If they answer in text instead, close the card:
  `relay_widget_template(name="choice", post_id=<post>, data=<same data + "closed": "Answered in the chat">)`, or for
  another template's buttons `data={"closed": "Answered in the chat"}`.
- **Progress**: update the same post (`post_id`, the whole new data) at each milestone; never post a second card for
  the same task. A Stop tap arrives as `act:stop`: stop the work, then set `status` to `paused` or `failed` with a
  `status_text`.
- **Polls** count themselves; read the counts with `relay_widget_state` when asked.
- `preview: true` renders on your Mac and posts nothing: use it for images and diagrams you are unsure about.

## 6. When to write custom HTML instead

Use `relay_widget_post` (the full widget format) only when no template fits: a game, a custom visual (a gauge, a
calendar). Start from the template look (`relay_widget_templates(name)` → its example, posted with
`preview: true`) and keep its rules: theme colours only, phone width, no native inner scroll, status never by colour alone,
the caption as the conclusion. `overflow-x:auto` does not pan in Relay widgets: a horizontal strip with default
`touch-action` hands the swipe to the chat (swipe-to-reply/back), and with `touch-action: pan-y` alone it still does not
scroll. For a horizontal carousel set `touch-action: pan-y` on the viewport and move the track from `pointerdown` /
`pointermove` / `pointerup` with `left` (not `scrollLeft`); or use `cards` with `layout: "carousel"`. Images in the HTML may be `http(s)` URLs or workspace paths: the tool fetches, shrinks
and embeds them as data URIs (within the 32 KB widget budget), so never write base64 bytes yourself.

## 7. Clients without widgets

Relay on iOS draws widgets natively, and Relay on Android draws them too, but there a tap that asks you (a choice, a
button) does not reach you yet: the card tells them to answer in the chat, so read their text answer and close the
card. Other Mattermost clients show only the caption (a choice's caption lists its options), so when everyone must see
the content, put the gist in the caption.
