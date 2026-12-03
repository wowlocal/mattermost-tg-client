#!/bin/bash
# Builds the eval's binaries into $OUT (default /Volumes/X5/relay-driving, else the scratch dir): the harness, the
# "before" driver (BEFORE_REV, default f3ada8a995, relay/agent-browser before docs/relay-agent-driving.md) and the
# working tree's driver as JS, and a renderer for each.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
out="${OUT:-${RELAY_DRIVING_OUT:-/Volumes/X5/relay-driving}}"
rev="${BEFORE_REV:-f3ada8a995}"
mkdir -p "$out"
xcrun swiftc -O -parse-as-library "$here/harness.swift" -o "$out/harness"
python3 "$here/extract_js.py" "$out/before.js" --rev "$rev"
python3 "$here/extract_js.py" "$out/after.js"
tmp=$(mktemp -d)
git -C "$root" show "$rev:submodules/RelayAgentBrowser/Sources/RelayAgentBrowser/Vendor/PageSnapshot.swift" > "$tmp/PageSnapshot.swift"
xcrun swiftc -O -parse-as-library "$here/render-main.swift" "$tmp/PageSnapshot.swift" -o "$out/render-before"
xcrun swiftc -O -parse-as-library "$here/render-main.swift" "$root/submodules/RelayAgentBrowser/Sources/RelayAgentBrowser/Vendor/PageSnapshot.swift" -o "$out/render-after"
rm -rf "$tmp"
echo "built into $out"
