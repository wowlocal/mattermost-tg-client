#!/bin/sh
# Builds the Mac tier's engine: the app's agent driver (submodules/RelayAgentBrowser) for macOS as a static library,
# then macwk_engine linked with it. Output: $MACWK_OUT (default ~/relay-builds/cloudhandoff-cloud)/macwk_engine.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${MACWK_OUT:-$HOME/relay-builds/cloudhandoff-cloud}"
mkdir -p "$out/driver"
cd "$out/driver"
xcrun swiftc -O -target arm64-apple-macos15 -swift-version 5 -module-name RelayAgentBrowser -emit-library -static -emit-module \
  -parse-as-library -o libRelayAgentBrowser.a $(find "$repo/submodules/RelayAgentBrowser/Sources/RelayAgentBrowser" -name '*.swift')
cd "$out"
xcrun swiftc -O -target arm64-apple-macos15 -swift-version 5 -parse-as-library -I "$out/driver" -L "$out/driver" -lRelayAgentBrowser \
  "$here/macwk_engine.swift" -o "$out/macwk_engine"
echo "$out/macwk_engine"
