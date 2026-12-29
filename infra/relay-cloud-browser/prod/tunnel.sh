#!/bin/sh
# The reverse tunnel from this Mac to the Mattermost host (docs/relay-cloud-browser-deploy.md): the host's loopback
# The two-tier launcher uses 18975/18976. The separate Standard worker has
# a dedicated key and one listener. launchd owns the retry interval.
#
# The account is a dedicated one with a key that can only open the assigned listeners (authorized_keys
# `restrict,port-forwarding,permitlisten=...`): no shell, no sudo. A listener a dead session left bound is the host's
# to drop: its sshd must have ClientAliveInterval 30 / ClientAliveCountMax 3 (a release step), so a new tunnel
# succeeds within ~2 minutes; until then ExitOnForwardFailure makes ssh exit and launchd retries.
set -u
mode=${1:-both}
case "$mode" in
  both) ;;
  --standard-only)
    # Never substitute the other machine's key, listeners, host pin or
    # fallback file when the dedicated service is misconfigured.
    : "${RELAY_CLOUD_PROD_DIR:?missing service directory}"
    : "${RELAY_TUNNEL_KEY:?missing dedicated identity path}"
    : "${RELAY_TUNNEL_KNOWN_HOSTS:?missing dedicated host pin}"
    : "${RELAY_TUNNEL_REMOTE_STANDARD:?missing Standard listener}"
    ;;
  *) echo "unknown tunnel mode" >&2; exit 2 ;;
esac
ACCOUNT=${RELAY_TUNNEL_ACCOUNT:-relaytunnel}
HOST=${RELAY_TUNNEL_HOST:-89.232.177.236}
KEY=${RELAY_TUNNEL_KEY:-$HOME/.ssh/relay_tunnel}
STD=${RELAY_CLOUD_PROD_STANDARD_PORT:-8975}
REL=${RELAY_CLOUD_PROD_RELIABLE_PORT:-8976}
RSTD=${RELAY_TUNNEL_REMOTE_STANDARD:-18975}
RREL=${RELAY_TUNNEL_REMOTE_RELIABLE:-18976}
LOG=${RELAY_CLOUD_PROD_DIR:-$HOME/relay-builds/cloudhandoff-prod}/logs/tunnel.log

# launchd appends to the log: keep it under ~1 MB (truncated in place, the open descriptor stays valid)
if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 1048576 ]; then
  tail -n 2000 "$LOG" > "$LOG.tmp" && cat "$LOG.tmp" > "$LOG" && rm -f "$LOG.tmp"
fi

echo "$(date '+%F %T') tunnel: $ACCOUNT@$HOST ($mode)"
# A second route is optional. Its loopback listener must forward raw TCP
# to this same SSH server. Only a port is configurable, never a command
# or a second identity. The dedicated key and host pin stay the same.
read_fallback() {
  fallback=${RELAY_TUNNEL_FALLBACK_PORT:-}
  config=${RELAY_CLOUD_PROD_DIR:-$HOME/relay-builds/cloudhandoff-prod}/tunnel-fallback.port
  if [ -z "$fallback" ] && [ -f "$config" ] && [ -r "$config" ]; then
    IFS= read -r fallback < "$config" || :
  fi
  case "$fallback" in
    ""|*[!0-9]*|??????*|0*) fallback= ;;
    *) if [ "$fallback" -lt 1024 ] || [ "$fallback" -gt 65535 ]; then fallback=; fi ;;
  esac
}
read_fallback
set -- -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes -N \
  -R "127.0.0.1:$RSTD:127.0.0.1:$STD"
if [ "$mode" = --standard-only ]; then
  set -- -F /dev/null -T -o IdentityAgent=none -o UpdateHostKeys=no \
    -o "UserKnownHostsFile=$RELAY_TUNNEL_KNOWN_HOSTS" -o HostKeyAlgorithms=ssh-ed25519 "$@"
else
  set -- "$@" -R "127.0.0.1:$RREL:127.0.0.1:$REL"
fi

if [ -z "$fallback" ]; then
  exec ssh "$@" -o ConnectTimeout=15 "$ACCOUNT@$HOST"
fi

# Start with the direct route on every launch. Wait for its SSH process
# to exit before trying the same listener set over the alternate path.
if ssh "$@" -o ConnectTimeout=6 "$ACCOUNT@$HOST"; then
  exit 0
else
  primary_status=$?
fi
# The primary may have been up for days. Honour a removed or changed port.
read_fallback
if [ -z "$fallback" ]; then
  exit "$primary_status"
fi
echo "$(date '+%F %T') tunnel: retrying the same host via loopback port $fallback"
exec ssh "$@" -o ConnectTimeout=6 -o HostKeyAlias="$HOST" -p "$fallback" "$ACCOUNT@127.0.0.1"
