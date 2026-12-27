#!/bin/sh
# Background tabs smoke, MacBook side: a dedicated clone of the signed-in Relay sim (concurrent work uses the source),
# this worktree's simulator build copied over the installed bundle (data kept), launched.
SRC=${SRC:-02F21D31-68E5-4B97-90C2-C3237A201E61}
NAME=Relay-BgTabs
BUNDLE=org.relaychat.Relay
IPA=${IPA:-$PWD/bazel-bin/Telegram/Telegram.ipa}
U=$(xcrun simctl list devices | grep "$NAME (" | grep -oE "[0-9A-F-]{36}" | head -1)
if [ -z "$U" ]; then
  state=$(xcrun simctl list devices | grep "$SRC" | grep -oE "\((Booted|Shutdown)\)")
  [ "$state" = "(Shutdown)" ] || { echo "source sim $SRC is $state: not cloning a running sim"; exit 2; }
  U=$(xcrun simctl clone "$SRC" "$NAME") || exit 3
fi
echo "UDID=$U"
xcrun simctl boot "$U" 2>/dev/null
xcrun simctl bootstatus "$U" -b >/dev/null 2>&1
STAGE=$(mktemp -d)
unzip -q -o "$IPA" -d "$STAGE" || exit 4
APP="$STAGE/Payload/Telegram.app"
DEST=$(xcrun simctl get_app_container "$U" "$BUNDLE" app 2>/dev/null)
[ -x "$APP/Telegram" ] || { echo "no app in $IPA"; exit 5; }
xcrun simctl terminate "$U" "$BUNDLE" 2>/dev/null
if [ -n "$DEST" ]; then rm -rf "$DEST" && cp -Rp "$APP" "$DEST"; else xcrun simctl install "$U" "$APP"; fi
xcrun simctl launch "$U" "$BUNDLE"
rm -rf "$STAGE"
