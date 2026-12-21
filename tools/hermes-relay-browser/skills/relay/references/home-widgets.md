# Home Screen widgets: cards for the person's phone

A Home Screen widget is a card you make for the person that they put on their **phone's Home Screen** (iPhone and
Android; on the iPhone also the Lock Screen). Relay draws it natively in small, medium and large from a template and
its fields, and keeps it current from your updates (the phone does not refresh it itself yet). Tools: `relay_home_widget_post`,
`relay_home_widget_update`, `relay_home_widget_remove`, `relay_home_widget_list`. Server plugin 0.18.0 or newer
(`not_supported`, "update the server plugin", otherwise).

Use it when the person asks for a widget on the Home Screen: «сделай виджет на домашний экран», «виджет на экран
«Домой»», «виджет на рабочий стол телефона», "a home screen widget", or for something they want to see without
opening Relay: a parcel's status, notes for the next meeting, a pickleball scoreboard, the weather, a short checklist.

## Home Screen widget, Hub card or Apps widget?

| | Home Screen widget | Hub card | Apps widget |
|---|---|---|---|
| Where | the phone's Home Screen (and Lock Screen), outside Relay | the band and panel inside Relay | the Apps tab inside Relay |
| Who places it | the person, from the widget gallery | you | you (the app's `relay.json`) |
| What | one topic: small = one fact, medium/large = more | one fact, one line | anything: taps, pages, charts |
| Life | until removed (no default end) | temporary, with an end | as long as the app |
| Tool | `relay_home_widget_post` | `relay_hub_post` | `relay_app_push` |

"Виджет на домашний экран" is never a Hub card: the Hub is inside Relay. Glanceable status for while the person is
in Relay is a Hub card; something interactive or rich (a real chart, a map, a form) is an Apps widget. A Home Screen
widget never shows an Apps widget, and in this version it cannot be bound to one (`live` is refused, below).

## How the person adds it (only they can)

`relay_home_widget_post` makes the card and, for a new card (or one the person asked back), the server posts a short
message from you in this chat, «📦 Посылка DHL — виджет для экрана «Домой»», with Relay's **«На экран «Домой»»** button under it. The
button opens a sheet with a preview and the steps. Your answer tells the person how to add it, in one sentence (the
result's `how_to_add`): tap «На экран «Домой»» under the message about the widget for the steps; on the Home Screen
long-press an empty spot → «Править» (Edit) → «Добавить виджет» (Add Widget) → Relay → add it, then long-press the new
widget → «Изменить виджет» (Edit Widget) → «Виджет» and pick the card (a new Relay widget never picks a card by
itself). Say the card's title so they find it in that list. **Never say it was added
or that it is on their screen**: iOS and Android let only the person add a widget, and you cannot see whether they
did. Replacing a card (posting its slug again) posts no second message; `announce: true` only when the person asks
for the button again, `announce: false` when they need no message at all.

## Templates

Fields are at most 2048 bytes as JSON. `title` in fields defaults to the card's title. `tone` is neutral, ok, warn,
bad or info (the colour of the value and the visual). Each template has a one-line value (the small widget, the Lock
Screen, `relay_home_widget_list`'s `line`):

| template | fields | the line | small | medium / large |
|---|---|---|---|---|
| `stat` | value, unit?, caption?, delta?, trend? up\|down\|flat, spark? (≤ 12 numbers), tone? | value + unit (no space for `%`, `‰`, `°`, `°C`, `°F`), else value + caption | title, the big value | + the spark chart, the caption |
| `progress` | steps? (≤ 6 labels), current? (index), percent? 0–100, eta?, caption?, tone? | current step · percent (from the step when not given), else the eta | title, step, a ring | + every step with ✓, the eta |
| `list` | rows: ≤ 8 of {label, value?, state? ok\|warn\|bad\|info, id?, detail?, lat?, lon?, link?}; bind?, action?, row_state? (below: ≤ 30 rows then) | the first row · value +N | title, the first 2 rows | 3–4 rows (medium), all 8 (large) |
| `note` | text (≤ 600 characters: lines, «• » bullets) and/or when (a time with its offset), caption?, tone? | the first line of text | title, the first lines | more lines (medium), the whole text (large); `when` as «через 25 мин» |
| `scoreboard` | sides: [{name ≤ 20, score 0–9999} × 2], caption? («Сет 2»), serving? 0\|1, step? 1–100 | «Мы 7 : 5 Они» | the names and scores | + ± buttons per side, the caption, the serving dot |

`when` is an ISO time with the person's offset: `2026-12-15T14:30:00+03:00` (a time without an offset is refused:
it is ambiguous). Numbers are written in full (1240, 2.5). There is no `chart` or `snapshot` template yet.

`visual` (optional): `{"icon": "📦"}` (one emoji, the topic at a glance), or `{"chart": "spark" | "ring" | "bars"}`
from a stat's spark, a progress percent or a list's numbers. `link`: what a tap opens (your chat by default, a post,
an app path, a URL). A URL opens in Relay's own browser; `{url, open: "external"}` (the person asked for their
browser) or `{url, open: "app"}` (a deep link into an installed app, also `tel:` or an app's scheme) opts out
(inline-widgets.md §9).

## Home Screen list: items near you, actions, links

A `list` card can do more than show rows: the phone works with them by itself (server plugin 0.26.0; older servers
refuse the new keys). Each row may carry `id` (a-z, 0-9, `-`, `_`; made from the label when you leave it out),
`detail` (a second line: the address, the hours, ≤ 96 characters), `lat`/`lon` and `link` (what a tap on that row
opens: a URL, or `{url, open?, fallback?}`; `fallback` is an https page for when an app link cannot open). Then:

- **`bind`** `{sort?: "distance" | "none", filter?: {<key>: value}, limit?: 1–8, show?: ["distance", "walk"]}`: the
  phone sorts the rows by its own distance to them, hides the rows whose `row_state` does not match `filter`
  (`{done: false}`: only the ones not marked yet), draws `limit` of them, and shows the distance and the walking
  minutes. **The person's location never reaches you**: you cannot read it, so never say how far they are. The phone
  asks them for location the first time (the system prompt); ask nothing else.
- **`action`** `{type: "toggle", key, label, on_label?}` or `{type: "counter", key, label, step?, min?, max?}`: a
  button on each row (the label ≤ 16 characters: «Уже есть», «Куплено», «+1»). The person's taps are kept on the
  phone until the server has them (offline too, each tap once), and come back to you as `row_state`
  (`{<row id>: {<key>: value}}`) and as `marks` in `relay_home_widget_list` (a toggle's rows `on` and `off`, a
  counter's `values`). Undo is a second tap.
- With `bind` or `action` a list takes up to 30 rows and 6144 bytes (else 8 and 2048); every row needs its `id`.
  **Keep the ids** when you update rows (`relay_home_widget_update(fields={rows: [...]})`): the person's marks are
  kept by id, and a replace (posting the slug again) keeps `row_state` unless you send one.
- **Same rows as a chat `list` card, one difference.** A row's `link` is the same `{url, open}` in both (inline-widgets.md;
  a chat card also takes `fallback` and opens it in place of an app's scheme, since it opens https only). `action`
  differs: here it is one for the whole card, the phone keeps each row's mark and you read them back as `row_state`;
  in a chat `list` it is per row, `{id, label}`, and each tap comes to you as `row:<id>`.
- Coordinates come from the person, a page, or `relay_geocode(queries, city?, country?)` (OpenStreetMap; it says
  which addresses it could not find): **never guess a coordinate**, and check each `display_name` is the right city.

Examples:

- **The nearest of a set of points, with a mark** («виджет: ближайшая точка из этого списка, и чтобы отмечать, где
  уже был»): geocode the addresses, then `relay_home_widget_post(slug="stamps", title="Печати рядом",
  template="list", visual={"icon": "📍"}, fields={rows: [{id: "kupala", label: "Музей Купалы", detail: "ул. Янки
  Купалы, 4", lat: 53.9058, lon: 27.5602, link: {url: "https://2gis.ru/directions/tab/pedestrian/points/%7C27.5602%2C53.9058",
  open: "app"}}, …], bind: {sort: "distance", filter: {done: false}, limit: 3, show: ["distance", "walk"]},
  action: {type: "toggle", key: "done", label: "Уже есть", on_label: "Есть"}})`. The small widget shows the nearest
  place not marked and its walking minutes; a tap on a row opens the walking route in 2GIS (its site when the app is
  not installed). The link is ready as written (2GIS's own universal link: `tab/pedestrian` is on foot, the empty
  start before `%7C` is the person's location, lon before lat): no need to search for the format. Any map works
  the same way (a Yandex Maps or Apple Maps route URL as the row's `link`).
- **A checklist with a toggle** («список покупок на экран, чтобы вычёркивать»): `fields={rows: [{label: "Молоко"},
  {label: "Хлеб"}], action: {type: "toggle", key: "done", label: "Купил"}, bind: {filter: {done: false}}}`: a bought
  row disappears; `marks.on` tells you what is bought.
- **A counter list** («считать стаканы воды и кофе»): `fields={rows: [{label: "Вода"}, {label: "Кофе"}], action:
  {type: "counter", key: "cups", label: "+1", max: 20}}`; `marks.values` are the counts. Reset only when they ask
  (`fields={row_state: null}`).

## Write for each size

- **Small shows one fact**: the title and the line. Put the most important fact in the line: the step and percent,
  the score, the first line of the note, the value with its unit. No prefix in the title ("Посылка DHL", not
  "Виталик · статус посылки DHL"); about 18 characters show whole.
- **Medium and large show more** of the same topic: the steps of a parcel, more rows, the whole note, the ± buttons.
  Order rows and lines by importance: the first ones are what a small widget and the Lock Screen show.
- **One topic per card** (its slug: `parcel`, `meeting`, `pickleball`, `weather`, `todo`). Update it rather than
  posting a new one; `relay_home_widget_list` before starting another topic. At most 8 cards of yours.

## Keeping it current

- **Your updates**: `relay_home_widget_update(slug, fields={...only the keys that change})`. The server merges them
  at the top level and keeps the rest (a null drops a key), so the person's scores and anything you did not send
  stay. A cron job that checks the source and updates the card is the usual way for a value only you can reach.
  Update from verified status only (the carrier's page, the calendar, the person), never your own estimate.
- **No live binding yet**: the phone does not refresh a Home Screen card itself in this version, so `live` is refused
  (`bad_args`, "live is not supported for Home Screen widgets yet"). Never promise the person that the phone keeps it
  current: your updates (a cron job) are the only way.
- The widget's footer shows the data's own time («Обновлено в 14:05»); `stale_after` turns it the warning colour when
  your updates stop.

## Rules

- **No secrets on a widget.** It shows on the Home Screen and the Lock Screen, where anyone near the phone sees it:
  no codes, passwords, card numbers, balances or private messages unless the person asks for exactly that.
- **Never claim it was added.** Tell the person how to add it (`how_to_add`) and leave it to them.
- **Respect removals.** `removed_by_person` on a write: they removed that widget; do not bring it back unless they
  ask (then `after_removal: true`).
- **Remove it when the topic is over and the person agrees**: the parcel arrived, the meeting passed, the game ended
  (`relay_home_widget_remove`; a widget they placed then says it was deleted, and they take it off the screen).
  Ask first: they placed it on their screen.
- **A scoreboard's scores are the person's.** They score with ± on the widget; change the caption («Сет 2»), the
  serving side or the names with `relay_home_widget_update` (sides given without scores keep the scores), and never
  send scores unless they ask for a reset.

## Examples

- **Parcel status** («сделай виджет на домашний экран со статусом посылки DHL 1234») is always a **`progress`** card
  with the carrier's stages as `steps` (not a `note`: the steps, the bar and the percent are what the person reads at a
  glance; the tracking number and the city go into `caption`):
  `relay_home_widget_post(slug="parcel", title="Посылка DHL", template="progress", fields={steps: ["Отправлена",
  "Сортировка", "В пути", "Доставлена"], current: 2, eta: "завтра"}, visual={"icon": "📦"}, stale_after="6h")`
  (small: 📦 **Посылка DHL** / **В пути · 67%**; large: the four steps with ✓). Keep it current with a cron job
  that checks the carrier and calls `relay_home_widget_update(slug="parcel", fields={current: 3})` (**Доставлена ·
  100%**). Then: "Виджет готов: нажмите «На экран «Домой»» под сообщением выше и
  поставьте его на экран." Remove it after delivery, when they agree.
- **Next meeting notes** («заметки к следующей встрече»): `relay_home_widget_post(slug="meeting", title="Встреча с
  Анной", template="note", fields={text: "Повестка: бюджет Q1\n• риски\n• сроки", when: "2026-12-15T14:30:00+03:00",
  caption: "Переговорка 3"})` (small: the title and «Повестка: бюджет Q1»; medium: «через 25 мин» and the lines). A
  cron job before each meeting updates `text` and `when` from the calendar.
- **Pickleball scoreboard** («сделай табло для пиклбола»): `relay_home_widget_post(slug="pickleball",
  title="Пиклбол", template="scoreboard", fields={sides: [{name: "Мы", score: 0}, {name: "Они", score: 0}],
  caption: "Сет 1"})` (**Мы 0 : 0 Они**; the person taps + and − on the medium widget). Next set:
  `relay_home_widget_update(slug="pickleball", fields={caption: "Сет 2"})` keeps the scores; a reset only when they
  ask (`fields={sides: [{name: "Мы", score: 0}, {name: "Они", score: 0}]}`).
- **Weather**: `template="stat", fields={title: "Москва", value: -3, unit: "°C", caption: "снег к вечеру", spark:
  [-5, -4, -4, -3, -2]}, visual={"chart": "spark"}` (**-3°C**, a spark of the day on medium), kept current by a cron
  job every hour.
- **A short checklist**: `template="list", fields={title: "Купить", rows: [{label: "Молоко"}, {label: "Хлеб"},
  {label: "Сыр", state: "ok"}, …]}` (small: **Молоко +5**; large: all rows). Update a row's `state` as they tell
  you, and remove the card when the shopping is done.
