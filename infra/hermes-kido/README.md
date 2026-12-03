# Hermes execution guests on Kido

One macOS Hermes gateway serves four test profiles. Hermes runs the model, stores sessions, and manages the shared Codex login on the Mac. The `kido_execution` terminal provider runs shell commands, file operations, and Python in each profile's own KidoDarwin microVM. Each guest has a persistent `/workspace`, 512 MiB of configured memory, one vCPU, and its own Kido network. No Mac directories are mounted in the guests.

| Hermes profile | Kido guest | Local API base |
|---|---|---|
| `kido1` | `hermes-kido-1` | `http://127.0.0.1:18701/p/kido1/v1` |
| `kido2` | `hermes-kido-2` | `http://127.0.0.1:18701/p/kido2/v1` |
| `kido3` | `hermes-kido-3` | `http://127.0.0.1:18701/p/kido3/v1` |
| `kido4` | `hermes-kido-4` | `http://127.0.0.1:18701/p/kido4/v1` |

Use `hermes -p kido1 chat` for interactive work. API clients use the selected profile's `API_SERVER_KEY` from `~/.hermes/profiles/<profile>/.env`. Keep those files and the host's OAuth store private. The gateway rejects a bearer token presented on a different profile route.

## Host configuration

The reference setup uses Kido 0.6.0 on Apple Silicon and a Hermes installation with multi-profile routing and in-process terminal providers. Put the Kido distribution at `~/.local/share/hermes-kido/kido-0.6.0` and use `~/.local/share/hermes-kido/state` as `KIDO_HOME`. Initialize that state directory with `kido setup`. [Kido release](https://github.com/kido-sh/kido/releases/tag/v0.6.0) · [Hermes terminal providers](https://hermes-agent.nousresearch.com/docs/developer-guide/terminal-environment-plugin)

Copy [provider](provider/) to `~/.config/hermes-kido/provider`. Create each profile from the default profile with `--no-credentials --no-skills --no-alias`, then install [profile.yaml](profile.yaml) as its `config.yaml`. Link each profile's `plugins/kido_execution` to the shared provider directory. The named profiles can use the default profile's existing Codex login through Hermes's shared authentication store. [Hermes profiles](https://hermes-agent.nousresearch.com/docs/user-guide/profiles)

Enable `gateway.multiplex_profiles` on the default gateway. Set the following in the default profile's private `.env`, preserving its existing settings.

```dotenv
API_SERVER_ENABLED=true
API_SERVER_HOST=127.0.0.1
API_SERVER_PORT=18701
API_SERVER_KEY=<generate-a-unique-token>
```

In each named profile's private `.env`, enable the API and set a different `API_SERVER_KEY`. The default gateway owns the listener and routes by profile prefix. Generate each token locally with `openssl rand -hex 32`. Restart the default gateway with `hermes -p default gateway restart` after existing work drains. [Hermes API authentication](https://hermes-agent.nousresearch.com/docs/user-guide/features/api-server#authentication)

## Guest configuration

Prepare the first guest from the Kido Darwin image. The example uses a shell variable for the pinned Kido executable.

```sh
export KIDO_HOME="$HOME/.local/share/hermes-kido/state"
kido="$HOME/.local/share/hermes-kido/kido-0.6.0/bin/kido"
"$kido" network create hermes-kido-1
"$kido" run -d --name hermes-kido-1 --network hermes-kido-1 \
  --cpus 1 --memory 512m --restart unless-stopped --pull never \
  darwin /bin/sh -c 'mkdir -p /workspace; while :; do /bin/sleep 3600; done'
```

Copy the toolchain into the first guest's disk with `kido cp`. The reference guest uses these files.

| Guest path | Contents |
|---|---|
| `/opt/hermes-toolchain/python` | Portable Darwin arm64 CPython 3.14.9 from the host's Hermes tool store |
| `/opt/hermes-toolchain/run-command.py` | [Guest command runner](guest-command.py), which enforces deadlines inside the guest |
| `/usr/local/bin/bash` | Homebrew Bash 5.3.20 for Darwin arm64 |
| `/usr/local/bin/rg` | Homebrew ripgrep 15.2.0 for Darwin arm64 |
| `/usr/local/bin/base64` | [Python base64 helper](base64) |
| `/usr/local/bin/python3` and `/usr/local/bin/python` | Links to `/opt/hermes-toolchain/python/bin/python3` |

For the Homebrew executables, use `otool -L` to identify their linked Homebrew libraries and copy those libraries to the same absolute paths in the guest. The reference build uses readline, history, ncursesw, intl, and pcre2. Set `export PATH=/usr/local/bin:$PATH` at the end of the guest's `/etc/profile` so login shells find the toolchain.

With the first guest stopped, commit its disk before placing any test files in the workspace. Start it again, then create the other three guests from that image. Create network `hermes-kido-N` for each corresponding guest and use the same resource and restart options.

```sh
"$kido" stop -t 5 hermes-kido-1
"$kido" commit hermes-kido-1 hermes-kido-tools:local
"$kido" start hermes-kido-1
for n in 2 3 4; do
  "$kido" network create "hermes-kido-$n"
  "$kido" run -d --name "hermes-kido-$n" --network "hermes-kido-$n" \
    --cpus 1 --memory 512m --restart unless-stopped --pull never \
    hermes-kido-tools:local /bin/sh -c 'mkdir -p /workspace; while :; do /bin/sleep 3600; done'
done
```

Install [start-guests](start-guests) at `~/.config/hermes-kido/start-guests` and the [LaunchAgent](local.hermes-kido.guests.plist) in `~/Library/LaunchAgents`. Load it from the Mac login session.

```sh
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.hermes-kido.guests.plist"
```

## Verification

Use `kido ps` to confirm that all four guests are running. For each profile, append `/models` to its base URL and authenticate with its local API key. A live test turn can run `uname -sm` and write and read a file in `/workspace`. Restart a guest with `kido stop` and `kido start` to check that its workspace persists.

The reference setup passed live model calls and terminal and file tests in all four guests. It also passed Python execution in `kido1` and a workspace persistence check after restarting `hermes-kido-4`. Direct outbound HTTPS from the guests timed out during those checks. Host-side model calls succeeded.
