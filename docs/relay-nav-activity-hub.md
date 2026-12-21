# Navigation: Activity tab, Apps button, apps in agent chats, the Hub (2026-12-05)

Owner (verbatim): "OPTION 3 is cool and having option to show the apps even when we chat with an agent from OPTION 5 is
also needed. Pull-down hub is a new entity that I want to have alongside "apps" so agents could place some small
informative widget to. Implement"

Options page: `~/prototypes/relay-navigation/index.html` (mock model `~/relay-builds/navigation-mockups/nav.js`).
Option 3: tabs **Chats · Activity · Settings** and a round **Apps** button beside the bar; long-press = recent apps and
widget peeks. Option 5 (the part taken): in a bot's DM an **Apps** pill left of the composer lists that bot's apps and
widgets. Option 6's pull-down panel becomes the **Hub**, a new surface *beside* Apps for small bot-placed widgets.

Versions: server plugin **0.13.0**, Hermes plugin **0.20.0**, skill **0.6.0**. Branches: iOS `relay/nav-activity-hub`
(worktree `ios-nav`, from `relay/apps-ipad` 9bfc678a10), Android `relay-nav-activity-hub` (from `relay-apps-layout`
5f3ccbbe4). Design reviewed by Fable 5.2 before coding; its decisions are folded in (summary at the end).

**Coordination.** The apps-layout iPad / per-device work (plugin 0.12.1, Hermes 0.19.1) is still uncommitted in
`ios-appslayout` and `relay-android-wt/apps-layout`. Until it lands, nav work stays in new files where it can
(`hub.go`, `hub.py`, `RelayHub*.swift`, `RelayActivity*.swift`, Android `relay/hub/*`), and edits to shared files
(`RelayAppsTabController`, `RelayAppCard`, `RelayAppsManager`, `RelayAgentBrowserDebug`, `main.go`, `plugin.json`,
`plugin.yaml`, `SKILL.md`) are small and additive, so the merge stays mechanical.

## 1. Tab bar

| | Today | After |
|---|---|---|
| iPhone | Chats · Threads · Mentions · Apps · Settings | Chats · Activity · Settings + round Apps button |
| iPad (side bar) | same five | Chats · Activity · Apps · Settings (Apps drawn as a normal side item) |
| Android | Chats · Threads · Mentions · Apps · Settings · Profile | Chats · Activity · Settings · Profile + round Apps button |

- **Apps stays a tab controller on every device.** On a horizontal (phone) bar TabBarComponent draws that one item as
  the round 64 pt glass button right of the bar (the never-used search accessory's slot and geometry); on the iPad
  side bar it is an ordinary item. The controller list is the same everywhere, so the card host, "the tab bar stays",
  reselect-collapses-card, the agent's `app_open` and the debug lookups are unchanged.
- **Tap** selects the Apps tab (a full screen, as today). Badge on the button = today's Apps badge. **Long-press** =
  the launcher menu (§3).
- **Activity badge** = unread threads + unread channel mentions (§2.1).

## 2. Activity tab

`RelayActivityController` (MattermostUI), title "Activity", a segment control under the title (HorizontalTabsComponent,
per-segment `Tab.Badge`): **Threads · Mentions**. Segments are data-driven (a list of `{id, title, badge, content}`),
so a Reactions segment can be added later (plugin 0.13.x) without restructuring.
- **Threads**: the existing threads list content, following the chat list's team folder as the tab does now. The
  team switch is a menu button in the navigation bar, shown on the Threads segment only, for any team count.
- **Mentions**: the existing mentions list. Rows newer than their channel's `last_viewed_at` are marked unread (dot,
  bold) and sorted first, so the badge's N is visible.
- Opens on the last segment used; selecting the tab from its badge opens the segment that has unread.
- Re-tap of the tab scrolls the visible segment to top. Pushed debug screens stay.

### 2.1 Badges
- **Threads** = `MattermostSync.totalThreadsBadge` (unread followed threads).
- **Mentions** (new) = sum of server mention counts over channels that show a mention badge
  (`showsMentionBadge`; `mention_count_root` with CRT; DMs and GMs excluded because Mattermost counts every DM
  message). Clears when the channel is read on any device. The summing is a pure function in MattermostSyncCore.
  A channel mention also counts in the Chats badge (as today); that double count is accepted.
- **Tab** = Threads + Mentions; shown as "@N"-accented when any mention is unread.

## 3. The launcher menu (recents)
- `RelayAppsRecents` (RelayAppsCore, `relay-apps/<account>/recents.json`): last 8 apps, last 4 widgets used, fed by
  screen appearance, card open, widget tap (chained onto `onScreenAppearance` / `onWidgetUsed`).
- Menu (Telegram context menu): two widget peeks (their snapshots; tap opens per open mode), up to 4 recent apps,
  **Hub** (opens the Hub panel over the current root screen when the Hub has widgets), **All Apps**. Empty recents:
  the bots' apps, newest first.
- Shown from: long-press of the Apps button (phone) / Apps side item (iPad); tap of the composer Apps icon in an
  ordinary chat (§4.1).

## 4. Apps in chats

### 4.1 Ordinary chats: an Apps icon at the composer's left
- Telegram's bot-menu slot (`menuButton` in `ChatTextInputPanelNode`) shows a small Apps icon when the person has any
  apps. It hides while the keyboard is up. Tap = the launcher menu (§3). Nothing floats over the history.
- Not shown in selection/search mode or when no apps exist.

### 4.2 Bot DMs (and bot-topic forums): the Apps pill
- In a DM with a bot that has apps for this person (`manager.apps.filter { $0.botUserId == botId }`), the same slot
  shows a labelled **Apps** pill (option 5's mock), in every topic of a bot forum DM and in its "All" view. It stays
  with the keyboard up (it is part of the composer). A dot when one of the bot's apps has a badge.
- Tap: a menu anchored to the pill: up to 2 of the bot's widgets as peeks (snapshots, last used first), its apps (icon,
  name, updated time), "All Apps". One app and no widgets: the tap opens it directly.
- Open mode per `manager.openMode`:
  - **card**: the expand-in-place card hosted over the chat (`RelayAppCardPresenter`, a small public API in
    RelayAppsCore over the existing card; container = the chat controller's view; source = the pill's rect). The
    keyboard is dismissed; the card rests on the bottom safe area over the composer and collapses into the pill; ⤢
    pushes `RelayAppScreen`. If that app's card is up in the Apps tab, that one collapses first.
  - **fullscreen**: push `RelayAppScreen`.

## 5. The Hub

A pull-down panel of small, glanceable, read-only widgets that bots place for a person. Distinct from Apps: no pages,
no interaction, small, kept current, and each one has an end. A tap opens its link.

### 5.1 Where and how it opens
- **Chat list: inline** (redesigned 2026-12-07 after TestFlight 32304, the owner: "not what we designed"; the design
  is option 6 of `prototypes/relay-navigation/media/hub.gif`). The Hub is a band of compact cards in the stories
  row's slot, under the title and above the search field and the folder tabs, part of the list's own scroll as
  Telegram's stories row is: pulling the main list down past its top reveals it 1:1 (the list's temporary top inset
  is the band's height, `ChatListContainerNode.relayHubInset`), the search field, the tabs and the list move down
  under it, and a release snaps it open (past half its height, one light haptic there) or closed through the list's
  own scroll-ended snap (`contentScrollingEnded`). Scrolling the list up folds it behind the bar. A drag that starts
  on a card moves the list the same way. The main list only (not the archive, a folder tab, selection or search).
  No cards: no band, the pull is stock; the stories row, when it shows, keeps the slot. Revealing it whole marks the
  Hub seen (the hint's dot goes). The archive takes a second pull: a drag that began with the band open whole
  reveals it 70 pt past the band; the pull that opens the band never does. A band whose height changes while it
  shows ("N more", a card that went) lays out again and stays open whole; one that goes while it shows (Edit,
  search, a folder tab) leaves no gap. VoiceOver reads the cards only while the band shows; a card's activation is
  its tap and its menu items are its custom actions. iOS: `ChatListNavigationBar.relayHubView`, `RelayHubInlineView`,
  `RelayHubChatList.swift`; Android draws the same in DialogsActivity's stories slot.
- **The panel** (the Apps tab's pull; the launcher's Hub row and the debug open where the band cannot show: another
  folder tab, Edit, search, the stories row; other screens): drops from under the bar over a dimmed screen, past
  70 pt it opens. It draws the band's compact cards too (`RelayHubInlineView` in its sheet; one presentation
  everywhere, as on Android). Until 2026-12-07 it drew the 96 pt template pictures, which the owner met on a folder
  tab (TestFlight 32309) while the band drew compact cards.
- **Tap:** the chat list title hint (up to three stacked bot avatars left of the title, a dot when a widget changed
  since the Hub was last opened, from the person's monotonic Hub `rev`), and the launcher menu's **Hub** row: on the
  chat list they scroll the band open; elsewhere the panel opens.
- **During the pull the panel shows pictures, not live widgets** (§5.4); live views boot after it settles, visible
  tiles only.
- No widgets, or a server without the `hub` feature: no pull, no hint, no menu row.
- iPad: the panel is as wide as the chat list column; in the Apps tab centred, at most 640 pt.

### 5.2 Widgets
- **Inline cards (the chat list's band):** native cards from the template fields, not pictures: two columns, 56 pt
  tall, 8 pt apart, 12 pt from the sides, at most 8 until "N more" (which counts the composition's overflow and the
  cards past 8) shows them all, an odd last card across the row (never a lone tile at the left).
  **Option B (owner 2026-12-07):** a card whose headline (its value line, else its title) does not fit half the row
  takes the whole row, still one line ("…" only if it does not fit there either); short cards stay two to a row, in
  order; a full card goes after the pair that is open when it comes (a half card waiting for its partner takes the
  next half card), and a half card with no half card after it takes the row alone. Rows = full cards + ⌈halves / 2⌉. The fit test is not the font: a shared
  width table (per character the wider of UIKit SF Pro Bold 15 and Roboto Medium 15, in 1/1000 em) decides it the
  same on iOS and Android: fits when units × 15 ≤ (floor((grid − 8) / 2) − 24 − 40 with a visual) × 1000
  (`RelayHubCardFit`, Android `HubCardFit`; rules and generator `infra/relay-browser/hub/card_vectors.py`).
  **No bot avatar** on the card since then: the leading slot is the bot's optional `visual` (plugin 0.16.4, feature
  `hub_visual`, a meta field): `{icon: <emoji>}` on a tone-tinted square, or `{chart: spark | bars | ring}` drawn
  from the template's fields (stat spark; stat spark or a list's numeric rows; the progress percent or a stat in %),
  30 pt (34 on a full card), tinted by the tone; none or nothing to draw: no slot, the text starts at 12 pt. The
  menu's header says whose card it is ("<title>\nfrom <bot>").
  Each has the optional visual, the title (small, secondary) and one value line (15 bold): `stat` value + unit (no
  space for %, ‰, °, °C, °F: "42%", "128 мс"), else value + caption ("€1240 left"); `progress` "step · 50%" (the
  percent from the step when not given, a step out of range clamped, a percent clamped to 0–100; neither: the eta);
  `list` "first label · value +N" (at most 4 rows, rows without a label skipped); numbers in full, never in exponent
  form; texts trimmed; a title-only, custom html or unknown-template widget shows its title alone (fields.title, the
  widget's title, the slug) in the value's style. The shared vectors: `infra/relay-browser/hub/compact-lines.json`. Why not the picture at a compact height: a
  96 pt render squeezed to 56 pt is unreadable and one cropped to its top shows only a title; the templates carry
  exactly a title and a value, so they read as the design draws them, in both themes, with nothing to wait for in
  the pull. The html still draws the pictures (`hub_snapshot`); the panel shows the same compact cards as the band. A footer line under the cards
  says "N more · N hidden for now · N bots muted · Unmute" when any applies (a tap: those actions).
  `RelayHubCardContent` / `RelayHubCardFit` / `RelayHubCardVisual` / `RelayHubInlineMetrics` (pure,
  `HubInlineTests`; Android's `compactLine`, `HubCardFit`, `HubCardVisual`, `HubCardGrid` the same cases).
- **Sizes:** `s` = half width × 96 pt (2 per row), `m` = full width × 96 pt. 402 pt phone: 171×96 and 362×96. Glass
  tiles like Apps, no labels; a small bot avatar in the corner.
- **Format (client):** `html`: inline Telegram-format widget HTML (≤ 32 KB) with `data` (= the runtime's `publicData`,
  JSON ≤ **1024 bytes**, the limit Relay's native runtime accepts), rendered on iOS by Telegram's native widget
  runtime (twidget) through a small Hub host on `RelayNativeWidgetRendering`. Not interactive (tap-through).
- **Templates (server record + Hermes):** a widget may carry `template` (`stat` | `progress` | `list`) and `fields`.
  Hermes renders the template to `html` and posts both. iOS draws the html. **Android draws the three templates
  natively from `fields`** (it has no twidget glue yet); a raw-html widget without a template shows a title-only tile
  on Android.
  - `stat` fields: `title, value, unit?, caption?, delta?, trend? (up|down|flat), spark? (≤ 12 numbers), tone?`
  - `progress` fields: `title, steps? (≤ 6 labels), current? (index), percent? (0-100), eta?, caption?, tone?`
  - `list` fields: `title, rows (≤ 4 of {label, value?, state? (ok|warn|bad|info)})`
  - `tone`: `neutral | ok | warn | bad | info`. Fields ≤ 1024 bytes as JSON.
  - A data update on a template widget sends new `fields` (and Hermes re-renders the html only if the shape changed;
    otherwise the html reads `publicData`, which mirrors `fields`).
- **Link (tap):** `{chat: true}` (the bot's DM; the default), `{post: <id>}`, `{app: <id>, path?}` (close the Hub, then
  open the app full screen), `{url}` (in-app browser).
- **End:** `expires_at` (optional; the server purges lazily on read, the client hides by clock); `stale_after` (seconds;
  the tile dims when `updated_at` is older).
- **Limits:** 6 widgets per bot per person, 24 per person (`hub_full` lists the bot's slugs).
- **Relevance (hook for the relevance engine, not built here):** the record carries an optional opaque
  `relevance` object (≤ 2 KB, stored and returned unchanged). The client asks a `RelayWidgetRelevance` provider per
  widget for `{visible, score?, recheck_at?, reason?}`; the default provider says visible, no score. Hidden-by-relevance
  widgets are skipped in the panel; ordering uses the score only for widgets the person has not moved (§5.3). The same
  provider protocol is used by the Apps grid later.

### 5.3 Layout and the person's controls
- **Order and size are per device, local** (`relay-hub/<account>/layout.json`): `order` (widget ids the person moved,
  in order), `sizes` (the person's overrides). New widgets go on top; unmoved widgets follow by relevance score, then
  newest `created_at`. A bot's replace keeps the id, the position and the person's size.
- **Tile long-press menu:** Move to Top, Size ▸ Small / Wide (when the bot allows both; default: the bot's size),
  Open Chat with <bot>, **Remove**, **Mute <bot>**. On the inline band's cards (as on Android): Always Show (Smart Hub
  on) or Move to Top, Open Chat with <bot>, Mute <bot>, **Smart Hub ✓**, Remove. The Smart Hub switch is in these
  menus, no longer a row of the Hub (the owner, TestFlight 32304).
- **Remove** (server, all devices): the widget is deleted and a tombstone kept 7 days; the bot's re-post of that slug
  answers 409 `removed_by_person` unless it sends `after_removal: true` (the person asked again).
- **Mute <bot>** (server, all devices): the bot's widgets are hidden everywhere; its posts are stored; writes answer
  `muted: true`. Unmute: a footer line in the panel ("2 bots muted · Unmute").
- Reorder gesture in v1 is Move to Top (as apps-layout v1). A drag Edit sheet is a later nicety.
- **Back-fill (Smart Hub on, iOS and Android alike):** the panel flows two small tiles to a row and gives a wide one a
  row of its own, so a small tile followed by a wide one would leave half a row empty. The composition pulls the first
  small tile after that hole that may move up beside it: wide tiles never move, an unpinned tile never goes above a
  pinned one (the pinned section fills its holes only from pinned small tiles, in their order), and a tile moves at
  most once, into that one hole. The budget and "N more" are unchanged. With Smart Hub off the person's order is kept
  exactly. The rule is SPEC.md §4 "Hub composition: back-fill"; both platforms test it against
  `infra/relay-browser/relevance/vectors/compose-hub.json`.
- **Smart Hub off is ranking off, not rules off** (owner report 2026-12-21, SPEC.md §4 "Smart Hub off"): a card its
  bot's rules hide ("only while it rains": `otherwise: hide` over `data.now == 0`) is hidden with the switch either
  way; off turns off only the priority order, the budget, sizes, back-fill, scenes and new-card placement. A shown
  card whose verdict turns to hide (new data, a live card's own check) leaves the open band or panel at once; one
  that becomes visible joins an open band at its end, and the open panel at its next appearance.

### 5.4 iOS rendering and pictures
- `RelayHubStore` (RelayAppsCore): pulls `GET /v1/hub` on launch, on the `hub_changed` event, on panel open; fetches
  html by `html_rev`; persists `relay-hub/<account>/hub.json` and `html/<id>-<rev>.html`; observers.
- `RelayHubWidgetHost`: native views per widget id on `RelayNativeWidgetRendering`, at most 8 live; pictures persisted
  per (id, html_rev, data_rev, theme) in `relay-hub/<account>/pictures/`; a picture is taken after each live render
  settles and used for the pull, the launcher peek, and the agent's `hub_snapshot`.

### 5.5 Server plugin 0.13.0 (`server/hub.go`)
```
GET    /v1/hub?user_id=                       bot: {widgets (its own), muted, removed: [slugs], rev}
GET    /v1/hub                                person: {widgets (all bots; muted ones flagged), muted_bots, rev}
GET    /v1/hub/widgets/{bot}/{slug}/html      person or that bot: text/html, ETag = html_rev
POST   /v1/hub/widgets {user_id, channel_id, slug, title, html, data?, template?, fields?, size?, sizes?, link?,
                        stale_after?, expires_at?|expires_in?, relevance?, after_removal?}
                                              bot: create or replace → {ok, widget, created, visible, muted}
PATCH  /v1/hub/widgets/{slug} {user_id, channel_id, data?, fields?, html?, template?, title?, size?, sizes?, link?,
                        stale_after?, expires_at?|expires_in?, relevance?, if_data_rev?}
                                              bot → {ok, widget, visible, muted}; 429 {retry_after} for data faster
                                              than one update per 2 s per widget
DELETE /v1/hub/widgets/{slug}?user_id=&channel_id=          bot
DELETE /v1/hub/widgets/{bot}/{slug}                         person: remove (tombstone 7 d)
PUT    /v1/hub/mute {bot, muted}                            person
WS     hub_changed {bot, slug, kind: post|update|remove|mute, rev, data_rev?, data?, fields?, html_rev?}
v2 command  hub_snapshot {slug?, theme?}  (feature `hub_snapshot`, iOS): the device renders the bot's Hub widgets
            offscreen and returns one PNG (Mac render fallback in Hermes)
features: `hub` in /v2/config and the command features
```
- Widget meta in the list: `{id: "<bot_id>.<slug>", bot, bot_username, bot_display_name, channel_id, slug, title, size,
  sizes, link, template?, fields?, data, data_rev, html_rev, stale_after?, expires_at?, relevance?, created_at,
  updated_at}`. The list never carries html.
- Storage: `hub:<user>` = `{widgets: {<bot>: {<slug>: meta-without-data}}, muted: [bots], removed:
  {<bot>/<slug>: until}}` (CAS, 20 retries); `hubw:<user>:<bot>:<slug>` = `{html, html_rev, data, fields, data_rev,
  data_at, updated_at}`, so a data tick does not CAS the index. *As built:* the person's `rev` is its own small counter
  key `hubrev:<user>` (not in the index), so a data tick moves it too without touching the index.
- Auth as apps: `checkBotAndPerson`; bots only touch their own widgets; the `WidgetBots` allowlist applies. Slug
  `^[a-z0-9-]{1,30}$`. html ≤ 32 KB, data/fields ≤ 1024 bytes JSON each, relevance ≤ 2 KB.

### 5.6 Hermes 0.20.0 (`relay_browser/hub.py`, toolset `relay_apps`)
- `relay_hub_post(slug, title, template?+fields? | html?+data?, size?, link?, expires_in?, stale_after?, after_removal?)`
- `relay_hub_update(slug, fields? | data?, html?, title?, size?, link?, expires_in?, stale_after?)`
- `relay_hub_remove(slug)`, `relay_hub_list()` (its widgets, muted, removed slugs)
- `relay_widget_snapshot(hub=<slug>|"all")` → `hub_snapshot`, Mac fallback with the Hub tile sizes (171×96, 362×96).
- Templates rendered to Telegram-format HTML (light/dark via the runtime's theme vars), reading `publicData` so a
  `fields` update re-renders without new html.
- Guidance (tool descriptions + skill `references/hub.md`, one additive line in SKILL.md): **Hub** = fits 96 pt, read
  at a glance, no interaction, kept current by updates, has an end (`expires_in` or remove when done): status, a
  number, a task's or a delivery's progress, the weather. **Apps widget** = taller, interactive, or part of an app.
  **Chat widget** = the answer to this message. Never mirror an Apps widget into the Hub. The Hub never notifies: if
  the person must act, send a message. One widget per topic; update instead of re-posting; at most 2–3 per bot unless
  asked; respect `muted` and `removed_by_person`.

## 6. Debug remote, smoke, tests
- iOS debug remote `nav do=state|tab|segment|apps-button|launcher|composer-apps|hub-open|hub-close|hub-state|hub-move|
  hub-size|hub-remove|hub-mute|hub-unmute` (`RelayDebugNav.swift`); Android `DEBUG_NAV` broadcast with the same ops.
- Smoke `tools/relay-agent-browser-smoke.py --nav` (iOS `--udid --axe`; Android `Tools/relay-agent-browser-smoke.py
  --nav`): tab bar, segment badges after a seeded thread reply and channel mention, Apps button tap and long-press,
  composer Apps icon in an ordinary chat, bot DM pill and card, Hub via a scripted bot (template post, data update,
  remove), Move to Top and Remove by the person, mute and unmute, pull gesture.
- Unit tests: MattermostSyncCore (mention totals), RelayAppsCore (recents; Hub layout: order, new on top, relevance
  order for unmoved, size overrides, expiry, stale; store merge of `hub_changed` inline data), TabBarLayout (the round
  item), Go `hub_test.go`, Hermes `test_hub.py` (tools, templates, errors, old plugin), Android JVM (`HubLayoutTest`,
  template rendering model, totals).
- Real-model run: the dev bot (relaybrowser) posts a template widget, updates it, removes it; checked on both platforms.

## 7. Android
Same protocol and behaviour. MainTabsActivity: TABS_COUNT 6 → 5 positions (Chats, Activity, Apps, Settings, Profile)
with Apps drawn as a 56 dp round button at the end of `tabsViewWrapper` (bar width = min(328 dp, screen − button −
margins)); long-press = `ItemOptions` launcher (the `openFoldersSelector` pattern). Activity = a fragment with a
segment strip hosting the Threads and Mentions views. Composer: Apps icon / bot pill in ChatActivityEnterView's bot-menu
slot (`RelayThreadFollow.isBot`); the card host generalized off `RelayAppsTab` for ChatActivity. Hub: DialogsActivity's
unused stories overscroll path drives the Hub panel; templates drawn natively; title-only tile for raw html.

## Review decisions (Fable 5.2)
- **Changed from the draft:** Apps stays a tab controller everywhere, drawn as the round button on phone bars (no
  `.modal` presentation: later pushes would land in the sheet); no floating button in chats (the composer's bot-menu
  slot instead: the column sits over the last outgoing bubble's ticks); no conditional history inset; Activity =
  Threads · Mentions (no "All": new merge code; Reactions: a separate feature, segments made data-driven); Mentions
  rows get an unread state; Hub data ≤ 1024 bytes; the pull drags pictures; html never in the list; data inline in the
  event; 2 s coalescing; templates stored server-side and drawn natively on Android; one pull threshold shared with
  the archive reveal; feature gating.
- **Cut for this build:** `format: app`, size `l`, interactive Hub widgets, device reports and bot-side Hub ordering,
  the Edit sheet, Reactions, Android `hub_snapshot`.
- **NICE, later:** Reactions at 0.13.x, a scale-from-button transition into Apps, a Hub pull on Activity, drag reorder.

## Server and Hermes: as built (2026-12-05)

Server plugin 0.13.0 (`infra/relay-browser/server/hub.go`, `hub_test.go`; one case in `main.go`, the `hub_snapshot`
check in `checkCommand`, `hub` + `hub_snapshot` in `pluginFeatures`, `featureFor[hub_snapshot]`). Routes exactly as
§5.5. Details the clients rely on:

- **Lists.** Person: `{widgets: [meta…], muted_bots: [bot ids], rev}`; a muted bot's widgets carry `muted: true`;
  widgets of bots outside `WidgetBots` (or deleted) are left out; expired widgets and tombstones are purged on read.
  Bot: `{widgets, muted: bool, removed: [slugs], removed_until: {slug: ms}, rev, limits: {per_bot, per_person,
  used_by_you, used}}`. Meta as §5.5, `data` = the stored JSON value or `null`, `fields` only on template widgets,
  newest `created_at` first. Never html.
- **html.** `GET …/{bot}/{slug}/html` → `text/html; charset=utf-8`, `ETag: "<html_rev>"`, `X-Relay-Html-Rev`,
  `If-None-Match` (quoted or bare) → 304.
- **Writes** answer `{ok, widget, visible, muted}` (+ `created` on POST, `not_modified` on a PATCH that changed
  nothing). Errors: 400 `bad_widget`, 403 `bot_not_allowed` / `forbidden`, 404 `hub_widget_not_found`, 409
  `removed_by_person {removed_until}`, 409 `hub_full {slugs, limits}`, 409 `stale {data_rev}` (`if_data_rev`), 429
  `rate_limited {retry_after (s), retry_after_ms}` (a data/fields change within 2 s of the last; meta and html are not
  limited). A template widget's `data` mirrors `fields` when only fields are sent. `expires_in: 0` / `expires_at: 0`
  clears the end; `template: ""` turns a widget into raw html. Default size `s`, `sizes` `[size]`.
- **`hub_changed`** (to the person): `post {bot, slug, id, kind, rev, data_rev, html_rev, created}` (pull the list,
  fetch html by `html_rev`); `update {…, data_rev, html_rev, data?, fields?, meta?}`: `data`/`fields` inline when the
  data changed, `meta: true` when title/size/sizes/link/expiry/staleness/relevance/template changed (pull the list),
  a new `html_rev` means fetch the html; `remove {bot, slug, id, rev, by: bot|person}`; `mute {bot, rev, muted}`. A
  muted bot's writes are stored but send no event and do not move `rev`.
- **`hub_snapshot {slug?|"all", theme?}`**: the plugin refuses it unless the bot has that widget (404
  `hub_widget_not_found`) or any widget (404 `no_hub_widgets`); a device must list `hub_snapshot` in its ack. Expected
  result, as `widget_snapshot`: `{ok, rendered_on: "phone", image_base64, image_mime, widgets: [{id: <slug>, size,
  theme, rendered, ready, errors, overflow?, blank?}], device, total_ms}`.

Hermes 0.20.0 (`relay_browser/hub.py`, toolset `relay_apps`): the four tools of §5.6 plus `relay_hub_update` merging
`fields` into the current ones (read first, sent with `if_data_rev`, merged again once on `stale`), and waiting once on
a 429 of at most 2.5 s. **Template html contract:** each template's html is the same for every widget (values never
baked in), so a fields update never sends html; it reads `TelegramWidget.publicData` = the compact JSON text of the
widget's `data` (string, or an already-parsed object), redraws on `publicDataChanged` (and `themeChanged`), takes
colours from `--tg-theme-text-color` / `--tg-theme-hint-color` and `TelegramWidget.colorScheme` (`html.dark` /
`html.light`, `prefers-color-scheme` as fallback), keeps `html`/`body` transparent with `body{margin:0}`, lays out in
a fixed 96 px box (`.w{position:relative;height:96px;overflow:hidden}`, every line absolutely placed; never
`height:100%`, which in twidget resolves to the content's height and with `box-sizing:border-box` clipped the
captions), keeps the bottom-trailing avatar corner clear (iOS draws the bot's 18 pt avatar 8 pt in from the right and
bottom edges, `RelayHubPanel`: every line that reaches the bottom 30 px, i.e. the caption and list rows 3-4, ends 30 px
from the right; raw-html widgets are told to do the same), switches to the wide layout below/above a 300 px viewport,
and calls `TelegramWidget.ready()`. A widget posted with an older template html gets the current one with its next
`relay_hub_update` (a PATCH `html`, checked once per `html_rev`; link, expiry and relevance stay). Raw-html widgets get the same `publicData`. `relay_widget_snapshot(hub=<slug>|"all")` sends
`hub_snapshot` (server feature `hub_snapshot`, else the Mac) and falls back to `mac-render/render.mjs` kind `hub` at
171×96 / 362×96. Skill 0.6.0: `skills/relay/references/hub.md` and one line in `SKILL.md`. Smoke bot:
`tools/relay-hub-bot.py` (post / update / remove / list / html through the Hermes tools themselves; `--user` takes a
username, `--channel dm` opens the bot's DM).

Tests: Go 117 (12 new in `hub_test.go`), `go test -race ./server` green; Hermes 211 (40 new in `tests/test_hub.py`,
including the smoke bot and 12 real WebKit renders of the templates, which run when playwright-core is available).

**Revs never repeat (2026-12-06, `a7b898b1f5`).** Every `html_rev` and `data_rev` is drawn from the person's counter
`hubseq:<user>` (one number per write, so a write that changes both gives both the same number; the counter starts
above the person's `hubrev`, which every rev the first 0.13.0 code handed out also moved). Both are therefore monotonic
per person across a remove and a re-post of the same slug (by the bot, by the person, by expiry; muted bots too), so a
device's html cache keyed by id and `html_rev` never serves a removed widget's html. Revs are not consecutive per
widget: compare them for equality or order only. Go: `TestHubRevsNeverRepeatAcrossRecreation`,
`TestHubSeqStartsAboveTheHubRev`.

**Review fixes (2026-12-06).** Server: a PATCH computes the new meta from the stored one inside the index's
compare-and-set (a concurrent change of another field is kept; a widget removed meanwhile answers 404 and leaves no
body; one removed and posted again meanwhile answers 409 `replaced`, told apart by `born`, its creation number from
`hubseq`); a removed widget's body is deleted by compare-and-set only while the index still lacks the slug (a re-post
keeps its body); a template widget refuses `data` (its values are `fields`, which iOS reads as `publicData` and Android
draws); a POST that replaces a widget with new data counts against the 2 s limit; `expires_in` / `expires_at` at most
a year; the person's read drops the widgets of deleted bots and of bots no longer in `WidgetBots`. The bot's read is
`GET /v1/hub?user_id=&channel_id=` (the bot must be allowed and share the channel with the person; `rev` and `used`
are gone, and a bot with nothing of its own there sees `muted: false`). Hermes: `relay_hub_update(title=…)` on a
template widget also sets `fields.title` (what the tile draws), `data` on a template widget becomes `fields`,
`relevance: null` clears it, `html` + `fields` and `template` + `data` are refused, size `l` is refused, and
`relay_hub_post` says a re-post resets link, expiry, staleness, size and relevance.
