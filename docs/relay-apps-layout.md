# Apps tab: expand in place, the bot arranges the tab, no widget labels (2026-12-05)

Owner (verbatim): "we want widget to not open full screen by default. full screen app possible but default should be
widget that expands as in my zip demo (120 fps something). and agent should be able to fully configure screen (reorder
etc.) and remove names under the widget because it removes precious space".

Reference: the owner's HybridGlassDemo (`~/relay-builds/120fps-demo/src`). A card expands from its tile rect into a
resting "rich" rect: full width less 20 pt margins, pinned 40 pt above the bottom safe area, with a per-widget height.
Native glass and content move on one 360 ms clock: `cubic-bezier(0.2, 0, 0, 1)`, where the web side uses DivKit's
`linear()` curve, which overshoots to 1.01. A 0.6 dim sits behind it. On close the card goes back into the source
rect. Frame sequences of an earlier rich expand and close are in `~/relay-builds/120fps-demo/frames-{expand,close}`.

Design reviewed by Fable 5.2 before coding. Its decisions are folded in below, under "Review decisions".

Versions:
- Server plugin **0.12.0** and Hermes plugin **0.19.0**, skill 0.5.0 (relay/widget-snapshot took 0.11.0 / 0.18.0 / 0.4.0).
- Branches: iOS `relay/apps-layout` (worktree `ios-appslayout`) and Android `relay-apps-layout`.

## 1. Expand in place (the card)

### What a tap does

| Tile | Default | With an explicit open mode |
|---|---|---|
| Widget of an app with a page (one that opens) | **expand**: a card over the tab with the app's page at the widget's `open` path | the app's mode |
| Icon of an app with a page | **fullscreen**: today's morph | the app's mode |
| Widget of a widget-only app, or `"opens": false` | nothing (a bounce, as before) | — |
| Browser | the browser | — |

### Open mode: who decides, first match wins

1. **The person, per app on this device.** The long-press menu has **Tap Opens ▸ Card / Full Screen**, which sets
   `RelayAppsLayoutState.openModeChoice`.
2. **The bot, on the app's record.** It sends `PATCH /v1/apps/{id} {"open_mode": "expand"|"fullscreen"|null}`, and
   `relay_apps_layout(open_modes)` calls it. The app list carries `open_mode`.
3. **The manifest:** `"open_mode"` at the top of `relay.json`. An explicit `"expand"` is kept, so the icon expands too.
4. **The tile:** a widget expands and an icon opens full screen.

When the record's value changes between pulls, the person's choice for that app goes: the bot's newer instruction
wins. `show_icon` now follows the same rule (`setBotShowIcon`), so a layout never shadows `relay_app_update(show_icon)`.

`relay.json` `"card_height"` (240 to 900 points) sets the card's height. Parser revision 5.

### The card (`RelayAppCard.swift`: `RelayAppCardView`, `RelayAppCardGeometry`)

- **Layer.** An overlay over the whole tab: Relay's tab controller view, above its navigation bar, through
  `RelayAppsGridHost.relayAppsCardContainer()`; the tab bar stays.
  - Stack, back to front: a black dim (0.40 light / 0.55 dark; no blur), the glass, the app, the tile's picture.
  - Grid scrolling is off while a card is up.
  - The widget pages behind it rest: their snapshots show, as when the tab leaves the window.
- **Content.** An ordinary `RelayAppView` without a morph, hosted by the card (`RelayAppViewHost`).
  - It is laid out at the card's size before the first frame, and the prewarm on touch-down already uses the card's size.
  - The page sits clear on the card's glass, with no safe area.
  - The capsule shows ⋯ and **⤢ Full Screen** in ✕'s place.
  - The app counts as open (data events, reloads on a new head, `manager.register`).
  - The page is told `relay.presentation = "card"|"screen"` and gets `<html class="relay-card">`, plus a
    `relay:presentation` event on every change and after each load.
- **Geometry.** `RelayAppCardGeometry.restRect` is a pure function of the host layout:
  - width: the grid's (at most 560, centred);
  - bottom: 12 pt above the tab bar (or the keyboard: the card rises above it);
  - top: at least 12 pt below the navigation bar;
  - height: `card_height`, else 72% of the space;
  - corner radius: 28.
- **Open.** The first frame puts everything on the tile's rect: the page scaled to the tile's width and masked to its
  rect, the glass, and the tile's picture, with the tile itself hidden.
  - One `UIViewPropertyAnimator` (0.40 s, a spring with damping 0.82, about 1% overshoot) moves the glass, the scale
    and mask of the app and the picture, and fades the dim in.
  - The picture cross-fades into the page over the first 35%. A page that is not loaded within the 120 ms ready gate
    fades in when it loads.
- **Collapse.** Back into the tile's current rect (or a scale-down and fade when the tile is off screen) with a cubic
  (0.2, 0, 0, 1) over 0.36 s; the picture fades in over the last 40%. Then the hand-over runs in one turn of the run
  loop: the tile shows and the card goes.
  - Triggers: a tap on the dim; a swipe down (interactive, scrubbed, finished or cancelled by position and velocity);
    VoiceOver's escape; the Apps tab item tapped again; the app deleted (instant).
  - The swipe starts in the card's top 56 pt band (grabber), or anywhere on the page while its scroll view rests at
    the top and the pan goes down. It is a pan on the page's own scroll view, so WebKit's touch handling comes first.
- **Full screen.** ⤢, or a swipe up on the grabber band, hands the same `RelayAppView` (no reload) to the full-screen
  screen with the existing morph (`prepareForFullScreen`):
  - its source is the card's rect and picture, with glass, and its way back lands on the tile;
  - the card's picture stays until the morph's own is in place (its first `setTileHidden(true)`), and the card's dim
    until the app covers the tab (`RelayAppMorph.onOpened`);
  - without a window (the tab not shown) the screen comes without a morph.
- **The agent.** `app_open` on an app whose card is up promotes the card to full screen (`manager.promoteCard`)
  instead of pushing a second screen.
- **120 Hz.** `RelayHighFrameRate.hold(for:)` holds a `CADisplayLink` at 80–120 Hz (preferred 120), in release builds
  too, during the card's open, close and scrub and the existing morph's open and close: a property animator carries no
  frame-rate hint. Only compositor properties animate. Relay sets `CADisableMinimumFrameDurationOnPhone`.
- **Reduce Motion.** A cross-fade at rest instead.
- **Probe (DEBUG).** `RelayCardFrameProbe` records, per open and close: frames, fps, the display's frame duration,
  the longest frame, p95, and frames over 1.5× (`apps do=card-state`).
- A tab switch keeps the card. A bot's new layout waits while a card, a morph or a tile menu is up
  (`layoutApplyDeferred`).

## 2. The bot arranges the tab

### Model: one revision per bot, last writer wins

- **The record.** Each bot has its own layout revision on the server (`applayout:<user>` holds `layouts[bot]` and
  the devices' reports): `{rev, bot, set_at, tiles, hidden, apps}`.
  - `tiles`: its tiles shown, in order, with sizes.
  - `hidden`: the rest of its tiles. `tiles` and `hidden` together must name every tile of the bot's apps, so leaving
    one out never hides it by mistake (`bad_layout` lists the missing ones).
  - A bot only sees and arranges its own apps' tiles and the Browser.
- **Applying.** A device applies each bot's newer revision once, oldest `set_at` first, when every app it is about has
  its head's manifest read here (`RelayAppsLayoutState.applicable` / `apply`). It applies it as if the person had
  arranged the tab that way:
  - its `tiles` go first in its order (the Browser stays first unless placed), then every other tile in its order;
  - hidden widgets are removed and hidden icons hidden;
  - an app none of whose shown widgets opens it keeps its icon, right after the named tiles (the PUT warns);
  - a tile named in neither list (a widget added since) stays where it is;
  - `appliedLayoutRevs[bot]` records it.
- **After that the tab is the person's.** Move to Top, Remove Widget, Show Widget, Size, Hide / Show Icon and Tap
  Opens change it as before, and set `changedSinceLayout`. They stay until that bot's next revision, which wins again
  over what it names.
- **Reorder.** There is no drag in v1: the review cut the jiggle mode. **Move to Top** in each tile's menu, plus the
  bot's layout, are the ways to reorder.

### Server plugin (`layout.go`, `apps.go`)

```
GET  /v1/layout?user_id=                 bot: {layout (its own), devices: [...], tiles: [placeable, with sizes and open_mode]}
PUT  /v1/layout {user_id, channel_id, tiles, hidden}   bot: a new revision (answers warnings)
GET  /v1/layout                          person: {layouts}
PUT  /v1/layout/device {device, platform, applied_revs, changed, tiles, open_modes}   a device's tab now
GET  /v1/apps                            person: also "layouts"
PATCH /v1/apps/{id} {open_mode}          the bot's open mode (expand | fullscreen | null)
WS   app_changed {app: "", kind: "layout", bot, rev}   (old devices just pull)
```

The bot's GET shows each device's report filtered to its own apps' tiles; other bots' tiles appear only as a count,
next to `changed_by_person`. A device keeps at most 8 reports, newest first.

### Hermes (`relay_browser/layout.py`)

- **Tool:** `relay_apps_layout(action: get|set, tiles?, hidden?, open_modes?)`.
  - Tiles go as objects or as short strings: `widget:<app>/<widget>:<size>`, `app:<app>`, `browser`.
  - `open_modes` patches each app's record.
- **Guidance:** in the tool description, `skills/relay/SKILL.md` and `references/apps.md` ("Arranging the Apps tab").

## 3. No labels under widgets

- **Widget tiles.** The name under them is gone and the glass fills the whole slot:
  - S: 2 columns × 2 rows (171×210 on a 402 pt phone), M 362×210, L 362×436;
  - the icon rows are unchanged, so "S + four icons" still packs;
  - VoiceOver keeps "<widget>, <app> widget", and the NEW badge stays;
  - `SnapshotMeta.rev` is 3, so the old square pictures are not shown.
- **Guidance and the Mac renderer** use the new sizes (`snapshots.py` `TILE_POINTS`), noting that older builds draw
  widgets square.
- **Icon tiles** keep their name and the data's age.

## Review decisions (Fable 5.2)

- **Kept from the draft:** a card that hosts an ordinary `RelayAppView`; a stored revision with device reports, not a
  live device command (offline devices); the glass fills the slot; icon labels stay.
- **Changed:**
  - icons open full screen by default;
  - no `expanded` widget page;
  - open mode on the app record, not in the layout;
  - one layout record per bot, with `hidden` coverage instead of "unnamed = hidden" (which could delete by omission
    and lose skipped revisions);
  - no blur;
  - no jiggle mode;
  - 0.40 s / 0.82 spring;
  - width = the grid's;
  - the card is kept on a tab switch;
  - a 120 Hz display-link hold;
  - card ↔ agent integration;
  - layout application deferred while things are up.
- **Not done** (NICE): a blurred static backdrop, a widget-level `card_height`, VoiceOver Move Earlier / Later,
  animated batch moves when a layout applies.

## Tests, smoke, measurements

- **Unit tests** (Mac Catalyst, `AppsLayoutTests.swift`):
  - the manifest;
  - list decoding;
  - open-mode precedence and record changes;
  - `show_icon` changes;
  - apply (order, other bots, hidden, unreachable icons, tiles named in neither list, skipped tiles);
  - applicable (per bot, once, oldest first, waiting for heads);
  - the person's change until the next revision;
  - the report and `move`;
  - old files;
  - the card's geometry.
- **Go** (`layout_test.go`): revisions and the event, validation (coverage, sizes, duplicates, widget-only icons),
  `open_mode` on the record, device reports and the bot's filtered view, the manifest keys.
- **Hermes** (`test_apps_layout.py`): get/set, short tile forms, hidden, open modes through PATCH, errors, an old
  plugin, the guidance.
- **Smoke** `tools/relay-agent-browser-smoke.py --layout` (needs `--udid --axe`), cases 1–11 in its docstring.
- **Debug remote:** `apps do=card-state | card-collapse | card-fullscreen | card-swipe | card-slow | open-mode | move |
  layout-report`.
