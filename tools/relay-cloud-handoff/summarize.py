#!/usr/bin/env python3
"""Summarises the integrated runs (run_cases.py / run_auto.py results) as JSON for the report page and as Markdown for
the design doc: per platform, set and direction, the outcome counts and every row that did not pass, with its detail.

    summarize.py [--results ~/relay-builds/cloudhandoff-cloud/results] [--json out.json] [--md out.md]
"""
import argparse
import json
from pathlib import Path

RUNS = [
    # (platform, set, direction, results file, build): the build each set last ran on; later fixes on the same
    # branch are named in the report where they touch that set.
    ("iOS", "lab", "pcp", "ios-pcp.json", "73e633ca13"), ("iOS", "lab", "cpc", "ios-cpc-fin.json", "afbbad5fae"),
    ("iOS", "beds", "both", "ios-real-fin.json", "afbbad5fae"), ("iOS", "sites", "both", "ios-extra-fin.json", "afbbad5fae"),
    ("Android", "lab", "pcp", "android-pcp.json", "7533665f3"), ("Android", "lab", "cpc", "android-cpc-fin.json", "d751018cf"),
    ("Android", "beds", "both", "android-real-fin.json", "d751018cf"),
    ("Android", "sites", "both", "android-extra-fin.json", "d751018cf"),
]


def load(path):
    try:
        return json.loads(path.read_text())
    except Exception:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results", default=str(Path.home() / "relay-builds/cloudhandoff-cloud/results"))
    ap.add_argument("--json")
    ap.add_argument("--md")
    a = ap.parse_args()
    base = Path(a.results)
    out = []
    for plat, set_, direction, name, build in RUNS:
        rows = load(base / name)
        if not isinstance(rows, list):
            continue
        for d in sorted({r.get("dir") for r in rows}):
            sel = [r for r in rows if r.get("dir") == d]
            counts = {}
            for r in sel:
                counts[r["outcome"]] = counts.get(r["outcome"], 0) + 1
            commit = [r["hide_to_commit_s"] for r in sel if isinstance(r.get("hide_to_commit_s"), (int, float))]
            cloud = [r["hide_to_first_cloud_result_s"] for r in sel if r.get("outcome") == "pass" and isinstance(r.get("hide_to_first_cloud_result_s"), (int, float))]
            med = lambda xs: sorted(xs)[len(xs) // 2] if xs else None
            out.append({"platform": plat, "set": set_, "dir": d, "build": build, "total": len(sel), "counts": counts,
                        "median_hide_to_commit_s": med(commit), "median_hide_to_cloud_result_s": med(cloud),
                        "rows": [{"case": r["case"], "outcome": r["outcome"], "detail": str(r.get("detail") or "")[:200]} for r in sel]})
    if a.json:
        Path(a.json).write_text(json.dumps(out, indent=1))
    lines = ["| Platform | Set | Direction | Build | Cases | pass | guarded | n/a | fail | median hide→commit | median hide→cloud result |",
             "|---|---|---|---|---|---|---|---|---|---|---|"]
    for g in out:
        c = g["counts"]
        lines.append(f"| {g['platform']} | {g['set']} | {g['dir']} | {g['build']} | {g['total']} | {c.get('pass', 0)} | {c.get('guarded', 0)} | "
                     f"{c.get('n/a', 0)} | {c.get('fail', 0)} | {g['median_hide_to_commit_s'] or '-'} s | {g['median_hide_to_cloud_result_s'] or '-'} s |")
    lines.append("")
    for g in out:
        bad = [r for r in g["rows"] if r["outcome"] != "pass"]
        if bad:
            lines.append(f"**{g['platform']} {g['set']} {g['dir']}, not passing:** " +
                         "; ".join(f"`{r['case']}` {r['outcome']} ({r['detail']})" for r in bad))
            lines.append("")
    md = "\n".join(lines)
    if a.md:
        Path(a.md).write_text(md)
    print(md)


if __name__ == "__main__":
    main()
