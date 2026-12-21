# Live Hub cards backed by Apps widgets (plan, 2026-12-08)

Status: **plan, revision 2** (after the Fable design review; what changed and why is at the end). Branches: iOS
`relay/hub-live` (worktree `~/Developer/relay-calls-integration/ios-hublive`, from `6dcd865dd4`), Android
`relay-hub-live` (worktree `~/Developer/relay-android-wt/hub-live`, from `dff1d264c`). Versions: server plugin
0.16.4 → **0.16.5**, Hermes plugin 0.24.4 → **0.25.0**, skill 0.8.2 → **0.9.0** (the background-tabs branch, which
also claims 0.16.5, takes the next number at whichever merge comes second).

**Shipped together (2026-12-08):** live Hub cards and background tabs were merged on `relay/integrate-live-bg` /
`relay-integrate-live-bg` and released as **server plugin 0.16.6, Hermes plugin 0.25.1, skill 0.9.1** (0.16.5 and
0.25.0 / 0.24.5 were never released). A card run (origin `card` / `card-tap`, a snapshot page) may call
`relay.background.status` and `eval` on an open background tab, never `open`, `media` or `close`
(`RelayAppSchemeHandler.refusedInSnapshot(cardRun:)` and `RelayAppBackgroundTabs.allowed`), and the run's deadline
clamps the eval's timeout as it does a browse's. Hub's `RelayBackgroundRefresh` participant registry is the only
scheduler; background tabs register nothing.

## The problem

- A Hub card is stored fields (`template` + `fields`, docs/relay-nav-activity-hub.md §5.2). It changes only when the bot
  (or its cron job) calls `relay_hub_update`. With Hermes or the Mac down it goes stale, and a source only the person's
  session can reach (ZONT heating pressure behind a sign-in, a site with a bot wall) needs a cron job that cannot reach it.
- An Apps widget is a page with JavaScript: it fetches its source itself (`relay.fetch`, `relay.browse` in the person's
  signed-in session) on load and in `relay.widget.onRefresh`, but only while its tile is on screen; otherwise it shows
  its last picture.
- Owner: make Hub cards live, reusing the widget mechanics.

## The idea in one paragraph

A Hub card may name an Apps widget of the same bot as its **source** (`live: {app, widget, every?}`). The phone runs
that widget **offscreen** (the machinery of `relay_widget_snapshot … browse: true`: a fresh widget page on the hidden
stage, `relay.fetch` / `relay.browse` in the person's session, never shown, `interactive: false`), the widget calls
**`relay.widget.card(fields)`** with the card's template fields, and the phone puts them on the card at once and
reports them to the server, which stores them as the card's fields (so other devices, the relevance engine and the bot
see them). Runs happen when the person reveals the Hub, in iOS background refresh, and after the app's head or data
changes. The card shows the last good value with a "checked HH:MM" stamp; when the source needs the person on this
device (sign-in, code, captcha) it keeps the value, says so, and a tap runs the widget once with the page shown to the
person (Relay's existing sign-in bar with Done). Static cards are unchanged.

## 1. Binding and data model

### Server record (plugin 0.16.5, feature `hub_live`)

Meta (index `hub:<user>`) gains one optional field set by the bot:

```
live: {app: "<app id>", widget: "<widget id>", every: <seconds>}   // every: 300 … 86400, default 900
```

- Allowed only on a template widget (`stat` | `progress` | `list`): the card's line comes from fields, so the source
  writes fields. Raw-html widgets refuse `live` (400 `bad_widget`); a PATCH that turns a live card into raw html drops
  `live`.
- `app` must be an app of the same bot for the same person (`appRecord.Bot == bot`, `User == user`, not deleted); 400
  `unknown_app` otherwise. `widget` must be in the head's `relay.json` when a head exists (400 `unknown_widget` lists
  the ids); an app with no head yet is accepted with a `warning` in the answer.
- `live: null` on PATCH unbinds. A re-post (POST) sets `live` as given (absent: none) and clears `checked_at`.
- A meta change (`meta: true` in the event) as for the other meta fields.

Body (`hubw:<user>:<bot>:<slug>`) gains `checked_at` (ms): when a device last confirmed the card's fields from its
source. Only device writes set it; a bot's fields write never moves it (a bot writing a caption is not a check); a
re-post clears it. The list's view adds `live` and `checked_at`.

**The server stores only good values.** `needs_person` and run errors are facts about one device (its own browser
session, its own network), so they stay on that device; nothing about them, no URL and no blockers, leaves the phone.

### Device write: `PUT /v1/hub/widgets/{bot}/{slug}/live`

```
{fields: {...}, age_ms: <how old the value is on the device, ≥ 0>}
→ {ok, checked_at, data_rev, changed}       // checked_at = the server's now − age_ms
```

- The person only, on their own widget that has `live` (404 `hub_widget_not_found` / 409 `not_live`).
- `fields` validated by `checkHubFields(template)` (400 `bad_fields` with the detail, which the device writes to the
  app's log for the bot). They **replace** the fields; `title` is kept from the stored fields when the device's lack it.
  `data` mirrors `fields` as for a bot's fields-only write.
- The server stamps the time (`now − age_ms`, clamped to `[0, now]`), so device clocks do not matter. A write whose
  stamp is not newer than the stored `checked_at` answers `{ok: true, stale: true, checked_at}` and changes nothing.
- Unchanged fields: only `checked_at` and `updated_at` move (no `data_rev`).
- Rate: at most one device write per widget per 20 s (429 `retry_after`), separate from the bot's 2 s limit.
- Event: `hub_changed {kind: "update", bot, slug, id, data_rev, checked_at, fields?, data?}` **without `rev`**: the
  person's `rev` does not move, so live checks never light the Hub's "updated" dot (`hasUnseenChanges` is `rev >
  seenRev`). Devices merge it without a pull (it carries data, or `checked_at` only).
- A muted bot's card: stored, no event.

Devices send a PUT only when the fields changed, or when the server's `checked_at` is older than `every / 2`.

### Device model

`RelayHubWidget` / Android `HubWidget` gain `live: {app, widget, every}?` and `checkedAt`. The store keeps a
per-account local state for live cards (`relay-hub/<account>/live.json`), keyed by **widget id + `createdAt`** (a
removed and re-posted slug starts clean):

```
{fields?, at (the value's time), status: ok | needs_person | error, blockers?, url?, reason?, lastAttempt, failures,
 pending (a PUT not yet accepted)}
```

- The card shows the local fields when their `at` is newer than the server's `checked_at`, else the server's fields.
  Local fields the server has caught up with are dropped. The local `status` (needs person, error) always comes from
  this device.
- The local fields are applied *into* the widget record the store hands out (`fields`, `data` mirror, and a separate
  `checkedAt`), without touching `dataRev`. Code keyed by revision adds the live time: the Hub pictures' key
  (`RelayHubWidgetHost.pictureName`) and the relevance signature (`RelayAppsRelevance.hubChanged`) include
  `checkedAt`. `updatedAt` (staleness, `age()`) is `max(updatedAt, checkedAt)`.
- A PUT answered 400/404/409 drops the pending local fields (and logs the reason in the app's log); 429 or no network
  keeps them pending, retried on the next store pull.

## 2. The widget → card API

In every widget page (iOS `RelayAppPage.widgetScript`, Android `widget.js`):

```js
relay.widget.card({value: 1.4, unit: "бар", tone: "ok"})              // fields of the bound card's template
relay.widget.card({value: "1.4", unit: "бар"}, {at: lastGoodTime})    // the value's own time (ms or Date)
relay.widget.needsPerson({blocker: "login", url: "https://my.zont.online/"})   // a fetch-based sign-in check
```

- `card()` posts a message at once (no animation frame: background runs have none) and returns nothing. `{at}` says
  when the value was obtained (a widget showing a cached value passes the cache's time; default: now).
- From **any** widget page that is not a plain snapshot: a tile on screen updates its bound cards for free (at most
  once a minute per card; it never starts a run). A snapshot (`relay_widget_snapshot`) drops the calls.
- No device-side copy of the server's field rules: the card parser is already defensive, and the server's 400 goes to
  the app's log.
- Old Relay builds have no `relay.widget.card`: widgets guard (`relay.widget.card && relay.widget.card(...)`).

## 3. When cards refresh (on the phone, no Hermes)

A **card run** = the widget's page loaded fresh offscreen in card mode, finished when it has called `card()` /
`needsPerson()` and its helper calls are quiet (400 ms), or at its budget: 25 s in the foreground, the remaining
background budget in the background (never under 8 s). One run at a time per device, queued in priority order, started
after the Hub's reveal animation settles.

**Due rule** (pure; `RelayHubLive` / Android `HubLive`; shared vectors `infra/relay-browser/hub/live-vectors.json`):

- skip: muted, expired, removed, snoozed or hidden by the person, no `live`, the app or widget not on the device;
- a card is **due** when `now − lastGood ≥ every` (lastGood = the newer of the local `at` and the server's
  `checked_at`: another device's fresh value counts, so two devices do not double the load) and
  `now − lastAttempt ≥ backoff`;
- backoff after an `error`: 2, 4, 8, 16 … min, capped at `every` (`failures` persisted);
- after `needs_person`: **no background runs** and no automatic runs on app changes; on a Hub reveal a run is due with
  a doubling backoff (30 min, 1 h, 2 h … capped at 24 h); the person's tap (§6) always runs;
- the person's reveal may refresh early: due when `now − lastGood ≥ min(every, 5 min)` (same backoff).

**Triggers:**

1. **Hub revealed** (iOS: the band revealed whole, `RelayHubStore.markSeen`'s caller, and the panel opened; Android:
   `RelayHubInline` reveal, `RelayHubPanel` open): queue the due cards, visible first, then those hidden by relevance
   (a value may bring them back), at most 4 per reveal.
2. **iOS background refresh.** `RelayBackgroundRefresh` gets the participant registry the background-tabs plan names
   (`addParticipant(name:priority:run: (budget) async -> Void)`; whichever branch merges first adds it, the other
   registers into it): MattermostSync first, then the participants in priority order, each given the time left of a
   28 s task budget, and the task completes only when all have returned (or at expiry). The Hub participant runs due
   cards most stale first while at least 8 s remain (in practice one or two). A run in background holds one pending
   `callAsyncJavaScript` in its page for its whole length, so WebKit keeps the content process running. **Android
   background is a separate step** (not this build): today `snapshotWidget` and `HiddenWebPage` need an Activity's
   window (WidgetHost.java ~2141, HiddenWebPage.java ~216), so a cold-process job needs new no-Activity code; it will
   be a platform `JobScheduler` job shared with the background-tabs plan, not WorkManager.
3. **App head or data changed** (`RelayAppsManager` head/data change of an app that is a source; the bot's push or a new
   version): a run of its bound cards 2 s later, coalesced, foreground only, at most once a minute per card, not
   within a failure backoff, never in `needs_person`.
4. **A tile on screen** calling `card()` (§2): a free update, no run.

## 4. The runner (reuse, not new machinery)

iOS `RelayHubLiveRunner` (new file, RelayAppsCore), the steps of `RelayWidgetHost.offscreenSnapshot`:

- `RelayAppPage(purpose: .widget(spec, size))` on `offscreenHolder()` (the window-sized stage at alpha 0.01), with
  `snapshotMode = true`, `snapshotAllowsBrowse = true` and a new `cardRun` value: `nativeOrigin` = `"card"`, the page's
  `card` / `needsPerson` messages go to the runner (a plain snapshot drops them). Size: the placed Apps size of that
  widget if it is on the Apps tab, else its default.
- No background run when there is no environment or host view (a background launch before the UI exists): it is
  skipped, not failed.
- `relay.agent` (except status/tools/task reads) answers `snapshot` as today: a card run never wakes the bot or spends
  its model. Relevance writes are sandboxed as in a snapshot.
- `RelayAppNative.respond`, origin `"card"`: browse as for `"snapshot"` (forced `interactive: false`, `show: false`,
  no `keep`) and its `timeout` clamped to the run's remaining budget, so a site check (counted after 6 s on the page)
  is classified as `needs_person` before the run ends, not cut off as a timeout. A card browse never evicts a page an
  app keeps: when the pool is full it fails `busy` (an error, backed off). The person's run (§6) is origin `"card"`
  with `interactive: true` forced instead.
- **Outcome** (pure, `RelayHubLive.outcome`):
  - any browse in the run answered `needs_person`, or the page called `needsPerson()` → `needs_person` (blockers and
    the URL from the browse's own answer, read in the scheme handler as it passes; else the requested URL) and the
    run's `card()` fields are **ignored** (a failure branch often re-sends the cached value);
  - else the run made helper calls and none succeeded → `error` (`offline`/`http_…`/`timeout`), `card()` ignored;
  - else the last `card()` → `ok` with its fields and `at`;
  - else `error` (`no_card`, `timeout`, `no_app_version`, `busy`, `script_error: …`).
- Then: local state, the card redrawn, a PUT when due (§1), and the widget's Apps tile entry marked stale (point 5).
- The page is torn down after the run (`stopLoading`, removed). No picture is taken.

Android: `WidgetHost.runCard(app, spec, size, budgetMs, interactive)` beside `snapshotWidget(… browseWaitMs)`, a
`snapshotHandler` variant with origin `card` (browse allowed, forced non-interactive unless the person's run, timeout
clamped, agent refused) that receives `card` / `needsPerson` messages and the browse answers; the outcome rules in pure
Java (`HubLive`, relay-agent). Foreground only (it needs the Activity's window, as `snapshotWidget`).

### Separability from the background-tabs work

Both plans touch `RelayBackgroundRefresh` (the same registry API, so the merge keeps one copy), the origin switch in
`RelayAppNative.respond` (one condition each), `RelayAppPage`'s bridge script (different keys: `relay.widget.card` vs
`relay.background`), `apps.py` guidance, `apps.md` and the plugin version. This branch does not touch
`RelayAppHiddenPage` or the browse internals beyond the origin switch. When both land, origin `card` is status-only for
`/__relay/background/*` (theirs). The runner, the scheduler, the local state and the card UI are new code or local
edits in Hub files.

## 5. Apps tiles kept current (the same runs)

- A card run executes the widget's own code at the app's origin, so whatever the widget caches (localStorage,
  IndexedDB) is fresh when its tile next loads.
- After an `ok` run the widget's tile entries are marked stale (`RelayWidgetHost`), so the next time the tile shows,
  it renders live and takes a new picture instead of keeping the old one.
- No picture is captured in a card run (frames do not run in background, and a different render must not become the
  tile's picture). Background runs for Apps widgets with no Hub card belong to the background-tabs plan (its
  `"background": ["refresh"]`), not this one.

## 6. What the card shows

Card layout is unchanged (option B; `RelayHubCardFit` / `HubCardFit` measure the headline only, so the fit rules do
not change). A live card adds a **trailing stamp in its title row** (12 pt, secondary, never truncated; the title
truncates before it; the pin, when shown, sits before the stamp):

| state | title row trailing | value line | tap |
|---|---|---|---|
| ok, checked today | `14:05` (a full-width card: `checked 14:05`) | the fields' line | the card's link |
| ok, checked before today | `Mon` / `8 Dec` | same | the link |
| never checked | nothing | the bot's initial fields | the link |
| `needs_person` (this device) | `⚠ sign in` / `⚠ code` / `⚠ check` (warn tint; login → sign in; two_factor → code; captcha, challenge → check; else `⚠ needs you`) | the last good line | **the person's run**: the widget runs once with `interactive: true`, so Relay shows the page with its bar; the person signs in or passes the check and taps Done; the call goes on and the card updates. Never solved by Relay or the bot |
| `error` | the last good stamp (stops moving) | the last good line | the link |

- A card with no value line (title only) shows no stamp (no title row to put it in).
- While the band is revealed, a card keeps its half/full span; a new value that would change it takes effect at the
  next reveal (no card jumps under the finger).
- The stamp is the newer of the local `at` and the server's `checked_at`, in the device's time zone and 12/24 h
  setting. VoiceOver: "checked at 14:05" / "needs you: sign in".
- `stale_after` dimming uses `max(updatedAt, checkedAt)`, so a card the phone keeps current never dims.

## 7. Bot side

### Hermes 0.25.0 (`relay_browser/hub.py`)

- `relay_hub_post(…, live={app, widget, every?})`, `relay_hub_update(…, live=… | null)`; `every` accepts "15m", "1h",
  seconds (300 s … 24 h); refused on raw html and on servers without `hub_live` (`not_supported`, "update the server
  plugin").
- The post's result carries the server's `warning` (no version yet) and a hint: "the card shows your fields until a
  phone runs the widget, which must call relay.widget.card(...)".
- `relay_hub_list` shows each live card's `live` and `checked_at` ("checked N min ago" / "not checked by a phone yet").
- `relay_app_push`'s widget guidance gains one sentence on `relay.widget.card` / `needsPerson`.

### Skill 0.9.0

- `hub.md`, a "Live cards" section: when (anything the phone can fetch: `relay.fetch`, or `relay.browse` in the
  person's session), how (an Apps widget, widget-only if nothing else is needed, that fetches on load and in
  `onRefresh` and calls `relay.widget.card(...)` with the card's template fields, `{at}` for a cached value; then
  `relay_hub_post(..., live={app, widget})` with initial fields), what the person sees (stamp, needs-you, tap), cron
  only for sources only Hermes can reach. The "never mirror an Apps widget" rule is refined: a card *backed by* a
  widget is its compact projection, not a mirror. Card-run limits: `document.hidden` is true (never gate the fetch on
  visibility), `keep` is ignored, `relay.agent` calls, `relay.event` and `relay.state` writes do nothing there.
- `apps.md`: `relay.widget.card` in "Widgets in an app"; "Scheduled pushes" prefers a widget-backed card.
- `site-checks.md`: a live card's needs-person state is automatic (the phone says it on that device), so the bot
  neither writes «нужен код» into the value nor polls.
- `skill_baseline.json` / skill guard updated as the tests require.

## 8. Relevance

- The local fields are applied into the record before the store hands it out (§1), and the relevance signature includes
  `checkedAt`, so the engine re-evaluates with live values; `dataUpdated` is `max(updatedAt, checkedAt)`.
- **iOS: the engine's data etag is `data_rev@checkedAt` for a live card** (`RelayAppsRelevance.hubInput`), not
  `data_rev` alone: the engine caches a bot's verdicts by that etag, and a local check does not move `data_rev`, so
  before 2026-12-21 it kept the verdict of the old data until the server's echo arrived (rc-3: a "show while it rains"
  card stayed after `now` went to 0, and did not appear when it started). Android keys on a hash of the data itself.
- Server writes from devices move `data_rev` when the fields change and carry them inline, so other devices' engines
  see them too.
- Cards hidden by relevance are also run on a reveal (after the visible ones) and in background (a value may bring
  them back). Nothing else in the engine changes.

## 9. Backward compatibility

- Cards without `live`: no change anywhere.
- Old devices on a new server: they ignore `live` / `checked_at` and show the fields, which new devices keep current.
- New devices on an old server (no `hub_live`): the bot cannot bind (Hermes refuses), so nothing changes.
- Widgets on old Relay builds: `relay.widget.card` is undefined; the skill tells bots to guard.

## 10. Tests

- **Shared vectors** `infra/relay-browser/hub/live-vectors.json`: due/backoff decisions and outcome rules; run by
  Swift and Java.
- **Go** (`hub_live_test.go`): bind/unbind, validation (raw html, foreign app, unknown widget, bounds of `every`), re-post
  clears `checked_at`, the PUT (fields validated, title kept, server stamp from `age_ms`, stale writes, unchanged fields
  move only `checked_at`, rate limit, muted no event, not-live 409, other person 404, no `rev` move), event payloads,
  list views, feature flag.
- **Hermes** (`python3 -m unittest`): `live` args, `not_supported`, list rendering, guidance strings, skill guard.
- **Swift** (RelayAppsCore, Mac Catalyst via `mbp-test relayappscore`): due rule and vectors, outcome, local state
  merge into widgets (fields, `checkedAt`, picture key, overlay keyed by `createdAt`), event without `rev`, stamp and
  needs text, span freeze, widget script contains the API, `refusedInSnapshot` / origin `card`.
- **Android JVM** (`relay-agent`): `HubLive` + vectors, `HubStore` local state merge, events without `rev`.
- **Devices (mbp-128)**: an iOS simulator and an Android AVD with mmdev: `tools/relay-hub-bot.py` posts a live card
  bound to a test app whose widget `relay.fetch`es a local test page (a value that changes per request); reveal the
  Hub → stamp and value change; a page that answers a sign-in form → `⚠ sign in`, tap shows the page; static cards
  unchanged (screenshots). iOS background: the debug op runs the participant in foreground (logic only); the real
  background behaviour needs a device spike (`_simulateLaunchForTaskWithIdentifier` with the app backgrounded).

## 11. Risks

- **WebKit in iOS background.** The content process may be suspended between helper calls; a pending
  `callAsyncJavaScript` should keep it running (to verify on a device), and frames do not run (nothing in a run waits
  on them). If background runs prove unreliable, the reveal trigger still makes cards live whenever the person looks.
- **Site load and bot walls.** Runs are bounded by `every` (≥ 5 min), backoff, a per-reveal cap and one run at a time;
  never interactive unless the person tapped; no background runs while a site needs the person; never a captcha
  solved.
- **Values leave the phone.** The card's fields (what it shows) go to the server and the bot can read them in
  `relay_hub_list`, as every card's fields today; nothing else of the run does.
- **Two devices.** The due rule reads the server's `checked_at`; server stamps and stale writes keep the newest.
- **Overlap with `relay/background-tabs`.** Listed in §4; textual merges in a few shared files.

## 12. Out of scope for this build

- Android background runs (needs no-Activity WebView hosting; a JobScheduler job shared with background-tabs), Apps
  widgets without a card refreshed in background, pictures taken by card runs, a server-side runner, `relay.agent` in
  card runs, interactive Hub cards.

## Design review (Fable, 2026-12-08) and what changed

The reviewer read the plan against the code and found the core idea sound (explicit `relay.widget.card()`, the
offscreen run in snapshot mode with browse, a local overlay) but not ready as written. Accepted:

- **Live writes lit the "updated" dot** (`rev > seenRev`): device writes no longer move `rev`.
- **`needs_person` / `error` are per device** (sessions are per device): they stay local; the server keeps only good
  values. Also drops `since`, `reason`, `device`, URLs and blockers from the server.
- **The stamp could lie on a cached value**: `card()` is ignored when a helper needed the person or none succeeded;
  `card(fields, {at})` carries the value's own time.
- **Run caps shorter than a check's classification** (6 s on the page): the browse timeout is clamped to the run's
  budget; the foreground budget is 25 s.
- **Background capture could hang** (`captureDetached` waits for frames): no pictures in card runs (point 5 is the
  shared storage plus marking the tile stale).
- **The iOS background hook completed the task too early**: the participant registry shared with background-tabs, the
  task completes after the participants, cards run while ≥ 8 s remain, a pending `callAsyncJavaScript` holds the
  content process.
- **Android has no window without an Activity**: Android ships foreground triggers; background is a separate step on
  `JobScheduler` (shared with background-tabs), not WorkManager.
- **A fake local `dataRev` would break rev-keyed code**: `dataRev` untouched; `checkedAt` added to the picture key and the
  relevance signature; local state keyed by id + `createdAt`.
- Should-fix items taken: server-side stamps from `age_ms`; `updated_at` moves on good writes; the needs URL from the
  browse answer (the activity log strips queries); no background retries in `needs_person`; head/data trigger at most
  once a minute; a card browse never evicts a kept page; PUT only on change or every `every / 2`; the stamp/pin/no-value
  layout cases; span frozen while revealed; muted/expired/snoozed skipped, failures persisted, re-post clears
  `checked_at`, 400/404 drop the local value, runs after the reveal settles, no run without a host view; skill notes
  on `document.hidden`, `keep`, `relay.agent` / `relay.event` / `relay.state` in card runs.
- **Needs-you tap** (reviewer disagreed with opening the URL and waiting for the next reveal): the tap runs the widget
  with `interactive: true`, the existing sign-in bar with Done, and the card updates in the same run.
- Cut as suggested: `relay.widget.surface` / `cards`, the device port of the field rules, `card()`'s promise, stamp
  vectors and their Python side.
- Kept against the "local-only overlay" alternative: the server write of good values, which the reviewer also
  recommended (a signed-in device keeps the other devices' card current).
- Bot fields writes no longer stamp "checked" (only device checks do).

Not taken: nothing of substance. The hint-avatar order (sorted by `updatedAt`, so live cards may lead it) is left as is:
the hint's dot is what matters and it no longer moves with live checks.

## Server 0.16.5 as built (2026-12-08)

`infra/relay-browser/server/hub.go` (+ `hub_live_test.go`), feature `hub_live` in `/v2/config` and the command
features. Hermes 0.25.0 / skill 0.9.0 as §7. As planned, plus these details:

- **Bind:** `live: {app, widget, every?}` on POST / PATCH; `every` integer seconds 300 … 86400 (default 900; Hermes
  turns "15m" into seconds). Refusals: 400 `bad_widget` (shape, `every`, raw html), 400 `unknown_app` (missing,
  deleted, another bot's or another person's app), 400 `unknown_widget` (with `widgets: [ids]` of the head). No head:
  accepted, `warning` in the answer (POST and PATCH). The view (person's and bot's lists, write answers) carries `live`
  and `checked_at` (only when set).
- **checked_at is cleared** by a re-post, and also by a PATCH that changes the source (another app or widget), unbinds
  it (`live: null`) or turns the card into raw html (which drops `live`). A change of `every` alone keeps it.
- **Body** (`hubw:…`) gains `checked_at`, `device_at` (the 20 s limit), `born` (the meta's, written by POST) and
  `live` (the source `app/widget` the checks belong to, written by POST and by a PATCH that changes the source).
- **PUT …/live** order of checks: 404 `hub_widget_not_found` (no such widget, expired, the caller is the bot) → 409
  `not_live` → 400 `bad_fields` (absent/null, not an object, the template's rules, > 1024 bytes, also after the stored
  title is added) → inside the body's compare-and-set: no body → 404; `born` differs → 409 `replaced`; the body's
  source differs from the meta's → 409 `not_live`; stamp ≤ `checked_at` → 200 `{ok, stale: true, checked_at,
  data_rev, changed: false}` (no write, no event); then 429 `rate_limited` (`retry_after` s, `retry_after_ms`; only
  accepted writes count). A stale write is answered before the rate limit.
- Stamp: `now − age_ms`, `age_ms` < 0 → 0, `age_ms` > now → stamp 0 (always stale). The title is inserted first when
  the device's fields lack `title` (the device's key order kept otherwise). "Changed" compares the JSON values (key
  order ignored), so a device's different key order does not draw a `data_rev`. `updated_at` becomes
  `max(updated_at, stamp)` (not the server's now: a value from an hour ago does not make the card look fresh to old
  devices). `data_at` (the bot's 2 s limit) is not touched.
- After the write the index is read again: widget gone → its body is deleted (no orphan), 404; re-posted (born or
  created_at differ) → 409 `replaced`, no event.
- Event: `{bot, slug, id, kind: "update", data_rev, checked_at, fields?, data?}`; no `rev`, no `html_rev`, no `meta`.
  `fields` / `data` only when the fields changed. Muted bot: written, no event.

## iOS and Android as built (2026-12-08)

- **iOS** (`RelayAppsCore`): `RelayHubLive.swift` (binding, local state, due rule, outcome, stamp and needs texts),
  `RelayHubLiveRunner.swift` (`RelayHubCardRun`: the run's collected calls, the browse timeout clamp and answers; the
  runner: triggers, queue, one run at a time, the offscreen page, `runBackground(budget:)`), `RelayHubStore` (`records`
  as the server has them, `widgets` with the local value applied, `live.json`, the PUT, events without `rev`),
  `RelayAppPage` (`relay.widget.card` / `needsPerson`, origin `card` / `card-tap`), `RelayAppNative.respond` (the origin
  switch, `busy` instead of evicting a kept page), `RelayHubInline` (stamp, needs label, tap → the person's run, the
  reveal trigger, spans frozen while shown), `RelayWidgetHost.sourceDidRefresh`, pictures keyed by `pictureRev`.
  TelegramUI: `RelayBackgroundRefresh` participant registry (`addParticipant(name:priority:run:)`, 28 s task budget,
  the task completes after the participants), debug remote `nav do=hub-live op=state|reveal|run|background`.
- **The person's tap on a fetch-based needs-you** (the page called `needsPerson({url})`, no hidden tab was shown):
  the page opens in Relay's browser (`presentForPerson`, the bar with Done), then the widget runs once more. Android
  does the same.
- **Android** (`relay-hub-live`, `db85b94c6`, `094d41a8f`): `HubLive` + `HubStore` local state and PUT (relay-agent),
  `widget.js` card/needsPerson, `WidgetHost.runCard`, `RelayHubLive` (triggers, runner queue), card painter stamp and
  needs label, `DEBUG_NAV op=hub-live do=state|run|tap|reveal`. Foreground only. A tile's `card()` never clears a
  needs-you (only a run does).
- **Checked:** Swift RelayAppsCore 246 tests (Mac Catalyst), Go suite (`-race`), Hermes 506, Android relay-agent 687;
  iOS sim build and Android debug build on mbp-128; smoke `tools/relay_hub_live_smoke.py` on an iOS 26.5 simulator
  (13/13: bind, run → server fields and `checked_at`, no `rev` move, needs_person [login] kept local, band with
  stamp and `⚠ sign in`, background participant run and skip, static card untouched) and the same server flow plus
  reveal on the Android emulator. Screenshots: `~/relay-builds/hub-live/shots/`.
- **Not verified:** real iOS background behaviour (WebKit in a `BGAppRefreshTask` on a device), the person's tap flow
  end to end (it shows Relay's browser), a real site (ZONT) with a real sign-in.
