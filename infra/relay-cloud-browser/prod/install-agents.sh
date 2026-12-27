#!/bin/sh
# Writes the two LaunchAgents (the tunnel, the Reliable tier) with this checkout's paths; does NOT load them
# (docs/relay-cloud-browser-deploy.md, "Release steps").
set -eu
here=$(cd "$(dirname "$0")" && pwd)
logs=${RELAY_CLOUD_PROD_DIR:-$HOME/relay-builds/cloudhandoff-prod}/logs
mkdir -p "$logs" "$HOME/Library/LaunchAgents"
for label in dev.relaychat.cloud-tunnel dev.relaychat.cloud-reliable; do
  dest=$HOME/Library/LaunchAgents/$label.plist
  sed -e "s#__DIR__#$here#" -e "s#__LOGS__#$logs#" "$here/$label.plist" > "$dest"
  plutil -lint "$dest" >/dev/null
  echo "wrote $dest (not loaded)"
  echo "  load:   launchctl bootstrap gui/\$(id -u) $dest"
  echo "  unload: launchctl bootout gui/\$(id -u)/$label"
done
