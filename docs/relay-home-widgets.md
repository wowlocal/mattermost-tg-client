# Home Screen widgets that bots build (spec, 2026-12-14)

Tier: **T2 new surface** (docs/relay-pipeline.md on `relay/pipeline`). Areas: `hub`, `apps`, new `home-widgets`.
Branches: iOS `relay/home-widgets` (worktree `~/Developer/relay-calls-integration/ios-homewidgets`, from
`relay/agent-browser` 57cfdba86c), Android `relay-home-widgets` (worktree `~/Developer/relay-android-wt/home-widgets`,
from `relay-agent-browser` dd41a20c7). Lead: Opus. Plan reviewer: Fable (high). Status: **plan, revision 2** (after the Fable review; the section «Review and
decisions» at the end wins wherever it differs from the draft above it).

Versions: server plugin 0.17.0 → **0.18.0**, Hermes plugin 0.26.0 → **0.27.0**, skill → **0.10.0** (relay/browser-speed
holds 0.26.1 / skill 0.9.3 unreleased; whichever merges second takes the next number).

## The ask

Owner (2026-12-14): **"we want this in Relay too!!"** about Anthropic's post of the same day: «You can make your own
Home Screen widgets with Claude. Describe what you want to see (notes for your next meeting, a pickleball scoreboard)
and Claude builds the widget. Widgets can pull data from an app you connect and stay up to date. In beta on iOS and
Android.»

In Relay: the person asks a bot («сделай виджет на домашний экран со статусом посылки»), the bot builds it, the person
puts it on the **iOS or Android Home Screen** (and the iOS Lock Screen), it stays current from data the bot pushes or
the phone fetches, and a tap opens Relay at the right place.

## What exists that this reuses

- **Hub cards** (docs/relay-nav-activity-hub.md, relay-hub-live.md): server records per person with `template`
  (`stat`/`progress`/`list`) + `fields`, `visual`, `link`, `stale_after`, `live: {app, widget, every}` (the phone runs
  an Apps widget offscreen; `relay.widget.card(fields)` writes the fields, `PUT …/live` stores them with
  `checked_at`), the `hub_changed` event, `RelayHubStore` (iOS) / `HubStore` (Android), the Hermes tools
  `relay_hub_*`.
- **Apps widgets** (HTML/JS tiles S/M/L, `relay.data` / `relay.fetch` / `relay.browse`) and the offscreen snapshot
  machinery (`RelayWidgetHost.offscreenSnapshot`, `RelayOffscreenSnapshot.swift`; Android `WidgetHost.snapshotWidget`).
- **`RelayLiveActivityExtension`** (`org.relaychat.Relay.Widget`, WidgetKit, min iOS 16.2, `@main` wrapper because the
  rules_apple fork links `-e _NSExtensionMain`), its two-tier lock-screen privacy and the setting
  `relay.liveActivity.lockDetails`.
- **The APNs sender** in relay-calls (`POST /apns/send`, push type parameterised, plugin-to-plugin only).
- **The shared Keychain group** `group.org.relaychat.Relay` (`MattermostSessionKeychain`): any target with the App
  Group can read the session tokens; the notification service extension already does.
- **`RelayBackgroundRefresh`** participant registry (BGAppRefresh, 28 s budget) and the Hub live runner.
- **Telegram's own widget** (`Telegram/WidgetKitWidget`, not embedded): the parity reference for fonts, the
  «Updated at 14:05» / «Long-press to edit» footer and its strings.

## Decisions (with the reasons)

### D1. One model: a Home widget is a Hub card with `placement: "home"`, or an Apps widget

A widget the person can put on the Home Screen is a **source** of one of two kinds:

1. **A card** (native template): any Hub card of the person, and the new **home cards** a bot makes for the Home
   Screen (`placement: "home"`). Same server record, same event, same live binding, same device stores and Hermes
   transport; a home card is simply not drawn in the Hub band/panel, is permanent by default, has its own limits and
   may use the richer templates (D2).
2. **An Apps widget** (custom HTML/JS): any widget of the person's bot apps, shown as a **picture** rendered by the
   phone (D3).

Why not a third, separate "home widget" store: it would duplicate the server CRUD, events, the live write path, both
device stores and four Hermes tools, for a record that differs from a Hub card only in where it is drawn. Why not
"every Hub card is also a Home widget" alone: Hub cards are short-lived glanceable status (default 1 day, relevance
hides them, 6/bot); a Home Screen widget is placed by the person and lives until they remove it, and a large widget
needs more than one line (D2). `placement` keeps both semantics with one code path.

Old Relay builds never see home cards: the person's list (`GET /v1/hub`) returns them only with
`?placements=hub,home` (new clients send it), so an old Hub never draws a card it does not understand.

### D2. Rendering: native SwiftUI templates; the HTML only as a picture

WidgetKit runs no WebView and no JavaScript, has ~30 MB and a few seconds per timeline. So:

- **Native templates** (SwiftUI in the extension; Android RemoteViews), drawn from `template` + `fields` +
  `visual` + `tone`. For home cards fields may be up to **2048 bytes** (Hub: 1024).

| template | fields (new in **bold**) | small | medium | large | accessory (lock screen) |
|---|---|---|---|---|---|
| `stat` | value, unit, caption, delta, trend, spark, tone | title, big value+unit, caption or delta | + spark chart right | + spark full width, caption | inline «Котёл 1.4 бар»; circular: value (gauge when `%`); rectangular: title, value, stamp |
| `progress` | steps ≤ 6, current, percent, eta, caption, tone | title, step, ring | step segments with labels, eta | + every step listed with ✓ | circular: ring; rectangular: title, step · %; inline |
| `list` | rows (Hub ≤ 4, **home ≤ 8**) {label, value, state} | title, first 2 rows | 3–4 rows, two columns | up to 8 rows | rectangular: first 2 rows; inline: first row +N |
| **`chart`** | **kind line \| bars, points ≤ 24, labels?, value?, unit?, caption?, tone** | title, value, mini chart | chart with last value | chart with axis labels | circular: last value; rectangular: mini chart |
| **`note`** | **text ≤ 600 chars (lines, «• » bullets), when? (ISO time), caption?** | title, first lines | more lines; `when` as «через 25 мин» | full text | rectangular: title + first line + when |
| **`scoreboard`** | **sides [{name, score} × 2], caption? («Сет 2»), serving? 0\|1, step? (default 1)** | names + scores | + ± buttons per side (iOS 17) | + caption, serving dot, buttons | inline «Мы 7 : 5 Они»; rectangular: two rows |
| **`snapshot`** | **app, widget** (an Apps widget of the same bot) | the picture | the picture | the picture | not offered (pictures do not tint) |

  `stat`/`progress`/`list` reuse the Hub's field rules and value-line logic (`RelayHubCardContent`, card vectors);
  the new templates get their own vectors (`infra/relay-browser/hub/home-vectors.json`) shared by Go, Swift and
  Java. A Hub-placement card keeps the Hub's three templates only (the Hub band never meets the new ones).
- **Snapshot fallback** for anything custom (an Apps widget, or a `snapshot` home card): the app renders the Apps
  widget offscreen (the same `offscreenSnapshot` as `relay_widget_snapshot`, with `browse` allowed) at the **exact
  point size of the WidgetKit family on this device** (the extension records `context.displaySize` per family into
  the App Group on every timeline; a table by screen width until then), light and dark, ≤ 1.5 MP each, and writes PNGs
  into the App Group. Apps widget sizes map 1:1: `s` → systemSmall, `m` → systemMedium, `l` → systemLarge; a family
  the widget does not declare renders its nearest declared size, letterboxed on the widget's background.

### D3. How the person adds it

- **iOS system gallery:** long-press the Home Screen → Edit → Add Widget → «Relay» → one widget kind **«Виджет бота»**
  in small, medium, large (+ the lock-screen kind «Виджет бота» in inline, circular, rectangular). Once placed:
  long-press → Edit Widget → **«Виджет»** picker (an App Intent `WidgetConfigurationIntent` whose parameter is an
  `AppEntity` with an `EntityQuery` over the App Group catalog): home cards first, then Hub cards, then Apps widgets
  grouped by app; each row «📦 Посылка DHL» with the subtitle «Виталик» (and the account when there are several).
- **The default choice:** the query's `defaultResult()` is the item the person last tapped «На экран «Домой»» on in
  Relay within 15 min, else the newest home card, else nothing (the unconfigured state). So the usual flow, «Add to
  Home Screen» in Relay then the gallery, needs no Edit step.
- **In Relay:** «На экран «Домой»» in the long-press menu of a Hub card, of an Apps widget, and on a home card's chat
  link (`relay://home/add?…`, which the bot puts in its answer). It opens a sheet: a live preview of the widget in the
  three sizes (the extension's SwiftUI views, linked into the app), and the steps («Удерживайте палец на экране
  «Домой» → «Править» → «Добавить виджет» → Relay»), and «Понятно». iOS has no API to add a widget for the person
  (Apple: widgets are added only by the person); the sheet says so in the steps, not as an apology.
- **Android:** the same menu entry calls `AppWidgetManager.requestPinAppWidget` with the source preselected (the pin
  callback stores the choice); launchers that cannot pin show the steps instead. The system widget picker offers
  «Relay · Виджет бота» with a configuration activity listing the same sources.

### D4. Data sharing app ↔ extension: the App Group

- The App Group `group.org.relaychat.Relay` **already exists** and is on the app's and the other extensions' App IDs
  (checked in the profiles: Relay AppStore/Development, Share, NotificationService, NotificationContent,
  BroadcastUpload all carry it). Only **`org.relaychat.Relay.Widget` lacks it**.
- Layout `<group>/relay-home/` (file protection `completeUntilFirstUserAuthentication`, so the extension reads it while
  locked after the first unlock):
  - `catalog.json`: `{version, written_at, accounts: [{id, name, server, user_id}], items: [Item]}`; an Item is
    `{key, account, kind: card|app, bot, bot_name, title, subtitle, template, fields, visual, link, updated_at,
    checked_at, stale_after, live, placement, app, widget, sizes, removed}` — the words already in the person's
    language; the extension has no Relay logic beyond the templates;
  - `shots/<sha1(key)>-<family>-<light|dark>.png` + `shots/index.json` (taken_at per shot);
  - `sizes.json` (written by the extension: family → display size), `pending-add.json` (D3), `actions.json` (queued
    scoreboard taps, D7), `push.json` (the widget push token, D6).
- Keys: `<accountId>|card|<bot>.<slug>|<created_ms>` and `<accountId>|app|<app>/<widget>`. A re-posted slug is a new
  card (the configured widget then shows «Виджет удалён», as for a deleted one); `created_ms` is what makes that
  true.
- **The extension reads the session token** from the shared Keychain (`MattermostSessionKeychain.token(accountId:)`)
  and the server from `catalog.accounts`, so it can fetch on its own (D5). It links only `MattermostPush` (Foundation +
  Security) and the new `RelayHomeWidgetKit`; no TelegramCore, no sqlite.

### D5. Freshness, and an honest «обновлено 14:05»

Who can move a widget's data, and how the widget learns of it:

| source of the data | who fetches | how the widget reloads |
|---|---|---|
| bot writes (`relay_hub_update`, cron) | server | (a) the app, when it runs, gets `hub_changed` → catalog → `reloadTimelines`; (b) the server's **WidgetKit push** (iOS 26+) → the extension's timeline fetches `GET /v1/hub?placements=…` itself; (c) the timeline's own `.after(15–30 min)` fetch |
| phone fetches (`live` card) | the app runs the Apps widget offscreen | at app foreground, in BGAppRefresh (the Hub participant now includes live sources of **placed** home widgets, not only band cards), after the source app's push; then catalog → reload. Another device's run reaches this one through the server (b/c) |
| Apps widget picture (`snapshot`, Apps items) | the app renders it | same triggers as live; a shot is redone when older than 30 min, after the app's data/version changed, and when the theme or the recorded size changed |

- **Reloads from the app** are coalesced (1 s) and only when a placed item's content changed (`WidgetCenter.
  getCurrentConfigurations` → the placed keys); reloads from a foreground app are not budgeted.
- **The extension's timeline**: one entry now (+ entries at the stamp's day change and at `stale_after`), policy
  `.after(next)` where `next` = 15 min while any placed item is bot-fed and was changed in the last hour, else 30 min
  (about 48–96 reloads a day, inside WidgetKit's ~40–70 budget only with pushes covering the rest; measured on a device
  before release). It fetches the server copy when the App Group copy is older than 10 min and the token is there;
  a fetch failure keeps the App Group copy.
- **WidgetKit push** (`WidgetPushHandler`, `.pushHandler(_:)`, iOS 26): the handler gets a token and the list of
  configured widgets; it writes `push.json` and posts `POST /v1/home/push {device_id, token, environment, keys}` with
  the shared token (and the app re-posts it at every foreground). The server keeps `homepush:<user>` (a device each)
  and, when a card listed in `keys` changes (bot write, live write from another device, person action), sends one
  push per device after a 60 s coalescing window: `apns-push-type: widgets`, topic `<app bundle id>.push-type.widgets`,
  `{"aps": {"content-changed": true}}`, through relay-calls' `/apns/send`. Budgeted by the system and delivered
  opportunistically (Apple: "an additional update mechanism … that doesn't replace timeline updates"); needs the
  Push Notifications capability on the extension's App ID (portal, below). Before the portal change the device build
  omits `aps-environment` from the extension and the server never has a token: everything else works.
- **The stamp** is the data's own time, never the render time: `checked_at` (live), the shot's `taken_at`
  (pictures), else `updated_at` (bot writes). Telegram's footer wording: «Обновлено в 14:05» today, «Обновлено 12.12»
  before (Telegram's `Widget.UpdatedTodayAt` / `Widget.UpdatedAt`). Past `stale_after` (or 2 × `every` for live, 2 h
  for pictures) the stamp turns the warning colour and the value dims (70 %). Offline: the stamp simply stops; nothing
  pretends.

### D6. Interactivity (iOS 17+; App Intents in the extension)

- **Tap anywhere:** `widgetURL(relay://home?account=…&key=…)` → the source's link: a card's `link` (bot DM, post, app
  path, URL — the Hub's `RelayHubRelayHost.open` code path; a URL opens in Relay's browser unless the card's
  `link.open` says `external` or `app`: docs/relay-inline-widgets.md §9); an Apps widget's `open` route, or for a widget-only app
  the Apps tab scrolled to that widget. Routed in `openCheckedExternalUrl` next to `relayOpenAgentActivityLink`,
  after the passcode lock; the account in the link selects the account first.
- **↻ in the stamp row** (medium and large): for a bot-fed card `RelayHomeRefreshIntent` runs in the extension (fetch
  the server copy, reload; no app launch); for a live card or a picture `RelayHomeCheckIntent`
  (`openAppWhenRun = true`) opens Relay, runs that source once and returns the person to the source's place — the
  extension cannot run JavaScript, so it says so by opening the app.
- **Scoreboard ±** (medium and large): `RelayHomeScoreIntent(key, side, delta)` in the extension: optimistic new
  fields in the catalog and an immediate reload, then `POST /v1/hub/widgets/{bot}/{slug}/action {kind: "score", side,
  delta, base_rev}`; failure or offline → `actions.json` queue, replayed by the next timeline or the app (in order;
  a 409 `stale` answer drops the queue and takes the server's fields). Score never below 0.
- No toggle in this build (a list row toggle needs a write-back contract per row; noted for later).

### D7. Server plugin 0.18.0 (feature `home_widgets`, `home_widget_push` when relay-calls can send)

- `hubMeta.Placement` `""|"hub"` (default) or `"home"`. Home cards: not in the band (`GET /v1/hub` returns them only
  with `placements` including `home`), no default expiry (permanent unless `expires_in`), no relevance, limits **8 per
  bot and 24 per person counted apart from the Hub's**, `html` optional (the server answers a small generated picture
  for `…/html`), templates `stat|progress|list|chart|note|scoreboard|snapshot`, fields ≤ 2048 bytes, list rows ≤ 8.
  `snapshot` checks `{app, widget}` like `live` (`unknown_app` / `unknown_widget`). A PATCH may not move a card
  between placements (409 `placement`).
- `POST …/{bot}/{slug}/action` (person only, home + scoreboard only, `base_rev` = `data_rev` seen; 409 `stale`
  otherwise; 1 per 300 ms per widget): writes the fields, moves `data_rev` and `updated_at`, emits `hub_changed`
  with the fields, and sends widget pushes to the person's **other** devices. The bot sees the score in
  `relay_hub_list`; a bot write later replaces the fields as usual.
- `POST /v1/home/push`, `DELETE /v1/home/push/{device_id}`, `GET /v1/home/push` (DEBUG, tokens cut); the sender
  (coalescing, per-device last push, drop on 410 / BadDeviceToken / DeviceTokenNotForTopic) next to `livepush.go`.
- Tests: Go table tests per rule above, `home-vectors.json`, the push coalescing with a fake sender.

### D8. Bot side: Hermes 0.27.0 and the skill

- Tools: **`relay_home_widget_post`** (slug, title, template, fields, visual?, link?, live?, snapshot?, stale_after?,
  expires_in?), **`relay_home_widget_update`** (slug, fields? merged, and the rest), **`relay_home_widget_remove`**,
  and `relay_hub_list` shows home cards in their own section («На экране «Домой»», with «placed on N devices» when the
  push registry knows). Thin wrappers over the Hub calls with `placement: "home"`, sharing `normalize_fields` (new
  templates added there) and the live checks. Hermes renders no html for home cards.
- The post's answer carries what to tell the person: `how_to_add` (one sentence) and `add_link`
  (`relay://home/add?bot=…&slug=…`) for the reply, and `not_supported` on an older server.
- Skill `references/home-widgets.md` (+ an index line in SKILL.md and a pointer from hub.md/apps.md): when a Home
  widget versus a Hub card versus an Apps widget; templates with examples — **parcel status** (`progress`, live via
  the carrier's tracking page with `relay.browse`, `visual 📦`), **next meeting notes** (`note` with `when`, updated by a
  cron job from the calendar), **pickleball scoreboard** (`scoreboard`, the person scores from the widget),
  weather (`stat` + spark), a portfolio (`chart`), «a custom look» (`snapshot` of an Apps widget); the rules (one
  fact per small widget, write for each size, never a secret on a widget, how the person adds it, never claim it was
  added). Real-model campaign on `relaybrowser` (D11).

### D9. Privacy: the Live Activity's generic tier on the lock screen

- Accessory widgets (lock screen) and any widget seen while the phone is locked (StandBy): the title, the visual, the
  stamp and the state are plain; **values, rows, note text and scores are `.privacySensitive()`**, so the system shows
  them only after Face ID/Touch ID unlock (redacted while locked). The setting «Подробности на заблокированном экране»
  (`relay.liveActivity.lockDetails`, moved to the App Group's defaults so the extension can read it) turns the
  redaction off for both the Live Activity and widgets.
- Relay's passcode lock (Telegram's): while it is set, widgets show Telegram's locked state («Разблокируйте Relay,
  чтобы увидеть виджет», the lock glyph) as notifications do (`lockedMessage`); the catalog keeps no values while the
  passcode is on (the app writes titles only).
- Nothing new leaves the phone: the server already has the fields; push payloads carry no data.

### D10. Accounts, sign-out, deletion, edges

- **Several accounts:** the catalog holds every signed-in account; the picker subtitles add the account; links carry
  it. **Sign-out** removes that account's items and shots at once and reloads: placed widgets show «Нет доступа ·
  Войдите в Relay» (tap opens Relay). **Deleted or expired card / app removed / re-posted slug:** «Виджет удалён ·
  Удерживайте, чтобы выбрать другой» (Telegram's «Long-press to edit» wording). **No widgets yet:** the picker is empty
  and the placed widget says «Попросите бота сделать виджет» (tap opens the bot list in Relay). **Muted bot:** its home
  cards stay (the person placed them); the Hub mute does not apply to placement home. **App never opened since
  install / extension has no catalog:** the unconfigured state.
- **Gallery preview** (`placeholder` / `getSnapshot` in the gallery): a sample «📦 Посылка · В пути · 33%» in the
  person's language, never real data.

### D11. Design and Telegram parity

- **Reference:** Telegram's own iOS widgets (`Telegram/WidgetKitWidget`: 16/14 pt medium/regular, the 22 pt
  «Updated at» footer in 12 pt on `#F2F2F7`/`#151515`, white/`#1C1C1E` background, `.secondary` text) and Apple's
  widget guidelines (16 pt margins on small/medium via `contentMarginsDisabled` off; `containerBackground(for:
  .widget)`; one primary fact; no scrolling; text ≥ 11 pt).
- Metrics: title row 13 pt semibold `.secondary` with the visual (emoji or chart in a 20 pt rounded square tinted by
  the tone), value `.system(size: 34/28, weight: .semibold, design: .rounded)` with `minimumScaleFactor(0.6)`, footer
  as Telegram's. Tones: Telegram's palette (ok #34C759, warn #FF9500, bad #FF3B30, info = accent #007AFF), never in
  accented mode.
- **Light/dark** by the system; **tinted and clear (iOS 26/27 accented rendering)**: `widgetRenderingMode ==
  .accented` drops the container colour, marks the value and visual `widgetAccentable()`, charts single-colour,
  pictures `.widgetAccentedRenderingMode(.accentedDesaturated)`; **vibrant** (lock screen) uses
  `AccessoryWidgetBackground` and no colour. Every template is checked in all four (light, dark, tinted, clear) and
  every size (UX matrix, below).
- VoiceOver: one element per widget («Посылка DHL, в пути, 33 процента, обновлено в 14:05»), buttons labelled
  («Мы, плюс один»).

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| The widget (all sizes) | Telegram iOS's chats widget (`Telegram/WidgetKitWidget`) | SwiftUI WidgetKit, `containerBackground` | fonts, colours, the «Обновлено в» footer, «Удерживайте, чтобы изменить» empty state |
| Lock-screen widgets | iOS system accessory widgets (Telegram has none) | `AccessoryWidgetBackground` | vibrant rendering, redaction while locked |
| «На экран «Домой»» menu entry | Hub card / Apps widget long-press | `ContextController` (existing menus) | Telegram menu item style and icon, haptic |
| The add sheet | Telegram's info sheets (e.g. the Premium/feature intro sheet) | the fork's `SheetComponent` / `ViewControllerComponentContainer` | drag to dismiss, spring, title + steps + one primary button |
| Picker in Edit Widget | system App Intent picker | `EntityQuery` | rows: visual + title, subtitle bot (account) |
| Android widget + picker | Telegram-Android's chats widget (`ChatsWidgetProvider`) and its config activity | `AppWidgetProvider`, `RemoteViews`, Telegram's `BaseFragment` list | Telegram's widget background/radius and list rows |

## Acceptance flows (the QA agent's script)

Standard invariants apply (create adds exactly one; delete removes exactly that one; cancel changes nothing; survives
relaunch). «Bot» = the dev bot `relaybrowser` on mmdev, the person = the QA's own mmdev user. Setup through
`tools/relay-home-bot.py` (bot side) is allowed; everything on the phone is real taps.

**HOME-F1 (iOS) — first widget, the usual way.** Bot posts home card «Посылка DHL» (`progress`, steps «Отправлена,
Сортировка, В пути, Доставлена», current 2, 📦) and replies with the add link → person taps the link in the chat →
sheet with a medium preview «📦 Посылка DHL / В пути · 67%» and 4 steps → «Понятно» → Home Screen: long-press →
Edit → Add Widget → Relay → medium → Add → the widget shows the same card without an Edit step → still true: one
widget placed; the Hub band has no new card; the footer reads «Обновлено в HH:MM» with the post's time.

**HOME-F2 — picker.** Long-press the widget → Edit Widget → «Виджет» → list: home cards first, then Hub cards, then
Apps widgets grouped by app, each with the bot name → choose another → the widget changes at once → still true: the
first source is untouched on the server and in Relay.

**HOME-F3 — every template × size.** For each of stat, progress, list (8 rows), chart, note (with `when` 25 min ahead),
scoreboard, snapshot: small, medium, large, and on the lock screen inline/circular/rectangular (not snapshot) →
nothing clipped mid-glyph, no «…» on a title under 18 chars, values readable, «через 25 мин» counts down →
light, dark, tinted, clear (iOS 26+ Home Screen customisation) each screenshotted.

**HOME-F4 — the bot updates.** Relay in the foreground, then in the background, then terminated: bot
`relay_home_widget_update(current=3)` → widget shows «Доставлена · 100%» within 5 s (foreground), within the next
timeline or push (background/terminated; record the delay) → the footer time is the update's.

**HOME-F5 — a live card (phone fetch).** Bot posts a `stat` bound `live` to a test app whose widget fetches the
fixture page (a value that changes per request) → open Relay → the widget changes within 30 s of foreground with
«Обновлено в» = the check → put Relay in the background 1 h (simulator: `debug do=home op=background`) → the stamp
stays honest (old time, warning colour after 2 × every) → ↻ opens Relay, runs, the widget updates.

**HOME-F6 — scoreboard.** Bot posts «Пиклбол» scoreboard «Мы 0 : 0 Они» → on the medium widget tap «+» under «Мы»
three times quickly → widget shows 3 : 0 immediately (no Relay launch) → Relay's server copy is 3 : 0 (bot's
`relay_hub_list`) → airplane mode, tap «+» under «Они» → 3 : 1 on the widget → back online → server 3 : 1 → «−» at 0
stays 0.

**HOME-F7 (P2b, out of scope for rc-2) — an Apps widget picture.** Not built in v1 (pictures moved to P2b, see
"Phases"); the gate does not count it. Bot pushes an app with an `m` widget (HTML chart) → in Relay long-press the
Apps tile → «На экран «Домой»» → sheet → place a medium widget → the picture equals the tile (pixdiff ≤ 2 %) in
light; switch the phone to dark → the dark picture within one timeline (no Relay launch needed: both were rendered)
→ the bot pushes a new version → open Relay → the picture changes.

**HOME-F8 — tap targets.** Tap a card widget whose link is the bot chat → Relay opens that DM; link `app` → the app at
its path; link `url` → Relay's browser; an Apps widget → its app (widget-only app: the Apps tab scrolled to it) →
still true: back returns to the chat list, not to a blank screen; works from a terminated app.

**HOME-F9 — deleted / expired / re-posted.** Bot `relay_home_widget_remove` → the placed widget shows «Виджет удалён»
(within a push/timeline/foreground) → tap opens Relay; Edit Widget lists no deleted item. Re-post the same slug → the
old placement still says deleted (a new card), the new one appears in the picker.

**HOME-F10 — no widgets yet.** A fresh user with no cards/apps: gallery preview shows the sample; placed widget shows
«Попросите бота сделать виджет»; Edit Widget list is empty with the system's empty text; tap opens Relay.

**HOME-F11 — offline.** Airplane mode for 2 h (simulated clock: `debug do=home op=age h=2`) → the widget keeps the
last value, footer warning colour; no spinner, no blank → online → next timeline restores.

**HOME-F12 — sign-out and accounts.** Two accounts with a widget each → picker subtitles name the accounts → sign
out of one → its widget shows «Нет доступа · Войдите в Relay» at once, the other unchanged → sign back in → choose
the card again → shows.

**HOME-F13 — passcode.** Set a Relay passcode → widgets show the locked state; remove it → values return on the next
foreground.

**HOME-F14 — lock screen privacy.** Rectangular «Посылка» on the lock screen: locked → title, 📦, stamp, value
redacted; Face ID unlock on the lock screen → value shown; setting «Подробности на заблокированном экране» on →
value shown while locked.

**HOME-F15 — Hub/Apps menus.** Long-press a Hub card → «На экран «Домой»» present (with Telegram's menu style and
haptic) → sheet → swipe down dismisses, nothing placed, nothing changed. Same on an Apps widget tile; not on the Apps
icon tiles.

**HOME-F16 — RU/EN, Dynamic Type.** EN interface: every string English; AX-XL Dynamic Type: widgets do not scale past
the system's widget cap, nothing clipped.

**HOME-F17 — bot conversation (real model).** On `relaybrowser`: «сделай виджет на домашний экран со статусом
посылки DHL 1234» → the bot posts a home card (not a Hub card), answers with how to add it and the link, never claims
it was added; «сделай табло для пиклбола» → scoreboard; «заметки к следующей встрече» → note with `when`.

**HOME-A1…A8 (Android)** mirror F1, F2, F3 (small/medium/large via resizing; no lock screen), F4 (foreground,
background via the job), F6, F7, F8, F9: the pin dialog (`requestPinAppWidget`) replaces the gallery steps; the
configuration activity replaces Edit Widget.

Edge lines under the flows: titles 30+ chars in RU; emoji visual with skin tone; `list` with 0 rows (title only);
`chart` with 1 point (no chart, value only); `note` empty (title only); scoreboard names 20 chars; stale_after in the
past; `when` in the past («была 5 мин назад»); a card whose bot was removed from the server; iPhone 17e and Pro Max;
iPad (all sizes incl. extra large → shows large's layout centred); rotation irrelevant (widgets).

## Things this could break

The Hub band and panel (a home card must never appear; `placements` default), Hub live runs (budget shared with home
sources), Apps snapshots (`relay_widget_snapshot` unchanged), the Live Activity (same extension: its views, its
setting now in the App Group defaults; re-run `activity` shots), the notification service and share extensions (same
App Group, untouched files), sign-out cleanup, background refresh (participant order), the Hermes Hub tools
(`relay_hub_list` output), Android Hub and its emulator e2e.

## Testability

- Identifiers (v1): the sheet `relay-home-sheet`, its preview `relay-home-sheet-preview-m` (medium only), its button
  `relay-home-sheet-done`; in widgets `relay-home-widget-<template>` (the card), `relay-home-score-plus-{0,1}`,
  `relay-home-score-minus-{0,1}`, `relay-home-refresh` (not on live cards). The chat button is Telegram's inline URL
  button «На экран «Домой»» (found by its label); Settings › «Виджеты на экране «Домой»» is a Telegram item list (rows
  by their titles; Telegram's action sheet «На экран «Домой»» / «Удалить виджет»). No Hub/Apps menu entry in v1.
- Debug remote (setup only, `tools/relay-remote.py <udid> nav do=home op=…`): `state` (writer accounts, catalog keys,
  placed keys, pending taps, the account's cards, last reload and why), `pull`, `reload`, `offline on=1|0` (the
  extension's client behaves as offline), `add bot= slug=` (the sheet). Bot side: `tools/relay-home-bot.py`
  (post/update/remove/list through the Hermes tools).
- **Reinstall with `simctl install` after an extension change** (it keeps the data): the whole-`.app` copy leaves the old
  extension process running, so the widgets keep the old code. After a widget button tap, the simulator's Home Screen
  screenshot can show the content transition half done until any interaction (a page swipe): re-take it after one.
- Simulator: widgets can be placed by AXe taps on the Home Screen (the edit/gallery flow works on the iOS 27 sim);
  `xcrun simctl` cannot place widgets, so F1–F3 are real taps. Lock-screen widgets: the sim supports lock-screen
  customisation by long-press on the lock screen.

### Not tapped, because

- `relay-home-refresh` on a live card opens the app: covered by HOME-F5 but its background-push variant needs a
  device (APNs widgets push is untested on the simulator until proven in phase P3).

## Implementation map (iOS)

- **`submodules/RelayHomeWidgetKit`** (new; Foundation + SwiftUI + WidgetKit + AppIntents, `@available(iOS 17)` where
  needed, no Relay deps except `MattermostPush` for the Keychain): the catalog model and its App Group file store; the
  template view models (pure: fields → lines, reusing the Hub value-line rules by moving `RelayHubCardContent`'s pure
  part and `RelayHubCardVisual` into a Foundation-only `RelayHubCardKit` that RelayAppsCore re-exports — so the Hub
  and the widget cannot drift); the SwiftUI views per template × family (used by the extension and by the app's
  sheet previews); the stamp; the small server client (list, action, push registration) on `URLSession`.
- **Extension** `Telegram/RelayLiveActivity/` → bundle `RelayWidgetsBundle`: `RelayAgentActivityWidget` (unchanged),
  and `if #available(iOS 17.0, *)` `RelayHomeWidget` (`AppIntentConfiguration(kind: "org.relaychat.home",
  intent: RelayHomeConfigIntent.self, provider:)`, families small/medium/large/extra large) and
  `RelayHomeAccessoryWidget` (inline/circular/rectangular), `.pushHandler(RelayHomePushHandler.self)` on iOS 26. BUILD:
  `app_intents = [":RelayLiveActivityLib"]` on the `ios_extension` (rules_apple's metadata processor), entitlements
  file with the App Group (sim and device) and `aps-environment` (device, after the portal change; flag
  `relay_widget_push` until then).
- **App** (RelayApps + TelegramUI): `RelayHomeCatalogWriter` (observes every account's `RelayHubStore` and
  `RelayAppsManager`, writes the catalog, reloads coalesced, removes an account on sign-out, honours the passcode);
  `RelayHomeShots` (offscreen renders of placed picture sources, light+dark, sizes from `sizes.json`);
  the Hub live runner gains «placed home sources» (foreground trigger + the background participant); push token
  registration at foreground; `relay://home…` routing; the «На экран «Домой»» menu entries and the sheet; debug ops.
- Hub store: `?placements=hub,home`, home cards kept out of `compose()`/band/panel/relevance.

## Implementation map (Android)

- `relay-agent` (pure Java): `HomeCatalog` (from `HubStore` + apps), the new templates' line rules (`home-vectors.json`),
  tests.
- `TMessagesProj`: `RelayHomeWidgetProvider` (`AppWidgetProvider`, `RemoteViews` per template with size buckets via
  `appWidgetOptions` min/max dims; `RemoteViews(Map<SizeF, RemoteViews>)` on API 31+), the configuration activity
  (Telegram `BaseFragment` list in a host activity), `requestPinAppWidget` from the Hub/Apps long-press with the source
  in the success callback's extras, updates on `HubStore` changes (foreground) and a periodic `JobScheduler` job (30
  min, network) that pulls `GET /v1/hub?placements=…` with the stored token; pictures from `WidgetHost.snapshotWidget`
  while the app runs; scoreboard ± as `PendingIntent` broadcasts to the provider (action → server, optimistic). No
  WorkManager/Glance (not in the build; JobScheduler as decided for Hub live).

## Portal changes (Apple Developer, team H8QG3CBM96) — exact

1. **Identifiers → `org.relaychat.Relay.Widget`** (App ID «Relay Widget»): enable **App Groups** → Configure → tick
   **`group.org.relaychat.Relay`** (the existing group; do not create a new one) → Save. Enable **Push Notifications**
   (no certificate needed: the team's APNs key `.p8` already signs) → Save. Leave everything else as it is (In-App
   Purchase stays on as Apple forces).
2. **Nothing changes on `org.relaychat.Relay`**: it already has App Groups with `group.org.relaychat.Relay` and Push
   Notifications.
3. **Profiles → regenerate** (Edit → Save → Download, same names) because the App ID's capabilities changed:
   **«Relay Widget Development»** (same certificates and devices) and **«Relay Widget AppStore»** (distribution
   C3F0A66E). Put them at `~/Developer/relay-calls-integration/signing/profiles/Relay_Widget_Development.mobileprovision`
   and `~/.relay-secrets/profiles-appstore/Relay_Widget_AppStore.mobileprovision` (replacing the old ones); the build
   copies them to `Widget.mobileprovision`.
4. Check: each new profile's `Entitlements` contains `com.apple.security.application-groups =
   [group.org.relaychat.Relay]` and `aps-environment` (`development` / `production`).

Until then: simulator builds work fully (their entitlements — the App Group and `aps-environment` development — are
embedded without profiles); a device build signs the extension with the old profile, so the home widgets cannot read
the catalog and say «Откройте Relay». No build flag is needed: device entitlements come from the profile. The review
checked both profile sets: only the two Widget profiles lack `application-groups` and `aps-environment`; the main App
ID has both; `keychain-access-groups` is `H8QG3CBM96.*` everywhere, so no Keychain Sharing capability is needed.
Footnote: the team's APNs key (`.p8`) must not be limited to a topic or environment (check in Keys when the push phase
starts).

## Tests

- Go: placement rules, limits, templates and vectors, list filter, action (+ `base_rev`, rate, pushes to other
  devices), push registry and coalescing (fake sender).
- Hermes: the three tools, `normalize_fields` for the new templates, `not_supported`, list sections, skill guard.
- Swift (Mojo, swift-testing): `RelayHubCardKit` (existing Hub vectors unchanged), `RelayHomeWidgetKit` (catalog
  codable round-trip, keys, stamp rules, template view models vs `home-vectors.json`, accented/locked/redaction model,
  action queue), RelayAppsCore (catalog writer from stores; placements filter; live due rule with placed sources).
- Android JVM: `HomeCatalog`, vectors, `HubStore` placements.
- Scenarios: `tools/relay_qa/scenarios/home-widgets/` by the QA agent from the flows; `--matrix ux` with
  light/dark/tinted/clear.
- Real-model campaign: HOME-F17 on `relaybrowser` with a dedicated mmdev user (`widgets`).

## Phases

- **P0 spike (iOS, sim):** the App Group entitlement on the extension; one `AppIntentConfiguration` widget with an
  `EntityQuery` reading a hand-written catalog; App Intents metadata through rules_apple `app_intents`; place it on the
  Mojo sim by taps; `WidgetCenter.currentPushInfo` on the sim. Go/no-go for D3/D4.
- **P1 server + Hermes + skill** (Go, Python; Docker tests).
- **P2 iOS:** kits, extension templates and states, catalog writer, links, the sheet and menus, pictures.
- **P3 iOS freshness:** extension fetch, reload policy, live/picture runs for placed sources, widget push (sandbox
  APNs on the sim once the portal change lands).
- **P4 QA gate** (black-box QA + UX review on Mojo sims), fixes.
- **P5 Android** (same server), then its QA.

## Open questions for the review

1. Placement on Hub cards (D1) versus a separate home record.
2. Moving the Hub's pure card logic into `RelayHubCardKit` (shared with the extension) versus the app writing
   pre-rendered lines into the catalog (no template code in the extension, but then the extension cannot render a
   copy it fetched itself).
3. Whether the extension should fetch from the server at all (token in the extension) versus relying on app writes +
   pushes only.
4. `RelayHomeCheckIntent` opening the app for live/picture refresh.
5. The lock-screen tier: `.privacySensitive()` + the shared setting.
6. Budget: 15/30 min timelines + pushes.

## Review and decisions (Fable, high effort, 2026-12-14)

The reviewer read the plan against the code and Apple's docs: 4 blockers, 13 should-fix, verdicts on every open
question. All accepted unless marked. **Where this section and the draft differ, this section wins.**

### Blockers

1. **Lock-screen privacy.** `.privacySensitive()` redacts only when the person turned off «Lock Screen Widgets» under
   «Allow Access When Locked» (Apple, «Hide sensitive content»); by default values show while locked, and a widget
   cannot read the lock state. → Values keep `.privacySensitive()` (honours the system switch); **no tier, no
   `lockDetails` coupling** for widgets; no Data Protection entitlement (it would blank the Live Activity too).
   HOME-F14 is rewritten around the Settings switch and is device-only.
2. **Scoreboard writes.** `base_rev` makes a second quick tap 409 and lose; `data_rev` is a per-person counter shared
   with html revisions; a 300 ms limit drops taps. → **Commutative ops** `POST …/action {ops: [{op_id, side, delta}]}`,
   batched, idempotent by `op_id` (the server keeps the last 64 ids per card), clamped at 0 on the server, no
   `base_rev`, no 300 ms limit (a 50 ops per 10 s cap instead). The intent's `perform()` appends the op to the
   extension's overlay, renders, tries the whole queue for ≤ 1.5 s and returns; every perform, timeline and app
   foreground drains it. **Bot writes merge fields on the server** (top-level keys; `null` drops a key), so a bot that
   updates the caption never overwrites scores.
3. **One writer per file.** The app owns `catalog.json`; the extension owns `overlay.json` (pending score ops and
   their optimistic fields), `server-<account>.json` (its fetched copy), `placed.json` and `sizes.json`. Rendering
   takes, per key, the newest by the server's `updated_at` (catalog vs fetched copy), then applies the overlay's
   unacknowledged ops. Atomic renames only; no lock is held across an `await`.
4. **The «default = last item tapped Add» trick is unproven.** → It is the **first P0 measurement** (does the system
   re-evaluate `defaultResult()` for widgets never edited?). Whatever the answer: the extension records `placed.json`
   (family + resolved key per timeline) and the app uses it for reloads and live runs; `entities(for:)` returns a
   **tombstone entity** for unknown ids so a deleted source shows «Виджет удалён», not the default; new flow HOME-F18
   (add card A by the default path, then card B: A must not change). If the default re-evaluates, the trick is
   dropped and the add sheet tells the person to pick the widget in Edit Widget.

### Should-fix

5. **A separate collection, same code.** The flag shared the slug namespace, the limits, the mute gate, `html` and
   `hubrev` (old clients would pull on every home write). → Home cards live in their own space: index `home:<user>`,
   routes `/v1/home/widgets…`, event `home_changed`, their own limits (8 per bot, 24 per person) and templates, no
   relevance, no mute, no html. The server and `RelayHubStore` are parametrised by a *space* where that is cheaper
   than a copy; nothing of the Hub's data or events changes. Old clients never see home cards.
6. **The APNs sender** only allows `liveactivity` (`infra/relay-calls/server/relaypush.go`). → relay-calls 0.4.0 adds
   `widgets` (topic `<app bundle id>.push-type.widgets`); the browser plugin's pusher takes the type.
7. **Budget and pushes.** Widget pushes are budgeted too. → Timelines `.after(30 min)` without a push token, 60 min
   with one, never 15. Push registration carries the `keys` from `placed.json` (re-sent when it changes, using
   `WidgetCenter.currentPushInfo`); the token is per device; the server dedupes, caps (burst 3, then 1 per 10 min per
   device), uses a collapse id and a short expiration, priority 10 in tests; sign-out DELETEs the registration.
   **Widget push is phase P3** (after the native core passes QA), on the simulator first.
8. **Pictures (Apps widgets as sources) move out of v1** to phase P2b: they refresh only while Relay runs (no capture
   in background, docs/relay-hub-live.md), need a «no picture yet» state and an honest comparison bar. When built:
   pixel size = points × scale, `.widgetAccentedRenderingMode(.fullColor)`, `containerBackgroundRemovable(false)`,
   all families rendered at «На экран «Домой»» time.
9. **Hub cards are not sources** (Hermes gives them a 1-day expiry; a placed one would read «Виджет удалён» the next
   day). The picker lists home cards only (and, from P2b, Apps widgets).
10. **Keys.** A POST replace keeps `created_at`; a removed-and-reposted slug should revive the placed widget. → Key =
    `<account>|<bot>.<slug>`, and `<account>` is the **server host + Mattermost user id** (stable across sign-in
    again), not the local account record id (the catalog maps it to the record id for the Keychain).
11. **Passcode.** Telegram and the notification extension lock on *locked now* (`isAppLocked(state:)`), not *passcode
    set*. → The extension reads the app-lock state file at render and adds a timeline entry at the auto-lock moment;
    the catalog keeps values (the extension fetches them anyway).
12. **The chat link.** A bare `relay://` is not linkified and a markdown link meets «Open this link?». → Hermes attaches
    a post prop (`relay_home: {slug}`) that Relay draws as an inline button «На экран «Домой»» under the bot's message
    (the post-actions precedent); `relay://home…` is routed before the server-link parser, as `relay://agent`.
13. **An in-app list** of home cards: Relay Settings → «Виджеты на экране «Домой»» (Telegram `ItemListController`):
    each card with its bot, «На экран «Домой»» (the sheet) and «Удалить» (a person DELETE on the server).
14. **Telegram's `WidgetDataContext`** reloads all timelines (also in the background) and would spend the new widgets'
    budget: gated off (Relay embeds no Telegram widget).
15. **App Intents layout.** The fork takes exactly one module in `app_intents`: intents live in `RelayLiveActivityLib`;
    the views (`RelayHomeWidgetUI`, linked by the app for previews) take injected buttons; the «check» button of a
    phone-run card is a `Link` (`relay://home?…&check=1`), not an `openAppWhenRun` intent (deprecated in iOS 26).
16. **Extension networking.** The debug ATS fragment (dev servers on http), the managed certificate pins the
    notification extension applies, a single-flight fetch across concurrent timelines, and a conditional list
    (`GET /v1/home?if_rev=N` → 304).
17. **Language.** The extension's words come from Relay's language (`catalog.lang`, our own RU/EN table: Telegram's
    `ru.lproj` has no widget strings). «через 25 мин» is per-minute timeline entries in the last hour, not
    `Text(.relative)`. Gallery and picker titles follow the system language (HOME-F16 checks the widget body only).

### Not taken

- «Raise the extension floor to 17.0»: kept at 16.2 (the Live Activity works on 16.2–16.x; `if #available` in the
  bundle is fine).
- «Drop live cards from v1» was not asked; kept **if** the store's space parametrisation makes the Hub live runner
  run home cards unchanged (foreground + the background participant), else deferred to v1.1 and said so.

### v1 scope (iOS)

- **In:** home cards; templates `stat`, `progress`, `list`, `note`, `scoreboard`; small, medium, large; accessory
  inline / circular / rectangular; the app writes the catalog and the extension fetches; ↻; scoreboard ±; the add
  sheet and the chat button; the Settings list; passcode state; deep links; the bot tools and skill.
- **Later:** pictures (P2b), `chart`, extra large, widget push (P3), two-account QA flow, «placed on N devices»,
  Android (P5).

### Flows changed by the review

- HOME-F3: templates of v1 only; no extra large; no snapshot.
- HOME-F6: «server 3 : 0» within 2 s of the last tap (the queue drains in `perform()`); offline via the DEBUG
  `home op=offline on=1` flag the extension's client honours (no airplane mode on the simulator).
- HOME-F7 (pictures) and the Hub half of HOME-F15 move to P2b.
- HOME-F11: offline via the same flag.
- HOME-F14: device only, with the Settings switch.
- HOME-F4: «Relay in the background» means: update, then go Home; pass bar: visible within 2 min (timeline fetch
  forced by the app's reload while it is alive), else at the next timeline (≤ 30 min) — the delay is recorded.
- New **HOME-F18**: add card A by the default path, then card B the same way: A still shows A.
- New **HOME-F19**: two widgets of one card both update; removing one widget from the Home Screen leaves the other.
- New **HOME-F20**: midnight rollover changes «Обновлено в 23:59» to «Обновлено 14.12.26» without Relay.
- New **HOME-F21**: a 401 (token revoked) shows «Нет доступа · Войдите в Relay»; a 500 keeps the last value.
- Testability: `simctl install` once after new widget kinds (as for the Live Activity); WidgetKit Developer Mode
  (Settings → Developer) on for timing flows.

## P0 measurements (iOS 27.0 simulator, Mojo, 2026-12-15)

- **App Intents in the Bazel-built extension work.** `ios_extension(app_intents = [":RelayLiveActivityLib"])` with
  `linkopts = ["-framework", "AppIntents"]` on the library (the fork's aspect refuses a library that does not link
  AppIntents) produces `Metadata.appintents` in the appex; the gallery lists «Relay → Bot widget», Edit Widget shows the
  «Widget» parameter, and its list is the catalog's home cards with their emoji and bot.
- **The App Group** reaches the extension on the simulator through `RelayWidgetEntitlements` (`__entitlements`
  section); the first `simctl install` registers the new kinds (as for the Live Activity).
- **The default trick fails (review decision 4 confirmed).** A widget added while a card was the default showed it,
  but Edit Widget showed the parameter unset, and when the default changed (another «На экран «Домой»») the
  *unedited* widget switched to the new card; with `defaultResult()` nil the system took the first suggested card, which
  moves as well. → `defaultResult()` returns a fixed «Выберите виджет» entity (`choose`); a widget with no card chosen says
  «Удерживайте виджет и выберите «Изменить виджет»» (or «Попросите бота сделать виджет» when there are no cards); the
  sheet's 4th step is «Удерживайте новый виджет → «Изменить виджет» → «Виджет» и выберите этот». HOME-F1 gains that
  step; HOME-F18 holds by construction.
- **`.pushHandler(_:)` (iOS 26) cannot be added to the one kind conditionally:** `Widget.body` has no result builder and
  `WidgetBundleBuilder` has no `buildEither`, so an iOS 26 variant of the same kind cannot coexist with the iOS 17 one.
  Widget push (P3) therefore needs either a second kind for iOS 26+ (with the iOS 17 kind's families emptied on 26 at
  run time) or the home widgets' floor raised to 26. Decided at P3; the server side (registration, sender) is built.
- **The chat button** (Telegram inline URL button under the announcement) met Telegram's «Open link?» prompt: `relay://home`
  links are now in-app links (`mattermostIsInAppLink`), as server links are.
- **The score's default text transition** left a ghosted digit in the archived widget after a tap; scores then used
  `.contentTransition(.numericText(value:))`, which froze the same way (rc-3, HOME-014): after a burst of «+» taps the
  Home Screen kept a frame from inside the roll («3 : 2», the «2» half-rolled) for minutes while the server, the App
  Group copy and the widget's accessibility tree said 3 : 3. **Scores change without an animation**
  (`.contentTransition(.identity)`, no transaction animation). Scenario `home-widgets/score-quick-taps` reads the
  score as drawn (OCR), not by the accessibility tree, which never showed the stale frame.
- **The fetched copy only moves forward (rc-3, HOME-014 hardening).** The extension's list fetch (a timeline's
  `prepare`) and the taps' score answers both write `server-<account>.json` on a reentrant actor: a list taken before
  the last op, or a 304 that wrote back the copy read when the request left, could land after the answer with an older
  score. The copy now changes only under a `flock` (`mutateFetched`); a list is merged per card (the later state by
  `updated_at`, then `data_rev`, stays; a card whose ops are being posted keeps its copy until their answer). An
  answer is written first, with the answered op ids and their `data_rev` (`acked`), and only then do the ops leave
  the overlay; resolution skips queued ops the chosen copy already holds, and a timeline reads the overlay before the
  copy.
- **Large cards start under the title (rc-3, HOME-013):** an 8 pt gap under the title row, the spare room at the
  bottom (the body was centred). Scenario `home-widgets/large-top-aligned`.

## As built (iOS v1, branch `relay/home-widgets`)

- **Server plugin 0.18.0** (`infra/relay-browser/server/home.go`, `homepush.go`; tests `home_test.go`,
  `homepush_test.go`): the home space (`home:` keys, `/v1/home…`, `home_changed`), copied from the Hub's handlers rather
  than parametrised (the Hub's POST/PATCH are built around html, data, mute, relevance and sizes); shared helpers
  reused; the Hub unchanged except `checkTemplateFields(…, maxRows)`. Deviations: device live writes and score actions
  move the person's home rev (the extension's `if_rev` poll must see them); an unchanged re-post answers
  `not_modified` and posts nothing; bot writes keep the Hub's 2 s limit (person taps do not count); the announce post
  has `relay_home {slug, bot, title}` + `relay_browser_note`; `home_changed` also carries the full `widget` view and the
  writer's `device_id`; a score request over 50 ops / 10 s is refused whole. Push registry and sender are built and
  tested with a fake sender (relay-calls **0.4.0** allows push type `widgets`); not deployed (mmdev runs relay-calls
  0.2.1). Vectors: `infra/relay-browser/hub/home-vectors.json` (98 cases, `home_vectors.py`).
- **Hermes 0.27.0 / skill 0.10.0:** `relay_home_widget_post|update|remove|list` (`relay_browser/home_widgets.py`),
  `references/home-widgets.md`; 595 tests.
- **iOS:** `submodules/RelayHomeWidgetKit` (catalog, keys, store, content rules = the vectors, stamp, overlay,
  resolution, server client; SwiftPM suite 30 tests incl. all 98 vectors), `submodules/RelayHomeWidgetUI` (views per
  template × family, accessory views, the preview), the extension (`Telegram/RelayLiveActivity/RelayHomeWidget.swift`,
  `RelayHomeExtensionSync.swift`: two kinds `org.relaychat.home` and `org.relaychat.home.lock`, the picker, timelines,
  the extension's fetch and score ops), the app (`RelayAppsCore/RelayHomeCards.swift`: the per-account store and the
  catalog writer; `TelegramUI/Sources/RelayHomeWidgets.swift`, `RelayHomeAddSheet.swift`,
  `RelayHomeWidgetsListController.swift`; the chat button in `PostConverter`; Settings › Home Screen Widgets;
  `nav do=home` debug ops); Telegram's `WidgetDataContext` is off under Relay.
- **Live cards on home cards: not yet supported (rc-2, HOME-010).** The app does not run phone-side sources for home
  cards (the Hub's live runner is bound to Hub cards), so a card bound `live` kept the bot's placeholder for good. To
  keep the bot honest, v1 refuses the binding: the server plugin (0.21.0) answers `bad_widget` «live is not supported
  for Home Screen widgets yet …» (the code stays behind `homeLiveSupported`), the Hermes plugin (0.29.0) refuses it
  before sending and no longer offers it, and the skill (0.12.0) says the bot keeps a card current with its updates.
  Unbinding (`live: null`) still works for a card bound earlier. Flow HOME-F5 tests the refusal
  (`home-widgets/live-card`). Backlog: a runner entry for placed live home cards (foreground + the background
  participant), then `homeLiveSupported = true` and the tool's `live` again.
