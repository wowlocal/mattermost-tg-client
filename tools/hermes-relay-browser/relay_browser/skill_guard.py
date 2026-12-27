"""Keep the text the ``relay`` skill ships with, while the bot keeps improving the skill.

Hermes's post-session self-improvement review (and the agent itself) edits skills with ``skill_manage``: a ``patch``
is a find-and-replace whose ``new_string`` may drop or reword what it matched, ``patch`` with ``content`` and
``write_file`` rewrite a whole file, ``remove_file``/``delete`` remove them. Nothing in Hermes stops it from deleting
the shipped guidance short of ``hermes curator lock``, which also stops every useful edit. This module protects only
the shipped text:

- **The guard** (``pre_tool_call`` hook): a ``skill_manage`` call (single op or batch) that would leave a shipped
  sentence of the ``relay`` skill out of a file is refused with a message saying which sentences and how to add the
  lesson instead (keep them, add lines next to them, ``Correction:`` after a rule that is wrong). Additions, and
  changes to the bot's own earlier additions, pass. The file tools ``write_file``/``patch`` on the skill's files are
  checked the same way. Nothing is written by the guard.
- **The restore** (``restore`` here, the CLI, and optionally on plugin load): any shipped sentence that went missing
  anyway (an edit from before the guard, a terminal ``sed``) is put back where it was; the bot's lines that replaced
  it move to ``references/local-notes.md`` with the section they were in; its insertions stay in place.

A shipped sentence is compared without regard to whitespace and line wrapping, so rewrapping a paragraph or adding a
sentence inside it is fine; rewording one is not. The baseline is ``skill_baseline.json`` beside this file (the
plugin is installed without the repo's ``skills/`` folder), regenerated from ``skills/relay`` with
``python3 -m relay_browser.skill_guard baseline`` (a test fails when they differ).

Config (``plugins.entries.relay_browser``): ``skill_guard: all`` (default; every agent write), ``review`` (only the
background review and curator) or ``off``; ``skill_guard_restore_on_load: true`` restores the profile's copy when the
plugin loads (default off: the deploy runs ``restore``).

Live reload: ``hermes plugins disable`` / ``enable`` makes the running gateway force a rediscovery, which clears every
plugin hook, re-imports this package and runs ``register()`` again; Hermes looks hooks up on every tool call, so the
guard (and a new baseline) applies from the next tool call, the background review included, with no gateway restart.
The restore on load runs on every such reload, in each process that loads the plugin (the enabling CLI process
first, then the gateway); it is idempotent.

CLI, from tools/hermes-relay-browser:
    python3 -m relay_browser.skill_guard baseline            # regenerate skill_baseline.json from skills/relay
    python3 -m relay_browser.skill_guard check <skill dir>   # list shipped sentences missing from an installed copy
    python3 -m relay_browser.skill_guard restore <skill dir> [--dry-run]
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import logging
import re
import sys
from collections import Counter
from pathlib import Path

logger = logging.getLogger(__name__)

SKILL_NAME = "relay"
PLUGIN_ID = "relay_browser"
BASELINE_FILE = Path(__file__).resolve().parent / "skill_baseline.json"
REPO_SKILL = Path(__file__).resolve().parent.parent / "skills" / SKILL_NAME
NOTES_FILE = "references/local-notes.md"
# Units shorter than this ("**Finish.**", "e.g.", a lone "}") are not checked: they match anywhere and say little.
MIN_UNIT = 12
# How many missing sentences a refusal quotes.
QUOTE_MAX = 6

_FENCE = re.compile(r"^\s*(```|~~~)")
_MARKER = re.compile(r"^\s*(?:#{1,6}\s+|[-*+]\s+|\d+[.)]\s+|>\s*)")
_BLOCK_START = re.compile(r"^\s*(?:#{1,6}\s|[-*+]\s|\d+[.)]\s|\||>|---\s*$)")
# A sentence ends at . ! ? (optionally closed by ** * _ ` " ' ) ]) and whitespace.
_SENTENCE_END = re.compile(r"(?:(?<=[.!?])|(?<=[.!?][*_`\"')\]])|(?<=[.!?]\*\*))\s+(?=\S)")
_WS = re.compile(r"\s+")

_NOTES_HEADER = (
    "# Local notes\n\n"
    "Your earlier edits that changed text shipped with this skill. The shipped text is back in place (the developers\n"
    "maintain it and other sessions depend on it); your version is kept here, under the file and section it was in.\n"
    "Where it is the better rule, follow it and keep it; the developers fold these into the shipped skill.\n")


# MARK: units


def _norm(text: str) -> str:
    return _WS.sub(" ", text).strip()


def _blocks(text: str) -> list[str]:
    """Paragraphs, list items, headings, table rows and code lines, each as one string."""
    blocks: list[str] = []
    current: list[str] = []
    in_code = False

    def flush() -> None:
        if current:
            blocks.append(" ".join(current))
            current.clear()

    for line in text.splitlines():
        if _FENCE.match(line):
            flush()
            in_code = not in_code
            continue
        if in_code:
            flush()
            blocks.append(line)
            continue
        if not line.strip():
            flush()
            continue
        if _BLOCK_START.match(line):
            flush()
        current.append(line)
    flush()
    return blocks


def units(text: str) -> list[str]:
    """The checked pieces of *text*: each sentence of each block, whitespace collapsed, list/heading marker dropped."""
    out: list[str] = []
    for block in _blocks(text):
        block = _norm(_MARKER.sub("", block, count=1))
        for piece in _SENTENCE_END.split(block):
            piece = piece.strip()
            if len(piece) >= MIN_UNIT:
                out.append(piece)
    return out


def missing_units(base: str, new: str) -> list[str]:
    """The units of *base* that *new* no longer holds (as often as *base* does), in *base* order."""
    hay = _norm(new)
    need = Counter(units(base))
    short = {u for u, n in need.items() if hay.count(u) < n}
    seen: set[str] = set()
    out = []
    for u in units(base):
        if u in short and u not in seen:
            seen.add(u)
            out.append(u)
    return out


# MARK: baseline


def build_baseline(skill_dir: Path = REPO_SKILL) -> dict:
    files = {}
    for path in sorted(skill_dir.rglob("*")):
        if path.is_file() and path.suffix == ".md":
            files[path.relative_to(skill_dir).as_posix()] = path.read_text(encoding="utf-8")
    digest = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()[:16]
    return {"skill": SKILL_NAME, "sha": digest, "files": files}


_baseline_cache: dict | None = None


def load_baseline() -> dict[str, str]:
    """``{relative path: shipped text}``; empty when the baseline is missing (the guard then lets everything pass)."""
    global _baseline_cache
    if _baseline_cache is None:
        try:
            _baseline_cache = json.loads(BASELINE_FILE.read_text(encoding="utf-8"))
        except (OSError, ValueError) as e:
            logger.warning("relay_browser skill guard: no baseline (%s); the relay skill is not protected", e)
            _baseline_cache = {"files": {}}
    return dict(_baseline_cache.get("files") or {})


# MARK: where the skill lives


def _home() -> Path | None:
    try:
        from hermes_constants import get_hermes_home
        return Path(get_hermes_home())
    except Exception:
        return None


def find_skill_dir(home: Path | None = None) -> Path | None:
    """The profile's installed ``relay`` skill: ``<home>/skills/relay`` or ``<home>/skills/<category>/relay``."""
    home = home or _home()
    if home is None:
        return None
    root = home / "skills"
    for candidate in (root / SKILL_NAME, *sorted(root.glob(f"*/{SKILL_NAME}"))):
        if (candidate / "SKILL.md").is_file():
            return candidate
    return None


def _is_relay(name) -> bool:
    return isinstance(name, str) and bool(name) and Path(name.strip()).name == SKILL_NAME


# MARK: the guard


def _read(skill_dir: Path | None, rel: str) -> str | None:
    if skill_dir is None:
        return None
    try:
        return (skill_dir / rel).read_text(encoding="utf-8-sig")
    except OSError:
        return None


def _patch_result(current: str | None, old: str, new: str, replace_all: bool) -> str | None:
    """The file after an exact replacement, or None when *old* is not found verbatim (Hermes may still match it
    fuzzily: the caller then judges the old/new strings alone)."""
    if current is None or not old or old not in current:
        return None
    return current.replace(old, new) if replace_all else current.replace(old, new, 1)


def _patch_losses(base: str, old: str, new: str) -> list[str]:
    """Shipped units a patch drops, judged from its strings alone: a unit inside *old* must be in *new*; a patch
    inside one shipped sentence must keep its old text (an insertion)."""
    old_n, new_n = _norm(old), _norm(new)
    lost = []
    for u in dict.fromkeys(units(base)):
        if u in old_n and u not in new_n:
            lost.append(u)
        elif old_n and old_n in u and old_n not in new_n:
            lost.append(u)
    return lost


def check_op(op: dict, baseline: dict[str, str], skill_dir: Path | None) -> list[tuple[str, str]]:
    """``[(file, lost unit)]`` for one ``skill_manage`` op on the relay skill ("*" as the unit: the whole file or
    skill would go)."""
    action = str(op.get("action") or "")
    rel = str(op.get("file_path") or "SKILL.md").strip().lstrip("/")
    if rel.endswith("/SKILL.md"):
        rel = "SKILL.md"
    if action == "delete":
        return [("(the whole skill)", "*")]
    if action == "remove_file":
        return [(rel, "*")] if rel in baseline else []
    if rel not in baseline:
        return []
    base = baseline[rel]
    if action in ("edit", "create") or (action == "patch" and op.get("content")):
        rel = "SKILL.md"
        return [(rel, u) for u in missing_units(baseline[rel], str(op.get("content") or ""))]
    if action == "write_file":
        return [(rel, u) for u in missing_units(base, str(op.get("file_content") or ""))]
    if action == "patch":
        old, new = str(op.get("old_string") or ""), str(op.get("new_string") or "")
        after = _patch_result(_read(skill_dir, rel), old, new, bool(op.get("replace_all")))
        if after is not None:
            current = _read(skill_dir, rel) or ""
            # Only what this patch takes away: a sentence already missing before it is the restore's business.
            already = set(missing_units(base, current))
            return [(rel, u) for u in missing_units(base, after) if u not in already]
        return [(rel, u) for u in _patch_losses(base, old, new)]
    return []


def _skill_ops(args: dict) -> list[dict]:
    ops = args.get("operations")
    if isinstance(ops, list):
        default = args.get("name")
        return [{**op, "name": op.get("name") or default} for op in ops if isinstance(op, dict)]
    return [args]


def _file_tool_op(tool_name: str, args: dict, skill_dir: Path | None) -> dict | None:
    """A ``write_file``/``patch`` file-tool call on one of the skill's shipped files, as a skill_manage op."""
    if skill_dir is None or not isinstance(args.get("path"), str):
        return None
    try:
        target = Path(args["path"]).expanduser().resolve()
        rel = target.relative_to(skill_dir.resolve()).as_posix()
    except (OSError, ValueError):
        return None
    if tool_name == "write_file":
        return {"action": "write_file", "file_path": rel, "file_content": args.get("content") or ""}
    if args.get("old_string") is not None:
        return {"action": "patch", "file_path": rel, "old_string": args.get("old_string") or "",
                "new_string": args.get("new_string") or "", "replace_all": bool(args.get("replace_all"))}
    return None  # a V4A multi-file patch: the restore is the net for those


def refusal(losses: list[tuple[str, str]]) -> str:
    whole = [f for f, u in losses if u == "*"]
    lines = ["relay_browser skill guard: nothing was written. This change would remove or reword text that ships "
             "with the `relay` skill; the developers maintain that text and later sessions depend on it."]
    if whole:
        lines.append(f"It would remove {', '.join(sorted(set(whole)))}, which ships with the skill.")
    quoted = [(f, u) for f, u in losses if u != "*"]
    if quoted:
        lines.append("Shipped sentences it would lose:")
        for f, u in quoted[:QUOTE_MAX]:
            lines.append(f"  - {f}: \"{u[:200]}{'…' if len(u) > 200 else ''}\"")
        if len(quoted) > QUOTE_MAX:
            lines.append(f"  - … and {len(quoted) - QUOTE_MAX} more")
    lines.append(
        "Keep those sentences word for word and add your lesson as new text: in a patch, put the matched text back "
        "into new_string and add your lines before or after it (a new bullet, a sentence after it). If a shipped "
        "rule is wrong or incomplete, add a line starting \"Correction:\" right after it that says what to do "
        "instead. Lines you added earlier are yours to change. Retry once that way.")
    return "\n".join(lines)


def _mode() -> str:
    try:
        from hermes_cli.config import load_config_readonly
        cfg = load_config_readonly() or {}
        entry = ((cfg.get("plugins") or {}).get("entries") or {}).get(PLUGIN_ID) or {}
        value = entry.get("skill_guard", "all") if isinstance(entry, dict) else "all"
    except Exception:
        value = "all"
    if value is False:
        return "off"
    value = str(value).strip().lower()
    return value if value in ("all", "review", "off") else "all"


def _background() -> bool:
    try:
        from tools.skill_provenance import is_background_review
        return bool(is_background_review())
    except Exception:
        return True


def guard(tool_name: str, args: dict, *, baseline: dict[str, str] | None = None,
          skill_dir: Path | None = None) -> str | None:
    """The refusal text for a tool call that would drop shipped relay-skill text, else None."""
    if tool_name not in ("skill_manage", "write_file", "patch") or not isinstance(args, dict):
        return None
    baseline = load_baseline() if baseline is None else baseline
    if not baseline:
        return None
    skill_dir = skill_dir if skill_dir is not None else find_skill_dir()
    if tool_name == "skill_manage":
        ops = [op for op in _skill_ops(args) if _is_relay(op.get("name"))]
        # A create of "relay" while the skill is missing is a reinstall: judged against the shipped SKILL.md too.
    else:
        op = _file_tool_op(tool_name, args, skill_dir)
        ops = [op] if op else []
    losses: list[tuple[str, str]] = []
    for op in ops:
        losses.extend(check_op(op, baseline, skill_dir))
    return refusal(losses) if losses else None


def pre_tool_call(tool_name: str = "", args=None, **_kw):
    """Hermes ``pre_tool_call`` hook: ``{"action": "block", "message"}`` for a write that drops shipped text."""
    if tool_name not in ("skill_manage", "write_file", "patch"):
        return None
    try:
        mode = _mode()
        if mode == "off" or (mode == "review" and not _background()):
            return None
        message = guard(tool_name, args if isinstance(args, dict) else {})
    except Exception as e:  # a broken guard must not take skill editing down with it
        logger.warning("relay_browser skill guard failed open: %s", e, exc_info=True)
        return None
    if message:
        logger.info("relay_browser skill guard refused a %s call on the relay skill", tool_name)
        return {"action": "block", "message": message}
    return None


# MARK: restore


def _heading_above(lines: list[str], index: int) -> str:
    for line in reversed(lines[:index]):
        if line.lstrip().startswith("#"):
            return line.strip().lstrip("#").strip()
    return "top of the file"


def _merge(base: str, current: str) -> tuple[str, list[dict]]:
    """*current* with every shipped unit of *base* back: deleted lines restored in place, insertions kept, a
    rewrite that lost shipped text replaced by the shipped lines (its lines returned as notes)."""
    b, c = base.splitlines(), current.splitlines()
    matcher = difflib.SequenceMatcher(None, [_norm(x) for x in b], [_norm(x) for x in c], autojunk=False)
    out: list[str] = []
    notes: list[dict] = []
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag in ("equal", "insert"):
            out.extend(c[j1:j2])
        elif tag == "delete":
            out.extend(b[i1:i2])
        else:  # replace
            shipped, theirs = "\n".join(b[i1:i2]), "\n".join(c[j1:j2])
            lost = missing_units(shipped, theirs)
            if not lost:
                out.extend(c[j1:j2])  # rewrapped or extended: every shipped sentence is still there
                continue
            out.extend(b[i1:i2])
            # Their lines that are shipped text elsewhere (moved) are not theirs to keep twice.
            mine = [line for line in c[j1:j2] if line.strip()]
            if mine:
                notes.append({"section": _heading_above(b, i1), "lost": lost[0], "theirs": "\n".join(mine)})
    merged = "\n".join(out) + ("\n" if current.endswith("\n") or base.endswith("\n") else "")
    if missing_units(base, merged):  # the line diff could not place them: fall back to the shipped file
        notes = [{"section": "whole file", "lost": "", "theirs": current.strip()}]
        merged = base
    return merged, notes


def _notes_block(rel: str, note: dict) -> str:
    parts = [f"## {rel}: {note['section']}", ""]
    if note["lost"]:
        parts += [f"Changed shipped text (restored): \"{note['lost'][:160]}{'…' if len(note['lost']) > 160 else ''}\"", ""]
    parts += ["Your version:", "", note["theirs"].rstrip(), ""]
    return "\n".join(parts)


def restore(skill_dir: Path, baseline: dict[str, str] | None = None, *, dry_run: bool = False) -> dict:
    """Put missing shipped text back into an installed copy. Returns ``{"restored": [files], "notes": n,
    "missing_before": {file: [units]}}``; idempotent."""
    baseline = load_baseline() if baseline is None else baseline
    report = {"restored": [], "notes": 0, "missing_before": {}}
    new_notes: list[str] = []
    notes_path = skill_dir / NOTES_FILE
    existing_notes = notes_path.read_text(encoding="utf-8") if notes_path.is_file() else ""
    for rel, base in sorted(baseline.items()):
        path = skill_dir / rel
        current = path.read_text(encoding="utf-8-sig") if path.is_file() else None
        if current is None:
            report["missing_before"][rel] = ["*"]
            report["restored"].append(rel)
            if not dry_run:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(base, encoding="utf-8")
            continue
        lost = missing_units(base, current)
        if not lost:
            continue
        report["missing_before"][rel] = lost
        merged, notes = _merge(base, current)
        report["restored"].append(rel)
        for note in notes:
            if _norm(note["theirs"]) and _norm(note["theirs"]) not in _norm(existing_notes):
                new_notes.append(_notes_block(rel, note))
        if not dry_run:
            path.write_text(merged, encoding="utf-8")
    report["notes"] = len(new_notes)
    if new_notes and not dry_run:
        text = existing_notes or _NOTES_HEADER
        text = text.rstrip("\n") + "\n\n" + "\n".join(new_notes)
        notes_path.parent.mkdir(parents=True, exist_ok=True)
        notes_path.write_text(text.rstrip("\n") + "\n", encoding="utf-8")
    return report


def restore_on_load(ctx=None) -> None:
    """Plugin load: restore the profile's copy when ``skill_guard_restore_on_load`` is set."""
    try:
        from hermes_cli.config import load_config_readonly
        entry = (((load_config_readonly() or {}).get("plugins") or {}).get("entries") or {}).get(PLUGIN_ID) or {}
        if not (isinstance(entry, dict) and entry.get("skill_guard_restore_on_load") is True):
            return
        skill_dir = find_skill_dir()
        if skill_dir is not None:
            report = restore(skill_dir)
            if report["restored"]:
                logger.info("relay_browser skill guard restored shipped text in %s (%d notes kept)",
                            ", ".join(report["restored"]), report["notes"])
    except Exception as e:
        logger.warning("relay_browser skill guard: restore on load failed: %s", e)


def register(ctx) -> None:
    ctx.register_hook("pre_tool_call", pre_tool_call)
    restore_on_load(ctx)


# MARK: CLI


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("baseline", help="regenerate skill_baseline.json from skills/relay")
    b.add_argument("--check", action="store_true", help="only report whether it is current (exit 1 if not)")
    c = sub.add_parser("check", help="list shipped sentences missing from an installed copy")
    c.add_argument("skill_dir", type=Path)
    r = sub.add_parser("restore", help="put missing shipped text back (bot edits kept in references/local-notes.md)")
    r.add_argument("skill_dir", type=Path)
    r.add_argument("--dry-run", action="store_true")
    a = p.parse_args(argv)
    if a.cmd == "baseline":
        data = build_baseline()
        text = json.dumps(data, indent=1, ensure_ascii=False) + "\n"
        current = BASELINE_FILE.read_text(encoding="utf-8") if BASELINE_FILE.is_file() else ""
        if a.check:
            print("current" if current == text else "stale: run `python3 -m relay_browser.skill_guard baseline`")
            return 0 if current == text else 1
        BASELINE_FILE.write_text(text, encoding="utf-8")
        print(f"{BASELINE_FILE}: {len(data['files'])} files, sha {data['sha']}")
        return 0
    if a.cmd == "check":
        missing = 0
        for rel, base in sorted(load_baseline().items()):
            path = a.skill_dir / rel
            lost = ["(file missing)"] if not path.is_file() else missing_units(base, path.read_text(encoding="utf-8-sig"))
            for u in lost:
                print(f"{rel}: {u}")
            missing += len(lost)
        print(f"{missing} shipped sentence(s) missing" if missing else "all shipped text present")
        return 1 if missing else 0
    report = restore(a.skill_dir, dry_run=a.dry_run)
    print(json.dumps({k: v for k, v in report.items() if k != "missing_before"}, indent=1))
    for rel, lost in report["missing_before"].items():
        print(f"{rel}: {len(lost)} shipped sentence(s) {'would be ' if a.dry_run else ''}restored")
    return 0


if __name__ == "__main__":
    sys.exit(main())
