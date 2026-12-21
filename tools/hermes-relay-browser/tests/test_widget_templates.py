"""Tests of the inline widget templates (widget_templates.py, widget_template_html.py, the template taps in
agent_bridge.py; docs/relay-inline-widgets.md).

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_widget_templates -v
The Mac render tests need node and mac-render's playwright-core (npm ci in mac-render); they are skipped without them.
The image shrink test needs Pillow (Hermes's venv has it).
"""

from __future__ import annotations

import base64
import copy
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import agent_bridge, snapshots, widget_template_html as H, widget_templates as T, widgets  # noqa: E402

POST = "p" * 26
PLUGIN_DIR = Path(__file__).resolve().parent.parent / "relay_browser"
CAP = "Notes moved into the app list and Water is new."

# What profile 1 removes or refuses (widgets.py TG_WIDGET_GUIDANCE): none of it may appear in a template's output.
FORBIDDEN = [
    (r"<(input|select|textarea|form|label|iframe)\b", "a form control or a frame"),
    (r"<img[^>]+src=\"(?!data:)", "a remote image"),
    (r"overflow\s*:\s*(auto|scroll)", "inner scroll"),
    (r"\d+(\.\d+)?d?vh\b", "vh units"),
    (r"position\s*:\s*sticky", "position: sticky"),
    (r":has\(", ":has()"),
    (r"@font-face", "@font-face"),
    (r"text-shadow", "text-shadow"),
    (r"\b(fetch|XMLHttpRequest|WebSocket)\s*\(", "network"),
    (r"font-family\s*:\s*[\"']", "a named font"),
    (r"url\((?!data:|#)", "a CSS url() that is not data:"),
    (r"\balert\(|\bconfirm\(|\bprompt\(", "a dialog"),
    (r"(?<!\d)\.5px", "a half-pixel border"),
]


def built(name, data=None, caption=None):
    if caption is None and not T.TEMPLATES[name].live:
        caption = T.EXAMPLE_CAPTIONS.get(name)  # action cards (receipt, confirm…) make their own
    result = T.build(name, T.TEMPLATES[name].example if data is None else data, caption)
    assert result["ok"], result
    return result


def errors_of(name, data, caption=CAP):
    out = T.build(name, data, caption)
    assert not out["ok"], out
    assert out["error"] == "bad_data", out
    return out["errors"]


class ExamplesTests(unittest.TestCase):
    def test_every_example_builds_within_the_profile_and_telegram_size(self):
        self.assertGreaterEqual(len(T.TEMPLATES), 8)
        self.assertLessEqual(len(T.TEMPLATES), 23)  # 12 explanation templates + 9 GenUI ones (widget_genui.py) + cards, calculator
        for name, tpl in T.TEMPLATES.items():
            with self.subTest(name):
                self.assertEqual(T.validate(tpl.schema, tpl.example), [], "the example must match the schema")
                out = built(name)
                html = out["html"]
                self.assertTrue(html.startswith("<!doctype html>"))
                self.assertLess(len(html.encode()), T.MAX_HTML_BYTES)
                if name == "calculator":
                    # the live slider/chart script is larger; Relay draws it and precheck warns (real Telegram
                    # would refuse it), the static examples keep the 4 KB bound
                    self.assertLess(len(html.encode()), T.MAX_HTML_BYTES)
                else:
                    self.assertLessEqual(widgets.zlib_size(html), widgets.TG_ZLIB_LIMIT, "real Telegram's limit")
                for pattern, what in FORBIDDEN:
                    self.assertIsNone(re.search(pattern, html, re.I), f"{name} uses {what}")
                self.assertIn("--tg-theme-text-color", html)
                self.assertIn("prefers-color-scheme:dark", html)
                self.assertNotRegex(html, r"(html|body)\{[^}]*background")
                self.assertTrue(out["caption"].strip())
                self.assertTrue(out["text_fallback"].strip())
                self.assertIn("ready()", html)
                self.assertLessEqual(out["estimated_height"], T.MAX_HEIGHT_PX)
                if out.get("public_data"):
                    self.assertLessEqual(len(out["public_data"].encode()), T.MAX_STATE_BYTES)

    def test_widget_precheck_passes_for_every_example(self):
        for name in T.TEMPLATES:
            out = built(name)
            checked = widgets.precheck(out["html"], out["caption"], public_data=out.get("public_data"),
                                       chat_data=out.get("chat_data"), allow_queries=out.get("allow_queries"),
                                       queries=out.get("queries"))
            self.assertEqual(checked["errors"], [], name)
            zlib_warnings = [w for w in checked["warnings"] if "zlib" in w]
            if name == "calculator":
                self.assertTrue(zlib_warnings, "calculator is expected to be over real Telegram's 4 KB")
            else:
                self.assertEqual(zlib_warnings, [], name)

    def test_catalogue_and_describe(self):
        listed = json.loads(T.relay_widget_templates({}))
        self.assertEqual([t["name"] for t in listed["templates"]], list(T.TEMPLATES))
        one = json.loads(T.relay_widget_templates({"name": "diff"}))
        self.assertIn("patch", one["schema"])
        self.assertEqual(one["example"], T.TEMPLATES["diff"].example)
        self.assertTrue(one["example_caption"])
        bad = json.loads(T.relay_widget_templates({"name": "difff"}))
        self.assertEqual(bad["error"], "unknown_template")
        self.assertIn("did you mean diff", bad["detail"])
        for name in T.TEMPLATES:
            self.assertIn(name + ":", T.TEMPLATE_GUIDANCE)
        self.assertIn("Pick by the turn", T.TEMPLATE_GUIDANCE)
        self.assertIn("does not render markdown tables", T.TEMPLATE_GUIDANCE)  # (skill 0.8.0)

    def test_live_templates_keep_their_state_and_static_ones_need_none(self):
        self.assertEqual({n for n, t in T.TEMPLATES.items() if t.live}, {"progress", "choice", "quick_replies"})
        self.assertNotIn("public_data", built("table"))


class CaptionTests(unittest.TestCase):
    def test_static_templates_need_a_conclusion(self):
        out = T.build("table", T.TEMPLATES["table"].example)
        self.assertFalse(out["ok"])
        self.assertIn("caption is required", out["errors"][0])
        self.assertTrue(out["example_caption"])
        same = T.build("table", T.TEMPLATES["table"].example, "Plans")
        self.assertIn("not the title", same["errors"][0])

    def test_live_templates_default_to_their_title(self):
        self.assertEqual(built("progress")["caption"], "Importing photos")
        choice = built("choice")
        self.assertTrue(choice["caption"].startswith("Which layout should I apply? 1) Compact"))
        self.assertIn("2) Wide", choice["caption"], "clients without widgets still see the options")


class ValidationTests(unittest.TestCase):
    def test_unknown_field_suggests_the_right_one(self):
        errs = errors_of("steps", {"steps": [{"titel": "Build"}]})
        self.assertIn("data.steps[0].titel: unknown field (did you mean title?)", errs)
        self.assertIn("data.steps[0].title: required", errs)

    def test_types_limits_and_enums(self):
        self.assertIn("data.series[0].values[0]: expected null or number, got str",
                      errors_of("chart", {"labels": ["a"], "series": [{"values": ["12"]}]}))
        self.assertTrue(any("'running' is not one of" in e for e in errors_of(
            "steps", {"steps": [{"title": "x", "status": "running"}]})))
        self.assertTrue(any("at most 60" in e for e in errors_of("steps", {"steps": [{"title": "x" * 200}]})))
        self.assertTrue(any("at most 5 items" in e for e in errors_of(
            "choice", {"question": "?", "options": [{"label": str(i)} for i in range(7)]})))

    def test_height_gate(self):
        steps = {"steps": [{"title": f"Step {i}", "detail": "x " * 60} for i in range(8)]}
        errs = errors_of("steps", steps)
        self.assertTrue(any("bubble shows at most 600" in e for e in errs), errs)
        self.assertTrue(errors_of("code", {"code": "\n".join(f"x = {i}" for i in range(30))}))
        lines = [f"+line {i}" for i in range(31)]
        self.assertTrue(any("at most 30" in e for e in errors_of("diff", {"lines": lines})))

    def test_diff_lines_need_a_prefix(self):
        errs = errors_of("diff", {"lines": ["+a", "- item", "plain"]})
        self.assertTrue(any("data.lines[2]" in e and "starts with +" in e for e in errs), errs)

    def test_cross_field_checks(self):
        self.assertIn("data.rows[1]: 1 cells, the table has 2 columns",
                      errors_of("table", {"columns": ["a", "b"], "rows": [["1", "2"], ["3"]]}))
        self.assertTrue(any("about 40" in e for e in errors_of(
            "table", {"columns": ["Name", "Description", "Notes", "Owner"],
                      "rows": [["a" * 20, "b" * 20, "c" * 20, "d" * 20]]})))
        self.assertTrue(any("'Server' is not one of the lanes" in e for e in errors_of(
            "sequence", {"lanes": ["Bot", "Phone"], "messages": [{"from": "Bot", "to": "Server", "label": "x"}]})))
        self.assertTrue(any("at most 3" in e for e in errors_of(
            "sequence", {"lanes": ["A", "B", "C", "D"], "messages": [
                {"from": "A", "to": "B", "label": "a very long label that cannot fit in three short lines"}]})))
        self.assertTrue(any("no added or removed" in e for e in errors_of("diff", {"lines": [" same"]})))
        self.assertTrue(errors_of("diff", {"lines": ["+a"], "changes": [{"key": "k", "after": 1}]}))
        self.assertTrue(any("2 values for 3 labels" in e for e in errors_of(
            "chart", {"kind": "line", "labels": ["a", "b", "c"], "series": [{"values": [1, 2]}]})))
        self.assertTrue(errors_of("before_after", {"before": {"items": ["a"]}, "after": {"rows": [[{"label": "a"}]]}}))
        self.assertTrue(any("not an option id" in e for e in errors_of(
            "choice", {"question": "?", "options": [{"label": "A"}, {"label": "B"}], "chosen": "z"})))
        self.assertTrue(errors_of("annotated", {"rows": [[{"label": "a"}]]}))
        self.assertTrue(any("divide" in e or "above 1" in e for e in errors_of(
            "annotated", {"image": "data:image/png;base64,AA", "callouts": [{"x": 0.5, "y": 40, "label": "x"}]})))
        self.assertTrue(any("an https:// URL" in e for e in errors_of(
            "details", {"title": "x", "link": {"label": "Open", "url": "javascript:alert(1)"}})))
        self.assertTrue(any("file line numbers 128..130" in e for e in errors_of(
            "code", {"code": "a\nb\nc", "start_line": 128, "highlight": [2]})))
        self.assertTrue(any("ids must be unique" in e for e in errors_of(
            "table", dict(T.TEMPLATES["table"].example, actions=[{"id": "a", "label": "A"}, {"id": "a", "label": "B"}]))))

    def test_data_as_json_string_and_non_object(self):
        self.assertTrue(T.build("steps", json.dumps({"steps": [{"title": "a"}]}), "One step is left to do here.")["ok"])
        self.assertEqual(T.build("steps", "[1]")["error"], "bad_data")
        self.assertEqual(T.build("steps", "{nope")["error"], "bad_data")

    def test_live_state_fits_the_schema_limits(self):
        worst_progress = {"title": "Я" * 50, "status": "running", "status_text": "Я" * 24, "done": 99999,
                          "total": 99999, "unit": "Я" * 12, "current": "Я" * 80, "eta": "Я" * 12,
                          "items": [{"label": "Я" * 36, "status": "todo"} for _ in range(6)], "note": "Я" * 100}
        out = T.build("progress", worst_progress)
        if not out["ok"]:  # the state limit names the fix instead of failing silently
            self.assertIn("at most 1024", out["errors"][0])
        ru_poll = {"question": "Я" * 100, "mode": "poll",
                   "options": [{"id": f"o{i}", "label": "Я" * 30, "detail": "Я" * 40} for i in range(5)]}
        out = T.build("choice", ru_poll)
        if not out["ok"]:
            self.assertIn("at most 1024", out["errors"][0])
        typical = {"question": "Какой вариант оставить?", "mode": "poll",
                   "options": [{"label": "Компактный", "detail": "Четыре маленькие плитки"},
                               {"label": "Широкий", "detail": "Погода во всю ширину"},
                               {"label": "Как было"}, {"label": "Свой вариант"}, {"label": "Не знаю"}]}
        self.assertTrue(T.build("choice", typical)["ok"])


class RenderingTests(unittest.TestCase):
    def test_text_is_escaped(self):
        out = built("details", {"title": "<script>alert(1)</script>", "rows": [{"label": "a\"b", "value": "<b>"}]})
        self.assertNotIn("<script>alert", out["html"])
        self.assertIn("&lt;script&gt;", out["html"])
        self.assertIn("a&quot;b", out["html"])
        link = built("details", {"title": "x", "link": {"label": "Open", "url": "https://e.x/a?b=\"</script>"}})
        script = link["html"].split("<script>", 1)[1].rsplit("</script>", 1)[0]
        self.assertNotIn("</script>", script)
        acts = built("table", dict(T.TEMPLATES["table"].example, actions=[{"id": "ok", "label": "</script><b>"}]))
        script = acts["html"].split("<script>", 1)[1].rsplit("</script>", 1)[0]
        self.assertNotIn("</script>", script)

    def test_before_after_marks_and_counts(self):
        out = built("before_after", {"before": {"items": ["A", "B"]}, "after": {"items": ["A", "C"]}})
        self.assertIn("<li class=rem><i>−</i>B</li>", out["html"])
        self.assertIn("<li class=add><i>+</i>C</li>", out["html"])
        self.assertIn("<span class=ok>+1</span>", out["html"])
        self.assertIn("Before: A; −B", out["text_fallback"])
        # A hand-written mark wins, the other entries are still compared.
        mixed = built("before_after", {"before": {"items": ["A", "B"]},
                                       "after": {"items": [{"text": "A", "mark": "changed"}, "C"]}})
        self.assertIn("<li class=chg><i>~</i>A</li>", mixed["html"])
        self.assertIn("<li class=add><i>+</i>C</li>", mixed["html"])
        self.assertIn("<li class=rem><i>−</i>B</li>", mixed["html"])
        wf = built("before_after", {"before": {"rows": [[{"label": "A"}, {"label": "B"}]]},
                                    "after": {"rows": [[{"label": "A"}, {"label": "C"}, {"label": "D"}]]}})
        self.assertIn("wb add", wf["html"])
        self.assertIn("wb rem", wf["html"])
        self.assertIn("ba st1", wf["html"], "three blocks in a row stack the panes")

    def test_language_follows_most_of_the_text(self):
        ru = built("before_after", {"before": {"items": ["Старое меню"]}, "after": {"items": ["Новое меню"]}})
        self.assertIn("Было", ru["html"])
        en = built("before_after", {"title": "Menu (меню)", "before": {"items": ["Old menu"]},
                                    "after": {"items": ["New menu"]}})
        self.assertIn("Before", en["html"], "one Cyrillic word does not switch the language")
        forced = built("before_after", {"before": {"items": ["Old"]}, "after": {"items": ["New"]}, "lang": "ru"})
        self.assertIn("Стало", forced["html"])

    def test_numbers_are_grouped_only_when_large_or_with_a_unit(self):
        self.assertEqual(H.fmt_num(8080), "8080")
        self.assertEqual(H.fmt_num(2026), "2026")
        self.assertEqual(H.fmt_num(48200), "48 200")
        self.assertEqual(H.fmt_num(1840, "ms"), "1 840 ms")
        out = built("diff", {"changes": [{"key": "port", "before": 8080, "after": 18080}]})
        self.assertIn("<s>8080</s> → <b>18080</b>", out["html"], "settings show values as written")

    def test_diff_parses_a_unified_patch_and_folds_context(self):
        patch = ("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,12 +1,12 @@ def f():\n"
                 + "".join(f"     line{i}\n" for i in range(10)) + "-    old\n+    new\n")
        lines = H.collapse_context(H.diff_lines({"patch": patch}))
        self.assertEqual(lines[0]["op"], "h")
        self.assertTrue(any(x.get("hidden") == 8 for x in lines), lines)
        self.assertEqual([x["text"] for x in lines if x["op"] == "+"], ["new"], "common indentation is removed")
        out = built("diff", {"file": "x", "patch": patch})
        self.assertIn("⋯ 8 lines", out["html"])
        self.assertIn("```diff", out["text_fallback"])
        settings = built("diff", {"changes": [{"key": "size", "before": "s", "after": "m"},
                                              {"key": "new", "after": 1}, {"key": "gone", "before": True}]})
        self.assertIn("<s>s</s> → <b>m</b>", settings["html"])
        self.assertIn("+ added", settings["html"])
        self.assertIn("− removed", settings["html"])
        files = built("diff", {"files": [{"path": "a.py", "added": 10, "removed": 2},
                                         {"path": "b.py", "mark": "deleted"},
                                         {"path": "c.py", "mark": "renamed", "from": "old_c.py"}]})
        self.assertIn("3 files", files["html"])
        self.assertIn("+10", files["html"])
        self.assertIn("D b.py", files["text_fallback"])

    def test_indentation_survives_wrapping(self):
        out = built("code", {"code": "def f():\n    return 1", "language": "python"})
        self.assertIn("<span>    <span class=k>return</span>", out["html"])

    def test_table_aligns_numbers_and_marks_the_pick(self):
        out = built("table", {"columns": ["Name", "Size"], "rows": [["a", "1.2 MB"], ["b", 30000]], "recommended": 1})
        self.assertIn("<td class=\"n pk\">30 000</td>", out["html"])
        self.assertIn("Size ✓</th>", out["html"])
        self.assertIn("Size (recommended)", out["text_fallback"])

    def test_bar_chart_negative_values_highlight_and_two_series(self):
        out = built("chart", {"labels": ["a", "b"], "series": [{"values": [-5, 10]}], "highlight": 1})
        self.assertIn("class=zr", out["html"])
        self.assertIn("bar hlb", out["html"])
        self.assertIn("bar dim", out["html"])
        two = built("chart", {"labels": ["a", "b"], "series": [{"name": "Now", "values": [1, 2]},
                                                              {"name": "Before", "values": [2, 3]}]})
        self.assertIn("tr t2", two["html"])
        self.assertIn("Before", two["html"])

    def test_line_chart_gaps_and_series_styles(self):
        out = built("chart", {"kind": "line", "labels": ["a", "b", "c", "d"], "series": [{"values": [1, None, 3, 4]}]})
        self.assertEqual(out["html"].count("<polyline"), 2, "a null breaks the line")
        three = built("chart", {"kind": "line", "labels": ["a", "b", "c"], "series": [
            {"name": "x", "values": [1, 2, 3]}, {"name": "y", "values": [2, 3, 4]}, {"name": "z", "values": [3, 4, 5]}]})
        self.assertIn(".s2{stroke:var(--fg);stroke-dasharray", three["html"], "series differ by more than colour")

    def test_details_trend_and_tone_marks(self):
        out = built("details", {"title": "Daily users", "value": 1204, "trend": [900, 1000, 1100, 1204],
                                "delta": "+12%", "rows": [{"label": "Errors", "value": 3, "tone": "bad"}]})
        self.assertIn("class=sp", out["html"])
        self.assertIn("kd ok", out["html"])
        self.assertIn("<b class=bad>✕ 3</b>", out["html"], "status is not shown by colour alone")

    def test_code_highlighting(self):
        html = H.highlight_line('x = "a" # note', "python", {})
        self.assertIn("<span class=s>&quot;a&quot;</span>", html)
        self.assertIn("<span class=c># note</span>", html)
        state = {}
        H.highlight_line("int a; /* start", "c", state)
        self.assertTrue(state["block"])
        self.assertIn("class=c", H.highlight_line("still */ int b;", "c", state))
        out = built("code", {"code": "    a\n    b\n    c", "start_line": 10, "highlight": [11]})
        self.assertIn("<div class=\"cl hi\"><i>11</i><span>b</span>", out["html"], "dedented, numbered from 10")

    def test_sequence_and_flow(self):
        out = built("sequence", {"lanes": ["A", "B", "C", "D"], "messages": [
            {"from": "A", "to": "B", "label": "a label that wraps"},
            {"from": "C", "to": "C", "label": "thinks"}, {"from": "D", "to": "A", "label": "back", "style": "return"}]})
        self.assertIn("class=nb", out["html"])
        self.assertIn("class=mr", out["html"])
        self.assertIn("2. C (note): thinks", out["text_fallback"])
        flow = built("flow")
        self.assertNotIn("::after", flow["html"], "the arrow is an SVG, not a CSS triangle")
        self.assertIn("<polygon class=ah", flow["html"])

    def test_annotated_callouts_are_fractions_clamped_inside(self):
        img = "data:image/png;base64," + base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"0" * 40).decode()
        out = built("annotated", {"image": img, "callouts": [{"x": 0.5, "y": 0.25, "label": "Here"},
                                                              {"x": 0, "y": 1, "label": "Corner"}]})
        self.assertIn("left:50.0%;top:25.0%", out["html"])
        self.assertIn("left:4.0%;top:96.0%", out["html"])
        self.assertIn("2. Corner", out["text_fallback"])

    def test_actions_add_buttons_and_a_chat_handler(self):
        out = built("diff", dict(T.TEMPLATES["diff"].example, actions=[{"id": "apply", "label": "Apply"},
                                                                       {"id": "skip", "label": "Not now"}]))
        self.assertEqual(json.loads(out["public_data"]), {"tpl": "actions", "a": ["apply", "skip"], "done": None})
        self.assertEqual(out["queries"], {"mode": "chat", "accept": ["act:apply", "act:skip"]})
        self.assertIn("TW.request('act:'+id)", out["html"])


class ImageTests(unittest.TestCase):
    def test_paths_stay_in_the_workspace(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(widgets, "_workspace", lambda: Path(tmp)):
            for bad in ("../x.png", "/etc/passwd", "~/x.png", "file:///a"):
                uri, _, problem = T.resolve_image(bad)
                self.assertIsNone(uri, bad)
                self.assertTrue(problem)
            (Path(tmp) / "a.png").write_bytes(b"\x89PNG\r\n\x1a\n" + b"0" * 32)
            with mock.patch.object(T, "_shrink", lambda raw, budget, max_width=T.IMAGE_MAX_WIDTH:
                                   ("data:image/png;base64,OK", (2, 1), None)):
                self.assertEqual(T.resolve_image("a.png"), ("data:image/png;base64,OK", (2, 1), None))

    def test_https_images_are_fetched_and_shrunk(self):
        from PIL import Image
        import io
        from relay_browser import safe_fetch
        img = Image.new("RGB", (400, 300), (20, 90, 160))
        buf = io.BytesIO()
        img.save(buf, "PNG")
        raw = buf.getvalue()
        seen = []

        def fake_fetch(url):
            seen.append(url)
            return raw
        with mock.patch.object(safe_fetch, "fetch", fake_fetch):
            uri, size, problem = T.resolve_image("https://img.example/a.png", 6000, T.CARDS_IMAGE_MAX_WIDTH)
            # SSRF (§10.1): no http, no loopback or private address is ever fetched
            for bad in ("http://127.0.0.1:8895/a.png", "http://img.example/a.png", "ftp://img.example/a.png"):
                self.assertIsNone(T.resolve_image(bad)[0], bad)
        self.assertIsNone(problem, uri)
        self.assertTrue(uri.startswith("data:image/jpeg;base64,"))
        self.assertLessEqual(max(size), T.CARDS_IMAGE_MAX_WIDTH)
        self.assertEqual(seen, ["https://img.example/a.png"])

    def test_a_refused_fetch_is_named(self):
        from relay_browser import safe_fetch

        def refuse(url):
            raise safe_fetch.FetchError("127.0.0.1 is a loopback address")
        with mock.patch.object(safe_fetch, "fetch", refuse):
            uri, _size, problem = T.resolve_image("https://127.0.0.1/a.png")
        self.assertIsNone(uri)
        self.assertIn("loopback", problem)

    def test_bad_data_uri(self):
        self.assertIsNone(T.resolve_image("data:text/html;base64,AAAA")[0])

    def test_two_images_share_the_room(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow is not installed")
        import io
        img = Image.effect_noise((1200, 800), 80).convert("RGB")
        buf = io.BytesIO()
        img.save(buf, "PNG")
        uri = "data:image/png;base64," + base64.b64encode(buf.getvalue()).decode()
        out = T.build("before_after", {"before": {"image": uri}, "after": {"image": uri}},
                      "The header image is now cropped tighter.")
        self.assertTrue(out["ok"], out)
        self.assertLess(len(out["html"].encode()), T.MAX_HTML_BYTES)
        self.assertRegex(out["html"], r"<img src=\"data:image/jpeg;base64,[^\"]+\" width=\d+ height=\d+>")


class CardsAndCalculatorTests(unittest.TestCase):
    def test_cards_build_list_and_grid_with_images_resolved(self):
        from PIL import Image
        import io
        img = Image.effect_noise((320, 240), 90).convert("RGB")
        buf = io.BytesIO()
        img.save(buf, "PNG")
        raw = buf.getvalue()

        class Resp:
            def __enter__(self):
                return self
            def __exit__(self, *a):
                return False
            def read(self, n=-1):
                return raw[:n] if n and n > 0 else raw
        item = {"title": "Product", "subtitle": "Nice one", "value": "1 000 ₽",
                "image": "https://img.example/a.png", "url": "https://shop.example/a", "badge": "Pick", "tone": "ok"}
        with mock.patch.object(T.safe_fetch, "fetch", lambda url: raw):
            out = T.build("cards", {"title": "Shop", "items": [item, dict(item, title="Second")]},
                          "The first product is the pick; both open in the shop.")
        self.assertTrue(out["ok"], out)
        html = out["html"]
        self.assertIn("data:image/jpeg;base64,", html)
        self.assertIn("data-u=\"https://shop.example/a\"", html)
        self.assertIn("cdg ok", html)
        self.assertLess(len(html.encode()), T.MAX_HTML_BYTES)
        grid = T.build("cards", {"layout": "grid", "items": [dict(item, image=T.TINY_IMAGE)]},
                       "The first product is the pick.")
        self.assertTrue(grid["ok"], grid)
        self.assertIn("cdgc", grid["html"])
        carousel = T.build("cards", {"layout": "carousel", "items": [
            dict(item, image=T.TINY_IMAGE), dict(item, title="Second", image=T.TINY_IMAGE)]},
            "The first product is the pick; swipe for the second.")
        self.assertTrue(carousel["ok"], carousel)
        car = carousel["html"]
        for token in ("id=cdc", "id=cdt", "touch-action:pan-y", "id=cdp", "id=cdnext",
                      "pointermove", "cdt.style.left", "cdsup"):
            self.assertIn(token, car)
        self.assertNotIn("overflow-x", car)

    def test_cards_validate_urls_and_refuse_too_tall(self):
        self.assertIn("https:// URL", T._check_cards(
            {"items": [{"title": "x", "url": "javascript:alert(1)"}]})[0])
        data = {"items": [{"title": "A product with a rather long name", "subtitle": "s " * 30, "detail": "d " * 50,
                           "value": "9 999 ₽"} for _ in range(6)]}
        out = T.build("cards", data, "All six are shown with their prices.")
        self.assertFalse(out["ok"])
        self.assertRegex(out["errors"][0], r"\d+ of the 6 items fit")
        self.assertIn("Retry now", out["errors"][0])

    def test_calculator_expressions_validate_and_evaluate(self):
        v = T.eval_expr("amount*pow(1+rate/1200,months)", {"amount": 1000000, "rate": 13, "months": 12})
        self.assertAlmostEqual(v, 1138032.4816, places=2)
        self.assertEqual(T.eval_expr("cap ? 10 : 20", {"cap": True}), 10)
        self.assertEqual(T.eval_expr("cap ? 10 : 20", {"cap": False}), 20)
        self.assertEqual(T.eval_expr("2 ^ 3 + max(1, 4)"), 12)
        self.assertIn("unknown name 'foo'", T.check_expr("foo + 1", {"amount"}))
        self.assertIn("unknown function", T.check_expr("wat(1)", {"amount"}))
        self.assertIsNone(T.check_expr("round(amount / 12, 2)", {"amount"}))

    def test_calculator_validation_errors_name_the_fix(self):
        base = {"title": "Calc", "inputs": [{"id": "amount", "label": "Amount", "value": 100, "min": 10, "max": 200}],
                "outputs": [{"label": "Double", "expr": "amount * 2"}]}
        self.assertTrue(T.build("calculator", base, "It doubles the amount.")["ok"])
        bad = [
            (dict(base, outputs=[{"label": "X", "expr": "missing * 2"}]), "unknown name 'missing'"),
            (dict(base, inputs=[{"id": "n", "label": "N", "value": 1, "min": 0, "max": 2}],
                  outputs=[{"label": "X", "expr": "n + 1"}]), "reserved word"),
            (dict(base, inputs=[dict(base["inputs"][0], value=500)]), "outside 10..200"),
            (dict(base, inputs=[dict(base["inputs"][0], min=200, max=10)]), "min must be below max"),
            (dict(base, chart={"series": [{"expr": "amount"}]}), "data.chart.x"),
            (dict(base, chart={"kind": "bar", "labels": ["a"], "series": [{"expr": "amount + n"}]}),
             "unknown name 'n'"),
            (dict(base, let={"x": "amount", "y": "x * amount"},
                  outputs=[{"label": "Y", "expr": "y"}]), None),
            (dict(base, let={"late": "later + 1", "later": "amount"},
                  outputs=[{"label": "Y", "expr": "late"}]), None),
            (dict(base, let={"a": "b + 1", "b": "a + 1"},
                  outputs=[{"label": "Y", "expr": "a"}]), "a cycle"),
        ]
        for data, needle in bad:
            out = T.build("calculator", data, "This is a computed result with a caption.")
            if needle is None:
                self.assertTrue(out["ok"], out)
            else:
                self.assertFalse(out["ok"], needle)
                self.assertTrue(any(needle in e for e in out["errors"]), out["errors"])

    def test_calculator_renders_live_controls_and_chart_markup(self):
        out = built("calculator")
        html = out["html"]
        for token in ("cst", "tr-'", "tg-'", "pointerdown", "pointermove", "pointercancel",
                      "Function.apply", "id=crst", "id=cb", "id=co"):
            self.assertIn(token, html)
        self.assertIn("Reset", html)
        self.assertIn("Balance at the end", out["text_fallback"])
        self.assertIn("Starting amount: 10\u202f000", out["text_fallback"])
        ru = built("calculator", dict(T.TEMPLATES["calculator"].example, lang="ru"))
        self.assertIn("Сбросить", ru["html"])

    def test_calculator_has_no_form_controls(self):
        out = built("calculator")
        self.assertIsNone(re.search(r"<(input|select|textarea|form|label)\b", out["html"], re.I))


class CalculatorRuntimeTests(unittest.TestCase):
    """Runs the generated calculator script in Node (when installed): the numbers and chart really compute."""

    HARNESS = r"""
const fs=require('fs');
const els={};
function mkEl(id){return {id,_html:'',style:{},textContent:'',className:'',clientWidth:300,
  getBoundingClientRect(){return {left:0,top:0,width:300,height:24}},addEventListener(){},
  querySelector(){return {textContent:''}},set innerHTML(v){this._html=v},get innerHTML(){return this._html}};}
global.window={TelegramWidget:{publicData:null,chatData:null,ready(){},onEvent(){},request(){return Promise.resolve({result:null})}}};
global.document={getElementById(id){return els[id]||(els[id]=mkEl(id))},addEventListener(){},createElement(){return mkEl('x')}};
try { eval(fs.readFileSync(process.argv[2],'utf8')); } catch(e){ console.log(JSON.stringify({error:String(e)})); process.exit(0); }
console.log(JSON.stringify({co:(els.co||{})._html||'',cb:((els.cb||{})._html||'').length}));
"""
    def test_the_example_computes_and_draws_its_chart(self):
        import shutil
        import subprocess
        node = shutil.which("node")
        if not node:
            self.skipTest("node is not installed")
        out = built("calculator")
        js = out["html"].split("<script>", 1)[1].rsplit("</script>", 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "widget.js"
            harness = Path(tmp) / "harness.js"
            script.write_text(js)
            harness.write_text(self.HARNESS)
            proc = subprocess.run([node, str(harness), str(script)], capture_output=True, text=True, timeout=20)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        result = json.loads(proc.stdout.strip().splitlines()[-1])
        self.assertNotIn("error", result)
        co = result["co"].replace("\u00a0", " ")
        self.assertIn("10 511,62", co)
        self.assertIn("+511,62", co)
        self.assertIn("42,63", co)
        self.assertGreater(result["cb"], 500, "the growth chart is drawn")

    def test_powers_compute_as_the_server_check_reads_them(self):
        # rc-4 review: the widget used to rewrite ^ to ** textually, so -x^2 was a JS SyntaxError (shown as —) and
        # 2^-1 was refused; now the expression goes out as parenthesised JS (expr_to_js), pow() for ^.
        import shutil
        import subprocess
        node = shutil.which("node")
        if not node:
            self.skipTest("node is not installed")
        data = copy.deepcopy(T.TEMPLATES["calculator"].example)
        data.pop("chart", None)
        data["outputs"] = [{"label": "a", "expr": "-months^2"}, {"label": "b", "expr": "2^-1*100"}]
        self.assertEqual(T.eval_expr("-months^2", {"months": 12}), -144)
        out = T.build("calculator", data, "Minus months squared is -144, and half of 100 is 50.")
        self.assertTrue(out["ok"], out)
        js = out["html"].split("<script>", 1)[1].rsplit("</script>", 1)[0]
        self.assertNotIn("^", js.split("D=", 1)[1].split(";", 1)[0])
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "widget.js"
            harness = Path(tmp) / "harness.js"
            script.write_text(js)
            harness.write_text(self.HARNESS)
            proc = subprocess.run([node, str(harness), str(script)], capture_output=True, text=True, timeout=20)
        result = json.loads(proc.stdout.strip().splitlines()[-1])
        co = result["co"].replace("\u00a0", " ")
        self.assertIn("144", co)
        self.assertIn("50", co)
        self.assertNotIn("\u2014", co)

    def test_huge_powers_do_not_hang_the_check(self):
        import time
        t = time.monotonic()
        self.assertIsNone(T.check_expr("9^9^9", set()))
        self.assertIsNotNone(T.check_expr("pow(9, 99999999)", set()))
        self.assertLess(time.monotonic() - t, 1.0)


class CarouselRuntimeTests(unittest.TestCase):
    """Runs the generated carousel script in Node: a swipe moves the track, dots follow, taps open links."""

    HARNESS = r"""
const fs=require('fs');
function mkEl(id){return {id,style:{},className:'',textContent:'',children:[],clientWidth:300,handlers:{},
  addEventListener(t,fn){(this.handlers[t]=this.handlers[t]||[]).push(fn)},
  setPointerCapture(){},closest(){return null},getAttribute(){return null}};}
const els={};
for(const id of ['cdc','cdt','cdp','cdnext','cdd']) els[id]=mkEl(id);
for(let i=0;i<4;i++){els.cdt.children.push(mkEl('c'+i));els.cdd.children.push(mkEl('d'+i));}
const card={getAttribute(n){return n==='data-u'?'https://x/card':null},closest(s){return s==='[data-u]'?card:null}};
const opened=[];
const docHandlers={};
global.TelegramWidget={openLink(u){opened.push(u)},ready(){}};
global.window={TelegramWidget:global.TelegramWidget};
global.document={getElementById(id){return els[id]||null},addEventListener(t,fn){(docHandlers[t]=docHandlers[t]||[]).push(fn)}};
try{eval(fs.readFileSync(process.argv[2],'utf8'));}catch(e){console.log(JSON.stringify({error:String(e)}));process.exit(0);}
function fire(el,type,ev){(el.handlers[type]||[]).forEach(fn=>fn(ev));}
const down=x=>({pointerId:1,clientX:x,target:{closest(){return null}}});
fire(els.cdc,'pointerdown',down(280));
fire(els.cdc,'pointermove',{pointerId:1,clientX:120});
fire(els.cdc,'pointerup',{pointerId:1,clientX:120});
const afterDrag={left:els.cdt.style.left,dots:els.cdd.children.map(c=>c.className),prev:els.cdp.className,next:els.cdnext.className};
const clickEv={target:card,stopPropagation(){},preventDefault(){}};
(docHandlers.click||[]).forEach(fn=>fn(clickEv));
const openedAfterDrag=opened.slice();
fire(els.cdc,'pointerdown',down(100));
fire(els.cdc,'pointerup',{pointerId:1,clientX:100});
(docHandlers.click||[]).forEach(fn=>fn(clickEv));
fire(els.cdp,'click',{});
console.log(JSON.stringify({error:null,afterDrag,openedAfterDrag,opened,afterPrev:els.cdt.style.left}));
"""

    def test_swipe_moves_track_and_tap_opens_link(self):
        import shutil
        import subprocess
        node = shutil.which("node")
        if not node:
            self.skipTest("node is not installed")
        carousel = T.build("cards", {"layout": "carousel", "items": [
            {"title": "One", "image": T.TINY_IMAGE}, {"title": "Two", "image": T.TINY_IMAGE},
            {"title": "Three", "image": T.TINY_IMAGE}, {"title": "Four", "image": T.TINY_IMAGE}]},
            "Swipe through the four items.")
        self.assertTrue(carousel["ok"], carousel)
        js = carousel["html"].split("<script>", 1)[1].rsplit("</script>", 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "widget.js"
            harness = Path(tmp) / "harness.js"
            script.write_text(js)
            harness.write_text(self.HARNESS)
            proc = subprocess.run([node, str(harness), str(script)], capture_output=True, text=True, timeout=20)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        result = json.loads(proc.stdout.strip().splitlines()[-1])
        self.assertIsNone(result.get("error"))
        self.assertEqual(result["afterDrag"]["left"], "-242px")
        self.assertEqual(result["afterDrag"]["dots"], ["", "on", "", ""])
        self.assertEqual(result["afterDrag"]["prev"], "cdnb")
        self.assertEqual(result["afterDrag"]["next"], "cdnb")
        self.assertEqual(result["openedAfterDrag"], [], "the click after a drag must not open a card link")
        self.assertEqual(result["opened"], ["https://x/card"])
        self.assertEqual(result["afterPrev"], "0px")
    def test_choice_answer_mode(self):
        out = built("choice", {"question": "Which?", "options": [{"label": "A"}, {"label": "B", "id": "bee"}],
                               "recommended": "bee"})
        state = json.loads(out["public_data"])
        self.assertEqual(state, {"tpl": "choice", "q": "Which?", "m": "answer", "o": [["a", "A"], ["bee", "B"]],
                                 "r": "bee"})
        self.assertEqual(out["queries"], {"mode": "chat", "accept": ["choice:a", "choice:bee"]})
        self.assertTrue(out["allow_queries"])
        self.assertNotIn("chat_data", out)

    def test_choice_poll_mode(self):
        out = built("choice", {"question": "Lunch?", "mode": "poll", "options": [{"label": "Pizza"}, {"label": "Soup"}]})
        self.assertEqual(out["queries"]["mode"], "ask")
        self.assertEqual(out["queries"]["accept"], ["vote:a", "vote:b"])
        self.assertEqual(json.loads(out["chat_data"]), {"b": {}})
        self.assertEqual(json.loads(out["public_data"])["v"], {"a": 0, "b": 0})

    def test_progress_state_is_compact_with_a_time(self):
        out = built("progress")
        state = json.loads(out["public_data"])
        self.assertEqual(state["tpl"], "progress")
        self.assertEqual(state["i"][1], ["Copy photos", "c"])
        self.assertIsInstance(state["at"], int)
        self.assertEqual(state["acts"], ["stop"])
        self.assertEqual(out["queries"], {"mode": "chat", "accept": ["act:stop"]})


class TapTests(unittest.TestCase):
    """widget_templates.answer_tap: a template's own taps, decided without a model."""

    def test_poll_votes_replace_and_count(self):
        state = T.choice_state({"question": "Lunch?", "mode": "poll", "options": [{"label": "A"}, {"label": "B"}]})
        pd, cd = json.dumps(state), json.dumps({"b": {}})
        result, changes = T.answer_tap("vote:a", {"tg_id": 11}, pd, cd)
        self.assertEqual(json.loads(changes["public_data"])["v"], {"a": 1, "b": 0})
        result, changes2 = T.answer_tap("vote:b", {"tg_id": 11}, changes["public_data"], changes["chat_data"])
        self.assertEqual(json.loads(changes2["public_data"])["v"], {"a": 0, "b": 1}, "a changed vote moves, not adds")
        self.assertEqual(T.answer_tap("vote:b", {"tg_id": 11}, changes2["public_data"], changes2["chat_data"]),
                         (None, {}), "the same vote again changes nothing")
        _, changes3 = T.answer_tap("vote:b", {"tg_id": 12}, changes2["public_data"], changes2["chat_data"])
        self.assertEqual(json.loads(changes3["public_data"])["v"], {"a": 0, "b": 2})
        self.assertEqual(T.answer_tap("vote:zz", {"tg_id": 12}, pd, cd), (None, {}), "an unknown option counts nothing")
        closed = json.dumps(dict(state, z="Closed"))
        self.assertEqual(T.answer_tap("vote:a", {"tg_id": 13}, closed, cd), (None, {}),
                         "a closed poll counts nothing and never goes to the model")

    def test_choice_and_actions_are_marked_once(self):
        state = json.dumps(T.choice_state(T.TEMPLATES["choice"].example))
        _, changes = T.answer_tap("choice:wide", {"tg_id": 1}, state, None)
        self.assertEqual(json.loads(changes["public_data"])["c"], "wide")
        self.assertIsNone(T.answer_tap("choice:compact", {"tg_id": 1}, changes["public_data"], None))
        acts = json.dumps({"tpl": "actions", "a": ["apply"], "done": None})
        _, changes = T.answer_tap("act:apply", {}, acts, None)
        self.assertEqual(json.loads(changes["public_data"])["done"], "apply")
        self.assertIsNone(T.answer_tap("act:other", {}, acts, None))
        self.assertIsNone(T.answer_tap("vote:a", {"tg_id": 1}, json.dumps({"q": "custom widget"}), None),
                          "a widget that is not a template's goes to the model")

    def test_the_worker_counts_a_template_poll_without_the_model(self):
        bridge = agent_bridge.Bridge.__new__(agent_bridge.Bridge)
        bridge.base, bridge.token = "https://mm.example", "tok"
        writes = []

        def fake_request(method, url, token, body=None, timeout_s=30):
            writes.append((method, url, body))
            return 200, {"update_at": 2}
        bridge._request = fake_request
        bridge.ctx = SimpleNamespace(llm=SimpleNamespace(complete_structured=mock.Mock(side_effect=AssertionError("model"))))
        state = T.choice_state({"question": "Lunch?", "mode": "poll", "options": [{"label": "A"}, {"label": "B"}]})
        call = {"id": "q1", "post_id": POST, "data": "vote:b", "from": {"tg_id": 7},
                "widget": {"public_data": json.dumps(state), "chat_data": "{\"b\":{}}", "update_at": 1}}
        import time as _time
        result, outcome = bridge._widget_ask(call, _time.monotonic() + 10)
        self.assertEqual(outcome, "answered")
        method, url, body = writes[0]
        self.assertIn(f"/v2/widgets/{POST}/data", url)
        self.assertEqual(body["if_update_at"], 1)
        self.assertEqual(json.loads(body["public_data"])["v"], {"a": 0, "b": 1})


class ReviewRegressionTests(unittest.TestCase):
    """Findings of the independent review (2026-12-05)."""

    def test_non_finite_numbers_and_empty_trends_are_errors_not_crashes(self):
        self.assertTrue(any("finite" in e for e in errors_of("progress", {"title": "x", "status": "running",
                                                                            "percent": float("nan")})))
        self.assertTrue(any("finite" in e for e in errors_of(
            "chart", {"kind": "line", "labels": ["a", "b", "c"], "series": [{"values": [1, float("inf"), 2]}]})))
        self.assertTrue(any("two numbers" in e for e in errors_of(
            "details", {"title": "x", "value": 1, "trend": [None, None, None]})))
        out = json.loads(T.relay_widget_template({"name": "table", "data": T.TEMPLATES["table"].example,
                                                  "caption": 12345678901234, "preview": False, "snapshot": False}
                                                 ) if False else json.dumps(T.build("table", T.TEMPLATES["table"].example,
                                                                                    12345678901234)))
        self.assertTrue(out["ok"], "a number as caption is taken as text")

    def test_the_tool_never_raises(self):
        with mock.patch.object(T, "build", side_effect=RuntimeError("boom")):
            out = json.loads(T.relay_widget_template({"name": "table", "data": {}, "caption": CAP}))
        self.assertEqual(out["error"], "template_failed")

    def test_choice_default_ids_cannot_clash(self):
        self.assertTrue(any("give every option an id" in e for e in errors_of(
            "choice", {"question": "?", "options": [{"label": "X"}, {"id": "a", "label": "Y"}]})))

    def test_choice_text_fallback_uses_default_ids(self):
        out = built("choice", {"question": "?", "mode": "poll", "options": [{"label": "X"}, {"label": "Y"}],
                               "votes": {"a": 3, "b": 1}})
        self.assertIn("1. X (3)", out["text_fallback"])

    def test_placeholder_names_in_data_are_not_substituted(self):
        data = dict(T.TEMPLATES["progress"].example, title="__ACTS__ __DATA__ run")
        out = built("progress", data)
        self.assertIn("__ACTS__ __DATA__ run", out["html"])
        self.assertEqual(out["html"].count("var A="), 1)
        label = built("table", dict(T.TEMPLATES["table"].example, actions=[{"id": "x", "label": "<!--<script>"}]))
        script = label["html"].split("<script>", 1)[1]
        self.assertNotIn("<!--", script)

    def test_a_finished_progress_takes_no_stop(self):
        state = dict(T.progress_state(dict(T.TEMPLATES["progress"].example, status="done")), acts=["stop"], done=None)
        self.assertIsNone(T.answer_tap("act:stop", {}, json.dumps(state), None))
        self.assertIn("d.s=='done'||d.s=='failed'", built("progress")["html"])

    def test_update_refuses_a_custom_widget(self):
        current = {"ok": True, "update_at": 1, "public_data": json.dumps({"score": 3})}
        with mock.patch.object(widgets, "_context", return_value=(("b", "t", "u", "c"), None)), \
                mock.patch.object(widgets, "_read_state", return_value=(current, None)), \
                mock.patch.object(widgets, "relay_widget_update", side_effect=AssertionError("written")):
            out = json.loads(T.relay_widget_template({"name": "progress", "post_id": POST,
                                                      "data": T.TEMPLATES["progress"].example}))
        self.assertEqual(out["error"], "not_this_template")

    def test_a_failed_post_gets_no_update_hints(self):
        with mock.patch.object(widgets, "relay_widget_post",
                               lambda a, **k: json.dumps({"ok": False, "error": "bot_not_allowed"})):
            out = json.loads(T.relay_widget_template({"name": "choice", "data": T.TEMPLATES["choice"].example}))
        self.assertEqual(out["error"], "bot_not_allowed")
        self.assertNotIn("update", out)
        self.assertNotIn("on_tap", out)
        self.assertIn("text_fallback", out)


class NoSilenceAfterWidgetTests(unittest.TestCase):
    """INL-03 (0.23.4): after a widget the bot answered [SILENT] as our note said, and Hermes posted "The model
    returned only a silence marker for a message that needed a reply": on a human turn core replaces a bare marker
    or an empty reply with that notice. Guidance for a person's message must ask for a line, never for [SILENT]."""

    SKILL = PLUGIN_DIR.parent / "skills" / "relay"

    @staticmethod
    def _silent_sentences(text):
        text = re.sub(r"\n[ \t]*(?=[^ \t|#*\n-])", " ", text)  # rejoin wrapped lines; keep table rows and list items apart
        return [s for s in re.split(r"(?<=[.;])\s+|\n", text) if "[SILENT]" in s]

    def _assert_never_asks_for_silence(self, text, where):
        for sentence in self._silent_sentences(text):
            self.assertRegex(sentence, r"(?i)\bnever (answer |reply )?`?\[SILENT\]|\berror\b|only for injected",
                             f"{where}: {sentence!r}")
            self.assertNotRegex(sentence, r"(?i)when there is nothing|nothing to add", f"{where}: {sentence!r}")

    def test_the_post_note_asks_for_a_line(self):
        with mock.patch.object(widgets, "relay_widget_post", lambda a, **k: json.dumps({"ok": True, "post_id": POST})):
            out = json.loads(T.relay_widget_template({"name": "steps", "data": T.TEMPLATES["steps"].example,
                                                      "caption": "Four taps add the widget."}))
        self.assertIn("Your reply is the answer", out["note"])  # GENU-005: no forced filler line
        self.assertIn("Not a bare [SILENT]", out["note"])
        self._assert_never_asks_for_silence(out["note"], "note")
        self.assertNotRegex(out["note"], r"(?i)(or|answer|reply)( exactly)? \[SILENT\] when")

    def test_the_turn_hint_asks_for_a_line(self):
        self.assertIn("your reply adds only what the card lacks", T.SHOW_HINT)
        self._assert_never_asks_for_silence(T.SHOW_HINT, "hint")
        self.assertNotIn("reply [SILENT] or", T.SHOW_HINT)

    def test_the_custom_widget_guidance_carries_the_carousel_and_no_native_scroll_rule(self):
        # rc-4: the always-in-context hints stay GenUI's; relay_widget_post's own description (what the model reads
        # before it writes custom HTML) and the cards template carry the carousel and the no-native-scroll rule.
        from relay_browser import widgets as Wg
        self.assertIn("carousel", Wg.TG_WIDGET_GUIDANCE)
        self.assertIn("overflow-x:auto", Wg.TG_WIDGET_GUIDANCE)
        self.assertIn("touch-action: pan-y", Wg.TG_WIDGET_GUIDANCE)
        self.assertIn("layout list|grid|carousel", T.TEMPLATES["cards"].hint)

    def test_the_skill_never_asks_for_silence_after_a_widget(self):
        skill = (self.SKILL / "SKILL.md").read_text()
        section = skill[skill.index("### Chat cards: text or a card (GenUI)"):skill.index("## 4. Topics")]
        self._assert_never_asks_for_silence(section, "SKILL.md inline widgets")
        ref = (self.SKILL / "references" / "inline-widgets.md").read_text()
        self._assert_never_asks_for_silence(ref, "inline-widgets.md")
        self.assertNotIn("answer exactly `[SILENT]`", ref)

    def test_no_hint_on_injected_turns(self):
        # Negative: a tap or app event may stay silent, so the hint's "never [SILENT]" must not join it, even when
        # the widget's caption or the tap data reads like a request to compare or show.
        import relay_browser
        with mock.patch.object(relay_browser, "_target", lambda: ("chan", "user", "")):
            self.assertEqual(T.on_llm_call(user_message="compare Pro vs Team", platform="mattermost"),
                             {"context": T.SHOW_HINT})
            for prefix in T.INJECTED_PREFIXES:
                tap = f"{prefix} carol tapped your widget “Compare Pro vs Team” (post x): what changed"
                self.assertIsNone(T.on_llm_call(user_message=tap, platform="mattermost"), prefix)

    def test_injected_taps_may_still_stay_silent(self):
        # Negative: a tap is injected (an internal turn core lets stay silent), so its guidance keeps [SILENT].
        self.assertIn("answer exactly [SILENT]", agent_bridge.WIDGET_TAP_GUIDANCE)


class EvalFollowUpTests(unittest.TestCase):
    """The final eval's standing failures (2026-12-06): INL-03 (a sequence too tall, no retry) and INL-07 (no steps
    for a walkthrough)."""

    PKCE = {"title": "OAuth code flow with PKCE", "lanes": ["App", "Browser", "Auth server"], "messages": [
        {"from": "App", "to": "App", "label": "make code_verifier, hash it into code_challenge"},
        {"from": "App", "to": "Browser", "label": "open /authorize with code_challenge"},
        {"from": "Browser", "to": "Auth server", "label": "GET /authorize?code_challenge=…&method=S256"},
        {"from": "Auth server", "to": "Auth server", "label": "person signs in and consents to the scopes"},
        {"from": "Auth server", "to": "Browser", "label": "redirect with a one-time code", "style": "return"},
        {"from": "Browser", "to": "App", "label": "code arrives at the redirect URI", "style": "return"},
        {"from": "App", "to": "Auth server", "label": "POST /token with code + code_verifier"},
        {"from": "Auth server", "to": "Auth server", "label": "hash the verifier, compare with the challenge"},
        {"from": "Auth server", "to": "App", "label": "access token (+ refresh token)", "style": "return"},
        {"from": "App", "to": "Auth server", "label": "API calls with the access token"},
    ]}

    def test_a_tall_sequence_is_drawn_compact_instead_of_refused(self):
        # The eval's case (INL-03: OAuth with PKCE) now posts at the first try.
        out = T.build("sequence", self.PKCE, "The app proves it started the flow by sending the verifier for the code.")
        self.assertTrue(out["ok"], out)
        self.assertLessEqual(out["estimated_height"], T.MAX_HEIGHT_PX)
        # Labels too long for the normal drawing: drawn compact instead of refused.
        label = "alpha beta gamma delta epsilon zeta eta theta iota"[:44]
        data = {"title": "Flow", "lanes": ["A", "B", "C"],
                "messages": [{"from": "A", "to": "B" if i % 2 == 0 else "C", "label": label} for i in range(10)]}
        out = T.build("sequence", data, "Every request goes through B before C answers.")
        self.assertTrue(out["ok"], out)
        self.assertIn("drawn compact", out["fitted"])
        self.assertIn("mt mc", out["html"])
        self.assertLessEqual(out["estimated_height"], T.MAX_HEIGHT_PX)

    def test_a_sequence_too_tall_even_compact_says_what_fits_and_to_retry(self):
        label = "alpha beta gamma delta epsilon zeta e"[:36]
        messages = [{"from": "A", "to": "B", "label": label} if i % 2 == 0 else
                    {"from": "C", "to": "C", "label": (label + " iota kappa lambda mu nu xi")[:58]} for i in range(10)]
        data = {"title": "A fairly long title for this diagram of the whole protocol here", "lanes": ["A", "B", "C", "D"],
                "messages": messages, "note": "n " * 90, "actions": [{"id": "ok", "label": "OK"}]}
        out = T.build("sequence", data, "The app proves it started the flow by sending the verifier for the code.")
        self.assertFalse(out["ok"])
        error = out["errors"][0]
        self.assertRegex(error, r": \d+ of the 10 messages fit")
        self.assertIn("even drawn compact", error)
        self.assertIn("split it into two sequence posts", error)
        self.assertIn("Retry now", error)
        fit = int(error.split(": ", 2)[2].split(" of ")[0])
        trimmed = dict(data, messages=data["messages"][:fit])
        self.assertTrue(T.build("sequence", trimmed, "The first half of the flow, up to the token.")["ok"],
                        "the number the error names really fits")

    def test_other_templates_say_what_fits(self):
        steps = {"steps": [{"title": f"Step {i}", "detail": "x " * 60} for i in range(8)]}
        error = errors_of("steps", steps)[0]
        self.assertRegex(error, r"\d+ of the 8 steps fit")
        self.assertIn("Retry now", error)

    def test_long_tokens_in_code_do_not_inflate_the_height(self):
        self.assertEqual(H.wrap_words("x" * 100, 40, fill=False), ["x" * 40, "x" * 40, "x" * 20])
        code = "\n".join(f'h{i} = "sha256=' + "0123456789abcdef" * 4 + '"' for i in range(7))
        self.assertTrue(T.build("code", {"code": code, "language": "python"}, "Seven hashes, one per build.")["ok"])

    def test_steps_mark_where_the_person_is(self):
        out = built("steps", {"title": "WireGuard on your router", "steps": [
            {"title": "Install the package", "status": "done"}, {"title": "Make the keys", "status": "done"},
            {"title": "Add the interface", "status": "current"}, {"title": "Open the port", "status": "todo"}]})
        self.assertIn("<li class=current><i class=ic>\u2022</i>", out["html"])
        self.assertIn("you are here", out["html"])
        self.assertIn("3. Add the interface [you are here]", out["text_fallback"])

    def test_walkthrough_requests_trigger_the_hint(self):
        import relay_browser
        with mock.patch.object(relay_browser, "_target", lambda: ("u", "c", "")):
            for text in ("Walk me through setting up WireGuard on my router, I'm on step 3 already",
                         "How do I set up a VPN on my Mac?", "help me set up Tailscale", "step by step please",
                         "Как настроить роутер?", "Объясни пошагово"):
                self.assertEqual(T.on_llm_call(user_message=text), {"context": T.SHOW_HINT}, text)
            for text in ("I set up the router yesterday", "how do I say hello in French", "how do I find the address",
                         "how can I add a column to this SQL query", "how should we move forward",
                         "I need to set up a meeting with Anna", "how do I fix this null pointer exception"):
                self.assertIsNone(T.on_llm_call(user_message=text), text)
        self.assertIn("walk me through", T.SHOW_HINT)
        self.assertIn("walk me through", T.TEMPLATES["steps"].use)


class FakeCtx:
    def __init__(self):
        self.tools = {}
        self.hooks = {}

    def register_tool(self, name, toolset, schema, handler, emoji=""):
        self.tools[name] = SimpleNamespace(toolset=toolset, schema=schema, handler=handler)

    def register_hook(self, name, fn):
        self.hooks.setdefault(name, []).append(fn)


class ToolTests(unittest.TestCase):
    def test_register_and_plugin_manifest(self):
        ctx = FakeCtx()
        T.register(ctx)
        self.assertEqual(set(ctx.tools), {"relay_widget_template", "relay_widget_templates"})
        self.assertTrue(all(t.toolset == "relay_widgets" for t in ctx.tools.values()))
        self.assertEqual(ctx.tools["relay_widget_template"].schema["parameters"]["properties"]["name"]["enum"],
                         list(T.TEMPLATES))
        manifest = (PLUGIN_DIR / "plugin.yaml").read_text()
        self.assertIn("version: 0.36.0", manifest)
        for name in ctx.tools:
            self.assertIn(f"  - {name}\n", manifest)
        self.assertIn("widget_templates.register(ctx)", (PLUGIN_DIR / "__init__.py").read_text())
        self.assertEqual(ctx.hooks["pre_llm_call"], [T.on_llm_call])

    def test_the_turn_hint_only_for_requests_to_see(self):
        target = mock.patch.object(widgets, "_target", lambda: ("u", "c", ""))
        import relay_browser
        with mock.patch.object(relay_browser, "_target", lambda: ("u", "c", "")), target:
            for text in ("Show me what changed in my app layout", "compare push and polling side by side",
                         "How does the hand-off work?", "Покажи, что изменилось", "сравни два варианта"):
                self.assertEqual(T.on_llm_call(user_message=text), {"context": T.SHOW_HINT}, text)
            for text in ("Compare these two options side by side: push vs polling", "Нарисуй схему, как это работает",
                         "what changed in relay.json?"):
                self.assertEqual(T.on_llm_call(user_message=text), {"context": T.SHOW_HINT}, text)
            for text in ("thanks!", "What time is it in Lisbon?", "open github.com", "", "Can you show up at 5?",
                         "I watched a TV show", "draw a conclusion", "remind me to draw cash",
                         "Send me the chart of accounts csv", "GraphQL error", "open github and show me the PR",
                         "Отправь график работы Ивану", "сравнительно недорого", "схема оплаты"):
                self.assertIsNone(T.on_llm_call(user_message=text), text)
            self.assertIsNone(T.on_llm_call(user_message="show me the diff", platform="subagent"))
            self.assertIsNone(T.on_llm_call(user_message="show me the diff", parent_session_id="s1"))
            self.assertIsNone(T.on_llm_call(user_message="show me the diff", platform="telegram"))
        with mock.patch.object(relay_browser, "_target", lambda: ("", "", "not in a Relay chat")):
            self.assertIsNone(T.on_llm_call(user_message="show me the diff"))

    def test_post_goes_through_relay_widget_post(self):
        seen = {}

        def fake_post(args, **kw):
            seen.update(args)
            return json.dumps({"ok": True, "post_id": POST, "zlib_bytes": 900, "warnings": []})

        with mock.patch.object(widgets, "relay_widget_post", fake_post):
            out = json.loads(T.relay_widget_template({"name": "steps", "data": T.TEMPLATES["steps"].example,
                                                      "caption": "Four taps add the widget.", "thread": False}))
        self.assertTrue(out["ok"])
        self.assertEqual(out["template"], "steps")
        self.assertIn("1. Open the Apps tab", out["text_fallback"])
        self.assertEqual(seen["caption"], "Four taps add the widget.")
        self.assertFalse(seen["thread"])
        self.assertNotIn("queries", seen)
        self.assertEqual(out["note"], T.TEMPLATE_NOTE)
        self.assertIn("Your reply is the answer", out["note"])

    def test_the_same_card_twice_is_posted_once(self):
        # the owner's stamps thread: a list posted, «changed» in place (not_live), then posted again as it was
        posts = []
        T._RECENT_POSTS.clear()
        data = {"title": "Печати в Минске", "items": [{"title": "Ратуша", "subtitle": "пр. Дзержинского, 34"},
                                                     {"title": "Троицкое", "subtitle": "Заборского, 3"}]}
        with mock.patch.object(widgets, "relay_widget_post",
                               lambda a, **k: posts.append(a) or json.dumps({"ok": True, "post_id": "p" * 26})):
            first = json.loads(T.relay_widget_template({"name": "list", "data": data, "caption": "Обе печати рядом с центром, по пути можно зайти в обе."}))
            again = json.loads(T.relay_widget_template({"name": "list", "data": data, "caption": "Обе печати рядом с центром, по пути можно зайти в обе."}))
            other = json.loads(T.relay_widget_template({"name": "list", "data": dict(data, title="Печати в Мозыре"),
                                                        "caption": "Обе печати рядом с центром, по пути можно зайти в обе."}))
        self.assertTrue(first["ok"])
        self.assertTrue(again["already_posted"])
        self.assertEqual(again["post_id"], "p" * 26)
        self.assertNotIn("already_posted", other)
        self.assertEqual(len(posts), 2)
        T._RECENT_POSTS.clear()

    def test_replace_is_not_held_back_by_the_same_card_guard(self):
        # rc-4: vitalik-fixes' replace (a corrected card in place of the old one) and rc-4-vlad's 10-minute guard
        posts = []
        T._RECENT_POSTS.clear()
        data = {"title": "Печати в Минске", "items": [{"title": "Ратуша", "subtitle": "пр. Дзержинского, 34"}]}
        cap = "Ратуша в центре, печать на входе."
        old, new = "o" * 26, "n" * 26

        def fake_post(a, **k):
            posts.append(a)
            if a.get("replace"):
                return json.dumps({"ok": True, "post_id": new, "replaced": a["replace"]})
            return json.dumps({"ok": True, "post_id": old})
        with mock.patch.object(widgets, "relay_widget_post", fake_post):
            first = json.loads(T.relay_widget_template({"name": "list", "data": data, "caption": cap}))
            fixed = json.loads(T.relay_widget_template({"name": "list", "data": data, "caption": cap, "replace": old}))
            again = json.loads(T.relay_widget_template({"name": "list", "data": data, "caption": cap}))
        self.assertEqual(first["post_id"], old)
        self.assertNotIn("already_posted", fixed)          # the replace was posted, not answered with the old card
        self.assertEqual(posts[1]["replace"], old)
        self.assertEqual(fixed["post_id"], new)
        self.assertTrue(again["already_posted"])           # the guard now points at the card that is in the chat
        self.assertEqual(again["post_id"], new)
        self.assertEqual(len(posts), 2)
        # once deleted by a replace, a card is forgotten: the guard never answers with a deleted post
        T._RECENT_POSTS.clear()
        with mock.patch.object(widgets, "relay_widget_post", fake_post):
            T.relay_widget_template({"name": "list", "data": data, "caption": cap})
            other = dict(data, title="Печати в Мозыре")
            T.relay_widget_template({"name": "list", "data": other, "caption": cap, "replace": old})
            back = json.loads(T.relay_widget_template({"name": "list", "data": data, "caption": cap}))
        self.assertNotIn("already_posted", back)
        T._RECENT_POSTS.clear()

    def test_a_home_list_row_works_as_a_chat_list_row(self):
        # rc-4: relay/location's Home Screen rows ({label, link {url, open, fallback}}) and rc-4-vlad's chat list rows
        row = {"label": "Ратуша", "detail": "пр. Дзержинского, 34",
               "link": {"url": "dgis://2gis.ru/routeSearch", "open": "app", "fallback": "https://2gis.ru/directions/x"}}
        built = T.build("list", {"title": "Печати", "items": [row]}, "Ратуша рядом с центром.")
        self.assertTrue(built["ok"], built.get("errors"))
        self.assertIn("https://2gis.ru/directions/x", built["html"])
        self.assertNotIn("dgis://", built["html"])
        https = {"title": "Печати", "items": [{"title": "Ратуша", "link": {"url": "https://2gis.ru/a",
                                                                        "fallback": "https://2gis.ru/b"}}]}
        built = T.build("list", https, "Ратуша рядом с центром.")
        self.assertTrue(built["ok"], built.get("errors"))
        self.assertIn("https://2gis.ru/a", built["html"])

    def test_choice_post_carries_its_handler(self):
        seen = {}
        with mock.patch.object(widgets, "relay_widget_post", lambda a, **k: seen.update(a) or json.dumps({"ok": True})):
            out = json.loads(T.relay_widget_template({"name": "choice", "data": T.TEMPLATES["choice"].example}))
        self.assertEqual(seen["queries"]["mode"], "chat")
        self.assertTrue(seen["allow_queries"])
        self.assertIn("on_tap", out)
        self.assertIn("update", out)

    def test_multimodal_result_keeps_the_picture(self):
        shot = {"_multimodal": True, "text_summary": json.dumps({"ok": True, "post_id": POST}),
                "content": [{"type": "text", "text": "{}\n\nHow the widget looks..."},
                            {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA"}}]}
        with mock.patch.object(widgets, "relay_widget_post", lambda a, **k: shot):
            out = T.relay_widget_template({"name": "code", "data": {"code": "x = 1"}, "caption": "x starts at one."})
        self.assertEqual(json.loads(out["text_summary"])["template"], "code")
        self.assertIn("How the widget looks", out["content"][0]["text"])
        self.assertEqual(out["content"][1]["type"], "image_url")

    def test_bad_data_posts_nothing(self):
        with mock.patch.object(widgets, "relay_widget_post", side_effect=AssertionError("posted")):
            out = json.loads(T.relay_widget_template({"name": "table", "data": {"columns": ["a"]}, "caption": CAP}))
            self.assertEqual(out["error"], "bad_data")
            self.assertIn("Nothing was posted", out["detail"])
            out = json.loads(T.relay_widget_template({"name": "tabel", "data": {}}))
            self.assertEqual(out["error"], "bad_args")
            self.assertIn("did you mean table", out["detail"])
            out = json.loads(T.relay_widget_template({"name": "table"}))
            self.assertEqual(out["error"], "bad_args")
            self.assertIn("schema", out)

    def test_preview_renders_on_the_mac_and_posts_nothing(self):
        report = {"ok": True, "items": [{"height": 120, "errors": []}, {"height": 120, "errors": [], "clipped": True}],
                  "image_base64": "AAAA", "image_mime": "image/png"}
        with mock.patch.object(widgets, "relay_widget_post", side_effect=AssertionError("posted")), \
                mock.patch.object(snapshots, "run_mac_render", return_value=report) as render:
            out = T.relay_widget_template({"name": "table", "data": T.TEMPLATES["table"].example, "caption": CAP,
                                           "preview": True})
        job = render.call_args[0][0]
        self.assertEqual(job["kind"], "tg_widget")
        self.assertEqual(job["themes"], ["light", "dark"])
        summary = json.loads(out["text_summary"])
        self.assertFalse(summary["posted"])
        self.assertFalse(summary["ok"], "a clipped preview is an error")
        self.assertTrue(any("cut off" in e for e in summary["errors"]))

    def _update(self, args, current, update_answer=None):
        calls = []
        with mock.patch.object(widgets, "_context", return_value=(("b", "t", "u", "c"), None)), \
                mock.patch.object(widgets, "_read_state", return_value=(current, None)), \
                mock.patch.object(widgets, "relay_widget_update",
                                  lambda a, **k: calls.append(a) or json.dumps(update_answer or {"ok": True})):
            out = json.loads(T.relay_widget_template(args))
        return out, calls

    def test_static_templates_only_close_their_buttons_in_place(self):
        current = {"ok": True, "update_at": 3, "public_data": json.dumps({"tpl": "actions", "a": ["apply"], "done": None})}
        out, calls = self._update({"name": "diff", "post_id": POST, "data": {"lines": ["+x"]}}, current)
        self.assertEqual(out["error"], "not_live")
        out, calls = self._update({"name": "diff", "post_id": POST, "data": {"closed": "Answered in the chat"}}, current)
        self.assertEqual(json.loads(calls[0]["public_data"])["closed"], "Answered in the chat")
        self.assertEqual(calls[0]["if_update_at"], 3)

    def test_live_update_carries_votes_and_handler(self):
        old = T.choice_state({"question": "Lunch?", "mode": "poll", "options": [{"label": "Pizza"}, {"label": "Soup"}],
                              "votes": {"a": 3, "b": 1}})
        current = {"ok": True, "post_id": POST, "update_at": 77, "public_data": json.dumps(old)}
        new = {"question": "Lunch?", "mode": "poll", "options": [{"label": "Pizza"}, {"label": "Soup"}, {"label": "Salad"}]}
        out, calls = self._update({"name": "choice", "post_id": POST, "data": new}, current)
        self.assertTrue(out["ok"])
        self.assertEqual(calls[0]["if_update_at"], 77)
        self.assertEqual(json.loads(calls[0]["public_data"])["v"], {"a": 3, "b": 1, "c": 0})
        self.assertEqual(calls[0]["queries"]["accept"], ["vote:a", "vote:b", "vote:c"])

    def test_progress_update_keeps_a_tapped_stop(self):
        old = dict(T.progress_state(T.TEMPLATES["progress"].example), acts=["stop"], done="stop")
        current = {"ok": True, "update_at": 9, "public_data": json.dumps(old)}
        data = dict(T.TEMPLATES["progress"].example, status="done", done=480)
        out, calls = self._update({"name": "progress", "post_id": POST, "data": data}, current)
        state = json.loads(calls[0]["public_data"])
        self.assertEqual(state["s"], "done")
        self.assertEqual(state["done"], "stop")
        wrong = {"ok": True, "update_at": 9, "public_data": json.dumps({"tpl": "choice"})}
        out, _ = self._update({"name": "progress", "post_id": POST, "data": data}, wrong)
        self.assertEqual(out["error"], "not_this_template")


def _mac_render_ready() -> bool:
    return bool(snapshots._node()) and (Path(snapshots._render_dir()) / "node_modules" / "playwright-core").exists()


@unittest.skipUnless(_mac_render_ready(), "node and mac-render's playwright-core are needed (npm ci in mac-render)")
class MacRenderTests(unittest.TestCase):
    def render(self, out, theme="dark"):
        job = {"kind": "tg_widget", "themes": [theme], "scale": 1,
               "tg": {"html": out["html"], "public_data": out.get("public_data"), "chat_data": out.get("chat_data"),
                      "width": 347, "height": 0}}
        report = snapshots.run_mac_render(job)
        self.assertTrue(report.get("ok"), report)
        return report["items"][0]

    def test_live_templates_draw_without_errors(self):
        for name in ("progress", "choice"):
            item = self.render(built(name))
            self.assertEqual(item["errors"], [], name)
            self.assertGreater(item["content_height"], 100, f"{name} drew its content from the state")
            self.assertEqual(item["ready"], "signal")

    def test_estimates_are_not_below_the_real_height(self):
        for name in T.TEMPLATES:
            out = built(name)
            item = self.render(out)
            self.assertGreaterEqual(out["estimated_height"] + 8, item["content_height"], name)

    def test_estimates_hold_for_long_text_near_the_limits(self):
        cases = {
            "details": {"title": "T" * 80, "subtitle": "s " * 60, "rows": [{"label": "L" * 40, "value": "v" * 20}
                                                                        for _ in range(4)]},
            "annotated": {"rows": [[{"label": "Block", "note": "n " * 25, "detail": "d " * 50},
                                    {"label": "Other one"}] for _ in range(2)]},
            "steps": {"steps": [{"title": "t " * 30, "detail": "d " * 30} for _ in range(4)]},
            "flow": {"nodes": [{"label": "l " * 20, "detail": "d " * 50, "via": "v " * 20} for _ in range(3)]},
            "choice": {"question": "q " * 50, "options": [{"label": "o " * 15, "detail": "d " * 20} for _ in range(4)]},
            "table": {"columns": ["Name", "A", "B"], "rows": [["n " * 10, "a " * 5, "b " * 5] for _ in range(5)]},
        }
        for name, data in cases.items():
            out = T.build(name, data, CAP)
            if not out["ok"]:
                continue  # refused by the gate: nothing clips
            item = self.render(out)
            self.assertGreaterEqual(out["estimated_height"] + 8, item["content_height"], name)


if __name__ == "__main__":
    unittest.main()
