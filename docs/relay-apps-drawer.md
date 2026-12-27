# Apps drawer on the round Apps button (phones) — plan (2026-12-06)

Owner: "love it. build it" to `~/prototypes/relay-apps-button-choice/drawer.html`, overflow mode "1 · Pull up for
everything". Branches: iOS `relay/apps-drawer` from `relay/newera` a2077a4544 (worktree `ios-nav`, warm Bazel root),
Android `relay-apps-drawer` from `relay-newera` 1c71a01e0 (worktree `relay-android-wt/nav`). Status: plan for Fable.

## Behaviour (phone; iPad and wide windows unchanged)
- **Tap** on the round Apps button opens the drawer over the current root screen (dim + blur behind; the screen stays).
  **Backdrop** (Fable, 2026-12-07; the owner found the stock blur too heavy in TestFlight 32296): a plain Gaussian
  blur, sigma 6 pt (`inputRadius` is a sigma; 6 matches Fable's reference renders; applied again whenever UIKit
  rebuilds the effect, `RelayBackdropBlurView`), no tint, no saturation boost (iOS: the UIVisualEffectView with only its `gaussianBlur` filter,
  as Telegram's NavigationBackgroundView), and a black dim of 0.30 (dark theme) / 0.22 (light), the same at half and
  full. Both follow the sheet from closed to half (blur whole at 60 % of the way); Reduce Transparency: no blur, dim
  0.40. One factory (`RelayAppsDrawerBackdrop`) draws it for the drawer and for the picture a full-screen morph
  carries. The sheet has a 0.5 pt top hairline (white 0.12 dark, black 0.08 light).
  Tap the button again, tap the dim, swipe down, VoiceOver escape / Android back: close. **Long press**: today's
  launcher menu, unchanged. Badge unchanged. iPad side-bar item and a tap on a wide-window button: the full tab.
- **Detents:** half = 52% of the window height (bottom-anchored, above the tab bar's area), full = the status bar's
  bottom + 8 pt. Closed below half - 25%. Snapping by position projected with velocity (iOS sheet math:
  `projected = y + v * 0.2 s` decay), rubber band above full (0.55 coefficient) and below closed nothing.
- **Content:** a header (handle, "Apps", hint "Pull up for all N apps and M widgets" at half; at full the hint is
  replaced by a search field "Search N apps" that filters icons live, widgets by name too), then
  **Suggested** (top 8 apps, 4 per row, 60 pt icons with labels and the app badge), **top widgets** (at their own
  sizes, as on the Apps tab: whole bands of the widget packing, at least 2 widgets), and at full **All apps · N** (the rest, layout order) and **More widgets** (the rest).
- **Order:** the Apps tab's own composed order (the bot layouts + the person's arrangement + relevance compose: pins,
  promoted, demoted, relevance-hidden removed). Apps and widgets are taken from that one list in order; "Suggested" is
  the first 8 icons, "top widgets" the first whole bands of the widget packing holding at least 2 widgets. Relevance-hidden items are absent (no "Hidden for now" here).
  Computed once when the drawer opens (no moves while it's open).
- **Gestures:** one pan drives the sheet; at half, any upward drag or scroll on the content grows the sheet (the
  scroll view is locked until full); at full the content scrolls, and a downward drag that starts at scrollTop 0
  moves the sheet (half, then closed).
- **Taps:** an app icon opens by its open mode: **card** → the expand-in-place card over the drawer (the drawer stays
  underneath; closing the card returns to it); **full screen** → the drawer closes and `RelayAppScreen` is pushed
  (as from the Apps tab). Widget taps respect the configured opening mode. Browser opens the browser and closes the drawer.
- **Hold a widget** in the Apps drawer to open the same action menu as on the Apps tab. This works for static and
  interactive tiles. A drag cancels the hold. A completed hold consumes the release so it cannot activate the tile
  underneath. After changing size, opening mode or removing a widget, check both surfaces.
- **Rendering:** widget tiles use the Apps grid's pictures (the saved snapshot for that size and theme; native
  `renderer: telegram` widgets via the native host's picture); a missing picture shows the app icon on glass and
  asks the offscreen snapshot pipeline for one. No live web views in the drawer (it opens instantly and doesn't steal
  the grid's live pages), except for interactive widgets (below). Look: frosted dark gradient (light variant for the
  light theme), as the mock.
- **Interactive widgets** (owner, 2026-12-07): a picture has no controls, so the phone-price `dns-cart` widget's
  "Добавить в корзину" did nothing in the drawer (`"opens": false`: the tile's tap opened nothing, `lastAction`
  "the widget opens nothing") while it worked on the Apps tab. Each interactive web widget the drawer shows (Top at
  half, More widgets too at full; Telegram-rendered widgets stay pictures) gets a page of the drawer's own once the
  sheet settles, never during its move, at most 4 (`RelayAppsDrawerLiveWidgets.maxLive`, the first in the drawer's
  order). The tab's live pages stay with the tab. The tile shows its picture until the page is ready and settled
  (as the tab reveals a page), then the page, which takes the touches: `relay.agent.task` (its `tapped` user
  activation, its confirmation), `api.open`, `relay.widget.*`, data pushes (`relay:data`) work as on the tab. Its
  tile no longer highlights or opens the card itself; the page's own open (a tap outside its controls, a link,
  `relay.widget.open`) opens the card as the picture's tap did. A touch on an interactive widget still showing its
  picture (past the cap, or its page not made yet) promotes it, as the tab's `promote`: it gets a page first, and
  its next touch reaches its controls. A new version of the app reloads the page; a search re-picks the pages at
  once. A use counts as on the tab (relevance, recents, the browsing context). The automatic-purchases question
  (`confirm: 'none'`) used to present through Display's `.window(.root)`, which lands under the drawer: nobody could
  answer and the call waited two minutes. While the drawer or the Hub is up it is a system alert through their
  `RelayHubPanelHostController` (`covering`), above them. The drawer's drag still starts on a live widget (the collection view's pan), and all pages
  go when the drawer closes. Debug: per tile `live`, `liveReady`, `liveFrame`; `liveWidgets`, `liveLog`; `nav
  do=drawer-widget-js id=widget:<app>/<widget> code=`. Android: the same (`RelayAppsDrawer`). Smoke: nav smoke
  `drawer-widget` (the fixture `tools/relay-drawer-widget-fixtures/drawer-cart`, a copy of the owner's widget with a
  harmless task).
- **A new version or new data** (2026-12-07 demos: after `relay_app_push` the DHL and Roveband widgets kept their
  old pictures in the drawer until Relay was relaunched, while the open app reloaded at once). A picture counts as
  fresh only when it was taken of the app's current head and data etag: the Apps tab's picture in memory
  (`RelayWidgetHost.currentSnapshot`; the tab keeps an older one on a tile while its page reloads, and for widgets
  the push's load report rendered), the drawer's cache and the stored files are all judged the same way
  (`RelayWidgetHost.isStale`). An older picture still shows until the new one is rendered. While the drawer is up it
  watches the apps: a new head or data etag of an app lets that app's widgets render again (each key renders once per
  drawer otherwise) and refreshes the shown ones, also under an app opened from the drawer (the render waits for it to
  close). The launcher's peek takes only a current picture from the tab, else the drawer's. Debug: per tile
  `pictureStale`, and `appChanges`. Smoke: `tools/relay_demo_fixes_smoke.py --cases app-update`.
- **Accessibility:** a modal (iOS `accessibilityViewIsModal`, Android `importantForAccessibility` on the rest =
  no-hide-descendants), a Close action, the sheet's value "half height" / "full height" with increment/decrement
  actions to change detent; reduce motion: crossfade instead of slide.

## Code
- **Pure, shared logic (unit-tested on both):** `RelayAppsDrawerModel` (sections from the composed items, search
  filter, counts) and `RelayAppsDrawerDetents` (detent positions for a height/safe area, snap target from position +
  velocity, rubber band). iOS in RelayAppsCore; Android in relay-agent (`apps/AppsDrawerModel`, `AppsDrawerDetents`).
  A small shared fixture `infra/relay-browser/relevance/vectors/apps-drawer.json` (iOS repo, copied to Android) with
  snap cases and section cases keeps the two equal.
- **iOS:** `RelayAppsDrawerView` (RelayAppsCore: sheet, collection view, search, pan coordination) hosted by a
  `RelayAppsDrawerHostController` in the Telegram adapter (presents over the root like the Hub's panel host, so menus
  and cards work). The tab-bar Apps button's action changes on phones only (TabBarComponent accessory /
  `RelayAppsTabController` tab-selection hook). The card opens through `RelayAppCardPresenter` with the drawer's
  container.
- **Android:** `RelayAppsDrawer` view added to MainTabsActivity's root (above pages, below the tab bar's overlays),
  RecyclerView with a GridLayoutManager (span 4; widgets span 2), the card through the generalized `RelayAppCard`
  owner. `RelayAppsButton` tap → drawer, long press → launcher.
- **Debug:** iOS `nav do=drawer-open|drawer-close|drawer-state|drawer-detent value=half|full|closed|drawer-search q=|
  drawer-tap id=`; Android DEBUG_NAV same ops.
- **Smoke:** nav smoke `drawer` cases: tap → half; pull (real drag) → full; search filters; app opens by open mode;
  widget card opens and closing returns to the drawer; long press is still the launcher; iPad: the tap opens the tab.
  GIFs on both.

## Review decisions (Fable 5.2) — these override the plan above where they differ
- Host on the root navigation view, covering the tab bar (Android: above `tabsViewWrapper`). "Phone" = horizontal bar +
  compact width class, not the idiom. Compact height (landscape): full detent only.
- Button tap opens the drawer and must not select the tab (skip `overrideSelectedItemId` / `item.action` in the
  accessory's tap; Android `onTap` skips `relayShowApps()`). No "tap again closes" (the button is under the sheet).
- Card over the drawer in the drawer host (drawer frozen: pan and scroll off), resting on the safe areas, collapsing
  into the tapped tile; card source carries the tile's picture and corner radius; card is its own a11y modal.
  Full screen (fullscreen icons, ⤢, Browser): morph from the tile; the drawer is removed without animation at
  `RelayAppMorph.onOpened`; back returns to the root screen.
- Order: extract the Apps tab's composition (filter, `widgets_first`, verdicts, `composeApps`) out of
  `RelayAppsGridView.currentItems()` into Core, used by both; one fresh list at open, frozen while open; "All apps" and
  "More widgets" follow the same list; no recents mixed in.
- **Time moves in the drawer too** (owner, 2026-12-21: the single-hand watch «Однострелочные» read 19:05 in the drawer
  at 21:00, while the same widget opened read 21:00). A picture is a moment, and it was judged stale only by a new
  head or new data, which a clock never gets. Now (a) every web widget the drawer shows gets a live page once the
  sheet settles, the tiles on screen first (all of them, up to 10; else at most 4), interactive ones first; the page of a widget that is
  not interactive takes no touches (its tile stays the button and opens it as its picture did), and (b) a picture
  older than `RelayWidgetHost.pictureMaxAge` (120 s, the meta's `takenAt`) is stale as well, so the tiles past the
  live cap and the launcher's peek render again. A picture of a tile past the live cap runs the widget's
  `relay.browse` while it renders (never shown, as the tab's past-the-cap picture; its storage writes stay in the
  snapshot's overlay), so it holds the widget's data; a tile with a live page renders its picture without it. A web
  tile scrolled into view gets its page at the scroll's end, interactive or not. When an app's card closes over the
  drawer, that app's live tiles refresh as the tab's do (`relay.widget.onRefresh` or a reload, under a still of the page)
  and its pictures are stale (APPS-002). Regression: `apps/drawer-tiles-live`.
- Widgets: pictures (web ones live once the sheet settles: "Interactive widgets" and "Time moves" above), each at the size the tab places it (S, M or L) with the tab's geometry. All the widgets are
  packed once, on their own, in layout order, with the tab's packer and metrics (`RelayAppsGridPacker` + `RelayAppsGridMetrics.frames` + the tab's centring, tile-geometry.json): the tab's
  sizes and corner radii, no holes where the tab has icons (x may differ from the tab's). The packing's bands (runs
  of packer rows no widget spans out of: an L's rows together, two S side by side) go whole to a section: Top takes
  bands from the first until they hold at least 2 widgets (M then S,S: all three; never a half-row beside a lone S),
  More widgets the rest; each section stacks its bands with the tab's 16 pt row gap. (Every
  widget was an S square until TestFlight 32296, and an M's picture drawn into it scaled to fill lost both sides: the
  left crop the owner saw.) Pictures: the key is the tile's own size, rendered and stored at the portrait grid's tile
  for that size (the tab's files). A missing one falls back to another size's picture (M, then L, then S), drawn fit
  to the tile's width from the top, or to its height (top-aligned, centred across) when the width fit would overflow:
  never cropped or offset. A disk read by key that needs no grid; after the sheet settles, a one-at-a-time refresh in
  the widget host's hidden holder writes the same files when the meta's
  dataEtag or version differs. Debug state per widget tile: `size`, `pictureW`, `pictureH`, `pictureFit`
  (exact / width / height).
- Half detent = content through the first band of Top + bottom inset, 45–62 % by
  content; when that needs more (an L), the cap widens to fit it, up to 80 % (a clamp to 45–80 %; 52 % fallback). One
  detent and no hint when everything fits (≤ 8 apps, every widget in Top, and all of it within 80 %). Empty state.
- Gestures: drive the sheet from the collection view's own pan (no `isScrollEnabled` toggling); hand off scroll → sheet
  within one gesture only; momentum never moves the sheet; a downward release never skips a detent (full → half).
- Close on pushes the drawer didn't start (reuse the Hub's screen watch); drawer and Hub exclude each other.
- Search: no autofocus; keyboard height as the list's bottom inset; leaving full resigns and clears; resign before a
  card. Search also finds hidden icons and relevance-hidden apps.
- Android back: card, then drawer closed (no half step), then Hub; predictive-back probe reports handled without
  closing. Reduce motion: crossfade detent changes too. Lighter card dim over the drawer.
- Fixture: `relevance/vectors/apps-drawer.json` with `sections` and `snaps` (pt = dp, pt/s), synced to Android by
  `Tools/relay-relevance-sync.sh` (hash in SOURCE).
