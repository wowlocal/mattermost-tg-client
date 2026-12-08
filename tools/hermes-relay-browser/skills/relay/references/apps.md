# Relay apps and their widgets

The rules (mobile layout, no CDNs, storage, `relay.*` helpers, widget sizes and CSS) are in `relay_app_push`'s
description. This is how to work with them.

## Before writing

- `relay_app_list` first. If a similar app exists, extend it rather than making a second one (a widget needs the
  app's own storage). Look in `$HERMES_HOME/relay_apps/` too: a folder can exist for an app the list lacks, and the
  reverse.
- **The id and the folder can differ.** A new app's id can get a suffix (`water-tracker-2`): the push result's `app`
  and `note` say so. Use that id for every later call. The files stay in the folder you pushed (`folder` in the push
  result), while `relay_app_list` reports `$HERMES_HOME/relay_apps/<id>`: when they differ, pass `dir` explicitly.
- **Pull into scratch, not over your work.** `relay_app_pull` writes into the app's folder by default and overwrites
  unpublished edits. To compare with what the phone runs, pull with `dir` set to a fresh scratch folder and diff.
- Read the published behaviour before changing it. If the feature already exists and only its presentation is the
  problem, improve that rather than adding a second implementation.

## Writing

- The whole folder is uploaded (except dot files, `node_modules`, `__pycache__`; at most 2 MB): keep tests, fixtures
  and scripts outside it.
- Storage outlives versions. Keep an existing key's format (an older version may still read it); put new record types
  under a new key and merge them for display. Store timestamped records and derive totals, rather than counters that
  drift. Day buckets by local calendar date, not 24 h steps (midnight, daylight saving).
- Show what the person acts on together: the goal, the progress and what remains, in their unit. If a new default
  meets a saved custom choice, keep the saved one and offer a one-tap switch.
- Every helper error is visible in the app ("sign in needed", "Hermes offline"), never a silent blank.

## Data

- **Pushed** (`relay_app_data_put`): the value is the JSON itself. The app reads `relay.data(key)` → `{value,
  updatedAt}`, listens with `relay.onData`, and shows the age, updated on a timer so a stopped feed is visible.
- **A Hub card instead of a scheduled push** when the point is one value kept current and the phone can fetch it:
  a widget that fetches it and calls `relay.widget.card(...)`, bound to a card with `live` (`references/hub.md`,
  "Live cards"). The phone keeps it current without you or a cron job.
- **Scheduled pushes** (data that must stay fresh while the app is closed, or needs your credentials): a script in
  `$HERMES_HOME/scripts/` that `PUT`s the value as the body of `/plugins/org.relaychat.browser/v1/apps/<id>/data/<key>`
  (no `{value: …}` wrapper), reading the token from the profile's environment, never printing it, and printing nothing
  on success. Schedule it as a cron job with `no_agent=true`. Test with `hermes cron run <job-id>` and check the key's
  `updated_at` in `relay_app_list(app)`: a manual shell run does not test the cron environment.
  A site that blocks plain requests or shows a check is not scraped from your Mac: the app refreshes itself through
  Relay (`relay.browse` on load and in `relay.widget.onRefresh`), and a cron script sends plain requests only,
  without browser headers, and pushes "needs the person" when it meets a check (`references/site-checks.md`).
- **On open** (`relay.fetch` for APIs and HTML, `relay.browse` only when the page needs its own JavaScript): fetch on
  load and when the app becomes visible again, one handler for both and for a refresh button, guarded against
  overlap. Show the time of the last successful fetch, not the opening time. A missing field is not zero. On failure
  keep the last good values with their own time and name the source that failed.
- **Through you** (`relay.agent`): take exact names and schemas from `relay.agent.tools()`. Results can come as an
  object or as `{result: "<JSON>"}`: normalise both. When paginating, check the provider's total and unique ids and
  never show a partial list as complete. Draw the data first, then pass a bounded summary to `relay.agent.ask`; show
  its failure separately. `maxAge: 0` when the person wants a fresh refresh. `agent_unavailable` means your Hermes is
  down: say so in the app.

## Widget-only apps or a full app

- **Widget-only** (`{"page": false, "widgets": [...]}` in `relay.json`, no `index.html` needed): when everything the
  person needs fits on a tile and there is nothing to open: a server status light, a build badge, a counter or
  streak with a "+1" button, today's step count, the next train. The Apps tab shows its widgets only (no icon, no
  page), a tap on them does nothing, `"interactive": true` buttons still work, data pushes and refreshes work as
  for any widget. `relay_app_open` answers `no_page`; check it with the push's `phone.widgets` and `relay_widget_snapshot`.
- **A full app** (an `index.html`) when there is more than a tile: a list, history, a form, settings, a detail view.
  One widget of a full app that should not open it (a tile whose only job is its button): `"opens": false` on that
  widget; the app's icon still opens the app.
- Switching later is a push: add `index.html` and drop `"page": false` (the icon appears and taps open the app), or
  the reverse. Storage and data stay (same id, same origin).
- Older Relay builds ignore `"page": false`: they show an icon whose page says "not found: index.html". A one-line
  `index.html` ("Pulse is a widget") avoids that and is ignored by newer builds.
- The person can remove every widget of a widget-only app; its icon then comes back on the tab (a tap brings the
  widgets back). Do not treat that as a bug report.

## Hiding app icons (shortcuts), keeping the widgets and the page

- Supported since server plugin 0.9.3 / Hermes plugin 0.16.0 (2026-12-04). This replaces any older note that hiding
  the Apps-tab shortcuts needs "a separate native layout control" or that `relay_app_update` only changes name, icon
  and colour: that control now exists, and you can drive it.
- **An existing app:** `relay_app_update(app, show_icon: false)`. No new version, no reload; the phone hides the icon
  tile at once. The app keeps its page: a tap on any of its widgets opens it, and the widget's long-press menu has
  **Open <app>**. `show_icon: true` shows the icon again; `null` (or `"default"`) goes back to `relay.json`. It needs
  a widget that opens the app (one without `"opens": false`), else `no_widgets`; a later version without one turns
  it off again (the push warns).
- **A new app (or with the next push anyway):** `"show_icon": false` at the top of `relay.json`.
- **"Hide the shortcuts of all my apps that have widgets":** `relay_app_list`, then `relay_app_update(app,
  show_icon: false)` for each app whose summary says `can_hide_icon: true`. Skip the others: a widget-only app
  (`page: false`) has no icon anyway, and an app with no widget that opens it needs its icon (it is the only way in).
  Say which apps you changed and which you left.
- Not `"page": false`: that is a widget-only app, with no page at all (nothing opens). Use it only when there is
  nothing to open.
- The person decides on their own phone too: touch and hold an icon → **Hide Icon**; on a widget of an app without an
  icon → **Show Icon**. Their choice wins over yours on that phone, so if they show an icon again, do not hide it
  again unasked. If they remove every widget of such an app, its icon comes back by itself.
- Older Relay builds ignore `show_icon` and keep the icon.

## Arranging the Apps tab (`relay_apps_layout`)

- Supported since server plugin 0.12.0 / Hermes plugin 0.19.0. When the person asks you to arrange, reorder, tidy or
  "configure" their Apps tab (or right after you made or reworked several apps), do it with `relay_apps_layout`, not
  by renaming or re-pushing apps.
- **Get first:** `relay_apps_layout()` → `tiles` (every tile of yours you can place, each widget's `sizes`, each app's
  `open_mode`), `layout` (your last one), `devices` (what each phone shows now; `changed_by_person: true` means the
  person rearranged it after your layout: if they asked you for this change, just do it; if you act unasked, ask
  before undoing their arrangement).
- **Set the whole thing:** `relay_apps_layout(action: "set", tiles: [...], hidden: [...])`. `tiles` are your tiles in
  order (left to right, top to bottom), e.g. `["widget:water/today:m", "widget:steps/today:s", "app:water",
  "browser"]`; `hidden` is every other tile of yours (tiles + hidden must name all of them, else `bad_layout` lists the
  missing ones). Hidden widgets leave the tab; a hidden icon goes too unless none of the app's shown widgets opens it
  (the person needs a way in: the answer warns). Other bots' tiles follow yours; the Browser stays first unless you
  place it.
- **Build the set from what the phone shows:** take the device's current order (`devices[0].tiles`) as the
  baseline and `tiles` (the top-level list) to check what can be placed (a saved layout can hold stale tiles). Keep
  unrelated tiles and their sizes as they are; hide an app's icon only when a widget of it that stays visible has
  `opens: true`. After a set, `get` again and check each device's `applied_rev`, its tiles and its `open_modes`,
  not just your saved layout; a phone that has not synced yet: say the change is pending there. Old revisions can
  name apps that were deleted since. Leave `open_modes` out unless the person asked about taps.
- **The grid:** 4 columns on a phone. S is 2×2 (two S side by side, or an S beside four icons fill a row pair), M 4×2 and L 4×4
  span the width. Widgets have no name under them, so a widget must say what it is. Put the most used first; pair S
  widgets; hide icons of apps whose widgets open them.
- **Tap: card or full screen** (`open_modes: {app: "expand" | "fullscreen" | null}`, on each app's record): a widget
  tap expands it in place into a card over the tab (with a full-screen button) by default; an icon tap opens the app
  full screen by default. `"expand"` makes the icon expand too; `"fullscreen"` makes widgets open full screen (editors,
  maps, long lists). `null` goes back to `relay.json` `"open_mode"` and the defaults. `"card_height"` in `relay.json`
  (240 to 900 points) sets the card's height.
- **Who wins:** each phone applies your layout once, as if the person had arranged the tab that way. Their changes
  after it (Move to Top, Remove Widget, Size, Hide Icon, Tap Opens) stay until you set a layout again. A changed
  `open_mode` (or `show_icon`) on an app replaces the person's choice for that app on their phones.
- **A screen per device** (server plugin 0.12.1 / Hermes 0.19.1). `get` lists the person's `devices`: `device` id,
  `form` (`phone` | `tablet`), `size_class`, `screen` `{w, h}`, `model`, `effective_rev` (your layout that applies
  there). `set` takes `target`:
  - `"all"` (the default) replaces your phone, tablet and device layouts;
  - `"phone"` or `"tablet"` applies to that form factor (and replaces your layouts for single devices of it);
  - a device id applies to that one device.

  Each device applies the most specific layout of yours for it (its own, then its form's, then all). After a set,
  `get` again and check each device's `applied_rev` against its `effective_rev`, and read back its tiles, sizes and
  open modes; a widget only takes the sizes `tiles` lists for it (one with only M stays M everywhere).
- **Design per form factor.** Keep the phone compact: S widgets, most used first, icons of apps whose widgets open
  them hidden. On a tablet (iPad: the tab fills the window, 8 columns portrait and 12 landscape, widgets grow with the
  columns, keeping their shape)
  use bigger widgets (M and L for the ones worth reading), the glanceable ones first, and `widgets_first: true`
  (widgets, then a row of icons). Set both in one turn when the person asks for "the phone and the iPad".
- **Generated tablet screens.** A tablet that has no layout of yours gets a generated one (`generated: true`) when it
  first reports: the phone's order, the first widget at its biggest size, the next three one size up, widgets first.
  When the person asks to "redo the iPad screen", call `relay_apps_layout(action: "generate", target: "tablet")` (or
  a device id), then adjust it with `set` and the same target if they asked for more.
- **Tap: card or full screen, case by case.** The card is the default. Full screen suits readers, long documents,
  maps, games and editors; the card suits glanceable or interactive widgets and small apps. Per device:
  `set(target: "tablet", open_modes: {...})` (tiles may be left out: the arrangement stays). E.g. a reader opens full
  screen on the phone but in the card on the iPad. The person's own long-press choice always wins.
- In a card the page is narrower and shorter than the screen and gets `<html class="relay-card">`,
  `relay.presentation === "card"` and a `relay:presentation` event when the person takes it full screen: keep the
  page usable at card size (no fixed full-screen layouts).
- Older Relay builds ignore layouts (`devices` stays empty) and open everything full screen.

## Widgets in an app

- `relay_app_list(app)` shows the head's widgets: keep existing ids, add to `relay.json`.
- An action on the tile (`"interactive": true`, a real `<button>`, at least 44 px): re-read storage at tap time, write
  the app's own record format, and update the tile only after the write succeeded, or a stale tile overwrites newer
  entries. Re-read in `relay.widget.onRefresh`; handle midnight while it stays visible.
- Small tile: `"default": "s"`; the main action gets the width.
- A widget that backs a live Hub card calls `relay.widget.card(fields, {at})` with the card's template fields after
  each good fetch (`at`: the value's own time when it shows a cached one), and `relay.widget.needsPerson({blocker,
  url})` when its own `relay.fetch` lands on a sign-in page. Guard both (`relay.widget.card && …`): older Relay
  builds lack them. The phone also runs it offscreen as a card run, where `document.hidden` is true, `keep` is
  ignored and `relay.agent`, `relay.event` and `relay.state` writes do nothing (`references/hub.md`, "Live cards").
  A tile on screen that calls `card()` updates its card too.

## Task buttons (a widget that sends you on a job)

A purchase or any multi-step job on a website ("buy my usual coffee beans") is an **app task**: the widget's button
calls `relay.agent.task(spec)`; Relay opens a topic for it in your DM (your card, then the person's start message
with the steps); you run it there with the `client_browser_*` tools on the task's own page; its state shows on the
widget; the result lands in the app's data. Never build a purchase on `relay.agent.tell`: it has no state, no result
and no cancel.

- **Keep the job's config in the app's data**, so the person can read and change it: `relay_app_data_put(app,
  "task.<name>", {title, url, instructions, success, confirm, details})`. The app page shows it in a settings
  section with fields (start page, steps, done when, payment, details such as product and quantity) and saves the
  person's edits in localStorage on top of your defaults, telling you with `relay.agent.tell('task_config_edited',
  {...})` so you can store them in the data too.
- **Instructions:** numbered, concrete steps in the shop's own words ("Open the product page of the beans named in
  details", "Choose the quantity, tap Add to cart", "If the shop asks you to sign in, hand the page over"). Say what to
  check before paying (only these items, the quantity, the address, the total). No secrets in them: sign-ins and
  codes are always the person's (a hand-over).
- **Success:** the page that proves it worked and the facts to report ("The order confirmation page with an order
  number; report order_id, total and delivery_date as the page shows them"), and pass `result_keys` with those
  names: `done` is refused without them.
- **Payment rule (`confirm`):** `before_payment` (default): you stop at the final pay/order button and hand the page
  over; the person taps it and Done. `none` (automatic) only when the person asked for automatic purchases: the first
  such start asks them natively, once per app, and they can turn it off in the app's menu (Automatic Purchases);
  when they decline, the task runs `before_payment` anyway or the start throws `confirm_declined`. The view's
  `confirm` is what applies: show it on the widget.
- **The widget** (`"interactive": true`, a real `<button>`): read the config on load; call `relay.agent.task(...)`
  directly in the button's click handler (a task starts only after a tap: `needs_tap`); keep the button on the tile.

```js
const task = await relay.agent.task({name: 'buy-beans', title: '🛒 Buying coffee beans', url: cfg.url,
  instructions: cfg.instructions, success: cfg.success, data: cfg.details, confirm: cfg.confirm,
  into: 'last_order', status_key: 'buy_status', result_keys: ['order_id', 'total', 'delivery_date']});
relay.agent.task.onUpdate(task.id, render);   // state: queued, running, needs_you, done, failed, cancelled
// render: running → task.progress; needs_you → task.asked + an "Open" button; done → task.result; failed → task.error
// a tap on a running task: relay.agent.task.open(task.id) (the page while it needs the person, else the topic)
// Cancel: relay.agent.task.cancel(task.id). On load: relay.agent.task.list() finds a running one of that name.
```

- `name` makes a second tap answer the running task instead of starting another; `into` gets `{...result, task_id,
  done_at}` when it is done (the widget and relevance rules read it as data); `status_key` gets `{id, state, title,
  updated_at}` on every state change (a rule like "hide the buy widget while a purchase runs" reads it).
- Errors: `agent_unavailable` (your Hermes is down: say so on the tile), `confirm_declined`, `needs_tap`,
  `unsupported` (an older server plugin).
- A working example: `tools/relay-widget-tasks-demo/coffee` in the Relay repo (a widget, a settings page).

## Checking how it looks and runs (offscreen)

- The push result is the phone's load report: fix `phone.errors` and the `guidance` line before saying you are done.
- **Look with snapshots, never by opening.** `relay_app_snapshot(app, path?, full?, theme?)` loads the page in a fresh
  offscreen page at the phone's size and returns the picture, its visible text, title, load time, console and errors;
  `relay_widget_snapshot(app, widget?, size?, theme?)` renders each widget at its real tile size in light and dark with
  its report (`ready`, `overflow`, `background`, `errors`, timings). Nothing appears on the person's screen, and their
  open app (if any) is left alone. Do this after every push that changes what they see, and iterate from the picture.
- `relay_app_open` shows the app full screen on their phone, over whatever they are doing. Use it only when they ask
  to see the app or to use it with you; never to check a layout, an error or a widget.
- A snapshot is a fresh load: `relay.agent` calls and `relay.browse` are refused there (`code: "snapshot"`), so their
  part of the page shows its error or loading state; `relay.fetch` works. Show the helpers' errors in the app anyway.
- `browse: true` on `relay_app_snapshot` / `relay_widget_snapshot` lets the page's `relay.browse` run in the snapshot
  (on the phone, in the person's session, never shown to them); the result lists the page's calls in `native_calls`.
- Pushed data: `relay_app_list(app)` shows the data keys and when they changed; the snapshot shows them drawn.
- `rendered_on: mac, approximate: true`: the phone was away (Relay closed, offline, or an older Relay) and your Mac
  rendered it with WebKit from the server's files and data. Layout and errors are meaningful; fonts, the glass,
  `renderer: telegram` widgets (drawn from their web entry) and data behind the person's sign-ins are not. Do not
  change working code because of what only the Mac render shows.
- A good picture is not a working tap: report what you actually checked.
- Local tests are optional and proportionate (a quick Node run with stubbed `localStorage`/`relay` for tricky logic
  such as dates or merges); terminal commands may need the person's approval in the chat, which slows the turn.

## Debugging an app's data refresh

When an app's `relay.fetch` / `relay.browse` brings no fresh data, find out on the phone yourself; do not ask the
person to tap a button and read you a status line.

1. `relay_app_log(app)`: the phone's last outcomes (`kind`, `origin`, URL, `status`, `code`, `ms`, `blockers`, the
   page's `title`) and the lines your app wrote with `relay.log(...)`. Write those lines at each step of a refresh.
2. `relay_app_browse_debug(url, app, wait_for, fn)` with the app's own `waitFor` and parser: it runs the hidden tab on
   the phone now and returns `outcome`, `status`, `title`, `text` (what the page really shows on a phone), `console`,
   `timings`, `wait_for_matched`, fn's `value`, the session's cookie names and count, and a picture. Fix the parser
   against that text and run it again until `outcome: ok` with the right value; then push.
3. Check the pushed app with `relay_app_snapshot(app, path, browse: true)` (or `relay_widget_snapshot(..., browse:
   true)`).

What the codes mean:
- `http_403` (a `relay.fetch`): often a site's bot wall. Do not try to get around it; `relay.browse` loads the real
  page in the person's session and often passes where a raw request does not (afterwards `relay.fetch` may pass too).
- `wait_timeout` with `status: 200` and the right `title`: the page loaded, but your `waitFor` never matched. The phone
  gets the mobile layout (different elements, different spacing): read `text` and fix the parser. This is what broke
  the Ozon tree widget (Ozon's phone price block is `webMobPriceCompact`, written `2 528 ₽ 15 000 ₽15 000 ₽`).
- `needs_person` + `login`: the person is not signed in to that site in Relay's browser (`cookies.before.count` 0).
  `challenge` / `captcha`: a site check that did not clear by itself. With `interactive: true` Relay shows the page
  to the person once; tell them why in the app.
- `timeout`, `load_failed`, `script_error`: see `message` (and `pageStack`).

Sessions: `relay.browse` and `relay.fetch` use the person's own in-app browser session for every website by default
(signed in to a shop in Relay's browser = signed in in your app's hidden tab). `session: 'isolated'` opts out: a clean
store, for a page that must not see or change their session; it is never shown to them.

## Versions

- `relay_app_rollback` makes a new version copying the old one: check the new head's `from`. Your folder still holds
  the newer files: pull (into the folder, deliberately) before editing again, or the next push brings them back.
- `relay_app_update` renames the tile only; the app's `<title>` and headings change only with a push.
