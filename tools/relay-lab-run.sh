#!/bin/bash
# Relay Lab: build, install on a simulator, launch (RelayLab/project.yml). Prints how long each phase took.
#
#   tools/relay-lab-run.sh [--udid UDID] [--mock | --server] [--token-file FILE] [--no-build] [--no-launch]
#
# --udid        the simulator (default: $RELAY_LAB_UDID, else the first booted iPhone). Never created or erased here.
# --mock        mock mode: apps from RelayLab/MockApps (the simulator reads the repo's folder live: edit a file and the
#               open app reloads, its widgets refresh)
# --server      the Lab's own user on mmdev through MattermostKit; the token comes from --token-file (or
#               $RELAY_LAB_TOKEN_FILE) and goes to the Lab's keychain at launch; it is never printed.
#               RELAYLAB_SERVER / RELAYLAB_ALLOW_PRODUCTION / RELAYLAB_AGENT_USER in the environment are passed on
#               (production is off unless RELAYLAB_ALLOW_PRODUCTION=1; the agent's commands run only for
#               RELAYLAB_AGENT_USER, default dave).
# The bundle is org.relaychat.RelayLab: its own container, defaults, keychain, device id and app storage.
# The first run installs with `simctl install` (the Lab is not there yet); later runs copy the new .app over the
# installed bundle (the data container stays), as Relay's builds are installed.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
lab="$here/RelayLab"
bundle=org.relaychat.RelayLab
udid="${RELAY_LAB_UDID:-}"
mode=""
token_file="${RELAY_LAB_TOKEN_FILE:-}"
build=1
launch=1
while [ $# -gt 0 ]; do
  case "$1" in
    --udid) udid="$2"; shift 2 ;;
    --mock) mode=mock; shift ;;
    --server) mode=server; shift ;;
    --token-file) token_file="$2"; shift 2 ;;
    --no-build) build=0; shift ;;
    --no-launch) launch=0; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
if [ -z "$udid" ]; then
  udid=$(xcrun simctl list devices booted -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; print(next((x["udid"] for r in d.values() for x in r if "iPhone" in x["name"]), ""))')
fi
[ -n "$udid" ] || { echo "no booted iPhone simulator (pass --udid)" >&2; exit 1; }
now() { python3 -c 'import time; print(time.time())'; }
since() { python3 -c "import sys,time; print(f'{time.time()-float(sys.argv[1]):.1f}')" "$1"; }

derived="$lab/.build/DerivedData"
app="$derived/Build/Products/Debug-iphonesimulator/RelayLab.app"
if [ $build = 1 ]; then
  t=$(now)
  pbx="$lab/RelayLab.xcodeproj/project.pbxproj"
  # xcodegen only when the project or the list of source files changed (a directory's mtime moves on add/remove).
  if [ ! -f "$pbx" ] || [ "$lab/project.yml" -nt "$pbx" ] || [ -n "$(find "$lab/Sources" -type d -newer "$pbx" | head -1)" ]; then
    (cd "$lab" && xcodegen generate --quiet)
    echo "xcodegen: $(since "$t") s"
  fi
  t=$(now)
  log="$lab/.build/xcodebuild.log"
  mkdir -p "$lab/.build"
  if ! xcodebuild -project "$lab/RelayLab.xcodeproj" -scheme RelayLab -configuration Debug \
      -destination "id=$udid" -derivedDataPath "$derived" build > "$log" 2>&1; then
    sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -E "error:" | sort -u | head -40
    echo "build failed (log: $log)" >&2
    exit 1
  fi
  echo "build: $(since "$t") s"
fi
[ -x "$app/RelayLab" ] || { echo "no built app at $app" >&2; exit 1; }

t=$(now)
xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
if dest=$(xcrun simctl get_app_container "$udid" "$bundle" app 2>/dev/null) && [ -d "$dest" ]; then
  rm -rf "$dest" && cp -Rp "$app" "$dest"
else
  xcrun simctl install "$udid" "$app"
fi
echo "install: $(since "$t") s"

if [ $launch = 1 ]; then
  t=$(now)
  env_args=()
  [ -n "$mode" ] && env_args+=("SIMCTL_CHILD_RELAYLAB_MODE=$mode")
  [ -n "${RELAYLAB_SERVER:-}" ] && env_args+=("SIMCTL_CHILD_RELAYLAB_SERVER=$RELAYLAB_SERVER")
  [ -n "${RELAYLAB_MORPH_SLOW:-}" ] && env_args+=("SIMCTL_CHILD_RELAYLAB_MORPH_SLOW=$RELAYLAB_MORPH_SLOW")
  [ -n "${RELAYLAB_AGENT_USER:-}" ] && env_args+=("SIMCTL_CHILD_RELAYLAB_AGENT_USER=$RELAYLAB_AGENT_USER")
  [ -n "${RELAYLAB_KEEP_FRAMES:-}" ] && env_args+=("SIMCTL_CHILD_RELAYLAB_KEEP_FRAMES=$RELAYLAB_KEEP_FRAMES")
  [ -n "${RELAYLAB_ALLOW_PRODUCTION:-}" ] && env_args+=("SIMCTL_CHILD_RELAYLAB_ALLOW_PRODUCTION=$RELAYLAB_ALLOW_PRODUCTION")
  if [ "$mode" = server ] && [ -n "$token_file" ]; then
    env_args+=("SIMCTL_CHILD_RELAYLAB_TOKEN=$(cat "$token_file")")
  fi
  env "${env_args[@]+"${env_args[@]}"}" xcrun simctl launch "$udid" "$bundle" >/dev/null
  echo "launch: $(since "$t") s (pid $(xcrun simctl spawn "$udid" launchctl list 2>/dev/null | awk -v b="$bundle" '$3 ~ b {print $1; exit}'))"
fi
