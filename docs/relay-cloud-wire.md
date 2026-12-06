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
 "sites": [{"site", "tasks": [{"bot", "task", "title", "url"}]}],
 "interrupted": [{"id", "phase": "executing|delivering"}],
 "released": ["<command id>", …]}
```

For each site, by compare-and-set: `phone` (this device) → `committed` (epoch+1, `hide_at`). The plugin answers each
`interrupted` command `app_backgrounded` with its phase, puts each `released` command (claimed by this device, not
started) back to `sent` and then `held`, and tells the service (`/v1/committed`). → `{"routes": [...]}` (200 even when
some sites were not committable: their route stays `phone` and is listed with `"refused": "<reason>"`).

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
- new error codes: `needs_person` (eval needing the person, in the cloud), `cloud_full`, `app_backgrounded` (with
  `phase`), `cloud_restarted` (with `phase`), `routed_elsewhere` (internal).
