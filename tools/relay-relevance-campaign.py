#!/usr/bin/env python3
"""The relevance engine's real-model campaign (design §7.4, ~/prototypes/relay-relevance/design.md).

For each of the 24 catalog scenarios the bot gets one sentence from "the owner" (infra/relay-browser/relevance/
campaign.json: the sentence, the app and widget, and the app's facts: its events, data and state) and an app folder
prepared here. It must write relevance.json for that widget with relay_relevance (check, simulate) and stop. The
harness then runs the scenario's **hidden** expectations (catalog.json: inputs over days and what should show when;
never shown to the bot) against the bot's spec in the Python reference simulator. A failed attempt gets one line of
owner feedback ("At Mon 07 Dec 07:00 I expected it to be shown, but it was hidden") and another attempt, up to 3.

    tools/relay-relevance-campaign.py --out <dir> [--only coffee-restock,commute] [--profile relaybrowser]
                                      [--attempts 3] [--timeout 600] [--dry] [--dry-fail <id>,...]

Recorded per scenario: pass/fail, attempts, checker rounds (relay_relevance check and set calls, from the tool's
RELAY_RELEVANCE_LOG), simulate calls, the final spec, the failed expectations, time; <out>/results.json and
<out>/report.md. Pass bar: 22 of 24 within three attempts.

The bot runs as `hermes -p <profile> chat -Q --oneshot --query-file <prompt>`: no Mattermost chat and no person's
device, so only check / simulate / explain work, which is the point (rules are written and verified before any push).
--dry replaces the model with a fake that writes the catalog's own spec (a wrong one first for some scenarios, to
exercise the retry path) and calls the tool in this process: it tests the harness, not a model.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
ROOT = TOOLS.parent
SHARED = ROOT / "infra" / "relay-browser" / "relevance"
sys.path.insert(0, str(TOOLS / "hermes-relay-browser"))

from relay_browser.relex import build_lock, compile_spec, evaluate  # noqa: E402
from relay_browser.relex.evaluator import Zone  # noqa: E402
from relay_browser.relex.simulator import context_at, fmt_time  # noqa: E402

PASS_BAR = 22


def load():
    catalog = json.loads((SHARED / "catalog.json").read_text(encoding="utf-8"))
    campaign = json.loads((SHARED / "campaign.json").read_text(encoding="utf-8"))
    by_id = {s["id"]: s for s in catalog["scenarios"]}
    return [(c, by_id[c["id"]]) for c in campaign["scenarios"]]


# ---------- the app folder the bot works in ----------

def prepare_folder(folder: Path, c: dict, s: dict) -> None:
    """relay.json declaring the widget, an index.html whose code names the app's events and tasks (the checker reads
    them), no relevance.json."""
    folder.mkdir(parents=True, exist_ok=True)
    for old in ("relevance.json", "relevance.lock.json"):
        (folder / old).unlink(missing_ok=True)
    manifest = {"widgets": [{"id": c["widget"], "name": c["widget"].title(), "entry": "widget.html", "sizes": ["s", "m", "l"]}]}
    (folder / "relay.json").write_text(json.dumps(manifest, indent=2) + "\n")
    known = s.get("known") or {}
    lines = ["// The events this app logs and the tasks it starts (never run here)."]
    for e in known.get("events") or []:
        lines.append("relay.event(%s);" % json.dumps(e))
    for t in known.get("tasks") or []:
        lines.append("relay.agent.task({name: %s, title: %s, into: %s});" % (json.dumps(t), json.dumps(t.replace("-", " ").title()),
                                                                            json.dumps("order" if t == "buy-beans" else t)))
    (folder / "index.html").write_text("<!doctype html><title>%s</title><script>\nif (false) {\n%s\n}\n</script>\n" % (c["app"], "\n".join(lines)))
    (folder / "widget.html").write_text("<!doctype html><div id=w></div>\n")


def prompt(c: dict, s: dict, folder: Path, feedback: str | None) -> str:
    surface = "the Hub" if s["surface"] == "hub" else "the Apps tab"
    head = "[Relay relevance campaign, scenario %s]" % c["id"]
    if feedback:
        ask = 'The person checked your rules and says: "%s" Fix relevance.json so it does what they asked at first: "%s"' % (feedback, c["sentence"])
    else:
        ask = 'The person says: "%s"' % c["sentence"]
    return (
        f"{head} {ask}\n\n"
        f"The app \"{c['app']}\" is in the folder {folder} (relay.json declares the widget \"{c['widget']}\"; it shows in {surface}). "
        f"What the app has: {c['facts']}\n\n"
        f"Write the rules for the widget \"{c['widget']}\" in {folder}/relevance.json, check them with "
        f"relay_relevance(action: \"check\", app: \"{c['app']}\", dir: \"{folder}\") until clean, and simulate them "
        f"(relay_relevance action \"simulate\" with app, widget, dir, events, data and expect) to make sure they do what the "
        f"person asked. Work only in that folder: the rules come from what the person said and what the app has, not from "
        f"other files on this machine. Do not push the app and do not message anyone: the person is not connected in this run. "
        f"Reply with one line when relevance.json is done.")


# ---------- the hidden expectations ----------

def band(priority) -> str:
    return "promoted" if priority >= 70 else ("demoted" if priority <= 30 else "normal")


def judge(c: dict, s: dict, folder: Path) -> dict:
    """The bot's relevance.json against the scenario's hidden expectations: show, and the priority band when the
    reference promotes or demotes the widget."""
    path = folder / "relevance.json"
    if not path.exists():
        return {"ok": False, "problem": "no relevance.json"}
    raw = path.read_bytes()
    from relay_browser.relevance import known_from_files
    import base64
    files = {p.name: base64.b64encode(p.read_bytes()).decode() for p in folder.iterdir() if p.is_file()}
    res = build_lock(raw, known_from_files(files))
    errors = [d for d in res["diagnostics"] if d["level"] == "error"]
    if errors:
        return {"ok": False, "problem": "checker errors: " + " | ".join("%s: %s" % (d["where"], d["msg"]) for d in errors[:3])}
    entry = res["lock"]["widgets"].get(c["widget"])
    if entry is None:
        return {"ok": False, "problem": "relevance.json has no spec for the widget %s" % c["widget"]}
    mine = entry["spec"]
    reference = compile_spec(s["spec"], s["known"])["compiled"]
    base = dict(s["base"], app=c["app"], widget=c["widget"])
    failed, checked = [], 0
    for e in s["expect"]:
        if "show" not in e:
            continue
        surface = e.get("surface") or base["surface"]
        ctx = context_at(base, s["run"], e["at"], surface)
        got = evaluate(mine, ctx)
        ref = evaluate(reference, ctx)
        checked += 1
        want = {"show": e["show"]}
        if e["show"] and band(ref["priority"]) != "normal":
            want["band"] = band(ref["priority"])
        ok = got["show"] is e["show"] and ("band" not in want or band(got["priority"]) == want["band"])
        if not ok:
            failed.append({"at": e["at"], "surface": surface, "want": want,
                           "got": {"show": got["show"], "priority": got["priority"], "rule": got["rule"], "reason": got["reason"]}})
    return {"ok": not failed, "checked": checked, "failed": failed, "spec": json.loads(raw)["widgets"][c["widget"]] if isinstance(json.loads(raw).get("widgets"), dict) else None,
            "warnings": [d["msg"] for d in res["diagnostics"] if d["level"] == "warning"]}


def feedback_for(s: dict, failed: list) -> str:
    """One line in the owner's words about the first failed expectation."""
    f = failed[0]
    when = fmt_time(f["at"], Zone(s["base"]))
    where = " in the Hub" if f["surface"] == "hub" and s["surface"] != "hub" else (" in my Apps tab" if f["surface"] == "apps" and s["surface"] != "apps" else "")
    want = "shown" if f["want"]["show"] else "hidden"
    if f["want"].get("band") == "promoted":
        want += " and near the top"
    elif f["want"].get("band") == "demoted":
        want += " but at the end"
    got = "shown" if f["got"]["show"] else "hidden"
    if f["got"]["show"] and f["want"]["show"]:
        got = "shown with priority %s" % f["got"]["priority"]
    return "At %s%s I expected the widget to be %s, but it was %s. %s" % (when, where, want, got, situation(s, f["at"]))


def readable(value, zone):
    """A value with its instants (ms since 1970 in this decade) written as local times."""
    if isinstance(value, (int, float)) and not isinstance(value, bool) and 1.5e12 < value < 2.2e12:
        return fmt_time(int(value), zone)
    if isinstance(value, dict):
        return {k: readable(v, zone) for k, v in value.items()}
    if isinstance(value, list):
        return [readable(v, zone) for v in value]
    return value


def situation(s: dict, at: int) -> str:
    """What the person's situation was at that time (the inputs, never the expectations), so the bot can reproduce
    it in a simulation: each event type with its count and times, each data key with when it was last pushed, the
    state, the place, the device."""
    zone = Zone(s["base"])
    events = [e for e in (s["base"].get("events") or []) + (s["run"].get("events") or []) if e["t"] <= at]
    parts = []
    if events:
        by_type = {}
        for e in sorted(events, key=lambda e: e["t"]):
            by_type.setdefault(e["type"], []).append(e)
        for typ, es in by_type.items():
            if len(es) == 1:
                parts.append("%s once, at %s%s" % (typ, fmt_time(es[0]["t"], zone),
                                                   (" with " + json.dumps(readable(es[0]["props"], zone), ensure_ascii=False)[:120]) if es[0].get("props") else ""))
            else:
                parts.append("%s %d times (first %s, last %s%s)" % (typ, len(es), fmt_time(es[0]["t"], zone), fmt_time(es[-1]["t"], zone),
                                                                (" with " + json.dumps(readable(es[-1]["props"], zone), ensure_ascii=False)[:120]) if es[-1].get("props") else ""))
    else:
        parts.append("no events yet")
    pushed = {}
    for key, value in (s["base"].get("data") or {}).items():
        pushed[key] = (value, (s["base"].get("dataUpdated") or {}).get(key))
    for d in s["run"].get("data") or []:
        if d["t"] <= at:
            pushed[d["key"]] = (d["value"], d["t"])
    for key, (value, when) in pushed.items():
        parts.append("data.%s = %s%s" % (key, json.dumps(readable(value, zone), ensure_ascii=False)[:120],
                                         (", pushed %s" % fmt_time(when, zone)) if when else ""))
    for key in ("state", "place", "device"):
        if s["base"].get(key):
            parts.append("%s: %s" % (key, json.dumps(s["base"][key], ensure_ascii=False)[:120]))
    return "(By then: " + "; ".join(parts) + ".)"


# ---------- the bot ----------

SESSION_ID = re.compile(r"session_id:\s*(\S+)")


def session_of(transcript: Path) -> str | None:
    """The Hermes session id a oneshot run prints (`session_id: local-…`)."""
    if not transcript.exists():
        return None
    found = SESSION_ID.findall(transcript.read_text(errors="replace"))
    return found[-1] if found else None


# Paths whose reading means the bot saw the hidden expectations or the harness's records.
EXPECTATION_MARKERS = ("infra/relay-browser/relevance", "catalog.json", "campaign.json", "vectors/scenarios.json",
                       "transcript-", "prompt-", "results.json", "report.md", "relay-relevance-campaign", "calls-")
# Path keys a file tool's arguments may hold.
PATH_KEYS = ("path", "file_path", "file", "filename", "dir", "directory", "folder", "cwd", "root", "workdir", "target_path")
_PATCH_FILE = re.compile(r"\*\*\* (?:Update|Add|Delete) File: *(.+)")
_ABS_PATH = re.compile(r"(?:(?<=[\s'\"=(<>|;])|^)(~?/[\w.@%+-]+(?:/[\w.@%+-]+)+)")
_PROMPT_FOLDER = re.compile(r"is in the folder (\S+) \(")
# Calls that write or edit (the bot's own work) and calls that only read or search: both count when they leave the folder.
FILE_TOOLS_DEFAULT_CWD = ("search_files", "list_files", "list_directory", "glob")


def call_paths(name: str, arguments: dict) -> list:
    """The paths one tool call touches (relative ones as given), and for a search with no path, its working folder."""
    if not isinstance(arguments, dict):
        return []
    out = []
    for key in PATH_KEYS:
        v = arguments.get(key)
        if isinstance(v, str) and v.strip():
            out.append(v.strip())
        elif isinstance(v, list):
            out.extend(x for x in v if isinstance(x, str))
    if name == "relay_relevance" and not arguments.get("dir"):
        out = [x for x in out if x != arguments.get("target")]
    if isinstance(arguments.get("patch"), str):
        out.extend(m.strip() for m in _PATCH_FILE.findall(arguments["patch"]))
    if name in ("terminal", "shell", "bash", "execute_code") and isinstance(arguments.get("command") or arguments.get("code"), str):
        text = arguments.get("command") or arguments.get("code")
        out.extend(_ABS_PATH.findall(text))
        out.extend("marker:" + m for m in EXPECTATION_MARKERS if m in text)
        if not _ABS_PATH.findall(text):
            out.append(".")      # a command with no path works in its folder: not outside, but noted as a terminal call
    if name in FILE_TOOLS_DEFAULT_CWD and not any(arguments.get(k) for k in PATH_KEYS):
        out.append(".")
    return out


def outside_paths(calls: list, cwd: str | None, folder: Path | None) -> list:
    """[{tool, path, expectations}] for each path a call touched outside the app folder (relative paths resolved
    against the session's working directory). The skill's references are allowed."""
    if folder is None:
        return []
    root = os.path.realpath(str(folder))
    base = os.path.realpath(cwd) if cwd else root
    found = []
    for name, arguments in calls:
        if name == "relay_relevance" and isinstance(arguments, dict) and arguments.get("dir") is None:
            continue      # the tool resolves its app itself; only a dir it is given is a path
        for raw in call_paths(name, arguments):
            if raw.startswith("marker:"):
                # A command that names the expectations or the records, wherever it runs.
                found.append({"tool": name, "path": raw[len("marker:"):], "expectations": True})
                continue
            if "/skills/relay/" in raw or raw.startswith("skills/relay/"):
                continue
            path = os.path.realpath(os.path.join(base, os.path.expanduser(raw)))
            if path == root or path.startswith(root + os.sep):
                continue
            found.append({"tool": name, "path": raw[:200], "expectations": any(m in raw for m in EXPECTATION_MARKERS)})
    return found


def count_session(db: Path, session: str, folder: Path | None = None) -> dict | None:
    """relay_relevance calls of one Hermes session, read (read-only) from the profile's state.db: the tools run in
    the gateway, which does not see RELAY_RELEVANCE_LOG. A call is a function call named relay_relevance or one
    inside a tool_call wrapper ({calls: [{name, arguments}]}); its result is the tool message of the same id."""
    if not db.exists() or not session:
        return None
    try:
        con = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=10)
        rows = con.execute("select role, tool_calls, tool_name, tool_call_id, content from messages where session_id = ? order by id",
                           (session,)).fetchall()
        try:
            cwd_row = con.execute("select cwd from sessions where id = ?", (session,)).fetchone()
        except sqlite3.Error:
            cwd_row = None
        con.close()
    except sqlite3.Error:
        return None
    actions, results, every = {}, {}, []
    for role, tool_calls, tool_name, call_id, content in rows:
        if role == "assistant" and tool_calls:
            try:
                calls = json.loads(tool_calls)
            except ValueError:
                continue
            for call in calls if isinstance(calls, list) else []:
                fn = call.get("function") or {}
                cid = call.get("id") or call.get("call_id")
                try:
                    arguments = json.loads(fn.get("arguments") or "{}")
                except ValueError:
                    arguments = {}
                if fn.get("name") == "relay_relevance":
                    actions.setdefault(cid, []).append(arguments.get("action"))
                elif isinstance(arguments, dict) and isinstance(arguments.get("calls"), list):
                    for inner in arguments["calls"]:
                        if isinstance(inner, dict) and inner.get("name") == "relay_relevance":
                            actions.setdefault(cid, []).append((inner.get("arguments") or {}).get("action"))
                        if isinstance(inner, dict):
                            every.append((inner.get("name"), inner.get("arguments") or {}))
                if not (isinstance(arguments, dict) and isinstance(arguments.get("calls"), list)):
                    every.append((fn.get("name"), arguments))
        elif role == "tool" and tool_name == "relay_relevance":
            results.setdefault(call_id, []).append(content or "")
    out = {"checker_rounds": 0, "checker_errors": 0, "simulate_calls": 0, "calls": 0, "session": session}
    for cid, acts in actions.items():
        replies = results.get(cid, [])
        for i, action in enumerate(acts):
            out["calls"] += 1
            reply = replies[i] if i < len(replies) else (replies[-1] if replies else "")
            try:
                ok = bool(json.loads(reply).get("ok"))
            except (ValueError, AttributeError):
                ok = '"ok": true' in reply
            if action in ("check", "set"):
                out["checker_rounds"] += 1
                out["checker_errors"] += 0 if ok else 1
            elif action == "simulate":
                out["simulate_calls"] += 1
    outside = outside_paths(every, cwd_row[0] if cwd_row else None, folder)
    out["contaminated"] = bool(outside)
    out["expectations_seen"] = any(x["expectations"] for x in outside)
    out["outside"] = outside[:12]
    out["tool_calls"] = len(every)
    return out


def run_hermes(text: str, args, log: Path, transcript: Path, folder: Path) -> dict:
    qfile = transcript.parent / transcript.name.replace("transcript", "prompt")
    qfile.write_text(text)
    env = dict(os.environ, RELAY_RELEVANCE_LOG=str(log))
    for k in ("RELAY_BROWSER_USER_ID", "RELAY_BROWSER_CHANNEL_ID"):
        env.pop(k, None)
    # --in: the bot works in the app's folder, not in this repository (whose catalog holds the hidden expectations).
    cmd = [args.hermes, "-p", args.profile, "chat", "-Q", "--oneshot", "--in", str(folder), "--query-file", str(qfile)]
    if args.toolsets:
        cmd += ["-t", args.toolsets]
    began = time.monotonic()
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=args.timeout, env=env)
        transcript.write_text(out.stdout + ("\n--- stderr ---\n" + out.stderr if out.stderr else ""))
        return {"exit": out.returncode, "seconds": round(time.monotonic() - began, 1), "reply": out.stdout.strip()[-500:]}
    except subprocess.TimeoutExpired as e:
        transcript.write_text((e.stdout or "") if isinstance(e.stdout, str) else "")
        return {"exit": None, "timeout": True, "seconds": round(time.monotonic() - began, 1)}


def run_fake(c: dict, s: dict, folder: Path, attempt: int, args, log: Path) -> dict:
    """--dry: a fake bot. It writes the catalog's own spec, except that a scenario in --dry-fail always gets a
    wrong one and every fifth scenario gets a wrong one on its first attempt; it checks and simulates in process."""
    os.environ["RELAY_RELEVANCE_LOG"] = str(log)
    for k in ("RELAY_BROWSER_USER_ID", "RELAY_BROWSER_CHANNEL_ID", "MATTERMOST_URL", "MATTERMOST_TOKEN"):
        os.environ.pop(k, None)
    from relay_browser import relevance
    index = [x[0]["id"] for x in load()].index(c["id"])
    wrong = c["id"] in args.dry_fail or (attempt == 1 and index % 5 == 1)
    spec = {"rules": [{"id": "always", "when": "true", "priority": 50}]} if wrong else s["spec"]
    (folder / "relevance.json").write_text(json.dumps({"widgets": {c["widget"]: spec}}, indent=2) + "\n")
    relevance.relay_relevance({"action": "check", "app": c["app"], "dir": str(folder)})
    relevance.relay_relevance({"action": "simulate", "app": c["app"], "widget": c["widget"], "dir": str(folder), "days": 3, "empty": True})
    return {"exit": 0, "seconds": 0.0, "reply": "fake: wrote %s" % ("a wrong spec" if wrong else "the catalog's spec")}


def count_calls(log: Path) -> dict:
    rows = []
    if log.exists():
        for line in log.read_text().splitlines():
            try:
                rows.append(json.loads(line))
            except ValueError:
                pass
    return {"checker_rounds": sum(1 for r in rows if r.get("action") in ("check", "set")),
            "checker_errors": sum(1 for r in rows if r.get("action") in ("check", "set") and not r.get("ok")),
            "simulate_calls": sum(1 for r in rows if r.get("action") == "simulate"),
            "calls": len(rows)}


def run_scenario(c: dict, s: dict, args) -> dict:
    work = Path(args.out) / c["id"]
    # The app folder the bot sees is apart from the records (prompts, transcripts, feedback): out/apps/<id>.
    folder = Path(args.out) / "apps" / c["id"]
    work.mkdir(parents=True, exist_ok=True)
    prepare_folder(folder, c, s)
    record = {"id": c["id"], "sentence": c["sentence"], "attempts": [], "pass": False}
    feedback = None
    for attempt in range(1, args.attempts + 1):
        log = work / ("calls-%d.jsonl" % attempt)
        log.unlink(missing_ok=True)
        text = prompt(c, s, folder, feedback)
        (work / ("prompt-%d.txt" % attempt)).write_text(text)
        if args.dry:
            run = run_fake(c, s, folder, attempt, args, log)
        else:
            run = run_hermes(text, args, log, work / ("transcript-%d.txt" % attempt), folder)
        verdict = judge(c, s, folder)
        calls = count_calls(log)
        if not args.dry:
            session = session_of(work / ("transcript-%d.txt" % attempt))
            counted = count_session(Path(args.state_db), session, folder) if session else None
            if counted and counted["calls"] >= calls["calls"]:
                calls = counted
        record["attempts"].append({"attempt": attempt, "feedback": feedback, **run, **calls,
                                   "ok": verdict["ok"], "problem": verdict.get("problem"), "failed": verdict.get("failed")})
        record["final_spec"] = verdict.get("spec")
        record["warnings"] = verdict.get("warnings")
        if verdict["ok"]:
            record["pass"] = True
            break
        feedback = verdict.get("problem") and ("Your rules did not work: %s." % verdict["problem"]) or feedback_for(s, verdict["failed"])
    record["attempts_used"] = len(record["attempts"])
    record["checker_rounds"] = sum(a["checker_rounds"] for a in record["attempts"])
    record["simulate_calls"] = sum(a["simulate_calls"] for a in record["attempts"])
    record["seconds"] = round(sum(a.get("seconds") or 0 for a in record["attempts"]), 1)
    if not args.dry:
        totals(record)
    return record


def totals(r: dict) -> dict:
    """A scenario's contamination: any attempt whose tool calls left its app folder; a clean pass has none."""
    r["contaminated"] = any(a.get("contaminated") for a in r["attempts"])
    r["expectations_seen"] = any(a.get("expectations_seen") for a in r["attempts"])
    r["clean_pass"] = bool(r["pass"]) and not r["contaminated"]
    return r


def report(results: list, args) -> str:
    passed = sum(1 for r in results if r["pass"])
    clean = sum(1 for r in results if r.get("clean_pass"))
    dirty = [r["id"] for r in results if r.get("contaminated")]
    lines = ["# Relevance campaign%s" % (" (dry run: a fake model)" if args.dry else ""), "",
             "%d of %d scenarios pass within %d attempts, %s (bar: %d of 24). Profile `%s`." % (
                 passed, len(results), args.attempts,
                 ("**%d clean** (no attempt read, listed or searched outside its app folder)" % clean)
                 if any("contaminated" in r for r in results) else "cleanliness not checked (no Hermes sessions)",
                 PASS_BAR, args.profile), ""]
    if dirty:
        lines += ["Contaminated (an attempt left its app folder): %s%s." % (", ".join(dirty), "; the hidden expectations or the harness's records were reachable in: %s" % ", ".join(
            r["id"] for r in results if r.get("expectations_seen")) if any(r.get("expectations_seen") for r in results) else ""), ""]
    lines += ["| Scenario | Pass | Clean | Attempts | Checker rounds | Simulate calls | Seconds | Last problem |", "|---|---|---|---|---|---|---|---|"]
    for r in results:
        last = r["attempts"][-1]
        zone = Zone({"tzOffsetMin": 180})
        problem = last.get("problem") or ("; ".join("at %s want %s, got %s" % (fmt_time(f["at"], zone), f["want"], "shown" if f["got"]["show"] else "hidden")
                                                    for f in (last.get("failed") or [])[:2]))
        outside = [o for a in r["attempts"] for o in (a.get("outside") or [])]
        if outside:
            problem = ((problem + "; ") if problem else "") + "outside: " + ", ".join("%s %s" % (o["tool"], o["path"]) for o in outside[:3])
        clean = "—" if "contaminated" not in r else ("yes" if not r["contaminated"] else ("**no: expectations**" if r.get("expectations_seen") else "**no**"))
        lines.append("| %s | %s | %s | %d | %d | %d | %s | %s |" % (r["id"], "yes" if r["pass"] else "**no**", clean, r["attempts_used"], r["checker_rounds"],
                                                              r["simulate_calls"], r["seconds"], (problem or "").replace("|", "/")[:220]))
    lines += ["", "Each scenario's folder holds the prompts, transcripts and call counts; the app the bot worked in (and its "
              "relevance.json) is apps/<scenario>. Checker rounds and simulate calls come from each attempt's Hermes session "
              "(--recount fills them in afterwards)."]
    return "\n".join(lines) + "\n"


def recount(out_dir: Path, state_db: Path) -> dict:
    """--recount: fill each attempt's checker rounds and simulate calls from its Hermes session, post hoc."""
    path = out_dir / "results.json"
    data = json.loads(path.read_text())
    changed = 0
    for r in data["scenarios"]:
        folder = out_dir / "apps" / r["id"]
        if not folder.exists() and (out_dir / r["id"] / "app").exists():
            folder = out_dir / r["id"] / "app"       # the first layout (the app inside the records)
        # The folder the bot was given, as the prompt names it (a copied or moved --out keeps its old paths).
        prompt = out_dir / r["id"] / "prompt-1.txt"
        named = _PROMPT_FOLDER.findall(prompt.read_text()) if prompt.exists() else []
        if named:
            folder = Path(named[0])
        for a in r["attempts"]:
            session = a.get("session") or session_of(out_dir / r["id"] / ("transcript-%d.txt" % a["attempt"]))
            counted = count_session(state_db, session, folder) if session else None
            if counted is None:
                continue
            for k in ("checker_rounds", "checker_errors", "simulate_calls", "calls", "session", "contaminated",
                      "expectations_seen", "outside", "tool_calls"):
                if a.get(k) != counted[k]:
                    a[k] = counted[k]
                    changed += 1
        r["checker_rounds"] = sum(a.get("checker_rounds") or 0 for a in r["attempts"])
        r["simulate_calls"] = sum(a.get("simulate_calls") or 0 for a in r["attempts"])
        totals(r)
    data["passed"] = sum(1 for r in data["scenarios"] if r["pass"])
    data["clean_passed"] = sum(1 for r in data["scenarios"] if r.get("clean_pass"))
    data["contaminated"] = [r["id"] for r in data["scenarios"] if r.get("contaminated")]
    path.write_text(json.dumps(data, indent=1, ensure_ascii=False) + "\n")
    args = argparse.Namespace(dry=data.get("dry"), attempts=data.get("attempts", 3), profile=data.get("profile", "relaybrowser"))
    (out_dir / "report.md").write_text(report(data["scenarios"], args))
    return {"scenarios": len(data["scenarios"]), "fields_changed": changed}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", required=True)
    ap.add_argument("--only", default="")
    ap.add_argument("--profile", default="relaybrowser")
    ap.add_argument("--hermes", default="hermes")
    ap.add_argument("--toolsets", default="")
    ap.add_argument("--attempts", type=int, default=3)
    ap.add_argument("--timeout", type=float, default=600)
    ap.add_argument("--dry", action="store_true")
    ap.add_argument("--dry-fail", default="")
    ap.add_argument("--state-db", default=None,
                    help="the profile's Hermes state.db (read only): tool calls are counted from each attempt's session")
    ap.add_argument("--recount", action="store_true", help="only recount checker rounds in an existing --out from the sessions")
    args = ap.parse_args(argv)
    if args.state_db is None:
        args.state_db = str(Path.home() / ".hermes" / "profiles" / args.profile / "state.db")
    if args.recount:
        print(json.dumps(recount(Path(args.out), Path(args.state_db))))
        return 0
    args.dry_fail = [x for x in args.dry_fail.split(",") if x]
    Path(args.out).mkdir(parents=True, exist_ok=True)
    only = [x for x in args.only.split(",") if x]
    results_path = Path(args.out) / "results.json"
    previous = {}
    if results_path.exists():
        try:
            previous = {r["id"]: r for r in json.loads(results_path.read_text())["scenarios"]}
        except (ValueError, KeyError):
            previous = {}
    results = []
    for c, s in load():
        if only and c["id"] not in only:
            if c["id"] in previous:
                results.append(previous[c["id"]])
            continue
        print("…", c["id"], flush=True)
        r = run_scenario(c, s, args)
        print("  %s after %d attempt(s), %d checker round(s)" % ("PASS" if r["pass"] else "FAIL", r["attempts_used"], r["checker_rounds"]), flush=True)
        results.append(r)
    passed = sum(1 for r in results if r["pass"])
    out = {"dry": args.dry, "profile": args.profile, "attempts": args.attempts, "pass_bar": PASS_BAR, "passed": passed,
           "clean_passed": sum(1 for r in results if r.get("clean_pass")),
           "contaminated": [r["id"] for r in results if r.get("contaminated")],
           "total": len(results), "met_bar": passed >= PASS_BAR and len(results) == 24, "scenarios": results}
    results_path.write_text(json.dumps(out, indent=1, ensure_ascii=False) + "\n")
    (Path(args.out) / "report.md").write_text(report(results, args))
    print("%d/%d pass (bar %d/24): %s" % (passed, len(results), PASS_BAR, Path(args.out) / "report.md"))
    return 0 if out["met_bar"] or (only and passed == len(results)) else 1


if __name__ == "__main__":
    sys.exit(main())
