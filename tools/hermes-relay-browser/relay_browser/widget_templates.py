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
import io
import json
import math
import re
import time
import urllib.request
from pathlib import Path

from . import _schema
from . import widget_template_html as H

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
ACTIONS = ARR(OBJ({"id": ID, "label": S(24)}, ["id", "label"]), 1, 2,
              description="up to 2 buttons under the widget (the first is the main one): a tap comes to you in this "
                          "chat as act:<id> and the buttons show what was tapped")
IMAGE = S(4_000_000, description="an image: a data: URI (PNG/JPEG/GIF/WebP), an http(s) URL (fetched now), or a file "
                                 "path relative to $HERMES_HOME/relay_widgets/; shrunk to fit the widget")
def _req(schema: dict) -> dict:
    return dict(schema, _required=True)
CARD = OBJ({"title": _req(S(60)), "subtitle": S(80), "detail": S(120, description="a short line under the subtitle"),
            "image": IMAGE, "value": VALUE, "unit": S(8, description="a unit for value, e.g. ₽ or a year"),
            "badge": S(24, description="a short tag, e.g. 'Best value' or '-15%'"), "tone": ENUM(["ok", "warn", "bad", "neutral"]),
            "url": S(256, description="http(s) link opened when the card is tapped")}, ["title"])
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
        h += 50 * len(data.get("inputs") or []) + 36 * len(data.get("toggles") or []) + 42
    elif name == "progress":
        h += 8 + 21 * _lines(data["title"], 22) + 40 + (20 * _lines(data.get("current"), 36) if data.get("current") else 0)
        h += 22 * len(data.get("items") or []) + 24
    elif name == "choice":
        h += 22 * _lines(data["question"], 30) + 8
        h += sum(6 + max(44, 20 + 20 * _lines(o["label"], 30) + (17 * _lines(o.get("detail"), 36) if o.get("detail") else 0))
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


def _check_common(data) -> list[str]:
    return _check_ids(data.get("actions") or [], "data.actions")


# MARK: calculator expressions (validated here, run in the widget's QuickJS; no eval on the server)

_EXPR_TOKEN = re.compile(r"\s*(?:(\d+(?:\.\d+)?)|([A-Za-z_][A-Za-z0-9_]*)|(>=|<=|==|!=|&&|\|\||[+\-*/%^()?:,<>!]))")
_CALC_FUNCS = {
    "min": lambda *a: min(a), "max": lambda *a: max(a), "abs": abs,
    "round": lambda x, n=0: (math.floor(x * 10 ** int(n) + 0.5) / 10 ** int(n)) if x >= 0
    else -(math.floor(-x * 10 ** int(n) + 0.5) / 10 ** int(n)),
    "floor": math.floor, "ceil": math.ceil, "pow": lambda a, b: a ** b if a >= 0 or float(b).is_integer() else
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
            return v ** self.power()
        return v

    def primary(self):
        kind, val = self.peek()
        if kind == "num":
            self.take()
            return float(val) if "." in val else int(val)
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
    for i, item in enumerate(data["items"]):
        url = item.get("url")
        if url and not re.match(r"^https?://", url):
            errors.append(f"data.items[{i}].url: http:// or https:// only")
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
     "link": OBJ({"label": S(30), "url": S(256, description="https:// only")}, ["label", "url"])},
    {"title": "Build 1.0.8 (412)", "subtitle": "Relay iOS", "status": {"text": "Ready to test", "tone": "ok"},
     "rows": [{"label": "Branch", "value": "relay/agent-browser"}, {"label": "Size", "value": "48.2 MB"},
              {"label": "Uploaded", "value": "Today 10:31"}]},
    H.render_details, H.text_details,
    check=lambda d: (["data.link.url: https:// only"] if d.get("link") and not d["link"]["url"].startswith("https://")
                     else []) + (["data.link and data.actions: one or the other"] if d.get("link") and d.get("actions")
                                 else []) + (["data.trend: needs value (the main number it belongs to)"]
                                             if d.get("trend") and d.get("value") is None else [])
                    + (["data.trend: needs at least two numbers"]
                       if d.get("trend") and sum(v is not None for v in d["trend"]) < 2 else []),
    hint="title, value?, status? {text, tone}, rows [{label, value}]"))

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
    H.render_calculator, H.text_calculator, check=_check_calculator,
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
    "before_after": "Notes moved into the app list and Water is new; Weather now spans the row.",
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
    """(data URI, (width, height) or None, error): a data: URI, an http(s) URL (fetched now) or a workspace file."""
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
    if value.startswith(("http://", "https://")):
        try:
            req = urllib.request.Request(value, headers={"User-Agent": "relay-widget-template/1"})
            with urllib.request.urlopen(req, timeout=15) as resp:
                raw = resp.read(8 * 1024 * 1024 + 1)
        except Exception as e:
            return None, None, f"cannot fetch the image: {str(e)[:120]}"
        if len(raw) > 8 * 1024 * 1024:
            return None, None, "the image is over 8 MB"
        return _shrink(raw, budget, max_width)
    if value.startswith(("file:", "~", "/")):
        return None, None, ("an image is a data: URI, an http(s) URL, or a path relative to "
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
    if not m or state.get("done") is not None or state.get("closed"):
        return None
    if state["tpl"] == "actions" and m.group(1) not in (state.get("a") or []):
        return None
    if state["tpl"] == "progress" and (m.group(1) not in (state.get("acts") or [])
                                       or state.get("s") in ("done", "failed")):
        return None
    state["done"] = m.group(1)
    return None, {"public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":"))}


# MARK: building


def _caption_problem(tpl: Template, data: dict, caption) -> str | None:
    if tpl.live:
        return None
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
            "choice": ("options", "options"), "details": ("rows", "rows"), "cards": ("items", "items")}
TOO_TALL_FIX = {
    "sequence": "merge messages that go the same way, shorten labels (a few words each), or split it into two "
                "sequence posts (the first {fit}, then the rest); for stages without parties use flow",
    "steps": "merge small steps, shorten details, or split it into two steps posts (the first {fit}, then the rest)",
    "table": "keep the {fit} rows that matter (say the rest in the caption), or split it into two tables",
    "flow": "merge boxes or shorten details, or use steps",
    "chart": "keep {fit} bars, or use a line chart",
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


def build(name: str, data, caption: str | None = None) -> dict:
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
    problem = _caption_problem(tpl, data, caption)
    if problem:
        return bad([problem])
    if tpl.name == "calculator" and data.get("let"):
        data["let"] = _order_let(data["let"])
    lang = H.lang_of(data)
    words = H.WORDS[lang]
    out: dict = {"ok": True, "template": tpl.name, "estimated_height": height}
    if fitted:
        out["fitted"] = fitted
    state = None
    if tpl.name == "choice":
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
        body, css, script = tpl.render(data, words)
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
        return {"ok": False, "error": "too_large", "template": tpl.name,
                "detail": f"the widget is {size} bytes, at most {MAX_HTML_BYTES}: less data (fewer rows or lines)"}
    out["html"] = html
    if tpl.live:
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
# response" one. [SILENT] is only for injected turns (widget taps, app tells), so the widget's own guidance asks for
# one short line instead.
TEMPLATE_NOTE = ("The caption is your conclusion and shows under the widget: do not repeat it or the widget's rows in "
                 "your reply. Still reply, in one short line, with what they do not say: a next step, one question, or "
                 "where to look first. Never answer [SILENT] or nothing to the person's message: Hermes posts an "
                 "error in its place.")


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
                               "detail": f"{tpl.name} is drawn once: post a new one to change it. In place you can only "
                                         "close its buttons: data {\"closed\": \"<why>\"} (or {\"done\": \"<id>\"})."})
        if data.get("done") is not None and data["done"] not in (old.get("a") or []):
            return json.dumps({"ok": False, "error": "bad_data", "errors": [f"data.done: not one of {old.get('a')}"]})
        new = dict(old, **{k: (str(v)[:60] if v is not None else None) for k, v in data.items()})
        update["public_data"] = json.dumps(new, ensure_ascii=False, separators=(",", ":"))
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


def _relay_widget_template(args: dict, **kw):
    args = dict(args or {})
    name = str(args.get("name") or "").strip()
    if not name:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "name is required",
                           "templates": catalogue()}, ensure_ascii=False)
    tpl = TEMPLATES.get(name)
    if "data" not in args:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "data is required",
                           **(describe(tpl) if tpl else {})}, ensure_ascii=False)
    post_id = str(args.get("post_id") or "").strip()
    if post_id:
        if tpl is None:
            return json.dumps(build(name, {}), ensure_ascii=False)
        if not re.fullmatch(r"[A-Za-z0-9]{26}", post_id):
            return json.dumps({"ok": False, "error": "bad_args", "detail": "post_id is the widget's post id"})
        return _update(tpl, post_id, args["data"])
    built = build(name, args["data"], args.get("caption"))
    if not built["ok"]:
        return json.dumps(built, ensure_ascii=False)
    if args.get("preview"):
        return _preview(built, None)
    from . import widgets
    post_args = {"html": built["html"], "caption": built["caption"]}
    for key in ("public_data", "chat_data", "allow_queries", "queries"):
        if key in built:
            post_args[key] = built[key]
    for key in ("root_id", "thread", "snapshot"):
        if key in args:
            post_args[key] = args[key]
    result = widgets.relay_widget_post(post_args, **kw)
    extra = {"template": name, "text_fallback": built["text_fallback"], "note": TEMPLATE_NOTE}
    if TEMPLATES[name].live:
        extra["update"] = (f"change it in place: relay_widget_template(name='{name}', post_id=<post_id>, data=<the "
                           "whole new data>)")
    if built.get("queries", {}).get("mode") == "chat":
        extra["on_tap"] = ("a tap comes into this chat as a [relay_widget] message (choice:<id> or act:<id>); the card "
                           "already shows it as chosen: act on the answer. If they answer in text instead, close it: "
                           f"relay_widget_template(name='{name}', post_id=<post_id>, data=" +
                           ("<same data + closed: 'Answered in the chat'>)" if name == "choice"
                            else "{closed: 'Answered in the chat'})"))
    return _attach(result, extra, {"template": name, "text_fallback": built["text_fallback"]})


def catalogue() -> list[dict]:
    return [{"name": t.name, "shows": t.summary, "use_for": t.use, "not_for": t.avoid, "live": t.live,
             "fields": t.hint} for t in TEMPLATES.values()]


def describe(tpl: Template) -> dict:
    out = {"template": tpl.name, "shows": tpl.summary, "use_for": tpl.use, "not_for": tpl.avoid,
           "live": tpl.live, "schema": compact_schema(tpl.schema), "example": tpl.example,
           "common": "title, note, note_tone, lang and actions (up to 2 buttons) are optional on every template; "
                     "! marks a required field"}
    if not tpl.live:
        out["example_caption"] = EXAMPLE_CAPTIONS.get(tpl.name)
    return out


def relay_widget_templates(args: dict, **_kw):
    name = str((args or {}).get("name") or "").strip()
    if not name:
        return json.dumps({"ok": True, "templates": catalogue(),
                           "next": "relay_widget_templates(name) for one template's schema and example data; "
                                   "relay_widget_template(name, data, caption) to post"}, ensure_ascii=False)
    tpl = TEMPLATES.get(name)
    if tpl is None:
        return json.dumps(build(name, {}), ensure_ascii=False)
    return json.dumps(dict({"ok": True}, **describe(tpl)), ensure_ascii=False)


TEMPLATE_GUIDANCE = (
    "Inline widget templates: you give data, a template draws a native chat widget (light and dark, phone width); no "
    "code from you. Show when showing beats telling: prefer a widget by default whenever a picture explains the point better, "
    "even when the person did not ask to see it: (a) options, products, models or timelines of items to compare or "
    "choose (cards for items with photos, layout carousel to swipe a sequence sideways, table for attributes); "
    "(b) numbers over time or compared (chart), one item's facts or a metric "
    "(details); (c) a calculation or what-if the person can adjust (calculator: sliders, toggles, live formulas, "
    "optional chart); (d) a change you made (diff, before_after); (e) a multi-step guide they will follow (steps); "
    "(f) a task running across turns (progress) or an answer from a short list (choice). Relay does not render "
    "markdown tables: never send one. Not for small talk, a single fact or a short explanation. One widget per reply. "
    "Every value comes from what you know or your tools returned. The caption (required for static templates) is "
    "your conclusion in one sentence; it shows under the widget, so your reply must not repeat it. Templates: "
    + " ".join(f"{t.name}: {t.summary} [{t.hint}]." for t in TEMPLATES.values())
    + " relay_widget_templates(name) gives a template's exact schema and an example. Wrong data posts nothing and "
    "comes back with the errors and the schema. The result attaches a picture of the posted widget: check it. "
    "preview: true renders on your Mac without posting. After two failed tries, answer in text. For a shape no "
    "template fits, write custom HTML with relay_widget_post; images in it may be http(s) URLs or workspace paths "
    "(the tool fetches, shrinks and embeds them; never write base64 yourself).")

def widget_call_line() -> str:
    """One line for the Relay turn hint (relay_client.py): the widget tools are deferred behind tool_call, so name
    them with their arguments and the template list; relay_widget_templates(name) gives any template's exact schema."""
    return ("Relay's widget tools (deferred; call tool_call directly with name and arguments): relay_widget_template "
            "{name, data, caption, post_id?} — call relay_widget_templates(name) first for a template's exact schema; templates: " + ", ".join(TEMPLATES)
            + " (cards: items with photos, links and prices; layout list|grid|carousel — use carousel for a sequence or "
              "timeline with photos and never hand-write a horizontal strip; calculator: live sliders/toggles, computed "
              "outputs and an optional chart; relay_widget_templates(name) gives the exact schema and example); "
              "relay_widget_post {html, caption} only for a custom visual that no template fits, never with "
              "overflow-x:auto (widgets do not pan natively; a horizontal swipe without touch-action: pan-y is the "
              "chat's back/reply; a custom horizontal track needs touch-action: pan-y and JS moving it with left); "
              "relay_widget_state {post_id} before an update. Prefer a template; pass images as https URLs (or "
              "workspace files) in data or html, never base64.")


SCHEMAS = {
    "relay_widget_template": _schema(
        "relay_widget_template",
        "Relay does not render markdown tables: post a widget (table, cards, calculator). "
        "Use it by default for comparisons, options or products, numbers, steps, calculations or changes — even when "
        "the person did not ask to see a picture: a ready-made native widget filled with your data, no code. "
        + TEMPLATE_GUIDANCE,
        {"name": {"type": "string", "enum": list(TEMPLATES), "description": "The template"},
         "data": {"type": "object", "description": "The template's data (relay_widget_templates(name) shows its "
                                                   "schema and an example)"},
         "caption": {"type": "string", "description": "Your conclusion in one sentence, shown under the widget and in "
                                                      "clients without widgets (required for static templates; live "
                                                      "ones default to their title or question)"},
         "preview": {"type": "boolean", "description": "Render on your Mac and return the picture; post nothing"},
         "post_id": {"type": "string", "description": "Change this posted widget in place: progress or choice with "
                                                      "the whole new data; any other only {closed} for its buttons"},
         "root_id": {"type": "string", "description": "Post into this thread (default: where your replies go)"},
         "thread": {"type": "boolean", "description": "false: post in the chat itself"},
         "snapshot": {"type": "boolean", "description": "Attach a picture of the posted widget (default true)"}},
        ["name", "data"]),
    "relay_widget_templates": _schema(
        "relay_widget_templates",
        "The inline widget templates for showing things visually in chat: without name, the list (what each shows, "
        "when to use it); with name, its data "
        "schema, example data and an example caption for relay_widget_template.",
        {"name": {"type": "string", "description": "One template's name for its schema and example"}}, []),
}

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
    "[relay_widgets] Prefer a native chat widget over prose whenever a picture explains this better — do not stop at "
    "text or markdown image links: before_after for what changed in a layout or list, diff for code or settings, "
    "table for a side-by-side comparison, cards for items, products, models or timelines with photos (pass image "
    "URLs; layout grid/list/carousel — carousel swipes sideways), chart for "
    "numbers, calculator for a what-if the person can adjust (sliders, toggles, formulas, chart), sequence or flow "
    "for how parts work together, steps for a guide (how do I…, set up…, walk me through…: post the usual steps now "
    "with current on the step they are at, then ask what differs). Its caption is your conclusion: then reply in one short line with a next step or a "
    "question, never [SILENT] to their message. Never use overflow-x:auto: widgets do not pan natively, and a "
    "horizontal swipe without touch-action: pan-y is the chat's back/reply — use cards carousel or a pan-y track "
    "moved with left.")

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
