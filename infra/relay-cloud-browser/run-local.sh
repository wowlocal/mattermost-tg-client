#!/bin/zsh
# Runs both tiers on this Mac for development (docs/relay-cloud-browser-deploy.md):
#   Standard  the relay-cloud-browser container (OrbStack), 127.0.0.1:8975
#   Reliable  the Mac engine service, 127.0.0.1:8976 (tmux -L cloud-handoff window "reliable")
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
state=$HOME/relay-builds/cloudhandoff-cloud
mkdir -p "$state/state-standard" "$state/state-reliable" "$state/linux-ms-playwright"
case "${1:-all}" in
  standard|all)
    docker build -q -t relay-cloud-browser:0.1 -f "$here/linux/Dockerfile" "$here" >/dev/null
    docker rm -f relay-cloud-browser >/dev/null 2>&1 || true
    docker run -d --name relay-cloud-browser -p 127.0.0.1:8975:8975 \
      -e RELAY_CLOUD_DEV_FORWARDS=1 -e RELAY_CLOUD_PLUGIN_URL=http://127.0.0.1:8065 -e "RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS=$lab_hosts" \
      -e RELAY_CLOUD_SECRET_FILE=/run/secret -e RELAY_CLOUD_STATE=/state \
      -v "$cfg/secret:/run/secret:ro" -v "$state/state-standard:/state" -v "$state/linux-ms-playwright:/ms-playwright" \
      -v "$HOME/relay-builds/cloud-handoff/lab-tls:/root/relay-builds/cloud-handoff/lab-tls:ro" \
      relay-cloud-browser:0.1 >/dev/null
    echo "standard: container relay-cloud-browser on 127.0.0.1:8975" ;;
esac
case "${1:-all}" in
  reliable|all)
    [ -x "$state/macwk_engine" ] || "$here/macwk/build.sh" >/dev/null
    venv=${RELAY_CLOUD_VENV:-$HOME/Developer/relay-cloud-handoff/server/.venv}
    tmux -L cloud-handoff kill-window -t cloud-handoff:reliable 2>/dev/null || true
    tmux -L cloud-handoff new-window -d -t cloud-handoff -n reliable \
      "cd $here/service && export RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS='$lab_hosts' && while true; do $venv/bin/python -u relay_cloud.py --tier reliable --engine macwk --port 8976 --secret-file $cfg/secret --state-dir $state/state-reliable >> $state/reliable.log 2>&1; sleep 1; done"
    echo "reliable: tmux -L cloud-handoff window reliable on 127.0.0.1:8976" ;;
esac
