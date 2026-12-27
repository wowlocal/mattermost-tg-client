#!/bin/bash
# The Standard tier's container entry (docs/relay-cloud-browser-deploy.md).
#
# Production (RELAY_CLOUD_EGRESS_FIREWALL=1, the container started with --cap-add NET_ADMIN): before anything else,
# the container's own network namespace refuses every outgoing connection to a private, loopback, link-local, shared,
# multicast or reserved address (IPv4 and IPv6), except DNS to the container's resolver and the replies to the
# connections the host makes to the service. The public internet stays open. Then the service runs as the unprivileged
# user `relay` with no capabilities at all (bounding set empty, no new privileges), so nothing the browser does can
# change the rules. A rule that cannot be applied stops the container (fail closed).
#
# Development on this Mac only (RELAY_CLOUD_DEV_FORWARDS=1): the test sites (the lab, the dev Mattermost, the Docker
# beds) live on the Mac's loopback and their sslip.io names resolve to 127.0.0.1, so forward those ports to the Mac. A
# hosted tier reaches real sites directly and needs none of this. The two never go together.
set -euo pipefail

if [ "${RELAY_CLOUD_EGRESS_FIREWALL:-0}" = "1" ]; then
  if [ "${RELAY_CLOUD_DEV_FORWARDS:-0}" = "1" ]; then
    echo "entrypoint: RELAY_CLOUD_DEV_FORWARDS and RELAY_CLOUD_EGRESS_FIREWALL exclude each other" >&2
    exit 1
  fi
  nameservers=$(awk '/^nameserver/ {print $2}' /etc/resolv.conf)
  v4() { iptables -w "$@"; }
  v6() { ip6tables -w "$@"; }
  v4 -F OUTPUT
  v4 -A OUTPUT -o lo -j ACCEPT
  v4 -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  for ns in $nameservers; do
    case "$ns" in *:*) ;; *) v4 -A OUTPUT -d "$ns" -p udp --dport 53 -j ACCEPT; v4 -A OUTPUT -d "$ns" -p tcp --dport 53 -j ACCEPT ;; esac
  done
  for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 \
             192.88.99.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4; do
    v4 -A OUTPUT -d "$net" -j REJECT --reject-with icmp-admin-prohibited
  done
  # IPv6: nothing but loopback, replies and DNS to an IPv6 resolver. A global IPv6 address of the LAN or of this Mac
  # must not be reachable either, and a public site over IPv6 has an IPv4 address too (run-prod.sh also turns IPv6
  # off with a sysctl). Fail closed: ip6tables unusable while the namespace has a non-loopback IPv6 address stops here.
  if v6 -F OUTPUT 2>/dev/null; then
    v6 -A OUTPUT -o lo -j ACCEPT
    v6 -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    for ns in $nameservers; do
      case "$ns" in *:*) v6 -A OUTPUT -d "$ns" -p udp --dport 53 -j ACCEPT; v6 -A OUTPUT -d "$ns" -p tcp --dport 53 -j ACCEPT ;; esac
    done
    v6 -A OUTPUT -j REJECT
  elif awk '$6 != "lo" {found = 1} END {exit !found}' /proc/net/if_inet6 2>/dev/null; then
    echo "entrypoint: IPv6 addresses but no ip6tables: refusing to start" >&2
    exit 1
  else
    echo "entrypoint: no IPv6 in this namespace" >&2
  fi
  echo "entrypoint: egress firewall on (private, loopback, link-local and metadata addresses refused)" >&2
fi

if [ "${RELAY_CLOUD_DEV_FORWARDS:-0}" = "1" ]; then
  for p in 8065 8893 8977 8978 8981 8982 8983 8984 8985 8986 8987 8991; do
    socat TCP-LISTEN:$p,bind=127.0.0.1,fork,reuseaddr TCP:host.docker.internal:$p &
  done
fi
playwright install webkit >/dev/null 2>&1 || true   # into a mounted cache (development); a no-op once present

if [ "${RELAY_CLOUD_EGRESS_FIREWALL:-0}" = "1" ]; then
  # The service as `relay`, without any capability: its state, the browsers and a private copy of the secret are its.
  install -d -o relay -g relay -m 700 /run/relay
  if [ -n "${RELAY_CLOUD_SECRET_FILE:-}" ]; then
    install -o relay -g relay -m 600 "$RELAY_CLOUD_SECRET_FILE" /run/relay/secret
    export RELAY_CLOUD_SECRET_FILE=/run/relay/secret
  fi
  if [ -n "${RELAY_CLOUD_STATE:-}" ]; then
    mkdir -p "$RELAY_CLOUD_STATE" && chown -R relay:relay "$RELAY_CLOUD_STATE"
  fi
  chmod -R a+rX "${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}" 2>/dev/null || true
  export HOME=/home/relay
  exec setpriv --reuid=relay --regid=relay --init-groups --inh-caps=-all --ambient-caps=-all --bounding-set=-all \
       --no-new-privs -- "$@"
fi
exec "$@"
