#!/bin/bash
# RelayBrowserKit's suite (docs/relay-browser-v2.md, D7) on the Mojo offload host: the package is copied into a
# throwaway Git repository (mojo-run ships a Git root, and the iOS tree is far too big to send for one package), then
# `swift test` runs there. --local runs it on this Mac instead. Extra arguments go to `swift test`.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
pkg="$here/submodules/RelayBrowserKit"
if [ "${1:-}" = "--local" ]; then
  shift
  cd "$pkg" && exec swift test --jobs 4 "$@"
fi
stage="$(mktemp -d "${TMPDIR:-/tmp}/relay-browser-kit.XXXX")"
trap 'rm -rf "$stage"' EXIT
rsync -a --exclude .build --exclude .swiftpm "$pkg/" "$stage/"
cd "$stage"
git init -q
git add -A
git -c user.name=relay -c user.email=relay@localhost commit -qm "RelayBrowserKit $(git -C "$here" rev-parse --short HEAD)"
exec ~/.local/bin/mojo-run -C "$stage" -- env DEVELOPER_DIR="${RELAY_KIT_DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift test --jobs 4 "$@"
