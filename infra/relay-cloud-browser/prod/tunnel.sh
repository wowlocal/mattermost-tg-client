#!/bin/sh
# The reverse tunnel from this Mac to the Mattermost host (docs/relay-cloud-browser-deploy.md): the host's loopback
# 127.0.0.1:18975/18976 lead to the two tiers here. Run by the LaunchAgent dev.relaychat.cloud-tunnel (KeepAlive):
# when ssh exits, launchd starts this again after ThrottleInterval.
#
# The account is a dedicated one with a key that can only open those two listeners (authorized_keys
# `restrict,port-forwarding,permitlisten=...`): no shell, no sudo. A listener a dead session left bound is the host's
# to drop: its sshd must have ClientAliveInterval 30 / ClientAliveCountMax 3 (a release step), so a new tunnel
# succeeds within ~2 minutes; until then ExitOnForwardFailure makes ssh exit and launchd retries.
set -u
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

echo "$(date '+%F %T') tunnel: $ACCOUNT@$HOST -R 127.0.0.1:$RSTD -> :$STD, 127.0.0.1:$RREL -> :$REL"
exec ssh -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 \
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes -N \
  -R "127.0.0.1:$RSTD:127.0.0.1:$STD" -R "127.0.0.1:$RREL:127.0.0.1:$REL" "$ACCOUNT@$HOST"
