# Deploying the cloud browser (`relay-cloud-browser`)

The service of `docs/relay-cloud-handoff.md`: one process per tier, each with its own endpoint, configured in the
`org.relaychat.browser` plugin (System Console › Plugins › Relay Agent Browser). This note says how to run each tier;
the owner's production (chat.my-max.ru, both tiers on the Mac mini) is the last section.

## What the plugin needs

| Setting | Value |
| --- | --- |
| `CloudHandoffEnabled` | on |
| `CloudServiceSecret` | a random 32-byte hex string, the same as the services' secret file |
| `CloudStandardURL` / `CloudReliableURL` | each tier as the Mattermost server reaches it |
| `CloudPublicStandardURL` / `CloudPublicReliableURL` | each tier as phones reach it directly (`https://…`); **empty (recommended): phones go through the plugin** at `{SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/<tier>`, so the service needs no public address |
| `CloudAllowedUsers` / `CloudAutoOnUsers` | who may use it / who has it on by default |
| `CloudStandardRunsCommands` | on once the Standard tier passes the parity gate (`infra/relay-cloud-browser/parity/RESULTS.md`) |

The services need the plugin's address (`--plugin-url`, `RELAY_CLOUD_PLUGIN_URL`): they call the plugin's
`/v2/cloud/svc/…` routes with the secret.

## Standard tier: Linux (any host with Docker)

```sh
docker build -t relay-cloud-browser:0.1 -f infra/relay-cloud-browser/linux/Dockerfile infra/relay-cloud-browser
docker run -d --name relay-cloud-browser --restart unless-stopped \
  -p 127.0.0.1:8975:8975 \
  -e RELAY_CLOUD_PLUGIN_URL=https://chat.example.com \
  -e RELAY_CLOUD_SECRET_FILE=/run/secret -e RELAY_CLOUD_STATE=/state \
  -v /etc/relay-cloud-browser/secret:/run/secret:ro -v relay-cloud-state:/state \
  relay-cloud-browser:0.1
```

- **TLS in front.** Phones need `wss://` and `https://` (iOS App Transport Security; Android's cleartext rules). Put a
  reverse proxy in front of `127.0.0.1:8975` (Caddy, nginx) with a certificate. It must pass WebSocket upgrades on
  `/v1/devices/ws`, and allow uploads up to 32 MB and reads of at least 60 s.
- **State** (`/state`): checkpoints, the mailbox and the cloud jar, sealed at rest with a key derived from the secret.
  Keep it on a volume. On start, the service gives every checkpointed site back to its phone (`cloud_restarted`).
- **Sizing:** about 250 MB of memory per page (Playwright WebKit with a persistent profile per session; measured on
  arm64, `docs/results.md` in the prototype). The service caps itself at 24 pages and 6 per person.
- **No route to private networks (required).** A hosted Standard tier **must** run where its container cannot reach
  private, loopback, link-local or cloud-metadata addresses (`10/8`, `172.16/12`, `192.168/16`, `100.64/10`,
  `127/8`, `169.254/16`, `fc00::/7`, `fe80::/10`): for example a Docker network whose egress is filtered to the
  public internet, or a host firewall rule. The service's own address rule (`service/netpolicy.py`) refuses those
  destinations, including at every redirect hop, but it checks a name before the browser resolves it again, so only
  the network can rule out a name that changes its answer (DNS rebinding). Development on the Mac is the exception
  (the lab and the beds are on loopback, `RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS`).
- **The IP:** a datacenter address. Sites that bind sessions to an IP, or score IP reputation, refuse the cloud. The
  signed-in check catches that, and the page stays on the phone.
- **Development on the Mac** (`infra/relay-cloud-browser/run-local.sh standard`): the same container under OrbStack, with
  `RELAY_CLOUD_DEV_FORWARDS=1` forwarding the dev Mattermost, the lab and the Docker beds into it.
- **Where cloud pages may go** (both tiers): only public http(s) hosts. Other schemes (`file:`, `about:` other than
  blank, …), loopback, private and link-local addresses, `host.docker.internal` and metadata addresses are blocked at
  the engine, for the takeover page and for every navigation and request a page makes (`service/netpolicy.py`; the Mac
  helper has the same rule in its navigation policy). Test hosts that resolve to loopback are let through only when
  named in `RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS` (space or comma separated, `*.suffix` for a domain and its subdomains);
  the same list is the only place an unverifiable certificate is accepted (the lab's self-signed one). Production
  leaves it **empty**. `run-local.sh` sets `*.127.0.0.1.sslip.io *.127.0.0.1.nip.io *.localtest.me` for both tiers;
  a container started any other way must pass it, or the lab and the Docker beds are blocked. A hosted Standard tier
  should also run without a network route to private ranges (the address check cannot see DNS rebinding).

## Reliable tier: macOS (this Mac)

- A logged-in GUI session (a LaunchAgent, not a LaunchDaemon). WebKit needs a window server; after a FileVault
  reboot the tier is offline until someone logs in.
- **The engine:** `infra/relay-cloud-browser/macwk/build.sh` builds `macwk_engine`. It links the app's own agent driver
  (`submodules/RelayAgentBrowser`) and runs each page in a borderless window ordered to the back. It turns off
  WebKit's hidden-page timer throttling and process suppression, and sets the inactive scheduling policy, so pages
  run at full rate with the screen locked.
- **The service:** `relay_cloud.py --tier reliable --engine macwk --port 8976 --secret-file … --state-dir …`. For
  development, `run-local.sh reliable` runs it in `tmux -L cloud-handoff`. For a standing setup, use a LaunchAgent
  with `KeepAlive`. Either way it needs the same TLS proxy as above for phones off this Mac.
- While it holds any page the engine holds a power assertion (no idle system sleep), released when the last page closes.

## Checks

- `GET /health` on each tier: `{"ok", "tier", "engine", "pages", "holds"}`.
- `GET /v1/status?user_id=…` with the secret: the person's pages and holds, and recent events (names, counts and
  timings only).
- `infra/relay-cloud-browser/tests/test_service.py --engine macwk|webkit` runs the service end to end against a fake
  plugin.

## Production on the Mac mini (chat.my-max.ru)

For the owner's own testing: one person (`misha`) uses it. Both tiers run on the Mac mini; nothing on the mini is
exposed to the internet.

```
 phone ──https/wss──▶ nginx ─▶ Mattermost 127.0.0.1:8065 ─▶ plugin /v2/cloud/device/<tier>/v1/… (ticket checked)
                                                              │ http://127.0.0.1:18975 | :18976 (host loopback)
                                          reverse SSH tunnel ◀┘ (the mini dials out: dev.relaychat.cloud-tunnel)
 Mac mini: Standard container 127.0.0.1:8975 · Reliable helper 127.0.0.1:8976
           └── both call the plugin back over public HTTPS: https://chat.my-max.ru/plugins/…/v2/cloud/svc/… (secret)
```

- **Phones only talk to chat.my-max.ru.** The plugin proxies exactly four device routes (the socket, the mailbox, its
  ack, the frames; `infra/relay-browser/server/cloud_proxy.go`) after checking the ticket; a ticket from
  `POST /v2/cloud/ticket` names `service_url = https://chat.my-max.ru/plugins/org.relaychat.browser/v2/cloud/device/<tier>`.
  No client change is needed: iOS (`CloudWire.swift`, `socketURL`/`serviceURL(path:)`) and Android
  (`CloudWire.Ticket.secureBase`) append `/v1/…` to a `service_url` with a path, and map https to wss.
- **The service reaches the plugin over public HTTPS, not through the tunnel.** Chosen over an `-L` forward because:
  the Standard container then needs no route to the Mac at all (its firewall stays "public internet only"); a give-back
  or a restart's route change still reaches the plugin while the tunnel is down (the service keeps its checkpoints
  until the plugin answers); and the `/v2/cloud/svc/…` routes are secret-gated (constant-time) and already public on
  every Mattermost host.

### The pieces (all in `infra/relay-cloud-browser/`)

| Piece | What |
| --- | --- |
| `run-prod.sh start\|stop [standard\|reliable\|all]`, `run-prod.sh status` | builds and runs both tiers; status = both `/health`s and the tunnel's LaunchAgent |
| Standard | container `relay-cloud-browser-prod` (image `relay-cloud-browser:prod`), `-p 127.0.0.1:8975:8975` only, `--restart unless-stopped`, `--cap-add NET_ADMIN` for the firewall only (dropped before the service starts), volume `relay-cloud-prod-state` |
| Reliable | the Mac helper on `127.0.0.1:8976`, in `tmux -L cloud-prod` (a loop restarts it), log `~/relay-builds/cloudhandoff-prod/logs/reliable.log`, state `~/relay-builds/cloudhandoff-prod/state-reliable` |
| Secret | `~/.config/relay-cloud-browser/prod-secret` (created by `run-prod.sh`, mode 600); the same value goes into the plugin's `CloudServiceSecret`. Never print it; copy it with `pbcopy < ~/.config/relay-cloud-browser/prod-secret` |
| `prod/tunnel.sh` + `prod/dev.relaychat.cloud-tunnel.plist` | `ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o BatchMode=yes -R 127.0.0.1:18975:127.0.0.1:8975 -R 127.0.0.1:18976:127.0.0.1:8976 ubuntu@89.232.177.236` (key `~/.ssh/relay_chat_my_max`); LaunchAgent with `KeepAlive`, `ThrottleInterval 20`, log `~/relay-builds/cloudhandoff-prod/logs/tunnel.log` |
| `prod/install-tunnel.sh` | writes the LaunchAgent with this checkout's paths; does not load it |
| `prod/check-device-proxy.py` | the end-to-end check through the plugin (ticket → socket sync → mailbox → a bad ticket) |

No lab hosts (`RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS` empty), no dev forwards. The dev tiers (`run-local.sh`) use the same
ports: stop them before `run-prod.sh start` (it refuses a taken port), or set `RELAY_CLOUD_PROD_STANDARD_PORT` /
`RELAY_CLOUD_PROD_RELIABLE_PORT` (and the tunnel's `-R` targets follow the same variables).

### The stale listener

The host's sshd has `ClientAliveInterval 0`: when the mini's side of a tunnel dies (sleep, a network change), the
host never notices, and the old session keeps `127.0.0.1:18975`/`18976` bound; with `ExitOnForwardFailure` every new
tunnel would exit at once. **Client side (in place):** `prod/tunnel.sh` first runs a short remote command that frees
those two ports when (and only when) the process holding them is an `sshd`/`sshd-session` of the same account (`ss -p`
lists only the account's own processes, so it can only be an old tunnel), then starts the tunnel; launchd retries
every 20 s. `ServerAliveInterval 15` / `CountMax 3` make the mini's ssh exit within ~45 s of a dead link. **Server
side (recommended at release, needs the owner):** in `/etc/ssh/sshd_config`, `ClientAliveInterval 30` and
`ClientAliveCountMax 3`, then `sudo systemctl reload ssh`: the host then drops a dead session within ~90 s by itself.

### Isolation

- **Standard (verified 2026-12-07, image built from this tree, container `relay-cloud-prodtest`):** with
  `RELAY_CLOUD_EGRESS_FIREWALL=1` the entrypoint (`linux/entrypoint.sh`) applies iptables/ip6tables rules in the
  container's own network namespace, then runs the service as user `relay` with no capabilities at all (`setpriv`:
  empty bounding set, no new privileges), so nothing in the container can change them; a rule that fails stops the
  container. Refused: 0/8, 10/8, 100.64/10 (tailnet), 127/8 (except the container's own loopback), 169.254/16
  (metadata), 172.16/12, 192.168/16, the test and reserved ranges, multicast; IPv6 ULA (fc00::/7, the tailnet's
  fd7a:115c:a1e0::/48), link-local, mapped and NAT64. Allowed: DNS to the container's resolver, the replies to the host's
  connections to the service, and the public internet. Measured from inside as `relay`: 192.168.0.1:80,
  192.168.0.50:22 (the mini's LAN), 10.0.4.21:22, 100.123.168.127:22 (the mini's tailnet), host.docker.internal:22
  and :8065, 0.250.250.254:8065 (OrbStack's host), 169.254.169.254:80 → "No route to host";
  [fd7a:115c:a1e0::1]:22 → unreachable; https://example.com → 200; a cloud page opens https://example.com and is
  refused http://192.168.0.1/; `iptables -F` as `relay` → permission denied; the rules are back after
  `docker restart`. The service's own port on the container's loopback stays reachable (the service's address rule
  refuses loopback for pages).
- **Reliable is not network-isolated.** The helper is a native WKWebView in the owner's login session: its pages can
  reach whatever the mini reaches (the LAN, the tailnet, localhost services) except what the service's address rule
  and the helper's navigation policy refuse (`service/netpolicy.py`; a subresource whose public name resolves to a
  private address is not caught, nor DNS rebinding). Acceptable for the owner's own testing; for anyone else, use
  Standard only.

### When the mini is offline

The plugin checks the tier's `/health` (2 s, cached 15 s) before it hands out a ticket and before a commit, and the
settings say `reachable: false`: `POST /v2/cloud/ticket` answers 503 `cloud_unavailable`, a commit refuses each site
with `"refused": "cloud_unavailable"` (the pages stay on the phone, nothing is held), no away or missed-ack commit
happens, and the device's routes stay `phone`. A device route through the proxy answers 502 `cloud_unavailable`. A
site already in the cloud when the mini drops comes back by the plugin's own limits (`moving` > 30 s) or when the
service returns (its checkpoints go back to the phone, `cloud_restarted`). Covered by `TestCloudServiceURLAndUnreachable`.

### Production plugin configuration

| Key (`PluginSettings.Plugins["org.relaychat.browser"]`) | Value |
| --- | --- |
| `cloudhandoffenabled` | `true` (`/v2/config` then lists the feature `cloud_handoff`) |
| `cloudservicesecret` | the contents of `~/.config/relay-cloud-browser/prod-secret` on the mini (System Console, never in a chat or a file in the repo) |
| `cloudstandardurl` | `http://127.0.0.1:18975` |
| `cloudreliableurl` | `http://127.0.0.1:18976` |
| `cloudpublicstandardurl`, `cloudpublicreliableurl` | empty (phones go through the plugin) |
| `cloudallowedusers` | `misha` |
| `cloudautoonusers` | empty (the per-person setting stays off until misha turns it on in Relay) |
| `cloudstandardrunscommands` | `true` |

### Release steps

1. **Back up** the plugin's configuration on the host (`mmctl config get PluginSettings.Plugins.org.relaychat.browser
   > ~/relay-browser-config-$(date +%F).json`, or a copy of `config.json`/the database config).
2. **Install the plugin** build with the device proxy (version check: `GET /plugins/org.relaychat.browser/v2/config`).
3. **On the mini:** stop the dev tiers (`docker stop relay-cloud-browser`; the tmux `cloud-handoff` window
   `reliable`), then `infra/relay-cloud-browser/run-prod.sh start` and `run-prod.sh status` (both `up`).
4. **The tunnel:** `infra/relay-cloud-browser/prod/install-tunnel.sh`, then
   `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.relaychat.cloud-tunnel.plist`; `run-prod.sh status`
   shows it running, `tail ~/relay-builds/cloudhandoff-prod/logs/tunnel.log` shows "up". On the host:
   `curl -s http://127.0.0.1:18975/health` and `:18976/health` answer.
5. **(Recommended) sshd:** `ClientAliveInterval 30`, `ClientAliveCountMax 3`, `systemctl reload ssh` (see above).
6. **Configure the plugin** with the table above (System Console › Plugins › Relay Agent Browser).
7. **Verify:** `MM_URL=https://chat.my-max.ru MM_TOKEN=<misha's personal access token> python3
   infra/relay-cloud-browser/prod/check-device-proxy.py` → ticket 200 with the plugin path, socket "synced", mailbox
   404, bad ticket 401; in Relay (misha) Settings › Cloud browser on; a bot task, hide Relay, the cloud continues
   (`runs_on: cloud`), open Relay, Bring back.
8. **Rollback:** set `cloudhandoffenabled` to `false` (every committed site is un-fenced, every cloud site given back;
   devices stop offering it), `launchctl bootout gui/$(id -u)/dev.relaychat.cloud-tunnel`, `run-prod.sh stop`; restore
   the backed-up plugin configuration if needed, and reinstall the previous plugin build.

