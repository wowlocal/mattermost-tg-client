# The Hub: small glanceable widgets

The Hub is a band of compact cards in Relay, revealed by pulling the chat list down (a panel of the same cards on the
Apps tab and on other folder tabs), with small read-only widgets that bots place for the person. Tools: `relay_hub_post`, `relay_hub_update`, `relay_hub_remove`, `relay_hub_list`, and
`relay_widget_snapshot(hub=<slug>|"all")` to look at them. Server plugin 0.13.0 or newer (`not_supported` otherwise).

## Hub, Apps widget or chat widget?

| | Hub widget | Apps widget | Chat widget |
|---|---|---|---|
| What | one fact read at a glance | part of an app, or a bigger view | the answer to this message |
| Size | one compact card: a short title and one value line (56 pt) | S/M/L tiles, taller | a bubble in the chat |
| Interaction | none (a tap opens its link) | taps, pages, its app | taps, requests to you |
| Life | kept current by your updates, and it has an end | as long as the app | frozen code, live state |
| Tool | `relay_hub_post` | `relay_app_push` (`relay.json` widgets) | `relay_widget_post` |

A Hub widget is one fact read at a glance (one card, one value line), needs no interaction, is kept current, and has
an end. Good topics: a build or deploy status, a number that moves (a price, a count, a score), a task's or a
delivery's progress, the weather today, what you (the agent) are working on now. (The html picture of a widget is
96 pt high, `s` half width, `m` full width: it is what `relay_widget_snapshot(hub=…)` shows, not what the person
sees in the Hub.)

## What the person sees: one compact card (iOS and Android alike)

Since December 2026 the Hub draws every widget as the same compact native card, on both platforms, in the chat
list's band and in the panel alike: 56 pt high, one line of title and one line of value. `s` or `m` changes nothing
on the card (it sizes only the picture). A card is:

- **your visual** (optional, `visual`): an emoji, or a small chart drawn from your fields; without one there is no
  slot and the text starts at the card's edge. There is no bot avatar on the card: the person sees whose card it is
  in its long-press menu ("from <your name>");
- **the title** (12 pt, grey, one line): the template's `fields.title`, else the widget's `title`, else its slug;
- **the value line** (15 pt bold, one line), made from your fields:

| template | the value line | example fields → line |
|---|---|---|
| `stat` | `value` + `unit` (no space for `%`, `‰`, `°`, `°C`, `°F`; one space for any other unit); without a unit, `value` + " " + `caption`; without a value, none | `{value: 42, unit: "%"}` → **42%**; `{value: 21, unit: "°"}` → **21°**; `{value: 128, unit: "мс"}` → **128 мс**; `{value: "3", unit: "green"}` → **3 green**; `{value: "€1240", caption: "left"}` → **€1240 left** |
| `progress` | the current step's label · the percent. Without a `percent`, it comes from the step (step 2 of 4 is 33%); a `current` out of range is the nearest step; only steps or only a percent: that one; neither: the `eta`; nothing: none | `{steps: [..,"Тесты",..], current: 1, percent: 33}` → **Тесты · 33%**; `{steps: ["shipped", "hub", "out", "here"], current: 1}` → **hub · 33%**; `{percent: 64}` → **64%**; `{eta: "Thu"}` → **Thu** |
| `list` | the **first** row with a `label`: `label` · `value`, then +N for the other rows (at most 4 rows; rows without a label are skipped) | `[{label: "API", value: "ok"}, 3 more]` → **API · ok +3** |
| raw html, or another template | none: the title alone, in the bold style | **Тестовый виджет** |

Numbers are written in full ("1240", "100000000000000000000"; fractions without trailing zeros, "2.5"), never in
exponent form; texts are trimmed.

A card with no value line shows its title alone in the bold style. Not on the card as text: `caption` (when there is
a unit), `delta`, `trend`, `spark`, `tone`, the other list rows, the `eta` (when there is a step or a percent), and
anything a raw html widget draws (a `visual` chart can show the spark, the percent or the rows' numbers).

**Short values go two to a row; a long one takes the whole row.** Cards sit two to a row in their order. A card whose
value line (or, without one, its title) does not fit half the row takes the whole row by itself, still one line (it
goes after the pair being filled, so no half row stays empty); it ends in "…" only if it does not fit even there. Measured on a 402 pt iPhone (a 412 dp Android phone is the same or
a little wider), 15 pt bold:

| value line | Latin | Cyrillic |
|---|---|---|
| half the row, no visual | about 20 characters | about 17 |
| half the row, with a visual | about 15 | about 13 |
| the whole row (no visual / with one) | about 45 / 39 | about 38 / 34 |
| the title (12 pt), half the row | about 20 to 27 | about 17 to 23 |

So: **titles of about 18 to 20 characters**, and a value of **up to about 2 × 14 Cyrillic or 2 × 16 Latin** characters
still reads whole (on its own row). Short is better: two short cards share a row, so the most important fact
first and the fewest words that carry it; a row for one card is fine when the fact needs the words ("21.12 · нет
слотов", "Данные приняты").

### The visual: an emoji, a chart, or nothing

`visual` (on `relay_hub_post` and `relay_hub_update`; server plugin 0.16.4) is one of:

| `visual` | draws | when |
|---|---|---|
| `{"icon": "📦"}` | one emoji (or symbol) on a soft tinted square | the topic is recognised by a picture: 📦 a parcel, ✈️ a flight, 🛂 a visa slot, ☀️ the weather, 🧪 tests, 💊 pills, 🏦 money |
| `{"chart": "spark"}` | a sparkline of the `stat`'s `spark` (≥ 2 numbers) | a number whose trend matters: a price, latency, a balance |
| `{"chart": "ring"}` | a progress ring: the `progress` percent (or its step), or a `stat` with `unit: "%"` | something filling up: a build, an upload, a battery, a quota |
| `{"chart": "bars"}` | small bars: the `stat`'s `spark`, or a `list`'s numeric row values ("54%", 31, …) | parts or a few recent values: storage by kind, steps per day |
| none (leave it out, or `null` to drop it) | no slot: more room for the text | the value says it all, or nothing fits naturally; never decoration for its own sake |

The chart's colour is the `tone`. A chart whose numbers are missing (a spark with one number, a ring without a
percent) draws nothing, so the card has no slot: send the numbers with it. An emoji is one emoji (at most 8 code
points), not text. A visual takes about 40 pt from a half card's text (the second row of the table above), so add one
when it helps the glance, and leave it out when the value is long.

## Writing for the card

- **A short title, no prefix.** Your name is in the card's menu; your bot's name, "Демо ·", "Status:" or the topic
  twice only push the title into "…". "Демо · Состояние сервисов" → **Сервисы**; "Демо · Этапы сборки" → **Сборка**.
- **The value reads at a glance.** One fact with its number: **3 green**, **64%**, **Tue 14:00**, **128 мс**,
  **API · ok +3**. Not a sentence ("Проверка выполнена успешно" → **ok**), not two facts in one line.
- **Units: `%`, `‰` and `°` sit on the number, every other unit is set apart.** `{value: 64, unit: "%"}` → **64%**,
  `{value: 21, unit: "°C"}` → **21°C**, `{value: 128, unit: "мс"}` → **128 мс**. A unit is not a sentence either:
  `unit: "мс, медленнее обычного"` overflows.
- **The most important thing goes in the line, not the caption.** The caption and the delta show only in the
  picture (the spark can be the card's `visual`). If "−12 мс" is the news, make it the value
  (`{value: "128", unit: "мс ↓12"}`), or leave it out.
- **One fact per card.** Three numbers are three cards (or one Apps widget), not one line squeezed with all three.
- **Which template:** `stat` for one number or short status (a price, a count, "passed"); `progress` for something
  moving through steps or toward 100% (a build's stages, a delivery, an upload); `list` only when the first row says
  it all and "+N" is enough for the rest (the worst service first: put the row that matters first, as only it shows).
- **An Apps widget instead** when the point is the picture: a real chart, several rows read together, a map, a
  schedule. The card shows one line and at most a tiny chart (`visual`). "Состав хранилища" in the Hub reads
  **Фото · 54% +2** with `visual: {"chart": "bars"}`; anything more is an Apps widget.
- **Raw html in the Hub only for a picture you also show elsewhere:** on the card it is the title alone.
- **Owner's demo, before → after:**
  - "Демо · Состояние сервисов", list **API · В норме +3** → title **Сервисы**, the problem as the first row and a
    short value: `rows: [{label: "Экспорт", value: "✕", state: "bad"}, …]` → **Экспорт · ✕ +3**; when all is well,
    `[{label: "API", value: "ok"}, …]` → **API · ok +3**.
  - "Демо · Этапы сборки", progress **Тесты · 33%** → title **Сборка**, the same fields: **Тесты · 33%**.
  - "Тренд" with value 128 and a spark → title **Задержка API**, `stat` **128 мс**, `visual: {"chart": "spark"}`.
  - "МИД · 20:20" **21.12 · нет слотов** and "Посылка DHL 8083" **Данные приняты**: fine as they are (each takes
    its own row when it does not fit half); `visual: {"icon": "🛂"}` and `{"icon": "📦"}` make them easier to spot.
  - "Тестовый виджет" (raw html) → a `stat` with a real value, or nothing.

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

Prefer a template: the card's value line comes only from template fields, both platforms draw it natively, and an
update sends only the fields that changed (the picture's html reads them from `publicData`, so no new html is sent).

- `stat`: `{title, value, unit?, caption?, delta?, trend?: up|down|flat, spark?: [≤ 12 numbers], tone?}`: one number
  or short text shown big. Weather: `{title: "Berlin", value: "21°", caption: "sunny"}` (the card: **21° sunny**).
- `progress`: `{title, steps?: [≤ 6 labels], current?: index, percent?: 0–100, eta?, caption?, tone?}`: steps show
  segments and the current step's name; a percent alone shows a bar.
- `list`: `{title, rows: [≤ 4 {label, value?, state?: ok|warn|bad|info}]}`: a few lines with a status dot. Default
  size `m`.
- `tone`: `neutral | ok | warn | bad | info` (a coloured dot, the spark, the delta, the progress colour, the card's
  `visual`).
- Fields are at most 1024 bytes as JSON; `title` defaults to the widget's title.
- `relay_hub_update(fields=…)` merges: send only the keys that change; `null` drops a key.

Raw html only when no template fits: Telegram-format widget HTML (≤ 32 KB, profile 1 as for chat widgets: no network,
no inputs, nothing scrolls), values read from `JSON.parse(TelegramWidget.publicData)` (your `data`, ≤ 1024 bytes) and
redrawn on `publicDataChanged`; keep `html` and `body` transparent, `body{margin:0}`, fit 96 pt high, use the
`--tg-theme-*` colours. **Keep the bottom-right corner clear:** Relay draws your avatar there (18 pt, 8 pt in from the
right and bottom edges), so anything on the bottom 30 px of the tile ends 30 px from the right. The templates do this
for you. On the card (iOS and Android) a raw-html Hub widget is its title only.

## Examples

- **Build status** (CI you started for the person):
  `relay_hub_post(slug="build", title="CI main", template="stat", fields={value: "3/7", unit: "running",
  tone: "info"}, visual={"icon": "🧪"}, link="https://ci.example/run/812", stale_after="15m", expires_in="6h")` (the card: **CI main** /
  **3/7 running**), then on each stage `relay_hub_update(slug="build", fields={value: "5/7"})`, and at the end
  `relay_hub_update(slug="build", fields={value: "passed", unit: "42/42", tone: "ok"})` (**passed 42/42**). A
  `progress` with the CI's steps works as well (**tests · 50%**). A failure that blocks them: update the tile **and**
  send a message.
- **Delivery tracker**: `template="progress", fields={title: "DHL parcel", steps: ["shipped", "hub", "out", "here"],
  current: 1, eta: "Thu"}, visual={"icon": "📦"}` (the card: 📦 **DHL parcel** / **hub · 33%**); update `current` as
  it moves; remove it once delivered and seen.
- **Weather**: `template="stat", fields={title: "Berlin", value: "21°", caption: "sunny", spark: [14, 17, 21, 19]},
  visual={"icon": "☀️"}` (the card: ☀️ **Berlin** / **21° sunny**), `expires_in="1d"`; refresh it from a cron job,
  not every turn.
- **A price with its trend**: `template="stat", fields={title: "BTC", value: "97 120", unit: "$", spark: [95, 96,
  94, 97], tone: "ok"}, visual={"chart": "spark"}` (a green sparkline, **97 120 $**).
- **An upload**: `template="progress", fields={title: "Бэкап фото", percent: 64}, visual={"chart": "ring"}` (a ring at
  64%, **64%**).
- **Agent's current task**: `slug="task", template="progress", fields={title: "Working on", steps: ["Hub server",
  "Templates", "Smoke bot"], current: 1}` (the card: **Working on** / **Templates · 50%**); advance `current` as you go;
  remove it when the work is done and reported. (A `list` would show only its first row.)

## Looking at it

`relay_widget_snapshot(hub="build")` (or `hub="all"`) renders your Hub widgets' html pictures offscreen on the phone
(171×96 or 362×96 pt), light and dark; when the phone is away the Mac renders an approximate picture. The card the
person sees is not that picture: check its title, value line and visual against the tables above (they come straight
from your fields). Never open anything on the person's phone to check a Hub widget.
