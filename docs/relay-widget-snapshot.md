# Offscreen widget and app snapshots

Status: 2026-12-05. Server plugin `org.relaychat.browser` 0.11.0, Hermes plugin `relay_browser` 0.18.0, Relay iOS
(branch `relay/widget-snapshot`) and Relay Android (branch `relay-widget-snapshot`).

The owner's request: "please can you make widget screenshoting for agent offscreen. when it is making widgets it tries
to open them to do screenshoting which is distracting".

## What caused the distraction

The bots checked their work by opening it on the person's phone. From the session logs (read-only):

- Vitalik's session of 2026-12-02 19:00 ("I want DHH's hottest posts as a widget on my home tab"): `relay_app_push`
  (with `widget_sheet`) → `relay_app_list` → `relay_app_open` → `client_browser_snapshot` / `client_browser_console`
  → `relay_app_open` → … → `relay_app_push` → `relay_app_open` → `client_browser_screenshot` → …: six
  `relay_app_open` in 15 minutes. Each one shows the app full screen over whatever the person is doing (`app_open` is
  visible on purpose, docs/relay-agent-offscreen.md). The person ended it with "Все стоп. Норм смотрится" ("all stop,
  it looks fine").
- The dev bot (`relaybrowser`): more than 30 sessions with `relay_app_push` → `relay_app_list` → `relay_app_open` →
  `client_browser_snapshot` / `client_browser_screenshot`, for apps and their widgets alike.
- The guidance told them to: `APP_GUIDANCE` said "To look at the app on the phone, relay_app_open, then the
  client_browser_* tools", and the skill's `references/apps.md` "Checking on the phone" said the same. The existing
  widget contact sheet (`widget_sheet: true`, rendered offscreen) was reachable only through a push, so to look again
  the bot opened the app.
- Chat widgets had no picture at all (`widget_report` is text): the dev bot rendered them with node and Chrome on the
  Mac through the terminal.

## Contract (v2 commands)

Three device commands, each with a device feature of the same name. All are claimed at once (no task page, no claim
deferral, no queue), need no permission or prompt, and show nothing: they render fresh pages in the widget host's
holder (alpha 0.01 at the bottom of the window; `takeSnapshot` paints right there, see the placement table in
docs/relay-agent-offscreen.md) or draw straight from Telegram's runtime, never touching the person's tiles or open app
screens. Only the app's own bot (`not_your_app` otherwise) or the post's author (`not_author`).

- `widget_snapshot {app, widget?, size?, theme?: light|dark|both, version?, wait_ms?}`: the app's widgets (all, or
  one) at their real tile size (the grid's `glassSize` on this phone; the size placed on the tab, else the default, or
  `size`), each in a fresh page of its entry in snapshot mode; `renderer: telegram` widgets from Telegram's runtime.
  Each render waits for `relay.widget.ready()` (an auto ready after 1.5 s), then for the page to settle, then
  `takeSnapshot`. Result: one PNG (a column per theme over Relay-like backdrops, each widget on a glass card with its
  label) and `widgets: [{id, name, size, theme, rendered, rendered_by: offscreen|telegram, ready, ready_ms, load_ms,
  snapshot_ms, total_ms, settled, errors, console, overflow, background, blank?, shown_in_tab, placed_size?, version}]`,
  `image_size`, `version` (and `version_note` when the device has another than asked).
- `app_snapshot {app, path?, theme?, full?, version?, wait_ms?}`: the app's page in a fresh page at the window's size
  (never the person's open app), `path` as the route, waited for its load and 0.6 s more; `full` grows the page to its
  content (at most 2400 pt, `truncated`). Result: one PNG (a phone outline per theme) and `page: {title, text (the
  visible text, 4000 characters), load_ms, errors, console, content_height, full_page, blank?}`.
- `chat_widget_snapshot {post_id, theme?, width?}` (iOS only): the post's Telegram-format widget booted offscreen with
  its current state at a bubble's width, drawn with `MessageWidgetInstance.documentImage` on a bubble of a stock light
  or dark incoming palette. Result: one PNG and `widget: {running, height, clipped, boot_ms, stopped?, error?,
  diagnostics?, blank?}`. Booted through the crash sentinel like a bubble.
- Every result: `rendered_on: "phone"`, `device` (iOS: `{model, system, width, scale, theme}`; Android: `{model}`),
  `total_ms`, `image_base64`
  with `image_mime: "image/png"` (the long edge at most 1800 px, pages 1600 px).

**Snapshot mode.** A snapshot is a load nobody sees, so it must not act: in its page `relay.browse` and every
`relay.agent` call but `status` and `tools` answer `{ok: false, error: "snapshot"}` (`tell` would wake the bot,
`call` and `ask` spend its tools and model, `browse` could show the person a sign-in). `relay.fetch` and the app's
data work. (`RelayAppPage.snapshotMode`, `RelayAppSchemeHandler.refusedInSnapshot`; Android
`WidgetHost.snapshotHandler`.) Since 2026-12-07 (plugin 0.16.3, device feature `snapshot_browse`) a bot may pass
`browse: true`: the page's `relay.browse` then runs, with `interactive: false` forced (it never shows the person
anything), the snapshot waits for the page's native calls (`browse_wait_ms`) and its report lists them in `native`
(docs/relay-agent-browser.md, "Debugging an app's data refresh").

**The feature gate (server plugin 0.11.0).** `featureFor` maps each action to its feature. A device whose ack does not
list it is refused the claim (`409 unsupported`) and noted in the record (`refused_devices`); another of the person's
devices may still take it. If none does within the ack window, the command ends `expired` with reason `unsupported`
and the bot gets `{error: "unsupported"}` (not `client_unavailable`). A v1 client never runs one. The event's
`features` gain the three names, so a device can see the plugin knows them. iOS acks `widget_snapshot`,
`app_snapshot`, `chat_widget_snapshot`; Android acks the first two. `GET /v2/config` lists the plugin's `features`;
Hermes sends a snapshot only when it lists that action (cached five minutes). An older plugin does not gate them and
forwards any action to every device, and an older Relay may ask the person for permission before it answers
`unknown_action`, so with an older plugin Hermes renders on the Mac without asking the phone. Deploy order: the server
plugin, then Hermes (the other order only costs the Mac's approximate pictures).

**Time.** A widget snapshot shares the command's time: each render (a widget in one theme) gets its share of what is
left before the deadline, at most `wait_ms` (default 5 s); a render with less than 0.5 s left is reported `rendered:
false, reason: "no time left in the command"`. Hermes gives the command 10 s plus 6 s per render (40 s to 120 s).

**Storage.** A snapshot page is at the app's origin, with the app's own storage (as its tiles are): what it reads is
the person's real state, and what its code writes on load (localStorage, IndexedDB) is written there too.

**Focus.** Snapshot pages never take the first responder (iOS `RelayAppWebView.refusesFirstResponder`, Android
`FOCUS_BLOCK_DESCENDANTS`), so a page that focuses an input on load does not take the person's keys. Their links
never open, and a Telegram-format app widget's requests never reach the bot.

## Hermes (relay_browser 0.18.0, `snapshots.py`)

- `relay_widget_snapshot(app, widget?, size?, theme?)` or `relay_widget_snapshot(post_id, theme?, width?)`, and
  `relay_app_snapshot(app, path?, theme?, full?)` (toolset `relay_apps`). They return the picture to the model
  (multimodal) with the diagnostics and a `guidance` line naming what to fix (errors, cut off, opaque background, never
  ready, blank, the chat widget's refused CSS), and always "do not open the app on the person's phone to look at it".
- `relay_widget_post` attaches the picture of the posted widget by default (`snapshot: false` to skip).
- The guidance and the skill: always look with a snapshot; never `relay_app_open`, `client_browser_screenshot` or
  `client_browser_snapshot` to look at your own app or widget; open only when the person asks to see it or use it.
  `relay_app_open`'s description says it shows the app full screen over what they are doing.
- Snapshot commands never register a presence wake and are exempt from `task_required`.

**The Mac fallback.** When the phone cannot do it (`client_unavailable`, `timeout`, `unknown`, `request_failed`,
`expired`, `busy`, `unavailable`, `not_allowed`; `unsupported` / `unknown_action` from an older Relay; an older
server plugin, `plugin_missing` / `http_404`), the tool renders on the bot's Mac with Playwright WebKit (`tools/hermes-relay-browser/mac-render/render.mjs`,
`playwright-core` 1.65.0 pinned in its `package.json`; `npm ci` there once): the app's files from the server's head
version (not the local folder), its data from the server, a `relay` stub (data, onData, age, widget.ready / onRefresh;
`relay.fetch` from the Mac without cookies; `relay.browse` and `relay.agent` refused with `snapshot`, listed in
`stubbed_calls`), Relay's widget CSS variables at the phone's tile sizes (S 171×171, M 362×171, L 362×362); chat
widgets from the post's props with a `TelegramWidget` stub and stock theme params at 347 px. The page may load only
its own files (anything else is blocked and logged). The result says `rendered_on: "mac", approximate: true` and
`fallback_reason`, the picture carries an "Approximate" banner, and the guidance tells the bot not to "fix" what only
the Mac render shows (fonts, the glass, Telegram's native runtime, data behind the person's sign-ins differ); layout
notes (overflow, background) are not raised as problems there. A phone that did not answer is not asked again for a
minute (each try costs the ack window); a `timeout` or `expiry` after a claim (a slow render) is not remembered.
`/stop` is honoured on the phone and during the Mac render (the renderer is killed). The Mac render lets the page reach
any URL through `relay.fetch` (from the Mac, without the person's cookies): the owner's own tool, no security model.

## Tests

- Server: `infra/relay-browser/server/snapshot_test.go` (refused claim, unsupported settle, capable second device,
  no device is still `client_unavailable`, v1 refused, other actions unaffected): `docker run --rm -v "$PWD":/src -w
  /src golang:1.25 go test -race ./server` in `infra/relay-browser`.
- Hermes: `tools/hermes-relay-browser/tests/test_snapshots.py` (arguments, the phone and fallback decisions, the Mac
  jobs, guidance, the widget post's picture, and three real Mac renders when node and `mac-render/node_modules` are
  there): `python3 -m unittest discover -s tests` in `tools/hermes-relay-browser`.
- iOS: `submodules/RelayApps/Tests/RelayAppsCoreTests/SnapshotTests.swift` (the sheet, the blank check, snapshot
  mode's refusals; Mac Catalyst, `tools/relay-lab-check.sh` step 5).
- Android: `relay-agent/src/test/java/org/relaychat/agent/SnapshotVerbsTest.java` (routing, no permission, no screen,
  the claim's features, refusals, themes).
- Smoke (no model): `tools/relay-widget-snapshot-smoke.py --user <person> --channel <bot DM> --out DIR --udid <sim>`
  (or `--serial emulator-5554 --android`), `--hermes` for the tools and the forced Mac fallback.

## Known issue: a stale band after a version switch (2026-12-05)

On the simulator, the first dark render of an app widget right after the device switched the app's cached version
(v2 → v1, by `version`) came out with a band of stale tiles over the widget's top; a second render was clean, and it
happened again in the same place on the full-window stage. Mitigation (not yet verified on a device): every capture
waits two animation frames and 150 ms, and a snapshot that follows a version switch captures twice and keeps the
second (`RelaySnapshotSheet.captures`, `capture`; the result's `captures`). Hermes passes the server's head as
`version`, so a switch happens only when the device was behind. Repro: snapshot an app's older version, then the head,
then the older one again, both themes.
