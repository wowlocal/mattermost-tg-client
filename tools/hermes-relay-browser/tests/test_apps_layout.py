"""Tests of relay_apps_layout (docs/relay-apps-layout.md): get / set against a fake plugin, the short tile form, the
errors, an old plugin, and the guidance.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import layout  # noqa: E402

USER, CHANNEL = "u" * 26, "c" * 26


class FakePlugin:
    """/v1/layout and PATCH /v1/apps/{id} {open_mode} as plugin 0.12.0 answers; legacy: an older plugin (404 on the
    layout, the PATCH ignores open_mode)."""

    def __init__(self, legacy=False, no_targets=False):
        self.legacy = legacy
        self.no_targets = no_targets
        self.generates: list[dict] = []
        self.puts: list[dict] = []
        self.patches: list[tuple[str, dict]] = []
        self.rev = 0

    def __call__(self, method, url, token, body=None, timeout_s=60):
        if method == "PATCH" and "/v1/apps/" in url:
            app = url.rsplit("/", 1)[1]
            self.patches.append((app, body))
            if app == "gone":
                return 404, {"error": "app_not_found", "detail": "no such app (or it was deleted)"}
            out = {"id": app}
            if not self.legacy and body.get("open_mode"):
                out["open_mode"] = body["open_mode"]
            return 200, out
        if self.legacy:
            return 404, {"error": "not_found"}
        if method == "GET" and "/v1/layout?user_id=" in url:
            return 200, {"layout": None, "devices": [], "tiles": [{"tile": "browser"}, {"tile": "app", "app": "notes"}]}
        if method == "POST" and url.endswith("/v1/layout/generate"):
            if self.no_targets:
                return 404, {"error": "not_found"}
            self.generates.append(body)
            if body["target"] == "phone":
                return 400, {"error": "bad_layout", "detail": "generate is for tablet or one device"}
            self.rev += 1
            return 200, {"layout": {"rev": self.rev, "target": body["target"], "generated": True, "widgets_first": True}, "devices": []}
        if method == "PUT" and url.endswith("/v1/layout"):
            self.puts.append(body)
            for tile in body.get("tiles") or []:
                if tile.get("app") == "nope":
                    return 400, {"error": "bad_layout", "detail": "tiles[0].app nope is not one of your apps for this person (relay_app_list)"}
            self.rev += 1
            target = body.get("target") or "all"
            if self.no_targets:
                target = "all"
            if target not in ("all", "phone", "tablet") and not target.startswith("device:"):
                target = "device:" + target
            out = {"layout": {"rev": self.rev, "target": target, "tiles": body.get("tiles") or [], "hidden": body.get("hidden") or [],
                              "open_modes": body.get("open_modes"), "tiles_kept": body.get("tiles") is None}, "devices": []}
            if not body.get("tiles"):
                out["warnings"] = ["app:notes stays on the tab"]
            return 200, out
        return 404, {"error": "not_found"}


class LayoutToolTests(unittest.TestCase):
    def run_tool(self, plugin, args):
        with mock.patch.object(layout, "_target", return_value=(USER, CHANNEL, None)), \
                mock.patch.object(layout, "_credentials", return_value=("http://mm", "tok")), \
                mock.patch.object(layout, "_request", plugin):
            return json.loads(layout.relay_apps_layout(args))

    def test_get(self):
        out = self.run_tool(FakePlugin(), {})
        self.assertTrue(out["ok"])
        self.assertEqual(out["tiles"][1], {"tile": "app", "app": "notes"})
        self.assertIn("no device has reported", out["note"])

    def test_set_with_both_tile_forms_hidden_and_modes(self):
        plugin = FakePlugin()
        out = self.run_tool(plugin, {"action": "set", "tiles": [
            "widget:notes/today:m", {"tile": "app", "app": "notes", "size": ""}, "browser"],
            "hidden": ["widget:notes/count"], "open_modes": {"notes": "fullscreen", "water": None}})
        self.assertTrue(out["ok"])
        self.assertEqual(out["rev"], 1)
        sent = plugin.puts[0]
        self.assertEqual((sent["user_id"], sent["channel_id"]), (USER, CHANNEL))
        self.assertEqual(sent["tiles"], [{"tile": "widget", "app": "notes", "widget": "today", "size": "m"},
                                         {"tile": "app", "app": "notes"}, {"tile": "browser"}])
        self.assertEqual(sent["hidden"], [{"tile": "widget", "app": "notes", "widget": "count"}])
        # Open modes go on each app's record.
        self.assertEqual(plugin.patches, [("notes", {"open_mode": "fullscreen"}), ("water", {"open_mode": None})])
        self.assertEqual(out["open_modes"], {"notes": "fullscreen", "water": "default"})

    def test_strings_modes_only_and_everything_hidden(self):
        plugin = FakePlugin()
        self.assertTrue(self.run_tool(plugin, {"action": "set", "tiles": '["app:notes", "browser"]'})["ok"])
        self.assertEqual(plugin.puts[0]["tiles"], [{"tile": "app", "app": "notes"}, {"tile": "browser"}])
        self.assertEqual(plugin.puts[0]["hidden"], [])
        out = self.run_tool(plugin, {"action": "set", "open_modes": '{"notes": "expand"}'})
        self.assertTrue(out["ok"])
        # Everyone's open modes: on the records and as a modes-only revision (no tiles).
        self.assertEqual(len(plugin.puts), 2)
        self.assertNotIn("tiles", plugin.puts[1])
        out = self.run_tool(plugin, {"action": "set", "tiles": [], "hidden": ["app:notes"]})
        self.assertEqual(plugin.puts[2]["tiles"], [])
        self.assertEqual(out["warnings"], ["app:notes stays on the tab"])

    def test_errors(self):
        plugin = FakePlugin()
        self.assertEqual(self.run_tool(plugin, {"action": "set"})["error"], "bad_args")
        self.assertEqual(self.run_tool(plugin, {"action": "set", "tiles": [42]})["error"], "bad_args")
        self.assertEqual(self.run_tool(plugin, {"action": "set", "tiles": [], "hidden": [7]})["error"], "bad_args")
        self.assertEqual(self.run_tool(plugin, {"action": "move"})["error"], "bad_args")
        self.assertEqual(self.run_tool(plugin, {"action": "set", "open_modes": "{bad"})["error"], "bad_args")
        out = self.run_tool(plugin, {"action": "set", "tiles": ["app:nope"]})
        self.assertEqual((out["ok"], out["status"], out["error"]), (False, 400, "bad_layout"))
        self.assertIn("relay_app_list", out["detail"])
        out = self.run_tool(plugin, {"action": "set", "open_modes": {"gone": "expand"}})
        self.assertFalse(out["ok"])
        self.assertIn("no such app", out["open_mode_errors"]["gone"])

    def test_an_old_plugin(self):
        out = self.run_tool(FakePlugin(legacy=True), {})
        self.assertEqual(out["error"], "not_supported")
        out = self.run_tool(FakePlugin(legacy=True), {"action": "set", "tiles": ["browser"]})
        self.assertEqual(out["error"], "not_supported")
        out = self.run_tool(FakePlugin(legacy=True), {"action": "set", "open_modes": {"notes": "expand"}})
        self.assertIn("older than 0.12.0", out["open_mode_errors"]["notes"])

    def test_per_device_targets_and_open_modes(self):
        plugin = FakePlugin()
        out = self.run_tool(plugin, {"action": "set", "target": "tablet", "tiles": ["widget:notes/today:l", "app:notes"],
                                     "widgets_first": True, "open_modes": {"notes": "fullscreen", "water": None}})
        self.assertTrue(out["ok"])
        self.assertEqual(out["target"], "tablet")
        sent = plugin.puts[0]
        self.assertEqual((sent["target"], sent["widgets_first"]), ("tablet", True))
        # Per device: open modes go in the revision (null clears), never on the records.
        self.assertEqual(sent["open_modes"], {"notes": "fullscreen", "water": None})
        self.assertEqual(plugin.patches, [])
        # Open modes only, for one device: no tiles, the arrangement stays.
        out = self.run_tool(plugin, {"action": "set", "target": "ipad-1", "open_modes": {"notes": "expand"}})
        self.assertTrue(out["ok"])
        self.assertNotIn("tiles", plugin.puts[1])
        self.assertEqual(out["target"], "device:ipad-1")
        # widgets_first alone, as a string.
        self.assertTrue(self.run_tool(plugin, {"action": "set", "target": "tablet", "widgets_first": "false"})["ok"])
        self.assertEqual(plugin.puts[2]["widgets_first"], False)
        # Only nulls for a device target: sent, to clear.
        self.assertTrue(self.run_tool(plugin, {"action": "set", "target": "tablet", "open_modes": {"notes": None}})["ok"])
        self.assertEqual(plugin.puts[3]["open_modes"], {"notes": None})
        # target all patches records and also sends a modes-only revision (it overrides narrower ones).
        self.run_tool(plugin, {"action": "set", "open_modes": {"notes": "expand"}})
        self.assertEqual(plugin.patches, [("notes", {"open_mode": "expand"})])
        self.assertEqual(plugin.puts[4]["open_modes"], {"notes": "expand"})
        self.assertNotIn("target", plugin.puts[4])

    def test_generate(self):
        plugin = FakePlugin()
        out = self.run_tool(plugin, {"action": "generate"})
        self.assertTrue(out["ok"])
        self.assertEqual(plugin.generates[0]["target"], "tablet")
        self.assertTrue(out["layout"]["generated"])
        self.assertEqual(self.run_tool(plugin, {"action": "generate", "target": "phone"})["error"], "bad_layout")
        self.assertEqual(self.run_tool(FakePlugin(no_targets=True), {"action": "generate"})["error"], "not_supported")
        # An older plugin ignores the target: say so.
        out = self.run_tool(FakePlugin(no_targets=True), {"action": "set", "target": "tablet", "tiles": ["app:notes"]})
        self.assertEqual(out["error"], "not_supported")

    def test_no_client(self):
        with mock.patch.object(layout, "_target", return_value=(None, None, "no person in this chat")):
            out = json.loads(layout.relay_apps_layout({}))
        self.assertEqual(out["error"], "no_client")

    def test_schema_and_guidance(self):
        props = layout.SCHEMA["parameters"]["properties"]
        self.assertEqual(props["action"]["enum"], ["get", "set", "generate"])
        self.assertIn("target", props)
        self.assertIn("widgets_first", props)
        for words in ("Design per form factor", "redo the iPad screen", "readers", "glanceable", "long-press"):
            self.assertIn(words, layout.SCHEMA["description"])
        self.assertIn("hidden", props)
        self.assertIn("open_modes", props)
        for words in ("relay_apps_layout(action: get)", "expand", "fullscreen", "no name under them", "changed_by_person", "hidden"):
            self.assertIn(words, layout.SCHEMA["description"])


if __name__ == "__main__":
    unittest.main()
