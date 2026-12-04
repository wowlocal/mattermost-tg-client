#!/usr/bin/env python3
"""Scores a harness run (docs/relay-agent-driving.md, "Eval"): recall of the reference's reachable targets per driver,
names, unsupported entries, size and time, per site and per category; the fixture cases one by one; and, with --draw,
screenshots with the reference drawn on (green: listed by the last driver, red: missed by it, amber: missed by the
first and listed by the last).

    score.py RUN_DIR [--bin ~/relay-builds/relay-driving] [--draw] [--md OUT.md] [--json OUT.json]
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
from collections import defaultdict
from pathlib import Path


SHOWN = 60
HELDOUT = {}
NAME_KEYS = ("ariaLabel", "labelledBy", "title", "svgTitle", "alt")


def area(b):
    return max(b["w"], 0.0) * max(b["h"], 0.0)


def iou(a, b):
    x1, y1 = max(a["x"], b["x"]), max(a["y"], b["y"])
    x2, y2 = min(a["x"] + a["w"], b["x"] + b["w"]), min(a["y"] + a["h"], b["y"] + b["h"])
    inter = max(0.0, x2 - x1) * max(0.0, y2 - y1)
    u = area(a) + area(b) - inter
    return inter / u if u > 0 else 0.0


def clusters(targets):
    """Reference targets whose boxes are the same control (a wrapper with a handler around a button with one):
    one cluster, counted once."""
    parent = list(range(len(targets)))

    def find(i):
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i
    for i in range(len(targets)):
        for j in range(i + 1, len(targets)):
            if iou(targets[i]["box"], targets[j]["box"]) >= 0.85:
                parent[find(i)] = find(j)
    groups = defaultdict(list)
    for i, t in enumerate(targets):
        groups[find(i)].append(t)
    return list(groups.values())


def render(bin_dir: Path, name: str, snaps: list) -> list[str]:
    exe = bin_dir / f"render-{name}"
    if not exe.exists():
        exe = bin_dir / "render-after"
    p = subprocess.run([str(exe)], input=json.dumps(snaps).encode(), capture_output=True, check=True)
    return json.loads(p.stdout)


def score_site(rec: dict, name: str, gt_by_id: dict, groups: list, rendered: str):
    """By effect (docs/relay-agent-driving.md, "Eval"): each listed element is credited with the innermost reference
    target on the chain from the node a tap on it is dispatched to, up. One target per element; a target hit by
    several elements counts once (the others are duplicates)."""
    d = rec["drivers"].get(name) or {}
    snap = d.get("snapshot") or {}
    # What the model reads: the executor renders the first 60 (PageSnapshot.modelDescription maxElements).
    elements = (snap.get("elements") or [])[:SHOWN]
    mapping = {m["ref"]: m for m in (d.get("map") or []) if m}
    target_of = {t["id"]: gi for gi, g in enumerate(groups) for t in g}
    hit_groups = {}
    unsupported = duplicates = unnamed = unnamed_unhinted = 0
    for e in elements:
        m = mapping.get(e["ref"])
        label = (e.get("text") or e.get("placeholder") or "").strip()
        if not label:
            unnamed += 1
            if not (e.get("hint") or "").strip():
                unnamed_unhinted += 1
        chain = (m or {}).get("chain")
        if chain is None and m:
            # An old record (before the chain existed): the element and its ancestors.
            chain = [[m["self"], 0]] if m.get("self") else []
            chain += [[a, i + 1] for i, a in enumerate(m.get("anc", []))]
        chain = chain or []
        if not any(gid in gt_by_id and depth <= 3 for gid, depth in chain):
            unsupported += 1
        credited = next((target_of[gid] for gid, _ in chain if gid in target_of), None)
        if credited is None:
            continue
        if credited in hit_groups:
            duplicates += 1
            continue
        hit_groups[credited] = label or (e.get("hint") or "")
    found = [g for gi, g in enumerate(groups) if gi in hit_groups]
    named = [g for gi, g in enumerate(groups) if hit_groups.get(gi)]
    custom = [g for g in groups if not any(set(t["signals"]) & {"native", "aria"} for t in g)]
    custom_found = [g for g in custom if g in found]
    icon = [g for g in groups if all(t.get("iconOnly") for t in g)]
    icon_found = [g for g in icon if g in found]
    icon_named = [g for g in icon_found if g in named]
    nameable = [g for g in icon if any(any(t["names"].get(k) for k in NAME_KEYS) for t in g)]
    nameable_found = [g for g in nameable if g in found]
    nameable_named = [g for g in nameable_found if g in named]
    return {
        "targets": len(groups), "found": len(found), "listed": len(elements), "unsupported": unsupported,
        "duplicates": duplicates, "unnamed": unnamed, "unnamedUnhinted": unnamed_unhinted,
        "icon": len(icon), "iconFound": len(icon_found), "iconNamed": len(icon_named),
        "custom": len(custom), "customFound": len(custom_found),
        "nameable": len(nameable), "nameableFound": len(nameable_found), "nameableNamed": len(nameable_named),
        "chars": len(rendered), "tokens": round(len(rendered) / 4), "ms": round(d.get("ms", 0), 1),
        "matched": sorted(t["id"] for g in found for t in g),
        "missed": [g[0]["id"] for g in groups if g not in found],
    }


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("run")
    ap.add_argument("--bin", default=os.path.expanduser("~/relay-builds/relay-driving"))
    ap.add_argument("--draw", action="store_true")
    ap.add_argument("--md")
    ap.add_argument("--json")
    a = ap.parse_args()
    run, bin_dir = Path(a.run), Path(a.bin)
    corpus = Path(__file__).resolve().parent / "corpus.json"
    HELDOUT.update({e["id"]: True for e in json.loads(corpus.read_text()) if e.get("heldout")})
    sites = []
    for f in sorted(run.glob("*.json")):
        if f.name.startswith("_"):
            continue
        rec = json.loads(f.read_text())
        if not isinstance(rec.get("gt"), dict) or "drivers" not in rec or rec.get("category") == "calibration":
            continue
        sites.append(rec)
    names = []
    for rec in sites:
        for n in rec["drivers"]:
            if n not in names:
                names.append(n)
    # "before" first, "after" last (the drawn screenshots compare the first with the last).
    names.sort(key=lambda n: (n != "before", n == "after", n))
    # Render every driver's snapshots with its own PageSnapshot (one process per driver).
    rendered = {}
    for n in names:
        snaps = [(rec["drivers"].get(n) or {}).get("snapshot") or {} for rec in sites]
        for rec, text in zip(sites, render(bin_dir, n, snaps)):
            rendered[(rec["id"], n)] = text
    rows = []
    for rec in sites:
        gt = rec["gt"]["elements"]
        gt_by_id = {g["id"]: g for g in gt}
        groups = clusters([g for g in gt if g["target"]])
        stable = None
        if rec.get("gt2Targets") is not None:
            first = [g["box"] for g in gt if g["target"]]
            second = rec["gt2Targets"]
            def covered(a, b):
                return sum(1 for x in a if any(iou(x, y) >= 0.7 for y in b)) / max(len(a), 1)
            stable = min(covered(first, second), covered(second, first)) >= 0.85
        row = {"id": rec["id"], "category": rec["category"], "url": rec["url"], "finalURL": rec.get("finalURL"), "stable": stable,
               "heldout": bool(rec.get("heldout") or HELDOUT.get(rec["id"])),
               "crossFrames": len(rec["gt"].get("crossFrames", [])), "canvases": rec["gt"].get("canvases", 0),
               "loadError": rec.get("loadError"), "drivers": {}}
        for n in names:
            row["drivers"][n] = score_site(rec, n, gt_by_id, groups, rendered[(rec["id"], n)])
        cases = {}
        for g in gt:
            if g.get("dataCase"):
                cases[g["dataCase"]] = {n: (g["id"] in row["drivers"][n]["matched"]) for n in names}
        if cases:
            row["cases"] = cases
        if isinstance(rec.get("actions"), dict):
            row["actions"] = rec["actions"]
        row["missedDetail"] = [{k: gt_by_id[i].get(k) for k in ("id", "tag", "role", "signals", "names", "box", "shadow", "frame")}
                               for i in row["drivers"][names[-1]]["missed"]]
        rows.append(row)
        if a.draw and (run / f"{rec['id']}.png").exists():
            first, last = names[0], names[-1]
            boxes = []
            for g in groups:
                ids = {t["id"] for t in g}
                in_last = bool(ids & set(row["drivers"][last]["matched"]))
                in_first = bool(ids & set(row["drivers"][first]["matched"]))
                color = "#20a040" if in_last and in_first else ("#ff9f0a" if in_last else "#ff2d2d")
                boxes.append(dict(g[0]["box"], color=color, label=""))
            bf = run / f"_{rec['id']}-boxes.json"
            bf.write_text(json.dumps(boxes))
            subprocess.run([str(bin_dir / "harness"), "draw", str(run / f"{rec['id']}.png"), str(bf), str(run / f"{rec['id']}-scored.png")])
    summary = aggregate(rows, names)
    if a.json:
        Path(a.json).write_text(json.dumps({"drivers": names, "sites": rows, "summary": summary}, indent=1))
    md = table(rows, names, summary)
    if a.md:
        Path(a.md).write_text(md)
    print(md)


def aggregate(rows, names):
    cats = defaultdict(list)
    for r in rows:
        cats[r["category"]].append(r)
    cats["ALL"] = rows
    cats["ALL tuning"] = [r for r in rows if not r.get("heldout")]
    cats["ALL held-out"] = [r for r in rows if r.get("heldout")]
    out = {}
    for c, rs in cats.items():
        rs = [r for r in rs if r["drivers"][names[0]]["targets"] > 0]
        if not rs:
            continue
        out[c] = {"sites": len(rs)}
        for n in names:
            ds = [r["drivers"][n] for r in rs]
            t = sum(d["targets"] for d in ds)
            out[c][n] = {
                "recallMicro": sum(d["found"] for d in ds) / max(t, 1),
                "recallMacro": sum(d["found"] / d["targets"] for d in ds) / len(ds),
                "iconRecall": sum(d["iconFound"] for d in ds) / max(sum(d["icon"] for d in ds), 1),
                "iconNamed": sum(d["iconNamed"] for d in ds) / max(sum(d["iconFound"] for d in ds), 1),
                "customRecall": sum(d["customFound"] for d in ds) / max(sum(d["custom"] for d in ds), 1),
                "custom": sum(d["custom"] for d in ds),
                "nameableNamed": sum(d["nameableNamed"] for d in ds) / max(sum(d["nameableFound"] for d in ds), 1),
                "unnamedPerSite": sum(d["unnamed"] for d in ds) / len(ds),
                "unhintedPerSite": sum(d["unnamedUnhinted"] for d in ds) / len(ds),
                "precision": 1 - sum(d["unsupported"] for d in ds) / max(sum(d["listed"] for d in ds), 1),
                "duplicates": sum(d["duplicates"] for d in ds) / max(sum(d["listed"] for d in ds), 1),
                "unsupportedShare": sum(d["unsupported"] for d in ds) / max(sum(d["listed"] for d in ds), 1),
                "tokens": sum(d["tokens"] for d in ds) / len(ds),
                "ms": sorted(d["ms"] for d in ds)[len(ds) // 2],
                "targets": t,
            }
    return out


def table(rows, names, summary):
    cols = ["recall (micro/macro)", "custom recall", "icon-only found / named", "named when the page names it",
            "unnamed (no hint) per page", "precision", "duplicates", "tokens", "ms (median)"]
    lines = ["| category | sites | targets (custom) | " + " | ".join(f"{n} {c}" for n in names for c in cols) + " |"]
    lines.append("|" + "---|" * (3 + len(cols) * len(names)))
    order = sorted([c for c in summary if not c.startswith("ALL")]) + [c for c in ("ALL tuning", "ALL held-out", "ALL") if c in summary]
    for c in order:
        s = summary[c]
        cells = [c, str(s["sites"]), f"{s[names[0]]['targets']} ({s[names[0]]['custom']})"]
        for n in names:
            d = s[n]
            cells += [f"{d['recallMicro']:.0%} / {d['recallMacro']:.0%}", f"{d['customRecall']:.0%}",
                      f"{d['iconRecall']:.0%} / {d['iconNamed']:.0%}", f"{d['nameableNamed']:.0%}",
                      f"{d['unnamedPerSite']:.1f} ({d['unhintedPerSite']:.1f})", f"{d['precision']:.0%}", f"{d['duplicates']:.1%}",
                      f"{d['tokens']:.0f}", f"{d['ms']:.0f}"]
        lines.append("| " + " | ".join(cells) + " |")
    if len(names) >= 2 and "ALL" in summary:
        b, a = summary["ALL"][names[0]], summary["ALL"][names[-1]]
        gates = [("precision within 2 points", a["precision"] >= b["precision"] - 0.02),
                 ("tokens within +15%", a["tokens"] <= b["tokens"] * 1.15),
                 ("no stable site loses a target", all(r["drivers"][names[-1]]["found"] >= r["drivers"][names[0]]["found"] for r in rows if r.get("stable") is not False))]
        lines.append("")
        lines.append("Gates (pre-registered): " + "; ".join(f"{g}: {'pass' if ok else 'FAIL'}" for g, ok in gates))
        losers = [f"{r['id']} ({r['drivers'][names[0]]['found']}→{r['drivers'][names[-1]]['found']}{', page changed during the run' if r.get('stable') is False else ''})"
                  for r in rows if r["drivers"][names[-1]]["found"] < r["drivers"][names[0]]["found"]]
        if losers:
            lines.append("Sites that lose targets: " + ", ".join(losers))
    lines.append("")
    lines.append("| site | category | targets | " + " | ".join(f"{n} found | {n} listed | {n} tokens" for n in names) + " |")
    lines.append("|" + "---|" * (3 + 3 * len(names)))
    for r in rows:
        cells = [r["id"] + (" (held-out)" if r.get("heldout") else ""), r["category"], str(r["drivers"][names[0]]["targets"])]
        for n in names:
            d = r["drivers"][n]
            cells += [f"{d['found']}", f"{d['listed']}", f"{d['tokens']}"]
        lines.append("| " + " | ".join(cells) + " |")
    for r in rows:
        if r.get("cases"):
            lines.append("")
            lines.append(f"Fixture cases, {r['id']} ({'/'.join(names)}): " + ", ".join(
                f"{k}: " + "/".join(("yes" if v[n] else "no") for n in names) for k, v in sorted(r["cases"].items())))
        if r.get("actions"):
            lines.append("")
            lines.append(f"Fixture taps through {names[-1]}, {r['id']}: " + ", ".join(
                f"{k}: {v.get('how')} {'reached' if v.get('reached') else 'NOT reached'}" for k, v in sorted(r["actions"].items())))
    return "\n".join(lines)


if __name__ == "__main__":
    main()
