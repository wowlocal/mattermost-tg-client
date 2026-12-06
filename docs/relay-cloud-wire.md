# Relay cloud browser: the wire

The messages of `docs/relay-cloud-handoff.md`, for the plugin (`infra/relay-browser`, 0.16.0), the cloud service
(`infra/relay-cloud-browser`), iOS (`submodules/RelayCloudHandoff`) and Android (`relay-agent` `cloud/`). Everything is
additive to contract v2 (`docs/relay-agent-browser.md`). JSON bodies; times are Unix ms; `site` is the registrable
domain (eTLD+1) of a page's host, lower case (`github.com`, `127.0.0.1.sslip.io` for the lab's hosts: treat
`*.sslip.io`, `*.nip.io`, `localtest.me` subdomains as their own site: the last 3 labels for `sslip.io`/`nip.io` hosts
of an IP, e.g. `lab.127.0.0.1.sslip.io` → `127.0.0.1.sslip.io`; plain IP hosts are their own site).

Auth:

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
{"enabled": false, "tier": "auto", "kept_on_phone": ["bank.example"], "admin_on": false, "set_by_person": false}
```

- `tier`: `auto` | `standard` | `reliable`.
- `enabled` defaults to `admin_on` (the person is in `CloudAutoOnUsers`) until the person sets it (`set_by_person`).
- PUT takes `enabled`, `tier`, `kept_on_phone` (each optional); 403 `cloud_not_allowed` when not available/allowed.
- KV `cloudpref:<user>`.

### `POST /v2/cloud/ticket`

`{"device_id"}` → `{"ticket", "expires_at", "service_url", "tier"}`. `service_url` = the public URL of the person's
tier (`auto` → Standard if configured, else Reliable). 403 when not enabled for the person.

### `GET /v2/cloud/routes?device_id=…`

`{"routes": [route…]}` the person's routes not in state `phone` (a `phone` route is the same as none), with:

```json
{"site": "github.com", "state": "phone|committed|moving|cloud", "device": "<device_id>|cloud:standard|cloud:reliable",
 "epoch": 7, "since": 1796500000000, "hide_at": 1796500000000, "tier": "standard",
 "tasks": [{"bot": "<bot user id>", "bot_name": "Vitalik", "task": "flights", "title": "flights", "channel": "<id>",
            "root": "", "url": "https://github.com/…", "handover": {"id", "message", "index"} | null,
            "last_command_at": 1796500000000}]}
```

### `POST /v2/cloud/commit`

The phone hides. Body:

```json
{"device_id", "hide_at",
 "sites": [{"site", "tasks": [{"bot", "task", "title", "url", "eval"?: {"trusted": bool, "origins": ["https://…"]}}]}],
 "interrupted": [{"id", "phase": "executing|delivering"}],
 "released": ["<command id>", …],
 "allowed_bots": ["<bot user id>", …]}
```

`allowed_bots` (required; absent means none) is the phone's own permission rule, mirrored: the bots that may drive
pages **without asking now**, i.e. allowed for this session or Always Allow, and not stopped (ask next time). It
replaces the plugin's stored list for the person (see "Allowed bots" below). A site's tasks of bots not in the list
are left out of the commit; a site left with no task is not committed (`"refused": "not_allowed"`, or `"no_task"`).

`eval` is what the task's bot may run without asking, as the phone decided it (a trusted bot: Always Allow and not
stopped; or the origins the person allowed it). The plugin keeps it on the route's task and passes it to the service
in `/v1/committed` as `"eval": {"<bot>/<task>": {…}}`; the cloud runs `eval` only within it and answers anything else
`needs_person`. A task with no grant (a new task while the phone is away) always asks.

For each site, by compare-and-set: `phone` (this device) → `committed` (epoch+1, `hide_at`). The route's `tasks`
become exactly the committed tasks (a task's `handover` and `last_command_at` are kept when it was already there);
tasks of earlier moves that the commit does not name leave the route. The plugin answers each
`interrupted` command `app_backgrounded` with its phase, puts each `released` command (claimed by this device, not
started) back to `sent` and then `held`, and tells the service (`/v1/committed`). → `{"routes": [...]}` (200 even when
some sites were not committable: their route stays `phone` and is listed with `"refused": "<reason>"`).

### Allowed bots: `PUT /v2/cloud/allowed-bots`, `GET /v2/cloud/allowed-bots`

`PUT {"device_id", "bots": ["<bot user id>", …]}` → 200 `{"bots": [...]}` (the stored list, invalid ids dropped, at
most 64). The phone sends it **whenever the permission changes**: a bot allowed (once or Always Allow), Stop (ask
next time), a permission forgotten or reset. `GET` → `{"bots": [...]}`. 403 `cloud_not_allowed` when the feature is
not available to the person. KV `cloudallowed:<user>`, no expiry, replaced by every PUT and every commit.

The cloud adds **no prompt of its own** (discovery phase: no new friction). It only mirrors the phone's permission:

- A command of a bot **not** in the list, for a site whose route is `committed`, `moving` or `cloud`, or that would be
  away-committed, is answered at once with `ok: false, error: "needs_person"` ("the person has not allowed this bot
  to use their pages while their phone is away; ask them on their phone"). It is never held, never added to the
  route, never forwarded. The person sees nothing; the bot asks them in the chat.
- An away commit happens only for a bot in the list.
- When a bot leaves the list (a PUT or commit without it, or `POST /v2/cloud/stop`, which also removes it), its tasks
  leave every non-phone route: their held and cloud-bound commands answer `needs_person` (Stop: `stopped`), the
  service closes their pages (`/v1/stop`), and a committed route with no task left goes back to the phone.
- A route in `phone` state is not gated: the phone asks as today.

### `POST /v2/cloud/unfence`

`{"device_id", "sites": ["github.com"]}`: for each site still `committed` by this device → `phone` (epoch+1), held
commands published to the devices (ack window and deadline restart), the service told (`/v1/unfenced`). A site already
`moving`/`cloud` is answered in `{"routes"}` and the device must bring it back.

### `POST /v2/cloud/bringback`

`{"device_id", "site", "reason": "person|handover|task_end|idle"}` → 202 `{"route"}`; the plugin asks the service to
give the site back (`/v1/giveback`); the end comes as a `cloud_route` event with `state: phone` and `device` = this
device (and in `GET /v2/cloud/routes`). The phone then fetches the state from the service mailbox.

### `POST /v2/cloud/stop`

`{"bot", "task"}` (any of the person's devices): stops the task wherever it runs (the service closes the page and
checkpoints; held commands answer `stopped`; the task is removed from its route; a route with no task left goes
back to `phone` after the checkpoint).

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
- **`hide_at`** is the time the device committed the site. iOS commits at the hide. Android commits when its
  foreground run ends or its cap is reached, which is later. Either way the 10-second takeover minimum counts from
  `hide_at`, so on Android it counts from the commit, not from `onStop`.
- **The merge base.** For the per-key merge at take-back the device keeps, per page, the hashes of the values it
  last synced. It must keep them across a process death (the device's own storage, beside the page's record), or
  the merge has no base and the cloud's value wins every conflict.

## Service → plugin (`X-Relay-Cloud-Secret`)

| Route | Body | Answer |
| --- | --- | --- |
| `POST /v2/cloud/svc/route` | `{"user_id", "site", "from_epoch", "to": "moving|cloud|phone", "device", "tier", "reason", "failed"?: "<code>"}` | 200 `{"route"}` or 409 `{"route"}` (epoch moved). `moving`→`cloud` publishes nothing and forwards the held commands; `→phone` publishes held commands to `device` (or answers them `cloud_restarted`/`failed` reason when `failed`). |
| `POST /v2/cloud/svc/commands/{id}/ack` | `{"device": "cloud:<tier>", "epoch"}` | as `/v2/commands/{id}/ack` (`remaining_ms`, `cancel_requested`); 409 `routed_elsewhere` when the route of the command's site is not this tier at this epoch |
| `POST /v2/cloud/svc/commands/{id}/result` | the result object (as the phone's) | 204; refused like the ack |
| `GET /v2/cloud/svc/presence?user_id=` | | `{"online": bool, "last_seen": ms}`: a Mattermost WebSocket or a `/v2/presence` in the last 15 s |

## Plugin → service (`X-Relay-Cloud-Secret`)

| Route | Body | Meaning |
| --- | --- | --- |
| `POST /v1/committed` | `{"user_id", "site", "epoch", "device", "hide_at", "tier", "tasks", "eval": {...}?}` | a site is committed; take it over by need |
| `POST /v1/need` | `{"user_id", "site", "epoch"}` | a command is held for a committed site |
| `POST /v1/unfenced` | `{"user_id", "site", "epoch"}` | the phone kept it; drop the pending takeover |
| `POST /v1/commands` | `{"user_id", "site", "epoch", "command": <the WS command event object>}` | run it on the held page (ack + result through `/v2/cloud/svc/commands/...`) |
| `POST /v1/commands/{id}/cancel` | `{"user_id"}` | cancel a queued or running command |
| `POST /v1/giveback` | `{"user_id", "site", "epoch", "device", "reason"}` | finish the step, checkpoint, put the state in the mailbox, route → phone |
| `POST /v1/stop` | `{"user_id", "bot", "task"}` | close that task's page, checkpoint |
| `GET /v1/status?user_id=` | | `{"pages": [{"site", "bot", "task", "url", "title", "tier", "since"}]}` |

## Device ↔ service (ticket)

- `GET {service_url}/v1/devices/ws?ticket=…` (WebSocket, text frames, JSON):
  - device → service: `{"t": "hello", "device_id"}`; `{"t": "hb", "state": "active|inactive|background"}` every 1 s;
    `{"t": "sync", "site", "page": "<bot>/<task>", "seq", "base", "full", "d": <delta>}` with the prototype's delta
    format (`cookies_up` with `key`, `cookies_del`, `origins: {origin: {ls_set, ls_del, ss_set, ss_del,
    localStorage_full, sessionStorage_full, indexedDB, cacheStorage}}`, `url`, `pageState`, `hosts`, `history`,
    `phoneSignature`, `phoneProbe`, `viewport`);
  - service → device: `{"t": "synced", "site", "page", "seq"}`, `{"t": "need_full", "site", "page"}`,
    `{"t": "over_budget", "site", "page", "detail"}`.
- `GET {service_url}/v1/mailbox/{site}` → the final state bundle `{"site", "epoch", "url", "pages": [{"bot", "task",
  "url", "pageState"}], "cookies", "deleted", "origins", "hosts"}` (the prototype's export), 404 when none.
  `POST /v1/mailbox/{site}/ack {"epoch"}` deletes it.
- `GET {service_url}/v1/frames/{site}/{bot}/{task}` → the last frame (JPEG), for Watch and the swap overlay.

## Results (bot-visible additions)

- every result: `runs_on` (`phone` | `cloud`), `cloud_tier` when cloud;
- the first result after a move: `note` "The page moved to the cloud (or back to the phone) and was reopened at <url>;
  read it again before acting. The layout may differ.";
- new error codes: `needs_person` (eval needing the person, in the cloud; or a bot the person has not allowed, for a
  site the cloud holds: see "Allowed bots"), `cloud_full`, `app_backgrounded` (with `phase`), `cloud_restarted` (with
  `phase`), `routed_elsewhere` (internal).

## The cloud's address rule (service, both engines)

A cloud page loads only `http`/`https` addresses of public hosts. Other schemes (`file:`, …) and hosts that are, or
resolve to, loopback, private, link-local, shared (100.64/10), multicast or reserved addresses, and local names
(`localhost`, `*.localhost`, `*.internal`, `*.local`, `host.docker.internal`, the metadata names) are refused:
navigations, redirects, frames, popups, subresources and (Standard) WebSockets. Standard checks every request in a
Playwright `route` handler (the host resolved, cached 30 s); Reliable decides every navigation in `macwk_engine`'s
navigation policy (resolved) and blocks subresources and WebSockets to local names and literal non-public addresses
with a content rule list. A takeover opens only an `http(s)` URL of the hold's site (the synced `url`, else the
task's `url`); anything else is not opened. A refused page load is a failed navigation for the bot.

- `RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS` (both tiers; comma or space separated; `*.x` = x and its subdomains, otherwise
  the exact host; **empty by default**): the lab and test-bed hosts allowed although they resolve to loopback
  (development: `*.127.0.0.1.sslip.io *.127.0.0.1.nip.io *.localtest.me`, set by `run-local.sh`).
- The same list is the only place an unverifiable TLS certificate is accepted (Reliable: the server-trust challenge;
  Standard WebKit: `ignore_https_errors` only on a session of an allowlisted site, whose https requests are then
  limited to allowlisted hosts; Chromium keeps the SPKI pin).
- Not covered: a host whose DNS answer changes between the check and the engine's own lookup (rebinding). A hosted
  tier should also run without a network route to private ranges.

## Plugin decisions where the wire was silent (track P, plugin 0.16.0)

- **Epochs.** Every state or holder change moves the epoch by one (commit, unfence, `moving`, `cloud`, `phone`), so a
  takeover is `E → E+1 → E+2`; the service takes the new epoch from each `svc/route` answer. A change of the route's
  task list alone (a task joins, Stop, a close) keeps the epoch but still sends `cloud_route`. `svc/route` answers 409
  with `error: epoch_moved | bad_transition` and the current route. `committed → cloud` directly is allowed; `→ phone`
  without a valid `device` targets the device that committed.
- **Phone-state claims stay open to all the person's devices** (today's behaviour), rather than "only `device`": a
  route's device that is gone for good would otherwise lock the site's commands out. Commit refuses a site committed
  by another device (`refused: not_on_phone`), and `kept_on_phone` sites (`refused: kept_on_phone`).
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
  `failed` code itself (`cloud_full`, `refused`, `cloud_restarted`; `queued` for held and forwarded, `executing` for a
  claimed one), `interrupted` (`executing`: claimed by a tier whose route moved on without a failure), `stopped`
  (Stop), `no_browser` with `task_closed: closed` (`close {all}`). Hermes should treat `refused` and `interrupted`
  like `cloud_full` and `app_backgrounded`.
- **Standard before the gate.** Commands of a site Standard holds go to Reliable when it is configured (the wire
  table), and only `cloud:reliable` may ack them. Automatic resolves to Reliable until the gate passes.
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
