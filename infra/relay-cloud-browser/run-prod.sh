#!/bin/zsh
# The cloud browser for chat.my-max.ru, on this Mac (docs/relay-cloud-browser-deploy.md, "Production on the Mac mini").
# For the owner's own use. Phones never reach this Mac: they talk to the plugin, which reaches the two tiers through
# the reverse SSH tunnel (prod/tunnel.sh, LaunchAgent dev.relaychat.cloud-tunnel); the services call the plugin back
# over public HTTPS.
#
#   run-prod.sh start [standard|reliable|all]   build and start
#   run-prod.sh stop  [standard|reliable|all]
#   run-prod.sh status                          health of both tiers, the agents, the tunnel's last lines
#
#   Standard  container relay-cloud-browser-prod (OrbStack), 127.0.0.1:$STD_PORT only, egress firewall, IPv6 off,
#             no capabilities; --restart unless-stopped (OrbStack must start at login)
#   Reliable  prod/reliable.sh on 127.0.0.1:$REL_PORT: the LaunchAgent dev.relaychat.cloud-reliable when it is loaded
#             (survives a reboot), else tmux -L cloud-prod; NOT network-isolated
#
# No lab hosts, no dev forwards; its own secret (~/.config/relay-cloud-browser/prod-secret, the plugin's
# CloudServiceSecret) and state (~/relay-builds/cloudhandoff-prod, volume relay-cloud-prod-state).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cfg=$HOME/.config/relay-cloud-browser
prod=${RELAY_CLOUD_PROD_DIR:-$HOME/relay-builds/cloudhandoff-prod}
STD_PORT=${RELAY_CLOUD_PROD_STANDARD_PORT:-8975}
REL_PORT=${RELAY_CLOUD_PROD_RELIABLE_PORT:-8976}
PLUGIN_URL=${RELAY_CLOUD_PROD_PLUGIN_URL:-https://chat.my-max.ru}
image=relay-cloud-browser:prod
name=relay-cloud-browser-prod
uid=$(id -u)
mkdir -p "$cfg" "$prod/state-reliable" "$prod/logs"
chmod 700 "$cfg" "$prod"
if [ ! -s "$cfg/prod-secret" ]; then
  (umask 077; openssl rand -hex 32 > "$cfg/prod-secret")
  echo "created $cfg/prod-secret (put it in the plugin's CloudServiceSecret)"
fi

port_busy() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }
agent_loaded() { launchctl print "gui/$uid/$1" >/dev/null 2>&1; }

start_standard() {
  docker build -q -t "$image" -f "$here/linux/Dockerfile" "$here" >/dev/null
  docker rm -f "$name" >/dev/null 2>&1 || true
  if port_busy "$STD_PORT"; then
    echo "standard: 127.0.0.1:$STD_PORT is taken (the dev container? run-local.sh); stop it first" >&2
    exit 1
  fi
  docker run -d --name "$name" --restart unless-stopped -p "127.0.0.1:$STD_PORT:8975" \
    --cap-add NET_ADMIN --sysctl net.ipv6.conf.all.disable_ipv6=1 -e RELAY_CLOUD_EGRESS_FIREWALL=1 \
    -e RELAY_CLOUD_PLUGIN_URL="$PLUGIN_URL" -e RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS= \
    -e RELAY_CLOUD_SECRET_FILE=/run/secret -e RELAY_CLOUD_STATE=/state \
    -v "$cfg/prod-secret:/run/secret:ro" -v relay-cloud-prod-state:/state \
    "$image" >/dev/null
  echo "standard: container $name on 127.0.0.1:$STD_PORT"
}

start_reliable() {
  if agent_loaded dev.relaychat.cloud-reliable; then
    launchctl kickstart -k "gui/$uid/dev.relaychat.cloud-reliable"
    echo "reliable: LaunchAgent dev.relaychat.cloud-reliable restarted (127.0.0.1:$REL_PORT)"
    return 0
  fi
  if port_busy "$REL_PORT"; then
    echo "reliable: 127.0.0.1:$REL_PORT is taken (the dev service? run-local.sh); stop it first" >&2
    exit 1
  fi
  MACWK_OUT=$prod "$here/macwk/build.sh" >/dev/null
  tmux -L cloud-prod kill-session -t cloud-prod 2>/dev/null || true
  tmux -L cloud-prod new-session -d -s cloud-prod -n reliable \
    "while true; do '$here/prod/reliable.sh' >> '$prod/logs/reliable.log' 2>&1; sleep 2; done"
  echo "reliable: tmux -L cloud-prod (window reliable) on 127.0.0.1:$REL_PORT; log $prod/logs/reliable.log"
}

stop_standard() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  echo "standard: stopped"
}

stop_reliable() {
  if agent_loaded dev.relaychat.cloud-reliable; then
    launchctl bootout "gui/$uid/dev.relaychat.cloud-reliable" || true
  fi
  tmux -L cloud-prod kill-session -t cloud-prod 2>/dev/null || true
  echo "reliable: stopped"
}

health() {
  local out
  if out=$(curl -fsS -m 3 "http://127.0.0.1:$2/health" 2>/dev/null); then
    echo "$1: up $out"
  else
    echo "$1: DOWN (127.0.0.1:$2)"
  fi
}

agent_state() {
  if agent_loaded "$1"; then
    launchctl print "gui/$uid/$1" | awk -v l="$1" '/^\tstate =|last exit code/ {gsub(/^\t/, ""); print l ": " $0}'
  else
    echo "$1: not loaded"
  fi
}

what=${2:-all}
case "${1:-status}" in
  start)
    if [ "$what" != reliable ]; then start_standard; fi
    if [ "$what" != standard ]; then start_reliable; fi ;;
  stop)
    if [ "$what" != reliable ]; then stop_standard; fi
    if [ "$what" != standard ]; then stop_reliable; fi ;;
  status)
    health standard "$STD_PORT"
    health reliable "$REL_PORT"
    agent_state dev.relaychat.cloud-tunnel
    agent_state dev.relaychat.cloud-reliable
    if [ -f "$prod/logs/tunnel.log" ]; then tail -n 3 "$prod/logs/tunnel.log" | sed 's/^/tunnel log: /'; fi ;;
  *) echo "usage: run-prod.sh start|stop [standard|reliable|all] | status" >&2; exit 2 ;;
esac
