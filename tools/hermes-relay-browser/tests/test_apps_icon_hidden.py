"""Tests of hidden app icons in the relay_apps tools (docs/relay-agent-browser.md, "Hidden app icons"):
relay_app_update(show_icon) patches the app's record (no new version), relay_app_list shows it, the guidance says how
and when.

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

from relay_browser import apps  # noqa: E402

USER, CHANNEL = "u" * 26, "c" * 26


class FakePlugin:
    """PATCH /v1/apps/{id} as apps.go answers it (plugin 0.9.3; legacy: 0.9.2, which ignores show_icon)."""

    def __init__(self, widgets=True, legacy=False):
        head = {"id": "v2", "widgets": [{"id": "today"}] if widgets else []}
        self.app = {"id": "notes", "slug": "notes", "name": "Notes", "head": "v2", "versions": [{"id": "v1"}, head]}
        self.legacy = legacy
        self.patches: list[dict] = []

    def __call__(self, method, path, body=None, raw=None, timeout_s=60):
        if method == "GET" and path.startswith("?user_id="):
            return 200, {"apps": [self.app]}
        if method == "PATCH" and path == "/notes":
            self.patches.append(body)
            if "show_icon" in body and not self.legacy:
                if body["show_icon"] is False and not self.app["versions"][-1]["widgets"]:
                    return 400, {"error": "no_widgets", "detail": "show_icon: false needs a widget on the app"}
                if body["show_icon"] is None:
                    self.app.pop("show_icon", None)
                else:
                    self.app["show_icon"] = body["show_icon"]
            return 200, self.app
        return 404, {"error": "not_found"}


class ShowIconTests(unittest.TestCase):
    def use(self, plugin):
        for p in (mock.patch.object(apps, "_base_and_target", return_value=(("https://mm", "token", USER, CHANNEL), None)),
                  mock.patch.object(apps, "_api", plugin)):
            p.start()
            self.addCleanup(p.stop)
        return plugin

    def test_hide_patches_the_record_without_a_version(self):
        plugin = self.use(FakePlugin())
        out = json.loads(apps.relay_app_update({"app": "notes", "show_icon": False}))
        self.assertTrue(out["ok"], out)
        self.assertEqual(plugin.patches, [{"show_icon": False}])
        self.assertIs(out["app"]["show_icon"], False)
        self.assertIn("hidden", out["note"])

    def test_show_and_default(self):
        plugin = self.use(FakePlugin())
        self.assertTrue(json.loads(apps.relay_app_update({"app": "notes", "show_icon": True}))["ok"])
        out = json.loads(apps.relay_app_update({"app": "notes", "show_icon": "default"}))
        self.assertTrue(out["ok"], out)
        self.assertEqual(plugin.patches, [{"show_icon": True}, {"show_icon": None}])
        self.assertNotIn("show_icon", out["app"])
        self.assertIn("relay.json", out["note"])

    def test_an_app_without_widgets_is_refused_with_guidance(self):
        self.use(FakePlugin(widgets=False))
        out = json.loads(apps.relay_app_update({"app": "notes", "show_icon": False}))
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"], "no_widgets")
        self.assertIn("add one to relay.json", out["guidance"])

    def test_a_bad_value_is_refused_before_the_server(self):
        plugin = self.use(FakePlugin())
        out = json.loads(apps.relay_app_update({"app": "notes", "show_icon": "maybe"}))
        self.assertEqual(out["error"], "bad_args")
        self.assertEqual(plugin.patches, [])

    def test_an_old_plugin_is_reported(self):
        self.use(FakePlugin(legacy=True))
        out = json.loads(apps.relay_app_update({"app": "notes", "show_icon": False}))
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"], "not_supported")
        self.assertIn("0.9.3", out["detail"])

    def test_list_shows_the_setting_and_the_widget_count(self):
        plugin = self.use(FakePlugin())
        plugin.app["show_icon"] = False
        listed = json.loads(apps.relay_app_list({}))["apps"][0]
        self.assertIs(listed["show_icon"], False)
        self.assertEqual(listed["widgets"], 1)
        # The manifest's show_icon: false shows when the record has none.
        del plugin.app["show_icon"]
        plugin.app["versions"][-1]["show_icon"] = False
        self.assertIs(json.loads(apps.relay_app_list({}))["apps"][0]["show_icon"], False)


class GuidanceTests(unittest.TestCase):
    def test_the_push_and_update_descriptions_explain_hidden_icons(self):
        push = apps.SCHEMAS["relay_app_push"]["description"]
        for needle in ("show_icon: false", '"show_icon": false', "its widgets", "Hide Icon", "Show Icon",
                       "all your apps that have widgets", 'not "page": false'):
            self.assertIn(needle, push)
        update = apps.SCHEMAS["relay_app_update"]
        self.assertIn("show_icon", update["parameters"]["properties"])
        self.assertIn("hide its icon tile", update["description"])


if __name__ == "__main__":
    unittest.main()
