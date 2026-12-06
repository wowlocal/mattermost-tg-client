# Deploying the cloud browser (`relay-cloud-browser`)

The service of `docs/relay-cloud-handoff.md`: one process per tier, each with its own endpoint, configured in the
`org.relaychat.browser` plugin (System Console › Plugins › Relay Agent Browser). Production hosting is not decided;
this note says how to run each tier.

## What the plugin needs

| Setting | Value |
| --- | --- |
| `CloudHandoffEnabled` | on |
| `CloudServiceSecret` | a random 32-byte hex string, the same as the services' secret file |
| `CloudStandardURL` / `CloudReliableURL` | each tier as the Mattermost server reaches it |
| `CloudPublicStandardURL` / `CloudPublicReliableURL` | each tier as phones reach it (`https://…`; empty = the same) |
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
