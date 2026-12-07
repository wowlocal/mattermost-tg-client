#!/bin/sh
# Writes the tunnel's LaunchAgent with this checkout's paths; does NOT load it (docs/relay-cloud-browser-deploy.md).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
logs=${RELAY_CLOUD_PROD_DIR:-$HOME/relay-builds/cloudhandoff-prod}/logs
mkdir -p "$logs" "$HOME/Library/LaunchAgents"
dest=$HOME/Library/LaunchAgents/dev.relaychat.cloud-tunnel.plist
sed -e "s#__TUNNEL__#$here/tunnel.sh#" -e "s#__LOGS__#$logs#" "$here/dev.relaychat.cloud-tunnel.plist" > "$dest"
plutil -lint "$dest" >/dev/null
echo "wrote $dest (not loaded)"
echo "load:   launchctl bootstrap gui/\$(id -u) $dest"
echo "unload: launchctl bootout gui/\$(id -u)/dev.relaychat.cloud-tunnel"
