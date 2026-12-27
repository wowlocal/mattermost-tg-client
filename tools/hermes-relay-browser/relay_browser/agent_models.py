"""The agent's model and provider (docs/relay-agent-models.md): the person picks them in Relay's Settings («Модель
агента»), and the agent reports and switches them in the chat (``relay_agent_model``).

Hermes owns the mechanism; this module only reaches it:

- **The catalog**: the providers this profile has credentials for and their models (``list_authenticated_providers``,
  the listing ``/model`` shows, with live ``/models`` discovery for the profile's own ``providers:`` endpoints and
  Hermes's disk cache), each model's context, tools, reasoning and price from Hermes's model metadata
  (models.dev plus the profile's ``model_overrides``). Cached here for ``CATALOG_TTL_S``.
- **For all chats** («По умолчанию»): ``switch_model`` resolves and checks the pick exactly as ``/model`` does, and
  ``persist_model_selection`` writes ``model:`` in ``config.yaml`` the way Hermes itself writes it (one atomic
  replace, no other key touched, credential pointers handled by Hermes). The file is copied to
  ``<profile>/backups/relay-agent-model/`` first. The gateway reads ``config.yaml`` on every turn and rebuilds a
  cached agent whose model changed, so the next message runs on it: no restart. Undo restores the ``model:`` block
  exactly as it was (when nobody changed it since), so even an endpoint pointer Hermes dropped comes back.
- **For this chat** («Для этого чата»): the chat's session ``/model`` override, recorded with the runner's own
  ``_perform_model_switch`` + ``_record_model_switch`` (what a Telegram ``/model`` picker tap does, and what
  Desktop's pick on a messaging chat does): it lands at the chat's next turn and survives a restart; ``value: null``
  is ``/model reset``.

Who may change it: only from the person's DM with the bot (the server plugin checks the DM), and only a person this
profile's Hermes lets in (``MATTERMOST_ALLOWED_USERS`` / ``GATEWAY_ALLOWED_USERS``, as the gateway does). Keys and
secrets are never read or written here.
"""

from __future__ import annotations

import asyncio
import copy
import json
import logging
import os
import shutil
import threading
import time
import uuid
from pathlib import Path

logger = logging.getLogger(__name__)

TOOLSET = "relay_browser"
SETTING = "agent.model"
CATALOG_TTL_S = 600
BACKUP_KEEP = 10
SWITCH_TIMEOUT_S = 40
DETAILED_MODELS_PER_PROVIDER = 250
MAX_CATALOG_BYTES = 1_000_000
# Undo records of «for all chats» picks (id → what was written, what was there), newest last, in memory.
UNDO_KEEP = 20

_lock = threading.Lock()
_catalogs: dict[str, tuple[float, list]] = {}
_undo: dict[str, dict] = {}


class Refused(Exception):
    def __init__(self, error: str, detail: str):
        super().__init__(detail)
        self.error, self.detail = error, detail


# MARK: Hermes (every Hermes import is here, so the tests run without Hermes)


class Hermes:
    """The Hermes calls this module makes. Replaced by a fake in the tests."""

    def home(self) -> Path:
        from hermes_constants import get_hermes_home
        return Path(get_hermes_home())

    def config(self) -> dict:
        from hermes_cli.config import load_config_readonly
        return load_config_readonly() or {}

    def secret(self, name: str) -> str:
        try:
            from agent.secret_scope import get_secret
            return get_secret(name, "") or ""
        except Exception:
            return os.getenv(name, "")

    def providers(self, cfg: dict, refresh: bool) -> list[dict]:
        from hermes_cli.config import get_compatible_custom_providers
        from hermes_cli.model_switch import list_authenticated_providers
        model = cfg.get("model") if isinstance(cfg.get("model"), dict) else {}
        try:
            custom = get_compatible_custom_providers(cfg)
        except Exception:
            custom = cfg.get("custom_providers")
        excluded = ((cfg.get("model_catalog") or {}).get("excluded_providers") or []) if isinstance(cfg.get("model_catalog"), dict) else []
        return list_authenticated_providers(
            current_provider=str(model.get("provider") or ""), current_base_url=str(model.get("base_url") or ""),
            current_model=str(model.get("default") or ""), user_providers=cfg.get("providers"), custom_providers=custom,
            excluded_providers=excluded, refresh=refresh, probe_custom_providers=True, for_picker=True)

    def model_info(self, provider: str, model: str, cfg: dict):
        from agent.models_dev import get_model_info
        info = get_model_info(provider, model, config=cfg)
        if info is None:
            other = provider[len("custom:"):] if provider.startswith("custom:") else "custom:" + provider
            info = get_model_info(other, model, config=cfg)
        return info

    def resolve(self, cfg: dict, model: str, provider: str):
        """``switch_model`` against the configured route, as a global ``/model``: (result, None) or (None, error)."""
        from hermes_cli.config import get_compatible_custom_providers
        from hermes_cli.model_switch import switch_model
        current = cfg.get("model") if isinstance(cfg.get("model"), dict) else {}
        try:
            custom = get_compatible_custom_providers(cfg)
        except Exception:
            custom = cfg.get("custom_providers")
        result = switch_model(
            raw_input=model, current_provider=str(current.get("provider") or ""),
            current_model=str(current.get("default") or ""), current_base_url=str(current.get("base_url") or ""),
            is_global=True, explicit_provider=provider, user_providers=cfg.get("providers"), custom_providers=custom)
        if not result.success:
            return None, result.error_message or "the model could not be resolved"
        return result, None

    def persist(self, result, path: Path) -> None:
        from hermes_cli.model_switch import persist_model_selection
        persist_model_selection(result, path)

    def read_raw(self, path: Path) -> dict:
        from hermes_cli.config import read_user_config_raw
        return read_user_config_raw(path) or {}

    def write_model_block(self, path: Path, expected: dict, block: dict) -> bool:
        """Put ``model:`` back to *block* with Hermes's own atomic replace, only while it is still *expected*."""
        from hermes_cli.config import _CONFIG_LOCK, atomic_config_replace, read_user_config_raw
        with _CONFIG_LOCK:
            config = read_user_config_raw(path) or {}
            current = config.get("model")
            if _plain(current) != _plain(expected):
                return False
            if isinstance(current, dict):
                # In place, as persist_model_selection edits it: a YAML anchor on ``model:`` keeps its aliases.
                current.clear()
                current.update(copy.deepcopy(block))
            else:
                config["model"] = copy.deepcopy(block)
            atomic_config_replace(path, config)
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
        return True

    def config_lock(self):
        """Hermes's in-process config lock (an RLock: ``persist_model_selection`` takes it again inside)."""
        from hermes_cli.config import _CONFIG_LOCK
        return _CONFIG_LOCK

    def authorized(self, runner, home: Path, channel: str, person: str, username: str):
        """The gateway's own verdict for the person in this DM (allowlists, pairing, allow-all), or None when there
        is no live gateway to ask."""
        if runner is None or not hasattr(runner, "_is_user_authorized_for_source"):
            return None
        from gateway.config import Platform
        from gateway.session import SessionSource
        profile = None if (home / "profiles").is_dir() or home.parent.name != "profiles" else home.name
        source = SessionSource(platform=Platform.MATTERMOST, chat_id=channel, chat_type="dm", user_id=person,
                               user_name=username or None, profile=profile)
        return bool(runner._is_user_authorized_for_source(source))

    def runner(self):
        from gateway.run import _gateway_runner_ref
        return _gateway_runner_ref()

    def run_on_gateway(self, runner, coro_factory, timeout: float):
        loop = getattr(runner, "_gateway_loop", None)
        if loop is None or not loop.is_running():
            raise Refused("agent_unavailable", "the gateway's event loop is not running")
        try:
            if asyncio.get_running_loop() is loop:
                raise Refused("worker_failed", "called on the gateway loop")
        except RuntimeError:
            pass
        return asyncio.run_coroutine_threadsafe(coro_factory(), loop).result(timeout)

    async def chat_switch(self, runner, entry, home: Path, model: str | None, provider: str) -> dict:
        """The chat's ``/model`` override (``model`` None: ``/model reset``), on the gateway loop."""
        from gateway.run import _async_profile_runtime_scope
        from gateway.slash_commands_model import _ModelSwitchContext
        key, source = entry.session_key, entry.origin
        async with _async_profile_runtime_scope(home):
            async with runner._model_switch_lock():
                ctx = _ModelSwitchContext(session_key=key, source=source, config_path=home / "config.yaml",
                                          persist_global=False)
                ctx.read_config()
                await asyncio.to_thread(runner._rehydrate_session_model_override, key)
                previous = _route_of(runner._session_model_override(key))
                if model is None:
                    await runner._handle_model_reset(None, ctx)
                    return {"previous": previous, "value": None}
                ctx.apply_override(runner._session_model_override(key) or {})
                result, error = await runner._perform_model_switch(ctx, model, provider, source)
                if error is not None:
                    raise Refused("model_resolution_failed", _clean(error, 400))
                await runner._record_model_switch(result, ctx, source=source, one_turn=False, picker=True)
                return {"previous": previous, "value": {"provider": result.target_provider, "model": result.new_model},
                        "warning": str(getattr(result, "warning_message", "") or "")}

    def chat_override(self, runner, key: str) -> dict | None:
        override = runner._session_model_override(key)
        if override is None and getattr(runner, "session_store", None) is not None:
            try:
                override = runner.session_store.get_model_override(key)
            except Exception:
                override = None
        return _route_of(override)

    def sessions(self, runner) -> list:
        store = getattr(runner, "session_store", None)
        return list(store.list_sessions()) if store is not None else []

    def session(self, runner, key: str):
        store = getattr(runner, "session_store", None)
        return store.lookup_by_session_key(key) if store is not None and key else None

    def running_model(self, runner, key: str) -> str:
        try:
            agent = runner._cached_agent_for(key)
        except Exception:
            agent = None
        return str(getattr(agent, "model", "") or "")


hermes = Hermes()


# MARK: helpers


def _plain(value):
    """A config value as plain JSON-able data (ruamel's maps and sequences compare by content)."""
    try:
        return json.loads(json.dumps(value, default=str))
    except (TypeError, ValueError):
        return value


def _clean(text, limit: int) -> str:
    return " ".join(str(text or "").split())[:limit]


def _route_of(override) -> dict | None:
    if not isinstance(override, dict) or not override.get("model"):
        return None
    return {"provider": str(override.get("provider") or ""), "model": str(override.get("model"))}


def _default_route(cfg: dict) -> dict:
    model = cfg.get("model") if isinstance(cfg.get("model"), dict) else {}
    name = model.get("default") or model.get("model") or ""
    return {"provider": str(model.get("provider") or ""), "model": str(name)}


def _bare(slug: str) -> str:
    return slug[len("custom:"):] if slug.startswith("custom:") else slug


def _override_entry(cfg: dict, provider: str, model: str) -> dict:
    overrides = cfg.get("model_overrides") if isinstance(cfg.get("model_overrides"), dict) else {}
    # The provider as Hermes lists it («cloudru») or routes it («custom:cloudru»): either key works.
    for key in dict.fromkeys((provider, _bare(provider), "custom:" + _bare(provider))):
        section = overrides.get(key)
        if isinstance(section, dict):
            entry = section.get(model)
            if isinstance(entry, dict):
                return entry
    return {}


def _price_tier(info, override: dict) -> str | None:
    """free, $, $$ or $$$ (output USD per million tokens); None when unknown. ``model_overrides.<p>.<m>.cost``
    with zero input and output marks a free model (the catalog cannot tell free from unknown)."""
    cost = override.get("cost") if isinstance(override.get("cost"), dict) else None
    if cost is not None:
        try:
            cin, cout = float(cost.get("input") or 0), float(cost.get("output") or 0)
        except (TypeError, ValueError):
            cin = cout = -1.0
        if cin == 0 and cout == 0:
            return "free"
        if cout > 0:
            return "$" if cout <= 2 else "$$" if cout <= 15 else "$$$"
    if info is not None and getattr(info, "has_cost_data", lambda: False)():
        out = float(getattr(info, "cost_output", 0) or 0)
        return "$" if out <= 2 else "$$" if out <= 15 else "$$$"
    return None


def _model_entry(cfg: dict, provider: str, model: str) -> dict:
    entry: dict = {"id": model}
    override = _override_entry(cfg, provider, model)
    try:
        info = hermes.model_info(provider, model, cfg)
    except Exception:
        info = None
    if info is not None:
        if getattr(info, "name", "") and info.name != model:
            entry["title"] = _clean(info.name, 80)
        if getattr(info, "context_window", 0):
            entry["context"] = int(info.context_window)
        entry["tools"] = bool(getattr(info, "tool_call", False))
        if getattr(info, "reasoning", False):
            entry["reasoning"] = True
        try:
            if info.supports_vision():
                entry["vision"] = True
        except Exception:
            pass
    # The profile's own word wins (model_overrides, Hermes's per-model metadata).
    for key, field in (("context_window", "context"), ("context_length", "context")):
        try:
            if int(override.get(key) or 0) > 0:
                entry[field] = int(override[key])
        except (TypeError, ValueError):
            pass
    if isinstance(override.get("supports_tools"), bool):
        entry["tools"] = override["supports_tools"]
    if isinstance(override.get("supports_reasoning"), bool):
        entry["reasoning"] = override["supports_reasoning"]
    title = override.get("display_name") or override.get("name")
    if isinstance(title, str) and title.strip():
        entry["title"] = _clean(title, 80)
    tier = _price_tier(info, override)
    if tier:
        entry["price"] = tier
    if "tools" not in entry and info is None:
        entry["tools"] = None
    return entry


def catalog(cfg: dict, home: Path, refresh: bool = False) -> list[dict]:
    """The providers this profile can use and their models, current first (cached ``CATALOG_TTL_S``)."""
    key = str(home)
    now = time.monotonic()
    with _lock:
        hit = _catalogs.get(key)
    if hit and not refresh and now - hit[0] < CATALOG_TTL_S:
        return hit[1]
    rows = hermes.providers(cfg, refresh)
    current = _default_route(cfg)
    out = []
    remaining = MAX_CATALOG_BYTES
    for row in rows or []:
        slug = str(row.get("slug") or "")
        if not slug:
            continue
        models = list(dict.fromkeys(m for m in (row.get("models") or []) if isinstance(m, str) and m.strip()))
        if slug == current["provider"] and current["model"]:
            if current["model"] in models:
                models.remove(current["model"])
            models.insert(0, current["model"])
        # Keep names searchable past the rich-metadata limit. Reserve space
        # for the envelope under the worker's bounded result transport.
        visible = []
        for i, name in enumerate(models):
            if remaining <= 0:
                break
            entry = _model_entry(cfg, slug, name) if i < DETAILED_MODELS_PER_PROVIDER else {"id": name}
            remaining -= len(json.dumps(entry, ensure_ascii=False).encode()) + 2
            if remaining >= 0:
                visible.append(entry)
        out.append({"id": slug, "name": _clean(row.get("name") or slug, 60), "current": bool(row.get("is_current")),
                    "own": bool(row.get("is_user_defined")),
                    "total": int(row.get("total_models") or len(models)),
                    "models": visible})
    # The current provider, then the profile's own (``providers:``, e.g. Cloud.ru), then Hermes's built-in ones.
    out.sort(key=lambda p: (not p["current"], not p["own"]))
    with _lock:
        _catalogs[key] = (now, out)
    return out


def _cached_catalog(home: Path, cfg: dict | None = None) -> list[dict]:
    """The catalog as last read (no provider is asked): a set only needs the providers' names. Without one, the
    profile's own ``providers:`` names stand in."""
    with _lock:
        hit = _catalogs.get(str(home))
    if hit:
        return hit[1]
    providers = (cfg or {}).get("providers") if isinstance((cfg or {}).get("providers"), dict) else {}
    return [{"id": slug, "name": _clean(entry.get("name") or slug, 60)} for slug, entry in providers.items()
            if isinstance(entry, dict)] + [{"id": "custom:" + slug, "name": _clean(entry.get("name") or slug, 60)}
                                            for slug, entry in providers.items() if isinstance(entry, dict)]


def _provider_name(rows: list[dict], slug: str) -> str:
    return next((p["name"] for p in rows if p["id"] == slug), _bare(slug) or slug)


def _named(route: dict | None, rows: list[dict]) -> dict | None:
    return None if route is None else dict(route, provider_name=_provider_name(rows, route["provider"]))


def _admits(runner, home: Path, channel: str, user_id: str, username: str) -> bool:
    """Whether this profile's Hermes lets the person in: the gateway's own check (allowlists, pairing, allow-all) when a
    gateway runs, else the env allowlists."""
    try:
        verdict = hermes.authorized(runner, home, channel, user_id, username)
    except Exception as e:
        logger.warning("relay_browser: agent settings: the gateway's authorization check failed (%s); env allowlists", e)
        verdict = None
    return verdict if verdict is not None else _allowlist_admits(user_id, username)


def _allowlist_admits(user_id: str, username: str) -> bool:
    """Hermes's allowlists for Mattermost (``MATTERMOST_ALLOWED_USERS``, ``GATEWAY_ALLOWED_USERS``, allow-all)."""
    def truthy(name: str) -> bool:
        return hermes.secret(name).strip().lower() in ("1", "true", "yes", "on")

    if truthy("MATTERMOST_ALLOW_ALL_USERS") or truthy("GATEWAY_ALLOW_ALL_USERS"):
        return True
    lists = [hermes.secret("MATTERMOST_ALLOWED_USERS"), hermes.secret("GATEWAY_ALLOWED_USERS")]
    entries = {e.strip().lower().lstrip("@") for raw in lists for e in raw.replace(";", ",").replace(" ", ",").split(",") if e.strip()}
    if not entries:
        return False
    return "*" in entries or user_id.lower() in entries or (bool(username) and username.lower() in entries)


def _namespace(home: Path) -> str:
    """This profile's session-key prefix (``agent:main`` for the root home, ``agent:<name>`` for a profile)."""
    return "agent:" + (home.name if home.parent.name == "profiles" else "main")


def _chat_session(runner, channel: str, root: str, person: str, home: Path | None = None):
    """The person's session in this DM (its topic ``root``, or the DM itself), newest first; None when none yet."""
    if runner is None or not channel:
        return None
    for entry in hermes.sessions(runner):
        if home is not None and not str(getattr(entry, "session_key", "")).startswith(_namespace(home) + ":"):
            continue
        origin = getattr(entry, "origin", None)
        platform = getattr(getattr(origin, "platform", None), "value", getattr(origin, "platform", None))
        if origin is None or str(platform) != "mattermost" or getattr(origin, "chat_id", None) != channel:
            continue
        if (getattr(origin, "thread_id", None) or "") != (root or ""):
            continue
        if getattr(origin, "user_id", None) not in (None, "", person):
            continue
        return entry
    return None


# MARK: the setting


def describe(cfg: dict, home: Path, *, runner=None, session_key: str = "", refresh: bool = False,
             chat_asked: bool = False) -> dict:
    rows = catalog(cfg, home, refresh)
    default = _default_route(cfg)
    chat = hermes.chat_override(runner, session_key) if runner is not None and session_key else None
    setting = {"id": SETTING, "type": "model", "title": "Модель агента", "title_en": "Agent Model",
               "scopes": ["default", "chat"] if session_key else ["default"],
               "default": _named(default, rows), "chat": _named(chat, rows), "chat_available": bool(session_key),
               "value": _named(chat or default, rows), "providers": rows,
               "applies": "next_message"}
    if chat_asked and not session_key:
        # Opened from a topic the agent has not seen yet: «Для этого чата» once the person writes there.
        setting["chat_unavailable"] = "no_session"
    running = hermes.running_model(runner, session_key) if runner is not None and session_key else ""
    if running:
        setting["running"] = running
    return setting


def _backup(path: Path) -> Path | None:
    if not path.exists():
        return None
    folder = path.parent / "backups" / "relay-agent-model"
    folder.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(folder, 0o700)
    except OSError:
        pass
    target = folder / f"config.yaml.{time.strftime('%Y%m%dT%H%M%S')}-{uuid.uuid4().hex[:6]}"
    shutil.copy2(path, target)
    os.chmod(target, 0o600)
    old = sorted(folder.glob("config.yaml.*"))
    for stale in old[:-BACKUP_KEEP]:
        try:
            stale.unlink()
        except OSError:
            pass
    return target


UNDO_FILE = "undo.json"
INLINE_SECRET_KEYS = ("api_key", "apiKey")


def _undo_file(home: Path) -> Path:
    return home / "backups" / "relay-agent-model" / UNDO_FILE


def _load_undo(home: Path) -> dict:
    try:
        data = json.loads(_undo_file(home).read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_undo(home: Path, records: dict) -> None:
    """The undo records beside the backups (0600; ``model:`` blocks only, which hold no secret: see set_default)."""
    target = _undo_file(home)
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(".tmp")
    tmp.write_text(json.dumps(dict(list(records.items())[-UNDO_KEEP:]), ensure_ascii=False))
    os.chmod(tmp, 0o600)
    os.replace(tmp, target)


def _take_undo(home: Path, undo_id: str) -> dict | None:
    with _lock:
        record = _undo.pop(undo_id, None)
        stored = _load_undo(home)
        if undo_id in stored:
            record = record or stored[undo_id]
            stored.pop(undo_id, None)
            try:
                _save_undo(home, stored)
            except OSError:
                pass
    return record


def _left(deadline: float | None) -> float:
    return float("inf") if deadline is None else deadline - time.monotonic()


def set_default(cfg: dict, home: Path, model: str, provider: str, undo_id: str = "", deadline: float | None = None) -> dict:
    """«Для всех чатов»: config.yaml's ``model:`` (Hermes's resolution and writer), backed up first."""
    path = home / "config.yaml"
    rows = _cached_catalog(home, cfg)
    previous = _default_route(cfg)
    if undo_id:
        record = _take_undo(home, undo_id)
        if record is not None and record.get("home") == str(home):
            with hermes.config_lock():
                before = _plain(hermes.read_raw(path).get("model"))
                _backup(path)
                wrote = hermes.write_model_block(path, record["written"], record["previous_block"])
            if wrote:
                restored = _default_route({"model": record["previous_block"]})
                return {"ok": True, "setting": SETTING, "scope": "default", "value": _named(restored, rows),
                        "previous": _named(_default_route({"model": before}), rows), "restored": True}
            # Changed since (another pick, a hand edit): fall through to a normal pick of the value asked for.
    if not model:
        raise Refused("bad_value", "value.model is required")
    if previous == {"provider": provider or previous["provider"], "model": model}:
        return {"ok": True, "setting": SETTING, "scope": "default", "unchanged": True,
                "value": _named(previous, rows), "previous": _named(previous, rows)}
    block = hermes.read_raw(path).get("model")
    if isinstance(block, dict) and any(block.get(k) for k in INLINE_SECRET_KEYS):
        # A key written into ``model:`` itself would be dropped by Hermes's writer on a provider change: never lose it.
        raise Refused("inline_key", "the agent's config.yaml has its API key inside model: (move it to the provider's "
                                    "key_env or .env first); nothing changed")
    result, error = hermes.resolve(cfg, model, provider)
    if error is not None:
        raise Refused("model_resolution_failed", _clean(error, 400))
    if _left(deadline) < 3.0:
        raise Refused("timeout", "the model check took too long; nothing changed, try again")
    with hermes.config_lock():
        # One section: another /model --global or pick can't land between the read, the write and the read back.
        before = copy.deepcopy(_plain(hermes.read_raw(path).get("model")))
        backup = _backup(path)
        hermes.persist(result, path)
        written = _plain(hermes.read_raw(path).get("model"))
    new_id = uuid.uuid4().hex
    record = {"home": str(home), "written": written, "previous_block": before, "at": time.time()}
    with _lock:
        _undo[new_id] = record
        while len(_undo) > UNDO_KEEP:
            _undo.pop(next(iter(_undo)))
        try:
            stored = _load_undo(home)
            stored[new_id] = record
            _save_undo(home, stored)
        except OSError as e:
            logger.warning("relay_browser: agent model undo record not stored: %s", e)
    value = {"provider": str(result.target_provider or provider), "model": str(result.new_model or model)}
    out = {"ok": True, "setting": SETTING, "scope": "default", "value": _named(value, rows),
           "previous": _named(previous, rows), "undo_id": new_id, "applies": "next_message"}
    if backup is not None:
        out["backup"] = backup.name
    warning = getattr(result, "warning_message", "")
    if warning:
        out["warning"] = _clean(warning, 300)
    return out


def set_chat(cfg: dict, home: Path, runner, entry, model: str | None, provider: str, deadline: float | None = None) -> dict:
    """«Для этого чата»: the chat session's ``/model`` override (``model`` None clears it)."""
    rows = _cached_catalog(home, cfg)
    if runner is None or entry is None:
        raise Refused("no_chat", "this chat has no conversation with the agent yet: write to it first, or change it for all chats")
    if model is not None and not model:
        raise Refused("bad_value", "value.model is required (null clears this chat's own model)")
    budget = min(SWITCH_TIMEOUT_S, _left(deadline) - 2.0)
    if budget < 3.0:
        raise Refused("timeout", "too little time left to switch; nothing changed, try again")
    outcome = hermes.run_on_gateway(runner, lambda: hermes.chat_switch(runner, entry, home, model, provider), budget)
    default = _default_route(cfg)
    out = {"ok": True, "setting": SETTING, "scope": "chat", "value": _named(outcome.get("value"), rows),
           "previous": _named(outcome.get("previous"), rows), "effective": _named(outcome.get("value") or default, rows),
           "applies": "next_message"}
    if outcome.get("warning"):
        out["warning"] = _clean(outcome["warning"], 300)
    return out


# MARK: Relay's Settings (the app-call worker: kind agent_settings, server plugin 0.27.0)


def handle_call(bridge, call: dict) -> dict:
    """One ``agent_settings`` request from the person's Relay (agent_bridge.Bridge._execute, in the profile's scope)."""
    request = call.get("request") or {}
    op = str(request.get("op") or call.get("name") or "")
    args = request.get("args") if isinstance(request.get("args"), dict) else {}
    person = str(call.get("user_id") or "")
    username = str((request.get("from") or {}).get("username") or "")
    channel = str(call.get("channel_id") or request.get("channel_id") or "")
    # The plugin's deadline for this call (its answer after it is refused): keep a margin for posting the result.
    deadline = time.monotonic() + max(0.0, (call.get("remaining_ms") or 25000) / 1000.0 - 2.0)
    try:
        home = Path(getattr(bridge, "home", None) or hermes.home())
        runner = hermes.runner()
        if not _admits(runner, home, channel, person, username):
            raise Refused("forbidden", "only a person this agent works for may change its settings")
        from . import agent_profile
        if op in agent_profile.OPERATIONS:
            return agent_profile.handle(hermes, home, person, request, op, args, deadline)
        cfg = hermes.config()
        root = str((args.get("chat") or {}).get("root_id") or "") if isinstance(args.get("chat"), dict) else ""
        chat_asked = isinstance(args.get("chat"), dict)
        entry = _chat_session(runner, channel, root, person, home) if chat_asked else None
        key = getattr(entry, "session_key", "") if entry is not None else ""
        if op == "get":
            return {"ok": True, "settings": [describe(cfg, home, runner=runner, session_key=key,
                                                      refresh=bool(args.get("refresh")), chat_asked=chat_asked)]}
        if op == "set":
            if str(args.get("setting") or SETTING) != SETTING:
                raise Refused("unknown_setting", f"this agent has one setting: {SETTING}")
            scope = str(args.get("scope") or "default")
            value = args.get("value")
            if value is not None and not isinstance(value, dict):
                raise Refused("bad_value", "value is {provider, model} (or null to clear this chat's own model)")
            model = str((value or {}).get("model") or "").strip() if value is not None else None
            provider = str((value or {}).get("provider") or "").strip()
            if scope == "default":
                if value is None and not args.get("undo_id"):
                    raise Refused("bad_value", "the default model cannot be cleared")
                return set_default(cfg, home, model or "", provider, str(args.get("undo_id") or ""), deadline)
            if scope == "chat":
                if not isinstance(args.get("chat"), dict):
                    raise Refused("bad_args", "scope chat needs chat: {root_id}")
                return set_chat(cfg, home, runner, entry, model, provider, deadline)
            raise Refused("bad_args", "scope is default or chat")
        raise Refused("bad_args", f"unknown op {op!r} (get, set)")
    except Refused as e:
        return {"ok": False, "error": e.error, "detail": e.detail}


# MARK: the agent's tool


def _session(name: str) -> str:
    try:
        from gateway.session_context import get_session_env
        return get_session_env(name, "") or ""
    except Exception:
        return os.getenv(name, "")


def _dumps(value) -> str:
    return json.dumps(value, ensure_ascii=False)


def _compact(setting: dict, provider_filter: str = "") -> dict:
    """The setting as the model reads it: current routes and the catalog without empty fields."""
    providers = []
    for p in setting.get("providers") or []:
        if provider_filter and provider_filter.lower() not in (p["id"].lower(), p["name"].lower(), _bare(p["id"]).lower()):
            continue
        models = []
        for m in p["models"]:
            bits = [m["id"]]
            if m.get("context"):
                bits.append(f"{m['context'] // 1000}k ctx" if m["context"] < 1_000_000 else f"{m['context'] / 1_000_000:g}M ctx")
            if m.get("tools") is True:
                bits.append("tools")
            elif m.get("tools") is False:
                bits.append("no tools")
            if m.get("reasoning"):
                bits.append("reasoning")
            if m.get("price"):
                bits.append(m["price"])
            models.append(", ".join(bits))
        providers.append({"provider": p["id"], "name": p["name"], "models": models, "total": p["total"]})
    out = {"default": setting.get("default"), "this_chat": setting.get("chat"), "effective": setting.get("value")}
    if setting.get("running"):
        out["running_now"] = setting["running"]
    out["providers"] = providers
    return out


SCHEMA = {
    "name": "relay_agent_model",
    "description": (
        "Your own model and provider (the LLM you run on), as the person sees them in Relay › Настройки › Агент › "
        "Модель агента. action status: which model and provider you run on in this chat and by default (answer «какая "
        "у тебя модель?» from it, never from memory); list: the providers and models you can switch to (context, "
        "tools, price); set: switch when the person asks («переключись на GigaChat»): scope chat (default) changes "
        "only this conversation, scope default changes every chat of yours; reset: this chat goes back to the default. "
        "A switch applies from the next message: your current reply still runs on the old model. Only in your DM with "
        "the person. Pick only a model list returned; if the person names one loosely, choose the closest and say "
        "which. Tell them they can undo it in Settings or by asking."),
    "parameters": {"type": "object", "properties": {
        "action": {"type": "string", "enum": ["status", "list", "set", "reset"]},
        "provider": {"type": "string", "description": "set: the provider id from list (e.g. custom:cloudru); list: filter"},
        "model": {"type": "string", "description": "set: the model id from list"},
        "scope": {"type": "string", "enum": ["chat", "default"], "description": "set: chat (only this chat, the default) or default (all chats)"},
        "refresh": {"type": "boolean", "description": "list: ask the providers again instead of the cache"},
    }, "required": ["action"]},
}


def relay_agent_model(args: dict, **_kw) -> str:
    action = str(args.get("action") or "status").strip().lower()
    try:
        if _session("HERMES_SESSION_PLATFORM") != "mattermost":
            raise Refused("unsupported", "the model is managed from Relay (a Mattermost conversation); here use /model")
        key = _session("HERMES_SESSION_KEY")
        home = hermes.home()
        cfg = hermes.config()
        runner = hermes.runner()
        entry = hermes.session(runner, key) if runner is not None else None
        if action in ("status", "list"):
            setting = describe(cfg, home, runner=runner, session_key=key if entry is not None else "",
                               refresh=bool(args.get("refresh")))
            out = _compact(setting, str(args.get("provider") or "") if action == "list" else "")
            if action == "status":
                out.pop("providers", None)
            out["ok"] = True
            return _dumps(out)
        if _session("HERMES_SESSION_CHAT_TYPE") != "dm":
            raise Refused("forbidden", "the model is changed only in your direct chat with the person; tell them to "
                                       "ask there or use Relay › Настройки › Агент › Модель агента")
        if action == "reset":
            result = set_chat(cfg, home, runner, entry, None, "")
        elif action == "set":
            model = str(args.get("model") or "").strip()
            provider = str(args.get("provider") or "").strip()
            if not model:
                raise Refused("bad_args", "set needs model (and provider) from list")
            if str(args.get("scope") or "chat") == "default":
                result = set_default(cfg, home, model, provider)
            else:
                result = set_chat(cfg, home, runner, entry, model, provider)
        else:
            raise Refused("bad_args", "action is status, list, set or reset")
        result["guidance"] = ("Switched. Your next reply runs on the new model; this one still runs on the old. Say "
                              "which model and provider in one line, and that they can undo it (ask you, or Relay › "
                              "Настройки › Агент › Модель агента).")
        return _dumps(result)
    except Refused as e:
        return _dumps({"ok": False, "error": e.error, "detail": e.detail})
    except Exception as e:  # a tool never raises into the agent loop
        logger.warning("relay_browser: relay_agent_model failed: %s", e, exc_info=True)
        return _dumps({"ok": False, "error": "failed", "detail": _clean(e, 300)})


# MARK: the turn's note when the model changed

SEEN_FILE = "agent_models_seen.json"
SEEN_KEEP = 500
_seen_lock = threading.Lock()


def _seen_path(home: Path) -> Path:
    return home / "relay_browser" / SEEN_FILE


def on_llm_call(session_id: str = "", model: str = "", platform: str = "", **_kw):
    """``pre_llm_call``: when a session runs on another model than at its previous turn (a «По умолчанию» pick in
    Relay changes every chat without the note Hermes gives a /model switch), one line says so, so the agent does not
    name its old model from the conversation's history. Nothing on a session's first turn here, nor when unchanged."""
    try:
        if not session_id or not model or (platform or _session("HERMES_SESSION_PLATFORM")) != "mattermost":
            return None
        path = _seen_path(hermes.home())
        with _seen_lock:
            try:
                seen = json.loads(path.read_text())
                seen = seen if isinstance(seen, dict) else {}
            except (OSError, ValueError):
                seen = {}
            before = seen.pop(session_id, None)
            seen[session_id] = model
            while len(seen) > SEEN_KEEP:
                seen.pop(next(iter(seen)))
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps(seen))
            os.replace(tmp, path)
        if before is None or before == model:
            return None
        return {"context": f"[Relay] Your model changed since your previous reply: you now run on {model} (it was "
                           f"{before}). If asked which model you are, say this one (relay_agent_model status has the "
                           "provider); earlier messages in this chat name the old one."}
    except Exception as e:  # a hook never stops a turn
        logger.debug("relay_browser: agent model note failed: %s", e)
        return None


def register(ctx) -> None:
    ctx.register_tool(name="relay_agent_model", toolset=TOOLSET, schema=SCHEMA, handler=relay_agent_model, emoji="🧠")
    ctx.register_hook("pre_llm_call", on_llm_call)
