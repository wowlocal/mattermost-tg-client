#!/usr/bin/env python3
"""What a Hermes profile's self-improvement learned about Relay, read-only.

Hermes's curator (and the agent itself) rewrite skills after sessions and log every change in
``<profile>/skills/.curator_ledger.jsonl``, with the files' contents kept by sha256 in
``<profile>/.curator_backups/blobs/``. We keep Relay knowledge in one skill, ``skills/relay`` here, installed into the
profile as ``skills/relay``; the bot's edits to it, and Relay lessons it still writes into other skills, are the
signal of what works and what confuses it.

Prints:
  (a) the ledger entries since a date that are about Relay: anything on the ``relay`` skill, and any change whose
      before/after files mention Relay (relay_browser, client_browser_, relay_app, relay_widget, ...), with time,
      actor, action, skill, files and a short diff summary (lines added/removed, the Relay lines added);
  (b) a unified diff of the profile's ``skills/relay/`` against this repo's baseline ``skills/relay/``.

Usage:
  tools/hermes-relay-browser/skill_signal.py [--profile relaybrowser] [--since 2026-12-01] [--full] [--no-ledger]

Dev loop:
  1. After changing the plugin (tools, GUIDANCE strings, behaviour), update ``skills/relay`` in the same change and
     install it into the dev profile: ``cp -R tools/hermes-relay-browser/skills/relay ~/.hermes/profiles/relaybrowser/skills/``.
  2. After a test campaign (or a few days of real use), run this script.
  3. Fold the good edits back into the repo's ``skills/relay`` (then reinstall, so the profile and repo match again).
     The plugin's skill guard (``relay_browser/skill_guard.py``) keeps the shipped text, so the bot's edits are
     additions, ``Correction:`` lines and ``references/local-notes.md`` (its versions of shipped text a restore put
     back). After changing ``skills/relay``, regenerate ``relay_browser/skill_baseline.json``:
     ``python3 -m relay_browser.skill_guard baseline``.
  4. Where the edits reveal confusion (the bot working around a tool, a guidance line it misreads, a result it
     second-guesses), fix the plugin or its guidance instead of only teaching the skill.
  5. Relay lessons written into other skills (hermes-agent, computer-use, ...) mean the skill was not found or not
     trusted: move them into ``skills/relay`` and check the skill's description.

Standard library only; it never writes anything.
"""

from __future__ import annotations

import argparse
import difflib
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

REPO_SKILL = Path(__file__).resolve().parent / "skills" / "relay"
# Relay's identifiers, any case; the bare word only capitalised (a lowercase "relay" is usually a mail or TURN relay).
RELAY_RE = re.compile(r"relay_browser|relay_apps?|relay_widgets?|relay_context|client_browser_|org\.relaychat"
                      r"|relay\.(?:data|fetch|browse|agent|widget|json|onData)|\bRelay\b")


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--profile", default="relaybrowser", help="Hermes profile name (default relaybrowser); 'default' is ~/.hermes")
    p.add_argument("--since", default=None, help="ISO date or time (UTC), e.g. 2026-12-01; default: everything")
    p.add_argument("--full", action="store_true", help="print each ledger change's whole unified diff, not a summary")
    p.add_argument("--no-ledger", action="store_true", help="only the baseline diff (b)")
    p.add_argument("--no-baseline", action="store_true", help="only the ledger (a)")
    return p.parse_args()


def profile_home(name: str) -> Path:
    root = Path.home() / ".hermes"
    return root if name == "default" else root / "profiles" / name


def parse_since(text: str | None) -> datetime | None:
    if not text:
        return None
    dt = datetime.fromisoformat(text.replace("Z", "+00:00"))
    return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def read_blob(blobs: Path, sha: str | None) -> str | None:
    if not sha or not re.fullmatch(r"[0-9a-f]{64}", sha):
        return None
    path = blobs / sha
    try:
        return path.read_bytes().decode("utf-8", "replace")
    except OSError:
        return None


def changed_lines(before: str | None, after: str | None) -> list[str]:
    old, new = (before or "").splitlines(), (after or "").splitlines()
    return [l[1:] for l in difflib.unified_diff(old, new, lineterm="", n=0)
            if l[:1] in "+-" and not l.startswith(("+++", "---"))]


def short_path(path: str, home: Path) -> str:
    for base in (home / "skills", Path.home() / ".hermes" / "skills", home):
        try:
            return str(Path(path).relative_to(base))
        except ValueError:
            continue
    return path


def entry_files(entry: dict) -> dict[str, tuple[str | None, str | None]]:
    """path -> (before sha, after sha)."""
    files: dict[str, list] = {}
    for side, idx in (("before", 0), ("after", 1)):
        for item in entry.get(side) or []:
            if isinstance(item, dict) and item.get("path"):
                files.setdefault(item["path"], [None, None])[idx] = item.get("sha256")
    return {p: (b, a) for p, (b, a) in files.items()}


def summarize_change(before: str | None, after: str | None, full: bool, label: str) -> list[str]:
    old = (before or "").splitlines()
    new = (after or "").splitlines()
    if before is None and after is None:
        return ["      (contents not kept: blobs missing)"]
    diff = list(difflib.unified_diff(old, new, f"a/{label}", f"b/{label}", lineterm="", n=1))
    added = [l[1:] for l in diff if l.startswith("+") and not l.startswith("+++")]
    removed = [l[1:] for l in diff if l.startswith("-") and not l.startswith("---")]
    state = "created" if before is None else "deleted" if after is None else "changed"
    out = [f"      {state}: +{len(added)} -{len(removed)} lines"]
    if full:
        out += ["      " + l for l in diff]
        return out
    relay_added = [l.strip() for l in added if l.strip() and RELAY_RE.search(l)]
    shown = relay_added or [l.strip() for l in added if l.strip()]
    for line in shown[:4]:
        out.append("      + " + (line if len(line) <= 160 else line[:157] + "..."))
    if len(shown) > 4:
        out.append(f"      + ... {len(shown) - 4} more added line(s){' about Relay' if relay_added else ''}")
    if not added:
        for line in [l.strip() for l in removed if l.strip()][:2]:
            out.append("      - " + (line if len(line) <= 160 else line[:157] + "..."))
    return out


def ledger_report(home: Path, since: datetime | None, full: bool) -> int:
    ledger = home / "skills" / ".curator_ledger.jsonl"
    blobs = home / ".curator_backups" / "blobs"
    print(f"== (a) Relay-related skill changes in {ledger}" + (f" since {since.isoformat()}" if since else ""))
    if not ledger.exists():
        print("   no ledger (self-improvement has not changed any skill in this profile yet)")
        return 0
    shown = 0
    per_skill: dict[str, int] = {}
    with ledger.open(encoding="utf-8") as fh:
        for raw in fh:
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            try:
                ts = datetime.fromisoformat(str(entry.get("ts", "")).replace("Z", "+00:00"))
            except ValueError:
                continue
            if since and ts < since:
                continue
            skill = str(entry.get("skill", ""))
            files = entry_files(entry)
            contents = {p: (read_blob(blobs, b), read_blob(blobs, a)) for p, (b, a) in files.items()}
            # About Relay: the relay skill, a file under skills/relay, or a change whose added or removed lines name
            # Relay (not merely a file that mentions it somewhere).
            about_relay = skill == "relay" or any(
                "/skills/relay/" in p or "relay" in Path(p).name.lower()
                or any(RELAY_RE.search(l) for l in changed_lines(b, a)) for p, (b, a) in contents.items())
            if not about_relay:
                continue
            shown += 1
            per_skill[skill] = per_skill.get(skill, 0) + 1
            evidence = entry.get("evidence") or {}
            where = "" if skill == "relay" else "   <- Relay knowledge outside skills/relay"
            print(f"\n-- {ts.strftime('%Y-%m-%d %H:%M:%S')}Z  {entry.get('actor', '?'):7s} {entry.get('action', '?'):10s} "
                  f"skill={skill}{where}")
            if evidence.get("session_id"):
                print(f"   session {evidence['session_id']}" + (f", file {evidence['file_path']}" if evidence.get("file_path") else ""))
            for path, (before, after) in contents.items():
                label = short_path(path, home)
                print(f"   {label}")
                print("\n".join(summarize_change(before, after, full, label)))
    print(f"\n   {shown} Relay-related change(s)" + (": " + ", ".join(f"{k} {v}" for k, v in sorted(per_skill.items())) if per_skill else ""))
    return shown


def read_tree(root: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if not root.is_dir():
        return out
    for path in sorted(root.rglob("*")):
        rel = path.relative_to(root)
        if path.is_file() and not any(part.startswith(".") or part == "__pycache__" for part in rel.parts):
            out[rel.as_posix()] = path.read_bytes().decode("utf-8", "replace")
    return out


def baseline_report(home: Path) -> int:
    installed = home / "skills" / "relay"
    print(f"\n== (b) {installed} against the repo baseline {REPO_SKILL}")
    if not REPO_SKILL.is_dir():
        print("   no baseline in the repo")
        return 0
    if not installed.is_dir():
        print("   not installed in this profile")
        return 0
    base, prof = read_tree(REPO_SKILL), read_tree(installed)
    changed = 0
    for rel in sorted(set(base) | set(prof)):
        old, new = base.get(rel), prof.get(rel)
        if old == new:
            continue
        changed += 1
        diff = difflib.unified_diff((old or "").splitlines(), (new or "").splitlines(),
                                    "/dev/null" if old is None else f"repo/{rel}",
                                    "/dev/null" if new is None else f"profile/{rel}", lineterm="")
        print("\n".join(diff))
    print(f"   {'identical' if not changed else f'{changed} file(s) differ'}")
    return changed


def main() -> int:
    args = parse_args()
    home = profile_home(args.profile)
    if not home.is_dir():
        print(f"no profile at {home}", file=sys.stderr)
        return 2
    if not args.no_ledger:
        ledger_report(home, parse_since(args.since), args.full)
    if not args.no_baseline:
        baseline_report(home)
    return 0


if __name__ == "__main__":
    sys.exit(main())
