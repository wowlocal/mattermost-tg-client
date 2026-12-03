#!/usr/bin/env python3
"""How well the macOS harness stands in for the simulator (docs/relay-agent-driving.md, "Mac versus simulator"): for
each page both ran, the agreement of the element lists the same driver produced (multiset Jaccard of kind + name),
and each side's recall against its own reference.

    agree.py MAC_RUN_DIR DEVICE_RUN_DIR [--mac-driver after] [--device-driver device] [--md OUT.md]
"""
import argparse
import json
from collections import Counter
from pathlib import Path


def items(rec, driver):
    els = ((rec.get("drivers") or {}).get(driver) or {}).get("snapshot", {}).get("elements") or []
    return Counter((e.get("kind"), (e.get("text") or e.get("hint") or "").strip().lower()[:30]) for e in els[:60])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mac")
    ap.add_argument("device")
    ap.add_argument("--mac-driver", default="after")
    ap.add_argument("--device-driver", default="device")
    ap.add_argument("--md")
    a = ap.parse_args()
    mac_score = json.loads((Path(a.mac) / "_score.json").read_text())
    dev_score = json.loads((Path(a.device) / "_score.json").read_text())
    mrow = {r["id"]: r for r in mac_score["sites"]}
    drow = {r["id"]: r for r in dev_score["sites"]}
    lines = ["| page | Mac listed | simulator listed | agreement | Mac recall | simulator recall |", "|---|---|---|---|---|---|"]
    agreements = []
    for pid in sorted(set(mrow) & set(drow)):
        m = json.loads((Path(a.mac) / f"{pid}.json").read_text())
        d = json.loads((Path(a.device) / f"{pid}.json").read_text())
        mi, di = items(m, a.mac_driver), items(d, a.device_driver)
        union = sum((mi | di).values())
        agree = sum((mi & di).values()) / union if union else 1.0
        md, dd = mrow[pid]["drivers"][a.mac_driver], drow[pid]["drivers"][a.device_driver]
        if md["targets"] and dd["targets"]:
            agreements.append(agree)
        lines.append(f"| {pid} | {sum(mi.values())} | {sum(di.values())} | {agree:.0%} | "
                     f"{md['found']}/{md['targets']} | {dd['found']}/{dd['targets']} |")
    agreements.sort()
    summary = (f"\n{len(agreements)} pages with targets on both: median agreement {agreements[len(agreements) // 2]:.0%}, "
               f"{sum(1 for x in agreements if x >= 0.95)} at 95% or more, {sum(1 for x in agreements if x >= 0.8)} at 80% or more."
               if agreements else "\nno common pages")
    text = "\n".join(lines) + summary
    if a.md:
        Path(a.md).write_text(text)
    print(text)


if __name__ == "__main__":
    main()
