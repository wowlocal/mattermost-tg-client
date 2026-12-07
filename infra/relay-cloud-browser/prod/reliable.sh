#!/bin/zsh
# The Reliable tier for production (docs/relay-cloud-browser-deploy.md): the Mac helper's service on 127.0.0.1:8976,
# no lab hosts, its own secret and state; the plugin called back over public HTTPS. Run by run-prod.sh (in tmux) or by
# the LaunchAgent dev.relaychat.cloud-reliable (survives a reboot; needs the GUI login). NOT network-isolated.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
prod=${RELAY_CLOUD_PROD_DIR:-$HOME/relay-builds/cloudhandoff-prod}
venv=${RELAY_CLOUD_VENV:-$HOME/Developer/relay-cloud-handoff/server/.venv}
port=${RELAY_CLOUD_PROD_RELIABLE_PORT:-8976}
mkdir -p "$prod/state-reliable" "$prod/logs"
[ -x "$prod/macwk_engine" ] || MACWK_OUT=$prod "$here/macwk/build.sh" >/dev/null
export RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS= RELAY_CLOUD_MACWK="$prod/macwk_engine" RELAY_CLOUD_MACWK_STORES="$prod/macwk-stores.json"
cd "$here/service"
exec "$venv/bin/python" -u relay_cloud.py --tier reliable --engine macwk --host 127.0.0.1 --port "$port" \
  --plugin-url "${RELAY_CLOUD_PROD_PLUGIN_URL:-https://chat.my-max.ru}" \
  --secret-file "$HOME/.config/relay-cloud-browser/prod-secret" --state-dir "$prod/state-reliable"
