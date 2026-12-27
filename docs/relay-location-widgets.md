# Location-aware widgets: platform enablers (spec, 2026-12-21)

Tier: **T2 new capability** on existing surfaces (Home Screen widgets, Apps, the client command channel). Areas:
`home-widgets`, `apps`. Branches: plugin, server, docs `relay/location` (from `relay/widget-links`, worktree
`ios-loc`); iOS `relay/location-app` (from `relay/agent-browser`, worktree `ios-loc-app`); Android `relay-location`
(from `relay-rc-3`, `~/Developer/relay-android-wt/loc`). Versions: server plugin **0.25.0**, Hermes plugin
`relay_browser` **0.35.0**, skill `relay` **0.18.0** (0.33/0.34, 0.24 and skill 0.16/0.17 are taken by
`relay/rc-4-vlad`; renumbered at merge). In `relay/rc-4-int` (2026-12-21) rc-4-vlad already took those numbers, so the
merge ships server plugin **0.26.0**, Hermes `relay_browser` **0.36.0**, skill `relay` **0.19.0**.

## The ask

The owner, by voice, to their agent (Whisper transcript): «Я хочу иметь виджет, который получает мою текущую локацию
по приложению, по гео, через API, не по IP-адресу, а по геолокации, и показывает мне виджет до ближайшей точки, типа
сколько дойти до ближайшей точки, где поставят мне печать. И по нажатию на этот виджет мне должен строиться 2ГИС
путь. При этом я должен иметь возможность на этом виджете отметить, что типа эта печатка уже есть.» Context: the
stamp points of «Пашпарт вандроўніка» in Minsk, and «Смачна кава» (пл. Ленина, 9, Мозырь).

To us: «нужна реализация энейблеров для такого юзкейса» and «не нужно special case-ить, делать энейблеры, платформенные
апи». So nothing here is named after stamps or 2GIS: the agent builds this widget, and others like it, from generic
capabilities.

## Decisions

### D1. A Home Screen `list` the phone works itself (no new template)

The existing home `list` card gains optional row extras and three card keys (server `home_rows.go`, Hermes
`home_lists.py`). The Hub's list is unchanged.

```
rows[]:    {label, value?, state?, id?, detail? (<= 96), lat?, lon? (both or neither),
            link?: "url" | {url, open?: in_app|external|app, fallback?: https}}
bind?:     {sort?: distance|none, filter?: {<key>: bool|int}, limit?: 1..8, show?: [distance, walk]}
action?:   {type: toggle, key, label, on_label?} | {type: counter, key, label, step? 1..100, min?, max?}
row_state?: {<row id>: {<key>: bool|int}}
```

- With `bind` or `action`: up to 30 rows and 6144 bytes; every row needs an `id` (Hermes makes it from the label by
  transliteration). Otherwise 8 rows and 2048 bytes, as before.
- `filter` draws a row only when its `row_state` matches (a missing value is false / 0), so `{done: false}` hides
  rows the person marked. Rows without coordinates sort last.
- Row links follow the card link rules of `relay/widget-links` (`parseHubLink`): http(s), or `tel:`, `mailto:`, an
  app's scheme with `open: app`; `fallback` is the https page opened when an app link cannot open.
- Old servers refuse the new keys (`bad_widget`); old clients draw a plain list (label, value).

### D2. The location stays on the phone

The phone sorts by its own distance, computes the walking estimate and filters; the server and the bot only ever see
the rows and the marks. Baseline estimate: great-circle distance × 1.25 (street detour) at 4.8 km/h, minutes
rounded up, at least 1. No routing API: 2GIS's routing API needs a key, Yandex's too, and the public OSRM demo
server is for light non-production use only (its usage policy), so it is left out. If a free key-less router is
wanted later, it plugs in behind the same `show: [walk]`.

- **iOS:** the widget extension has `NSWidgetWantsLocation`; location for widgets runs on the app's when-in-use
  authorization (`CLLocationManager.isAuthorizedForWidgetUpdates`). The OS prompt is the only one, asked when the
  person first opens Relay from such a widget (or adds it from the sheet). Not authorised: the widget says so
  («Разрешите геопозицию», tap opens Relay, which asks or sends to Settings) and still lists the rows unsorted. The
  last fix is kept in the App Group, with its time.
- **Android (phase 2):** fused / `LocationManager` with the normal runtime permission, the widget's update job.
- **Refresh cadence is the platform's**: an iOS widget gets a new fix only when its timeline reloads (WidgetKit's
  daily budget, about every 15–30 min, plus every Relay foreground); walking past a point does not redraw it at once.

### D3. Tap → the row's link

A tap on a row opens its `link` with the widget-links modes (`open: app` → the app if installed, else the https URL
or `fallback` in Relay's browser). The agent chooses the map: a 2GIS walking route
`https://2gis.by/directions/points/%7C<lon>%2C<lat>` (the format Vitalik already used; the app link
`dgis://2gis.ru/routeSearch/rsType/pedestrian/to/<lon>,<lat>` with that page as `fallback`), Yandex
`https://yandex.by/maps/?rtext=~<lat>,<lon>&rtt=pd`, Apple `https://maps.apple.com/?daddr=<lat>,<lon>&dirflg=w`,
Google `https://www.google.com/maps/dir/?api=1&destination=<lat>,<lon>&travelmode=walking`. No map is special-cased in
code.

### D4. Row actions: offline-safe, exactly once, undo

`POST /v1/home/widgets/{bot}/{slug}/action` takes row ops beside the scoreboard's:
`{ops: [{op_id, row, key, set: bool|int} | {op_id, row, key, add: int}]}`. Applied in order into `row_state`
(set semantics, so undo is `set: false`), idempotent by `op_id` (the scoreboard's last-64 store), counters clamped
to the action's `min` (default 0) / `max` (default 9999), the same rate cap (50 ops / 10 s), answer and
`home_changed` event (`by: person`). A row the list lacks: acknowledged, no change. Row ops on a card without an
action: 409 `wrong_template`; a score op on a list keeps its old `not_scoreboard`. The phone queues taps exactly as
the scoreboard's ± (the overlay, drained by the intent, the timeline and the app). A bot's POST replace without
`row_state` keeps the stored one; PATCH merges top-level keys as before.

### D5. Agent tools (Hermes 0.35.0, skill 0.18.0)

- `relay_home_widget_post` / `update` take the D1 keys on `template: "list"`; the post result carries a
  `device_note` (the location never reaches the bot); `relay_home_widget_list` reports `marks` (a toggle's rows `on` /
  `off` by label, a counter's `values`) beside the raw `row_state`.
- `relay_geocode(queries[≤30], city?, country?)`: OpenStreetMap Nominatim, no account; a generic User-Agent, at most
  one request per second, answers cached in the profile (`relay_browser/geocode_cache.json`, addresses only); per
  address `{ok, lat, lon, display_name, type, candidates?}` or `not_found`; never invents coordinates.
- `client_location(accuracy?, max_age_s?, timeout_s?)`: the phone's fix once, for a chat question («где
  ближайшая?»). Device action `location`, args `{accuracy, max_age_ms, timeout_ms}` → `{ok, lat, lon, accuracy_m,
  at}` or `location_denied | location_unavailable | location_timeout`; the server gives it only to a device whose
  ack lists the feature `location` (an older Relay: `unsupported`). No task page, no wake.
- Apps: `relay.location({accuracy, maxAge, timeout})`, `relay.location.watch(fn, opts)` / `.clear(id)` and a
  `navigator.geolocation` that works; an app must draw a state for `denied`, `unavailable` and `timeout` and never
  hang (skill `references/apps.md`, "Location in apps").
- GenUI: the screen-offer line of the always-on guide names «nearest X»; a `screen_offer` source «геопозиция
  телефона» counts as live; `relay_geocode`'s result says when to offer the list (once, `where: home`).

## Acceptance flows

Standard invariants apply (create adds exactly one, a mark changes exactly one row, cancel changes nothing, survives
relaunch). Data: the Minsk points above plus Mozyr; the person on mmdev (carol/bob/dave for the real bot).

**LOC-F1.** Bot posts a list of 10 points with `bind {sort: distance, filter: {done: false}, show: [distance, walk]}`
and a toggle «Уже есть»; the simulator's location is set near the Kupala museum → the person places the widget →
sees the nearest unmarked point first with «350 м · 5 мин»-style distance and minutes → still true: the bot's list on
the server has no location in it.

**LOC-F2.** The location moves to the other end of the city (`simctl location set`, `adb emu geo fix`) and Relay is
opened (or the timeline reloads) → the nearest point and its minutes change → still true: no request carried the
location.

**LOC-F3.** Offline, the person taps «Уже есть» on the nearest point → it leaves the widget at once and the next point
shows → online again → the server's `row_state` has exactly that one change and the bot's `relay_home_widget_list`
shows it in `marks.on`.

**LOC-F4.** The person undoes the mark (Hub tile or app view, or the widget's marked-rows view) → the point is back →
still true: one `set: false` op on the server, no duplicate.

**LOC-F5.** The person taps a row whose link is the 2GIS route with `open: app` → 2GIS opens with the walking route;
on the simulators (no 2GIS) its https route page opens in Relay's browser.

**LOC-F6.** Location permission denied (or never asked) → the widget says «Разрешите геопозицию» and lists the
points unsorted → tap opens Relay, which shows the system prompt or the way to Settings → still true: nothing else
asks.

**LOC-F7 (real model).** On `relaybrowser` as a test user: «сделай виджет: ближайшая точка из этого списка… и чтобы
отмечать, где уже есть печать» with the addresses → the bot geocodes them (`relay_geocode`), offers the widget once or
posts it when asked, with `bind`, the toggle and route links → answers how to add it and never claims it was added.

**LOC-F8.** The bot re-posts the list with a changed detail → the person's marks stay; the bot sends `row_state:
null` only when the person asks to start over.

**LOC-F9.** In chat «где ближайшая?» → the bot calls `client_location` → the answer names the nearest point and
distance → still true: the coordinates are not repeated or stored.

**LOC-F10 (Apps).** A Relay App written for the web (`navigator.geolocation.getCurrentPosition`, unchanged: the copy
of a live agent's «Печати» app, 99 points, `tools/relay_qa/fixtures/location/stamps`) is opened → the OS prompt the
first time (no Relay prompt) → the page shows its position and the nearest point → still true: a page nobody sees
(a snapshot, a Hub card's run) never prompts and gets `denied` (code 1) at once when not allowed.

**LOC-F11 (Apps).** The app's «Обновить гео» → an answer within seconds (a fix, or the error callback with code 1, 2
or 3) → still true: nothing hangs (rc-3: no prompt, no error, nothing).

## Tests

- Go (`mbp-test go`): `TestHomeListRowsValidation`, `TestHomeListRowOps`, `TestHomeListCounterOps`,
  `TestHomeListBotWritesKeepTheMarks`, and the whole suite.
- Hermes (`python3 -m unittest discover -s tests`): `tests/test_home_lists.py` (normalize, ids, links, bind, action,
  marks, post/update/list against the fake plugin, geocode with a fake Nominatim: rate limit, cache, not found;
  `client_location`'s command), and the suites whose version and tool lists moved.
- Device: the flows above as `tools/relay_qa/scenarios/location/` on the iOS lane, then Android.

## Location in Relay Apps (the enabler the owner's app needed first)

WebKit gives a `relayapp://` page no working `navigator.geolocation` (rc-3, on the owner's iPhone: «Обновить гео» did
nothing). Relay now answers it natively:

- `POST /__relay/location {enableHighAccuracy, maximumAge (ms), timeout (ms)}` → `{ok, latitude, longitude, accuracy,
  altitude, altitudeAccuracy, heading, speed, timestamp}` or `{ok: false, code: 1|2|3, error: denied|unavailable|
  timeout, message}` (iOS `RelayAppLocation` over CoreLocation when-in-use; Android `AppLocation` over LocationManager
  with the runtime permission).
- The bridge script: `relay.location({accuracy: 'high', maxAge, timeout})` → `{lat, lon, accuracy, at}` (a
  `RelayLocationError` with `code` denied/unavailable/timeout), `relay.location.watch(fn, {interval, onError})` /
  `relay.location.clear(id)`, and `navigator.geolocation` (`getCurrentPosition`, `watchPosition` (polls every
  `interval`, default 15 s, while the page is visible), `clearWatch`) with GeolocationPositionError-shaped errors.
- The OS prompt only for a page on screen; the wait for it ends after 90 s; a fix older than `maximumAge` is never
  answered; every fix is also kept in the App Group for the Home Screen lists.
- Not covered: chat widgets (Telegram's widget runtime, not a WebView) get no location on either platform.

## As built (2026-12-21)

| part | branch | commits |
|---|---|---|
| server plugin 0.25.0 | `relay/location` | `bee182fc2c`, review fixes `4dd6d23ebb` |
| Hermes 0.35.0, skill 0.18.0 | `relay/location` | `15bec82249`, review fixes `4dd6d23ebb` |
| QA scenarios, fixtures, this spec | `relay/location` | `528dc846de` and after |
| iOS | `relay/location-app` | `6d117023f7` Apps location, `8286f91903` list bindings, `e6654cde6f` build fixes, `ee4886aac1` client_location, `3b058c6cd8` review fixes, `605ed8b7de` |
| Android | `relay-location` | `d1e892b3f` Apps location, `0b5308689` list bindings, `7cace3bcf` review fixes |

Platform limits met:

- **iOS asks twice, both OS prompts:** the app's when-in-use prompt, then (once, while Relay is in front)
  «Разрешить виджетам из приложения «Relay» использовать Вашу геопозицию?» for `NSWidgetWantsLocation`. A widget can
  ask for neither: it shows «Нажмите, чтобы разрешить геопозицию» and the tap opens Relay, which asks.
- **Refresh cadence:** an iOS widget gets a fix only when its timeline runs (we ask `.after(15 min)` for cards drawn by
  distance; WidgetKit's daily budget decides) and whenever Relay comes to the front (a fresh fix at most every 2 min,
  then a reload). Walking past a point does not redraw the widget at once. Android: Relay's foreground and the 30-min
  widget job; a background job gets no new fix without background location, which Relay does not ask for.
- **2GIS:** the row link `https://2gis.ru/directions/tab/pedestrian/points/%7C<lon>%2C<lat>` with `open: app` opens
  2GIS when it claims the link, else the page in Relay's browser. A `dgis://` app link with that page as `fallback`
  works on servers from 0.23 (widget-links) on.
