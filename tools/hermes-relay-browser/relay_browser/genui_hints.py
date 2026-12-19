"""The GenUI layer of every Relay turn (docs/relay-inline-widgets.md, "GenUI integration"):

- ``guide()``: the always-on decision guide (turn type → presentation, the key rules, how to call the card tool, the
  screen offer), generated from genui-principles into ``genui_guide.json`` by ``genui/sync_genui.py``;
  relay_client.py puts it beside every turn of a person who uses Relay.
- ``transform_tool_result``: the moment-of-need hint. The turn type often shows only after a tool ran (a change was
  made → act-done; a tool failed → failure; records came back → data-lookup), so the plugin adds one short line to
  that tool's result naming the card and its fields: a receipt after a change, an error card after a failure, a list
  for records. At most once per kind per turn, only on a Relay person's turn (never a subagent's, a cron run's or
  another platform's), and the result itself is never changed (a JSON result gets one extra key, ``relay_genui``).
"""

from __future__ import annotations

import json
import logging
from pathlib import Path

logger = logging.getLogger(__name__)

_GUIDE: dict | None = None


def guide_data() -> dict:
    global _GUIDE
    if _GUIDE is None:
        try:
            _GUIDE = json.loads((Path(__file__).with_name("genui_guide.json")).read_text(encoding="utf-8"))
        except Exception as e:  # a missing guide must never stop a turn
            logger.warning("relay_browser: genui_guide.json unreadable: %s", e)
            _GUIDE = {"text": "", "oracle_version": "?"}
    return _GUIDE


def guide() -> str:
    return guide_data().get("text") or ""


# MARK: moment-of-need hints

STATE_TOOLS = {  # tool -> the args.action values that change something (None: any call)
    "cronjob_manage": {"create", "update", "remove", "delete", "pause", "resume"},
    "relay_settings_set": None, "relay_hub_post": None, "relay_hub_update": None, "relay_hub_remove": None,
    "relay_home_widget_post": None, "relay_home_widget_update": None, "relay_home_widget_remove": None,
    "relay_app_push": None, "relay_app_update": None, "relay_app_rollback": None, "relay_apps_layout": {"set", "apply"},
}
LIST_TOOLS = {"relay_app_list": None, "relay_hub_list": None, "relay_home_widget_list": None,
              "cronjob_manage": {"list"}, "relay_settings_list": None}
# Failures the person must hear about. Not failures: the page is with the person, a hand-over is pending.
NOT_FAILURES = {"person_in_control", "taken_over", "waiting_for_person", "needs_person", "handover_pending",
                "already_offered", "declined_before", "already_on_screen"}
SKIP_TOOLS = {"relay_widget_template", "relay_widget_templates", "relay_widget_post", "relay_widget_update",
              "relay_widget_state", "relay_widget_snapshot", "relay_app_snapshot", "relay_topic_title",
              "relay_task_update", "relay_relevance", "relay_app_log", "relay_app_browse_debug"}

HINTS = {
    "receipt": ("You changed something for the person. When their request is done (not after every step), answer "
                "with a receipt card: relay_widget_template intent act-done, data {title: what was done in the past "
                "tense, value?: the key value, rows: [{label, value}] with the values from this result, time?, ref?, "
                "actions: [{id: 'edit', label: 'Изменить'}, {id: 'undo', label: 'Отменить'}] whenever it can be "
                "changed or undone (a reminder, a setting, a tile)}; leave the caption out (the card makes it); then "
                "at most one short line with what the card does not say. A bare «Готово» or a text-only summary is "
                "not a receipt (ACT-1)."),
    "error": ("This failed. If you cannot fix it now, tell the person plainly with an error card: relay_widget_template "
              "intent failure, data {title: what did not work, not_done: what did NOT happen, reason: why in plain "
              "words, next: what they or you can do}; status unknown (and no retry button) when the outcome is "
              "unknown. Never present it as success (FAIL-1)."),
    "status": ("If the person asked whether this is running or where it is now, answer with a status card: "
               "relay_widget_template intent process-status, data {title: the thing, state: its state now, tone, "
               "rows: [{label: 'Следующее', value}], stages?, updated?}; leave the caption out."),
    "list": ("If you show these records to the person, use a list card, not a text list: relay_widget_template intent "
             "data-lookup, data {title, items: [{title, subtitle?, value?, status?: {text, tone}}] (the 8 that matter), "
             "more?: how many were left out, total?: {label, value}}, caption: the answer in one sentence (how many, "
             "what stands out). One list, not several posts."),
}


def _relay_turn() -> bool:
    """A turn of a person who uses Relay (the same rule as the always-on guide), not a subagent's."""
    try:
        from . import relay_client, _session
        if _session("HERMES_SESSION_PLATFORM") == "subagent":
            return False
        person = relay_client._person_of_turn("")
        return bool(person) and relay_client.uses_relay(person)
    except Exception:
        return False


def _parse(result):
    if not isinstance(result, str):
        return None
    try:
        value = json.loads(result)
    except (TypeError, ValueError):
        return None
    return value if isinstance(value, dict) else None


def _failed(parsed: dict) -> bool:
    if parsed.get("ok") is False or parsed.get("success") is False:
        return str(parsed.get("error") or "") not in NOT_FAILURES
    err = parsed.get("error")
    return bool(err) and isinstance(err, str) and err not in NOT_FAILURES and parsed.get("ok") is not True


def _succeeded(parsed: dict) -> bool:
    return (parsed.get("ok") is True or parsed.get("success") is True) and not parsed.get("error")


def kind_of(tool_name: str, args: dict, parsed: dict | None) -> str | None:
    if parsed is None or tool_name in SKIP_TOOLS:
        return None
    action = str((args or {}).get("action") or "").lower()
    user_facing = tool_name.startswith(("relay_", "client_browser_")) or tool_name in STATE_TOOLS
    if user_facing and _failed(parsed):
        return "error"
    if tool_name in STATE_TOOLS and _succeeded(parsed):
        actions = STATE_TOOLS[tool_name]
        if actions is None or action in actions:
            return "receipt"
    if tool_name == "cronjob_manage" and action == "list" and (args or {}).get("job_id") and _succeeded(parsed):
        return "status"
    if tool_name in LIST_TOOLS and _succeeded(parsed):
        actions = LIST_TOOLS[tool_name]
        if actions is None or action in actions:
            return "list"
    return None


_given: dict[tuple, float] = {}


def on_tool_result(tool_name: str = "", args=None, result=None, turn_id: str = "", session_id: str = "", **_kw):
    """``transform_tool_result``: the result with one ``relay_genui`` hint, or None (unchanged)."""
    try:
        parsed = _parse(result)
        kind = kind_of(tool_name, args if isinstance(args, dict) else {}, parsed)
        if kind is None or not _relay_turn():
            return None
        key = (session_id, turn_id or "", kind)
        if key in _given:
            return None
        import time
        now = time.time()
        for k in [k for k, at in _given.items() if now - at > 3600]:
            _given.pop(k, None)
        _given[key] = now
        parsed["relay_genui"] = HINTS[kind]
        return json.dumps(parsed, ensure_ascii=False)
    except Exception as e:  # a hint must never break a tool result
        logger.info("relay_browser: genui hint failed: %s", e)
        return None


def register(ctx) -> None:
    ctx.register_hook("transform_tool_result", on_tool_result)
