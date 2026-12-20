#!/usr/bin/env bash
# Deploy the Hermes relay_browser plugin and its `relay` skill to live Hermes profiles, without a gateway restart.
#
# Usage:
#   tools/relay-deploy-profiles.sh [--apply] --src <worktree> [options] profile...
#
#   profile       a profile name under ~/.hermes/profiles, or `default` (~/.hermes, run without -p)
#   --src DIR     the git worktree to deploy from (DIR/tools/hermes-relay-browser/{relay_browser,skills/relay})
#   --apply       really do it; without it (the default) this is a DRY RUN: every step and diff is printed and
#                 nothing is written (no backup either; only throwaway files in the system temp dir, deleted at exit)
#   --brief       print diff stats instead of full diffs
#   --restore     when the merged skill lacks shipped text (an older local rewording of a shipped sentence), run the
#                 plugin's own `skill_guard restore` on the merge (the local version moves to references/local-notes.md)
#                 instead of failing the profile
#   --skill-from PROFILE=DIR   use DIR (a hand-resolved merge) as that profile's new skill instead of the 3-way merge
#   --allow-shared   update a plugin dir that other profiles (not named in this run) reach through a symlink
#   --force-reload   disable/enable even when nothing changed
#   --no-reload      never run `hermes plugins disable/enable`
#   --hermes-root DIR   default ~/.hermes (a different root never reloads: hermes -p would hit the live profile)
#   --reload-scratch    with a --hermes-root outside ~/.hermes (a scratch copy): reload there too, running hermes with
#                 HERMES_HOME=<root> (to test the reload and the config.yaml restore without a live profile)
#   --allow-downgrade   deploy an older version over a newer one (the dev bot runs another line between evals)
#   --backup-root DIR   default ~/relay-builds/vitalik-backups
#
# Per profile: back up (plugins/relay_browser, the skill dir, config.yaml, .env) to <backup-root>/<TS>/<profile>/;
# three-way merge the skill (base = the shipped skill of the installed plugin version: its skill_baseline.json,
# cross-checked against the git commit that shipped it; ours = installed; theirs = <src>'s skills/relay) with
# `git merge-file`, a conflict stops that profile untouched; rsync the plugin (--delete, no __pycache__); check the
# merged skill with the plugin's own skill_guard (shipped text present); `hermes [-p profile] plugins disable` +
# `enable relay_browser`; then put config.yaml back byte for byte as it was before the reload (hermes rewrites it:
# enable adds the plugin's toolset to every platform's saved list and reorders them), check that it is identical and
# that the reload changed nothing else watched (.env, profile.yaml, SOUL.md, the plugin and skill trees, the plugins
# dir's manifests), and fail loudly if it did; say whether `/new` is needed. A deploy never changes config.yaml.
#
# Never restarts the gateway and never runs `hermes gateway`.
set -euo pipefail

PY=""
for c in "$HOME/.hermes/tools/python-3.14.9+20261021-darwin-arm64/bin/python3" /usr/bin/python3 python3; do
  if command -v "$c" >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "no python3 found" >&2; exit 2; }

exec "$PY" -I -B - "$@" <<'PYEOF'
import argparse
import difflib
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PLUGIN = "relay_browser"
REL_PLUGIN = "tools/hermes-relay-browser/relay_browser"
REL_SKILL = "tools/hermes-relay-browser/skills/relay"
SECRETY = re.compile(r"token|secret|passw|api_?key|apikey|private|auth|cookie|credential|(^|_)key$", re.I)
TMP = Path(tempfile.mkdtemp(prefix="relay-deploy-"))

# MARK: helpers


def run(cmd, cwd=None, env=None, input_bytes=None, timeout=300):
    return subprocess.run([str(c) for c in cmd], cwd=cwd, env=env, capture_output=True, timeout=timeout,
                          input=input_bytes, stdin=None if input_bytes is not None else subprocess.DEVNULL)


def out(p) -> str:
    return (p.stdout or b"").decode("utf-8", "replace") + (p.stderr or b"").decode("utf-8", "replace")


def run_reload(cmd, env=None, timeout=180):
    """A `hermes plugins disable|enable` run; a timeout is a failed run (exit 124), not a traceback, so the config
    restore, the checks, the summary and the next profiles still happen."""
    try:
        return run(cmd, env=env, timeout=timeout)
    except subprocess.TimeoutExpired as ex:
        msg = f"(timed out after {timeout} s)\n".encode()
        return subprocess.CompletedProcess(ex.cmd, 124, (ex.stdout or b"") + msg, ex.stderr or b"")


def head(title: str) -> None:
    print("\n" + "=" * 100 + "\n" + title + "\n" + "=" * 100)


def step(text: str) -> None:
    print("  - " + text)


def indent(text: str, n: int = 6) -> str:
    pad = " " * n
    return "\n".join(pad + line for line in text.rstrip("\n").splitlines())


def sha1(path: Path) -> str:
    return hashlib.sha1(path.read_bytes()).hexdigest() if path.is_file() else "(missing)"


def plugin_yaml(path: Path) -> dict:
    """version, provides_tools, provides_hooks from a plugin.yaml (flat; no YAML library needed)."""
    info = {"version": None, "provides_tools": [], "provides_hooks": []}
    if not path.is_file():
        return info
    current = None
    for line in path.read_text(encoding="utf-8").splitlines():
        m = re.match(r"^([A-Za-z_]+):\s*(.*)$", line)
        if m:
            current = m.group(1)
            if current == "version":
                info["version"] = m.group(2).strip().strip("'\"")
            continue
        m = re.match(r"^\s+-\s+(\S+)\s*$", line)
        if m and current in ("provides_tools", "provides_hooks"):
            info[current].append(m.group(1))
    return info


def skill_version(skill_md: Path):
    if not skill_md.is_file():
        return None
    m = re.search(r"^version:\s*(\S+)", skill_md.read_text(encoding="utf-8", errors="replace"), re.M)
    return m.group(1) if m else None


def vtuple(v):
    try:
        return tuple(int(x) for x in str(v).split("."))
    except ValueError:
        return ()


def read_tree(d: Path) -> dict:
    """{relative posix path: bytes} for every file under d (symlinks followed, __pycache__ skipped)."""
    files = {}
    if d.is_dir():
        for p in sorted(d.rglob("*")):
            if p.is_file() and "__pycache__" not in p.parts:
                files[p.relative_to(d).as_posix()] = p.read_bytes()
    return files


def udiff(a: bytes, b: bytes, name_a: str, name_b: str, brief: bool) -> str:
    al = a.decode("utf-8", "replace").splitlines(keepends=True)
    bl = b.decode("utf-8", "replace").splitlines(keepends=True)
    lines = list(difflib.unified_diff(al, bl, name_a, name_b, n=2))
    if brief:
        plus = sum(1 for x in lines if x.startswith("+") and not x.startswith("+++"))
        minus = sum(1 for x in lines if x.startswith("-") and not x.startswith("---"))
        return f"+{plus} -{minus} lines"
    return "".join(lines)


_yaml_cmd = None


def yaml_cmd():
    """A command that parses YAML (Hermes's own venv has PyYAML; else uv)."""
    global _yaml_cmd
    if _yaml_cmd is not None:
        return _yaml_cmd
    code = ("import sys,json,yaml;print(json.dumps(yaml.safe_load(open(sys.argv[1],encoding='utf-8')),"
            "default=str,sort_keys=True))")
    home = Path.home()
    for py in (home / ".hermes/hermes-agent/venv/bin/python", home / ".hermes/hermes-agent/.venv/bin/python"):
        if py.exists() and run([py, "-I", "-c", "import yaml"]).returncode == 0:
            _yaml_cmd = [str(py), "-I", "-B", "-c", code]
            return _yaml_cmd
    if shutil.which("uv"):
        _yaml_cmd = ["uv", "run", "-q", "--no-project", "--with", "pyyaml", "python", "-I", "-B", "-c", code]
        return _yaml_cmd
    _yaml_cmd = []
    return _yaml_cmd


def load_yaml_bytes(data: bytes):
    d = Path(tempfile.mkdtemp(dir=TMP))
    (d / "c.yaml").write_bytes(data)
    return load_yaml(d / "c.yaml")


def load_yaml(path: Path):
    cmd = yaml_cmd()
    if not cmd:
        raise RuntimeError("no YAML parser (no Hermes venv with PyYAML, no uv)")
    p = run(cmd + [str(path)])
    if p.returncode != 0:
        raise RuntimeError("YAML parse failed: " + out(p).strip()[-400:])
    return json.loads(p.stdout)


def yaml_diffs(a, b, path=""):
    """Differences between two parsed YAML trees: [(path, a, b)], secrets masked."""
    diffs = []
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b), key=str):
            diffs += yaml_diffs(a.get(k, "<absent>"), b.get(k, "<absent>"), f"{path}.{k}" if path else str(k))
    elif a != b:
        if SECRETY.search(path):
            a, b = "<masked>", "<masked>"
        diffs.append((path, a, b))
    return diffs


def git(src: Path, *args):
    return run(["git", "-C", src, *args])


def git_show(src: Path, rev: str, path: str):
    p = git(src, "show", f"{rev}:{path}")
    return p.stdout if p.returncode == 0 else None


# MARK: the reload must not change the profile (config.yaml is put back byte for byte)

WATCHED_FILES = (".env", "profile.yaml", "SOUL.md")


def tree_digest(d: Path, prefix: str) -> dict:
    """{prefix/relative path: sha1} for every file under d (symlinks followed; __pycache__ and node_modules skipped)."""
    out = {}
    if d.is_dir():
        for p in sorted(d.rglob("*")):
            if "__pycache__" in p.parts or "node_modules" in p.parts or not p.is_file():
                continue
            try:
                out[f"{prefix}/{p.relative_to(d).as_posix()}"] = hashlib.sha1(p.read_bytes()).hexdigest()
            except OSError:
                out[f"{prefix}/{p.relative_to(d).as_posix()}"] = "(unreadable)"
    return out


def profile_snapshot(home: Path, plugin_real: str, skill_dir: Path) -> dict:
    """What a plugin reload must leave as it was, besides config.yaml (which is restored): the watched files, the
    plugin's and the skill's trees, and the manifests of every plugin in the profile."""
    snap = {f: sha1(home / f) for f in WATCHED_FILES}
    snap.update(tree_digest(Path(plugin_real), "plugin"))
    snap.update(tree_digest(skill_dir, "skill"))
    plugins = home / "plugins"
    if plugins.is_dir():
        for p in sorted(plugins.iterdir()):
            if p.is_file():
                snap[f"plugins/{p.name}"] = sha1(p)
            elif p.is_dir():
                for m in ("plugin.yaml", "plugin.json", "manifest.json"):
                    if (p / m).is_file():
                        snap[f"plugins/{p.name}/{m}"] = sha1(p / m)
    return snap


def restore_bytes(path: Path, data: bytes, mode: int) -> None:
    """Writes data back atomically (a temp file in the same dir, then rename), with the file's old mode."""
    tmp = path.with_name(f".{path.name}.relay-deploy-restore")
    tmp.write_bytes(data)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def env_without_home(extra=None):
    env = {k: v for k, v in os.environ.items() if k not in ("HERMES_HOME", "HERMES_PROFILE")}
    env.update(extra or {})
    return env


# MARK: the plugin's own code


def guard(plugin_parent: Path, skill_dir: Path, home: Path, cmd: str = "check"):
    """Runs relay_browser.skill_guard's CLI (check | restore) from plugin_parent on skill_dir."""
    code = ("import sys; sys.path.insert(0, sys.argv[1]); from relay_browser import skill_guard as g; "
            "sys.exit(g.main(sys.argv[2:]))")
    p = run([PY_SELF, "-I", "-B", "-c", code, plugin_parent, cmd, skill_dir],
            env=env_without_home({"HERMES_HOME": str(home), "PYTHONDONTWRITEBYTECODE": "1"}))
    return p.returncode, out(p)


def baseline_current(plugin_parent: Path):
    code = ("import sys,json; sys.path.insert(0, sys.argv[1]); from relay_browser import skill_guard as g; "
            "cur=json.loads(g.BASELINE_FILE.read_text(encoding='utf-8')); new=g.build_baseline(); "
            "print(json.dumps({'current': cur.get('files')==new['files'], 'sha': cur.get('sha'), 'built': new['sha']}))")
    p = run([PY_SELF, "-I", "-B", "-c", code, plugin_parent], env=env_without_home({"HERMES_HOME": str(TMP / "home")}))
    if p.returncode != 0:
        return None, out(p)
    return json.loads(p.stdout), ""


SCHEMA_DUMP = r'''
import importlib, json, pkgutil, sys
sys.path.insert(0, sys.argv[1])
import relay_browser as pkg
found, errors = {}, {}
def take(v):
    if isinstance(v, dict) and isinstance(v.get("name"), str) and "parameters" in v:
        found[v["name"]] = v
mods = [pkg]
for m in pkgutil.iter_modules(pkg.__path__):
    if not m.ispkg:
        try:
            mods.append(importlib.import_module("relay_browser." + m.name))
        except Exception as e:
            errors[m.name] = repr(e)[:200]
for mod in mods:
    for k, v in list(vars(mod).items()):
        if k.isupper() and "SCHEMA" in k and isinstance(v, dict):
            if "name" in v:
                take(v)
            else:
                for vv in v.values():
                    take(vv)
print(json.dumps({"schemas": found, "errors": errors}, sort_keys=True, default=str))
'''


def tool_schemas(plugin_parent: Path):
    """{tool: schema} from the plugin's module-level SCHEMAS (imported in a throwaway process, nothing written)."""
    home = TMP / "home"
    home.mkdir(exist_ok=True)
    p = run([PY_SELF, "-I", "-B", "-c", SCHEMA_DUMP, plugin_parent],
            env=env_without_home({"HERMES_HOME": str(home), "PYTHONDONTWRITEBYTECODE": "1"}), timeout=120)
    if p.returncode != 0:
        return None, out(p).strip()[-500:]
    data = json.loads(p.stdout)
    return data["schemas"], data["errors"]


def strip_descriptions(v):
    if isinstance(v, dict):
        return {k: strip_descriptions(x) for k, x in v.items() if not (k == "description" and isinstance(x, str))}
    if isinstance(v, list):
        return [strip_descriptions(x) for x in v]
    return v


def toolsets_of(plugin_dir: Path) -> set:
    names = set()
    for f in plugin_dir.glob("*.py"):
        names.update(re.findall(r'^TOOLSET\s*=\s*"([a-z_]+)"', f.read_text(encoding="utf-8"), re.M))
    return names


# MARK: profiles


def profile_home(root: Path, name: str) -> Path:
    return root if name == "default" else root / "profiles" / name


def find_skill_dir(home: Path):
    """As skill_guard.find_skill_dir: <home>/skills/relay or <home>/skills/<category>/relay (with a SKILL.md)."""
    root = home / "skills"
    for c in [root / "relay", *sorted(root.glob("*/relay"))]:
        if (c / "SKILL.md").is_file():
            return c
    return None


def all_profiles(root: Path):
    names = ["default"] if (root / "config.yaml").is_file() else []
    if (root / "profiles").is_dir():
        names += sorted(p.name for p in (root / "profiles").iterdir() if (p / "config.yaml").is_file())
    return names


def git_toplevel(path: Path):
    p = run(["git", "-C", path, "rev-parse", "--show-toplevel"])
    return p.stdout.decode().strip() if p.returncode == 0 else None


def find_base(src: Path, installed_plugin: Path, version: str, installed_skill_version):
    """The shipped skill text of the installed plugin version.

    Exact: the installed plugin's own skill_baseline.json (what it shipped with), and the git commit whose baseline has
    the same sha. Fallback (no baseline file): the git commits where plugin.yaml has that version, the one whose skill
    version matches and whose text is closest to the installed copy."""
    base_files, commit, how = None, None, ""
    bl = installed_plugin / "skill_baseline.json"
    want_sha = None
    if bl.is_file():
        try:
            data = json.loads(bl.read_text(encoding="utf-8"))
            base_files = {k: v.encode("utf-8") for k, v in (data.get("files") or {}).items()}
            want_sha = data.get("sha")
        except ValueError:
            base_files = None
    revs = git(src, "rev-list", "HEAD", "--", f"{REL_PLUGIN}/plugin.yaml", f"{REL_PLUGIN}/skill_baseline.json",
               REL_SKILL).stdout.decode().split()
    candidates = []
    for rev in revs:
        y = git_show(src, rev, f"{REL_PLUGIN}/plugin.yaml")
        if y is None:
            continue
        m = re.search(rb"^version:\s*(\S+)", y, re.M)
        if not m or m.group(1).decode() != version:
            continue
        candidates.append(rev)
        if want_sha:
            b = git_show(src, rev, f"{REL_PLUGIN}/skill_baseline.json")
            try:
                if b is not None and json.loads(b).get("sha") == want_sha:
                    commit = rev
                    break
            except ValueError:
                pass
    if base_files:
        how = "installed plugin's skill_baseline.json" + (
            f" = git {commit[:10]}" if commit else " (no git commit with this baseline: check the history)")
        return base_files, commit, how, candidates
    # Fallback: from git.
    best = None
    for rev in candidates:
        listing = git(src, "ls-tree", "-r", "--name-only", rev, "--", REL_SKILL).stdout.decode().split()
        files = {}
        for path in listing:
            blob = git_show(src, rev, path)
            if blob is not None:
                files[path[len(REL_SKILL) + 1:]] = blob
        sv = re.search(rb"^version:\s*(\S+)", files.get("SKILL.md", b""), re.M)
        if installed_skill_version and (not sv or sv.group(1).decode() != installed_skill_version):
            continue
        best = best or (rev, files)
        break
    if best:
        return best[1], best[0], f"git {best[0][:10]} (newest commit with plugin {version}; heuristic)", candidates
    return None, None, "not found", candidates


def merge3(ours: bytes, base: bytes, theirs: bytes, labels):
    if ours == base or ours == theirs:
        return theirs, 0
    if theirs == base:
        return ours, 0
    d = Path(tempfile.mkdtemp(dir=TMP))
    (d / "o").write_bytes(ours)
    (d / "b").write_bytes(base)
    (d / "t").write_bytes(theirs)
    p = run(["git", "merge-file", "-p", "-L", labels[0], "-L", labels[1], "-L", labels[2], d / "o", d / "b", d / "t"])
    if p.returncode >= 128:
        raise RuntimeError("git merge-file failed: " + out(p))
    return p.stdout, p.returncode


# MARK: main


def main() -> int:
    ap = argparse.ArgumentParser(prog="relay-deploy-profiles.sh")
    ap.add_argument("profiles", nargs="+")
    ap.add_argument("--src", required=True, type=Path)
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--brief", action="store_true")
    ap.add_argument("--restore", action="store_true")
    ap.add_argument("--skill-from", action="append", default=[])
    ap.add_argument("--allow-shared", action="store_true")
    ap.add_argument("--force-reload", action="store_true")
    ap.add_argument("--no-reload", action="store_true")
    ap.add_argument("--hermes-root", type=Path, default=Path.home() / ".hermes")
    ap.add_argument("--reload-scratch", action="store_true")
    ap.add_argument("--allow-downgrade", action="store_true")
    ap.add_argument("--backup-root", type=Path, default=Path.home() / "relay-builds" / "vitalik-backups")
    a = ap.parse_args(sys.argv[1:])

    src = a.src.expanduser().resolve()
    root = a.hermes_root.expanduser().resolve()
    live_root = root == (Path.home() / ".hermes").resolve()
    apply = a.apply
    ts = time.strftime("%Y%m%d-%H%M%S")
    backup_run = a.backup_root.expanduser() / ts
    skill_from = {}
    for spec in a.skill_from:
        name, _, d = spec.partition("=")
        skill_from[name] = Path(d).expanduser().resolve()
    hermes = shutil.which("hermes") or str(Path.home() / ".local/bin/hermes")
    live_home = (Path.home() / ".hermes").resolve()
    scratch_reload = a.reload_scratch and not live_root and live_home not in (root, *root.parents)
    if a.reload_scratch and not scratch_reload:
        print("FATAL: --reload-scratch needs a --hermes-root outside ~/.hermes")
        return 2
    no_reload = a.no_reload or not (live_root or scratch_reload)

    head(f"relay_browser deploy — {'APPLY' if apply else 'DRY RUN (nothing is written)'} — {ts}")
    print(f"src: {src}\nhermes root: {root}{'' if live_root else ' (not the live root: no reload)'}\n"
          f"backups: {backup_run if apply else '(none in a dry run)'}\npython: {PY_SELF}")

    # The source.
    src_plugin, src_skill = src / REL_PLUGIN, src / REL_SKILL
    if not (src_plugin / "plugin.yaml").is_file() or not (src_skill / "SKILL.md").is_file():
        print(f"FATAL: {src} has no {REL_PLUGIN}/plugin.yaml or {REL_SKILL}/SKILL.md")
        return 2
    new_info = plugin_yaml(src_plugin / "plugin.yaml")
    new_skill_v = skill_version(src_skill / "SKILL.md")
    head_rev = git(src, "rev-parse", "--short=10", "HEAD").stdout.decode().strip()
    dirty = git(src, "status", "--porcelain", "--", "tools/hermes-relay-browser").stdout.decode().rstrip()
    print(f"new: plugin {new_info['version']}, skill {new_skill_v}, git HEAD {head_rev}")
    if dirty:
        print("WARNING: uncommitted changes under tools/hermes-relay-browser are deployed as they are:\n" + indent(dirty))
    bc, err = baseline_current(src_plugin.parent)
    if bc is None or not bc["current"]:
        print("FATAL: the source's skill_baseline.json does not match skills/relay "
              "(run `python3 -m relay_browser.skill_guard baseline` in tools/hermes-relay-browser). " + (err or str(bc)))
        return 2
    print(f"source skill_baseline.json is current (sha {bc['sha']})")
    new_tree = read_tree(src_skill)
    new_schemas, new_schema_err = tool_schemas(src_plugin.parent)
    needed_toolsets = toolsets_of(src_plugin)

    # Who shares which plugin dir (symlinks).
    sharers = {}
    for n in all_profiles(root):
        pd = profile_home(root, n) / "plugins" / PLUGIN
        if pd.exists():
            sharers.setdefault(os.path.realpath(pd), []).append(n)

    plans = []
    # MARK: plan (read-only)
    for name in a.profiles:
        home = profile_home(root, name)
        pl = {"name": name, "home": home, "ok": True, "problems": [], "notes": [], "writes": [], "deletes": [],
              "conflicts": [], "changed": False, "result": "planned"}
        plans.append(pl)
        head(f"[{name}] plan — {home}")
        if not (home / "config.yaml").is_file():
            pl["ok"] = False
            pl["problems"].append("no config.yaml: not a profile")
            print("  ERROR: no config.yaml")
            continue
        plugin_dir = home / "plugins" / PLUGIN
        pl["plugin_dir"] = plugin_dir
        if not plugin_dir.is_dir():
            pl["ok"] = False
            pl["problems"].append("relay_browser not installed (no plugins/relay_browser)")
            print("  ERROR: relay_browser is not installed in this profile; install it by hand first")
            continue
        real = os.path.realpath(plugin_dir)
        pl["plugin_real"] = real
        pl["is_link"] = plugin_dir.is_symlink()
        old_info = plugin_yaml(plugin_dir / "plugin.yaml")
        pl["old_version"] = old_info["version"]
        skill_dir = find_skill_dir(home)
        pl["skill_dir"] = skill_dir or (home / "skills" / "relay")
        pl["old_skill"] = skill_version(skill_dir / "SKILL.md") if skill_dir else None
        print(f"  plugin {old_info['version']} → {new_info['version']}; skill {pl['old_skill']} → {new_skill_v}")
        print(f"  plugin dir: {plugin_dir}" + (f" -> SYMLINK to {real}" if pl["is_link"] else ""))
        print(f"  skill dir:  {pl['skill_dir']}" + ("" if skill_dir else " (none installed: a fresh copy)"))
        others = [n for n in sharers.get(real, []) if n != name]
        if others:
            pl["notes"].append("plugin dir shared with " + ", ".join(others))
            print(f"  NOTE: the plugin dir {real} is shared with: {', '.join(others)} (updating it updates them)")
        top = git_toplevel(Path(real))
        if top:
            pl["no_rsync"] = f"the plugin dir is inside the git checkout {top}: update the checkout, not with rsync"
            print("  NOTE: " + pl["no_rsync"])
        if vtuple(old_info["version"]) > vtuple(new_info["version"]):
            if a.allow_downgrade:
                pl["notes"].append(f"downgrade {old_info['version']} → {new_info['version']} (--allow-downgrade)")
                print("  NOTE: that is a downgrade (--allow-downgrade)")
            else:
                pl["ok"] = False
                pl["problems"].append(f"downgrade {old_info['version']} → {new_info['version']}")
                print("  ERROR: that is a downgrade")

        # Config (read-only).
        cfg_path = home / "config.yaml"
        pl["cfg_sha1"] = sha1(cfg_path)
        try:
            cfg = load_yaml(cfg_path) or {}
            mm = ((cfg.get("platform_toolsets") or {}).get("mattermost")) or []
            plugins = cfg.get("plugins") or {}
            enabled = PLUGIN in (plugins.get("enabled") or []) and PLUGIN not in (plugins.get("disabled") or [])
            entry = ((plugins.get("entries") or {}).get(PLUGIN))
            missing_ts = sorted(t for t in needed_toolsets if t not in mm)
            print(f"  config.yaml sha1 {pl['cfg_sha1']}")
            print(f"  platform_toolsets.mattermost has: {', '.join(t for t in sorted(needed_toolsets) if t in mm) or '-'}"
                  + (f"; MISSING: {', '.join(missing_ts)}" if missing_ts else ""))
            ent_keys = {k: ("<masked>" if SECRETY.search(str(k)) else v) for k, v in entry.items()} if isinstance(entry, dict) else entry
            print(f"  plugins.enabled has relay_browser: {enabled}; plugins.entries.relay_browser: {ent_keys}")
            if missing_ts:
                pl["notes"].append("toolsets missing in platform_toolsets.mattermost: " + ", ".join(missing_ts))
            pl["enabled"] = enabled
            if not enabled:
                pl["notes"].append("relay_browser is not enabled: no reload (enable would change config.yaml)")
        except Exception as e:
            pl["ok"] = False
            pl["problems"].append(f"config.yaml: {e}")
            print(f"  ERROR: config.yaml: {e}")
            continue

        # Hooks and tools.
        added_tools = [t for t in new_info["provides_tools"] if t not in old_info["provides_tools"]]
        removed_tools = [t for t in old_info["provides_tools"] if t not in new_info["provides_tools"]]
        added_hooks = [h for h in new_info["provides_hooks"] if h not in old_info["provides_hooks"]]
        removed_hooks = [h for h in old_info["provides_hooks"] if h not in new_info["provides_hooks"]]
        print(f"  provides_tools: +{len(added_tools)} {added_tools} -{len(removed_tools)} {removed_tools}")
        print(f"  provides_hooks: +{added_hooks} -{removed_hooks}")
        old_schemas, old_err = tool_schemas(plugin_dir.parent)
        changed_params, changed_desc = [], []
        if old_schemas is None or new_schemas is None:
            print(f"  (tool schemas not compared: {old_err if old_schemas is None else new_schema_err})")
        else:
            for t in sorted(set(old_schemas) & set(new_schemas)):
                if old_schemas[t] != new_schemas[t]:
                    if strip_descriptions(old_schemas[t]) != strip_descriptions(new_schemas[t]):
                        changed_params.append(t)
                    else:
                        changed_desc.append(t)
            unseen = sorted(t for t in new_info["provides_tools"] if t not in new_schemas)
            print(f"  tool schemas read: {len(old_schemas)} installed, {len(new_schemas)} new"
                  + (f"; import errors: {old_err or ''} {new_schema_err or ''}" if old_err or new_schema_err else "")
                  + (f"; provides_tools without a static schema: {unseen}" if unseen else ""))
            print(f"  tool schemas changed (parameters): {changed_params or '-'}")
            print(f"  tool schemas changed (descriptions only): {len(changed_desc)} {changed_desc[:12]}"
                  + (" …" if len(changed_desc) > 12 else ""))
        # A tool whose schema only one side has statically (registered in code): its parameters cannot be compared.
        blind = sorted(t for t in set(old_info["provides_tools"]) & set(new_info["provides_tools"])
                       if old_schemas is not None and new_schemas is not None
                       and (t in old_schemas) != (t in new_schemas))
        if blind:
            print(f"  tool schemas not comparable (static on one side only): {blind}: /new recommended at least")
        if added_tools or removed_tools or changed_params:
            pl["new"] = "required"
        elif blind:
            pl["new"] = "recommended"
        elif changed_desc:
            pl["new"] = "recommended"
        else:
            pl["new"] = "no"
        print(f"  /new in open sessions: {pl['new']}"
              + (" (new or removed tools, or changed parameters)" if pl["new"] == "required" else
                 " (only tool descriptions changed)" if pl["new"] == "recommended" else ""))

        # Plugin files (rsync dry run).
        if not pl.get("no_rsync"):
            p = run(["rsync", "-anci", "--delete", "--exclude", "__pycache__", f"{src_plugin}/", f"{plugin_dir}/"])
            lines = [x for x in out(p).splitlines() if x.strip()]
            # Itemized lines starting with "." change only attributes (a time stamp): not a change of code.
            items = [x for x in lines if not x.startswith(".")]
            pl["rsync_items"] = items
            if p.returncode != 0:
                pl["ok"] = False
                pl["problems"].append("rsync dry run failed: " + out(p)[-300:])
            print(f"  plugin files to change ({len(items)}; {len(lines) - len(items)} more differ only in time stamps):"
                  + ("\n" + indent("\n".join(items), 8) if items else " none"))
            if items:
                pl["changed"] = True

        # Skill: the three-way merge.
        base_files, base_commit, how, candidates = find_base(src, plugin_dir, old_info["version"] or "", pl["old_skill"])
        pl["base_commit"] = base_commit
        print(f"  skill base: {how}")
        if base_files is None:
            pl["ok"] = False
            pl["problems"].append("no shipped skill text found for the installed version")
            print(f"  ERROR: no base for plugin {old_info['version']} (commits with that version: "
                  f"{[c[:10] for c in candidates] or 'none'})")
            continue
        ours_tree = read_tree(skill_dir) if skill_dir else {}
        local_only = sorted(p for p in ours_tree if p not in base_files and p not in new_tree)
        if local_only:
            print(f"  local skill files kept as they are: {', '.join(local_only)}")
        stage = TMP / f"skill-{name}"
        if skill_dir:
            shutil.copytree(skill_dir, stage, symlinks=True, ignore=shutil.ignore_patterns("__pycache__"))
        else:
            stage.mkdir(parents=True)
        pl["stage"] = stage
        labels = (f"installed ({name})", f"shipped {old_info['version']}" + (f" @{base_commit[:10]}" if base_commit else ""),
                  f"new {new_info['version']}")
        if name in skill_from:
            given = read_tree(skill_from[name])
            print(f"  skill: using the hand-resolved {skill_from[name]} instead of a merge")
            for rel, data in given.items():
                (stage / rel).parent.mkdir(parents=True, exist_ok=True)
                (stage / rel).write_bytes(data)
        else:
            for rel in sorted(set(base_files) | set(new_tree) | (set(ours_tree) & set(base_files))):
                o, b, t = ours_tree.get(rel), base_files.get(rel), new_tree.get(rel)
                if t is not None:
                    if o is None:
                        merged, n = t, 0
                        print(f"  skill {rel}: " + ("new shipped file, added" if b is None else
                                                     "missing locally (shipped before), put back"))
                    else:
                        merged, n = merge3(o, b if b is not None else b"", t, labels)
                    if n:
                        pl["conflicts"].append(rel)
                        print(f"  CONFLICT in {rel}: {n} hunk(s):\n" + indent(merged.decode("utf-8", "replace")
                              if not a.brief else "\n".join(l for l in merged.decode("utf-8", "replace").splitlines()
                                                         if l.startswith(("<<<<<<<", "=======", ">>>>>>>"))), 8))
                        continue
                    if merged != (o or b""):
                        (stage / rel).parent.mkdir(parents=True, exist_ok=True)
                        (stage / rel).write_bytes(merged)
                elif o is not None and b is not None:
                    if o == b:
                        print(f"  skill {rel}: no longer shipped, removed")
                        (stage / rel).unlink()
                        pl["deletes"].append(rel)
                    else:
                        print(f"  skill {rel}: no longer shipped but has local edits: KEPT")
                        pl["notes"].append(f"{rel} kept (no longer shipped, edited locally)")
        if pl["conflicts"]:
            pl["ok"] = False
            pl["problems"].append("skill merge conflicts: " + ", ".join(pl["conflicts"]))
            continue

        # The plugin's own guard on the merged skill, with the new plugin's code and baseline.
        rc, gout = guard(src_plugin.parent, stage, home, "check")
        if rc != 0 and a.restore:
            print("  skill_guard check on the merge: shipped text missing; --restore: running the plugin's restore "
                  "on the merge (throwaway copy)")
            print(indent(gout, 8))
            rrc, rout = guard(src_plugin.parent, stage, home, "restore")
            print(indent(rout, 8))
            rc, gout = guard(src_plugin.parent, stage, home, "check")
        print(f"  skill_guard check (new plugin code) on the merged skill: {'OK' if rc == 0 else 'FAILED'}")
        print(indent(gout.strip().splitlines()[-1] if rc == 0 and gout.strip() else gout, 8))
        if rc != 0:
            pl["ok"] = False
            pl["problems"].append("merged skill lacks shipped text (try --restore, or resolve by hand with --skill-from)")
            continue
        staged = read_tree(stage)
        for rel in sorted(staged):
            if staged[rel] != ours_tree.get(rel):
                pl["writes"].append(rel)
        print(f"  skill files to write ({len(pl['writes'])}): {', '.join(pl['writes']) or 'none'}"
              + (f"; to delete: {', '.join(pl['deletes'])}" if pl["deletes"] else ""))
        for rel in pl["writes"]:
            if rel in ours_tree:
                d = udiff(ours_tree[rel], staged[rel], f"installed/{rel}", f"merged/{rel}", a.brief)
                print(f"    --- {rel}: " + (d if a.brief else "\n" + indent(d, 8)))
            else:
                nlines = staged[rel].count(b"\n")
                print(f"    +++ {rel}: new file, {nlines} lines")
        if pl["writes"] or pl["deletes"]:
            pl["changed"] = True

    # Shared plugin dirs: all their profiles in this run and ready, or --allow-shared.
    by_real = {}
    for pl in plans:
        if pl.get("plugin_real"):
            by_real.setdefault(pl["plugin_real"], []).append(pl)
    for real, group in by_real.items():
        in_run = {p["name"] for p in group}
        outside = [n for n in sharers.get(real, []) if n not in in_run]
        bad = [p["name"] for p in group if not p["ok"]]
        if (outside and not a.allow_shared) or (bad and len(sharers.get(real, [])) > 1):
            why = (f"profiles {outside} also use {real} and are not in this run (add them or --allow-shared)"
                   if outside and not a.allow_shared else f"{bad} failed their plan and share {real}")
            for p in group:
                if p["ok"]:
                    p["ok"] = False
                    p["problems"].append("shared plugin dir: " + why)
            print(f"\nSHARED PLUGIN DIR {real}: nothing done for {sorted(in_run)}: {why}")
        elif outside:
            print(f"\nSHARED PLUGIN DIR {real}: --allow-shared: {outside} get the new plugin code too "
                  f"(no skill merge, no reload for them: their gateway keeps the old code until reloaded)")
        if len(group) > 1 and any(p.get("rsync_items") for p in group):
            for p in group:
                p["changed"] = True

    # MARK: apply
    synced = set()
    for pl in plans:
        name, home = pl["name"], pl["home"]
        head(f"[{name}] {'apply' if apply else 'would do'}")
        if not pl["ok"]:
            pl["result"] = "SKIPPED"
            print("  skipped, profile left untouched: " + "; ".join(pl["problems"]))
            continue
        bdir = backup_run / name
        plugin_dir, skill_dir, real = pl["plugin_dir"], pl["skill_dir"], pl["plugin_real"]
        # 1. Backup.
        step(f"back up plugins/relay_browser{' (dereferenced; the link is noted)' if pl['is_link'] else ''}, "
             f"{skill_dir.relative_to(home)}, config.yaml, .env → {bdir}")
        if apply:
            bdir.mkdir(parents=True, exist_ok=True)
            os.chmod(backup_run, 0o700)
            os.chmod(bdir, 0o700)
            shutil.copytree(real, bdir / "plugins" / PLUGIN, symlinks=True)
            if pl["is_link"]:
                (bdir / "plugin-symlink.txt").write_text(f"{plugin_dir} -> {os.readlink(plugin_dir)}\n")
            if skill_dir.exists():
                shutil.copytree(skill_dir, bdir / "skill", symlinks=True)
                (bdir / "skill-path.txt").write_text(str(skill_dir) + "\n")
            for f in ("config.yaml", ".env"):
                if (home / f).exists():
                    shutil.copy2(home / f, bdir / f)
            if (bdir / ".env").exists():
                os.chmod(bdir / ".env", 0o600)
            shutil.copytree(pl["stage"], bdir / "merged-skill", symlinks=True)
            print(f"    restore: rsync -a --delete '{bdir}/plugins/{PLUGIN}/' '{real}/'; "
                  f"rsync -a --delete '{bdir}/skill/' '{skill_dir}/'; then disable/enable")
        # 2. Skill.
        step(f"write {len(pl['writes'])} skill file(s), delete {len(pl['deletes'])}" if pl["writes"] or pl["deletes"]
             else "skill: nothing to write")
        if apply:
            for rel in pl["writes"]:
                dst = skill_dir / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                mode = (dst.stat().st_mode & 0o777) if dst.exists() else (
                    (skill_dir / "SKILL.md").stat().st_mode & 0o777 if (skill_dir / "SKILL.md").exists() else 0o644)
                dst.write_bytes((pl["stage"] / rel).read_bytes())
                os.chmod(dst, mode)
            for rel in pl["deletes"]:
                (skill_dir / rel).unlink()
        # 3. Plugin.
        if pl.get("no_rsync"):
            step("plugin: no rsync (" + pl["no_rsync"] + ")")
        elif real in synced:
            step(f"plugin: {real} already updated in this run (shared)")
        else:
            step(f"rsync -ac --delete --exclude __pycache__ {src_plugin}/ {plugin_dir}/"
                 + (f"  (writes into the symlink target {real})" if pl["is_link"] else ""))
            if apply:
                p = run(["rsync", "-ac", "--delete", "--exclude", "__pycache__", f"{src_plugin}/", f"{plugin_dir}/"])
                if p.returncode != 0:
                    pl["result"] = "FAILED (rsync)"
                    print("  ERROR: rsync failed:\n" + indent(out(p)))
                    continue
                synced.add(real)
        # 3b. The Mac renderer beside the plugin (snapshots.py looks for <plugin's real dir>/../mac-render): the picture
        # of a posted card when the phone is away; without it every card's result says there is no picture.
        src_render = Path(src) / "tools/hermes-relay-browser/mac-render"
        dst_render = Path(real).parent / "mac-render"
        if not pl.get("no_rsync") and src_render.is_dir() and str(dst_render) not in synced:
            if not (src_render / "node_modules" / "playwright-core").is_dir():
                print(f"  WARNING: {src_render}/node_modules is missing: run `npm ci` there first, or the renderer "
                      "is copied without playwright-core and stays unavailable")
            step(f"rsync -ac --delete {src_render}/ {dst_render}/  (the Mac renderer, with its node_modules)")
            if apply:
                p = run(["rsync", "-ac", "--delete", f"{src_render}/", f"{dst_render}/"])
                if p.returncode != 0:
                    print("  WARNING: the Mac renderer was not copied:\n" + indent(out(p)))
                synced.add(str(dst_render))
        # 4. Guard check with the installed code.
        step(f"skill_guard check with the installed plugin code: HERMES_HOME={home} python -c 'sys.path.insert(0, "
             f"\"{home / 'plugins'}\"); relay_browser.skill_guard.main([\"check\", \"{skill_dir}\"])'")
        if apply:
            rc, gout = guard(home / "plugins", skill_dir, home, "check")
            print(indent(gout, 8))
            if rc != 0:
                pl["result"] = "FAILED (skill_guard)"
                print(f"  ERROR: shipped text missing in the installed skill; not reloading. Restore from {bdir}.")
                continue
            installed_v = plugin_yaml(plugin_dir / "plugin.yaml")["version"]
            if installed_v != new_info["version"]:
                pl["result"] = "FAILED (version)"
                print(f"  ERROR: installed plugin.yaml says {installed_v}, expected {new_info['version']}")
                continue
        # 5. Reload.
        hcmd = [hermes] + ([] if name == "default" else ["-p", name]) + ["plugins"]
        cfg_path = home / "config.yaml"
        reload_reason = None
        if no_reload:
            reload_reason = "--no-reload" if a.no_reload else "not the live hermes root"
        elif not pl.get("enabled"):
            reload_reason = "relay_browser not enabled in config.yaml"
        elif not pl["changed"] and not a.force_reload:
            reload_reason = "nothing changed"
        if reload_reason:
            step(f"reload skipped ({reload_reason})")
            pl["reload"] = "skipped: " + reload_reason
        else:
            step(" ".join(hcmd + ["disable", PLUGIN]) + "  &&  " + " ".join(hcmd + ["enable", PLUGIN])
                 + (f"  (HERMES_HOME={root})" if scratch_reload else ""))
            if apply:
                before_text = cfg_path.read_bytes()
                before_sha, before_mode = hashlib.sha1(before_text).hexdigest(), cfg_path.stat().st_mode & 0o777
                before = load_yaml(cfg_path)
                before_snap = profile_snapshot(home, real, skill_dir)
                env = env_without_home({"HERMES_HOME": str(root)} if scratch_reload else None)
                try:
                    d = run_reload(hcmd + ["disable", PLUGIN], env=env)
                    print("    disable (exit %d):\n%s" % (d.returncode, indent(out(d), 8)))
                    e = run_reload(hcmd + ["enable", PLUGIN], env=env)  # after a failed disable too: load it back
                    print("    enable (exit %d):\n%s" % (e.returncode, indent(out(e), 8)))
                finally:
                    # A deploy never changes config.yaml: whatever hermes wrote, the file goes back byte for byte.
                    rewritten = cfg_path.read_bytes() if cfg_path.is_file() else None
                    if rewritten != before_text:
                        restore_bytes(cfg_path, before_text, before_mode)
                timed_out = [what for what, r in (("disable", d), ("enable", e)) if r.returncode == 124]
                if e.returncode != 0 or timed_out:
                    print(f"  ERROR: {' and '.join(timed_out) + ' timed out' if timed_out else 'enable failed'}: "
                          f"relay_browser may be unloaded in the gateway (config.yaml is put back as it was); run: "
                          f"{' '.join(hcmd + ['enable', PLUGIN])}")
                    pl["result"] = "FAILED (timeout)" if timed_out else "FAILED (enable)"
                    pl["notes"].append("relay_browser may be unloaded: run " + " ".join(hcmd + ["enable", PLUGIN]))
                after_sha = sha1(cfg_path)
                if rewritten != before_text:
                    print(f"    config.yaml: the reload rewrote it (sha1 {before_sha} → "
                          f"{hashlib.sha1(rewritten or b'').hexdigest() if rewritten is not None else '(deleted)'}); "
                          "put back byte for byte")
                    try:
                        after_reload = load_yaml_bytes(rewritten) if rewritten is not None else None
                        for path, x, y in (yaml_diffs(before, after_reload) if after_reload is not None else []):
                            print(f"      what it had changed: {path}: {x!r} → {y!r}")
                    except Exception as ex:
                        print(f"      (the rewritten file was not parsed: {ex})")
                restored_ok = after_sha == before_sha and cfg_path.read_bytes() == before_text
                print(f"    config.yaml sha1 {before_sha} → {after_sha} "
                      f"({'identical' if restored_ok else 'DIFFERENT AFTER RESTORE'})")
                after_snap = profile_snapshot(home, real, skill_dir)
                changed = sorted(k for k in set(before_snap) | set(after_snap) if before_snap.get(k) != after_snap.get(k))
                if not restored_ok or changed:
                    print("  " + "!" * 96)
                    if not restored_ok:
                        print(f"  ERROR: config.yaml is not byte-identical to the pre-deploy file after the restore. "
                              f"The pre-deploy copy: {bdir / 'config.yaml'}")
                    for k in changed:
                        print(f"  ERROR: the reload changed {k} ({before_snap.get(k, '(absent)')} → "
                              f"{after_snap.get(k, '(absent)')}); backup in {bdir}")
                    print("  " + "!" * 96)
                    pl["result"] = "FAILED (reload changed the profile)"
                pl["config"] = ("identical" if restored_ok and rewritten == before_text else
                                "restored" if restored_ok else "CHANGED")
                pl["reload"] = f"disable {d.returncode} / enable {e.returncode}"
                if d.returncode != 0 and pl["result"] == "planned":
                    pl["result"] = "FAILED (disable)"
            else:
                pl["reload"] = "would run"
                step("then put config.yaml back byte for byte as before the reload (hermes rewrites it), and fail if it "
                     "or anything else watched (.env, profile.yaml, SOUL.md, plugin and skill trees) changed")
        step(f"/new in open sessions: {pl['new']}")
        if pl["result"] == "planned":
            pl["result"] = "DONE" if apply else "WOULD DO"

    # MARK: summary
    head("summary")
    cols = ("profile", "plugin", "skill", "skill merge", "plugin files", "reload", "config", "/new", "result")
    rows = []
    for pl in plans:
        merge = ("conflict: " + ",".join(pl["conflicts"])) if pl["conflicts"] else (
            f"{len(pl['writes'])} write / {len(pl['deletes'])} del" if "writes" in pl else "-")
        rows.append((pl["name"] + (" (link)" if pl.get("is_link") else ""),
                     f"{pl.get('old_version')}→{new_info['version']}", f"{pl.get('old_skill')}→{new_skill_v}", merge,
                     "-" if pl.get("no_rsync") else str(len(pl.get("rsync_items") or [])), pl.get("reload", "-"),
                     pl.get("config", "-"), pl.get("new", "-"), pl["result"]))
    widths = [max(len(str(r[i])) for r in rows + [cols]) for i in range(len(cols))]
    for r in [cols, tuple("-" * w for w in widths)] + rows:
        print("  " + "  ".join(str(x).ljust(w) for x, w in zip(r, widths)))
    for pl in plans:
        for note in pl["notes"]:
            print(f"  note [{pl['name']}]: {note}")
        for prob in pl["problems"]:
            print(f"  problem [{pl['name']}]: {prob}")
    if not apply:
        print("\nDRY RUN: nothing was written. Re-run with --apply to do it.")
    return 0 if all(pl["result"] in ("DONE", "WOULD DO") for pl in plans) else 1


PY_SELF = sys.executable
try:
    code = main()
finally:
    shutil.rmtree(TMP, ignore_errors=True)
sys.exit(code)
PYEOF
