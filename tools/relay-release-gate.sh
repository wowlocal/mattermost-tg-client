#!/bin/bash
# Relay release gate: refuses a release unless the exact commit has its evidence (docs/relay-pipeline.md, stage 6).
#   tools/relay-release-gate.sh <branch|commit> [--platform ios|android|server] [--tier T0|T1|T2] [--spec docs/x.md]
#       [--area browser] [--base <last released commit>] [--carry-from <commit>] [--waive BUG-ID=reason]
#       [--allow-pending android] [--simulator-smoke-ok]
# On success prints and writes ~/relay-builds/qa/evidence/<commit>/release-note-tested.md («Что проверено»).
exec /usr/bin/python3 "$(cd "$(dirname "$0")" && pwd)/relay_qa/gate.py" "$@"
