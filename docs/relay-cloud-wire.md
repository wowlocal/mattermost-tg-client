# Relay cloud browser: the wire

The messages of `docs/relay-cloud-handoff.md`, for the plugin (`infra/relay-browser`, 0.16.0), the cloud service
(`infra/relay-cloud-browser`), iOS (`submodules/RelayCloudHandoff`) and Android (`relay-agent` `cloud/`). Everything is
additive to contract v2 (`docs/relay-agent-browser.md`). JSON bodies; times are Unix ms; `site` is the registrable
domain (eTLD+1) of a page's host, lower case (`github.com`, `127.0.0.1.sslip.io` for the lab's hosts: treat
`*.sslip.io`, `*.nip.io`, `localtest.me` subdomains as their own site: the last 3 labels for `sslip.io`/`nip.io` hosts
of an IP, e.g. `lab.127.0.0.1.sslip.io` → `127.0.0.1.sslip.io`; plain IP hosts are their own site).

## Returning a tab for the agent to inspect

Mattermost plugin 0.31.6, the matching cloud worker and Hermes plugin 0.38.7 use the existing
mobile return protocol. The user's Done button requests a transfer. The app can finish it while
the tab is minimized. A 200 commit receipt confirms staging. The app waits for the matching
task, wait and snapshot on the cloud route before releasing the original page.

On an ordinary watched hand-over, the bot can set `supports_return_review: true` on its v2
command. The plugin binds that capability to this hand-over. It sends `review_task` (bot/task)
on the worker's committed and need requests only for a matching device, active wait and fresh
return. Background moves, other tabs in the same batch, action confirmations and older bots
keep their existing verification path.

The worker checks the transfer, storage, navigation and initial checkpoint first. A missing
sign-out link alone can mean that an account menu closed. If the restored origin matches and
there is no stronger contrary evidence, the worker can take ownership for read-only inspection.
This does not establish a successful login. It never writes a site-wide refusal for a missing
menu item. A visible sign-in screen keeps the page on the phone as `login_required`.

The agent receives a completion event in the original conversation and calls
`client_browser_snapshot` for exactly that task. A result with `return_review: inspect` carries
an opaque `return_review_id`. The agent checks the account and task against its conversation.
If they match, the agent sends that ID as `accept_return` on another snapshot. The worker
rechecks the document, URL and login signals and returns a fresh observation. Only
`return_review: accepted` ends inspection. The ID expires after two minutes or a new snapshot,
and does not survive replacement of the page. Other commands return `return_review_required`
during inspection, except for closing or handing the tab back. The normal permission and
confirmation rules still apply. If the page is wrong or unclear, report that in chat and wait.

A bot can poll `GET /v2/handovers/{id}?wait=20&after_return_epoch=0`. A failed attempt can return
202 with `state: active`, `return_epoch` and `return_issue` (`login_required`, `refused` or
`unavailable`). Hermes tells the original topic once, saves the epoch after delivery and continues
polling with that cursor. This never ends the wait, approves an action or sends commands to
the phone. Retry uses a new receipt. Allow here still requires the device's explicit local choice.

Deploy the worker first, then the Mattermost plugin and the Hermes package with skill 0.21.6.
The WebKit regression runs in an isolated worker with `python tests/test_return_review_webkit.py`.

## Retrying a browser task and returning it automatically

In 0.31.0 an open offer that expired with `no_ack` before any device claimed it can be offered again for
the same task. The plugin checks the previous command and reserves the retry by compare-and-set. The
first site in the task record alone cannot prove a page was loaded. The gateway treats the exact task ID
it returned as a reference scoped to the current conversation and subagent.

The upgraded clients require a fresh acknowledged snapshot on every immediate transfer, including the first
local open after consent and an agent's take-back. These send `immediate` and `return_snapshot` without
a person wait. A live hand-over also sends `require_cloud` and `return_wait`. The plugin requires a
complete batch in both cases and sets `require_cloud` on the worker request. A login screen on the
verified path returns `login_required`. The existing local tab stays on its device. A queued action cannot
run on another device. A fresh retry is allowed without a site-wide 24-hour refusal. An actual site block
still uses the existing refusal policy.

iOS serializes the DOM-side dump in WebKit. It decodes, merges, hashes and prepares frames off the UI
executor. A new read checks document, source, permission, receipt and socket identity before sending.
Oversize and rate-limited background updates wait for a cooldown. A deliberate full return may try
immediately. Phone-only pages are excluded from background and closing exports. The merge base is
persisted before the transfer request leaves the phone. The worker records the number of tabs and
origin bytes when it accepts a return snapshot.

## Transferring a large snapshot

A complete UTF-8 `sync` of up to 512 KiB uses the existing single message. For a larger protected return,
send `sync_part` on the same authenticated device socket. Each part carries `site`, `page`, `seq`,
`return_snapshot`, byte `offset`, byte `total` and a base64 `chunk` of the next 512 KiB or the remaining
bytes. Send in order. Only one part per tab can be outstanding. Intermediate replies use `synced_part`
with the same identifiers and cumulative byte count in `received`. A part acknowledgement updates the
progress bar only. The worker validates the complete frame and replies to the final part with the usual
`synced` receipt. The client then checks the original document again and waits for cloud verification.

On iOS that check covers what the person can change: the address, the form fields and the site's cookies
(their lifetimes aside). Writes to `localStorage`, IndexedDB and Cache Storage do not cancel the transfer.
A live page keeps writing through its open sockets, workers and timers, so the cloud gets one copy read
behind the network fence. Later local writes are not in it. The worker checks the sign-in before it takes
over, and a refusal leaves the tab on the phone.

Cache Storage fills what the databases and storage leave of the size limit: 30 MiB for one tab, 38 MiB
divided between several. Entries that do not fit are left out, and the site can fetch them again. All
tabs of the site finish their requests before the first one is read. Tabs of
one origin send the same `localStorage`, IndexedDB and Cache Storage, read once per attempt, because the
worker accepts them together only when they agree. From the confirmed check until the page is released or
closed, warm sync stays off and the merge base describes the uploaded copy.

A socket change or 25 seconds without a part discards the incomplete upload. The browser never opens
a page from partial bytes. All pending uploads and unclaimed receipts share 128 MiB of staging capacity.
One account can reserve 40 MiB at a time. One serialized page fits the service's 32 MiB request envelope.
The device keeps the original tab if a transfer cannot complete. Roll out the worker before mobile clients.

Plugin 0.31.3 supplies `root_id` on device commands. An explicit empty string selects the main conversation.
An absent value from an older server provides no safe match for a topic's progress or lock screen answer.

## Returning an authenticated tab

Server plugin 0.30.0 and the Standard worker support a fresh return receipt. Deploy the worker and plugin before upgrading the mobile clients.

1. Both `/v1/committed` and `/v1/need` carry the seed wait for a fresh start. The first message starts the clock. A later notice for the same generation keeps the seed and original deadline.
2. After the person chooses to continue in the cloud, the phone fences the tab, waits for in-flight work and captures its storage (Cache Storage up to the size limit). A protected final `sync` uses `full: true` and a new `d.returnSnapshot` for the whole site. Check the acknowledgement's `return_snapshot`, page, site and sequence. A large first copy has a separate 2 MiB allowance per origin per minute. Ordinary deltas retain 256 KiB per minute. Protected returns have their own transient upload pool. The warm shadow limits never apply to them.
3. The worker stages a batch under the authenticated user, site, device and snapshot ID. Matching parts extend the 60-second inactivity window for up to 150 seconds from the first accepted page. A rejection never advances the baseline. The worker reserves space before accepting a large upload. A refusal leaves the device in control. A retry uses a new ID. The plugin binds it to the original `return_wait` on `POST /v2/cloud/commit` with `require_cloud: true`. The client checks the task, wait and snapshot again on the final cloud route. Keep the WebView while the route is moving.
4. The worker checks that the returned URLs still describe the captured pages. For each task it restores its own `sessionStorage`, then verifies the required storage, cookies, draft fields and login state. A missing draft, a visible sign-in challenge, another device's receipt or an expired batch keeps control with the person. A legacy protected return must have a recent signature from its own device. Mailbox pages can carry their own `sessionStorage`. Never apply another tab's session to a page of the same origin.
5. The explicit local choice posts the task ID, `device_id` and `local_only: true` to `/v2/handovers/{id}/end`. The local queue stays paused until the device receives its own matching terminal receipt. A task retained here cannot be claimed by another phone or silently resumed from an older cloud checkpoint. Close it or transfer it explicitly to release the binding.
6. If the device holding a command loses its authenticated sync socket, a five-second reconnect grace applies even when another device is online. Report an interrupted execution with an unknown outcome. Never replay a possibly executed action. `device_required` tells the agent to wait for this device without repeating login.

Regression coverage includes a 282,317-byte IndexedDB fixture, stalled WebKit reads, late form mounting, QR sign-in on an unchanged path, unrelated client sessions, simultaneous local tabs and a queued click at the transition.

## Cloud continuity additions through plugin 0.27.4

The four participants negotiate each change independently.

- **Existing sites.** A device ticket can outlive an engine switch. The HTTP proxy resolves mailbox reads,
  acknowledgements, seeds and Watch frames against the authenticated person's route for that site.
  WebSockets retain their tier checks. On an engine change, clients discard the old connection and ticket,
  including any outstanding ticket response.
- **First permission.** Only a fresh `open` event needing consent carries both `cloud_first: true` and the
  `cloud_consent_start` feature. The claiming device mirrors permission as usual, then calls
  `POST /v2/commands/{id}/cloud-start?device_id=…` before local navigation. The plugin obtains the user, bot,
  site, task and URL from the original claim. An unanswered, unexpired claim can become held once. The service
  gets the original id as a fresh open and the phone clears its local phase without publishing a result.
  A repeat from that device gets 204. A 425 means the consent mirror has not arrived yet. A 412 before any
  uncertain response leaves execution on the phone. A lost response never authorizes local replay.
- **A choice.** The page report includes `cloud_choice`. On an eligible cloud-first route the plugin marks
  a structured `hand_over` of kind `choose` with `cloud_choice: true` in the command event. The service
  acknowledges with the same flag only on a successful hand-over on the held site. The plugin publishes
  `tasks[].choice = {id, message}` separately from `handover`. The app shows a native question. It posts
  `{"state":"done"}` or `{"state":"declined"}` to `/v2/handovers/{id}/end`. Automatic answers cannot
  authorize a choice. The plugin checks the task and route epoch before accepting approval. During the wait
  the agent gets `person_in_control` and `runs_on: cloud`. Withdrawing the request leaves the page in place.
  Unsupported combinations and `done_url` retain the ordinary WebView hand-over.

## Auth

- **device → plugin:** the person's Mattermost session, as every plugin call (`/plugins/org.relaychat.browser/...`).
- **service → plugin:** header `X-Relay-Cloud-Secret: <CloudServiceSecret>` on routes under `/plugins/org.relaychat.browser/v2/cloud/svc/...`.
  These routes are **exempt from the `Mattermost-User-Id` gate** and check the secret instead (constant-time compare).
- **plugin → service:** the same header on every call to `{tier URL}/v1/...`.
- **device → service:** a ticket from the plugin, `?ticket=` on the socket URL and header `X-Relay-Cloud-Ticket` on
  HTTP. Ticket = `v1.<user_id>.<device_id>.<exp_ms>.<sig>`, `sig` = base64url (no padding) of
  HMAC-SHA256(secret, `v1.<user_id>.<device_id>.<exp_ms>`). Valid 10 minutes; the device renews it at 8.

## Plugin configuration (admin, `plugin.json` `settings_schema`)

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `CloudHandoffEnabled` | bool | false | the feature (the server offers it) |
| `CloudStandardURL` | text | "" | the Standard tier as the plugin reaches it (e.g. `http://host.docker.internal:8975`) |
| `CloudReliableURL` | text | "" | the Reliable tier as the plugin reaches it (e.g. `http://host.docker.internal:8976`) |
| `CloudPublicStandardURL` | text | "" | as devices reach it (empty: same as `CloudStandardURL`) |
| `CloudPublicReliableURL` | text | "" | as devices reach it |
| `CloudServiceSecret` | text (secret) | "" | shared with the services; empty disables the feature |
| `CloudAllowedUsers` | longtext | "" | usernames or ids (comma/space/newline); empty = everyone |
| `CloudAutoOnUsers` | longtext | "" | on by default for these people ("automatically for some") |
| `CloudStandardRunsCommands` | bool | false | the parity gate: Standard may run bot commands (else commands of a Standard-held site go Reliable) |

## Device ↔ plugin

### `GET /v2/config` (existing; added field)

```json
{"…": "…", "cloud": {"available": true, "allowed": true, "auto_on": false,
  "tiers": ["standard", "reliable"], "standard_runs_commands": false}}
```

`available` = enabled + a secret + at least one tier URL; `allowed` = the person passes `CloudAllowedUsers`. `features`
gains `cloud_handoff` when available.

### `GET /v2/cloud/settings` / `PUT /v2/cloud/settings`

```json
{"enabled": false, "tier": "auto", "kept_on_phone": ["bank.example"], "admin_on": false, "set_by_person": false,
 "reachable": true}
```

- `tier`: `auto` | `standard` | `reliable`.
- `enabled` defaults to `admin_on` (the person is in `CloudAutoOnUsers`) until the person sets it (`set_by_person`).
- PUT takes `enabled`, `tier`, `kept_on_phone` (each optional); 403 `cloud_not_allowed` when not available/allowed.
- KV `cloudpref:<user>`.

### `POST /v2/cloud/ticket`

`{"device_id"}` → `{"ticket", "expires_at", "service_url", "tier"}`. `service_url` = the person's tier (`auto` →
Standard if configured, else Reliable) as devices reach it: `CloudPublic<Tier>URL` when the admin set one, otherwise
**through the plugin**, `{SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/<tier>` (see "Device ↔ service").
403 when not enabled for the person; 503 `cloud_unavailable` when the tier does not answer (its `/health`, 2 s, cached
15 s): the device keeps its pages on the phone and says "Cloud unreachable".

### `GET /v2/cloud/routes?device_id=…`

`{"routes": [route…]}` the person's routes not in state `phone` (a `phone` route is the same as none), plus `phone`
routes with `"pending_takeback": true` (see "Taking back a site the cloud gave back"), with:

```json
{"site": "github.com", "state": "phone|committed|moving|cloud", "device": "<device_id>|cloud:standard|cloud:reliable",
 "epoch": 7, "since": 1796500000000, "hide_at": 1796500000000, "tier": "standard",
 "tasks": [{"bot": "<bot user id>", "bot_name": "Vitalik", "task": "flights", "title": "flights", "channel": "<id>",
            "root": "", "url": "https://github.com/…", "handover": {"id", "message", "index"} | null,
            "last_command_at": 1796500000000}],
 "pending_takeback": true}
```

### `POST /v2/cloud/commit`

The phone hides. Body:

```json
{"device_id", "hide_at",
 "sites": [{"site", "tasks": [{"bot", "task", "title", "url", "eval"?: {"trusted": bool, "origins": ["https://…"]}}]}],
 "interrupted": [{"id", "phase": "executing|delivering"}],
 "released": ["<command id>", …],
 "allowed_bots": ["<bot user id>", …], "continue_tasks": ["<bot user id>/<task>", …]}
```

`allowed_bots` and `continue_tasks` are the person's consent, mirrored from the phone (see "Allowed bots" below):
the bots that may **start** new tasks, and the live tasks that may **carry on**. Each replaces the plugin's stored
list; **an absent field leaves it unchanged**. A site's tasks that neither admits are left out of the commit; a site
left with no task is not committed (`"refused": "not_allowed"`, or `"no_task"`). While the person's tier does not
answer, no site is committed (`"refused": "cloud_unavailable"`: the pages stay on the phone) and no away or missed-ack
commit is made.

`eval` is what the task's bot may run without asking, as the phone decided it (a trusted bot: Always Allow and not
stopped; or the origins the person allowed it). The plugin keeps it on the route's task and passes it to the service
in `/v1/committed` as `"eval": {"<bot>/<task>": {…}}`; the cloud runs `eval` only within it and answers anything else
`needs_person`. The grant is the bot's in substance (Always Allow, its site grants): a task that joins a held route
after the commit takes the grant of another task of the same bot on that route (the plugin copies it into the
route's task; the service falls back to it). The plugin also keeps, per person, each bot's last grant from a phone
commit (the newest wins); a task the plugin puts in the cloud without a phone commit (an away or missed-ack commit,
or one joining a held route with no other task of its bot) uses it while the bot is in `allowed_bots`, and a bot that
leaves `allowed_bots` loses it. A task of a bot with no grant always asks.

For each site, by compare-and-set: `phone` (this device) → `committed` (epoch+1, `hide_at`). The route's `tasks`
become exactly the committed tasks (a task's `handover` and `last_command_at` are kept when it was already there);
tasks of earlier moves that the commit does not name leave the route. A route back on `phone` keeps its tasks only
while it is a pending take-back (until adopted); otherwise its task list is empty, and an away commit's list is only
the new command's task. The plugin answers each
`interrupted` command `app_backgrounded` with its phase, puts each `released` command (claimed by this device, not
started) back to `sent` and then `held`, and tells the service (`/v1/committed`). → `{"routes": [...]}` (200 even when
some sites were not committable: their route stays `phone` and is listed with `"refused": "<reason>"`).

### Allowed bots: `PUT /v2/cloud/allowed-bots`, `GET /v2/cloud/allowed-bots`

`PUT {"device_id", "bots"?: ["<bot user id>", …], "tasks"?: ["<bot user id>/<task>", …]}` → 200 `{"bots", "tasks"}`
(the stored lists; invalid entries dropped; at most 64 bots, 256 tasks). An absent field (or `null`) keeps the stored
list. `GET` → `{"bots", "tasks"}`. 403 `cloud_not_allowed` when the feature is not available to the person. KV
`cloudallowed:<user>`, no expiry. The phone sends it whenever either list changes:

- `bots` (= the commit's `allowed_bots`): the bots that may **start** new tasks: allowed this session or Always Allow,
  and not stopped (ask next time).
- `tasks` (= the commit's `continue_tasks`): the live task keys `<bot>/<task>`, on the phone or in the cloud, that
  may **carry on** although their bot may not start new ones.

The cloud adds **no prompt of its own** (discovery phase: no new friction). It only mirrors the phone's consent:

- A command for a site whose route is `committed`, `moving` or `cloud` is admitted when its bot is in `bots` **or**
  its `<bot>/<task>` is in `tasks`. Anything else is answered at once with `ok: false, error: "needs_person"` ("The
  person hasn't allowed this bot to use their browser while their phone is away. Ask them in the chat to open Relay
  and allow it; nothing was run."): never held, never added to the route, never forwarded. The person sees nothing;
  the bot asks them in the chat.
- An away commit (a new task while the phone is away) happens only for a bot in `bots`.
- A task joining a held route copies the eval grant of another task of the same bot only when the bot is in `bots`.
- Route tasks neither list admits any more leave every non-phone route: their held and cloud-bound commands answer
  `needs_person`, the service closes their pages (`/v1/stop`), and a committed route with no task left goes back to
  the phone. `POST /v2/cloud/stop` ends the task and drops its key from `tasks`.
- A route in `phone` state is not gated: the phone asks as today.

### `POST /v2/cloud/unfence`

`{"device_id", "sites": ["github.com"]}`: for each site still `committed` by this device → `phone` (epoch+1), held
commands published to the devices (ack window and deadline restart), the service told (`/v1/unfenced`). A site already
`moving`/`cloud` is answered in `{"routes"}` and the device must bring it back. Sites (here, in the commit and in
Bring back) may be given as a host or URL; the plugin normalises them to the site.

### `POST /v2/cloud/bringback`

`{"device_id", "site", "reason": "person|handover|task_end|idle"}` → 202 `{"route"}`; the plugin asks the service to
give the site back (`/v1/giveback`); the end comes as a `cloud_route` event with `state: phone` and `device` = this
device (and in `GET /v2/cloud/routes`). The phone then fetches the state from the service mailbox. A `committed` site
is un-fenced at once (200), whichever of the person's devices asks. A Bring back that reaches the service while the
takeover is still running (`committed`/`moving` there) is kept and applied as soon as the takeover ends; one for a
site the service no longer holds (it restarted) sends the route to the phone (`failed: cloud_restarted`, from the
checkpoint when there is one).

### `POST /v2/cloud/stop`

`{"bot", "task"}` (any of the person's devices): stops the task wherever it runs (the service closes the page and
checkpoints; held commands answer `stopped`; the task is removed from its route; a route with no task left goes
back to `phone` after the checkpoint). It ends only that task: the bot stays in `allowed_bots`, the task's key leaves `continue_tasks`, and a command the
cloud had already claimed (running or queued there) answers `stopped` and is cancelled at the service. While the site is
`committed` the service drops the task from the pending takeover; while `moving`, it closes the page when the
takeover ends.

### WebSocket events (to the person)

- `custom_org.relaychat.browser_cloud_route`: `{"route": {…}}` on every route change.

What a device reads on a route (questions from the Android client, 2026-12-06):

- **Why a site came back.** `reason` is why the last change happened (`person`, `handover`, `task_end`, `idle`,
  `need`, `away`, `refused`, `cloud_full`, `cloud_restarted`, …). On a change to `phone` that the service ended,
  `failed` carries its code. Only `failed: "refused"` (the site would not continue in the cloud) puts the site in
  the device's 24-hour "kept on the phone" memory. `cloud_full` and `cloud_restarted` are transient: the next hide
  may try again. `refused` at the top level is only the commit's answer for a site that was not committable, and
  the plugin clears it on the next change, so a device never reads a cloud refusal from it.
- **A hand-over made in the cloud.** A route task with `handover: {id, message, index}` is a hand-over still open.
  The device that takes the site back shows the card on the restored page, registers the person-wait under that
  `id`, and ends it itself with `POST /v2/handovers/{id}/end` (Done, Can't, Stop), exactly as for a hand-over made on
  the phone. Ending it clears `handover` from the route's task (a `cloud_route` event follows), so a later
  take-back does not show the card again.
- **Taking back a site the cloud gave back** (`pending_takeback`). When the service gives a site back (route
  `moving` or `cloud` → `phone`: Bring back, hand-over, task end, idle, a failure, a restart, or the plugin's
  limit on `moving`), the route gets `"pending_takeback": true` until a device adopts it. Only a give-back from
  `cloud`, or from `moving` without a `failed` code, sets it: a takeover that failed (`refused`, `cloud_full`,
  `unavailable`, or the plugin's moving limit) left the phone's pages alive, so there is nothing to take back. And not
  when
  the give-back answers a device's own Bring back (`POST /v2/cloud/bringback`, any reason; the plugin keeps the asking
  device in the route's `bring_back_by` and the give-back names it): that device takes the site back itself. Every
  give-back nobody asked for keeps the flag (hand-over, idle, task end, `cloud_restarted`, `unavailable`, `refused`,
  `cloud_full`, the moving limit, a Stop, the setting turned off). Such a route is
  listed by `GET /v2/cloud/routes` (with its `tasks`, each `handover`, and `epoch`) and its `cloud_route` events carry
  the flag, for the route's lifetime (30 days from its last change). This is how a device that was closed during the
  give-back (an away commit, then a hand-over in the cloud) learns at launch that it should take the site back: apply
  the mailbox (`GET {service_url}/v1/mailbox/{site}`), reopen the tasks, show a task's hand-over card, then:
  `POST /v2/cloud/adopted {"device_id", "site", "epoch"}` → 200 `{"route"}` (the flag cleared, `device` = this
  device, the task list emptied: the device has the tasks now; a `cloud_route` event follows, without the flag). The first of the person's devices wins: a later one, or
  a route no longer pending, gets 409 `{"error": "not_pending", "route"}`; an epoch other than the route's gets 409
  `{"error": "epoch_moved", "route"}`. Adoption keeps the epoch. Any later change of state (a new commit) clears the
  flag too.
- **A route never stays `moving`.** The service bounds a takeover at 18 s (then `failed: unavailable`); the plugin
  sends a route still `moving` after 30 s back to the phone that committed it with `failed: cloud_restarted` (on the
  next read of the person's routes, and every 5 s in the background). Its held commands answer `cloud_restarted`.
- **A task whose page is on the phone stays on the phone.** The plugin keeps, per task, whether its page is on a
  phone: a phone's result (not a close) or a route that came back to the phone puts it there; a commit naming it, an
  away commit or a cloud result takes it off. While the cloud holds the site for other tasks, such a task's commands
  (a `close` too) are published to the phone as on a phone route; the task never joins the cloud's route, and the
  cloud never opens a page for it (a `close` for a page the service does not hold answers `no_browser`).
- **`hide_at`** is the time the device committed the site. iOS commits at the hide. Android commits when its
  foreground run ends or its cap is reached, which is later. Either way the 10-second takeover minimum counts from
  `hide_at`, so on Android it counts from the commit, not from `onStop`.
- **The merge base.** For the per-key merge at take-back the device keeps, per page, the hashes of the values it
  last synced. It must keep them across a process death (the device's own storage, beside the page's record), or
  the merge has no base and the cloud's value wins every conflict.

## Service → plugin (`X-Relay-Cloud-Secret`)

| Route | Body | Answer |
| --- | --- | --- |
| `POST /v2/cloud/svc/route` | `{"user_id", "site", "from_epoch", "to": "moving|cloud|phone", "device", "tier", "reason", "failed"?: "<code>"}` | 200 `{"route"}` or 409 `{"route"}` (epoch moved; or `bad_transition`, also when a tier other than the one the site was committed to asks for `moving`/`cloud`). `moving`→`cloud` publishes nothing and forwards the held commands; `→phone` publishes held commands to `device` (or answers them with the `failed` code when `failed`). The service tries a route call again while the plugin cannot be reached (1 s, doubling, 6 tries) and keeps a site's checkpoint until a `→phone` call answers 200 (or 409 with the route already `phone`). |
| `POST /v2/cloud/svc/commands/{id}/ack` | `{"device": "cloud:<tier>", "epoch"}` | as `/v2/commands/{id}/ack` (`remaining_ms`, `cancel_requested`); 409 `routed_elsewhere` when the route of the command's site is not this tier at this epoch |
| `POST /v2/cloud/svc/commands/{id}/result` | the result object (as the phone's) | 204; refused like the ack |
| `POST /v2/cloud/svc/commands/{id}/release` | `{"device": "cloud:<tier>", "epoch"}` | 200: a command this tier acked (or was sent) and will not run, because it is giving the site back, is `held` again and re-targeted by the route's change (or, if the route has not moved, after 25 s); 409 `not_held_here` otherwise |
| `GET /v2/cloud/svc/presence?user_id=` | | `{"online": bool, "last_seen": ms}`: a Mattermost WebSocket or a `/v2/presence` in the last 15 s |

## Plugin → service (`X-Relay-Cloud-Secret`)

| Route | Body | Meaning |
| --- | --- | --- |
| `POST /v1/committed` | `{"user_id", "site", "epoch", "device", "hide_at", "tier", "tasks", "eval": {...}?}` | a site is committed; take it over by need |
| `POST /v1/need` | the committed body with `"need": true` | a command is held for a committed site; a service that does not know the site (it restarted since the commit) takes the body as the commit |
| `POST /v1/unfenced` | `{"user_id", "site", "epoch"}` | the phone kept it; drop the pending takeover |
| `POST /v1/commands` | `{"user_id", "site", "epoch", "command": <the WS command event object>}` | run it on the held page (ack + result through `/v2/cloud/svc/commands/...`) |
| `POST /v1/commands/{id}/cancel` | `{"user_id"}` | cancel a running command (interrupted), or a queued one or one not yet arrived (it never runs: answered `cancelled`) |
| `POST /v1/giveback` | `{"user_id", "site", "epoch", "device", "reason"}` | finish the step, checkpoint, put the state in the mailbox, route → phone (see Bring back for `committed`/`moving` and an unknown site) |
| `POST /v1/stop` | `{"user_id", "bot", "task", "site"?}` | close that task's page, checkpoint; drop it from a pending takeover |

The plugin tries `/v1/committed`, `/v1/need`, `/v1/unfenced`, `/v1/giveback`, `/v1/stop` and cancels again while the
service cannot be reached or fails (5xx): 4 tries, 1 s apart and doubling.

**Commands and tiers.** A site's commands go to the tier that holds it, never to another. The parity gate is applied
at the commit: while `CloudStandardRunsCommands` is off and Reliable is configured, a person whose choice is Standard
(or Automatic) commits to Reliable.

**Give-back and commands.** The service holds every page's lock from before the final export until the page is
closed: a running step finishes (or, after 20 s, is interrupted); commands queued behind it never run there and are
released (`/svc/commands/{id}/release`) before the route goes to the phone, which then publishes them. A command that
reaches a site being given back is released, not acked; one that reaches a site this process does not hold (it
restarted) sends the route to the phone (`cloud_restarted`).

**Failure codes of a takeover** (`failed` on the route → phone): `refused` only when the site would not continue in
the cloud (its address is one a cloud page may not load, or the signed-in check failed for another reason than a
sign-in screen); `login_required` when the cloud showed a sign-in screen (no site memory); `unavailable` for an engine
error or crash, or nothing it could open (transient, like `cloud_full`); `cloud_restarted` for a restart, the Mac
helper's exit (it restarts itself) or a takeover the plugin timed out. Devices keep only `refused` for 24 hours.
| `GET /v1/status?user_id=` | | `{"pages": [{"site", "bot", "task", "url", "title", "tier", "since"}], "holds", "events"}`; each event carries its person's `user`, and `events` is filtered by `user_id` when given (`n` = how many, default 50) |

## Device ↔ service (ticket)

The device builds every URL as `{service_url}/v1/…` (wss/https; ws/http only on loopback). With the default
`service_url` the plugin forwards exactly these four, after checking the ticket itself (its own HMAC, unexpired; no
Mattermost session needed; tickets are never logged) and only to the configured internal URL of the tier in the path:
`GET …/device/<tier>/v1/devices/ws?ticket=` (the upgrade is made upstream first, then the bytes are piped both ways:
frames, pings and closes as they are; closed after 90 s with nothing moving; the socket only to the person's current
tier), `GET …/v1/mailbox/{site}`, `POST …/v1/mailbox/{site}/ack` (body ≤ 64 KB), `GET …/v1/frames/{site}/{bot}/{task}`
(answers ≤ 48 MB, 60 s). The ticket rides `?ticket=` or `X-Relay-Cloud-Ticket` as before. Answers: the service's own
status and body; 401 `bad_ticket`, 403 `cloud_not_allowed` / `wrong_tier`, 404 for anything outside the four, 502
`cloud_unavailable` when the service cannot be reached. The service still checks the ticket too.

- `GET {service_url}/v1/devices/ws?ticket=…` (WebSocket, text frames, JSON):
  - device → service: `{"t": "hello", "device_id"}`; `{"t": "hb", "state": "active|inactive|background"}` every 1 s;
    `{"t": "sync", "site", "page": "<bot>/<task>", "seq", "base", "full", "d": <delta>}` with the prototype's delta
    format (`cookies_up` with `key`, `cookies_del`, `origins: {origin: {ls_set, ls_del, ss_set, ss_del,
    localStorage_full, sessionStorage_full, indexedDB, cacheStorage}}`, `url`, `pageState`, `hosts`, `history`,
    `phoneSignature`, `phoneProbe`, `viewport`, `deviceProfile`).
    The optional `deviceProfile` contains the page's UA string, up to four languages, timezone, screen width and
    height, and device pixel ratio. Android and iOS collect it as part of the storage read. Unchanged fields
    stay out of incremental deltas. A null profile clears a previous one. Standard uses Playwright context
    settings. Reliable passes the UA and viewport to WKWebView and keeps the Mac's native locale, clock and
    display scale. Neither tier requires a profile, and neither client sends a hardware fingerprint.
  - service → device: `{"t": "synced", "site", "page", "seq"}`, `{"t": "need_full", "site", "page"}`,
    `{"t": "over_budget", "site", "page", "detail"}` (sent while an origin is over a budget; it clears when the origin
    is back under both).
  - After a give-back the service drops the site's shadow (the cloud's state is the newer one): the device's next
    delta for it is answered `need_full`. A person's shadows are capped at 32 sites (the least recently synced goes).
- `GET {service_url}/v1/mailbox/{site}` → the final state bundle `{"site", "epoch", "url", "pages": [{"bot", "task",
  "url", "pageState"}], "cookies", "deleted", "origins", "hosts"}` (the prototype's export), 404 when none.
  `cookies` merges the task pages' jars (a cookie from the most recently active page wins); `deleted` lists
  `{"name", "domain", "path"}` of the cookies put into the cloud at the takeover that the cloud deleted since; `url` is
  the most recently active page's URL; `hosts` the site's hosts seen.
  `POST /v1/mailbox/{site}/ack {"epoch"}` deletes it only when `epoch` is the bundle's own; another epoch (an older
  take-back's ack) answers 409 `{"kept": true, "epoch"}` and leaves it.
- `GET {service_url}/v1/frames/{site}/{bot}/{task}` → the last frame (JPEG), for Watch and the swap overlay.

## Results (bot-visible additions)

- every result: `runs_on` (`phone` | `cloud`), `cloud_tier` when cloud;
- the first result after a move: `note` "The page moved to the cloud (or back to the phone) and was reopened at <url>;
  read it again before acting. The layout may differ.";
- new error codes: `needs_person` (eval needing the person, in the cloud; or a bot the person has not allowed, for a
  site the cloud holds: see "Allowed bots"), `cloud_full`, `unavailable` (a takeover that failed for a transient
  reason), `app_backgrounded` (with `phase`), `cloud_restarted` (with `phase`), `routed_elsewhere` (internal).
- **A passkey in the cloud.** A cloud page that asks for a passkey (`navigator.credentials.get`/`create` with
  `publicKey`; observer.js refuses it in the page and reports only the origin) cannot go on there: the step answers
  `ok: false, error: "needs_person", handover_kind: "passkey", handover_id: "pk-…", handover_message: "The site asked
  for your passkey. It is on your phone: confirm there."`, the plugin records the hand-over (kind `hand_over`, DM
  note) and puts `handover {id, message}` on the route's task, and the service gives the site back with reason
  `handover`. The phone shows the card when it takes the site back and ends the hand-over as usual.
- `cloud_continues: true` on an `app_backgrounded` or `interrupted` answer when the person's cloud browser is on and
  the command's site is committed or held by the cloud: the page goes on in the cloud, so the bot reads it again and
  continues rather than ending its turn (Hermes 20004be275).

## The cloud's address rule (service, both engines)

A cloud page loads only `http`/`https` addresses of public hosts. Other schemes (`file:`, …) and hosts that are, or
resolve to, loopback, private, link-local, shared (100.64/10), multicast or reserved addresses, and local names
(`localhost`, `*.localhost`, `*.internal`, `*.local`, `host.docker.internal`, the metadata names) are refused:
navigations, redirects, frames, popups, subresources and (Standard) WebSockets. Standard checks every request in a
Playwright `route` handler (the host resolved, cached 30 s). Playwright calls the handler only for the first URL of
a redirect chain, so the handler makes the request itself without following redirects and checks each `Location`
before it is requested: a navigation is answered with a page that replaces itself with the checked `Location` (so
its next request comes through the handler again; the redirect's cookies are kept), a subresource's chain is
followed in the handler. Service workers are blocked on Standard (their requests would bypass the handler).
Reliable decides every navigation, redirects included, in `macwk_engine`'s navigation policy (resolved) and blocks
subresources and WebSockets to local names and literal non-public addresses with a content rule list. `blob:`, `data:` and `about:` addresses (in-page, no network) are allowed. A takeover opens
only an `http(s)` URL of the hold's site (the synced `url`, else the task's `url`); anything else is not opened. A
refused page load is a failed navigation for the bot.

- `RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS` (both tiers; comma or space separated; `*.x` = x and its subdomains, otherwise
  the exact host; **empty by default**): the lab and test-bed hosts allowed although they resolve to loopback
  (development: `*.127.0.0.1.sslip.io *.127.0.0.1.nip.io *.localtest.me`, set by `run-local.sh`).
- The same list is the only place an unverifiable TLS certificate is accepted (Reliable: the server-trust challenge;
  Standard WebKit: `ignore_https_errors` only on a session of an allowlisted site, where it covers that session's
  other hosts too, because WebKit's switch is per context and the lab's pages load their SDKs from public CDNs;
  Chromium keeps the SPKI pin). Production has no lab hosts.

## The signed-in check (takeover)

The service compares the cloud page with the phone's `phoneSignature` (the lab's probe where it applies). Each signal
is compared only when the phone reported it. The devices send transfer.js `pageSignature()`: `passwordField`,
`loginPath`, `path`, `host`, `title`. The service computes more on its side (`loginAffordance`, `logoutAffordance`,
`signedOutText`, `authFailures`, `lastAuth`, `wall`); a signal the phone did not send is not read as "no"
(2026-12-06: that refused signed-in WordPress, Keycloak and Firebase pages whose links name the sign-in page). A
challenge page (`wall`) in the cloud is refused either way. A device may send the extra signals in `phoneSignature`
(the same names, as `handoff.py`'s `GENERIC_SIGNALS` computes them) to make the check stricter.
- Not covered: a host whose DNS answer changes between the check and the engine's own lookup (rebinding), and on
  Reliable a subresource whose public name resolves to a private address. A hosted Standard tier **must** run
  without a network route to private, loopback, link-local or metadata addresses (`docs/relay-cloud-browser-deploy.md`).

## Plugin decisions where the wire was silent (track P, plugin 0.16.0)

- **Epochs.** Every state or holder change moves the epoch by one (commit, unfence, `moving`, `cloud`, `phone`), so a
  takeover is `E → E+1 → E+2`; the service takes the new epoch from each `svc/route` answer. A change of the route's
  task list alone (a task joins, Stop, a close) keeps the epoch but still sends `cloud_route`. `svc/route` answers 409
  with `error: epoch_moved | bad_transition` and the current route. `committed → cloud` directly is allowed; `→ phone`
  without a valid `device` targets the device that committed.
- **Phone-state claims stay open to all the person's devices** (today's behaviour), rather than "only `device`": a
  route's device that is gone for good would otherwise lock the site's commands out. Commit refuses a site committed
  by another device (`refused: not_on_phone`), and `kept_on_phone` sites (`refused: kept_on_phone`).
- **An interrupted claim (plugin 0.27.1).** A waiter can recover a page when the last known Mattermost
  connection of its owner has stayed closed for two seconds since the latest claim or progress report.
  A reconnect, an HTTP result, cancellation, expiry, an active hand-over, a fallback or a recent refusal or
  capacity error prevents that recovery. The plugin checks admission and the current holder again before
  committing. On success it records the claiming device for give-back and returns `app_backgrounded` with
  `phase: executing` and `cloud_continues` while the cloud holds the site. The interrupted action may already
  have taken effect. Read the page before deciding on the next step. A socket belonging to another open
  Mattermost session of the same person keeps this fast recovery path inactive.
- **A missed ack is the dead-man's confirmation.** Mattermost keeps a killed app's WebSocket, so the person reads
  online for tens of seconds after Relay is swiped away or crashes. A command published to the devices that no
  device acks within the ack window, for a person with the cloud browser on, a task the cloud may run
  (`allowed_bots` or `continue_tasks`) and a known site (not kept on the phone), is held instead of expiring
  `no_ack`, and its site is away-committed (as below; or the task joins the route when the cloud already holds the
  site). A device that comes back takes the site back with Bring back or `pending_takeback`.
- **Away commit.** A command for a site with no non-phone route, with the cloud browser on, the person's status offline
  and no `/v2/presence` in 15 s, is held and the plugin commits the site itself (`committed`, `away: true`, empty
  `device`, `hide_at` = last seen and at most now − 10 s); `/v1/committed` carries `need: true, away: true`. It
  applies to a task that opens a url (a new task) and to a task with a known site (the no-commit case). Any of the
  person's devices may unfence an away route.
- **Held.** A held command waits at most `MaxTimeoutSeconds`, then ends `expired`/`timeout`. A device's ack of a held
  or cloud-bound command is 409 `routed_elsewhere`. A command published again keeps its id: **a device must accept a
  command event again for an id it was refused with `routed_elsewhere`.** A failed forward is retried after 1 s,
  doubling, up to 6 forwards, and again on every route change and every new command of the site.
- **Answers the plugin gives** (results with `ok: false`): `app_backgrounded` (commit's `interrupted`), the service's
  `failed` code itself (`cloud_full`, `unavailable`, `refused`, `cloud_restarted`; `queued` for held and forwarded,
  `executing` for a claimed one), `interrupted` (`executing`: claimed by a tier whose route moved on without a
  failure), `stopped` (Stop), `needs_person` (a bot not allowed), `no_browser` with `task_closed: closed`
  (`close {all}`). Hermes should treat `refused`, `unavailable` and `interrupted` like `cloud_full` and
  `app_backgrounded`; with `cloud_continues: true` the bot reads the page again and continues.
- **Standard before the gate.** A site is committed to Reliable when it is configured (Automatic and Standard both
  resolve to Reliable until the gate passes), so the tier holding a site always runs its commands; only that tier's
  `cloud:<tier>` may ack them.
- **Bot-visible fields** are added only for a person whose cloud browser was on when the command was sent: `runs_on`
  (and `cloud_tier`) in the view and inside a done result; a held command's view has `state: held, held: true`. The
  move note goes on the commands sent to the new holder until its first result; a device's own `note` is appended.
- **status / close.** With the person away, `status` and `close {all}` for a bot with cloud pages are answered by the
  plugin; otherwise the phone answers and the view adds the cloud's tasks (`runs_on: cloud`) and adds the bot's cloud
  pages of that channel to `channel_pages` (the chat stays bound while any). A close the cloud ran counts only the
  cloud's pages (the plugin does not know the phone's). `close` on a task in the cloud takes it off its route; the
  service gives the site back itself.
- **Settings.** GET/PUT answer also `available`, `allowed`, `active`, `resolved_tier`; turning the setting off un-fences
  committed sites and asks the service to give back the others. `/v2/cloud/ticket` refuses with `cloud_not_allowed`
  or `cloud_off`. `GET /v2/cloud/routes` adds `ask_next`: bots the person stopped in the last day.
- **Site rule.** The public suffix list for ordinary hosts (`user.github.io` is its own site; the service's two-label
  table says `github.io`); `*.sslip.io`/`*.nip.io` hosts not of a dotted IP use the label under the service
  (`app-127-0-0-1.sslip.io`); `localhost` and its subdomains are `localhost`.
- **Notes in the DM** (as the bot): "<bot> continues in the cloud on <site>. To stop it, tap Stop in Relay or send
  /stop." once per takeover, and "<bot> needs you on <site>: <reason>. Open Relay to take the page." for a hand-over
  in the cloud (also kept on the route's task as `handover`).
