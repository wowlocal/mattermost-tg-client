"""Baselines and lint over a run's named states (docs/relay-pipeline.md, stage 4, decision 8).

- treediff (the gate's check): each named state's accessibility tree against the approved one: identified elements
  added or removed, a control's label changed, a frame moved more than 2 pt. New states have no baseline and count as
  unreviewed. `--approve` (the UX reviewer, after looking) records the run's trees and PNGs as the baselines.
- pixdiff (advisory): the screenshot against the approved PNG with the status bar and home indicator masked; writes
  baseline | current | highlighted diff images for the reviewer. Never gates (live data, web pages, blur).
- lint: heuristics on the trees: small tap targets, controls without a VoiceOver label, English labels in a Russian
  run (and Cyrillic in an English run), controls under the status bar or off screen, truncated labels.

Baselines: PNGs content-addressed in ~/relay-builds/qa/baselines/<sha256>.png; one manifest per scenario in git,
tools/relay_qa/baselines/<scenario id>.json: {"<state>.<variant>": {"tree": [...], "png": sha, "approved": {...}}}.
"""
import datetime
import json
import os
import re
import shutil
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
MANIFESTS = os.path.join(HERE, "baselines")
STORE = os.path.expanduser(os.environ.get("RELAY_QA_BASELINES", "~/relay-builds/qa/baselines"))
EVIDENCE = os.path.expanduser(os.environ.get("RELAY_QA_HOME", "~/relay-builds/qa")) + "/evidence"
INTERACTIVE = {"Button", "Link", "TextField", "SecureTextField", "Switch", "Slider", "SearchField", "Cell", "Tab"}
CONTROL_TYPES = {"Button", "Link", "TextField", "SecureTextField", "Switch", "SearchField", "Tab"}
FRAME_TOLERANCE = 2.0
# Words that stay Latin in a Russian UI (brands, products, protocols, units).
LATIN_OK = re.compile(r"^(Relay|Telegram|Mattermost|Hub|DNS|RTINGS|SoundGuys|What Hi-Fi\??|GitHub|DHL|Roveband|"
                      r"iPhone|iPad|Wi-?Fi|URL|PDF|OK|QR|AI|API|GPT|Duck\.ai|DuckDuckGo|[A-Z]{2,5}|[\w.-]+\.(com|ru|by|org|net|io))$")


def load_results(run):
    path = run if run.endswith(".json") else os.path.join(run, "results.json")
    if not os.path.exists(path):
        path = os.path.join(os.path.expanduser("~/relay-builds/qa/runs"), run, "results.json")
    with open(path) as f:
        return json.load(f), os.path.dirname(path)


def variant_key(v):
    parts = [v.get("device", "dev"), v.get("appearance", "light"), v.get("lang", "ru")]
    if v.get("size", "default") != "default":
        parts.append(v["size"])
    return ".".join(parts)


def onscreen(tree):
    """Elements with a frame on the screen. The tree also holds what sheets and drawers cover and there is no reliable
    occlusion signal in it, so covered elements are included: lint results are candidates, not verdicts."""
    app = next((e for e in tree if e.get("type") == "Application"), {"w": 402, "h": 874})
    out = []
    for e in tree:
        if e.get("type") == "Application" or e["w"] <= 0 or e["h"] <= 0:
            continue
        cx, cy = e["x"] + e["w"] / 2, e["y"] + e["h"] / 2
        if 0 <= cx <= app["w"] and 0 <= cy <= app["h"]:
            out.append(e)
    return out


def normalize(tree):
    """What the gate compares: identified elements and labelled controls, with frames."""
    out = []
    for e in onscreen(tree):
        if e["w"] <= 0 or e["h"] <= 0:
            continue
        if not e.get("id") and e.get("type") not in CONTROL_TYPES:
            continue
        key = e.get("id") or "%s:%s" % (e.get("type"), e.get("label", "")[:40])
        out.append({"key": key, "type": e.get("type", ""),
                    "label": e.get("label", "") if e.get("type") in CONTROL_TYPES else "",
                    "frame": [round(e["x"]), round(e["y"]), round(e["w"]), round(e["h"])]})
    return out


def compare(old, new):
    o = {}
    for e in old:
        o.setdefault(e["key"], []).append(e)
    n = {}
    for e in new:
        n.setdefault(e["key"], []).append(e)
    diffs = []
    for k in sorted(set(o) | set(n)):
        a, b = o.get(k, []), n.get(k, [])
        if len(a) != len(b):
            diffs.append("%s: %d -> %d" % (k, len(a), len(b)))
            continue
        for x, y in zip(a, b):
            if x["label"] != y["label"]:
                diffs.append("%s: label %r -> %r" % (k, x["label"], y["label"]))
            moved = max(abs(p - q) for p, q in zip(x["frame"], y["frame"]))
            if moved > FRAME_TOLERANCE:
                diffs.append("%s: frame %s -> %s" % (k, x["frame"], y["frame"]))
    return diffs


def states(results, run_dir):
    for s in results["scenarios"]:
        for shot in s.get("shots", []):
            png = shot["path"]
            tree_path = png[:-4] + ".tree.json"
            if not os.path.exists(tree_path):
                continue
            yield s, shot["state"], variant_key(s["variant"]), png, tree_path


def manifest_path(scenario_id):
    return os.path.join(MANIFESTS, scenario_id.replace("/", "__") + ".json")


def load_manifest(scenario_id):
    try:
        with open(manifest_path(scenario_id)) as f:
            return json.load(f)
    except OSError:
        return {}


def sha256(path):
    import hashlib
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read())
    return h.hexdigest()


def cmd_treediff(args):
    results, run_dir = load_results(args.run)
    report = {"run": results["run_id"], "states": 0, "new": [], "changed": [], "unchanged": 0, "ok": []}
    by_commit = {}
    approver = os.environ.get("RELAY_QA_APPROVER", "ux-reviewer")
    for s, state, vkey, png, tree_path in states(results, run_dir):
        if args.state and state not in args.state:
            continue
        key = "%s.%s" % (state, vkey)
        with open(tree_path) as f:
            tree = normalize(json.load(f))
        manifest = load_manifest(s["id"])
        report["states"] += 1
        base = manifest.get(key)
        entry = {"scenario": s["id"], "state": key, "png": png}
        if args.approve:
            os.makedirs(STORE, exist_ok=True)
            digest = sha256(png)
            shutil.copyfile(png, os.path.join(STORE, digest + ".png"))
            manifest[key] = {"tree": tree, "png": digest,
                             "approved": {"by": approver, "commit": s["commit"], "run": results["run_id"],
                                          "at": datetime.datetime.now().isoformat(timespec="seconds")}}
            os.makedirs(MANIFESTS, exist_ok=True)
            with open(manifest_path(s["id"]), "w") as f:
                json.dump(manifest, f, ensure_ascii=False, indent=1, sort_keys=True)
            report["unchanged"] += 1
            report["ok"].append("%s|%s" % (s["id"], key))
            by_commit.setdefault(s["commit"], True)
            continue
        if base is None:
            report["new"].append(entry)
        else:
            d = compare(base["tree"], tree)
            if d:
                entry["diffs"] = d
                report["changed"].append(entry)
            else:
                report["unchanged"] += 1
                report["ok"].append("%s|%s" % (s["id"], key))
        by_commit.setdefault(s["commit"], True)
    for commit in by_commit if not args.state else ():  # a partial diff (--state) is not gate evidence
        edir = os.path.join(EVIDENCE, commit)
        os.makedirs(edir, exist_ok=True)
        with open(os.path.join(edir, "treediff-%s.json" % results["run_id"]), "w") as f:
            json.dump(report, f, ensure_ascii=False, indent=1)
    with open(os.path.join(run_dir, "treediff.json"), "w") as f:
        json.dump(report, f, ensure_ascii=False, indent=1)
    if args.approve:
        print("approved %d states as baselines" % report["unchanged"])
        return 0
    print("%d states: %d unchanged, %d new (no baseline), %d changed" % (
        report["states"], report["unchanged"], len(report["new"]), len(report["changed"])))
    for e in report["changed"]:
        print("  CHANGED %s %s" % (e["scenario"], e["state"]))
        for d in e["diffs"][:8]:
            print("     " + d)
    for e in report["new"]:
        print("  NEW     %s %s" % (e["scenario"], e["state"]))
    return 0 if not report["changed"] and not report["new"] else 1


def cmd_pixdiff(args):
    from PIL import Image, ImageChops
    results, run_dir = load_results(args.run)
    out_dir = os.path.join(run_dir, "pixdiff")
    os.makedirs(out_dir, exist_ok=True)
    rows = []
    for s, state, vkey, png, tree_path in states(results, run_dir):
        base = load_manifest(s["id"]).get("%s.%s" % (state, vkey))
        if not base:
            rows.append((s["id"], state, vkey, None))
            continue
        a = Image.open(os.path.join(STORE, base["png"] + ".png")).convert("RGB")
        b = Image.open(png).convert("RGB")
        if a.size != b.size:
            rows.append((s["id"], state, vkey, 100.0))
            continue
        scale = a.size[0] / 402.0 if a.size[0] < 1300 else 3.0
        top, bottom = int(54 * scale), int(a.size[1] - 34 * scale)
        diff = ImageChops.difference(a, b).convert("L").point(lambda p: 255 if p > 24 else 0)
        diff.paste(0, (0, 0, a.size[0], top))
        diff.paste(0, (0, bottom, a.size[0], a.size[1]))
        changed = sum(1 for p in diff.getdata() if p) / float(a.size[0] * (bottom - top)) * 100
        red = Image.new("RGB", a.size, (255, 0, 64))
        highlight = Image.composite(red, b.point(lambda p: p // 2 + 64), diff)
        sheet = Image.new("RGB", (a.size[0] * 3, a.size[1]), "white")
        for i, img in enumerate((a, b, highlight)):
            sheet.paste(img, (i * a.size[0], 0))
        sheet.thumbnail((1800, 1800))
        name = "%s__%s.%s.png" % (s["id"].replace("/", "__"), state, vkey)
        sheet.save(os.path.join(out_dir, name))
        rows.append((s["id"], state, vkey, round(changed, 2)))
    for sid, state, vkey, pct in rows:
        print("%-40s %-28s %-24s %s" % (sid, state, vkey, "no baseline" if pct is None else "%.2f %%%s" % (
            pct, "  <- look" if pct > 0.5 else "")))
    print("side-by-sides: " + out_dir)
    return 0


def lint_tree(tree, variant):
    issues = []
    lang = variant.get("lang", "ru")
    app = next((e for e in tree if e.get("type") == "Application"), {"w": 402, "h": 874})
    for e in onscreen(tree):
        t, label = e.get("type", ""), (e.get("label") or "").strip()
        if t == "Group" and label and 30 <= e["w"] <= 300 and 30 <= e["h"] <= 60:
            issues.append(("not-a-button", "labelled element without the button trait (VoiceOver will not say "
                           "'button'): %s \"%s\" @%d,%d" % (t, label[:40], e["x"], e["y"])))
            t = "Button"
        if e["w"] <= 0 or e["h"] <= 0 or t not in INTERACTIVE:
            continue
        where = '%s "%s"%s @%d,%d %dx%d' % (t, label[:40], (" #" + e["id"]) if e.get("id") else "", e["x"], e["y"],
                                            e["w"], e["h"])
        if t in CONTROL_TYPES and (e["w"] < 44 or e["h"] < 44) and t != "TextField":
            issues.append(("tap-target", "smaller than 44×44 pt: " + where))
        if t in CONTROL_TYPES and not label:
            issues.append(("no-label", "control without a VoiceOver label: " + where))
        if e["y"] < 47 and e["y"] + e["h"] > 0 and t in CONTROL_TYPES:
            issues.append(("status-bar", "control under the status bar: " + where))
        if e["x"] + e["w"] > app["w"] + 1 or e["y"] + e["h"] > app["h"] + 1 or e["x"] < -1:
            issues.append(("off-screen", "control partly off screen: " + where))
        if label.endswith("…") or label.endswith("..."):
            issues.append(("truncated", "truncated label: " + where))
        words = [w for w in re.split(r"[\s,·:()«»\"]+", label) if w]
        if lang == "ru" and words and t in CONTROL_TYPES:
            latin = [w for w in words if re.search(r"[A-Za-z]", w) and not re.search(r"[А-Яа-яЁё]", w)
                     and not LATIN_OK.match(w) and not re.search(r"\d", w)]
            if latin and len(latin) == len(words):
                issues.append(("language", "English label in a Russian UI: " + where))
        if lang == "en" and re.search(r"[А-Яа-яЁё]", label) and t in CONTROL_TYPES:
            issues.append(("language", "Russian label in an English UI: " + where))
    return issues


def cmd_lint(args):
    results, run_dir = load_results(args.run)
    found = {}
    for s, state, vkey, png, tree_path in states(results, run_dir):
        if "reference" in s.get("tags", []):  # native Telegram screens: the comparison target, not the subject
            continue
        with open(tree_path) as f:
            tree = json.load(f)
        for kind, text in lint_tree(tree, s["variant"]):
            found.setdefault((kind, text), []).append("%s/%s.%s" % (s["id"], state, vkey))
    report = [{"kind": k, "issue": t, "where": w} for (k, t), w in sorted(found.items())]
    with open(os.path.join(run_dir, "uxlint.json"), "w") as f:
        json.dump(report, f, ensure_ascii=False, indent=1)
    for r in report:
        print("%-11s %s\n            in %s" % (r["kind"], r["issue"], ", ".join(r["where"][:3])))
    print("%d candidate issues (candidates for the UX review, not verdicts)" % len(report))
    return 0
