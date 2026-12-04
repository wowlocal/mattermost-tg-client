#!/bin/bash
# The driving eval end to end (docs/relay-agent-driving.md, "Eval"): builds, serves the fixtures, runs the harness over
# the corpus in chunks of 15 entries (one process each: a process that has loaded ~50 pages stops rendering new ones),
# and scores.
#
#   tools/relay-agent-driving-eval/run.sh OUT_DIR [--only ids-or-categories] [--concurrency 4]
#
# OUT (binaries) defaults to ~/relay-builds/relay-driving, else set OUT=… ; BEFORE_REV as build.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dest="$1"; shift
only=""; conc=4
while [ $# -gt 0 ]; do
  case "$1" in
    --only) only="$2"; shift 2 ;;
    --concurrency) conc="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
bin="${OUT:-$HOME/relay-builds/relay-driving}"
OUT="$bin" "$here/build.sh" >/dev/null
if ! curl -s -o /dev/null http://127.0.0.1:8917/asc-people.html; then
  (cd "$here/fixtures" && nohup python3 -m http.server 8917 --bind 127.0.0.1 >/dev/null 2>&1 &)
  sleep 1
fi
ids=$(python3 - "$here/corpus.json" "$only" <<'PY'
import json, sys
corpus, only = json.load(open(sys.argv[1])), set(filter(None, sys.argv[2].split(",")))
print(" ".join(e["id"] for e in corpus if e["category"] != "calibration" and (not only or e["id"] in only or e["category"] in only)))
PY
)
set -- $ids
mkdir -p "$dest"
while [ $# -gt 0 ]; do
  chunk=""
  for _ in $(seq 1 15); do [ $# -gt 0 ] || break; chunk="$chunk,$1"; shift; done
  (cd "$here" && "$bin/harness" run --corpus corpus.json --only "${chunk#,}" --driver before="$bin/before.js" --driver after="$bin/after.js" \
     --actions fixtures/asc-people-actions.js --out "$dest" --concurrency "$conc") 2>&1 | grep -v "js error" || true
done
python3 "$here/score.py" "$dest" --bin "$bin" --draw --json "$dest/_score.json" --md "$dest/_score.md" | head -20
