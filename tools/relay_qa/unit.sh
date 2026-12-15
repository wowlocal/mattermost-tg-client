#!/bin/bash
# Unit and contract suites for a commit -> ~/relay-builds/qa/evidence/<commit>/unit.json (the gate reads it).
#   tools/relay_qa/unit.sh [<worktree>] [--suites browserkit,homewidgetkit,hermes,plugin,appscore,synccore,agentsession]
#   (default: all)
# The worktree's HEAD is the commit; uncommitted changes to anything but tools/relay_qa and docs refuse (the result
# would not describe the commit). Swift packages run on Mojo (mojo-run), Python here, Go in Docker (OrbStack).
set -uo pipefail
wt="$(cd "${1:-$(dirname "$0")/../..}" && pwd)"
suites="browserkit,homewidgetkit,hermes,plugin,appscore,synccore,agentsession"
[ "${2:-}" = "--suites" ] && suites="$3"
cd "$wt"
commit=$(git rev-parse HEAD)
dirty=$(git status --porcelain -- . ':!tools/relay_qa' ':!docs' ':!tools/relay-release-gate.sh' | head -3)
if [ -n "$dirty" ]; then echo "unit.sh: $wt has uncommitted changes:"; echo "$dirty"; exit 2; fi
out="${RELAY_QA_HOME:-$HOME/relay-builds/qa}/evidence/$commit"
mkdir -p "$out/unit-logs"
json="["
sep=""
run_suite() {  # name, command...
  local name=$1; shift
  local log="$out/unit-logs/$name.log"
  local t0=$(date +%s)
  ( "$@" ) > "$log" 2>&1
  local rc=$?
  local summary
  summary=$(grep -aE "Test run with|Executed [0-9]+ tests|^Ran [0-9]+ tests|^OK|[0-9]+ passed|^ok |FAIL|PASS" "$log" | tail -1 | tr -d '"\\' | tr '\t' ' ' | LC_ALL=C tr -cd '[:print:]' | cut -c1-120)
  local status=pass; [ $rc -ne 0 ] && status=fail
  echo "  $name: $status ($summary)"
  json="$json$sep{\"name\":\"$name\",\"status\":\"$status\",\"rc\":$rc,\"seconds\":$(( $(date +%s) - t0 )),\"summary\":\"$summary\",\"log\":\"$log\"}"
  sep=","
}
echo "unit suites for $commit:"
browserkit() {
  # As tools/relay-browser-kit-test.sh, but with Mojo's full Xcode: its Command Line Tools (macOS 27.2 SDK, 2026-12-14)
  # lack swift-testing's TestingMacros plugin ("external macro implementation type ... could not be found").
  local stage; stage="$(mktemp -d "${TMPDIR:-/tmp}/relay-browser-kit.XXXX")"
  rsync -a --exclude .build --exclude .swiftpm "$wt/submodules/RelayBrowserKit/" "$stage/"
  (cd "$stage" && git init -q && git add -A && git -c user.name=relay -c user.email=relay@localhost commit -qm kit)
  ~/.local/bin/mojo-run -C "$stage" -- /bin/bash -lc 'set -o pipefail; export DEVELOPER_DIR=$HOME/Applications/Xcode.app/Contents/Developer; swift test --jobs 4 2>&1 | tail -40'
  local rc=$?; rm -rf "$stage"; return $rc
}
# RelayHomeWidgetKit (docs/relay-home-widgets.md): Foundation only, `swift test` on Mojo like RelayBrowserKit; its
# vectors are a copy of the server's home-vectors.json.
homewidgetkit() {
  local stage; stage="$(mktemp -d "${TMPDIR:-/tmp}/relay-home-widget-kit.XXXX")"
  rsync -a --exclude .build --exclude .swiftpm "$wt/submodules/RelayHomeWidgetKit/" "$stage/"
  (cd "$stage" && git init -q && git add -A && git -c user.name=relay -c user.email=relay@localhost commit -qm kit)
  ~/.local/bin/mojo-run -C "$stage" -- /bin/bash -lc 'set -o pipefail; export DEVELOPER_DIR=$HOME/Applications/Xcode.app/Contents/Developer; swift test --jobs 4 2>&1 | tail -40'
  local rc=$?; rm -rf "$stage"; return $rc
}
# The Swift packages that need UIKit (RelayAppsCore, RelayAgentSession) test as Mac Catalyst with Xcode on Mojo; the
# whole checkout goes (they reach sibling packages by path). MattermostSyncCore is a macOS package (swift test).
catalyst() {  # package dir, scheme
  ~/.local/bin/mojo-run -C "$wt" -- /bin/bash -lc "set -o pipefail; export DEVELOPER_DIR=\$HOME/Applications/Xcode.app/Contents/Developer; cd submodules/$1 && xcodebuild test -scheme $2 -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath /tmp/relay-unit-$2-\$\$ 2>&1 | grep -aE 'swift:[0-9]+:[0-9]+: error|Executed [0-9]+ tests|TEST SUCCEEDED|TEST FAILED|failed \\(|error:' | tail -40"
}
# RelayAgentSession needs UIKit's application (WKWebView pages): it tests on an iOS simulator on Mojo, the iPhone 17
# 38AEBB2B kept for unit runs (booted by xcodebuild, shut down after).
UNIT_SIM=${RELAY_UNIT_SIM:-38AEBB2B-95F2-477C-B58B-ABAA0866F9B0}
agentsession() {
  ~/.local/bin/mojo-run -C "$wt" -- /bin/bash -lc "set -o pipefail; export DEVELOPER_DIR=\$HOME/Applications/Xcode.app/Contents/Developer; cd submodules/RelayAgentSession && xcodebuild test -scheme RelayAgentSession -destination 'platform=iOS Simulator,id=$UNIT_SIM' -derivedDataPath /tmp/relay-unit-RelayAgentSession-\$\$ 2>&1 | grep -aE 'swift:[0-9]+:[0-9]+: error|Executed [0-9]+ tests|TEST SUCCEEDED|TEST FAILED|error:' | tail -40; rc=\$?; \$DEVELOPER_DIR/usr/bin/simctl shutdown $UNIT_SIM >/dev/null 2>&1; exit \$rc"
}
synccore() {
  ~/.local/bin/mojo-run -C "$wt" -- /bin/bash -lc 'set -o pipefail; export DEVELOPER_DIR=$HOME/Applications/Xcode.app/Contents/Developer; cd submodules/MattermostSyncCore && swift test --jobs 4 2>&1 | grep -av "Test run with 0 tests" | tail -40'
}
case ",$suites," in *,browserkit,*) run_suite RelayBrowserKit browserkit ;; esac
case ",$suites," in *,homewidgetkit,*) run_suite RelayHomeWidgetKit homewidgetkit ;; esac
case ",$suites," in *,hermes,*) run_suite hermes-relay-browser bash -c "cd tools/hermes-relay-browser && python3 -m unittest discover -s tests -p \"test_*.py\" 2>&1" ;; esac
case ",$suites," in *,plugin,*) run_suite relay-browser-plugin bash -c "cd infra/relay-browser && docker run --rm -v \"\$PWD\":/src -v $HOME/relay-builds/go-mod-cache:/go/pkg/mod -w /src golang:1.25 go test ./... 2>&1" ;; esac
case ",$suites," in *,appscore,*) run_suite RelayAppsCore catalyst RelayApps RelayApps ;; esac
case ",$suites," in *,synccore,*) run_suite MattermostSyncCore synccore ;; esac
case ",$suites," in *,agentsession,*) run_suite RelayAgentSession agentsession ;; esac
json="$json]"
printf '{"commit":"%s","worktree":"%s","at":"%s","suites":%s}\n' "$commit" "$wt" "$(date +%Y-%m-%dT%H:%M:%S)" "$json" > "$out/unit.json"
python3 -c "import json,sys; d=json.load(open('$out/unit.json')); sys.exit(0 if all(s['status']=='pass' for s in d['suites']) else 1)"
