"""Tests of the offscreen snapshot tools (docs/relay-widget-snapshot.md): relay_widget_snapshot, relay_app_snapshot,
the phone-or-Mac decision, the Mac render job, the guidance, and the picture attached to relay_widget_post.

Run from tools/hermes-relay-browser:  python3 -m unittest tests.test_snapshots -v
The real Mac render test runs only when node and mac-render/node_modules (playwright-core + its WebKit) exist; set
RELAY_SNAPSHOT_SKIP_RENDER=1 to skip it.
"""

from __future__ import annotations

import base64
import json
import os
import shutil
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import apps, snapshots, widgets  # noqa: E402

USER = "u" * 26
CHANNEL = "c" * 26
POST = "p" * 26
PNG = base64.b64encode(b"\x89PNG fake").decode()

APP = {"id": "water", "name": "Water", "head": "v3", "versions": [
    {"id": "v3", "widgets": [{"id": "today", "name": "Water today", "entry": "widget.html", "sizes": ["s", "m"], "default": "s"},
                             {"id": "week", "name": "Week", "entry": "week.html", "sizes": ["m", "l"], "default": "m"}]}]}


def summary(out):
    return json.loads(out if isinstance(out, str) else out["text_summary"])


class Base(unittest.TestCase):
    def setUp(self):
        snapshots._unavailable.clear()
        snapshots._server_features.clear()
        self.server_features = ["handover_declined", "widget_snapshot", "chat_widget_snapshot", "app_snapshot"]
        self.command = mock.MagicMock()
        self.render = mock.MagicMock(return_value={"ok": True, "width": 100, "height": 50, "total_ms": 900, "image_base64": PNG,
                                                   "items": [{"id": "today", "size": "s", "theme": "light", "rendered": True, "errors": [], "ready": "signal"}]})
        self.http = mock.MagicMock(side_effect=self.fake_http)
        patches = [
            mock.patch.object(apps, "_base_and_target", return_value=(("https://mm", "tok", USER, CHANNEL), None)),
            mock.patch.object(apps, "_resolve", lambda app, user: APP if app in ("water", "Water") else None),
            mock.patch.object(snapshots, "_command_result", self.command),
            mock.patch.object(snapshots, "run_mac_render", self.render),
            mock.patch.object(snapshots, "_request", self.http),
            mock.patch.object(snapshots, "_credentials", lambda: ("https://mm", "tok")),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def fake_http(self, method, url, token, body=None, timeout_s=30):
        if url.endswith("/v2/config"):
            return (200, {"contract_version": 2, "features": self.server_features}) if self.server_features is not None else (404, {})
        if "/v1/apps/water/versions/v3" in url:
            return 200, {"id": "v3", "files": {"widget.html": base64.b64encode(b"<p>hi</p>").decode()}}
        if "/v1/apps/water/data" in url:
            return 200, {"items": {"water": {"value": {"glasses": 3}, "updated_at": 5}}}
        if f"/api/v4/posts/{POST}" in url:
            return 200, {"user_id": "bot", "props": {"relay_widget": {"html": "<b>poll</b>", "public_data": '{"v":[1]}'}}}
        if "/api/v4/users/me" in url:
            return 200, {"id": "bot"}
        return 404, {}


class ArgumentTests(unittest.TestCase):
    def test_theme_and_size(self):
        self.assertEqual(snapshots.normalize_theme(None), ("both", None))
        self.assertEqual(snapshots.normalize_theme("Dark"), ("dark", None))
        self.assertIsNotNone(snapshots.normalize_theme("sepia")[1])
        self.assertEqual(snapshots.themes_list("both"), ["light", "dark"])
        self.assertEqual(snapshots.normalize_size("M"), ("m", None))
        self.assertIsNotNone(snapshots.normalize_size("xl")[1])

    def test_pick_widgets(self):
        widgets_ = APP["versions"][0]["widgets"]
        chosen, err = snapshots.pick_widgets(widgets_, None, None)
        self.assertIsNone(err)
        self.assertEqual([(w["id"], w["size"]) for w in chosen], [("today", "s"), ("week", "m")])
        chosen, err = snapshots.pick_widgets(widgets_, "week", "l")
        self.assertEqual([(w["id"], w["size"]) for w in chosen], [("week", "l")])
        self.assertIn("sizes m, l", snapshots.pick_widgets(widgets_, "week", "s")[1])
        self.assertIn("today, week", snapshots.pick_widgets(widgets_, "nope", None)[1])
        self.assertIn("no widgets", snapshots.pick_widgets([], None, None)[1])

    def test_problems_soften_layout_on_the_mac(self):
        item = {"id": "today", "size": "s", "rendered": True, "errors": ["error: boom"], "ready": "timeout",
                "overflow": {"x": False, "y": True, "content": [171, 300], "viewport": [171, 171]}, "background": "opaque (rgb(0,0,0))"}
        phone = snapshots.problems({"widgets": [item]})
        self.assertEqual(len(phone), 4)
        mac = snapshots.problems({"widgets": [item], "approximate": True})
        self.assertEqual(len(mac), 2)
        self.assertTrue(any("relay.widget.ready" in p for p in mac))
        self.assertEqual(snapshots.problems({"widget": {"running": True, "diagnostics": ["bridge-ignored: ready"]}}), [])
        self.assertTrue(snapshots.problems({"widget": {"running": False, "stopped": "loop"}}))

    def test_schemas_registered_in_relay_apps(self):
        tools = {}
        ctx = mock.MagicMock()
        ctx.register_tool.side_effect = lambda name, toolset, schema, handler, emoji="": tools.__setitem__(name, toolset)
        snapshots.register(ctx)
        self.assertEqual(tools, {"relay_widget_snapshot": "relay_apps", "relay_app_snapshot": "relay_apps"})
        self.assertIn("Never use relay_app_open", snapshots.SCHEMAS["relay_widget_snapshot"]["description"])

    def test_guidance_steers_away_from_opening(self):
        self.assertNotIn("To look at the app on the phone, relay_app_open", apps.APP_GUIDANCE)
        self.assertIn("relay_app_snapshot", apps.APP_GUIDANCE)
        self.assertIn("Only when the person asks", apps.SCHEMAS["relay_app_open"]["description"])
        self.assertIn("relay_widget_snapshot(post_id)", widgets.TG_WIDGET_GUIDANCE)
        self.assertEqual(relay_browser.SNAPSHOT_ACTIONS, ("widget_snapshot", "chat_widget_snapshot", "app_snapshot", "hub_snapshot", "relevance_explain", "relevance_snapshot", "app_browse_debug", "app_log", "location"))


class PhoneTests(Base):
    def test_phone_picture(self):
        self.command.return_value = {"ok": True, "outcome": "rendered offscreen", "image_base64": PNG, "image_mime": "image/png",
                                     "widgets": [{"id": "today", "size": "s", "rendered": True, "errors": []}], "rendered_on": "phone"}
        out = snapshots.relay_widget_snapshot({"app": "water", "widget": "today"})
        self.assertTrue(out["_multimodal"])
        self.assertIn("data:image/png;base64,", out["content"][1]["image_url"]["url"])
        action, args = self.command.call_args[0][:2]
        self.assertEqual(action, "widget_snapshot")
        self.assertEqual(args, {"app": "water", "theme": "both", "version": "v3", "widget": "today"})
        s = summary(out)
        self.assertNotIn("image_base64", s)
        self.assertIn("No errors reported", s["guidance"])
        self.render.assert_not_called()

    def test_phone_problem_becomes_guidance(self):
        self.command.return_value = {"ok": True, "image_base64": PNG, "widgets": [{"id": "today", "size": "s", "rendered": True, "errors": ["uncaught: x is not defined"]}]}
        s = summary(snapshots.relay_widget_snapshot({"app": "water"}))
        self.assertIn("uncaught: x is not defined", s["guidance"])
        self.assertIn("relay_app_push", s["guidance"])

    def test_real_errors_are_not_rendered_on_the_mac(self):
        self.command.return_value = {"ok": False, "error": "not_your_app", "detail": "another bot"}
        s = summary(snapshots.relay_widget_snapshot({"app": "water"}))
        self.assertEqual(s["error"], "not_your_app")
        self.render.assert_not_called()

    def test_bad_args(self):
        self.assertEqual(summary(snapshots.relay_widget_snapshot({}))["error"], "bad_args")
        self.assertEqual(summary(snapshots.relay_widget_snapshot({"app": "water", "post_id": POST}))["error"], "bad_args")
        self.assertEqual(summary(snapshots.relay_widget_snapshot({"app": "nope"}))["error"], "app_not_found")
        self.assertEqual(summary(snapshots.relay_widget_snapshot({"app": "water", "size": "xl"}))["error"], "bad_args")
        self.command.assert_not_called()


class FallbackTests(Base):
    def test_unavailable_phone_renders_on_the_mac_and_is_remembered(self):
        self.command.return_value = {"ok": False, "error": "client_unavailable"}
        s = summary(snapshots.relay_widget_snapshot({"app": "water", "theme": "dark"}))
        self.assertTrue(s["approximate"])
        self.assertEqual(s["rendered_on"], "mac")
        self.assertEqual(s["fallback_reason"], "client_unavailable")
        self.assertIn("Mac's approximate render", s["guidance"])
        job = self.render.call_args[0][0]
        self.assertEqual(job["kind"], "app_widget")
        self.assertEqual(job["themes"], ["dark"])
        self.assertEqual([(w["id"], w["size"], w["width"], w["height"]) for w in job["widgets"]],
                         [("today", "s", 171, 171), ("week", "m", 362, 171)])
        self.assertIn("widget.html", job["files"])
        self.assertEqual(job["data"]["water"]["value"], {"glasses": 3})
        # A second call within the minute does not ask the phone again.
        snapshots.relay_widget_snapshot({"app": "water"})
        self.assertEqual(self.command.call_count, 1)
        self.assertEqual(self.render.call_count, 2)

    def test_older_server_plugin_is_never_sent_a_snapshot(self):
        for features in (["handover_declined"], None):
            snapshots._server_features.clear()
            self.server_features = features
            s = summary(snapshots.relay_widget_snapshot({"app": "water"}))
            self.assertTrue(s["approximate"])
            self.assertIn("older than 0.11.0", s["fallback_reason"])
        self.command.assert_not_called()

    def test_a_slow_render_is_not_remembered_as_unavailable(self):
        self.command.return_value = {"ok": False, "error": "timeout"}
        snapshots.relay_widget_snapshot({"app": "water"})
        snapshots.relay_widget_snapshot({"app": "water"})
        self.assertEqual(self.command.call_count, 2)
        # Four renders get more time than the base 40 s.
        self.assertEqual(self.command.call_args.kwargs["timeout_s"], snapshots.snapshot_timeout_s(4))
        self.assertGreater(snapshots.snapshot_timeout_s(8), 40)
        self.assertLessEqual(snapshots.snapshot_timeout_s(100), 120)

    def test_a_picture_with_a_failed_render_gets_its_problems(self):
        self.command.return_value = {"ok": False, "error": "not_rendered", "image_base64": PNG,
                                     "widgets": [{"id": "today", "size": "s", "rendered": False, "reason": "never ready within 5000 ms"}]}
        out = snapshots.relay_widget_snapshot({"app": "water"})
        s = summary(out)
        self.assertIn("did not render (never ready", s["guidance"])
        self.assertTrue(out["_multimodal"])
        self.render.assert_not_called()

    def test_older_relay_falls_back_without_remembering(self):
        self.command.return_value = {"ok": False, "error": "unknown_action"}
        s = summary(snapshots.relay_widget_snapshot({"app": "water"}))
        self.assertIn("older", s["fallback_reason"])
        self.assertEqual(snapshots._unavailable, {})

    def test_interrupt_stops(self):
        self.command.return_value = {"ok": False, "error": "interrupted"}
        self.assertEqual(summary(snapshots.relay_widget_snapshot({"app": "water"}))["error"], "interrupted")
        self.render.assert_not_called()

    def test_render_failure_says_do_not_open(self):
        self.command.return_value = {"ok": False, "error": "client_unavailable"}
        self.render.return_value = {"ok": False, "error": "renderer_missing", "detail": "no node"}
        s = summary(snapshots.relay_widget_snapshot({"app": "water"}))
        self.assertEqual(s["error"], "renderer_missing")
        self.assertIn("do not open", s["guidance"])

    def test_chat_widget_on_the_mac(self):
        self.command.return_value = {"ok": False, "error": "unsupported", "detail": "too old"}
        self.render.return_value = {"ok": True, "image_base64": PNG, "items": [
            {"theme": "light", "running": True, "errors": [], "height": 80},
            {"theme": "dark", "running": True, "errors": ["error: y"], "height": 80}]}
        s = summary(snapshots.relay_widget_snapshot({"post_id": POST}))
        self.assertEqual(self.command.call_args[0][0], "chat_widget_snapshot")
        job = self.render.call_args[0][0]
        self.assertEqual(job["kind"], "tg_widget")
        self.assertEqual(job["tg"]["html"], "<b>poll</b>")
        self.assertEqual(job["tg"]["public_data"], '{"v":[1]}')
        self.assertEqual(s["widget"]["errors"], ["error: y"])
        self.assertIn("post a new widget", s["guidance"])

    def test_app_page_on_the_mac(self):
        self.command.return_value = {"ok": False, "error": "timeout"}
        self.render.return_value = {"ok": True, "image_base64": PNG, "items": [{"theme": "light", "title": "Water", "errors": [], "stubbed_calls": ["relay.browse"]}]}
        s = summary(snapshots.relay_app_snapshot({"app": "water", "path": "#week", "full": True}))
        args = self.command.call_args[0][1]
        self.assertEqual((args["path"], args["full"], args["theme"]), ("/#week", True, "light"))
        job = self.render.call_args[0][0]
        self.assertEqual(job["page"], {"path": "/#week", "width": 402, "height": 874, "full": True})
        self.assertEqual(s["page"]["title"], "Water")
        self.assertEqual(s["stubbed_calls"], ["relay.browse"])
        self.assertIn("relay.browse", s["guidance"])


class WidgetPostTests(unittest.TestCase):
    def test_post_attaches_the_snapshot(self):
        shot = {"_multimodal": True, "text_summary": json.dumps({"ok": True, "rendered_on": "phone", "widget": {"running": True}}),
                "content": [{"type": "text", "text": "x"}, {"type": "image_url", "image_url": {"url": "data:image/png;base64," + PNG}}]}
        with mock.patch.object(snapshots, "relay_widget_snapshot", return_value=shot) as snap:
            out = widgets._with_snapshot({"ok": True, "post_id": POST}, POST)
        snap.assert_called_once_with({"post_id": POST, "theme": "both"})
        self.assertTrue(out["_multimodal"])
        self.assertEqual(summary(out)["snapshot"]["rendered_on"], "phone")
        self.assertEqual(out["content"][1]["type"], "image_url")

    def test_post_keeps_working_when_the_snapshot_fails(self):
        with mock.patch.object(snapshots, "relay_widget_snapshot", return_value=json.dumps({"ok": False, "error": "renderer_missing", "detail": "d"})):
            out = widgets._with_snapshot({"ok": True, "post_id": POST}, POST)
        self.assertEqual(json.loads(out)["snapshot"]["error"], "renderer_missing")


RENDER_DIR = Path(snapshots.__file__).resolve().parent.parent / "mac-render"


@unittest.skipIf(os.getenv("RELAY_SNAPSHOT_SKIP_RENDER") or not snapshots._node() or not (RENDER_DIR / "node_modules" / "playwright-core").exists(),
                 "node or mac-render/node_modules missing")
class RealMacRenderTests(unittest.TestCase):
    """The real renderer (Playwright WebKit): one widget, one page, one chat widget; checks the PNG and the report."""

    def test_app_widget(self):
        html = ("<!doctype html><body style='font:15px system-ui;padding:10px'><b id=n>…</b><script>relay.data('water').then(d=>{"
                "n.textContent=d.value.glasses+' glasses';relay.widget.ready()});console.error('visible error')</script>")
        report = snapshots.run_mac_render({"kind": "app_widget", "app": "water", "themes": ["light"], "scale": 1,
                                           "files": {"w.html": base64.b64encode(html.encode()).decode()},
                                           "data": {"water": {"value": {"glasses": 4}, "updated_at": 1}},
                                           "widgets": [{"id": "today", "entry": "w.html", "size": "s", "width": 171, "height": 171}]})
        self.assertTrue(report["ok"], report)
        self.assertTrue(base64.b64decode(report["image_base64"]).startswith(b"\x89PNG"))
        item = report["items"][0]
        self.assertEqual(item["ready"], "signal")
        self.assertIn("error: visible error", item["errors"])
        self.assertEqual(item["overflow"]["viewport"], [171, 171])

    def test_chat_widget_height_follows_content(self):
        html = "<style>body{margin:0}</style><div style='height:120px'>x</div><script>TelegramWidget.ready()</script>"
        report = snapshots.run_mac_render({"kind": "tg_widget", "themes": ["dark"], "scale": 1, "tg": {"html": html, "width": 320}})
        self.assertTrue(report["ok"], report)
        self.assertEqual(report["items"][0]["height"], 120)
        self.assertEqual(report["items"][0]["ready"], "signal")

    def test_page_blocks_the_network_but_relay_fetch_reports(self):
        html = "<!doctype html><title>T</title><img src='https://cdn.example.invalid/x.png'><script>relay.browse('https://x').catch(e=>console.warn(e.code))</script>"
        report = snapshots.run_mac_render({"kind": "app_page", "app": "t", "themes": ["light"], "scale": 1, "network": False,
                                           "files": {"index.html": base64.b64encode(html.encode()).decode()}, "page": {"path": "/"}})
        self.assertTrue(report["ok"], report)
        item = report["items"][0]
        self.assertEqual(item["title"], "T")
        self.assertTrue(any("cdn.example.invalid" in e for e in item["errors"]))
        self.assertEqual(item["stubbed_calls"], ["relay.browse"])


if __name__ == "__main__":
    unittest.main()
