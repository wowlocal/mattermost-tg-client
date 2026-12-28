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
sys.path.insert(0, HERE)
import lanes  # noqa: E402

REPO = os.path.dirname(os.path.dirname(HERE))
QA_HOME = os.path.expanduser(os.environ.get("RELAY_QA_HOME", "~/relay-builds/qa"))
EVIDENCE = os.path.join(QA_HOME, "evidence")
BUGS = os.path.join(QA_HOME, "bugs.json")
SEVERE = ("blocker", "major")
REQUIRED_SUITES = {"ios": {"RelayBrowserKit", "hermes-relay-browser", "relay-browser-plugin"},
                   "server": {"hermes-relay-browser", "relay-browser-plugin"}, "android": set()}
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
    """The newest run per (scenario, variant). A retry in that run cannot erase its first failure."""
    best = {}
    for s in results:
        key = (s["id"], json.dumps(s.get("variant", {}), sort_keys=True))
        prev = best.get(key)
        if prev and prev.get("_run") == s.get("_run") and not good(prev) and good(s):
            continue
        best[key] = s  # files are sorted by run id = time
    return best


def good(s):
    return s["status"] == "pass" and s.get("real_inputs", 0) > 0 and s.get("assertions", 0) > 0 and not s.get("crashes")


SPEC_COMMIT = {}


def spec_text(path):
    """The spec as the gated commit has it; the QA checkout's copy when the commit does not have the file yet
    (noted in the release note)."""
    commit = SPEC_COMMIT.get("commit")
    try:
        return subprocess.check_output(["git", "show", "%s:%s" % (commit, path)], cwd=REPO, text=True,
                                       stderr=subprocess.DEVNULL)
    except subprocess.CalledProcessError:
        SPEC_COMMIT.setdefault("from_checkout", set()).add(path)
        return open(os.path.join(REPO, path)).read()


def spec_flows(path):
    """Flow IDs declared in a spec: lines like `**TABS-F2.** …`, `- F3. …`, and (agent control, home widgets)
    `**AC-SET-F1 (night mode).** …`, `**HOME-F1 (iOS) — first widget.** …`, `**AC-NAV-F2.** …`."""
    ids = []
    if True:
        for line in spec_text(path).splitlines():
            m = re.match(r"^\s*(?:[-*]\s*)?\**((?:[A-Z]+-)?F\d+[a-z]?)\.\**\s", line) or \
                re.match(r"^\s*(?:[-*]\s*)?\*\*((?:[A-Z]+-)+F\d+[a-z]?)\s+(?:\(|—)[^*]*\.\*\*\s", line) or \
                re.match(r"^\s*(?:[-*]\s*)?\*\*((?:[A-Z]+-){2,}F\d+[a-z]?)\.\*\*\s", line)
            if m:
                # A flow whose title says it is out of this release's scope (a later phase, not built) is not counted:
                # `**HOME-F7 (P2b, out of scope for rc-2) — …**`.
                head = line.split("**")[1] if line.count("**") >= 2 else line
                if "out of scope" in head.lower():
                    continue
                ids.append(m.group(1))
    return ids


def spec_not_tapped(path):
    """`Not tapped, because` list in the spec: identifiers (or prefixes with *) a scenario need not tap."""
    out = []
    text = spec_text(path)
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


# Changed files that need no area of their own: they cannot break a scenario that did not change itself. Scenario
# files are covered by their own sha256 (an edited one is stale in older runs); their shared helpers (`_*.py`) are
# not, so a changed helper touches every area whose scenarios import it (helper_areas). The runner itself (qa.py,
# device.py, ...) is not listed: a change there re-runs the whole regression set.
NO_AREA_OK = ["docs/*", "*.md", "tools/relay_qa/gate.py", "tools/relay_qa/areas.json", "tools/relay_qa/regressions.json",
              "tools/relay_qa/devices.json", "tools/relay_qa/baselines/*", "tools/relay_qa/perf/*",
              "tools/relay_qa/scenarios/*", "tools/relay-genui-eval/*", "tools/relay-cloud-handoff/*",
              "tools/relay-release-gate.sh"]
# Code every area runs on: a change here re-runs the whole regression set even though a glob in areas.json may also
# match it (TelegramUI is mapped to chat, but its non-Relay sources are the app itself: AppDelegate, root controller).
SHARED_FULL = re.compile(r"^(submodules|Telegram)/(?!(.*/)?(Relay|Mattermost))(?!(BrowserUI|ChatListUI|SettingsUI|"
                         r"TelegramCallsUI)/)")
# An area's code is imported by others: a change in it re-runs those areas too.
DEPENDS = {"browser": {"agent-control", "otter", "live-activity", "home-widgets", "hub"}}


def changed_areas(base, commit, areas):
    try:
        files = git("diff", "--no-renames", "--name-only", "%s..%s" % (base, commit)).split()
    except subprocess.CalledProcessError:
        raise SystemExit("gate: cannot diff %s..%s (unknown --base/--carry-from?)" % (base, commit))
    hit = set()
    for f in files:
        for area, globs in areas.items():
            if any(fnmatch.fnmatch(f, g) for g in globs):
                hit.add(area)
    hit |= helper_areas(files, areas)
    for a in list(hit):
        hit |= DEPENDS.get(a, set())
    return hit, files


def parts_missing(by_id):
    """{scenario: {part: why}}: parts no good result of the scenario ran."""
    out = {}
    for sid, rs in by_id.items():
        missing = lanes.uncovered([dict(r, status="pass" if good(r) else "fail") for r in rs])
        if missing:
            out[sid] = missing
    return out


def carryable(scenarios, results, inherited):
    """A later check of a carried result supersedes it, including a failure, missing part or missing environment."""
    by_id = {}
    for (sid, _), r in latest_by_scenario(results).items():
        by_id.setdefault(sid, []).append(r)
    passed = {sid for sid, rs in by_id.items() if all(good(r) for r in rs)} - set(parts_missing(by_id))
    passed.update(sid for sid, c in inherited.items() if sid not in by_id and sid in scenarios
                  and c.get("sha256") == scenarios[sid]["sha256"])
    return passed - {r["id"] for r in results if r.get("crashes")}


def helper_areas(files, areas):
    """Areas whose scenarios import a changed shared helper (tools/relay_qa/scenarios/<dir>/_name.py)."""
    names = {os.path.splitext(os.path.basename(f))[0] for f in files
             if re.match(r"tools/relay_qa/scenarios/[^/]+/_[^/]+\.py$", f)}
    hit = set()
    if not names:
        return hit
    for path in glob.glob(os.path.join(HERE, "scenarios", "*", "*.py")):
        d = os.path.basename(os.path.dirname(path))
        try:
            text = open(path, encoding="utf-8").read()
        except OSError:
            continue
        if any(re.search(r"\b%s\b" % re.escape(n), text) for n in names):
            if d in areas:  # scenarios of no area always run anyway
                hit.add(d)
    return hit


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("ref")
    ap.add_argument("--platform", default="ios", choices=["ios", "android", "server"])
    ap.add_argument("--tier", default="T2", choices=["T0", "T1", "T2"])
    ap.add_argument("--spec", action="append", default=[])
    ap.add_argument("--area", action="append", default=[])
    ap.add_argument("--base", help="the last released commit (areas changed since then must re-run); default: none")
    ap.add_argument("--carry-from", help="an ancestor commit that passed the gate; its QA/UX reports carry over")
    ap.add_argument("--waive", action="append", default=[],
                    help="BUG-ID=reason or FLOW-ID=reason (a flow the simulator cannot drive); printed in the release note")
    ap.add_argument("--allow-pending", action="append", default=[])
    ap.add_argument("--all-areas", action="store_true",
                    help="open blockers/majors of every area block (a full release); default: the release's areas")
    ap.add_argument("--simulator-smoke-ok", action="store_true",
                    help="accept the release-configuration simulator smoke when no test device ran it")
    args = ap.parse_args()

    try:
        commit = git("rev-parse", args.ref + "^{commit}")
    except subprocess.CalledProcessError:
        sys.exit("gate: unknown ref %s" % args.ref)
    edir = os.path.join(EVIDENCE, commit)
    reasons, notes, tested = [], [], []
    waivers = {}
    for w in args.waive:
        bug_id, _, reason = w.partition("=")
        if not reason.strip():
            sys.exit("gate: --waive needs BUG-ID=reason (the reason is printed in the release note)")
        waivers[bug_id] = reason
    SPEC_COMMIT["commit"] = commit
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
        missing = sorted(REQUIRED_SUITES.get(args.platform, set()) - {s["name"] for s in unit.get("suites", [])})
        if missing:
            reasons.append("unit: suites not run: %s (unit.sh runs all by default)" % ", ".join(missing))
        if unit.get("commit") != commit:
            reasons.append("unit: unit.json is for %s" % unit.get("commit"))
        elif failed:
            reasons.append("unit: failing suites: %s" % ", ".join(failed))
        else:
            tested.append("Юнит-тесты: %s" % ", ".join("%s (%s)" % (s["name"], s.get("summary", "ok"))
                                                     for s in unit.get("suites", [])))

    # 2. Runs on this commit's build. Scenario files as they are now (stale results of an older version of a
    # scenario do not count).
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

    def fresh(rs):
        return [r for r in rs if r["id"] not in scenarios or r.get("sha256") == scenarios[r["id"]]["sha256"]]

    all_results = runs_for(commit)
    results = fresh(all_results)
    stale = len(all_results) - len(results)
    if stale:
        notes.append("не учтено %d результатов старых версий сценариев" % stale)
    latest = latest_by_scenario(results)
    by_id = {}
    for (sid, _), r in latest.items():
        by_id.setdefault(sid, []).append(r)
    # a scenario passes only when its latest result passes in every variant it ran in
    passing = {sid for sid, rs in by_id.items() if all(good(r) for r in rs)}
    failing = {sid: next(r for r in rs if not good(r)) for sid, rs in by_id.items() if not all(good(r) for r in rs)}
    # a part its lane could not run (scoreboard's offline step without a net_port) needs a pass that ran it
    partial = parts_missing(by_id)
    crashed = [r for r in results if r.get("crashes")]
    complete = passing - set(partial) - {r["id"] for r in crashed}
    if not results:
        reasons.append("runs: no QA runs recorded for this commit's build (qa.py install --commit %s; qa.py run)"
                       % commit[:10])
    for r in crashed:
        reasons.append("crash: %s crashed the app in run %s (%s)" % (r["id"], r["_run"], ", ".join(
            c["name"] for c in r["crashes"])))
    quarantine = {sid: q for sid, q in regressions.get("quarantine", {}).items()
                  if q.get("until", "") >= datetime.date.today().isoformat()}

    def require(ids, why):
        for sid in sorted(ids):
            if sid in quarantine:
                actual = failing[sid]["status"] if sid in failing else (
                    "partial" if sid in partial else "pass" if sid in complete else "not-run")
                notes.append("Карантин %s до %s. Результат %s. %s" %
                             (sid, quarantine[sid]["until"], actual, quarantine[sid].get("reason")))
                continue
            if sid in passing and sid not in partial:
                continue
            if sid in passing:
                reasons.append("%s: %s passed, but not covered on this build: %s" % (why, sid, "; ".join(
                    "%s (%s)" % x for x in sorted(partial[sid].items()))))
            elif sid in failing:
                f = failing[sid]
                reasons.append("%s: %s %s on this build: %s" % (why, sid, f["status"].upper(),
                                                                (f.get("error") or "no real input/assertion")
                                                                .splitlines()[0][:160]))
            else:
                reasons.append("%s: %s has no run on this build" % (why, sid))

    smoke = {sid for sid, m in scenarios.items() if "smoke" in m["tags"]}
    regression = {sid for sid, m in scenarios.items() if "regression" in m["tags"]}
    require(smoke, "smoke")

    def in_areas(sid, hit):
        m = scenarios[sid]
        return not qa.is_helper(m) and any(sid.startswith(a + "/") or a in m["tags"] for a in hit)

    # --carry-from: an ancestor that passed the gate. Its passing regression results count for the areas this
    # release did not touch, so a release re-runs only what its diff can break (owner, 2026-12-21: «не нужно каждый
    # раз фул скоуп гонять», «скорость разработки тоже важна»). Fail-safe: a changed file that maps to no area
    # (and is not docs or QA tooling) means every regression scenario runs again; a regression scenario of no
    # known area always runs; an edited scenario is stale in the carried runs and runs again; a failure on this
    # build is never covered by an older pass.
    carried, carry_hit = None, set()
    if args.carry_from:
        c0 = git("rev-parse", args.carry_from)
        g0 = load_json(os.path.join(EVIDENCE, c0, "gate-%s.json" % args.platform), None) \
            or load_json(os.path.join(EVIDENCE, c0, "gate.json"), {})
        if not is_ancestor(c0, commit):
            reasons.append("carry: %s is not an ancestor of %s" % (c0[:10], commit[:10]))
        elif g0.get("status") != "pass" or g0.get("commit") != c0 or g0.get("platform") != args.platform \
                or g0.get("tier", "T0") < args.tier:
            reasons.append("carry: %s never passed the gate itself at %s for %s" % (c0[:10], args.tier, args.platform))
        else:
            carried = c0
            carry_hit, carry_files = changed_areas(c0, commit, areas)
    unmapped, carry_ok, carried_rec, c_fresh = [], set(), {}, []
    if carried:
        unmapped = [f for f in carry_files if (SHARED_FULL.match(f) or
                    not any(fnmatch.fnmatch(f, g) for gs in areas.values() for g in gs))
                    and not any(fnmatch.fnmatch(f, g) for g in NO_AREA_OK)]
    if carried and not unmapped:
        c_fresh = fresh(runs_for(carried))
        c_pass = carryable(scenarios, c_fresh, g0.get("carried") or {})
        known = {sid for sid in regression if in_areas(sid, set(areas))}
        rerun = {sid for sid in regression if sid not in known or in_areas(sid, carry_hit)}
        kept = regression - rerun
        require(rerun, "regression")
        carry_ok = {sid for sid in scenarios if sid in c_pass and sid not in failing and sid not in partial
                    and not in_areas(sid, carry_hit)
                    and in_areas(sid, set(areas))}
        # untouched areas: a pass here or at the carried commit; a failure here still blocks
        require(kept - carry_ok, "regression (carried)")
        carried_rec = {sid: {"from": (g0.get("carried") or {}).get(sid, {}).get("from", carried),
                             "sha256": scenarios[sid]["sha256"]} for sid in carry_ok if sid not in passing}
        notes.append("Регрессия в областях %s. Повторно пройдено %d сценариев, перенесено с %s ещё %d."
                     % (", ".join(sorted(carry_hit)) or "—", len(rerun & complete), carried[:10],
                        len(kept.intersection(carried_rec))))
    else:
        if unmapped:
            notes.append("регрессия целиком: файлы вне областей areas.json: %s" % ", ".join(unmapped[:8]))
        require(regression, "regression")
    rel_areas = set(args.area)
    if args.base:
        hit, files = changed_areas(args.base, commit, areas)
        rel_areas |= hit
        notes.append("изменено с %s: %d файлов, области: %s" % (args.base[:10], len(files), ", ".join(sorted(hit)) or "—"))
    area_scen = {sid for sid in scenarios if in_areas(sid, rel_areas)}
    require(area_scen, "area")

    # 3. Spec flows and control coverage (T1/T2).
    if carried:
        notes.append("перенесено с %s: изменено %d файлов, перепроверены области: %s"
                     % (carried[:10], len(carry_files), ", ".join(sorted(carry_hit)) or "—"))
        require({sid for sid in scenarios if in_areas(sid, carry_hit)}, "carry-area")
    if args.tier in ("T1", "T2"):
        if not args.spec:
            reasons.append("spec: %s needs --spec docs/<feature>.md (its acceptance flows are the QA script)" % args.tier)
        flow_runs = {}
        pool = list(latest.values()) + [r for r in latest_by_scenario(c_fresh).values() if r["id"] in carried_rec]
        for s in pool:
            if good(s) and not s.get("not_covered") and (s["id"] in complete or s["id"] in carried_rec):
                for fl in s.get("flows", []):
                    flow_runs.setdefault(fl, []).append(s["id"])
        for spec in args.spec:
            flows = spec_flows(spec)
            if not flows:
                reasons.append("spec: %s declares no flows (`**AREA-F1.** person does X → sees Y → still true Z`)" % spec)
            missing = [f for f in flows if f not in flow_runs]
            for f in missing:
                # A flow the simulator cannot drive (device-only, a lane without the needed user, a DEBUG op not
                # built) is waived like a bug, by `--waive HOME-F14=reason`; the reason goes in the release note.
                if f in waivers:
                    notes.append("исключение: поток %s (%s) без прохода на симуляторе — %s" % (f, os.path.basename(spec),
                                                                                         waivers[f]))
                else:
                    reasons.append("flow: %s (%s) has no passing scenario with real input on this build" % (f, spec))
            if flows:
                tested.append("Сценарии спецификации %s: пройдено %d из %d" % (os.path.basename(spec), len(flows) - len(missing),
                                                                      len(flows)))
            # The release's specs together say what need not be tapped: a release with several specs (rc-1: browser,
            # Hub/Apps, Russian) sees every spec's surfaces in one pool, so one spec's list alone refused the others'.
            allowed = [a for sp in args.spec for a in spec_not_tapped(sp)]
            seen, tapped, prefixes = set(), set(), set()
            for s in pool:
                if s["id"] in scenarios and s.get("surfaces"):
                    prefixes |= set(s["surfaces"])
                    seen |= set(s.get("seen_ids", []))
                    tapped |= set(s.get("tapped_ids", []))
            on_surface = {i for i in seen if any(i.startswith(p) for p in prefixes)}
            untapped = sorted(i for i in on_surface - tapped
                              if not any(i == a or (a.endswith("*") and i.startswith(a[:-1])) for a in allowed))
            # containers are not controls (relay-agent-sheet: the agent's sheet card, rc-2)
            untapped = [i for i in untapped if not re.search(r"(overview|card-(agent|background|yours)|page|-list|start-typing|agent-sheet)$", i)]
            if untapped:
                reasons.append("coverage: controls seen but never tapped by any scenario: %s (tap them, or list them "
                               "under «Not tapped, because» in the spec)" % ", ".join(untapped))
            elif on_surface:
                tested.append("Покрытие: нажаты все элементы управления на экранах фичи (%d)" % len(tapped & on_surface))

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
                if b["severity"] in SEVERE and b["id"] in waivers:
                    notes.append("исключение: %s исправлен без сценария — %s" % (b["id"], waivers[b["id"]]))
                elif b["severity"] in SEVERE:
                    if not scen or scen not in scenarios:
                        reasons.append("bug %s: fixed without a regression scenario in tools/relay_qa/scenarios" % b["id"])
                    else:
                        red = [s for s in runs_for(b["found_in"]) if s["id"] == scen and s["status"] == "fail"
                               and s.get("real_inputs", 0) > 0]
                        if not red:
                            reasons.append("bug %s: its scenario %s was never seen failing on the bad build %s"
                                           % (b["id"], scen, b["found_in"][:10]))
                        if not (scen in carry_ok and is_ancestor(b.get("fixed_in"), carried)):
                            require({scen}, "bug %s" % b["id"])
            continue
        if not args.all_areas and rel_areas and b.get("area") not in rel_areas:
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
            accepted = {commit, commit[:10]} | ({carried, carried[:10]} if carried else set())
            if hdr.get("commit", "").strip() not in accepted:
                reasons.append("%s: written for %s, not this commit" % (name, hdr.get("commit")))
            if must and not re.search(must, hdr["_text"], re.M):
                reasons.append("%s: no «Telegram parity» section" % name)
    # Tree diff: every named state of the latest passing results must have been diffed clean or approved.
    reviewed, unreviewed = set(), set()
    for path in sorted(glob.glob(os.path.join(edir, "treediff-*.json"))):
        d = load_json(path, {})
        reviewed |= set(d.get("ok", []))
        unreviewed |= {"%s|%s" % (e["scenario"], e["state"]) for e in d.get("changed", []) + d.get("new", [])}
    unreviewed -= reviewed
    needed = set()
    for r in latest.values():
        if good(r) and r["id"] in scenarios and "reference" not in r.get("tags", []):
            vkey = ".".join([r["variant"].get("device", "dev"), r["variant"].get("appearance", "light"),
                             r["variant"].get("lang", "ru")] + ([r["variant"]["size"]] if r["variant"].get(
                                 "size", "default") != "default" else []))
            needed |= {"%s|%s.%s" % (r["id"], sh["state"], vkey) for sh in r.get("shots", [])}
    missing = sorted(needed - reviewed)
    if missing:
        reasons.append("treediff: %d named states not diffed clean or approved (qa.py treediff <run>, --approve after "
                       "the UX review), e.g. %s" % (len(missing), ", ".join(missing[:3])))
    elif needed:
        tested.append("Дерево доступности: все состояния совпадают с утверждёнными (%d)" % len(needed))
    # 6. Device smoke for client builds.
    if args.platform in ("ios", "android") and args.platform not in args.allow_pending:
        sim = [s for s in latest.values() if s["id"] in complete and "smoke" in s.get("tags", [])
               and good(s) and not s.get("not_covered")]
        ds = [s for s in sim if s.get("device_kind") == "device"]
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
        tested.insert(0, "На %s зарегистрировано %d попыток. Полностью пройдено %d сценариев." %
                      (", ".join(devs), len(results), len(complete)))
    fixed = [b for b in bugs if b.get("status") == "fixed" and is_ancestor(b.get("fixed_in"), commit)
             and not is_ancestor(b.get("fixed_in"), args.base or "0" * 40) and b.get("platform", "ios") == args.platform]

    for path in sorted(SPEC_COMMIT.get("from_checkout", ())):
        notes.append("спецификация %s взята из ветки QA (в коммите её ещё нет)" % path)
    status = "refuse" if reasons else "pass"
    gate = {"commit": commit, "ref": args.ref, "platform": args.platform, "tier": args.tier, "status": status,
            "reasons": reasons, "notes": notes, "at": datetime.datetime.now().isoformat(timespec="seconds"),
            "carried": carried_rec}
    os.makedirs(edir, exist_ok=True)
    # A pass is the record later releases carry from (--carry-from): a later refused re-run of the same commit
    # (new runs or scenarios recorded against it since) goes to gate-refused.json and leaves the pass in place.
    prev = load_json(os.path.join(edir, "gate.json"), {})
    out = "gate.json"
    if reasons and prev.get("status") == "pass" and prev.get("platform") == args.platform:
        out = "gate-refused.json"
        print("gate: keeping the earlier pass in gate.json; this result is in %s" % out)
    with open(os.path.join(edir, out), "w") as f:
        json.dump(gate, f, ensure_ascii=False, indent=1)
    # per platform, so a gate of another platform on the same commit (server and iOS share the repo) or a lower
    # tier's pass cannot replace the record a later release carries from
    pp = os.path.join(edir, "gate-%s.json" % args.platform)
    if not reasons and load_json(pp, {}).get("tier", "T0") <= args.tier:
        with open(pp, "w") as f:
            json.dump(gate, f, ensure_ascii=False, indent=1)
    if reasons:
        for n in notes:
            print("  · " + n)
        print("REFUSED (%d):" % len(reasons))
        for r in reasons:
            print("  - " + r)
        return 1
    lines = ["## Что проверено (%s, %s)" % (commit[:10], args.platform), ""]
    lines += ["- " + t for t in tested]
    pinned = [b for b in fixed if b.get("scenario") in scenarios]
    if pinned:
        lines.append("- Исправлено и закреплено сценариями (красный на старой сборке, зелёный здесь): " + "; ".join(
            "%s %s (`%s`)" % (b["id"], b["title"], b["scenario"]) for b in pinned))
    rest = [b for b in fixed if b not in pinned]
    if rest:
        lines.append("- Исправлено ещё: " + "; ".join("%s %s" % (b["id"], b["title"]) for b in rest))
    minors = sum(len(v) for v in open_minor.values())
    if minors:
        lines.append("- Известные мелкие недочёты (открыты): %d" % minors)
    for n in notes:
        lines.append("- " + n)
    note = "\n".join(lines) + "\n"
    with open(os.path.join(edir, "release-note-tested.md"), "w") as f:
        f.write(note)
    print("PASSED\n" + note)
    return 0


if __name__ == "__main__":
    sys.exit(main())
