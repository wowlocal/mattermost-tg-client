# The Hub: small glanceable widgets

The Hub is a pull-down panel in Relay (pulled down on the chat list or the Apps grid) of small read-only tiles that
bots place for the person. Tools: `relay_hub_post`, `relay_hub_update`, `relay_hub_remove`, `relay_hub_list`, and
`relay_widget_snapshot(hub=<slug>|"all")` to look at them. Server plugin 0.13.0 or newer (`not_supported` otherwise).

## Hub, Apps widget or chat widget?

| | Hub widget | Apps widget | Chat widget |
|---|---|---|---|
| What | one fact read at a glance | part of an app, or a bigger view | the answer to this message |
| Size | fits 96 pt: `s` = half width × 96 pt, `m` = full width × 96 pt | S/M/L tiles, taller | a bubble in the chat |
| Interaction | none (a tap opens its link) | taps, pages, its app | taps, requests to you |
| Life | kept current by your updates, and it has an end | as long as the app | frozen code, live state |
| Tool | `relay_hub_post` | `relay_app_push` (`relay.json` widgets) | `relay_widget_post` |

A Hub widget fits in 96 pt, is read at a glance, needs no interaction, is kept current, and has an end. Good
topics: a build or deploy status, a number that moves (a price, a count, a score), a task's or a delivery's progress,
the weather today, what you (the agent) are working on now.

## Rules

- **Never mirror an Apps widget into the Hub.** If the person has it in Apps, it is already there.
- **The Hub never notifies.** Nothing pings when a widget changes. If the person must act (a build failed and blocks
  them, a delivery needs a signature), send a message as well.
- **One widget per topic.** The slug is the topic (`build`, `delivery`, `weather`, `task`). Update it with
  `relay_hub_update` instead of posting again; posting the same slug replaces it in place (it keeps its position).
- **At most 2–3 widgets of yours** unless the person asks for more (6 per bot and 24 per person are hard limits:
  `hub_full` lists your slugs). Check `relay_hub_list` before starting a new topic.
- **A full Hub is not a reason to refuse.** `hub_full` comes back with `your_tiles` (your own tiles, stalest first,
  each with when it was last updated) and `stalest`: replace your own stalest tile without asking the person
  (`relay_hub_remove` it, then post again), or `relay_hub_update` one of yours that is about the same topic. Never
  remove another bot's tiles; if none of the tiles are yours, tell the person in one line.
- **Give it an end.** `expires_in` (e.g. `"6h"` for a deploy, `"1d"` for today's weather) or `relay_hub_remove` when
  the topic is over (the delivery arrived and the person saw it). `stale_after` dims the tile when you stop updating.
  A post without `expires_in` now ends in 1 day by itself (the result says so); `permanent: true` only for a tile
  that truly never ends. Give `stale_after` too when you will keep it updated.
- **Respect the person's controls.** `muted: true` on a write: they muted your Hub widgets; it is stored, not shown;
  do not post more and do not mention it unless they ask. `removed_by_person`: they removed that widget; do not bring
  it back unless they ask for it again (then `after_removal: true`).
- **Showing only when it matters.** A widget that is useful only at certain times (a meeting soon, rain likely, a
  task that needs the person) takes `relevance` (rules) in `relay_hub_post`, or scenes for a set of your widgets:
  `references/relevance.md`, "The Hub". Without it the widget is always a candidate.
- **Temporary, glanceable status, kept true.** The Hub is for status that matters for a while and is read at a
  glance. Update the same tile from what you verified (the CI's answer, the tracking page, the person's own update),
  never from your own estimate: an ETA that has passed is not completion. Say "done" only once it is done.
- **Update in place; re-post only for a new shape.** When the new status still fits the tile's template (a percent
  that moved, a step that advanced, a new caption), `relay_hub_update(slug, fields=…)`. Post the same slug again
  (`relay_hub_post`) only when the template must change, e.g. a `progress` that ends as a `stat` "passed": that sends
  new html.
- **Remove it once the topic is done and the person knows.** When the build is shipped, the parcel delivered, the
  task reported, and the person has seen it (they said so, or you told them), `relay_hub_remove`. Do not leave a
  finished tile behind for `expires_in` to clear.
- **Updates are cheap but not a stream.** At most one data update per 2 s per widget (the tool waits once for a short
  limit). Send the newest value only; a glance does not need every tick.

## Templates (preferred) vs raw html

Prefer a template: it is legible at both sizes in light and dark, Android draws it natively, and an update sends only
the fields that changed (the tile's html reads them from `publicData`, so no new html is sent).

- `stat`: `{title, value, unit?, caption?, delta?, trend?: up|down|flat, spark?: [≤ 12 numbers], tone?}`: one number
  or short text shown big. Weather: `{title: "Berlin", value: "21°", caption: "Sunny · H 24° L 13°"}`.
- `progress`: `{title, steps?: [≤ 6 labels], current?: index, percent?: 0–100, eta?, caption?, tone?}`: steps show
  segments and the current step's name; a percent alone shows a bar.
- `list`: `{title, rows: [≤ 4 {label, value?, state?: ok|warn|bad|info}]}`: a few lines with a status dot. Default
  size `m`.
- `tone`: `neutral | ok | warn | bad | info` (a coloured dot, the spark, the delta, the progress colour).
- Fields are at most 1024 bytes as JSON; `title` defaults to the widget's title.
- `relay_hub_update(fields=…)` merges: send only the keys that change; `null` drops a key.

Raw html only when no template fits: Telegram-format widget HTML (≤ 32 KB, profile 1 as for chat widgets: no network,
no inputs, nothing scrolls), values read from `JSON.parse(TelegramWidget.publicData)` (your `data`, ≤ 1024 bytes) and
redrawn on `publicDataChanged`; keep `html` and `body` transparent, `body{margin:0}`, fit 96 pt high, use the
`--tg-theme-*` colours. **Keep the bottom-right corner clear:** Relay draws your avatar there (18 pt, 8 pt in from the
right and bottom edges), so anything on the bottom 30 px of the tile ends 30 px from the right. The templates do this
for you. Android shows a raw-html Hub widget as its title only.

## Examples

- **Build status** (CI you started for the person):
  `relay_hub_post(slug="build", title="CI main", template="stat", fields={value: "running", caption: "step 3 of 7",
  tone: "info"}, link="https://ci.example/run/812", stale_after="15m", expires_in="6h")`, then on each stage
  `relay_hub_update(slug="build", fields={value: "passed", tone: "ok", caption: "42 tests, 3 min"})`. A failure that
  blocks them: update the tile **and** send a message.
- **Delivery tracker**: `template="progress", fields={title: "DHL parcel", steps: ["shipped", "hub", "out", "here"],
  current: 1, eta: "Thu"}`; update `current` as it moves; remove it once delivered and seen.
- **Weather**: `template="stat", fields={value: "21°", caption: "Sunny · H 24° L 13°", spark: [14, 17, 21, 19]}`,
  `expires_in="1d"`; refresh it from a cron job, not every turn.
- **Agent's current task**: `slug="task", template="list", fields={title: "Working on", rows: [{label: "Hub server",
  value: "done", state: "ok"}, {label: "Templates", state: "info"}, {label: "Smoke bot"}]}`; update rows as you go;
  remove it when the work is done and reported.

## Looking at it

`relay_widget_snapshot(hub="build")` (or `hub="all"`) renders your Hub widgets offscreen on the phone at their real
tile size (171×96 or 362×96 pt), light and dark; when the phone is away the Mac renders an approximate picture. Never
open anything on the person's phone to check a Hub widget.
