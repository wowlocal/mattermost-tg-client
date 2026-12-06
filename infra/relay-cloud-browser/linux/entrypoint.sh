#!/bin/bash
# Development on this Mac only (RELAY_CLOUD_DEV_FORWARDS=1): the test sites (the lab, the dev Mattermost, the Docker beds)
# live on the Mac's loopback and their sslip.io names resolve to 127.0.0.1, so forward those ports to the Mac. A hosted
# tier reaches real sites directly and needs none of this.
if [ "${RELAY_CLOUD_DEV_FORWARDS:-0}" = "1" ]; then
  for p in 8065 8893 8977 8978 8981 8982 8983 8984 8985 8986 8987; do
    socat TCP-LISTEN:$p,bind=127.0.0.1,fork,reuseaddr TCP:host.docker.internal:$p &
  done
fi
playwright install webkit >/dev/null 2>&1   # into the mounted or baked cache (a no-op once present)
exec "$@"
