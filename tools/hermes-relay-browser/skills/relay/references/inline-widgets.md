# Inline widgets: show what you mean

`relay_widget_template(name, data, caption)` posts a ready-made chat widget filled with your data: no HTML, no
script. It draws natively in the person's chat (light and dark, phone width) and comes back with a picture of how it
looks and a `text_fallback` (the same content as text). `relay_widget_templates()` lists the templates;
`relay_widget_templates(name)` gives one's schema, example data and an example caption. Wrong data posts nothing and
comes back with the errors, the schema and the example: fix it and call again. After two failed tries, answer in
text.

## 1. Show or tell?

**Show when showing beats telling.** Use a template when one of these holds:

- **They ask to see it**: "show me", "draw", "visually", "compare them side by side", "what does it look like".
- **The answer is rows or numbers**: a comparison of options (`table`), numbers over time (`chart`), one item's facts
  (`details`), even when they did not say "table" or "chart". Relay does not render markdown tables: never send one.
- **You report a change you just made**: a file or settings you edited (`diff`), a layout or a list you changed
  (`before_after`).
- **A multi-step guide they will follow** (set up, migrate, release): `steps`.
- **A task that runs across turns** (`progress`), or **an answer you need from a short list** (`choice`).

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

Use `relay_widget_post` (the full widget format) only when no template fits: a game, a calculator, a custom visual (a
gauge, a calendar). Start from the template look (`relay_widget_templates(name)` → its example, posted with
`preview: true`) and keep its rules: theme colours only, phone width, no inner scroll, status never by colour alone,
the caption as the conclusion.

## 7. Clients without widgets

Relay on iOS draws widgets natively, and Relay on Android draws them too, but there a tap that asks you (a choice, a
button) does not reach you yet: the card tells them to answer in the chat, so read their text answer and close the
card. Other Mattermost clients show only the caption (a choice's caption lists its options), so when everyone must see
the content, put the gist in the caption.
