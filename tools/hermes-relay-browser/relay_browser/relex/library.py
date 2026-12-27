"""The helper library (library.json, copied from infra/relay-browser/relevance/library.json; a test checks the copy)."""

from __future__ import annotations

import json
from pathlib import Path

_PATH = Path(__file__).resolve().parent / "library.json"
LIBRARY: dict = json.loads(_PATH.read_text(encoding="utf-8"))

FUNCS: dict = LIBRARY["functions"]
NAMES: dict = LIBRARY["names"]
OPERATORS: dict = LIBRARY["operators"]
LIMITS: dict = LIBRARY["limits"]
WEEKDAYS: list = LIBRARY["weekdays"]
DAYPARTS: list = [d["name"] for d in LIBRARY["dayparts"]]
TASK_STATES: list = LIBRARY["task_states"]
BUILTIN_EVENTS: list = LIBRARY["builtin_events"]
IR_VERSION: int = LIBRARY["ir"]
VARS: list = list(NAMES)

EVENT_ARG = {name for name, f in FUNCS.items() if f.get("args")[:1] == ["event"]}
TRACK_ARG = {name for name, f in FUNCS.items() if f.get("args")[:1] == ["track"]}
TASK_ARG = {name for name, f in FUNCS.items() if f.get("args")[:1] == ["task"]}
DATAKEY_ARG = {name for name, f in FUNCS.items() if f.get("args")[:1] == ["datakey"]}
REASON_ONLY = {name for name, f in FUNCS.items() if f.get("reason_only")}


def signature(name: str) -> str:
    f = FUNCS.get(name)
    if not f:
        return name + "()"
    return "%s: %s" % (f.get("example") or name + "()", f.get("doc", ""))
