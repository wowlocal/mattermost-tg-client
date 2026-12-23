"""Tests of debugging an app's data refresh (docs/relay-agent-browser.md, "Debugging an app's data refresh"):
relay_app_browse_debug, relay_app_log, and relay_app_snapshot / relay_widget_snapshot with browse: true.

Run from tools/hermes-relay-browser:  python3 -m unittest tests.test_appdebug -v
"""

from __future__ import annotations

import base64
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import appdebug, apps, snapshots  # noqa: E402

USER = "u" * 26
CHANNEL = "c" * 26
JPEG = base64.b64encode(b"\xff\xd8\xff fake jpeg").decode()
PNG = base64.b64encode(b"\x89PNG fake").decode()
APP = {"id": "new-year", "name": "До Нового года", "head": "v1", "versions": [
    {"id": "v1", "widgets": [{"id": "ozon-tree", "name": "Ёлка на Ozon", "entry": "tree.html", "sizes": ["s", "m"], "default": "s"}]}]}
URL = "https://www.ozon.ru/product/elka-iskusstvennaya-novogodnyaya-150-sm-rozhdestvenskaya-5812004429/"

# What the phone answered for the Ёлка widget's parser on 2026-12-07 (iOS simulator, wait_timeout).
ELKA_REPORT = {
    "outcome": "wait_timeout", "message": "waitFor never returned a truthy value within the timeout", "phase": "wait",
    "url": URL + "?sh=HujQObvLhQ", "requested_url": URL, "status": 200,
    "title": "Елка искусственная новогодняя 150 см рождественская. купить на OZON по низкой цене (5812004429)",
    "blockers": [], "session": "shared", "wait_for_matched": False, "text": "Похожие 2 528 ₽ 15 000 ₽15 000 ₽ −83% С банками",
    "console": [], "timings": {"load_ms": 6100, "settle_ms": 1200, "wait_ms": 12700, "total_ms": 20100},
    "cookies": {"host": "www.ozon.ru", "before": {"count": 3, "names": ["__Secure-ab-group", "abt_data", "xcid"]},
                "after": {"count": 4, "names": ["__Secure-ab-group", "__Secure-ext_xcid", "abt_data", "xcid"]}}}


def summary(out):
    return json.loads(out if isinstance(out, str) else out["text_summary"])


class Base(unittest.TestCase):
    def setUp(self):
        snapshots._unavailable.clear()
        snapshots._server_features.clear()
        self.features = ["widget_snapshot", "app_snapshot", "app_browse_debug", "app_log", "snapshot_browse"]
        self.command = mock.MagicMock()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        patches = [
            mock.patch.object(apps, "_base_and_target", return_value=(("https://mm", "tok", USER, CHANNEL), None)),
            mock.patch.object(apps, "_resolve", lambda app, user: APP if app in ("new-year", "До Нового года") else None),
            mock.patch.object(appdebug, "_command_result", self.command),
            mock.patch.object(snapshots, "_command_result", self.command),
            mock.patch.object(snapshots, "_request", self.fake_http),
            mock.patch.object(snapshots, "_credentials", lambda: ("https://mm", "tok")),
            mock.patch.object(appdebug, "_debug_dir", lambda: Path(self.tmp.name)),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def fake_http(self, method, url, token, body=None, timeout_s=30):
        if url.endswith("/v2/config"):
            return 200, {"contract_version": 2, "features": self.features}
        return 404, {}


class BrowseDebugTests(Base):
    def test_runs_on_the_phone_with_the_apps_parser(self):
        self.command.return_value = {"ok": True, "outcome": "ran the hidden tab", "report": dict(ELKA_REPORT),
                                     "image_base64": JPEG, "image_mime": "image/jpeg"}
        out = appdebug.relay_app_browse_debug({"url": URL, "app": "new-year", "wait_for": "function readOffer(doc, href) { return null }",
                                               "fn": "readOffer", "timeout_ms": 20000})
        action, args = self.command.call_args[0][:2]
        self.assertEqual(action, "app_browse_debug")
        self.assertEqual(args["app"], "new-year")
        self.assertEqual(args["session"], "shared")
        self.assertIs(args["interactive"], False)
        self.assertEqual(args["timeout_ms"], 20000)
        self.assertTrue(args["wait_for"].startswith("function readOffer"))
        # A body that is not a function becomes one; a bare expression is returned.
        self.assertTrue(args["fn"].startswith("async function () {"))
        self.assertIn("return (readOffer);", args["fn"])
        self.assertLessEqual(self.command.call_args[1]["timeout_s"], 60)
        s = summary(out)
        self.assertIn("wait_for never matched", s["meaning"])
        self.assertIn("parser", s["code_meaning"])
        self.assertTrue(Path(s["picture_saved"]).exists())
        self.assertEqual(out["content"][1]["image_url"]["url"], f"data:image/jpeg;base64,{JPEG}")
        self.assertNotIn("image_base64", s)

    def test_pictures_are_pruned(self):
        self.command.return_value = {"ok": True, "report": {"outcome": "ok"}, "image_base64": JPEG}
        for i in range(appdebug.KEEP_PICTURES + 3):
            (Path(self.tmp.name) / f"old-{i}.jpg").write_bytes(b"x")
        appdebug.relay_app_browse_debug({"url": URL, "fn": "return document.title"})
        self.assertIn("return document.title", self.command.call_args[0][1]["fn"])
        self.assertNotIn("return (", self.command.call_args[0][1]["fn"])
        self.assertEqual(len(list(Path(self.tmp.name).glob("*.*"))), appdebug.KEEP_PICTURES)

    def test_argument_errors(self):
        self.assertEqual(summary(appdebug.relay_app_browse_debug({"url": "ozon.ru"}))["error"], "bad_args")
        self.assertEqual(summary(appdebug.relay_app_browse_debug({"url": URL, "session": "private"}))["error"], "bad_args")
        self.assertEqual(summary(appdebug.relay_app_browse_debug({"url": URL, "app": "nope"}))["error"], "app_not_found")
        self.assertEqual(summary(appdebug.relay_app_browse_debug({"url": URL, "timeout_ms": "soon"}))["error"], "bad_args")
        self.command.assert_not_called()

    def test_timeout_and_interactive_budget(self):
        self.command.return_value = {"ok": True, "report": {"outcome": "ok"}}
        appdebug.relay_app_browse_debug({"url": URL, "timeout_ms": 999999})
        self.assertEqual(self.command.call_args[0][1]["timeout_ms"], 120000)
        self.assertNotIn("app", self.command.call_args[0][1])
        appdebug.relay_app_browse_debug({"url": URL, "interactive": True, "session": "isolated"})
        self.assertEqual(self.command.call_args[1]["timeout_s"], 900)
        self.assertEqual(self.command.call_args[0][1]["session"], "isolated")

    def test_an_older_server_plugin_says_so(self):
        self.features = ["widget_snapshot", "app_snapshot"]
        s = summary(appdebug.relay_app_browse_debug({"url": URL}))
        self.assertEqual(s["error"], "unsupported")
        self.assertIn("0.16.3", s["detail"])
        self.command.assert_not_called()

    def test_an_older_relay_says_so(self):
        self.command.return_value = {"ok": False, "error": "unknown_action", "detail": "unknown"}
        self.assertIn("update Relay", summary(appdebug.relay_app_browse_debug({"url": URL}))["detail"])

    def test_meanings(self):
        self.assertIn("shows a check", appdebug.explain({"outcome": "needs_person", "blockers": ["challenge"]}))
        self.assertIn("Do not try to get around it", appdebug.explain({"outcome": "needs_person", "blockers": ["captcha", "challenge"]}))
        self.assertIn("3 cookie", appdebug.explain({"outcome": "needs_person", "blockers": ["login"], "cookies": {"before": {"count": 3}}}))
        self.assertIn("value", appdebug.explain({"outcome": "ok"}))
        self.assertIn("HTTP 404", appdebug.code_meaning("http_404"))
        self.assertIn("bot wall", appdebug.code_meaning("http_403"))

    def test_the_report_never_carries_cookie_values(self):
        # The tool passes the device's report through; the device sends names only. Guard the documented shape.
        cookies = ELKA_REPORT["cookies"]
        self.assertEqual(set(cookies["before"]), {"count", "names"})
        self.assertTrue(all(isinstance(n, str) and "=" not in n for n in cookies["after"]["names"]))


class AppLogTests(Base):
    def test_reads_the_phones_log_with_code_meanings(self):
        entries = [{"at": 1, "kind": "fetch", "origin": "widget", "url": URL, "status": 403, "code": "http_403", "ms": 1204},
                   {"at": 2, "kind": "browse", "origin": "widget", "url": URL, "status": 200, "code": "wait_timeout", "ms": 20000,
                    "title": "Елка искусственная 150 см"},
                   {"at": 3, "kind": "log", "origin": "widget", "code": "ok", "text": "Ozon refresh: HTTP: 403 Вкладка: wait_timeout", "level": "info"}]
        self.command.return_value = {"ok": True, "app": "new-year", "entries": entries, "count": 3}
        s = summary(appdebug.relay_app_log({"app": "new-year", "last": 99}))
        self.assertEqual(self.command.call_args[0][:2], ("app_log", {"app": "new-year", "last": 50}))
        self.assertEqual(set(s["codes"]), {"http_403", "wait_timeout"})
        self.assertEqual(len(s["entries"]), 3)

    def test_clear_and_errors(self):
        self.command.return_value = {"ok": True, "entries": [], "count": 0}
        appdebug.relay_app_log({"app": "new-year", "clear": True})
        self.assertTrue(self.command.call_args[0][1]["clear"])
        self.assertEqual(summary(appdebug.relay_app_log({"app": "nope"}))["error"], "app_not_found")
        self.assertEqual(summary(appdebug.relay_app_log({"app": "new-year", "last": "x"}))["error"], "bad_args")


class AppLogLiveTests(Base):
    """The live view of an app's tiles (vitalik review 2026-12-21, «Прогресс»: «создан» was said from an offscreen
    snapshot while the person's tile showed «нет связи»)."""

    def test_live_asks_the_device_and_explains_the_tiles(self):
        tiles = [{"widget": "progress", "size": "m", "on_screen": True, "shows": "picture", "picture_taken_ago_s": 140,
                  "page": "none (the tile shows its last picture; its code is not running)"}]
        self.command.return_value = {"ok": True, "entries": [], "count": 0, "tiles": tiles, "image_base64": PNG,
                                     "image_mime": "image/png"}
        out = appdebug.relay_app_log({"app": "new-year", "live": True, "picture": True})
        self.assertEqual(self.command.call_args[0][1], {"app": "new-year", "last": 20, "live": True, "picture": True})
        self.assertTrue(out["_multimodal"])
        s = json.loads(out["text_summary"])
        self.assertEqual(s["tiles"], tiles)
        self.assertIn("A tile that shows a picture or an error is not done", s["live_note"])
        self.assertNotIn("image_base64", s)

    def test_picture_only_with_live_and_an_older_relay_says_so(self):
        self.command.return_value = {"ok": True, "entries": [], "count": 0}
        s = summary(appdebug.relay_app_log({"app": "new-year", "picture": True}))
        self.assertNotIn("picture", self.command.call_args[0][1])
        self.assertNotIn("live_note", s)
        s = summary(appdebug.relay_app_log({"app": "new-year", "live": True}))
        self.assertIn("older than the live view", s["live_note"])


class SnapshotBrowseTests(Base):
    def test_app_snapshot_with_browse(self):
        self.command.return_value = {"ok": True, "rendered_on": "phone", "image_base64": PNG, "image_mime": "image/png",
                                     "page": {"rendered": True, "errors": [], "native_wait_ms": 10400,
                                              "native": [{"kind": "browse", "code": "ok", "status": 200}]}}
        s = summary(snapshots.relay_app_snapshot({"app": "new-year", "path": "/tree.html#details", "browse": True}))
        args = self.command.call_args[0][1]
        self.assertEqual((args["browse"], args["browse_wait_ms"]), (True, 25000))
        # The command's time covers the browse (one theme).
        self.assertGreaterEqual(self.command.call_args[1]["timeout_s"], snapshots.snapshot_timeout_s(2) + 25)
        self.assertEqual(s["native_calls"][0]["code"], "ok")

    def test_widget_snapshot_with_browse_on_an_older_relay(self):
        self.command.return_value = {"ok": True, "rendered_on": "phone", "image_base64": PNG,
                                     "widgets": [{"id": "ozon-tree", "rendered": True, "errors": []}]}
        s = summary(snapshots.relay_widget_snapshot({"app": "new-year", "widget": "ozon-tree", "theme": "light", "browse": True, "browse_wait_ms": 90000}))
        self.assertEqual(self.command.call_args[0][1]["browse_wait_ms"], 60000)
        self.assertIn("older", s["browse_note"])

    def test_without_browse_nothing_changes(self):
        self.command.return_value = {"ok": True, "rendered_on": "phone", "image_base64": PNG, "page": {"rendered": True}}
        s = summary(snapshots.relay_app_snapshot({"app": "new-year"}))
        self.assertNotIn("browse", self.command.call_args[0][1])
        self.assertNotIn("browse_note", s)
        self.assertEqual(summary(snapshots.relay_app_snapshot({"app": "new-year", "browse": True, "browse_wait_ms": "x"}))["error"], "bad_args")


class RegistrationTests(unittest.TestCase):
    def test_tools_are_registered_and_listed(self):
        tools = {}
        ctx = mock.MagicMock()
        ctx.register_tool.side_effect = lambda name, toolset, schema, handler, emoji="": tools.__setitem__(name, (toolset, schema))
        appdebug.register(ctx)
        self.assertEqual({k: v[0] for k, v in tools.items()}, {"relay_app_browse_debug": "relay_apps", "relay_app_log": "relay_apps"})
        self.assertEqual(tools["relay_app_browse_debug"][1]["parameters"]["required"], ["url"])
        self.assertIn("never values", tools["relay_app_browse_debug"][1]["description"])
        manifest = (Path(relay_browser.__file__).parent / "plugin.yaml").read_text()
        self.assertIn("- relay_app_browse_debug", manifest)
        self.assertIn("- relay_app_log", manifest)
        self.assertIn("version: 0.38.0", manifest)
        self.assertIn("session: 'isolated'", apps.APP_GUIDANCE)
        self.assertIn("relay_app_browse_debug", apps.APP_GUIDANCE)


if __name__ == "__main__":
    unittest.main()
