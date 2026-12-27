# Relay cloud browser hand-off

Owner (2026-12-06): "let's make it opt in feature in the settings and add this feature to relay our branch". Earlier:
"browser handoff is server feature and should be enabled if user have it in settings (maybe automatically for some)".

Status: **design, revised after Fable 5.2's review** (section "Review" at the end; verdict "ready after these
changes", all 20 findings decided). The wire is `docs/relay-cloud-wire.md`. Branches: iOS `relay/cloud-handoff` (from
`relay/newera` a2077a4544), Android `relay-cloud-handoff` (from `relay-newera` 1c71a01e0). Versions: server plugin
0.16.0, Hermes `relay_browser` 0.24.0, skill `relay` 0.8.0.

Builds on:

- the prototype `~/Developer/relay-cloud-handoff` (2026-12-04/05): the hand-off engine, the 39/14-case matrix, the
  Linux and Mac tiers, auto mode on hide/open (`docs/results.md`, `docs/product-model.md` there);
- `relay/agent-remote` (unmerged, 2026-12-04, `docs/relay-agent-remote-browser.md` on that branch): routes with
  epochs, held commands, the lease, the mailbox, the routing table for commands that never move, eval state in the
  move, DM-post notifications, and the findings its review accepted (all kept here, or stated out of scope);
- the agent browser (`docs/relay-agent-browser.md`), parallel tasks (`docs/relay-agent-tasks.md`), offscreen
  (`docs/relay-agent-offscreen.md`), widget tasks (`docs/relay-widget-tasks.md`).

Scope as agreed: functional hand-off only. No fingerprint or TLS impersonation, no anti-detection, no bot-wall evasion.
A site that refuses the cloud goes back to the phone. Discovery phase: no App Store or security friction (no denylist,
no consent card beyond the setting).

## In one paragraph

With **Settings › Cloud browser** on, an agent's task page keeps running in a cloud browser while Relay is closed. The
phone streams the page's state to the cloud while Relay is open (small deltas). When Relay is hidden, it commits the
page with a tiny message. The cloud takes the page over by need (a bot command waits) and not before 10 s have passed
since the hide. The bot's commands then run there, with the same results plus `runs_on: "cloud"`. The page comes back
to the phone on Bring back, a hand-over, the task's end, or 180 s without commands. All the while there is **one
holder per site**: the person's own browser, other tasks, `relay.fetch` and `relay.browse` wait or come back before
they touch a site the cloud holds. The person's own browser pages never move in v1.

## What the person sees

**Settings › Cloud browser** (both platforms), off by default:

> **Cloud browser.** When you close Relay, pages an agent is working on keep running in the cloud, and come back when
> you return. Your sign-ins for those sites are copied to the cloud browser while it holds the page.

- **Cloud browser** (on/off). Disabled, with "Not available on this server", when the server does not offer it, and
  with "Not enabled for your account" when the admin's allowlist leaves the person out. "Turned on by your
  administrator" when the admin's auto-on list names the person; they can still turn it off.
- **Engine:** Automatic · Standard · Reliable (Automatic is Standard with per-site memory of what failed). See "Tiers".
- **Status line:** "Off" · "On · nothing in the cloud" · "On · 2 pages in the cloud (github.com, flights.example)" ·
  "Cloud unreachable · pages stay on the phone".
- **Sites kept on the phone** (the per-site "Keep on phone" choices), with swipe to remove.

**Indicators:**

- The chip and a task's row show a small cloud glyph while the task's page is in the cloud: "Vitalik · flights · in
  the cloud". The row's menu: **Watch** (the cloud's frames, read-only, with Bring back and Stop), **Bring back to
  phone**, **Keep on phone** (per site; also in Settings), **Stop**.
- One local notification when pages move: "Vitalik continues in the cloud: flights.example" (replaces the "paused"
  notification for a committed task; that one stays for tasks that did not move).
- A site the cloud holds, opened in the person's own browser: a strip "Vitalik is using github.com in the cloud ·
  Use here". The page loads only after Use here brings the site back (the lease).
- When a site refuses the cloud, the page stays on (or comes back to) the phone and the row says "kept on phone: the
  site wouldn't continue in the cloud". The site is remembered for 24 hours.

**The hand-over card:** a bot in the cloud that needs the person hands over as today. The plugin posts "Vitalik needs
you on flights.example" in the DM (Mattermost's push reaches a suspended phone). Opening Relay brings the task's page
back and shows the request card on it.

## What moves, and when

**Only agent task pages move in v1.** The person's own browser pages never move: an upload or download cannot go on in
the cloud, typed fields survive locally, and a move costs a reload (finding Q1).

A task is **committable** when it has a live page and none of these hold: the person has its page (hand-over, Take
over), a question of it is up (consent, eval), its page is in transit (watch/unwatch), it has a popup stack, its site
is kept on the phone or refused the cloud in the last 24 hours, or its site is a bot app (`relayapp://`). Widget
pages, `relay.browse` pages and the person's browser never move.

**The hold is per site** (`(person, site)`, site = registrable domain): all of a person's tasks on one site move
together, and every phone surface checks the hold before it loads that site (finding 1).

**Hide → cloud** (iOS `didEnterBackground`; Android: see "Android"):

1. **Warm (while Relay is in the foreground).** Each committable task page streams its state to the cloud's shadow as
   deltas over one WebSocket per device. These cover cookies (cookie-store observer on iOS; polled on Android),
   localStorage/sessionStorage per key from page hooks, IndexedDB and Cache Storage whole when they change, and the
   URL and scroll. Warm updates have a budget of 256 KiB per origin per minute and a 2 MiB shadow per origin.
   A page that exceeds those background budgets can still [return in parts](relay-cloud-wire.md#transferring-a-large-snapshot)
   with progress and a verified receipt.
2. **Commit.** On hide, one tiny message names the committable pages, plus the last cookie delta (under 1 KB). It is
   sent inside a background task, then the final storage delta if time allows. The plugin marks those sites'
   routes `committed`.
3. **The running command.** A command running on the phone at hide gets up to 5 s to finish and deliver (the
   session's background task already covers it). Otherwise the phone names it in the commit as `interrupted {id,
   phase}` and the plugin answers it `app_backgrounded` with its phase. Commands the phone claimed but only queued are
   released in the commit and re-targeted (finding 3).
4. **The fence on the phone.** From the commit, a committed page is paused: a content rule list blocks every load,
   and fetch/XHR wait. A refresh in flight at commit marks the shadow dirty: the cloud re-reads that origin's
   storage on takeover (finding 9).
5. **Takeover, by need and never before 10 s.** The plugin holds the task's commands while the route is
   `committed`. The cloud takes the site over when a command is held for it **and** 10 s have passed since the hide,
   or when 60 s have passed with no command (so a page with an agent between steps is ready). Notification Center,
   Control Center and a quick app switch never move anything: they come back within 10 s (findings 13, Q5).
6. **No commit (killed, offline).** The cloud takes over without a commit only by need, only when the **plugin
   confirms** the device is gone (no Mattermost WebSocket and no `/v2/presence` in 15 s), and only from the last
   sync. The phone fences itself: a page whose sync socket has been down for 2 s pauses (the same rule list) and asks
   who holds its site before it resumes (finding 2).

**Open → phone:**

1. On becoming active, and at launch, the phone reads the person's routes (`GET /v2/cloud/routes`) before any page of
   a held site loads. The plugin's `cloud_route` WebSocket event keeps the chip current while Relay is open.
2. A site the cloud took over stays in the cloud, with the glyph, until **Bring back**, the bot's **hand-over**,
   the **task's end** (`close`, Stop), or **180 s** without a command (finding 14). Opening Relay to answer a chat
   does not pull a working agent's page back.
3. **Bring back** (any of those) moves the site's pages to the phone. The cloud finishes the running step (the step
   lock), writes the final state, and gives the hold back. The phone applies the state with the merge (below) into
   the task's staged page through the cap (evict-or-wait as for a new page), and the route goes to the phone with
   this device's id.
4. A committed site the cloud has not taken over yet (back within 10 s, or no need yet) is simply un-fenced: the
   route goes back to `phone` and nothing reloads.

**Storage written while offline** (closes the gap): the take-back merges per key. For localStorage and sessionStorage,
the phone keeps a hash of each value it last synced. A key changed only on the phone since then keeps the phone's
value. A key changed only in the cloud takes the cloud's. A key changed on both takes the cloud's (it held the
site's session), and the conflict is logged. Cookies already merge three-way. IndexedDB merges per store: the
cloud's when it changed there, else the phone's.

## Tiers

| Tier | What | Status |
| --- | --- | --- |
| **Reliable** | macOS `WKWebView` on this Mac, **the app's own Swift executor** (`RelayAgentBrowser` built for macOS). A LaunchAgent with a logged-in GUI session, three private WebKit switches (hidden-page throttling, process suppression, occlusion detection) and a power assertion while it holds pages (measured necessary with the screen locked, `relay/agent-remote`). | runs bot commands from the start |
| **Standard** | Linux Playwright **WebKit (WPE)** in a container, the verbs ported to Python over the **same page script** (Android's assets: no isolated world, a random namespace). Moved 39/39 and 14/14 of the hand-off matrix. | holds state from the start. **It runs bot commands only after the parity gate passes**: the driving corpus gives the same outcomes on phone, Mac and Linux (finding 11) |

**The parity gate passed (2026-12-06, `infra/relay-cloud-browser/parity/RESULTS*.md`).** It compared the Mac tier (the Swift
executor) with the Python executor over 7 local fixtures, 10 command sequences covering every verb, and 30 public
corpus pages. Median snapshot agreement was 1.00 on both sides. Steps agreed on 246/246 against Playwright WebKit on
macOS and 241/242 against Linux WPE in the container. The one Linux miss was a button off screen, because the
container has no Apple fonts. Known differences: Linux has no isolated world, so eval runs in the page's world and
the result says so; every cloud engine reports `maxTouchPoints` 0 and takes the mouse path, as the Mac tier does;
there is an initial `about:blank` history entry. `CloudStandardRunsCommands` is on: Linux is the default tier.

The person's choice is a setting. **Automatic** means Standard once the gate passes (Reliable until then), with per-site
memory: a site whose signed-in check failed on Standard goes to Reliable next time. There is no retry mid-hand-off
(finding 18). The coordinator asked for Linux as the default tier: it becomes the default once the gate passes, and
the doc records the gate's result.

The move note on the first result after a move says: "The page moved to the cloud (or back to the phone) and was
reopened at <url>; read it again before acting. The layout may differ." An honest UA can change layout or redirect
(`m.` to `www.`).

## Commands and the route (the plugin owns it)

`route:<person>:<site>` is the one source of truth, changed only by compare-and-set on its epoch (finding 4):

```
{"site", "state": "phone" | "committed" | "moving" | "cloud",
 "device": "<the phone's device_id>" (phone, committed) | "cloud:<tier>" (moving, cloud),
 "epoch", "since", "hide_at" (committed),
 "tasks": [{"bot", "task", "title", "channel", "root", "url", "bot_name"}]}
```

- **phone:** today's behaviour; commands are published to the person's devices; only `device` may claim.
- **committed:** commands of the site's tasks are stored `held` (not published, no ack window running). The service
  is told (`/v1/held`) so by-need works. No timer: it stays until the takeover, or until the phone un-fences.
- **moving:** the takeover runs (≤ 20 s); commands stay held. The request that ends the move (the service's
  `adopted` or `failed`) publishes or forwards the held ones; their ack window and their deadline restart then (held
  time does not eat the deadline, finding 19).
- **cloud:** commands are forwarded to the service (`POST {tier}/v1/commands`), never published. A forward that fails
  puts the command back to `held`, not `no_ack` (finding 3).
- On every route change the plugin publishes `cloud_route` to the person's devices, and **re-targets** the site's
  open commands (`sent`, `held`) to the new holder using a per-task index of open commands (`opencmds:<person>:<bot>:
  <task>`). Commands claimed by the old holder finish there or are answered `interrupted` with their phase.
- **Cancel and resolved** for a cloud-held command go to the service (`/v1/commands/{id}/cancel`).
- **Acks and results from the cloud** come through `POST /v2/cloud/commands/{id}/ack|result` with the service secret
  (`X-Relay-Cloud-Secret`) and `device: cloud:<tier>`, checked against the route's holder and epoch. The person's own
  routes refuse it (finding 16).
- **Multi-device:** the route names the device. Another of the person's devices taking a site back goes through Bring
  back like the first, so it never overwrites without the merge.
- **Never claimed twice, never lost:** a randomized Go test drives create / hide / takeover / bring back / cancel /
  Stop / service failure in random orders against a fake service, and checks that every command ends exactly once
  with one holder (finding 20).

**What does not route to the cloud** (kept from `relay/agent-remote`): `page_text` for the person's own browser and
the browsing context; `relay_app_*`, `app_open`, widget, Hub and relevance commands (the phone only). `status` merges
both sides. `close {all: true}` goes to both sides, and `channel_pages` sums them. `open` without a URL means the
route holder's current page. **eval:** the commit carries the task's eval state (Always Allow, site grants). An eval
that needs the person's answer is refused in the cloud with `needs_person` ("ask the person, or hand the page
over"). `page_text` for a URL of the bot's own cloud page is answered by the cloud.

**Only bots the person allowed** (review of 2026-12-06): the cloud mirrors the phone's agent-browser permission and
adds no prompt. The phone sends the bots that may start tasks (allowed this session or Always Allow, not stopped:
`allowed_bots`) and the live tasks that may carry on (`continue_tasks`), with every commit and whenever they change
(`PUT /v2/cloud/allowed-bots`). For a site the cloud holds or is about to hold, a command neither admits is answered
`needs_person` at once and never joins the route; an away commit happens only for a bot that may start tasks; tasks
no longer admitted leave the cloud. A task whose page is on the phone (taken back, not committed again) keeps its
commands on the phone even while the cloud holds its site for other tasks.

**Where a cloud page may go:** `http(s)` addresses of public hosts only, in both engines (no `file:`, loopback,
private, link-local or metadata addresses); the lab's loopback hosts only through `RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS`,
which is also the only place an unverifiable certificate is accepted. A takeover opens only an `http(s)` URL of the
hold's site. Details in the wire.

**A new task while the phone is away** (kept, finding 12): with the cloud browser on, a command for a task whose site
has no route, while every device of the person is offline or in the background, starts the task in the cloud. It has
whatever state the person's **cloud jar** holds for the site: cookies and storage of sites that moved in the last 7
days, refreshed on every move. A site the cloud never held lands signed out. The bot sees the login page and hands
over, as today. The offline check (409 for a person who is offline) is skipped in that case.

**Stop** (finding 7): `POST /v2/cloud/stop {bot, task}` on the person's session (any of their devices) stops a task
wherever it runs. The cloud closes the page and writes the final state, held commands answer `stopped`, and the
ask-next-time mark goes to the server. The DM note "Vitalik continues in the cloud" says how to stop it ("Stop" in
Relay, or `/stop`).

## The task on the phone while its page is in the cloud

A **remote task** record per (bot, task) on the phone, built from the route (finding 6):

- it draws the chip row: bot name, title, site, the cloud glyph, the thumbnail from the last frame;
- it counts as a live page for the bot's **permission** (Allow lasts while any page of the bot lives, here or in the
  cloud);
- it does **not** hold a cap slot; Bring back goes through the cap (evict an idle page, or wait, as a new page);
- its idle close is the cloud's: **300 s** without a command (the phone's own idle close), after the final state is
  written;
- a relaunch rebuilds remote tasks from `GET /v2/cloud/routes`;
- hand-overs in the cloud carry their message and the pointed element in the route's task entry, so the request card
  can be drawn after Bring back.

The cloud's own **cap**: 6 pages per person, and 24 per service on this Mac. Over the cap, a takeover answers
`cloud_full`, and the task stays on the phone (paused as today).

## Durability (finding 8)

- The cloud **checkpoints** each held site's state after every command that changed cookies or storage (a diff,
  usually empty), into its mailbox (on disk, per person and site, kept 30 days or until the phone fetches it).
- A crash, an out-of-memory kill or a restart of the service: on start it reads its checkpoints and **gives the sites
  back** (route → `phone`, the state into the mailbox). Their held commands answer `cloud_restarted` with their
  phase. A checkpoint is dropped only once the plugin has the route back on the phone (the call is retried).
- Nothing stays stuck after a restart (review of 2026-12-06): the plugin sends a route left `moving` for more than
  20 s back to the phone (`cloud_restarted`); a Bring back or a forwarded command for a site the service no longer
  holds sends it to the phone; a `committed` site the service forgot is taken from the next `/v1/need`, which carries
  the committed body. The Mac helper restarts itself when it exits, and its sites go back from their checkpoints.
- A give-back waits for the running step and keeps every page locked until the page is closed; commands queued
  behind it are released to the plugin, which publishes them to the phone.
- The phone applies the mailbox when it brings a site back, and on launch for sites whose route went back to it.

## Architecture

```
 phone (Relay)                     Mattermost + plugin org.relaychat.browser 0.16.0         cloud service (one per tier)
 Settings › Cloud browser ─PUT /v2/cloud/settings──▶ per-person setting (KV), allowlist, auto-on
 CloudHandoff ─────────────GET /v2/config (cloud{…})▶
          │ ─POST /v2/cloud/ticket──────────────────▶ HMAC ticket (person, device, exp)
          │ ─GET /v2/cloud/routes, WS cloud_route───▶ routes (CAS on epoch)
          └─WS {service}/v1/devices/ws?ticket=… (deltas, heartbeat, commit) ───────────────────────▶ shadow per (person, site)
                                     ◀── /v2/cloud/routes/{site} (secret, CAS) ──────────────────── takeover, give-back
 bot ─POST /v2/commands──────────────▶ route of (person, site of the task)
                                       phone → WS event (today); committed/moving → held; cloud → POST {tier}/v1/commands
                                     ◀── /v2/cloud/commands/{id}/ack|result (secret, route + epoch) ─ executor
```

- **The cloud service** (`infra/relay-cloud-browser/`, Python, aiohttp) is the prototype's `cloud_server.py` and
  `auto_mode.py`, made multi-person. Every shadow, page, checkpoint and mailbox entry is keyed by person. **Imports
  are filtered** to the sites of the hand-off they answer (finding 12). The Reliable engine is a Swift process
  (`macwk_engine`) linking `RelayAgentBrowser`. The Standard engine is Playwright WebKit plus the Python verbs.
- **The plugin** (`infra/relay-browser/server/cloud.go`, with one-line hooks in `ServeHTTP`, `checkCommand`,
  `createCommand` and the feature list, finding 19) owns settings, tickets, routes, held commands, forwarding, the
  cloud's acks and results, Stop and the DM notes.
- **Transport:** the device talks to the service directly with the plugin's ticket. Locally that is `ws://127.0.0.1`.
  A real phone needs `wss://` (ATS; Android cleartext rules), which the deploy note covers.

## The device

### iOS

- **`submodules/RelayCloudHandoff`** (new, Telegram-free, Bazel + SwiftPM, host-tested with `swift test`):
  `CloudTransfer` (export, apply, merges, the import filter), `CloudSync` (socket, deltas, budgets, heartbeat on its
  own queue, commit, fence), `CloudRoutes` (routes, remote tasks), `CloudWire` (messages). From the prototype's
  `Transfer.swift` and `AutoSync.swift`.
- **Session hooks** in their own extension file, `AgentBrowserSessionCloud.swift`:
  - committable pages;
  - remote tasks in the chip and task list;
  - the permission count;
  - Bring back through the cap;
  - Stop through the plugin;
  - the "continues in the cloud" notification instead of "paused";
  - the fence (`WKContentRuleList` "block everything" added to a committed page's controller).
- **The lease** in BrowserUI (`BrowserWebContent.decidePolicyFor`), RelayApps' `relay.fetch` and `relay.browse`: a
  held site waits for Bring back (the strip with "Use here").
- **Settings:** a "Cloud browser" row (`PeerInfoSettingsItems`, `// MATTERMOST:`), `RelayCloudBrowserController`
  (SettingsUI). The setting lives on the server. The device caches it in the account's preferences
  (`applicationSpecificPreferencesKey(1002)`).
- **DEBUG remote:** `agent-browser do=cloud-state|cloud-commit|cloud-bringback|cloud-fence`.

### Android (after iOS, finding 17)

- Android's foreground service already runs tasks for 10 minutes without a reload, so a short absence keeps the page
  on the phone. Tasks move to the cloud **at the service's cap**, when the person turns the service off, or by the
  dead-man rule when the process dies, not at `onStop`.
- The pieces are the same: `relay-agent` holds the core (merge rules, wire, routes; JVM tests) and
  `relay-agent-android` holds `cloud/`. Cookies come from `CookieManagerCompat.getCookieInfo`, polled every 2 s
  because WebView has no cookie observer. Storage goes through `ScriptRuntime` and the shared `transfer.js`.
- Settings: a "Cloud browser" row in `SettingsActivity.fillRelayItems`. DEBUG: `DEBUG_AGENT cloud-*`.

## Hermes and the skill

- `relay_browser` 0.24.0: results show `runs_on` (`phone` / `cloud`) and `cloud_tier`, and the move note.
  `client_browser_status` says where each page runs. The new error codes (`needs_person`, `cloud_full`,
  `app_backgrounded`, `cloud_restarted`) get guidance lines.
- Skill `relay` 0.8.0, a short note: "A page may run in the person's cloud browser while their phone is away. Your
  tools work the same. After a move (the result says so), read the page again before acting. A site that refuses the
  cloud goes back to the phone; hand over when you need the person."

## Tests

- **Unit:**
  - Go: settings, allowlist, ticket, routes CAS, held commands and their deadlines, re-targeting, forwarding failures,
    cloud acks and results checked against route and epoch, Stop, plus the randomized never-twice/never-lost test.
  - Python (the service): shadow merges, budgets, by-need with the 10 s minimum, dead-man with presence,
    checkpoints and restart give-back, the import filter, the verbs against the lab.
  - Swift (`RelayCloudHandoff` on the host): the merges, deltas, budgets, the fence's decisions.
  - Android JVM: the same rules.
- **The parity gate:** the driving corpus (`docs/relay-agent-driving.md`, `agree.py`) on phone, Mac and Linux.
- **The prototype's matrix on the integrated stack:** a test bot drives a task page through the plugin (the real path),
  and the lab and the Docker beds are the sites. Relay is hidden (AXe home) and opened (simctl launch), and the lab's
  ground truth judges. 39 cases phone → cloud → phone, 14 cloud → phone → cloud. Run on iOS (7571F6BD), then Android
  (emulator-5554, by permission).
- **Scenarios** (the prototype's, plus the review's):
  - hide cycles; Control Center / Notification Center / app switch under 10 s; rapid toggles; lock; kills; offline at
    hide with the per-key merge; a command running at hide; a command sent but unclaimed at commit; a bot step in
    progress at Bring back;
  - two tasks on one site; the person's browser on a held site (the lease); a service crash and restart; the service
    unreachable in the foreground (the fence); Stop while moving; two devices; the cap on Bring back; a relaunch with
    remote tasks; a new task while the phone is away.
- **Device smokes** (both platforms, GIFs): a bot task runs, Relay is hidden, the cloud continues the task (`runs_on:
  cloud`), Relay is opened, Bring back, the page is on the phone with the bot's changes.
- **Real-site campaign:** the prototype's site list through the integrated stack: Gitea, WordPress, Juice Shop,
  Keycloak with the OIDC SPA, Firebase, the dev Mattermost, saucedemo and the-internet.

## Build order and tracks

1. **Wire** (`docs/relay-cloud-wire.md`), then in parallel:
   - **P, the plugin:** against a fake service (Go tests). A parallel agent.
   - **S, the service:** multi-person, routes, held, checkpoints, the Reliable engine with the Swift executor. Me.
2. **I, iOS:** `RelayCloudHandoff` in SwiftPM first, then the session hooks (one Bazel slot), then manual Bring back,
   then auto mode. A parallel agent.
3. **The device trial** (finding 15): auto mode's timings on the iOS simulator with the real app, and on Android's
   emulator. The real-phone trial is the owner's run; until then, "unverified on a phone".
4. **The Standard executor** (Python verbs) and the parity gate. Me.
5. **A, Android:** a parallel agent, after the wire and iOS's core.
6. **H, Hermes 0.24.0 and the skill 0.8.0** (small), and **T, the integrated runner** (matrix, scenarios, smokes,
   campaign, GIFs). Me.

Effort, honestly: the earlier design's phase 1 alone was 35–45 developer-days. This is that work plus auto mode and
Android, done with parallel agents. A complete, reviewed result is several days of wall-clock time. The report says
what landed and what did not.

## Review (Fable 5.2, 2026-12-06) and decisions

| # | Finding (severity) | Decision |
| --- | --- | --- |
| 1 | The holder is a site, but routes were per task; the lease was dropped (blocker) | **Accepted.** `route:<person>:<site>`; all tasks of a site move together; the lease gates the person's browser, `relay.fetch`, `relay.browse`. |
| 2 | The dead-man's switch can't tell killed from unreachable (blocker) | **Accepted.** No-commit takeover only by need and with the plugin's presence confirmation; the phone fences itself after 2 s without its socket. |
| 3 | Commands lost or run twice across a move (blocker) | **Accepted.** 5 s for the running command, then `interrupted`; queued-claimed released; re-targeting via an open-command index; cancel and resolved forwarded; failed forwards go back to held. |
| 4 | Route authority undefined (major) | **Accepted.** The plugin owns routes (CAS on epoch), states phone/committed/moving/cloud, `cloud_route` events. |
| 5 | Person-held tasks would move (major) | **Accepted.** The committable rule. Popups don't move. |
| 6 | A remote task breaks task invariants (major) | **Accepted.** The remote task record, the permission count, the cap on Bring back, the cloud cap, a 300 s idle close, and the notification. |
| 7 | Stop has no contract (major) | **Accepted.** `POST /v2/cloud/stop`, a DM note. |
| 8 | Durability only on graceful let-go (major) | **Accepted.** A checkpoint after every state-changing command; give-back on restart. |
| 9 | The pause covers only fetch/XHR (major) | **Accepted.** A content rule list blocking all loads, un-pause only after the route check, a dirty shadow for refreshes in flight. |
| 10 | Warm-sync cost unmeasured (major) | **Accepted.** Byte budgets; measured on three real SPAs (Juice Shop, the OIDC SPA, the dev Mattermost) in the trial. |
| 11 | The Python port on the default tier (major) | **Accepted.** Reliable runs bot commands first; Standard after the parity gate. |
| 12 | Dropped earlier findings (major) | **Accepted.** New task while away (the cloud jar), `close {all}`, `open` without URL, the import filter, and signed-out landing (the bot hands over) are stated. |
| 13 | Notification Center still moves pages (major) | **Accepted.** A 10 s minimum before any takeover. |
| 14 | Lazy return ill-defined (major) | **Accepted.** Bring back, hand-over, task end, 180 s idle. Watch shows frames. |
| 15 | Timings from a simulator (major) | **Accepted.** The device trial before auto mode. A real phone is the owner's run, and is reported as unverified. |
| 16 | Multi-device and the secret (major) | **Accepted.** The route names the device; route and epoch are checked on acks and results; the cloud has its own entry point. |
| 17 | Android (minor) | **Accepted.** The foreground service first, the cloud at its cap or on process death, after iOS. |
| 18 | Automatic has no trigger (minor) | **Accepted.** A setting plus per-site memory, no retry mid-hand-off; the Mac tier's needs are stated. |
| 19 | Additivity, deadlines, transport (minor) | **Accepted.** `cloud.go` and one-line hooks, a session extension file, deadlines restarted after held, `wss` in the deploy note. |
| 20 | Tests and plan (minor) | **Accepted.** The tests listed, a randomized Go test, an honest effort line. |
| Q1–Q6 | Open questions | Person's pages: never in v1. Agent pages: lazy. Secret: enough with route and epoch checks. Python: after the gate. Debounce: 10 s minimum, no detection. The browsing context: cloud visits are recorded through the route's task URL, and `page_text` for the bot's own cloud page is answered by the cloud. |

## Integrated (2026-12-06): what changed after the build, and the results

Built on `relay/cloud-handoff` (iOS, plugin 0.16.0, the service, Hermes 0.24.0, skill 0.8.0) and `relay-cloud-handoff`
(Android), run on mmdev with the Standard tier in Docker and the Reliable tier on this Mac. Two independent reviews
(the server and iOS twice, the Android client once) and the integrated runs changed these decisions:

- **Consent, without new friction.** The cloud accepts only what the phone already allowed: `allowed_bots` (bots that
  may start tasks: allowed this session or Always Allow, not stopped) and `continue_tasks` (the live task keys that may
  carry on), mirrored to the server on every commit and on `PUT /v2/cloud/allowed-bots` whenever they change. Anything
  else is answered `needs_person` to the bot, with nothing shown to the person. A bot's last code grant (`trusted`,
  origins) is kept per person, so a task the plugin moves by itself (away, a missed ack) keeps it.
- **Where a cloud page may go.** Public http(s) only: no `file:`, loopback, private, link-local or metadata addresses,
  checked at every redirect hop (Standard: the request guard follows redirects itself; Reliable: WKWebView's navigation
  policy); service workers are blocked on Standard. Lab hosts that resolve to loopback are let through only by
  `RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS` (empty in production). A hosted Standard tier must have no route to private ranges.
- **The commit's order.** Fence (awaited), let in-flight requests finish (300 ms quiet, at most 2 s), the final storage
  and cookie delta, then the commit. Before, storage went after the commit, and a refresh token rotated at the hide
  reached the cloud late: the lab's `rotate` case revoked a token family.
- **One holder per site.** A site is committed only when every live task on it can move; otherwise all of it stays.
- **A killed app.** Mattermost keeps showing a killed app online for tens of seconds, so a command no device acked counts
  as the confirmation the dead-man's switch needs: the plugin away-commits the site and the command runs in the cloud.
- **Take-back after Relay was closed.** A site the cloud gave back while no device was listening is listed with
  `pending_takeback`; the first device to `POST /v2/cloud/adopted` takes it back (mailbox, tasks, the hand-over card).
- **A passkey in the cloud** hands the page back to the phone as a hand-over.
- **Merge base and take-back.** The base on disk is hashes only (cookie values included); sessionStorage comes from the
  cloud (the phone's page closed at takeover); a take-back keeps a live page that never left.
- **The signed-in check** compares only the signals the phone sends, and both phones send the full set (the service's
  `GENERIC_SIGNALS` script, values reduced to booleans, counts and codes).

Known limits, kept on purpose or left open:

- Cookie scope is the route's site plus the main frame's hosts: an identity provider reached only from an iframe (the
  lab's `oauth-silent`) loses its silent re-auth in the cloud.
- Service workers are blocked on Standard, so a site that keeps its token in a worker stays on the phone (`service-worker`
  on Android, where WebView has workers).
- DNS rebinding is not caught by the address check (hence the no-private-route requirement); on Reliable a subresource
  whose public name resolves to a private address is only caught on navigations.
- `close {all}` answered by the plugin while the person is away is not re-sent to a phone that still has pages.
- A task the bot ended while the cloud held its page comes back as state, not as a page: the service exports a
  closing page before it closes it (the mailbox marks it ended), and the phones write its cookies and its origins'
  storage through a blank document at each origin (no network, no site script), merged per key; sessionStorage is
  not written (no tab). A pending take-back reopens exactly the tasks on its route, so an ended task is never
  reopened as a page. Before this, a refresh token the cloud rotated stayed stale on the phone and was refused as
  reused at the next sign-in (the Keycloak bed).
- If the cloud service is unreachable at the hide (the sync socket is down), the page stays on the phone; the commit
  itself never waits on the service (the final delta is bounded).
- The site rule on the devices uses a built-in list of public suffixes, not the full list.
- Real devices (the owner's iPhone, a physical Android phone) are not part of these runs.

### Results (integrated stack, mmdev; 2026-12-06)

pcp: phone → cloud → phone; cpc: cloud → phone → cloud. Each set names the build it last ran on (service at e9260fc62d for the final sets). Cases rerun after a bed reset, an overloaded Mac or a test-case fix say so in their detail. The report page (`tools/relay-cloud-handoff/report_page.py`) has every case.

| Platform | Set | Direction | Build | Cases | pass | guarded | n/a | fail | median hide→commit | median hide→cloud result |
|---|---|---|---|---|---|---|---|---|---|---|
| iOS | lab | pcp | 73e633ca13 | 41 | 32 | 4 | 4 | 1 | 2.1 s | 13.5 s |
| iOS | lab | cpc | 2281ff38c8 | 12 | 10 | 2 | 0 | 0 | 2.1 s | 13.2 s |
| iOS | beds | cpc | 2281ff38c8 | 5 | 5 | 0 | 0 | 0 | 2.6 s | 14.2 s |
| iOS | beds | pcp | 2281ff38c8 | 5 | 5 | 0 | 0 | 0 | 6.3 s | 15.4 s |
| iOS | sites | cpc | 2281ff38c8 | 3 | 3 | 0 | 0 | 0 | 4.8 s | 17.4 s |
| iOS | sites | pcp | 2281ff38c8 | 3 | 3 | 0 | 0 | 0 | 5.2 s | 16.7 s |
| Android | lab | pcp | 7533665f3 | 41 | 31 | 5 | 4 | 1 | 6.8 s | 17.6 s |
| Android | lab | cpc | 4a66007d6 | 12 | 10 | 2 | 0 | 0 | 4.7 s | 16.8 s |
| Android | beds | cpc | 4a66007d6 | 5 | 5 | 0 | 0 | 0 | 4.7 s | 16.7 s |
| Android | beds | pcp | 4a66007d6 | 5 | 5 | 0 | 0 | 0 | 5.8 s | 21.3 s |
| Android | sites | cpc | 4a66007d6 | 3 | 3 | 0 | 0 | 0 | 5.2 s | 17.8 s |
| Android | sites | pcp | 4a66007d6 | 3 | 3 | 0 | 0 | 0 | 8.3 s | 21.1 s |

**iOS lab pcp, not passing:** `third-party-iframe` n/a (the phone itself is not signed in: no third-party cookie (blocked or missing)); `service-worker` n/a (the phone itself is not signed in: no service worker support in this browser); `oauth-silent` fail (note 200, change missing); `back-new-login` n/a (the phone itself is not signed in: no session cookie); `back-conflict` n/a (phone-side change during the hold: the lease blocks it on a device); `device-key` guarded (kept on the phone: the site would not continue in the cloud: the page stays on the person's phone until they open Relay); `memory-jwt` guarded (the phone kept the site (it was not committable at the hide)); `cookie-ua` guarded (kept on the phone: the site would not continue in the cloud: the page stays on the person's phone until they open Relay); `passkey` guarded (kept on the phone: https://lab.127.0.0.1.sslip.io:8978 asked for a passkey, which is on the person's phone: the page goes back to their phone with a hand-over to confirm there; wait for the person, th)

**iOS lab cpc, not passing:** `device-key` guarded ([{'ok': False, 'runs_on': 'phone', 'error': 'refused', 'detail': "the site would not continue in the cloud: the page stays on the person's phone until they open Relay"}]); `cookie-ua` guarded ([{'ok': False, 'runs_on': 'phone', 'error': 'refused', 'detail': "the site would not continue in the cloud: the page stays on the person's phone until they open Relay"}])

**Android lab pcp, not passing:** `big-jar` n/a (the phone itself is not signed in: no session cookie); `huge-jar` n/a (the phone itself is not signed in: no session cookie); `service-worker` guarded (kept on the phone: the site would not continue in the cloud: the page stays on the person's phone until they open Relay); `oauth-silent` fail (note 200, change missing); `back-new-login` n/a (the phone itself is not signed in: no session cookie); `back-conflict` n/a (phone-side change during the hold: the lease blocks it on a device); `device-key` guarded (kept on the phone: the site would not continue in the cloud: the page stays on the person's phone until they open Relay); `memory-jwt` guarded (kept on the phone: the site would not continue in the cloud: the page stays on the person's phone until they open Relay); `cookie-ua` guarded (kept on the phone: the site would not continue in the cloud: the page stays on the person's phone until they open Relay); `passkey` guarded (kept on the phone: https://lab.127.0.0.1.sslip.io:8978 asked for a passkey, which is on the person's phone: the page goes back to their phone with a hand-over to confirm there; wait for the person, th)

**Android lab cpc, not passing:** `device-key` guarded ([{'ok': False, 'runs_on': 'phone', 'error': 'refused', 'detail': "the site would not continue in the cloud: the page stays on the person's phone until they open Relay"}]); `cookie-ua` guarded ([{'ok': False, 'runs_on': 'phone', 'error': 'refused', 'detail': "the site would not continue in the cloud: the page stays on the person's phone until they open Relay"}])

Keycloak (refresh-token rotation with no reuse), both directions back to back on the final builds: iOS 4/4, Android 6/6.
