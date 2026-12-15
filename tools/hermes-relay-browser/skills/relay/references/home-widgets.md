# Home Screen widgets: cards for the person's phone

A Home Screen widget is a card you make for the person that they put on their **phone's Home Screen** (iPhone and
Android; on the iPhone also the Lock Screen). Relay draws it natively in small, medium and large from a template and
its fields, and keeps it current from your updates or from the phone. Tools: `relay_home_widget_post`,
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
widget can show what an Apps widget fetches (`live`, below), but it does not show the Apps widget itself.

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
| `list` | rows: ≤ 8 of {label, value?, state? ok\|warn\|bad\|info} | the first row · value +N | title, the first 2 rows | 3–4 rows (medium), all 8 (large) |
| `note` | text (≤ 600 characters: lines, «• » bullets) and/or when (a time with its offset), caption?, tone? | the first line of text | title, the first lines | more lines (medium), the whole text (large); `when` as «через 25 мин» |
| `scoreboard` | sides: [{name ≤ 20, score 0–9999} × 2], caption? («Сет 2»), serving? 0\|1, step? 1–100 | «Мы 7 : 5 Они» | the names and scores | + ± buttons per side, the caption, the serving dot |

`when` is an ISO time with the person's offset: `2026-12-15T14:30:00+03:00` (a time without an offset is refused:
it is ambiguous). Numbers are written in full (1240, 2.5). There is no `chart` or `snapshot` template yet.

`visual` (optional): `{"icon": "📦"}` (one emoji, the topic at a glance), or `{"chart": "spark" | "ring" | "bars"}`
from a stat's spark, a progress percent or a list's numbers. `link`: what a tap opens (your chat by default, a post,
an app path, a URL).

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
- **The phone fetches it** (`live={app, widget, every?}`): an Apps widget of yours (widget-only is fine) that
  fetches the value (`relay.fetch`, or `relay.browse` in the person's session for a carrier's tracking page) on load
  and in `relay.widget.onRefresh` and calls `relay.widget.card({...this card's fields})`, as for a live Hub card
  (`references/hub.md`, "Live cards"). The widget shows when it was checked.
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
  100%**), or bind it `live={app: "parcels", widget: "dhl"}` to an Apps widget that `relay.browse`s the carrier's
  tracking page in the person's session. Then: "Виджет готов: нажмите «На экран «Домой»» под сообщением выше и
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
  [-5, -4, -4, -3, -2]}, visual={"chart": "spark"}` (**-3°C**, a spark of the day on medium), kept current as a live
  card or by a cron job every hour.
- **A short checklist**: `template="list", fields={title: "Купить", rows: [{label: "Молоко"}, {label: "Хлеб"},
  {label: "Сыр", state: "ok"}, …]}` (small: **Молоко +5**; large: all rows). Update a row's `state` as they tell
  you, and remove the card when the shopping is done.
