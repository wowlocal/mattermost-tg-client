#!/usr/bin/env python3
"""Relay release gate (docs/relay-pipeline.md, stage 6). Refuses unless the evidence for the exact commit is there.

  tools/relay-release-gate.sh <branch|commit> [--platform ios|android|server] [--tier T0|T1|T2]
      [--spec docs/<feature>.md ...] [--area browser ...] [--carry-from <commit>] [--waive BUG-ID=reason ...]
      [--allow-pending android] [--simulator-smoke-ok]

It reads only runner-written evidence in ~/relay-builds/qa/evidence/<commit>/ (runs/*.json from `qa.py run`,
unit.json from unit.sh, treediff-*.json from `qa.py treediff`), the bug registry (~/relay-builds/qa/bugs.json),
tools/relay_qa/regressions.json and areas.json, and the spec's flow IDs. qa-report.md and ux-review.md must exist for
T1/T2 (narrative, with the commit in their header), but cannot pass the gate on their own.

Exit 0 and writes evidence/<commit>/release-note-tested.md («Что проверено») and gate.json; exit 1 with the reasons.
"""
import argparse
import datetime
import fnmatch
import glob
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
QA_HOME = os.path.expanduser(os.environ.get("RELAY_QA_HOME", "~/relay-builds/qa"))
EVIDENCE = os.path.join(QA_HOME, "evidence")
BUGS = os.path.join(QA_HOME, "bugs.json")
SEVERE = ("blocker", "major")
MINOR_CAP = 10


def git(*args):
    return subprocess.check_output(["git"] + list(args), cwd=REPO, text=True, stderr=subprocess.DEVNULL).strip()


def is_ancestor(a, b):
    """a is b or an ancestor of b."""
    if not a or a.startswith("untracked"):
        return False
    return subprocess.call(["git", "merge-base", "--is-ancestor", a, b], cwd=REPO, stderr=subprocess.DEVNULL) == 0


def load_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def runs_for(commit):
    out = []
    for path in sorted(glob.glob(os.path.join(EVIDENCE, commit, "runs", "*.json"))):
        r = load_json(path)
        if r:
            for s in r.get("scenarios", []):
                s["_run"] = r["run_id"]
                out.append(s)
    return out


def latest_by_scenario(results):
    """The newest result per (scenario, variant); a pass needs real input and an assertion."""
    best = {}
    for s in results:
        key = (s["id"], json.dumps(s.get("variant", {}), sort_keys=True))
        best[key] = s  # files are sorted by run id = time
    return best


def good(s):
    return s["status"] == "pass" and s.get("real_inputs", 0) > 0 and s.get("assertions", 0) > 0 and not s.get("crashes")


def spec_flows(path):
    """Flow IDs declared in a spec: lines like `**TABS-F2.** …` or `- F3. …`."""
    ids = []
    with open(os.path.join(REPO, path)) as f:
        for line in f:
            m = re.match(r"^\s*(?:[-*]\s*)?\**((?:[A-Z]+-)?F\d+[a-z]?)\.\**\s", line)
            if m:
                ids.append(m.group(1))
    return ids


def spec_not_tapped(path):
    """`Not tapped, because` list in the spec: identifiers (or prefixes with *) a scenario need not tap."""
    out = []
    text = open(os.path.join(REPO, path)).read()
    m = re.search(r"#+\s*Not tapped, because(.*?)(\n#|\Z)", text, re.S)
    if m:
        out = re.findall(r"`([\w*.-]+)`", m.group(1))
    return out


def report_header(path):
    if not os.path.exists(path):
        return None
    head = open(path).read(4000)
    fields = dict(re.findall(r"^(\w[\w_-]*):\s*(.+?)\s*$", head.split("\n---", 2)[0] if head.startswith("---") else
                             head, re.M))
    fields["_text"] = open(path).read()
    return fields


def changed_areas(base, commit, areas):
    try:
        files = git("diff", "--name-only", "%s..%s" % (base, commit)).split()
    except subprocess.CalledProcessError:
        return set(), []
    hit = set()
    for f in files:
        for area, globs in areas.items():
            if any(fnmatch.fnmatch(f, g) for g in globs):
                hit.add(area)
    return hit, files


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("ref")
    ap.add_argument("--platform", default="ios", choices=["ios", "android", "server"])
    ap.add_argument("--tier", default="T2", choices=["T0", "T1", "T2"])
    ap.add_argument("--spec", action="append", default=[])
    ap.add_argument("--area", action="append", default=[])
    ap.add_argument("--base", help="the last released commit (areas changed since then must re-run); default: none")
    ap.add_argument("--carry-from", help="an ancestor commit that passed the gate; its QA/UX reports carry over")
    ap.add_argument("--waive", action="append", default=[], help="BUG-ID=reason (printed in the release note)")
    ap.add_argument("--allow-pending", action="append", default=[])
    ap.add_argument("--simulator-smoke-ok", action="store_true",
                    help="accept the release-configuration simulator smoke when no test device ran it")
    args = ap.parse_args()

    try:
        commit = git("rev-parse", args.ref + "^{commit}")
    except subprocess.CalledProcessError:
        sys.exit("gate: unknown ref %s" % args.ref)
    edir = os.path.join(EVIDENCE, commit)
    reasons, notes, tested = [], [], []
    waivers = dict(w.split("=", 1) for w in args.waive)
    regressions = load_json(os.path.join(HERE, "regressions.json"), {"bugs": {}, "quarantine": {}})
    areas = load_json(os.path.join(HERE, "areas.json"), {})
    bugs = load_json(BUGS, {"bugs": []})["bugs"]
    print("gate: %s %s (%s, %s)" % (args.ref, commit[:10], args.platform, args.tier))

    if args.platform == "android" and "android" not in args.allow_pending:
        reasons.append("android: the emulator gates on Mojo are not proven yet (pass --allow-pending android to "
                       "release with the Android QA marked pending)")

    # 1. Unit tests, exact commit.
    unit = load_json(os.path.join(edir, "unit.json"))
    if not unit:
        reasons.append("unit: no unit.json for this commit (tools/relay_qa/unit.sh %s)" % commit[:10])
    else:
        failed = [s["name"] for s in unit.get("suites", []) if s.get("status") != "pass"]
        if unit.get("commit") != commit:
            reasons.append("unit: unit.json is for %s" % unit.get("commit"))
        elif failed:
            reasons.append("unit: failing suites: %s" % ", ".join(failed))
        else:
            tested.append("Юнит-тесты: %s" % ", ".join("%s (%s)" % (s["name"], s.get("summary", "ok"))
                                                     for s in unit.get("suites", [])))

    # 2. Runs on this commit's build.
    results = runs_for(commit)
    latest = latest_by_scenario(results)
    passing = {k[0] for k, s in latest.items() if good(s)}
    failing = {k[0]: s for k, s in latest.items() if not good(s)}
    crashed = [s for s in results if s.get("crashes")]
    if not results:
        reasons.append("runs: no QA runs recorded for this commit's build (qa.py install --commit %s; qa.py run)"
                       % commit[:10])
    for s in crashed:
        reasons.append("crash: %s crashed the app (%s)" % (s["id"], ", ".join(c["name"] for c in s["crashes"])))

    # Scenario files that exist now, with their tags.
    sys.path.insert(0, HERE)
    import qa  # noqa: E402
    scenarios = {}
    for path in qa.scenario_files():
        try:
            _, meta = qa.load_scenario(path)
        except SystemExit as e:
            reasons.append(str(e))
            continue
        if args.platform in meta["platforms"]:
            scenarios[meta["id"]] = meta
    quarantine = {sid: q for sid, q in regressions.get("quarantine", {}).items()
                  if q.get("until", "") >= datetime.date.today().isoformat()}

    def require(ids, why):
        for sid in sorted(ids):
            if sid in quarantine:
                notes.append("карантин: %s (%s, до %s)" % (sid, quarantine[sid].get("reason"), quarantine[sid]["until"]))
                continue
            if sid in passing:
                continue
            if sid in failing:
                f = failing[sid]
                reasons.append("%s: %s %s on this build: %s" % (why, sid, f["status"].upper(),
                                                                (f.get("error") or "no real input/assertion")
                                                                .splitlines()[0][:160]))
            else:
                reasons.append("%s: %s has no run on this build" % (why, sid))

    smoke = {sid for sid, m in scenarios.items() if "smoke" in m["tags"]}
    regression = {sid for sid, m in scenarios.items() if "regression" in m["tags"]}
    require(smoke, "smoke")
    require(regression, "regression")
    rel_areas = set(args.area)
    if args.base:
        hit, files = changed_areas(args.base, commit, areas)
        rel_areas |= hit
        notes.append("изменено с %s: %d файлов, области: %s" % (args.base[:10], len(files), ", ".join(sorted(hit)) or "—"))
    area_scen = {sid for sid, m in scenarios.items() if any(sid.startswith(a + "/") or a in m["tags"] for a in rel_areas)}
    require(area_scen, "area")

    # 3. Spec flows and control coverage (T1/T2).
    carried = None
    if args.carry_from:
        c0 = git("rev-parse", args.carry_from)
        g0 = load_json(os.path.join(EVIDENCE, c0, "gate.json"), {})
        if not is_ancestor(c0, commit):
            reasons.append("carry: %s is not an ancestor of %s" % (c0[:10], commit[:10]))
        elif g0.get("status") != "pass":
            reasons.append("carry: %s never passed the gate itself" % c0[:10])
        else:
            carried = c0
            hit, files = changed_areas(c0, commit, areas)
            notes.append("перенесено с %s: изменено %d файлов, перепроверены области: %s"
                         % (c0[:10], len(files), ", ".join(sorted(hit)) or "—"))
            require({sid for sid, m in scenarios.items() if any(sid.startswith(a + "/") or a in m["tags"] for a in hit)},
                    "carry-area")
    if args.tier in ("T1", "T2"):
        if not args.spec:
            reasons.append("spec: %s needs --spec docs/<feature>.md (its acceptance flows are the QA script)" % args.tier)
        flow_runs = {}
        pool = results + (runs_for(carried) if carried else [])
        for s in pool:
            if good(s):
                for fl in s.get("flows", []):
                    flow_runs.setdefault(fl, []).append(s["id"])
        for spec in args.spec:
            flows = spec_flows(spec)
            if not flows:
                reasons.append("spec: %s declares no flows (`**AREA-F1.** person does X → sees Y → still true Z`)" % spec)
            missing = [f for f in flows if f not in flow_runs]
            for f in missing:
                reasons.append("flow: %s (%s) has no passing scenario with real input on this build" % (f, spec))
            if flows:
                tested.append("Сценарии спецификации %s: %d из %d" % (os.path.basename(spec), len(flows) - len(missing),
                                                                      len(flows)))
            allowed = spec_not_tapped(spec)
            seen, tapped, prefixes = set(), set(), set()
            for s in pool:
                if s["id"] in scenarios and s.get("surfaces"):
                    prefixes |= set(s["surfaces"])
                    seen |= set(s.get("seen_ids", []))
                    tapped |= set(s.get("tapped_ids", []))
            on_surface = {i for i in seen if any(i.startswith(p) for p in prefixes)}
            untapped = sorted(i for i in on_surface - tapped
                              if not any(i == a or (a.endswith("*") and i.startswith(a[:-1])) for a in allowed))
            # containers are not controls
            untapped = [i for i in untapped if not re.search(r"(overview|card-(agent|background|yours)|page)$", i)]
            if untapped:
                reasons.append("coverage: controls seen but never tapped by any scenario: %s (tap them, or list them "
                               "under «Not tapped, because» in the spec)" % ", ".join(untapped))
            elif on_surface:
                tested.append("Покрытие элементов: нажаты все %d элементов управления на экранах фичи" % len(tapped & on_surface))

    # 4. Bugs.
    open_severe, open_minor = [], {}
    for b in bugs:
        if b.get("platform", "ios") != args.platform:
            continue
        found_here = is_ancestor(b.get("found_in"), commit)
        fixed_here = b.get("status") == "fixed" and is_ancestor(b.get("fixed_in"), commit)
        if b.get("status") == "wontfix" or not found_here or fixed_here:
            if fixed_here:
                scen = b.get("scenario")
                if b["severity"] in SEVERE:
                    if not scen or scen not in scenarios:
                        reasons.append("bug %s: fixed without a regression scenario in tools/relay_qa/scenarios" % b["id"])
                    else:
                        red = [s for s in runs_for(b["found_in"]) if s["id"] == scen and not good(s)]
                        if not red:
                            reasons.append("bug %s: its scenario %s was never seen failing on the bad build %s"
                                           % (b["id"], scen, b["found_in"][:10]))
                        require({scen}, "bug %s" % b["id"])
            continue
        if b["severity"] in SEVERE:
            if b["id"] in waivers:
                notes.append("исключение: %s %s — %s" % (b["id"], b["title"], waivers[b["id"]]))
            else:
                open_severe.append(b)
        else:
            open_minor.setdefault(b.get("area", "?"), []).append(b)
    for b in open_severe:
        reasons.append("bug %s (%s, %s): open — %s" % (b["id"], b["severity"], b.get("kind", "func"), b["title"]))
    for area, lst in open_minor.items():
        if len(lst) > MINOR_CAP:
            reasons.append("bugs: %d open minors in %s (cap %d)" % (len(lst), area, MINOR_CAP))
    for sid, meta in regressions.get("bugs", {}).items():
        if meta.get("scenario") and meta["scenario"] not in scenarios and meta.get("platform", "ios") == args.platform:
            reasons.append("regressions.json: %s points at a missing scenario %s" % (sid, meta["scenario"]))

    # 5. Reports (T1/T2) and the tree diff.
    if args.tier in ("T1", "T2"):
        for name, must in (("qa-report.md", None), ("ux-review.md", r"^#+\s*Telegram parity")):
            hdr = report_header(os.path.join(edir, name))
            if hdr is None and carried:
                hdr = report_header(os.path.join(EVIDENCE, carried, name))
            if hdr is None:
                reasons.append("%s: missing (docs/templates/%s)" % (name, name))
                continue
            if hdr.get("commit", "").strip() not in (commit, commit[:10], carried or "-", (carried or "-")[:10]):
                reasons.append("%s: written for %s, not this commit" % (name, hdr.get("commit")))
            if must and not re.search(must, hdr["_text"], re.M):
                reasons.append("%s: no «Telegram parity» section" % name)
    diffs = sorted(glob.glob(os.path.join(edir, "treediff-*.json")))
    if diffs:
        d = load_json(diffs[-1], {})
        if d.get("changed") or d.get("new"):
            reasons.append("treediff: %d changed and %d new states not reviewed (qa.py treediff %s, then --approve "
                           "after the UX review)" % (len(d.get("changed", [])), len(d.get("new", [])), d.get("run")))
        else:
            tested.append("Дерево доступности: %d состояний совпадают с утверждёнными" % d.get("states", 0))
    elif args.tier != "T2":
        reasons.append("treediff: no tree diff for this build (qa.py treediff <run>)")

    # 6. Device smoke for client builds.
    if args.platform in ("ios", "android") and args.platform not in args.allow_pending:
        ds = [s for s in results if "smoke" in s.get("tags", []) and s.get("device_kind") == "device" and good(s)]
        sim = [s for s in results if "smoke" in s.get("tags", []) and good(s)]
        if ds:
            tested.append("Смоук на тестовом устройстве: %d сценариев" % len(ds))
        elif args.simulator_smoke_ok and sim:
            notes.append("смоук только на симуляторе (тестовое устройство не запускалось)")
        else:
            reasons.append("device smoke: no smoke run on a test device for this build (or pass --simulator-smoke-ok)")

    # Summary of what ran.
    if results:
        devs = sorted({"%s %s/%s%s" % (s["device"].get("model") or s["device"]["name"], s["variant"].get("appearance"),
                                        s["variant"].get("lang"), "/" + s["variant"]["size"]
                                        if s["variant"].get("size", "default") != "default" else "")
                       for s in results})
        tested.insert(0, "Сценарии реальными нажатиями (AXe, Mojo): %d прогонов, %d сценариев прошли; устройства: %s"
                      % (len(results), len(passing), "; ".join(devs)))
    fixed = [b for b in bugs if b.get("status") == "fixed" and is_ancestor(b.get("fixed_in"), commit)
             and not is_ancestor(b.get("fixed_in"), args.base or "0" * 40) and b.get("platform", "ios") == args.platform]

    status = "refuse" if reasons else "pass"
    gate = {"commit": commit, "ref": args.ref, "platform": args.platform, "tier": args.tier, "status": status,
            "reasons": reasons, "notes": notes, "at": datetime.datetime.now().isoformat(timespec="seconds")}
    os.makedirs(edir, exist_ok=True)
    with open(os.path.join(edir, "gate.json"), "w") as f:
        json.dump(gate, f, ensure_ascii=False, indent=1)
    if reasons:
        print("REFUSED (%d):" % len(reasons))
        for r in reasons:
            print("  - " + r)
        return 1
    lines = ["## Что проверено (%s, %s)" % (commit[:10], args.platform), ""]
    lines += ["- " + t for t in tested]
    if fixed:
        lines.append("- Исправлено и закреплено сценариями: " + "; ".join("%s %s" % (b["id"], b["title"]) for b in fixed))
    minors = sum(len(v) for v in open_minor.values())
    if minors:
        lines.append("- Известные мелочи (открыты): %d" % minors)
    for n in notes:
        lines.append("- " + n)
    note = "\n".join(lines) + "\n"
    with open(os.path.join(edir, "release-note-tested.md"), "w") as f:
        f.write(note)
    print("PASSED\n" + note)
    return 0


if __name__ == "__main__":
    sys.exit(main())
