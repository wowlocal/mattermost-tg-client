#!/bin/bash
# The Relay Lab's dual-build check: the shared packages are one source tree built twice, by SwiftPM/Xcode for the
# Lab and by Bazel for Relay. Run it after changing anything under submodules/RelayApps, submodules/RelayAgentBrowser,
# submodules/RelayAgentSession or RelayLab.
#
#   tools/relay-lab-check.sh            # 1-5 below (about a minute warm)
#
# 1. Telegram-free core: the core directories import only Apple frameworks and the shared packages (an allowlist), and
#    no `#if canImport` guards anything but those (Telegram code goes in Relay's adapters: Sources/RelayApps,
#    Sources/RelayAgentSessionRelay).
# 2. One directory per target: every Swift file under submodules/RelayApps/Sources and
#    submodules/RelayAgentSession/Sources is in exactly one target's directory, the BUILD globs are those directories,
#    and the module settings match (-warnings-as-errors, Swift 5).
# 3. `swift build` of RelayAgentBrowser, RelayAppsCore and RelayAgentSession for the iOS simulator (Xcode's toolchain).
# 4. `xcodebuild` of the Lab (RelayLab/project.yml through xcodegen).
# 5. RelayAppsCore's unit tests (submodules/RelayApps/Tests: the manifest, the tab's layout) on Mac Catalyst, so no
#    simulator is needed.
# Not run here: Relay's Bazel build, which must pass too (it compiles the same files as //submodules/RelayApps:RelayAppsCore
# and //submodules/RelayAgentSession:RelayAgentSession, and the adapters //submodules/RelayApps:RelayApps and
# //submodules/RelayAgentSession:RelayAgentSessionRelay). From the integration checkout:
#   RELAY_CONTINUE_ON_ERROR=1 ./build-agent-browser-sim.sh     (or the Make.py build in CLAUDE.md)
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
scratch="${RELAY_LAB_CHECK_SCRATCH:-$root/RelayLab/.build/check}"
failed=0
fail() { echo "FAIL $*"; failed=1; }
pass() { echo "PASS $*"; }

# 1. Imports.
core_dirs=(submodules/RelayApps/Sources/RelayAppsCore submodules/RelayAgentBrowser/Sources submodules/RelayAgentSession/Sources/RelayAgentSession RelayLab/Sources)
allowed="Foundation UIKit AppKit WebKit CryptoKit CoreGraphics QuartzCore Security os Dispatch RelayAgentBrowser RelayAppsCore RelayAgentSession MattermostKit RelayCloudHandoff RelayBrowserKit"
bad=""
for module in $(grep -rhoE '^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+((class|struct|enum|protocol|func|var|let|typealias)[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*' --include='*.swift' "${core_dirs[@]}" | awk '{print $NF}' | sort -u); do
  [[ " $allowed " == *" $module "* ]] || bad="$bad $module"
done
if [ -n "$bad" ]; then
  fail "core imports outside the allowlist: $(echo $bad)"
  for module in $bad; do grep -rnE "import[[:space:]]+([a-z]+[[:space:]]+)?$module\b" --include='*.swift' "${core_dirs[@]}" | sed 's/^/     /'; done
else
  pass "core directories import only: $allowed"
fi
# A platform guard (`canImport(UIKit)`) is fine; a guard around anything else would be a Telegram bit in hiding.
guarded=""
for module in $(grep -rhoE 'canImport\([A-Za-z_][A-Za-z0-9_]*\)' --include='*.swift' "${core_dirs[@]}" | sed -E 's/canImport\((.*)\)/\1/' | sort -u); do
  [[ " $allowed " == *" $module "* ]] || guarded="$guarded $module"
done
if [ -n "$guarded" ]; then
  fail "#if canImport of a non-Apple module in core (Telegram code belongs in Sources/RelayApps or Sources/RelayAgentSessionRelay):$guarded"
else
  pass "no #if canImport of a non-Apple module in core"
fi

# 2. One directory per target, matching settings.
stray=$(find submodules/RelayApps/Sources -name '*.swift' -not -path 'submodules/RelayApps/Sources/RelayAppsCore/*' -not -path 'submodules/RelayApps/Sources/RelayApps/*')
[ -z "$stray" ] && pass "every RelayApps source is in Sources/RelayAppsCore or Sources/RelayApps" || fail "sources outside a target directory: $stray"
grep -q 'srcs = glob(\["Sources/RelayAppsCore/\*\*/\*.swift"\])' submodules/RelayApps/BUILD \
  && grep -q 'srcs = glob(\["Sources/RelayApps/\*\*/\*.swift"\])' submodules/RelayApps/BUILD \
  && pass "BUILD globs: one directory per target (nothing compiles twice)" || fail "submodules/RelayApps/BUILD globs are not Sources/RelayAppsCore/** and Sources/RelayApps/**"
grep -q 'path: "Sources/RelayAppsCore"' submodules/RelayApps/Package.swift && grep -q -- '-warnings-as-errors' submodules/RelayApps/Package.swift \
  && grep -q 'swiftLanguageVersions: \[.v5\]' submodules/RelayApps/Package.swift \
  && pass "Package.swift: RelayAppsCore at Sources/RelayAppsCore, -warnings-as-errors, Swift 5" || fail "submodules/RelayApps/Package.swift does not mirror the BUILD target"
# The agent session: core (RelayAgentSession) and Relay's adapter (RelayAgentSessionRelay), the same way.
stray=$(find submodules/RelayAgentSession/Sources -name '*.swift' -not -path 'submodules/RelayAgentSession/Sources/RelayAgentSession/*' -not -path 'submodules/RelayAgentSession/Sources/RelayAgentSessionRelay/*')
[ -z "$stray" ] && pass "every RelayAgentSession source is in Sources/RelayAgentSession or Sources/RelayAgentSessionRelay" || fail "sources outside a target directory: $stray"
grep -q 'srcs = glob(\["Sources/RelayAgentSession/\*\*/\*.swift"\])' submodules/RelayAgentSession/BUILD \
  && grep -q 'srcs = glob(\["Sources/RelayAgentSessionRelay/\*\*/\*.swift"\])' submodules/RelayAgentSession/BUILD \
  && [ "$(grep -c -- '"-warnings-as-errors"' submodules/RelayAgentSession/BUILD)" -eq 2 ] \
  && pass "RelayAgentSession BUILD globs: one directory per target, both -warnings-as-errors" || fail "submodules/RelayAgentSession/BUILD globs are not Sources/RelayAgentSession/** and Sources/RelayAgentSessionRelay/** (or lack -warnings-as-errors)"
grep -q 'path: "Sources/RelayAgentSession"' submodules/RelayAgentSession/Package.swift && grep -q -- '-warnings-as-errors' submodules/RelayAgentSession/Package.swift \
  && grep -q 'swiftLanguageVersions: \[.v5\]' submodules/RelayAgentSession/Package.swift \
  && pass "Package.swift: RelayAgentSession at Sources/RelayAgentSession, -warnings-as-errors, Swift 5" || fail "submodules/RelayAgentSession/Package.swift does not mirror the BUILD target"
# TelegramUI no longer holds the session: it reaches it only through the adapter's install.
leftover=$(ls submodules/TelegramUI/Sources/RelayAgent*.swift submodules/TelegramUI/Sources/RelayBrowsingContext.swift 2>/dev/null)
[ -z "$leftover" ] && pass "TelegramUI has no agent-session sources (they are in submodules/RelayAgentSession)" || fail "agent-session sources back in TelegramUI: $leftover"

# 3. SwiftPM, iOS simulator.
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
for package in RelayAgentBrowser RelayApps RelayAgentSession; do
  start=$(date +%s)
  out=$(cd "submodules/$package" && xcrun swift build --sdk "$sdk" --triple arm64-apple-ios15.0-simulator --scratch-path "$scratch/$package" 2>&1)
  if [ $? -eq 0 ]; then
    pass "swift build $package (iOS 15 simulator) in $(( $(date +%s) - start )) s"
  else
    fail "swift build $package"
    echo "$out" | sed 's/\x1b\[[0-9;]*m//g' | grep -E "error:" | sort -u | head -20 | sed 's/^/     /'
  fi
done

# 4. The Lab.
start=$(date +%s)
(cd RelayLab && xcodegen generate --quiet) || fail "xcodegen"
out=$(xcodebuild -project RelayLab/RelayLab.xcodeproj -scheme RelayLab -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$scratch/DerivedData" build 2>&1)
if [ $? -eq 0 ]; then
  pass "xcodebuild RelayLab in $(( $(date +%s) - start )) s"
else
  fail "xcodebuild RelayLab"
  echo "$out" | sed 's/\x1b\[[0-9;]*m//g' | grep -E "error:" | sort -u | head -20 | sed 's/^/     /'
fi

# 5. RelayAppsCore's unit tests, Mac Catalyst.
start=$(date +%s)
out=$(cd submodules/RelayApps && xcodebuild test -scheme RelayApps -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath "$scratch/DerivedData-tests" 2>&1)
if [ $? -eq 0 ]; then
  pass "RelayAppsCore tests (Mac Catalyst): $(echo "$out" | grep -E "Executed [0-9]+ tests" | tail -1 | sed -E 's/^[[:space:]]*//; s/ in .*//') in $(( $(date +%s) - start )) s"
else
  fail "RelayAppsCore tests (Mac Catalyst)"
  echo "$out" | sed 's/\x1b\[[0-9;]*m//g' | grep -E "error:|failed" | sort -u | head -20 | sed 's/^/     /'
fi

echo "NOTE Relay's Bazel build is required as well (not run here): RELAY_CONTINUE_ON_ERROR=1 ./build-agent-browser-sim.sh"
[ $failed -eq 0 ] && echo "relay-lab-check: ok" || echo "relay-lab-check: FAILED"
exit $failed
