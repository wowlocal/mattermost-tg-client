#!/bin/zsh
# The cloud browser for chat.my-max.ru, on this Mac (docs/relay-cloud-browser-deploy.md, "Production on the Mac mini").
# For the owner's own use. Phones never reach this Mac: they talk to the plugin, which reaches the two tiers through
# the reverse SSH tunnel (prod/tunnel.sh, LaunchAgent dev.relaychat.cloud-tunnel); the services call the plugin back
# over public HTTPS.
#
#   run-prod.sh start [standard|reliable|all]   build and start (the Standard container restarts by itself)
#   run-prod.sh stop  [standard|reliable|all]
#   run-prod.sh status                          health of both tiers and of the tunnel
#
#   Standard  container relay-cloud-browser-prod (OrbStack), 127.0.0.1:$STD_PORT only, egress firewall, no capabilities
#   Reliable  the Mac helper (macwk), 127.0.0.1:$REL_PORT, tmux -L cloud-prod window "reliable"; NOT network-isolated
#
# No lab hosts (RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS empty), no dev forwards. Its own secret (~/.config/relay-cloud-browser/
# prod-secret, the plugin's CloudServiceSecret) and state (~/relay-builds/cloudhandoff-prod).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cfg=$HOME/.config/relay-cloud-browser
prod=${RELAY_CLOUD_PROD_DIR:-$HOME/relay-builds/cloudhandoff-prod}
STD_PORT=${RELAY_CLOUD_PROD_STANDARD_PORT:-8975}
REL_PORT=${RELAY_CLOUD_PROD_RELIABLE_PORT:-8976}
PLUGIN_URL=${RELAY_CLOUD_PROD_PLUGIN_URL:-https://chat.my-max.ru}
venv=${RELAY_CLOUD_VENV:-$HOME/Developer/relay-cloud-handoff/server/.venv}
image=relay-cloud-browser:prod
name=relay-cloud-browser-prod
mkdir -p "$cfg" "$prod/state-reliable" "$prod/logs" && chmod 700 "$cfg" "$prod"
[ -s "$cfg/prod-secret" ] || { (umask 077; openssl rand -hex 32 > "$cfg/prod-secret"); echo "created $cfg/prod-secret (put it in the plugin's CloudServiceSecret)"; }

port_busy() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }

start_standard() {
  docker build -q -t "$image" -f "$here/linux/Dockerfile" "$here" >/dev/null
  docker rm -f "$name" >/dev/null 2>&1 || true
  port_busy "$STD_PORT" && { echo "standard: 127.0.0.1:$STD_PORT is taken (the dev container? run-local.sh); stop it first" >&2; return 1; }
  docker run -d --name "$name" --restart unless-stopped -p "127.0.0.1:$STD_PORT:8975" \
    --cap-add NET_ADMIN -e RELAY_CLOUD_EGRESS_FIREWALL=1 \
    -e RELAY_CLOUD_PLUGIN_URL="$PLUGIN_URL" -e RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS= \
    -e RELAY_CLOUD_SECRET_FILE=/run/secret -e RELAY_CLOUD_STATE=/state \
    -v "$cfg/prod-secret:/run/secret:ro" -v relay-cloud-prod-state:/state \
    "$image" >/dev/null
  echo "standard: container $name on 127.0.0.1:$STD_PORT"
}

start_reliable() {
  port_busy "$REL_PORT" && { echo "reliable: 127.0.0.1:$REL_PORT is taken (the dev service? run-local.sh); stop it first" >&2; return 1; }
  MACWK_OUT=$prod "$here/macwk/build.sh" >/dev/null
  tmux -L cloud-prod kill-session -t cloud-prod 2>/dev/null || true
  tmux -L cloud-prod new-session -d -s cloud-prod -n reliable \
    "cd $here/service && export RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS= RELAY_CLOUD_MACWK=$prod/macwk_engine RELAY_CLOUD_MACWK_STORES=$prod/macwk-stores.json && while true; do $venv/bin/python -u relay_cloud.py --tier reliable --engine macwk --host 127.0.0.1 --port $REL_PORT --plugin-url $PLUGIN_URL --secret-file $cfg/prod-secret --state-dir $prod/state-reliable >> $prod/logs/reliable.log 2>&1; sleep 2; done"
  echo "reliable: tmux -L cloud-prod (window reliable) on 127.0.0.1:$REL_PORT; log $prod/logs/reliable.log"
}

health() {
  local out
  if out=$(curl -fsS -m 3 "http://127.0.0.1:$2/health" 2>/dev/null); then echo "$1: up $out"; else echo "$1: DOWN (127.0.0.1:$2)"; fi
}

what=${2:-all}
case "${1:-status}" in
  start)
    [ "$what" = reliable ] || start_standard
    [ "$what" = standard ] || start_reliable ;;
  stop)
    [ "$what" = reliable ] || { docker rm -f "$name" >/dev/null 2>&1 || true; echo "standard: stopped"; }
    [ "$what" = standard ] || { tmux -L cloud-prod kill-session -t cloud-prod 2>/dev/null || true; echo "reliable: stopped"; } ;;
  status)
    health standard "$STD_PORT"
    health reliable "$REL_PORT"
    if launchctl print "gui/$(id -u)/dev.relaychat.cloud-tunnel" >/dev/null 2>&1; then
      launchctl print "gui/$(id -u)/dev.relaychat.cloud-tunnel" | awk '/^\tstate =|last exit code/ {gsub(/^\t/, ""); print "tunnel: " $0}'
    else
      echo "tunnel: LaunchAgent not loaded (prod/install-tunnel.sh, then launchctl bootstrap)"
    fi
    tail -n 3 "$prod/logs/tunnel.log" 2>/dev/null | sed 's/^/tunnel log: /' || true ;;
  *) echo "usage: run-prod.sh start|stop [standard|reliable|all] | status" >&2; exit 2 ;;
esac
