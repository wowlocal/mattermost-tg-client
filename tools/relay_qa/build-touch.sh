#!/bin/bash
# Build the optional portrait input helper on Mojo. AXe 1.8 supplies the runtime frameworks.
# IDB_CHECKOUT_DIR points to the matching IDB checkout on Mojo (see docs/relay-pipeline.md).
set -euo pipefail
umask 077
hostname
[[ "$(hostname -s)" == Mojos-MacBook-Pro ]] || { echo "Run on Mojo using mojo-run." >&2; exit 1; }
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-$HOME/Applications/Xcode.app/Contents/Developer}"
root="$HOME/relay-builds/relay-qa"
headers="${IDB_CHECKOUT_DIR:?Set IDB_CHECKOUT_DIR to the IDB checkout for AXe 1.8}/PrivateHeaders"
[[ -d "$headers/CoreSimulator" ]] || { echo "Missing CoreSimulator headers" >&2; exit 1; }
libdir="$root/axe/bundled/Frameworks"
dest="${1:-$root/bin/relay-touch}"
mkdir -p "$(dirname "$dest")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Some copies of AXe contain the complete Versions/A directories but no framework links.
# Build against an isolated copy and load the unmodified binaries from AXe's installation.
for f in "$libdir"/*.framework; do
    name="$(basename "$f")"
    target="$tmp/$name"
    mkdir -p "$target/Versions"
    ditto "$f/Versions/A" "$target/Versions/A"
    ln -s A "$target/Versions/Current"
    for member in Headers Modules Resources "${name%.framework}"; do
        ln -s "Versions/Current/$member" "$target/$member"
    done
done
# Swift 6.4 rebuilds AXe's 6.3 interface. The module names shadow the identically named classes.
for file in "$tmp"/FBSimulatorControl.framework/Modules/FBSimulatorControl.swiftmodule/arm64*.swiftinterface; do
    sed -i '' 's/FBSimulatorControl[.]//g;s/IOSurface[.]IOSurface/IOSurface/g' "$file"
done
includes=(-I "$headers")
for dir in "$headers"/*; do includes+=(-I "$dir"); done
nice -n 10 xcrun swiftc -swift-version 5 -parse-as-library -j 5 -target arm64-apple-macosx14.0 \
    -F "$tmp" "${includes[@]}" -framework FBControlCore -framework FBSimulatorControl -framework XCTestBootstrap \
    -Xlinker -rpath -Xlinker "$libdir" RelayTouch.swift -o "$tmp/relay-touch"
mv "$tmp/relay-touch" "$dest"
shasum -a 256 "$dest"
