# Deploying the cloud browser (`relay-cloud-browser`)

The `org.relaychat.browser` plugin controls routing. Configure it under System Console › Plugins › Relay Agent
Browser. Start with **Standard on Linux** for production. See `docs/relay-cloud-first.md` for the device contract.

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

## Standard on Linux

The production browser is Playwright WebKit inside a Linux container. The host needs Docker Engine and Compose.
The image includes WebKit. It runs without a graphical login, Xcode or a native macOS helper. Provision the service
key separately. Only its path belongs in the environment. Configure a private route from Mattermost to the
host's loopback port and allow the worker to call the Mattermost origin over public HTTPS.

```sh
cd infra/relay-cloud-browser
export RELAY_STANDARD_IMAGE="relay-cloud-browser:$(git rev-parse --short=12 HEAD)"
export RELAY_CLOUD_PLUGIN_URL=https://chat.example.com
export RELAY_STANDARD_SECRET_PATH=/etc/relay-cloud-browser/secret
export RELAY_STANDARD_VOLUME=relay-cloud-prod-state
docker build -t "$RELAY_STANDARD_IMAGE" -f linux/Dockerfile .
docker volume create "$RELAY_STANDARD_VOLUME"
docker compose -f linux/compose.yaml config -q
docker compose -f linux/compose.yaml up -d --wait --wait-timeout 90
curl -fsS http://127.0.0.1:8975/health
```

The port binds to the host loopback only. The entrypoint installs outbound filtering, disables lab forwards and
drops process capabilities. The 8 GiB container limit, 1 GiB shared memory and process cap bound resource use.
Allow headroom for the kernel and page cache. Size against representative sites before raising capacity.

### Routing and rollout

- For Standard only, set `CloudStandardURL` to the private endpoint. Leave `CloudReliableURL` and both
  `CloudPublic*URL` entries empty. Existing Reliable preferences resolve to Standard. Check the actual
  `resolved_tier` and `reachable` via `/v2/cloud/settings`.
- On the production rollout of 2026-12-23, `CloudHandoffEnabled` and `CloudStandardRunsCommands` are true.
  `CloudOffByDefault` and `CloudPhoneFirst` are false. An **empty allowlist admits all accounts**.
  The user can disable cloud execution or keep selected sites on the phone. A compatible client must report
  `cloud_first`. Bot permissions and per-site leases still apply.
- Check both tiers for active pages, pending work, checkpoints and unclaimed mail before retiring an endpoint.
  Preserve the service key and state volume. When both tiers share the same key and storage format, a stopped
  service can import missing sealed jars. Do not overwrite colliding state or merge unrelated tenants.
- A release must have a verified previous image and recovery volume. Drain active work first. Stop the old
  writer, start the verified image with the same volume, then verify both directions through the plugin.
  If a release fails, restore routing and the previous writer after stopping the replacement. Avoid reverting a
  volume after new activity, as that can resurrect rotated credentials or a signed-out session.
- The production ingress currently reaches a Linux container on the mini. Mojo is the independent Linux
  build and load-test host. This deployment has one active writer. The old two-tier setup below is historical.

### Admission, testing and scaling

`/health` includes the live page count, occupied slots and capacity. Admission counts a complete batch before
its first network wait, extra tabs during creation, and pages that are still exporting or closing. The service
accepts up to 24 pages, with at most six per person. A refused start goes back to the phone with `cloud_full`.
Health stays available during saturation so that existing pages can finish and return. Use
`tests/test_capacity_webkit.py` inside a disposable Linux test container. It uses a loopback fixture, synthetic
users and the real browser to exercise the limit, separate session stores and simultaneous give-backs.

A route owner holds browser processes, in-memory shadows, device WebSockets and durable state. An ordinary
round-robin load balancer would split them. Before adding writers, pin each user to one worker for **all**
plugin and device calls. Drain or fence the old owner before reassignment and attach that user's state.
A replacement can restore a checkpoint. A running document and its JavaScript heap cannot migrate.
Verify a worker loss, a socket reconnect and an explicit phone takeover on both mobile platforms. Check actions
at the test site to detect duplicate submissions. Never retry a command with an unknown outcome automatically.

### Network and state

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

## Historical two-tier deployment on the Mac mini (chat.my-max.ru)

The original pilot was restricted to the owner. Retain the following instructions for understanding the old
tunnel and rollback. For new traffic use the Linux Standard configuration above. Keep native Reliable private.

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
| `run-prod.sh start\|stop [standard\|reliable\|all]`, `run-prod.sh status` | builds and runs both tiers; status = both `/health`s, the two LaunchAgents, the tunnel log's last lines |
| Standard | container `relay-cloud-browser-prod` (image `relay-cloud-browser:prod`), `-p 127.0.0.1:8975:8975` only, `--restart unless-stopped`, IPv6 off (`--sysctl net.ipv6.conf.all.disable_ipv6=1`), `--cap-add NET_ADMIN` for the firewall only (dropped before the service starts), volume `relay-cloud-prod-state` |
| Reliable | `prod/reliable.sh` on `127.0.0.1:8976`: the LaunchAgent `dev.relaychat.cloud-reliable` (`KeepAlive`, survives a reboot) or, before it is loaded, `tmux -L cloud-prod`; log `~/relay-builds/cloudhandoff-prod/logs/reliable.log`, state `…/state-reliable` |
| Secret | `~/.config/relay-cloud-browser/prod-secret` (created by `run-prod.sh`, mode 600); the same value goes into the plugin's `CloudServiceSecret`. Never print it; copy it with `pbcopy < ~/.config/relay-cloud-browser/prod-secret` |
| `prod/tunnel.sh` + LaunchAgent `dev.relaychat.cloud-tunnel` | `ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o BatchMode=yes -o StrictHostKeyChecking=yes -R 127.0.0.1:18975:127.0.0.1:8975 -R 127.0.0.1:18976:127.0.0.1:8976 relaytunnel@89.232.177.236` with the key `~/.ssh/relay_tunnel` (both settable: `RELAY_TUNNEL_ACCOUNT`, `RELAY_TUNNEL_HOST`, `RELAY_TUNNEL_KEY`); `KeepAlive`, `ThrottleInterval 20`; log `…/logs/tunnel.log`, kept under ~1 MB |
| `prod/install-agents.sh` | writes both LaunchAgents with this checkout's paths; does not load them |
| `prod/check-device-proxy.py` | the end-to-end check through the plugin (ticket → socket sync → mailbox → a bad ticket) |

No lab hosts (`RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS` empty), no dev forwards. The dev tiers (`run-local.sh`) use the same
ports: stop them before `run-prod.sh start` (it refuses a taken port), or set `RELAY_CLOUD_PROD_STANDARD_PORT` /
`RELAY_CLOUD_PROD_RELIABLE_PORT` (the tunnel's `-R` targets follow the same variables).

**Reboot.** The mini must not sleep (System Settings › Energy: prevent automatic sleeping; or `sudo pmset -a sleep 0`)
and must log the owner in after a restart (automatic login, or someone logs in): both LaunchAgents live in the GUI
login's domain (WebKit needs the window server). OrbStack must start at login (OrbStack › Settings › Start at login);
the Standard container then comes back by itself (`--restart unless-stopped`).

### Optional backup for the reverse tunnel

The existing launcher tries a direct SSH connection first. If the route fails, it can connect through a
loopback TCP forward to the **same SSH server**. Both routes use the dedicated tunnel identity, strict
host key verification and the same two loopback listeners. The fallback sets HostKeyAlias to the primary
host. Keep the primary host key pinned. The forward carries the encrypted SSH stream.

To opt in, set RELAY_TUNNEL_FALLBACK_PORT or put a single decimal port (1024–65535) in
`$RELAY_CLOUD_PROD_DIR/tunnel-fallback.port`. Use a private file owned by the service user. The launcher
uses an existing forward. It does not create one. Leave both settings absent for direct-only operation.
When both routes fail, the service supervisor retries the primary. To disable the fallback, remove the
port setting. The script reads the file at launch and checks it again before using a configured backup.
Set a new fallback before launch. A healthy connection stays up. Before a planned switchover, check active
tabs and device waits. Afterwards check the private health endpoint from the plugin host and the
authenticated WebSocket path from a client.

The standalone Standard worker can use the same launcher with `--standard-only` under its
existing tunnel service. Supply `RELAY_CLOUD_PROD_DIR`, `RELAY_TUNNEL_REMOTE_STANDARD`,
`RELAY_TUNNEL_KEY` and `RELAY_TUNNEL_KNOWN_HOSTS` from that worker's deployment. It binds
only the assigned Standard listener, disables agent identities and SSH configuration overrides,
and uses its pinned Ed25519 host key on both paths. A missing or invalid fallback port keeps the
direct route. No service identity or browser data needs to be copied to the forwarding host.

On the Standard Compose deployment, `RELAY_STANDARD_DNS_PRIMARY` and
`RELAY_STANDARD_DNS_SECONDARY` select the container's resolvers. The defaults are 8.8.8.8 and
1.1.1.1. Choose resolvers approved for the deployment. Docker's health check verifies that the
worker can resolve the configured Mattermost host as well as answering locally. After host or VM
updates, verify HTTPS from the worker to Mattermost and the reverse path from the plugin to
the worker. An inbound health check alone cannot tell whether callbacks work.

### The tunnel's account and the stale listener

The tunnel runs unattended, in the same login as the Reliable helper (which is not network-isolated), so its key must
not be an admin key. **Release step (needs the owner's go):** on the mini `ssh-keygen -t ed25519 -N "" -f
~/.ssh/relay_tunnel -C relay-tunnel@mini`; on the host

```sh
sudo adduser --system --group --shell /usr/sbin/nologin --home /home/relaytunnel relaytunnel
sudo install -d -o relaytunnel -g relaytunnel -m 700 /home/relaytunnel/.ssh
echo 'restrict,port-forwarding,permitlisten="127.0.0.1:18975",permitlisten="127.0.0.1:18976" ssh-ed25519 AAAA… relay-tunnel@mini' \
  | sudo install -o relaytunnel -g relaytunnel -m 600 /dev/stdin /home/relaytunnel/.ssh/authorized_keys
```

(`restrict` turns off the shell, the pty and every forward but these two listeners; the account has no password and
no sudo. If `sshd_config` has `AllowUsers`/`AllowGroups`, add `relaytunnel` there.)

The host's sshd has `ClientAliveInterval 0`: when the mini's side of a tunnel dies (sleep, a network change), the
host never notices, and the old session keeps `127.0.0.1:18975`/`18976` bound; `ExitOnForwardFailure` then makes
every new tunnel exit at once. **Required release step:** in `/etc/ssh/sshd_config` (or a file in
`/etc/ssh/sshd_config.d/`) set `ClientAliveInterval 30` and `ClientAliveCountMax 3`, check with `sudo sshd -t`, then
`sudo systemctl reload ssh`: the host drops a dead session within ~90 s, and launchd's retries (every 20 s) bring the
tunnel back. On the mini's side `ServerAliveInterval 15` / `CountMax 3` end a dead ssh within ~45 s.

**Fallback (not recommended):** `RELAY_TUNNEL_ACCOUNT=ubuntu RELAY_TUNNEL_KEY=~/.ssh/relay_chat_my_max` in the
LaunchAgent's environment. The risk: that key logs in as `ubuntu`, which has sudo on the host; anything that runs as
the owner on the mini (the Reliable helper's WebKit included, if it were ever exploited) could use it unattended.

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
  [fd7a:115c:a1e0::1]:22 → unreachable (and since then IPv6 is off in the container and every IPv6 destination but
  loopback, replies and DNS is refused; ip6tables unusable while the namespace has an IPv6 address stops the
  container); https://example.com → 200; a cloud page opens https://example.com and is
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
| `cloudallowedusers` | `misha` (never leave it empty: an empty list allows every person on the server) |
| `cloudautoonusers` | empty (the per-person setting stays off until misha turns it on in Relay) |
| `cloudstandardrunscommands` | `true` |

### Release steps

**Prerequisites:** the host's key in the mini's `~/.ssh/known_hosts` (`ssh-keyscan 89.232.177.236`, its fingerprint
checked against `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the host, since the tunnel uses
`StrictHostKeyChecking=yes`); a personal access token of `misha` for the verification step (System Console ›
Integrations › Bot accounts / personal access tokens, revoked after).

1. **Back up** the plugin's configuration and bundle on the host. The configuration contains the service secret:
   ```sh
   umask 077
   mmctl config get PluginSettings.Plugins.org.relaychat.browser > ~/relay-browser-config-$(date +%F).json
   sudo tar -czf ~/relay-browser-plugin-$(date +%F).tgz -C /opt/mattermost/plugins org.relaychat.browser
   sudo chown "$USER" ~/relay-browser-plugin-*.tgz && chmod 600 ~/relay-browser-*
   ```
2. **Install the plugin** build with the device proxy (version check: `GET /plugins/org.relaychat.browser/v2/config`).
3. **On the mini:** stop the dev tiers (`docker stop relay-cloud-browser`; `tmux -L cloud-handoff kill-window -t
   cloud-handoff:reliable`), then `infra/relay-cloud-browser/run-prod.sh start` (it creates the secret on first run) and
   `run-prod.sh status` (both `up`).
4. **The agents:** run them from a pinned copy, not a working checkout (a branch switch there would change production):
   `git archive <commit> infra/relay-cloud-browser | tar -x -C ~/relay-builds/cloudhandoff-prod/app` (deployed
   2026-12-07 from `bc56340a1b`; `app/COMMIT` names it), then that copy's `prod/install-agents.sh`, then `launchctl bootstrap gui/$(id -u)
   ~/Library/LaunchAgents/dev.relaychat.cloud-reliable.plist` (after `run-prod.sh stop reliable`, so the tmux copy is
   gone) and, once the `relaytunnel` account exists (above), `launchctl bootstrap gui/$(id -u)
   ~/Library/LaunchAgents/dev.relaychat.cloud-tunnel.plist`. `run-prod.sh status` shows both running; on the host
   `curl -s http://127.0.0.1:18975/health` and `:18976/health` answer.
5. **sshd** (required): `ClientAliveInterval 30`, `ClientAliveCountMax 3`, `sshd -t`, `systemctl reload ssh`.
6. **Configure the plugin** with the table above (System Console › Plugins › Relay Agent Browser).
7. **(Optional) nginx logs:** the socket's URL carries the ticket (`?ticket=`, valid 10 minutes). To keep it out of
   the access log, give `location ^~ /plugins/org.relaychat.browser/v2/cloud/device/` a `log_format` without `$args`
   (or `access_log off`), with the same `proxy_pass` and upgrade headers as `location /`.
8. **Verify:** `MM_URL=https://chat.my-max.ru MM_TOKEN=<misha's token> python3
   infra/relay-cloud-browser/prod/check-device-proxy.py` → ticket 200 with the plugin path, socket "synced", mailbox
   404, bad ticket 401; in Relay (misha) Settings › Cloud browser on; a bot task, hide Relay, the cloud continues
   (`runs_on: cloud`), open Relay, Bring back.
   The Reliable helper uses the Python venv `RELAY_CLOUD_VENV` (default `~/Developer/relay-cloud-handoff/server/.venv`).
9. **Rollback:** set `cloudhandoffenabled` to `false` (every committed site is un-fenced, every cloud site given back;
   devices stop offering it); `launchctl bootout gui/$(id -u)/dev.relaychat.cloud-tunnel` and
   `…/dev.relaychat.cloud-reliable`; `run-prod.sh stop`; restore the configuration
   (`mmctl config patch` with the backup) and, if needed, the previous plugin bundle (`mmctl plugin add` of the
   backed-up directory repacked, or untar it into `/opt/mattermost/plugins` and restart the plugin).
