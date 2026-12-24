"""Inline widget templates (docs/relay-inline-widgets.md): common shapes for explaining things visually in the chat,
filled with data, so the bot writes no widget code for them (Telegram's show_table / show_review idea, loom-study §3).

Tools (toolset ``relay_widgets``, plugin 0.21.0):

- ``relay_widget_template(name, data, caption, preview?, post_id?, root_id?, thread?, snapshot?)``: validates
  ``data`` against the template's schema and the bubble's limits (600 px of height, 32 KB, 1024 bytes of live state;
  errors name the path and the fix, with the schema and an example), renders the widget (widget_template_html.py) and
  posts it with relay_widget_post (the snapshot picture comes back as with any widget). ``preview: true`` posts
  nothing: it renders on this Mac (light and dark) and returns the picture. ``post_id`` changes a posted live
  template (progress, choice) in place, or closes the action buttons of any other.
- ``relay_widget_templates(name?)``: the catalogue, or one template's schema, example data and notes.

Taps reach the bot as usual (agent_bridge.py), but a template's own taps are kept by ``answer_tap`` without a model:
a poll's vote is counted, a choice or an action button is marked chosen before the tap comes into the chat.

Every result carries ``text_fallback``: the same content as plain text (what to say in a text-only surface).
"""

from __future__ import annotations

import base64
import copy
import difflib
import hashlib
import io
import json
import threading
import math
import re
import time
from pathlib import Path

from . import _schema
from . import links
from . import safe_fetch
from . import widget_template_html as H
from . import widget_accordion as accordion

TOOLSET = "relay_widgets"
MAX_HTML_BYTES = 32 * 1024
MAX_STATE_BYTES = 1024
MAX_HEIGHT_PX = 600
IMAGE_MAX_WIDTH = 640
CARDS_IMAGE_MAX_WIDTH = 200
MIN_IMAGE_BYTES = 1536

# MARK: schema helpers (a small subset of JSON Schema, validated here: no dependency)


def S(max_len=80, **kw):
    return dict({"type": "string", "maxLength": max_len}, **kw)


def NUM(**kw):
    return dict({"type": "number"}, **kw)


def INT(lo=None, hi=None, **kw):
    out = {"type": "integer"}
    if lo is not None:
        out["minimum"] = lo
    if hi is not None:
        out["maximum"] = hi
    return dict(out, **kw)


def ENUM(values, **kw):
    return dict({"type": "string", "enum": list(values)}, **kw)


def ARR(items, lo=0, hi=None, **kw):
    out = {"type": "array", "items": items, "minItems": lo}
    if hi is not None:
        out["maxItems"] = hi
    return dict(out, **kw)


def OBJ(props, required=(), **kw):
    return dict({"type": "object", "properties": props, "required": list(required), "additionalProperties": False}, **kw)


def ANY(*options, **kw):
    return dict({"anyOf": list(options)}, **kw)


BOOL = {"type": "boolean"}
NULL = {"type": "null"}
VALUE = ANY(S(60), NUM(), BOOL, NULL, description="text, a number or true/false")
TITLE = S(80, description="the heading on the widget")
NOTE = S(200, description="a short line under it (a source, a caveat)")
NOTE_TONE = ENUM(["warn"], description="warn: the note is a warning (marked !)")
LANG = ENUM(["en", "ru"], description="the language of the template's own words (Before/After, Done...); default: "
                                      "the language most of the data's text is in")
ID = S(12, description="a short id: letters, digits, - or _")
ACTIONS = ARR(OBJ({"id": ID, "label": S(24), "after": S(40, description="shown instead of the buttons once this one "
                                                                         "is tapped (default: ✓ and its label)")},
                  ["id", "label"]), 0, 2,
              description="up to 2 buttons under the widget (the first is the main one): a tap comes to you in this "
                          "chat as act:<id> and the buttons show what was tapped")
IMAGE = S(4_000_000, description="an image: a data: URI (PNG/JPEG/GIF/WebP), an https URL of a public site (fetched now), or a file "
                                 "path relative to $HERMES_HOME/relay_widgets/; shrunk to fit the widget")
def _req(schema: dict) -> dict:
    return dict(schema, _required=True)
CARD = OBJ({"title": _req(S(60)), "subtitle": S(80), "detail": S(120, description="a short line under the subtitle"),
            "image": IMAGE, "value": VALUE, "unit": S(8, description="a unit for value, e.g. ₽ or a year"),
            "badge": S(24, description="a short tag, e.g. 'Best value' or '-15%'"), "tone": ENUM(["ok", "warn", "bad", "neutral"]),
            "url": S(256, description="https link opened when the card is tapped (a route, the item's page)"),
            "open": ENUM(list(links.OPEN_MODES), description=links.OPEN_DESCRIPTION),
            "action": OBJ({"id": ID, "label": S(16)}, ["id", "label"],
                          description="a small button on the card: the tap comes to you as row:<id>")}, ["title"])
CARD_LAYOUT = ENUM(["list", "grid", "carousel"], description="list (default): thumbnail left, facts right; grid: two "
                                                       "columns of cards with the photo on top; carousel: large cards "
                                                       "swiped sideways with prev/next arrows and dots, for a sequence")
CALC_INPUT = OBJ({"id": ID, "label": S(40), "value": NUM(), "min": NUM(), "max": NUM(),
                  "step": NUM(description="drag step (default: 1/100 of the range)"), "unit": S(8),
                  "format": ENUM(["number", "int"], description="how the value is shown; default number (2 decimals "
                                                                 "at most)")}, ["id", "label", "value", "min", "max"])
CALC_TOGGLE = OBJ({"id": ID, "label": _req(S(50)), "value": BOOL}, ["id", "label"])
CALC_OUTPUT = OBJ({"label": _req(S(40)), "expr": _req(S(300, description="arithmetic in the inputs, toggles and let "
                                                                      "names: + - * / % ^ ( ) ? :, comparisons, and "
                                                                      "min max abs round floor ceil pow sqrt log exp")),
                   "unit": S(8, description="e.g. ₽, %, ms"), "format": ENUM(["number", "int"]),
                   "tone": ENUM(["ok", "bad", "accent"], description="colour for the number (ok/good, bad or accent)"),
                   "signed": dict(BOOL, description="show + for a positive value")}, ["label", "expr"])
CALC_SERIES = OBJ({"label": S(40), "expr": _req(S(300, description="line: the y value at the sample n (n = 0..the x "
                                                                     "input's value); bar: the value of the i-th bar")),
                   "area": dict(BOOL, description="fill under the line")}, ["expr"])
CALC_CHART = OBJ({"kind": ENUM(["line", "bar"], description="default line"), "x": S(12, description="line: the id of "
                                                                                                "the numeric input whose value sets the x range (n = 0..value)"),
                  "labels": ARR(S(16), 1, 8, description="bar: the categories"),
                  "series": _req(ARR(CALC_SERIES, 1, 2)), "unit": S(8), "format": ENUM(["number", "int"])},
                 ["series"])
MARK = ENUM(["added", "removed", "changed", "highlight"],
            description="what happened to it (default: found by comparing before and after)")
BLOCK = OBJ({"label": S(24), "w": NUM(minimum=0.2, maximum=6, description="relative width in its row (default 1)"),
             "h": INT(14, 120, description="height in px (default: one line)"), "mark": MARK,
             "note": S(60, description="annotated: a numbered callout for this block"),
             "detail": S(100)}, ["label"])
ROWS = ARR(ARR(BLOCK, 1, 4), 1, 8, description="a wireframe: rows top to bottom, each a list of 1-4 blocks")
TONE = ENUM(["ok", "warn", "bad", "neutral"])
COMMON = {"title": TITLE, "note": NOTE, "note_tone": NOTE_TONE, "lang": LANG}

_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,12}$")


def _type_ok(value, t: str) -> bool:
    if t == "string":
        return isinstance(value, str)
    if t == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if t == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if t == "boolean":
        return isinstance(value, bool)
    if t == "array":
        return isinstance(value, list)
    if t == "object":
        return isinstance(value, dict)
    if t == "null":
        return value is None
    return False


def validate(schema: dict, value, path: str = "data") -> list[str]:
    """Problems of ``value`` against ``schema``, each "path: what is wrong (and how to fix it)"."""
    if "anyOf" in schema:
        if isinstance(value, float) and not math.isfinite(value):
            return [f"{path}: must be a finite number"]
        for option in schema["anyOf"]:
            if not validate(option, value, path):
                return []
        # One branch has the value's type: its own errors say what is wrong (a string too long, not "expected
        # string, got str").
        typed = [o for o in schema["anyOf"] if o.get("type") and _type_ok(value, o["type"])]
        if len(typed) == 1:
            return validate(typed[0], value, path)
        kinds = " or ".join(sorted({o.get("type", "?") for o in schema["anyOf"]}))
        objects = [o for o in schema["anyOf"] if o.get("type") == "object"]
        if isinstance(value, dict) and len(objects) == 1:
            return validate(objects[0], value, path)
        return [f"{path}: expected {kinds}, got {type(value).__name__}"]
    t = schema.get("type")
    if t and not _type_ok(value, t):
        got = "null" if value is None else type(value).__name__
        return [f"{path}: expected {t}, got {got}"]
    errors: list[str] = []
    if t == "string":
        if "enum" in schema and value not in schema["enum"]:
            errors.append(f"{path}: {value!r} is not one of {', '.join(schema['enum'])}")
        if len(value) > schema.get("maxLength", 10 ** 9):
            errors.append(f"{path}: {len(value)} characters, at most {schema['maxLength']} (shorten it: a chat "
                          f"bubble is about 320 px wide; put the rest in a detail or note)")
        if schema.get("minLength") and not value.strip():
            errors.append(f"{path}: must not be empty")
    elif t in ("number", "integer"):
        if not math.isfinite(value):
            return [f"{path}: must be a finite number"]
        if "minimum" in schema and value < schema["minimum"]:
            errors.append(f"{path}: {value} is below {schema['minimum']}")
        if "maximum" in schema and value > schema["maximum"]:
            errors.append(f"{path}: {value} is above {schema['maximum']}")
    elif t == "array":
        if len(value) < schema.get("minItems", 0):
            errors.append(f"{path}: needs at least {schema['minItems']} item(s), got {len(value)}")
        if "maxItems" in schema and len(value) > schema["maxItems"]:
            errors.append(f"{path}: at most {schema['maxItems']} items, got {len(value)} (a phone shows few at once: "
                          f"keep the ones that matter, or split into two widgets)")
        for i, item in enumerate(value):
            errors += validate(schema["items"], item, f"{path}[{i}]")
            if len(errors) > 12:
                break
    elif t == "object" and "properties" in schema:
        props = schema["properties"]
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}.{key}: required")
        if schema.get("additionalProperties") is False:
            for key in value:
                if key not in props:
                    near = difflib.get_close_matches(key, list(props), n=1)
                    hint = f" (did you mean {near[0]}?)" if near else f" (allowed: {', '.join(props)})"
                    errors.append(f"{path}.{key}: unknown field{hint}")
        for key, sub in props.items():
            if key in value:
                errors += validate(sub, value[key], f"{path}.{key}")
    return errors


def compact_schema(schema: dict) -> object:
    """A short, readable form of a schema for the model: {field: "string<=80", ...}, required fields marked !."""
    if "anyOf" in schema:
        return " | ".join(str(compact_schema(o)) for o in schema["anyOf"])
    t = schema.get("type")
    if t == "object" and "properties" not in schema:
        return "object"
    if t == "object":
        req = set(schema.get("required", []))
        return {(k + "!" if k in req else k): compact_schema(v) for k, v in schema["properties"].items()}
    if t == "array":
        return [compact_schema(schema["items"]), f"{schema.get('minItems', 0)}-{schema.get('maxItems', 'n')} items"]
    if t == "string" and "enum" in schema:
        return "|".join(schema["enum"])
    if t == "string":
        return f"string<={schema.get('maxLength')}" if schema.get("maxLength", 0) < 100000 else "string"
    if t in ("number", "integer"):
        lo, hi = schema.get("minimum"), schema.get("maximum")
        return t + (f" {lo}..{hi}" if lo is not None or hi is not None else "")
    return t or "any"


# MARK: height (the bubble clips at 600 px): a conservative estimate per template at a 320 px bubble


def _code_lines(text, chars_per_line: int) -> int:
    """Lines a pre-wrap code line takes: it breaks at spaces first, long tokens anywhere."""
    text = str(text or "")
    lead = len(text) - len(text.lstrip(" "))
    return len(H.wrap_words("x" * lead + text.lstrip(" "), chars_per_line, fill=False))  # the indent is no-break spaces


def _lines(text, chars_per_line: int) -> int:
    text = str(text or "")
    return max(1, -(-len(text) // max(chars_per_line, 1)))


def _chrome(data) -> int:
    h = 22  # body padding
    if data.get("title"):
        h += 21 * _lines(data["title"], 30) + 6
    if data.get("subtitle"):
        h += 18 * _lines(data["subtitle"], 42) + 6
    if data.get("note"):
        h += 8 + 18 * _lines(data["note"], 40)
    if data.get("actions"):
        h += 54
    return h


def _wf_height(rows, inner_width: float) -> int:
    """A wireframe: each row as tall as its tallest block (its own h, or its label wrapped in its share of the row)."""
    out = 12
    for row in rows:
        total = sum(float(b.get("w") or 1) for b in row)
        tallest = 0
        for b in row:
            width = max(inner_width * float(b.get("w") or 1) / total - 10, 20)
            label = 12 + 14 * _lines(b.get("label"), int(width / 6.3)) + 3
            tallest = max(tallest, label, int(b.get("h") or 0) + 15)
        out += tallest + 4
    return out


def _legend_height(items) -> int:
    return 8 + sum(6 + 19 * _lines(label, 30) + (17 * _lines(detail, 34) if detail else 0) for label, detail in items)


def estimate_height(name: str, data: dict) -> int:
    """A conservative height in CSS px at a 320 px bubble (the narrowest common one), for the 600 px gate."""
    tpl = TEMPLATES.get(name)
    if tpl is not None and tpl.estimate is not None:
        return tpl.estimate(data)
    h = _chrome(data)
    if name == "before_after":
        before, after = H.ba_panes(data)
        stacked = H.ba_stacked(before, after)
        width = 296 if stacked else 143

        def pane(p):
            out = 22 + (19 * _lines(p.get("text"), int(width / 7.4)) if p.get("text") else 0)
            out += sum(6 + 19 * _lines(i.get("text"), int((width - 15) / 7.6)) for i in p.get("items") or [])
            if p.get("rows"):
                out += _wf_height(p["rows"], width - 13)
            if p.get("image"):
                size = p.get("_size") or (4, 3)
                out += int(width * size[1] / max(size[0], 1)) + 2
            return out
        hb, ha = pane(before), pane(after)
        h += (hb + ha + 24) if stacked else max(hb, ha)
        h += 26
    elif name == "diff":
        if "changes" in data:
            h += sum(16 + 17 * _lines(c["key"], 40) + 21 * _lines(f"{c.get('before')} → {c.get('after')} xxxxxxxxx", 34)
                     for c in data["changes"])
        elif "files" in data:
            h += 26 + sum(12 + 18 * _lines(f.get("path", "") + (" → " + f["from"] if f.get("from") else ""), 24)
                          for f in data["files"])
        else:
            h += 32 + sum(18 * _code_lines(x["text"], 34) for x in H.collapse_context(H.diff_lines(data)))
    elif name == "steps":
        h += sum(14 + 20 * _lines(s["title"], 24 if s.get("time") else 30)
                 + (2 + 18 * _lines(s.get("detail"), 36) if s.get("detail") else 0) for s in data["steps"])
    elif name == "details":
        if data.get("value") is not None:
            h += 36 * _lines(H.fmt_num(data["value"], data.get("unit") or ""), 14 if data.get("trend") else 18)
            h += 18 if data.get("value_label") else 0
            h += 20 if data.get("delta") else 0
            h = max(h, _chrome(data) + 56) if data.get("trend") else h
        h += 32 if data.get("status") else 0
        h += sum(16 + 19 * max(_lines(r["label"], 16), _lines(H.fmt_num(r["value"]), 18)) for r in data.get("rows") or [])
        h += 4 + (54 if data.get("link") else 0)
    elif name == "table":
        ncol = len(data["columns"])
        per = max(6, 36 // ncol)
        h += 26 + sum(14 + 19 * max(_lines(H.fmt_num(c), per) for c in row)
                      for row in data["rows"] + ([data["total"]] if data.get("total") else []))
    elif name == "chart":
        if data.get("kind") == "line":
            h += 194 + (22 if len(data["series"]) > 1 else 0)  # 150 px of SVG at up to 1.25x
        else:
            notes = data.get("notes") or []
            for i, label in enumerate(data["labels"]):
                h += 9 + 3 + 19 * _lines(label, 24) + 8 + (7 if len(data["series"]) > 1 else 0)
                h += 16 * _lines(notes[i], 40) + 2 if i < len(notes) and notes[i] else 0
            h += 22 if len(data["series"]) > 1 else 0
            h += 26 if data.get("target") is not None and not data.get("note") else 0
    elif name == "flow":
        h += sum(16 + 21 * _lines(n["label"], 28) + (18 * _lines(n.get("detail"), 36) if n.get("detail") else 0)
                 + (8 + 16 * _lines(n.get("via"), 30) if i else 0) + (20 if i else 0) for i, n in enumerate(data["nodes"]))
    elif name == "sequence":
        # The SVG scales with the bubble up to SEQ_MAX_PX wide.
        h += int(H.seq_layout(data)[3] * (H.SEQ_MAX_PX / H.SEQ_W)) + 6
    elif name == "annotated":
        if data.get("image"):
            size = data.get("_size") or (4, 3)
            h += int(296 * size[1] / max(size[0], 1)) + 2
            h += _legend_height([(c["label"], c.get("detail")) for c in data.get("callouts") or []])
        else:
            h += _wf_height(data["rows"], 286)
            h += _legend_height([(b["note"], b.get("detail")) for r in data["rows"] for b in r if b.get("note")])
    elif name == "code":
        h += (22 if data.get("file") else 0) + 10 + sum(18 * _code_lines(x, 32) for x in H.code_lines(data))
    elif name == "cards":
        items = data.get("items") or []
        layout = data.get("layout")
        if layout == "carousel":
            tallest = 0
            for item in items:
                th = 12 + 17 * _lines(item["title"], 18)
                if item.get("subtitle"):
                    th += 15 * _lines(item["subtitle"], 22)
                if item.get("detail"):
                    th += 15 * _lines(item["detail"], 22)
                if item.get("value") is not None:
                    th += 18
                tallest = max(tallest, th)
            h += (150 if any(item.get("image") for item in items) else 0) + tallest + 44
        elif layout == "grid":
            for start in range(0, len(items), 2):
                row = items[start:start + 2]
                tallest = 0
                for item in row:
                    ih = 88 if item.get("image") else 0
                    th = 12 + 17 * _lines(item["title"], 16)
                    if item.get("subtitle"):
                        th += 15 * _lines(item["subtitle"], 20)
                    if item.get("detail"):
                        th += 15 * _lines(item["detail"], 20)
                    if item.get("value") is not None:
                        th += 18
                    tallest = max(tallest, th)
                h += ih + tallest + 8
        else:
            for item in items:
                th = 12 + 19 * _lines(item["title"], 20)
                if item.get("subtitle"):
                    th += 17 * _lines(item["subtitle"], 30)
                if item.get("detail"):
                    th += 17 * _lines(item["detail"], 30)
                if item.get("value") is not None:
                    th += 20
                h += max(56 if item.get("image") else 0, th) + 10
    elif name == "calculator":
        h += 4
        h += 56 + (42 if len(data.get("outputs") or []) > 1 else 0)
        if data.get("chart"):
            h += 138
        # measured against Mac renders (rc-4): a slider row is ~54 px with its label and value
        h += 54 * len(data.get("inputs") or []) + 36 * len(data.get("toggles") or []) + 46
    elif name == "progress":
        h += 8 + 21 * _lines(data["title"], 22) + 40 + (20 * _lines(data.get("current"), 36) if data.get("current") else 0)
        h += 22 * len(data.get("items") or []) + 24
    elif name == "choice":
        h += 22 * _lines(data["question"], 30) + 8
        h += sum(6 + max(44, 20 + 20 * _lines(o["label"], 30) + (17 * _lines(o.get("detail"), 36) if o.get("detail") else 0)
                         + (17 if data.get("recommended") is not None and data.get("recommended") == o.get("id") else 0))
                 for o in data["options"]) + 28
    return h


# MARK: the templates

class Template:
    def __init__(self, name, summary, use, avoid, fields, example, render, text, live=False, check=None,
                 actions=True, hint=""):
        self.name, self.summary, self.use, self.avoid = name, summary, use, avoid
        props = dict(fields)
        for key, sub in COMMON.items():
            props.setdefault(key, sub)
        if actions:
            props["actions"] = ACTIONS
        required = [k for k, v in fields.items() if isinstance(v, dict) and v.pop("_required", False)]
        self.schema = OBJ(props, required)
        self.example, self.render, self.text = example, render, text
        self.live, self.check, self.hint = live, check, hint
        self.estimate = None  # a height function of its own (widget_genui.py)
        self.default_caption = None  # (data, words) -> caption, for cards whose caption may be left out


def REQ(schema: dict) -> dict:
    return dict(schema, _required=True)


def _check_ids(items, path) -> list[str]:
    errors = []
    ids = [x.get("id") for x in items if x.get("id") is not None]
    for i, x in enumerate(items):
        if x.get("id") is not None and not _ID_RE.match(str(x["id"])):
            errors.append(f"{path}[{i}].id: letters, digits, - or _ only (up to 12)")
    if len(set(ids)) != len(ids):
        errors.append(f"{path}: ids must be unique")
    return errors


def _check_link(link, path) -> list[str]:
    """A card's link button: an https URL that fits the widget runtime with its open marker (links.widget_link)."""
    if not link:
        return []
    _, problem = links.widget_link(link.get("url") or "", link.get("open"))
    return [f"{path}.url: {problem}"] if problem else []


def _check_common(data) -> list[str]:
    return _check_ids(data.get("actions") or [], "data.actions")


# MARK: calculator expressions (validated here, run in the widget's QuickJS; no eval on the server)

_EXPR_TOKEN = re.compile(r"\s*(?:(\d+(?:\.\d+)?)|([A-Za-z_][A-Za-z0-9_]*)|(>=|<=|==|!=|&&|\|\||[+\-*/%^()?:,<>!]))")
_CALC_FUNCS = {
    "min": lambda *a: min(a), "max": lambda *a: max(a), "abs": abs,
    "round": lambda x, n=0: (math.floor(x * 10 ** int(n) + 0.5) / 10 ** int(n)) if x >= 0
    else -(math.floor(-x * 10 ** int(n) + 0.5) / 10 ** int(n)),
    "floor": math.floor, "ceil": math.ceil, "pow": lambda a, b: math.pow(a, b) if a >= 0 or float(b).is_integer() else
    float("nan"), "sqrt": lambda a: math.sqrt(a) if a >= 0 else float("nan"),
    "log": lambda a: math.log(a) if a > 0 else float("nan"), "exp": math.exp,
}
_CALC_RESERVED = frozenset({
    "n", "i", "true", "false", "null", "undefined", "NaN", "Infinity", "Math", "Number", "String", "TW", "window",
    "document", "function", "return", "var", "let", "const", "if", "else", "for", "while", "new", "this", "typeof",
    "in", "of", "class", "switch", "case", "break", "continue", "do", "try", "catch", "throw", "with", "yield",
    "await", "async",
})
_CALC_ID = re.compile(r"^[A-Za-z_][A-Za-z0-9_]{0,11}$")


def _expr_tokens(expr) -> list[tuple[str, str]]:
    text = str(expr or "")
    out, pos = [], 0
    while pos < len(text):
        m = _EXPR_TOKEN.match(text, pos)
        if not m:
            raise ValueError(f"unexpected character {text[pos:pos + 8]!r}")
        if m.group(1):
            out.append(("num", m.group(1)))
        elif m.group(2):
            out.append(("name", m.group(2)))
        else:
            out.append(("op", m.group(3)))
        pos = m.end()
    if not out:
        raise ValueError("expression is empty")
    return out


class _ExprParser:
    def __init__(self, expr, names):
        self.tokens, self.pos, self.names = _expr_tokens(expr), 0, dict(names)

    def peek(self):
        return self.tokens[self.pos] if self.pos < len(self.tokens) else (None, None)

    def take(self, op=None):
        tok = self.peek()
        if op is not None and tok != ("op", op):
            raise ValueError(f"expected {op!r} at token {self.pos + 1}")
        self.pos += 1
        return tok

    def parse(self):
        v = self.ternary()
        if self.pos < len(self.tokens):
            raise ValueError(f"unexpected {self.peek()[1]!r} at token {self.pos + 1}")
        return v

    def ternary(self):
        cond = self.or_()
        if self.peek() == ("op", "?"):
            self.take("?")
            a = self.ternary()
            self.take(":")
            b = self.ternary()
            return a if cond else b
        return cond

    def or_(self):
        v = self.and_()
        while self.peek() == ("op", "||"):
            self.take()
            r = self.and_()
            v = bool(v) or bool(r)
        return v

    def and_(self):
        v = self.cmp()
        while self.peek() == ("op", "&&"):
            self.take()
            r = self.cmp()
            v = bool(v) and bool(r)
        return v

    def cmp(self):
        v = self.add()
        if self.peek()[0] == "op" and self.peek()[1] in (">", ">=", "<", "<=", "==", "!="):
            op = self.take()[1]
            r = self.add()
            return {">": v > r, ">=": v >= r, "<": v < r, "<=": v <= r, "==": v == r, "!=": v != r}[op]
        return v

    def add(self):
        v = self.mul()
        while self.peek() in (("op", "+"), ("op", "-")):
            op = self.take()[1]
            r = self.mul()
            v = v + r if op == "+" else v - r
        return v

    def mul(self):
        v = self.unary()
        while self.peek() in (("op", "*"), ("op", "/"), ("op", "%")):
            op = self.take()[1]
            r = self.unary()
            if op == "/":
                v = v / r if r != 0 else float("nan")
            elif op == "%":
                v = math.fmod(v, r) if r != 0 else float("nan")
            else:
                v = v * r
        return v

    def unary(self):
        if self.peek() in (("op", "-"), ("op", "+"), ("op", "!")):
            op = self.take()[1]
            v = self.unary()
            return -v if op == "-" else v if op == "+" else (not v)
        return self.power()

    def power(self):
        v = self.primary()
        if self.peek() == ("op", "^"):
            self.take("^")
            e = self.unary()  # right-associative, and the exponent may be negative (2^-1)
            try:
                return math.pow(v, e)
            except (OverflowError, ValueError):
                return float("nan")
        return v

    def primary(self):
        kind, val = self.peek()
        if kind == "num":
            self.take()
            return float(val)  # floats only: an int power (9^9^9) would compute for ever
        if kind == "name":
            self.take()
            if self.peek() == ("op", "("):
                self.take("(")
                if val not in _CALC_FUNCS:
                    raise ValueError(f"unknown function {val!r} (allowed: {', '.join(sorted(_CALC_FUNCS))})")
                args = []
                if self.peek() != ("op", ")"):
                    args.append(self.ternary())
                    while self.peek() == ("op", ","):
                        self.take(",")
                        args.append(self.ternary())
                self.take(")")
                try:
                    return _CALC_FUNCS[val](*args)
                except Exception as e:
                    raise ValueError(f"{val}(): {e}")
            if val not in self.names:
                raise ValueError(f"unknown name {val!r} (use the inputs, toggles and let names)")
            return self.names[val]
        if kind == "op" and val == "(":
            self.take("(")
            v = self.ternary()
            self.take(")")
            return v
        raise ValueError(f"unexpected {val!r}" if val else "expression ended too early")


class _ExprJS(_ExprParser):
    """The same grammar, emitted as fully parenthesised JavaScript for the widget (``^`` becomes ``pow(a, b)``, so
    ``-x^2`` and ``2^-1`` mean what the server-side check computed)."""

    def ternary(self):
        cond = self.or_()
        if self.peek() == ("op", "?"):
            self.take("?")
            a = self.ternary()
            self.take(":")
            b = self.ternary()
            return f"({cond}?{a}:{b})"
        return cond

    def _chain(self, ops, sub):
        v = sub()
        while self.peek()[0] == "op" and self.peek()[1] in ops:
            op = self.take()[1]
            v = f"({v}{op}{sub()})"
        return v

    def or_(self):
        return self._chain(("||",), self.and_)

    def and_(self):
        return self._chain(("&&",), self.cmp)

    def cmp(self):
        v = self.add()
        if self.peek()[0] == "op" and self.peek()[1] in (">", ">=", "<", "<=", "==", "!="):
            op = self.take()[1]
            return f"({v}{op}{self.add()})"
        return v

    def add(self):
        return self._chain(("+", "-"), self.mul)

    def mul(self):
        return self._chain(("*", "/", "%"), self.unary)

    def unary(self):
        if self.peek() in (("op", "-"), ("op", "+"), ("op", "!")):
            op = self.take()[1]
            return f"({op}{self.unary()})"
        return self.power()

    def power(self):
        v = self.primary()
        if self.peek() == ("op", "^"):
            self.take("^")
            return f"pow({v},{self.unary()})"
        return v

    def primary(self):
        kind, val = self.peek()
        if kind == "num":
            self.take()
            return val
        if kind == "name":
            self.take()
            if self.peek() == ("op", "("):
                self.take("(")
                args = []
                if self.peek() != ("op", ")"):
                    args.append(self.ternary())
                    while self.peek() == ("op", ","):
                        self.take(",")
                        args.append(self.ternary())
                self.take(")")
                return f"{val}({','.join(args)})"
            return val
        if kind == "op" and val == "(":
            self.take("(")
            v = self.ternary()
            self.take(")")
            return f"({v})"
        raise ValueError(f"unexpected {val!r}" if val else "expression ended too early")


def expr_to_js(expr: str) -> str:
    """A checked calculator expression as JavaScript (the widget compiles it with the helpers as parameters)."""
    return _ExprJS(expr, {}).parse()


def _render_calculator(data, words):
    """The calculator's page with its expressions already in JavaScript (expr_to_js)."""
    d = copy.deepcopy(data)
    for o in d.get("outputs") or []:
        o["expr"] = expr_to_js(o["expr"])
    if isinstance(d.get("let"), dict):
        d["let"] = {k: expr_to_js(v) for k, v in d["let"].items()}
    for series in (d.get("chart") or {}).get("series") or []:
        series["expr"] = expr_to_js(series["expr"])
    return H.render_calculator(d, words)


def eval_expr(expr: str, env: dict | None = None):
    """Parse and evaluate a calculator expression; raises ValueError with the problem."""
    return _ExprParser(expr, dict(env or {})).parse()


def check_expr(expr: str, names: set[str]) -> str | None:
    """Validate the syntax and names of a calculator expression; returns an error text or None."""
    try:
        _ExprParser(expr, {n: 0 for n in names}).parse()
    except ValueError as e:
        return str(e)
    return None


def _check_cards(data):
    errors = []
    ids = []
    for i, item in enumerate(data["items"]):
        url = item.get("url")
        if url:
            _, problem = links.widget_link(url, item.get("open"))
            if problem:
                errors.append(f"data.items[{i}].url: {problem}")
        if item.get("action"):
            ids.append(item["action"].get("id"))
            if not _ID_RE.match(str(item["action"].get("id") or "")):
                errors.append(f"data.items[{i}].action.id: 1-12 letters, digits, - or _")
    if len(set(ids)) != len(ids):
        errors.append("data.items: each card's action.id must be unique (the tap says which card: row:<id>)")
    return errors


def _calc_names(data):
    return [x["id"] for x in data.get("inputs") or []] + [x["id"] for x in data.get("toggles") or []]


def _let_deps(expr, names):
    return {tok[1] for tok in _expr_tokens(expr) if tok[0] == "name" and tok[1] in names}


def _order_let(let: dict) -> dict:
    """Topological order of the let map, so names may be written in any order; raises ValueError on a cycle."""
    out, visiting, done = {}, set(), set()

    def visit(name):
        if name in done:
            return
        if name in visiting:
            raise ValueError(f"data.let: a cycle through {name!r} (a let expression cannot use itself)")
        visiting.add(name)
        for dep in sorted(_let_deps(let[name], set(let)) - {name}):
            visit(dep)
        visiting.discard(name)
        done.add(name)
        out[name] = let[name]
    for key in let:
        visit(key)
    return out


def _check_calculator(data):
    errors = []
    ids = []
    for i, x in enumerate(data["inputs"]):
        if not _CALC_ID.match(x["id"]) or x["id"] in _CALC_RESERVED:
            errors.append(f"data.inputs[{i}].id: {x['id']!r} must be a JS name: a letter or _, then letters/digits "
                          "(up to 12), not a reserved word (n and i are reserved for chart points)")
        if x["min"] >= x["max"]:
            errors.append(f"data.inputs[{i}]: min must be below max")
        if not x["min"] <= x["value"] <= x["max"]:
            errors.append(f"data.inputs[{i}].value: {x['value']} is outside {x['min']}..{x['max']}")
        if x.get("step") is not None and x["step"] <= 0:
            errors.append(f"data.inputs[{i}].step: must be above 0")
        ids.append(x["id"])
    for i, x in enumerate(data.get("toggles") or []):
        if not _CALC_ID.match(x["id"]) or x["id"] in _CALC_RESERVED:
            errors.append(f"data.toggles[{i}].id: {x['id']!r} must be a JS name: a letter or _, then letters/digits "
                          "(up to 12), not a reserved word")
        ids.append(x["id"])
    if len(set(ids)) != len(ids):
        errors.append("data: input and toggle ids must be unique")
    let = data.get("let") or {}
    if not isinstance(let, dict):
        errors.append("data.let: an object {name: expression}")
        let = {}
    let_names = list(let)
    for name in let_names:
        if not _CALC_ID.match(str(name)) or name in _CALC_RESERVED or name in ids or name in _CALC_FUNCS:
            errors.append(f"data.let.{name}: the name must be a fresh JS name (a letter or _, up to 12, not an input, "
                          "toggle or function name)")
        if not isinstance(let[name], str):
            errors.append(f"data.let.{name}: an expression string")
    if len(let_names) > 8:
        errors.append("data.let: at most 8 names")
    for name in let_names:
        if isinstance(let[name], str):
            problem = check_expr(let[name], set(ids) | set(let_names))
            if problem:
                errors.append(f"data.let.{name}: {problem}")
    names = set(ids) | set(let_names)
    for i, o in enumerate(data["outputs"]):
        problem = check_expr(o["expr"], names)
        if problem:
            errors.append(f"data.outputs[{i}].expr: {problem}")
    if len(let_names) <= 8 and not any("data.let" in e for e in errors):
        try:
            _order_let(let)
        except ValueError as e:
            errors.append(str(e))
    chart = data.get("chart")
    if chart:
        kind = chart.get("kind") or "line"
        if kind == "bar":
            if not chart.get("labels"):
                errors.append("data.chart.labels: required for a bar chart (its categories)")
            extra = {"i"}
        else:
            if chart.get("x") not in [x["id"] for x in data["inputs"]]:
                errors.append("data.chart.x: the id of a numeric input whose value sets the x range (n = 0..value)")
            extra = {"n"}
        for i, ser in enumerate(chart["series"]):
            problem = check_expr(ser["expr"], names | extra)
            if problem:
                errors.append(f"data.chart.series[{i}].expr: {problem}")
    return errors


def _check_pane_kinds(data):
    errors = []
    kinds = {}
    for key in ("before", "after"):
        pane = data.get(key) or {}
        found = [k for k in ("items", "rows", "image") if k in pane]
        if len(found) > 1:
            errors.append(f"data.{key}: give one of items, rows or image, not {' and '.join(found)}")
        if not found and not pane.get("text"):
            errors.append(f"data.{key}: give items (a list), rows (a wireframe), image or text")
        kinds[key] = found[0] if found else "text"
    if not errors and kinds["before"] != kinds["after"]:
        errors.append(f"data.before and data.after: show both sides the same way (before has {kinds['before']}, "
                      f"after has {kinds['after']})")
    return errors


def _check_diff(data):
    kinds = [k for k in ("patch", "lines", "changes", "files") if k in data]
    if len(kinds) != 1:
        return ["data: give exactly one of patch (unified diff text, e.g. git diff output), lines (['+added', "
                "'-removed', ' same']), changes ([{key, before, after}] for settings) or files ([{path, mark, added, "
                "removed}] for which files changed)"]
    kind = kinds[0]
    if kind == "lines":
        bad = [i for i, x in enumerate(data["lines"]) if not str(x)[:1] in ("+", "-", " ")]
        if bad:
            return [f"data.lines[{bad[0]}]: every line starts with + (added), - (removed) or a space (unchanged); "
                    "or pass git diff output as patch"]
    if kind in ("patch", "lines"):
        lines = H.collapse_context(H.diff_lines(data))
        if not any(x["op"] in "+-" for x in lines):
            return ["data: the diff has no added or removed lines (lines start with + or -)"]
        if len(lines) > 30:
            return [f"data: {len(lines)} diff lines after folding unchanged runs, at most 30 fit a bubble: show the "
                    "hunk that matters, or list the files (files)"]
    if kind == "changes":
        for i, ch in enumerate(data["changes"]):
            if ch.get("before") is None and ch.get("after") is None:
                return [f"data.changes[{i}]: give before, after or both"]
    return []


def _check_table(data):
    errors = []
    n = len(data["columns"])
    for i, row in enumerate(data["rows"]):
        if len(row) != n:
            errors.append(f"data.rows[{i}]: {len(row)} cells, the table has {n} columns")
    if data.get("total") is not None and len(data["total"]) != n:
        errors.append(f"data.total: {len(data['total'])} cells, the table has {n} columns")
    if data.get("highlight") is not None and not 0 <= data["highlight"] < len(data["rows"]):
        errors.append(f"data.highlight: row index {data['highlight']} is outside 0..{len(data['rows']) - 1}")
    if data.get("recommended") is not None and not 1 <= data["recommended"] < n:
        errors.append(f"data.recommended: a column index from 1 to {n - 1} (column 0 holds the row names)")
    if not errors:
        widest = 0
        for i in range(n):
            col = data["columns"][i]
            cells = [col if isinstance(col, str) else col.get("label", "")] + [H.fmt_num(r[i]) for r in data["rows"]]
            widest += max(min(len(str(c)), 24) for c in cells)
        if widest > 48:
            errors.append(f"data: the columns need about {widest} characters side by side, a phone fits about 40: "
                          "shorten the cells, drop a column, or use details (one record) instead")
    return errors


def _check_chart(data):
    errors = []
    n = len(data["labels"])
    for k, s in enumerate(data["series"]):
        if len(s["values"]) != n:
            errors.append(f"data.series[{k}].values: {len(s['values'])} values for {n} labels (null for a gap)")
        if s.get("display") is not None and len(s["display"]) != n:
            errors.append(f"data.series[{k}].display: one entry per label")
    if errors:
        return errors
    if not all(any(v is not None for v in s["values"]) for s in data["series"]):
        return ["data.series: every series needs at least one value"]
    kind = data.get("kind") or "bar"
    if kind == "bar" and len(data["series"]) > 2:
        errors.append("data.series: a bar chart shows at most 2 series")
    if kind == "line" and n < 3:
        errors.append("data.labels: a line needs at least 3 points (say two values in text, or use a bar chart)")
    if kind == "line" and n > 60:
        errors.append("data.labels: at most 60 points on a line")
    if kind == "bar" and n > 10:
        errors.append("data.labels: at most 10 bars")
    if kind == "line" and any(k in data for k in ("highlight", "target", "sort", "notes")):
        errors.append("data: highlight, target, sort and notes are for bar charts")
    if len(data["series"]) > 1 and not all(s.get("name") for s in data["series"]):
        errors.append("data.series: name every series when there are several (the legend)")
    hl = data.get("highlight")
    if isinstance(hl, str) and hl not in data["labels"]:
        errors.append(f"data.highlight: {hl!r} is not one of the labels")
    if isinstance(hl, int) and not 0 <= hl < n:
        errors.append(f"data.highlight: index {hl} is outside 0..{n - 1}")
    if data.get("notes") is not None and len(data["notes"]) != n:
        errors.append("data.notes: one entry per label (\"\" for none)")
    return errors


def _check_sequence(data):
    lanes = data["lanes"]
    if len(set(lanes)) != len(lanes):
        return ["data.lanes: names must be unique"]
    errors = []
    for i, m in enumerate(data["messages"]):
        for key in ("from", "to"):
            if m[key] not in lanes:
                errors.append(f"data.messages[{i}].{key}: {m[key]!r} is not one of the lanes ({', '.join(lanes)})")
    if errors:
        return errors
    lane_chars = int((H.SEQ_W / len(lanes) - 10) / 7)
    for i, name in enumerate(lanes):
        if len(name) > lane_chars:
            errors.append(f"data.lanes[{i}]: {name!r} is longer than its lane fits ({lane_chars} characters)")
    # Labels are checked against the compact drawing (the gate falls back to it when the normal one does not fit).
    for i, row in enumerate(H.seq_layout(data, compact=True)[0]):
        lines, chars = row[3], row[7]
        if len(lines) > H.SEQ_MAX_LINES:
            errors.append(f"data.messages[{i}].label: needs {len(lines)} lines in its span, at most "
                          f"{H.SEQ_MAX_LINES} (about {chars * H.SEQ_MAX_LINES} characters here): shorten it to a few "
                          "words and retry now")
    return errors


def _check_annotated(data):
    if bool(data.get("image")) == bool(data.get("rows")):
        return ["data: give image + callouts (a picture with numbered points) or rows (a wireframe whose blocks "
                "carry notes), not both"]
    if data.get("image") and not data.get("callouts"):
        return ["data.callouts: required with image: [{x, y, label}] with x and y as fractions 0..1 of the image"]
    if data.get("callouts") and not data.get("image"):
        return ["data.callouts: only with image (in a wireframe, give blocks a note instead)"]
    if data.get("rows") and not any(b.get("note") for r in data["rows"] for b in r):
        return ["data.rows: give at least one block a note (it becomes callout 1)"]
    return []


def _check_code(data):
    lines = H.code_lines(data)
    if len(lines) > 28:
        return [f"data.code: {len(lines)} lines, at most 28 fit a bubble: show the part that matters (start_line "
                "keeps the file's numbering)"]
    start = int(data.get("start_line") or 1)
    last = start + len(lines) - 1
    bad = [n for n in data.get("highlight") or [] if not start <= n <= last]
    if bad:
        return [f"data.highlight: {bad} outside the shown lines; highlight takes file line numbers {start}..{last}"]
    return []


def _check_choice(data):
    errors = _check_ids(data["options"], "data.options")
    ids = [str(o.get("id") or "abcdefgh"[i]) for i, o in enumerate(data["options"])]
    if not errors and len(set(ids)) != len(ids):
        errors.append("data.options: an option without an id gets a, b, c… by its place, and that clashes with an id "
                      "you gave: give every option an id")
    for key in ("chosen", "recommended"):
        if data.get(key) is not None and data[key] not in ids:
            errors.append(f"data.{key}: {data[key]!r} is not an option id ({', '.join(ids)})")
    if data.get("mode") == "poll" and data.get("chosen") is not None:
        errors.append("data.chosen: a poll has no single answer (votes count instead)")
    return errors


def _check_progress(data):
    if data.get("total") is not None and (data.get("done") or 0) > data["total"]:
        return ["data.done: more than total"]
    return []


_add_order: list[str] = []
TEMPLATES: dict[str, Template] = {}


def _add(t: Template):
    TEMPLATES[t.name] = t


PANE = OBJ({"label": S(24, description="default Before / After"),
            "items": ARR(ANY(S(80), OBJ({"text": S(80), "mark": MARK}, ["text"])), 1, 10,
                         description="plain strings are compared for you: only before = removed, only after = added; "
                                     "a {text, mark} keeps your mark"),
            "rows": ROWS, "image": IMAGE, "text": S(200)})

_add(Template(
    "before_after", "two states side by side: lists, a wireframe of a screen, a text, or two pictures",
    "what changed between two versions of a list, a screen layout (wireframe rows) or a text; 'show me what changed "
    "in my app layout'",
    "a code or settings change (diff); more than two options (table)",
    {"subtitle": S(120), "before": REQ(PANE), "after": REQ(PANE)},
    {"title": "Apps tab layout", "before": {"rows": [[{"label": "Weather", "w": 2}, {"label": "Notes"}],
                                                    [{"label": "Tracker"}, {"label": "Todo"}]]},
     "after": {"rows": [[{"label": "Weather", "w": 2}], [{"label": "Tracker"}, {"label": "Todo"},
                                                           {"label": "Water"}]]}},
    H.render_before_after, H.text_before_after, check=_check_pane_kinds,
    hint="before/after: {items: [...]} | {rows: [[{label, w?}]]} | {image} | {text}"))

_add(Template(
    "diff", "a diff: code lines added and removed, settings old → new, or the files a change touched",
    "'what did you change', a config or settings change, the files of a commit with +N -M",
    "explaining what a change does (that is the caption); more than ~30 lines (list the files)",
    {"file": S(120, description="the file or object the change is in"),
     "patch": S(12000, description="unified diff text (git diff output), the normal way for code"),
     "lines": ARR(S(300), 1, 60, description="['+added line', '-removed line', ' unchanged']: each starts with + - or "
                                            "a space"),
     "changes": ARR(OBJ({"key": S(60), "before": VALUE, "after": VALUE}, ["key"]), 1, 10,
                    description="a settings diff; before null = added, after null = removed"),
     "files": ARR(OBJ({"path": S(100), "mark": ENUM(["added", "modified", "deleted", "renamed"]),
                       "from": S(100, description="renamed: the old path"), "added": INT(0), "removed": INT(0)},
                      ["path"]), 1, 14, description="the files a change touched, with +lines -lines")},
    {"file": "relay.json", "lines": [" \"widgets\": [", "-  {\"id\": \"today\", \"size\": \"s\"}",
                                     "+  {\"id\": \"today\", \"size\": \"m\"},", "+  {\"id\": \"water\", \"size\": \"s\"}",
                                     " ]"]},
    H.render_diff, H.text_diff, check=_check_diff,
    hint="one of patch | lines | changes [{key, before, after}] | files [{path, mark, added, removed}]"))

_add(Template(
    "steps", "a numbered list of steps or events, each with an optional status and time",
    "a multi-step guide the person will follow ('how do I…', 'set up…', 'walk me through…': the usual steps now, "
    "current on the step they are at, then ask what differs), how a process goes, a history (what happened when)",
    "a task you are running now (progress, which you update); two parties talking (sequence)",
    {"steps": REQ(ARR(OBJ({"title": S(60), "detail": S(140), "time": S(16),
                           "status": ENUM(["done", "current", "todo", "failed", "skipped", "info"],
                                          description="omit for a plain numbered guide; current = the step the "
                                                      "person is at now")}, ["title"]), 1, 8))},
    {"title": "Turn on the Water widget", "steps": [
        {"title": "Open the Apps tab", "detail": "Bottom bar, the grid icon"},
        {"title": "Long-press an empty spot", "detail": "The tiles start to wiggle"},
        {"title": "Tap + and pick Water", "detail": "Size M fits next to Weather"},
        {"title": "Tap Done"}]},
    H.render_steps, H.text_steps, hint="steps: [{title, detail?, time?, status?}]"))

_add(Template(
    "accordion", "expandable sections with chevrons, one open at a time",
    "a compact explanation with optional detail, questions and answers, long instructions",
    "a single short fact, or an operation that needs a confirmation tap",
    {"summary": S(240, description="optional short introduction"),
     "sections": REQ(ARR(OBJ({"title": S(80, minLength=1), "detail": S(6000, minLength=1),
                                "status": ENUM(["done", "current", "todo", "failed", "skipped", "info"]),
                                "time": S(16)}, ["title", "detail"]), 1, 24))},
    {"title": "Plan a visit", "sections": [
        {"title": "Opening hours", "detail": "The doors open at 9 am. Last admission is at 5 pm."},
        {"title": "Getting there", "detail": "Take the tram to the museum and follow the river path."}]},
    accordion.render, accordion.text, actions=False,
    hint="sections: [{title, detail}], summary?; taps expand locally, long sections page"))
TEMPLATES["accordion"].estimate = accordion.estimate
TEMPLATES["accordion"].default_caption = lambda data, words: data.get("title") or (
    "Подробности по разделам" if words is H.WORDS["ru"] else "Details by section")

_add(Template(
    "details", "a card for one thing: its main value (with a trend), status and a few fields, an optional link",
    "one thing with several fields: a build, an order, a device, a booking, a metric with its trend, a place with a "
    "map link",
    "several similar records (table); a single fact (say it)",
    {"title": REQ(TITLE), "subtitle": S(120), "value": VALUE, "unit": S(12), "value_label": S(60),
     "trend": ARR(ANY(NUM(), NULL), 3, 60, description="recent values: drawn as a sparkline by the main value"),
     "delta": S(24, description="the change, e.g. '+12% this week'"),
     "delta_tone": ENUM(["ok", "bad", "hint"], description="is the change good? default from its sign"),
     "status": OBJ({"text": S(40), "tone": TONE}, ["text"]),
     "rows": ARR(OBJ({"label": S(40), "value": VALUE, "tone": TONE}, ["label", "value"]), 0, 10),
     "link": OBJ({"label": S(30), "url": S(256, description="https:// only"),
                  "open": ENUM(list(links.OPEN_MODES), description=links.OPEN_DESCRIPTION)}, ["label", "url"])},
    {"title": "Build 1.0.8 (412)", "subtitle": "Relay iOS", "status": {"text": "Ready to test", "tone": "ok"},
     "rows": [{"label": "Branch", "value": "relay/agent-browser"}, {"label": "Size", "value": "48.2 MB"},
              {"label": "Uploaded", "value": "Today 10:31"}]},
    H.render_details, H.text_details,
    check=lambda d: _check_link(d.get("link"), "data.link") + (["data.link and data.actions: one or the other"]
                                                                if d.get("link") and d.get("actions")
                                 else []) + (["data.trend: needs value (the main number it belongs to)"]
                                             if d.get("trend") and d.get("value") is None else [])
                    + (["data.trend: needs at least two numbers"]
                       if d.get("trend") and sum(v is not None for v in d["trend"]) < 2 else []),
    hint="title, value?, status? {text, tone}, rows [{label, value}], link? {label, url, open?}"))

_add(Template(
    "table", "a small table (at most 4 columns, 12 rows) that fits a phone without sideways scrolling",
    "several similar records, or comparing 2-3 options across a few attributes (options are columns; recommended "
    "marks yours)",
    "one record (details); a long list (summarise in text); wide data",
    {"columns": REQ(ARR(ANY(S(20), OBJ({"label": S(20), "align": ENUM(["left", "right"])}, ["label"])), 2, 4)),
     "rows": REQ(ARR(ARR(VALUE, 1, 4), 1, 12)), "total": ARR(VALUE, 1, 4),
     "highlight": INT(0, 11, description="a row index to emphasise"),
     "recommended": INT(1, 3, description="comparing options: the column index of the one you recommend")},
    {"title": "Plans", "columns": ["", "Basic", "Pro"], "rows": [["Price", "$4", "$9"], ["Devices", 2, 5],
                                                                 ["Offline", "no", "yes"]], "recommended": 2},
    H.render_table, H.text_table, check=_check_table, hint="columns [..2-4], rows [[cells]], recommended?"))

_add(Template(
    "chart", "a bar chart (compare values; one bar highlighted, a target line) or a line chart (a trend over time)",
    "bar: how values compare (time per step, sizes, before vs after numbers); line: a trend over days or builds",
    "one metric and its trend (details with trend); exact numbers that matter more than the shape (table)",
    {"kind": ENUM(["bar", "line"], description="default bar"), "unit": S(8),
     "labels": REQ(ARR(S(24), 1, 60, description="bar: the bars' names; line: the points' labels (dates)")),
     "series": REQ(ARR(OBJ({"name": S(24), "values": ARR(ANY(NUM(), NULL), 1, 60),
                            "display": ARR(ANY(S(16), NULL), 1, 60, description="bar: each value as shown, e.g. '1.2 s'")},
                           ["values"]), 1, 3, description="bar: 1-2 series; line: 1-3")),
     "highlight": ANY(INT(0, 9), S(24), description="bar: a label or index to emphasise (the others go grey)"),
     "target": NUM(description="bar: draws a target line"), "sort": ENUM(["desc", "asc", "none"]),
     "notes": ARR(S(60), 1, 10, description="bar: a short line under each bar (\"\" for none)"),
     "zero": dict(BOOL, description="line: start the axis at 0 (default when it makes sense)")},
    {"title": "Cold start", "unit": "ms", "labels": ["Relay 1.0.7", "Relay 1.0.8", "Telegram"],
     "series": [{"values": [1840, 1210, 980]}], "highlight": "Relay 1.0.8", "target": 1000},
    H.render_chart, H.text_chart, check=_check_chart,
    hint="kind bar|line, labels [..], series [{name?, values [..]}]"))

_add(Template(
    "progress", "a live status card for a task: status, a progress bar, the current step, a short checklist, a Stop "
    "button",
    "a task you run over several turns or in the background: post it once, then update it in place with "
    "post_id as it moves; end it at done or failed",
    "a finished list of steps (steps); a one-off status (say it)",
    {"title": REQ(S(50)), "status": REQ(ENUM(["running", "done", "failed", "waiting", "paused"])),
     "status_text": S(24, description="instead of the default word for the status"),
     "percent": NUM(minimum=0, maximum=100), "done": INT(0), "total": INT(1), "unit": S(12),
     "current": S(80, description="what is happening now"), "eta": S(12, description="e.g. '2 min'"),
     "items": ARR(OBJ({"label": S(36), "status": ENUM(["done", "current", "todo", "failed", "skipped"])},
                      ["label"]), 0, 6), "note": S(100)},
    {"title": "Importing photos", "status": "running", "done": 132, "total": 480, "unit": "photos",
     "current": "Album “Trip to Lisbon”", "eta": "3 min",
     "items": [{"label": "Read the library", "status": "done"}, {"label": "Copy photos", "status": "current"},
               {"label": "Make albums", "status": "todo"}],
     "actions": [{"id": "stop", "label": "Stop"}]},
    H.render_progress, H.text_progress, live=True, check=_check_progress,
    hint="title, status running|done|failed|waiting|paused, done/total or percent, current, items, actions [Stop]"))

_add(Template(
    "flow", "boxes and arrows, top to bottom: a pipeline, a path a request takes, a decision's outcome",
    "how something moves through stages, a build or data pipeline, what happens after an event",
    "who sends what to whom (sequence); a plain list of steps (steps)",
    {"nodes": REQ(ARR(OBJ({"label": S(40), "detail": S(100),
                           "via": S(40, description="the label on the arrow into this box"),
                           "tone": ENUM(["accent", "ok", "warn", "bad", "neutral"])}, ["label"]), 2, 7))},
    {"title": "What happens to a widget tap", "nodes": [
        {"label": "Tap in the bubble", "detail": "TelegramWidget.request('choice:a')"},
        {"label": "Relay server plugin", "via": "HTTPS", "detail": "checks accept, queues the query"},
        {"label": "Hermes worker", "via": "long poll", "detail": "answers at once, marks the card"},
        {"label": "Your chat", "via": "message", "tone": "accent", "detail": "the bot reads choice:a and goes on"}]},
    H.render_flow, H.text_flow, hint="nodes: [{label, detail?, via?, tone?}]"))

_add(Template(
    "sequence", "a sequence diagram: 2-4 parties as lanes, messages between them in order",
    "'how does the hand-off work', how the phone, the server and the bot talk, a protocol or an auth flow",
    "stages without parties (flow); anything with more than 4 parties",
    {"lanes": REQ(ARR(S(14), 2, 4, description="the parties, left to right")),
     "messages": REQ(ARR(OBJ({"from": S(14), "to": S(14),
                              "label": S(60, description="from = to: a note on that lane"),
                              "style": ENUM(["call", "return"], description="return: a dashed reply arrow")},
                             ["from", "to", "label"]), 1, 10))},
    {"title": "Handing the page over", "lanes": ["Bot", "Server", "Phone"], "messages": [
        {"from": "Bot", "to": "Server", "label": "hand_over(reason)"},
        {"from": "Server", "to": "Phone", "label": "push: take the page"},
        {"from": "Phone", "to": "Phone", "label": "person signs in, taps Done"},
        {"from": "Phone", "to": "Server", "label": "done", "style": "return"},
        {"from": "Server", "to": "Bot", "label": "[relay_browser] message", "style": "return"}]},
    H.render_sequence, H.text_sequence, check=_check_sequence,
    hint="lanes [..2-4], messages [{from, to, label, style?}]"))

_add(Template(
    "annotated", "a picture or a wireframe with numbered callouts and a legend",
    "pointing at parts of a screen: where to tap, what each area of an app does, where a change is",
    "a screenshot with nothing to point at (describe it)",
    {"image": IMAGE,
     "callouts": ARR(OBJ({"x": NUM(minimum=0, maximum=1), "y": NUM(minimum=0, maximum=1),
                          "label": S(50), "detail": S(100)}, ["x", "y", "label"]), 1, 6,
                     description="points on the image: x, y as fractions 0..1 of its width and height"),
     "rows": ROWS},
    {"title": "Your Apps tab", "rows": [[{"label": "Search", "h": 18}],
                                        [{"label": "Weather", "w": 2, "h": 44, "note": "Tap to expand"},
                                         {"label": "Notes", "h": 44}],
                                        [{"label": "Water", "h": 44, "note": "New widget"}, {"label": "Todo", "h": 44}]]},
    H.render_annotated, H.text_annotated, check=_check_annotated,
    hint="image + callouts [{x, y, label}] (fractions) | rows [[{label, note?}]]"))

TINY_IMAGE = ("data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAYAAADED76LAAAAFElEQVR42mNkYPj/"
               "n4GBgYGJAQoAABQBAQH0k5mXAAAAAElFTkSuQmCC")

_add(Template(
    "cards", "a list, grid or swipeable carousel of items with photos: products, places, matches — a title, facts, a "
    "price and a link",
    "showing several items with pictures (products, places, hotels, books, recipes): price, specs, a tag and a "
    "link per item; layout carousel for a sequence to swipe through; pass each image as an https URL (or a "
    "workspace path) — the tool fetches and embeds it, never write base64 yourself",
    "one record with many fields (details); comparing attributes across options without pictures (table)",
    {"subtitle": S(120), "items": REQ(ARR(CARD, 1, 6)), "layout": CARD_LAYOUT},
    {"title": "Thermal cameras for iPhone", "subtitle": "Sensor, focus and price",
     "items": [{"title": "GOYOJO GW340", "subtitle": "256×192 · fixed focus", "value": "13 922 ₽",
                "badge": "Best value", "tone": "ok", "image": TINY_IMAGE, "url": "https://example.com/gw340"},
               {"title": "Thermal Master P3", "subtitle": "256×192 · manual focus, macro 8 mm",
                "value": "35 020 ₽", "image": TINY_IMAGE, "url": "https://example.com/p3"}]},
    H.render_cards, H.text_cards, check=_check_cards,
    hint="items [{title, subtitle?, detail?, image?, value?, unit?, badge?, tone?, url?}] 1-6, layout list|grid|carousel"))

_add(Template(
    "calculator", "interactive sliders and toggles that compute results live (money, rates, sizes), with an optional "
    "line or bar chart",
    "a what-if or calculation the person can adjust: deposits, loans, savings, budgets, unit conversions, calorie or "
    "cost estimates; inputs, optional toggles, output formulas and an optional chart, all live in the bubble with "
    "no model round trip",
    "static values (chart, details); a single fact or formula with nothing to adjust (say it in text)",
    {"subtitle": S(120),
     "inputs": REQ(ARR(CALC_INPUT, 1, 5)),
     "toggles": ARR(CALC_TOGGLE, 0, 2),
     "let": {"type": "object", "description": "named intermediate expressions, evaluated in order, e.g. {r: "
                                               "'rate/1200'} (optional, at most 8); outputs and chart expressions can "
                                               "use them"},
     "outputs": REQ(ARR(CALC_OUTPUT, 1, 3)),
     "chart": CALC_CHART},
    {"title": "Deposit growth", "inputs": [
        {"id": "amount", "label": "Starting amount", "value": 10000, "min": 1000, "max": 100000, "step": 1000,
         "unit": "$"},
        {"id": "rate", "label": "Annual rate", "value": 5, "min": 1, "max": 15, "step": 0.25, "unit": "%"},
        {"id": "months", "label": "Term", "value": 12, "min": 1, "max": 60, "step": 1, "unit": "mo", "format": "int"},
        {"id": "monthly", "label": "Monthly top-up", "value": 0, "min": 0, "max": 2000, "step": 50, "unit": "$"}],
     "toggles": [{"id": "cap", "label": "Monthly compounding", "value": True}],
     "let": {"r": "rate/1200", "g": "pow(1+r,months)",
             "dep": "cap ? amount*g + monthly*(g-1)/r : amount + monthly*months + amount*r*months + monthly*r*months*"
                    "(months-1)/2"},
     "outputs": [{"label": "Balance at the end", "expr": "dep", "unit": "$"},
                 {"label": "Interest earned", "expr": "dep - (amount + monthly*months)", "unit": "$", "tone": "ok",
                  "signed": True},
                 {"label": "Average per month", "expr": "(dep - amount - monthly*months)/months", "unit": "$"}],
     "chart": {"kind": "line", "x": "months", "unit": "$", "series": [
         {"label": "With interest",
          "expr": "cap ? amount*pow(1+r,n) + monthly*(pow(1+r,n)-1)/r : amount + monthly*n + amount*r*n + "
                  "monthly*r*n*(n-1)/2", "area": True},
         {"label": "Paid in", "expr": "amount + monthly*n"}]}},
    _render_calculator, H.text_calculator, check=_check_calculator,
    hint="inputs [{id, label, value, min, max, step?, unit?, format?}] 1-5, toggles [{id, label, value?}] 0-2, let "
         "{name: expr}, outputs [{label, expr, unit?, format?, tone?, signed?}] 1-3, chart {kind?, x?, labels?, series "
         "[{label?, expr, area?}]} optional; expressions: + - * / % ^ ( ) ? :, min max abs round floor ceil pow "
         "sqrt log exp"))

_add(Template(
    "choice", "buttons the person taps to answer you (2-5 options), or a group poll with live counts",
    "a question with a short known list of answers you need before going on ('which layout?', 'deploy now or "
    "tonight?'); a group poll (mode poll)",
    "open questions (ask in text); more than 5 options; payments or sending something without a proper confirmation",
    {"question": REQ(S(100)),
     "options": REQ(ARR(OBJ({"id": ID, "label": S(30), "detail": S(40)}, ["label"]), 2, 5)),
     "mode": ENUM(["answer", "poll"], description="answer (default): the tap comes to you in this chat as their "
                                                  "answer; poll: everyone votes, counts update live"),
     "recommended": S(12, description="answer mode: the option you suggest (the only filled button)"),
     "chosen": S(12, description="answer mode: their answer (set for you when they tap)"),
     "closed": S(60, description="no more taps, with this line (e.g. 'Answered in the chat', 'Expired')"),
     "votes": {"type": "object", "description": "poll: counts by option id (kept for you)"},
     "other": dict(BOOL, description="show 'Or answer in the chat' (default true)"),
     "other_text": S(50)},
    {"question": "Which layout should I apply?", "options": [{"id": "compact", "label": "Compact",
                                                             "detail": "4 small tiles"},
                                                            {"id": "wide", "label": "Wide",
                                                             "detail": "Weather full width"}],
     "recommended": "wide"},
    H.render_choice, H.text_choice, live=True, check=_check_choice, actions=False,
    hint="question, options [{id, label, detail?}] 2-5, mode answer|poll, recommended?"))

_add(Template(
    "code", "a code snippet with syntax highlighting and line numbers (key lines highlighted)",
    "the few lines an explanation is about",
    "a change (diff); more than ~28 lines (point to the file)",
    {"file": S(120), "language": S(16, description="python, js, ts, swift, kotlin, java, go, rust, c, bash, sql, "
                                                   "json, yaml, html, css"),
     "code": REQ(S(4000, minLength=1)), "start_line": INT(1),
     "highlight": ARR(INT(1), 0, 20, description="file line numbers to mark (start_line counts)")},
    {"file": "relay_browser/widgets.py", "language": "python", "start_line": 128,
     "code": "def zlib_size(html: str) -> int:\n    \"\"\"The size Telegram's server counts.\"\"\"\n"
             "    return len(zlib.compress(html.encode(\"utf-8\"), 9))", "highlight": [130]},
    H.render_code, H.text_code, check=_check_code, hint="code, language?, file?, start_line?, highlight [line numbers]"))

# Example captions: the conclusion the widget shows (static templates require one).
EXAMPLE_CAPTIONS = {
    "accordion": "Doors open at nine. Tap a section for details.",
    "before_after": "Notes is gone and Water is new; Weather now spans the row.",
    "diff": "relay.json: Today grew to M and a Water widget was added.",
    "steps": "Four taps add the Water widget to your Apps tab.",
    "details": "Build 412 is uploaded and ready to test.",
    "table": "Pro costs $5 more and adds 3 devices and offline mode.",
    "chart": "1.0.8 starts 630 ms faster than 1.0.7, still 230 ms short of Telegram.",
    "flow": "A tap goes from the bubble through the server plugin to my worker, then into this chat.",
    "sequence": "I ask the server, your phone takes the page, and I continue when you tap Done.",
    "annotated": "Tap Weather to expand it; Water is the new widget.",
    "code": "zlib_size measures what Telegram's server counts: level-9 zlib.",
    "cards": "GW340 is the best value; P3 adds manual focus and macro for twice the price.",
    "calculator": "At 5% over 12 months with monthly compounding, $10,000 grows to about $10,512.",
}


# The GenUI templates (receipt, confirm, error, status, list, compare, quick_replies, proactive, screen_offer) and the
# intents that pick a template by turn type: widget_genui.py, drawn with widget_design.py.
# Imported first, widget_genui imports this module, which then gets it half-initialised here: widget_genui finishes
# afterwards, registers its templates and calls _tool_texts() again. So nothing here reads G's names at import time.
from . import widget_genui as G  # noqa: E402


# MARK: images


def _workspace() -> Path:
    from .widgets import _workspace as ws
    return ws()


def _shrink(raw: bytes, budget: int, max_width: int = IMAGE_MAX_WIDTH) -> tuple[str | None, tuple | None, str | None]:
    """(data URI, (width, height), error): the image as a JPEG of at most ``budget`` bytes (Pillow when installed)."""
    try:
        from PIL import Image
    except ImportError:
        Image = None
    if Image is None:
        if len(raw) <= budget:
            kind = "png" if raw[:8] == b"\x89PNG\r\n\x1a\n" else "jpeg" if raw[:2] == b"\xff\xd8" else None
            if kind:
                return f"data:image/{kind};base64," + base64.b64encode(raw).decode(), None, None
        return None, None, f"the image is {len(raw)} bytes and cannot be shrunk here (no Pillow); at most {budget}"
    try:
        img = Image.open(io.BytesIO(raw))
        img.load()
    except Exception as e:
        return None, None, f"not an image: {str(e)[:80]}"
    if img.mode in ("P", "LA", "RGBA", "PA"):
        bg = Image.new("RGB", img.size, (255, 255, 255))
        img = img.convert("RGBA")
        bg.paste(img, mask=img.split()[-1])
        img = bg
    elif img.mode != "RGB":
        img = img.convert("RGB")
    width = min(img.width, max_width)
    for quality, scale in ((62, 1.0), (50, 0.8), (42, 0.65), (36, 0.5), (32, 0.4)):
        w = max(int(width * scale), 120)
        h = max(1, round(img.height * w / img.width))
        small = img.resize((w, h), Image.LANCZOS) if w != img.width else img
        buf = io.BytesIO()
        small.save(buf, "JPEG", quality=quality, optimize=True)
        if buf.tell() <= budget:
            return "data:image/jpeg;base64," + base64.b64encode(buf.getvalue()).decode(), (w, h), None
    return None, None, (f"the image does not shrink below {budget} bytes (the room left in the widget): crop it to "
                        "the part that matters")


def _size_of(raw: bytes):
    try:
        from PIL import Image
        img = Image.open(io.BytesIO(raw))
        return img.size
    except Exception:
        return None


def resolve_image(value: str, budget: int = 20 * 1024,
                  max_width: int = IMAGE_MAX_WIDTH) -> tuple[str | None, tuple | None, str | None]:
    """(data URI, (width, height) or None, error): a data: URI, an https URL (fetched now, safe_fetch.py) or a workspace file."""
    value = (value or "").strip()
    if value.startswith("data:"):
        m = re.match(r"data:image/(png|jpeg|jpg|gif|webp);base64,(.*)$", value, re.S)
        if not m:
            return None, None, "a data: URI must be data:image/(png|jpeg|gif|webp);base64,..."
        try:
            raw = base64.b64decode(m.group(2), validate=False)
        except Exception:
            return None, None, "the data: URI is not valid base64"
        if len(raw) <= budget and m.group(1) != "gif":
            return value, _size_of(raw), None
        return _shrink(raw, budget, max_width)
    if value.startswith("https://"):
        # the only request to an address the model chose: https, public addresses only, checked after DNS and on
        # every redirect, size and time limits (safe_fetch.py)
        try:
            raw = safe_fetch.fetch(value)
        except safe_fetch.FetchError as e:
            return None, None, f"cannot fetch the image: {e}"
        return _shrink(raw, budget, max_width)
    if value.startswith(("http://", "file:", "~", "/")) or re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", value):
        return None, None, ("an image is a data: URI, an https URL of a public site, or a path relative to "
                            "$HERMES_HOME/relay_widgets/")
    root = _workspace().resolve()
    p = (root / value).resolve()
    if p != root and root not in p.parents:
        return None, None, "the path must stay inside $HERMES_HOME/relay_widgets/"
    try:
        raw = p.read_bytes()
    except OSError as e:
        return None, None, f"cannot read {p}: {e.strerror or e}"
    return _shrink(raw, budget, max_width)


def _image_holders(name: str, data: dict) -> list[tuple[dict, str]]:
    if name == "before_after":
        return [(data[k], f"data.{k}.image") for k in ("before", "after") if "image" in data.get(k, {})]
    if name == "annotated" and data.get("image"):
        return [(data, "data.image")]
    if name == "cards":
        return [(item, f"data.items[{i}].image") for i, item in enumerate(data.get("items") or [])
                if item.get("image")]
    return []


def _resolve_images(tpl: "Template", data: dict) -> list[str]:
    """Each image becomes a data URI within its share of the room the rest of the widget leaves (32 KB in all; base64
    takes 4/3)."""
    holders = _image_holders(tpl.name, data)
    if not holders:
        return []
    probe = copy.deepcopy(data)
    for holder, _ in _image_holders(tpl.name, probe):
        holder["image"] = "data:image/png;base64,"
    body, css, script = tpl.render(probe, H.WORDS[H.lang_of(data)])
    rest = len(H.page(body, css, script).encode("utf-8"))
    budget = int((MAX_HTML_BYTES - rest - 512) * 3 / 4 / len(holders)) - 32
    if budget < MIN_IMAGE_BYTES:
        return ["data: too little room left for the image(s): fewer callouts, items or rows"]
    max_width = CARDS_IMAGE_MAX_WIDTH if tpl.name == "cards" else IMAGE_MAX_WIDTH

    def one(pair):
        holder, path = pair
        return holder, path, resolve_image(holder["image"], budget, max_width)
    if len(holders) > 1:
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=min(len(holders), 6)) as pool:
            results = list(pool.map(one, holders))
    else:
        results = [one(holders[0])]
    errors = []
    for holder, path, (uri, size, problem) in results:
        if problem:
            errors.append(f"{path}: {problem}")
        else:
            holder["image"] = uri
            if size:
                holder["_size"] = size
    return errors


# MARK: live state (public_data: at most 1024 bytes, short keys)

STEP_CODE = {"done": "d", "failed": "f", "current": "c", "todo": "t", "skipped": "s"}


def progress_state(data: dict) -> dict:
    s = {"tpl": "progress", "t": data["title"], "s": data["status"], "at": int(time.time() * 1000)}
    for key, short in (("status_text", "x"), ("percent", "p"), ("done", "k"), ("total", "n"), ("unit", "u"),
                       ("current", "c"), ("eta", "e"), ("note", "o")):
        if data.get(key) is not None:
            s[short] = data[key]
    if data.get("items"):
        s["i"] = [[it["label"], STEP_CODE.get(it.get("status") or "todo", "t")] for it in data["items"]]
    return s


def choice_ids(data: dict) -> list[str]:
    return [str(o.get("id") or "abcdefgh"[i]) for i, o in enumerate(data["options"])]


def choice_state(data: dict) -> dict:
    ids = choice_ids(data)
    s = {"tpl": "choice", "q": data["question"], "m": data.get("mode") or "answer",
         "o": [[ids[i], o["label"]] + ([o["detail"]] if o.get("detail") else []) for i, o in enumerate(data["options"])]}
    if data.get("recommended") is not None:
        s["r"] = data["recommended"]
    if data.get("chosen") is not None:
        s["c"] = data["chosen"]
    if data.get("closed"):
        s["z"] = data["closed"]
    if data.get("other") is False:
        s["x"] = 0
    elif data.get("other_text"):
        s["x"] = data["other_text"]
    if data.get("style") == "chips":
        s["y"] = "k"
    if s["m"] == "poll":
        votes = data.get("votes") or {}
        s["v"] = {i: int(votes.get(i, 0)) if isinstance(votes.get(i, 0), (int, float)) else 0 for i in ids}
    return s


def actions_state(data: dict) -> dict:
    return {"tpl": "actions", "a": [a["id"] for a in data["actions"]], "done": None}


def choice_queries(state: dict) -> dict:
    ids = [o[0] for o in state["o"]]
    if state.get("m") == "poll":
        return {"mode": "ask", "accept": [f"vote:{i}" for i in ids],
                "instructions": (
                    "A poll (Relay counts it without you; this rule is the fallback). Request data is vote:<id>. "
                    "chat_data is JSON {\"b\": {<tg_id>: <id>}}, each voter's ballot: set b[<from.tg_id as a "
                    "string>] = <id>, replacing their earlier vote. public_data is the poll: keep every field and set "
                    "v to the count of ballots per option id (every id, 0 when none). Answer result null.")}
    return {"mode": "chat", "accept": [f"choice:{i}" for i in ids]}


def actions_queries(data: dict) -> dict:
    return {"mode": "chat", "accept": [f"act:{a['id']}" for a in data["actions"]]}


# MARK: taps the plugin answers itself (called by agent_bridge's widget worker; no model)


def _json(text):
    try:
        value = json.loads(text) if text else None
    except (TypeError, ValueError):
        return None
    return value if isinstance(value, dict) else None


def answer_tap(data: str, from_: dict, public_data: str | None, chat_data: str | None):
    """A tap on a template's widget, decided without a model: (result, {state changes}) or None when the widget is
    not a template's or the data is not one of its taps. Polls: the tapper's ballot replaces their last, counts come
    from the ballots. Choices and action buttons: the first tap is recorded as the answer (later ones change nothing)."""
    state = _json(public_data)
    if not state or state.get("tpl") not in ("choice", "actions", "progress"):
        return None
    data = str(data or "")
    if state["tpl"] == "choice" and state.get("m") == "poll":
        m = re.fullmatch(r"vote:([A-Za-z0-9_-]{1,12})", data)
        ids = [o[0] for o in state.get("o") or [] if isinstance(o, list) and o]
        if not m or m.group(1) not in ids or state.get("z"):
            return None, {}  # a closed poll or an unknown option: nothing counts (never the model)
        voter = str((from_ or {}).get("tg_id") or (from_ or {}).get("id") or "")
        if not voter:
            return None, {}
        ballots = (_json(chat_data) or {}).get("b")
        ballots = dict(ballots) if isinstance(ballots, dict) else {}
        if ballots.get(voter) == m.group(1):
            return None, {}
        ballots[voter] = m.group(1)
        state["v"] = {i: sum(1 for b in ballots.values() if b == i) for i in ids}
        changes = {"public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":")),
                   "chat_data": json.dumps({"b": ballots}, separators=(",", ":"))}
        if len(changes["chat_data"].encode()) > MAX_STATE_BYTES:
            return None  # too many voters for the ballots: the model's rule decides
        return None, changes
    if state["tpl"] == "choice":
        m = re.fullmatch(r"choice:([A-Za-z0-9_-]{1,12})", data)
        if not m or state.get("c") is not None or state.get("z"):
            return None
        if m.group(1) not in [o[0] for o in state.get("o") or [] if isinstance(o, list) and o]:
            return None
        state["c"] = m.group(1)
        return None, {"public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":"))}
    m = re.fullmatch(r"act:([A-Za-z0-9_-]{1,12})", data)
    if m and state.get("closed") and state.get("snd"):
        return None, {}  # a replaced confirm card (GENU-101): its tap changes nothing (the bot is told it was closed)
    if m and (state.get("snd") or {}).get("by") and str((from_ or {}).get("id") or "") != state["snd"]["by"]:
        return None, {}  # GENU-206: only the person who asked can confirm a message to others
    if not m or state.get("done") is not None or state.get("closed"):
        return None
    if state["tpl"] == "actions" and m.group(1) not in (state.get("a") or []):
        return None
    if state["tpl"] == "progress" and (m.group(1) not in (state.get("acts") or [])
                                       or state.get("s") in ("done", "failed")):
        return None
    state["done"] = m.group(1)
    if state.get("so") and m.group(1) in ("add", "no"):  # a screen offer: remember the answer (no model)
        from . import screen_offers
        screen_offers.record_answer(state["so"], str((from_ or {}).get("id") or ""),
                                    "added" if m.group(1) == "add" else "declined")
    changes = {"public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":"))}
    if (state.get("cap") or {}).get(m.group(1)):
        changes["message"] = state["cap"][m.group(1)]  # the caption settles with the card (agent_bridge edits it)
    return None, changes


# MARK: building


def _same_text(a: str, b: str) -> bool:
    norm = lambda x: re.sub(r"[\W_]+", " ", str(x or "").lower()).strip()  # noqa: E731
    return norm(a) == norm(b)


def _caption_repeats(name: str, data: dict, caption: str) -> bool:
    """A caption that only restates the card: its title or question, or (quick replies) its options."""
    if any(_same_text(caption, data.get(k)) for k in ("title", "question")):
        return True
    if name == "quick_replies":
        labels = [o.get("label") if isinstance(o, dict) else o for o in data.get("options") or []]
        return sum(1 for l in labels if l and str(l).lower() in caption.lower()) >= 2
    return False


def _caption_problem(tpl: Template, data: dict, caption) -> str | None:
    if tpl.live:
        return None
    if tpl.default_caption is not None:  # an action card: its caption may be left out (made from its data)
        return "caption: one or two sentences, at most 300 characters" if len(str(caption or "")) > 300 else None
    caption = str(caption or "").strip()
    if not caption:
        return ("caption is required: one sentence stating your conclusion (what changed, what it means), e.g. "
                f"\"{EXAMPLE_CAPTIONS.get(tpl.name, 'Notes moved and Water is new.')}\". It shows under the widget, "
                "in the chat list and in clients without widgets")
    if len(caption) > 300:
        return "caption: one or two sentences, at most 300 characters"
    if caption.lower().rstrip(".") == str(data.get("title") or "").strip().lower() or len(caption) < 12:
        return ("caption: say the conclusion, not the title (e.g. \"" + EXAMPLE_CAPTIONS.get(tpl.name, "") + "\")")
    return None


# The list a template's height grows with, and how to say what to do when it is too long.
FIT_KEYS = {"steps": ("steps", "steps"), "table": ("rows", "rows"), "flow": ("nodes", "boxes"),
            "sequence": ("messages", "messages"), "diff": ("changes", "settings"), "chart": ("labels", "bars"),
            "choice": ("options", "options"), "details": ("rows", "rows"), "list": ("items", "rows"),
            "receipt": ("rows", "rows"), "status": ("stages", "stages"), "compare": ("options", "options"), "cards": ("items", "items")}
TOO_TALL_FIX = {
    "sequence": "merge messages that go the same way, shorten labels (a few words each), or split it into two "
                "sequence posts (the first {fit}, then the rest); for stages without parties use flow",
    "steps": "merge small steps, shorten details, or split it into two steps posts (the first {fit}, then the rest)",
    "table": "keep the {fit} rows that matter (say the rest in the caption), or split it into two tables",
    "flow": "merge boxes or shorten details, or use steps",
    "chart": "keep {fit} bars, or use a line chart",
    "list": "keep the {fit} rows that matter (shorter subtitles fit more) and put how many are left in more",
    "compare": "keep {fit} options or fewer keys, and shorter cells",
    "calculator": "fewer inputs or toggles, or drop the chart: about 4 inputs with a chart fit a bubble",
}


def _fit_count(name: str, data: dict) -> tuple[int, int] | None:
    """(how many items fit in the bubble, how many there are) for a template whose height grows with one list."""
    key = FIT_KEYS.get(name, (None,))[0]
    if name == "chart" and data.get("kind") == "line":
        return None  # a line's height does not grow with its points
    items = data.get(key) if key else None
    if not isinstance(items, list) or not items:
        return None
    for k in range(len(items), 0, -1):
        probe = dict(data, **{key: items[:k]})
        if name == "chart":
            probe["series"] = [dict(s, values=s["values"][:k], **({"display": s["display"][:k]} if s.get("display")
                                                                   else {})) for s in data["series"]]
            if data.get("notes"):
                probe["notes"] = data["notes"][:k]
        try:
            if estimate_height(name, probe) <= MAX_HEIGHT_PX:
                return k, len(items)
        except Exception:
            return None
    return 0, len(items)


def too_tall(name: str, data: dict, height: int) -> str:
    """The height refusal as an instruction: how much fits, the concrete fix, retry now."""
    fit = _fit_count(name, data)
    what = FIT_KEYS.get(name, (None, "items"))[1]
    head = f"data: about {height} px tall; the chat bubble shows at most {MAX_HEIGHT_PX}"
    if name == "sequence":
        head += " even drawn compact"
    if fit and fit[0] < fit[1]:
        head += f": {fit[0]} of the {fit[1]} {what} fit"
    fix = TOO_TALL_FIX.get(name, "fewer rows, items or lines, shorter details, or split it into two widgets")
    fix = fix.format(fit=fit[0] if fit and fit[0] else "half")
    return f"{head}. Fix: {fix}. Retry now with the shorter data: do not answer in text instead."


def build(name: str, data, caption: str | None = None, *, markdown=None) -> dict:
    """{ok, html, caption, text_fallback, public_data?, chat_data?, queries?, allow_queries?} or {ok: false, error,
    errors, schema, example}. Pure (but for fetching or reading an image)."""
    tpl = TEMPLATES.get(str(name or "").strip())
    if tpl is None:
        near = difflib.get_close_matches(str(name or ""), list(TEMPLATES), n=1)
        return {"ok": False, "error": "unknown_template",
                "detail": f"no template {name!r}" + (f"; did you mean {near[0]}?" if near else ""),
                "templates": list(TEMPLATES)}
    if isinstance(data, str):
        try:
            data = json.loads(data)
        except ValueError as e:
            return {"ok": False, "error": "bad_data", "template": tpl.name, "errors": [f"data is not JSON: {e}"]}
    if not isinstance(data, dict):
        return {"ok": False, "error": "bad_data", "template": tpl.name, "errors": ["data must be an object"],
                "schema": compact_schema(tpl.schema), "example": tpl.example}
    data = copy.deepcopy(data)
    data, accepted = G.normalize(tpl.name, data)  # common field-name variants and shapes (widget_genui.normalize)
    hidden_rows: list[str] = []  # (a list keeps all its rows: it pages them inside the card)

    def bad(errors):
        out = {"ok": False, "error": "bad_data", "template": tpl.name, "errors": errors[:10],
               "schema": compact_schema(tpl.schema), "example": tpl.example,
               "detail": "Nothing was posted. Fix the data as the errors say and call again."}
        if not tpl.live:
            out["example_caption"] = EXAMPLE_CAPTIONS.get(tpl.name)
        return out

    errors = validate(tpl.schema, data)
    if not errors:
        errors = _check_common(data) + (tpl.check(data) if tpl.check else [])
    if not errors:
        errors = _resolve_images(tpl, data)
    if errors:
        return bad(errors)
    height = estimate_height(tpl.name, data)
    fitted = None
    too_long = tpl.name == "sequence" and any(len(r[3]) > H.SEQ_MAX_LINES for r in H.seq_layout(data, compact=False)[0])
    if (height > MAX_HEIGHT_PX or too_long) and tpl.name == "sequence":
        compact = dict(data, _compact=True)  # the denser drawing, before refusing
        if estimate_height(tpl.name, compact) <= MAX_HEIGHT_PX:
            data, height = compact, estimate_height(tpl.name, compact)
            fitted = "drawn compact (smaller labels, tighter rows) to fit the bubble"
    if height > MAX_HEIGHT_PX:
        if tpl.name == "sequence":  # the refusal counts what fits drawn compact, as it says
            data = dict(data, _compact=True)
            height = estimate_height(tpl.name, data)
        return bad([too_tall(tpl.name, data, height)])
    # Markdown already supplies the message text, including for static
    # cards. Keep that text out of the caption and state size budgets.
    if markdown is not None and (not isinstance(markdown, str) or not markdown.strip() or "\x00" in markdown
                                 or len(markdown) > 16383):
        return bad(["markdown must be nonempty text up to 16383 characters, without NUL"])
    use_markdown = markdown is not None and not caption
    problem = None if use_markdown else _caption_problem(tpl, data, caption)
    if problem:
        return bad([problem])
    if tpl.name == "calculator" and data.get("let"):
        data["let"] = _order_let(data["let"])
    lang = H.lang_of(data)
    words = H.WORDS[lang]
    out: dict = {"ok": True, "template": tpl.name, "estimated_height": height}
    if fitted:
        out["fitted"] = fitted
    if hidden_rows:
        out["hidden"] = hidden_rows[:20]
        out["hidden_note"] = ("These rows are not on the card (only «Ещё N»): your caption and reply speak only of the "
                              "rows shown, or say how many more there are.")
    if accepted:
        out["accepted"] = accepted
    # An action card's caption is its headline (title or question) unless you write one that adds something: then the
    # card leaves the headline out, so the person reads it once, under the card (GENU-002).
    final_caption = str(caption or "").strip()
    if tpl.default_caption is not None:
        headline = tpl.default_caption(data, words).strip()
        if (not final_caption or tpl.name == "screen_offer" or _same_text(final_caption, headline)
                or _caption_repeats(tpl.name, data, final_caption)):  # an offer is a question until answered (GENU-208)
            final_caption = headline[:300]
            data["_hide_title"] = not use_markdown
    state = None
    if tpl.name == "quick_replies":
        state = choice_state(G.quick_choice(data))
        out["queries"] = choice_queries(state)
        out["allow_queries"] = True
        body, css, script = tpl.render(state, words, data)
    elif tpl.name in ("confirm", "screen_offer"):
        acts = G.confirm_actions(data, words) if tpl.name == "confirm" else G.offer_actions(data, words)
        state = {"tpl": "actions", "a": [a["id"] for a in acts], "done": None}
        if tpl.name == "screen_offer":
            from . import screen_offers
            state["so"] = screen_offers.offer_key(data)
        out["queries"] = {"mode": "chat", "accept": [f"act:{a['id']}" for a in acts]}
        out["allow_queries"] = True
        body, css, script = tpl.render(data, words)
    elif tpl.name == "choice":
        state = choice_state(data)
        out["queries"] = choice_queries(state)
        out["allow_queries"] = True
        if state["m"] == "poll":
            out["chat_data"] = json.dumps({"b": {}}, separators=(",", ":"))
        body, css, script = tpl.render(state, words, data)
    elif tpl.name == "progress":
        state = progress_state(data)
        if data.get("actions"):
            state["acts"] = [a["id"] for a in data["actions"]]
            state["done"] = None
            out["queries"] = actions_queries(data)
            out["allow_queries"] = True
        body, css, script = tpl.render(state, words, data)
    else:
        if data.get("actions"):
            state = actions_state(data)
            out["queries"] = actions_queries(data)
            out["allow_queries"] = True
        rows = G.row_action_ids(data.get({"list": "items", "compare": "options", "cards": "items"}.get(tpl.name, "")))
        if rows:
            # a row's button (list, compare, cards): row:<id> comes to the bot, as a card's buttons do; the card is
            # not settled by it (the person may tap several rows)
            if state is None:
                state = {"tpl": "rows"}
            q = out.get("queries") or {"mode": "chat", "accept": []}
            q["accept"] = list(q.get("accept") or []) + [f"row:{r}" for r in rows]
            out["queries"] = q
            out["allow_queries"] = True
        body, css, script = tpl.render(data, words)
    if state is not None and state.get("tpl") == "actions":
        # The caption follows the card when a tap settles it (GENU-102): «Напоминание создано» → «Напоминание
        # отменено». Kept in the state so a tap decided without a model can edit the post's message.
        acts_now = (acts if tpl.name in ("confirm", "screen_offer") else data.get("actions")) or []
        cap = {a["id"]: str(a.get("after") or (words.get("cancelled_by_you") if a.get("kind") == "no" or a["id"] == "undo"
                                               else ""))[:60] for a in acts_now}
        cap = {k: v for k, v in cap.items() if v}
        if cap:
            state["cap"] = cap
    if state is not None:
        encoded = json.dumps(state, ensure_ascii=False, separators=(",", ":"))
        size = len(encoded.encode("utf-8"))
        if size > MAX_STATE_BYTES:
            return bad([f"data is {size} bytes as the widget's state, at most {MAX_STATE_BYTES}: shorten labels and "
                        "details, or drop items"])
        out["public_data"] = encoded
    html = H.page(body, css, script)
    size = len(html.encode("utf-8"))
    if size > MAX_HTML_BYTES:
        detail = f"the widget is {size} bytes, at most {MAX_HTML_BYTES}: less data (fewer rows or lines)"
        rows = data.get("items") if tpl.name in ("list", "cards") else None
        if isinstance(rows, list) and len(rows) > 1:
            fit = max(1, int(len(rows) * (MAX_HTML_BYTES - 1024) / size))
            detail = (f"the widget is {size} bytes, at most {MAX_HTML_BYTES}: about {fit} of the {len(rows)} rows fit "
                      "with these links and lines. Keep the first ones and put how many are left in more, or shorten "
                      "subtitles and details (long route links take the most room)")
        return {"ok": False, "error": "too_large", "template": tpl.name, "detail": detail}
    out["html"] = html
    if use_markdown:
        out["caption"] = markdown
    elif tpl.default_caption is not None:
        out["caption"] = final_caption
    elif tpl.live:
        default = data.get("title") or data.get("question")
        if tpl.name == "choice":
            default = data["question"] + " " + " · ".join(f"{i + 1}) {o['label']}" for i, o in enumerate(data["options"]))
        out["caption"] = str(caption or "").strip() or default
    else:
        out["caption"] = str(caption).strip()
    out["text_fallback"] = tpl.text(data, words)
    return out


# MARK: tools


def _attach(result, extra: dict, failed_extra: dict):
    """Adds the template fields to a relay_widget_post result (a JSON string or a multimodal dict); a failed post gets
    only ``failed_extra`` (no update or tap hints for a post that does not exist)."""
    if isinstance(result, dict) and result.get("_multimodal"):
        try:
            summary = json.loads(result.get("text_summary") or "{}")
        except ValueError:
            summary = {}
        summary.update(extra if summary.get("ok") else failed_extra)
        text = json.dumps(summary, ensure_ascii=False)
        content = list(result.get("content") or [])
        if content and content[0].get("type") == "text":
            tail = content[0]["text"].split("\n\n", 1)
            content[0] = {"type": "text", "text": text + ("\n\n" + tail[1] if len(tail) > 1 else "")}
        return dict(result, text_summary=text, content=content)
    try:
        parsed = json.loads(result)
    except (TypeError, ValueError):
        return result
    parsed.update(extra if parsed.get("ok") else failed_extra)
    return json.dumps(parsed, ensure_ascii=False)


# A person's message always needs a written reply: Hermes turns a bare [SILENT] on a human turn into a "returned only
# a silence marker" error in the chat (gateway/response_filters.py silence_allowed), and an empty reply into a "no
# response" one. [SILENT] is only for injected turns (widget taps, app tells). The reply is the answer itself, not a
# line about the card (GENU-005).
TEMPLATE_NOTE = ("The card is posted and was checked by the template's gate: no need to read it back "
                 "(relay_widget_state) or to look again. Your reply is the answer in a sentence (or nothing more than "
                 "a fact the card lacks, a source or a caveat), never the card's rows, caption or buttons again. Not a "
                 "bare [SILENT]: on the person's message Hermes posts an error in its place.")


def _preview(built: dict, width: int | None):
    from . import snapshots
    job = {"kind": "tg_widget", "themes": ["light", "dark"], "scale": 2,
           "tg": {"html": built["html"], "public_data": built.get("public_data"), "chat_data": built.get("chat_data"),
                  "width": int(width or snapshots.CHAT_BUBBLE_WIDTH), "height": 0}}
    report = snapshots.run_mac_render(job)
    image = report.pop("image_base64", None)
    mime = report.pop("image_mime", "image/png")
    items = report.get("items") or []
    errors = sorted({e for i in items for e in (i.get("errors") or [])})
    if any(i.get("clipped") for i in items):
        errors.append(f"the widget is taller than {MAX_HEIGHT_PX} px and is cut off: less data")
    summary = {"ok": bool(report.get("ok")) and not errors, "template": built["template"], "preview": True,
               "posted": False, "caption": built["caption"], "text_fallback": built["text_fallback"],
               "rendered_on": "mac", "errors": errors or None,
               "heights": [i.get("content_height") or i.get("height") for i in items] or None,
               "guidance": "A preview on this Mac (WebKit, close to the phone's look). Nothing was posted: call "
                           "again without preview to post it."}
    if not report.get("ok"):
        summary.update({"error": report.get("error"), "detail": report.get("detail")})
    text = json.dumps({k: v for k, v in summary.items() if v is not None}, ensure_ascii=False)
    if not image:
        return text
    return {"_multimodal": True, "text_summary": text,
            "content": [{"type": "text", "text": text + "\n\nThe preview (light and dark) is attached."},
                        {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{image}"}}]}


def _update(tpl: Template, post_id: str, data) -> str:
    """Changes a posted template widget in place: a live template's whole data, or closes another's buttons."""
    from . import widgets
    ctx, error = widgets._context()
    if error:
        return json.dumps(error)
    base, token, _, _ = ctx
    current, problem = widgets._read_state(base, token, post_id)
    if problem:
        return json.dumps(problem, ensure_ascii=False)
    old = _json(current.get("public_data")) or {}
    if isinstance(data, str):
        data = _json(data) or data
    if not isinstance(data, dict):
        return json.dumps({"ok": False, "error": "bad_data", "errors": ["data must be an object"]})
    update = {"post_id": post_id, "if_update_at": current.get("update_at")}
    if not tpl.live:
        if old.get("tpl") != "actions" or not set(data) <= {"closed", "done"} or not data:
            return json.dumps({"ok": False, "error": "not_live", "template": tpl.name,
                               "detail": f"{tpl.name} is drawn once and is already in the chat as you posted it: do not post "
                                         "the same card again. Post a new one only when its content changes (a list "
                                         "shows all its rows and pages them itself); a corrected card goes with replace: "
                                         f"\"{post_id}\", which deletes this one. In place you can only close its "
                                         "buttons: data {\"closed\": \"<why>\"} (or {\"done\": \"<id>\"})."})
        if data.get("done") is not None and data["done"] not in (old.get("a") or []):
            return json.dumps({"ok": False, "error": "bad_data", "errors": [f"data.done: not one of {old.get('a')}"]})
        new = dict(old, **{k: (str(v)[:60] if v is not None else None) for k, v in data.items()})
        if old.get("so") and data.get("done") in ("add", "no") and old.get("done") is None:  # answered in words
            from . import _target, screen_offers
            screen_offers.record_answer(old["so"], _target()[0], "added" if data["done"] == "add" else "declined")
        # Closing an offer (closed) records nothing: it is not a decline.
        update["public_data"] = json.dumps(new, ensure_ascii=False, separators=(",", ":"))
        answer = json.loads(widgets.relay_widget_update(update))
        settled = (old.get("cap") or {}).get(data.get("done")) if data.get("done") is not None else None
        if answer.get("ok") and (settled or data.get("closed")):
            from . import relay_send
            relay_send.set_caption(post_id, settled or str(data["closed"]))
        return json.dumps(dict(answer, template=tpl.name), ensure_ascii=False)
    if tpl.name == "quick_replies" and old.get("tpl") == "choice" and old.get("y") == "k":
        if old.get("c") is not None and "chosen" not in data:
            data = dict(data, chosen=old["c"])
        built = build(tpl.name, data)
        if not built["ok"]:
            return json.dumps(built, ensure_ascii=False)
        update["public_data"] = built["public_data"]
        answer = json.loads(widgets.relay_widget_update(update))
        return json.dumps(dict(answer, template=tpl.name), ensure_ascii=False)
    if old.get("tpl") != tpl.name:
        return json.dumps({"ok": False, "error": "not_this_template",
                           "detail": f"post {post_id} is not a {tpl.name} template widget "
                                     f"({old.get('tpl') or 'a custom widget'}): post a new one"})
    if tpl.name == "choice" and old.get("m") == "poll" and "votes" not in data:
        data = dict(data, votes=old.get("v") or {})
    if tpl.name == "choice" and old.get("c") is not None and "chosen" not in data and old.get("m") != "poll":
        data = dict(data, chosen=old["c"])
    built = build(tpl.name, data)
    if not built["ok"]:
        return json.dumps(built, ensure_ascii=False)
    state = json.loads(built["public_data"])
    if tpl.name == "progress" and old.get("done") is not None and state.get("acts"):
        state["done"] = old["done"]  # a Stop already tapped stays tapped
    update["public_data"] = json.dumps(state, ensure_ascii=False, separators=(",", ":"))
    if built.get("queries"):
        update["queries"] = built["queries"]
    answer = json.loads(widgets.relay_widget_update(update))
    answer.update({"template": tpl.name, "text_fallback": built["text_fallback"]})
    if answer.get("error") == "stale":
        answer["detail"] = "the widget changed meanwhile (a vote or a tap): call relay_widget_template with post_id again"
    return json.dumps(answer, ensure_ascii=False)


def relay_widget_template(args: dict, **kw):
    try:
        return _relay_widget_template(args, **kw)
    except Exception as e:  # a template bug answers as an error, never a raised tool call
        import logging
        logging.getLogger(__name__).warning("relay_widget_template failed: %s", e, exc_info=True)
        return json.dumps({"ok": False, "error": "template_failed", "detail": f"{type(e).__name__}: {str(e)[:200]}. "
                           "Nothing was posted; simplify the data or answer in text."})


def resolve_name(args: dict) -> tuple[str, str | None]:
    """(template name, problem): ``name`` (a template, or an intent given as a name) or ``intent`` (a turn type or a
    presentation: act-done, receipt, clarify, data-lookup...)."""
    name = str(args.get("name") or "").strip()
    intent = str(args.get("intent") or "").strip().lower().replace(" ", "-")
    if name in TEMPLATES:
        return name, None
    for key in (name.lower().replace(" ", "-"), intent):
        if key and key in G.INTENTS:
            return G.INTENTS[key], None
        if key and key.replace("-", "_") in TEMPLATES:
            return key.replace("-", "_"), None
    # An explicit card request can carry a turn type whose default
    # presentation is prose. Choose the renderer from the supplied data.
    data = args.get("data")
    if not name and isinstance(data, dict) and (data.get("sections") or data.get("steps")):
        from .genui_hints import guide_data
        if not intent or guide_data().get("turn_types", {}).get(intent) == ["text"]:
            return "accordion", None
    if not name and not intent:
        return "", "name or intent is required"
    near = difflib.get_close_matches(name or intent, list(TEMPLATES) + list(G.INTENTS), n=1)
    return "", (f"no template or intent {name or intent!r}" + (f"; did you mean {near[0]}?" if near else ""))


def _relay_widget_template(args: dict, **kw):
    args = dict(args or {})
    name, problem = resolve_name(args)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem, "intents": INTENT_LINE,
                           "templates": catalogue()}, ensure_ascii=False)
    tpl = TEMPLATES.get(name)
    if "data" not in args:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "data is required",
                           **(describe(tpl) if tpl else {})}, ensure_ascii=False)
    post_id = str(args.get("post_id") or "").strip()
    if args.get("markdown") is not None and (post_id or name == "screen_offer"):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "Use markdown when creating a new chat card."})
    if post_id:
        if not re.fullmatch(r"[A-Za-z0-9]{26}", post_id):
            return json.dumps({"ok": False, "error": "bad_args", "detail": "post_id is the widget's post id"})
        return _update(tpl, post_id, args["data"])
    if name == "screen_offer" and isinstance(args["data"], dict) and args["data"].get("answer"):
        return _offer_answer(str(args["data"]["answer"]))
    built = build(name, args["data"], args.get("caption"), markdown=args.get("markdown"))
    if name == "steps" and not built["ok"] and built.get("error") == "bad_data":
        # A disclosure can fit a long guide without dropping a single
        # detail. The alternate schema rejects actions and unknown fields.
        errors = built.get("errors", [])
        if errors and all("characters, at most" in e or "px tall" in e for e in errors):
            alt = build("accordion", args["data"], args.get("caption"), markdown=args.get("markdown"))
            if alt["ok"]:
                name, built = "accordion", alt
                tpl = TEMPLATES[name]
    if not built["ok"]:
        return json.dumps(built, ensure_ascii=False)
    if args.get("preview"):
        return _preview(built, None)
    if name == "screen_offer":
        return _post_offer(built, args)
    from . import widgets
    # The same card twice in a row (the owner saw a list posted twice: the model posted it, tried to change it in place,
    # was refused not_live and posted it again): the second call answers with the first post, nothing is posted.
    # A replace (a corrected card in place of an earlier one) is never held back: it is meant to post, then delete.
    same = None if str(args.get("replace") or "").strip() else _recent_same(name, built, args)
    if same:
        _remember_caption(json.dumps({"post_id": same}), built["caption"], args)
        return json.dumps({"ok": True, "post_id": same, "template": name, "already_posted": True,
                           "note": "This exact card is already in the chat (posted a moment ago): nothing was posted "
                                   "again. Your reply is the answer in a sentence."}, ensure_ascii=False)
    post_args = {"html": built["html"], "caption": built["caption"]}
    if args.get("markdown") is not None:
        post_args["markdown"] = args["markdown"]
        if not args.get("caption"):
            post_args.pop("caption")
    for key in ("public_data", "chat_data", "allow_queries", "queries"):
        if key in built:
            post_args[key] = built[key]
    for key in ("root_id", "thread", "snapshot", "replace"):
        if key in args:
            post_args[key] = args[key]
    # Latency (docs/relay-inline-widgets.md §8.6): a template card is checked by its gate and drawn by a renderer QA'd
    # on devices, so it does not wait for the phone's report (up to 8 s when the phone is away) nor for a picture,
    # unless asked (snapshot: true) or the card carries a picture of its own that may need looking at.
    if not _has_image(name, args["data"]):  # even when asked: the picture cost 3-8 s a card (GENU-006)
        post_args["snapshot"] = False
        post_args["_report"] = False
    result = widgets.relay_widget_post(post_args, **kw)
    _forget_replaced(result)
    _remember_post(name, built, args, result)
    _remember_caption(result, built["caption"], args)
    extra = {"template": name, "text_fallback": built["text_fallback"], "note": TEMPLATE_NOTES.get(name, TEMPLATE_NOTE)}
    if built.get("hidden"):
        extra["hidden"] = built["hidden"]
        extra["note"] = built["hidden_note"] + " " + extra["note"]
    if name == "list":
        extra["count"] = G.list_count(args["data"])
        extra["note"] = (f"The list stands for {extra['count']} records (its rows and more): if your text gives a "
                         "number, give this one. " + extra["note"])
    if TEMPLATES[name].live:
        extra["update"] = (f"change it in place: relay_widget_template(name='{name}', post_id=<post_id>, data=<the "
                           "whole new data>)")
    if built.get("queries", {}).get("mode") == "chat":
        extra["on_tap"] = TAP_NOTES.get(name) or (
            "a tap comes into this chat as a [relay_widget] message (choice:<id> or act:<id>); the card already shows "
            "it as chosen: act on the answer. If they answer in text instead, close it: "
            f"relay_widget_template(name='{name}', post_id=<post_id>, data="
            + ("<same data + closed: 'Answered in the chat'>)" if name in ("choice", "quick_replies")
               else "{closed: 'Answered in the chat'})"))
    return _attach(result, extra, {"template": name, "text_fallback": built["text_fallback"]})


# The cards posted in the last minutes, by where they went and what they show: (target, thread, digest) -> (post id,
# when). A card the same as one posted there within SAME_CARD_S is not posted again.
SAME_CARD_S = 600
_RECENT_POSTS: dict[tuple, tuple[str, float]] = {}
_RECENT_LOCK = threading.Lock()


def _card_key(name, built, args):
    """Where the card goes and what it shows: the turn's person and topic (the session key: one per thread, so two
    threads of a DM never share a key), the explicit root/thread args, the card's page and caption."""
    try:
        from . import screen_offers
        person, topic = screen_offers._where()
    except Exception:
        person, topic = "", ""
    digest = hashlib.sha256((name + "\0" + built["html"] + "\0" + str(built.get("caption") or "") + "\0" + str(args.get("markdown") or "")).encode("utf-8")).hexdigest()
    return (person, topic, str(args.get("root_id") or ""), str(args.get("thread")), digest)


def _dedupe_kind(built) -> bool:
    """Only a static card is held back: a card with buttons that answer (actions, choice, progress) is posted again
    (the first may have been tapped or closed meanwhile)."""
    state = _json(built.get("public_data")) if built.get("public_data") else None
    return not state or state.get("tpl") == "rows"


def _recent_same(name, built, args) -> str | None:
    if not _dedupe_kind(built):
        return None
    key = _card_key(name, built, args)
    now = time.time()
    with _RECENT_LOCK:
        for k in [k for k, (_, t) in _RECENT_POSTS.items() if now - t > SAME_CARD_S]:
            _RECENT_POSTS.pop(k, None)
        hit = _RECENT_POSTS.get(key)
    return hit[0] if hit else None


def _remember_post(name, built, args, result):
    try:
        post_id = json.loads(result).get("post_id") if isinstance(result, str) else (result or {}).get("post_id")
    except (TypeError, ValueError, AttributeError):
        post_id = None
    if post_id and _dedupe_kind(built):
        with _RECENT_LOCK:
            _RECENT_POSTS[_card_key(name, built, args)] = (str(post_id), time.time())
            if len(_RECENT_POSTS) > 500:
                for k in sorted(_RECENT_POSTS, key=lambda k: _RECENT_POSTS[k][1])[:250]:
                    _RECENT_POSTS.pop(k, None)


def _forget_replaced(result):
    """A card deleted by ``replace`` is no longer in the chat: the guard must not answer «already posted» with it."""
    try:
        gone = json.loads(result).get("replaced") if isinstance(result, str) else (result or {}).get("replaced")
    except (TypeError, ValueError, AttributeError):
        gone = None
    if gone:
        with _RECENT_LOCK:
            for k in [k for k, (pid, _) in _RECENT_POSTS.items() if pid == str(gone)]:
                _RECENT_POSTS.pop(k, None)


# GENU-105: the caption a model wrote for a card this turn, to compare with the turn's reply when it ends.
_TURN_CAPTIONS: dict[str, list[tuple[str, str, str]]] = {}
_TURN_LOCK = threading.Lock()


def _remember_caption(result, caption: str, args: dict) -> None:
    try:
        model_caption = str(args.get("caption") or "").strip()
        data = args.get("data") if isinstance(args.get("data"), dict) else {}
        title = str(data.get("title") or data.get("question") or "").strip()
        parsed = json.loads(result) if isinstance(result, str) else (result or {})
        if isinstance(parsed, dict) and "text_summary" in parsed:
            parsed = json.loads(parsed["text_summary"] or "{}")
        if not (model_caption and title and caption == model_caption and parsed.get("post_id")):
            return
        from . import screen_offers
        topic = screen_offers._where()[1]
        with _TURN_LOCK:
            _TURN_CAPTIONS.setdefault(topic, []).append((parsed["post_id"], model_caption, title))
    except Exception as e:
        logger.info("relay_browser: caption memo failed: %s", e)


def _words(text: str) -> set[str]:
    # 5-letter stems: Russian endings change between a caption and a reply («виджета» / «виджетов»)
    return {w[:5] for w in re.findall(r"[\wё]+", str(text or "").lower()) if len(w) > 2 or w.isdigit()}


def caption_repeats_reply(caption: str, reply: str) -> bool:
    """The reply says what the caption says (most of the caption's words are in it)."""
    cap = _words(caption)
    return len(cap) >= 3 and len(cap & _words(reply)) / len(cap) >= 0.7


def on_turn_end(assistant_response=None, **_kw):
    """``post_llm_call``: a card's caption that the reply repeats becomes the card's title (GENU-105: the person reads
    the sentence once); a screen offer waiting for this turn's reply is released (GENU-112)."""
    try:
        from . import relay_send, screen_offers
        topic = screen_offers._where()[1]
        reply = assistant_response if isinstance(assistant_response, str) else ""
        screen_offers.reply_ready(topic, reply)
        with _TURN_LOCK:
            cards = _TURN_CAPTIONS.pop(topic, [])
        for post_id, caption, title in cards:
            if reply and caption_repeats_reply(caption, reply):
                relay_send.set_caption(post_id, title)
    except Exception as e:
        logger.info("relay_browser: turn end for cards failed: %s", e)
    return None


def _post_offer(built: dict, args: dict) -> str:
    """A screen offer: refused when it was already offered in the topic, declined, or is on the screen already;
    otherwise posted right after the turn's reply (the answer first), and remembered for the topic."""
    from . import screen_offers
    data = json.loads(built["public_data"])
    key = data["so"]
    refused = screen_offers.check(G.normalize("screen_offer", copy.deepcopy(args["data"]))[0])
    if refused:
        return json.dumps(dict(refused, template="screen_offer", posted=False), ensure_ascii=False)
    post_args = {"html": built["html"], "caption": built["caption"], "public_data": built["public_data"],
                 "allow_queries": True, "queries": built["queries"]}
    for k in ("root_id", "thread"):
        if k in args:
            post_args[k] = args[k]
    screen_offers.record_offer(key)
    screen_offers.post_after_reply(post_args, key)
    return json.dumps({"ok": True, "template": "screen_offer", "key": key, "caption": built["caption"],
                       "posted": "right after your reply", "note": TEMPLATE_NOTES["screen_offer"],
                       "on_tap": TAP_NOTES["screen_offer"]}, ensure_ascii=False)


def _offer_answer(answer: str) -> str:
    """The person answered the topic's offer in words: mark the card and remember (add | no)."""
    from . import _target, screen_offers
    answer = {"yes": "add", "да": "add", "add": "add", "no": "no", "нет": "no", "decline": "no"}.get(
        answer.strip().lower(), answer.strip().lower())
    if answer not in ("add", "no"):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "answer is add or no"})
    offer = screen_offers.topic_offer()
    if not offer:
        return json.dumps({"ok": False, "error": "no_offer", "detail": "no screen offer in this topic"})
    screen_offers.record_answer(offer["key"], _target()[0], "added" if answer == "add" else "declined")
    out = {"ok": True, "key": offer["key"], "recorded": "added" if answer == "add" else "declined"}
    if offer.get("post"):
        marked = json.loads(_update(TEMPLATES["screen_offer"], offer["post"], {"done": answer}))
        out["card"] = "marked" if marked.get("ok") else marked.get("error")
    out["next"] = ("put it on their screen now (relay_hub_post with an end, or relay_home_widget_post), then a receipt"
                   if answer == "add" else "nothing more about it")
    return json.dumps(out, ensure_ascii=False)


def _has_image(name: str, data) -> bool:
    if not isinstance(data, dict):
        return False
    return bool(data.get("image") or any(isinstance(data.get(k), dict) and data[k].get("image")
                                         for k in ("before", "after")))


def catalogue() -> list[dict]:
    return [{"name": t.name, "shows": t.summary, "use_for": t.use, "not_for": t.avoid, "live": t.live,
             "fields": t.hint} for t in TEMPLATES.values()]


def describe(tpl: Template) -> dict:
    out = {"template": tpl.name, "shows": tpl.summary, "use_for": tpl.use, "not_for": tpl.avoid,
           "live": tpl.live, "schema": compact_schema(tpl.schema), "example": tpl.example,
           "common": "title, note, note_tone, lang and actions (up to 2 buttons) are optional on most templates; "
                     "! marks a required field"}
    if not tpl.live and tpl.default_caption is None:
        out["example_caption"] = EXAMPLE_CAPTIONS.get(tpl.name)
    return out


def relay_widget_templates(args: dict, **_kw):
    args = dict(args or {})
    if not (args.get("name") or args.get("intent")):
        return json.dumps({"ok": True, "intents": INTENT_LINE, "templates": catalogue(),
                           "next": "relay_widget_templates(name or intent) for one template's schema and example data; "
                                   "relay_widget_template(intent, data, caption) to post"}, ensure_ascii=False)
    name, problem = resolve_name(args)
    if problem:
        return json.dumps({"ok": False, "error": "unknown_template", "detail": problem}, ensure_ascii=False)
    return json.dumps(dict({"ok": True}, **describe(TEMPLATES[name])), ensure_ascii=False)


# What the model reads when it first meets the tool (tool_describe): the decision first, then the shapes.
INTENT_LINE = ("act-done→receipt · act-high→confirm · failure→error · process-status→status · task→progress · "
               "data-lookup→list · object/metric→details · discover→compare · numbers→chart · clarify→choice or "
               "quick_replies · proactive→proactive · screen-offer→screen_offer · guide→steps · change→diff · "
               "layout→before_after · pipeline→flow · protocol→sequence")
TEMPLATE_NOTES = {
    "accordion": "Posted. Taps expand the details locally. Keep the answer short without repeating those details.",
    "receipt": "Posted (no need to read it back). Your reply is the answer in a sentence («Напомню сегодня в 23:30»), "
               "not the receipt's rows again.",
    "confirm": "Posted (no need to read it back): end your turn in a few words (not the card again). Do not do the action "
               "yet: a tap comes back as [relay_widget] … act:confirm (do exactly that, then post a receipt) or "
               "act:cancel (do nothing, say so). Never [SILENT] to the person's message.",
    "screen_offer": "The card goes out right after your reply: your reply is the answer itself (the value, the "
                    "fact), not a word about the card. On act:add or a yes in words put it on their screen "
                    "(relay_hub_post with expires_in or permanent, or relay_home_widget_post) and confirm with a "
                    "receipt; a yes in words first: relay_widget_template(name='screen_offer', data={answer: 'add'}); "
                    "a no in words: data={answer: 'no'}. Do not offer again in this topic.",
}
TAP_NOTES = {
    "confirm": "a tap comes into this chat as [relay_widget] … act:confirm or act:cancel; the card already shows the "
               "answer and takes no more taps. If they answer in text, close it: relay_widget_template(name='confirm', "
               "post_id=<post_id>, data={closed: 'Ответ в чате'}) and act on their words only if they clearly confirm "
               "these exact parameters.",
    "screen_offer": "a tap comes as [relay_widget] … act:add (put it on the screen now) or act:no (remembered: it is not "
                    "offered again). An answer in words: relay_widget_template(name='screen_offer', data={answer: "
                    "'add' | 'no'}) marks the card and remembers it.",
}

def _tool_texts() -> None:
    """The tool's guidance and schemas, from the templates registered so far (again once widget_genui has added its
    templates, when it was imported first)."""
    global TEMPLATE_GUIDANCE, SCHEMAS
    TEMPLATE_GUIDANCE = (
        "For expandable details use accordion. The markdown argument supplies the message text, so caption "
        "is optional with markdown. Pick by the turn, then fill data: no HTML from you. " + INTENT_LINE + ". Text, no widget: small talk, a simple "
        "fact, a short explanation, a conclusion from numbers (say it, numbers in words), anything sensitive (a human "
        "answer first). Rules: every value comes from your tools or the person; after a change a receipt with the real "
        "values; before money, sending to other people or anything irreversible a confirm, then act only on the "
        "act:confirm tap; a finite set of 2-5 options is a choice (or quick_replies for short answers), not a typed "
        "question; a failure says what did not happen and what next. One widget per reply. The caption of a data or "
        "explanation card is your conclusion in one sentence; action cards (receipt, confirm, error, status, "
        "proactive, offers, quick replies) need none. Your reply is the answer, never the card's rows or buttons "
        "again, and not a bare [SILENT]. Messages to other people only through relay_message_send. "
        "Relay does not render markdown tables. Templates: "
        + " ".join(f"{t.name}: {t.summary} [{t.hint}]." for t in TEMPLATES.values())
        + " relay_widget_templates(name) gives a template's exact schema and an example; wrong data posts nothing and "
        "comes back with the errors, the schema and an example: fix it and call again (after two failed tries, answer in "
        "text). preview: true renders on your Mac without posting. Custom HTML (relay_widget_post) only when no template "
        "fits.")

    SCHEMAS = {
        "relay_widget_template": _schema(
            "relay_widget_template",
            "Post a chat card: receipt, confirm, choice, list, compare, chart, status, error. "
            "Relay does not render markdown tables: tables, charts, steps and diagrams go through this too. "
            + TEMPLATE_GUIDANCE,
            {"intent": {"type": "string", "description": "What the turn is, e.g. act-done, act-high, failure, "
                                                         "process-status, data-lookup, discover, clarify, proactive, "
                                                         "screen-offer (or a template name): picks the template"},
             "name": {"type": "string", "enum": list(TEMPLATES), "description": "The template (instead of intent)"},
             "data": {"type": "object", "description": "The template's data (relay_widget_templates(name) shows its "
                                                       "schema and an example)"},
             "markdown": {"type": "string", "description": "Fixed Markdown above this card in the same post. For long application text pass the full text here."},
             "caption": {"type": "string", "description": "Your answer or conclusion in one sentence, shown under the card "
                                                          "and in clients without widgets (required for explanation "
                                                          "templates; action cards make one from their data)"},
             "preview": {"type": "boolean", "description": "Render on your Mac and return the picture; post nothing"},
             "post_id": {"type": "string", "description": "Change this posted card in place: progress, choice or "
                                                          "quick_replies with the whole new data; any other only {closed}"},
             "root_id": {"type": "string", "description": "Post into this thread (default: where your replies go)"},
             "replace": {"type": "string", "description": "The post_id of your earlier card in this chat that this "
                                                      "one corrects: it is deleted once this one is up (not for screen_offer)"},
             "thread": {"type": "boolean", "description": "false: post in the chat itself"},
             "snapshot": {"type": "boolean", "description": "Attach a picture of the posted card (default: only for "
                                                           "cards with an image; the gate checks the rest)"}},
            ["data"]),
        "relay_widget_templates": _schema(
            "relay_widget_templates",
            "The chat card templates (receipt, confirm, list, compare, chart, steps…): without name, the list; with name "
            "or intent, its data schema, example data and an example caption for relay_widget_template.",
            {"name": {"type": "string", "description": "One template's name for its schema and example"},
             "intent": {"type": "string", "description": "Or the turn type (act-done, discover…)"}}, []),
    }


_tool_texts()

# MARK: the turn hint (pre_llm_call)

# The template tools are deferred (only an 80-character catalog line is in view), so a request to see or compare
# something gets one short line beside the turn that names them. Only for such requests, never for other turns.
SHOW_RE = re.compile(
    r"\b(show (me|us)\b(?! (the |a |an )?(pr|pull request|issue|page|site|website|link|url|file)s?\b)|draw (me|us|a "
    r"(diagram|chart|picture|sketch))|sketch (it|this|that|out)|visuali[sz]e|visually|side by side|before and after|"
    r"(compare|comparison of)\b.{0,80}\b(vs\.?|versus|and|with|or)\b|what (has )?changed|what did you change|"
    r"how does .{1,60} work|(help (me|us)|how (do|can|should) (i|we)|how to) (set ?up|install|configure|connect|"
    r"enable|migrate|deploy|reset)(s|ing)?\b|walk (me|us) through|step by step|guide me)|"
    r"(?<![а-яё])(покажи(те)?|нарисуй(те)?|наглядно|визуально|сравни(те)?|что изменилось|что ты изменил|"
    r"как работает|бок о бок|как настроить|как установить|как подключить|пошагово|по шагам|"
    r"проведи меня|посчита(й|йте)|рассчита(й|йте)|сколько будет|калькулятор|вклад|кредит|ипотек|"
    r"рассрочк|процент)(?![а-яё])|"
    r"\b(calculate|calculator|how much (will|would)|deposit|loan|mortgage|interest|monthly payment|"
    r"what-?if|break-?even)\b", re.I)

SHOW_HINT = (
    "[relay_widgets] If a picture explains this better than words, relay_widget_template posts a native chat card "
    "from your data (no code): before_after for what changed in a layout or list, diff for code or settings, compare "
    "for options side by side, sequence or flow for how parts work together, chart for numbers, steps for a guide "
    "(how do I…, set up…, walk me through…: post the usual steps now with current on the step they are at, then ask "
    "what differs). To explain how something works, show it in the chat; do not run a live demo in their browser "
    "unless they ask for one. A short 'how does X work' or 'briefly' stays text, and code goes in a native ``` "
    "block. Its caption is your conclusion; your reply adds only what the card lacks; never [SILENT] to their message (it posts an error).")

# Turns the plugin injects (a widget tap, an app tell, a task or browser event) open with one of these. They may stay
# silent and carry their own [SILENT] guidance; a caption or tap data matching SHOW_RE must not add the hint there.
INJECTED_PREFIXES = ("[relay_widget]", "[relay_app]", "[relay_task]", "[relay_browser]")


def on_llm_call(user_message=None, platform: str = "", parent_session_id=None, **_kw):
    """``pre_llm_call``: the hint, for a turn that asks to see, show or compare something in a Relay chat (never in
    a subagent, whose reply goes to its parent, not to the person)."""
    try:
        from . import _session
        where = platform or _session("HERMES_SESSION_PLATFORM")
        if where == "subagent" or parent_session_id:
            return None
        if where not in ("mattermost", "", "cli"):
            return None
        text = user_message if isinstance(user_message, str) else ""
        if not text or len(text) > 4000 or text.lstrip().startswith(INJECTED_PREFIXES) or not SHOW_RE.search(text):
            return None
        from . import _target
        _, _, problem = _target()
        if problem:
            return None
        return {"context": SHOW_HINT}
    except Exception:
        return None


TOOLS = (
    ("relay_widget_template", relay_widget_template, "🧱"),
    ("relay_widget_templates", relay_widget_templates, "📚"),
)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMAS[name], handler=handler, emoji=emoji)
    ctx.register_hook("pre_llm_call", on_llm_call)
    ctx.register_hook("post_llm_call", on_turn_end)
