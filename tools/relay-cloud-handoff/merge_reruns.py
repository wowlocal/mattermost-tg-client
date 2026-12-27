#!/usr/bin/env python3
"""Merges a rerun's rows into a run's results: each (case, dir) in the rerun replaces the run's row, and the replaced
row's outcome and detail are kept on it as `first_run` (the report says a case was rerun and why).

    merge_reruns.py RUN.json RERUN.json [--why "the bed was reset mid-run"]
"""
import argparse
import json
from pathlib import Path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run")
    ap.add_argument("rerun")
    ap.add_argument("--why", default="")
    a = ap.parse_args()
    run = json.loads(Path(a.run).read_text())
    rerun = json.loads(Path(a.rerun).read_text())
    old = {(r["case"], r.get("dir")): r for r in run}
    for r in rerun:
        o = old.get((r["case"], r.get("dir")))
        if o is not None:
            r["first_run"] = {"outcome": o["outcome"], "detail": o.get("detail")}
            if o["outcome"] != r["outcome"]:
                note = f"rerun; the first run was {o['outcome']}" + (f" ({a.why})" if a.why else "")
                r["detail"] = (str(r.get("detail") or "") + " " + f"[{note}]").strip()
    keys = {(r["case"], r.get("dir")) for r in rerun}
    merged = [r for r in run if (r["case"], r.get("dir")) not in keys]
    order = {k: i for i, k in enumerate((r["case"], r.get("dir")) for r in run)}
    merged = sorted(merged + rerun, key=lambda r: order.get((r["case"], r.get("dir")), 10**6))
    Path(a.run).write_text(json.dumps(merged, indent=1))
    for r in rerun:
        print(f"{r.get('dir')} {r['case']}: {r.get('first_run', {}).get('outcome')} -> {r['outcome']}")


if __name__ == "__main__":
    main()
