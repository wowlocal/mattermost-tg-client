"""Profile-owned Relay settings. Only an unambiguous owner may inspect a profile.

The bridge has already bound the profile, authenticated the requester and checked
the bot's direct channel. Nothing here is an agent tool or accepts a file path.
"""

from __future__ import annotations

import json
import os
import re
import stat
from pathlib import Path
from types import SimpleNamespace

from . import agent_models as models

OPERATIONS = frozenset({"profile", "memory", "skills", "set_skill"})
_PLATFORM = "mattermost"
_MAX_MEMORY_BYTES = 192 * 1024
_MAX_SKILLS = 1000


def _owner(hermes, home: Path, actor: str, request: dict) -> bool:
    # Pairing, a second allowlisted account, or an open bot must not grant
    # access to the profile's shared notes. Require a single immutable user ID.
    if not re.fullmatch(r"[a-z0-9]{26}", actor) or (request.get("from") or {}).get("id") != actor:
        return False
    if home.resolve() != hermes.home().resolve():
        return False
    if any(hermes.secret(key).strip().lower() in {"1", "true", "yes", "on"}
           for key in ("MATTERMOST_ALLOW_ALL_USERS", "GATEWAY_ALLOW_ALL_USERS")):
        return False
    allowed = {v for key in ("MATTERMOST_ALLOWED_USERS", "GATEWAY_ALLOWED_USERS")
               for v in re.split(r"[,;\s]+", hermes.secret(key).strip()) if v}
    if actor == "0" * 26 or allowed != {actor}:
        return False
    # Pairing grants are additive to the environment allowlist. Check the
    # running transport's store and both on-disk layouts (including upgrades).
    runner = hermes.runner()
    if runner is not None:
        profile = home.name if home.parent.name == "profiles" else None
        store = runner._pairing_store_for(SimpleNamespace(profile=profile))
        if store is not None:
            if any(row.get("user_id") != actor for row in store.list_approved(_PLATFORM)):
                return False
    for folder in (home / "pairing", home / "platforms" / "pairing"):
        path = folder / "mattermost-approved.json"
        if path.is_symlink() or folder.is_symlink():
            return False
        try:
            grants = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            continue
        if not isinstance(grants, dict) or set(grants) - {actor}:
            return False
    return True


def _safe_text(value: str) -> str:
    from agent.redact import redact_for_egress
    return redact_for_egress(value, urls=True)


def _memory(hermes, home: Path, cfg: dict) -> dict:
    from tools.hosted_tool_policy import host_feature_enabled
    from tools.memory_tool_store import MemoryStore
    if not host_feature_enabled("builtin_memory"):
        return {"ok": False, "error": "unavailable"}
    from tools.memory_tool import get_builtin_memory_store_flags
    memory_enabled, user_enabled = get_builtin_memory_store_flags(cfg)
    groups = []
    for key, enabled, filename in (("user", user_enabled, "USER.md"),
                                   ("memory", memory_enabled, "MEMORY.md")):
        group = {"id": key, "enabled": enabled, "entries": []}
        groups.append(group)
        folder = home / "memories"
        if not enabled or not folder.exists():
            continue
        if folder.is_symlink() or not folder.is_dir():
            raise ValueError("invalid memory folder")
        # Never follow a link to another profile. Do not initialize a store,
        # write snapshots or use a cached conversation as a substitute.
        dfd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            try:
                fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
            except FileNotFoundError:
                continue
            with os.fdopen(fd, "rb") as f:
                info = os.fstat(fd)
                if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                    raise ValueError("invalid memory source")
                data = f.read(_MAX_MEMORY_BYTES + 1)
        finally:
            os.close(dfd)
        if len(data) > _MAX_MEMORY_BYTES:
            return {"ok": False, "error": "too_large"}
        entries = list(dict.fromkeys(MemoryStore._parse_entries(data.decode("utf-8-sig"))))
        group["entries"] = [_safe_text(e) for e in reversed(entries)]
        if entries:
            group["updated_at"] = info.st_mtime_ns // 1_000_000
    return {"ok": True, "groups": groups}


def _disabled(values) -> set[str]:
    from agent.skill_utils import parse_config_string_list
    if values is not None and not isinstance(values, (list, tuple, str)):
        raise ValueError("malformed skill configuration")
    return {s.strip() for s in parse_config_string_list(values) if s.strip()}


def _skill_rows(cfg: dict, *, details: bool) -> list[dict]:
    from agent.skill_utils import ESSENTIAL_SKILLS
    from tools.hosted_tool_policy import host_feature_enabled
    from tools.skills_tool import _skill_catalog
    if not host_feature_enabled("skills"):
        raise models.Refused("unavailable", "skills unavailable")
    config = cfg.get("skills") or {}
    platforms = config.get("platform_disabled") or {}
    global_off = _disabled(config.get("disabled")) - ESSENTIAL_SKILLS
    local_off = _disabled(platforms.get(_PLATFORM)) - ESSENTIAL_SKILLS
    rows = []
    # Hermes's catalog resolves aliases, priority, same-name collisions and
    # environment restrictions. The returned paths and skill bodies stay local.
    for entry in _skill_catalog(skip_disabled=True):
        name = entry.get("load_name")
        if not name or not isinstance(name, str) or name.startswith("/") or len(name) > 400:
            continue
        names = {name, entry["name"]}
        if any(c in name for c in ("\n", "\r", "\x00")):
            continue
        reason = None
        if names & ESSENTIAL_SKILLS:
            reason = "essential"
        elif names & global_off:
            reason = "global"
        elif (names - {name}) & local_off:
            reason = "shared_name"
        row = {"id": name, "enabled": not bool(names & (global_off | local_off))}
        if reason:
            row["locked"] = reason
        if details:
            row["description"] = _safe_text(models._clean(entry.get("description") or "", 260))
            row["category"] = models._clean(entry.get("category") or "", 80)
        rows.append(row)
        if len(rows) > _MAX_SKILLS:
            raise models.Refused("too_large", "catalog too large")
    return sorted(rows, key=lambda x: x["id"].casefold())


def _set_skill(hermes, home: Path, args: dict, deadline: float) -> dict:
    from hermes_cli.config import atomic_config_replace, get_config_path, require_readable_config_before_write
    name = args.get("id")
    enabled = args.get("enabled")
    if set(args) != {"id", "enabled"} or not isinstance(name, str) or type(enabled) is not bool:
        return {"ok": False, "error": "bad_args"}
    path = home / "config.yaml"
    if path != Path(get_config_path()) or not path.is_file() or path.is_symlink():
        return {"ok": False, "error": "unavailable"}
    with hermes.config_lock():
        # A concurrent change to another skill, to the model, or to an
        # unrelated platform must survive. Never save a merged default config.
        raw = require_readable_config_before_write(path)
        matches = [r for r in _skill_rows(hermes.config(), details=False) if r["id"] == name]
        if len(matches) != 1:
            return {"ok": False, "error": "not_found"}
        row = matches[0]
        if row.get("locked"):
            return {"ok": False, "error": "locked"}
        if row["enabled"] == enabled:
            return {"ok": True, "id": name, "enabled": enabled}
        skills = raw.setdefault("skills", {})
        platforms = skills.setdefault("platform_disabled", {})
        local = _disabled(platforms.get(_PLATFORM))
        if enabled:
            local.discard(name)
        else:
            local.add(name)
        platforms[_PLATFORM] = sorted(local)
        if models._left(deadline) < 1:
            raise models.Refused("agent_unavailable", "retry the change")
        atomic_config_replace(path, raw)
    from agent.prompt_builder import clear_skills_system_prompt_cache
    from agent.skill_utils import get_disabled_skill_names
    from tools.skills_tool import clear_skills_cache
    clear_skills_cache()
    clear_skills_system_prompt_cache(clear_snapshot=True)
    if (name not in get_disabled_skill_names(_PLATFORM)) != enabled:
        return {"ok": False, "error": "conflict"}
    return {"ok": True, "id": name, "enabled": enabled}


def handle(hermes, home: Path, actor: str, request: dict, op: str, args: dict, deadline: float) -> dict:
    try:
        if not _owner(hermes, home, actor, request):
            return {"ok": False, "error": "forbidden"}
        if op == "set_skill":
            return _set_skill(hermes, home, args, deadline)
        if args:
            return {"ok": False, "error": "bad_args"}
        cfg = hermes.config()
        if op == "memory":
            return _memory(hermes, home, cfg)
        if op == "skills":
            return {"ok": True, "skills": _skill_rows(cfg, details=True)}
        if op == "profile":
            # Never include notes on the landing page or in a model response.
            route = models._default_route(cfg)
            value = models._named(route, models._cached_catalog(home, cfg))
            rows = _skill_rows(cfg, details=False)
            return {"ok": True, "model": value, "total": len(rows),
                    "enabled": sum(1 for r in rows if r["enabled"])}
        return {"ok": False, "error": "bad_args"}
    except models.Refused as err:
        return {"ok": False, "error": err.error}
    except Exception:
        # Filesystem and YAML errors may quote private data. Never relay them.
        return {"ok": False, "error": "unavailable"}
