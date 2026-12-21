#!/bin/zsh
# Runs both tiers on this Mac for development (docs/relay-cloud-browser-deploy.md):
#   Standard  the relay-cloud-browser container (OrbStack), 127.0.0.1:$RELAY_CLOUD_DEV_STANDARD_PORT (8975)
#   Reliable  the Mac engine service, 127.0.0.1:$RELAY_CLOUD_DEV_RELIABLE_PORT (8976) (tmux -L cloud-handoff window "reliable")
# Production on this Mac uses 8975/8976 too (relay-cloud-browser-prod, dev.relaychat.cloud-reliable): a dev run beside it
# must take other ports, names and state, e.g.
#   RELAY_CLOUD_DEV_STANDARD_PORT=8995 RELAY_CLOUD_DEV_RELIABLE_PORT=8996 RELAY_CLOUD_DEV_NAME=relay-cloud-browser-dev \
#   RELAY_CLOUD_DEV_STATE=~/relay-builds/cloudfirst-cloud RELAY_CLOUD_DEV_WINDOW=reliable-dev \
#   RELAY_CLOUD_DEV_IMAGE=relay-cloud-browser:cloudfirst ./run-local.sh
# The service secret is ~/.config/relay-cloud-browser/secret (created once, mode 600); the plugin's CloudServiceSecret
# must hold the same value. State: ~/relay-builds/cloudhandoff-cloud/state-<tier>.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cfg=$HOME/.config/relay-cloud-browser
mkdir -p "$cfg" && chmod 700 "$cfg"
[ -s "$cfg/secret" ] || { (umask 077; openssl rand -hex 32 > "$cfg/secret"); }
# The lab and the Docker beds live on loopback: the only hosts a cloud page may reach there, and the only ones whose
# self-signed certificates it accepts (service/netpolicy.py; empty in production).
lab_hosts=${RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS-"*.127.0.0.1.sslip.io *.127.0.0.1.nip.io *.localtest.me"}
std_port=${RELAY_CLOUD_DEV_STANDARD_PORT:-8975}
rel_port=${RELAY_CLOUD_DEV_RELIABLE_PORT:-8976}
name=${RELAY_CLOUD_DEV_NAME:-relay-cloud-browser}
window=${RELAY_CLOUD_DEV_WINDOW:-reliable}
image=${RELAY_CLOUD_DEV_IMAGE:-relay-cloud-browser:0.1}
case "$image" in *:prod) echo "refusing to rebuild the production image ($image)" >&2; exit 2 ;; esac
plugin_url=${RELAY_CLOUD_PLUGIN_URL:-http://127.0.0.1:8065}
case "$name" in *-prod) echo "refusing to touch a production container ($name)" >&2; exit 2 ;; esac
state=${RELAY_CLOUD_DEV_STATE:-$HOME/relay-builds/cloudhandoff-cloud}
mkdir -p "$state/state-standard" "$state/state-reliable" "$state/linux-ms-playwright"
case "${1:-all}" in
  standard|all)
    docker build -q -t "$image" -f "$here/linux/Dockerfile" "$here" >/dev/null
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" -p "127.0.0.1:$std_port:8975" \
      -e RELAY_CLOUD_DEV_FORWARDS=1 -e "RELAY_CLOUD_PLUGIN_URL=$plugin_url" -e "RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS=$lab_hosts" \
      -e RELAY_CLOUD_SECRET_FILE=/run/secret -e RELAY_CLOUD_STATE=/state \
      -v "$cfg/secret:/run/secret:ro" -v "$state/state-standard:/state" -v "$state/linux-ms-playwright:/ms-playwright" \
      -v "$HOME/relay-builds/cloud-handoff/lab-tls:/root/relay-builds/cloud-handoff/lab-tls:ro" \
      "$image" >/dev/null
    echo "standard: container $name on 127.0.0.1:$std_port" ;;
esac
case "${1:-all}" in
  reliable|all)
    [ -x "$state/macwk_engine" ] || MACWK_OUT="$state" "$here/macwk/build.sh" >/dev/null
    venv=${RELAY_CLOUD_VENV:-$HOME/Developer/relay-cloud-handoff/server/.venv}
    tmux -L cloud-handoff has-session -t cloud-handoff 2>/dev/null || tmux -L cloud-handoff new-session -d -s cloud-handoff -n shell
    tmux -L cloud-handoff kill-window -t "cloud-handoff:$window" 2>/dev/null || true
    tmux -L cloud-handoff new-window -d -t cloud-handoff -n "$window" \
      "cd $here/service && export RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS='$lab_hosts' RELAY_CLOUD_MACWK='$state/macwk_engine' && while true; do $venv/bin/python -u relay_cloud.py --tier reliable --engine macwk --port $rel_port --plugin-url $plugin_url --secret-file $cfg/secret --state-dir $state/state-reliable >> $state/reliable.log 2>&1; sleep 1; done"
    echo "reliable: tmux -L cloud-handoff window $window on 127.0.0.1:$rel_port" ;;
esac
