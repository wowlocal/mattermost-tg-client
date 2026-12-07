#!/bin/sh
# The reverse tunnel from this Mac to the Mattermost host (docs/relay-cloud-browser-deploy.md): the host's loopback
# 127.0.0.1:18975/18976 lead to the two tiers here. Run by the LaunchAgent dev.relaychat.cloud-tunnel (KeepAlive):
# when ssh exits, launchd starts this again after ThrottleInterval.
#
# The stale listener: the host's sshd has ClientAliveInterval 0, so a session whose Mac side died (sleep, network
# change, a crash) keeps 18975/18976 bound until TCP gives up (hours). ExitOnForwardFailure would then make every new
# tunnel exit at once. So before each tunnel this frees the two ports, if (and only if) the process holding them is an
# sshd of this same account (ss -p shows only the account's own processes): that can only be an old tunnel session.
set -u
KEY=${RELAY_TUNNEL_KEY:-$HOME/.ssh/relay_chat_my_max}
HOST=${RELAY_TUNNEL_HOST:-ubuntu@89.232.177.236}
STD=${RELAY_CLOUD_PROD_STANDARD_PORT:-8975}
REL=${RELAY_CLOUD_PROD_RELIABLE_PORT:-8976}
RSTD=${RELAY_TUNNEL_REMOTE_STANDARD:-18975}
RREL=${RELAY_TUNNEL_REMOTE_RELIABLE:-18976}
OPTS="-i $KEY -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15
      -o ServerAliveInterval=15 -o ServerAliveCountMax=3"

echo "$(date '+%F %T') tunnel: freeing stale listeners on $RSTD $RREL"
# shellcheck disable=SC2086
ssh $OPTS "$HOST" sh -s "$RSTD" "$RREL" <<'REMOTE' || echo "$(date '+%F %T') tunnel: cleanup failed (continuing)"
for p in "$@"; do
  pid=$(ss -Hltnp "sport = :$p" 2>/dev/null | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -n 1)
  # "sshd" (OpenSSH < 9.8) or "sshd-session" (9.8 and later): an ssh session of this account, i.e. an old tunnel
  case "$(ps -o comm= -p "${pid:-0}" 2>/dev/null)" in
    sshd|sshd-session) kill "$pid" && echo "freed $p (stale ssh session $pid)" ;;
  esac
done
true
REMOTE

echo "$(date '+%F %T') tunnel: up (-R 127.0.0.1:$RSTD -> :$STD, 127.0.0.1:$RREL -> :$REL)"
# shellcheck disable=SC2086
exec ssh $OPTS -N -o ExitOnForwardFailure=yes \
  -R "127.0.0.1:$RSTD:127.0.0.1:$STD" -R "127.0.0.1:$RREL:127.0.0.1:$REL" "$HOST"
